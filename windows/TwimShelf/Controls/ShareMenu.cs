// The viewers' 分享: a small card with 另存为… (a copy where the person chooses) and 复制 (the file on
// the clipboard, to paste in Explorer or another app; a photo's picture too).
using Microsoft.UI.Xaml.Controls;
using Windows.ApplicationModel.DataTransfer;
using Windows.Storage;
using Windows.Storage.Streams;
using static TwimShelf.Services.Strings;

namespace TwimShelf.Controls;

public static class ShareMenu
{
    public static MenuFlyout For(Func<Core.FeedItem> current)
    {
        var m = new MenuFlyout();
        m.Items.Add(FolderActions.Item(L("windows.viewer.saveAs"), "", () => _ = SaveAs(current())));
        m.Items.Add(FolderActions.Item(L("windows.viewer.copy"), "", () => _ = Copy(current())));
        return m;
    }

    /// The original here before it is saved or copied: an offloaded one is fetched from another
    /// device first (with Cancel). False when it could not be (said) or was cancelled.
    static async Task<bool> OriginalHere(Core.FeedItem item)
    {
        if (Services.Offload.OriginalHere(item)) return true;
        var w = MainWindow.Current!;
        using var cancel = new CancellationTokenSource();
        var progress = 0.0;
        var outcome = await Dialogs.Progress(w, L("offload.share.fetching"),
            () => Services.Offload.Ensure(item.MediaId, p => progress = p, cancel.Token).GetAwaiter().GetResult(),
            () => progress > 0 ? $"{(int)Math.Round(progress * 100)}%" : null,
            () => cancel.Cancel());
        if (outcome == Services.EnsureOutcome.Done && Services.Offload.OriginalHere(item)) return true;
        if (outcome != Services.EnsureOutcome.Cancelled) Dialogs.Toast(w, L("offload.share.unavailable"));
        return false;
    }

    static async Task SaveAs(Core.FeedItem item)
    {
        var w = MainWindow.Current!;
        if (!await OriginalHere(item)) return;
        var ext = Path.GetExtension(item.Path);
        // named after the post (the library keeps files by their contents' hash)
        var name = string.Concat($"{(item.ScreenName is { Length: > 0 } sn ? sn + "_" : "")}{item.PostId}_{item.Ordinal + 1}".Split(Path.GetInvalidFileNameChars()));
        var to = await Pickers.SaveFile(w, name + ext, (ext.TrimStart('.').ToUpperInvariant(), ext));
        if (to == null) return;
        try
        {
            await Task.Run(() => File.Copy(item.Path, to, true));
            Dialogs.Toast(w, L("viewer.copiedTo", to));
        }
        catch (Exception e) { Services.Diagnostics.Log("save as: " + e.Message); Dialogs.Toast(w, L("viewer.copyFailed")); }
    }

    public static async Task Copy(Core.FeedItem item)
    {
        var w = MainWindow.Current!;
        if (!await OriginalHere(item)) return;
        try
        {
            var file = await StorageFile.GetFileFromPathAsync(Path.GetFullPath(item.Path));
            var data = new DataPackage { RequestedOperation = DataPackageOperation.Copy };
            data.SetStorageItems(new List<IStorageItem> { file });
            if (!item.IsVideo) data.SetBitmap(RandomAccessStreamReference.CreateFromFile(file));
            Clipboard.SetContent(data);
            Clipboard.Flush();
            Dialogs.Toast(w, L("viewer.copied"));
        }
        catch (Exception e) { Services.Diagnostics.Log("copy: " + e.Message); Dialogs.Toast(w, L("viewer.copyFailed")); }
    }
}
