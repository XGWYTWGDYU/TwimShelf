import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:tl_core/tl_core.dart';

import '../l10n/l10n.dart';
import '../platform/os.dart';
import '../platform/video.dart';
import '../services/diagnostics.dart';
import 'external_models.dart';
import 'local_models.dart';

/// The core's tagging queue (core/src/tagging/mod.rs).
abstract interface class TaggingQueue {
  Future<TaggingStatus> start(Map<String, Object?> request);
  void control(String step);
  Future<void> end();
  Future<TaggingStatus> status(int seen, int waitMs);
  Future<void> frame(String media, String? picture);
}

class CoreTaggingQueue implements TaggingQueue {
  const CoreTaggingQueue();
  // (static: an isolate takes only what it can be sent, never the caller)
  static Future<TaggingStatus> _start(Map<String, Object?> request) => coreRunAsync(() {
    // asked first: the core then knows that this app gives it frames
    Core.taggingStatus(0, 0);
    return Core.taggingStart(request);
  });
  static Future<TaggingStatus> _status(int seen, int waitMs) => coreRunAsync(() => Core.taggingStatus(seen, waitMs));
  static Future<void> _frame(String media, String? picture) => coreRunAsync(() => Core.taggingFrame(media, picture));
  @override
  Future<TaggingStatus> start(Map<String, Object?> request) => _start(request);
  @override
  void control(String step) => Core.taggingControl(step);
  @override
  Future<void> end() => coreRunAsync(() => Core.taggingControl('end'));
  @override
  Future<TaggingStatus> status(int seen, int waitMs) => _status(seen, waitMs);
  @override
  Future<void> frame(String media, String? picture) => _frame(media, picture);
}

/// What the core asks this app for: a frame of a video (the player takes it), or a photo it cannot
/// decode, through the platform's decoder. None: it cannot be read here either.
Future<String?> taggingPicture(TaggingWant want, String cacheDirectory) async {
  if (want.kind != 'video') {
    try {
      return await Core.displayImageAsync(want.path, 896, cacheDirectory);
    } on CoreError {
      return null;
    }
  }
  return videoPoster(
    FeedItem(media_id: want.media_id, post_id: '', ordinal: 0, kind: MediaKind.video, path: want.path, tags: const []),
    896,
    cacheDirectory,
  );
}

typedef TaggingPictureMaker = Future<String?> Function(TaggingWant);

/// The app's side of tagging: the queue itself is the core's. Here is the model it runs with, the
/// pictures the core cannot make itself, and how far it is, for the screens. One per open library:
/// close it before another library is opened.
class AutoTagger extends ChangeNotifier {
  AutoTagger({
    required this.models,
    required this.ai,
    required String cacheDirectory,
    this.queue = const CoreTaggingQueue(),
    TaggingPictureMaker? picture,
    this.onChanged,
  }) : _picture = picture ?? ((want) => taggingPicture(want, cacheDirectory)) {
    // iOS ends an app that keeps the GPU busy in the background, as the native apps know
    if (OS.isIOS) {
      _lifecycle = AppLifecycleListener(
        onHide: () {
          if (paused || !running) return;
          _pausedForBackground = true;
          pause();
        },
        onShow: () {
          if (!_pausedForBackground) return;
          _pausedForBackground = false;
          resume();
        },
      );
    }
  }
  final ExternalModels models;
  final ExternalAI ai;
  final TaggingQueue queue;
  final TaggingPictureMaker _picture;

  /// Tags were written that the screens do not show yet.
  final void Function()? onChanged;
  AppLifecycleListener? _lifecycle;
  bool _pausedForBackground = false, _closed = false;
  TaggingStatus? _status;
  int _written = 0;
  Future<void>? _following;
  String? _framing;
  /// Starts go to the core one after the other, in the order they were asked for.
  Future<void> _starts = Future.value();

  /// Why a request could not even start.
  String? _refused;

  bool get running => _status?.running ?? false;
  bool get paused => _status?.paused ?? false;
  int get done => _status?.done ?? 0;
  int get total => _status?.total ?? 0;
  String get outcome => _status?.outcome ?? 'idle';
  String get title => _status?.title ?? '';
  String? get currentPath => _status?.path;
  String get currentKind => _status?.kind ?? 'photo';
  String? get lastError => _refused ?? _status?.error;

