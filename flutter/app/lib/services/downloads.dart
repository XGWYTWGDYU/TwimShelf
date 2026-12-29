import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:tl_core/tl_core.dart';

import '../platform/secrets.dart' as secrets;
import '../platform/share_inbox.dart';
import '../platform/background_work.dart';

/// The core's outbox (core/src/download/outbox.rs): the links waiting, kept in the library's file
/// before anything that sent them is acknowledged, the options they go with, and the download.
abstract interface class DownloadCore {
  Future<Map<String, dynamic>> view();
  Future<Map<String, dynamic>> ask(Map<String, Object?> what);
  Future<void> applyCookies(DownloadRoute route);
}

class NativeDownloadCore implements DownloadCore {
  @override
  Future<Map<String, dynamic>> view() => Core.outboxAsync();
  @override
  Future<Map<String, dynamic>> ask(Map<String, Object?> what) => Core.outboxAskAsync(what);
  @override
  Future<void> applyCookies(DownloadRoute route) async {
    final result = await secrets.Session.applyStoredCookies();
    if (route == DownloadRoute.cookie &&
        result is secrets.SecretsUnavailable<void>) {
      throw const DownloadServiceException('settings.cookie.keychainRefused');
    }
  }
}

class DownloadServiceException implements Exception {
  const DownloadServiceException(this.messageKey);
  final String messageKey;
  @override
  String toString() => messageKey;
}

enum DownloadPhase {
  idle,
  queued,
  running,
  pausing,
  paused,
  cancelling,
  cancelled,
  failed,
}

/// One service per OPEN library: what the app adds to the core's outbox. The cookies before a
/// start, Android's background work around it, the polling while it runs, the shares. Calls go one
/// after the other. initialize/create starts no network work: the UI calls start, or resume for
/// paused jobs.
class DownloadService extends ChangeNotifier {
  DownloadService({
    required this.core,
    this.onFinished,
    this.pollInterval = const Duration(seconds: 1),
    BackgroundWork? backgroundWork,
  }) : _background = backgroundWork ?? platformBackgroundWork() {
    _background.onTimeout = () {
      _backgroundExpired = true;
      _backgroundReady = false;
      if (!_disposed && _initialized) {
        unawaited(pause().catchError((Object _) {}));
      }
    };
  }
  final BackgroundWork _background;
  bool _backgroundReady = false, _backgroundExpired = false;
  Future<void> _ensureBackground() async {
    if (_backgroundExpired) {
      throw const DownloadServiceException('settings.resume');
    }
    if (_backgroundReady) return;
    try {
      await _background.start();
    } catch (_) {
      throw const DownloadServiceException('common.couldNotStartDownload');
    }
    if (_backgroundExpired) {
      throw const DownloadServiceException('settings.resume');
    }
    _backgroundReady = true;
  }

  final DownloadCore core;
  final Duration pollInterval;
  void Function(DownloadStatus)? onFinished;
  static Future<DownloadService> create({void Function(DownloadStatus)? onFinished}) async {
    final service = DownloadService(core: NativeDownloadCore(), onFinished: onFinished);
    await service.initialize();
    return service;
  }

  DownloadStatus? _status;
  DownloadStatus? get status => _status;
  DownloadPhase _phase = DownloadPhase.idle;
  /// How many links wait to be handed to the download.
  int get waiting => _waiting;
  int _waiting = 0;
  /// Saved settings or links this version cannot read: kept aside under this name, not deleted.
  String? damagedQueue;
  Object? _lastError;
  Object? get lastError => _lastError;
  String? get errorKey => _lastError == null
      ? null
      : _lastError is DownloadServiceException
      ? (_lastError as DownloadServiceException).messageKey
      : 'common.couldNotStartDownload';

  // the options: saved as they change
  DownloadRoute _route = DownloadRoute.auto;
  int _concurrency = 3, _intervalMs = 500;
  String? _folder;
  DownloadRoute get route => _route;
  set route(DownloadRoute value) => _settle(() => _route = value);
  int get concurrency => _concurrency;
  set concurrency(int value) => _settle(() => _concurrency = value);
  int get intervalMs => _intervalMs;
  set intervalMs(int value) => _settle(() => _intervalMs = value);
  String? get folder => _folder;
  set folder(String? value) => _settle(() => _folder = value);
  int _unsaved = 0;
  void _settle(void Function() change) {
    change();
    _notify();
    if (!_initialized || _disposed) return;
    _unsaved++;
    unawaited(
      _serial(() async {
        // (what the core answers must not undo a change made after this one)
        _unsaved--;
        await _ask({
          'do': 'options',
          'options': {'route': _route.wireValue, 'concurrency': _concurrency, 'intervalMs': _intervalMs, 'folder': _folder},
        });
      }).catchError((Object _) {}),
    );
  }

  bool _initialized = false, _disposed = false, _pollQueued = false;
  Timer? _timer;
  bool get isPolling => _timer != null;
  Future<void> _tail = Future.value();
  StreamSubscription<ShareInboxEvent>? _shares;
  final _reported = <int>{};
  DownloadPhase get phase => _status?.running != true && _lastError != null ? DownloadPhase.failed : _phase;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void _ready() {
    if (_disposed) throw StateError('downloads.disposed');
    if (!_initialized) throw StateError('downloads.notInitialized');
  }

