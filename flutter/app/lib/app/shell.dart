import 'dart:async';
import 'package:flutter/foundation.dart' show kReleaseMode;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../platform/quick_action.dart';
import '../platform/share_inbox.dart';
import '../screens/share_sheet.dart';
import '../actions/folder_actions.dart';
import '../l10n/l10n.dart';
import '../widgets/drop_import.dart';
import '../mascot/mascot.dart';
import '../mascot/pet_layer.dart';
import '../platform/apple_platform.dart';
import '../platform/os.dart';
import '../platform/window_chrome.dart';
import '../screens/folders_page.dart';
import '../screens/grid_page.dart';
import '../screens/settings_page.dart';
import '../services/updates.dart';
import '../screens/browse_page.dart';
import '../screens/search_page.dart';
import '../widgets/activity_panel.dart';
import 'activity.dart';
import 'library.dart';
import 'places.dart';
import 'prefs.dart';
import '../screens/welcome_page.dart';

/// How much room the window gives, decided from its size only — never from the device (a
/// phone, a foldable folded or open, a tablet in split view or in a window of any size).
enum ShellLayout {
  /// A bottom navigation bar (a phone's width).
  bar,
  /// A sidebar with every place (wide and tall enough).
  sidebar;

  static ShellLayout of(Size s) {
    return s.width < 840 || s.height < 480 ? bar : sidebar;
  }
}

/// The app's frame: the places of the library in the navigation the window has room for, and
/// the chosen place beside or above it.
///  * The bar (narrow or short) has 浏览, 文件夹 and 设置, as the native iPhone app, and the search
///    as a round button of its own at its end; the media kinds and the special collections are on
///    the folders page. There is nothing in between.
///  * The sidebar lists every place, the search first, and the folders page then holds only the
///    folders.
/// The search is a page of its own in both: 浏览 has none (its searches go there).
/// Each place keeps its own navigation stack, so a subpage (a settings page, a folder's grid)
/// opens in the content area and the navigation stays beside it. Widening the window leaves
/// 整理 mode (with room for it, 整理 is a place of its own).
class Shell extends StatefulWidget {
  const Shell({super.key, required this.library});
  final LibraryModel library;

  @override
  State<Shell> createState() => _ShellState();
}

class _ShellState extends State<Shell> {
  // a debug or profile run started with a search (TL_SEARCH) opens on its results
  Place _place = !kReleaseMode && OS.environment['TL_SEARCH'] != null ? Place.search : Place.browse;
  final _navigators = <String, GlobalKey<NavigatorState>>{};
  /// Every visited place stays mounted in the IndexedStack (switching is instant, no blank frame).
  final List<Place> _mounted = [..._barPlaces];
  /// The sidebar's width while its edge is being dragged.
  double? _dragWidth;

  LibraryModel get library => widget.library;
  Prefs get prefs => Prefs.instance;
  /// What runs in the background, for the progress panel over every page.
  late final ActivityCenter _activity = ActivityCenter(library);

  /// Share the browse navigator across layouts so resizing reparents its live search and feed.
  GlobalKey<NavigatorState> _navigator(Place p) {
    final id = p.id;
    return _navigators.putIfAbsent(id, GlobalKey<NavigatorState>.new);
  }

  static const _barPlaces = [Place.browse, Place.allFolders, Place.settings];

