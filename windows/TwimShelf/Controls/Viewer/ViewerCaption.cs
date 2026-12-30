// Expandable post caption over the bottom of the unified viewer (matching Apple PostCaptionView,
// Web Caption.tsx, and Flutter _Caption): author + @handle, body text truncated to 3 lines, click
// to expand into a scrollable selectable view with post date and "收起". Loose media or posts
// without author/text show nothing.
using System.Globalization;
using System.Text.RegularExpressions;
using Microsoft.UI;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using TwimShelf.Core;
using static TwimShelf.Services.Strings;

namespace TwimShelf.Controls.ViewerEngine;

public sealed partial class ViewerCaption : UserControl
{
    readonly StackPanel _root = new() { Spacing = 4, MaxWidth = 680, HorizontalAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Bottom, Background = new SolidColorBrush(Colors.Transparent) };
    /// The shade under the text, over the whole width; the media there is still the media.
    readonly Border _shade = new() { IsHitTestVisible = false };
    /// Above the author and the text: where the media is among its post's.
    readonly Border _header = new() { Margin = new Thickness(0, 0, 0, 6) };
    readonly StackPanel _by = new() { Orientation = Orientation.Horizontal, Spacing = 4 };
    readonly Button _link;
    Uri? _url;
    readonly TextBlock _author = new() { FontSize = 14, VerticalAlignment = VerticalAlignment.Center, FontWeight = FontWeights.SemiBold, TextTrimming = TextTrimming.CharacterEllipsis, MaxLines = 1 };
    readonly TextBlock _collapsed = new()
    {
        FontSize = 14,
        TextWrapping = TextWrapping.Wrap,
        MaxLines = 3,
        TextTrimming = TextTrimming.CharacterEllipsis,
        LineHeight = 20,
    };
    readonly ScrollViewer _expandedScroll = new()
    {
        VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
        HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
        Visibility = Visibility.Collapsed,
    };
    readonly StackPanel _expandedBody = new() { Spacing = 6 };
    readonly TextBlock _expandedText = new()
    {
        FontSize = 14,
        TextWrapping = TextWrapping.Wrap,
        IsTextSelectionEnabled = true,
        LineHeight = 20,
    };
    readonly TextBlock _date = new()
    {
        FontSize = 12,
    };
    readonly TextBlock _toggleHint = new()
    {
        FontSize = 12,
        FontWeight = FontWeights.SemiBold,
        Visibility = Visibility.Collapsed,
    };

    string? _postId;
    bool _expanded;
    bool _hasText;
    double _maxExpandedHeight = 320;

    public bool IsExpanded => _expanded;

    public ViewerCaption()
    {
        _expandedBody.Children.Add(_expandedText);
        _expandedBody.Children.Add(_date);
        _expandedScroll.Content = _expandedBody;
        _root.Children.Add(_header);
        _link = ViewerButtons.Icon("\uE8A7", L("download.failed.openPost"), () => { if (_url != null) _ = Windows.System.Launcher.LaunchUriAsync(_url); }, "viewerPostLink");
        _link.Width = _link.Height = 26;
        ((FontIcon)_link.Content).FontSize = 12;
        _by.Children.Add(_author);
        _by.Children.Add(_link);
        _root.Children.Add(_by);
        _root.Children.Add(_collapsed);
        _root.Children.Add(_expandedScroll);
        _root.Children.Add(_toggleHint);

        var wrap = new Grid { Children = { _shade, _root } };
        _root.Tapped += OnTapped;
        _root.DoubleTapped += (_, e) => e.Handled = true;
        _root.PointerPressed += (_, e) => e.Handled = true;
        _root.PointerWheelChanged += (_, e) => { if (_expanded) e.Handled = true; };
        _collapsed.IsTextTrimmedChanged += (_, _) => UpdateHint();
        _collapsed.SizeChanged += (_, _) => UpdateHint();

        Content = wrap;
        Visibility = Visibility.Collapsed;
        Loaded += (_, _) => ApplyTheme();
        ActualThemeChanged += (_, _) => ApplyTheme();
        ApplyTheme();
    }

    public void ApplyTheme()
    {
        var primary = new SolidColorBrush(Colors.White);
        var secondary = new SolidColorBrush(Windows.UI.Color.FromArgb(0xB3, 255, 255, 255));
        var hint = new SolidColorBrush(Windows.UI.Color.FromArgb(0xCC, 255, 255, 255));
        _author.Foreground = primary;
        _collapsed.Foreground = primary;
        _expandedText.Foreground = primary;
        _date.Foreground = secondary;
        _toggleHint.Foreground = hint;
        // Tall, gentle bottom black gradient scrim matching X's media caption overlay (no glass/card box).
        var scrim = new LinearGradientBrush
        {
            StartPoint = new Windows.Foundation.Point(0, 0),
            EndPoint = new Windows.Foundation.Point(0, 1),
        };
        scrim.GradientStops.Add(new GradientStop { Color = Windows.UI.Color.FromArgb(0x00, 0, 0, 0), Offset = 0.0 });
        scrim.GradientStops.Add(new GradientStop { Color = Windows.UI.Color.FromArgb(0x38, 0, 0, 0), Offset = 0.38 });
        scrim.GradientStops.Add(new GradientStop { Color = Windows.UI.Color.FromArgb(0x7A, 0, 0, 0), Offset = 1.0 });
        _shade.Background = scrim;
    }

