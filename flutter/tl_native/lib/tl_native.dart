import 'dart:io';
import 'dart:ui' show Rect;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Native helpers (iOS, iPadOS, Android). Every call returns null/false where the
/// platform has none, so callers keep their portable fallback.
class TlNative {
  TlNative._();
  static const _channel = MethodChannel('tl/native');

  static void Function(List<String>)? _dropped;
  static void Function(int batch)? _dragBegan;
  static Future<String?> Function(int batch, int index)? _dragFile;

  static Future<Object?> _called(MethodCall call) async {
    switch (call.method) {
      case 'dropped':
        _dropped?.call((call.arguments as List).cast<String>());
      case 'dragBegan':
        _dragBegan?.call(call.arguments as int);
      case 'dragFile':
        final [batch, index] = (call.arguments as List).cast<int>();
        return _dragFile?.call(batch, index);
    }
    return null;
  }

  /// Files dropped on the window (iOS): copies in the app's temporary folder.
  static set onDropped(void Function(List<String>)? f) {
    _dropped = f;
    _channel.setMethodCallHandler(_called);
  }

  /// iOS: [began]: the batch made ready has been lifted and moved. [file]: the path of one of its
  /// files is wanted, after the drop (null: it cannot be had).
  static void onDrag({required void Function(int batch) began, required Future<String?> Function(int batch, int index) file}) {
    _dragBegan = began;
    _dragFile = file;
    _channel.setMethodCallHandler(_called);
  }

  /// iOS: what a touch held inside [at] (window points) lifts from now on: files of these names,
  /// drawn as [pixels] (RGBA). No names: nothing.
  static Future<void> dragReady(int batch, List<String> names, Rect at, List<int>? pixels, int width, int height) async {
    try {
      await _channel.invokeMethod<void>('dragReady', {
        'batch': batch, 'names': names, 'at': [at.left, at.top, at.width, at.height], 'pixels': pixels, 'width': width, 'height': height,
      });
    } on MissingPluginException {
      return;
    }
  }

  /// Android: drags the files out from under the finger, drawn as [pixels] (RGBA).
  static Future<bool> dragStart(List<String> paths, List<int> pixels, int width, int height) async {
    try {
      return await _channel.invokeMethod<bool>('dragStart', {'paths': paths, 'pixels': pixels, 'width': width, 'height': height}) ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// (The Mac too: the unit tests run there, on its AVFoundation.)
  static bool get hasPosters => Platform.isIOS || Platform.isAndroid || Platform.isMacOS;

  /// Square JPEG posters of the video at [at], one per side in [sides], written to [out] with
  /// `{side}` replaced by the side. The frame is decoded once, by the system's decoder.
  static Future<bool> posterFrame(String path, {required List<int> sides, required String out, bool whole = false, Duration at = const Duration(milliseconds: 500)}) async {
    if (!hasPosters) return false;
    try {
      return await _channel.invokeMethod<bool>('posterFrame', {'path': path, 'sides': sides, 'out': out, 'whole': whole, 'atMs': at.inMilliseconds}) ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// Where the app itself is installed (iOS: the bundle; Android: the APKs); empty where
  /// the platform has no such call (the caller uses the executable's folder).
  static Future<List<String>> appPaths() async {
    if (!hasPosters) return const [];
    try {
      return (await _channel.invokeListMethod<String>('appPaths')) ?? const [];
    } on MissingPluginException {
      return const [];
    } on PlatformException {
      return const [];
    }
  }

  /// iOS: the app's own folder for media dropped on its window, until it is imported.
  static Future<String?> sharesRoot() async {
    return _channel.invokeMethod<String>('sharesRoot');
  }

  /// Android: the folder an update's APK must be downloaded into (the installer reads it there).
  static Future<String?> updatesDir() async {
    if (!Platform.isAndroid) return null;
    try {
      return await _channel.invokeMethod<String>('updatesDir');
    } on PlatformException {
      return null;
    }
  }

  /// Android: hands the APK to the system's installer. False when the app may not install
  /// packages yet; the system's page for allowing it was opened instead, if [ask].
  static Future<bool> installApk(String path, {bool ask = true}) async {
    if (!Platform.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('installApk', {'path': path, 'ask': ask}) ?? false;
    } on PlatformException {
      return false;
    }
  }
}
