// 导入与备份: old-format ZIPs (a folder per post), ZIPs of loose media, .tlpack export packs (into a
// folder or none), the import records with their details, and a backup of the whole library.
using CommunityToolkit.WinUI.Controls;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using TwimShelf.Controls;
using TwimShelf.Core;
using TwimShelf.Models;
using TwimShelf.Services;
using static TwimShelf.Services.Strings;

namespace TwimShelf.Pages;

public sealed partial class TransferSettings(LibraryModel library) : SettingsSubpage
{
    public override string Title => L("common.importAndBackup");

    public override void Build()
    {
        Clear();
        Header(L("common.import"));
        Action(L("settings.import.legacy"), L("mac.import.legacy.detail"), "", () => _ = Import(".zip", (p, f, _) => TlCore.ImportLegacyZip(p, f)));
        Action(L("settings.import.loose"), L("mac.import.loose.detail"), "", () => _ = Import(".zip", (p, f, _) => TlCore.ImportLooseZip(p, f)));
        Action(L("settings.import.pack"), L("mac.import.pack.detail"), "", () => _ = Import(".tlpack", (p, f, w) => TlCore.ImportPack(p, f, w)));
        Nav(L("common.importRecords"), null, "", () => new ImportRecordsSettings(), "importRecords");
        Footer(L("settings.import.footer"));

        Header(L("common.backup"));
        // a backup holds every original: not while some are only on other devices (why, below)
        var blocked = Offload.BackupBlocked();
        var backup = Action(L("settings.backup.button"), L("mac.backup.detail"), "\uE7B8", () => _ = Backup());
        backup.IsEnabled = blocked == null;
        Footer(blocked ?? L("settings.backup.footer"));
    }

    /// 导入到文件夹？ an existing one, a new one named after the file by default, or none.
    async Task<string?> AskFolder(string suggested)
    {
        // the default shows as the name itself (picking a folder above clears it)
        var name = new TextBox { Header = L("common.newFolder"), PlaceholderText = suggested, Text = suggested };
        name.Loaded += (_, _) => { name.Focus(FocusState.Programmatic); name.SelectAll(); };
        var list = new ListView { SelectionMode = ListViewSelectionMode.Single, MaxHeight = 280 };
        list.Items.Add(new ListViewItem { Content = L("share.noFolder"), Tag = "" });
        foreach (var f in library.Folders?.Folders ?? []) list.Items.Add(new ListViewItem { Content = f.Name, Tag = f.Name });
        var d = new ContentDialog
        {
            Title = L("common.importToFolder"),
            Content = new StackPanel { Spacing = 10, Width = 380, Children = { list, name } },
            PrimaryButtonText = L("share.import"),
            CloseButtonText = L("common.cancel"),
            DefaultButton = ContentDialogButton.Primary,
        };
        list.SelectionChanged += (_, _) => { if (list.SelectedItem != null) name.Text = ""; };
        name.TextChanged += (_, _) => { if (name.Text.Length > 0) list.SelectedItem = null; };
        if (await Dialogs.ShowAsync(W, d) != ContentDialogResult.Primary) return null;
        if (name.Text.Trim().Length > 0) return name.Text.Trim();
        if (list.SelectedItem is ListViewItem { Tag: string t }) return t;
        return suggested;
    }

    async Task Import(string ext, Func<string, string, string, ImportReport> run)
    {
        var path = await Pickers.OpenFile(W, ext);
        if (path == null) return;
        var password = "";
        if (ext == ".tlpack")
        {
            try
            {
                if (await Unlock(path) is not { } opened) return;
                password = opened;
            }
            catch (Exception e) { await Dialogs.Alert(W, L("common.notDone"), e.Message); return; }
        }
        var folder = await AskFolder(Path.GetFileNameWithoutExtension(path));
        if (folder == null) return;
        if (folder.Length > 0) { try { await TlCore.Run(() => TlCore.CreateFolder(folder)); } catch { /* it is there already */ } }
        ImportReport report;
        try
        {
            report = await Dialogs.Progress(W, L("common.importing"), () => run(path, folder, password),
                () => TlCore.ImportStatus() is { FoldersTotal: > 0 } p ? L("activity.importProgress", p.FoldersDone, p.FoldersTotal, p.FilesDone) : null, TlCore.CancelImport);
        }
        catch (Exception e) { await Dialogs.Alert(W, L("common.notDone"), e.Message); return; }
        await library.Refresh();
        // stopped part way (cancelled, a disk that filled up): said so, with what did arrive
        if (report.Incomplete is { } why) await Dialogs.Alert(W, L("common.notDone"), why + "\n\n" + report.Summary());
        else await Dialogs.Alert(W, L("import.done"), report.Summary());
    }

