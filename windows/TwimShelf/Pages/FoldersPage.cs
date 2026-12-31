// All folders as cover tiles, like the albums in Photos (the Mac app's MacFoldersOverview): as many
// columns as the width allows (FolderLayout), each a square cover with the name on it. They are laid
// out here: a GridView guessed its height, which left an empty row above 更多, and framed the tile
// under the pointer.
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
    const double Margin_ = 20, Gap = 16, MinTile = 170;
    readonly LibraryModel _library;
    readonly Action<string> _open;
    readonly ScrollViewer _scroll;
    readonly Canvas _tiles = new();
    readonly Dictionary<string, Tile> _byName = [];
    readonly TextBlock _empty;
    readonly Action<Place> _openPlace;
    List<Folder> _folders = [];
    FolderLayout _layout = FolderLayout.For(MinTile, MinTile, Gap);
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
        _empty = new TextBlock
        {
            Text = L("folders.empty"),
            TextWrapping = TextWrapping.Wrap,
            Foreground = (Brush)Application.Current.Resources["TextFillColorSecondaryBrush"],
            Visibility = Visibility.Collapsed,
        };
        var more = More();
        more.Margin = new Thickness(0, 24, 0, 0);
        _scroll = new ScrollViewer
        {
            Content = new StackPanel { Margin = new Thickness(Margin_, FloatingBar.Space, Margin_, 24), Children = { _tiles, _empty, more } },
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
        };
        _scroll.SizeChanged += (_, _) => Layout();
        _scroll.ViewChanged += (_, _) => LoadCovers();
        Content = new Grid { Children = { _scroll, _bar } };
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
    }

    void Reload()
    {
        _folders = _library.Folders?.Folders ?? [];
        var names = _folders.Select(f => f.Name).ToHashSet();
        foreach (var gone in _byName.Keys.Where(n => !names.Contains(n)).ToList())
        {
            _byName[gone].Load?.Cancel();
            _tiles.Children.Remove(_byName[gone].Button);
            _byName.Remove(gone);
        }
        foreach (var f in _folders)
        {
            if (!_byName.TryGetValue(f.Name, out var tile))
            {
                _byName[f.Name] = tile = new Tile(f, () => _open(f.Name));
                _tiles.Children.Add(tile.Button);
            }
            tile.Show(f);
        }
        _empty.Visibility = _folders.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        Layout();
        ChromeChanged?.Invoke();
    }

    void Layout()
    {
        var width = _scroll.ActualWidth - 2 * Margin_;
        if (width > 0) _layout = FolderLayout.For(width, MinTile, Gap);
        for (var i = 0; i < _folders.Count; i++)
        {
            var button = _byName[_folders[i].Name].Button;
            var (x, y) = _layout.At(i);
            button.Width = button.Height = _layout.Side;
            button.TabIndex = i;
            Canvas.SetLeft(button, x);
            Canvas.SetTop(button, y);
        }
        _tiles.Height = _layout.Height(_folders.Count);
        LoadCovers();
    }

    /// The covers of the tiles in the window, and a screen before and after it.
    void LoadCovers()
    {
        if (_scroll.ActualHeight <= 0) return;
        var top = _scroll.VerticalOffset - FloatingBar.Space - _scroll.ActualHeight;
        var bottom = top + 3 * _scroll.ActualHeight;
        var pixels = (int)(_layout.Side * (XamlRoot?.RasterizationScale ?? 1));
        for (var i = 0; i < _folders.Count; i++)
        {
            var y = _layout.At(i).Y;
            if (y + _layout.Side >= top && y <= bottom) _byName[_folders[i].Name].LoadCover(pixels, _alive.Token);
        }
    }

    // Covers still loading when the page goes (or a tile gets another cover) are cancelled: nothing
    // is set on a tile that left. Left loading, they went on in the page that was gone, and 浏览
    // crashed (E_UNEXPECTED inside WinUI) soon after.
    readonly CancellationTokenSource _alive = new();

    /// One folder's cover with its name: a button that looks the same under the pointer.
    sealed class Tile
    {
        public readonly Button Button;
        public CancellationTokenSource? Load { get; private set; }
        readonly Image _image;
        readonly FontIcon _glyph;
        readonly FolderNameShadow _shadow;
        Folder _folder;
        bool _asked, _missing;

        public Tile(Folder folder, Action open)
        {
            _folder = folder;
            var cover = WinRT.CastExtensions.As<Grid>(((DataTemplate)Application.Current.Resources["FolderTileTemplate"]).LoadContent());
            _image = (Image)cover.Children[0];
            _glyph = (FontIcon)cover.Children[1];
            var label = (TextBlock)cover.Children[3];
            label.Text = folder.Name;
            _shadow = new FolderNameShadow((Border)cover.Children[2], label);
            var none = new SolidColorBrush(Microsoft.UI.Colors.Transparent);
            Button = new Button
            {
                Content = cover,
                Padding = new Thickness(0),
                BorderThickness = new Thickness(0),
                CornerRadius = new CornerRadius(10),
                Background = none,
                HorizontalContentAlignment = HorizontalAlignment.Stretch,
                VerticalContentAlignment = VerticalAlignment.Stretch,
            };
            Button.Resources["ButtonBackgroundPointerOver"] = none;
            Button.Resources["ButtonBackgroundPressed"] = none;
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(Button, folder.Name);
            Button.Click += (_, _) => open();
            Button.RightTapped += (_, e) =>
            {
                FolderActions.Menu(MainWindow.Current!, _folder.Name, open).ShowAt(Button, e.GetPosition(Button));
                e.Handled = true;
            };
            _glyph.Visibility = folder.CoverPath == null ? Visibility.Visible : Visibility.Collapsed;
        }

        /// The folder as it is now: another cover is loaded anew, the same one stays.
        public void Show(Folder folder)
        {
            var same = folder.CoverId == _folder.CoverId && folder.CoverPath == _folder.CoverPath;
            _folder = folder;
            // (a cover that could not be had is asked for again when the library changes)
            if (same && !_missing) return;
            Load?.Cancel();
            _asked = _missing = false;
            _image.Source = null;
            _shadow.OnPicture(false);
            _glyph.Visibility = folder.CoverPath == null ? Visibility.Visible : Visibility.Collapsed;
        }

        public async void LoadCover(int pixels, CancellationToken page)
        {
            if (_asked || _folder.CoverPath is not { } path || _folder.CoverId is not { } id || page.IsCancellationRequested) return;
            _asked = true;
            var load = Load = CancellationTokenSource.CreateLinkedTokenSource(page);
            try
            {
                var picture = await Thumbnails.Tile(id, path, _folder.CoverVideo, pixels, load.Token);
                if (load.IsCancellationRequested) return;
                _missing = picture == null;
                if (picture == null) return;
                _image.Source = picture;
                _shadow.OnPicture(true);
            }
            catch { if (!load.IsCancellationRequested) _missing = true; }
        }
    }
}
