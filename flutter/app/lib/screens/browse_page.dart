import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:tl_core/tl_core.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:visibility_detector/visibility_detector.dart';

import '../services/offload_support.dart';
import '../platform/apple_platform.dart';
import '../platform/quick_action.dart';
import '../actions/media_actions.dart';
import '../actions/tag_picker.dart';
import '../app/library.dart';
import '../actions/card_menu.dart';
import '../actions/quick_download.dart';
import '../app/prefs.dart';
import '../l10n/l10n.dart';
import '../platform/video.dart';
import '../search/marks.dart';
import '../search/query.dart';
import '../widgets/known_masonry.dart';
import 'viewer_page.dart';
import '../app/feed_order.dart';
import '../widgets/media_image.dart';
import '../widgets/text_menu.dart';
import '../platform/os.dart';
import '../widgets/menus.dart';

/// 浏览, laid out as X's home: two tabs at the top, 随机排序 and 按时间排序, each a page of cards
/// of its own ([FeedCards]). Swiping sideways goes from one to the other and the tab's line
/// follows; the quick download button is the app bar's. 浏览 has no search of its own: the search
/// place has (a tag tapped on a card, "only this author", 在浏览中查看 go there). The order last
/// chosen is kept ([Prefs.feedByAdded]), and the search page's results follow it.
class BrowsePage extends StatefulWidget {
  const BrowsePage({super.key, required this.library});
  final LibraryModel library;

  @override
  State<BrowsePage> createState() => _BrowsePageState();
}

class _BrowsePageState extends State<BrowsePage> with SingleTickerProviderStateMixin {
  late final TabController _tabs = TabController(length: 2, vsync: this, initialIndex: Prefs.instance.feedByAdded ? 1 : 0);
  final _pages = [GlobalKey<FeedCardsState>(), GlobalKey<FeedCardsState>()];
  final _downloadButton = GlobalKey();
  bool _tabsHidden = false;
  double _scrollAccum = 0;

