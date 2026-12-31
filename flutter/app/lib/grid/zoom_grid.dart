import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:tl_core/tl_core.dart';

import 'thumb_store.dart';
import 'zoom_engine.dart';

/// The zoomable photo grid: the engine (zoom_engine.dart) decides where every tile is in
/// every frame — resting rows, the pinch's layers, the settle — and this draws them.
///
/// * Scrolling is a real [Scrollable] over the content height, so each platform keeps its own
///   scrolling (touch, wheel, trackpad, keyboard, scrollbar); the engine is told the offset.
/// * Zooming: two fingers (raw pointers, alongside scrolling), a trackpad pinch, or Ctrl/⌘ +
///   wheel. While a zoom runs the scroll position is not used; when it ends the scroll view is
///   moved to where the engine came to rest.
/// * Frame sync: one [Ticker] callback per frame advances the zoom, asks the store for every
///   visible tile's image and repaints once; images arriving later repaint the next frame.
class ZoomGrid extends StatefulWidget {
  const ZoomGrid({
    super.key,
    required this.items,
    required this.store,
    this.onOpen,
    this.onUnfavorite,
    this.onLongPress,
    this.onSlide,
    this.onTouch,
    this.onDragOut,
    this.initialLevel = 2,
    this.padding = EdgeInsets.zero,
    this.selected,
    this.hiddenMediaId,
  });

  final List<FeedItem> items;
  final ThumbStore store;
  final void Function(int index)? onOpen;
  final void Function(int index)? onUnfavorite;
  final void Function(int index, Offset globalPosition)? onLongPress;
  /// While selecting: a finger slides sideways over the tiles, from the first to the one under it
  /// now (a vertical one scrolls).
  final void Function(int from, int to, {required bool begins})? onSlide;
  /// A finger comes down on a tile, or (null) all have gone.
  final void Function(int? index)? onTouch;
  /// A tile held is moved away.
  final void Function(int index)? onDragOut;
  /// The zoom level it opens at (0 is the densest).
  final int initialLevel;
  /// Room kept free at the top and bottom (bars over the grid); the grid scrolls under it.
  final EdgeInsets padding;
  /// Selection mode: the indices chosen (drawn with a check), or null when not selecting.
  final Set<int>? selected;
  /// Media currently flying in the viewer: its tile draws as a placeholder slot.
  final ValueListenable<String?>? hiddenMediaId;

  @override
  State<ZoomGrid> createState() => ZoomGridState();
}

class ZoomGridState extends State<ZoomGrid> with TickerProviderStateMixin {
  ZoomEngine? _engine;
  final _scroll = ScrollController();
  late final Ticker _ticker = createTicker(_onTick);
  final _repaint = ValueNotifier<int>(0);
  Size _size = Size.zero;
  double _scale = 1;
  bool _zooming = false;
  bool _settling = false;
  bool _syncingScroll = false;
  /// Moves on with every pinch or reconfiguration: a scroll sync scheduled before it is stale.
  int _syncGeneration = 0;

  // two-finger pinch from raw pointers
  final Map<int, Offset> _pointers = {};
  double _pinchStartDistance = 0;
  double _lastScale = 1;
  double _lastScaleTime = 0;
  double _scaleVelocity = 0;

  /// The resting layout (tests read the zoom level from it).
  @visibleForTesting
  GridRest? get rest => _engine?.rest;

  /// The item under a point of the resting grid (tests follow one through a zoom).
  @visibleForTesting
  int? indexAt(Offset p) => _indexAt(p);

  /// Global screen rect of the tile for [mediaId] if it is currently visible on screen.
  Rect? tileGlobalRect(String mediaId) {
    final e = _engine;
    final box = context.findRenderObject() as RenderBox?;
    if (e == null || box == null || !box.attached || !box.hasSize) return null;
    Rect? found;
    e.tiles((t) {
      if (found != null || t.index >= widget.items.length) return;
      if (widget.items[t.index].media_id == mediaId) {
        final topLeft = box.localToGlobal(Offset(t.x, t.y));
        found = Rect.fromLTWH(topLeft.dx, topLeft.dy, t.side, t.side);
      }
    });
    return found;
  }

