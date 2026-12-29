// Unified full-screen media viewer (modeled after Apple WWDC24 10145 fluid zoom transitions,
// MacPhotoView/MacPlayerView, Web Viewer/Player, and Flutter ViewerPage):
//  * GPU-composited spring zoom transitions using WinUI 3 UIElement.Scale/Translation (layout-safe)
//    + CompositionGeometricClip rounded-rect morph + separate backdrop fade + hidden source tile/card
//    sync (early unhide at m <= 0.14 to eliminate 1-frame flash).
//  * Interactive drag-to-dismiss (downward drag or touch side-edge swipe on photos & videos):
//    hides neighbor pages so adjacent items NEVER move with P1, anchors P1 under the pointer while
//    shrinking into a rounded floating card over the revealed Grid/Browse page, and launches a
//    velocity-preserving 2D spring directly into the source tile/card on release (or springs back).
//  * 3-page horizontal strip (current + preloaded neighbours, 40px gap) with vsync-driven ease-out
//    sliding, edge bounce, 1:1 trackpad/touch swipe with velocity settle, and cross-post caption fade.
//  * Unified photo & video experience: cursor-anchored 1×–8× photo zoom, animated double-click
//    1× <-> 2.5× zoom, seamless InlineVideo single-player handover, press-and-hold 2.5× video
//    boost, scrubbable progress bar, persisted volume, expandable post caption.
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

public sealed class ViewerOpenOptions
{
    public Place? Place { get; init; }
    /// Resolves `item`'s current rect in `MainWindow.Current.ViewerHost` coordinates (null if off-screen).
    public Func<FeedItem, Rect?>? SourceRect { get; init; }
    /// Notifies the underlying Grid or Browse page which `mediaId` is currently displayed (null when closed).
    public Action<string?>? ActiveMediaChanged { get; init; }
    /// Notifies the underlying Grid when the opaque Viewer fully covers or reveals it (prevents SwapChainPanel bleed-through).
    public Action<bool>? UnderlayCoveredChanged { get; init; }
    /// Optional hook called right before measuring the close target (e.g., sync a visible multi-media Browse card's page).
    public Action<FeedItem>? SyncBeforeClose { get; init; }
    public double SourceCornerRadius { get; init; }
    /// True: the viewer appears and disappears at once (no zoom and no fade), as in Browse.
    public bool Instant { get; init; }
    /// Opened from Browse: the post beside the media (author, text, link, tags).
    public bool FromBrowse { get; init; }
    /// True when the source crops the media to fill its rect (a square grid tile).
    public bool CropSource { get; init; }
    /// Optional already-decoded ImageSource from a Browse card for instant Frame-0 display.
    public Func<FeedItem, ImageSource?>? PreviewImage { get; init; }
    /// Optional cached square thumbnail path from the Grid for pixel-accurate Frame-0 display.
    public Func<FeedItem, string?>? SquarePreviewPath { get; init; }
}

public sealed partial class Viewer : UserControl
{
    static Viewer? _open;
    public static bool IsOpen => _open != null;
    public static Viewer? Shown => _open;
    public static event Action? Opened;
    public static event Action? Closed;

    readonly List<FeedItem> _items;
    readonly ViewerOpenOptions _options;
    int _index;
    readonly int _startIndex;

    // Two-node GPU composition hierarchy (invariant depth so pages never remount):
    //   _backdrop  -> black scrim behind the flying media
    //   _surface   -> UIElement.Scale & UIElement.Translation (never overwritten by XAML layout!)
    //     _clipHost -> CompositionVisual.Clip (rounded-rect clip in strict local 0..W, 0..H coords)
    //       _strip  -> 3-page Canvas (neighbors collapsed during transition & dismiss drag!)
    //   _chromeLayer -> top counter, side arrows, bottom shade/caption/controls
    readonly Grid _rootGrid = new() { Background = new SolidColorBrush(Colors.Transparent) };
    readonly Border _backdrop = new() { Background = new SolidColorBrush(Colors.Black), Opacity = 0, IsHitTestVisible = false };
    readonly Grid _surface = new() { Background = new SolidColorBrush(Colors.Transparent), CenterPoint = Vector3.Zero };
    readonly Grid _clipHost = new() { Background = new SolidColorBrush(Colors.Transparent) };
    readonly Canvas _strip = new()
    {
        Background = new SolidColorBrush(Colors.Transparent),
        // Scale only: keeps two-finger touch pinch in ManipulationDelta while letting ALL
        // single-pointer drags (Mouse, Touch, Pen) flow directly through PointerPressed/Moved/Released
        // without WinUI canceling mouse/touch pointer capture!
        ManipulationMode = ManipulationModes.Scale,
    };
    readonly Grid _chromeLayer = new() { Opacity = 0 };