  @override
  void initState() {
    super.initState();
    // Match native iOS's 80 ms inline-video visibility check interval instead of the 500 ms default.
    VisibilityDetectorController.instance.updateInterval = const Duration(milliseconds: 80);
    _tabs.addListener(_tabChanged);
    widget.library.shuffleRequest.addListener(_shuffle);
    widget.library.revealRequest.addListener(_reveal);
    QuickAction.requests.addListener(_quickDownloadSoon);
    _quickDownloadSoon();
    ApplePlatform.instance.windowControls.addListener(_windowControlsChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) => _reveal());
  }

  @override
  void dispose() {
    _tabs.removeListener(_tabChanged);
    _tabs.dispose();
    widget.library.shuffleRequest.removeListener(_shuffle);
    widget.library.revealRequest.removeListener(_reveal);
    QuickAction.requests.removeListener(_quickDownloadSoon);
    ApplePlatform.instance.windowControls.removeListener(_windowControlsChanged);
    super.dispose();
  }

  void _windowControlsChanged() {
    if (mounted) setState(() {});
  }

  /// The order shown is the one 浏览 opens on next time, and the search page's.
  void _tabChanged() {
    if (_tabs.indexIsChanging) return;
    final byAdded = _tabs.index == 1;
    if (Prefs.instance.feedByAdded != byAdded) Prefs.instance.feedByAdded = byAdded;
    if (_tabsHidden) setState(() { _tabsHidden = false; _scrollAccum = 0; });
  }

  bool _onFeedScroll(ScrollNotification n) {
    if (n.metrics.axis != Axis.vertical) return false;
    if (n is ScrollUpdateNotification) {
      final delta = n.scrollDelta ?? 0;
      if (n.metrics.pixels <= 12) {
        _scrollAccum = 0;
        if (_tabsHidden) setState(() => _tabsHidden = false);
        return false;
      }
      if ((delta > 0 && _scrollAccum < 0) || (delta < 0 && _scrollAccum > 0)) {
        _scrollAccum = 0;
      }
      _scrollAccum += delta;
      if (_scrollAccum > 24 && !_tabsHidden) {
        setState(() => _tabsHidden = true);
      } else if (_scrollAccum < -16 && _tabsHidden) {
        setState(() => _tabsHidden = false);
      }
    }
    return false;
  }

  /// 浏览 tapped twice on the bar: the random page deals again, the time page goes to its top.
  void _shuffle() {
    if (_tabs.index == 0) {
      _pages[0].currentState?.shuffle();
    } else {
      _pages[1].currentState?.scrollToTop();
    }
  }

  /// 在浏览中查看帖子: the post on the page shown.
  void _reveal() {
    final item = widget.library.revealRequest.value;
    if (item == null) return;
    final page = _pages[_tabs.index].currentState;
    if (page == null) return;
    widget.library.revealRequest.value = null;
    page.reveal(item);
  }

  void _quickDownloadSoon() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && QuickAction.take()) _showQuickDownload();
    });
  }

  void _showQuickDownload() {
    final button = _downloadButton.currentContext;
    final size = MediaQuery.sizeOf(context);
    final pad = MediaQuery.paddingOf(context);
    final top = pad.top + 52;
    final right = size.width - pad.right - 12;
    showQuickDownload(
      button ?? context,
      downloads: widget.library.downloads,
      library: widget.library,
      at: button == null ? Rect.fromLTRB(right, top, right, top) : null,
    );
  }

  /// What would search in 浏览 is a search on the search page, added to what it searches for.
  late final _menuHost = CardMenuHost(
    onlyAuthor: (key, display) => widget.library.search(TokenQuery.keysFor(FeedFilter(author: key))),
    onlyLabel: (label) => widget.library.search(TokenQuery.keysFor(FeedFilter(labels: [label]))),
    addTerm: (term) => widget.library.search([TokenQuery.termKey(term.toLowerCase())]),
  );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final label = theme.textTheme.titleMedium;
    final pad = MediaQuery.paddingOf(context);
    const barHeight = 52.0;
    final topBarHeight = pad.top + barHeight;
    return Scaffold(
      body: Stack(
        children: [
          NotificationListener<ScrollNotification>(
            onNotification: _onFeedScroll,
            child: TabBarView(
              key: const ValueKey('homePages'),
              controller: _tabs,
              children: [
                FeedCards(key: _pages[0], library: widget.library, newestFirst: false, menuHost: _menuHost, topInset: topBarHeight),
                FeedCards(key: _pages[1], library: widget.library, newestFirst: true, menuHost: _menuHost, topInset: topBarHeight),
              ],
            ),
          ),
          // Soft top-edge feather when tabs hide: no solid color slab, while keeping the status
          // bar and the bare top-right download icon legible over scrolling media.
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            height: topBarHeight + 12,
            child: IgnorePointer(
              child: AnimatedOpacity(
                duration: const Duration(milliseconds: 220),
                opacity: _tabsHidden ? 1 : 0,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      stops: const [0.0, 0.55, 1.0],
                      colors: [
                        scheme.surface.withValues(alpha: 0.86),
                        scheme.surface.withValues(alpha: 0.42),
                        scheme.surface.withValues(alpha: 0.0),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
          // Collapsible header bar (surface backdrop + Random / By Time tabs) slides away on scroll-up.
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: IgnorePointer(
              ignoring: _tabsHidden,
              child: AnimatedSlide(
                duration: const Duration(milliseconds: 220),
                curve: Curves.easeInOut,
                offset: _tabsHidden ? const Offset(0, -1) : Offset.zero,
                child: AnimatedOpacity(
                  duration: const Duration(milliseconds: 180),
                  opacity: _tabsHidden ? 0 : 1,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        stops: const [0.0, 0.82, 1.0],
                        colors: [
                          scheme.surface,
                          scheme.surface.withValues(alpha: 0.96),
                          scheme.surface.withValues(alpha: 0.0),
                        ],
                      ),
                    ),
                    child: Padding(
                      padding: EdgeInsets.only(top: pad.top, left: pad.left, right: pad.right, bottom: 8),
                      child: SizedBox(
                        height: barHeight,
                        child: Center(
                          child: TabBar(
                            key: const ValueKey('homeTabs'),
                            controller: _tabs,
                            isScrollable: true,
                            tabAlignment: TabAlignment.center,
                            dividerHeight: 0,
                            indicatorSize: TabBarIndicatorSize.label,
                            indicatorWeight: 3,
                            labelPadding: const EdgeInsets.symmetric(horizontal: 22),
                            labelStyle: label?.copyWith(fontWeight: FontWeight.w700),
                            unselectedLabelStyle: label?.copyWith(fontWeight: FontWeight.w500),
                            labelColor: scheme.onSurface,
                            unselectedLabelColor: scheme.onSurfaceVariant,
                            // the tab shown, tapped again: back to the top of its cards
                            onTap: (i) {
                              if (!_tabs.indexIsChanging) _pages[i].currentState?.scrollToTop();
                            },
                            tabs: [
                              Tab(key: const ValueKey('homeTabRandom'), text: L('home.tab.random')),
                              Tab(key: const ValueKey('homeTabByTime'), text: L('home.tab.byTime')),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          // Persistent bare download icon in the top-right corner (never hidden on scroll, no shape container).
          Positioned(
            top: pad.top,
            right: pad.right + 6,
            height: barHeight,
            child: Center(
              child: KeyedSubtree(
                key: _downloadButton,
                child: IconButton(
                  key: const ValueKey('quickDownload'),
                  tooltip: L('common.downloadPosts'),
                  icon: Icon(
                    Icons.arrow_downward,
                    shadows: _tabsHidden
                        ? [Shadow(color: scheme.surface.withValues(alpha: 0.92), blurRadius: 10)]
                        : null,
                  ),
                  onPressed: _showQuickDownload,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Cards of the library — one per post (or one per media when not grouped) — in columns whose
/// cards are as tall as their content (text shown in full, no gap where a link is missing): what
/// [query] asks for (everything when it asks nothing), newest first or in a random order that a
/// pull from the top deals again. 浏览's two pages and the search page's results.
class FeedCards extends StatefulWidget {
  const FeedCards({super.key, required this.library, this.newestFirst, this.query, this.menuHost, this.onItems, this.topInset = 0});
  final LibraryModel library;
  /// Newest first, or the random order; null: as 浏览 was last left ([Prefs.feedByAdded]).
  final bool? newestFirst;
  final TokenQuery? query;
  final CardMenuHost? menuHost;
  /// The media shown, after each load (the search page exports them).
  final ValueChanged<List<FeedItem>>? onItems;
  /// Extra top padding for floating header chrome (BrowsePage's collapsible tab bar).
  final double topInset;

  @override
  State<FeedCards> createState() => FeedCardsState();
}

class FeedCardsState extends State<FeedCards> with AutomaticKeepAliveClientMixin {
  List<List<FeedItem>>? _cards;
  List<FeedItem> _items = const [];
  /// Random order from the system's generator; ranks survive reloads until the next reshuffle.
  final _order = FeedOrder();
  /// The page each card was left on: a card that scrolled away comes back on it.
  final _cardPages = <String, int>{};
  int _revision = -1;
  int _generation = 0;

  bool get _byAdded => widget.newestFirst ?? Prefs.instance.feedByAdded;
  TokenQuery get _query => widget.query ?? _noQuery;
  static final _noQuery = TokenQuery();

  /// Both of 浏览's pages keep their place while the other is shown.
  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    widget.library.addListener(_changed);
    Prefs.instance.addListener(_prefsChanged);
    _load();
  }

  @override
  void didUpdateWidget(FeedCards oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!listEquals(oldWidget.query?.keys, widget.query?.keys) || oldWidget.newestFirst != widget.newestFirst) {
      if (_scroll.hasClients) _scroll.jumpTo(0);
      _load();
    }
  }

  @override
  void dispose() {
    widget.library.removeListener(_changed);
    Prefs.instance.removeListener(_prefsChanged);
    _scroll.dispose();
    super.dispose();
  }

  /// The post asked for (在浏览中查看帖子) goes first, marked for a moment, and the list scrolls
  /// to the top.
  String? _highlight;
  final _scroll = ScrollController();
  FeedItem? _pendingReveal;

  void reveal(FeedItem item) {
    _pendingReveal = item;
    _revealNow();
  }

  void _revealNow() {
    final item = _pendingReveal;
    final cards = _cards;
    if (item == null || cards == null) return;
    _pendingReveal = null;
    final i = cards.indexWhere((c) => c.any((m) => m.post_id == item.post_id));
    if (i < 0) return;   // a post that has gone
    setState(() {
      // a new list (not the same one changed): the grid places its cards again
      if (i > 0) _cards = [cards[i], ...cards.take(i), ...cards.skip(i + 1)];
      _highlight = item.post_id;
    });
    if (_scroll.hasClients) _scroll.animateTo(0, duration: const Duration(milliseconds: 300), curve: Curves.easeOutCubic);
    Future.delayed(const Duration(milliseconds: 1600), () {
      if (mounted) setState(() => _highlight = null);
    });
  }

  void scrollToTop() {
    if (_scroll.hasClients) _scroll.animateTo(0, duration: const Duration(milliseconds: 300), curve: Curves.easeOutCubic);
  }

  /// A new random order (nothing to deal while newest first).
  void shuffle() {
    if (_byAdded) return;
    _order.reshuffle();
    if (_scroll.hasClients) _scroll.jumpTo(0);
    _load();
  }

  static int get _densityKey => (Prefs.instance.densityPortrait * 3 + Prefs.instance.densityLandscape) * 2 + (Prefs.instance.phoneTwoColumns ? 1 : 0);
  int _density = _densityKey;
  bool _lastByAdded = Prefs.instance.feedByAdded;
  void _prefsChanged() {
    final density = _densityKey;
    var changed = false;
    if (density != _density) {
      _density = density;
      changed = true;
    }
    // the search page follows the order 浏览 was left in
    if (widget.newestFirst == null && Prefs.instance.feedByAdded != _lastByAdded) {
      _lastByAdded = Prefs.instance.feedByAdded;
      unawaited(_load());
    }
    if (changed) setState(() {});
  }

  void _changed() {
    if (widget.library.revision != _revision) _load();
  }

  Future<void> _load() async {
    _revision = widget.library.revision;
    final gen = ++_generation;
    final byAdded = _byAdded;
    // a contradiction (视频 -视频) finds nothing, as in the native apps, without asking the core
    final items = _query.isContradictory ? const <FeedItem>[] : await widget.library.feed(_query.request(newestFirst: byAdded, wholePosts: true));
    if (!mounted || gen != _generation) return;
    setState(() {
      _items = byAdded ? items : _order.apply(items);
      _cards = _group(_items);
    });
    widget.onItems?.call(_items);
    _revealNow();
    if (!_sizesWatched && items.any((i) => i.width == 0)) {
      _sizesWatched = true;
      unawaited(_afterSizes());
    }
  }

  /// A feed read while the core was still reading the media's sizes in the background shows them
  /// once that has finished (first run after an update: until then the cards are 4:5).
  bool _sizesWatched = false;
  Future<void> _afterSizes() async {
    try {
      while (Core.mediaSizesFilling()) {
        await Future<void>.delayed(const Duration(seconds: 2));
        if (!mounted) return;
      }
    } catch (_) {
      return;
    }
    if (mounted) await _load();
  }

  List<List<FeedItem>> _group(List<FeedItem> items) {
    return _byAdded ? FeedOrder.postsInPlace(items) : _order.posts(items);
  }

  /// As native: every media in the order of the cards, so turning the page goes through a post's
  /// media and on into the next post's, photos and videos alike.
  bool _openingViewer = false;
  Future<void> _open(FeedItem item) async {
    if (_openingViewer) return;
    _openingViewer = true;
    final (items, index) = viewerList(_cards ?? const [], item);
    final initialRect = _CardMediaState.rectOf(item.media_id);
    if (item.kind == MediaKind.photo) {
      final px = (MediaQuery.sizeOf(context).longestSide * MediaQuery.devicePixelRatioOf(context)).ceil().clamp(512, 4096);
      unawaited(precacheImage(mediaImage(_shownPath(item), cacheWidth: px, maxSide: 4096), context, onError: (_, _) {}));
    }
    try {
      // (an offloaded video's file is on other devices: the viewer fetches it first)
      unawaited(VideoSession.beginViewer(openingPath: item.kind == MediaKind.video && !item.offloaded ? item.path : null));
      if (!mounted) return;
      await ViewerPage.push(
        context,
        library: widget.library,
        items: items,
        index: index,
        sourceRect: (m) =>
            _CardMediaState.rectOf(m.media_id) ??
            (m.media_id == item.media_id ? initialRect : null),
        sourceBorderRadius: const BorderRadius.vertical(top: Radius.circular(12)),
        cropSource: false,
        previewCacheWidth: _CardMediaState.cacheWidthOf,
      );
    } finally {
      _openingViewer = false;
    }
  }

  static bool get _touchShuffle => OS.isIOS || OS.isAndroid;

  /// The cards (and the end line under them), in [columns] at the width [c] gives; [context]
  /// carries the text size they are drawn and measured with.
  Widget _cardList(BuildContext context, BoxConstraints c, List<List<FeedItem>> cards, int columns, EdgeInsets pad) {
    final side = c.maxWidth > 700 ? 24.0 : 12.0;
    final heights = CardHeights.of(context);
    final footer = Padding(
      key: const ValueKey('feedEnd'),
      padding: EdgeInsets.fromLTRB(24, 8, 24, 24 + MediaQuery.paddingOf(context).bottom),
      // the end, as native: "共 12 条帖子，已经到底", across the whole width
      child: Row(children: [
        const Expanded(child: Divider()),
        const SizedBox(width: 12),
        Icon(Icons.check_circle_outline, size: 16, color: Theme.of(context).colorScheme.onSurfaceVariant),
        const SizedBox(width: 6),
        Text(L('feed.end.posts', [cards.length]),
            style: Theme.of(context).textTheme.labelLarge?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant)),
        const SizedBox(width: 12),
        const Expanded(child: Divider()),
      ]),
    );
    final list = CustomScrollView(
      controller: _scroll,
      slivers: [
        SliverPadding(
          padding: EdgeInsets.fromLTRB(side + pad.left, 10 + widget.topInset, side + pad.right, 16),
          sliver: SliverKnownMasonry(
            columns: columns,
            mainAxisSpacing: 18,
            crossAxisSpacing: 14,
            items: cards,
            keyOf: (i) => cards[i].first.media_id,
            estimate: (i, width) => heights.of(cards[i], _cardPages[cards[i].first.media_id] ?? 0, width),
            estimateKey: heights.key,
            delegate: SliverChildBuilderDelegate(childCount: cards.length, (context, i) => PostCard(
              key: ValueKey(cards[i].first.media_id),
              library: widget.library,
              media: cards[i],
              startPage: _cardPages[cards[i].first.media_id] ?? 0,
              onPage: (p) => _cardPages[cards[i].first.media_id] = p,
              highlighted: _highlight == cards[i].first.post_id,
              menuHost: widget.menuHost,
              marks: _query.marks,
              onOpen: _open,
            )),
          ),
        ),
        SliverToBoxAdapter(child: footer),
        // room above the floating bar
        SliverToBoxAdapter(child: SizedBox(height: pad.bottom)),
      ],
    );
    if (!_touchShuffle || _byAdded || widget.query != null) return list;
    return RefreshIndicator(
      key: const ValueKey('pullToShuffle'),
      edgeOffset: widget.topInset,
      notificationPredicate: (n) => n.depth == 0,
      onRefresh: () async {
        HapticFeedback.mediumImpact();
        shuffle();
      },
      child: list,
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final cards = _cards;
    final pad = MediaQuery.paddingOf(context);
    if (cards == null) return const Center(child: CircularProgressIndicator());
    if (cards.isEmpty) {
      return Center(child: Padding(padding: const EdgeInsets.all(32), child: Text(_query.keys.isEmpty ? L('feed.empty.library.app') : L('feed.empty.noMatch'), textAlign: TextAlign.center)));
    }
    return LayoutBuilder(builder: (outer, c) {
      final screen = MediaQuery.sizeOf(outer);
      final phone = !Prefs.largeScreen(outer);
      final columns = Prefs.instance.feedColumns(c.maxWidth, screen.height, phone: phone);
      // a phone upright in two columns: the cards' text (and their tags with it) smaller, so it
      // does not crowd the media
      final compact = phone && columns == 2 && c.maxWidth <= screen.height;
      if (!compact) return _cardList(outer, c, cards, columns, pad);
      final mq = MediaQuery.of(outer);
      return MediaQuery(
        data: mq.copyWith(textScaler: TextScaler.linear(mq.textScaler.scale(1) * 0.84)),
        child: Builder(builder: (context) => _cardList(context, c, cards, columns, pad)),
      );
    });
  }
}

/// One post (or one media): its media to swipe through, the author, the whole text (selectable
/// like any text), the link if there is one, and the tags.
class PostCard extends StatefulWidget {
  const PostCard({super.key, required this.library, required this.media, this.startPage = 0, this.onPage, required this.onOpen, this.highlighted = false, this.marks, this.menuHost});
  /// 浏览's filters and search for the card menu (none: the menu of a grid).
  final CardMenuHost? menuHost;
  final LibraryModel library;
  final List<FeedItem> media;
  final int startPage;
  final ValueChanged<int>? onPage;
  /// Just revealed: drawn with an outline for a moment.
  final bool highlighted;
  /// The searched words to mark, per field (none when not searching).
  final SearchMarks? marks;
  final void Function(FeedItem) onOpen;

  @override
  State<PostCard> createState() => _PostCardState();
}

class _PostCardState extends State<PostCard> {
  void _menu(FeedItem item, Offset at) {
    final host = widget.menuHost;
    host == null
        ? showMediaMenu(context, library: widget.library, item: item, position: at)
        : showCardMenu(context, library: widget.library, item: item, position: at, host: host);
  }

  late int _page = widget.startPage.clamp(0, widget.media.length - 1);
  late final _pager = PageController(initialPage: _page);

  @override
  void dispose() {
    _pager.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final first = widget.media.first;
    final theme = Theme.of(context);
    final loose = first.post_id.startsWith('loose:');
    final author = [if (first.author_name != null) first.author_name!, if (first.screen_name != null) '@${first.screen_name}'];
    final tags = widget.media[_page.clamp(0, widget.media.length - 1)].tags;
    final current = widget.media[_page.clamp(0, widget.media.length - 1)];
    return Card.filled(
      clipBehavior: Clip.antiAlias,
      margin: EdgeInsets.zero,
      color: theme.colorScheme.surfaceContainerLowest,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: widget.highlighted ? BorderSide(color: theme.colorScheme.primary, width: 3) : BorderSide.none,
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
        // the card's media follows the pages: from the height of one to the next's, with the finger
        // (or the turn), and the cards under it move along
        AnimatedBuilder(
          animation: _pager,
          builder: (context, child) => AspectRatio(
            aspectRatio: cardAspectAt(widget.media, _pager.hasClients && _pager.position.haveDimensions ? _pager.page! : _page.toDouble()),
            child: child,
          ),
          child: Stack(children: [
            Positioned.fill(
              child: PageView.builder(
                controller: _pager,
                itemCount: widget.media.length,
                onPageChanged: (p) {
                  widget.onPage?.call(p);
                  setState(() => _page = p);
                },
                itemBuilder: (context, i) => GestureDetector(
                  onTap: () => widget.onOpen(widget.media[i]),
                  onLongPressStart: (d) => _menu(widget.media[i], d.globalPosition),
                  onSecondaryTapUp: (d) => _menu(widget.media[i], d.globalPosition),
                  child: _CardMedia(item: widget.media[i], library: widget.library, current: i == _page),
                ),
              ),
            ),
            if (current.bad != null)
              Positioned(
                top: 10,
                left: 10,
                child: IgnorePointer(
                  child: DecoratedBox(
                    key: const ValueKey('badBadge'),
                    decoration: BoxDecoration(color: const Color(0xD9FF3B30), borderRadius: BorderRadius.circular(12)),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                      child: Text(_badText(current), style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.w700)),
                    ),
                  ),
                ),
              ),
            if (widget.media.length > 1)
              Positioned(
                top: 10,
                right: 10,
                child: DecoratedBox(
                  decoration: BoxDecoration(color: Colors.black54, borderRadius: BorderRadius.circular(12)),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    child: Text('${_page + 1}/${widget.media.length}', style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.w600)),
                  ),
                ),
              ),
          ]),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
            if (loose)
              Text(first.album ? L('place.album') : L('place.loose'), style: theme.textTheme.titleSmall?.copyWith(color: theme.colorScheme.tertiary))
            else
              Text.rich(TextSpan(children: [
                markedSpan(first.author_name ?? L('common.unknownAuthor'), widget.marks?.author ?? const [], theme.textTheme.titleSmall, theme.colorScheme),
                if (first.screen_name != null)
                  markedSpan('  @${first.screen_name}', widget.marks?.author ?? const [], theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant), theme.colorScheme),
              ]), maxLines: 1, overflow: TextOverflow.ellipsis, semanticsLabel: author.join(' ')),
            if ((first.text ?? '').isNotEmpty) ...[
              const SizedBox(height: 6),
              SelectableText.rich(contextMenuBuilder: appTextMenu, markedSpan(first.text!, widget.marks?.text ?? const [], theme.textTheme.bodyMedium, theme.colorScheme), key: const ValueKey('postText')),
            ],
            if (first.url != null) ...[
              const SizedBox(height: 6),
              InkWell(
                onTap: () {
                  final link = Uri.tryParse(first.url!);
                  if (link != null && (link.scheme == 'http' || link.scheme == 'https')) launchUrl(link);
                },
                child: Text(first.url!, maxLines: 1, overflow: TextOverflow.ellipsis, style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.primary)),
              ),
            ],
            if (tags.isNotEmpty || current.favorite || current.recent || !loose) ...[
              const SizedBox(height: 10),
              // one row of tags that scrolls sideways, the + at its end (as native)
              Row(children: [
                Expanded(
                  child: SizedBox(
                    height: tagRowHeight(MediaQuery.textScalerOf(context)),
                    child: ListView.separated(
                      scrollDirection: Axis.horizontal,
                      itemCount: (current.favorite ? 1 : 0) + (current.recent ? 1 : 0) + tags.length,
                      separatorBuilder: (_, _) => const SizedBox(width: 6),
                      itemBuilder: (context, i) {
                        if (current.favorite && i == 0) {
                          return _FavoriteChip(
                            onTap: () => widget.library.showInBrowse(FeedFilter(favorite_only: true)),
                            onUnfavorite: () => runMediaAction(context, widget.library, ActionKind.unfavorite,
                                media: [current.media_id], done: (n) => L('favorite.removed', [n])),
                          );
                        }
                        final before = current.favorite ? 1 : 0;
                        if (current.recent && i == before) {
                          return _RecentChip(onTap: () => widget.library.search(TokenQuery.keysFor(FeedFilter(recent_only: true))));
                        }
                        final tag = tags[i - before - (current.recent ? 1 : 0)];
                        return _TagChip(
                          tag: tag,
                          marks: widget.marks?.tags ?? const [],
                          onTap: () => widget.menuHost?.onlyLabel(tag.label),
                        );
                      },
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                _AddTagBox(onPressed: () => showTagPicker(context, widget.library, current)),
              ]),
            ],
          ]),
        ),
      ]),
    );
  }
}

/// A card's height at a width, worked out from its data the way [PostCard] lays it out: the feed
/// places every card with it before building any (as native's `CardLayout`). A card that has
/// been laid out keeps its real height, so this only has to be close, and cheap: the text is
/// not laid out (a card coming on screen lays its text out anyway), its lines are counted from
/// the widths of its characters.
class CardHeights {
  CardHeights._(this.key, this._metrics);

  factory CardHeights.of(BuildContext context) {
    final theme = Theme.of(context);
    final scaler = MediaQuery.textScalerOf(context);
    final key = Object.hash(theme.textTheme, scaler, Directionality.of(context));
    final m = _last != null && _last!.$1 == key ? _last!.$2 : _Metrics(theme.textTheme, scaler, Directionality.of(context));
    _last = (key, m);
    return CardHeights._(key, m);
  }

  static (Object, _Metrics)? _last;

  /// What the heights depend on besides the width.
  final Object key;
  final _Metrics _metrics;

  // the card's caption padding, gaps and tag row (PostCard.build)
  static const _sides = 14.0 * 2, _top = 12.0, _bottom = 12.0, _gap = 6.0, _tagsGap = 10.0;
  /// Selectable text keeps room for its caret at the end of a line.
  static const _caret = 3.0;

  double of(List<FeedItem> media, int page, double width) {
    final first = media.first;
    final at = page.clamp(0, media.length - 1);
    final loose = first.post_id.startsWith('loose:');
    final m = _metrics;
    var h = width / cardAspectAt(media, at.toDouble()) + _top + (loose ? m.title : m.author);
    final text = first.text ?? '';
    if (text.isNotEmpty) h += _gap + m.lines(text, width - _sides - _caret) * m.body;
    if (first.url != null) h += _gap + m.small;
    if (media[at].tags.isNotEmpty || media[at].favorite || media[at].recent || !loose) h += _tagsGap + m.tags;
    return h + _bottom;
  }
}

/// Line heights and character widths of the card's text styles, measured once.
class _Metrics {
  _Metrics(TextTheme t, TextScaler scaler, TextDirection direction) {
    double measure(InlineSpan span, {bool width = false}) {
      final p = TextPainter(text: TextSpan(style: t.bodyMedium, children: [span]), textDirection: direction, textScaler: scaler)..layout();
      final v = width ? p.width : p.height;
      p.dispose();
      return v;
    }

    title = measure(TextSpan(text: 'Ag 相册', style: t.titleSmall));   // i18n-exempt: sample text measured for card heights, never shown
    author = measure(TextSpan(children: [TextSpan(text: 'Ag 作者', style: t.titleSmall), TextSpan(text: '  @Ag', style: t.bodySmall)]));   // i18n-exempt: sample text measured for card heights, never shown
    small = measure(TextSpan(text: 'Ag 链接', style: t.bodySmall));   // i18n-exempt: sample text measured for card heights, never shown
    body = measure(TextSpan(text: 'Ag 文字', style: t.bodyMedium));   // i18n-exempt: sample text measured for card heights, never shown
    const latin = 'abcdefghijklmnopqrstuvwxyz ABCDEFGHIJKLMNOPQRSTUVWXYZ 0123456789';
    narrow = measure(TextSpan(text: latin, style: t.bodyMedium), width: true) / latin.length;
    const han = '的一是不了人我在有他这为之大来以个中上们';   // i18n-exempt: sample text measured for card heights, never shown
    wide = measure(TextSpan(text: han, style: t.bodyMedium), width: true) / han.length;
    tags = tagRowHeight(scaler);
  }

  late final double title, author, small, body, tags;
  /// Average width of a Latin letter, digit or space, and of a CJK character or emoji.
  late final double narrow, wide;

  /// About how many lines [text] takes at [width] (words are not broken, so a line ends a little early).
  int lines(String text, double width) {
    if (width <= 0) return 1;
    var n = 0;
    for (final paragraph in text.split('\n')) {
      var w = 0.0;
      for (final r in paragraph.runes) {
        w += r < 0x0500 ? narrow : wide;
      }
      n += w == 0 ? 1 : (w / (width * 0.96)).ceil();
    }
    return n;
  }
}

/// Width per unit of height of a card's media at a place between two pages (1.5: halfway from the
/// second to the third): its height moves evenly from one page's to the next's.
double cardAspectAt(List<FeedItem> media, double position) {
  final p = position.clamp(0.0, media.length - 1.0);
  final a = p.floor(), b = p.ceil();
  final ha = 1 / media[a].cardAspectRatio, hb = 1 / media[b].cardAspectRatio;
  return 1 / (ha + (hb - ha) * (p - a));
}

class _CardMedia extends StatefulWidget {
  const _CardMedia({required this.item, required this.library, required this.current});
  final FeedItem item;
  final LibraryModel library;
  /// The page shown in a card with several media (only that one plays).
  final bool current;

  @override
  State<_CardMedia> createState() => _CardMediaState();
}

class _CardMediaState extends State<_CardMedia> {
  static final _contexts = <String, BuildContext>{};
  static final _cacheWidths = <String, int>{};

  static Rect? rectOf(String mediaId) {
    final c = _contexts[mediaId];
    if (c == null || !c.mounted) return null;
    final box = c.findRenderObject() as RenderBox?;
    if (box == null || !box.attached || !box.hasSize) return null;
    return box.localToGlobal(Offset.zero) & box.size;
  }

  static int? cacheWidthOf(String mediaId) => _cacheWidths[mediaId];

  @override
  void didUpdateWidget(_CardMedia old) {
    super.didUpdateWidget(old);
    if (old.item.media_id != widget.item.media_id && _contexts[old.item.media_id] == context) {
      _contexts.remove(old.item.media_id);
    }
    if (widget.current) _contexts[widget.item.media_id] = context;
  }

  @override
  void dispose() {
    if (_contexts[widget.item.media_id] == context) {
      _contexts.remove(widget.item.media_id);
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.current) _contexts[widget.item.media_id] = context;
    // an offloaded video shows its poster (it plays in the viewer, once fetched)
    if (widget.item.kind == MediaKind.video && !widget.item.offloaded) {
      return _FeedVideo(item: widget.item, library: widget.library, current: widget.current);
    }
    final Widget photo = LayoutBuilder(builder: (context, c) {
      final px = (c.maxWidth * MediaQuery.devicePixelRatioOf(context)).ceil().clamp(256, 2048);
      _cacheWidths[widget.item.media_id] = px;
      return Image(
        image: mediaImage(_shownPath(widget.item), cacheWidth: px, maxSide: 2048),
        fit: BoxFit.contain,
        gaplessPlayback: true,
        errorBuilder: (_, _, _) {
          unawaited(widget.library.photoFailed(widget.item));
          return Center(
            child: Icon(Icons.broken_image_outlined, color: Theme.of(context).colorScheme.onSurfaceVariant),
          );
        },
      );
    });
    return ValueListenableBuilder<String?>(
      valueListenable: ViewerPage.activeMediaId,
      child: photo,
      builder: (context, activeId, child) => Opacity(
        opacity: activeId == widget.item.media_id ? 0 : 1,
        child: child,
      ),
    );
  }
}

/// A video in a card: shares the same [VideoSession] as the full-screen viewer, plays muted and
/// looping while at least half of it is on screen, and pauses at its current timestamp and frame
/// when scrolled out of view.
class _FeedVideo extends StatefulWidget {
  const _FeedVideo({required this.item, required this.library, required this.current});
  final FeedItem item;
  final LibraryModel library;
  final bool current;

  @override
  State<_FeedVideo> createState() => _FeedVideoState();
}

/// For the performance tests: how many video players the feed holds.
({int playing, int idle}) feedVideoPlayers() => VideoSession.debugPlayers;

class _FeedVideoState extends State<_FeedVideo> {
  late VideoSession _session = VideoSession.forItem(
    widget.item,
    cacheDir: widget.library.thumbs.cacheDir,
  );
  bool _inView = false;
  bool _wantsPlay = false;

  @override
  void didUpdateWidget(_FeedVideo old) {
    super.didUpdateWidget(old);
    if (old.item.path != widget.item.path) {
      _session.detachCard(this);
      _session = VideoSession.forItem(
        widget.item,
        cacheDir: widget.library.thumbs.cacheDir,
      );
    }
    _sync();
  }

  void _sync() {
    if (_inView && widget.current) {
      _session.attachCard(
        this,
        playing: _wantsPlay,
        item: widget.item,
        cacheDir: widget.library.thumbs.cacheDir,
      );
    } else {
      _session.detachCard(this);
    }
  }

  @override
  void dispose() {
    _session.detachCard(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // VisibilityDetector stays outside Opacity: RenderOpacity skips painting its subtree when
    // opacity is 0, which would otherwise make VisibilityDetector report 0% visibility while the
    // viewer is open and detach the card's VideoSession.
    return VisibilityDetector(
      key: ValueKey('feed-video-${widget.item.media_id}'),
      onVisibilityChanged: (info) {
        final inView = info.visibleFraction > 0;
        final wantsPlay = info.visibleFraction >= 0.5;
        if ((inView == _inView && wantsPlay == _wantsPlay) || !mounted) return;
        if (!wantsPlay && (VideoSession.isViewerOpen || ViewerPage.activeMediaId.value == widget.item.media_id)) return;
        _inView = inView;
        _wantsPlay = wantsPlay;
        _sync();
      },
      child: ValueListenableBuilder<String?>(
        valueListenable: ViewerPage.activeMediaId,
        child: VideoSessionView(session: _session, showPlayBadgeWhenStopped: false),
        builder: (context, activeId, child) => Opacity(
          opacity: activeId == widget.item.media_id ? 0 : 1,
          child: child,
        ),
      ),
    );
  }
}

/// The height of a card's tag row: it follows the text size (smaller in two columns on a phone).
double tagRowHeight(TextScaler scaler) => (scaler.scale(13) * 2.15).roundToDouble();

/// The neutral box every tag (and the "+") sits in: a hairline edge, as Finder's tags.
BoxDecoration _tagBox(ColorScheme scheme, double height) => BoxDecoration(
      color: scheme.onSurface.withValues(alpha: 0.045),
      border: Border.all(color: scheme.onSurface.withValues(alpha: 0.12)),
      borderRadius: BorderRadius.circular((height * 0.3).roundToDouble()),
    );

/// Favorited badge shown before all tags: the exact same box as [_TagChip], with a golden star.
class _FavoriteChip extends StatelessWidget {
  const _FavoriteChip({required this.onTap, required this.onUnfavorite});
  final VoidCallback onTap;
  final VoidCallback onUnfavorite;

  Future<void> _showMenu(BuildContext context, Offset position) async {
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
    final error = Theme.of(context).colorScheme.error;
    final chosen = await showAppMenu<bool>(
      context: context,
      position: RelativeRect.fromRect(overlay.globalToLocal(position) & const Size(1, 1), Offset.zero & overlay.size),
      items: [
        MenuEntry<bool>(
          value: true,
          child: Row(children: [
            Icon(Icons.star_border, size: 20, color: error),
            const SizedBox(width: 12),
            Text(L('common.unfavorite'), style: TextStyle(color: error)),
          ]),
        ),
      ],
    );
    if (chosen == true) onUnfavorite();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final scaler = MediaQuery.textScalerOf(context);
    final h = tagRowHeight(scaler), font = scaler.scale(13);
    return GestureDetector(
      onTap: onTap,
      onLongPressStart: (d) => _showMenu(context, d.globalPosition),
      onSecondaryTapUp: (d) => _showMenu(context, d.globalPosition),
      child: Semantics(
        label: L('card.favoritePill'),
        button: true,
        excludeSemantics: true,
        child: Container(
          key: const ValueKey('favoriteBadge'),
          height: h,
          decoration: _tagBox(scheme, h),
          padding: EdgeInsets.only(left: font * 0.62, right: font * 0.78),
          child: Row(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.center, children: [
            Icon(Icons.star, size: font * 0.92, color: const Color(0xFFF5B800)),
            SizedBox(width: font * 0.36),
            Text(L('card.favoritePill'), style: TextStyle(color: scheme.onSurface, fontSize: 13, fontWeight: FontWeight.w500)),
          ]),
        ),
      ),
    );
  }
}

/// What is wrong with a media's file, as the native cards say it.
String _badText(FeedItem item) => switch (item.bad) {
      'not_media' => item.kind == MediaKind.video ? L('bad.notVideo') : L('bad.notPhoto'),
      'decode' => L('bad.decode'),
      'missing' => L('bad.missing'),
      _ => L('bad.damaged'),
    };

/// 最近添加, for five days after a download: not a tag (it cannot be edited or removed), the same
/// box with an orange dot.
class _RecentChip extends StatelessWidget {
  const _RecentChip({required this.onTap});
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final scaler = MediaQuery.textScalerOf(context);
    final h = tagRowHeight(scaler), font = scaler.scale(13);
    return Semantics(
      label: L('place.recent'),
      button: true,
      excludeSemantics: true,
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          key: const ValueKey('recentBadge'),
          height: h,
          decoration: _tagBox(scheme, h),
          padding: EdgeInsets.only(left: font * 0.7, right: font * 0.78),
          child: Row(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.center, children: [
            Container(width: font * 0.54, height: font * 0.54, decoration: const BoxDecoration(color: Color(0xFFFF9500), shape: BoxShape.circle)),
            SizedBox(width: font * 0.46),
            Text(L('place.recent'), style: TextStyle(color: scheme.onSurface, fontSize: 13, fontWeight: FontWeight.w500)),
          ]),
        ),
      ),
    );
  }
}

/// A tag as the native cards show it: a neutral box, a dot in the colour of where it comes from
/// (blue mine, purple an AI's, green an AI's I approved), the name in the text colour.
class _TagChip extends StatelessWidget {
  const _TagChip({required this.tag, this.marks = const [], this.onTap});
  final TagView tag;
  final List<String> marks;
  final VoidCallback? onTap;

  static Color dotColor(TagView tag) {
    final ai = tag.origin & 2 != 0, user = tag.origin & 1 != 0;
    return ai && user ? const Color(0xFF34C759) : (ai ? const Color(0xFFAF52DE) : const Color(0xFF0A84FF));
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final scaler = MediaQuery.textScalerOf(context);
    final h = tagRowHeight(scaler), font = scaler.scale(13);
    final ai = tag.origin & 2 != 0, user = tag.origin & 1 != 0;
    return Semantics(
      label: tag.label,
      value: ai && user ? L('tag.source.both') : (ai ? 'AI' : L('tag.source.me')),
      excludeSemantics: true,
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          height: h,
          decoration: _tagBox(scheme, h),
          padding: EdgeInsets.only(left: font * 0.7, right: font * 0.78),
          child: Row(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.center, children: [
            Container(width: font * 0.54, height: font * 0.54, decoration: BoxDecoration(color: dotColor(tag), shape: BoxShape.circle)),
            SizedBox(width: font * 0.46),
            Text.rich(markedSpan(tag.label, marks, TextStyle(color: scheme.onSurface, fontSize: 13, fontWeight: FontWeight.w500), scheme)),
          ]),
        ),
      ),
    );
  }
}

/// The "+" after the tags: the same box, square.
class _AddTagBox extends StatelessWidget {
  const _AddTagBox({required this.onPressed});
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final scaler = MediaQuery.textScalerOf(context);
    final h = tagRowHeight(scaler);
    final box = _tagBox(scheme, h);
    return Tooltip(
      message: L('card.addTag'),
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          key: const ValueKey('addTag'),
          borderRadius: box.borderRadius as BorderRadius,
          onTap: onPressed,
          child: Ink(width: h, height: h, decoration: box, child: Icon(Icons.add, size: scaler.scale(13), color: scheme.onSurfaceVariant)),
        ),
      ),
    );
  }
}