  // ---------- the chosen media in one pile ----------

  late final AnimationController _pile = AnimationController(vsync: this, duration: const Duration(milliseconds: 260), reverseDuration: const Duration(milliseconds: 200));
  int? _pileAt;

  /// The chosen media on screen, in one pile at a tile of them with their number, as the native
  /// grid's under its menu; [scatter] sends them back. The tile's place on the screen.
  Rect? gather(int index) {
    final here = _tileLocalRect(index);
    final box = context.findRenderObject() as RenderBox?;
    if (here == null || box == null) return null;
    _pileAt = index;
    MediaQuery.disableAnimationsOf(context) ? _pile.value = 1 : _pile.forward(from: 0);
    return box.localToGlobal(here.topLeft) & here.size;
  }

  void scatter() {
    if (_pileAt == null) return;
    MediaQuery.disableAnimationsOf(context) ? _pile.value = 0 : _pile.reverse();
  }

  @visibleForTesting
  double get gathered => _pile.value;

  /// The picture drawn for a tile now.
  ui.Image? pictureOf(int index) => widget.store.image(widget.items[index].media_id, (_engine?.info.side ?? 0) * _scale, item: widget.items[index]);

  /// The tile as a drag shows it, with the number of them all.
  ui.Image? pilePicture(int index, int count, Color accent) {
    final img = pictureOf(index), side = (_engine?.info.side ?? 0).clamp(80.0, 160.0);
    if (img == null) return null;
    final recorder = ui.PictureRecorder(), room = 14.0, whole = side + room * 2;
    final canvas = Canvas(recorder, Offset.zero & Size.square(whole * _scale))..scale(_scale);
    final r = RRect.fromRectAndRadius(Rect.fromLTWH(room, room, side, side), const Radius.circular(8));
    canvas.save();
    canvas.clipRRect(r);
    canvas.drawImageRect(img, Rect.fromLTWH(0, 0, img.width.toDouble(), img.height.toDouble()), r.outerRect, Paint()..filterQuality = FilterQuality.medium);
    canvas.restore();
    if (count > 1) paintPileCount(canvas, r.outerRect.topRight, count, accent, 1);
    final picture = recorder.endRecording(), side0 = (whole * _scale).ceil();
    final out = picture.toImageSync(side0, side0);
    picture.dispose();
    return out;
  }

  double get _now => SchedulerBinding.instance.currentSystemFrameTimeStamp.inMicroseconds / 1e6;

  @override
  void initState() {
    super.initState();
    widget.store.addLoadedListener(_requestFrame);
    _scroll.addListener(_scrolled);
  }

