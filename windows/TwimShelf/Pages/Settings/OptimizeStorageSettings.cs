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
    // decimal GB, as Windows shows disk sizes (shown as 5 GB, not 5.37 GB)
    static readonly ulong[] LowDiskPresets = [2_000_000_000UL, 5_000_000_000UL, 10_000_000_000UL, 20_000_000_000UL, 50_000_000_000UL];
    static readonly ulong[] TargetPresets = [1_000_000_000UL, 5_000_000_000UL, 10_000_000_000UL, 20_000_000_000UL, 50_000_000_000UL, 100_000_000_000UL];

    bool _running, _again, _closed;
    /// The counts change without an event (a pass after a sync): read them every few seconds and
    /// build again when they did change (not on every tick, which would close an open list).
    Microsoft.UI.Dispatching.DispatcherQueueTimer? _poll;
    string? _shown;

    static string Signature(OffloadStatus? st, SyncStatus? sy) =>
        $"{st?.Offloading}|{st?.Offloaded}|{st?.OffloadedBytes}|{st?.FullServer}|{st?.FullApps}|{st?.Policy.Mode}|{st?.Policy.MinFree}|{st?.Policy.Bytes}|" +
        string.Join(",", (sy?.Peers ?? []).Select(p => $"{p.Device}:{p.KeepsOriginals}:{p.Server}"));

    public override string Title => L("offload.title");

    static OffloadStatus? Status() { try { return TlCore.OffloadStatus(); } catch { return null; } }

    /// Too few devices keeping every original were seen in the last 10 days: nothing more is
    /// removed here (the core asks for 2 such apps or a server), and what was removed is only on them.
    public static string? FewFullWarning(OffloadStatus? st) =>
        st is { Offloading: true, FullServer: false } && st.FullApps < 2 ? L("offload.fewFull.warning", st.FullApps) : null;

    /// For the leave-account question: originals that are only on the account's other devices.
    public static string? LeaveWarning() =>
        Status() is { Offloaded: > 0 } st ? L("offload.leave.warning", st.Offloaded, Format.Bytes((long)st.OffloadedBytes)) : null;

    /// Outside an account Optimize Storage is shown only while it matters (on, or originals elsewhere).
    public static bool MattersOutsideAccount => Status() is { } st && (st.Offloading || st.Offloaded > 0);

    /// The 局域网同步 card's description: off, on, or what was saved.
    public static string EntryDetail()
    {
        var st = Status();
        if (st is not { Offloading: true }) return L("offload.status.off");
        var text = st.Offloaded > 0 ? Format.Bytes((long)st.OffloadedBytes) : L("offload.status.on");
        return FewFullWarning(st) != null ? "⚠ " + text : text;
    }

    static string RoleText(PeerInfo p)
    {
        if (p.Server) return L("offload.role.server");
        if (p.KeepsOriginals == true) return L("offload.role.full");
        if (p.KeepsOriginals == false) return L("offload.role.offloading");
        return L("offload.role.old");
    }

    public override void Build()
    {
        // (a pass or a switch that ends after the page closed: building again would start a timer nobody stops)
        if (_closed) return;
        Clear();
        OffloadStatus? status = null;
        SyncStatus? sync = null;
        try { status = TlCore.OffloadStatus(); } catch { }
        try { sync = TlCore.SyncStatus(); } catch { }
        _shown = Signature(status, sync);
        if (_poll == null)
        {
            _poll = DispatcherQueue.CreateTimer();
            _poll.Interval = TimeSpan.FromSeconds(5);
            _poll.Tick += (_, _) =>
            {
                OffloadStatus? st = null; SyncStatus? sy = null;
                try { st = TlCore.OffloadStatus(); } catch { }
                try { sy = TlCore.SyncStatus(); } catch { }
                if (Signature(st, sy) != _shown) Build();
            };
            _poll.Start();
        }

        var isOn = status?.Offloading == true;
        Switch(L("offload.toggle"), L("offload.footer"), "\uE753", isOn, v => _ = SwitchRole(v));

        if (FewFullWarning(status) is { } warning)
            Add(new InfoBar { IsOpen = true, IsClosable = false, Severity = InfoBarSeverity.Warning, Message = warning });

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

            // the limit belongs to 原图总量上限 only: free space on the device needs no number
            if (isTarget)
            {
                var sizeBox = new ComboBox { MinWidth = 140 };
                var curIdx = 2;
                for (var i = 0; i < TargetPresets.Length; i++)
                {
                    sizeBox.Items.Add(Format.Bytes((long)TargetPresets[i]));
                    if (TargetPresets[i] == status.Policy.Value) curIdx = i;
                }
                sizeBox.SelectedIndex = curIdx;
                sizeBox.SelectionChanged += (_, _) =>
                {
                    var idx = sizeBox.SelectedIndex;
                    if (idx < 0 || idx >= TargetPresets.Length) return;
                    var bytes = TargetPresets[idx];
                    if (bytes == status.Policy.Value) return;
                    _ = ApplyPolicy(OffloadPolicy.Target(bytes));
                };
                Card(L("offload.policy.maxBytes"), null, "\uEDA2", sizeBox);
            }

            // (no 立即整理: a pass runs on its own after syncing)
        }

        Header(L("offload.section.devices"));
        Card(string.IsNullOrEmpty(sync?.DeviceName) ? L("offload.thisDevice") : L("offload.thisDeviceNamed", sync.DeviceName), isOn ? L("offload.role.offloading") : L("offload.role.full"), "\uE7F8", null);
        if (sync != null)
        {
            foreach (var p in sync.Peers)
            {
                Card(p.Name, RoleText(p), p.Server ? "\uE977" : "\uE7F8", null);
            }
        }
        Footer(L("offload.devices.footer"));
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

    /// After switching on or changing the policy: a pass in the background (there is no button for
    /// one; passes also run on their own after syncing).
    async Task RunPolicy()
    {
        // asked again while one runs (the policy changed again): one more pass after it
        if (_running) { _again = true; return; }
        _running = true;
        try
        {
            do
            {
                _again = false;
                // videos first get their posters (without one a video is never removed)
                await Offload.EnsureVideoPosters();
                await TlCore.Run(TlCore.OffloadRun);
            } while (_again);
            _ = library.Refresh();
        }
        catch (Exception e) { Diagnostics.Log("offload pass: " + e.Message); }
        finally
        {
            _running = false;
            Build();
        }
    }

    public override void Closed() { _closed = true; _poll?.Stop(); _poll = null; }
}