    public static bool Shows(FeedItem? item)
    {
        if (item == null || item.IsLoose()) return false;
        return !string.IsNullOrEmpty(item.Text) || !string.IsNullOrEmpty(item.Url) || !string.IsNullOrEmpty(item.AuthorName) || !string.IsNullOrEmpty(item.ScreenName);
    }

    public void SetMaxExpandedHeight(double height)
    {
        _maxExpandedHeight = Math.Max(120, height);
        _expandedScroll.MaxHeight = _maxExpandedHeight;
    }

    /// The most of the width the text takes, and the room under it (the video's bar).
    public void Place(double width, double bottom)
    {
        _root.MaxWidth = width;
        _root.Margin = new Thickness(20, 56, 20, bottom);
    }

    /// `header`: above the text; it shows even when the post has no text.
    public UIElement Header { set => _header.Child = value; }

    public void SetItem(FeedItem item)
    {
        var shows = Shows(item);
        Visibility = shows || _header.Child is { Visibility: Visibility.Visible } ? Visibility.Visible : Visibility.Collapsed;
        _shade.Visibility = shows ? Visibility.Visible : Visibility.Collapsed;
        if (_postId != item.PostId) _expanded = false;
        _postId = item.PostId;

        var authorParts = new List<string>(2);
        if (shows && !string.IsNullOrEmpty(item.AuthorName)) authorParts.Add(item.AuthorName);
        if (shows && !string.IsNullOrEmpty(item.ScreenName)) authorParts.Add("@" + item.ScreenName);
        _author.Text = string.Join("  ", authorParts);
        _url = shows && Uri.TryCreate(item.Url, UriKind.Absolute, out var u) && u.Scheme is "http" or "https" ? u : null;
        _link.Visibility = _url != null ? Visibility.Visible : Visibility.Collapsed;
        ToolTipService.SetToolTip(_link, item.Url);
        _by.Visibility = authorParts.Count > 0 || _url != null ? Visibility.Visible : Visibility.Collapsed;

        var text = shows ? item.Text ?? "" : "";
        _hasText = text.Length > 0;
        if (_collapsed.Text != text) { _collapsed.Text = text; _expandedText.Text = text; }

        var dateStr = FormatDate(item.CreatedAt);
        _date.Text = dateStr ?? "";
        _date.Visibility = string.IsNullOrEmpty(dateStr) ? Visibility.Collapsed : Visibility.Visible;

        ApplyExpandedState();
    }

    public void Collapse()
    {
        if (!_expanded) return;
        _expanded = false;
        ApplyExpandedState();
    }

    void OnTapped(object sender, TappedRoutedEventArgs e)
    {
        e.Handled = true;
        if (!_hasText) return;
        if (_expanded || _collapsed.IsTextTrimmed || !string.IsNullOrEmpty(_date.Text))
        {
            _expanded = !_expanded;
            ApplyExpandedState();
        }
    }

    void ApplyExpandedState()
    {
        _collapsed.Visibility = _hasText && !_expanded ? Visibility.Visible : Visibility.Collapsed;
        _expandedScroll.Visibility = _hasText && _expanded ? Visibility.Visible : Visibility.Collapsed;
        _expandedScroll.MaxHeight = _maxExpandedHeight;
        UpdateHint();
    }

    void UpdateHint()
    {
        if (!_hasText)
        {
            _toggleHint.Visibility = Visibility.Collapsed;
            return;
        }
        if (_expanded)
        {
            _toggleHint.Text = L("caption.less");
            _toggleHint.Visibility = Visibility.Visible;
        }
        else if (_collapsed.IsTextTrimmed)
        {
            _toggleHint.Text = L("caption.more");
            _toggleHint.Visibility = Visibility.Visible;
        }
        else
        {
            _toggleHint.Visibility = Visibility.Collapsed;
        }
    }

    [GeneratedRegex(@"^\w{3} (\w{3}) (\d{1,2}) (\d\d:\d\d:\d\d) ([+-]\d{4}) (\d{4})$")]
    private static partial Regex TwitterDateRegex();

    static string? FormatDate(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw)) return null;
        var s = raw.Trim();
        DateTimeOffset dto;
        var m = TwitterDateRegex().Match(s);
        if (m.Success)
        {
            var reformatted = $"{m.Groups[1].Value} {m.Groups[2].Value} {m.Groups[5].Value} {m.Groups[3].Value} {m.Groups[4].Value}";
            if (!DateTimeOffset.TryParseExact(reformatted, "MMM d yyyy HH:mm:ss zzz", CultureInfo.InvariantCulture, DateTimeStyles.None, out dto))
                return null;
        }
        else if (double.TryParse(s, NumberStyles.Float, CultureInfo.InvariantCulture, out var num) && num > 1e9)
        {
            var ms = num > 1e12 ? (long)num : (long)(num * 1000.0);
            dto = DateTimeOffset.FromUnixTimeMilliseconds(ms);
        }
        else if (!DateTimeOffset.TryParse(s, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out dto))
        {
            return null;
        }
        return dto.ToLocalTime().ToString("f", CultureInfo.CurrentCulture);
    }
}