  @override
  void didUpdateWidget(ZoomGrid oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.store != widget.store) {
      oldWidget.store.removeLoadedListener(_requestFrame);
      widget.store.addLoadedListener(_requestFrame);
    }
    if (oldWidget.items.length != widget.items.length) _configure();
    _requestFrame();
  }

  @override
  void dispose() {
    widget.store.removeLoadedListener(_requestFrame);
    _repaint.dispose();
    _pile.dispose();
    _ticker.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _configure() {
    if (_size.isEmpty) return;
    final e = _engine;
    final config = GridConfig(
      width: _size.width,
      height: _size.height,
      scale: _scale,
      insetTop: widget.padding.top,
      insetBottom: widget.padding.bottom,
      count: widget.items.length,
    );
    if (e == null) {
      _engine = ZoomEngine(config, level: widget.initialLevel);
    } else {
      e.configure(config);
      _zooming = false;
      _settling = false;
    }
    _syncScrollToEngine();
  }

  /// Hands the resting layout to the scroll view (after a zoom, a resize). The engine owns the
  /// offset throughout: the new content height is laid out first (a rebuild), and only then is
  /// the scroll view moved — clamped to its new extent, never the old one — and the engine told
  /// where it really is. Scroll notifications meanwhile are not the user's and are ignored.
  void _syncScrollToEngine() {
    final e = _engine;
    if (e == null) return;
    // a zoom that ends near the top drops its phase: the first row is never partly empty
    e.realignTop(1);
    final target = e.rest.offset;
    final generation = ++_syncGeneration;
    // from a layout (a resize) the build is already under way: no rebuild needed or allowed
    void change() {
      _zooming = false;
      _settling = false;
      _syncingScroll = true;
    }
    SchedulerBinding.instance.schedulerPhase == SchedulerPhase.persistentCallbacks ? change() : setState(change);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || generation != _syncGeneration || _zooming) return;
      if (_scroll.hasClients) {
        _scroll.jumpTo(target.clamp(0.0, _scroll.position.maxScrollExtent));
        e.offset = _scroll.offset;
      }
      setState(() => _syncingScroll = false);
      _requestFrame();
    });
  }

  void _scrolled() {
    final e = _engine;
    // Ignore notifications from the old layout until the handover completes.
    // A new pointer interrupts settling before its drag reaches this listener.
    if (e == null || _syncingScroll || _zooming) return;
    e.offset = _scroll.offset;
    // scrolling up to within three rows of the top drops a leftover phase (content changes)
    if (e.realignTop(3)) {
      setState(() {});
      return _syncScrollToEngine();
    }
    _requestFrame();
  }

  void _requestFrame() {
    if (mounted && !_ticker.isActive) _ticker.start();
  }

  void _onTick(Duration _) {
    final e = _engine;
    if (e == null) return _ticker.stop();
    _advanceStep(e);
    if (_zooming && e.tick(_now) == true) _syncScrollToEngine();
    _repaint.value++;
    // keep ticking while something moves; stop otherwise (an image arriving restarts it)
    if (!_zooming) _ticker.stop();
  }

  // ---------- zoom input ----------

  /// [fingers]: real fingers, whose jitter the engine smooths; a button's step goes exactly.
  void _beginPinch(Offset focal, {bool fingers = true}) {
    final e = _engine;
    if (e == null || widget.items.isEmpty) return;
    // The scroll view only has the engine's offset at rest. While a zoom still runs (a settle
    // taken over) and between a zoom's end and its handover (the scroll view is moved a frame
    // later) it is still where the last zoom began, in that zoom's layout: reading it then would
    // throw the grid back there — after a zoom in, most of the way to the top.
    final scrollIsCurrent = !_zooming && !_syncingScroll;
    // the engine takes the offset: any fling or bounce stops where it is, a pending handover is
    // void, and the scroll view holds still (its physics) until the zoom has been handed back
    _syncGeneration++;
    if (_scroll.hasClients) {
      _scroll.jumpTo(_scroll.offset.clamp(0.0, _scroll.position.maxScrollExtent));
      if (scrollIsCurrent) e.offset = _scroll.offset;
    }
    e.smooths = fingers;
    e.beginPinch(focal.dx, focal.dy, _now);
    setState(() {
      _zooming = true;
      _settling = false;
      _syncingScroll = false;
    });
    _lastScale = 1;
    _scaleVelocity = 0;
    _lastScaleTime = _now;
    _requestFrame();
  }

  void _pinch(double scale, Offset focal) {
    final e = _engine;
    if (e == null || !_zooming) return;
    final t = _now;
    final dt = t - _lastScaleTime;
    if (dt > 0) _scaleVelocity = 0.7 * _scaleVelocity + 0.3 * (scale - _lastScale) / dt;
    _lastScale = scale;
    _lastScaleTime = t;
    e.pinchChanged(scale, focal.dx, focal.dy);
    _requestFrame();
  }

  void _endPinch() {
    _engine?.release(_scaleVelocity, _lastScale);
    setState(() => _settling = true);
    _requestFrame();
  }

  void _interruptSettle() {
    if (!_settling) return;
    _engine?.finishNow();
    _syncScrollToEngine();
  }

  void _pointerDown(PointerDownEvent ev) {
    _endStepNow();
    // A finger of the pinch stayed down and the other is back: the pinch goes on from where the
    // settle is (the engine keeps the picture still). Any other touch ends the settle, to scroll.
    if (!(_settling && _pointers.length == 1)) _interruptSettle();
    _pointers[ev.pointer] = ev.localPosition;
    if (_pointers.length == 1) widget.onTouch?.call(_indexAt(ev.localPosition));
    if (_pointers.length == 2) {
      final p = _pointers.values.toList();
      _pinchStartDistance = (p[0] - p[1]).distance;
      _beginPinch((p[0] + p[1]) / 2);
    }
  }

  void _pointerMove(PointerMoveEvent ev) {
    if (!_pointers.containsKey(ev.pointer)) return;
    _pointers[ev.pointer] = ev.localPosition;
    if (_pointers.length >= 2 && _pinchStartDistance > 0) {
      final p = _pointers.values.take(2).toList();
      _pinch((p[0] - p[1]).distance / _pinchStartDistance, (p[0] + p[1]) / 2);
    }
  }

  void _pointerUp(PointerEvent ev) {
    final wasPinching = _pointers.length >= 2;
    _pointers.remove(ev.pointer);
    if (_pointers.isEmpty) widget.onTouch?.call(null);
    if (wasPinching && _pointers.length < 2) {
      _pinchStartDistance = 0;
      _endPinch();
    }
  }

  // trackpad pinch (an iPad's trackpad)
  void _panZoomStart(PointerPanZoomStartEvent ev) {
    _endStepNow();
    _interruptSettle();
  }

  void _panZoomUpdate(PointerPanZoomUpdateEvent ev) {
    if (!_zooming && (ev.scale - 1).abs() > 0.02) _beginPinch(ev.localPosition);
    if (_zooming) _pinch(ev.scale, ev.localPosition);
  }

  void _panZoomEnd(PointerPanZoomEndEvent ev) {
    if (_zooming && _pinchStartDistance == 0) _endPinch();
  }

  bool _overCell = false;

  /// One zoom step (the page's buttons, ⌘+ / ⌘−, Ctrl + wheel): -1 fewer columns. As a short
  /// pinch that lands exactly on the next level's side.
  void step(int d, {Offset? focal}) {
    final e = _engine;
    final box = context.findRenderObject() as RenderBox?;
    if (e == null || box == null || _zooming) return;
    final from = e.rest.level;
    final to = from - d;
    if (to < 0 || to >= e.cfg.levels) return;
    final mid = focal ?? box.size.center(Offset.zero);
    _beginPinch(mid, fingers: false);
    _stepZoom = (ratio: e.cfg.side(to) / e.cfg.side(from), start: _now, focal: mid);
  }

  ({double ratio, double start, Offset focal})? _stepZoom;
  static const _stepSeconds = 0.3;

  void _advanceStep(ZoomEngine e) {
    final s = _stepZoom;
    if (s == null) return;
    final t = ((_now - s.start) / _stepSeconds).clamp(0.0, 1.0);
    final eased = 1 - math.pow(1 - t, 3).toDouble();
    final scale = math.pow(s.ratio, eased).toDouble();
    e.pinchChanged(scale, s.focal.dx, s.focal.dy);
    if (t >= 1) {
      // a slow machine may jump here in one frame: this tick is what takes the threshold
      e.tick(_now);
      _stepZoom = null;
      _lastScale = scale;
      _scaleVelocity = 0;
      _endPinch();
    }
  }

  /// A finger arrives during a step: it goes where it was heading, at once.
  void _endStepNow() {
    final e = _engine, s = _stepZoom;
    if (e == null || s == null) return;
    _stepZoom = null;
    e.pinchChanged(s.ratio, s.focal.dx, s.focal.dy);
    e.tick(_now);
    _lastScale = s.ratio;
    _scaleVelocity = 0;
    _endPinch();
  }

  // Ctrl/⌘ + wheel: one step per notch run (a new step once the last one has come to rest)
  void _signal(PointerSignalEvent ev) {
    if (ev is! PointerScrollEvent) return;
    final keys = HardwareKeyboard.instance;
    if (!(keys.isControlPressed || keys.isMetaPressed)) {
      _interruptSettle();
      return;
    }
    GestureBinding.instance.pointerSignalResolver.register(ev, (_) {
      if (ev.scrollDelta.dy != 0) step(ev.scrollDelta.dy < 0 ? -1 : 1, focal: ev.localPosition);
    });
  }

  // ---------- taps ----------

  /// The tile a long press holds, until it is moved away; the one a slide began on.
  int? _held, _slideFrom;

  int? _indexAt(Offset p) => _zooming ? null : _engine?.indexAt(p.dx, p.dy);

  Rect? _tileLocalRect(int index) {
    final e = _engine;
    if (e == null) return null;
    Rect? found;
    e.tiles((t) {
      if (found == null && t.index == index) {
        found = Rect.fromLTWH(t.x, t.y, t.side, t.side);
      }
    });
    return found;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return LayoutBuilder(builder: (context, c) {
      final size = Size(c.maxWidth, c.maxHeight);
      final dpr = MediaQuery.devicePixelRatioOf(context);
      if (size != _size || dpr != _scale) {
        _size = size;
        _scale = dpr;
        widget.store.setScale(dpr);
        _configure();
      }
      final e = _engine;
      final contentHeight = e == null ? 0.0 : e.maxOffset + size.height;
      return Listener(
        onPointerDown: _pointerDown,
        onPointerMove: _pointerMove,
        onPointerUp: _pointerUp,
        onPointerCancel: _pointerUp,
        onPointerPanZoomStart: _panZoomStart,
        onPointerPanZoomUpdate: _panZoomUpdate,
        onPointerPanZoomEnd: _panZoomEnd,
        onPointerSignal: _signal,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapUp: (d) {
            final i = _indexAt(d.localPosition);
            if (i != null) {
              if (widget.selected == null && widget.items[i].favorite && widget.onUnfavorite != null) {
                final r = _tileLocalRect(i);
                if (r != null && r.width >= 40 && d.localPosition.dx - r.left <= 34 && r.bottom - d.localPosition.dy <= 34) {
                  widget.onUnfavorite!(i);
                  return;
                }
              }
              widget.onOpen?.call(i);
            }
          },
          onLongPressStart: (d) {
            final i = _held = _indexAt(d.localPosition);
            if (i != null) widget.onLongPress?.call(i, d.globalPosition);
          },
          onLongPressMoveUpdate: (d) {
            final i = _held;
            if (i == null || d.offsetFromOrigin.distance < 14) return;
            _held = null;
            widget.onDragOut?.call(i);
          },
          // (from where the finger came down, not from where it was found to slide)
          dragStartBehavior: DragStartBehavior.down,
          onHorizontalDragStart: widget.selected == null || widget.onSlide == null
              ? null
              : (d) {
                  final i = _slideFrom = _pointers.length > 1 ? null : _indexAt(d.localPosition);
                  if (i != null) widget.onSlide!(i, i, begins: true);
                },
          onHorizontalDragUpdate: widget.selected == null || widget.onSlide == null
              ? null
              : (d) {
                  final from = _slideFrom, to = _indexAt(d.localPosition);
                  if (from != null && to != null) widget.onSlide!(from, to, begins: false);
                },
          onHorizontalDragEnd: widget.selected == null || widget.onSlide == null ? null : (_) => _slideFrom = null,
          // a mouse's way to the same menu
          onSecondaryTapUp: (d) {
            final i = _indexAt(d.localPosition);
            if (i != null) widget.onLongPress?.call(i, d.globalPosition);
          },
          child: MouseRegion(
            cursor: _overCell ? SystemMouseCursors.click : MouseCursor.defer,
            onHover: (e) {
              final over = _indexAt(e.localPosition) != null;
              if (over != _overCell) setState(() => _overCell = over);
            },
            onExit: (_) {
              if (_overCell) setState(() => _overCell = false);
            },
            child: Stack(children: [
            Positioned.fill(
              child: RepaintBoundary(
                child: CustomPaint(
                  painter: _GridPainter(this, scheme.surfaceContainerHighest, scheme.onSurfaceVariant, dpr, scheme.primary),
                ),
              ),
            ),
            // the scrollable only scrolls; the painter draws
            Positioned.fill(
              child: Scrollbar(
                controller: _scroll,
                child: SingleChildScrollView(
                  controller: _scroll,
                  physics: _zooming && !_settling ? const NeverScrollableScrollPhysics() : null,
                  child: SizedBox(height: contentHeight, width: size.width),
                ),
              ),
            ),
          ]),
          ),
        ),
      );
    });
  }
}

