import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import '../actions/share_media.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:tl_core/tl_core.dart';

import '../app/library.dart';
import '../app/status_bar.dart';
import '../app/prefs.dart';
import '../l10n/l10n.dart';
import '../platform/video.dart';
import '../services/offload_support.dart';
import 'video_page.dart';
import '../widgets/media_image.dart';
import 'viewer_tags.dart';
import '../widgets/menus.dart';
import '../widgets/text_menu.dart';
import '../app/activity.dart';

part 'viewer_gestures.dart';
part 'viewer_photo.dart';
part 'viewer_caption.dart';

/// The full-screen viewer over a list (a grid's, 浏览's), as the native one:
///  * opens with a smooth zoom transition from the tapped card or grid tile, and shrinks back
///    into the current item's card or tile on close ([push]'s `cut`: in and out at once)
///  * swipe sideways in the middle of the screen through every photo and video of the list (a
///    video whose drags are on keeps the sideways swipe for seeking: its arrows turn the page);
///    ← → on a keyboard
///  * as native, the media follows the finger out: a swipe in from either side edge, or a swipe
///    down (a photo, or a video whose drags are off), shrinks it and clears the background; let
///    go far or fast enough and it zooms back into its card, otherwise it springs back
///  * a photo zooms with a pinch or a double tap; a tap closes it
///  * the post's caption over the bottom (cut to three lines, a tap opens all of it), under one
///    shade with the bar: share, close; above the text, where the media is among its post's
///    (dots, or the post's photos as small squares to tap or slide along)
///  * the tags button opens the media's tags: from the bottom, or beside the media on a tablet held
///    sideways; the media makes room, and no page is turned until they are closed
///  * keys: Esc closes (the tags first), Space plays or pauses, ↑ ↓ the volume
class ViewerPage extends StatefulWidget {
  const ViewerPage({
    super.key,
    required this.library,
    required this.items,
    required this.index,
    this.sourceRect,
    this.sourceBorderRadius = const BorderRadius.all(Radius.circular(12)),
    this.cropSource = false,
    this.previewCacheWidth,
    this.routeAnimation,
  });

  final LibraryModel library;
  final List<FeedItem> items;
  final int index;
  /// Where [item] currently sits on the underlying page (浏览 or 照片网格), in global screen
  /// coordinates, for the zoom-in and zoom-out transition.
  final Rect? Function(FeedItem item)? sourceRect;
  final BorderRadius sourceBorderRadius;
  /// True when the source crops the media to fill its rect (a square grid tile).
  final bool cropSource;
  /// Optional cacheWidth used by the source card, so the already-decoded image shows on frame 0.
  final int? Function(String mediaId)? previewCacheWidth;
  final Animation<double>? routeAnimation;

  /// The `media_id` currently shown in the open viewer (so the underlying card or grid tile hides
  /// its own copy while the viewer zooms out of or back into it).
  static final activeMediaId = ValueNotifier<String?>(null);

  /// The viewer that set [activeMediaId]: one opened while the last is still zooming out owns it,
  /// and the closing one must not clear it under the new one (its tile would show twice).
  static Object? _activeOwner;

  /// Pushes [ViewerPage] with a zoom transition from and back to [sourceRect]; with [cut] it
  /// comes and goes at once, with no transition (浏览).
  static Future<void> push(
    BuildContext context, {
    required LibraryModel library,
    required List<FeedItem> items,
    required int index,
    Rect? Function(FeedItem item)? sourceRect,
    BorderRadius sourceBorderRadius = const BorderRadius.all(Radius.circular(12)),
    bool cropSource = false,
    int? Function(String mediaId)? previewCacheWidth,
    bool cut = false,
  }) {
    final safeIndex = index.clamp(0, math.max<int>(0, items.length - 1));
    return Navigator.of(context, rootNavigator: true).push<void>(
      PageRouteBuilder<void>(
        opaque: false,
        barrierColor: Colors.transparent,
        // quick, as Photos: a tap on the grid while it zooms out is answered (the closing route
        // takes no taps), and opens the next viewer
        transitionDuration: cut ? Duration.zero : const Duration(milliseconds: 140),
        reverseTransitionDuration: cut ? Duration.zero : const Duration(milliseconds: 125),
        pageBuilder: (context, animation, secondaryAnimation) => ViewerPage(
          library: library,
          items: items,
          index: safeIndex,
          sourceRect: cut ? null : sourceRect,
          sourceBorderRadius: sourceBorderRadius,
          cropSource: cropSource,
          previewCacheWidth: previewCacheWidth,
          routeAnimation: animation,
        ),
      ),
    );
  }

  @override
  State<ViewerPage> createState() => _ViewerPageState();
}

class _ViewerPageState extends State<ViewerPage> with SingleTickerProviderStateMixin {
  late final PageController _pages = PageController(initialPage: widget.index);