  @override
  void initState() {
    super.initState();
    library.addListener(_changed);
    library.revealRequest.addListener(_reveal);
    library.filterRequest.addListener(_showFilter);
    library.searchRequest.addListener(_showSearch);
    QuickAction.requests.addListener(_quickDownload);
    _shareEvents = library.shares.events.listen(_shareEvent);
    WidgetsBinding.instance.addPostFrameCallback((_) => library.shares.pendingChoices.toList().forEach(_shareEvent));
    prefs.addListener(_changed);
    ApplePlatform.instance.windowControls.addListener(_changed);
    // the welcome on the first launch (or when asked for), then — GitHub builds — a newer
    // release, at most once a day
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (mounted) await Welcome.showIfDue(context);
      if (mounted) await Updates.checkOnLaunch(context);
    });
  }

  /// 下载帖子 on the app's icon: back to 浏览, which opens the card.
  void _quickDownload() {
    Navigator.of(context, rootNavigator: true).popUntil((r) => r.isFirst);
    setState(() => _place = Place.browse);
  }

  /// What was shared here and is not confirmed yet: the share page, one at a time.
  Future<void>? _sharePage;
  StreamSubscription<ShareInboxEvent>? _shareEvents;
  final _shown = <String>{};
  void _shareEvent(ShareInboxEvent e) {
    if (e is! ShareNeedsChoice || !mounted || !_shown.add(e.id)) return;
    _sharePage = (_sharePage ?? Future.value()).then((_) async {
      if (mounted) await showShareSheet(context, library: library, batch: e);
    });
  }

  /// 在浏览中查看帖子: back to 浏览, wherever the request came from.
  void _reveal() {
    if (library.revealRequest.value == null) return;
    setState(() => _place = Place.browse);
  }

  /// A search from elsewhere (在浏览中查看, a tag tapped in 浏览): the search page has it.
  void _showFilter() {
    if (library.filterRequest.value == null) return;
    setState(() => _place = Place.search);
  }

  void _showSearch() {
    if (library.searchRequest.value == null) return;
    setState(() => _place = Place.search);
  }

  @override
  void dispose() {
    _activity.dispose();
    library.removeListener(_changed);
    library.revealRequest.removeListener(_reveal);
    library.filterRequest.removeListener(_showFilter);
    library.searchRequest.removeListener(_showSearch);
    QuickAction.requests.removeListener(_quickDownload);
    _shareEvents?.cancel();
    prefs.removeListener(_changed);
    ApplePlatform.instance.windowControls.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  List<Place> _primary(ShellLayout l) => l == ShellLayout.bar ? const [..._barPlaces, Place.search] : Place.primary;

  /// The main place a place belongs to in the bar.
  Place _primaryOf(Place p, ShellLayout l) => _primary(l).contains(p) ? p : Place.allFolders;

  void _select(Place p) => setState(() => _place = p);

  /// 浏览 tapped twice in a row reshuffles it.
  DateTime? _lastBrowseTap;
  void _barTapped(Place p) {
    final now = DateTime.now();
    final again = p == Place.browse && _place == p && _lastBrowseTap != null && now.difference(_lastBrowseTap!) < const Duration(milliseconds: 400);
    _lastBrowseTap = p == Place.browse && !again ? now : null;
    if (again) {
      HapticFeedback.lightImpact();
    } else if (p != _place) {
      HapticFeedback.selectionClick();
    }
    if (again) library.shuffleRequest.value++;
    if (p == Place.search) SearchPage.focusRequest.value++;
    _select(p);
  }

  /// Opens a place from inside a page (the folders page opening a grid).
  void open(Place p) {
    final layout = ShellLayout.of(MediaQuery.sizeOf(context));
    if (layout != ShellLayout.bar) {
      setState(() => _place = p);
    } else {
      setState(() => _place = Place.allFolders);
      _navigator(Place.allFolders).currentState?.push(MaterialPageRoute(builder: (_) => _page(p, layout)));
    }
  }

  Widget _page(Place p, ShellLayout layout) {
    if (p == Place.browse) return BrowsePage(library: library);
    if (p == Place.search) return SearchPage(library: library);
    if (p == Place.settings) return SettingsPage(library: library, layout: layout);
    if (p == Place.allFolders) return FoldersPage(library: library, onOpen: open, foldersOnly: layout != ShellLayout.bar);
    return GridPage(library: library, place: p, key: ValueKey(p.id));
  }

  /// A place's page in its own navigator: its subpages open beside the navigation.
  Widget _stack(Place p, ShellLayout layout) => Navigator(
        key: _navigator(p),
        onGenerateRoute: (_) => MaterialPageRoute(builder: (context) => _page(p, ShellLayout.of(MediaQuery.sizeOf(context)))),
      );

  @override
  Widget build(BuildContext context) {
    final layout = ShellLayout.of(MediaQuery.sizeOf(context));
    return ShellBackHandler(
      navigator: () => _navigator(layout == ShellLayout.bar ? _primaryOf(_place, layout) : _place).currentState,
      child: DropImport(
        shares: library.shares,
        child: MascotPetLayer(
          child: Stack(children: [
            Positioned.fill(
              child: switch (layout) {
                ShellLayout.bar => _withChrome(_barLayout()),
                ShellLayout.sidebar => _sidebarLayout(),
              },
            ),
            // over every page; above the floating bar on a phone (its capsule is about 72 high)
            ActivityPanel(center: _activity, compact: layout == ShellLayout.bar, bottomInset: layout == ShellLayout.bar ? 72 : 0),
          ]),
        ),
      ),
    );
  }

  /// The bar touches the window's top-leading corner: everything moves below a windowed iPad's
  /// window controls.
  Widget _withChrome(Widget child) {
    final top = WindowChrome.top(context);
    if (top == 0) return child;
    final mq = MediaQuery.of(context);
    return MediaQuery(
      data: mq.copyWith(padding: mq.padding.copyWith(top: mq.padding.top > top ? mq.padding.top : top)),
      child: child,
    );
  }

  Widget _primaryStacks(Place current, ShellLayout layout) {
    final liveFolders = library.folders?.folders.map((f) => f.name).toSet();
    if (liveFolders != null) {
      _mounted.removeWhere((p) {
        if (p.folder != null && !liveFolders.contains(p.folder) && p != current) {
          _navigators.remove(p.id);
          return true;
        }
        return false;
      });
    }
    if (!_mounted.contains(current)) _mounted.add(current);
    return IndexedStack(
      index: _mounted.indexOf(current),
      children: [for (final p in _mounted) _stack(p, layout)],
    );
  }

  Widget _barLayout() {
    final current = _primaryOf(_place, ShellLayout.bar);
    return Scaffold(
      // the pages run under the floating bar; their padding keeps what is last above it
      extendBody: true,
      body: _primaryStacks(current, ShellLayout.bar),
      bottomNavigationBar: FloatingNavBar(places: _barPlaces, trailing: Place.search, current: current, onTap: _barTapped),
    );
  }

  /// The sidebar: every place, one tap away.
  Widget _sidebarLayout() {
    final folders = library.folders?.folders ?? const [];
    final scheme = Theme.of(context).colorScheme;
    Widget item(Place p, {String? count}) {
      final selected = _place == p;
      final row = Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 1),
        child: MascotPress(
          p.mascotIcon,
          key: ValueKey(p.id),
          onPressed: () {
            if (p == Place.search) SearchPage.focusRequest.value++;
            _select(p);
          },
          builder: (context, mascot, press) => ListTile(
            key: ValueKey('side-${p.id}'),
            dense: true,
            visualDensity: VisualDensity.compact,
            shape: const StadiumBorder(),
            selected: selected,
            selectedColor: scheme.onSecondaryContainer,
            selectedTileColor: scheme.secondaryContainer,
            leading: MascotIcon(mascot, fallback: Icon(selected ? p.selectedIcon : p.icon)),
            title: Text(p.title, overflow: TextOverflow.ellipsis),
            trailing: count == null ? null : Text(count, style: Theme.of(context).textTheme.labelMedium),
            onTap: press,
          ),
        ),
      );
      final folder = p.folder;
      if (folder == null) return row;
      // the folder that was open and is gone: back to all folders
      void open(Offset at) => showFolderMenu(context, library, folder, at, onRenamed: () { if (_place == p) _select(Place.allFolders); }, onDeleted: () { if (_place == p) _select(Place.allFolders); });
      return GestureDetector(onLongPressStart: (d) => open(d.globalPosition), onSecondaryTapUp: (d) => open(d.globalPosition), child: row);
    }

    Widget header(String text) => Padding(
          padding: const EdgeInsets.fromLTRB(28, 16, 16, 4),
          child: Text(text, style: Theme.of(context).textTheme.titleSmall?.copyWith(color: scheme.primary)),
        );

    final stats = library.stats;
    final leading = WindowChrome.leading(context);
    final mq = MediaQuery.of(context);
    return Scaffold(
      // the page area below gets `mq`, keyboard included, and each page's own Scaffold makes room
      // for it: here too, and it counts twice (on an iPad, more than the height of the screen)
      resizeToAvoidBottomInset: false,
      body: Stack(children: [
        Row(children: [
          SizedBox(
            width: _dragWidth ?? prefs.sidebarWidth,
            child: Material(
              color: scheme.surfaceContainerLow,
              child: SafeArea(
                right: false,
                child: Column(children: [
                  // in line with the window's controls (a windowed iPad): the app, at the
                  // sidebar's end so the controls keep the start; the places start below them
                  // room for the window's controls (a windowed iPad): the places start below
                  if (leading.height > 0) SizedBox(height: (leading.bottom - mq.padding.top).clamp(28, 200)),
                  Expanded(
                    child: ListenableBuilder(listenable: prefs, builder: (context, _) => ListView(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      children: [
                        item(Place.search),
                        item(Place.browse),
                        item(Place.settings),
                        header(L('sidebar.mediaTypes')),
                        item(Place.photos, count: stats == null ? null : '${stats.photos}'),
                        item(Place.videos, count: stats == null ? null : '${stats.videos}'),
                        header(L('place.folders')),
                        item(Place.allFolders),
                        for (final f in folders) item(Place.folder(f.name), count: '${f.count}'),
                        header(L('sidebar.other')),
                        for (final p in Place.offered) item(p),
                      ],
                    )),
                  ),
                ]),
              ),
            ),
          ),
          // the sidebar's edge: drag it to make the sidebar wider or narrower
          MouseRegion(
              cursor: SystemMouseCursors.resizeColumn,
              child: GestureDetector(
                key: const ValueKey('sidebarEdge'),
                behavior: HitTestBehavior.opaque,
                onHorizontalDragStart: (_) => _dragWidth = prefs.sidebarWidth,
                onHorizontalDragUpdate: (d) => setState(() => _dragWidth = ((_dragWidth ?? prefs.sidebarWidth) + d.delta.dx).clamp(200.0, 420.0)),
                onHorizontalDragEnd: (_) {
                  prefs.sidebarWidth = _dragWidth ?? prefs.sidebarWidth;
                  _dragWidth = null;
                },
                child: const SizedBox(width: 9, child: Center(child: VerticalDivider(width: 1))),
              ),
            ),
          Expanded(child: _primaryStacks(_place, ShellLayout.sidebar)),
        ]),
      ]),
    );
  }
}

