// What runs in the background (downloads, model downloads, AI tagging, sync, imports, the integrity
// check), as cards floating over every page at the bottom right (as the other apps show it), out of
// the way while the viewer is open. A card stays at least two seconds, so it can always be read,
// and shows its real outcome once the work has ended.
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using TwimShelf.AI;
using TwimShelf.Controls;
using TwimShelf.Core;
using TwimShelf.Models;
using TwimShelf.Services;
using static TwimShelf.Services.Strings;

namespace TwimShelf.Pages;

public enum ActivityKind { Download, Model, Tagging, Sync, Importing }

public sealed record Activity(ActivityKind Kind, string Title, string Detail, double? Progress = null, string? PreviewPath = null, bool PreviewIsVideo = false)
{
    /// A card of the core (core/src/activity.rs: when it comes and goes, how far it is, how it ended)
    /// in the app's words.
    public static Activity FromCore(ActivityCard c)
    {
        var running = c.State == "running";
        var (kind, title, detail) = c.Kind switch
        {
            "download" => (ActivityKind.Download, L("activity.downloadingPosts"), running
                ? $"{c.Done + c.Skipped + c.Failed} / {c.Total}" + (c.Failed > 0 ? L("settings.failedSuffix", c.Failed) : "") + (c.Active == 0 ? "" : L("activity.activeSuffix", c.Active))
                : L("activity.downloadSummary", c.Done, c.Skipped, c.Failed, c.Total)),
            "model" => (ActivityKind.Model, L("activity.downloadingModel", c.Repo.Split('/')[^1]), c.Error ?? $"{Format.Bytes(c.DoneBytes)} / {Format.Bytes(c.TotalBytes)}"),
            "tagging" => (ActivityKind.Tagging, c.Title, $"{c.Done} / {c.Total}"),
            "importing" => (ActivityKind.Importing, c.Waiting ? L("activity.importWaiting") : L("activity.importing"), running
                ? L("activity.importProgress", c.FoldersDone, c.FoldersTotal, c.FilesDone) + (c.Issues > 0 ? L("activity.importIssues", c.Issues) : "")
                : L("activity.importSummary", c.FoldersDone, c.FoldersTotal, c.FilesDone, c.Issues)),
            // no overall success signal for a sync session: its state
            _ when !running => (ActivityKind.Sync, SyncState(c), L("activity.syncSeePage")),
            _ => (ActivityKind.Sync, c.Receiving == null ? L("activity.syncing") : L("activity.receiving"), c.Receiving is { } r ? Received(r) : L("activity.syncDetail")),
        };
        if (!running && kind != ActivityKind.Sync)
        {
            var ended = c.State switch
            {
                "succeeded" => L("activity.done"),
                "partial" => L("activity.partial"),
                "failed" => L("activity.failed"),
                "cancelled" => L("models.cancelled"),
                "paused" => L("activity.paused"),
                _ => L("activity.stopped"),
            };
            title = $"{ended} · {title.Replace(L("activity.running"), "")}";
        }
        return new(kind, title, detail, c.Progress, c.Preview, c.PreviewIsVideo);
    }

    static string SyncState(ActivityCard c) => c.Trouble ? L("sync.state.failed")
        : c.LastSync > 0 ? L("sync.state.lastOK") + DateTimeOffset.FromUnixTimeSeconds(c.LastSync).LocalDateTime.ToString("HH:mm")
        : L("sync.state.waiting");

    static string Received(ReceivingFiles r) => L("activity.filesLeft", r.Left)
        + (r.TotalBytes > 0
            ? " · " + Format.Bytes(r.LeftBytes) + L("activity.received", r.Received, r.Total, Format.Bytes(r.Bytes), Format.Bytes(r.TotalBytes))
            : L("activity.receivedShort", r.Received, r.Total, Format.Bytes(r.Bytes)))
        + (r.CurrentPercent is { } percent ? L("activity.currentFile", percent) : "");
}

public sealed partial class ActivityPanel : UserControl
{
    LibraryModel? _library;
    readonly StackPanel _cards = new() { Spacing = 10 };
    readonly Border _panel;
    bool _asking, _again;
    List<Activity> _shown = [];
    Microsoft.UI.Dispatching.DispatcherQueueTimer? _poll;

