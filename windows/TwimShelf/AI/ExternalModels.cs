// Tagging with external models (any OpenAI-compatible service): the services the person added
// (shared by every device of the sync account through the core's settings), their API keys (in this
// device's secrets, bound to the service's origin), and the prompts. As the other apps do it.
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using TwimShelf.Core;
using TwimShelf.Services;
using static TwimShelf.Services.Strings;

namespace TwimShelf.AI;

public sealed record ExternalModel(string Id, string Name = "", string Url = "", string Model = "")
{
    public static ExternalModel Create() => new("ext:" + Guid.NewGuid().ToString("D"));

    public string Host => Uri.TryCreate(Url, UriKind.Absolute, out var u) && u.Host.Length > 0 ? u.Host : Url;
    public string Title => Name.Length > 0 ? Name : Model.Length > 0 ? Model : Host;

    /// What its key is bound to (scheme://host:port), as the core reads the address: an API key is
    /// only ever sent there. An address that cannot be asked is an ExternalFailure.
    public string Origin
    {
        get
        {
            try { return TlCore.AiServiceCheck(ToJson()).GetProperty("origin").GetString() ?? ""; }
            catch (AiException e) { throw ExternalFailure.FromCore(e); }
        }
    }

    public JsonObject ToJson() => new() { ["id"] = Id, ["name"] = Name, ["url"] = Url, ["model"] = Model };
    public static ExternalModel FromJson(JsonElement j)
    {
        string Text(string key) => j.GetProperty(key).GetString() ?? "";
        return new(Text("id"), Text("name"), Text("url"), Text("model"));
    }
}

public sealed record AiPrompt(string System, string Prompt, string Context, string Existing, string Vocabulary)
{
    /// The core's default prompt (core/prompts) in the app's language.
    public static AiPrompt Default => FromJson(TlCore.AiDefaultPrompt(L10n.LanguageTag));

    public static AiPrompt FromJson(JsonElement j)
    {
        string Text(string key) => j.GetProperty(key).GetString() ?? "";
        return new(Text("system"), Text("prompt"), Text("context"), Text("existing"), Text("vocabulary"));
    }

    public JsonObject ToJson() => new() { ["system"] = System, ["prompt"] = Prompt, ["context"] = Context, ["existing"] = Existing, ["vocabulary"] = Vocabulary };
}

/// The services and prompts are the core's (core/src/ai/services.rs), shared by every device of the
/// account; here is what stays on this device: their keys, which model is the default, automatic
/// tagging.
public sealed class ExternalModels
{
    public event Action? Changed;
    readonly SemaphoreSlim _writes = new(1, 1);

    public static bool IsExternal(string id) => id.StartsWith("ext:");

    public IReadOnlyList<ExternalModel> All
    {
        get
        {
            try { return TlCore.AiServices().EnumerateArray().Select(ExternalModel.FromJson).ToList(); }
            catch { return []; }
        }
    }

    public ExternalModel? Find(string id) => All.FirstOrDefault(m => m.Id == id);

    async Task Serial(Func<Task> work)
    {
        await _writes.WaitAsync();
        try { await work(); }
        finally { _writes.Release(); }
        Changed?.Invoke();
    }

    async Task<T> Serial<T>(Func<Task<T>> work)
    {
        await _writes.WaitAsync();
        try { return await work(); }
        finally { _writes.Release(); }
    }

    public Task Save(ExternalModel model) => Serial(() =>
    {
        if (!IsExternal(model.Id)) throw new ArgumentException(model.Id);
        try { TlCore.AiServiceSave(model.ToJson()); }
        catch (AiException e) { throw ExternalFailure.FromCore(e); }
        return Task.CompletedTask;
    });

    public Task Remove(string id) => Serial(async () =>
    {
        await SaveKey(id, null, null);
        TlCore.AiServiceRemove(id);
    });

    static async Task SaveKey(string id, string? key, string? origin)
    {
        try
        {
            // fail closed: a credential never gets a new origin before the old one is removed
            await Secrets.Delete("ai.key." + id);
            if (string.IsNullOrEmpty(key))
            {
                await Secrets.Delete("ai.keyorigin." + id);
                return;
            }
            await Secrets.Write("ai.keyorigin." + id, origin!);
            await Secrets.Write("ai.key." + id, key);
        }
        catch (ExternalFailure) { throw; }
        catch { throw new ExternalFailure(ExternalFailureKind.SecretsUnavailable); }
    }

    public Task SetApiKey(ExternalModel model, string? key) => Serial(() =>
        SaveKey(model.Id, key, string.IsNullOrEmpty(key) ? null : model.Origin));