/// The system's back goes to the open place's own navigator first: left alone it only asks the root
/// one, which has nothing to go back to and leaves the app from any subpage.
class ShellBackHandler extends StatelessWidget {
  const ShellBackHandler({super.key, required this.navigator, required this.child});
  final NavigatorState? Function() navigator;
  final Widget child;

  @override
  Widget build(BuildContext context) => PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) async {
          if (didPop) return;
          final open = navigator();
          if (open != null && await open.maybePop()) return;
          await SystemNavigator.pop();
        },
        child: child,
      );
}

/// A phone's places as Material 3 Expressive's floating bar: a capsule over the page, as wide as
/// its contents; the chosen place opens up to show its name. [trailing] (the search) is a round
/// button of its own beside it, as the search tab of the native iPhone app.
class FloatingNavBar extends StatelessWidget {
  const FloatingNavBar({super.key, required this.places, this.trailing, required this.current, required this.onTap});
  final List<Place> places;
  final Place? trailing;
  final Place current;
  final void Function(Place) onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return SafeArea(
      top: false,
      minimum: const EdgeInsets.only(bottom: 12),
      child: Row(mainAxisAlignment: MainAxisAlignment.center, mainAxisSize: MainAxisSize.max, children: [
        Material(
          key: const ValueKey('floatingBar'),
          color: scheme.surfaceContainer,
          elevation: 4,
          shadowColor: Colors.black38,
          shape: const StadiumBorder(),
          clipBehavior: Clip.antiAlias,
          child: Padding(
            padding: const EdgeInsets.all(6),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              for (final p in places) _FloatingNavItem(place: p, selected: p == current, onTap: () => onTap(p)),
            ]),
          ),
        ),
        if (trailing case final t?) ...[
          const SizedBox(width: 10),
          Material(
            key: const ValueKey('floatingBarTrailing'),
            color: scheme.surfaceContainer,
            elevation: 4,
            shadowColor: Colors.black38,
            shape: const StadiumBorder(),
            clipBehavior: Clip.antiAlias,
            child: Padding(
              padding: const EdgeInsets.all(6),
              child: _FloatingNavItem(place: t, selected: t == current, onTap: () => onTap(t), showTitle: false),
            ),
          ),
        ],
      ]),
    );
  }
}

