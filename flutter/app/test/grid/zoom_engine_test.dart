import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:twimshelf/grid/zoom_engine.dart';

/// The zoom engine: recorded pinches replayed frame by frame, and made-up ones over many starts,
/// finger positions and shapes.

/// The screen the recordings were made on, with the gap Photos has.
GridConfig phone(int count, {List<int>? columns = const [5, 3, 1]}) =>
    GridConfig(width: 402, height: 874, scale: 3, insetTop: 136, insetBottom: 93, count: count, columns: columns, gapPoints: 5 / 3);

/// A grid at rest as the app leaves it: the first row is full when it can be seen.
ZoomEngine engine(int level, double offset, {int count = 206, List<int>? columns = const [5, 3, 1]}) {
  final cfg = phone(count, columns: columns);
  final e = ZoomEngine(cfg, level: level, phase: cfg.bottomPhase(level), offset: offset);
  e.realignTop(1);
  return e;
}

/// A gesture: (seconds, scale at the end) steps, the scale's velocity at the end, and how far the
/// fingers move down per second.
class Script {
  const Script(this.name, this.steps, {this.velocity = 0, this.drift = 0});
  final String name;
  final List<(double, double)> steps;
  final double velocity, drift;
}

const scripts = [
  Script('in small', [(0.4, 1.3)]),
  Script('in one step', [(0.5, 1.9)]),
  Script('in two steps', [(0.8, 6)]),
  Script('in to cap', [(0.8, 9)]),
  Script('out small', [(0.4, 0.8)]),
  Script('out one step', [(0.5, 0.55)]),
  Script('out two steps', [(0.8, 0.18)]),
  Script('out into rubber', [(0.8, 0.06)]),
  Script('in-out', [(0.4, 2.2), (0.4, 1)]),
  Script('out-in', [(0.4, 0.45), (0.4, 1)]),
  Script('in-out-in', [(0.3, 2.5), (0.3, 0.6), (0.3, 1.8)]),
  Script('hold then in', [(0.3, 1), (0.5, 2.4)]),
  Script('fling in', [(0.15, 1.25)], velocity: 6),
  Script('fling out', [(0.15, 0.85)], velocity: -6),
  Script('slow in', [(2.5, 3)]),
  Script('in with pan', [(0.6, 2.2)], drift: 60),
];

/// Runs a gesture to rest; [frame] sees every frame of it, with where the fingers are.
void run(ZoomEngine e, double x, double y, Script s, {double start = 0, void Function(double x, double y)? frame}) {
  const dt = 1 / 60;
  var t = start, scale = 1.0;
  e.beginPinch(x, y, t);
  for (final (seconds, target) in s.steps) {
    final from = scale, n = math.max(1, (seconds / dt).round());
    for (var k = 1; k <= n; k++) {
      t += dt;
      scale = from * math.pow(target / from, k / n);
      y += s.drift * dt;
      e.pinchChanged(scale, x, y);
      e.tick(t);
      frame?.call(x, y);
    }
  }
  e.release(s.velocity, scale);
  for (var k = 0; k < 600; k++) {
    if (e.tick(t += dt)!) return;
    frame?.call(x, y);
  }
  fail('${s.name}: the zoom did not come to rest');
}

List<GridTile> tilesOf(ZoomEngine e) {
  final out = <GridTile>[];
  e.tiles(out.add);
  return out;
}

/// The levels on either side of a displayed side.
(int, int) bracket(double s, GridConfig c) {
  if (s <= c.side(0)) return (0, 0);
  for (var l = 0; l < c.levels - 1; l++) {
    if (s <= c.side(l + 1)) return (l, l + 1);
  }
  return (c.levels - 1, c.levels - 1);
}

/// How far the anchor's layer would be scrolled at rest, before it is kept within the content.
double freeOffset(GridConfig c, GridZoom z, int l) =>
    c.insetTop + (z.anchors[l] + z.phases[l]) ~/ c.columns[l] * c.pitch(l) + z.relY * c.side(l) - z.fingerY;

final fingers = [
  for (var x = 8.0; x <= 394; x += 55)
    for (var y = 150.0; y <= 770; y += 124) (x, y)
];

List<double> offsets(int level) {
  final c = phone(206), m = c.maxOffset(level, 0);
  return [0, 40, c.insetTop + c.side(level) + 1, m * 0.5, m - 30, m];
}

/// Every level, offset, finger and gesture.
void everywhere(void Function(ZoomEngine e, double x, double y, Script s, String what) body) {
  for (var level = 0; level < 3; level++) {
    for (final offset in offsets(level)) {
      for (final (x, y) in fingers) {
        for (final s in scripts) {
          final e = engine(level, offset);
          if (e.indexAt(x, y) == null) continue; // in a gap
          body(e, x, y, s, '${s.name}, level $level offset $offset finger $x, $y');
        }
      }
    }
  }
}

