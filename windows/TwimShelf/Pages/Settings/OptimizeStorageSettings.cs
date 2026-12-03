using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using TwimShelf.Controls;
using TwimShelf.Core;
using TwimShelf.Models;
using TwimShelf.Services;
using static TwimShelf.Services.Strings;

namespace TwimShelf.Pages;

/// Optimize Storage settings subpage (Native AOT safe: ComboBox uses index, never value types in Tag).
public sealed partial class OptimizeStorageSettings(LibraryModel library) : SettingsSubpage
{
    static readonly ulong[] LowDiskPresets = [2UL << 30, 5UL << 30, 10UL << 30, 20UL << 30, 50UL << 30];
    static readonly ulong[] TargetPresets = [1UL << 30, 5UL << 30, 10UL << 30, 20UL << 30, 50UL << 30, 100UL << 30];

    bool _running;
    string? _lastNote;

    public override string Title => L("offload.title");

    static string RoleText(PeerInfo p)
    {
        if (p.Server) return L("offload.role.server");
        if (p.KeepsOriginals == true) return L("offload.role.full");
        if (p.KeepsOriginals == false) return L("offload.role.offloading");
        return L("offload.role.old");
    }

    public override void Build()
    {
        Clear();
        OffloadStatus? status = null;
        SyncStatus? sync = null;
        try { status = TlCore.OffloadStatus(); } catch { }
        try { sync = TlCore.SyncStatus(); } catch { }

        var isOn = status?.Offloading == true;
        Switch(L("offload.toggle"), L("offload.footer"), "\uE753", isOn, v => _ = SwitchRole(v));

        if (status != null && (isOn || status.Offloaded > 0))
        {
            var summary = status.Offloaded > 0
                ? L("offload.summary.saved", status.Offloaded, Format.Bytes((long)status.OffloadedBytes))
                : L("offload.summary.none");
            Card(summary, null, "\uEDA2", null);
        }

        if (status != null && isOn)
        {
            Header(L("offload.section.policy"));
            var isTarget = status.Policy.IsTarget;
            var modeBox = new ComboBox { MinWidth = 180 };
            modeBox.Items.Add(L("offload.policy.lowDisk"));
            modeBox.Items.Add(L("offload.policy.target"));
            modeBox.SelectedIndex = isTarget ? 1 : 0;
            modeBox.SelectionChanged += (_, _) =>
            {
                if (modeBox.SelectedIndex < 0) return;
                var wantTarget = modeBox.SelectedIndex == 1;
                if (wantTarget == isTarget) return;
                _ = ApplyPolicy(wantTarget ? OffloadPolicy.Target(TargetPresets[2]) : OffloadPolicy.LowDisk(LowDiskPresets[1]));
            };
            Card(L("offload.policy.mode"), null, "\uE9E9", modeBox);

            var presets = isTarget ? TargetPresets : LowDiskPresets;
            var sizeBox = new ComboBox { MinWidth = 140 };
            var curIdx = 1;
            for (var i = 0; i < presets.Length; i++)
            {
                sizeBox.Items.Add(Format.Bytes((long)presets[i]));
                if (presets[i] == status.Policy.Value) curIdx = i;
            }
            sizeBox.SelectedIndex = curIdx;
            sizeBox.SelectionChanged += (_, _) =>
            {
                var idx = sizeBox.SelectedIndex;
                if (idx < 0 || idx >= presets.Length) return;
                var bytes = presets[idx];
                if (bytes == status.Policy.Value) return;
                _ = ApplyPolicy(isTarget ? OffloadPolicy.Target(bytes) : OffloadPolicy.LowDisk(bytes));
            };
            Card(isTarget ? L("offload.policy.maxBytes") : L("offload.policy.minFree"), null, "\uEDA2", sizeBox);

            var runBtn = new Button { Content = L("offload.policy.runNow"), IsEnabled = !_running };
            runBtn.Click += (_, _) => _ = RunPolicy();
            Card(_running ? L("offload.policy.running") : L("offload.policy.runNow"), _lastNote, "\uE768", runBtn);
        }

        Header(L("offload.section.devices"));
        Card(sync?.DeviceName ?? L("offload.thisDevice"), isOn ? L("offload.role.offloading") : L("offload.role.full"), "\uE7F8", null);
        if (sync != null)
        {
            foreach (var p in sync.Peers)
            {
                Card(p.Name, RoleText(p), p.Server ? "\uE977" : "\uE7F8", null);
            }
        }
        Note(L("offload.devices.footer"));
    }

    async Task SwitchRole(bool on)
    {
        try
        {
            var res = await TlCore.Run(() => TlCore.OffloadSwitch(on));
            if (!res.DidSwitch)
            {
                if (res.Reason == "not_enough_full_devices")
                    await Dialogs.Alert(W, L("offload.cannotEnable.title"), L("offload.cannotEnable.devices", res.FullApps ?? 0));
                else if (res.Reason == "would_not_fit")
                    await Dialogs.Alert(W, L("offload.cannotDisable.title"), L("offload.cannotDisable.space", Format.Bytes((long)(res.Needed ?? 0)), Format.Bytes((long)(res.Free ?? 0))));
                Build();
                return;
            }
            _ = library.Refresh();
            Build();
            if (on) await RunPolicy();
        }
        catch (Exception e)
        {
            Dialogs.Toast(W, e.Message);
            Build();
        }
    }

    async Task ApplyPolicy(OffloadPolicy policy)
    {
        try
        {
            await TlCore.Run(() => TlCore.OffloadSetPolicy(policy));
            Build();
            await RunPolicy();
        }
        catch (Exception e)
        {
            Dialogs.Toast(W, e.Message);
        }
    }

    async Task RunPolicy()
    {
        if (_running) return;
        _running = true;
        _lastNote = null;
        Build();
        try
        {
            var r = await TlCore.Run(TlCore.OffloadRun);
            _lastNote = r.Removed > 0
                ? L("offload.policy.done", r.Removed, Format.Bytes((long)r.FreedBytes))
                : L("offload.policy.doneNone");
            _ = library.Refresh();
        }
        catch (Exception e)
        {
            _lastNote = e.Message;
        }
        finally
        {
            _running = false;
            Build();
        }
    }
}
