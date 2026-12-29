// 下载帖子: what the app adds to the core's outbox (core/src/download/outbox.rs: the links waiting,
// kept in the library's file before anything that sent them is acknowledged, the options they go
// with, and the download itself): the cookies before a start, the polling, the shares. Serial.
using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.UI.Dispatching;
using TwimShelf.Core;
using TwimShelf.Services;

namespace TwimShelf.Models;

public sealed class DownloadServiceException(string key) : Exception(key)
{
    public string MessageKey => Message;
}

public enum DownloadPhase { Idle, Queued, Running, Pausing, Paused, Cancelling, Cancelled, Failed }

public sealed class DownloadService
{
    readonly SemaphoreSlim _gate = new(1, 1);
    readonly DispatcherQueue _ui;
    DispatcherQueueTimer? _timer;
    readonly HashSet<long> _reported = [];
    bool _polling;

    DownloadRoute _route = DownloadRoute.Auto;
    DownloadPhase _phase = DownloadPhase.Idle;

    public event Action? Changed;
    public Action<DownloadStatus>? OnFinished { get; set; }
    int _concurrency = 3, _intervalMs = 500;
    string? _folder;
    /// These are saved as they change (and the extension's receiver follows them at once).
    public int Concurrency { get => _concurrency; set { _concurrency = value; Settle(); } }
    public int IntervalMs { get => _intervalMs; set { _intervalMs = value; Settle(); } }
    public string? Folder { get => _folder; set { _folder = value; Settle(); } }
    public DownloadRoute Route { get => _route; set { _route = value; Settle(); } }
    int _unsaved;
    void Settle()
    {
        Notify();
        Interlocked.Increment(ref _unsaved);
        _ = Serial(async () =>
        {
            // (what the core answers must not undo a change made after this one)
            Interlocked.Decrement(ref _unsaved);
            await Ask(new JsonObject
            {
                ["do"] = "options",
                ["options"] = new JsonObject
                {
                    ["route"] = _route switch { DownloadRoute.Fx => "fx", DownloadRoute.Cookie => "cookie", _ => "auto" },
                    ["concurrency"] = _concurrency, ["intervalMs"] = _intervalMs, ["folder"] = _folder,
                },
            });
        });
    }
    public DownloadStatus? Status { get; private set; }
    public Exception? LastError { get; private set; }
    /// Saved settings or links this version cannot read: kept aside under this name, not deleted.
    public string? DamagedQueue { get; private set; }
    /// How many links wait to be handed to the download.
    public int Waiting { get; private set; }

    public string? ErrorKey => LastError switch
    {
        null => null,
        DownloadServiceException d => d.MessageKey,
        _ => "common.couldNotStartDownload",
    };

    public DownloadPhase Phase => Status?.Running != true && LastError != null ? DownloadPhase.Failed : _phase;

    DownloadService() => _ui = DispatcherQueue.GetForCurrentThread();

    public static async Task<DownloadService> Create(Action<DownloadStatus>? onFinished)
    {
        var s = new DownloadService { OnFinished = onFinished };
        await s.Serial(s.Refresh);
        // links saved but not yet handed to the core (the app was closed meanwhile): they go on, as
        // asked for, rather than showing as downloading with nothing running
        if (s.Waiting > 0 && s._phase == DownloadPhase.Queued) _ = s.Start().ContinueWith(_ => { });
        // a damaged file does not keep the library from opening: it is kept, and the page says so
        else if (s.DamagedQueue != null) { s.LastError = new DownloadServiceException("common.couldNotStartDownload"); s.Notify(); }
        return s;
    }

    /// Called every second or so: a download the browser extension started straight in the core
    /// is noticed (its progress, and the library reloading when it ends).
    public async Task Watch()
    {
        if (_timer != null || _polling) return;
        DownloadStatus? s;
        try { s = await TlCore.Run(TlCore.DownloadStatus); } catch { return; }
        if (s?.Running == true || (s?.Generation ?? 0) != (Status?.Generation ?? 0)) await Poll();
    }

    void Notify()
    {
        if (_ui.HasThreadAccess) Changed?.Invoke();
        else _ui.TryEnqueue(() => Changed?.Invoke());
    }

    async Task Serial(Func<Task> action, bool rethrow = false)
    {
        await _gate.WaitAsync();
        try
        {
            LastError = null;
            await action();
            Notify();
        }
        catch (Exception e)
        {
            LastError = e;
            Notify();
            if (rethrow) throw;
        }
        finally { _gate.Release(); }
    }

    Task Run(Func<Task> action) => Serial(action, rethrow: true);

