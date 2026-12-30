// Where the media on screen is among its post's: a few photos are small squares, many or any video
// are dots. A press goes to that media; the pointer, kept down, slides through them.
using Microsoft.UI;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using TwimShelf.Core;
using TwimShelf.Services;

namespace TwimShelf.Controls.ViewerEngine;

public sealed partial class ViewerPostStrip : UserControl
{
    const double Side = 40, Gap = 6, DotCell = 14;

    readonly StackPanel _row = new() { Orientation = Orientation.Horizontal, Background = new SolidColorBrush(Colors.Transparent) };
    readonly TextBlock _count = new() { FontSize = 13, FontWeight = FontWeights.SemiBold, Foreground = new SolidColorBrush(Colors.White), Visibility = Visibility.Collapsed };
    readonly List<Border> _marks = [];
    List<string> _ids = [];
    ViewerRules.Strip _kind;
    int _current;
    bool _sliding, _tight;
    CancellationTokenSource? _loading;

    public event Action<int>? Selected;

    public ViewerPostStrip()
    {
        HorizontalAlignment = HorizontalAlignment.Left;
        Content = new Grid { Children = { _row, _count } };
        AutomationProperties.SetAutomationId(this, "photoCounter");
        Unloaded += (_, _) => _loading?.Cancel();
        _row.PointerPressed += (_, e) =>
        {
            var p = e.GetCurrentPoint(_row);
            if (_tight || e.Pointer.PointerDeviceType == Microsoft.UI.Input.PointerDeviceType.Mouse && !p.Properties.IsLeftButtonPressed) return;
            _sliding = _row.CapturePointer(e.Pointer);
            To(p.Position.X);
            e.Handled = true;
        };
        _row.PointerMoved += (_, e) => { if (_sliding) To(e.GetCurrentPoint(_row).Position.X); };
        _row.PointerReleased += (_, e) => { _sliding = false; _row.ReleasePointerCapture(e.Pointer); e.Handled = true; };
        _row.PointerCaptureLost += (_, _) => _sliding = false;
        // (a tap here is not one on the text below)
        Tapped += (_, e) => e.Handled = true;
    }

    void To(double x)
    {
        var i = ViewerRules.MarkAt(x, _row.ActualWidth, _marks.Count);
        if (i != _current) Selected?.Invoke(i);
    }

    /// `room`: the width there is; more dots than it takes become "12 / 80".
    public void Show(IReadOnlyList<FeedItem> media, int current, double room)
    {
        _kind = ViewerRules.StripOf([.. media.Select(m => m.IsVideo)]);
        Visibility = _kind == ViewerRules.Strip.None ? Visibility.Collapsed : Visibility.Visible;
        if (_kind == ViewerRules.Strip.None) return;
        if (!_ids.SequenceEqual(media.Select(m => m.MediaId))) Build(media);
        _current = current;
        _tight = _kind == ViewerRules.Strip.Dots && media.Count * DotCell > room;
        _row.Visibility = _tight ? Visibility.Collapsed : Visibility.Visible;
        _count.Visibility = _tight ? Visibility.Visible : Visibility.Collapsed;
        _count.Text = $"{current + 1} / {media.Count}";
        AutomationProperties.SetName(this, _count.Text);
        for (var i = 0; i < _marks.Count; i++)
        {
            var on = i == current;
            if (_kind == ViewerRules.Strip.Squares)
            {
                _marks[i].Opacity = on ? 1 : 0.6;
                _marks[i].BorderBrush = new SolidColorBrush(on ? Colors.White : Colors.Transparent);
            }
            else _marks[i].Child.Opacity = on ? 1 : 0.4;
        }
    }

    void Build(IReadOnlyList<FeedItem> media)
    {
        _loading?.Cancel();
        var cancel = _loading = new CancellationTokenSource();
        _ids = [.. media.Select(m => m.MediaId)];
        _marks.Clear();
        _row.Children.Clear();
        foreach (var m in media)
        {
            Border mark;
            // (each mark is as wide as its share of the row, the gap in it: the pointer slides over them evenly)
            if (_kind == ViewerRules.Strip.Squares)
            {
                var picture = new ImageBrush { Stretch = Stretch.UniformToFill };
                mark = new Border
                {
                    Width = Side, Height = Side, Margin = new Thickness(0, 0, Gap, 0),
                    CornerRadius = new CornerRadius(6), BorderThickness = new Thickness(2),
                    BackgroundSizing = BackgroundSizing.OuterBorderEdge, Background = picture,
                };
                _ = Load(picture, m, cancel.Token);
            }
            else
                mark = new Border
                {
                    Width = DotCell, Height = 20, Background = new SolidColorBrush(Colors.Transparent),
                    Child = new Microsoft.UI.Xaml.Shapes.Ellipse { Width = 7, Height = 7, Fill = new SolidColorBrush(Colors.White) },
                };
            _marks.Add(mark);
            _row.Children.Add(mark);
        }
    }

    static async Task Load(ImageBrush into, FeedItem m, CancellationToken cancel)
    {
        try
        {
            var src = await Thumbnails.Tile(m.MediaId, m.Path, m.IsVideo, 96, cancel);
            if (src != null && !cancel.IsCancellationRequested) into.ImageSource = src;
        }
        catch { }
    }
}
