// The photo pages of the viewer, and the flight between a card or tile and full screen.
part of 'viewer_page.dart';

/// Smoothly zooms and un-crops the viewer's media from [sourceRect] on the underlying page
/// (a card in 浏览 or a square tile in 照片网格) into full screen on push, and back on pop.
class _ZoomFlight extends StatelessWidget {
  const _ZoomFlight({
    required this.animation,
    required this.dismiss,
    required this.item,
    required this.sourceRect,
    required this.sourceBorderRadius,
    required this.cropSource,
    required this.child,
  });

  final Animation<double> animation;
  /// Where an interactive dismiss drag holds the media: the flight back to the card starts there.
  final ValueListenable<_Dismiss> dismiss;
  final FeedItem item;
  final Rect? Function(FeedItem item)? sourceRect;
  final BorderRadius sourceBorderRadius;
  final bool cropSource;
  final Widget child;

  static Rect _fittedRect(Size bounds, double aspect) {
    if (bounds.isEmpty || aspect <= 0) return Offset.zero & bounds;
    final screenAspect = bounds.width / bounds.height;
    final double w, h;
    if (aspect > screenAspect) {
      w = bounds.width;
      h = w / aspect;
    } else {
      h = bounds.height;
      w = h * aspect;
    }
    return Rect.fromCenter(
      center: bounds.center(Offset.zero),
      width: w,
      height: h,
    );
  }

  @override
  Widget build(BuildContext context) {
    // Keep the widget tree depth (Opacity -> Transform -> ClipRRect -> child) strictly invariant
    // across raw = 0.0 .. 1.0 so PageView / _PhotoPage / VideoPage are NEVER unmounted or
    // remounted when the animation settles (raw >= 0.999), reverses, or finishes.
    return AnimatedBuilder(
      animation: Listenable.merge([animation, dismiss]),
      child: child,
      builder: (context, child) {
        final raw = animation.value.clamp(0.0, 1.0);
        final screen = MediaQuery.sizeOf(context);
        final fullRect = Offset.zero & screen;
        final drag = dismiss.value;

        double opacity = 1.0;
        // at rest (and while dragged): the media follows the finger and shrinks about its centre
        Matrix4 matrix = drag.offset == Offset.zero && drag.scale == 1
            ? Matrix4.identity()
            : (Matrix4.identity()
              ..translateByDouble(fullRect.center.dx + drag.offset.dx, fullRect.center.dy + drag.offset.dy, 0, 1)
              ..scaleByDouble(drag.scale, drag.scale, 1, 1)
              ..translateByDouble(-fullRect.center.dx, -fullRect.center.dy, 0, 1));
        Rect clipRect = fullRect;
        BorderRadius radius = BorderRadius.zero;
        Clip clipBehavior = Clip.none;

        if (raw < 0.999 && !screen.isEmpty) {
          final t = animation.status == AnimationStatus.reverse
              ? 1 - Curves.easeOutCubic.transform(1 - raw)
              : Curves.easeInOutCubic.transform(raw);
          final src = sourceRect?.call(item);
          if (src == null || src.isEmpty) {
            opacity = t;
            final s = (0.92 + 0.08 * t) * drag.scale;
            final c = fullRect.center;
            matrix = Matrix4.identity()
              ..translateByDouble(c.dx + drag.offset.dx, c.dy + drag.offset.dy, 0, 1)
              ..scaleByDouble(s, s, 1, 1)
              ..translateByDouble(-c.dx, -c.dy, 0, 1);
          } else {
            final sessionAspect = item.kind == MediaKind.video ? VideoSession.of(item.path).aspectRatio : null;
            final aspect = sessionAspect ??
                ((item.width > 0 && item.height > 0)
                    ? item.width / item.height
                    : item.cardAspectRatio);
            final dst = _fittedRect(screen, aspect);
            if (!dst.isEmpty) {
              // the full-screen end of the flight, moved and shrunk by a dismiss drag
              final endCenter = dst.center + drag.offset;
              final endScale = drag.scale;
              final scale0 = cropSource
                  ? math.max(src.width / dst.width, src.height / dst.height)
                  : math.min(src.width / dst.width, src.height / dst.height);
              final scale = ui.lerpDouble(scale0, endScale, t)!;
              final center = Offset.lerp(src.center, endCenter, t)!;

              final screenW = ui.lerpDouble(src.width, dst.width * endScale, t)!;
              final screenH = ui.lerpDouble(src.height, dst.height * endScale, t)!;
              clipRect = Rect.fromCenter(
                center: dst.center,
                width: screenW / scale,
                height: screenH / scale,
              );
              radius = BorderRadius.lerp(sourceBorderRadius, BorderRadius.zero, t)! / scale;
              clipBehavior = Clip.antiAlias;

              matrix = Matrix4.identity()
                ..translateByDouble(center.dx, center.dy, 0, 1)
                ..scaleByDouble(scale, scale, 1, 1)
                ..translateByDouble(-dst.center.dx, -dst.center.dy, 0, 1);
            }
          }
          if (animation.status == AnimationStatus.reverse && raw < 0.10) {
            opacity *= (raw / 0.10).clamp(0.0, 1.0);
          }
        }

        return Opacity(
          opacity: opacity,
          child: Transform(
            transform: matrix,
            child: ClipRRect(
              clipBehavior: clipBehavior,
              clipper: _RectClipper(clipRect, radius),
              child: child,
            ),
          ),
        );
      },
    );
  }
}

