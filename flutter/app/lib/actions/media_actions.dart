import 'package:flutter/material.dart';
import 'package:tl_core/tl_core.dart';

import '../app/library.dart';
import '../app/places.dart';
import '../app/jobs.dart';
import '../l10n/l10n.dart';
import '../services/offload_support.dart';
import 'share_media.dart';
import 'tag_picker.dart';
import '../widgets/text_menu.dart';
import '../widgets/menus.dart';

/// Menus open quickly and whole (the default fades the items in one by one).
const menuAnimation = AnimationStyle(duration: Duration(milliseconds: 120), reverseDuration: Duration(milliseconds: 80));

/// The long-press menu of a media, the same in every grid and on the cards (the native apps'
/// context menus): show its post in 浏览, tags, folders, the bin. Every change can be undone from
/// the message it leaves.
Future<void> showMediaMenu(
  BuildContext context, {
  required LibraryModel library,
  required FeedItem item,
  required Offset position,
  Place? place,
  /// Selects this tile (the grid's selection begins with it), or takes it out again; null where
  /// there is nothing to select.
  VoidCallback? onSelect,
  bool selected = false,
  /// Everything chosen, when [item] is one of them: the menu is for all of it.
  List<FeedItem>? chosen,
  /// The choice has been acted on.
  VoidCallback? onDone,
  /// What the menu stands beside (its place on the screen) instead of [position].
  Rect? beside,
}) async {
  final media = chosen ?? [item], ids = [for (final i in media) i.media_id], several = media.length > 1;
  final favorite = media.any((i) => i.favorite);
  // the first of them to go from the bin
  final first = media.reduce((a, b) => (binTrashedAt[b.media_id] ?? double.infinity) < (binTrashedAt[a.media_id] ?? double.infinity) ? b : a);
  void act(ActionKind kind, String Function(int n) done, {String? folder}) {
    onDone?.call();
    runMediaAction(context, library, kind, media: ids, folder: folder, done: done);
  }

  final inBin = place == Place.trash;
  final loose = item.post_id.startsWith('loose:');
  final folder = place?.folder;
  final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
  MenuEntry<VoidCallback> entry(IconData icon, String label, VoidCallback action, {String? key, bool danger = false}) => MenuEntry(
        key: key == null ? null : ValueKey(key),
        value: action,
        child: Row(children: [
          Icon(icon, size: 20, color: danger ? Theme.of(context).colorScheme.error : null),
          const SizedBox(width: 12),
          Flexible(child: Text(label, style: danger ? TextStyle(color: Theme.of(context).colorScheme.error) : null)),
        ]),
      );
  final picked = await showAppMenu<VoidCallback>(
    context: context,
    position: RelativeRect.fromRect((beside == null ? overlay.globalToLocal(position) : _besideOf(overlay.globalToLocal(beside.topLeft) & beside.size, overlay.size)) & const Size(1, 1), Offset.zero & overlay.size),
    items: [
      // how long it has left in the bin, as the other apps say it (not something to tap)
      if (inBin && _daysLeft(first) != null) ...[
        MenuEntry<VoidCallback>(enabled: false, child: Row(children: [const Icon(Icons.schedule, size: 20), const SizedBox(width: 12), Text(_daysLeft(first)!)])),
        const PopupMenuDivider(),
      ],
      if (onSelect != null) entry(selected ? Icons.radio_button_unchecked : Icons.check_circle_outline, selected ? L('common.deselect') : L('common.select'), onSelect),
      if (inBin) ...[
        entry(Icons.restore, L('common.restore'), () => act(ActionKind.restore, (n) => L('trash.restored', [n]))),
        entry(Icons.delete_forever_outlined, L('common.deletePermanently'), () async {
          await purgeMedia(context, library, ids);
          onDone?.call();
        }, danger: true),
      ] else ...[
        // where it is in 浏览: a loose media on its own, a post's media with its post
        if (!several) entry(Icons.dynamic_feed_outlined, loose ? L('grid.revealMedia') : L('grid.revealPost'), () => library.reveal(item), key: 'menu-reveal'),
        entry(Icons.ios_share, L('viewer.share'), () => shareItems(context, media), key: 'menu-share'),
        entry(favorite ? Icons.star_border : Icons.star, favorite ? L('common.unfavorite') : L('common.favorite'),
            () => act(favorite ? ActionKind.unfavorite : ActionKind.favorite, (n) => L(favorite ? 'favorite.removed' : 'favorite.added', [n]))),
        if (!several) entry(Icons.sell_outlined, L('card.menu.tagMedia'), () => showTagPicker(context, library, item)),
        if (!loose && !several) entry(Icons.sell, L('card.menu.tagPost'), () => showTagPicker(context, library, item, wholePost: true)),
        entry(Icons.create_new_folder_outlined, L('common.addToFolder'), () async {
          await addToFolder(context, library, media);
          onDone?.call();
        }),
        if (folder != null)
          entry(Icons.folder_off_outlined, L('common.removeFromFolder'),
              () => act(ActionKind.folderRemove, (n) => L('folder.removed', [n, folder]), folder: folder)),
        entry(Icons.delete_outline, L(several ? 'grid.moveToTrash' : 'grid.trashMedia'), () => act(ActionKind.trash, (n) => L('trash.moved', [n])), danger: true),
        if (!loose && !several)
          entry(Icons.delete_sweep_outlined, L('grid.trashPost'), () => runMediaAction(context, library, ActionKind.trash, posts: [item.post_id], done: (n) => L('trash.moved', [n])), danger: true),
      ],
    ],
  );
  picked?.call();
}

