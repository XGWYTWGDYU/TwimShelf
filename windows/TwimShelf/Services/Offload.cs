// Optimize storage, as the pages of this app meet it: a media whose original was removed here
// (offloaded) shows its preview, and its original is fetched from another device of the account
// when it is needed (to view, play, share or save). The core does the work (`tl_media_ensure`);
// this waits on it with progress and a way to stop.
using TwimShelf.Controls;
using TwimShelf.Core;
using static TwimShelf.Services.Strings;

namespace TwimShelf.Services;

public enum EnsureOutcome { Done, Unavailable, Failed, Cancelled }

/// A page that may be waiting for an original: the viewer shows its banner (progress, or why it
/// could not be fetched, with Retry).
public interface IFetchingPage
{
    /// Fetching now (with progress 0…1), or the reason it could not be (then Retry), or neither.
    bool Fetching { get; }
    double FetchProgress { get; }
    string? FetchError { get; }
    event Action? FetchChanged;
    void RetryFetch();
}

public static class Offload
{
    /// What to show of a media: its original when it is here, else the preview the core kept
    /// (null when neither is known: the caller keeps its own path).
    public static string? ShownPath(FeedItem item)
    {
        if (File.Exists(item.Path)) return item.Path;
        try { return TlCore.MediaViewPath(item.MediaId)?.Path; } catch { return null; }
    }

    /// Whether the original is here (an offloaded one is not, until fetched).
    public static bool OriginalHere(FeedItem item) => File.Exists(item.Path);

    /// Fetches the original of `mediaId` from another device; it lands at its usual path, and the
    /// pages read the library again (its card shows it, and plays a video, from then on).
    public static async Task<EnsureOutcome> Ensure(string mediaId, Action<double>? progress, CancellationToken ct)
    {
        var fetched = false;
        var outcome = await Fetch(mediaId, progress, () => fetched = true, ct).ConfigureAwait(false);
        if (outcome == EnsureOutcome.Done && fetched)
            MainWindow.Current?.DispatcherQueue.TryEnqueue(() => _ = Models.LibraryModel.Current.Refresh());
        return outcome;
    }

    static async Task<EnsureOutcome> Fetch(string mediaId, Action<double>? progress, Action started, CancellationToken ct)
    {
        try
        {
            if (await TlCore.Run(() => TlCore.MediaViewPath(mediaId)) is { Original: true }) return EnsureOutcome.Done;
            started();
            await TlCore.Run(() => TlCore.MediaEnsure(mediaId));
        }
        catch { return EnsureOutcome.Failed; }
        while (true)
        {
            if (ct.IsCancellationRequested)
            {
                try { TlCore.MediaEnsureCancel(mediaId); } catch { }
                return EnsureOutcome.Cancelled;
            }
            try
            {
                if (await TlCore.Run(() => TlCore.MediaViewPath(mediaId)) is { Original: true }) return EnsureOutcome.Done;
                var st = await TlCore.Run(() => TlCore.MediaEnsureStatus(mediaId));
                switch (st?.State)
                {
                    case "running":
                        if (st.Size > 0) progress?.Invoke(Math.Clamp((double)st.Done / st.Size, 0.05, 1));
                        break;
                    case "done":
                        return await TlCore.Run(() => TlCore.MediaViewPath(mediaId)) is { Original: true } ? EnsureOutcome.Done : EnsureOutcome.Failed;
                    case "unavailable": return EnsureOutcome.Unavailable;
                    case "cancelled": return EnsureOutcome.Cancelled;
                    default: return EnsureOutcome.Failed;   // (no fetch known, or failed)
                }
            }
            catch { return EnsureOutcome.Failed; }
            try { await Task.Delay(200, ct); } catch (TaskCanceledException) { }
        }
    }

    /// The words for an outcome that is not Done (null for Done and Cancelled).
    public static string? Message(EnsureOutcome o) => o switch
    {
        EnsureOutcome.Unavailable => L("offload.unavailable"),
        EnsureOutcome.Failed => L("offload.failed"),
        _ => null,
    };

