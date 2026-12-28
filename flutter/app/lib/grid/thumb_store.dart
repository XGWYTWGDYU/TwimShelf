import 'dart:async';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:tl_core/tl_core.dart';

import '../platform/video.dart';
import '../widgets/media_image.dart';
import '../platform/os.dart';
import '../platform/files.dart';

/// Square thumbnails of media for the grids, as the native `GridThumbnails` does it:
///
/// * three sizes — a **small** one for the middle zoom levels, a **large** one only for tiles
///   that get big, drawn over the small one once ready, and a **tiny** one for the densest level,
///   where hundreds are on screen at once (the small one's file, decoded smaller);
/// * made (decoded, oriented, cropped, cached as JPEG on disk) by the Rust core in a few
///   background isolates, then decoded by the engine at the size needed;
/// * [image] answers at once with what is at hand — a frame never waits. What a frame lacks is
///   asked for in drawing order; asks the next frame no longer makes are dropped before they
///   start, so a fast scroll decodes what is on screen now rather than a backlog;
/// * a memory budget, least recently drawn first out.
class ThumbStore {
  ThumbStore._(this._cacheDir, this._workers);

  static Future<ThumbStore> create() async {
    final base = OS.environment['TL_LIBRARY_DIR'] != null
        ? '${OS.environment['TL_LIBRARY_DIR']}${OS.pathSeparator}.thumbs'
        : '${(await getApplicationCacheDirectory()).path}${OS.pathSeparator}GridThumbnails';
    await ensureDirectory(base);
    HeifFileImage.cacheDir = base;
    final n = math.max(2, math.min(4, OS.numberOfProcessors - 2));
    final workers = await Future.wait([for (var i = 0; i < n; i++) _Worker.spawn()]);
    return ThumbStore._(base, workers);
  }

  final String _cacheDir;
  /// Where the thumbnails and video posters are cached (the feed's video cards share it).
  String get cacheDir => _cacheDir;
  final List<_Worker> _workers;

  /// Pixel sides of the sizes.
  int tinySide = 128;
  int smallSide = 384;
  int largeSide = 1280;

  /// Bytes of decoded images kept (RGBA).
  int budget = 192 << 20;
  int _bytes = 0;
  /// Counts drawn frames: what a frame drew is never evicted while it may still be on screen.
  int _frame = 0;
  final _entries = <String, _Entry>{};
  final Set<String> _failed = {};
  final Set<String> _videos = {};
  final Set<(String, _Size)> _running = {};
  final Set<_Worker> _active = {};
  final Map<String, FeedItem> _videoItems = {};
  final Set<String> _nearby = {};
  /// More known videos than this: those neither near the screen nor loaded are forgotten (they
  /// come back with the next frame that draws them).
  static const _maxVideoItems = 2048;
  bool _disposed = false;
  int _generation = 0;

  @visibleForTesting
  int loads = 0;
  @visibleForTesting
  int get decodedBytes => _bytes;
  @visibleForTesting
  bool hasImage(String id) => _entries[id]?.images[_Size.small] != null;
  /// In drawing order (a set keeps it).
  final Set<(String, _Size)> _wanted = {};

  /// A picture arrived: the grid draws again.
  final Set<VoidCallback> _loadedListeners = {};
  void addLoadedListener(VoidCallback f) => _loadedListeners.add(f);
  void removeLoadedListener(VoidCallback f) => _loadedListeners.remove(f);
  void _notifyLoaded() {
    for (final f in _loadedListeners.toList()) {
      f();
    }
  }

  /// A media could not be decoded (the app marks it damaged).
  void Function(String mediaId)? onFailed;

  /// Sizes for a screen scale: the small one covers a middle-level tile (about 134 logical
  /// pixels at any window width), the large one the biggest tiles, the tiny one the densest
  /// level's (about 40).
  void setScale(double scale) {
    final s = (((134 * scale) / 64).ceil() * 64).clamp(128, 512);
    if (s == smallSide) return;
    smallSide = s;
    tinySide = (s / 3.5 / 32).ceil() * 32;
    largeSide = (s * 3.4 / 128).ceil() * 128;
    clear();
  }

  /// A new frame begins: what the last one lacked no longer counts.
  void beginFrame() {
    _frame++;
    _wanted.clear();
    _nearby.clear();
  }

  bool isFailed(String id) => _failed.contains(id);