    /// The password that opens this backup ("" when it has none), asked for until it is right; null when cancelled.
    async Task<string?> Unlock(string path)
    {
        var password = "";
        while (!await TlCore.Run(() => TlCore.PackOpens(path, password)))
        {
            var box = new PasswordBox { PlaceholderText = L("backup.password.field"), MinWidth = 320 };
            var panel = new StackPanel { Spacing = 12 };
            panel.Children.Add(new TextBlock { Text = L(password.Length > 0 ? "backup.unlock.wrong" : "backup.unlock.message"), TextWrapping = TextWrapping.Wrap });
            panel.Children.Add(box);
            var d = new ContentDialog
            {
                Title = L("backup.unlock.title"),
                Content = panel,
                PrimaryButtonText = L("common.ok"),
                CloseButtonText = L("common.cancel"),
                DefaultButton = ContentDialogButton.Primary,
            };
            if (await Dialogs.ShowAsync(W, d) != ContentDialogResult.Primary) return null;
            password = box.Password;
        }
        return password;
    }

    /// A new backup's password, typed twice: "" for a backup without one, null when cancelled.
    async Task<string?> AskNewPassword()
    {
        var one = new PasswordBox { PlaceholderText = L("backup.password.field"), MinWidth = 320 };
        var two = new PasswordBox { PlaceholderText = L("backup.password.repeat") };
        var text = new TextBlock { Text = L("backup.password.message"), TextWrapping = TextWrapping.Wrap };
        // (one width: the text changes when something is wrong, and the window would jump with it)
        var panel = new StackPanel { Spacing = 12, Width = 400 };
        panel.Children.Add(text);
        panel.Children.Add(one);
        panel.Children.Add(two);
        var d = new ContentDialog
        {
            Title = L("backup.password.title"),
            Content = panel,
            PrimaryButtonText = L("backup.password.encrypt"),
            SecondaryButtonText = L("backup.password.none"),
            CloseButtonText = L("common.cancel"),
            DefaultButton = ContentDialogButton.Primary,
        };
        d.PrimaryButtonClick += (_, e) =>
        {
            if (one.Password.Length > 0 && one.Password == two.Password) return;
            e.Cancel = true;
            text.Text = L(one.Password.Length == 0 ? "backup.password.empty" : "backup.password.mismatch");
        };
        return await Dialogs.ShowAsync(W, d) switch
        {
            ContentDialogResult.Primary => one.Password,
            ContentDialogResult.Secondary => "",
            _ => null,
        };
    }

    async Task Backup()
    {
        // (the button is off while originals are on other devices: this is the last word)
        if (Offload.BackupBlocked() is { } why) { await Dialogs.Alert(W, L("export.failed"), why); return; }
        if (await AskNewPassword() is not { } password) return;
        var dir = await Pickers.Folder(W);
        if (dir == null) return;
        var out_ = Path.Combine(dir, L("settings.backup.fileName", DateTime.Now.ToString("yyyy-MM-dd HH.mm")) + ".tlpack");
        ExportReport r;
        try
        {
            r = await Dialogs.Progress(W, L("settings.backup.running"), () => TlCore.ExportBackup(out_, password),
                () => TlCore.ExportStatus() is { Total: > 0 } p ? L("settings.backup.progress", p.Done, p.Total, Format.Bytes(p.Bytes)) : null, () => TlCore.CancelExport());
        }
        catch (Exception e) { await Dialogs.Alert(W, L("common.notDone"), e.Message); return; }
        await Dialogs.Alert(W, r.Skipped.Count == 0 ? L("settings.backup.done") : L("settings.backup.doneIncomplete"),
            L("settings.backup.result", r.Posts, r.Media, r.Trashed, Format.Bytes(r.Bytes), out_) + (r.Skipped.Count == 0 ? "" : L("settings.backup.skipped", r.Skipped.Count)));
    }
}

