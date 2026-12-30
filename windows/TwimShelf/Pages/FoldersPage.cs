// All folders as cover tiles, like the albums in Photos (the Mac app's MacFoldersOverview): as many
// columns as the width allows (tiles 170–240), each a square cover with the name and count beneath.
// Below them 更多, as on the iPad: the media kinds and the other collections, two to a row.
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using TwimShelf.Controls;
using TwimShelf.Core;
using TwimShelf.Models;
using TwimShelf.Services;
using static TwimShelf.Services.Strings;

namespace TwimShelf.Pages;

public sealed partial class FoldersPage : UserControl, IShellPage
{
    const double Margin_ = 20, Gap = 16, MinTile = 170, Caption = 0;
    readonly LibraryModel _library;
    readonly Action<string> _open;
    readonly GridView _grid;
    readonly TextBlock _empty;
    readonly Action<Place> _openPlace;
    List<Folder> _folders = [];
    double _side = MinTile;
    bool _active = true;

    public event Action? ChromeChanged;
    public string Title => L("place.folders");
    public string Subtitle => _folders.Count == 0 ? "" : L("folders.count", _folders.Count);
    // the page's button floats over its top right corner (FloatingBar), not in the title bar
    readonly Border _bar = FloatingBar.Make();

    public FoldersPage(LibraryModel library, Action<string> open, Action<Place> openPlace)
    {
        _openPlace = openPlace;
        _library = library;
        _open = open;
        _grid = new GridView
        {
            SelectionMode = ListViewSelectionMode.None,
            IsItemClickEnabled = true,
            Padding = new Thickness(Margin_, FloatingBar.Space, Margin_, 24),
            ItemTemplate = (DataTemplate)Application.Current.Resources["FolderTileTemplate"],
        };
        _grid.ItemClick += (_, e) => _open(((Folder)e.ClickedItem).Name);
        _grid.ContainerContentChanging += OnContainer;
        _grid.SizeChanged += (_, _) => Layout();
        _grid.Loaded += (_, _) => Layout();
        _grid.RightTapped += (s, e) =>
        {
            if ((e.OriginalSource as FrameworkElement)?.DataContext is not Folder f) return;
            FolderActions.Menu(MainWindow.Current!, f.Name, () => _open(f.Name)).ShowAt(_grid, e.GetPosition(_grid));
            e.Handled = true;
        };
        _empty = new TextBlock
        {
            Text = L("folders.empty"),
            TextWrapping = TextWrapping.Wrap,
            Foreground = (Brush)Application.Current.Resources["TextFillColorSecondaryBrush"],
            Margin = new Thickness(0, 0, 0, 20),
            Visibility = Visibility.Collapsed,
        };
        _grid.Footer = new StackPanel { Margin = new Thickness(0, 8, Gap, 0), Children = { _empty, More() } };
        Content = new Grid { Children = { _grid, _bar } };
        var add = new AppBarButton { Icon = new FontIcon { Glyph = "" }, Label = L("common.newFolder") };
        add.Click += async (_, _) => { if (!_active) return; if (await FolderActions.Create(MainWindow.Current!) is { } n) _open(n); };
        var k = new Microsoft.UI.Xaml.Input.KeyboardAccelerator { Key = Windows.System.VirtualKey.N, Modifiers = Windows.System.VirtualKeyModifiers.Control | Windows.System.VirtualKeyModifiers.Shift };
        add.KeyboardAccelerators.Add(k);
        _bar.Child = new CommandBar { DefaultLabelPosition = CommandBarDefaultLabelPosition.Right, Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent), PrimaryCommands = { add } };
        _library.Changed += Reload;
        Unloaded += (_, _) => Close();
        Reload();
    }

    /// 更多: joined into one card, round at its outer corners.
    StackPanel More()
    {
        var places = Place.MediaKinds.Concat(Place.Others).ToArray();
        var rows = (places.Length + 1) / 2;
        var card = new Grid { ColumnSpacing = 3, RowSpacing = 3 };
        card.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        card.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        for (var r = 0; r < rows; r++) card.RowDefinitions.Add(new RowDefinition { Height = new GridLength(48) });
        for (var i = 0; i < places.Length; i++)
        {
            var p = places[i];
            int row = i / 2, col = i % 2;
            double Corner(bool outer) => outer ? 8 : 2;
            var button = new Button
            {
                HorizontalAlignment = HorizontalAlignment.Stretch,
                VerticalAlignment = VerticalAlignment.Stretch,
                HorizontalContentAlignment = HorizontalAlignment.Left,
                Padding = new Thickness(16, 0, 16, 0),
                CornerRadius = new CornerRadius(Corner(row == 0 && col == 0), Corner(row == 0 && col == 1), Corner(row == rows - 1 && col == 1), Corner(row == rows - 1 && col == 0)),
                Content = new StackPanel
                {
                    Orientation = Orientation.Horizontal,
                    Spacing = 14,
                    Children =
                    {
                        new FontIcon { Glyph = p.Glyph, FontSize = 16, Foreground = (Brush)Application.Current.Resources["TextFillColorSecondaryBrush"] },
                        new TextBlock { Text = p.Title, VerticalAlignment = VerticalAlignment.Center },
                    },
                },
            };
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(button, p.Title);
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetAutomationId(button, "more-" + p.Id);
            button.Click += (_, _) => _openPlace(p);
            Grid.SetRow(button, row);
            Grid.SetColumn(button, col);
            card.Children.Add(button);
        }
        var title = new TextBlock { Text = L("grid.more"), Style = (Style)Application.Current.Resources["SubtitleTextBlockStyle"], Margin = new Thickness(0, 0, 0, 10) };
        return new StackPanel { Children = { title, card } };
    }

    public void Shown()
    {
        _active = true;
        Layout();
        Reload();
    }

    public void Hidden() => _active = false;

    public void Close()
    {
        _active = false;
        _library.Changed -= Reload;
        if (!_alive.IsCancellationRequested) _alive.Cancel();
        foreach (var c in _loads.Values) c.Dispose();
        _loads.Clear();
    }

    void Reload()
    {
        _folders = _library.Folders?.Folders ?? [];
        _grid.ItemsSource = _folders;
        _empty.Visibility = _folders.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        ChromeChanged?.Invoke();
    }

    void Layout()
    {
        // tiles as wide as the columns that fit, so rows always fill the width
        var w = Math.Max(_grid.ActualWidth - 2 * Margin_ - 4, MinTile);
        var cols = Math.Max(1, (int)((w + Gap) / (MinTile + Gap)));
        var side = Math.Floor((w - Gap * (cols - 1)) / cols);
        // the panel through a cast that asks the object (As): a plain cast fails in the AOT build
        var wrap = _grid.ItemsPanelRoot is { } panel ? WinRT.CastExtensions.As<ItemsWrapGrid>(panel) : null;
        if (Math.Abs(side - _side) < 0.5 && wrap is { ItemWidth: > 0 }) return;
        _side = side;
        if (wrap != null)
        {
            wrap.ItemWidth = side + Gap;
            wrap.ItemHeight = side + Caption + Gap;
        }
        foreach (var f in _folders)
            if (CoverOf(_grid.ContainerFromItem(f)) is { } cover) cover.Width = cover.Height = _side;
    }

    static Grid? CoverOf(DependencyObject? container)
    {
        if (container == null) return null;
        try { return WinRT.CastExtensions.As<Microsoft.UI.Xaml.Controls.Primitives.SelectorItem>(container).ContentTemplateRoot as Grid; }
        catch { return null; }
    }

    void OnContainer(ListViewBase sender, ContainerContentChangingEventArgs args)
    {
        if (args.ItemContainer.ContentTemplateRoot is not Grid cover || args.Item is not Folder f) return;
        cover.Width = cover.Height = _side;
        var image = (Image)cover.Children[0];
        var glyph = (FontIcon)cover.Children[1];
        var label = (TextBlock)cover.Children[3];
        label.Text = f.Name;
        if (!_shadows.TryGetValue(label, out var shadow)) _shadows[label] = shadow = new FolderNameShadow((Border)cover.Children[2], label);
        shadow.OnPicture(false);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(args.ItemContainer, f.Name);
        image.Source = null;
        if (_loads.Remove(image, out var old)) old.Cancel();
        glyph.Visibility = f.CoverPath == null ? Visibility.Visible : Visibility.Collapsed;
        if (args.InRecycleQueue || f.CoverPath == null || f.CoverId == null) return;
        var pixels = (int)(_side * (XamlRoot?.RasterizationScale ?? 1));
        var path = f.CoverPath;
        _ = Load(image, shadow, f.CoverId, path, f.CoverVideo, pixels, Cancel(image));
    }

    // Covers still loading when the page goes (or a tile shows another folder) are cancelled:
    // nothing is made for, or set on, a tile that left. Left loading, they went on in the page that
    // was gone, and 浏览 crashed (E_UNEXPECTED inside WinUI) soon after.
    readonly Dictionary<Image, CancellationTokenSource> _loads = [];
    readonly CancellationTokenSource _alive = new();

    CancellationToken Cancel(Image image)
    {
        var c = CancellationTokenSource.CreateLinkedTokenSource(_alive.Token);
        _loads[image] = c;
        return c.Token;
    }

    readonly Dictionary<TextBlock, FolderNameShadow> _shadows = [];

    async Task Load(Image image, FolderNameShadow shadow, string id, string path, bool video, int pixels, CancellationToken cancel)
    {
        try
        {
            var src = await Thumbnails.Tile(id, path, video, pixels, cancel);
            if (src == null || cancel.IsCancellationRequested) return;
            image.Source = src;
            shadow.OnPicture(true);
        }
        catch { }
    }
}