  /// The interactive dismiss (a swipe down, or a swipe in from a side edge): the media follows
  /// the finger and shrinks, the background clears; let go far or fast enough and the viewer
  /// zooms back into the card from where the finger left it, otherwise it springs back.
  final _dismiss = ValueNotifier<_Dismiss>(_Dismiss.none);
  final _dismissProgress = ValueNotifier<double>(0);
  late final AnimationController _springBack = AnimationController(vsync: this, duration: const Duration(milliseconds: 240));
  Offset _rawOffset = Offset.zero;
  Offset _springFrom = Offset.zero;
  bool _dragFromEdge = false;
  int _edgeDir = 1;
  BuildContext? _expandedCaption;

  static double _edgeWidthFor(double screenWidth) => (screenWidth * 0.10).clamp(32.0, 48.0);
  late int _index = widget.index;
  final _videos = <String, GlobalKey<VideoPageState>>{};
  final _favoriteOverrides = <String, bool>{};
  bool _zoomed = false;
  final _shareAnchor = GlobalKey();

  FeedItem get _item => widget.items[_index];

  // ---- the tags of the media on screen

  bool _tagsOpen = false;
  /// The tags as they are now, where they are no longer the item's.
  final _tagsNow = <String, List<TagView>>{};
  final _keys = FocusNode(debugLabel: 'viewer');
  List<TagView> _tagsOf(FeedItem i) => _tagsNow[i.media_id] ?? i.tags;

  void _toggleTags() => _tagsOpen ? _closeTags() : _openTags();

  void _openTags() {
    if (_tagsOpen || _closing || widget.items.isEmpty) return;
    _video?.straighten();
    // a page still on its way arrives at once: the tags are of the one that stays
    final to = _heading;
    if (to != null) {
      _heading = null;
      _pages.jumpToPage(to);
    }
    _tagsAtOnce = false;
    setState(() => _tagsOpen = _tagsGround = true);
  }

  void _closeTags() {
    if (!_tagsOpen) return;
    setState(() => _tagsOpen = false);
    _keys.requestFocus();
  }
  bool get _isVideo => _item.kind == MediaKind.video;
  /// A video with its player: an offloaded one still fetching (or that could not be) shows its
  /// poster with the photo's bars (close, share, favorite) and turns like a photo until it plays.
  bool get _videoPlays => _isVideo && (!_item.offloaded || _ensuredPaths.containsKey(_item.media_id));
  bool _isFavorited(FeedItem i) => _favoriteOverrides[i.media_id] ?? i.favorite;

  Future<void> _toggleFavorite() async {
    final item = _item;
    final next = !_isFavorited(item);
    setState(() => _favoriteOverrides[item.media_id] = next);
    HapticFeedback.lightImpact();
    try {
      await Core.actionAsync(next ? ActionKind.favorite : ActionKind.unfavorite, media: [item.media_id]);
      unawaited(widget.library.refresh());
    } catch (_) {
      if (mounted) setState(() => _favoriteOverrides[item.media_id] = !next);
    }
  }

  VideoPageState? get _video => _isVideo ? _videoKey(_item).currentState : null;

  GlobalKey<VideoPageState> _videoKey(FeedItem i) => _videos.putIfAbsent(i.media_id, GlobalKey<VideoPageState>.new);

  /// A video on screen turned on its own (its rotate button, auto-landscape): no paging while it
  /// is (a swipe would cross the turned picture). The app's orientation is never changed.
  bool _turned = false;
  String? _heldMediaId;
  final _ensuredPaths = <String, String>{};
  ValueNotifier<bool>? _ensureCancel;
  double? _ensureProgress;
  String? _ensureError;
  bool _ensureRunning = false;

  void _holdMedia(String? id) {
    if (_heldMediaId == id) return;
    final prev = _heldMediaId;
    if (prev != null) {
      try { Core.mediaHold(prev, false); } catch (_) {}
    }
    _heldMediaId = id;
    if (id != null) {
      try {
        Core.mediaHold(id, true);
        Core.mediaUsed(id);
      } catch (_) {}
    }
  }

  void _startEnsureForCurrent() {
    _ensureCancel?.value = true;
    _ensureCancel = null;
    if (widget.items.isEmpty) return;
    final item = _item;
    if (_ensuredPaths.containsKey(item.media_id)) {
      if (mounted) setState(() { _ensureRunning = false; _ensureError = null; _ensureProgress = null; });
      return;
    }
    final vp = OffloadSupport.viewPath(item.media_id);
    if (vp != null && vp.original) {
      _ensuredPaths[item.media_id] = vp.path;
      // back already (fetched for something else): its card does not know yet
      if (item.offloaded) unawaited(widget.library.refresh());
      if (mounted) setState(() { _ensureRunning = false; _ensureError = null; _ensureProgress = null; });
      return;
    }
    final cancel = ValueNotifier(false);
    _ensureCancel = cancel;
    setState(() { _ensureRunning = true; _ensureError = null; _ensureProgress = 0.05; });
    OffloadSupport.ensureOriginal(
      item.media_id,
      cancelled: cancel,
      onProgress: (st) {
        if (!mounted || cancel.value) return;
        setState(() => _ensureProgress = st.progress ?? _ensureProgress);
      },
    ).then((outcome) {
      if (!mounted || cancel.value) return;
      switch (outcome.kind) {
        case EnsureOutcomeKind.done:
          if (outcome.path != null) _ensuredPaths[item.media_id] = outcome.path!;
          widget.library.refresh();
          setState(() { _ensureRunning = false; _ensureError = null; _ensureProgress = null; });
        case EnsureOutcomeKind.unavailable:
          setState(() { _ensureRunning = false; _ensureError = L('offload.unavailable'); _ensureProgress = null; });
        case EnsureOutcomeKind.failed:
          setState(() { _ensureRunning = false; _ensureError = L('offload.failed'); _ensureProgress = null; });
        case EnsureOutcomeKind.cancelled:
          setState(() { _ensureRunning = false; _ensureProgress = null; });
      }
    });
  }