class _GridPainter extends CustomPainter {
  _GridPainter(this.state, this.placeholder, this.badge, this.dpr, this.accent)
      : super(
          repaint: Listenable.merge([state._repaint, state._pile, ?state.widget.hiddenMediaId]),
        );
  final Color accent;
  static final _check = TextPainter(
    text: TextSpan(text: String.fromCharCode(Icons.check.codePoint),
        style: TextStyle(fontFamily: Icons.check.fontFamily, package: Icons.check.fontPackage, fontSize: 14, color: Colors.white, fontWeight: FontWeight.w700)),
    textDirection: TextDirection.ltr,
  )..layout();
  final ZoomGridState state;
  final Color placeholder;
  final Color badge;
  final double dpr;

  static final _play = TextPainter(
    text: TextSpan(text: String.fromCharCode(Icons.play_circle_fill.codePoint),
        style: TextStyle(fontFamily: Icons.play_circle_fill.fontFamily, package: Icons.play_circle_fill.fontPackage, fontSize: 18, color: Colors.white)),
    textDirection: TextDirection.ltr,
  )..layout();

  static final _star = TextPainter(
    text: TextSpan(text: String.fromCharCode(Icons.star.codePoint),
        style: TextStyle(fontFamily: Icons.star.fontFamily, package: Icons.star.fontPackage, fontSize: 16, color: Colors.white,
            shadows: const [Shadow(color: Color(0x88000000), blurRadius: 3)])),
    textDirection: TextDirection.ltr,
  )..layout();