/// [text] with the searched [terms] marked (case, width and accents folded, as the native apps).
TextSpan markedSpan(String text, List<String> terms, TextStyle? style, ColorScheme scheme) {
  final ranges = terms.isEmpty ? const <HighlightRange>[] : highlightRanges(terms, text);
  if (ranges.isEmpty) return TextSpan(text: text, style: style);
  final mark = (style ?? const TextStyle()).copyWith(backgroundColor: scheme.tertiaryContainer, color: scheme.onTertiaryContainer);
  final spans = <TextSpan>[];
  var at = 0;
  for (final r in ranges) {
    if (r.start > at) spans.add(TextSpan(text: text.substring(at, r.start)));
    spans.add(TextSpan(text: text.substring(r.start, r.end), style: mark));
    at = r.end;
  }
  if (at < text.length) spans.add(TextSpan(text: text.substring(at)));
  return TextSpan(style: style, children: spans);
}

/// The viewer's list for [cards] as they are on screen, and where [item] is in it.
(List<FeedItem>, int) viewerList(List<List<FeedItem>> cards, FeedItem item) {
  final items = [for (final card in cards) ...card];
  return (items, math.max(0, items.indexWhere((i) => i.media_id == item.media_id)));
}

/// A button that shrinks and fades out of its row, and grows back; the row closes up around it.
class CollapsingButton extends StatelessWidget {
  const CollapsingButton({super.key, required this.shown, required this.child});
  final bool shown;
  final Widget child;