    public Task<string?> ApiKey(ExternalModel model) => Serial(async () =>
    {
        string? key, bound;
        try
        {
            key = await Secrets.Read("ai.key." + model.Id);
            bound = await Secrets.Read("ai.keyorigin." + model.Id);
        }
        catch { throw new ExternalFailure(ExternalFailureKind.SecretsUnavailable); }
        if (string.IsNullOrEmpty(key)) return null;
        if (string.IsNullOrEmpty(bound))
        {
            try { await Secrets.Write("ai.keyorigin." + model.Id, model.Origin); }
            catch { throw new ExternalFailure(ExternalFailureKind.SecretsUnavailable); }
            return key;
        }
        return bound == model.Origin ? key : null;
    });

    /// The prompt a model tags with: its own (shared by every device of the account), or the default.
    public AiPrompt PromptFor(string model) => AiPrompt.FromJson(TlCore.AiPrompt(model, L10n.LanguageTag));

    public Task SavePromptFor(string model, AiPrompt prompt) => Serial(() =>
    {
        TlCore.AiPromptSave(model, prompt.ToJson());
        return Task.CompletedTask;
    });

    /// 清除所有数据: the API keys always go; the models' settings too with settings.
    public Task Forget(bool settings) => Serial(async () =>
    {
        foreach (var m in All)
        {
            try { await Secrets.Delete("ai.key." + m.Id); await Secrets.Delete("ai.keyorigin." + m.Id); } catch { }
        }
        if (settings)
        {
            Prefs.Instance.Set("ai.autotag", null, notify: false);
            Prefs.Instance.Set("ai.tagger.id", null, notify: false);
        }
    });

    /// A tagger when there is none or the chosen one has gone: the installed one the core gives.
    public async Task AdoptInstalled()
    {
        var id = ActiveTaggerId;
        var best = await TlCore.Run(() => TlCore.AiTagger(id));
        if (best != id) await SetActiveTagger(best);
    }

    public bool AutoTag => Prefs.Instance.Raw("ai.autotag") is JsonValue v && v.TryGetValue<bool>(out var b) ? b : true;
    /// 仅在空闲时标记 (IdleTagging).
    public bool IdleOnly => Prefs.Instance.Raw("ai.idleOnly") is JsonValue v && v.TryGetValue<bool>(out var b) && b;
    public Task SetIdleOnly(bool value) => Serial(() => { Prefs.Instance.Set("ai.idleOnly", value); return Task.CompletedTask; });
    public string? ActiveTaggerId => Prefs.Instance.String("ai.tagger.id");
    public Task SetAutoTag(bool value) => Serial(() =>
    {
        Prefs.Instance.Set("ai.autotag", value);
        // switched off: a stop pressed before no longer holds (switched on again, it tags what is new)
        if (!value) TlCore.TaggingControl("auto_off");
        return Task.CompletedTask;
    });
    public Task SetActiveTagger(string? value) => Serial(() => { Prefs.Instance.Set("ai.tagger.id", value); return Task.CompletedTask; });
}

/// Services as the core reaches them (core/src/ai/external.rs): the app keeps their list and keys,
/// the core sends the requests.
public sealed class ExternalAI(ExternalModels models)
{
    /// `model` as the core takes it, with its key from this device's credential store.
    public async Task<JsonObject> Service(ExternalModel model)
    {
        _ = model.Origin; // (an address that cannot be asked is told so)
        var key = await models.ApiKey(model);
        return new JsonObject { ["kind"] = "external", ["id"] = model.Id, ["url"] = model.Url, ["model"] = model.Model, ["key"] = key };
    }

    public async Task<List<string>> AvailableModels(ExternalModel model, CancellationToken cancel = default)
    {
        var service = await Service(model);
        cancel.ThrowIfCancellationRequested();
        try { return await TlCore.Run(() => TlCore.AiServiceModels(service)); }
        catch (AiException e) { throw ExternalFailure.FromCore(e); }
    }

    /// 测试: the tags for a plain grey picture, to see the service answer as a tagger should.
    public async Task<List<string>> Test(ExternalModel model, CancellationToken cancel = default) =>
        await CoreTags(await Service(model), "", [], [], null, cancel);

    /// The tags for the picture at `image` (empty: a plain grey one) from `model` (a local
    /// {kind, id} or a Service): the core prepares the picture, asks the model and reads its reply.
    public static async Task<List<string>> CoreTags(JsonObject model, string image, IReadOnlyList<string> existing, IReadOnlyList<string> vocabulary, string? postText, CancellationToken cancel)
    {
        cancel.ThrowIfCancellationRequested();
        var job = "tag-" + Guid.NewGuid().ToString("N");
        var request = new JsonObject
        {
            ["job"] = job, ["model"] = model, ["image"] = image,
            ["existing"] = new JsonArray(existing.Select(t => (JsonNode?)JsonValue.Create(t)).ToArray()),
            ["vocabulary"] = new JsonArray(vocabulary.Select(t => (JsonNode?)JsonValue.Create(t)).ToArray()),
            ["post_text"] = postText,
        };
        using var stop = cancel.Register(() => TlCore.AiCancel(job));
        try { return await TlCore.Run(() => TlCore.AiTag(request)); }
        catch (AiException e) { throw ExternalFailure.FromCore(e); }
    }
}