/// Renders a square grid thumbnail at the exact inner square of [item]'s fitted destination rect
/// so Frame 0 of expanding from a cropped square tile matches the tile pixel-for-pixel.
class _ThumbPreview extends StatelessWidget {
  const _ThumbPreview({required this.image, required this.item, required this.cropSquare});
  final ui.Image image;
  final FeedItem item;
  final bool cropSquare;

  @override
  Widget build(BuildContext context) {
    if (!cropSquare) {
      return SizedBox.expand(child: RawImage(image: image, fit: BoxFit.contain));
    }
    return LayoutBuilder(builder: (context, constraints) {
      final size = constraints.biggest;
      if (size.isEmpty) return const SizedBox.shrink();
      final aspect = (item.width > 0 && item.height > 0)
          ? item.width / item.height
          : item.cardAspectRatio;
      final dst = _ZoomFlight._fittedRect(size, aspect);
      final side = math.min(dst.width, dst.height);
      return Center(
        child: SizedBox.square(
          dimension: side,
          child: RawImage(image: image, fit: BoxFit.fill),
        ),
      );
    });
  }
}

class _RectClipper extends CustomClipper<RRect> {
  const _RectClipper(this.rect, this.radius);
  final Rect rect;
  final BorderRadius radius;

  @override
  RRect getClip(Size size) => radius.toRRect(rect);

  @override
  bool shouldReclip(_RectClipper old) => old.rect != rect || old.radius != radius;
}

/// One photo: pinch or double-tap to zoom; unzoomed, a tap or a swipe down closes the viewer.
class _PhotoPage extends StatefulWidget {
  const _PhotoPage({
    super.key,
    required this.item,
    required this.onZoomed,
    required this.onClose,
    required this.onTap,
    this.original,
    this.previewCacheWidth,
    this.thumbFallback,
    this.cropSource = false,
  });
  final FeedItem item;
  /// Zoomed in or whole again, and the page itself ([_PhotoPageState.zoomOut]).
  final void Function(bool zoomed, _PhotoPageState page) onZoomed;
  final VoidCallback onClose;
  /// A single tap: the viewer shows or hides its controls and the post's text.
  final VoidCallback onTap;
  /// The original's file, once it is known to be here.
  final String? original;
  final int? previewCacheWidth;
  final ui.Image? thumbFallback;
  final bool cropSource;

  @override
  State<_PhotoPage> createState() => _PhotoPageState();
}

class _PhotoPageState extends State<_PhotoPage> with SingleTickerProviderStateMixin {
  final _transform = TransformationController();
  late final AnimationController _anim = AnimationController(vsync: this, duration: const Duration(milliseconds: 220));
  Animation<Matrix4>? _zoomAnim;
  Offset _tapAt = Offset.zero;

  @override
  void initState() {
    super.initState();
    _transform.addListener(() {
      final zoomed = _zoomed;
      if (zoomed != _wasZoomed) {
        setState(() => _wasZoomed = zoomed);
        widget.onZoomed(zoomed, this);
      }
    });
    _anim.addListener(() {
      final a = _zoomAnim;
      if (a != null) _transform.value = a.value;
    });
  }

