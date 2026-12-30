// The app's side of tagging: the queue itself is the core's (core/src/tagging/mod.rs). Here is the model it
// runs with, the pictures the core cannot make itself (a video's frame), and how far it is, for the
// activity panel and the settings.
using Microsoft.UI.Dispatching;
using System.Text.Json.Nodes;
using TwimShelf.Core;
using static TwimShelf.Services.Strings;

namespace TwimShelf.AI;

public sealed class AutoTagger
{
    readonly ExternalModels _models;
    readonly ExternalAI _ai;
    readonly Action? _onChanged;
    readonly DispatcherQueue _ui = DispatcherQueue.GetForCurrentThread();
    // (all of it on the UI thread; only the core's calls run elsewhere)
    TaggingStatus _status = new();
    Task _starts = Task.CompletedTask;
    Task? _following;
    string? _framing, _refused;
    bool _closed, _held;
    DispatcherQueueTimer? _watch;

    public event Action? Changed;
    public bool Running => _status.Running;
    public bool Paused => _status.Paused;
    public long Done => _status.Done;
    public long Total => _status.Total;
    public string Outcome => _status.Outcome;
    public string? CurrentPath => _status.Path;
    public string CurrentKind => _status.Kind ?? "photo";
    public string Title => _status.Title;
    /// In the app's language.
    public string? LastError => _refused ?? _status.Error?.Message;

    public AutoTagger(ExternalModels models, ExternalAI ai, Action? onChanged)
    {
        _models = models;
        _ai = ai;
        _onChanged = onChanged;
    }

    void Post() { if (!_closed) Changed?.Invoke(); }

    /// The model as the core takes it (a service with its key, or an installed one), and its name.
    async Task<(JsonObject Model, string Title)?> ModelOf(string id)
    {
        if (_models.Find(id) is { } e) return (await _ai.Service(e), e.Title);
        return LocalModels.Instance.Find(id) is { Vision: true } m ? (new JsonObject { ["kind"] = "local", ["id"] = m.Id }, LocalModels.Instance.Title(m)) : null;
    }

    /// Tags what is new, when tagging is on. asked: someone asked for it just now (a switch, another
    /// try), which ends a 停止标记.
    public Task StartIfEnabled(bool asked = false)
    {
        var id = _models.ActiveTaggerId;
        CheckIdle();
        if (_closed || Running || Paused || !_models.AutoTag || id == null) return Task.CompletedTask;
        if (_models.Find(id) == null && LocalModels.Instance.Find(id) is not { Vision: true }) return Task.CompletedTask;
        return Start(id, "new", "ai.activity.new", auto: !asked);
    }

    /// 仅在空闲时标记: before tagging starts, when a switch changes, and every two seconds while it is on.
    public void CheckIdle()
    {
        if (_closed) return;
        var on = _models.IdleOnly && _models.AutoTag;
        if (on && _watch == null)
        {
            _watch = _ui.CreateTimer();
            _watch.Interval = TimeSpan.FromSeconds(2);
            _watch.Tick += (_, _) => CheckIdle();
            _watch.Start();
        }
        else if (!on) { _watch?.Stop(); _watch = null; }
        var wait = on && IdleTagging.Idle < IdleTagging.After;
        if (wait == _held) return;
        _held = wait;
        Control(wait ? "hold" : "release");
    }

    /// Tags what is new now, also with automatic tagging off.
    public Task TagNew(string model) => Start(model, "new", "ai.activity.new");
    public void Retag(IReadOnlyList<MediaRef> media, string model, bool replaceOld = false) => _ = Start(model, "media", "ai.activity.retag", media, replaceOld);
    public void RetagAll(string model, bool replaceOld = false) => _ = Start(model, "all", "ai.activity.retagAll", null, replaceOld);

    // starts go to the core one after the other, in the order they were asked for
    Task Start(string id, string scope, string title, IReadOnlyList<MediaRef>? media = null, bool replaceOld = false, bool auto = false) =>
        _starts = StartAfter(_starts, id, scope, title, media ?? [], replaceOld, auto);