    public ActivityPanel()
    {
        _panel = new Border
        {
            Width = 340,
            Padding = new Thickness(12),
            CornerRadius = new CornerRadius(8),
            Background = (Brush)Application.Current.Resources["AcrylicInAppFillColorDefaultBrush"],
            BorderBrush = (Brush)Application.Current.Resources["SurfaceStrokeColorFlyoutBrush"],
            BorderThickness = new Thickness(1),
            Shadow = new ThemeShadow(),
            Translation = new System.Numerics.Vector3(0, 0, 24),
            Child = _cards,
            Visibility = Visibility.Collapsed,
        };
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetAutomationId(_panel, "activityPanel");
        Content = _panel;
        IsHitTestVisible = false;
    }

    public void Attach(LibraryModel library)
    {
        _library = library;
        library.Ai.Tagger.Changed += Rebuild;
        library.Sync.Changed += Rebuild;
        LocalModels.Instance.Changed += Rebuild;
        library.Changed += () => { if (library.Downloads != null) { library.Downloads.Changed -= Rebuild; library.Downloads.Changed += Rebuild; } };
        if (library.Downloads != null) library.Downloads.Changed += Rebuild;
        Viewer.Opened += Rebuild;
        Viewer.Closed += Rebuild;
        _poll = DispatcherQueue.CreateTimer();
        _poll.Interval = TimeSpan.FromSeconds(1);
        _poll.Tick += (_, _) => Rebuild();
        _poll.Start();
    }

    /// The core's cards, asked for off the UI thread: every second, twice a second while there are
    /// any, and at once when something of it starts or changes.
    async void Rebuild()
    {
        if (_library == null) return;
        if (_asking) { _again = true; return; }
        _asking = true;
        try
        {
            do
            {
                _again = false;
                var cards = await TlCore.Run(TlCore.Activity);
                List<Activity> now = Viewer.IsOpen ? [] : [.. cards.Select(Activity.FromCore)];
                if (_poll != null) _poll.Interval = TimeSpan.FromMilliseconds(cards.Count == 0 ? 1000 : 500);
                if (now.SequenceEqual(_shown)) continue;
                _shown = now;
                Draw();
            } while (_again);
        }
        catch { }
        finally { _asking = false; }
    }

    static string Glyph(ActivityKind k) => k switch
    {
        ActivityKind.Download => "",
        ActivityKind.Model => "",
        ActivityKind.Tagging => "",
        ActivityKind.Sync => "",
        _ => "",
    };

    void Draw()
    {
        _cards.Children.Clear();
        _panel.Visibility = _shown.Count == 0 ? Visibility.Collapsed : Visibility.Visible;
        foreach (var a in _shown)
        {
            // the icon on the card itself (no tile behind it); a preview fills the square
            var picture = new Border { Width = 46, Height = 46, CornerRadius = new CornerRadius(6) };
            if (a.PreviewPath != null && !a.PreviewIsVideo)
                picture.Child = new Image { Stretch = Stretch.UniformToFill, Source = new BitmapImage { DecodePixelWidth = 140, UriSource = new Uri(a.PreviewPath) } };
            else
                picture.Child = a.Kind == ActivityKind.Sync
                    ? new ProgressRing { IsActive = true, Width = 24, Height = 24 }
                    : new FontIcon { Glyph = Glyph(a.Kind), FontSize = 22 };
            var bar = new ProgressBar { IsIndeterminate = a.Progress == null, Value = (a.Progress ?? 0) * 100, Maximum = 100, Margin = new Thickness(0, 7, 0, 0) };
            var text = new StackPanel
            {
                Children =
                {
                    new TextBlock { Text = a.Title, Style = (Style)Application.Current.Resources["BodyStrongTextBlockStyle"], TextTrimming = TextTrimming.CharacterEllipsis, MaxLines = 1 },
                    new TextBlock { Text = a.Detail, Style = (Style)Application.Current.Resources["CaptionTextBlockStyle"], Foreground = (Brush)Application.Current.Resources["TextFillColorSecondaryBrush"], TextWrapping = TextWrapping.Wrap, MaxLines = 2, TextTrimming = TextTrimming.CharacterEllipsis },
                    bar,
                },
            };
            var row = new Grid { ColumnDefinitions = { new ColumnDefinition { Width = GridLength.Auto }, new ColumnDefinition() } };
            row.Children.Add(picture);
            text.Margin = new Thickness(12, 0, 0, 0);
            Grid.SetColumn(text, 1);
            row.Children.Add(text);
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetAutomationId(row, "activity-" + a.Kind.ToString().ToLowerInvariant());
            _cards.Children.Add(row);
        }
    }
}
