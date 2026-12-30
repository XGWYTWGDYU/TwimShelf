import 'dart:math' as math;

/// The photo grid's pinch zoom: where every tile is in every frame. Pure arithmetic, no drawing.
///
/// There is one lattice of cells (pitch = side + gap; the gap keeps its size on screen), anchored
/// at the photo that was under the fingers. Every column count is a *layer* that only decides
/// which photo sits in which cell; the layers cross-fade over each other.
///
/// Behind the Apple version when a few pictures stand on a large screen: a zoom can open empty rows
/// above them, and after a fast zoom out the old layout stays a while (from reading the code; not
/// tried in this app). The rules that mend it, and how to bring them over, are at the top of
/// `ZoomEngine` in `Apple/Shared/Grid/ZoomEngine.swift`. Here they replace:
///
///  * in `beginPinch`, the special case for a layer that fits the screen;
///  * in `tick`, the pace of the cross-fade as its only limit;
///  * in the drawing of a zoom, `reaches`, `enters` and `stays`, with `GridConfig.beyondFrom`;
///  * the test "a small grid shows nothing outside itself", which asks for the old behaviour.

/// One drawn tile, in logical pixels: how opaque it is, which item it shows, and its corner radii
/// (left and right; the top and the bottom are the same).
class GridTile {
  const GridTile(this.x, this.y, this.side, this.alpha, this.index, this.radiusLeft, this.radiusRight);
  final double x, y, side, alpha;
  final int index;
  final double radiusLeft, radiusRight;
}

/// Resting layout: zoom level (0 = most columns), phase (empty places before the first item) and
/// scroll offset.
class GridRest {
  const GridRest(this.level, this.phase, this.offset);
  final int level, phase;
  final double offset;
}

/// Geometry, and the constants the zoom was measured with.
class GridConfig {
  GridConfig({
    required this.width,
    required this.height,
    required double scale,
    this.insetTop = 0,
    this.insetBottom = 0,
    required this.count,
    List<int>? columns,
    this.gapPoints = 2,
  })  : scale = math.max(scale, 1),
        columns = columns ?? columnsForWidth(width);

  final double width, height, scale, insetTop, insetBottom;
  final int count;
  /// Column counts the zoom settles on, densest first; a level is a position here.
  final List<int> columns;
  /// Between two tiles, before it is rounded to whole pixels. (Photos has 5/3; the recordings of it
  /// are replayed with that.)
  final double gapPoints;

  /// 10 / 5 / 3 / 1 up to a large phone, then as many columns as keep the tiles about as big as
  /// the phone's (40 / 80 / 134 / 402).
  static List<int> columnsForWidth(double w) {
    if (w <= 500) return const [10, 5, 3, 1];
    final one = math.max(1, (w / 402).round());
    final three = math.max(one + 1, (w / 134).round());
    final five = math.max(three + 1, (w / 80.4).round());
    return [five * 2, five, three, one];
  }

  static const cornerRadius = 2.5;
  /// Where a layer takes over, as log-fractions between adjacent resting sides: while zooming in
  /// (5→3, 3→1) and while zooming out (3→5, 1→3).
  static const upFraction = [0.118, 0.423], downFraction = [0.931, 0.893];
  /// Cross-fade progress: base + gain · |d ln(side)/dt| per second; a layer's alpha = progress².
  static const fadeBase = 1.0, fadeGain = 0.9;
  /// How far a layer must have come before its pictures outside the grid below it begin to show
  /// (and those of that grid outside the layer are gone).
  static const beyondFrom = 0.7;
  /// Rubber band below the densest side (log space), and the hard limit above the largest.
  static const rubberC = 0.467, rubberDepth = 0.0566, maxSideFactor = 1.2214;
  /// Critically damped settle spring on ln(raw side).
  static const springOmega = 12.0;
  /// Seconds a release's velocity carries on when deciding the final layer.
  static const releaseProjection = 0.124;
  /// Growth or shrinking meant as a step even when the fingers rested before lifting.
  static const stepIntent = 0.10;
  /// The side follows the fingers over about two frames, which takes the jitter out.
  static const pinchSmoothing = 1 / 30;