  @override
  void initState() {
    super.initState();
    if (widget.items.isNotEmpty) {
      _holdMedia(_item.media_id);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _startEnsureForCurrent();
      });
    }
    _springBack.addListener(_onSpringBack);
    widget.routeAnimation?.addListener(_onRouteAnimation);
    // the progress panel steps aside (after this frame: listeners may not rebuild during a build)
    scheduleMicrotask(() {
      immersivePages.value++;
      // If pushed without a zoom route animation, hide the source immediately.
      // With a route animation, _onRouteAnimation hides it once Frame 0 has painted (anim.value > 0)
      // so the source remains visible beneath Frame 0 and never flashes a blank slot.
      if (widget.routeAnimation == null && widget.items.isNotEmpty) {
        _claim(_item.media_id);
      }
    });
  }

  void _claim(String mediaId) {
    ViewerPage._activeOwner = this;
    ViewerPage.activeMediaId.value = mediaId;
  }

  /// Clears [ViewerPage.activeMediaId] only if this viewer set it.
  void _release() {
    if (ViewerPage._activeOwner != this) return;
    ViewerPage._activeOwner = null;
    ViewerPage.activeMediaId.value = null;
  }

  void _onRouteAnimation() {
    final anim = widget.routeAnimation;
    if (anim == null) return;
    if (anim.status == AnimationStatus.forward || anim.status == AnimationStatus.completed) {
      if (anim.value > 0.0 && widget.items.isNotEmpty && ViewerPage.activeMediaId.value != _item.media_id) {
        _claim(_item.media_id);
      }
    } else if (anim.status == AnimationStatus.reverse) {
      if (!_closing) {
        _closing = true;
        VideoSession.willCloseViewer();
        _video?.leaveForCard();
      }
      // Unhide the underlying card or grid tile during the animation tick just as the flying
      // media lands on top of it (t = 4 * 0.12^3 = 0.007), BEFORE the flying layer dissolves
      // and BEFORE the route is removed from the Overlay, eliminating any 1-frame blank flash.
      if (anim.value <= 0.12 && ViewerPage.activeMediaId.value != null) {
        _release();
      }
    } else if (anim.status == AnimationStatus.dismissed) {
      if (ViewerPage.activeMediaId.value != null) {
        _release();
      }
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // turned with the tags open: they close at once, and only the media turns
    final screen = MediaQuery.sizeOf(context), before = _screen;
    _screen = screen;
    if (_tagsOpen && before != null && ((screen.width > screen.height) != (before.width > before.height) || tagsBeside(screen) != tagsBeside(before))) {
      _tagsAtOnce = true;
      _tagsOpen = _tagsGround = false;
      _keys.requestFocus();
    }
    _prepareNeighbours();
  }

  /// The photos beside this one are decoded before they are turned to: otherwise the page slides
  /// in black and the picture appears after it.
  void _prepareNeighbours() {
    final px = _PhotoPageState.pixels(context);
    for (final i in [_index - 1, _index + 1]) {
      if (i < 0 || i >= widget.items.length || widget.items[i].kind == MediaKind.video) continue;
      precacheImage(_PhotoPageState.image(widget.items[i], px), context, onError: (_, _) {});
    }
  }

  void _turn(bool turned) {
    if (turned != _turned && mounted) setState(() => _turned = turned);
  }

  // ---- the interactive dismiss

  bool get _dismissBlocked => _tagsOpen || _closing || _zoomed || widget.items.isEmpty || (_video?.locked ?? false);

  void _setExpandedCaption(BuildContext? ctx, bool open) {
    if (open) {
      _expandedCaption = ctx;
    } else if (_expandedCaption == ctx) {
      _expandedCaption = null;
    }
  }

  bool _inExpandedCaption(Offset global) {
    final c = _expandedCaption;
    if (c == null || !c.mounted) return false;
    final box = c.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return false;
    return (box.localToGlobal(Offset.zero) & box.size).contains(global);
  }

  /// From a side edge: always (a photo, a video with or without its drags), unless zoomed in,
  /// the video is locked, or touching inside an expanded scrollable caption.
  /// In the middle a sideways swipe stays the pager's (or the video's seek).
  bool _edgeAllowed(Offset global) {
    if (_dismissBlocked) return false;
    final w = MediaQuery.sizeOf(context).width;
    if (w <= 0) return false;
    final edge = _edgeWidthFor(w);
    if (global.dx > edge && global.dx < w - edge) return false;
    return !_inExpandedCaption(global) && !_inStrip(global);
  }

  bool _edgeAccepts(Offset start, Offset moved) {
    final w = MediaQuery.sizeOf(context).width;
    final dir = start.dx <= w / 2 ? 1.0 : -1.0;
    final inward = moved.dx * dir;
    return inward > 6.0 && moved.dx.abs() > moved.dy.abs() * 0.9;
  }

  /// A swipe down: a photo (unzoomed) or a video whose drags are off; with its drags on, a
  /// vertical drag is the video's brightness or volume.
  bool _downAllowedAt(Offset global) {
    if (_dismissBlocked) return false;
    if (_videoPlays && !Prefs.instance.playerGesturesOff) return false;
    return !_inExpandedCaption(global) && !_inStrip(global);
  }

  bool _downAccepts(Offset start, Offset moved) =>
      moved.dy > 7.0 && moved.dy > moved.dx.abs() * 1.15;

  void _setDismiss(_Dismiss value) {
    _dismiss.value = value;
    _dismissProgress.value = value.progress;
  }

  _Dismiss _dismissFor(Offset raw) {
    final size = MediaQuery.sizeOf(context);
    final Offset visual;
    final double distance;
    final double extent;
    if (_dragFromEdge) {
      final inward = raw.dx * _edgeDir;
      final dampedDx = inward < 0 ? raw.dx * 0.28 : raw.dx;
      visual = Offset(dampedDx, raw.dy);
      distance = math.max(0.0, inward);
      extent = math.min(size.width * 0.50, 240.0);
    } else {
      final dampedDy = raw.dy < 0 ? raw.dy * 0.28 : raw.dy;
      visual = Offset(raw.dx, dampedDy);
      distance = math.max(0.0, raw.dy);
      extent = math.min(size.height * 0.45, 320.0);
    }
    final progress = extent <= 0 ? 0.0 : (distance / extent).clamp(0.0, 1.0);
    return _Dismiss(visual, 1.0 - 0.34 * progress, progress);
  }

  void _dismissStart(bool fromEdge, DragStartDetails d) {
    _springBack.stop();
    _dragFromEdge = fromEdge;
    if (fromEdge) {
      final w = MediaQuery.sizeOf(context).width;
      _edgeDir = d.globalPosition.dx <= w / 2 ? 1 : -1;
    }
    _rawOffset = _dismiss.value.offset;
  }

  void _dismissUpdate(DragUpdateDetails d) {
    if (_closing) return;
    _rawOffset += d.delta;
    _setDismiss(_dismissFor(_rawOffset));
  }

  void _dismissEnd(DragEndDetails d) {
    if (_closing) return;
    final size = MediaQuery.sizeOf(context);
    final v = d.velocity.pixelsPerSecond;
    final bool close;
    if (_dragFromEdge) {
      final inward = _rawOffset.dx * _edgeDir;
      final vx = v.dx * _edgeDir;
      final distThreshold = math.min(size.width * 0.18, 96.0);
      close = vx >= -250 && (inward > distThreshold || (vx > 320 && inward > 8));
    } else {
      final distThreshold = math.min(size.height * 0.12, 84.0);
      close = v.dy >= -250 && (_rawOffset.dy > distThreshold || (v.dy > 280 && _rawOffset.dy > 8));
    }
    if (close) {
      _close();
    } else {
      _dismissCancel();
    }
  }

  void _dismissCancel() {
    if (_closing || (_rawOffset == Offset.zero && _dismiss.value.offset == Offset.zero)) return;
    _springFrom = _rawOffset;
    _springBack.forward(from: 0);
  }

  void _onSpringBack() {
    final t = Curves.easeOutCubic.transform(_springBack.value);
    _rawOffset = Offset.lerp(_springFrom, Offset.zero, t)!;
    _setDismiss(_dismissFor(_rawOffset));
  }

  @override
  void dispose() {
    _ensureCancel?.value = true;
    _holdMedia(null);
    widget.routeAnimation?.removeListener(_onRouteAnimation);
    scheduleMicrotask(() {
      immersivePages.value--;
      _release();
      VideoSession.endViewer();
    });
    _pages.dispose();
    _keys.dispose();
    _springBack.dispose();
    _dismiss.dispose();
    _dismissProgress.dispose();
    super.dispose();
  }

  bool _closing = false;
  bool _tagsAtOnce = false;
  Size? _screen;
  /// Black behind the tags, until they have slid away: the page under the viewer would show at
  /// their round corners.
  bool _tagsGround = false;

  /// Where the page is heading while it moves: [_index] follows only halfway through a turn, and a
  /// step taken before that would aim at the same page again.
  int? _heading;

  void _step(int d) {
    if (!canTurnPages(tagsOpen: _tagsOpen)) return;
    final i = (_heading ?? _index) + d;
    if (i < 0 || i >= widget.items.length) return;
    _heading = i;
    _pages.animateToPage(i, duration: const Duration(milliseconds: 260), curve: Curves.easeOutCubic).whenComplete(() {
      if (_heading == i) _heading = null;
    });
  }

  void _close() {
    if (_closing) return;
    if (_tagsOpen) {
      // the media has the whole screen again before it goes back into its card
      _tagsAtOnce = true;
      _closeTags();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _close();
      });
      return;
    }
    _closing = true;
    _springBack.stop();
    VideoSession.willCloseViewer();
    _video?.leaveForCard();
    if (mounted) Navigator.of(context).pop();
  }

  /// [at]: where to open (a video's button, the mouse); otherwise at the photo bar's button.
  Future<void> _share([Rect? at]) async {
    final box = (_shareAnchor.currentContext?.findRenderObject() as RenderBox?);
    final origin = at ?? (box == null ? null : box.localToGlobal(Offset.zero) & box.size);
    final item = _item;
    final vp = OffloadSupport.viewPath(item.media_id);
    if (vp != null && vp.original) {
      await shareMedia(context, vp.path, anchor: origin);
      return;
    }
    final cancelled = ValueNotifier(false);
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (c) => AlertDialog(
        title: Text(L('offload.share.fetching')),
        content: const LinearProgressIndicator(),
        actions: [
          TextButton(
            onPressed: () { cancelled.value = true; Navigator.pop(c); },
            child: Text(L('common.cancel')),
          ),
        ],
      ),
    );
    final outcome = await OffloadSupport.ensureOriginal(item.media_id, cancelled: cancelled);
    if (!cancelled.value && mounted) Navigator.of(context).pop();
    if (cancelled.value || !mounted) return;
    if (outcome.kind == EnsureOutcomeKind.done && outcome.path != null) {
      _ensuredPaths[item.media_id] = outcome.path!;
      widget.library.refresh();
      await shareMedia(context, outcome.path!, anchor: origin);
    } else {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(L('offload.share.unavailable'))));
    }
  }

  /// A mouse: its back and forward buttons turn the page.
  void _pointerDown(PointerDownEvent e) {
    if (e.kind != PointerDeviceKind.mouse) return;
    if (e.buttons & kBackMouseButton != 0) _step(-1);
    if (e.buttons & kForwardMouseButton != 0) _step(1);
  }

  /// A video page's drags hold the sideways swipe (its arrows turn the page instead).
  /// A finger on a video's scrub bar: no paging until it lifts.
  bool _scrubTouch = false;
  bool get _pagingLocked => !canTurnPages(tagsOpen: _tagsOpen) || _zoomed || _scrubTouch || (_videoPlays && !Prefs.instance.playerGesturesOff);

  @override
  Widget build(BuildContext context) {
    final mq = MediaQuery.of(context);
    final screen = mq.size;
    // what the open tags take: the media and everything over it have the rest
    final beside = tagsBeside(screen);
    final tagsWidth = tagsWidthFor(screen.width) + mq.padding.right;
    final tagsHeight = tagsHeightFor(screen.height);
    final roomRight = _tagsOpen && beside ? tagsWidth : 0.0;
    // (a phone held sideways has no height to share: the tags cover it)
    final roomBottom = _tagsOpen && !beside && screen.height >= 600 ? tagsHeight : 0.0;
    final pad = mq.padding.copyWith(right: roomRight > 0 ? 0 : null, bottom: roomBottom > 0 ? 0 : null);
    final slide = _tagsAtOnce || MediaQuery.disableAnimationsOf(context) ? Duration.zero : const Duration(milliseconds: 260);
    final routeAnim = widget.routeAnimation;
    final Animation<double> flightAnim = routeAnim ?? kAlwaysCompleteAnimation;

    final Widget pager = Listener(
      onPointerDown: _pointerDown,
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onSecondaryTapUp: (d) => _share(d.globalPosition & Size.zero),
        child: PageView.builder(
          key: const ValueKey('viewerPages'),
          controller: _pages,
          physics: _pagingLocked || _turned ? const NeverScrollableScrollPhysics() : const PageScrollPhysics(),
          itemCount: widget.items.length,
          onPageChanged: (i) {
            setState(() {
              _index = i;
              _zoomed = false;
              _turned = false;
              _scrubTouch = false;
            });
            _claim(widget.items[i].media_id);
            _holdMedia(widget.items[i].media_id);
            _startEnsureForCurrent();
            _prepareNeighbours();
          },
          itemBuilder: (context, i) {
            final item = widget.items[i];
            final thumb = widget.library.thumbsIfReady?.peek(item.media_id);
            final thumbWidget = thumb == null
                ? null
                : _ThumbPreview(
                    image: thumb,
                    item: item,
                    cropSquare: widget.cropSource,
                  );
            if (item.kind == MediaKind.video) {
              final resolvedPath = _ensuredPaths[item.media_id];
              final vp = resolvedPath == null ? OffloadSupport.viewPath(item.media_id) : null;
              final readyPath = resolvedPath ?? (vp?.original == true ? vp!.path : null);
              // only its preview here (the original is on other devices): the same player shows
              // it under its controls, and plays the original once it has arrived
              if (readyPath != null) VideoSession.forItem(item, cacheDir: widget.library.thumbsIfReady?.cacheDir);
              final compactLandscapeVideo = screen.width > screen.height && screen.shortestSide < 600;
              return VideoPage(
                key: _videoKey(item),
                path: readyPath,
                previewPath: readyPath == null ? vp?.path : null,
                active: i == _index,
                caption: _hasCaption(item) || _strip(i) != null
                    ? _Caption(
                        key: ValueKey('cap-${item.post_id}'),
                        item: item,
                        header: _strip(i),
                        showScrim: !compactLandscapeVideo,
                        bottomInset: compactLandscapeVideo ? 0 : 12,
                        onExpandedChanged: _setExpandedCaption,
                      )
                    : null,
                onClose: _close,
                onStep: _step,
                onShare: _share,
                isFavorited: _isFavorited(item),
                onToggleFavorite: _toggleFavorite,
                tagCount: _tagsOf(item).length,
                onToggleTags: _toggleTags,
                sizeBesideTags: _tagsOpen ? screen : null,
                canPrevious: i > 0 && !_tagsOpen,
                canNext: i < widget.items.length - 1 && !_tagsOpen,
                onTurn: _turn,
                onScrubTouch: (on) { if (_scrubTouch != on) setState(() => _scrubTouch = on); },
                fallbackPreview: thumbWidget != null ? IgnorePointer(child: thumbWidget) : null,
                routeAnimation: routeAnim,
                dismissProgress: _dismissProgress,
                pager: _pages,
                pageIndex: i,
              );
            }
            return Stack(
              fit: StackFit.expand,
              children: [
                _PhotoPage(
                  key: ValueKey('photo-${item.media_id}-${_ensuredPaths[item.media_id] ?? "p"}'),
                  item: item,
                  previewCacheWidth: widget.previewCacheWidth?.call(item.media_id),
                  thumbFallback: thumb,
                  cropSource: widget.cropSource,
                  onZoomed: (z) {
                    if (i == _index && z != _zoomed) setState(() => _zoomed = z);
                  },
                  onClose: _close,
                  onTap: _toggleChrome,
                ),
              ],
            );
          },
        ),
      ),
    );

    final baseTheme = Theme.of(context);
    final scheme = baseTheme.brightness == Brightness.dark
        ? baseTheme.colorScheme
        : ColorScheme.fromSeed(seedColor: baseTheme.colorScheme.primary, brightness: Brightness.dark);
    final viewerTheme = baseTheme.copyWith(
      brightness: Brightness.dark,
      colorScheme: scheme,
      popupMenuTheme: menuThemeOf(scheme),
      // (a light app's own are dark)
      textTheme: baseTheme.textTheme.apply(bodyColor: scheme.onSurface, displayColor: scheme.onSurface),
      iconTheme: baseTheme.iconTheme.copyWith(color: scheme.onSurface),
    );
    const backdropColor = Colors.black;
    final photoStrip = _strip(_index, key: _stripKey);

    // A photo's controls float as on the desktop versions, in portrait as in landscape: Favorite
    // and Share in a capsule at the bottom right, the caption beside it with the post's strip
    // above its text (the black bottom dock is the video player's).
    final Widget landscapePhotoPill = Material(
      color: scheme.surfaceContainerHigh.withValues(alpha: 0.92),
      elevation: 4,
      shadowColor: Colors.black38,
      shape: StadiumBorder(side: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.45))),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          ViewerTagsButton(key: const ValueKey('viewerTags'), count: _tagsOf(_item).length, open: _tagsOpen, color: scheme.onSurface, onPressed: _toggleTags),
          IconButton(
            key: const ValueKey('viewerFavorite'),
            color: _isFavorited(_item) ? const Color(0xFFF5B800) : scheme.onSurface,
            tooltip: _isFavorited(_item) ? L('common.unfavorite') : L('common.favorite'),
            icon: Icon(_isFavorited(_item) ? Icons.star : Icons.star_border, size: 20),
            onPressed: _toggleFavorite,
          ),
          IconButton(
            key: _shareAnchor,
            color: scheme.onSurface,
            tooltip: L('viewer.share'),
            icon: const Icon(Icons.ios_share, size: 20),
            onPressed: _share,
          ),
        ]),
      ),
    );

    // a tap on a photo puts these away (a video's controls are its own)
    final tappedAway = _chromeHidden && !_videoPlays;
    Widget fadeChrome(Widget child) => IgnorePointer(
          ignoring: tappedAway,
          child: AnimatedOpacity(
            opacity: tappedAway ? 0 : 1,
            duration: const Duration(milliseconds: 200),
            child: AnimatedBuilder(
              animation: Listenable.merge([flightAnim, _dismiss]),
              child: child,
              builder: (context, c) => Opacity(
                opacity: Curves.easeIn.transform(((flightAnim.value - 0.25) / 0.75).clamp(0.0, 1.0)) *
                    (1 - _dismiss.value.progress * 4).clamp(0.0, 1.0),
                child: c,
              ),
            ),
          ),
        );

    return Theme(
      data: viewerTheme,
      child: PopScope(
        // (the system's back closes the tags first)
        canPop: !_tagsOpen,
        onPopInvokedWithResult: (didPop, _) {
          if (didPop) {
            _springBack.stop();
            VideoSession.willCloseViewer();
            _video?.leaveForCard();
            if (widget.routeAnimation == null) {
              _release();
            }
          } else {
            _closeTags();
          }
        },
      child: AnimatedBuilder(
        animation: Listenable.merge([flightAnim, _dismiss]),
        builder: (context, page) => AnnotatedRegion<SystemUiOverlayStyle>(
          // (the page's own again once more of it shows than of the viewer's black)
          value: statusBarOver(flightAnim.value > 0.5 && _dismiss.value.progress < 0.5 ? Brightness.dark : baseTheme.brightness),
          child: page!,
        ),
      child: Scaffold(
        backgroundColor: Colors.transparent,
        // the keyboard comes up under the tags, not under the media
        resizeToAvoidBottomInset: false,
        body: Stack(fit: StackFit.expand, children: [
          if (_tagsOpen || (_tagsGround && !_tagsAtOnce)) const ColoredBox(key: ValueKey('viewerTagsGround'), color: Colors.black),
          AnimatedPositioned(
            duration: slide,
            curve: Curves.easeOutCubic,
            left: 0,
            top: 0,
            right: roomRight,
            bottom: roomBottom,
            child: MediaQuery(
              data: mq.copyWith(size: Size(screen.width - roomRight, screen.height - roomBottom), padding: pad),
      child: CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () => _tagsOpen ? _closeTags() : _close(),
        const SingleActivator(LogicalKeyboardKey.arrowLeft): () => _step(-1),
        const SingleActivator(LogicalKeyboardKey.arrowRight): () => _step(1),
        const SingleActivator(LogicalKeyboardKey.space): () => _video?.togglePlay(),
        const SingleActivator(LogicalKeyboardKey.arrowUp): () => _video?.stepVolume(1),
        const SingleActivator(LogicalKeyboardKey.arrowDown): () => _video?.stepVolume(-1),
      },
        child: Focus(
          focusNode: _keys,
          autofocus: true,
            child: Stack(children: [
              Positioned.fill(
                child: AnimatedBuilder(
                  animation: Listenable.merge([flightAnim, _dismiss]),
                  builder: (context, _) => ColoredBox(
                    color: backdropColor.withValues(
                      alpha: Curves.easeOut.transform(flightAnim.value.clamp(0.0, 1.0)) * (1 - _dismiss.value.progress),
                    ),
                  ),
                ),
              ),
              Positioned.fill(
                child: _ZoomFlight(
                  animation: flightAnim,
                  dismiss: _dismiss,
                  item: _item,
                  sourceRect: routeAnim == null ? null : widget.sourceRect,
                  sourceBorderRadius: widget.sourceBorderRadius,
                  cropSource: widget.cropSource,
                  child: pager,
                ),
              ),
              if (_ensureRunning)
                Positioned(
                  top: pad.top,
                  left: 0,
                  right: 0,
                  child: fadeChrome(LinearProgressIndicator(value: _ensureProgress, minHeight: 2)),
                ),
              if (_ensureError != null || _ensureRunning)
                Positioned(
                  top: pad.top + 12,
                  // clear of the back button at the top left (centred: as far from the right)
                  left: 64,
                  right: 64,
                  child: fadeChrome(
                    Center(
                      child: Material(
                        color: Colors.black87,
                        // outlined: on a black letterbox the fill alone loses its shape
                        shape: const StadiumBorder(side: BorderSide(color: Colors.white24)),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(Icons.cloud_download_outlined, color: Colors.white, size: 16),
                              const SizedBox(width: 8),
                              Flexible(
                                child: Text(
                                  _ensureError ?? L('offload.fetching'),
                                  style: const TextStyle(color: Colors.white, fontSize: 13),
                                ),
                              ),
                              if (_ensureError != null) ...[
                                const SizedBox(width: 8),
                                TextButton(
                                  style: TextButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 8), minimumSize: Size.zero, tapTargetSize: MaterialTapTargetSize.shrinkWrap),
                                  onPressed: _startEnsureForCurrent,
                                  child: Text(L('offload.retry')),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              if (!_videoPlays && (_hasCaption(_item) || photoStrip != null))
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  child: fadeChrome(_Caption(
                    key: ValueKey('cap-${_item.post_id}'),
                    item: _item,
                    header: photoStrip,
                    trailingInset: 180,
                    bottomInset: 12 + pad.bottom,
                    onExpandedChanged: _setExpandedCaption,
                  )),
                ),
              if (!_videoPlays)
                Positioned(
                  right: 16 + pad.right,
                  bottom: 12 + pad.bottom,
                  child: fadeChrome(landscapePhotoPill),
                ),
              // back, at the top left (a video page has its own)
              if (!_videoPlays)
                Positioned(
                  left: 12 + pad.left,
                  top: 12 + pad.top,
                  child: fadeChrome(ViewerBackButton(key: const ValueKey('photoClose'), onPressed: _close)),
                ),
              // Translucent dismiss overlay sits top-most so side-edge and downward swipes enter the
              // gesture arena ahead of PageView, InteractiveViewer, and VideoPage even on a fast
              // 1-frame flick, while taps, middle paging, pinch-zoom, and captions still hit underneath.
              Positioned.fill(
                child: RawGestureDetector(
                  behavior: HitTestBehavior.translucent,
                  gestures: {
                    _EdgeDismissDrag: GestureRecognizerFactoryWithHandlers<_EdgeDismissDrag>(
                      () => _EdgeDismissDrag(allowStart: _edgeAllowed, accepts: _edgeAccepts),
                      (r) => r
                        ..allowStart = _edgeAllowed
                        ..accepts = _edgeAccepts
                        ..onStart = ((d) => _dismissStart(true, d))
                        ..onUpdate = _dismissUpdate
                        ..onEnd = _dismissEnd
                        ..onCancel = _dismissCancel,
                    ),
                    _DismissDrag: GestureRecognizerFactoryWithHandlers<_DismissDrag>(
                      () => _DismissDrag(allowStart: _downAllowedAt, accepts: _downAccepts),
                      (r) => r
                        ..allowStart = _downAllowedAt
                        ..accepts = _downAccepts
                        ..onStart = ((d) => _dismissStart(false, d))
                        ..onUpdate = _dismissUpdate
                        ..onEnd = _dismissEnd
                        ..onCancel = _dismissCancel,
                    ),
                  },
                ),
              ),
            ]),
        ),
      ),
            ),
          ),
          if (widget.items.isNotEmpty)
            ViewerTagsPlace(
              open: _tagsOpen,
              beside: beside,
              width: tagsWidth,
              height: tagsHeight,
              slide: slide,
              onClose: _closeTags,
              onGone: () => setState(() => _tagsGround = false),
              child: ViewerTags(
                key: ValueKey('tags-${_item.media_id}'),
                library: widget.library,
                item: _item,
                tags: _tagsOf(_item),
                onChanged: (now) => setState(() => _tagsNow.addAll(now)),
                onClose: _closeTags,
              ),
            ),
        ]),
      ),
      ),
    ),
    );
  }

  /// The media of the post of [i] around it in the list (a post's media are side by side).
  (int, int) _postRange(int i) {
    final items = widget.items;
    final post = items[i].post_id;
    if (post.isEmpty || post.startsWith('loose:')) return (i, i);
    var lo = i, hi = i;
    while (lo > 0 && items[lo - 1].post_id == post) { lo--; }
    while (hi < items.length - 1 && items[hi + 1].post_id == post) { hi++; }
    return (lo, hi);
  }

  /// Where the media at [i] is among its post's, over its text; none for media alone (loose
  /// media, or a post of one).
  Widget? _strip(int i, {Key? key}) {
    if (!canTurnPages(tagsOpen: _tagsOpen)) return null;
    final (lo, hi) = _postRange(i);
    if (hi == lo) return null;
    return _PostStrip(
      key: key,
      library: widget.library,
      items: widget.items.sublist(lo, hi + 1),
      current: i - lo,
      onSelect: (j) => _jump(lo + j),
    );
  }

  /// To another media of the post at once (the strip): no sliding.
  void _jump(int i) {
    if (!canTurnPages(tagsOpen: _tagsOpen) || i == _index || i < 0 || i >= widget.items.length || _closing) return;
    _heading = null;
    _pages.jumpToPage(i);
  }

  /// The photo strip takes its own drags: no dismiss starts on it.
  final _stripKey = GlobalKey();
  bool _inStrip(Offset global) {
    final box = _stripKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.attached) return false;
    return (box.localToGlobal(Offset.zero) & box.size).inflate(6).contains(global);
  }

  /// A tap on a photo: its controls and the post's text go away, or come back.
  bool _chromeHidden = false;
  void _toggleChrome() => setState(() => _chromeHidden = !_chromeHidden);

  static bool _hasCaption(FeedItem i) =>
      !i.post_id.startsWith('loose:') && ((i.text ?? '').isNotEmpty || i.author_name != null || i.screen_name != null);
}