  /// Once nothing asked for is left to do.
  Future<void> get settled async {
    await _starts;
    while (_following != null) {
      await _following;
    }
  }

  void _post() {
    if (!_closed) notifyListeners();
  }

  /// [id] as the core takes it (a service with its key, or an installed model), and its name.
  Future<({Map<String, Object?> model, String title})?> _model(String id) async {
    final e = models.find(id);
    if (e != null) return (model: await ai.service(e), title: e.title);
    final m = LocalModels.instance.find(id);
    if (m == null || !m.vision) return null;
    return (model: {'kind': 'local', 'id': m.id}, title: LocalModels.instance.title(m));
  }

  /// Tags what is new, when tagging is on. [asked]: someone asked for it just now (a switch, another
  /// try), which ends a stop.
  Future<void> startIfEnabled({bool asked = false}) async {
    final id = models.activeTaggerId;
    if (_closed || running || paused || !models.autoTag || id == null) return;
    if (models.find(id) == null && LocalModels.instance.find(id)?.vision != true) return;
    await _start(id, 'new', 'ai.activity.new', auto: !asked);
  }

  /// Tags what is new now, also with automatic tagging off.
  Future<void> tagNew(String model) => _start(model, 'new', 'ai.activity.new');

  void retag(List<MediaRef> media, {required String model, bool replaceOld = false}) => unawaited(
    _start(model, 'media', 'ai.activity.retag', media: [for (final m in media) m.media_id], replaceOld: replaceOld),
  );

  void retagAll({required String model, bool replaceOld = false}) =>
      unawaited(_start(model, 'all', 'ai.activity.retagAll', replaceOld: replaceOld));

  Future<void> _start(String id, String scope, String title, {List<String> media = const [], bool replaceOld = false, bool auto = false}) =>
      _starts = _starts.then((_) async {
        if (_closed) return;
        _refused = null;
        try {
          final m = await _model(id);
          if (_closed) return;
          if (m == null) {
            _refused = const ExternalFailure(ExternalFailureKind.noModel).message;
          } else {
            await queue.start({
              'model': m.model,
              'title': L(title, [m.title]), // i18n-keys: ai.activity.*
              'scope': scope,
              'media': media,
              'replace_old': replaceOld,
              'auto': auto,
            });
          }
        } catch (error, stack) {
          Diagnostics.error('tagger', error, stack);
          _refused = error is ExternalFailure ? error.message : '$error';
        }
        _post();
        _follow();
      });

  void pause() => _control('pause');
  void resume() => _control('resume');

  /// 停止标记: what runs and what waits are given up, and automatic tagging rests until asked for.
  void stop() => _control('stop');

  void _control(String step) {
    if (_closed) return;
    queue.control(step);
    _follow();
  }

  /// Shows the queue for as long as it runs.
  void _follow() {
    if (_closed || _following != null) return;
    _following = () async {
      // (between two runs it is idle for a moment)
      for (var idle = 0; idle < 2 && !_closed;) {
        final s = await queue.status(_status?.version ?? 0, 400);
        _show(s);
        idle = s.running ? 0 : idle + 1;
      }
    }()
        .catchError((Object error, StackTrace stack) => Diagnostics.error('tagger', error, stack))
        .whenComplete(() => _following = null);
  }

  void _show(TaggingStatus s) {
    if (_closed || s.version == _status?.version) return;
    _status = s;
    if (s.written != _written) {
      _written = s.written;
      onChanged?.call();
    }
    _post();
    final want = s.wants;
    if (want != null && _framing != want.media_id) unawaited(_giveFrame(want));
  }

  Future<void> _giveFrame(TaggingWant want) async {
    _framing = want.media_id;
    String? picture;
    try {
      picture = await _picture(want);
    } catch (error, stack) {
      Diagnostics.error('tagger', error, stack);
    }
    try {
      if (!_closed) await queue.frame(want.media_id, picture);
    } catch (_) {
      // asked again, or passed over
    }
    _framing = null;
  }

  /// Before 清除所有数据: nothing queued, and the current work over.
  Future<void> stopForWipe() async {
    await _starts;
    await queue.end();
    await settled;
  }

  Future<void> close() async {
    if (_closed) return;
    _lifecycle?.dispose();
    _closed = true;
    queue.control('cancel');
    await settled;
  }

  @override
  void dispose() {
    unawaited(close());
    super.dispose();
  }
}