    async Task StartAfter(Task before, string id, string scope, string title, IReadOnlyList<MediaRef> media, bool replaceOld, bool auto)
    {
        await before;
        if (_closed) return;
        _refused = null;
        try
        {
            if (await ModelOf(id) is { } m)
            {
                var request = new JsonObject
                {
                    ["model"] = m.Model, ["title"] = L(title, m.Title), ["scope"] = scope, // i18n-keys: ai.activity.*
                    ["media"] = new JsonArray(media.Select(x => (JsonNode?)JsonValue.Create(x.MediaId)).ToArray()),
                    ["replace_old"] = replaceOld, ["auto"] = auto,
                };
                // (asked first: the core then knows that this app gives it frames)
                await TlCore.Run(() => { TlCore.TaggingStatus(0, 0); TlCore.TaggingStart(request); });
            }
            else _refused = new ExternalFailure(ExternalFailureKind.NoModel).Text;
        }
        catch (ExternalFailure e) { _refused = e.Text; }
        catch (Exception e) { _refused = e.Message; }
        Post();
        Follow();
    }

    public void Pause() => Control("pause");
    public void Resume() => Control("resume");
    /// 停止标记: what runs and what waits are given up, and automatic tagging rests until asked for.
    public void Stop() => Control("stop");

    void Control(string step)
    {
        if (_closed) return;
        try { TlCore.TaggingControl(step); } catch { }
        Follow();
    }

    /// Shows the queue for as long as it runs.
    void Follow()
    {
        if (!_closed && _following == null) _following = FollowRun();
    }

    async Task FollowRun()
    {
        // (its first wait is over only after _following is set)
        await Task.Yield();
        try
        {
            // (between two runs it is idle for a moment)
            for (var idle = 0; idle < 2 && !_closed;)
            {
                var seen = _status.Version;
                var s = await TlCore.Run(() => TlCore.TaggingStatus(seen, 400));
                Show(s);
                idle = s.Running ? 0 : idle + 1;
            }
        }
        catch { }
        _following = null;
    }

    void Show(TaggingStatus s)
    {
        if (_closed || s.Version == _status.Version) return;
        var written = s.Written != _status.Written;
        _status = s;
        if (written) _onChanged?.Invoke();
        Post();
        if (s.Wants is { } want && _framing != want.MediaId) _ = GiveFrame(want);
    }

    async Task GiveFrame(MediaRef want)
    {
        _framing = want.MediaId;
        var file = Path.Combine(Path.GetTempPath(), $"tl-tag-{Guid.NewGuid():N}.jpg");
        try
        {
            var jpeg = await TaggingImage.Prepare(want);
            if (jpeg != null) await File.WriteAllBytesAsync(file, jpeg);
            await TlCore.Run(() => TlCore.TaggingFrame(want.MediaId, jpeg != null ? file : null));
        }
        catch { } // passed over
        finally { try { File.Delete(file); } catch { } }
        _framing = null;
    }

    /// Before 清除所有数据: nothing queued, and the current work over.
    public async Task StopForWipe()
    {
        await _starts;
        await TlCore.Run(() => TlCore.TaggingControl("end"));
        if (_following is { } t) await t;
    }

    public void Close()
    {
        if (_closed) return;
        _watch?.Stop();
        try { TlCore.TaggingControl("cancel"); } catch { }
        _closed = true;
    }
}

/// The library's tagging: the services, the client, the runner and the on-device models.
public sealed class AiTagging
{
    public ExternalModels Models { get; } = new();
    public ExternalAI Client { get; }
    public AutoTagger Tagger { get; }
    public LocalModels Local => LocalModels.Instance;

    AiTagging(TwimShelf.Models.LibraryModel library)
    {
        Client = new ExternalAI(Models);
        // the tags it wrote show, and reach the other devices; tagging itself is already going
        Tagger = new AutoTagger(Models, Client, () => _ = library.Refresh(startTagging: false));
    }

    public static async Task<AiTagging> Create(TwimShelf.Models.LibraryModel library)
    {
        var a = new AiTagging(library);
        try
        {
            await a.Local.Start();
            // a tagger is chosen when one is installed and none is, or the chosen one has gone
            // and a model that came in (downloaded, imported, pulled) tags what waits, when tagging is on
            void Adopt() => _ = AdoptAndStart(a);
            a.Local.Changed += Adopt;
            Adopt();
        }
        catch { }
        return a;
    }

    static async Task AdoptAndStart(AiTagging a)
    {
        try { await a.Models.AdoptInstalled(); await a.Tagger.StartIfEnabled(); } catch { }
    }

    public Task StartIfEnabled() => Tagger.StartIfEnabled();
    public Task StopForWipe() => Tagger.StopForWipe();
    public async Task Forget(bool settings)
    {
        await Models.Forget(settings);
        Local.Watch();
    }
    public void Close() => Tagger.Close();
}