  Future<void> _serial(Future<void> Function() action) {
    final next = _tail.then((_) async {
      if (_disposed) throw StateError('downloads.disposed');
      try {
        _lastError = null;
        await action();
        _notify();
      } catch (error) {
        _lastError = error;
        _notify();
        rethrow;
      }
    });
    _tail = next.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return next;
  }

  Future<void> initialize() => _serial(() async {
    if (_initialized) return;
    await _refresh();
    _initialized = true;
    // a damaged file does not keep the library from opening: it is kept, and the page says so
    if (damagedQueue != null) _lastError = const DownloadServiceException('common.couldNotStartDownload');
  });

  void _take(Map<String, dynamic> v) {
    if (_unsaved == 0) {
      _route = DownloadRoute.values.firstWhere((r) => r.wireValue == v['route'], orElse: () => DownloadRoute.auto);
      _concurrency = (v['concurrency'] as num).toInt();
      _intervalMs = (v['intervalMs'] as num).toInt();
      _folder = v['folder'] as String?;
    }
    _waiting = (v['queue'] as List).length;
    _phase = DownloadPhase.values.byName(v['phase'] as String);
    damagedQueue = v['damaged'] as String?;
    _status = DownloadStatus.fromJson(v['status'] as Map<String, dynamic>);
  }

  Future<void> _ask(Map<String, Object?> what) async {
    try {
      _take(await core.ask(what));
    } on CoreError catch (e) {
      throw switch (e.message) {
        'downloads.unrecognized' => const DownloadServiceException('settings.links.unrecognized'),
        'downloads.resumeFirst' => const DownloadServiceException('settings.resume'),
        _ => e,
      };
    }
  }

  Future<void> enqueueLinks(List<String> links) => _serial(() async {
    _ready();
    try {
      await _ask({'do': 'add', 'links': links});
    } finally {
      await _refresh();
    }
  });
  /// Links pasted by hand: queued, then the download goes.
  Future<void> startLinks(List<String> links) async {
    await enqueueLinks(links);
    await start();
  }

  Future<void> importBookmarks(String path) => _serial(() async {
    _ready();
    try {
      await _ask({'do': 'bookmarks', 'path': path});
    } finally {
      await _refresh();
    }
  });

  /// The cookies and the background work come first: the core starts at once.
  Future<void> _go(String step) => _serial(() async {
    _ready();
    if (step == 'start' && _waiting == 0 && _phase == DownloadPhase.paused) {
      throw const DownloadServiceException('settings.resume');
    }
    await core.applyCookies(_route);
    _backgroundExpired = false;
    await _ensureBackground();
    try {
      await _ask({'do': step});
    } finally {
      await _refresh();
    }
  });
  Future<void> start() => _go('start');
  Future<void> resume() => _go('resume');
  Future<void> _halt(String step) => _serial(() async {
    _ready();
    await _ask({'do': step});
    await _refresh();
  });
  Future<void> pause() => _halt('pause');
  /// The data folder is about to move: what runs stops, and goes on from the new place.
  Future<void> pauseForMove() => _halt('hold');
  /// 清除所有数据: nothing left to send, the record of accepted shares gone.
  Future<void> discardAll() => _halt('discard');
  /// Also drops the links not handed over yet.
  Future<void> cancel() => _halt('cancel');

  Future<void> poll() => _serial(() async {
    _ready();
    await _refresh();
  });
  Future<void> _refresh() async {
    _take(await core.view());
    if (_status?.running == true) {
      _timer ??= Timer.periodic(pollInterval, (_) {
        if (_pollQueued || _disposed) return;
        _pollQueued = true;
        unawaited(
          poll()
              .catchError((Object _) {})
              .whenComplete(() => _pollQueued = false),
        );
      });
      if (!_backgroundExpired) {
        await _ensureBackground();
        await _background.update(_status!);
      }
    } else {
      _timer?.cancel();
      _timer = null;
      if (_backgroundReady) {
        await _background.stop();
        _backgroundReady = false;
      }
    }
    final current = _status;
    if (current != null &&
        !current.running &&
        current.total > 0 &&
        current.generation > 0 &&
        [
          'succeeded',
          'partial',
          'failed',
          'cancelled',
        ].contains(current.outcome) &&
        _reported.add(current.generation)) {
      onFinished?.call(current);
    }
    _notify();
  }

  Future<void> acceptSharedLinks(
    ShareLinksReady event, {
    required Future<void> Function(String) acknowledge,
  }) async {
    await _serial(() async {
      _ready();
      await _ask({'do': 'add', 'links': event.links, 'folder': event.folder, 'share': event.id});
    });
    await acknowledge(event.id); // only once the core has them in the library's file
  }

  Future<void> attachShareInbox(ShareInbox inbox) async {
    _ready();
    await _shares?.cancel();
    _shares = inbox.events.listen((event) {
      if (event is ShareLinksReady) {
        unawaited(
          acceptSharedLinks(
            event,
            acknowledge: inbox.acknowledgeLinks,
          ).catchError((Object error) {
            _lastError = error;
            _notify();
          }),
        );
      }
    });
  }

  Future<void> flush() async {
    await _tail;
  }

  Future<void> close() async {
    await _tail;
    await _background.stop();
    _backgroundReady = false;
    dispose();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _background.onTimeout = null;
    _background.dispose();
    _timer?.cancel();
    _timer = null;
    unawaited(_shares?.cancel());
    super.dispose();
  }
}
