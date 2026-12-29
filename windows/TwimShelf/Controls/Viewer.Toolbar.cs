// The buttons, bars, caption and post panel around the media.
using System.Diagnostics;
using System.Globalization;
using System.Numerics;
using Microsoft.UI;
using Microsoft.UI.Composition;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Input;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Hosting;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using TwimShelf.Controls.ViewerEngine;
using TwimShelf.Core;
using TwimShelf.Models;
using TwimShelf.Services;
using Windows.Foundation;
using Windows.Media.Playback;
using static TwimShelf.Services.Strings;
using VirtualKey = Windows.System.VirtualKey;
using VirtualKeyModifiers = Windows.System.VirtualKeyModifiers;

namespace TwimShelf.Controls;

public sealed partial class Viewer
{
    // ---- Chrome & Controls Sync ----

    static AcrylicBrush DarkAcrylic(byte shade = 0x20, double opacity = 0.68, double luminosity = 0.74) => new()
    {
        TintColor = Windows.UI.Color.FromArgb(0xFF, shade, shade, shade),
        TintOpacity = opacity,
        TintLuminosityOpacity = luminosity,
        FallbackColor = Windows.UI.Color.FromArgb(0xE0, shade, shade, shade),
    };

    void ApplyTheme()
    {
        _backdrop.Background = new SolidColorBrush(Colors.Black);
        var ink = new SolidColorBrush(Colors.White);
        _photoCard.Background = DarkAcrylic();
        _photoCard.BorderBrush = new SolidColorBrush(Windows.UI.Color.FromArgb(0x28, 255, 255, 255));
        ((FontIcon)_photoShare.Content).Foreground = ink;
        SyncFavoriteButtons();
        StyleNavButton(_prev);
        StyleNavButton(_next);
        _caption.ApplyTheme();
    }

    static void StyleNavButton(Button b)
    {
        ((FontIcon)b.Content).Foreground = new SolidColorBrush(Colors.White);
        var idle = DarkAcrylic(0x20, 0.66, 0.72);
        var hover = DarkAcrylic(0x32, 0.74, 0.78);
        var press = DarkAcrylic(0x18, 0.78, 0.82);
        var stroke = new SolidColorBrush(Windows.UI.Color.FromArgb(0x28, 255, 255, 255));
        var strokeHover = new SolidColorBrush(Windows.UI.Color.FromArgb(0x3C, 255, 255, 255));
        b.Background = idle;
        b.BorderBrush = stroke;
        b.Resources["ButtonBackgroundPointerOver"] = hover;
        b.Resources["ButtonBackgroundPressed"] = press;
        b.Resources["ButtonBorderBrushPointerOver"] = strokeHover;
        b.Resources["ButtonBorderBrushPressed"] = stroke;
    }

    void OnScrubPointerPressed(object sender, PointerRoutedEventArgs e)
    {
        _scrubbing = true;
        _scrubHit.CapturePointer(e.Pointer);
        ScrubAt(e.GetCurrentPoint(_scrubHit).Position.X);
        e.Handled = true;
    }

    void OnScrubPointerMoved(object sender, PointerRoutedEventArgs e)
    {
        if (!_scrubbing) return;
        ScrubAt(e.GetCurrentPoint(_scrubHit).Position.X);
        e.Handled = true;
    }

    void OnScrubPointerReleased(object sender, PointerRoutedEventArgs e)
    {
        if (!_scrubbing) return;
        ScrubAt(e.GetCurrentPoint(_scrubHit).Position.X);
        _scrubbing = false;
        _scrubHit.ReleasePointerCapture(e.Pointer);
        UpdateScrubVisuals();
        e.Handled = true;
    }

    void ScrubAt(double x)
    {
        var w = _scrubHit.ActualWidth;
        if (w <= 0) return;
        _scrubFraction = Math.Clamp(x / w, 0, 1);
        UpdateScrubVisuals();
        if (ActiveVideo is { } vp)
        {
            vp.SeekToFraction(_scrubFraction);
            WakeVideoChrome();
        }
    }

    void UpdateScrubVisuals()
    {
        var w = _scrubHit.ActualWidth;
        var trackH = _scrubbing ? 11.0 : (_scrubHover ? 4.5 : 2.5);
        var radius = _scrubbing ? new CornerRadius(trackH / 2) : new CornerRadius(0);
        _scrubTrack.Height = trackH;
        _scrubTrack.CornerRadius = radius;
        _scrubFill.Height = trackH;
        _scrubFill.CornerRadius = radius;
        var fillW = Math.Max(0, Math.Min(w, w * _scrubFraction));
        _scrubFill.Width = fillW;
        _videoRow.Opacity = _scrubbing ? 0.25 : 1.0;
        _caption.Opacity = _scrubbing ? 0.0 : 1.0;
        _scrubTimeText.Visibility = _scrubbing ? Visibility.Visible : Visibility.Collapsed;
        if (_scrubbing) _scrubTimeText.Text = _timeText.Text;
    }