    /// Why a backup is not possible here now (null: it is): offloading, or originals still coming
    /// back after switching off. A backup holds every original.
    public static string? BackupBlocked()
    {
        OffloadStatus? st;
        try { st = TlCore.OffloadStatus(); } catch { return null; }
        return st.NoBackup switch
        {
            "offloading" => L("settings.backup.offloading"),
            "coming_back" => L("settings.backup.comingBack", st.Away),
            _ => null,
        };
    }

    /// Before an export of `ids`: originals on the account's other devices are fetched first, when
    /// the person agrees. Returns what to call when the export is over (the originals are kept from
    /// being removed until then), or null: cancelled, or one could not be fetched (said so), and
    /// nothing is to be exported.
    public static async Task<Action?> FetchBeforeExport(IReadOnlyList<string> ids)
    {
        var w = MainWindow.Current!;
        List<string> away;
        try { away = await TlCore.Run(() => TlCore.OriginalsAway(ids)); } catch { away = []; }
        if (away.Count == 0) return () => { };
        if (!await Dialogs.Confirm(w, L("export.fetch.title"), L("export.fetch.message", away.Count), L("export.fetch.continue"))) return null;
        foreach (var id in ids) TlCore.MediaHold(id, true);
        void Release() { foreach (var id in ids) TlCore.MediaHold(id, false); }
        var stop = false;
        var done = 0;
        var failed = await Dialogs.Progress(w, L("offload.fetching"), () =>
        {
            var bad = 0;
            foreach (var id in away)
            {
                if (Volatile.Read(ref stop)) return -1;
                if (TlCore.MediaViewPath(id)?.Original != true)
                {
                    try { TlCore.MediaEnsure(id); } catch { bad++; Interlocked.Increment(ref done); continue; }
                    while (true)
                    {
                        if (Volatile.Read(ref stop)) { TlCore.MediaEnsureCancel(id); return -1; }
                        if (TlCore.MediaViewPath(id)?.Original == true) break;
                        var st = TlCore.MediaEnsureStatus(id);
                        if (st == null || st.State != "running") { if (TlCore.MediaViewPath(id)?.Original != true) bad++; break; }
                        Thread.Sleep(150);
                    }
                }
                Interlocked.Increment(ref done);
            }
            return bad;
        }, () => L("export.fetch.progress", Volatile.Read(ref done), away.Count), () => Volatile.Write(ref stop, true));
        _ = Models.LibraryModel.Current.Refresh();
        if (failed < 0) { Release(); return null; }
        if (failed > 0) { Release(); await Dialogs.Alert(w, L("export.failed"), L("export.fetch.failed", failed)); return null; }
        return Release;
    }

    static Task<int>? _posters;

    /// While this device removes originals: a poster for every video here that has none. The core
    /// makes photos' previews itself; a video's frame needs Windows' decoder, and a video without
    /// its poster is never removed. Returns how many were made; safe to call often.
    public static Task<int> EnsureVideoPosters()
    {
        // one run at a time; a caller during a run waits for it (a pass after it then sees its posters)
        if (_posters is { IsCompleted: false }) return _posters;
        return _posters = MakePosters();
    }

    static async Task<int> MakePosters()
    {
        var made = 0;
        try
        {
            var status = await TlCore.Run(() => { try { return TlCore.OffloadStatus(); } catch { return null; } });
            if (status is not { Offloading: true }) return 0;
            var items = await TlCore.Run(() => TlCore.Feed(new FeedRequest()));
            var library = TwimShelf.Models.LibraryModel.Current.Directory;
            foreach (var item in items)
            {
                if (!item.IsVideo || item.Offloaded || item.MediaId.Length < 2 || !File.Exists(item.Path)) continue;
                var poster = System.IO.Path.Combine(library, "previews", item.MediaId[..2], item.MediaId + ".poster.jpg");
                if (File.Exists(poster) && new FileInfo(poster).Length > 0) continue;
                // the shell's frame (kept in the grid's cache anyway); the core scales and stores it
                var frame = await Thumbnails.VideoPosterPath(item.Path, 1024, CancellationToken.None);
                if (frame == null) continue;
                try { await TlCore.Run(() => TlCore.StorePoster(item.MediaId, frame)); made++; }
                catch { }
            }
        }
        catch (Exception e) { Diagnostics.Log("video posters: " + e.Message); }
        return made;
    }
}