/// 导入记录: every import, newest first, with how many of its files did not import normally.
public sealed partial class ImportRecordsSettings : SettingsSubpage
{
    public override string Title => L("common.importRecords");

    internal static string SourceDisplay(string? path)
    {
        if (string.IsNullOrWhiteSpace(path)) return L("import.source.unknown");
        var last = path.Trim().Split('/', '\\').LastOrDefault(p => p.Length > 0);
        return string.IsNullOrEmpty(last) ? L("import.source.unknown") : last;
    }

    static Border StatusPill(string text, bool ok)
    {
        var bgKey = ok ? "SystemFillColorSuccessBackgroundBrush" : "SystemFillColorCautionBackgroundBrush";
        var fgKey = ok ? "SystemFillColorSuccessBrush" : "SystemFillColorCautionBrush";
        return new Border
        {
            CornerRadius = new CornerRadius(4),
            Padding = new Thickness(9, 3, 9, 3),
            Background = (Brush)Application.Current.Resources[bgKey],
            Child = new TextBlock
            {
                Text = text,
                Style = (Style)Application.Current.Resources["CaptionTextBlockStyle"],
                Foreground = (Brush)Application.Current.Resources[fgKey],
            },
        };
    }

    // the records on screen: read in the background (each is a file, and a sleeping hard disk takes
    // seconds), and drawn again only when they changed, so a click is never on a card just replaced
    List<(string File, DateTime Date, string Source, long Issues)>? _list;
    int _reading;

    public override void Closed() => _reading++;

    public override void Build()
    {
        if (_list == null) { Clear(); ShowLoading(this); }
        _ = Read();
    }

    /// Said in the page's place while its file is read, if that is not at once.
    internal static void ShowLoading(SettingsSubpage page)
    {
        var ring = page.Add(new ProgressRing { IsActive = true, Width = 24, Height = 24, HorizontalAlignment = HorizontalAlignment.Left, Margin = new Thickness(2, 12, 0, 0) });
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(ring, L("hub.loading"));
    }

    async Task Read()
    {
        var reading = ++_reading;
        try
        {
            var list = await TlCore.Run(TlCore.ImportReports);
            if (reading != _reading || (_list != null && _list.SequenceEqual(list))) return;
            Show(_list = list);
        }
        catch (Exception e)
        {
            if (reading != _reading) return;
            _list = null;
            Clear();
            Add(new InfoBar
            {
                Severity = InfoBarSeverity.Error,
                IsOpen = true,
                IsClosable = false,
                Title = L("import.history.loadError"),
                Message = e.Message,
                Margin = new Thickness(0, 0, 0, 8),
            });
            var retry = new Button { Content = L("models.retry") };
            retry.Click += (_, _) => Build();
            Add(retry);
        }
    }

    void Show(List<(string File, DateTime Date, string Source, long Issues)> list)
    {
        Clear();
        if (list.Count == 0)
        {
            Card(L("import.history.none"), L("import.history.footer"), "\uE8F1");
            return;
        }
        foreach (var r in list)
        {
            var file = r.File;
            var date = r.Date;
            var ok = r.Issues == 0;
            var c = new SettingsCard
            {
                Header = SourceDisplay(r.Source),
                Description = $"{r.Date:g}",
                HeaderIcon = new FontIcon
                {
                    Glyph = ok ? "\uE73E" : "\uE7BA",
                    Foreground = (Brush)Application.Current.Resources[ok ? "SystemFillColorSuccessBrush" : "SystemFillColorCautionBrush"],
                },
                Content = StatusPill(ok ? L("mac.importHistory.ok") : L("import.issuesCount", r.Issues), ok),
                IsClickEnabled = true,
                ActionIcon = new FontIcon { Glyph = "\uE974" },
            };
            c.OnClick(() => Host?.Push(new ImportReportSettings(file, date)));
            Add(c);
        }
        Footer(L("import.history.footer"));
        Action(L("import.deleteAll"), null, "\uE74D", async () =>
        {
            if (await Delete([.. list.Select(r => r.File)], L("mac.importHistory.all", list.Count))) Build();
        }, danger: true);
    }