    // Top chrome: window drag strip + counter
    readonly Grid _top;
    readonly Border _drag = new() { Background = new SolidColorBrush(Colors.Transparent), Margin = new Thickness(90, 0, 0, 0) };
    // optimize storage: the original of the page on screen being fetched (a thin bar), or why it
    // could not be (with Retry)
    readonly ProgressBar _fetchBar = new() { Height = 3, Minimum = 0, Maximum = 1, VerticalAlignment = VerticalAlignment.Top, HorizontalAlignment = HorizontalAlignment.Stretch, Visibility = Visibility.Collapsed, IsHitTestVisible = false };
    readonly TextBlock _fetchText = new() { Foreground = new SolidColorBrush(Microsoft.UI.Colors.White), VerticalAlignment = VerticalAlignment.Center, TextWrapping = TextWrapping.Wrap, MaxWidth = 420 };
    readonly Button _fetchRetry = new();
    Border? _fetchBanner;

    /// Back, at the top left (photo and video alike): Fluent's back button.
    readonly Button _back = new()
    {
        HorizontalAlignment = HorizontalAlignment.Left,
        VerticalAlignment = VerticalAlignment.Center,
        Margin = new Thickness(8, 0, 0, 0),
    };
    /// Where the media is among its post's: dots (below the media beside the panel, above the
    /// caption's text otherwise).
    readonly Border _dotsHost = new() { HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Bottom };
    /// The post beside the media (opened from Browse, in a window wide enough).
    readonly Grid _outer = new();
    readonly Border _panel = new() { Width = 340, BorderThickness = new Thickness(1, 0, 0, 0) };
    const double PanelMinWindow = 760;

    // Navigation arrows
    readonly Button _prev, _next;

    // Bottom chrome: caption in media area + Twitter-style black video dock (top-edge scrubber) +
    // Fluent 2 photo card (landscape) / black photo dock (portrait)
    readonly Grid _bottom;
    readonly ViewerCaption _caption = new() { VerticalAlignment = VerticalAlignment.Bottom, HorizontalAlignment = HorizontalAlignment.Stretch };
    readonly Grid _videoDock = new() { VerticalAlignment = VerticalAlignment.Bottom, RequestedTheme = ElementTheme.Dark };
    readonly Grid _scrubHit = new() { Height = 36, VerticalAlignment = VerticalAlignment.Top, Margin = new Thickness(0, -18, 0, 0), Background = new SolidColorBrush(Colors.Transparent) };
    readonly Border _scrubTrack = new() { Height = 2.5, VerticalAlignment = VerticalAlignment.Center, Background = new SolidColorBrush(Windows.UI.Color.FromArgb(0x47, 255, 255, 255)) };
    readonly Border _scrubFill = new() { Height = 2.5, VerticalAlignment = VerticalAlignment.Center, HorizontalAlignment = HorizontalAlignment.Left, Background = new SolidColorBrush(Colors.White), Width = 0 };
    readonly TextBlock _scrubTimeText = new()
    {
        FontSize = 22,
        FontWeight = FontWeights.Medium,
        Foreground = new SolidColorBrush(Colors.White),
        HorizontalAlignment = HorizontalAlignment.Center,
        VerticalAlignment = VerticalAlignment.Bottom,
        Margin = new Thickness(0, 0, 0, 88),
        Visibility = Visibility.Collapsed,
        IsHitTestVisible = false,
    };
    readonly Grid _videoRow = new() { ColumnSpacing = 8, Padding = new Thickness(18, 0, 18, 0), Height = 52 };
    readonly Button _play, _speed, _mute, _videoFavorite, _videoShare;
    readonly TextBlock _timeText = TimeText();
    double _scrubFraction;
    bool _scrubHover;
    readonly Border _photoCard;
    readonly Button _photoFavorite, _photoShare;
    readonly Grid _photoDock = new() { Height = 52, Padding = new Thickness(18, 0, 18, 0), Background = DockBrush(), VerticalAlignment = VerticalAlignment.Bottom, RequestedTheme = ElementTheme.Dark };