class _FloatingNavItem extends StatelessWidget {
  const _FloatingNavItem({required this.place, required this.selected, required this.onTap, this.showTitle = true});
  final Place place;
  final bool selected;
  /// The chosen place opens up to show its name (not the round search button).
  final bool showTitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final color = selected ? scheme.onSecondaryContainer : scheme.onSurfaceVariant;
    const spring = Curves.easeOutCubic;
    const time = Duration(milliseconds: 260);
    return MascotPress(
      place.mascotIcon,
      onPressed: onTap,
      builder: (context, mascot, press) => Tooltip(
        message: selected && showTitle ? '' : place.title,
        child: Semantics(
          selected: selected,
          button: true,
          label: place.title,
          child: AnimatedContainer(
            duration: time,
            curve: spring,
            decoration: ShapeDecoration(color: selected ? scheme.secondaryContainer : Colors.transparent, shape: const StadiumBorder()),
            child: InkWell(
              key: ValueKey('bar-${place.id}'),
              customBorder: const StadiumBorder(),
              onTap: press,
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: showTitle ? 18 : 12, vertical: 12),
                child: AnimatedSize(
                  duration: time,
                  curve: spring,
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    IconTheme.merge(
                      data: IconThemeData(color: color),
                      child: MascotIcon(mascot, fallback: Icon(selected ? place.selectedIcon : place.icon)),
                    ),
                    if (selected && showTitle) ...[
                      const SizedBox(width: 8),
                      Text(place.title, style: Theme.of(context).textTheme.labelLarge?.copyWith(color: color, fontWeight: FontWeight.w600)),
                    ],
                  ]),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
