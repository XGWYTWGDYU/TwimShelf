// The video's bar, floating at the bottom centre of the viewer as the system's player has it: play,
// the position, the time, the speed, the sound. While the position is dragged the bar grows, its
// buttons go, and it shows the exact time and what is left.
using System.Globalization;
using System.Numerics;
using Microsoft.UI;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Automation.Provider;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using static TwimShelf.Services.Strings;

namespace TwimShelf.Controls.ViewerEngine;

public sealed partial class ViewerVideoBar : UserControl
{
    public const double RestHeight = 48, DragHeight = 66;
    /// Narrower than this, the time is shown only while dragging.
    const double TimeMinWidth = 400;

    readonly Button _play, _speed, _mute;
    readonly VideoTrack _track = new();
    readonly TextBlock _time = Text(12);
    readonly TextBlock _exact = Text(13), _left = Text(13);
    readonly Grid _times;
    double _grow;

    public event Action? PlayPressed;
    public event Action? MutePressed;
    public event Action<double>? RatePicked;
    /// The position dragged (or set by a screen reader) to a part of the whole.
    public event Action<double>? Seek;

    public bool Scrubbing => _track.Dragging;

    public ViewerVideoBar()
    {
        RequestedTheme = ElementTheme.Dark;
        HorizontalAlignment = HorizontalAlignment.Center;
        VerticalAlignment = VerticalAlignment.Bottom;
        _play = ViewerButtons.Icon(PlayGlyphs.Play, L("viewer.play"), () => PlayPressed?.Invoke(), "videoPlay");
        _mute = ViewerButtons.Icon("\uE767", L("player.mute"), () => MutePressed?.Invoke(), "videoMute");
        _speed = ViewerButtons.Icon("", L("player.speed"), null, "videoSpeed");
        _speed.Content = new TextBlock { FontSize = 14, FontWeight = FontWeights.SemiBold, Foreground = new SolidColorBrush(Colors.White) };
        _speed.Width = double.NaN;
        _speed.MinWidth = 42;
        _speed.Padding = new Thickness(6, 0, 6, 0);
        _speed.Flyout = SpeedMenu();
        ShowRate(ViewerVideoPage.SavedRate);

        _track.Moved += f => { Seek?.Invoke(f); ShowTimes(); };
        _times = new Grid { VerticalAlignment = VerticalAlignment.Top, Margin = new Thickness(0, 11, 0, 0), Opacity = 0, IsHitTestVisible = false };
        _exact.HorizontalAlignment = HorizontalAlignment.Left;
        _left.HorizontalAlignment = HorizontalAlignment.Right;
        _times.Children.Add(_exact);
        _times.Children.Add(_left);
        var middle = new Grid { Margin = new Thickness(8, 0, 8, 0), Children = { _times, _track } };

        var row = new Grid { ColumnSpacing = 4, Padding = new Thickness(6, 0, 6, 0) };
        FrameworkElement[] parts = [_play, middle, _time, _speed, _mute];
        for (var i = 0; i < parts.Length; i++)
        {
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = parts[i] == middle ? new GridLength(1, GridUnitType.Star) : GridLength.Auto });
            Grid.SetColumn(parts[i], i);
            row.Children.Add(parts[i]);
        }
        Content = ViewerButtons.Plate(row);
        Height = RestHeight;
        PointerPressed += (_, e) => e.Handled = true;
        DoubleTapped += (_, e) => e.Handled = true;
        SizeChanged += (_, e) => _time.Visibility = e.NewSize.Width >= TimeMinWidth ? Visibility.Visible : Visibility.Collapsed;
    }

    static TextBlock Text(double size) => new()
    {
        FontSize = size,
        Foreground = new SolidColorBrush(Colors.White),
        VerticalAlignment = VerticalAlignment.Center,
        IsHitTestVisible = false,
    };

    public void Show(ViewerVideoPage video)
    {
        var playing = video.IsPlaying;
        ViewerButtons.Say(_play, playing ? PlayGlyphs.Pause : PlayGlyphs.Play, playing ? L("viewer.pause") : L("viewer.play"));
        ViewerButtons.Say(_mute, video.IsMuted ? "\uE74F" : "\uE767", video.IsMuted ? L("audio.turnOn") : L("player.mute"));
        ShowRate(video.Rate);
        _track.Seconds = video.Duration.TotalSeconds;
        if (!Scrubbing) _track.Fraction = _track.Seconds > 0 ? Math.Clamp(video.Position.TotalSeconds / _track.Seconds, 0, 1) : 0;
        _time.Text = $"{ViewerVideoPage.FormatTime(video.Position)} / {ViewerVideoPage.FormatTime(video.Duration)}";
        ShowTimes();
    }

    void ShowTimes()
    {
        var at = _track.Fraction * _track.Seconds;
        _exact.Text = ViewerRules.ExactTime(at);
        _left.Text = ViewerRules.TimeLeft(at, _track.Seconds);
    }

    /// One frame of growing or shrinking (the viewer's own frame loop).
    public void Tick(double dt, bool animated)
    {
        var to = Scrubbing ? 1.0 : 0.0;
        if (_grow == to) return;
        var step = animated ? dt / 0.14 : 1;
        _grow = to > _grow ? Math.Min(to, _grow + step) : Math.Max(to, _grow - step);
        var g = ViewerMath.EaseOutCubic(_grow);
        Height = RestHeight + (DragHeight - RestHeight) * g;
        _track.Margin = new Thickness(0, 22 * g, 0, 0);
        _times.Opacity = g;
        _play.Opacity = _speed.Opacity = _mute.Opacity = _time.Opacity = 1 - g;
    }

    void ShowRate(double r) => ((TextBlock)_speed.Content).Text = FormatSpeed(r);

    static string FormatSpeed(double r) => r.ToString("0.##", CultureInfo.InvariantCulture) + "\u00D7"; // i18n-exempt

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
            item.Click += (_, _) => { RatePicked?.Invoke(r); ShowRate(r); };
            m.Items.Add(item);
        }
        return m;
    }
}