  @override
  void paint(Canvas canvas, Size size) {
    final e = state._engine;
    if (e == null) return;
    final store = state.widget.store;
    final items = state.widget.items;
    store.beginFrame();
    final paint = Paint()..filterQuality = FilterQuality.medium;
    final empty = Paint();
    canvas.clipRect(Offset.zero & size);
    var first = items.length, last = -1;
    final pile = Curves.easeOutCubic.transform(state._pile.value), pileAt = pile > 0 ? state._pileAt : null;
    final gathered = <(int, Rect, ui.Image?)>[];
    e.tiles((t) {
      if (t.index >= items.length) return;
      first = math.min(first, t.index);
      last = math.max(last, t.index);
      final item = items[t.index];
      final rect = Rect.fromLTWH(t.x, t.y, t.side, t.side);
      final rrect = RRect.fromRectAndCorners(rect,
          topLeft: Radius.circular(t.radiusLeft), topRight: Radius.circular(t.radiusRight),
          bottomRight: Radius.circular(t.radiusRight), bottomLeft: Radius.circular(t.radiusLeft));
      final img = store.image(item.media_id, t.side * dpr, item: item);
      if (pileAt != null && (t.index == pileAt || (state.widget.selected?.contains(t.index) ?? false))) {
        gathered.add((t.index, rect, img));
        return;
      }
      if (item.media_id == state.widget.hiddenMediaId?.value) {
        empty.color = placeholder.withValues(alpha: placeholder.a * t.alpha);
        canvas.drawRRect(rrect, empty);
        return;
      }
      if (img == null) {
        empty.color = placeholder.withValues(alpha: placeholder.a * t.alpha);
        canvas.drawRRect(rrect, empty);
      } else {
        paint.color = Color.fromRGBO(255, 255, 255, t.alpha);
        canvas.save();
        canvas.clipRRect(rrect);
        canvas.drawImageRect(img, Rect.fromLTWH(0, 0, img.width.toDouble(), img.height.toDouble()), rect, paint);
        canvas.restore();
      }
      if (item.favorite && t.side >= 40 && t.alpha > 0.5) {
        _star.paint(canvas, Offset(rect.left + 4, rect.bottom - 20));
      }
      if (item.kind == MediaKind.video && t.side >= 40 && t.alpha > 0.5) {
        _play.paint(canvas, Offset(rect.right - 22, rect.bottom - 22));
      }
      final selected = state.widget.selected;
      if (selected != null && t.alpha > 0.5) {
        final on = selected.contains(t.index);
        if (on) canvas.drawRRect(rrect, Paint()..color = const Color(0x55FFFFFF));
        final c = Offset(rect.right - 14, rect.bottom - 14);
        canvas.drawCircle(c, 10, Paint()..color = on ? accent : const Color(0x66000000));
        canvas.drawCircle(c, 10, Paint()..style = PaintingStyle.stroke..strokeWidth = 1.5..color = const Color(0xFFFFFFFF));
        if (on) _check.paint(canvas, c - Offset(_check.width / 2, _check.height / 2));
      }
    });
    if (pileAt != null) _paintPile(canvas, size, gathered, pileAt, pile, state.widget.selected?.length ?? 1);
    // One viewport on either side: visible requests were queued first.
    if (last >= first) {
      final margin = last - first + 1;
      for (var i = math.max(0, first - margin); i <= math.min(items.length - 1, last + margin); i++) {
        if (i < first || i > last) store.prefetch(items[i], pixels: e.info.side * dpr);
      }
    }
    store.endFrame();
  }

