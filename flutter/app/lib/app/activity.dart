import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:tl_core/tl_core.dart';

import '../ai/local_models.dart';
import '../l10n/l10n.dart';
import 'library.dart';
import '../services/format.dart';

/// What the progress card is about (as the native apps' `Activity.Kind`).
enum ActivityKind { download, model, tagging, sync, importing }

/// One running task the panel shows (the native apps' `Activity`).
@immutable
class Activity {
  const Activity({required this.kind, required this.title, required this.detail, this.progress, this.previewPath, this.previewIsVideo = false});
  final ActivityKind kind;
  final String title;
  final String detail;
  /// 0…1, or null while it cannot be told.
  final double? progress;
  /// The item being worked on (a photo or video of the library), for the card's picture.
  final String? previewPath;
  final bool previewIsVideo;

  /// A card of the core (core/src/activity.rs: when it comes and goes, how far it is, how it ended)
  /// in the app's words.
  factory Activity.fromCore(Map<String, dynamic> c) {
    final kind = ActivityKind.values.byName(c['kind'] as String);
    final state = c['state'] as String;
    final running = state == 'running';
    int n(String key) => (c[key] as num? ?? 0).toInt();
    String title, detail;
    switch (kind) {
      case ActivityKind.download:
        final (done, skipped, failed, total, active) = (n('done'), n('skipped'), n('failed'), n('total'), n('active'));
        title = L('activity.downloadingPosts');
        detail = running
            ? '${done + skipped + failed} / $total'
                '${failed > 0 ? L('settings.failedSuffix', [failed]) : ''}'
                '${active == 0 ? '' : L('activity.activeSuffix', [active])}'
            : L('activity.downloadSummary', [done, skipped, failed, total]);
      case ActivityKind.model:
        title = L('activity.downloadingModel', [(c['repo'] as String).split('/').last]);
        detail = c['error'] as String? ?? '${formatBytes(n('done_bytes'))} / ${formatBytes(n('total_bytes'))}';
      case ActivityKind.tagging:
        title = c['title'] as String;
        detail = '${n('done')} / ${n('total')}';
      case ActivityKind.importing:
        final (folders, all, files, issues) = (n('folders_done'), n('folders_total'), n('files_done'), n('issues'));
        title = c['waiting'] == true ? L('activity.importWaiting') : L('activity.importing');
        detail = running
            ? L('activity.importProgress', [folders, all, files]) + (issues > 0 ? L('activity.importIssues', [issues]) : '')
            : L('activity.importSummary', [folders, all, files, issues]);
      case ActivityKind.sync:
        final receiving = c['receiving'] as Map<String, dynamic>?;
        if (running) {
          (title, detail) = (receiving == null ? L('activity.syncing') : L('activity.receiving'), receiving == null ? L('activity.syncDetail') : _received(receiving));
        } else {
          // no overall success signal for a sync session: the state, without claiming every
          // device or file has arrived
          (title, detail) = (_syncState(trouble: c['trouble'] as bool, last: n('last_sync')), L('activity.syncSeePage'));
        }
    }
    if (!running && kind != ActivityKind.sync) {
      final ended = switch (state) {
        'succeeded' => L('activity.done'),
        'partial' => L('activity.partial'),
        'failed' => L('activity.failed'),
        'cancelled' => L('models.cancelled'),
        'paused' => L('activity.paused'),
        _ => L('activity.stopped'),
      };
      title = '$ended · ${title.replaceAll(L('activity.running'), '')}';
    }
    return Activity(
      kind: kind,
      title: title,
      detail: detail,
      progress: (c['progress'] as num?)?.toDouble(),
      previewPath: c['preview'] as String?,
      previewIsVideo: c['preview_is_video'] as bool,
    );
  }

  static String _syncState({required bool trouble, required int last}) {
    if (trouble) return L('sync.state.failed');
    if (last == 0) return L('sync.state.waiting');
    final t = DateTime.fromMillisecondsSinceEpoch(last * 1000);
    return '${L('sync.state.lastOK')}${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
  }

  static String _received(Map<String, dynamic> r) {
    int n(String key) => (r[key] as num).toInt();
    return [
      L('activity.filesLeft', [n('left')]),
      if (n('total_bytes') > 0) ...[
        ' · ${formatBytes(n('left_bytes'))}',
        L('activity.received', [n('received'), n('total'), formatBytes(n('bytes')), formatBytes(n('total_bytes'))]),
      ] else
        L('activity.receivedShort', [n('received'), n('total'), formatBytes(n('bytes'))]),
      if (r['current_percent'] != null) L('activity.currentFile', [n('current_percent')]),
    ].join();
  }

  @override
  bool operator ==(Object other) =>
      other is Activity && other.kind == kind && other.title == title && other.detail == detail && other.progress == progress &&
      other.previewPath == previewPath && other.previewIsVideo == previewIsVideo;

  @override
  int get hashCode => Object.hash(kind, title, detail, progress, previewPath, previewIsVideo);
}

/// What runs in the background, for the floating progress panel on every page and the settings'
/// sync card: the core's cards, asked for off the UI thread, twice a second while there are any,
/// and at once when something of it starts or changes.
class ActivityCenter extends ChangeNotifier {
  ActivityCenter(this.library) {
    library.downloads.addListener(_refresh);
    library.tagger.addListener(_refresh);
    library.sync.addListener(_refresh);
    LocalModels.instance.addListener(_refresh);
    unawaited(_refresh());
  }

  final LibraryModel library;
  Timer? _next;
  bool _asking = false, _again = false, _disposed = false;

  List<Activity> get activities => _shown;
  List<Activity> _shown = const [];

  Future<void> _refresh() async {
    if (_asking) {
      _again = true;
      return;
    }
    _asking = true;
    _next?.cancel();
    try {
      do {
        _again = false;
        final cards = await coreRunAsync(Core.activity);
        if (_disposed) return;
        final now = [for (final c in cards) Activity.fromCore(c)];
        if (!listEquals(now, _shown)) {
          _shown = now;
          notifyListeners();
        }
      } while (_again);
    } catch (_) {
      // a core call that failed: nothing to show for it this time
    } finally {
      _asking = false;
      if (!_disposed) _next = Timer(Duration(milliseconds: _shown.isEmpty ? 1000 : 500), _refresh);
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _next?.cancel();
    library.downloads.removeListener(_refresh);
    library.tagger.removeListener(_refresh);
    library.sync.removeListener(_refresh);
    LocalModels.instance.removeListener(_refresh);
    super.dispose();
  }
}

/// Pages that fill the window (the media viewer) count themselves here: the progress panel
/// steps aside while one is open.
final immersivePages = ValueNotifier<int>(0);
