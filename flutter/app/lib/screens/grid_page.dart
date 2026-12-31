
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:tl_core/tl_core.dart';

import '../app/library.dart';
import '../app/places.dart';
import '../app/prefs.dart';

import 'package:flutter/services.dart';

import '../actions/drag_out.dart';
import '../actions/folder_actions.dart';
import '../actions/media_actions.dart';
import '../actions/search_export.dart';
import '../actions/share_media.dart';
import '../grid/zoom_grid.dart';
import '../l10n/l10n.dart';
import 'viewer_page.dart';
import '../app/jobs.dart';
import '../widgets/media_image.dart';
import '../widgets/menus.dart';

/// A place's media on the zoomable grid (图片, 视频, a folder, 回收站…): tap opens the viewer
/// over the same list.
class GridPage extends StatefulWidget {
  const GridPage({super.key, required this.library, required this.place});
  final LibraryModel library;
  final Place place;

  @override
  State<GridPage> createState() => _GridPageState();
}

class _GridPageState extends State<GridPage> {
  final _grid = GlobalKey<ZoomGridState>();

  /// The "…" menu, as the native grid's: 在浏览中查看, and for a folder its ZIP,
  /// renaming and deleting; the bin's: when it empties itself, restore all, empty it.
  Widget _moreMenu(List<FeedItem> items) {
    final folder = widget.place.folder;
    final inBin = widget.place == Place.trash;
    PopupMenuEntry<VoidCallback> e(IconData icon, String label, VoidCallback action, {bool danger = false, String? key}) => MenuEntry(
          key: key == null ? null : ValueKey(key),
          value: action,
          child: Row(children: [
            Icon(icon, size: 20, color: danger ? Theme.of(context).colorScheme.error : null),
            const SizedBox(width: 12),
            Flexible(child: Text(label, style: danger ? TextStyle(color: Theme.of(context).colorScheme.error) : null)),
          ]),
        );
    return PopupMenuButton<VoidCallback>(
      clipBehavior: Clip.antiAlias,
      key: const ValueKey('gridMore'),
      icon: const Icon(Icons.more_horiz),
      popUpAnimationStyle: menuAnimation,
      onSelected: (a) => a(),
      itemBuilder: (context) => [
        if (inBin) ...[
          e(Icons.schedule, L('trash.autoDelete', [_keepTitle(Core.trashKeepDays())]), _chooseKeep),
          e(Icons.undo, L('trash.restoreAll'), () => runMediaAction(context, widget.library, ActionKind.restore, media: [for (final i in items) i.media_id], done: (n) => L('trash.restored', [n]))),
          const PopupMenuDivider(),
          e(Icons.delete_forever_outlined, L('trash.emptyEllipsis'), () => purgeMedia(context, widget.library, [for (final i in items) i.media_id]), danger: true),
        ] else ...[
          e(Icons.swap_vert, '${L('grid.sort')}: ${_sortTitle(Prefs.instance.gridSortKey)}', _chooseSort, key: 'gridSort'),
          if (widget.place.filter != null && folder == null && !Place.mediaKinds.contains(widget.place))
            e(Icons.view_agenda_outlined, L('grid.revealMedia'), () {
              widget.library.showInBrowse(widget.place.filter!);
              Navigator.of(context).popUntil((r) => r.isFirst);
            }),
          if (folder != null) ...[
            const PopupMenuDivider(),
            e(Icons.folder_zip_outlined, L('folder.exportZip'), () => exportToFile(context, Core.mediaIdsInFolder(folder),
                ExportOptions(tags: false, folders: false, media_only: true), '${folder.replaceAll('/', '_')}.zip')),
            e(Icons.edit_outlined, L('folder.renameEllipsis'), () => renameFolder(context, widget.library, folder, onDone: () => Navigator.of(context).maybePop())),
            e(Icons.delete_outline, L('folder.deleteEllipsis'), () => deleteFolder(context, widget.library, folder, onDone: () => Navigator.of(context).maybePop()), danger: true),
          ],
        ],
      ],
    );
  }

  static String _sortTitle(String key) => switch (key) {
        'added' => L('grid.sort.added'),
        'posted' => L('grid.sort.posted'),
        _ => L('grid.sort.default'),
      };