  late final double gap = math.max(1.0, (gapPoints * scale).roundToDouble()) / scale;
  int get levels => columns.length;

  late final List<double> _sides = [
    for (final n in columns)
      // (at least a pixel: a view not laid out yet has no width, and zooming divides by this)
      math.max(((width - gap * (n - 1)) / n * scale).floorToDouble() / scale, 1.0)
  ];
  double side(int level) => _sides[level];
  double pitch(int level) => _sides[level] + gap;

  /// The thresholds were measured for the last two switches; the denser ones go as the first.
  int _measured(int level) => math.max(0, level - (levels - upFraction.length - 1));
  /// Side above which zooming in goes to level + 1.
  double up(int level) => side(level) * math.pow(side(level + 1) / side(level), upFraction[_measured(level)]);
  /// Side below which zooming out goes back to [level] from level + 1.
  double down(int level) => side(level) * math.pow(side(level + 1) / side(level), downFraction[_measured(level)]);

  double get minSide => side(0);
  double get maxSide => side(levels - 1) * maxSideFactor;

  double contentHeight(int level, int phase) =>
      count == 0 ? 0 : (count + phase + columns[level] - 1) ~/ columns[level] * pitch(level) - gap;
  double maxOffset(int level, int phase) => math.max(0, contentHeight(level, phase) + insetTop + insetBottom - height);

  /// The phase that makes the last row full.
  int bottomPhase(int level) => (columns[level] - count % columns[level]) % columns[level];

  /// The displayed side for a raw (finger-driven) one: rubber band below, hard stop above.
  double displaySide(double lnRaw) {
    final raw = math.exp(lnRaw);
    if (raw >= minSide) return math.min(raw, maxSide);
    final u = math.log(minSide / raw);
    return minSide * math.exp(-rubberDepth * (1 - 1 / (rubberC * u / rubberDepth + 1)));
  }
}

/// A zoom under way. Everything about a layer is a list by level.
class GridZoom {
  GridZoom._(this.anchor, this.relX, this.relY, this.cols, this.anchors, this.phases, this.fingerX, this.fingerY, double ln, int level, this._lastTime)
      : level = level.toDouble(),
        target = level,
        _lnBase = ln,
        _lnRaw = ln,
        _lnFinger = ln,
        _lnStart = ln,
        _prevLnRaw = ln,
        _prevLnSide = ln;

  /// The photo under the fingers, and where in its cell they are (in sides).
  final int anchor;
  final double relX, relY;
  /// Of every layer: the column of the cell under the fingers, the photo in it, the resting phase.
  final List<int> cols, anchors, phases;
  double fingerX, fingerY;
  /// Cross-fade progress (0 = only the densest layer), and the layer it goes to.
  double level;
  int target;

  double _offsetX = 0, _offsetY = 0; // of the fingers since a pinch that took over a settle
  double _lnBase; // ln(raw side) when these fingers' scale was 1
  double _lnRaw; // now
  double _lnFinger; // where the fingers want it
  double _lnStart; // when these fingers went down
  double _lnVel = 0; // of the settle spring
  double _prevLnRaw, _prevLnSide;
  double _sideRate = 0; // |d ln side / dt|
  double _lastTime;
  bool _pinching = true;
}

/// Side of the tiles, cross-fade level, target level and column count of a frame.
typedef GridInfo = ({double side, double level, int target, int columns});

class ZoomEngine {
  ZoomEngine(GridConfig config, {int level = 0, int phase = 0, double offset = 0})
      : _cfg = config,
        _rest = _within(config, level, phase, offset);