  @override
  Widget build(BuildContext context) => TweenAnimationBuilder<double>(
        tween: Tween(end: shown ? 1 : 0),
        duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : const Duration(milliseconds: 260),
        curve: Curves.easeInOutCubic,
        child: IgnorePointer(ignoring: !shown, child: ExcludeSemantics(excluding: !shown, child: child)),
        builder: (context, t, child) => ClipRect(
          child: Align(
            alignment: Alignment.centerRight,
            widthFactor: t,
            child: Opacity(opacity: t, child: Transform.scale(scale: 0.6 + 0.4 * t, child: child)),
          ),
        ),
      );
}

/// A round button beside the search field (the search page's export).
class SearchRoundButton extends StatelessWidget {
  const SearchRoundButton({super.key, required this.tooltip, required this.icon, required this.dense, required this.onPressed, this.selected = false});
  final String tooltip;
  final IconData icon;
  final bool dense, selected;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2),
      child: IconButton(
        tooltip: tooltip,
        isSelected: selected,
        iconSize: 20,
        visualDensity: dense ? VisualDensity.compact : VisualDensity.standard,
        icon: Icon(icon),
        onPressed: onPressed,
        style: IconButton.styleFrom(
          // Material 3 Expressive: what is on changes shape as well as colour
          shape: selected ? RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)) : const CircleBorder(),
          animationDuration: const Duration(milliseconds: 220),
          backgroundColor: scheme.surfaceContainerHighest,
          foregroundColor: scheme.onSurface,
          hoverColor: scheme.onSurface.withValues(alpha: 0.08),
        ).copyWith(
          backgroundColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? scheme.primary : dense ? Colors.transparent : scheme.surfaceContainerHighest),
          foregroundColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? scheme.onPrimary : scheme.onSurface),
        ),
      ),
    );
  }
}

/// What a card shows of a media: its file, or for an offloaded one (the file is on other devices)
/// its preview or poster (`tl_media_view_path`).
String _shownPath(FeedItem item) {
  if (!item.offloaded) return item.path;
  return OffloadSupport.viewPath(item.media_id)?.path ?? item.path;
}
