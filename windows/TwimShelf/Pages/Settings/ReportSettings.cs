using System.Text.Json.Nodes;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using TwimShelf.Controls;
using TwimShelf.Core;
using TwimShelf.Models;
using TwimShelf.Services;
using static TwimShelf.Services.Strings;

namespace TwimShelf.Pages;

/// 诊断报告: what an export of the diagnostics holds, file by file, the log, and the export.
public sealed partial class ReportSettings(LibraryModel library) : SettingsSubpage
{
    List<(string Name, long Bytes, string Text, bool Cut)>? _files;
    string? _failure;
    bool _started;

    public override string Title => L("diag.report");

    async Task Load()
    {
        try { var info = Info(); _files = await TlCore.Run(() => TlCore.DiagnosticsPreview(info)); }
        catch (Exception e) { _failure = e.Message; }
        Build();
    }

    public override void Build()
    {
        if (!_started) { _started = true; _ = Load(); }
        Clear();
        if (_files is { } files) Files(files);
        else Card(_failure ?? L("settings.diagnostics.collecting"));
        Footer(L("diag.contents"));
        AutomationProperties.SetAutomationId(Action(L("settings.exportDiagnostics"), null, "\uE7B8", () => _ = Export()), "exportDiagnostics");
        AutomationProperties.SetAutomationId(Action(L("about.logs"), null, "\uE8A5", () => _ = ShowLog()), "reportLog");
    }

    /// The files on the left, the chosen one's text beside them.
    void Files(List<(string Name, long Bytes, string Text, bool Cut)> files)
    {
        var text = new TextBox { IsReadOnly = true, AcceptsReturn = true, TextWrapping = TextWrapping.Wrap, FontFamily = new FontFamily("Cascadia Mono, Consolas"), FontSize = 12, Height = 420 };
        ScrollViewer.SetVerticalScrollBarVisibility(text, ScrollBarVisibility.Auto);
        AutomationProperties.SetAutomationId(text, "reportText");
        var list = new ListView { Height = 420, SelectionMode = ListViewSelectionMode.Single };
        foreach (var f in files)
            list.Items.Add(new TextBlock { Text = $"{f.Name}\n{f.Bytes / 1024.0:0.0} KB", TextTrimming = TextTrimming.CharacterEllipsis, Margin = new Thickness(0, 6, 0, 6) });
        list.SelectionChanged += (_, _) =>
        {
            if (list.SelectedIndex < 0) return;
            var f = files[list.SelectedIndex];
            text.Text = (f.Cut ? "…\n" : "") + f.Text;
        };
        list.SelectedIndex = files.Count - 1;
        var panes = new Grid { ColumnSpacing = 12, ColumnDefinitions = { new ColumnDefinition { Width = new GridLength(230) }, new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) } }, Children = { list, text } };
        Grid.SetColumn(text, 1);
        Add(panes);
    }

    JsonObject Info() => new()
    {
        ["platform"] = "windows",
        ["os_version"] = Environment.OSVersion.VersionString,
        ["native"] = "winui",
        ["version"] = Updates.Current,
        ["memory_gb"] = Math.Round(GC.GetGCMemoryInfo().TotalAvailableMemoryBytes / 1073741824.0, 1),
        ["exported_at"] = DateTime.UtcNow.ToString("O"),
        ["prefs"] = new JsonObject { ["auto_tag"] = library.Ai.Models.AutoTag, ["has_tagger"] = library.Ai.Models.ActiveTaggerId != null },
    };

    async Task Export()
    {
        try
        {
            var out_ = await Pickers.SaveFile(W, L("settings.diagnostics.fileName", DateTime.Now.ToString("yyyy-MM-dd HHmm")), ("ZIP", ".zip"));
            if (out_ == null) return;
            var info = Info();
            await Dialogs.Progress(W, L("settings.diagnostics.collecting"), () => TlCore.ExportDiagnostics(out_, info));
            MediaActions.ShowInExplorer(out_);
        }
        catch (Exception e) { Dialogs.Toast(W, e.Message); }
    }

    async Task ShowLog()
    {
        var dir = Path.Combine(library.Directory, "logs");
        var text = "";
        foreach (var f in new[] { "diagnostics.log", "windows.log" })
        {
            var p = Path.Combine(dir, f);
            if (File.Exists(p)) { try { using var s = new FileStream(p, FileMode.Open, FileAccess.Read, FileShare.ReadWrite); using var r = new StreamReader(s); text += await r.ReadToEndAsync() + "\n"; } catch { } }
        }
        text = text.Trim();
        if (text.Length > 200_000) text = text[^200_000..];
        await Dialogs.ShowAsync(W, new ContentDialog
        {
            Title = L("about.logs"),
            Content = new ScrollViewer { MaxHeight = 520, Content = new TextBlock { Text = text.Length == 0 ? L("about.logs.empty") : text, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true, FontFamily = new FontFamily("Cascadia Mono, Consolas"), FontSize = 12 } },
            CloseButtonText = L("common.close"),
        });
    }
}