    /// The bottom bars: a black veil over a live blur of what is under them (in-app acrylic: the
    /// video where it reaches the bar, else the black around it).
    static AcrylicBrush DockBrush() => new()
    {
        TintColor = Windows.UI.Color.FromArgb(0xFF, 0, 0, 0),
        TintOpacity = 0.55,
        TintLuminosityOpacity = 0.5,
        FallbackColor = Windows.UI.Color.FromArgb(0xE6, 0, 0, 0),
    };
    readonly Button _dockFavorite, _dockShare;
    readonly Dictionary<string, bool> _favoriteOverrides = [];
    bool _initialPagesCreated;
    bool _underlayCovered;
    bool IsPortraitLayout => _viewW > 0 && _viewH >= _viewW;

    // 3-page strip state
    readonly Dictionary<int, FrameworkElement> _pages = [];
    double _viewW, _viewH;
    double _stripOffset;
    double Stride => ViewerMath.Stride(_viewW);

    sealed class StripMotion
    {
        public double From, To, Start, Duration;
        public Action? Done;
    }
    StripMotion? _stripMotion;

    // Fluid spring zoom flight state
    ZoomFlight? _flight;
    double _lastTickTime;
    double _flightCreateTime;
    bool _flightPrimed; // Waits up to 80ms for Frame-0 preview pixels before launching spring
    bool _sourceHidden;
    bool _unhiddenForClose;
    bool _closing;

    Visual? _clipVisual;
    CompositionRoundedRectangleGeometry? _clipGeo;
    CompositionGeometricClip? _clip;

    // Interactive dismiss drag & velocity-preserving spring-back state
    DismissState _dismiss = DismissState.None;
    bool _dismissFromEdge;
    int _dismissEdgeDir = 1;
    Point _dismissGrabPt;
    Rect _dismissMedia;
    double _dismissRawX, _dismissRawY;
    readonly List<(double T, double Dx, double Dy)> _dismissSamples = [];

    sealed class SpringBackState
    {
        public Spring1D CenterX, CenterY, Scale, CornerRadius, Progress;
    }
    SpringBackState? _springBack;

    // Wheel & trackpad horizontal swipe state (exact Electron Viewer.tsx + WheelStream parity)
    readonly ViewerWheelRouter _wheelRouter = new();
    bool _wheelSwiping;
    readonly List<(double T, double Dx)> _wheelSamples = [];
    DispatcherQueueTimer? _wheelEndTimer;

    // Single-pointer drag (Mouse, Touch, Pen) + two-finger pinch state on _strip
    uint? _dragPointerId;
    PointerDeviceType _dragPointerType;
    Point _dragDownPt;
    Point _dragLastPt;
    bool _dragMoved;
    bool _pointerHeldVideo;
    bool _pinchingPhoto;

    enum GestureMode { None, Pan, Swipe, Dismiss }
    GestureMode _dragGesture;

    // Chrome visibility
    bool _videoIdle;
    bool _scrubbing;

    // Lent player from Browse card
    MediaPlayer? _lent;
    readonly string? _lentPath;

    // Host & focus restoration
    Panel? _host;
    Control? _returnFocus;
    bool _renderingHooked;

    public static void Open(List<FeedItem> items, int index, Place? place = null) =>
        Open(items, index, new ViewerOpenOptions { Place = place });