  GridConfig _cfg;
  GridConfig get cfg => _cfg;
  GridRest _rest;
  GridRest get rest => _rest;
  GridZoom? _zoom;
  GridZoom? get zoom => _zoom;
  bool get isZooming => _zoom != null;

  /// The side trails the fingers by about two frames (for real fingers; not when something else
  /// drives the zoom exactly).
  bool smooths = false;

  static GridRest _within(GridConfig c, int level, int phase, double offset) {
    final l = level.clamp(0, c.levels - 1), p = phase % c.columns[l];
    return GridRest(l, p, offset.clamp(0.0, c.maxOffset(l, p)));
  }

  /// A new view size, insets or item count. A zoom in progress ends first; the level stays.
  void configure(GridConfig config) {
    release(0, 1);
    finishNow();
    _cfg = config;
    _rest = _within(config, _rest.level, _rest.phase, _rest.offset);
  }

  double get maxOffset => _cfg.maxOffset(_rest.level, _rest.phase);
  set offset(double v) => _rest = _within(_cfg, _rest.level, _rest.phase, v);

  /// Drops a leftover phase near the top (first row within [rows] rows), so the first row is full
  /// when it shows; true when it changed.
  bool realignTop(double rows) {
    final r = _rest;
    if (isZooming || r.phase == 0 || r.offset >= _cfg.insetTop + rows * _cfg.pitch(r.level)) return false;
    _rest = _within(_cfg, r.level, 0, r.offset);
    return true;
  }

  // ---------- gesture ----------

  void beginPinch(double x, double y, double time) {
    final z = _zoom;
    if (z != null) {
      // a pinch during the settle goes on from the current state; the picture stays still
      z
        .._offsetX = z.fingerX - x
        .._offsetY = z.fingerY - y
        .._lnBase = z._lnRaw
        .._lnFinger = z._lnRaw
        .._lnStart = z._lnRaw
        .._lnVel = 0
        .._pinching = true
        .._lastTime = time;
      return;
    }
    final c = _cfg, lv = _rest.level, n = c.columns[lv], side = c.side(lv), pitch = c.pitch(lv);
    final cy = y - c.insetTop + _rest.offset;
    final last = math.max(c.count - 1, 0);
    final index = (math.max(0, (cy / pitch).floor()) * n + (x / pitch).floor().clamp(0, n - 1) - _rest.phase).clamp(0, last);
    final col = (index + _rest.phase) % n, row = (index + _rest.phase) ~/ n;
    final relX = (x - col * pitch) / side, relY = (cy - row * pitch) / side;

    final cols = List.filled(c.levels, col), phases = List.filled(c.levels, _rest.phase), anchors = List.filled(c.levels, index);
    for (var l = 0; l < c.levels; l++) {
      if (l == lv) continue;
      final (column, phase, photo) = _chooseColumn(l, index, relX, relY, x, y);
      cols[l] = column;
      phases[l] = phase;
      anchors[l] = photo;
      // A layer that fits the screen as a whole rests at the top. From a page whose top shows
      // too, the two keep one top edge all the way: the same row is under the fingers in both
      // (there may be no picture in it). By the photo's own row, one would reach above the
      // other's first row.
      if (c.maxOffset(l, 0) <= 0 && _rest.phase == 0 && _rest.offset < c.insetTop + side) {
        phases[l] = 0;
        anchors[l] = row * c.columns[l] + cols[l];
      }
    }
    _zoom = GridZoom._(index, relX, relY, cols, anchors, phases, x, y, math.log(side), lv, time);
  }

  void pinchChanged(double scale, double x, double y) {
    final z = _zoom;
    if (z == null || !z._pinching) return;
    z.fingerX = x + z._offsetX;
    z.fingerY = y + z._offsetY;
    z._lnFinger = z._lnBase + math.log(math.max(scale, 1e-3));
    if (!smooths) z._lnRaw = z._lnFinger;
  }