    /// Deletes records after asking; the app's own copies of their sources go too, never a file elsewhere.
    public static async Task<bool> Delete(List<string> files, string what)
    {
        if (!await Dialogs.Confirm(W, L("mac.importHistory.deleteTitle", what), L("import.deleteAll.message"), L("common.delete"), destructive: true)) return false;
        try
        {
            var r = await TlCore.Run(() => TlCore.DeleteImportReports(files, ShareInbox.OwnedRoots()));
            await Dialogs.Alert(W, L("mac.importHistory.deleted", r.Reports), r.Sources > 0 ? L("import.deleted.sources", r.Sources, Format.Bytes(r.Bytes)) : L("import.deleted.freed", Format.Bytes(r.Bytes)));
            return true;
        }
        catch (Exception e) { Dialogs.Toast(W, e.Message); return false; }
    }
}

/// 导入详情: what did not import normally, by kind; the problem files can be exported unchanged.
public sealed partial class ImportReportSettings(string file, DateTime? date = null) : SettingsSubpage
{
    public override string Title => L("import.details");

    // (a record never changes: read once, in the background, after the page has opened)
    ImportReport? _report;
    bool _reading, _closed;

    public override void Closed() => _closed = true;

    public override void Build()
    {
        if (_report != null) { Show(_report); return; }
        if (!_reading) _ = Read();
    }

    async Task Read()
    {
        _reading = true;
        Clear();
        ImportRecordsSettings.ShowLoading(this);
        try
        {
            var report = await TlCore.Run(() => TlCore.ImportReport(file));
            if (!_closed) Show(_report = report);
        }
        catch (Exception e)
        {
            if (_closed) return;
            Clear();
            Add(new InfoBar { Severity = InfoBarSeverity.Error, IsOpen = true, IsClosable = false, Title = L("import.history.loadError"), Message = e.Message, Margin = new Thickness(0, 0, 0, 8) });
            var retry = new Button { Content = L("models.retry") };
            retry.Click += (_, _) => Build();
            Add(retry);
        }
        finally { _reading = false; }
    }

    static string Category(string c) => ImportSummary.Category(c);

    // (the numbers in the text colour: colour said nothing they did not)
    static Border KpiCard(string label, string value)
    {
        var stack = new StackPanel { Spacing = 2 };
        stack.Children.Add(new TextBlock
        {
            Text = label,
            Style = (Style)Application.Current.Resources["CaptionTextBlockStyle"],
            Foreground = (Brush)Application.Current.Resources["TextFillColorSecondaryBrush"],
        });
        var val = new TextBlock
        {
            Text = value,
            TextTrimming = TextTrimming.CharacterEllipsis,
            Style = (Style)Application.Current.Resources["SubtitleTextBlockStyle"],
        };
        stack.Children.Add(val);
        return new Border
        {
            Background = (Brush)Application.Current.Resources["CardBackgroundFillColorDefaultBrush"],
            BorderBrush = (Brush)Application.Current.Resources["CardStrokeColorDefaultBrush"],
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(6),
            Padding = new Thickness(14, 10, 14, 10),
            Child = stack,
        };
    }

