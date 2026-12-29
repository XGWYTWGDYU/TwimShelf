// The progress bar of the video page.
part of 'video_page.dart';

class _TopEdgeScrubBar extends StatefulWidget {
  const _TopEdgeScrubBar({
    required this.value,
    required this.enabled,
    required this.onStart,
    required this.onChanged,
    required this.onEnd,
    this.trackCenterY,
    this.onTouch,
  });
  final double value;
  final ValueChanged<bool>? onTouch;
  final bool enabled;
  final VoidCallback onStart;
  final ValueChanged<double> onChanged;
  final ValueChanged<double> onEnd;
  final double? trackCenterY;

  @override
  State<_TopEdgeScrubBar> createState() => _TopEdgeScrubBarState();
}

class _TopEdgeScrubBarState extends State<_TopEdgeScrubBar> {
  bool _dragging = false;
  double _last = 0;

  double _frac(BuildContext context, double dx) {
    final box = context.findRenderObject() as RenderBox?;
    final w = box?.size.width ?? 0;
    return w > 0 ? (dx / w).clamp(0.0, 1.0) : 0.0;
  }

  void _begin(double dx) {
    if (!widget.enabled) return;
    setState(() => _dragging = true);
    widget.onStart();
    _last = _frac(context, dx);
    widget.onChanged(_last);
  }

  void _update(double dx) {
    if (!widget.enabled || !_dragging) return;
    _last = _frac(context, dx);
    widget.onChanged(_last);
  }

  void _finish(double? dx) {
    if (!_dragging) return;
    if (dx != null) {
      _last = _frac(context, dx);
      widget.onChanged(_last);
    }
    setState(() => _dragging = false);
    widget.onEnd(_last);
  }

  @override
  Widget build(BuildContext context) {
    // Immediate zero-slop capture on touch-down (mirroring native iOS IOSTopEdgeScrubBar's
    // UIControl tracking): wins the gesture arena before PageView or dismiss-drag can steal it,
    // and continues tracking even if the finger drifts vertically while scrubbing.
    return Listener(
      onPointerDown: (_) => widget.onTouch?.call(true),
      onPointerUp: (_) => widget.onTouch?.call(false),
      onPointerCancel: (_) => widget.onTouch?.call(false),
      child: RawGestureDetector(
        behavior: HitTestBehavior.opaque,
        gestures: {
          _ImmediateScrubRecognizer: GestureRecognizerFactoryWithHandlers<_ImmediateScrubRecognizer>(
            () => _ImmediateScrubRecognizer(),
            (r) {
              r.onDown = _begin;
              r.onMove = _update;
              r.onUp = _finish;
              r.onCancel = () => _finish(null);
            },
          ),
        },
        child: CustomPaint(
          painter: _TopEdgeScrubPainter(value: widget.value, dragging: _dragging, trackCenterY: widget.trackCenterY),
        ),
      ),
    );
  }
}

/// Claims the pointer on down with zero touch slop (like iOS `UIControl.beginTracking`), so a tap
/// or drag on the thin scrub bar is never lost to the surrounding pager or dismiss-drag.
class _ImmediateScrubRecognizer extends OneSequenceGestureRecognizer {
  void Function(double dx)? onDown;
  void Function(double dx)? onMove;
  void Function(double dx)? onUp;
  VoidCallback? onCancel;

  int? _pointer;

  @override
  String get debugDescription => 'immediate scrub';

  @override
  void addAllowedPointer(PointerDownEvent event) {
    if (_pointer != null) return;
    _pointer = event.pointer;
    startTrackingPointer(event.pointer, event.transform);
    resolve(GestureDisposition.accepted);
    onDown?.call(event.localPosition.dx);
  }

  @override
  void handleEvent(PointerEvent event) {
    if (event.pointer != _pointer) return;
    if (event is PointerMoveEvent) {
      onMove?.call(event.localPosition.dx);
    } else if (event is PointerUpEvent) {
      _pointer = null;
      stopTrackingPointer(event.pointer);
      onUp?.call(event.localPosition.dx);
    } else if (event is PointerCancelEvent) {
      _pointer = null;
      stopTrackingPointer(event.pointer);
      onCancel?.call();
    }
  }

  @override
  void didStopTrackingLastPointer(int pointer) {
    _pointer = null;
  }
}

class _TopEdgeScrubPainter extends CustomPainter {
  const _TopEdgeScrubPainter({required this.value, required this.dragging, this.trackCenterY});
  final double value;
  final bool dragging;
  final double? trackCenterY;

  @override
  void paint(Canvas canvas, Size size) {
    final trackH = dragging ? 11.0 : 2.5;
    final radius = Radius.circular(dragging ? trackH / 2 : 0);
    final centerY = trackCenterY ?? (size.height / 2);
    final top = centerY - trackH / 2;
    final fillW = (size.width * value).clamp(0.0, size.width);
    canvas.drawRRect(
      RRect.fromRectAndRadius(Rect.fromLTWH(0, top, size.width, trackH), radius),
      Paint()..color = Colors.white.withValues(alpha: 0.28),
    );
    if (fillW > 0) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(Rect.fromLTWH(0, top, fillW, trackH), radius),
        Paint()..color = Colors.white,
      );
    }
  }

  @override
  bool shouldRepaint(_TopEdgeScrubPainter old) =>
      old.value != value || old.dragging != dragging || old.trackCenterY != trackCenterY;
}