  /// The fingers lift; [velocity] is that of the scale, per second.
  void release(double velocity, double scale) {
    final z = _zoom;
    if (z == null || !z._pinching) return;
    var v = (velocity / math.max(scale, 1e-3)).clamp(-8.0, 8.0);
    if (v.abs() < 0.05) v = 0;
    // The layer nearest to where the movement would run out …
    final began = _nearestLevel(z._lnStart), moved = z._lnFinger - z._lnStart;
    var to = _nearestLevel(z._lnFinger + v * GridConfig.releaseProjection);
    // … and if that is where it began: one step the way the fingers went, unless they were
    // going back as they lifted.
    if (to == began) {
      final meant = v == 0 ? (math.exp(moved) - 1).abs() > GridConfig.stepIntent : v * moved > 0;
      if (meant) to = (began + (moved > 0 ? 1 : -1)).clamp(0, _cfg.levels - 1);
    }
    z
      ..target = to
      .._pinching = false
      .._lnVel = v;
  }

  // ---------- per frame ----------

  /// Advances a zoom: null when nothing is zooming, false while zooming, true when it came to
  /// rest in this frame.
  bool? tick(double time) {
    final z = _zoom;
    if (z == null) return null;
    final c = _cfg, dt = (time - z._lastTime).clamp(0.0, 1 / 30);
    z._lastTime = time;

    if (z._pinching) {
      z._lnRaw += (z._lnFinger - z._lnRaw) * (smooths ? 1 - math.exp(-3 * dt / GridConfig.pinchSmoothing) : 1);
    } else {
      final goal = math.log(c.side(z.target));
      const w = GridConfig.springOmega;
      for (var t = dt; t > 1e-6;) {
        final h = math.min(t, 1 / 480);
        z._lnVel += (-w * w * (z._lnRaw - goal) - 2 * w * z._lnVel) * h;
        z._lnRaw += z._lnVel * h;
        t -= h;
      }
    }

    final lnSide = math.log(c.displaySide(z._lnRaw));
    if (dt > 0) z._sideRate += ((lnSide - z._prevLnSide).abs() / dt - z._sideRate) * math.min(1, dt * 30);
    if (z._pinching) z.target = _latch(z.target, math.exp(lnSide), z._lnRaw - z._prevLnRaw);
    z._prevLnRaw = z._lnRaw;
    z._prevLnSide = lnSide;

    // The cross-fade goes with time and with the gesture's motion, toward the target layer.
    final diff = z.target - z.level;
    z.level += diff.sign * math.min(diff.abs(), (GridConfig.fadeBase + GridConfig.fadeGain * z._sideRate) * dt);

    // Done once what remains is below a third of a pixel and the fade has landed.
    final goal = c.side(z.target);
    if (!z._pinching && (z._lnRaw - math.log(goal)).abs() * goal < 0.33 / c.scale && z._lnVel.abs() < 0.02 && (z.level - z.target).abs() < 0.02) {
      _finish(z);
      return true;
    }
    return false;
  }

  /// Ends a settling zoom at once; true when there was one.
  bool finishNow() {
    final z = _zoom;
    if (z == null || z._pinching) return false;
    _finish(z);
    return true;
  }

  void _finish(GridZoom z) {
    final c = _cfg, l = z.target;
    final contentY = (z.anchors[l] + z.phases[l]) ~/ c.columns[l] * c.pitch(l) + z.relY * c.side(l);
    _rest = _within(c, l, z.phases[l], c.insetTop + contentY - _restAnchor(l, z).$2);
    _zoom = null;
  }

  int _nearestLevel(double ln) {
    final s = math.exp(ln);
    var best = 0;
    for (var l = 1; l < _cfg.levels; l++) {
      if ((_cfg.side(l) - s).abs() < (_cfg.side(best) - s).abs()) best = l;
    }
    return best;
  }

