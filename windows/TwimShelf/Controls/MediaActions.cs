// What can be done to media, the same from every grid and card (the other apps' context menus):
// show its post in 浏览, tags, folders, the bin. Every change can be undone from the message it leaves.
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using TwimShelf.Core;
using TwimShelf.Models;
using static TwimShelf.Services.Strings;

namespace TwimShelf.Controls;

public static class MediaActions
{
    static Window W => MainWindow.Current!;

    public static bool IsLoose(this FeedItem i) => i.PostId.StartsWith("loose:");

    /// The menu of a media (in a grid, on a card, in the viewer), for `all` it stands for: the media
    /// of its tile, or the several picked (`picked`), which leaves out what is for one alone.
    public static MenuFlyout Menu(FeedItem item, Place? place = null, IReadOnlyList<FeedItem>? all = null, bool picked = false)
    {
        all ??= [item];
        var ids = all.Select(i => i.MediaId).ToList();
        var fav = all.Any(i => i.Favorite);
        var lib = LibraryModel.Current;
        var m = new MenuFlyout();
        var I = FolderActions.Item;
        if (place == Place.Trash)
        {
            m.Items.Add(I(L("common.restore"), "", () => _ = Run(ActionKind.Restore, media: [item.MediaId], done: n => L("trash.restored", n))));
            m.Items.Add(I(L("common.deletePermanently"), "", () => _ = Purge([item.MediaId])));
            return m;
        }
        // where it is in 浏览: a loose media on its own, a post's media with its post (as the other apps)
        if (!picked) m.Items.Add(I(item.IsLoose() ? L("grid.revealMedia") : L("grid.revealPost"), "", () => lib.Reveal(item)));
        m.Items.Add(I(
            fav ? L("common.unfavorite") : L("common.favorite"),
            fav ? "\uE8D9" : "\uE735",
            () => _ = Run(fav ? ActionKind.Unfavorite : ActionKind.Favorite, media: ids, done: n => L(fav ? "favorite.removed" : "favorite.added", n))));
        if (!picked) m.Items.Add(I(L("card.menu.tagMedia"), "", () => _ = TagPicker.Show(item, wholePost: false)));
        if (!picked && !item.IsLoose()) m.Items.Add(I(L("card.menu.tagPost"), "", () => _ = TagPicker.Show(item, wholePost: true)));
        m.Items.Add(I(L("common.addToFolder"), "", () => _ = AddToFolder(all)));
        if (place?.Folder is { } folder)
            m.Items.Add(I(L("common.removeFromFolder"), "", () => _ = Run(ActionKind.FolderRemove, media: ids, folder: folder, done: n => L("folder.removed", n, folder))));
        // (no "show in Explorer": the library's own files are not for moving or deleting by hand)
        var share = new MenuFlyoutSubItem { Text = L("viewer.share"), Icon = new FontIcon { Glyph = "\uE72D" } };
        ShareMenu.Fill(share.Items, () => all);
        m.Items.Add(share);
        m.Items.Add(new MenuFlyoutSeparator());
        m.Items.Add(I(L(ids.Count > 1 ? "grid.moveToTrash" : "grid.trashMedia"), "", () => _ = Run(ActionKind.Trash, media: ids, done: n => L("trash.moved", n))));
        if (!picked && !item.IsLoose()) m.Items.Add(I(L("grid.trashPost"), "", () => _ = Run(ActionKind.Trash, posts: [item.PostId], done: n => L("trash.moved", n))));
        return m;
    }

    public static void ShowInExplorer(string path)
    {
        // (Explorer finds nothing with the `/` the core's relative paths bring)
        try { System.Diagnostics.Process.Start("explorer.exe", $"/select,\"{Path.GetFullPath(path)}\""); } catch { }
    }

