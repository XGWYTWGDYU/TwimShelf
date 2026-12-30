// The tags of the media on screen, open beside it: adding, approving, removing, and taking the last
// steps back.
using CommunityToolkit.WinUI.Controls;
using Microsoft.UI;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using TwimShelf.Core;
using TwimShelf.Models;
using static TwimShelf.Services.Strings;

namespace TwimShelf.Controls.ViewerEngine;

public sealed partial class ViewerTagsPanel : UserControl
{
    readonly FeedItem _item;
    readonly Func<Task> _changed;
    readonly CardMenuHost _host;
    readonly TextBox _field = new();
    readonly Segmented? _scopePicker;
    readonly StackPanel _list = new() { Spacing = 18, Padding = new Thickness(16, 12, 16, 16) };
    readonly ScrollViewer _scroll;
    readonly Border _undoBar;
    readonly TextBlock _undoText = new() { TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center };
    readonly Stack<(string Text, Action Undo)> _steps = new();
    IReadOnlyList<TagView> _tags;
    List<TagCount> _all = [];
    MediaScope _scope = new();
    bool _whole;

    public string MediaId => _item.MediaId;
    /// Something is being typed: its keys are not the viewer's.
    public bool Typing => _field.FocusState != FocusState.Unfocused;

    /// `changed`: this wrote something; read the media's tags again and give them to Show.
    public ViewerTagsPanel(FeedItem item, IReadOnlyList<TagView> tags, CardMenuHost host, Action close, Func<Task> changed)
    {
        _item = item;
        _tags = tags;
        _host = host;
        _changed = changed;
        AutomationProperties.SetAutomationId(this, "viewerTagsPanel");
        AutomationProperties.SetName(this, L("viewer.tags"));

        var head = new Grid { Padding = new Thickness(16, 0, 8, 0), Height = 44 };
        head.Children.Add(new TextBlock { Text = L("viewer.tags"), Style = (Style)Application.Current.Resources["BodyStrongTextBlockStyle"], VerticalAlignment = VerticalAlignment.Center });
        var x = Small("\uE711", L("viewer.tags.close"), "viewerTagsClose", close);
        x.HorizontalAlignment = HorizontalAlignment.Right;
        head.Children.Add(x);

        _field.PlaceholderText = L("card.addTag");
        AutomationProperties.SetName(_field, L("card.addTag"));
        AutomationProperties.SetAutomationId(_field, "viewerTagField");
        _field.IsSpellCheckEnabled = false;
        _field.TextChanged += (_, _) => Build();
        _field.KeyDown += (_, e) =>
        {
            if (e.Key != Windows.System.VirtualKey.Enter) return;
            e.Handled = true;
            Add(_field.Text);
        };
        var add = new StackPanel { Spacing = 10, Padding = new Thickness(16, 0, 16, 4), Children = { _field } };
        if (!item.IsLoose())
        {
            _scopePicker = new Segmented { HorizontalAlignment = HorizontalAlignment.Stretch, Visibility = Visibility.Collapsed };
            _scopePicker.Items.Add(new SegmentedItem { Content = L("tagPicker.thisMedia") });
            _scopePicker.Items.Add(new SegmentedItem { Content = L("tagPicker.wholePost", 1) });
            _scopePicker.SelectedIndex = 0;
            _scopePicker.SelectionChanged += (_, _) => { _whole = _scopePicker.SelectedIndex == 1; Build(); };
            add.Children.Add(_scopePicker);
        }

        _scroll = new ScrollViewer { Content = _list, HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        var undo = new HyperlinkButton { Content = L("common.undo"), Padding = new Thickness(8, 4, 8, 4) };
        AutomationProperties.SetAutomationId(undo, "viewerTagsUndo");
        undo.Click += (_, _) => TakeBack();
        Grid.SetColumn(undo, 1);
        _undoBar = new Border
        {
            Child = new Grid { ColumnDefinitions = { new ColumnDefinition(), new ColumnDefinition { Width = GridLength.Auto } }, Children = { _undoText, undo } },
            Padding = new Thickness(16, 6, 8, 6),
            BorderThickness = new Thickness(0, 1, 0, 0),
            BorderBrush = new SolidColorBrush(Windows.UI.Color.FromArgb(0x1F, 255, 255, 255)),
            Visibility = Visibility.Collapsed,
        };
        AutomationProperties.SetLiveSetting(_undoText, Microsoft.UI.Xaml.Automation.Peers.AutomationLiveSetting.Polite);

        var page = new Grid
        {
            // (the window's own buttons are above)
            Padding = new Thickness(0, 44, 0, 0),
            RowDefinitions = { new RowDefinition { Height = GridLength.Auto }, new RowDefinition { Height = GridLength.Auto }, new RowDefinition(), new RowDefinition { Height = GridLength.Auto } },
        };
        FrameworkElement[] rows = [head, add, _scroll, _undoBar];
        for (var i = 0; i < rows.Length; i++) { Grid.SetRow(rows[i], i); page.Children.Add(rows[i]); }
        Content = page;
        Build();
        _ = ReadLibrary();
    }

    /// The media's tags are these now.
    public void Show(IReadOnlyList<TagView> tags)
    {
        _tags = tags;
        Build();
        _ = ReadLibrary();
    }

    async Task ReadLibrary()
    {
        try { (_all, _scope) = await TlCore.Run(() => (TlCore.AllTags(), TlCore.PostScope(_item.PostId))); }
        catch { return; }
        if (_scopePicker != null)
        {
            _scopePicker.Visibility = _scope.Ids.Count > 1 ? Visibility.Visible : Visibility.Collapsed;
            if (_scopePicker.Items[1] is SegmentedItem whole) whole.Content = L("tagPicker.wholePost", _scope.Ids.Count);
        }
        if (Typed.Length > 0) Build();
    }

    string Typed => _field.Text.Trim().ToLowerInvariant();
    bool ForPost => _whole && _scope.Ids.Count > 1;
    List<string> Targets => ForPost ? _scope.Ids : [_item.MediaId];
    int Covered(string label) => Targets.Count(id => _scope.UserTags.GetValueOrDefault(id)?.Contains(label) == true);
    bool Everywhere(string label) => Covered(label) == Targets.Count;

    // ---- what it does ----

    async void Do(Action write, (string Text, Action Undo)? step = null)
    {
        try { await TlCore.Run(write); }
        catch (Exception e) { Diagnose(e); return; }
        if (step is { } s) _steps.Push(s);
        await Wrote();
    }

    async Task Wrote()
    {
        await _changed();
        _ = LibraryModel.Current.Refresh();
    }

    static void Diagnose(Exception e)
    {
        Services.Diagnostics.Log("viewer tags: " + e.Message);
        Dialogs.Toast(MainWindow.Current!, L("common.notDone"));
    }

    async void Add(string typed)
    {
        var label = typed.Trim().ToLowerInvariant();
        if (label.Length == 0) return;
        ActionReceipt receipt;
        try { receipt = await TlCore.Run(() => TlCore.Action(ActionKind.Tag, ForPost ? [] : [_item.MediaId], ForPost ? [_item.PostId] : [], null, label)); }
        catch (Exception e) { Services.Diagnostics.Log("viewer tags: " + e.Message); Dialogs.Toast(MainWindow.Current!, L("tagPicker.error")); return; }
        if (receipt.Changes.Count > 0) _steps.Push((L("tag.added", label), () => TlCore.Undo(receipt)));
        // ready for the next one
        _field.Text = "";
        _field.Focus(FocusState.Programmatic);
        await Wrote();
    }

    void Approve(List<TagView> tags) => Do(() => { foreach (var t in tags) TlCore.AddTag(t.Label, _item.MediaId); });

    void Remove(TagView t) => Do(() => TlCore.RemoveTag(t.Label, _item.MediaId),
        (L("tag.deleted", t.Label), () => CardMenu.PutBack(t, _item.MediaId)));

    void TakeBack()
    {
        if (_steps.TryPop(out var last)) Do(last.Undo);
    }

    // ---- how it looks ----

    void Build()
    {
        // a row that goes with the keyboard on it hands it to the list, not to whatever comes first
        var here = XamlRoot != null && FocusManager.GetFocusedElement(XamlRoot) is DependencyObject f && Within(f, _list);
        _list.Children.Clear();
        var q = Typed;
        if (q.Length > 0)
        {
            var offered = new StackPanel();
            if (_all.All(t => t.Label != q) && !Everywhere(q)) offered.Children.Add(Offer("\uE710", L("tagPicker.create", q), null, q, "viewerTagCreate"));
            foreach (var t in TagPicker.Suggest(_all, q, Everywhere).Take(8))
                offered.Children.Add(Offer(t.User > 0 ? "\uE8EC" : "", t.Label, ForPost ? L("tagPicker.tagged", Covered(t.Label), Targets.Count) : null, t.Label, "viewerTagSuggestion"));
            if (offered.Children.Count > 0) _list.Children.Add(offered);
        }
        var pending = _tags.Where(TagStyle.Suggested).ToList();
        var mine = _tags.Where(t => !TagStyle.Suggested(t)).ToList();
        if (pending.Count > 0) _list.Children.Add(Section(L("viewer.tags.pending"), pending, true));
        if (mine.Count > 0) _list.Children.Add(Section(L("viewer.tags.mine"), mine, false));
        if (_tags.Count == 0 && q.Length == 0)
            _list.Children.Add(new TextBlock { Text = L("viewer.tags.empty"), Foreground = Secondary, HorizontalAlignment = HorizontalAlignment.Center, Margin = new Thickness(0, 20, 0, 0) });
        _undoBar.Visibility = _steps.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        if (_steps.TryPeek(out var last)) _undoText.Text = last.Text;
        if (here) { _scroll.IsTabStop = true; _scroll.UseSystemFocusVisuals = false; _scroll.Focus(FocusState.Programmatic); }
    }

    static bool Within(DependencyObject? d, DependencyObject of)
    {
        for (; d != null; d = VisualTreeHelper.GetParent(d)) if (ReferenceEquals(d, of)) return true;
        return false;
    }

    static SolidColorBrush Secondary => new(Windows.UI.Color.FromArgb(0xB3, 255, 255, 255));
    static SolidColorBrush AccentText => new(Windows.UI.Color.FromArgb(255, 0x60, 0xB0, 0xFF));

    StackPanel Section(string title, List<TagView> tags, bool approving)
    {
        var s = new StackPanel();
        var name = new TextBlock { Text = title, FontSize = 12, FontWeight = FontWeights.SemiBold, Foreground = Secondary, TextWrapping = TextWrapping.Wrap, VerticalAlignment = VerticalAlignment.Center };
        AutomationProperties.SetHeadingLevel(name, Microsoft.UI.Xaml.Automation.Peers.AutomationHeadingLevel.Level2);
        var head = new Grid { MinHeight = 28, ColumnDefinitions = { new ColumnDefinition(), new ColumnDefinition { Width = GridLength.Auto } }, Children = { name } };
        if (approving)
        {
            var all = new HyperlinkButton { Content = new TextBlock { Text = L("viewer.tags.approveAll"), FontSize = 12, FontWeight = FontWeights.SemiBold }, Padding = new Thickness(6, 3, 6, 3), Margin = new Thickness(0, 0, -6, 0) };
            AutomationProperties.SetName(all, L("viewer.tags.approveAll"));
            AutomationProperties.SetAutomationId(all, "viewerTagsApproveAll");
            all.Click += (_, _) => Approve(tags);
            Grid.SetColumn(all, 1);
            head.Children.Add(all);
        }
        s.Children.Add(head);
        foreach (var t in tags) s.Children.Add(Row(t, approving));
        return s;
    }

    Grid Row(TagView t, bool approving)
    {
        var g = new Grid
        {
            MinHeight = 32,
            Background = new SolidColorBrush(Colors.Transparent),
            ColumnDefinitions = { new ColumnDefinition { Width = GridLength.Auto }, new ColumnDefinition(), new ColumnDefinition { Width = GridLength.Auto } },
        };
        g.Children.Add(new Microsoft.UI.Xaml.Shapes.Ellipse { Width = 7, Height = 7, Fill = new SolidColorBrush(TagStyle.Dot(t, true)), Margin = new Thickness(0, 0, 9, 0), VerticalAlignment = VerticalAlignment.Center });
        var label = new TextBlock { Text = t.Label, TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center };
        ToolTipService.SetToolTip(label, t.Label);
        Grid.SetColumn(label, 1);
        g.Children.Add(label);
        var buttons = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 0, -8, 0) };
        if (approving) buttons.Children.Add(Small("\uE73E", L("card.menu.approve"), "viewerTagApprove", () => Approve([t]), t.Label, new SolidColorBrush(Windows.UI.Color.FromArgb(255, 0x30, 0xD1, 0x58))));
        buttons.Children.Add(Small("\uE711", L("card.menu.deleteTag"), "viewerTagRemove", () => Remove(t), t.Label, Secondary));
        Grid.SetColumn(buttons, 2);
        g.Children.Add(buttons);
        g.RightTapped += (_, e) =>
        {
            e.Handled = true;
            var m = new MenuFlyout();
            foreach (var i in CardMenu.TagItems(_item, t, _host)) m.Items.Add(i);
            m.ShowAt(g, e.GetPosition(g));
        };
        return g;
    }

    static Button Small(string glyph, string tip, string id, Action click, string? label = null, Brush? ink = null)
    {
        var b = ViewerButtons.Icon(glyph, tip, click, id);
        b.Width = b.Height = 32;
        var icon = (FontIcon)b.Content;
        icon.FontSize = 12;
        if (ink != null) icon.Foreground = ink;
        if (label != null) AutomationProperties.SetName(b, L("format.labelValue", tip, label));
        return b;
    }

    /// `glyph` empty: the AI's sparkle.
    Button Offer(string glyph, string text, string? detail, string label, string id)
    {
        var icon = glyph.Length > 0 ? new FontIcon { Glyph = glyph, FontSize = 14, Foreground = AccentText } : (FrameworkElement)TagStyle.Icon(new TagView { Origin = 2 }, 14, AccentText);
        icon.Margin = new Thickness(0, 0, 10, 0);
        var name = new TextBlock { Text = text, TextTrimming = TextTrimming.CharacterEllipsis };
        Grid.SetColumn(name, 1);
        var g = new Grid { ColumnDefinitions = { new ColumnDefinition { Width = GridLength.Auto }, new ColumnDefinition(), new ColumnDefinition { Width = GridLength.Auto } }, Children = { icon, name } };
        if (detail != null)
        {
            var d = new TextBlock { Text = detail, FontSize = 12, Foreground = Secondary, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(8, 0, 0, 0) };
            Grid.SetColumn(d, 2);
            g.Children.Add(d);
        }
        var b = ViewerButtons.Icon("", text, () => Add(label), id);
        ToolTipService.SetToolTip(b, null);
        b.Content = g;
        b.Width = double.NaN;
        b.Height = 34;
        b.Padding = new Thickness(8, 0, 8, 0);
        b.Margin = new Thickness(-8, 0, -8, 0);
        b.HorizontalAlignment = HorizontalAlignment.Stretch;
        b.HorizontalContentAlignment = HorizontalAlignment.Stretch;
        return b;
    }
}
