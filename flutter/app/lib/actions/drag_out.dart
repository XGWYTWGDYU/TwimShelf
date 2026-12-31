import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:tl_core/tl_core.dart';
import 'package:tl_native/tl_native.dart';

import '../l10n/l10n.dart';
import '../platform/os.dart';
import '../services/offload_support.dart';

/// Chosen media dragged out of a grid into another app, all of them at once.
///
/// iOS decides by itself when a touch lifts something and asks at once what it is, so a batch is
/// made [ready] when the finger comes down. Originals on other devices are fetched after the drop,
/// and when one cannot be had none is handed over. Android takes only files that are here.
class DragOut {
  DragOut._();
  static int _last = 0;
  static final _batches = <int, _Batch>{};

  /// A drag of this app's own is under way: what comes over its window is not something to import.
  static bool active = false;

  /// The finger is on one of [items], at [at] on the screen, drawn as [picture]. [onBegan]: they
  /// have been moved away.
  static Future<void> ready(BuildContext context, List<FeedItem> items, Rect at, ui.Image? picture, VoidCallback onBegan) async {
    if (!OS.isIOS || items.isEmpty) return;
    final id = ++_last, messenger = ScaffoldMessenger.maybeOf(context);
    // (a drop before this one may still be fetching)
    _batches[id] = _Batch(items, messenger, onBegan);
    _batches.removeWhere((k, b) => k < id && !b.taken);
    final pixels = await _rgba(picture);
    if (id != _last) return;
    TlNative.onDrag(began: (id) => _batches[id]?.begin(), file: (id, i) async => _batches[id]?.file(i));
    await TlNative.dragReady(id, [for (final i in items) _name(i)], at, pixels, picture?.width ?? 0, picture?.height ?? 0);
  }

  /// The finger is gone: nothing can be lifted any more.
  static void notReady() {
    if (!OS.isIOS) return;
    _last++;
    unawaited(TlNative.dragReady(0, const [], Rect.zero, null, 0, 0));
  }

  /// Android: the drag begins now, under the finger. False when it could not.
  static Future<bool> start(BuildContext context, List<FeedItem> items, ui.Image picture) async {
    if (!OS.isAndroid) return false;
    final paths = <String>[];
    for (final i in items) {
      final here = OffloadSupport.viewPath(i.media_id);
      if (here == null || !here.original) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(L('drag.away'))));
        return false;
      }
      paths.add(here.path);
    }
    final pixels = await _rgba(picture);
    active = true;
    final began = pixels != null && await TlNative.dragStart(paths, pixels, picture.width, picture.height);
    if (!began) return active = false;
    // (the system does not say here when it ends; the next touch comes after it)
    late final PointerRoute next;
    next = (e) {
      if (e is! PointerDownEvent) return;
      active = false;
      GestureBinding.instance.pointerRouter.removeGlobalRoute(next);
    };
    GestureBinding.instance.pointerRouter.addGlobalRoute(next);
    return true;
  }

  static String _name(FeedItem i) {
    final here = OffloadSupport.viewPath(i.media_id);
    return (here != null && here.original ? here.path : i.path).split('/').last;
  }

  static Future<List<int>?> _rgba(ui.Image? i) async => (await i?.toByteData())?.buffer.asUint8List();
}

class _Batch {
  _Batch(this.items, this.messenger, this.onBegan);
  final List<FeedItem> items;
  final ScaffoldMessengerState? messenger;
  final VoidCallback onBegan;
  bool taken = false;
  Future<List<String>?>? _files;

  void begin() {
    taken = true;
    onBegan();
  }

  Future<String?> file(int i) async => (await (_files ??= _gather()))?[i];

  Future<List<String>?> _gather() async {
    final paths = <String>[];
    var said = false;
    for (final item in items) {
      final here = OffloadSupport.viewPath(item.media_id);
      if (here != null && here.original) {
        paths.add(here.path);
        continue;
      }
      if (!said) messenger?.showSnackBar(SnackBar(content: Text(L('offload.share.fetching'))));
      said = true;
      final r = await OffloadSupport.ensureOriginal(item.media_id);
      if (r.kind != EnsureOutcomeKind.done || r.path == null) {
        messenger?.showSnackBar(SnackBar(content: Text(L('offload.share.unavailable'))));
        return null;
      }
      paths.add(r.path!);
    }
    return paths;
  }
}