/// The position in the video: pressed anywhere it goes there, and follows the pointer.
public sealed partial class VideoTrack : UserControl
{
    const double Thick = 6;
    readonly Grid _area = new() { Background = new SolidColorBrush(Colors.Transparent) };
    readonly Border _rail = new() { Height = Thick, CornerRadius = new CornerRadius(Thick / 2), VerticalAlignment = VerticalAlignment.Center, Background = new SolidColorBrush(Windows.UI.Color.FromArgb(0x47, 255, 255, 255)) };
    readonly Border _fill = new() { Height = Thick, CornerRadius = new CornerRadius(Thick / 2), VerticalAlignment = VerticalAlignment.Center, HorizontalAlignment = HorizontalAlignment.Left };
    readonly Border _thumb = new()
    {
        Width = 14, Height = 14, CornerRadius = new CornerRadius(7),
        HorizontalAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Center,
        Background = new SolidColorBrush(Colors.White), Opacity = 0,
    };
    double _fraction;

    public bool Dragging { get; private set; }
    public double Seconds { get; set; }
    public event Action<double>? Moved;

    public double Fraction
    {
        get => _fraction;
        set { _fraction = value; Draw(); }
    }

    public VideoTrack()
    {
        // the system's accent, as its own player fills the position
        _fill.Background = new SolidColorBrush(Accent());
        _area.Children.Add(_rail);
        _area.Children.Add(_fill);
        _area.Children.Add(_thumb);
        Content = _area;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        VerticalContentAlignment = VerticalAlignment.Stretch;
        AutomationProperties.SetName(this, L("viewer.position"));
        AutomationProperties.SetAutomationId(this, "videoPosition");
        _area.SizeChanged += (_, _) => Draw();
        _area.PointerEntered += (_, _) => _thumb.Opacity = 1;
        _area.PointerExited += (_, _) => { if (!Dragging) _thumb.Opacity = 0; };
        _area.PointerPressed += (_, e) =>
        {
            var p = e.GetCurrentPoint(_area);
            if (e.Pointer.PointerDeviceType == Microsoft.UI.Input.PointerDeviceType.Mouse && !p.Properties.IsLeftButtonPressed) return;
            Dragging = _area.CapturePointer(e.Pointer);
            _thumb.Opacity = 1;
            To(p.Position.X);
            e.Handled = true;
        };
        _area.PointerMoved += (_, e) => { if (Dragging) To(e.GetCurrentPoint(_area).Position.X); };
        _area.PointerReleased += (_, e) => { if (Dragging) { Dragging = false; _area.ReleasePointerCapture(e.Pointer); e.Handled = true; } };
        _area.PointerCaptureLost += (_, _) => { Dragging = false; _thumb.Opacity = 0; };
    }