  int _latch(int target, double side, double direction) {
    var t = target;
    if (direction > 0) {
      while (t < _cfg.levels - 1 && side > _cfg.up(t)) {
        t++;
      }
    } else if (direction < 0) {
      while (t > 0 && side < _cfg.down(t - 1)) {
        t--;
      }
    }
    return t;
  }

  // ---------- anchor ----------

  /// The anchor cell of a layer (column, phase, photo): the column whose resting x is nearest the
  /// finger, holding the anchor photo. If the first row would show in that resting layout, the
  /// layer is aligned to the top instead so that row is full: the cell keeps its column, but holds
  /// the photo that sits there, on the anchor's row.
  (int, int, int) _chooseColumn(int l, int anchor, double relX, double relY, double x, double y) {
    final c = _cfg, n = c.columns[l], side = c.side(l), pitch = c.pitch(l);
    final col = ((x - relX * side) / pitch).round().clamp(0, n - 1);
    final phase = (col - anchor) % n;
    final o = (c.insetTop + (anchor + phase) ~/ n * pitch + relY * side - y).clamp(0.0, c.maxOffset(l, phase));
    if (o >= c.insetTop + side) return (col, phase, anchor);
    final photo = math.min(anchor ~/ n * n + col, math.max(c.count - 1, 0));
    return (photo % n, 0, photo);
  }

  /// Where the anchor point would be on screen if the grid came to rest in layer [l].
  (double, double) _restAnchor(int l, GridZoom z) {
    final c = _cfg, side = c.side(l), pitch = c.pitch(l);
    final contentY = (z.anchors[l] + z.phases[l]) ~/ c.columns[l] * pitch + z.relY * side;
    final o = (c.insetTop + contentY - z.fingerY).clamp(0.0, c.maxOffset(l, z.phases[l]));
    return (z.cols[l] * pitch + z.relX * side, c.insetTop + contentY - o);
  }

  /// The top left of the cell under the fingers, which every layer shares: its anchor point is
  /// linear in the side between the resting positions of the layers on either side.
  (double, double) anchorCorner(double s, GridZoom z) {
    final c = _cfg;
    var l = 0;
    while (l < c.levels - 1 && s > c.side(l + 1)) {
      l++;
    }
    var (x, y) = _restAnchor(l, z);
    if (l < c.levels - 1 && s > c.side(l)) {
      final (bx, by) = _restAnchor(l + 1, z);
      final t = (s - c.side(l)) / (c.side(l + 1) - c.side(l));
      x += (bx - x) * t;
      y += (by - y) * t;
    }
    return (x - z.relX * s, y - z.relY * s);
  }

  // ---------- frame ----------

  GridInfo get info {
    final z = _zoom, l = _rest.level;
    if (z == null) return (side: _cfg.side(l), level: l.toDouble(), target: l, columns: _cfg.columns[l]);
    return (side: _cfg.displaySide(z._lnRaw), level: z.level, target: z.target, columns: _cfg.columns[z.level.round()]);
  }

  /// The tiles of the current frame, back to front.
  void tiles(void Function(GridTile t) visit) {
    final z = _zoom;
    z == null ? _restTiles(visit) : _zoomTiles(z, visit);
  }

  void _restTiles(void Function(GridTile t) visit) {
    final c = _cfg, l = _rest.level, n = c.columns[l], s = c.side(l), p = c.pitch(l);
    final top = _rest.offset - c.insetTop;
    final last = ((top + c.height) / p).floor();
    for (var row = math.max(0, (top / p).floor()); row <= last; row++) {
      for (var col = 0; col < n; col++) {
        final i = row * n + col - _rest.phase;
        if (i < 0 || i >= c.count) continue;
        visit(_tile(col * p, row * p - top, s, 1, i, col == 0, col == n - 1));
      }
    }
  }

  static double _smooth(double x) {
    final t = x.clamp(0.0, 1.0);
    return t * t * (3 - 2 * t);
  }