    void Show(ImportReport report)
    {
        Clear();
        var readCount = report.Entries > 0 ? report.Entries : report.NewMedia + report.Issues.Count;
        var addedMedia = report.NewMedia;
        var addedPosts = Math.Max(0, report.Posts - report.MergedPosts - report.PostsWithoutMedia);
        var sourceName = ImportRecordsSettings.SourceDisplay(report.Source);
        var hasExportable = report.Issues.Any(i => i.IsExported);

        // the record's name and time over the numbers (a name is not a number: it was a fourth
        // KPI card, cut off first when the page narrowed)
        var head = new StackPanel { Margin = new Thickness(2, 0, 0, 8) };
        var title = new TextBlock
        {
            Text = sourceName,
            TextTrimming = TextTrimming.CharacterEllipsis,
            Style = (Style)Application.Current.Resources["BodyStrongTextBlockStyle"],
        };
        if (!string.IsNullOrEmpty(report.Source)) ToolTipService.SetToolTip(title, report.Source);
        head.Children.Add(title);
        if (date is { } d)
            head.Children.Add(new TextBlock
            {
                Text = d.ToString("g"),
                Style = (Style)Application.Current.Resources["CaptionTextBlockStyle"],
                Foreground = (Brush)Application.Current.Resources["TextFillColorSecondaryBrush"],
            });
        Add(head);

        var kpi = new Grid { ColumnSpacing = 8, Margin = new Thickness(0, 0, 0, 8) };
        var tiles = new[]
        {
            KpiCard(L("import.summary.readCount"), $"{readCount}"),
            KpiCard(L("import.summary.addedMedia"), $"+{addedMedia}"),
            KpiCard(L("import.summary.issuesLabel"), $"{report.Issues.Count}"),
        };
        for (var col = 0; col < tiles.Length; col++)
        {
            kpi.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            Grid.SetColumn(tiles[col], col);
            kpi.Children.Add(tiles[col]);
        }
        Add(kpi);

        if (!string.IsNullOrEmpty(report.Folder)) Footer(L("import.summary.folder", report.Folder, report.FolderAdded).Trim());
        if (report.ToBin > 0) Footer(L("import.summary.toBin", report.ToBin).Trim());
        if (report.RenamesRestored + report.FoldersRestored > 0) Footer(L("import.summary.restored", report.RenamesRestored, report.FoldersRestored).Trim());

        var hasIncomplete = !string.IsNullOrEmpty(report.Incomplete);
        if (hasIncomplete)
        {
            Add(new InfoBar
            {
                Severity = InfoBarSeverity.Warning,
                IsOpen = true,
                IsClosable = false,
                Message = report.Incomplete,
                Margin = new Thickness(0, 4, 0, 8),
            });
        }

        if (report.Issues.Count == 0 && !hasIncomplete)
        {
            Add(new InfoBar
            {
                Severity = InfoBarSeverity.Success,
                IsOpen = true,
                IsClosable = false,
                Title = L("import.summary.allOK").Trim(),
                Message = L("import.summary.okDetail", addedPosts, addedMedia),
                Margin = new Thickness(0, 4, 0, 8),
            });
        }
        else if (report.Issues.Count > 0)
        {
            // (the duplicates are in the library: they are shown, not exported)
            if (hasExportable)
            {
                var exportBtn = new Button
                {
                    Content = L("import.export.short"),
                    Style = (Style)Application.Current.Resources["AccentButtonStyle"],
                };
                exportBtn.Click += async (_, _) =>
                {
                    var out_ = await Pickers.SaveFile(W, L("import.problemsZip"), ("ZIP", ".zip"));
                    if (out_ == null) return;
                    exportBtn.IsEnabled = false;
                    try { await TlCore.Run(() => TlCore.ExportImportIssues(file, out_)); Dialogs.Toast(W, L("export.done")); }
                    catch (Exception e) { Dialogs.Toast(W, e.Message); }
                    finally { exportBtn.IsEnabled = true; }
                };
                Card(L("import.export"), null, "\uEDE1", exportBtn);
            }
            // the library's copies of the duplicates, on a page of their own (records from before
            // duplicates named their media have only the list)
            if (report.Issues.Any(i => i.Category == "duplicate" && i.MediaId != null))
                Nav(L("import.dups.view"), L("format.nameDetail", Category("duplicate"), report.Issues.Count(i => i.Category == "duplicate")), "\uE8B9", () => new ImportDuplicatesSettings(file), "importDuplicates");

            var groups = report.Issues
                .GroupBy(i => i.Category)
                .OrderBy(g => ImportSummary.CategoryRank(g.Key))
                .ToList();
            foreach (var g in groups)
            {
                var items = g.ToList();
                var populated = false;
                var ex = new SettingsExpander { Header = L("format.nameDetail", Category(g.Key), items.Count) };
                void Populate()
                {
                    if (populated) return;
                    populated = true;
                    // (a List<object> set as Items: in the AOT build a List<SettingsCard> as ItemsSource
                    // is not seen as a list, and the section opened empty)
                    var cards = new List<object>(items.Count);
                    foreach (var i in items)
                        cards.Add(new SettingsCard { Header = new TextBlock { Text = i.Path, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true }, Description = i.Reason + (i.SameAs == null ? "" : L("import.matches") + i.SameAs) });
                    ex.Items = cards;
                }
                ex.Expanded += (_, _) => Populate();
                if (groups.Count == 1 && items.Count <= 50)
                {
                    Populate();
                    ex.IsExpanded = true;
                }
                Add(ex);
            }
        }
        // (what deleting loses is the export: said only where there is something to export)
        Action(L("import.delete"), hasExportable ? L("import.delete.footer") : null, "\uE74D", async () =>
        {
            if (await ImportRecordsSettings.Delete([file], L("mac.importHistory.this"))) Host?.Pop();
        }, danger: true);
    }
}

