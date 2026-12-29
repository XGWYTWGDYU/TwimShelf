// Making, renaming (a taken name merges, asked first) and deleting folders, from the sidebar, the
// folders page and the grids, as the Mac app's MacFolderActions.
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using TwimShelf.Core;
using TwimShelf.Models;
using TwimShelf.Services;
using static TwimShelf.Services.Strings;

namespace TwimShelf.Controls;

public static class FolderActions
{
    public static async Task<string?> Create(Window w)
    {
        var input = await Dialogs.Prompt(w, L("common.newFolder"), L("common.name"), primary: L("common.create"));
        var n = input?.Trim() ?? "";
        if (n.Length == 0) return null;
        try
        {
            await TlCore.Run(() => TlCore.CreateFolder(n));
            await LibraryModel.Current.Refresh();
            return n;
        }
        catch (Exception e)
        {
            await Dialogs.Alert(w, L("common.couldNotCreate"), e.Message);
            return null;
        }
    }

    public static async Task<string?> Rename(Window w, string name)
    {
        var input = await Dialogs.Prompt(w, L("folder.rename.title"), L("common.name"), name, primary: L("common.rename"));
        var n = input?.Trim() ?? "";
        if (n.Length == 0 || n == name) return null;
        var taken = (await TlCore.Run(TlCore.Folders)).Any(f => f.Name == n);
        if (taken && !await Dialogs.Confirm(w, L("folder.merge.title", n), L("folder.merge.message", n, name, name), L("folder.merge"))) return null;
        try
        {
            await TlCore.Run(() => TlCore.RenameFolder(name, n));
            await LibraryModel.Current.Refresh();
            return n;
        }
        catch (Exception e)
        {
            await Dialogs.Alert(w, L("common.couldNotRename"), e.Message);
            return null;
        }
    }

    public static async Task<bool> Delete(Window w, string name)
    {
        if (!await Dialogs.Confirm(w, L("folder.delete.title", name), L("folder.delete.message"), L("folder.delete.confirm"), destructive: true)) return false;
        try { await TlCore.Run(() => TlCore.DeleteFolder(name)); } catch { }
        await LibraryModel.Current.Refresh();
        return true;
    }

    /// A folder's menu, the same in the sidebar and on the folders page.
    public static MenuFlyout Menu(Window w, string name, Action onOpen, Action<string>? onRenamed = null)
    {
        var m = new MenuFlyout();
        m.Items.Add(Item(L("common.open"), "", onOpen));
        m.Items.Add(Item(L("grid.revealMedia"), "\uE8A1", () => LibraryModel.Current.ShowInBrowse(new FeedFilter { Folder = name })));
        m.Items.Add(new MenuFlyoutSeparator());
        m.Items.Add(Item(L("folder.exportZip"), "\uE7B8", () => _ = ExportZip(name)));
        m.Items.Add(new MenuFlyoutSeparator());
        m.Items.Add(Item(L("folder.renameEllipsis"), "", async () => { if (await Rename(w, name) is { } n) onRenamed?.Invoke(n); }));
        m.Items.Add(Item(L("folder.deleteEllipsis"), "", async () => await Delete(w, name)));
        m.Items.Add(new MenuFlyoutSeparator());
        m.Items.Add(Item(L("common.newFolderEllipsis"), "\uE8F4", async () => await Create(w)));
        return m;
    }

    /// The folder's media alone, as a ZIP.
    public static async Task ExportZip(string name) => await ExportMedia(await TlCore.Run(() => TlCore.MediaIds(name)), name);

    /// These media alone, as a ZIP called `name`; then what was exported and what was left out.
    public static async Task ExportMedia(List<string> ids, string name)
    {
        var w = MainWindow.Current!;
        // originals on other devices come back first, all of them (or nothing is exported)
        if (await Offload.FetchBeforeExport(ids) is not { } release) return;
        var path = await Pickers.SaveFile(w, string.Concat(name.Split(Path.GetInvalidFileNameChars())) + ".zip", ("ZIP", ".zip"));
        if (path == null) { release(); return; }
        try
        {
            var r = await Dialogs.Progress(w, L("export.running", ids.Count), () => TlCore.ExportMedia(ids, path, new ExportOptions { Tags = false, Folders = false, MediaOnly = true }),
                () => TlCore.ExportStatus() is { Total: > 0 } p ? L("settings.backup.progress", p.Done, p.Total, Format.Bytes(p.Bytes)) : null, () => TlCore.CancelExport());
            var more = Format.Skipped(r);
            await Dialogs.Alert(w, more.Length == 0 ? L("export.done") : L("export.doneIncomplete"), L("export.summaryMedia", r.Media, Format.Bytes(r.Bytes)) + (more.Length == 0 ? "" : "\n\n" + more));
        }
        catch (Exception e) { await Dialogs.Alert(w, L("common.notDone"), e.Message); }
        finally { release(); }
    }

    public static MenuFlyout NewMenu(Window w)
    {
        var m = new MenuFlyout();
        m.Items.Add(Item(L("common.newFolderEllipsis"), "", async () => await Create(w)));
        return m;
    }

    public static MenuFlyoutItem Item(string text, string? glyph, Action click, bool enabled = true)
    {
        var i = new MenuFlyoutItem { Text = text, IsEnabled = enabled };
        if (glyph != null) i.Icon = new FontIcon { Glyph = glyph };
        i.Click += (_, _) => click();
        return i;
    }
}