  @override
  void dispose() {
    _anim.dispose();
    _transform.dispose();
    super.dispose();
  }

  /// The photo has been drawn: it stays, zoomed as it is, until its original can take its place.
  /// (Going back to the tile's square for that moment, its sides would flash.)
  bool _drawn = false;
  /// Another try at a photo that could not be drawn before its original came.
  int _try = 0;

  @override
  void didUpdateWidget(_PhotoPage old) {
    super.didUpdateWidget(old);
    if (widget.original != old.original && !_drawn) _try++;
  }

  bool _wasZoomed = false;

  bool get _zoomed => _transform.value.getMaxScaleOnAxis() > 1.01;

  static int pixels(BuildContext context) => (MediaQuery.sizeOf(context).longestSide * MediaQuery.devicePixelRatioOf(context)).ceil();
  static ImageProvider image(FeedItem item, int px) {
    final vp = item.offloaded ? OffloadSupport.viewPath(item.media_id) : null;
    return mediaImage(vp?.path ?? item.path, cacheWidth: px.clamp(512, 4096), maxSide: 4096);
  }

  /// Quickly back to the whole photo, wherever it was moved to.
  void zoomOut(VoidCallback done) {
    void whole() {
      if (mounted) _transform.value = Matrix4.identity();
      done();
    }

    if (MediaQuery.disableAnimationsOf(context)) return whole();
    _zoomAnim = Matrix4Tween(begin: _transform.value, end: Matrix4.identity()).animate(CurvedAnimation(parent: _anim, curve: Curves.easeInOut));
    _anim.value = 0;
    // (also when a finger stops it on the way)
    _anim.animateTo(1, duration: const Duration(milliseconds: 180)).whenCompleteOrCancel(whole);
  }

  void _doubleTap() {
    final end = _zoomed
        ? Matrix4.identity()
        : (Matrix4.identity()
          ..translateByDouble(-_tapAt.dx * 1.5, -_tapAt.dy * 1.5, 0, 1)
          ..scaleByDouble(2.5, 2.5, 1, 1));
    _zoomAnim = Matrix4Tween(begin: _transform.value, end: end).animate(CurvedAnimation(parent: _anim, curve: Curves.easeOutCubic));
    _anim.forward(from: 0);
  }

  @override
  Widget build(BuildContext context) {
    final px = pixels(context);
    return GestureDetector(
      onTap: widget.onTap,
      onDoubleTapDown: (d) => _tapAt = d.localPosition,
      onDoubleTap: _doubleTap,
      // a swipe down (and in from a side edge) is the viewer's interactive dismiss
      child: MouseRegion(
        cursor: _zoomed ? SystemMouseCursors.grab : MouseCursor.defer,
        child: InteractiveViewer(
            panEnabled: _zoomed,
            transformationController: _transform,
            onInteractionStart: (_) => _anim.stop(),
            maxScale: 6,
            child: SizedBox.expand(
              child: Image(
                key: ValueKey(_try),
                image: image(widget.item, px),
                fit: BoxFit.contain,
                gaplessPlayback: true,
                frameBuilder: (context, child, frame, wasSynchronouslyLoaded) {
                  if (wasSynchronouslyLoaded || frame != null) _drawn = true;
                  if (_drawn) return child;
                  final cardPx = widget.previewCacheWidth;
                  if (cardPx != null) {
                    return SizedBox.expand(
                      child: Image(
                        // (an offloaded photo's file is gone: its preview, as `image` reads it)
                        image: mediaImage((widget.item.offloaded ? OffloadSupport.viewPath(widget.item.media_id)?.path : null) ?? widget.item.path, cacheWidth: cardPx, maxSide: 2048),
                        fit: BoxFit.contain,
                        gaplessPlayback: true,
                      ),
                    );
                  }
                  final thumb = widget.thumbFallback;
                  if (thumb != null) {
                    return _ThumbPreview(
                      image: thumb,
                      item: widget.item,
                      cropSquare: widget.cropSource,
                    );
                  }
                  return child;
                },
                errorBuilder: (_, _, _) => const Icon(Icons.broken_image_outlined, color: Colors.white54, size: 56),
              ),
            ),
          ),
        ),
    );
  }
}
