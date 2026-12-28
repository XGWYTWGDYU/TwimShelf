import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:tl_core/tl_core.dart';

import '../l10n/l10n.dart';
import '../platform/video.dart';

enum EnsureOutcomeKind { done, unavailable, cancelled, failed }

class EnsureOutcome {
  const EnsureOutcome(this.kind, {this.path, this.error});
  final EnsureOutcomeKind kind;
  final String? path;
  final String? error;
}

class OffloadSupport {
  // decimal GB, as systems show disk sizes (shown as 5 GB, not 5.37 GB)
  static const lowDiskPresets = [2000000000, 5000000000, 10000000000, 20000000000, 50000000000];
  static const targetPresets = [1000000000, 5000000000, 10000000000, 20000000000, 50000000000, 100000000000];

  /// Decimal units (1 GB = 10^9 bytes), as systems show disk sizes.
  static String formatBytes(int bytes) {
    if (bytes < 1000) return '$bytes B';
    const units = ['KB', 'MB', 'GB', 'TB'];
    var v = bytes / 1000;
    var i = 0;
    while (v >= 1000 && i < units.length - 1) {
      v /= 1000;
      i++;
    }
    return '${v >= 10 ? v.toStringAsFixed(0) : v.toStringAsFixed(1)} ${units[i]}';
  }

  static OffloadStatus? status() {
    try {
      return Core.offloadStatus();
    } catch (_) {
      return null;
    }
  }

  /// Too few devices keeping every original were seen in the last 10 days: nothing more is
  /// removed here (the core asks for 2 such apps or a server), and what was removed is only on them.
  static String? fewFullWarning(OffloadStatus? st) {
    if (st == null || !st.offloading || st.fullServer || st.fullApps >= 2) return null;
    return L('offload.fewFull.warning', [st.fullApps]);
  }

  /// For the leave-account question: originals that are only on the account's other devices.
  /// The 局域网同步 row's detail: off, on, or what was saved (⚠︎ while too few devices keep every original).
  static String entryDetail() {
    OffloadStatus? st;
    try { st = Core.offloadStatus(); } on CoreError { st = null; }
    if (st == null || !st.offloading) return L('offload.status.off');
    final text = st.offloaded > 0 ? formatBytes(st.offloadedBytes) : L('offload.status.on');
    return fewFullWarning(st) != null ? '⚠︎ $text' : text;
  }

  static String? leaveWarning() {
    final st = status();
    if (st == null || st.offloaded == 0) return null;
    return L('offload.leave.warning', [st.offloaded, formatBytes(st.offloadedBytes)]);
  }

  /// Optimize Storage is reached from 局域网同步; outside an account only while it matters
  /// (switched on, or originals still elsewhere).
  static bool get mattersOutsideAccount {
    final st = status();
    return st != null && (st.offloading || st.offloaded > 0);
  }

  static String roleText(PeerInfo p) {
    if (p.server) return L('offload.role.server');
    if (p.keeps_originals == true) return L('offload.role.full');
    if (p.keeps_originals == false) return L('offload.role.offloading');
    return L('offload.role.old');
  }

  static ({String title, String message})? refusalMessage(OffloadSwitchResult res) {
    if (res.didSwitch) return null;
    switch (res.reason) {
      case 'not_enough_full_devices':
        return (title: L('offload.cannotEnable.title'), message: L('offload.cannotEnable.devices', [res.fullApps ?? 0]));
      case 'would_not_fit':
        return (
          title: L('offload.cannotDisable.title'),
          message: L('offload.cannotDisable.space', [formatBytes(res.needed ?? 0), formatBytes(res.free ?? 0)])
        );
      default:
        return null;
    }
  }

  static bool _postersRunning = false;

  /// While this device removes originals: a poster for every video here that has none (the core
  /// makes photos' previews itself, but a video's frame needs the app's decoder, and a video
  /// without its poster is never removed). Returns how many were made; safe to call often.
  static Future<int> ensureVideoPosters(String libraryDir, String cacheDir) async {
    if (_postersRunning || status()?.offloading != true) return 0;
    _postersRunning = true;
    var made = 0;
    try {
      final items = await coreRunAsync(() => Core.feed(FeedRequest()));
      for (final item in items) {
        if (item.kind != MediaKind.video || item.offloaded || item.media_id.length < 2) continue;
        final poster = File('$libraryDir/previews/${item.media_id.substring(0, 2)}/${item.media_id}.poster.jpg');
        if (poster.existsSync() && poster.lengthSync() > 0) continue;
        if (!File(item.path).existsSync()) continue;
        final frame = await videoCardPoster(item, 1280, cacheDir);
        if (frame == null) continue;
        try {
          await coreRunAsync(() => Core.storePoster(item.media_id, frame));
          made++;
        } catch (_) {}
      }
    } catch (_) {
    } finally {
      _postersRunning = false;
    }
    return made;
  }

