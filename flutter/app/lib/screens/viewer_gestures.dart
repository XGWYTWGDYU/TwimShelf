// The drags that take the viewer's media along and close it.
part of 'viewer_page.dart';

/// What an interactive dismiss drag currently does to the viewer's media.
@immutable
class _Dismiss {
  const _Dismiss(this.offset, this.scale, this.progress);
  static const none = _Dismiss(Offset.zero, 1, 0);
  final Offset offset;
  final double scale;
  /// 0 (untouched) .. 1 (far enough that the background has gone).
  final double progress;
}

/// A drag that only starts where [allowStart] says (the screen's side edges, or anywhere) and
/// only claims the gesture once its movement satisfies [accepts] — with a slop smaller than the
/// pager's and the video page's own drags, so it wins against them in its direction while every
/// other direction is left to them.
class _DismissDrag extends PanGestureRecognizer {
  _DismissDrag({required this.allowStart, required this.accepts})
      : super(supportedDevices: const {PointerDeviceKind.touch, PointerDeviceKind.stylus, PointerDeviceKind.invertedStylus}) {
    dragStartBehavior = DragStartBehavior.down;
    minFlingDistance = 4.0;
    minFlingVelocity = 50.0;
  }

  bool Function(Offset globalStart) allowStart;
  bool Function(Offset globalStart, Offset moved) accepts;
  int? _pointer;
  bool _accepted = false;
  Offset _start = Offset.zero;
  Offset _moved = Offset.zero;

  @override
  bool isPointerAllowed(PointerEvent event) {
    if (_pointer != null) {
      return false;
    }
    return super.isPointerAllowed(event) && allowStart(event.position);
  }

  @override
  void handleNonAllowedPointer(PointerDownEvent event) {
    // Yield to a two-finger pinch before dismiss engages; ignore extra fingers once active.
    if (!_accepted) super.handleNonAllowedPointer(event);
  }

  @override
  void addAllowedPointer(PointerDownEvent event) {
    _pointer = event.pointer;
    _accepted = false;
    _start = event.position;
    _moved = Offset.zero;
    super.addAllowedPointer(event);
  }

  @override
  void acceptGesture(int pointer) {
    _accepted = true;
    super.acceptGesture(pointer);
  }

  @override
  void handleEvent(PointerEvent event) {
    if (event is PointerMoveEvent && event.pointer == _pointer) {
      _moved = event.position - _start;
    }
    super.handleEvent(event);
  }

  @override
  bool hasSufficientGlobalDistanceToAccept(PointerDeviceKind pointerDeviceKind, double? deviceTouchSlop) =>
      !_accepted && accepts(_start, _moved);

  @override
  void didStopTrackingLastPointer(int pointer) {
    _pointer = null;
    _accepted = false;
    super.didStopTrackingLastPointer(pointer);
  }

  @override
  String get debugDescription => 'viewer dismiss drag';
}

/// The same drag from a side edge (its own type: one recognizer per type in a detector).
class _EdgeDismissDrag extends _DismissDrag {
  _EdgeDismissDrag({required super.allowStart, required super.accepts});

  @override
  String get debugDescription => 'viewer edge dismiss drag';
}