    /// Runs an action and leaves a message with 撤销.
    public static async Task<ActionReceipt?> Run(ActionKind kind, IEnumerable<string>? media = null, IEnumerable<string>? posts = null, string? folder = null, Func<int, string>? done = null, BinSnapshot? snapshot = null)
    {
        var m = media?.ToList() ?? [];
        var p = posts?.ToList() ?? [];
        // restoring: originals kept on other devices come back first (the core restores only what
        // is here), and stay until the restore is done; those that could not be fetched stay in the bin
        List<string> held = kind == ActionKind.Restore ? (m.Count > 0 ? m : snapshot?.Entries.Select(e => e.Id).ToList() ?? []) : [];
        foreach (var id in held) TlCore.MediaHold(id, true);
        try
        {
            if (held.Count > 0)
            {
                var toFetch = await TlCore.Run(() => held.Where(id => TlCore.MediaViewPath(id)?.Original != true).ToList());
                var unavailable = new HashSet<string>();
                if (toFetch.Count > 0)
                {
                    Dialogs.Toast(W, L("offload.restore.fetching"));
                    foreach (var id in toFetch)
                        if (!await FetchOriginal(id)) unavailable.Add(id);
                }
                if (unavailable.Count > 0)
                {
                    m = [.. m.Where(id => !unavailable.Contains(id))];
                    if (snapshot != null)
                    {
                        var keep = snapshot.Entries.Select(e => e.Id).Where(id => !unavailable.Contains(id)).ToList();
                        snapshot = keep.Count > 0 ? await TlCore.Run(() => TlCore.BinSnapshot(keep)) : null;
                    }
                    Dialogs.Toast(W, L("offload.restore.unavailable", unavailable.Count));
                    if (m.Count == 0 && snapshot == null) return null;
                }
            }
            return await RunNow(kind, m, p, folder, done, snapshot);
        }
        finally { foreach (var id in held) TlCore.MediaHold(id, false); }
    }

    /// Fetches an original from the account's other devices: here, or given up on (no fetch
    /// running, or a minute without it arriving).
    static async Task<bool> FetchOriginal(string id)
    {
        try { await TlCore.Run(() => TlCore.MediaEnsure(id)); } catch { return false; }
        for (var i = 0; i < 400; i++)
        {
            var vp = await TlCore.Run(() => TlCore.MediaViewPath(id));
            if (vp?.Original == true) return true;
            var st = await TlCore.Run(() => TlCore.MediaEnsureStatus(id));
            if (st == null || st.State != "running") return st?.State == "done";
            await Task.Delay(150);
        }
        return false;
    }

    static async Task<ActionReceipt?> RunNow(ActionKind kind, List<string> m, List<string> p, string? folder, Func<int, string>? done, BinSnapshot? snapshot)
    {
        var lib = LibraryModel.Current;
        ActionReceipt receipt;
        try { receipt = await TlCore.Run(() => TlCore.Action(kind, m, p, folder, null, snapshot)); }
        catch (Exception e) { Dialogs.Toast(W, e.Message); return null; }
        _ = lib.Refresh();
        if (done != null)
            Dialogs.Toast(W, done(receipt.Changes.Count), L("common.undo"), async () =>
            {
                var n = await TlCore.Run(() => TlCore.Undo(receipt));
                _ = lib.Refresh();
                Dialogs.Toast(W, L("undo.done", n));
            });
        return receipt;
    }

    /// 永久删除, asked first; what the person sees now is what the confirmation is about.
    public static async Task Purge(IReadOnlyCollection<string>? media)
    {
        var snapshot = await TlCore.Run(() => TlCore.BinSnapshot(media));
        if (snapshot.Entries.Count == 0) return;
        var count = media?.Count ?? snapshot.Entries.Count;
        if (!await Dialogs.Confirm(W, media == null ? L("trash.emptyTitle") : L("trash.purgeTitle"), L("trash.purgeMessage", L("trash.moved", count)), L("common.deletePermanently"), destructive: true)) return;
        var r = await TlCore.Run(() => TlCore.Action(ActionKind.Purge, media ?? [], null, null, null, snapshot));
        await LibraryModel.Current.Refresh();
        Dialogs.Toast(W, L("trash.purged", r.Changes.Count) + (r.Changes.Count < snapshot.Entries.Count ? L("trash.purged.skipped") : ""));
    }