    string? _heldMediaId;
    void HoldMedia(string? id)
    {
        if (_heldMediaId == id) return;
        if (_heldMediaId != null) { try { TlCore.MediaHold(_heldMediaId, false); } catch { } }
        _heldMediaId = id;
        if (id != null)
        {
            try { TlCore.MediaHold(id, true); TlCore.MediaUsed(id); } catch { }
        }
    }

    void UpdateChrome()
    {
        // a video whose original is not here yet is the player too, over its preview
        var item = Current;
        HoldMedia(item.MediaId);
        var multi = _items.Count > 1;
        var portrait = IsPortraitLayout;
        _prev.Visibility = multi && _index > 0 ? Visibility.Visible : Visibility.Collapsed;
        _next.Visibility = multi && _index < _items.Count - 1 ? Visibility.Visible : Visibility.Collapsed;

        // the dots: below the media beside the panel; above the caption's text otherwise
        var dots = Dots();
        var panelShown = _panel.Visibility == Visibility.Visible;
        _dotsHost.Child = panelShown ? dots : null;
        _dotsHost.Margin = new Thickness(0, 0, 0, item.IsVideo || portrait ? 70 : 32);
        _caption.SetItem(panelShown ? null : item, panelShown ? null : dots);
        if (panelShown) _panel.Child = PostPanel(item);
        _videoDock.Visibility = item.IsVideo ? Visibility.Visible : Visibility.Collapsed;
        _photoCard.Visibility = !item.IsVideo && !portrait ? Visibility.Visible : Visibility.Collapsed;
        _photoDock.Visibility = !item.IsVideo && portrait ? Visibility.Visible : Visibility.Collapsed;
        _caption.Margin = item.IsVideo || portrait
            ? new Thickness(0, 0, 0, 52)
            : new Thickness(0);
        _caption.SetInsets(20, item.IsVideo || portrait ? 20 : (_options.Place == Place.Trash ? 128 : 168), item.IsVideo || portrait ? 12 : 20);

        SyncFavoriteButtons();
        if (item.IsVideo) SyncVideoControls();
        if (_flight == null)
            ApplyTransitionVisual(CurrentRestFrame());
    }

    /// To another media of the post at once (the dots): no sliding.
    void JumpTo(int i)
    {
        if (_closing || i == _index || i < 0 || i >= _items.Count) return;
        FinishStripMotion();
        ActivePhoto?.ResetZoom();
        ActivePhoto?.Deactivate();
        ActiveVideo?.Deactivate(closing: false);
        _index = i;
        _stripOffset = 0;
        EnsurePages();
        ActivateCurrentPage(turnedTo: true);
        if (_sourceHidden) _options.ActiveMediaChanged?.Invoke(Current.MediaId);
        LayoutStrip();
        UpdateChrome();
    }