/// An import record's duplicates: the library's media with the same content as each file, as tiles
/// of their own (not 浏览), the imported file's name under each; a tile opens that one media in the
/// app's viewer (alone: no turning to the others).
public sealed partial class ImportDuplicatesSettings(string file) : SettingsSubpage
{
    public override string Title => ImportSummary.Category("duplicate");

    readonly CancellationTokenSource _alive = new();
    public override void Closed() => _alive.Cancel();

    bool _reading, _opening;

    public override void Build() { if (!_reading) _ = Read(); }

    async Task Read()
    {
        _reading = true;
        Clear();
        ImportRecordsSettings.ShowLoading(this);
        try
        {
            var list = await TlCore.Run(() => TlCore.ImportDuplicates(file));
            if (!_alive.IsCancellationRequested) Show(list);
        }
        catch (Exception e)
        {
            if (_alive.IsCancellationRequested) return;
            Clear();
            Add(new InfoBar { Severity = InfoBarSeverity.Error, IsOpen = true, IsClosable = false, Title = L("import.history.loadError"), Message = e.Message, Margin = new Thickness(0, 0, 0, 8) });
            var retry = new Button { Content = L("models.retry") };
            retry.Click += (_, _) => Build();
            Add(retry);
        }
        finally { _reading = false; }
    }

    void Show(List<ImportDuplicate> list)
    {
        Clear();
        Add(new InfoBar
        {
            Severity = InfoBarSeverity.Informational,
            IsOpen = true,
            IsClosable = false,
            Message = L("import.dups.footer"),
            Margin = new Thickness(0, 0, 0, 8),
        });
        var grid = new VariableSizedWrapGrid { Orientation = Orientation.Horizontal, ItemWidth = 152, ItemHeight = 196, Margin = new Thickness(0, 4, 0, 0) };
        for (var i = 0; i < list.Count; i++) grid.Children.Add(Tile(list[i], i));
        Add(grid);
    }