    public static void Open(List<FeedItem> items, int index, ViewerOpenOptions? options)
    {
        if (_open != null || items.Count == 0 || MainWindow.Current?.ViewerHost is not Panel host) return;
        var opts = options ?? new ViewerOpenOptions();
        var clamped = Math.Clamp(index, 0, items.Count - 1);
        var first = items[clamped];

        // Adopt the playing Browse card's live MediaPlayer before stopping other cards.
        var lent = first.IsVideo ? InlineVideo.Lend(first.Path) : null;
        InlineVideo.StopAll(exceptPath: first.IsVideo ? first.Path : null);

        var v = new Viewer(items, clamped, opts, lent, first.Path);
        v._returnFocus = FocusManager.GetFocusedElement(host.XamlRoot) as Control;
        v._host = host;
        _open = v;
        // over every row of the window (its title bar too)
        Grid.SetRowSpan(v, 2);
        host.Children.Add(v);
        Opened?.Invoke();
    }

    Viewer(List<FeedItem> items, int index, ViewerOpenOptions options, MediaPlayer? lent, string? lentPath)
    {
        _items = items;
        _index = index;
        _startIndex = index;
        _options = options;
        _lent = lent;
        _lentPath = lentPath;

        IsTabStop = true;
        UseSystemFocusVisuals = false;
        RequestedTheme = ElementTheme.Dark;

        // Top bar (window drag + counter; transparent so light/dark backdrop stays clean)
        _top = new Grid { Height = 48, VerticalAlignment = VerticalAlignment.Top };
        _top.Children.Add(_drag);
        if (Application.Current.Resources.TryGetValue("NavigationBackButtonNormalStyle", out var backStyle) && backStyle is Style bs) _back.Style = bs;
        _back.Content ??= new FontIcon { Glyph = "\uE72B", FontSize = 16 };
        _back.Click += (_, _) => Close();
        ToolTipService.SetToolTip(_back, L("viewer.close"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(_back, L("viewer.close"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetAutomationId(_back, "viewerBack");
        _top.Children.Add(_back);

        // Prev / Next Fluent 2 vertical rounded-rectangle navigation buttons
        _prev = NavButton("\uE76B", L("viewer.previous"), () => Step(-1), "viewerPrev");
        _prev.HorizontalAlignment = HorizontalAlignment.Left;
        _prev.VerticalAlignment = VerticalAlignment.Center;
        _prev.Margin = new Thickness(16);

        _next = NavButton("\uE76C", L("viewer.next"), () => Step(1), "viewerNext");
        _next.HorizontalAlignment = HorizontalAlignment.Right;
        _next.VerticalAlignment = VerticalAlignment.Center;
        _next.Margin = new Thickness(16);

        // Twitter-style solid black bottom dock for videos, with full-width progress bar flush on top edge
        _play = IconButton("\uE768", L("viewer.play"), () => ActiveVideo?.TogglePlay(showHud: false), "videoPlay");
        _speed = new Button
        {
            Content = new TextBlock
            {
                Text = FormatSpeed(ViewerVideoPage.SavedRate),
                Foreground = new SolidColorBrush(Colors.White),
                FontSize = 16,
                FontWeight = FontWeights.SemiBold,
                TextLineBounds = TextLineBounds.Tight,
                VerticalAlignment = VerticalAlignment.Center,
                HorizontalAlignment = HorizontalAlignment.Center,
                Margin = new Thickness(0, -2, 0, 0),
            },
            Background = new SolidColorBrush(Colors.Transparent),
            BorderThickness = new Thickness(0),
            MinWidth = 42,
            Height = 36,
            Padding = new Thickness(8, 0, 8, 0),
            CornerRadius = new CornerRadius(6),
            VerticalAlignment = VerticalAlignment.Center,
            VerticalContentAlignment = VerticalAlignment.Center,
            HorizontalContentAlignment = HorizontalAlignment.Center,
        };
        ApplySubtleResources(_speed);
        ToolTipService.SetToolTip(_speed, L("player.speed"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(_speed, L("player.speed"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetAutomationId(_speed, "videoSpeed");
        _speed.Flyout = SpeedMenu();

        _mute = IconButton("\uE767", L("audio.turnOn"), () => ActiveVideo?.ToggleMute(), "videoMute");
        _videoFavorite = IconButton("\uE734", L("common.favorite"), ToggleFavorite, "videoFavorite");
        _videoShare = IconButton("\uE72D", L("viewer.share"), () => { }, "viewerShare");
        _videoShare.Flyout = ShareMenu.For(() => Current);

        _scrubHit.Children.Add(_scrubTrack);
        _scrubHit.Children.Add(_scrubFill);
        _scrubHit.PointerEntered += (_, _) => { _scrubHover = true; UpdateScrubVisuals(); };
        _scrubHit.PointerExited += (_, _) => { _scrubHover = false; UpdateScrubVisuals(); };
        _scrubHit.PointerPressed += OnScrubPointerPressed;
        _scrubHit.PointerMoved += OnScrubPointerMoved;
        _scrubHit.PointerReleased += OnScrubPointerReleased;
        _scrubHit.PointerCaptureLost += (_, _) => { _scrubbing = false; UpdateScrubVisuals(); };
        _scrubHit.SizeChanged += (_, _) => UpdateScrubVisuals();
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(_scrubHit, L("viewer.position"));

        var videoSpacer = new Border { IsHitTestVisible = false };
        UIElement[] row = [_play, _timeText, videoSpacer, _speed, _mute, _videoFavorite, _videoShare];
        for (var i = 0; i < row.Length; i++)
        {
            _videoRow.ColumnDefinitions.Add(new ColumnDefinition
            {
                Width = row[i] == videoSpacer ? new GridLength(1, GridUnitType.Star) : GridLength.Auto,
            });
            Grid.SetColumn((FrameworkElement)row[i], i);
            _videoRow.Children.Add(row[i]);
        }
        var dockSurface = new Border { Background = DockBrush(), Height = 52, VerticalAlignment = VerticalAlignment.Bottom, Child = _videoRow };
        _videoDock.Children.Add(dockSurface);
        _videoDock.Children.Add(_scrubHit);
        _videoDock.PointerPressed += (_, e) => e.Handled = true;

        // Landscape photo controls: Favorite, Share & Close together on one Fluent 2 Acrylic rounded-rectangle card
        _photoFavorite = AdaptiveIconButton("\uE734", L("common.favorite"), ToggleFavorite, "photoFavorite");
        _photoShare = AdaptiveIconButton("\uE72D", L("viewer.share"), () => { }, "photoShare");
        _photoShare.Flyout = ShareMenu.For(() => Current);
        var photoPillRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
        photoPillRow.Children.Add(_photoFavorite);
        photoPillRow.Children.Add(_photoShare);
        _photoCard = new Border
        {
            Child = photoPillRow,
            CornerRadius = new CornerRadius(8),
            Padding = new Thickness(4),
            BorderThickness = new Thickness(1),
            Shadow = new ThemeShadow(),
            Translation = new Vector3(0, 0, 24),
            HorizontalAlignment = HorizontalAlignment.Right,
            VerticalAlignment = VerticalAlignment.Bottom,
            Margin = new Thickness(20),
        };
        _photoCard.PointerPressed += (_, e) => e.Handled = true;

        // Portrait photo controls: Twitter-style solid black bottom dock
        _dockFavorite = IconButton("\uE734", L("common.favorite"), ToggleFavorite, "photoDockFavorite");
        _dockShare = IconButton("\uE72D", L("viewer.share"), () => { }, "photoDockShare");
        _dockShare.Flyout = ShareMenu.For(() => Current);
        var dockSpacer = new Border { IsHitTestVisible = false };
        UIElement[] dockItems = [dockSpacer, _dockFavorite, _dockShare];
        for (var i = 0; i < dockItems.Length; i++)
        {
            _photoDock.ColumnDefinitions.Add(new ColumnDefinition { Width = dockItems[i] == dockSpacer ? new GridLength(1, GridUnitType.Star) : GridLength.Auto });
            Grid.SetColumn((FrameworkElement)dockItems[i], i);
            _photoDock.Children.Add(dockItems[i]);
        }
        _photoDock.PointerPressed += (_, e) => e.Handled = true;

        // Bottom container holding caption (in media region) + video dock / photo card / portrait photo dock
        _bottom = new Grid { VerticalAlignment = VerticalAlignment.Bottom };
        _bottom.Children.Add(_caption);
        _bottom.Children.Add(_scrubTimeText);
        _bottom.Children.Add(_videoDock);
        _bottom.Children.Add(_photoCard);
        _bottom.Children.Add(_photoDock);

        _chromeLayer.Children.Add(_top);
        _chromeLayer.Children.Add(_prev);
        _chromeLayer.Children.Add(_next);
        _chromeLayer.Children.Add(_bottom);
        _dotsHost.PointerPressed += (_, e) => e.Handled = true;
        _chromeLayer.Children.Add(_dotsHost);
        _fetchRetry.Content = L("offload.retry");
        _fetchRetry.Click += (_, _) => (ActivePage as IFetchingPage)?.RetryFetch();
        var fetchRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
        fetchRow.Children.Add(_fetchText);
        fetchRow.Children.Add(_fetchRetry);
        _fetchBanner = new Border
        {
            Child = fetchRow,
            Background = new SolidColorBrush(Windows.UI.Color.FromArgb(0xD0, 0x14, 0x14, 0x16)),
            CornerRadius = new CornerRadius(16),
            Padding = new Thickness(14, 8, 10, 8),
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Top,
            Margin = new Thickness(0, 52, 0, 0),
            Visibility = Visibility.Collapsed,
        };
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetAutomationId(_fetchBanner, "offloadBanner");
        _chromeLayer.Children.Add(_fetchBar);
        _chromeLayer.Children.Add(_fetchBanner);

        ActualThemeChanged += (_, _) => ApplyTheme();
        ApplyTheme();

        _clipHost.Children.Add(_strip);
        _surface.Children.Add(_clipHost);
        _surface.Opacity = 0; // Revealed on Frame 0 once composition transform/clip is applied.

        _rootGrid.Children.Add(_backdrop);
        _rootGrid.Children.Add(_surface);
        _rootGrid.Children.Add(_chromeLayer);
        // the media's part, and the post's panel beside it (opened from Browse)
        _outer.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        _outer.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        _outer.Children.Add(_rootGrid);
        Grid.SetColumn(_panel, 1);
        _panel.Visibility = Visibility.Collapsed;
        _panel.PointerPressed += (_, e) => e.Handled = true;
        _panel.PointerWheelChanged += (_, e) => e.Handled = true;
        _outer.Children.Add(_panel);
        Content = _outer;

        // Wire events
        _strip.PointerPressed += OnStripPointerPressed;
        _strip.PointerMoved += OnStripPointerMoved;
        _strip.PointerReleased += OnStripPointerReleased;
        _strip.PointerCanceled += OnStripPointerCanceled;
        _strip.DoubleTapped += OnStripDoubleTapped;
        _strip.ManipulationStarted += OnStripManipulationStarted;
        _strip.ManipulationDelta += OnStripManipulationDelta;
        _strip.ManipulationCompleted += OnStripManipulationCompleted;

        PointerWheelChanged += OnWheel;
        PointerMoved += (_, _) => { if (Current.IsVideo) WakeVideoChrome(); };
        KeyDown += OnKey;
        RightTapped += (_, e) =>
        {
            if (_closing) return;
            MediaActions.Menu(Current, _options.Place).ShowAt(this, e.GetPosition(this));
            e.Handled = true;
        };

        var esc = new KeyboardAccelerator { Key = VirtualKey.Escape };
        esc.Invoked += (_, e) => { Close(); e.Handled = true; };
        KeyboardAccelerators.Add(esc);
        KeyboardAcceleratorPlacementMode = KeyboardAcceleratorPlacementMode.Hidden;

        // the media's part measures the strip (the panel takes the rest)
        _rootGrid.SizeChanged += OnViewerSizeChanged;
        SizeChanged += (_, e) => SyncPanel(e.NewSize.Width);
        Loaded += OnLoaded;
        Unloaded += OnUnloaded;
    }

    FeedItem Current => _items[_index];
    FrameworkElement? ActivePage => _pages.TryGetValue(_index, out var el) ? el : null;

    /// The banner and bar of the page on screen (fetching its original, or why it could not be).
    void SyncFetchBanner()
    {
        if (_fetchBanner == null) return;
        var f = ActivePage as IFetchingPage;
        _fetchBar.Visibility = f is { Fetching: true } ? Visibility.Visible : Visibility.Collapsed;
        if (f is { Fetching: true }) _fetchBar.Value = f.FetchProgress;
        var error = f?.FetchError;
        _fetchText.Text = error ?? "";
        _fetchBanner.Visibility = error != null ? Visibility.Visible : Visibility.Collapsed;
    }

    ViewerPhotoPage? ActivePhoto => _pages.TryGetValue(_index, out var el) ? el as ViewerPhotoPage : null;
    ViewerVideoPage? ActiveVideo => _pages.TryGetValue(_index, out var el) ? el as ViewerVideoPage : null;
    bool IsolatingCurrentPage => _flight != null || _dismiss.IsActive || _springBack != null;

    static double Now() => Stopwatch.GetTimestamp() / (double)Stopwatch.Frequency;

    // ---- Lifecycle & GPU Composition Setup ----

    void OnLoaded(object sender, RoutedEventArgs e)
    {
        SyncPanel(ActualWidth);
        _rootGrid.UpdateLayout();
        _viewW = Math.Max(1, _rootGrid.ActualWidth > 0 ? _rootGrid.ActualWidth : ActualWidth);
        _viewH = Math.Max(1, ActualHeight);
        _caption.SetMaxExpandedHeight(_viewH * 0.45);
        ApplyTheme();

        InitComposition();
        EnsurePages();
        ActivateCurrentPage();
        UpdateChrome();
        BeginOpenTransition();

        if (!_renderingHooked)
        {
            _lastTickTime = Now();
            CompositionTarget.Rendering += OnRendering;
            _renderingHooked = true;
        }
        Focus(FocusState.Programmatic);
    }

    void OnUnloaded(object sender, RoutedEventArgs e)
    {
        if (_renderingHooked)
        {
            CompositionTarget.Rendering -= OnRendering;
            _renderingHooked = false;
        }
        _wheelEndTimer?.Stop();
        // (closed some other way than Close: the media shown is no longer in use)
        HoldMedia(null);
    }

    void InitComposition()
    {
        if (_clipVisual != null) return;
        _clipVisual = ElementCompositionPreview.GetElementVisual(_clipHost);
        var comp = _clipVisual.Compositor;
        _clipGeo = comp.CreateRoundedRectangleGeometry();
        _clip = comp.CreateGeometricClip(_clipGeo);
        _clipVisual.Clip = _clip;
    }

    void OnViewerSizeChanged(object sender, SizeChangedEventArgs e)
    {
        if (e.NewSize.Width <= 0 || e.NewSize.Height <= 0) return;
        _viewW = e.NewSize.Width;
        _viewH = e.NewSize.Height;
        _caption.SetMaxExpandedHeight(_viewH * 0.45);
        LayoutStrip();
        UpdateChrome();
        if (_flight == null)
            ApplyTransitionVisual(CurrentRestFrame());
    }

    // ---- Keyboard Shortcuts ----

    void OnKey(object sender, KeyRoutedEventArgs e)
    {
        if (_closing) return;
        var ctrl = InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Control).HasFlag(Windows.UI.Core.CoreVirtualKeyStates.Down);
        var shift = InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Shift).HasFlag(Windows.UI.Core.CoreVirtualKeyStates.Down);

        if (ctrl && e.Key == VirtualKey.C)
        {
            _ = ShareMenu.Copy(Current);
            e.Handled = true;
            return;
        }

        switch (e.Key)
        {
            case VirtualKey.Escape:
                Close();
                break;
            // ← → only turn the page (on a video too)
            case VirtualKey.Left:
                Step(-1);
                break;
            case VirtualKey.Right:
                Step(1);
                break;
            case VirtualKey.J when ActiveVideo is { } vj:
                vj.SeekBy(-5);
                break;
            case VirtualKey.L when ActiveVideo is { } vll:
                vll.SeekBy(5);
                break;
            case VirtualKey.Space when ActiveVideo is { } vs:
                vs.TogglePlay(showHud: true);
                break;
            case VirtualKey.Up when ActiveVideo is { } vu:
                vu.StepVolume(0.1);
                break;
            case VirtualKey.Down when ActiveVideo is { } vd:
                vd.StepVolume(-0.1);
                break;
            case VirtualKey.M when ActiveVideo is { } vm:
                vm.ToggleMute();
                break;
            case VirtualKey.Add or (VirtualKey)187 when ActivePhoto is { } pIn:
                pIn.ZoomToScale(pIn.CurrentScale * 1.4, new Point(_viewW * 0.5, _viewH * 0.5), Now());
                break;
            case VirtualKey.Subtract or (VirtualKey)189 when ActivePhoto is { } pOut:
                pOut.ZoomToScale(pOut.CurrentScale / 1.4, new Point(_viewW * 0.5, _viewH * 0.5), Now());
                break;
            case VirtualKey.Number0 or VirtualKey.NumberPad0 when ActivePhoto is { } pReset:
                pReset.ZoomToScale(1.0, new Point(_viewW * 0.5, _viewH * 0.5), Now());
                break;
            case VirtualKey.Delete when _options.Place != Place.Trash:
                _ = Trash();
                break;
            default:
                return;
        }
        e.Handled = true;
    }

    // ---- Trash Action ----

    async Task Trash()
    {
        var item = Current;
        var receipt = await MediaActions.Run(ActionKind.Trash, [item.MediaId], done: n => L("trash.moved", n));
        if (receipt == null || _host == null || _closing) return;
        var at = _items.FindIndex(m => m.MediaId == item.MediaId);
        if (at < 0) return;

        foreach (var el in _pages.Values)
        {
            if (el is ViewerVideoPage vp) vp.Teardown(closing: false);
            else if (el is ViewerPhotoPage pp) pp.Teardown();
            _strip.Children.Remove(el);
        }
        _pages.Clear();

        _items.RemoveAt(at);
        if (_items.Count == 0) { Close(); return; }
        if (at < _index) _index--;
        _index = Math.Min(_index, _items.Count - 1);
        _stripOffset = 0;
        _stripMotion = null;

        EnsurePages();
        ActivateCurrentPage(turnedTo: true);
        if (_sourceHidden) _options.ActiveMediaChanged?.Invoke(Current.MediaId);
        UpdateChrome();
    }
}

/// A one-shot timer that can be started again.
public sealed class DispatcherTimerLite
{
    readonly DispatcherQueueTimer _t;
    public DispatcherTimerLite(FrameworkElement owner, TimeSpan after, Action tick)
    {
        _t = owner.DispatcherQueue.CreateTimer();
        _t.Interval = after;
        _t.IsRepeating = false;
        _t.Tick += (_, _) => tick();
    }
    public void Restart() { _t.Stop(); _t.Start(); }
    public void Stop() => _t.Stop();
}

/// Children in rows, wrapping to the width (the viewer panel's tags).
public sealed partial class WrapRow : Panel
{
    public double Spacing { get; set; }

    protected override Windows.Foundation.Size MeasureOverride(Windows.Foundation.Size available)
    {
        double x = 0, y = 0, row = 0, widest = 0;
        foreach (var c in Children)
        {
            c.Measure(new Windows.Foundation.Size(double.PositiveInfinity, double.PositiveInfinity));
            var d = c.DesiredSize;
            if (x > 0 && x + d.Width > available.Width) { y += row + Spacing; x = 0; row = 0; }
            x += d.Width + Spacing;
            row = Math.Max(row, d.Height);
            widest = Math.Max(widest, x - Spacing);
        }
        return new Windows.Foundation.Size(double.IsInfinity(available.Width) ? widest : Math.Min(widest, available.Width), y + row);
    }

    protected override Windows.Foundation.Size ArrangeOverride(Windows.Foundation.Size final)
    {
        double x = 0, y = 0, row = 0;
        foreach (var c in Children)
        {
            var d = c.DesiredSize;
            if (x > 0 && x + d.Width > final.Width) { y += row + Spacing; x = 0; row = 0; }
            c.Arrange(new Windows.Foundation.Rect(x, y, d.Width, d.Height));
            x += d.Width + Spacing;
            row = Math.Max(row, d.Height);
        }
        return final;
    }
}