  /// The chosen tiles on their way into a pile at [at] ([p] 0 to 1), the nearest on top of the others.
  void _paintPile(Canvas canvas, Size size, List<(int, Rect, ui.Image?)> tiles, int at, double p, int count) {
    final top = tiles.where((t) => t.$1 == at).firstOrNull;
    if (top == null) return;
    canvas.drawRect(Offset.zero & size, Paint()..color = Colors.black.withValues(alpha: 0.28 * p));
    final others = tiles.where((t) => t.$1 != at).toList()
      ..sort((a, b) => (b.$2.center - top.$2.center).distanceSquared.compareTo((a.$2.center - top.$2.center).distanceSquared));
    for (final (n, (_, rect, img)) in [...others, top].indexed) {
      final under = others.length - n; // 0: the one held
      canvas.save();
      final c = Offset.lerp(rect.center, top.$2.center, p)!;
      canvas.translate(c.dx, c.dy);
      canvas.rotate(p * switch (under) { 0 => 0, 1 => 0.10, 2 => -0.12, _ => 0.05 });
      canvas.scale(1 + (under == 0 ? 0.08 : 0.02) * p);
      final r = RRect.fromRectAndRadius(Rect.fromCenter(center: Offset.zero, width: rect.width, height: rect.height), Radius.circular(8 * p));
      // (three show under the one held; the shadows of a whole screenful would be black)
      final alpha = under > 3 ? 1 - p : 1.0;
      if (under <= 3) canvas.drawShadow(Path()..addRRect(r), Colors.black, 8 * p, false);
      if (img == null) {
        canvas.drawRRect(r, Paint()..color = placeholder.withValues(alpha: alpha));
      } else {
        canvas.clipRRect(r);
        canvas.drawImageRect(img, Rect.fromLTWH(0, 0, img.width.toDouble(), img.height.toDouble()), r.outerRect,
            Paint()..filterQuality = FilterQuality.medium..color = Color.fromRGBO(255, 255, 255, alpha));
      }
      canvas.restore();
    }
    paintPileCount(canvas, top.$2.topRight + Offset(top.$2.width * 0.04, -top.$2.height * 0.04) * p, count, accent, p);
  }

  @override
  bool shouldRepaint(_GridPainter old) => true;
}

/// How many are in a pile, at its corner.
void paintPileCount(Canvas canvas, Offset at, int count, Color accent, double shown) {
  if (shown <= 0) return;
  final text = TextPainter(
    text: TextSpan(text: '$count', style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: Colors.white)),
    textDirection: TextDirection.ltr,
  )..layout();
  final box = Rect.fromCenter(center: Offset.zero, width: math.max(26, text.width + 14), height: 26);
  canvas.save();
  // (never off the edge the pile stands at)
  final screen = canvas.getLocalClipBounds();
  canvas.translate(math.min(at.dx, screen.right - box.width / 2 - 2), math.max(at.dy, screen.top + box.height / 2 + 2));
  canvas.scale(shown);
  canvas.drawRRect(RRect.fromRectAndRadius(box, const Radius.circular(13)), Paint()..color = accent);
  text.paint(canvas, Offset(-text.width / 2, -text.height / 2));
  text.dispose();
  canvas.restore();
}
