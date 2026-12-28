import 'package:flutter/foundation.dart';
import 'package:tl_core/tl_core.dart';

/// The app's errors, in the core's diagnostics (kept on this device; the user exports them or not).
abstract final class Diagnostics {
  static int _written = 0;

  /// From now on every error nothing else catches is written down: in a build or layout of the
  /// interface, and in work nobody waits for. The app goes on, as it did.
  static void watch() {
    final shown = FlutterError.onError;
    FlutterError.onError = (d) {
      shown?.call(d);
      if (!d.silent) error('ui', d.exception, d.stack);
    };
    final before = PlatformDispatcher.instance.onError;
    PlatformDispatcher.instance.onError = (e, s) {
      error('async', e, s);
      if (before?.call(e, s) != true) debugPrint('$e\n$s');
      return true;
    };
  }

  static void info(String area, String message) => _write('info', area, message);

  static void error(String area, Object e, [StackTrace? stack]) {
    // an error on every frame must not push everything else out of the log
    if (++_written > 200) return;
    final top = stack == null ? '' : '\n${stack.toString().split('\n').take(12).join('\n')}';
    _write('error', area, '${e.runtimeType}: $e$top');
  }

  static void _write(String level, String area, String message) {
    try {
      Core.record(level, area, message);
    } catch (e) {
      debugPrint('diagnostics: $e');
    }
  }
}
