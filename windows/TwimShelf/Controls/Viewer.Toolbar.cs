// What stands around the media: the buttons, the post's text, the video's bar, the tags.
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

    void ApplyTheme()
    {
        SyncFavoriteButton();
        StyleNavButton(_prev);
        StyleNavButton(_next);
        _caption.ApplyTheme();
    }

    static void StyleNavButton(Button b)
    {
        ((FontIcon)b.Content).Foreground = new SolidColorBrush(Colors.White);
        var idle = ViewerButtons.Acrylic(0x20, 0.66, 0.72);
        var hover = ViewerButtons.Acrylic(0x32, 0.74, 0.78);
        var press = ViewerButtons.Acrylic(0x18, 0.78, 0.82);
        var stroke = new SolidColorBrush(Windows.UI.Color.FromArgb(0x28, 255, 255, 255));
        var strokeHover = new SolidColorBrush(Windows.UI.Color.FromArgb(0x3C, 255, 255, 255));
        b.Background = idle;
        b.BorderBrush = stroke;
        b.Resources["ButtonBackgroundPointerOver"] = hover;
        b.Resources["ButtonBackgroundPressed"] = press;
        b.Resources["ButtonBorderBrushPointerOver"] = strokeHover;
        b.Resources["ButtonBorderBrushPressed"] = stroke;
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

    /// The post's media around the one on screen: the first and the last.
    (int First, int Last) PostRange()
    {
        var post = Current.PostId;
        int lo = _index, hi = _index;
        if (string.IsNullOrEmpty(post) || Current.IsLoose()) return (lo, hi);
        while (lo > 0 && _items[lo - 1].PostId == post) lo--;
        while (hi < _items.Count - 1 && _items[hi + 1].PostId == post) hi++;
        return (lo, hi);
    }

    void UpdateChrome()
    {
        var item = Current;
        HoldMedia(item.MediaId);
        // a video whose original is not here yet is the player too, over its preview
        _bar.Visibility = item.IsVideo ? Visibility.Visible : Visibility.Collapsed;
        if (ActiveVideo is { } vp) _bar.Show(vp);
        SyncTurning();
        SyncFavoriteButton();
        ShowTags(TagsOf(item));
        if (_tagsRead != item.MediaId) { _tagsRead = item.MediaId; _ = ReadTags(); }
        // (moved to the trash with its tags open: they are the next one's now)
        if (_tagsOpen && _tagsPanel?.MediaId != item.MediaId) FillTags();
        LayoutChrome();
        if (_flight == null) ApplyTransitionVisual(CurrentRestFrame());
    }

    /// The arrows and the post's other media: not while the tags are open.
    void SyncTurning()
    {
        _prev.Visibility = CanTurn && _index > 0 ? Visibility.Visible : Visibility.Collapsed;
        _next.Visibility = CanTurn && _index < _items.Count - 1 ? Visibility.Visible : Visibility.Collapsed;
        var (first, last) = PostRange();
        if (CanTurn) _postStrip.Show(_items.GetRange(first, last - first + 1), _index - first, _viewW - 40);
        else _postStrip.Visibility = Visibility.Collapsed;
        _caption.SetItem(Current);
    }

    /// Where the bar, the text and the buttons stand in the room there is.
    void LayoutChrome()
    {
        double? bar = Current.IsVideo ? ViewerRules.BarWidth(_viewW) : null;
        if (bar is { } w) _bar.Width = w;
        var (width, above) = ViewerRules.TextPlace(_viewW, bar);
        _caption.Place(width, above ? BarBottom + ViewerVideoBar.DragHeight + 8 : 20);
        _caption.SetMaxExpandedHeight(_viewH * 0.45);
    }

    /// To another media of the post at once (the dots): no sliding.
    void JumpTo(int i)
    {
        if (_closing || !CanTurn || i == _index || i < 0 || i >= _items.Count) return;
        FinishOpening();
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

    void SetUnderlayCovered(bool covered)
    {
        if (_underlayCovered == covered) return;
        _underlayCovered = covered;
        _options.UnderlayCoveredChanged?.Invoke(covered);
    }

    bool IsFavorite(FeedItem item) => _favoriteOverrides.TryGetValue(item.MediaId, out var v) ? v : item.Favorite;

    void SyncFavoriteButton()
    {
        // (what is in the trash is neither a favorite nor tagged)
        _favorite.Visibility = _tagsButton.Visibility = _options.Place != Place.Trash ? Visibility.Visible : Visibility.Collapsed;
        var fav = IsFavorite(Current);
        ViewerButtons.Say(_favorite, fav ? "\uE735" : "\uE734", fav ? L("common.unfavorite") : L("common.favorite"),
            new SolidColorBrush(fav ? Windows.UI.Color.FromArgb(255, 245, 184, 0) : Colors.White));
    }

    async void ToggleFavorite()
    {
        if (_options.Place == Place.Trash) return;
        var item = Current;
        var next = !IsFavorite(item);
        _favoriteOverrides[item.MediaId] = next;
        SyncFavoriteButton();
        try
        {
            await TlCore.Run(() => TlCore.Action(next ? ActionKind.Favorite : ActionKind.Unfavorite, [item.MediaId]));
            _ = LibraryModel.Current.Refresh();
        }
        catch
        {
            _favoriteOverrides[item.MediaId] = !next;
            SyncFavoriteButton();
        }
    }

    // ---- the controls while a video plays ----

    void ApplyChromeOpacity()
    {
        _chromeLayer.Opacity = _chromeShown * _controlsShown;
        _chromeLayer.IsHitTestVisible = !_closing && !_controlsResting;
        _panel.Opacity = _chromeShown;
    }

    /// Something happened (the mouse moved, a key, a tap): everything shows, for a while.
    void WakeControls()
    {
        _lastActive = Now();
        if (!_controlsResting) return;
        _controlsResting = false;
        ApplyChromeOpacity();
    }

    void TickControls(double now, double dt)
    {
        _bar.Tick(dt, Animated);
        if (_closing) return;
        var stay = ViewerRules.ControlsStay(ActiveVideo?.IsPlaying == true, _bar.Scrubbing, _tagsOpen, _caption.IsExpanded);
        if (stay) WakeControls();
        else if (!_controlsResting && now - _lastActive >= ViewerRules.RestAfter)
        {
            // (a menu opened from a button here)
            if (MenuOpen) _lastActive = now;
            else { _controlsResting = true; ApplyChromeOpacity(); }
        }
        var to = _controlsResting ? 0.0 : 1.0;
        if (_controlsShown == to) return;
        var step = Animated ? dt / (_controlsResting ? 0.3 : 0.12) : 1;
        _controlsShown = to > _controlsShown ? Math.Min(to, _controlsShown + step) : Math.Max(to, _controlsShown - step);
        ApplyChromeOpacity();
    }

    bool MenuOpen => XamlRoot != null && VisualTreeHelper.GetOpenPopupsForXamlRoot(XamlRoot).Any(p => p.Child is not ToolTip);

    // ---- the tags beside the media ----

    /// The tags as last read (the list the viewer opened with may be behind).
    IReadOnlyList<TagView> TagsOf(FeedItem item) => _tagsNow.GetValueOrDefault(item.MediaId) ?? item.Tags;

    async Task ReadTags()
    {
        var item = Current;
        List<TagView> now;
        try { now = await TlCore.Run(() => TlCore.MediaTags(item.MediaId)); }
        catch { return; }
        if (_host == null) return;
        _tagsNow[item.MediaId] = now;
        if (Current.MediaId != item.MediaId) return;
        ShowTags(now);
        _tagsPanel?.Show(now);
    }

    void OnLibraryChanged() => _ = ReadTags();

    void ShowTags(IReadOnlyList<TagView> tags)
    {
        _tagsCount.Text = tags.Count.ToString(CultureInfo.CurrentCulture);
        _tagsCount.Visibility = tags.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(_tagsButton, L("format.labelValue", L("viewer.tags"), _tagsCount.Text));
    }

    void SetTags(bool open)
    {
        if (_closing || open == _tagsOpen || open && (_options.Place == Place.Trash || _dismiss.IsActive)) return;
        // no page stays halfway: it belongs to the tags from here on
        FinishOpening();
        AbortActivePointerDrag();
        EndWheelSwipe(velocityScale: 0);
        FinishStripMotion();
        _tagsOpen = open;
        if (open) { FillTags(); _panel.Visibility = Visibility.Visible; }
        else Focus(FocusState.Programmatic);
        SyncTurning();
        WakeControls();
    }

    void FillTags()
    {
        var host = new CardMenuHost(
            OnlyAuthor: (_, _) => { },
            OnlyLabel: label => LibraryModel.Current.ShowInBrowse(new FeedFilter { Labels = [label] }),
            AddTerm: LibraryModel.Current.SearchInBrowse);
        _tagsPanel = new ViewerTagsPanel(Current, TagsOf(Current), host, () => SetTags(false), ReadTags)
        {
            Width = ViewerRules.TagsWidth(ActualWidth) - 1,
            HorizontalAlignment = HorizontalAlignment.Left,
        };
        _panel.Child = _tagsPanel;
    }

    /// The panel slides in from the right edge and the media makes room for it.
    void TickTags(double dt)
    {
        var to = _tagsOpen ? 1.0 : 0.0;
        if (_tagsShown == to || _closing) return;
        var step = Animated ? dt / 0.22 : 1;
        _tagsShown = to > _tagsShown ? Math.Min(to, _tagsShown + step) : Math.Max(to, _tagsShown - step);
        SizeTags();
        if (_tagsShown > 0) return;
        _panel.Visibility = Visibility.Collapsed;
        _panel.Child = null;
        _tagsPanel = null;
    }

    void SizeTags()
    {
        var w = ViewerRules.TagsWidth(ActualWidth);
        if (_tagsPanel != null) _tagsPanel.Width = w - 1;
        _panel.Width = w * ViewerMath.EaseOutCubic(_tagsShown);
    }

    // ---- UI Builders ----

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
}