  /// The decoded thumbnail already in memory for [id], without queueing a load.
  ui.Image? peek(String id) => _entries[id]?.best(_Size.large);

  /// The size a tile [pixels] wide is drawn with.
  _Size _sizeFor(double pixels) => pixels > smallSide * 1.3
      ? _Size.large
      : pixels > tinySide * 1.3
          ? _Size.small
          : _Size.tiny;

  /// The best image at hand for a tile [pixels] wide; asks for what is missing.
  ui.Image? image(String id, double pixels, {FeedItem? item}) {
    if (item?.kind == MediaKind.video) {
      _videos.add(id);
      _videoItems[id] = item!;
    }
    _nearby.add(id);
    final e = _entries.remove(id);
    if (e != null) {
      _entries[id] = e; // most recently used last
      e.drawnIn = _frame;
    }
    final size = _sizeFor(pixels);
    if (!(e?.has(size) ?? false)) {
      // a big tile shows the small picture until its own is there
      if (size == _Size.large && e?.images[_Size.small] == null) _want(id, _Size.small);
      _want(id, size);
    }
    return e?.best(size);
  }

  void _want(String id, _Size size) {
    if (_failed.contains(id) || (_videos.contains(id) && !_videoItems.containsKey(id)) || _running.contains((id, size))) return;
    _wanted.add((id, size));
  }

  /// Protect a viewport margin and queue its thumbnails after visible tiles: small ones, or tiny
  /// ones where the tiles are [pixels] wide and need no more.
  void prefetch(FeedItem item, {double pixels = double.infinity}) {
    final id = item.media_id;
    _nearby.add(id);
    if (item.kind == MediaKind.video) {
      _videos.add(id);
      _videoItems[id] = item;
    }
    final size = _sizeFor(pixels) == _Size.tiny ? _Size.tiny : _Size.small;
    if (!(_entries[id]?.has(size) ?? false)) _want(id, size);
  }

  /// Starts what the frame lacks, up to the free workers (call after drawing a frame).
  void endFrame() {
    if (_disposed) return;
    // pictures that have left the screen may go now
    _trim();
    if (_videoItems.length > _maxVideoItems) {
      _videoItems.removeWhere((id, _) => !_nearby.contains(id) && !_entries.containsKey(id));
      _videos.removeWhere((id) => !_videoItems.containsKey(id));
    }
    for (final w in _workers) {
      if (_active.contains(w) || _wanted.isEmpty) continue;
      final next = _wanted.first;
      _wanted.remove(next);
      _start(w, next.$1, next.$2);
    }
  }

  Future<void> _start(_Worker w, String id, _Size size) async {
    _running.add((id, size));
    _active.add(w);
    final generation = _generation;
    loads++;
    final side = size == _Size.large ? largeSide : smallSide;
    try {
      final video = _videoItems[id];
      // an offloaded video's file is on other devices: the core makes its square from its poster
      final r = video == null || video.offloaded
          ? await w.run(id, side, _cacheDir)
          : await videoPoster(video, side, _cacheDir, together: [smallSide, largeSide]);
      if (_disposed || generation != _generation) return;
      if (r == 'video') {
        _videos.add(id);
      } else if (r == _Worker.notMade) {
        // says nothing of the media: no picture for now, and no mark on it
        _failed.add(id);
      } else if (r == null) {
        _failed.add(id);
        // a video poster depends on the device's decoders, and says nothing about the file
        if (video == null) onFailed?.call(id);
      } else {
        final bytes = await readFileBytes(r);
        final decoded = size == _Size.tiny ? tinySide : side;
        final codec = await ui.instantiateImageCodec(bytes, targetWidth: decoded, targetHeight: decoded);
        late final ui.FrameInfo frame;
        try {
          frame = await codec.getNextFrame();
        } finally {
          codec.dispose();
        }
        if (_disposed || generation != _generation) {
          frame.image.dispose();
          return;
        }
        final e = _entries.remove(id) ?? _Entry();
        // a replaced picture's bytes go before the new ones count (the total never drifts up)
        _bytes -= e.drop(size);
        e.images[size] = frame.image;
        e.drawnIn = _frame;
        _entries[id] = e;
        _bytes += _bytesOf(frame.image);
        _trim();
        _notifyLoaded();
      }
    } catch (_) {
      // the cache file could not be read or shown: nothing is known about the media itself
      if (!_disposed && generation == _generation) _failed.add(id);
    } finally {
      _active.remove(w);
      _running.remove((id, size));
      if (!_disposed && generation != _generation) _notifyLoaded();
      endFrame(); // the worker is free: go on with what the last frame lacked
    }
  }