  void _zoomTiles(GridZoom z, void Function(GridTile t) visit) {
    final c = _cfg, s = c.displaySide(z._lnRaw), p = s + c.gap;
    final (ax, ay) = anchorCorner(s, z);
    final alpha = [
      for (var j = 0; j < c.levels; j++) j == 0 ? 1.0 : math.pow((z.level - (j - 1)).clamp(0.0, 1.0), 2).toDouble(),
    ];
    final rowMin = (-ay / p).floor(), rowMax = ((c.height - ay) / p).floor();
    final colMin = (-ax / p).floor(), colMax = ((c.width - ax) / p).floor();

    // The layer that is the page now, and the one fading in over it. Where only one of them has a
    // picture (above the other's first row, past its last picture) there is nothing to fade with,
    // and it would show as a ghost outside the grid: the page's go early, the other's come late.
    // The denser layers under them only fill in at the sides, along the page's own rows.
    final page = z.level.floor().clamp(0, c.levels - 1), coming = page + 1;
    final v = coming < c.levels ? (z.level - page).clamp(0.0, 1.0) : 0.0;
    const from = GridConfig.beyondFrom;
    final enters = _smooth((v - from) / (1 - from)), stays = 1 - _smooth(v / from);
    /// Whether the layer has a picture in that cell or, beside its columns, at the end of that row.
    bool reaches(int l, int dr, int dc) {
      final n = c.columns[l], at = z.cols[l];
      final i = z.anchors[l] + dr * n + dc.clamp(-at, n - 1 - at);
      return i >= 0 && i < c.count;
    }
    /// Whether an opaque sparser layer above covers the cell, so that it need not be drawn.
    bool covered(int l, int dr, int dc) {
      for (var m = l + 1; m < c.levels; m++) {
        final n = c.columns[m], at = z.cols[m];
        if (alpha[m] < 0.999 || dc < -at || dc > n - 1 - at) continue;
        final i = z.anchors[m] + dr * n + dc;
        if (i >= 0 && i < c.count) return true;
      }
      return false;
    }

    for (var l = 0; l < c.levels; l++) {
      if (alpha[l] <= 0.001) continue;
      final n = c.columns[l], at = z.cols[l];
      final lo = math.max(-at, colMin), hi = math.min(n - 1 - at, colMax);
      for (var dr = rowMin; dr <= rowMax; dr++) {
        for (var dc = lo; dc <= hi; dc++) {
          final i = z.anchors[l] + dr * n + dc;
          if (i < 0 || i >= c.count || covered(l, dr, dc)) continue;
          var a = alpha[l];
          if (l == coming) {
            if (!reaches(page, dr, dc)) a *= enters;
          } else if (!reaches(page, dr, dc)) {
            a = 0;
          } else if (v > 0 && !reaches(coming, dr, dc)) {
            a *= stays;
          }
          if (a <= 0.001) continue;
          visit(_tile(ax + dc * p, ay + dr * p, s, a, i, dc == -at, dc == n - 1 - at));
        }
      }
    }
  }

  /// Inner corners are rounded; a layer's outer corners square off as they reach the screen edge.
  GridTile _tile(double x, double y, double side, double alpha, int index, bool leftEdge, bool rightEdge) {
    const r = GridConfig.cornerRadius;
    return GridTile(x, y, side, alpha, index, leftEdge ? x.clamp(0.0, r) : r, rightEdge ? (_cfg.width - x - side).clamp(0.0, r) : r);
  }

  /// The item under a point of the resting layout, or null.
  int? indexAt(double x, double y) {
    final c = _cfg, l = _rest.level, n = c.columns[l], p = c.pitch(l), side = c.side(l);
    final cy = y - c.insetTop + _rest.offset;
    if (x < 0 || cy < 0) return null;
    final col = x ~/ p, row = cy ~/ p;
    if (col >= n || x - col * p > side || cy - row * p > side) return null;
    final i = row * n + col - _rest.phase;
    return i >= 0 && i < c.count ? i : null;
  }
}