    void Take(JsonElement v)
    {
        if (Volatile.Read(ref _unsaved) == 0)
        {
            _route = v.GetProperty("route").GetString() switch { "fx" => DownloadRoute.Fx, "cookie" => DownloadRoute.Cookie, _ => DownloadRoute.Auto };
            _concurrency = v.GetProperty("concurrency").GetInt32();
            _intervalMs = v.GetProperty("intervalMs").GetInt32();
            _folder = v.GetProperty("folder").GetString();
        }
        Waiting = v.GetProperty("queue").GetArrayLength();
        _phase = v.GetProperty("phase").GetString() switch
        {
            "queued" => DownloadPhase.Queued, "running" => DownloadPhase.Running, "pausing" => DownloadPhase.Pausing, "paused" => DownloadPhase.Paused,
            "cancelling" => DownloadPhase.Cancelling, "cancelled" => DownloadPhase.Cancelled, "failed" => DownloadPhase.Failed, _ => DownloadPhase.Idle,
        };
        DamagedQueue = v.GetProperty("damaged").GetString();
        Status = v.GetProperty("status").Deserialize(CoreJson.Default.DownloadStatus);
    }

    async Task Ask(JsonObject what)
    {
        try { Take(await TlCore.Run(() => TlCore.OutboxAsk(what))); }
        catch (CoreException e) when (e.Message == "downloads.unrecognized") { throw new DownloadServiceException("settings.links.unrecognized"); }
        catch (CoreException e) when (e.Message == "downloads.resumeFirst") { throw new DownloadServiceException("settings.resume"); }
        Notify();
    }

    Task Step(string step) => Ask(new JsonObject { ["do"] = step });

    public Task EnqueueLinks(IEnumerable<string> links) => Run(async () =>
    {
        try { await Ask(new JsonObject { ["do"] = "add", ["links"] = TlCore.Strings(links) }); }
        finally { await Refresh(); }
    });

    /// Links pasted by hand: queued, then the download goes.
    public async Task StartLinks(IEnumerable<string> links)
    {
        await EnqueueLinks(links);
        await Start();
    }

    public Task ImportBookmarks(string path) => Run(async () =>
    {
        try { await Ask(new JsonObject { ["do"] = "bookmarks", ["path"] = path }); }
        finally { await Refresh(); }
    });

    async Task ApplyCookies()
    {
        var ok = await Secrets.ApplyStoredCookies();
        if (_route == DownloadRoute.Cookie && !ok) throw new DownloadServiceException("settings.cookie.keychainRefused");
    }

    /// The cookies come first: the core starts at once.
    Task Go(string step) => Run(async () =>
    {
        if (step == "start" && Waiting == 0 && _phase == DownloadPhase.Paused) throw new DownloadServiceException("settings.resume");
        await ApplyCookies();
        try { await Step(step); }
        finally { await Refresh(); }
    });
    public Task Start() => Go("start");
    public Task Resume() => Go("resume");

    Task Halt(string step) => Run(async () => { await Step(step); await Refresh(); });
    public Task Pause() => Halt("pause");
    /// The data folder is about to move: what runs stops, and goes on from the new place.
    public Task PauseForMove() => Halt("hold");
    /// 清除所有数据: nothing left to send, the record of accepted shares gone.
    public Task DiscardAll() => Halt("discard");
    /// Also drops the links not handed over yet.
    public Task Cancel() => Halt("cancel");

    public Task Poll() => Serial(Refresh);

    async Task Refresh()
    {
        Take(await TlCore.Run(TlCore.Outbox));
        if (Status?.Running == true)
        {
            if (_timer == null)
            {
                _ui.TryEnqueue(() =>
                {
                    if (_timer != null) return;
                    _timer = _ui.CreateTimer();
                    _timer.Interval = TimeSpan.FromSeconds(1);
                    _timer.Tick += async (_, _) =>
                    {
                        if (_polling) return;
                        _polling = true;
                        try { await Poll(); } finally { _polling = false; }
                    };
                    _timer.Start();
                });
            }
        }
        else if (_timer != null)
        {
            var t = _timer;
            _timer = null;
            _ui.TryEnqueue(t.Stop);
        }
        var current = Status;
        if (current is { Running: false, Total: > 0, Generation: > 0 } && current.Outcome is "succeeded" or "partial" or "failed" or "cancelled" && _reported.Add(current.Generation))
        {
            var f = OnFinished;
            if (f != null) _ui.TryEnqueue(() => f(current));
        }
        Notify();
    }

    /// Links shared here: into the queue durably, then acknowledged (never lost on the way).
    public async Task AcceptSharedLinks(ShareLinksReady e, Func<string, Task> acknowledge)
    {
        await Run(async () =>
        {
            await Ask(new JsonObject { ["do"] = "add", ["links"] = TlCore.Strings(e.Links), ["folder"] = e.Folder, ["share"] = e.Id });
        });
        await acknowledge(e.Id);
    }

    public void Attach(ShareInbox inbox)
    {
        inbox.Events += e =>
        {
            if (e is ShareLinksReady links) _ = AcceptSharedLinks(links, inbox.AcknowledgeLinks).ContinueWith(t => { if (t.Exception != null) { LastError = t.Exception.InnerException; Notify(); } });
        };
    }

    public void Dispose() => _timer?.Stop();
}