/// Where a menu's corner goes to leave [r] in sight: under it, or over it near the screen's foot.
Offset _besideOf(Rect r, Size screen) {
  // (the longest for several media: six rows and its padding)
  const height = 6 * kMinInteractiveDimension + 12, gap = 16.0;
  return Offset(r.left, screen.height - r.bottom - gap >= height || r.top < height + gap ? r.bottom + gap : r.top - gap - height);
}

/// Runs an action and leaves a message with 撤销.
Future<void> runMediaAction(BuildContext context, LibraryModel library, ActionKind kind,
    {List<String> media = const [], List<String> posts = const [], String? folder, required String Function(int n) done}) async {
  final messenger = ScaffoldMessenger.of(context);
  if (kind == ActionKind.restore && media.isNotEmpty) {
    final offloaded = [
      for (final id in media)
        if (OffloadSupport.viewPath(id)?.original != true) id,
    ];
    if (offloaded.isNotEmpty) {
      final cancelled = ValueNotifier(false);
      var unavailable = 0;
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (c) => AlertDialog(
          title: Text(L('offload.restore.fetching')),
          content: const LinearProgressIndicator(),
          actions: [
            TextButton(
              onPressed: () {
                cancelled.value = true;
                Navigator.pop(c);
              },
              child: Text(L('common.cancel')),
            ),
          ],
        ),
      );
      for (final id in offloaded) {
        if (cancelled.value) break;
        final res = await OffloadSupport.ensureOriginal(id, cancelled: cancelled);
        if (res.kind != EnsureOutcomeKind.done && res.kind != EnsureOutcomeKind.cancelled) {
          unavailable++;
        }
      }
      // the dialog is on the root navigator (showDialog's default), not the tab's
      if (!cancelled.value && context.mounted) {
        Navigator.of(context, rootNavigator: true).pop();
      }
      if (cancelled.value) return;
      if (unavailable > 0 && context.mounted) {
        messenger.showSnackBar(SnackBar(content: Text(L('offload.restore.unavailable', [unavailable]))));
      }
    }
  }
  final ActionReceipt receipt;
  try {
    // a large selection takes a while: never on the thread that draws
    receipt = await Core.actionAsync(kind, media: media, posts: posts, folder: folder);
  } catch (e) {
    messenger.showSnackBar(SnackBar(content: Text('$e')));
    return;
  }
  library.refresh();
  if (receipt.changes.isEmpty) return;
  messenger.showSnackBar(SnackBar(
    content: Text(done(receipt.changes.length)),
    // with an action a SnackBar otherwise stays until the action is used
    persist: false,
    action: SnackBarAction(
      label: L('common.undo'),
      onPressed: () {
        final n = Core.undo(receipt);
        library.refresh();
        messenger.showSnackBar(SnackBar(content: Text(L('undo.done', [n]))));
      },
    ),
  ));
}