  /// Resolves the best path to display a media (original if present, else preview).
  static MediaViewPath? viewPath(String mediaId) {
    try {
      return Core.mediaViewPath(mediaId);
    } catch (_) {
      return null;
    }
  }

  /// Why a backup is not possible here now (null: it is): offloading, or originals still coming
  /// back after switching off. A backup holds every original.
  static String? backupBlocked() {
    final st = status();
    if (st == null) return null;
    if (st.offloading) return L('settings.backup.offloading');
    if (st.away > 0) return L('settings.backup.comingBack', [st.away]);
    return null;
  }

  /// Before an export of [ids]: originals on the account's other devices are fetched first, when
  /// the person agrees. Returns what to call when the export is over (the originals are kept from
  /// being removed until then), or null: cancelled, or one could not be fetched (said so), and
  /// nothing is to be exported.
  static Future<void Function()?> fetchBeforeExport(BuildContext context, List<String> ids) async {
    List<String> away;
    try {
      away = await coreRunAsync(() => Core.originalsAway(ids));
    } catch (_) {
      away = const [];
    }
    if (away.isEmpty) return () {};
    if (!context.mounted) return null;
    final go = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(L('export.fetch.title')),
        content: Text(L('export.fetch.message', [away.length])),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c), child: Text(L('common.cancel'))),
          FilledButton(key: const ValueKey('exportFetch'), onPressed: () => Navigator.pop(c, true), child: Text(L('export.fetch.continue'))),
        ],
      ),
    );
    if (go != true || !context.mounted) return null;
    for (final id in ids) {
      Core.mediaHold(id, true);
    }
    void release() {
      for (final id in ids) {
        Core.mediaHold(id, false);
      }
    }
    final stop = ValueNotifier<bool>(false);
    final done = ValueNotifier<int>(0);
    final navigator = Navigator.of(context, rootNavigator: true);
    final route = DialogRoute<void>(
      context: context,
      barrierDismissible: false,
      builder: (c) => AlertDialog(
        title: Text(L('offload.fetching')),
        content: ValueListenableBuilder<int>(
          valueListenable: done,
          builder: (_, n, _) => Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(L('export.fetch.progress', [n, away.length])),
            const SizedBox(height: 12),
            LinearProgressIndicator(value: away.isEmpty ? null : n / away.length),
          ]),
        ),
        actions: [TextButton(onPressed: () => stop.value = true, child: Text(L('common.cancel')))],
      ),
    );
    unawaited(navigator.push(route));
    var failed = 0;
    for (final id in away) {
      if (stop.value) break;
      final r = await ensureOriginal(id, cancelled: stop);
      if (r.kind == EnsureOutcomeKind.cancelled && stop.value) break;
      if (r.kind != EnsureOutcomeKind.done) failed++;
      done.value++;
    }
    if (route.isActive) navigator.removeRoute(route);
    if (stop.value) {
      release();
      return null;
    }
    if (failed > 0) {
      release();
      if (context.mounted) {
        await showDialog<void>(
          context: context,
          builder: (c) => AlertDialog(
            title: Text(L('export.failed')),
            content: Text(L('export.fetch.failed', [failed])),
            actions: [TextButton(onPressed: () => Navigator.pop(c), child: Text(L('common.ok')))],
          ),
        );
      }
      return null;
    }
    return release;
  }

  /// Fetches a single original on demand with polling and cancellation.
  static Future<EnsureOutcome> ensureOriginal(
    String mediaId, {
    ValueNotifier<bool>? cancelled,
    void Function(MediaEnsureStatus)? onProgress,
  }) async {
    final existing = viewPath(mediaId);
    if (existing != null && existing.original && File(existing.path).existsSync()) {
      return EnsureOutcome(EnsureOutcomeKind.done, path: existing.path);
    }
    try {
      Core.mediaEnsure(mediaId);
    } catch (e) {
      return EnsureOutcome(EnsureOutcomeKind.failed, error: '$e');
    }
    while (cancelled?.value != true) {
      final vp = viewPath(mediaId);
      if (vp != null && vp.original && File(vp.path).existsSync()) {
        return EnsureOutcome(EnsureOutcomeKind.done, path: vp.path);
      }
      final st = Core.mediaEnsureStatus(mediaId);
      if (st != null) {
        onProgress?.call(st);
        if (st.state == 'done') {
          final doneVp = viewPath(mediaId);
          if (doneVp != null && doneVp.original) return EnsureOutcome(EnsureOutcomeKind.done, path: doneVp.path);
          return const EnsureOutcome(EnsureOutcomeKind.failed);
        }
        if (st.state == 'unavailable') return const EnsureOutcome(EnsureOutcomeKind.unavailable);
        if (st.state == 'cancelled') return const EnsureOutcome(EnsureOutcomeKind.cancelled);
        if (st.state == 'failed') return EnsureOutcome(EnsureOutcomeKind.failed, error: st.error);
      }
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }
    Core.mediaEnsureCancel(mediaId);
    return const EnsureOutcome(EnsureOutcomeKind.cancelled);
  }
}
