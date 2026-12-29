// On-device models: run by the core (core/src/ai) with llama.cpp (tl_llama.dll beside the program:
// Vulkan, or CUDA once downloaded, on the GPU the core chooses, never the processor) and GGUF models from the core's
// catalog and model store, kept in <data>\App\Models as the Flutter app kept them.
using Microsoft.UI.Dispatching;
using TwimShelf.Core;
using TwimShelf.Services;
using static TwimShelf.Services.Strings;

namespace TwimShelf.AI;

public sealed class LocalModels
{
    public static LocalModels Instance { get; } = new();
    public event Action? Changed;

    public const string Format = "gguf";
    /// Where models come from, as the AI page offers them (the core keeps the choice).
    public static readonly (string Id, string Name)[] Sources = [("huggingface", "Hugging Face"), ("modelscope", "ModelScope")];
    public static string SourceName { get { var s = TlCore.ModelSource(); return Sources.FirstOrDefault(x => x.Id == s).Name ?? s; } }
    public List<CatalogEntry> Catalog { get; private set; } = [];
    public bool Supported { get; private set; }
    /// The GPU models run on (e.g. "CUDA0 (NVIDIA GeForce RTX 4070)"), or the GPUs it chooses among;
    /// null where there is none (on-device AI is then off).
    public string? Devices { get; private set; }
    public List<ModelInfo> Installed { get; private set; } = [];
    /// Bytes by repo that interrupted downloads left.
    public Dictionary<string, long> Interrupted { get; private set; } = [];
    public ModelDownloadStatus? Download { get; private set; }
    /// CUDA on a computer with an NVIDIA card (null: nothing to say about it). State is absent,
    /// driver (too old), ready, failed, unused or removing.
    public sealed record CudaInfo(string State, string Card, long Bytes);
    public CudaInfo? Cuda { get; private set; }
    /// What its download takes; null until known.
    public long? CudaSize { get; private set; }
    /// The name the core gives that download (core/src/ai/cuda.rs).
    public const string CudaLabel = "NVIDIA CUDA";
    DispatcherQueueTimer? _poll;
    bool _started;

    public async Task Start()
    {
        if (_started) return;
        _started = true;
        var dir = DataHome.ModelsDir;
        Directory.CreateDirectory(dir);
        TlCore.SetModelsDirectory(dir);
        try { Catalog = TlCore.ModelCatalog(Format).ToList(); } catch { }
        await ReadHardware();
        await Refresh();
    }

    /// The GPUs as they are now: CUDA downloaded meanwhile adds one.
    async Task ReadHardware()
    {
        try
        {
            var hw = await TlCore.Run(TlCore.AiHardware);
            var gpus = hw.GetProperty("gpus").EnumerateArray().Select(g => $"{g.GetProperty("name").GetString()} ({g.GetProperty("description").GetString()})").ToList();
            Devices = gpus.Count == 0 ? null : string.Join(", ", gpus);
            // (Windows on ARM: never; its GPUs are Qualcomm's, see core/src/ai/engine.rs)
            Supported = hw.GetProperty("engine").GetBoolean() && gpus.Count > 0;
            Cuda = hw.TryGetProperty("cuda", out var c) && c.ValueKind == System.Text.Json.JsonValueKind.Object
                ? new(c.GetProperty("state").GetString() ?? "", c.GetProperty("card").GetString() ?? "NVIDIA", c.GetProperty("bytes").GetInt64()) : null;
        }
        catch { Supported = false; }
    }

    /// Asks once how large the download is, when it is offered.
    public async Task AskCudaSize()
    {
        if (CudaSize != null || Cuda?.State is not ("absent" or "failed")) return;
        try { CudaSize = await TlCore.Run(() => TlCore.CudaOffer(Updates.Repo)); } catch { return; }
        Changed?.Invoke();
    }

    public void InstallCuda()
    {
        TlCore.CudaInstall(Updates.Repo);
        Watch();
    }

    public async Task DeleteCuda()
    {
        await TlCore.Run(TlCore.CudaRemove);
        await ReadHardware();
        await Refresh();
    }

    public async Task Refresh()
    {
        try
        {
            Installed = await TlCore.Run(() => TlCore.InstalledModels().Where(m => m.Format == Format).ToList());
            Interrupted = await TlCore.Run(() => TlCore.InterruptedModels().ToDictionary(m => m.Repo, m => m.Bytes));
            Download = TlCore.ModelStatus();
        }
        catch { }
        Changed?.Invoke();
    }

    public ModelInfo? Find(string id) => Installed.FirstOrDefault(m => m.Id == id);
    public CatalogEntry? CatalogFor(string id) => Catalog.FirstOrDefault(c => c.Folder == id);
    public string Title(ModelInfo m) => CatalogFor(m.Id) is { } c ? L(c.NameKey) : m.Repo ?? m.Id;

    public void InstallCurated(CatalogEntry c)
    {
        TlCore.HubInstall(c.Format, c.Repo, null, c.Weights, c.Projector, c.Bytes, c.Folder);
        Watch();
    }

    public void InstallVariant(HubDetail d, HubVariant v)
    {
        TlCore.HubInstall(Format, d.Repo.Repo, d.Revision, v.Weights, v.Projector, v.Bytes, v.Folder);
        Watch();
    }

    public void CancelDownload() => TlCore.CancelModelDownload();

    /// Follows a model coming in (a download started here or from another device).
    public void Watch()
    {
        _poll?.Stop();
        _poll = DispatcherQueue.GetForCurrentThread().CreateTimer();
        _poll.Interval = TimeSpan.FromMilliseconds(500);
        _poll.Tick += (_, _) =>
        {
            try { Download = TlCore.ModelStatus(); } catch { }
            if (Download?.Running == true) { Changed?.Invoke(); return; }
            _poll?.Stop();
            _ = Download?.Repo == CudaLabel ? AfterCuda() : Refresh();
        };
        _poll.Start();
        _ = Refresh();
    }

    async Task AfterCuda() { await ReadHardware(); await Refresh(); }

    public async Task Delete(string id)
    {
        await Unload();
        await TlCore.Run(() => TlCore.DeleteModel(id));
        await Refresh();
    }

    public Task Unload() => Supported ? TlCore.Run(TlCore.AiUnload) : Task.CompletedTask;
}