    /// Chooses a folder, or names a new one (made here); null when cancelled.
    public static async Task<string?> PickFolder()
    {
        var folders = LibraryModel.Current.Folders?.Folders ?? [];
        var box = new TextBox { PlaceholderText = L("common.newFolder") };
        var list = new ListView { SelectionMode = ListViewSelectionMode.Single, MaxHeight = 320 };
        foreach (var f in folders)
        {
            var row = new Grid { ColumnDefinitions = { new ColumnDefinition { Width = GridLength.Auto }, new ColumnDefinition(), new ColumnDefinition { Width = GridLength.Auto } } };
            row.Children.Add(new FontIcon { Glyph = "", FontSize = 16, Margin = new Thickness(0, 0, 12, 0) });
            var name = new TextBlock { Text = f.Name, TextTrimming = TextTrimming.CharacterEllipsis };
            Grid.SetColumn(name, 1);
            row.Children.Add(name);
            var c = new TextBlock { Text = f.Count.ToString("N0"), Foreground = (Microsoft.UI.Xaml.Media.Brush)Application.Current.Resources["TextFillColorSecondaryBrush"] };
            Grid.SetColumn(c, 2);
            row.Children.Add(c);
            list.Items.Add(new ListViewItem { Content = row, Tag = f.Name });
        }
        var d = new ContentDialog
        {
            Title = L("common.addToFolder"),
            Content = new StackPanel
            {
                Spacing = 8, Width = 380,
                // (no "each whole post goes in" line: only the chosen media do, as in the Apple app's grids)
                Children = { box, list },
            },
            PrimaryButtonText = L("common.ok"),
            CloseButtonText = L("common.cancel"),
            DefaultButton = ContentDialogButton.Primary,
            IsPrimaryButtonEnabled = false,
        };
        string? chosen = null;
        void Update()
        {
            var typed = box.Text.Trim();
            chosen = typed.Length > 0 ? typed : (list.SelectedItem as ListViewItem)?.Tag as string;
            d.IsPrimaryButtonEnabled = chosen != null;
            d.PrimaryButtonText = typed.Length > 0 && folders.All(f => f.Name != typed) ? L("folderPicker.new", typed) : L("common.ok");
        }
        box.TextChanged += (_, _) => { if (box.Text.Length > 0) list.SelectedItem = null; Update(); };
        list.SelectionChanged += (_, _) => { if (list.SelectedItem != null) box.Text = ""; Update(); };
        list.IsItemClickEnabled = true;
        var picked = false; // a folder clicked in the list (it closes the dialog itself)
        list.ItemClick += (_, e) =>
        {
            // the event names the row's content, not the ListViewItem around it
            var item = e.ClickedItem as ListViewItem ?? list.Items.OfType<ListViewItem>().FirstOrDefault(i => ReferenceEquals(i.Content, e.ClickedItem));
            if (item?.Tag is not string name) return;
            chosen = name;
            picked = true;
            d.Hide();
        };
        var r = await Dialogs.ShowAsync(W, d);
        // 取消 and Esc are a cancel, whatever was typed or selected
        if (r != ContentDialogResult.Primary && !picked) return null;
        if (chosen == null) return null;
        if (folders.All(f => f.Name != chosen))
        {
            var n = chosen;
            try { await TlCore.Run(() => TlCore.CreateFolder(n)); } catch { }
        }
        return chosen;
    }

    /// Puts the chosen media into a folder: those media only, as the Apple app's grids do (a whole
    /// post has its own item on a card).
    public static async Task AddToFolder(IReadOnlyList<FeedItem> items)
    {
        var folder = await PickFolder();
        if (folder == null) return;
        await Run(ActionKind.FolderAdd, items.Select(i => i.MediaId).Distinct().ToList(), null, folder, _ => L("tags.toFolder.done", folder));
    }
}