    /// Where the media is among its post's: a dot for each, the current one bright; a tap on a
    /// dot goes to that media. None for media alone (loose media, a post of one).
    StackPanel? Dots()
    {
        var cur = Current;
        if (string.IsNullOrEmpty(cur.PostId) || cur.IsLoose()) return null;
        int lo = _index, hi = _index;
        while (lo > 0 && _items[lo - 1].PostId == cur.PostId) lo--;
        while (hi < _items.Count - 1 && _items[hi + 1].PostId == cur.PostId) hi++;
        if (hi == lo) return null;
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 1 };
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(row, $"{_index - lo + 1} / {hi - lo + 1}");
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetAutomationId(row, "photoCounter");
        for (var i = lo; i <= hi; i++)
        {
            var target = i;
            var dot = new Microsoft.UI.Xaml.Shapes.Ellipse
            {
                Width = 7, Height = 7,
                Fill = new SolidColorBrush(i == _index ? Colors.White : Windows.UI.Color.FromArgb(0x66, 255, 255, 255)),
            };
            var hit = new Border { Padding = new Thickness(3, 6, 3, 6), Background = new SolidColorBrush(Colors.Transparent), Child = dot };
            hit.Tapped += (_, e) => { e.Handled = true; JumpTo(target); };
            row.Children.Add(hit);
        }
        return row;
    }

    /// The post's panel shows when the viewer was opened from Browse and the window is wide
    /// enough beside the media; it is drawn in the app's own light or dark.
    void SyncPanel(double width)
    {
        var shown = _options.FromBrowse && width >= PanelMinWindow;
        var vis = shown ? Visibility.Visible : Visibility.Collapsed;
        if (_panel.Visibility == vis) return;
        _panel.Visibility = vis;
        if (IsLoaded) UpdateChrome();
    }

    bool AppDark => MainWindow.Current?.Content is FrameworkElement root ? root.ActualTheme == ElementTheme.Dark : true;

    /// The post beside the media, as X on the web: the author, all of the text (selectable), the
    /// link; its tags stand at the bottom, with half the panel at most.
    FrameworkElement PostPanel(FeedItem item)
    {
        var dark = AppDark;
        _panel.RequestedTheme = dark ? ElementTheme.Dark : ElementTheme.Light;
        _panel.Background = new SolidColorBrush(dark ? Windows.UI.Color.FromArgb(255, 0x20, 0x20, 0x20) : Colors.White);
        _panel.BorderBrush = new SolidColorBrush(dark ? Windows.UI.Color.FromArgb(0x33, 255, 255, 255) : Windows.UI.Color.FromArgb(0x1F, 0, 0, 0));
        var fg = new SolidColorBrush(dark ? Colors.White : Colors.Black);
        var fg2 = new SolidColorBrush(dark ? Windows.UI.Color.FromArgb(0xB3, 255, 255, 255) : Windows.UI.Color.FromArgb(0x99, 0, 0, 0));
        // the sizes of X's post on the web (a 15 px name and handle, 17 px text)
        var stack = new StackPanel { Spacing = 14, Padding = new Thickness(20) };
        if (!string.IsNullOrEmpty(item.AuthorName) || !string.IsNullOrEmpty(item.ScreenName))
        {
            var author = new StackPanel { Spacing = 2 };
            if (!string.IsNullOrEmpty(item.AuthorName)) author.Children.Add(new TextBlock { Text = item.AuthorName, FontWeight = FontWeights.Bold, FontSize = 16, Foreground = fg, TextTrimming = TextTrimming.CharacterEllipsis });
            if (!string.IsNullOrEmpty(item.ScreenName)) author.Children.Add(new TextBlock { Text = "@" + item.ScreenName, FontSize = 15, Foreground = fg2, TextTrimming = TextTrimming.CharacterEllipsis });
            stack.Children.Add(author);
        }
        if (!string.IsNullOrEmpty(item.Text))
            stack.Children.Add(new TextBlock { Text = item.Text, FontSize = 17, LineHeight = 24, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true, Foreground = fg });
        if (!string.IsNullOrEmpty(item.Url) && Uri.TryCreate(item.Url, UriKind.Absolute, out var uri))
        {
            var link = new HyperlinkButton { Content = item.Url, NavigateUri = uri, Padding = new Thickness(0), FontSize = 15 };
            stack.Children.Add(link);
        }
        ScrollViewer Scroll(UIElement content) => new() { Content = content, VerticalScrollBarVisibility = ScrollBarVisibility.Auto, HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled };
        var page = new Grid();
        page.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        page.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        page.Children.Add(Scroll(stack));
        if (item.Tags is { Count: > 0 } tags)
        {
            var wrap = new WrapRow { Spacing = 8 };
            foreach (var t in tags)
            {
                var pill = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 5 };
                pill.Children.Add(new Microsoft.UI.Xaml.Shapes.Ellipse { Width = 7, Height = 7, Fill = new SolidColorBrush(TagStyle.Dot(t, dark)), VerticalAlignment = VerticalAlignment.Center });
                pill.Children.Add(new TextBlock { Text = t.Label, FontSize = 14, Foreground = fg, VerticalAlignment = VerticalAlignment.Center });
                var box = new Border { Child = pill, Padding = new Thickness(9, 4, 9, 5), CornerRadius = new CornerRadius(7), BorderThickness = new Thickness(1) };
                TagStyle.Box(box, dark);
                wrap.Children.Add(box);
            }
            // a line between the post and its tags (none when the tags are all there is)
            var foot = new StackPanel { Spacing = 14, Padding = new Thickness(20, 0, 20, 20) };
            if (stack.Children.Count > 0) foot.Children.Add(new Border { Height = 1, Background = _panel.BorderBrush });
            foot.Children.Add(wrap);
            var bottom = Scroll(foot);
            Grid.SetRow(bottom, 1);
            page.Children.Add(bottom);
            page.SizeChanged += (_, e) => bottom.MaxHeight = e.NewSize.Height / 2;
        }
        return page;
    }

    void SetUnderlayCovered(bool covered)
    {
        if (_underlayCovered == covered) return;
        _underlayCovered = covered;
        _options.UnderlayCoveredChanged?.Invoke(covered);
    }

    bool IsFavorite(FeedItem item) => _favoriteOverrides.TryGetValue(item.MediaId, out var v) ? v : item.Favorite;

    void SyncFavoriteButtons()
    {
        var show = _options.Place != Place.Trash;
        var vis = show ? Visibility.Visible : Visibility.Collapsed;
        var fav = IsFavorite(Current);
        var glyph = fav ? "\uE735" : "\uE734";
        var tip = fav ? L("common.unfavorite") : L("common.favorite");
        var brush = fav
            ? new SolidColorBrush(Windows.UI.Color.FromArgb(255, 245, 184, 0))
            : new SolidColorBrush(Colors.White);
        foreach (var b in new[] { _videoFavorite, _photoFavorite, _dockFavorite })
        {
            b.Visibility = vis;
            var icon = (FontIcon)b.Content;
            icon.Glyph = glyph;
            icon.Foreground = brush;
            ToolTipService.SetToolTip(b, tip);
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(b, tip);
        }
    }

    async void ToggleFavorite()
    {
        if (_options.Place == Place.Trash) return;
        var item = Current;
        var next = !IsFavorite(item);
        _favoriteOverrides[item.MediaId] = next;
        SyncFavoriteButtons();
        try
        {
            await TlCore.Run(() => TlCore.Action(next ? ActionKind.Favorite : ActionKind.Unfavorite, [item.MediaId]));
            _ = LibraryModel.Current.Refresh();
        }
        catch
        {
            _favoriteOverrides[item.MediaId] = !next;
            SyncFavoriteButtons();
        }
    }

    void SyncVideoControls()
    {
        if (ActiveVideo is not { } vp) return;
        var playing = vp.IsPlaying;
        ((FontIcon)_play.Content).Glyph = playing ? "\uE769" : "\uE768";
        var playTip = playing ? L("viewer.pause") : L("viewer.play");
        ToolTipService.SetToolTip(_play, playTip);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(_play, playTip);

        var muted = vp.IsMuted;
        ((FontIcon)_mute.Content).Glyph = muted ? "\uE74F" : "\uE767";
        ToolTipService.SetToolTip(_mute, muted ? L("audio.turnOn") : null);

        ((TextBlock)_speed.Content).Text = FormatSpeed(vp.Rate);

        var pos = vp.Position;
        var dur = vp.Duration;
        _timeText.Text = $"{ViewerVideoPage.FormatTime(pos)} / {ViewerVideoPage.FormatTime(dur)}";
        if (!_scrubbing)
        {
            _scrubFraction = dur.TotalMilliseconds > 0 ? Math.Clamp(pos.TotalMilliseconds / dur.TotalMilliseconds, 0, 1) : 0;
            UpdateScrubVisuals();
        }
    }

    void WakeVideoChrome()
    {
        if (_closing || !Current.IsVideo) return;
        if (_videoIdle)
        {
            _videoIdle = false;
            if (_flight == null) ApplyTransitionVisual(CurrentRestFrame());
        }
    }

    // ---- UI Builders ----

    static void ApplySubtleResources(Button b)
    {
        var hover = new SolidColorBrush(Windows.UI.Color.FromArgb(0x18, 255, 255, 255));
        var press = new SolidColorBrush(Windows.UI.Color.FromArgb(0x0E, 255, 255, 255));
        var none = new SolidColorBrush(Colors.Transparent);
        b.Resources["ButtonBackgroundPointerOver"] = hover;
        b.Resources["ButtonBackgroundPressed"] = press;
        b.Resources["ButtonBorderBrushPointerOver"] = none;
        b.Resources["ButtonBorderBrushPressed"] = none;
    }

    static Button AdaptiveIconButton(string glyph, string tip, Action click, string automationId)
    {
        var b = new Button
        {
            Content = new FontIcon { Glyph = glyph, FontSize = 15, VerticalAlignment = VerticalAlignment.Center, HorizontalAlignment = HorizontalAlignment.Center },
            Background = new SolidColorBrush(Colors.Transparent),
            BorderBrush = new SolidColorBrush(Colors.Transparent),
            BorderThickness = new Thickness(0),
            Width = 36,
            Height = 36,
            Padding = new Thickness(0),
            CornerRadius = new CornerRadius(6),
            VerticalAlignment = VerticalAlignment.Center,
            VerticalContentAlignment = VerticalAlignment.Center,
            HorizontalContentAlignment = HorizontalAlignment.Center,
        };
        ApplySubtleResources(b);
        ToolTipService.SetToolTip(b, tip);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(b, tip);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetAutomationId(b, automationId);
        b.Click += (_, _) => click();
        return b;
    }

    static Button IconButton(string glyph, string tip, Action click, string automationId)
    {
        var b = new Button
        {
            Content = new FontIcon { Glyph = glyph, FontSize = 16, Foreground = new SolidColorBrush(Colors.White), VerticalAlignment = VerticalAlignment.Center, HorizontalAlignment = HorizontalAlignment.Center },
            Background = new SolidColorBrush(Colors.Transparent),
            BorderBrush = new SolidColorBrush(Colors.Transparent),
            BorderThickness = new Thickness(0),
            Width = 36,
            Height = 36,
            Padding = new Thickness(0),
            CornerRadius = new CornerRadius(6),
            VerticalAlignment = VerticalAlignment.Center,
            VerticalContentAlignment = VerticalAlignment.Center,
            HorizontalContentAlignment = HorizontalAlignment.Center,
        };
        ApplySubtleResources(b);
        ToolTipService.SetToolTip(b, tip);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(b, tip);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetAutomationId(b, automationId);
        b.Click += (_, _) => click();
        return b;
    }

    static Button NavButton(string glyph, string tip, Action click, string automationId)
    {
        var b = new Button
        {
            Content = new FontIcon { Glyph = glyph, FontSize = 15, Foreground = new SolidColorBrush(Colors.White) },
            Background = new SolidColorBrush(Windows.UI.Color.FromArgb(0x66, 0x1C, 0x1C, 0x1C)),
            BorderBrush = new SolidColorBrush(Windows.UI.Color.FromArgb(0x14, 255, 255, 255)),
            BorderThickness = new Thickness(1),
            Width = 36,
            Height = 52,
            Padding = new Thickness(0),
            CornerRadius = new CornerRadius(8),
        };
        b.Resources["ButtonBackgroundPointerOver"] = new SolidColorBrush(Windows.UI.Color.FromArgb(0x99, 0x26, 0x26, 0x26));
        b.Resources["ButtonBackgroundPressed"] = new SolidColorBrush(Windows.UI.Color.FromArgb(0x7A, 0x18, 0x18, 0x18));
        b.Resources["ButtonBorderBrushPointerOver"] = new SolidColorBrush(Windows.UI.Color.FromArgb(0x24, 255, 255, 255));
        b.Resources["ButtonBorderBrushPressed"] = new SolidColorBrush(Windows.UI.Color.FromArgb(0x14, 255, 255, 255));
        ToolTipService.SetToolTip(b, tip);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(b, tip);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetAutomationId(b, automationId);
        b.Click += (_, _) => click();
        return b;
    }

    static TextBlock TimeText() => new()
    {
        Foreground = new SolidColorBrush(Colors.White),
        FontSize = 12,
        FontWeight = FontWeights.Medium,
        TextLineBounds = TextLineBounds.Tight,
        VerticalAlignment = VerticalAlignment.Center,
    };

    static string FormatSpeed(double r) =>
        (r == Math.Round(r) ? ((int)r).ToString(CultureInfo.InvariantCulture) : r.ToString(CultureInfo.InvariantCulture)) + "\u00D7"; // i18n-exempt

    MenuFlyout SpeedMenu()
    {
        var m = new MenuFlyout();
        foreach (var r in new[] { 0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 2.5, 3.0 })
        {
            var item = new RadioMenuFlyoutItem
            {
                Text = FormatSpeed(r),
                GroupName = "speed",
                IsChecked = Math.Abs(r - ViewerVideoPage.SavedRate) < 0.01,
            };
            item.Click += (_, _) =>
            {
                ActiveVideo?.SetRate(r);
                ViewerVideoPage.SavedRate = r;
                ((TextBlock)_speed.Content).Text = FormatSpeed(r);
                foreach (var o in m.Items)
                    if (o is RadioMenuFlyoutItem x) x.IsChecked = x.Text == FormatSpeed(r);
            };
            m.Items.Add(item);
        }
        return m;
    }
}