    UIElement Tile(ImportDuplicate d, int index)
    {
        var image = new Image { Stretch = Stretch.UniformToFill };
        UIElement mediaContent;
        if (d.Item == null)
        {
            mediaContent = new FontIcon { Glyph = "\uE7BA", FontSize = 24, Foreground = (Brush)Application.Current.Resources["TextFillColorSecondaryBrush"] };
        }
        else if (d.Item.Kind == MediaKind.Video)
        {
            var box = new Grid();
            box.Children.Add(image);
            box.Children.Add(new Border
            {
                HorizontalAlignment = HorizontalAlignment.Left,
                VerticalAlignment = VerticalAlignment.Bottom,
                Margin = new Thickness(6),
                Padding = new Thickness(5),
                CornerRadius = new CornerRadius(99),
                Background = new SolidColorBrush(Windows.UI.Color.FromArgb(150, 0, 0, 0)),
                Child = new FontIcon { Glyph = "\uE768", FontSize = 11, Foreground = new SolidColorBrush(Microsoft.UI.Colors.White) },
            });
            mediaContent = box;
        }
        else
        {
            mediaContent = image;
        }
        var frame = new Border
        {
            Width = 140, Height = 140, CornerRadius = new CornerRadius(8),
            Background = (Brush)Application.Current.Resources["CardBackgroundFillColorDefaultBrush"],
            BorderBrush = (Brush)Application.Current.Resources["CardStrokeColorDefaultBrush"],
            BorderThickness = new Thickness(1),
            Child = mediaContent,
        };
        var fileName = ImportRecordsSettings.SourceDisplay(d.Path);
        var name = new TextBlock { Text = fileName, TextTrimming = TextTrimming.CharacterEllipsis, Style = (Style)Application.Current.Resources["CaptionTextBlockStyle"], Margin = new Thickness(0, 6, 0, 0) };
        var stack = new StackPanel { Width = 140 };
        stack.Children.Add(frame);
        stack.Children.Add(name);
        if (d.Item == null)
            stack.Children.Add(new TextBlock { Text = L("import.dups.gone"), Style = (Style)Application.Current.Resources["CaptionTextBlockStyle"], Foreground = (Brush)Application.Current.Resources["TextFillColorSecondaryBrush"] });
        ToolTipService.SetToolTip(stack, d.Path);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(stack, fileName);
        if (d.Item is not { } item)
        {
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetAutomationId(stack, "dup-" + index);
            return stack;
        }
        _ = Load(image, item);
        var button = new Button { Content = stack, Padding = new Thickness(0), Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent), BorderThickness = new Thickness(0) };
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetAutomationId(button, "dup-" + index);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(button, fileName);
        button.Click += (_, _) => _ = Open(item.MediaId);
        return button;
    }

    async Task Load(Image image, FeedItem item)
    {
        try
        {
            var src = await Thumbnails.Tile(item.MediaId, item.Path, item.Kind == MediaKind.Video, 280, _alive.Token);
            if (src != null && !_alive.IsCancellationRequested) image.Source = src;
        }
        catch { }
    }

    /// That media alone in the viewer. Read again first: it may have been favorited or deleted in
    /// the viewer since the tiles were made.
    async Task Open(string mediaId)
    {
        if (_opening || Viewer.IsOpen) return;
        _opening = true;
        try
        {
            var list = await TlCore.Run(() => TlCore.ImportDuplicates(file));
            if (_alive.IsCancellationRequested || Viewer.IsOpen) return;
            if (list.FirstOrDefault(d => d.MediaId == mediaId)?.Item is { } item)
                Viewer.Open([item], 0, new ViewerOpenOptions { Instant = true });
            else Build();
        }
        catch (Exception e) { Dialogs.Toast(W, e.Message); }
        finally { _opening = false; }
    }
}

/// The import alert's text, as the Mac app's: what was read, what the library gained (merged posts
/// and media it had already do not count), each kind of problem, the folder, and a backup's extras.
public static class ImportSummary
{
    static readonly string[] Order = ["not_media", "unsupported", "unreadable", "ignored_location", "unsafe_path", "duplicate", "in_bin", "post_not_imported", "post_hidden", "post_merged", "post_text_truncated"];

    public static int CategoryRank(string c) => Array.IndexOf(Order, c) is var i and >= 0 ? i : Order.Length;

    public static string Category(string c) => Order.Contains(c) ? L("import.cat." + c) : L("sidebar.other");

    public static string Summary(this ImportReport r)
    {
        var t = L("import.summary.read", r.Entries, r.Sidecars, r.SystemFiles);
        t += L("import.summary.added", r.Posts - r.MergedPosts - r.PostsWithoutMedia, r.NewMedia);
        foreach (var g in r.Issues.GroupBy(i => i.Category).OrderBy(g => CategoryRank(g.Key)))
            t += L("import.summary.issue", Category(g.Key), g.Count());
        if (r.Folder != null) t += L("import.summary.folder", r.Folder, r.FolderAdded);
        if (r.ToBin > 0) t += L("import.summary.toBin", r.ToBin);
        if (r.RenamesRestored + r.FoldersRestored > 0) t += L("import.summary.restored", r.RenamesRestored, r.FoldersRestored);
        t += r.Issues.Count == 0 ? L("import.summary.allOK") : L("import.summary.canView");
        return t;
    }
}
