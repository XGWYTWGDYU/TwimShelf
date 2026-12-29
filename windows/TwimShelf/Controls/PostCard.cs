// One card of 浏览: a post (or one media), its media to page through (arrows on hover, touchpad
// horizontal swipe, the counter at the top right; mouse wheels always scroll the feed vertically),
// the author, the whole text (selectable), the link, and the tags in one row with the + at its end
// — the other apps' card, drawn with Fluent controls.
// A video plays muted and looping while it is on screen; every video in view plays.
using Microsoft.UI.Text;
using Windows.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Documents;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using TwimShelf.Controls.ViewerEngine;
using TwimShelf.Core;
using TwimShelf.Models;
using TwimShelf.Search;
using TwimShelf.Services;
using Windows.Foundation;
using Windows.System;
using static TwimShelf.Services.Strings;

namespace TwimShelf.Controls;

public sealed partial class PostCard : UserControl
{
    public List<FeedItem> Media { get; private set; } = [];
    public int Page { get; private set; }
    public Action<FeedItem>? Open { get; set; }
    public Action<int>? PageChanged { get; set; }
    public CardMenuHost? Host { get; set; }
    public bool InView { get; private set; }
    public bool OnScreen { get; private set; }

    readonly Border _card;
    readonly Grid _mediaArea;
    readonly Image _image = new() { Stretch = Stretch.Uniform };
    readonly InlineVideo _video = new();
    readonly Button _prev, _next;
    readonly Border _counter;
    readonly Border _bad;
    readonly TextBlock _badText = new() { Foreground = new SolidColorBrush(Microsoft.UI.Colors.White), FontSize = 12, FontWeight = FontWeights.SemiBold };
    readonly TextBlock _counterText = new() { Foreground = new SolidColorBrush(Microsoft.UI.Colors.White), FontSize = 12, FontWeight = FontWeights.SemiBold };
    readonly TextBlock _author = new() { TextTrimming = TextTrimming.CharacterEllipsis, MaxLines = 1 };
    readonly RichTextBlock _text = new() { IsTextSelectionEnabled = true, TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 6, 0, 0) };
    readonly HyperlinkButton _link = new() { Padding = new Thickness(0), Margin = new Thickness(0, 4, 0, 0) };
    readonly StackPanel _tags = new() { Orientation = Orientation.Horizontal, Spacing = 6 };
    readonly TranslateTransform _tagShift = new();
    readonly Grid _tagClip;
    readonly Grid _tagRow;
    readonly CardSwipeFilter _swipe = new();
    bool _hovering;
    double _width;
    CancellationTokenSource? _loading;
    SearchMarks _marks = SearchMarks.None;

    public PostCard(double width)
    {
        _width = width;
        Width = width;
        _mediaArea = new Grid { Background = (Brush)Application.Current.Resources["ControlFillColorSecondaryBrush"] };
        _mediaArea.Children.Add(_image);
        _mediaArea.Children.Add(_video);
        _prev = Arrow("", HorizontalAlignment.Left, () => Turn(-1));
        _next = Arrow("", HorizontalAlignment.Right, () => Turn(1));
        _mediaArea.Children.Add(_prev);
        _mediaArea.Children.Add(_next);
        _counter = new Border
        {
            Child = _counterText,
            Background = new SolidColorBrush(Windows.UI.Color.FromArgb(0x8A, 0, 0, 0)),
            CornerRadius = new CornerRadius(12),
            Padding = new Thickness(8, 3, 8, 3),
            HorizontalAlignment = HorizontalAlignment.Right,
            VerticalAlignment = VerticalAlignment.Top,
            Margin = new Thickness(10),
            IsHitTestVisible = false,
        };
        _mediaArea.Children.Add(_counter);
        _bad = new Border
        {
            Child = _badText,
            Background = new SolidColorBrush(Windows.UI.Color.FromArgb(0xD9, 0xC4, 0x2B, 0x1C)),
            CornerRadius = new CornerRadius(6),
            Padding = new Thickness(7, 3, 7, 3),
            HorizontalAlignment = HorizontalAlignment.Left,
            VerticalAlignment = VerticalAlignment.Bottom,
            Margin = new Thickness(10),
            Visibility = Visibility.Collapsed,
            IsHitTestVisible = false,
        };
        _mediaArea.Children.Add(_bad);
        _mediaArea.PointerEntered += (_, _) => { _hovering = true; ShowArrows(true); };
        _mediaArea.PointerExited += (_, _) => { _hovering = false; ShowArrows(false); };
        // a tap on the media opens the viewer; one on the page arrows only turns the page
        _mediaArea.Tapped += (_, e) => { if (!InsideButton(e.OriginalSource as DependencyObject)) Open?.Invoke(Media[Page]); };
        _mediaArea.PointerWheelChanged += OnWheel;
        _link.Click += (_, _) =>
        {
            if (Media.Count > 0 && Uri.TryCreate(Media[0].Url, UriKind.Absolute, out var u) && u.Scheme is "http" or "https") _ = Windows.System.Launcher.LaunchUriAsync(u);
        };

        var add = new Button
        {
            Content = new FontIcon { Glyph = "", FontSize = 12 },
            Width = 28, Height = 28, Padding = new Thickness(0),
            // the same box as the tags beside it (TagStyle.Box)
            CornerRadius = new CornerRadius(8),
            BorderThickness = new Thickness(1),
            VerticalAlignment = VerticalAlignment.Center,
        };
        add.ActualThemeChanged += (_, _) => TagStyle.Box(add, add.ActualTheme == ElementTheme.Dark);
        add.Loaded += (_, _) => TagStyle.Box(add, add.ActualTheme == ElementTheme.Dark);
        ToolTipService.SetToolTip(add, L("card.addTag"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(add, L("card.addTag"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetAutomationId(add, "addTag");
        add.Click += (_, _) => _ = TagPicker.Show(Media[Page], false);
        _tagRow = new Grid { Margin = new Thickness(0, 10, 0, 0), ColumnDefinitions = { new ColumnDefinition(), new ColumnDefinition { Width = GridLength.Auto } } };
        // Clipped host instead of a nested horizontal ScrollViewer: a WinUI horizontal-only
        // ScrollViewer traps vertical mouse wheel scrolling instead of letting the Browse feed scroll.
        _tags.RenderTransform = _tagShift;
        var tagHost = new Canvas { Height = 28 };
        tagHost.Children.Add(_tags);
        _tagClip = new Grid
        {
            Height = 28,
            Margin = new Thickness(0, 0, 6, 0),
            Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent),
            Children = { tagHost },
        };
        _tagClip.SizeChanged += (_, _) =>
        {
            _tagClip.Clip = new RectangleGeometry { Rect = new Rect(0, 0, _tagClip.ActualWidth, _tagClip.ActualHeight) };
            ClampTagScroll();
        };
        _tagClip.PointerWheelChanged += OnTagWheel;
        _tagRow.Children.Add(_tagClip);
        Grid.SetColumn(add, 1);
        _tagRow.Children.Add(add);

        var caption = new StackPanel { Padding = new Thickness(14, 12, 14, 12), Children = { _author, _text, _link, _tagRow } };
        _glass = Glass(caption);
        Grid.SetRow(_glass, 1);
        _card = new Border
        {
            CornerRadius = new CornerRadius(8),
            Background = (Brush)Application.Current.Resources["CardBackgroundFillColorDefaultBrush"],
            BorderBrush = (Brush)Application.Current.Resources["CardStrokeColorDefaultBrush"],
            BorderThickness = new Thickness(1),
            Child = new Grid { RowDefinitions = { new RowDefinition { Height = GridLength.Auto }, new RowDefinition { Height = GridLength.Auto } }, Children = { _mediaArea, _glass } },
        };
        Content = _card;
        ActualThemeChanged += (_, _) => Tint();
        RightTapped += (_, e) =>
        {
            if (Media.Count == 0) return;
            var item = Media[Page];
            var menu = Host != null ? CardMenu.Build(item, Host) : MediaActions.Menu(item);
            menu.ShowAt(this, e.GetPosition(this));
            e.Handled = true;
        };
    }

    // ---- the caption's pane ------------------------------------------------------------------
    // As on the Mac card, the caption sits on a pane of its own with round top corners right under
    // the media, a light rim along its upper edge.
    public const double GlassRadius = 18;
    readonly Grid _glass;
    readonly Border _tint = new() { IsHitTestVisible = false };
    readonly Border _rim = new() { Height = 1, VerticalAlignment = VerticalAlignment.Top, IsHitTestVisible = false, Margin = new Thickness(GlassRadius * 0.6, 0, GlassRadius * 0.6, 0) };

    Grid Glass(UIElement content)
    {
        var g = new Grid { CornerRadius = new CornerRadius(GlassRadius, GlassRadius, 0, 0) };
        g.Children.Add(_tint);
        g.Children.Add(_rim);
        g.Children.Add(content);
        Tint();
        return g;
    }

    void Tint()
    {
        var dark = ActualTheme == ElementTheme.Dark;
        var c = dark ? Windows.UI.Color.FromArgb(255, 0x2B, 0x2B, 0x2B) : Windows.UI.Color.FromArgb(255, 0xFB, 0xFB, 0xFB);
        Windows.UI.Color A(double a) => Windows.UI.Color.FromArgb((byte)(a * 255), c.R, c.G, c.B);
        _tint.Background = new SolidColorBrush(A(0.96));
        var rim = Windows.UI.Color.FromArgb(255, 255, 255, 255);
        _rim.Background = new LinearGradientBrush
        {
            StartPoint = new Windows.Foundation.Point(0, 0),
            EndPoint = new Windows.Foundation.Point(1, 0),
            GradientStops =
            {
                new GradientStop { Color = Windows.UI.Color.FromArgb(0, 255, 255, 255), Offset = 0 },
                new GradientStop { Color = Windows.UI.Color.FromArgb((byte)(dark ? 70 : 150), rim.R, rim.G, rim.B), Offset = 0.5 },
                new GradientStop { Color = Windows.UI.Color.FromArgb(0, 255, 255, 255), Offset = 1 },
            },
        };
    }

    bool InsideButton(DependencyObject? d)
    {
        for (; d != null && d != _mediaArea; d = VisualTreeHelper.GetParent(d))
            if (d is Microsoft.UI.Xaml.Controls.Primitives.ButtonBase) return true;
        return false;
    }

    static Button Arrow(string glyph, HorizontalAlignment side, Action click)
    {
        var b = new Button
        {
            Content = new FontIcon { Glyph = glyph, FontSize = 14, Foreground = new SolidColorBrush(Microsoft.UI.Colors.White) },
            Width = 36, Height = 36, Padding = new Thickness(0),
            CornerRadius = new CornerRadius(18),
            Background = new SolidColorBrush(Windows.UI.Color.FromArgb(0x60, 0, 0, 0)),
            BorderThickness = new Thickness(0),
            HorizontalAlignment = side,
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(8),
            Visibility = Visibility.Collapsed,
        };
        var tip = L(side == HorizontalAlignment.Left ? "viewer.previous" : "viewer.next");
        ToolTipService.SetToolTip(b, tip);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(b, tip);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetAutomationId(b, side == HorizontalAlignment.Left ? "cardPrev" : "cardNext");
        b.Click += (_, _) => click();
        return b;
    }

    void ShowArrows(bool hover)
    {
        _prev.Visibility = hover && Page > 0 ? Visibility.Visible : Visibility.Collapsed;
        _next.Visibility = hover && Page < Media.Count - 1 ? Visibility.Visible : Visibility.Collapsed;
    }

    void OnWheel(object sender, PointerRoutedEventArgs e)
    {
        var p = e.GetCurrentPoint(_mediaArea).Properties;
        var delta = p.MouseWheelDelta;
        if (delta == 0) return;

        var nowMs = Environment.TickCount64;
        var ctrl = e.KeyModifiers.HasFlag(VirtualKeyModifiers.Control);
        var shift = e.KeyModifiers.HasFlag(VirtualKeyModifiers.Shift);
        var localMouseHWheel = p.IsHorizontalMouseWheel &&
                               TouchpadInputState.IsLocalPhysicalMouseWheel(InputSourceTracker.IsRemoteSession(), nowMs);
        var action = _swipe.OnWheel(p.IsHorizontalMouseWheel, delta, ctrl, shift, localMouseHWheel, Media.Count >= 2, nowMs);
        switch (action)
        {
            case CardWheelAction.TurnNext:
                Turn(1);
                e.Handled = true;
                break;
            case CardWheelAction.TurnPrev:
                Turn(-1);
                e.Handled = true;
                break;
            case CardWheelAction.Swallow:
                e.Handled = true;
                break;
        }
    }

    void OnTagWheel(object sender, PointerRoutedEventArgs e)
    {
        var p = e.GetCurrentPoint(_tagClip).Properties;
        if (!p.IsHorizontalMouseWheel || p.MouseWheelDelta == 0) return;
        if (e.KeyModifiers.HasFlag(VirtualKeyModifiers.Control) || e.KeyModifiers.HasFlag(VirtualKeyModifiers.Shift)) return;
        if (TouchpadInputState.IsLocalPhysicalMouseWheel(InputSourceTracker.IsRemoteSession(), Environment.TickCount64)) return;
        var maxShift = _tags.ActualWidth - _tagClip.ActualWidth;
        if (maxShift <= 0.5) return;
        _tagShift.X = Math.Clamp(_tagShift.X - p.MouseWheelDelta * ElectronWheelStream.PxPerWheelDelta, -maxShift, 0);
        e.Handled = true;
    }

    void ClampTagScroll()
    {
        var maxShift = Math.Max(0, _tags.ActualWidth - _tagClip.ActualWidth);
        _tagShift.X = Math.Clamp(_tagShift.X, -maxShift, 0);
    }

    /// Height of the card's media for a width: the media's own shape (4:5 until known), kept within reason.
    public static double MediaHeight(FeedItem i, double width) => width / i.CardAspectRatio;

    public void SetWidth(double width)
    {
        if (Math.Abs(width - _width) < 0.5) return;
        _width = width;
        Width = width;
        if (Media.Count > 0) _mediaArea.Height = MediaHeight(Media[Page], width);
    }

    public void Bind(List<FeedItem> media, int page, SearchMarks marks, bool highlighted)
    {
        if (Media.Count == 0 || media.Count == 0 || Media[0].MediaId != media[0].MediaId)
            _swipe.Reset();
        Media = media;
        Page = Math.Clamp(page, 0, media.Count - 1);
        _marks = marks;
        var first = media[0];
        var loose = first.IsLoose();
        // author line
        _author.Inlines.Clear();
        if (loose)
        {
            _author.Inlines.Add(new Run { Text = first.Album ? L("place.album") : L("place.loose"), FontWeight = FontWeights.SemiBold, Foreground = (Brush)Application.Current.Resources["AccentTextFillColorPrimaryBrush"] });
        }
        else
        {
            AddMarked(_author.Inlines, first.AuthorName ?? L("common.unknownAuthor"), marks.Author, FontWeights.SemiBold, null);
            if (first.ScreenName != null) AddMarked(_author.Inlines, "  @" + first.ScreenName, marks.Author, FontWeights.Normal, (Brush)Application.Current.Resources["TextFillColorSecondaryBrush"]);
        }
        // text
        _text.Blocks.Clear();
        var text = first.Text ?? "";
        _text.Visibility = text.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        if (text.Length > 0)
        {
            var p = new Paragraph();
            AddMarked(p.Inlines, text, marks.Text, FontWeights.Normal, null);
            _text.Blocks.Add(p);
        }
        _link.Visibility = first.Url != null ? Visibility.Visible : Visibility.Collapsed;
        _link.Content = new TextBlock { Text = first.Url ?? "", TextTrimming = TextTrimming.CharacterEllipsis, FontSize = 12 };
        _card.BorderBrush = highlighted ? (Brush)Application.Current.Resources["AccentFillColorDefaultBrush"] : (Brush)Application.Current.Resources["CardStrokeColorDefaultBrush"];
        _card.BorderThickness = new Thickness(highlighted ? 3 : 1);
        ShowPage();
    }

    void AddMarked(InlineCollection inlines, string text, IReadOnlyList<string> terms, FontWeight weight, Brush? color)
    {
        var ranges = terms.Count == 0 ? [] : SearchMarks.Ranges(terms, text);
        var at = 0;
        Run R(string s) { var r = new Run { Text = s, FontWeight = weight }; if (color != null) r.Foreground = color; return r; }
        foreach (var (start, end) in ranges)
        {
            if (start > at) inlines.Add(R(text[at..start]));
            // marked: a highlight span (Runs have no background of their own)
            var h = new Span { FontWeight = FontWeights.Bold, Foreground = (Brush)Application.Current.Resources["AccentTextFillColorPrimaryBrush"] };
            h.Inlines.Add(new Run { Text = text[start..end] });
            inlines.Add(h);
            at = end;
        }
        if (at < text.Length) inlines.Add(R(text[at..]));
    }

    void ShowPage()
    {
        var item = Media[Page];
        _mediaArea.Height = MediaHeight(item, _width);
        _counter.Visibility = Media.Count > 1 ? Visibility.Visible : Visibility.Collapsed;
        _counterText.Text = $"{Page + 1}/{Media.Count}";
        _bad.Visibility = item.Bad != null ? Visibility.Visible : Visibility.Collapsed;
        if (item.Bad != null) _badText.Text = BadText(item);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(_counter, _counterText.Text);
        ShowArrows(_hovering);
        // tags of the page shown
        _tagShift.X = 0;
        _tags.Children.Clear();
        if (item.Favorite) _tags.Children.Add(FavoriteChip(item));
        if (item.Recent) _tags.Children.Add(RecentChip());
        foreach (var t in item.Tags) _tags.Children.Add(Chip(t));
        var loose = Media[0].IsLoose();
        _tagRow.Visibility = item.Tags.Count > 0 || item.Favorite || item.Recent || !loose ? Visibility.Visible : Visibility.Collapsed;
        LoadMedia();
    }

    /// What is wrong with a media's file, as the other apps say it on the card.
    public static string BadText(FeedItem i) => i.Bad switch
    {
        "not_media" => L(i.IsVideo ? "bad.notVideo" : "bad.notPhoto"),
        "decode" => L("bad.decode"),
        "missing" => L("bad.missing"),
        _ => L("bad.damaged"),
    };

    /// "◷ 最近添加" on what was downloaded lately; a click shows only those.
    Border RecentChip()
    {
        var b = new Border
        {
            Child = new TextBlock
            {
                Text = L("card.recentPill"),
                FontSize = 13,
                Foreground = (Brush)Application.Current.Resources["AccentTextFillColorPrimaryBrush"],
                FontWeight = FontWeights.Medium,
                VerticalAlignment = VerticalAlignment.Center,
            },
            Height = 28,
            Padding = new Thickness(9, 0, 10, 0),
            CornerRadius = new CornerRadius(8),
            BorderThickness = new Thickness(1),
        };
        TagStyle.Box(b, ActualTheme == ElementTheme.Dark);
        ToolTipService.SetToolTip(b, L("card.recent.tip"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetAutomationId(b, "recentBadge");
        b.Tapped += (_, e) =>
        {
            e.Handled = true;
            LibraryModel.Current.ShowInBrowse(new FeedFilter { RecentOnly = true });
        };
        return b;
    }

    Border FavoriteChip(FeedItem item)
    {
        var dark = ActualTheme == ElementTheme.Dark;
        var text = (Brush)Application.Current.Resources["TextFillColorPrimaryBrush"];
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 5, VerticalAlignment = VerticalAlignment.Center };
        row.Children.Add(new FontIcon
        {
            Glyph = "\uE735",
            FontSize = 11,
            Foreground = new SolidColorBrush(Windows.UI.Color.FromArgb(255, 245, 184, 0)),
            VerticalAlignment = VerticalAlignment.Center,
        });
        row.Children.Add(new TextBlock
        {
            Text = L("card.favoritePill"),
            FontSize = 13,
            Foreground = text,
            FontWeight = FontWeights.Medium,
            VerticalAlignment = VerticalAlignment.Center,
        });
        var b = new Border
        {
            Child = row,
            Height = 28,
            Padding = new Thickness(9, 0, 10, 0),
            CornerRadius = new CornerRadius(8),
            BorderThickness = new Thickness(1),
        };
        TagStyle.Box(b, dark);
        b.Tapped += (_, e) =>
        {
            e.Handled = true;
            LibraryModel.Current.ShowInBrowse(new FeedFilter { FavoriteOnly = true });
        };
        b.RightTapped += (_, e) =>
        {
            e.Handled = true;
            var m = new MenuFlyout();
            m.Items.Add(FolderActions.Item(L("common.unfavorite"), "\uE8D9", () => _ = MediaActions.Run(ActionKind.Unfavorite, [item.MediaId], done: n => L("favorite.removed", n))));
            m.ShowAt(b, e.GetPosition(b));
        };
        return b;
    }

    /// A tag as the other apps show it (TagStyle): a neutral box with a hairline edge, a dot in the
    /// colour of where it comes from (blue mine, purple an AI's, green an AI's I approved).
    Border Chip(TagView t)
    {
        var dark = ActualTheme == ElementTheme.Dark;
        var text = (Brush)Application.Current.Resources["TextFillColorPrimaryBrush"];
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6, VerticalAlignment = VerticalAlignment.Center };
        row.Children.Add(new Microsoft.UI.Xaml.Shapes.Ellipse { Width = 7, Height = 7, Fill = new SolidColorBrush(TagStyle.Dot(t, dark)), VerticalAlignment = VerticalAlignment.Center });
        var label = new TextBlock { FontSize = 13, Foreground = text, FontWeight = FontWeights.Medium, VerticalAlignment = VerticalAlignment.Center };
        AddMarked(label.Inlines, t.Label, _marks.Tags, FontWeights.Medium, text);
        row.Children.Add(label);
        var b = new Border
        {
            Child = row,
            Height = 28,
            Padding = new Thickness(9, 0, 10, 0),
            CornerRadius = new CornerRadius(8),
            BorderThickness = new Thickness(1),
        };
        TagStyle.Box(b, dark);
        b.Tapped += (_, e) =>
        {
            e.Handled = true;
            LibraryModel.Current.ShowInBrowse(new FeedFilter { Labels = [t.Label] });
        };
        return b;
    }

    void Turn(int by)
    {
        var p = Math.Clamp(Page + by, 0, Media.Count - 1);
        if (p == Page) return;
        Page = p;
        ShowPage();
        PageChanged?.Invoke(p);
    }

    /// The file this card shows (or is loading): bound again to the same (a library change, new
    /// marks), it keeps its picture instead of going blank while it loads again, which made every
    /// card flash.
    (string Path, bool Here)? _shown;

    void LoadMedia()
    {
        var item = Media[Page];
        // the same file, unless its original has come back in place of its preview
        var now = (item.Path, Offload.OriginalHere(item));
        if (now == _shown) return;
        var cameBack = _shown is { } was && was.Path == item.Path;
        _shown = now;
        _loading?.Cancel();
        var cancel = _loading = new CancellationTokenSource();
        if (!cameBack) _image.Source = null;
        _video.Stop();
        // an offloaded video (its file is on other devices) shows its poster and does not play here
        _video.BindPath(Plays(item) ? item.Path : null, OnScreen);
        if (item.IsVideo)
        {
            _ = Poster(item, cancel.Token);
            UpdateVideo();
            return;
        }
        _ = Photo(item, cancel.Token);
    }

    /// A video that plays in the card: its file is here (an offloaded one shows its poster).
    static bool Plays(FeedItem item) => item.IsVideo && Offload.OriginalHere(item);

    async Task Photo(FeedItem item, CancellationToken cancel)
    {
        // an offloaded photo: the preview the core kept
        var source = Offload.OriginalHere(item) ? item.Path : await Task.Run(() => Offload.ShownPath(item)) ?? item.Path;
        if (cancel.IsCancellationRequested) return;
        var path = await Thumbnails.Displayable(source, 2048);
        if (cancel.IsCancellationRequested) return;
        var px = (int)Math.Clamp(_width * (XamlRoot?.RasterizationScale ?? 1), 256, 2048);
        try
        {
            var bmp = new BitmapImage { DecodePixelWidth = px, DecodePixelType = DecodePixelType.Physical };
            bmp.ImageFailed += (_, _) => Thumbnails.PhotoFailed(item);
            bmp.UriSource = new Uri(path);
            _image.Source = bmp;
        }
        catch { }
    }

    async Task Poster(FeedItem item, CancellationToken cancel)
    {
        if (!Offload.OriginalHere(item))
        {
            var shown = await Task.Run(() => Offload.ShownPath(item));
            if (!cancel.IsCancellationRequested && shown != null)
            {
                try { _image.Source = new BitmapImage { DecodePixelWidth = (int)Math.Min(1024, _width * 2), DecodePixelType = DecodePixelType.Physical, UriSource = new Uri(shown) }; } catch { }
            }
            return;
        }
        var src = await Thumbnails.VideoPoster(item.Path, (uint)Math.Min(1024, _width * 2), cancel).ConfigureAwait(true);
        if (!cancel.IsCancellationRequested && src != null) _image.Source = src;
    }

    /// Already-decoded card preview for instant Frame-0 display when opening the viewer.
    public ImageSource? CurrentPreviewImage => _image.Source;

    /// Hides or reveals the media content while the viewer zooms out of or back into this card.
    public void SetMediaHidden(bool hidden)
    {
        var op = hidden ? 0.0 : 1.0;
        _image.Opacity = op;
        _video.Opacity = op;
    }

    /// Turns this card to the page containing `mediaId` if it belongs to this post.
    public bool SetPageForMedia(string mediaId)
    {
        var idx = Media.FindIndex(m => m.MediaId == mediaId);
        if (idx < 0) return false;
        if (idx == Page) return true;
        Page = idx;
        ShowPage();
        PageChanged?.Invoke(idx);
        return true;
    }

    /// Fitted rect of the currently displayed media in `relativeTo` coordinates, or null if scrolled out of view.
    public Rect? ViewerSourceFrame(UIElement relativeTo, Rect visibleBoundsInRelative)
    {
        if (!IsLoaded || XamlRoot == null || Media.Count == 0 || _mediaArea.ActualWidth <= 0 || _mediaArea.ActualHeight <= 0)
            return null;
        try
        {
            var pt = _mediaArea.TransformToVisual(relativeTo).TransformPoint(new Point(0, 0));
            var area = new Rect(pt.X, pt.Y, _mediaArea.ActualWidth, _mediaArea.ActualHeight);
            var item = Media[Page];
            double w = item.Width, h = item.Height;
            if ((w <= 0 || h <= 0) && _image.Source is BitmapImage bi && bi.PixelWidth > 0 && bi.PixelHeight > 0)
            {
                w = bi.PixelWidth;
                h = bi.PixelHeight;
            }
            var frame = w > 0 && h > 0 ? ViewerMath.FitMedia(area, w, h) : ViewerMath.FitAspect(area, item.CardAspectRatio);
            var vis = ViewerMath.Intersect(frame, visibleBoundsInRelative);
            return vis.Width > 1 && vis.Height > 1 ? frame : null;
        }
        catch { return null; }
    }

    /// Updates visibility in the 3-state model matching native iOS InlineVideos:
    /// >= 50% plays, 0%..50% pauses in place on its current frame, 0% stops and parks.
    public void SetVisibility(bool inView, bool wantsPlay)
    {
        if (inView == InView && wantsPlay == OnScreen) return;
        InView = inView;
        OnScreen = wantsPlay;
        _video.SetCardOnScreen(inView);
        UpdateVideo();
    }

    /// The card is on screen (half or more) or left it: its video plays or stops.
    public void SetOnScreen(bool on) => SetVisibility(on, on);

    /// Its video plays, pauses in place, or stops for where the card is now.
    public void UpdateVideo()
    {
        if (Media.Count == 0) return;
        var item = Media[Page];
        _video.BindPath(Plays(item) ? item.Path : null, InView);
        if (Plays(item) && !Viewer.IsOpen)
        {
            if (OnScreen)
            {
                if (!InlineVideo.Held || _video.IsPlaying(item.Path)) _video.Play(item.Path);
            }
            else if (InView)
            {
                _video.PauseInPlace();
            }
            else
            {
                _video.Stop();
            }
        }
        else _video.Stop();
    }

    public void Recycle()
    {
        _loading?.Cancel();
        _shown = null;
        _swipe.Reset();
        _hovering = false;
        ShowArrows(false);
        _tagShift.X = 0;
        _image.Source = null;
        _video.Stop();
        _video.BindPath(null, false);
        SetMediaHidden(false);
        InView = false;
        OnScreen = false;
    }
}