  /// 排序方式: 默认 / 添加时间 / 发布时间, then 最新的在前 / 最早的在前 (off for 默认), as the
  /// native grid's More ▸ 排序方式. Every grid follows the choice (`Prefs.gridSort`).
  Future<void> _chooseSort() async {
    await showDialog<void>(
      context: context,
      builder: (c) => StatefulBuilder(builder: (c, redraw) {
        final p = Prefs.instance;
        final timed = p.gridSortKey != 'none';
        return SimpleDialog(
          key: const ValueKey('gridSortDialog'),
          title: Text(L('grid.sort')),
          children: [
            RadioGroup<String>(
              groupValue: p.gridSortKey,
              onChanged: (v) => redraw(() => p.gridSortKey = v!),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                for (final k in Prefs.gridSortKeys) RadioListTile<String>(key: ValueKey('gridSort.$k'), value: k, title: Text(_sortTitle(k))),
              ]),
            ),
            const Divider(),
            RadioGroup<bool>(
              groupValue: timed ? p.gridSortNewest : null,
              onChanged: (v) => redraw(() => p.gridSortNewest = v!),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                RadioListTile<bool>(key: const ValueKey('gridSort.newest'), value: true, enabled: timed, title: Text(L('grid.sort.newest'))),
                RadioListTile<bool>(key: const ValueKey('gridSort.oldest'), value: false, enabled: timed, title: Text(L('grid.sort.oldest'))),
              ]),
            ),
          ],
        );
      }),
    );
  }

  /// The order changed (here or on another grid page): load again in it.
  void _sortChanged() {
    if (widget.place != Place.trash && Prefs.instance.gridSort != _loadedSort) _load();
  }

  FeedSort? _loadedSort;

  static const _keepChoices = [7, 30, 90, 365, 0];
  static String _keepTitle(int days) => switch (days) {
        7 || 30 || 90 || 365 => L('trash.keep.$days'), // i18n-exempt: keys trash.keep.<days>
        0 => L('trash.neverShort'),
        _ => L('trash.keep.days', [days]),
      };

  Future<void> _chooseKeep() async {
    final now = Core.trashKeepDays();
    final days = await showDialog<int>(
      context: context,
      builder: (c) => SimpleDialog(
        title: Text(L('trash.autoDelete', [_keepTitle(now)])),
        children: [
          RadioGroup<int>(
            groupValue: now,
            onChanged: (v) => Navigator.pop(c, v),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              for (final d in _keepChoices) RadioListTile<int>(value: d, title: Text(d == 0 ? L('trash.never') : L('trash.after', [_keepTitle(d)]))),
            ]),
          ),
        ],
      ),
    );
    if (days == null || days == now) return;
    Core.setTrashKeepDays(days);
    await coreRunAsync(Core.expireTrash);
    await widget.library.refresh();
    _load();
  }

  List<FeedItem>? _items;
  int _revision = -1;
  int _generation = 0;
  /// Selection mode: the media chosen, by id (a reload may put others at the same places); null
  /// when not selecting.
  Set<String>? _selected;

  void _toggle(int i) {
    final id = _items![i].media_id;
    setState(() => _selected!.contains(id) ? _selected!.remove(id) : _selected!.add(id));
  }

  List<FeedItem> get _chosen => [for (final i in _items ?? const <FeedItem>[]) if (_selected?.contains(i.media_id) ?? false) i];

  /// The places of the chosen media in the list on screen.
  Set<int>? get _selectedPlaces {
    final ids = _selected;
    if (ids == null) return null;
    final items = _items ?? const <FeedItem>[];
    return {for (var i = 0; i < items.length; i++) if (ids.contains(items[i].media_id)) i};
  }

  void _endSelecting() => setState(() => _selected = null);

  /// What a slide began with, and whether it chooses or takes out.
  Set<String> _slideBase = const {};
  bool _slideAdds = true;

  /// A finger slides over tiles while selecting: all between the first and the last are chosen, or
  /// taken out when the first one was.
  void _slide(int from, int to, {required bool begins}) {
    final items = _items!, chosen = _selected;
    if (chosen == null || from >= items.length || to >= items.length) return;
    if (begins) {
      _slideBase = {...chosen};
      _slideAdds = !chosen.contains(items[from].media_id);
    }
    final over = {for (var i = math.min(from, to); i <= math.max(from, to); i++) items[i].media_id};
    setState(() => _selected = _slideAdds ? _slideBase.union(over) : _slideBase.difference(over));
  }

  bool _menuOpen = false;

  /// The long-press menu: on one of the chosen for all of them, gathered in a pile; on another tile
  /// for that one alone.
  Future<void> _menu(int i, Offset at) async {
    HapticFeedback.mediumImpact();
    final item = _items![i], id = item.media_id;
    final chosen = _selected?.contains(id) ?? false, all = chosen ? _chosen : null;
    final pile = all != null && all.length > 1 ? _grid.currentState?.gather(i) : null;
    _menuOpen = true;
    await showMediaMenu(context, library: widget.library, item: item, position: at, place: widget.place, selected: chosen, chosen: all, beside: pile,
        onDone: () {
          if (chosen && mounted) _endSelecting();
        },
        onSelect: () => setState(() {
              final s = _selected ??= <String>{};
              s.contains(id) ? s.remove(id) : s.add(id);
            }));
    _menuOpen = false;
    _grid.currentState?.scatter();
  }

  /// What a drag that begins on this tile takes along: while selecting, and never from the bin.
  List<FeedItem> _draggedFrom(int i) {
    if (_selected == null || widget.place == Place.trash) return const [];
    final item = _items![i];
    return _selected!.contains(item.media_id) ? _chosen : [item];
  }

  void _touch(int? i) {
    final items = i == null ? const <FeedItem>[] : _draggedFrom(i);
    final at = i == null ? null : _grid.currentState?.tileGlobalRect(_items![i].media_id);
    if (items.isEmpty || at == null) return DragOut.notReady();
    unawaited(DragOut.ready(context, items, at, _grid.currentState?.pictureOf(i!), _dragBegan));
  }

  /// The media are under the finger now: the menu and the pile make way.
  void _dragBegan() {
    if (mounted && _menuOpen) Navigator.of(context).pop();
  }

  Future<void> _dragOut(int i) async {
    final items = _draggedFrom(i);
    final picture = items.isEmpty ? null : _grid.currentState?.pilePicture(i, items.length, Theme.of(context).colorScheme.primary);
    if (picture == null) return;
    final began = await DragOut.start(context, items, picture);
    picture.dispose();
    if (began) _dragBegan();
  }

  /// Several at once are asked about first, as in the other apps.
  Future<bool> _confirmTrash(int count) async =>
      await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: Text(L('grid.trashConfirm.title')),
          content: Text(L('grid.trashConfirm', [count])),
          actions: [
            TextButton(onPressed: () => Navigator.pop(c, false), child: Text(L('common.cancel'))),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: Theme.of(c).colorScheme.error),
              onPressed: () => Navigator.pop(c, true),
              child: Text(L('grid.moveToTrash')),
            ),
          ],
        ),
      ) ??
      false;

  @override
  void initState() {
    super.initState();
    widget.library.addListener(_changed);
    Prefs.instance.addListener(_sortChanged);
    HardwareKeyboard.instance.addHandler(_key);
    _load();
  }

  /// Ctrl or ⌘ with + or −: for the grid on top, wherever the keyboard focus is at the moment
  /// (coming from the sidebar it is not in the grid).
  bool _key(KeyEvent e) {
    if (e is KeyUpEvent) return false;
    final keys = HardwareKeyboard.instance;
    if (!keys.isControlPressed && !keys.isMetaPressed) return false;
    final k = e.logicalKey;
    final step = k == LogicalKeyboardKey.equal || k == LogicalKeyboardKey.add || k == LogicalKeyboardKey.numpadAdd
        ? -1
        : k == LogicalKeyboardKey.minus || k == LogicalKeyboardKey.numpadSubtract
            ? 1
            : 0;
    if (step == 0 || !mounted || !_onTop()) return false;
    _grid.currentState?.step(step);
    return true;
  }

  /// Nothing over this page, in its own navigator or the ones around it, and its tab is showing.
  bool _onTop() {
    if (!TickerMode.valuesOf(context).enabled) return false;
    var at = context;
    while (true) {
      final route = ModalRoute.of(at);
      if (route == null) return true;
      if (!route.isCurrent) return false;
      final navigator = route.navigator;
      if (navigator == null) return true;
      at = navigator.context;
    }
  }

  @override
  void dispose() {
    widget.library.removeListener(_changed);
    Prefs.instance.removeListener(_sortChanged);
    HardwareKeyboard.instance.removeHandler(_key);
    super.dispose();
  }

  void _changed() {
    if (widget.library.revision != _revision) _load();
  }

  Future<void> _load() async {
    _revision = widget.library.revision;
    final gen = ++_generation;
    final place = widget.place;
    final List<FeedItem> items;
    if (place == Place.trash) {
      items = await loadBin();
    } else {
      _loadedSort = Prefs.instance.gridSort;
      items = await widget.library.feed(FeedRequest(sort: _loadedSort!, filter: place.filter));
    }
    if (!mounted || gen != _generation) return;
    setState(() {
      _items = items;
      // what has gone from the list is no longer chosen
      final here = {for (final i in items) i.media_id};
      _selected = _selected?.where(here.contains).toSet();
    });
  }

  String _subtitle(List<FeedItem> items) {
    final videos = items.where((i) => i.kind == MediaKind.video).length;
    final photos = items.length - videos;
    return [
      if (photos > 0) L('grid.photos', [photos]),
      if (videos > 0) L('grid.videos', [videos]),
    ].join(' · ');
  }

  @override
  Widget build(BuildContext context) {
    final items = _items;
    final selected = _selectedPlaces;
    final inBin = widget.place == Place.trash;
    final scheme = Theme.of(context).colorScheme;
    final pad = MediaQuery.paddingOf(context);
    // Material 3 Expressive's floating toolbars: where you are, and what can be done here, as
    // capsules of their own; the grid runs under them
    Widget capsule(Widget child, {Key? key}) => Material(
          key: key,
          color: scheme.surfaceContainer,
          elevation: 4,
          shadowColor: Colors.black38,
          shape: const StadiumBorder(),
          child: SizedBox(height: 52, child: child),
        );
    final canPop = Navigator.of(context).canPop();
    final floating = Padding(
      padding: EdgeInsets.only(top: pad.top + 6, left: 12, right: 12),
      child: Row(children: [
        Expanded(
          child: Align(
            alignment: AlignmentDirectional.centerStart,
            child: capsule(
            key: const ValueKey('gridTitle'),
            Row(mainAxisSize: MainAxisSize.min, children: [
              SizedBox(width: canPop ? 4 : 18),
              if (canPop) const BackButton(),
              Flexible(
                child: Padding(
                  padding: const EdgeInsets.only(right: 18),
                  child: selected != null
                      ? Text(selected.isEmpty ? L('grid.selectItems') : L('grid.selected', [selected.length]), maxLines: 1, overflow: TextOverflow.ellipsis, style: Theme.of(context).textTheme.titleSmall)
                      : Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                          Text(widget.place.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: Theme.of(context).textTheme.titleSmall),
                          if (items != null && items.isNotEmpty) Text(_subtitle(items), maxLines: 1, overflow: TextOverflow.ellipsis, style: Theme.of(context).textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant)),
                        ]),
                ),
              ),
            ]),
            ),
          ),
        ),
        const SizedBox(width: 8),
        capsule(
          key: const ValueKey('gridTools'),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
          if (selected != null && items != null)
            TextButton(
              onPressed: () => setState(() => selected.length == items.length ? _selected!.clear() : _selected!.addAll(items.map((i) => i.media_id))),
              child: Text(selected.length == items.length ? L('grid.deselectAll') : L('grid.selectAll')),
            ),
          if (selected == null) _moreMenu(items ?? const []),
          if (items != null && items.isNotEmpty)
            TextButton(
              key: const ValueKey('gridSelect'),
              onPressed: () => setState(() => _selected = selected == null ? <String>{} : null),
              child: Text(selected == null ? L('common.select') : L('common.cancel')),
            ),
            ]),
          ),
        ),
      ]),
    );
    return Scaffold(
      bottomNavigationBar: selected == null || selected.isEmpty
          ? null
          : BottomAppBar(
              child: Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
                if (inBin) ...[
                  TextButton.icon(
                    icon: const Icon(Icons.restore),
                    label: Text(L('common.restore')),
                    onPressed: () {
                      runMediaAction(context, widget.library, ActionKind.restore, media: [for (final i in _chosen) i.media_id], done: (n) => L('trash.restored', [n]));
                      _endSelecting();
                    },
                  ),
                  TextButton.icon(
                    icon: Icon(Icons.delete_forever_outlined, color: Theme.of(context).colorScheme.error),
                    label: Text(L('common.deletePermanently'), style: TextStyle(color: Theme.of(context).colorScheme.error)),
                    onPressed: () async {
                      await purgeMedia(context, widget.library, [for (final i in _chosen) i.media_id]);
                      _endSelecting();
                    },
                  ),
                ] else ...[
                  // (five at most in a phone's width: icons, their names in the tips)
                  IconButton(
                    key: const ValueKey('gridShare'),
                    tooltip: L('viewer.share'),
                    icon: const Icon(Icons.ios_share),
                    onPressed: () => shareItems(context, _chosen),
                  ),
                  IconButton(
                    key: const ValueKey('gridAddToFolder'),
                    tooltip: L('common.addToFolder'),
                    icon: const Icon(Icons.create_new_folder_outlined),
                    onPressed: () async {
                      await addToFolder(context, widget.library, _chosen);
                      _endSelecting();
                    },
                  ),
                  if (widget.place.folder case final folder?)
                    IconButton(
                      key: const ValueKey('gridRemoveFromFolder'),
                      tooltip: L('common.removeFromFolder'),
                      icon: const Icon(Icons.folder_off_outlined),
                      onPressed: () {
                        runMediaAction(context, widget.library, ActionKind.folderRemove,
                            media: [for (final i in _chosen) i.media_id], folder: folder, done: (n) => L('folder.removed', [n, folder]));
                        _endSelecting();
                      },
                    ),
                  if (widget.place == Place.favorites)
                    IconButton(
                      key: const ValueKey('gridUnfavorite'),
                      tooltip: L('common.unfavorite'),
                      icon: const Icon(Icons.star_border),
                      onPressed: () {
                        runMediaAction(context, widget.library, ActionKind.unfavorite,
                            media: [for (final i in _chosen) i.media_id], done: (n) => L('favorite.removed', [n]));
                        _endSelecting();
                      },
                    ),
                  IconButton(
                    key: const ValueKey('gridTrash'),
                    tooltip: L('grid.moveToTrash'),
                    icon: Icon(Icons.delete_outline, color: Theme.of(context).colorScheme.error),
                    onPressed: () async {
                      if (!await _confirmTrash(_chosen.length) || !context.mounted) return;
                      runMediaAction(context, widget.library, ActionKind.trash, media: [for (final i in _chosen) i.media_id], done: (n) => L('trash.moved', [n]));
                      _endSelecting();
                    },
                  ),
                ],
              ]),
            ),
      body: Stack(children: [
        Positioned.fill(child: items == null
          ? const Center(child: CircularProgressIndicator())
          : items.isEmpty
              ? Center(child: Text(widget.place == Place.trash ? L('grid.trashEmpty') : L('grid.empty')))
              : ZoomGrid(
                  key: _grid,
                  items: items,
                  store: widget.library.thumbs,
                  padding: EdgeInsets.only(top: pad.top + 64, bottom: pad.bottom),
                  selected: selected,
                  hiddenMediaId: ViewerPage.activeMediaId,
                  onUnfavorite: inBin ? null : (i) {
                    runMediaAction(context, widget.library, ActionKind.unfavorite,
                        media: [items[i].media_id], done: (n) => L('favorite.removed', [n]));
                  },
                  onLongPress: (i, at) {
                    _menu(i, at);
                  },
                  onSlide: _slide,
                  onTouch: _touch,
                  onDragOut: _dragOut,
                  onOpen: (i) {
                    if (selected != null) {
                      _toggle(i);
                      return;
                    }
                    final tapped = items[i];
                    if (tapped.kind == MediaKind.photo) {
                      final px = (MediaQuery.sizeOf(context).longestSide * MediaQuery.devicePixelRatioOf(context)).ceil().clamp(512, 4096);
                      precacheImage(mediaImage(tapped.path, cacheWidth: px, maxSide: 4096), context, onError: (_, _) {});
                    }
                    final initialRect = _grid.currentState?.tileGlobalRect(tapped.media_id);
                    ViewerPage.push(
                      context,
                      library: widget.library,
                      items: items,
                      index: i,
                      sourceRect: (m) =>
                          _grid.currentState?.tileGlobalRect(m.media_id) ??
                          (m.media_id == tapped.media_id ? initialRect : null),
                      sourceBorderRadius: const BorderRadius.all(Radius.circular(4)),
                      cropSource: true,
                    );
                  },
                ),
              ),
        Positioned(left: 0, right: 0, top: 0, child: floating),
      ]),
    );
  }
}