/// At rest within the content, and with a full first row when it shows.
void expectSoundRest(ZoomEngine e, String what) {
  final r = e.rest;
  if (r.offset < 0 || r.offset > e.maxOffset) fail('offset ${r.offset} out of range: $what');
  if (r.offset < e.cfg.insetTop + e.cfg.side(r.level) && r.phase != 0) fail('a first row with gaps: $what');
}

void main() {
  group('recorded pinches', () {
    /// ln(raw side) whose displayed side is [s] (the inverse of the rubber band).
    double lnRaw(double s, GridConfig c) {
      if (s >= c.minSide) return math.log(s);
      final q = math.min(-math.log(s / c.minSide) / GridConfig.rubberDepth, 0.999);
      return math.log(c.minSide) - GridConfig.rubberDepth / GridConfig.rubberC * (1 / (1 - q) - 1);
    }

    final files = Directory('test/grid/fixtures').listSync().whereType<File>().where((f) => f.path.endsWith('.json')).toList();
    test('are all there', () => expect(files, hasLength(9)));

    for (final file in files) {
      test(file.uri.pathSegments.last, () {
        final f = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
        final items = (f['items'] as List).cast<int>(), start = f['start'] as Map<String, dynamic>;
        final [x, y] = [for (final v in f['finger'] as List) (v as num).toDouble()];
        final c = phone(items.length);
        final e = ZoomEngine(c, level: start['level'] as int, phase: start['phase'] as int, offset: (start['offset'] as num).toDouble());
        final errors = <double>[];
        var unmatched = 0;
        double? restSince;
        var side0 = c.side(e.rest.level);

        for (final fr in (f['frames'] as List).cast<Map<String, dynamic>>()) {
          final t = (fr['t'] as num).toDouble(), s = (fr['s'] as num).toDouble();
          if (e.isZooming) {
            // the fingers lifted once the side has rested on a level for a while
            restSince = c.columns.indexed.any((l) => (c.side(l.$1) - s).abs() < 0.4) ? restSince ?? t : null;
            final z = e.zoom!;
            if (restSince != null && t - restSince >= 0.35 && (z.level - z.target).abs() < 0.02 && (s - c.side(z.target)).abs() < 0.4) {
              e.release(0, 1);
              e.finishNow();
              restSince = null;
            }
          }
          if (e.isZooming || (s - c.side(e.rest.level)).abs() >= 0.4) {
            if (!e.isZooming) {
              side0 = c.side(e.rest.level);
              e.beginPinch(x, y, t);
            }
            e.pinchChanged(math.exp(lnRaw(s, c) - math.log(side0)), x, y);
            e.tick(t);
          }
          // every recorded tile is where the engine draws that photo
          final tiles = tilesOf(e), byPhoto = <int, List<GridTile>>{};
          for (final d in tiles) {
            if (d.alpha > 0.02) (byPhoto[items[d.index]] ??= []).add(d);
          }
          for (final o in (fr['tiles'] as List).cast<List<dynamic>>()) {
            final ox = (o[1] as num).toDouble(), oy = (o[2] as num).toDouble();
            final drawn = byPhoto[(o[0] as num).toInt()];
            if (drawn == null) {
              unmatched++;
              continue;
            }
            final off = drawn.map((d) => math.sqrt(math.pow(d.x - ox, 2) + math.pow(d.y - oy, 2))).reduce(math.min);
            if (off > 10) {
              // two photos cross-fading there can look like a third: not a measurement of that one
              final here = tiles.where((d) => (d.x - ox).abs() < 3 && (d.y - oy).abs() < 3).toList();
              if (here.length >= 2 && here.any((d) => d.alpha > 0.005 && d.alpha < 0.995)) {
                unmatched++;
                continue;
              }
            }
            errors.add(off);
          }
        }
        errors.sort();
        double part(double p) => errors[((errors.length - 1) * p).floor()];
        final what = '${errors.length} tiles, median ${part(0.5)}, p95 ${part(0.95)}, p99 ${part(0.99)}, $unmatched unmatched';
        expect(errors.length, greaterThan(200), reason: what);
        expect(part(0.5), lessThanOrEqualTo(0.6), reason: what);
        expect(part(0.95), lessThanOrEqualTo(2), reason: what);
        expect(part(0.99), lessThanOrEqualTo(3), reason: what);
        expect(unmatched / (unmatched + errors.length), lessThanOrEqualTo(0.03), reason: what);
        expect(errors.where((v) => v > 10).length / errors.length, lessThanOrEqualTo(0.002), reason: what);
      });
    }
  });

  test('columns for a width', () {
    expect(GridConfig.columnsForWidth(402), [10, 5, 3, 1]);
    expect(GridConfig.columnsForWidth(1200), [30, 15, 9, 3]);
    final c = phone(1000, columns: null);
    expect(c.gap, closeTo(5 / 3, 1e-9));
    expect(GridConfig(width: 402, height: 874, scale: 3, count: 1000).gap, 2);
    for (var l = 0; l < c.levels - 1; l++) {
      expect(c.side(l), lessThan(c.side(l + 1)));
      expect(c.up(l), inExclusiveRange(c.side(l), c.side(l + 1)));
      expect(c.down(l), inExclusiveRange(c.side(l), c.side(l + 1)));
    }
  });

  test('letting go ends where the fingers meant', () {
    int ends(List<(double, double)> steps, {double velocity = 0, int from = 1, required bool smooth}) {
      final e = engine(from, 900)..smooths = smooth;
      run(e, 200, 400, Script('release', steps, velocity: velocity));
      return e.rest.level;
    }
    for (final smooth in [false, true]) {
      expect(ends([(0.3, 1.12)], smooth: smooth), 2, reason: 'over a tenth larger, resting: a step in');
      expect(ends([(0.3, 0.88)], smooth: smooth), 0, reason: 'over a tenth smaller, resting: a step out');
      expect(ends([(0.3, 1.06)], smooth: smooth), 1, reason: 'hardly moved, resting: back');
      expect(ends([(0.1, 1.05)], velocity: 0.6, smooth: smooth), 2, reason: 'a flick in');
      expect(ends([(0.1, 0.95)], velocity: -0.6, smooth: smooth), 0, reason: 'a flick out');
      expect(ends([(0.3, 1.4)], velocity: -0.6, smooth: smooth), 1, reason: 'going back while lifting: nothing');
      expect(ends([(0.1, 1.05)], velocity: 0.6, from: 2, smooth: smooth), 2, reason: 'no level beyond the last');
    }
  });

  test('a small grid shows nothing outside itself', () {
    for (final columns in [const [5, 3, 1], const [10, 5, 3, 1]]) {
      for (final count in [3, 4, 7, 18, 26, 61]) {
        for (var level = 0; level < columns.length; level++) {
          for (final (x, y) in const [(60.0, 160.0), (200.0, 240.0), (60.0, 330.0), (360.0, 420.0)]) {
            final what = 'columns $columns count $count level $level finger $x, $y';
            final still = engine(level, 0, count: count, columns: columns), rest = tilesOf(still), c = still.cfg;
            still.beginPinch(x, y, 0);
            for (final t in tilesOf(still)) {
              final onScreen = t.x < c.width - 0.5 && t.x + t.side > 0.5 && t.y < c.height - 0.5 && t.y + t.side > 0.5;
              if (onScreen && !rest.any((r) => (r.x - t.x).abs() < 0.5 && (r.y - t.y).abs() < 0.5)) {
                fail('more than the page as the fingers go down: $what');
              }
            }
            for (final s in scripts) {
              final e = engine(level, 0, count: count, columns: columns);
              run(e, x, y, s, frame: (_, _) {
                final z = e.zoom!, side = e.info.side;
                final (lo, hi) = bracket(side, c);
                final page = math.min(z.level.floor(), c.levels - 1), next = math.min(page + 1, c.levels - 1);
                // layouts that fit the screen share one top edge
                final whole = [level, page, next, lo, hi].every((l) => c.maxOffset(l, 0) <= 0);
                final (ox, oy) = e.anchorCorner(side, z);
                final n = c.columns[page], at = z.cols[page], p = side + c.gap;
                for (final t in tilesOf(e)) {
                  if (whole && t.y < c.insetTop - 0.5) fail('above the first row: $what ${s.name}');
                  if (z.level - page >= GridConfig.beyondFrom) continue;
                  final dr = ((t.y - oy) / p).round(), dc = ((t.x - ox) / p).round().clamp(-at, n - 1 - at);
                  final i = z.anchors[page] + dr * n + dc;
                  if (i < 0 || i >= count) fail('a ghost at ${t.x}, ${t.y} alpha ${t.alpha}: $what ${s.name}');
                }
              });
            }
          }
        }
      }
    }
  });

  test('the photo under the fingers stays there', () {
    // … between two levels that both keep it there at rest: not aligned to the top, not at an end
    bool keeps(ZoomEngine e, int l) {
      final c = e.cfg, z = e.zoom!, side = c.side(l), o = freeOffset(c, z, l), left = z.cols[l] * c.pitch(l);
      // (the rubber band shrinks the densest tile around the fingers)
      final margin = l == 0 ? 4.5 : 0.01;
      return z.anchors[l] == z.anchor && o >= 0 && o <= c.maxOffset(l, z.phases[l]) &&
          z.relY * side >= 0.01 && z.relY * side <= side - 0.01 &&
          z.fingerX >= left + margin && z.fingerX <= left + side - margin;
    }
    var checked = 0;
    everywhere((e, x, y, s, what) {
      if (s.drift != 0) return;
      final photo = e.indexAt(x, y);
      run(e, x, y, s, frame: (x, y) {
        final (lo, hi) = bracket(e.info.side, e.cfg);
        if (!keeps(e, lo) || !keeps(e, hi)) return;
        checked++;
        int? under;
        for (final t in tilesOf(e)) {
          if (t.alpha >= 0.5 && x >= t.x && x < t.x + t.side && y >= t.y && y < t.y + t.side) under = t.index;
        }
        if (under != photo) fail('$photo was under the fingers, now $under: $what side ${e.info.side}');
      });
    });
    expect(checked, greaterThan(20000));
  });

  test('the anchor follows the fingers up and down', () {
    var checked = 0;
    everywhere((e, x, y, s, what) {
      run(e, x, y, s, frame: (_, _) {
        final c = e.cfg, z = e.zoom!, side = e.info.side;
        final (lo, hi) = bracket(side, c);
        for (final l in [lo, hi]) {
          final o = freeOffset(c, z, l);
          if (z.anchors[l] != z.anchor || o < 0 || o > c.maxOffset(l, z.phases[l])) return;
        }
        checked++;
        final at = e.anchorCorner(side, z).$2 + z.relY * side;
        if ((at - z.fingerY).abs() > 0.01) fail('the fingers are at ${z.fingerY}, the photo at $at: $what');
      });
    });
    expect(checked, greaterThan(20000));
  });

  test('a zoom ends within the content, with a full first row, and back where it began if it returns', () {
    everywhere((e, x, y, s, what) {
      final before = e.rest;
      run(e, x, y, s);
      if (s.drift != 0) e.realignTop(1);
      expectSoundRest(e, what);
      final after = e.rest;
      if (const {'in-out', 'out-in'}.contains(s.name) && after.level == before.level &&
          (after.phase != before.phase || (after.offset - before.offset).abs() > 0.01)) {
        fail('(${before.phase}, ${before.offset}) became (${after.phase}, ${after.offset}): $what');
      }
    });
  });

  test('many zooms and scrolls near the top leave no gaps', () {
    final random = math.Random(0x5EED);
    for (final columns in [const [5, 3, 1], const [10, 5, 3, 1]]) {
      for (final count in [206, 7, 13, 26, 40, 61]) {
        final e = engine(1, 0, count: count, columns: columns);
        for (var k = 0; k < 400; k++) {
          final s = scripts[random.nextInt(scripts.length)];
          run(e, 2 + random.nextDouble() * 398, 140 + random.nextDouble() * 640, s, start: k * 10);
          if (s.drift != 0) e.realignTop(1);
          expectSoundRest(e, 'count $count zoom $k ${s.name}');
          if (k % 7 == 3) {
            e.offset = random.nextDouble() * 900;
            e.realignTop(3);
          }
        }
      }
    }
  });

  test('fingers back during the settle keep the picture still', () {
    for (final (x, y) in fingers) {
      final e = engine(0, 2000);
      final photo = e.indexAt(x, y);
      if (photo == null) continue;
      var t = 0.0;
      for (var k = 0; k < 3; k++) {
        final before = e.isZooming ? tilesOf(e) : null;
        e.beginPinch(x + k * 9, y - k * 7, t);
        if (before != null) {
          final now = tilesOf(e);
          expect([for (final d in now) (d.index, d.x, d.y, d.side)], [for (final d in before) (d.index, d.x, d.y, d.side)]);
        }
        for (var i = 1; i <= 20; i++) {
          e.pinchChanged(math.pow(k.isEven ? 1.6 : 0.7, i / 20).toDouble(), x + k * 9, y - k * 7);
          e.tick(t += 1 / 120);
        }
        e.release(0, 1);
        for (var i = 0; i < 6; i++) {
          e.tick(t += 1 / 120);
        }
        expect(e.isZooming, isTrue);
      }
      while (!e.tick(t += 1 / 120)!) {}
      expectSoundRest(e, 'finger $x, $y');
      expect(tilesOf(e).any((d) => d.index == photo), isTrue, reason: 'the photo left the screen: finger $x, $y');
    }
  });

  test('a new size or count ends the zoom and keeps the level', () {
    final e = engine(2, 900, columns: null)..beginPinch(200, 400, 0);
    e.configure(phone(20, columns: null));
    expect(e.isZooming, isFalse);
    expect(e.rest.level, 2);
    expect(e.rest.offset, lessThanOrEqualTo(e.maxOffset));
    e.configure(phone(0, columns: null));
    expect(e.rest.offset, 0);
    expect(tilesOf(e), isEmpty);
    expect(e.indexAt(200, 400), isNull);
  });
}