Future<void> purgeMedia(BuildContext context, LibraryModel library, List<String> media) async {
  // what the person sees now is what the confirmation is about: a media restored and binned again
  // on another device meanwhile is a new one, and the core leaves it alone
  final snapshot = await Core.binSnapshotAsync(media: media);
  if (!context.mounted) return;
  final ok = await showDialog<bool>(
    context: context,
    builder: (c) => AlertDialog(
      title: Text(L('trash.purgeTitle')),
      content: Text(L('trash.purgeMessage', [L('trash.moved', [media.length])])),
      actions: [
        TextButton(onPressed: () => Navigator.pop(c, false), child: Text(L('common.cancel'))),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: Theme.of(c).colorScheme.error),
          onPressed: () => Navigator.pop(c, true),
          child: Text(L('common.deletePermanently')),
        ),
      ],
    ),
  );
  if (ok != true || !context.mounted) return;
  final n = (await Core.actionAsync(ActionKind.purge, media: media, snapshot: snapshot)).changes.length;
  await library.refresh();
  if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(L('trash.purged', [n]))));
}

/// Chooses a folder, or names a new one (made here); null when cancelled.
Future<String?> pickFolder(BuildContext context, LibraryModel library) async {
  final folders = library.folders?.folders ?? const <Folder>[];
  final name = TextEditingController();
  final chosen = await showDialog<String>(
    context: context,
    builder: (c) => StatefulBuilder(builder: (c, setState) {
      final typed = name.text.trim();
      return AlertDialog(
        title: Text(L('common.addToFolder')),
        content: SizedBox(
          width: 360,
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            TextField(contextMenuBuilder: appTextMenu, controller: name, decoration: InputDecoration(hintText: L('common.newFolder')), onChanged: (_) => setState(() {})),
            if (typed.isNotEmpty && !folders.any((f) => f.name == typed))
              ListTile(leading: const Icon(Icons.create_new_folder_outlined), title: Text(L('folderPicker.new', [typed])), onTap: () => Navigator.pop(c, typed)),
            Flexible(
              child: ListView(shrinkWrap: true, children: [
                for (final f in folders)
                  ListTile(leading: const Icon(Icons.folder_outlined), title: Text(f.name), trailing: Text('${f.count}'), onTap: () => Navigator.pop(c, f.name)),
              ]),
            ),
          ]),
        ),
        actions: [TextButton(onPressed: () => Navigator.pop(c), child: Text(L('common.cancel')))],
      );
    }),
  );
  if (chosen == null || chosen.isEmpty) return null;
  if (!folders.any((f) => f.name == chosen)) await createFolder(chosen);
  return chosen;
}

/// Puts the chosen media into a folder: those media only, as the grids of the other apps (a whole
/// post has its own item on a card).
Future<void> addToFolder(BuildContext context, LibraryModel library, List<FeedItem> items) async {
  final folder = await pickFolder(context, library);
  if (folder == null || !context.mounted) return;
  runMediaAction(context, library, ActionKind.folderAdd, media: [for (final i in items) i.media_id], folder: folder, done: (_) => L('tags.toFolder.done', [folder]));
}

/// How long [item] has left in the bin, or null when that is not known.
String? _daysLeft(FeedItem item) {
  final at = binTrashedAt[item.media_id];
  if (at == null || at <= 0) return null;
  final keep = Core.trashKeepDays();
  if (keep == 0) return L('trash.keepForever');
  final d = keep - (DateTime.now().millisecondsSinceEpoch - at) / 86400000;
  return d < 1 ? L('trash.deletingSoon') : L('trash.daysLeft', [d.ceil()]);
}
