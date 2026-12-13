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
    readonly Grid _photoDock = new() { Height = 52, Padding = new Thickness(18, 0, 18, 0), Background = new SolidColorBrush(Colors.Black), VerticalAlignment = VerticalAlignment.Bottom, RequestedTheme = ElementTheme.Dark };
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
    DispatcherQueueTimer? _singleClickTimer;

    enum GestureMode { None, Pan, Swipe, Dismiss }
    GestureMode _dragGesture;

    // Chrome visibility
    bool _chromeHidden;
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
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(_scrubHit, L("windows.viewer.position"));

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
        var dockSurface = new Border { Background = new SolidColorBrush(Colors.Black), Height = 52, VerticalAlignment = VerticalAlignment.Bottom, Child = _videoRow };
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
        _singleClickTimer?.Stop();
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

    // ---- Open / Close Fluid Spring Zoom Transitions ----

    Rect ViewportRect => new(0, 0, Math.Max(1, _viewW), Math.Max(1, _viewH));

    Rect CurrentMediaFrame()
    {
        var bounds = ViewportRect;
        if (ActivePhoto is { } photo) return photo.MediaFrame(bounds);
        if (ActiveVideo is { } video) return video.MediaFrame(bounds);
        var item = Current;
        return item.Width > 0 && item.Height > 0
            ? ViewerMath.FitMedia(bounds, item.Width, item.Height)
            : ViewerMath.FitAspect(bounds, item.CardAspectRatio);
    }

    TransitionFrame CurrentRestFrame() =>
        ViewerMath.EvaluateRestOrDismiss(ViewportRect, _dismiss.IsActive || _springBack != null ? _dismissMedia : CurrentMediaFrame(), _dismiss);

    void SyncNeighborVisibility()
    {
        var isolate = IsolatingCurrentPage;
        foreach (var (i, el) in _pages)
        {
            var want = (!isolate || i == _index) ? Visibility.Visible : Visibility.Collapsed;
            if (el.Visibility != want) el.Visibility = want;
        }
    }

    void BeginOpenTransition()
    {
        _sourceHidden = false;
        _unhiddenForClose = false;
        if (_options.Instant)
        {
            _flight = null;
            _flightPrimed = true;
            SyncNeighborVisibility();
            ApplyTransitionVisual(CurrentRestFrame());
            SetUnderlayCovered(true);
            return;
        }
        var source = _options.SourceRect?.Invoke(Current);
        var media = CurrentMediaFrame();
        _flight = ZoomFlight.StartOpen(ViewportRect, media, source, _options.CropSource, _options.SourceCornerRadius);
        _flightCreateTime = Now();
        _flightPrimed = false;

        SyncNeighborVisibility();
        var f0 = _flight.CurrentFrame();
        ApplyTransitionVisual(f0);
        // If Frame-0 preview image is still decoding asynchronously (e.g. Grid thumbnail), keep
        // _surface transparent until ready so the real Grid tile stays visible with zero blank flash.
        if (ActivePhoto is { IsPreviewReady: false }) _surface.Opacity = 0;
    }

    public void Close(bool immediate = false) => CloseWithVelocity(immediate, fromDismiss: null, velX: 0, velY: 0);

    void CloseWithVelocity(bool immediate, DismissState? fromDismiss, double velX, double velY)
    {
        HoldMedia(null);
        if (_host == null) return;
        if (immediate)
        {
            _closing = true;
            FinishClose();
            return;
        }
        if (_closing) return;
        _closing = true;
        _springBack = null;
        _singleClickTimer?.Stop();
        _wheelEndTimer?.Stop();
        FinishStripMotion();

        // Keep video playing live (muted, 1×) inside the shrinking zoom card during close!
        ActiveVideo?.PrepareClose();

        // Sync a visible multi-media Browse card's page before measuring SourceRect.
        try { _options.SyncBeforeClose?.Invoke(Current); } catch { }
        if (_sourceHidden) _options.ActiveMediaChanged?.Invoke(Current.MediaId);
        SetUnderlayCovered(false);
        if (_options.Instant)
        {
            _flight = null;
            FinishClose();
            return;
        }

        var targetSource = _options.SourceRect?.Invoke(Current);

        if (_flight is { Closing: false } activeOpen)
        {
            // Seamless C1 mid-flight reversal: keeps current position & velocity!
            activeOpen.ReverseToClose(targetSource);
        }
        else
        {
            var media = fromDismiss is { IsActive: true } ? _dismissMedia : CurrentMediaFrame();
            _flight = ZoomFlight.StartClose(
                ViewportRect, media, targetSource, _options.CropSource, _options.SourceCornerRadius,
                fromDismiss: fromDismiss, velX: velX, velY: velY);
            _flightPrimed = true; // Close starts moving immediately on the next tick.
            _lastTickTime = Now();
        }
        _unhiddenForClose = false;
        _chromeLayer.IsHitTestVisible = false;
        _strip.IsHitTestVisible = false;
        SyncNeighborVisibility();
        ApplyTransitionVisual(_flight.CurrentFrame());
    }

    void ApplyTransitionVisual(TransitionFrame f)
    {
        _backdrop.Opacity = Math.Clamp(f.BackdropOpacity, 0, 1);
        _surface.Opacity = Math.Clamp(f.SurfaceOpacity, 0, 1);

        var chromeVisible = !_chromeHidden && !(Current.IsVideo && _videoIdle);
        _chromeLayer.Opacity = chromeVisible ? Math.Clamp(f.ChromeOpacity, 0, 1) : 0;

        // UIElement.Scale & UIElement.Translation are native WinUI 3 GPU Composition properties
        // that are NEVER overwritten by XAML layout passes!
        _surface.CenterPoint = Vector3.Zero;
        _surface.Scale = new Vector3((float)f.Scale, (float)f.Scale, 1f);
        _surface.Translation = new Vector3((float)f.OffsetX, (float)f.OffsetY, 0f);

        if (_clipGeo != null && _clip != null && _clipVisual != null)
        {
            if (f.UseClip)
            {
                _clipGeo.Offset = new Vector2((float)f.ClipX, (float)f.ClipY);
                _clipGeo.Size = new Vector2((float)Math.Max(0, f.ClipW), (float)Math.Max(0, f.ClipH));
                var r = (float)Math.Max(0, f.ClipCornerRadius);
                _clipGeo.CornerRadius = new Vector2(r, r);
                if (_clipVisual.Clip != _clip) _clipVisual.Clip = _clip;
            }
            else
            {
                _clipVisual.Clip = null;
            }
        }
    }

    void FinishClose()
    {
        if (_host == null) return;
        if (_renderingHooked)
        {
            CompositionTarget.Rendering -= OnRendering;
            _renderingHooked = false;
        }
        _wheelEndTimer?.Stop();
        _singleClickTimer?.Stop();

        if (_sourceHidden)
        {
            _sourceHidden = false;
            _options.ActiveMediaChanged?.Invoke(null);
        }
        SetUnderlayCovered(false);

        // Remove from visual tree BEFORE returning the MediaPlayer to its Browse card.
        var host = _host;
        _host = null;
        _open = null;
        host.Children.Remove(this);

        foreach (var (i, el) in _pages)
        {
            if (el is ViewerVideoPage vp) vp.Teardown(closing: i == _index);
            else if (el is ViewerPhotoPage pp) pp.Teardown();
        }
        _pages.Clear();
        _strip.Children.Clear();

        if (_lent != null && !string.IsNullOrEmpty(_lentPath))
        {
            var l = _lent;
            _lent = null;
            InlineVideo.Return(l, _lentPath, closing: true);
        }

        try { _returnFocus?.Focus(FocusState.Programmatic); } catch { }
        Closed?.Invoke();
    }

    // ---- Per-VSync Render Loop ----

    void OnRendering(object? sender, object e)
    {
        if (_host == null) return;
        var now = Now();
        var dt = Math.Clamp(now - _lastTickTime, 0.0, 1.0 / 30.0);
        _lastTickTime = now;

        // 1. Fluid Spring Zoom Open / Close Flight
        if (_flight is { } fl)
        {
            if (!_flightPrimed)
            {
                var ready = fl.Closing || ActivePhoto is not { IsPreviewReady: false } || (now - _flightCreateTime) >= 0.08;
                if (!ready)
                {
                    // Keep exact Frame-0 alignment while preview decodes (source tile still visible underneath).
                    var waitFrame = fl.CurrentFrame();
                    ApplyTransitionVisual(waitFrame);
                    _surface.Opacity = 0;
                }
                else
                {
                    _flightPrimed = true;
                    // Refresh MediaFrame now that preview/natural size may have resolved.
                    if (!fl.Closing)
                    {
                        var freshMedia = CurrentMediaFrame();
                        if (Math.Abs(freshMedia.Width - fl.Media.Width) > 1 || Math.Abs(freshMedia.Height - fl.Media.Height) > 1)
                            _flight = fl = ZoomFlight.StartOpen(ViewportRect, freshMedia, fl.Source, fl.CropSource, fl.SourceCornerRadius);
                    }
                    if (!_sourceHidden && !fl.Closing)
                    {
                        _sourceHidden = true;
                        _options.ActiveMediaChanged?.Invoke(Current.MediaId);
                    }
                    ApplyTransitionVisual(fl.CurrentFrame());
                }
            }
            else
            {
                var settled = fl.Step(dt);
                if (fl.Closing && !_unhiddenForClose && fl.NormalizedMorph <= ViewerMath.UnhideThreshold)
                {
                    _unhiddenForClose = true;
                    if (_sourceHidden)
                    {
                        _sourceHidden = false;
                        _options.ActiveMediaChanged?.Invoke(null);
                    }
                }
                ApplyTransitionVisual(fl.CurrentFrame());
                if (settled)
                {
                    var wasClosing = fl.Closing;
                    _flight = null;
                    if (wasClosing)
                    {
                        FinishClose();
                        return;
                    }
                    _dismiss = DismissState.None;
                    SyncNeighborVisibility();
                    ApplyTransitionVisual(CurrentRestFrame());
                    SetUnderlayCovered(true);
                }
            }
        }

        // 2. Interactive Dismiss Velocity-Preserving Spring-Back
        if (_springBack is { } sb && _flight == null)
        {
            const double omega = 18.0, damp = 0.92;
            sb.CenterX.Step(dt, omega, damp);
            sb.CenterY.Step(dt, omega, damp);
            sb.Scale.Step(dt, omega, damp);
            sb.CornerRadius.Step(dt, omega, damp);
            sb.Progress.Step(dt, omega, damp);

            var done = sb.CenterX.IsSettled(0.5, 4.0)
                    && sb.CenterY.IsSettled(0.5, 4.0)
                    && sb.Scale.IsSettled(0.002, 0.02)
                    && sb.Progress.IsSettled(0.004, 0.03);
            if (done)
            {
                _springBack = null;
                _dismiss = DismissState.None;
                SyncNeighborVisibility();
                SetUnderlayCovered(true);
            }
            else
            {
                _dismiss = new DismissState(
                    sb.CenterX.Value,
                    sb.CenterY.Value,
                    Math.Clamp(sb.Scale.Value, 0.3, 1.05),
                    Math.Max(0, sb.CornerRadius.Value),
                    Math.Clamp(sb.Progress.Value, 0.0, 1.0));
            }
            ApplyTransitionVisual(CurrentRestFrame());
        }

        // 3. Horizontal strip slide / bounce motion
        if (_stripMotion is { } m)
        {
            var t = Math.Clamp((now - m.Start) / Math.Max(0.01, m.Duration), 0.0, 1.0);
            var ease = ViewerMath.EaseOutCubic(t);
            _stripOffset = ViewerMath.Lerp(m.From, m.To, ease);
            LayoutStrip();
            if (t >= 1.0)
            {
                _stripMotion = null;
                m.Done?.Invoke();
            }
        }

        // 4. Active photo smooth double-click / reset zoom animation
        ActivePhoto?.TickAnimation(now);
    }

    // ---- 3-Page Horizontal Strip ----

    void EnsurePages()
    {
        var lo = Math.Max(0, _index - 1);
        var hi = Math.Min(_items.Count - 1, _index + 1);

        foreach (var key in _pages.Keys.Where(k => k < lo || k > hi).ToList())
        {
            var el = _pages[key];
            _pages.Remove(key);
            if (el is ViewerVideoPage vp) vp.Teardown(closing: false);
            else if (el is ViewerPhotoPage pp) pp.Teardown();
            _strip.Children.Remove(el);
        }

        for (var i = lo; i <= hi; i++)
        {
            if (_pages.ContainsKey(i)) continue;
            var item = _items[i];
            var previewImg = _options.PreviewImage?.Invoke(item);
            // Only use the square grid tile preview for the initial zoom-open tile, never for
            // neighbor pages swiped into view (prevents square/stretched frames during swipes).
            var useSquarePreview = !_initialPagesCreated && i == _startIndex && _options.CropSource;
            var squarePreview = useSquarePreview ? _options.SquarePreviewPath?.Invoke(item) : null;
            FrameworkElement page;
            if (item.IsVideo)
            {
                var vp = new ViewerVideoPage(item, previewImg, squarePreview, useSquarePreview);
                vp.StateChanged += () => { if (ReferenceEquals(ActiveVideo, vp)) SyncVideoControls(); };
                vp.UserActivity += WakeVideoChrome;
                vp.FetchChanged += () => { if (ReferenceEquals(ActivePage, vp)) { SyncFetchBanner(); UpdateChrome(); } };
                vp.UpdatePosterSize(_viewW, _viewH);
                page = vp;
            }
            else
            {
                var pp = new ViewerPhotoPage(item, previewImg, squarePreview, useSquarePreview);
                pp.FetchChanged += () => { if (ReferenceEquals(ActivePage, pp)) SyncFetchBanner(); };
                pp.UpdateLayoutSize(_viewW, _viewH);
                page = pp;
            }
            _pages[i] = page;
            _strip.Children.Add(page);
        }
        _initialPagesCreated = true;
        LayoutStrip();
        SyncNeighborVisibility();
    }

    void ActivateCurrentPage(bool turnedTo = false)
    {
        if (ActiveVideo is { } vp)
        {
            MediaPlayer? lent = null;
            if (_lent != null && string.Equals(_lentPath, vp.Item.Path, StringComparison.OrdinalIgnoreCase))
            {
                lent = _lent;
                _lent = null;
            }
            vp.Activate(lent, fromStart: turnedTo && lent == null);
            WakeVideoChrome();
        }
        else
        {
            _videoIdle = false;
            ActivePhoto?.BecameCurrent();
        }
        SyncFetchBanner();
    }

    void LayoutStrip()
    {
        var w = Math.Max(1, _viewW);
        var h = Math.Max(1, _viewH);
        _strip.Width = w;
        _strip.Height = h;
        var stride = Stride;
        foreach (var (i, el) in _pages)
        {
            el.Width = w;
            el.Height = h;
            Canvas.SetLeft(el, (i - _index) * stride + _stripOffset);
            Canvas.SetTop(el, 0);
        }

        var towards = _index + (_stripOffset < 0 ? 1 : -1);
        var towardsPost = towards >= 0 && towards < _items.Count ? _items[towards].PostId : null;
        _caption.Opacity = ViewerMath.CaptionFade(_stripOffset, stride, Current.PostId, towardsPost);
    }

    void CommitStrip(int delta)
    {
        if (delta == 0 || _index + delta < 0 || _index + delta >= _items.Count)
        {
            _stripOffset = 0;
            LayoutStrip();
            return;
        }
        ActivePhoto?.ResetZoom();
        ActivePhoto?.Deactivate();
        ActiveVideo?.Deactivate(closing: false);

        _index += delta;
        _stripOffset = Math.Clamp(_stripOffset + delta * Stride, -Stride, Stride);
        if (Math.Abs(_stripOffset) < 1.0) _stripOffset = 0;

        EnsurePages();
        ActivateCurrentPage(turnedTo: true);
        if (_sourceHidden) _options.ActiveMediaChanged?.Invoke(Current.MediaId);
        UpdateChrome();
    }

    void AnimateStrip(double target, double duration, Action? done)
    {
        _stripMotion = new StripMotion
        {
            From = _stripOffset,
            To = target,
            Start = Now(),
            Duration = Math.Max(0.05, duration),
            Done = done,
        };
    }

    void FinishStripMotion()
    {
        if (_stripMotion is not { } m) return;
        _stripMotion = null;
        _stripOffset = m.To;
        LayoutStrip();
        m.Done?.Invoke();
    }

    void Step(int delta)
    {
        if (_closing || _items.Count == 0) return;
        if (_flight is { Closing: false })
        {
            _flight = null;
            if (!_sourceHidden) { _sourceHidden = true; _options.ActiveMediaChanged?.Invoke(Current.MediaId); }
            SyncNeighborVisibility();
            ApplyTransitionVisual(CurrentRestFrame());
            SetUnderlayCovered(true);
        }
        FinishStripMotion();
        if (_index + delta < 0 || _index + delta >= _items.Count)
        {
            BounceStrip(delta);
            return;
        }
        AnimateStrip(-delta * Stride, 0.28, () => CommitStrip(delta));
    }

    void BounceStrip(int delta) =>
        AnimateStrip(-delta * 30.0, 0.12, () => AnimateStrip(0, 0.22, null));

    void SettleStripSwipe(double velocityPxPerSec)
    {
        var (d, dur) = ViewerMath.SettleStrip(_stripOffset, velocityPxPerSec, _index, _items.Count, Stride);
        AnimateStrip(-d * Stride, dur, () => CommitStrip(d));
    }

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
    /// link, then its tags (a post with no text may show only its tags).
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
            if (stack.Children.Count > 0) stack.Children.Add(new Border { Height = 1, Background = _panel.BorderBrush });
            stack.Children.Add(wrap);
        }
        return new ScrollViewer { Content = stack, VerticalScrollBarVisibility = ScrollBarVisibility.Auto, HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled };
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

    // ---- Wheel & Trackpad Gestures ----

    void OnWheel(object sender, PointerRoutedEventArgs e)
    {
        if (_closing || _flight != null || _dismiss.IsActive) return;
        var cp = e.GetCurrentPoint(this);
        var props = cp.Properties;
        var delta = props.MouseWheelDelta;
        if (delta == 0) return;

        var ctrl = e.KeyModifiers.HasFlag(VirtualKeyModifiers.Control);
        var photo = ActivePhoto;

        // 1. Ctrl+Wheel or Precision Touchpad pinch zooms a photo anchored under the cursor.
        if (ctrl && photo != null)
        {
            e.Handled = true;
            var factor = Math.Exp(delta * 0.0045);
            photo.ZoomByFactor(factor, cp.Position);
            return;
        }

        // 2. While a photo is zoomed, wheel pans it.
        if (photo != null && photo.IsZoomed)
        {
            e.Handled = true;
            if (props.IsHorizontalMouseWheel) photo.PanBy(-delta * 0.6, 0);
            else photo.PanBy(0, delta * 0.6);
            return;
        }

        // 3. Unzoomed photo or video: Electron-parity touchpad horizontal swipe + safe discrete
        //    mouse vertical wheel paging (never blasts multiple items on trackpad/RDP bursts).
        if (_caption.IsExpanded || ctrl) return;

        e.Handled = true;
        if (_items.Count <= 1) return;

        var nowMs = Environment.TickCount64;
        var isLocalPtp = TouchpadInputState.IsLocalPrecisionTouchpadActive(nowMs);
        var decision = _wheelRouter.OnWheel(props.IsHorizontalMouseWheel, delta, isLocalPtp, _stripMotion != null, nowMs);

        if (decision.EndPreviousSwipeFirst)
            EndWheelSwipe(velocityScale: 0.3);

        switch (decision.Kind)
        {
            case ViewerWheelKind.StepNext:
                if (_wheelSwiping) EndWheelSwipe(velocityScale: 0.3);
                Step(1);
                break;
            case ViewerWheelKind.StepPrev:
                if (_wheelSwiping) EndWheelSwipe(velocityScale: 0.3);
                Step(-1);
                break;
            case ViewerWheelKind.SwipeResetTimerOnly:
                RestartWheelEndTimer();
                break;
            case ViewerWheelKind.SwipeMomentumSettle:
                RestartWheelEndTimer();
                SettleWheelSwipeOnMomentum();
                break;
            case ViewerWheelKind.SwipeBeginAndMove:
                RestartWheelEndTimer();
                _stripMotion = null;
                _wheelSwiping = true;
                _wheelSamples.Clear();
                ApplyWheelSwipeDelta(decision.SwipeDx, Now());
                break;
            case ViewerWheelKind.SwipeMove:
                RestartWheelEndTimer();
                if (_wheelSwiping) ApplyWheelSwipeDelta(decision.SwipeDx, Now());
                break;
        }
    }

    void RestartWheelEndTimer()
    {
        _wheelEndTimer ??= MakeWheelEndTimer();
        _wheelEndTimer.Stop();
        _wheelEndTimer.Start();
    }

    void ApplyWheelSwipeDelta(double dx, double now)
    {
        _wheelSamples.Add((now, dx));
        while (_wheelSamples.Count > 1 && now - _wheelSamples[0].T > 0.1)
            _wheelSamples.RemoveAt(0);
        _stripOffset = ViewerMath.ApplyStripDelta(_stripOffset, dx, _index, _items.Count, Stride);
        LayoutStrip();

        // Exact Electron Viewer.tsx line 242: once a full page moved under the fingers, commit it
        // immediately and mark the gesture done so trailing swipe/momentum never flips a second page.
        var atEnd = (_stripOffset > 0 && _index == 0) || (_stripOffset < 0 && _index == _items.Count - 1);
        if (Math.Abs(_stripOffset) >= Stride - 0.5 && !atEnd)
        {
            _wheelRouter.MarkSwipeDone();
            _wheelSwiping = false;
            _wheelSamples.Clear();
            CommitStrip(_stripOffset < 0 ? 1 : -1);
        }
    }

    double ComputeWheelVelocity()
    {
        if (_wheelSamples.Count <= 1) return 0;
        var span = Math.Max(1.0 / 60.0, _wheelSamples[^1].T - _wheelSamples[0].T);
        return _wheelSamples.Sum(s => s.Dx) / span;
    }

    void SettleWheelSwipeOnMomentum()
    {
        if (!_wheelSwiping) return;
        var v = ComputeWheelVelocity();
        _wheelSwiping = false;
        _wheelSamples.Clear();
        SettleStripSwipe(v);
    }

    void EndWheelSwipe(double velocityScale)
    {
        _wheelEndTimer?.Stop();
        _wheelRouter.EndSwipe();
        if (!_wheelSwiping) return;
        var v = ComputeWheelVelocity();
        _wheelSwiping = false;
        _wheelSamples.Clear();
        SettleStripSwipe(Math.Abs(v) < 50 ? 0 : v * velocityScale);
    }

    DispatcherQueueTimer MakeWheelEndTimer()
    {
        var t = DispatcherQueue.CreateTimer();
        t.Interval = TimeSpan.FromMilliseconds(90);
        t.IsRepeating = false;
        t.Tick += (_, _) => EndWheelSwipe(velocityScale: 0.3);
        return t;
    }

    // ---- Unified Single-Pointer Drag (Mouse + Touch + Pen) + Two-Finger Pinch ----

    void OnStripPointerPressed(object sender, PointerRoutedEventArgs e)
    {
        if (_closing || _flight != null) return;
        var cp = e.GetCurrentPoint(this);
        var props = cp.Properties;

        if (props.IsXButton1Pressed) { e.Handled = true; Step(-1); return; }
        if (props.IsXButton2Pressed) { e.Handled = true; Step(1); return; }
        if (e.Pointer.PointerDeviceType == PointerDeviceType.Mouse && !props.IsLeftButtonPressed) return;

        // Second finger down while already tracking a touch pointer -> yield cleanly to two-finger pinch.
        if (_dragPointerId != null && _dragPointerId != e.Pointer.PointerId)
        {
            AbortActivePointerDrag();
            return;
        }

        _dragPointerId = e.Pointer.PointerId;
        _dragPointerType = e.Pointer.PointerDeviceType;
        _dragDownPt = cp.Position;
        _dragLastPt = cp.Position;
        _dragMoved = false;
        _dragGesture = GestureMode.None;
        _pointerHeldVideo = false;
        _pinchingPhoto = false;
        _springBack = null;
        _singleClickTimer?.Stop();

        if (e.Pointer.PointerDeviceType != PointerDeviceType.Touch)
            _strip.CapturePointer(e.Pointer);

        if (ActiveVideo is { } vp && e.Pointer.PointerDeviceType != PointerDeviceType.Touch)
        {
            _pointerHeldVideo = true;
            vp.BeginPointerHold();
            return;
        }
        if (ActivePhoto is { IsZoomed: true })
            _dragGesture = GestureMode.Pan;
    }

    void OnStripPointerMoved(object sender, PointerRoutedEventArgs e)
    {
        if (_dragPointerId != e.Pointer.PointerId || _pinchingPhoto || _closing || _flight != null) return;
        var pt = e.GetCurrentPoint(this).Position;
        var dx = pt.X - _dragLastPt.X;
        var dy = pt.Y - _dragLastPt.Y;
        var totalDx = pt.X - _dragDownPt.X;
        var totalDy = pt.Y - _dragDownPt.Y;
        _dragLastPt = pt;
        var now = Now();

        if (!_dragMoved && Math.Sqrt(totalDx * totalDx + totalDy * totalDy) > 6)
        {
            _dragMoved = true;
            if (_pointerHeldVideo) { _pointerHeldVideo = false; ActiveVideo?.CancelHold(); }
        }

        if (_dragGesture == GestureMode.Pan && ActivePhoto is { } photo)
        {
            photo.PanBy(dx, dy);
            return;
        }

        if (_dragGesture == GestureMode.None)
        {
            // Side-edge inward swipe dismiss (touch)
            if (_dragPointerType == PointerDeviceType.Touch && !_caption.IsExpanded)
            {
                var edgeW = ViewerMath.EdgeZoneWidth(_viewW);
                var nearLeft = _dragDownPt.X <= edgeW;
                var nearRight = _dragDownPt.X >= _viewW - edgeW;
                if (nearLeft || nearRight)
                {
                    var dir = nearLeft ? 1 : -1;
                    if (totalDx * dir > 6 && Math.Abs(totalDx) > Math.Abs(totalDy) * 0.9)
                    {
                        _dragGesture = GestureMode.Dismiss;
                        BeginDismissDrag(fromEdge: true, edgeDir: dir, _dragDownPt, totalDx, totalDy, now);
                        return;
                    }
                }
            }

            // Downward drag-to-dismiss on unzoomed photo or video (Mouse, Touch, Pen)
            if ((ActivePhoto is { IsZoomed: false } || ActiveVideo != null) && !_caption.IsExpanded &&
                totalDy > 8 && totalDy > Math.Abs(totalDx) * 1.15)
            {
                _dragGesture = GestureMode.Dismiss;
                BeginDismissDrag(fromEdge: false, edgeDir: 1, _dragDownPt, totalDx, totalDy, now);
                return;
            }

            // Horizontal 1:1 strip drag on unzoomed photo or video (Mouse, Touch, Pen)
            if (_items.Count > 1 && !_caption.IsExpanded &&
                Math.Abs(totalDx) > 8 && Math.Abs(totalDx) > Math.Abs(totalDy) * 1.2)
            {
                _stripMotion = null;
                _dragGesture = GestureMode.Swipe;
                _wheelSamples.Clear();
                ApplyWheelSwipeDelta(totalDx, now);
                return;
            }
            return;
        }

        if (_dragGesture == GestureMode.Dismiss)
        {
            _dismissRawX += dx;
            _dismissRawY += dy;
            UpdateDismissDrag(now, dx, dy);
        }
        else if (_dragGesture == GestureMode.Swipe)
        {
            ApplyWheelSwipeDelta(dx, now);
        }
    }

    void OnStripPointerReleased(object sender, PointerRoutedEventArgs e)
    {
        if (_dragPointerId != e.Pointer.PointerId) return;
        _dragPointerId = null;
        try { _strip.ReleasePointerCapture(e.Pointer); } catch { }
        var mode = _dragGesture;
        _dragGesture = GestureMode.None;

        if (mode == GestureMode.Dismiss)
        {
            FinishDismissDrag();
            return;
        }
        if (mode == GestureMode.Swipe)
        {
            var v = 0.0;
            if (_wheelSamples.Count > 1)
            {
                var span = Math.Max(1.0 / 60.0, _wheelSamples[^1].T - _wheelSamples[0].T);
                v = _wheelSamples.Sum(s => s.Dx) / span;
            }
            _wheelSamples.Clear();
            SettleStripSwipe(v);
            return;
        }
        if (_pointerHeldVideo)
        {
            _pointerHeldVideo = false;
            ActiveVideo?.EndPointerHold();
            return;
        }
        if (!_dragMoved && mode == GestureMode.None && ActivePhoto != null && _flight == null && !_closing)
        {
            _singleClickTimer ??= MakeSingleClickTimer();
            _singleClickTimer.Stop();
            _singleClickTimer.Start();
        }
    }

    void OnStripPointerCanceled(object sender, PointerRoutedEventArgs e)
    {
        if (_dragPointerId != e.Pointer.PointerId) return;
        try { _strip.ReleasePointerCapture(e.Pointer); } catch { }
        AbortActivePointerDrag();
    }

    void AbortActivePointerDrag()
    {
        _dragPointerId = null;
        var mode = _dragGesture;
        _dragGesture = GestureMode.None;
        if (_pointerHeldVideo) { _pointerHeldVideo = false; ActiveVideo?.CancelHold(); }
        if (mode == GestureMode.Dismiss) CancelDismissDrag(0, 0);
        else if (mode == GestureMode.Swipe) SettleStripSwipe(0);
    }

    void OnStripDoubleTapped(object sender, DoubleTappedRoutedEventArgs e)
    {
        if (_closing || _flight != null) return;
        _singleClickTimer?.Stop();
        e.Handled = true;

        if (ActiveVideo is { } vp)
        {
            vp.CancelHold();
            vp.TogglePlay(showHud: true);
            return;
        }
        if (ActivePhoto is { } photo)
            photo.ToggleDoubleTapZoom(e.GetPosition(this), Now());
    }

    DispatcherQueueTimer MakeSingleClickTimer()
    {
        var t = DispatcherQueue.CreateTimer();
        t.Interval = TimeSpan.FromMilliseconds(240);
        t.IsRepeating = false;
        t.Tick += (_, _) =>
        {
            if (_closing || ActivePhoto == null || _dragMoved || _dismiss.IsActive) return;
            _chromeHidden = !_chromeHidden;
            ApplyTransitionVisual(CurrentRestFrame());
        };
        return t;
    }

    void OnStripManipulationStarted(object sender, ManipulationStartedRoutedEventArgs e)
    {
        if (e.PointerDeviceType != PointerDeviceType.Touch || _closing || _flight != null) return;
        _pinchingPhoto = false;
    }

    void OnStripManipulationDelta(object sender, ManipulationDeltaRoutedEventArgs e)
    {
        if (e.PointerDeviceType != PointerDeviceType.Touch || _closing || _flight != null) return;
        if (ActivePhoto is { } photo && Math.Abs(e.Delta.Scale - 1.0) > 0.001)
        {
            if (!_pinchingPhoto)
            {
                _pinchingPhoto = true;
                AbortActivePointerDrag();
            }
            Point pt;
            try { pt = _strip.TransformToVisual(this).TransformPoint(e.Position); } catch { pt = e.Position; }
            photo.ZoomByFactor(e.Delta.Scale, pt);
            e.Handled = true;
        }
    }

    void OnStripManipulationCompleted(object sender, ManipulationCompletedRoutedEventArgs e)
    {
        if (e.PointerDeviceType != PointerDeviceType.Touch) return;
        _pinchingPhoto = false;
    }

    // ---- Interactive Dismiss Drag Helpers ----

    void BeginDismissDrag(bool fromEdge, int edgeDir, Point grabPoint, double initialDx, double initialDy, double now)
    {
        if (_sourceHidden) _options.ActiveMediaChanged?.Invoke(Current.MediaId);
        SetUnderlayCovered(false);
        _springBack = null;
        _stripMotion = null;
        _stripOffset = 0;
        LayoutStrip();

        _dismissFromEdge = fromEdge;
        _dismissEdgeDir = edgeDir;
        _dismissGrabPt = grabPoint;
        _dismissMedia = CurrentMediaFrame();
        _dismissRawX = initialDx;
        _dismissRawY = initialDy;
        _dismissSamples.Clear();
        UpdateDismissDrag(now, initialDx, initialDy);
        SyncNeighborVisibility();
    }

    void UpdateDismissDrag(double now, double dx, double dy)
    {
        _dismissSamples.Add((now, dx, dy));
        while (_dismissSamples.Count > 1 && now - _dismissSamples[0].T > 0.1)
            _dismissSamples.RemoveAt(0);
        _dismiss = ViewerMath.EvaluateDismiss(
            _dismissMedia, _dismissGrabPt, _dismissRawX, _dismissRawY, _viewW, _viewH, _dismissFromEdge, _dismissEdgeDir);
        SyncNeighborVisibility();
        ApplyTransitionVisual(CurrentRestFrame());
    }

    void FinishDismissDrag(double fallbackVx = 0, double fallbackVy = 0)
    {
        double vx = fallbackVx, vy = fallbackVy;
        if (_dismissSamples.Count > 1)
        {
            var span = Math.Max(1.0 / 60.0, _dismissSamples[^1].T - _dismissSamples[0].T);
            vx = _dismissSamples.Sum(s => s.Dx) / span;
            vy = _dismissSamples.Sum(s => s.Dy) / span;
        }
        _dismissSamples.Clear();

        if (ViewerMath.ShouldCommitDismiss(_dismissRawX, _dismissRawY, vx, vy, _viewW, _viewH, _dismissFromEdge, _dismissEdgeDir))
            CloseWithVelocity(immediate: false, fromDismiss: _dismiss, velX: vx, velY: vy);
        else
            CancelDismissDrag(vx, vy);
    }

    void CancelDismissDrag(double vx, double vy)
    {
        if (!_dismiss.IsActive) return;
        var mediaCx = _dismissMedia.X + _dismissMedia.Width * 0.5;
        var mediaCy = _dismissMedia.Y + _dismissMedia.Height * 0.5;
        _springBack = new SpringBackState
        {
            CenterX = new Spring1D(_dismiss.CenterX, mediaCx, Math.Clamp(vx, -1800, 1800)),
            CenterY = new Spring1D(_dismiss.CenterY, mediaCy, Math.Clamp(vy, -1800, 1800)),
            Scale = new Spring1D(_dismiss.Scale, 1.0),
            CornerRadius = new Spring1D(_dismiss.CornerRadius, 0.0),
            Progress = new Spring1D(_dismiss.Progress, 0.0),
        };
        _lastTickTime = Now();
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
            case VirtualKey.Left:
                if (shift && ActiveVideo is { } vl) vl.SeekBy(-5);
                else Step(-1);
                break;
            case VirtualKey.Right:
                if (shift && ActiveVideo is { } vr) vr.SeekBy(5);
                else Step(1);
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
