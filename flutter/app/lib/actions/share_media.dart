import 'dart:async';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';
import 'package:tl_core/tl_core.dart';

import '../l10n/l10n.dart';
import '../platform/apple_platform.dart';
import '../platform/os.dart';
import '../services/offload_support.dart';
import '../widgets/menus.dart';

const _channel = MethodChannel('org.twimshelf/share_inbox');

/// The share button of the viewers. iOS: the system's sheet, which holds both copying and the
/// other apps. Android: its sheet has no copying, so 拷贝 stands beside it.
Future<void> shareMedia(BuildContext context, String path, {Rect? anchor}) async {
  if (await ApplePlatform.instance.share([path])) return;
  if (!context.mounted) return;
  final copy = _Choice(const ValueKey('shareCopy'), Icons.copy, L('viewer.copy'), () => _copy(context, path));
  final choices = OS.isAndroid
      ? [copy, _Choice(const ValueKey('shareOthers'), Icons.ios_share, L('viewer.shareTo'), () => _others(path, anchor))]
      : [copy, _Choice(const ValueKey('shareCopyTo'), Icons.drive_file_move_outlined, L('viewer.copyTo'), () => _copyTo(context, path))];
  final chosen = await (OS.isAndroid
      ? showModalBottomSheet<_Choice>(
          context: context,
          builder: (c) => SafeArea(child: Column(mainAxisSize: MainAxisSize.min, children: [for (final o in choices) ListTile(key: o.key, leading: Icon(o.icon), title: Text(o.title), onTap: () => Navigator.pop(c, o))])),
        )
      : _menu(context, choices, anchor));
  chosen?.run();
}

/// 分享 of a grid: one media as in the viewers, several straight to the system's sheet. Originals
/// kept on other devices come back first; those that cannot are left out, and the message says so.
Future<void> shareItems(BuildContext context, List<FeedItem> items) async {
  final paths = <String>[];
  final away = <String>[];
  for (final i in items) {
    final here = OffloadSupport.viewPath(i.media_id);
    here != null && here.original ? paths.add(here.path) : away.add(i.media_id);
  }
  if (away.isNotEmpty) {
    final navigator = Navigator.of(context, rootNavigator: true);
    final stop = ValueNotifier(false);
    final done = ValueNotifier(0);
    final route = DialogRoute<void>(
      context: context,
      barrierDismissible: false,
      builder: (c) => AlertDialog(
        title: Text(L('offload.share.fetching')),
        content: ValueListenableBuilder(valueListenable: done, builder: (_, n, _) => Text('$n / ${away.length}')),
        actions: [TextButton(onPressed: () => Navigator.pop(c), child: Text(L('common.cancel')))],
      ),
    );
    unawaited(navigator.push(route).whenComplete(() => stop.value = true));
    var unavailable = 0;
    for (final id in away) {
      if (stop.value) return;
      final r = await OffloadSupport.ensureOriginal(id, cancelled: stop);
      if (stop.value) return;
      r.kind == EnsureOutcomeKind.done && r.path != null ? paths.add(r.path!) : unavailable++;
      done.value++;
    }
    if (route.isActive) navigator.removeRoute(route);
    if (!context.mounted) return;
    if (unavailable > 0) _toast(context, paths.isEmpty ? L('offload.share.unavailable') : L('offload.share.someUnavailable', [unavailable]));
  }
  if (paths.isEmpty || !context.mounted) return;
  if (paths.length == 1) return shareMedia(context, paths.single);
  if (await ApplePlatform.instance.share(paths)) return;
  try {
    await SharePlus.instance.share(ShareParams(files: [for (final p in paths) XFile(p)]));
  } catch (_) {}
}

Future<_Choice?> _menu(BuildContext context, List<_Choice> choices, Rect? anchor) {
  final screen = MediaQuery.sizeOf(context);
  final at = anchor ?? Rect.fromCenter(center: screen.center(Offset.zero), width: 1, height: 1);
  return showAppMenu<_Choice>(
    context: context,
    position: RelativeRect.fromLTRB(at.left, at.top - 112, screen.width - at.right, screen.height - at.top),
    items: [for (final o in choices) MenuEntry(key: o.key, value: o, child: Row(children: [Icon(o.icon, size: 20), const SizedBox(width: 12), Text(o.title)]))],
  );
}

class _Choice {
  const _Choice(this.key, this.icon, this.title, this.run);
  final Key key;
  final IconData icon;
  final String title;
  final VoidCallback run;
}

void _toast(BuildContext context, String text) {
  if (context.mounted) ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(text)));
}

Future<void> _copy(BuildContext context, String path) async {
  try {
    await _channel.invokeMethod<void>('copyFile', path);
    if (context.mounted && !OS.isAndroid) _toast(context, L('viewer.copied'));
  } catch (_) {
    if (context.mounted) _toast(context, L('viewer.copyFailed'));
  }
}

Future<void> _others(String path, Rect? anchor) async {
  try {
    await SharePlus.instance.share(ShareParams(files: [XFile(path)], sharePositionOrigin: anchor));
  } catch (_) {}
}

Future<void> _copyTo(BuildContext context, String path) async {
  final place = await getSaveLocation(suggestedName: path.split(RegExp(r'[/\\\\]')).last);
  if (place == null) return;
  try {
    await File(path).copy(place.path);
    if (context.mounted) _toast(context, L('viewer.copiedTo', [place.path]));
  } catch (_) {
    if (context.mounted) _toast(context, L('viewer.copyFailed'));
  }
}