    static Windows.UI.Color Accent()
    {
        try { return new Windows.UI.ViewManagement.UISettings().GetColorValue(Windows.UI.ViewManagement.UIColorType.AccentLight2); }
        catch { return Colors.White; }
    }

    void To(double x)
    {
        if (_area.ActualWidth <= 0) return;
        Set(Math.Clamp(x / _area.ActualWidth, 0, 1));
    }

    internal void Set(double fraction)
    {
        Fraction = fraction;
        Moved?.Invoke(fraction);
    }

    void Draw()
    {
        var w = _area.ActualWidth;
        _fill.Width = Math.Max(0, w * _fraction);
        _thumb.Margin = new Thickness(Math.Clamp(w * _fraction - 7, 0, Math.Max(0, w - 14)), 0, 0, 0);
    }

    protected override AutomationPeer OnCreateAutomationPeer() => new VideoTrackPeer(this);
}

/// A screen reader hears a slider, in seconds.
public sealed partial class VideoTrackPeer(VideoTrack track) : FrameworkElementAutomationPeer(track), IRangeValueProvider
{
    protected override AutomationControlType GetAutomationControlTypeCore() => AutomationControlType.Slider;
    protected override object? GetPatternCore(PatternInterface pattern) => pattern == PatternInterface.RangeValue ? this : base.GetPatternCore(pattern);
    public bool IsReadOnly => false;
    public double Minimum => 0;
    public double Maximum => track.Seconds;
    public double SmallChange => 5;
    public double LargeChange => 15;
    public double Value => track.Fraction * track.Seconds;
    public void SetValue(double value) { if (track.Seconds > 0) track.Set(Math.Clamp(value / track.Seconds, 0, 1)); }
}

/// The viewer's buttons over the media, and the plate they stand on.
static class ViewerButtons
{
    public static AcrylicBrush Acrylic(byte shade = 0x20, double opacity = 0.68, double luminosity = 0.74) => new()
    {
        TintColor = Windows.UI.Color.FromArgb(0xFF, shade, shade, shade),
        TintOpacity = opacity,
        TintLuminosityOpacity = luminosity,
        FallbackColor = Windows.UI.Color.FromArgb(0xE0, shade, shade, shade),
    };

    public static Border Plate(UIElement child) => new()
    {
        Child = child,
        Background = Acrylic(),
        BorderBrush = new SolidColorBrush(Windows.UI.Color.FromArgb(0x28, 255, 255, 255)),
        BorderThickness = new Thickness(1),
        CornerRadius = new CornerRadius(8),
        Shadow = new ThemeShadow(),
        Translation = new Vector3(0, 0, 24),
    };

    public static Button Icon(string glyph, string tip, Action? click, string automationId)
    {
        var none = new SolidColorBrush(Colors.Transparent);
        var b = new Button
        {
            Content = new FontIcon { Glyph = glyph, FontSize = 16, Foreground = new SolidColorBrush(Colors.White) },
            Background = none,
            BorderBrush = none,
            BorderThickness = new Thickness(0),
            Width = 36,
            Height = 36,
            Padding = new Thickness(0),
            CornerRadius = new CornerRadius(6),
            VerticalAlignment = VerticalAlignment.Center,
        };
        b.Resources["ButtonBackgroundPointerOver"] = new SolidColorBrush(Windows.UI.Color.FromArgb(0x18, 255, 255, 255));
        b.Resources["ButtonBackgroundPressed"] = new SolidColorBrush(Windows.UI.Color.FromArgb(0x0E, 255, 255, 255));
        b.Resources["ButtonBorderBrushPointerOver"] = none;
        b.Resources["ButtonBorderBrushPressed"] = none;
        Name(b, tip);
        AutomationProperties.SetAutomationId(b, automationId);
        if (click != null) b.Click += (_, _) => click();
        return b;
    }

    static void Name(Button b, string tip)
    {
        ToolTipService.SetToolTip(b, tip);
        AutomationProperties.SetName(b, tip);
    }

    /// A button's picture and name, only when they are others now (the video's clock asks often).
    public static void Say(Button b, string glyph, string tip, Brush? ink = null)
    {
        var icon = (FontIcon)b.Content;
        if (ink != null) icon.Foreground = ink;
        if (icon.Glyph != glyph) icon.Glyph = glyph;
        if (AutomationProperties.GetName(b) != tip) Name(b, tip);
    }
}