  /// Least recently drawn first out, down to the budget — but never a picture drawn in this frame
  /// or the last (it is on screen: taking it would blank a tile and load it again, over and over).
  /// When what is on screen alone exceeds the budget, the cache stays over it for now.
  void _trim() {
    if (_bytes <= budget) return;
    // Large zoom detail is expendable before the small scroll-back image.
    for (final entry in _entries.entries) {
      if (_bytes <= budget) break;
      final e = entry.value;
      if (e.drawnIn >= _frame - 1 || _nearby.contains(entry.key)) continue;
      _bytes -= e.drop(_Size.large);
    }
    final old = [for (final MapEntry(:key, :value) in _entries.entries) if (value.drawnIn < _frame - 1 && !_nearby.contains(key)) key];
    for (final k in old) {
      if (_bytes <= budget) break;
      _bytes -= _entries.remove(k)!.dropAll();
    }
  }

  void clear() {
    _generation++;
    _wanted.clear();
    _nearby.clear();
    _failed.clear();
    _videos.clear();
    _videoItems.clear();
    for (final e in _entries.values) {
      e.dropAll();
    }
    _entries.clear();
    _bytes = 0;
  }

  void dispose() {
    _disposed = true;
    _loadedListeners.clear();
    onFailed = null;
    clear();
    for (final w in _workers) {
      w.close();
    }
  }
}

enum _Size { tiny, small, large }

/// The decoded size (RGBA) the budget counts.
int _bytesOf(ui.Image i) => i.width * i.height * 4;

class _Entry {
  final images = <_Size, ui.Image>{};

  /// Whether [size] or a bigger one is there.
  bool has(_Size size) => images.keys.any((s) => s.index >= size.index);

  /// What a tile that wants [size] shows: the smallest picture that is enough, else the biggest.
  ui.Image? best(_Size size) {
    for (var i = size.index; i < _Size.values.length; i++) {
      if (images[_Size.values[i]] case final image?) return image;
    }
    for (var i = size.index - 1; i >= 0; i--) {
      if (images[_Size.values[i]] case final image?) return image;
    }
    return null;
  }

  /// Lets a picture go; the bytes that frees.
  int drop(_Size size) {
    final image = images.remove(size);
    if (image == null) return 0;
    final bytes = _bytesOf(image);
    image.dispose();
    return bytes;
  }

  int dropAll() => _Size.values.fold(0, (n, s) => n + drop(s));

  /// The frame that last drew it.
  int drawnIn = 0;
}

/// A background isolate making thumbnails with the core, one at a time.
class _Worker {
  _Worker(this._send, this._port, this._replies);
  final SendPort? _send;
  final ReceivePort? _port;
  final Stream<dynamic>? _replies;

  static Future<_Worker> spawn() async {
    final port = ReceivePort();
    await Isolate.spawn(_main, port.sendPort);
    final replies = port.asBroadcastStream();
    final send = await replies.first as SendPort;
    return _Worker(send, port, replies);
  }

  /// The answer when the thumbnail could not be made for another reason than the media (a cache
  /// folder that cannot be written, a full disk).
  static const notMade = 'not-made';

  /// The thumbnail's file path, 'video', [notMade], or null when the media cannot be decoded.
  Future<String?> run(String id, int side, String dir) async {
    if (_send == null) return coreRunAsync(() => _make(id, side, dir));
    final reply = _replies!.first;
    _send.send((id, side, dir));
    return await reply as String?;
  }

  void close() {
    _send?.send(null);
    _port?.close();
  }

  static String? _make(String id, int side, String dir) {
    try {
      final r = Core.thumbnail(id, side, dir);
      return switch (r) { ThumbnailImage(:final path) => path, ThumbnailVideo() => 'video' };
    } on ThumbnailNotDecodable {
      return null;
    } catch (_) {
      return notMade;
    }
  }

  static void _main(SendPort out) {
    final inbox = ReceivePort();
    out.send(inbox.sendPort);
    inbox.listen((msg) {
      if (msg == null) {
        inbox.close();
        return;
      }
      final (id, side, dir) = msg as (String, int, String);
      out.send(_make(id, side, dir));
    });
  }
}
