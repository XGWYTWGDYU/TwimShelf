// The strip of pages: which are loaded, and moving from one to the next.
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
    /// The tags are of the media on screen: it stays while they are open.
    bool CanTurn => ViewerRules.CanTurnPages(_tagsOpen);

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
                vp.StateChanged += () => { if (ReferenceEquals(ActiveVideo, vp)) _bar.Show(vp); };
                vp.UserActivity += WakeControls;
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
        }
        else
        {
            ActivePhoto?.BecameCurrent();
        }
        WakeControls();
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
        if (_closing || _items.Count == 0 || !CanTurn) return;
        FinishOpening();
        FinishStripMotion();
        if (_index + delta < 0 || _index + delta >= _items.Count)
        {
            BounceStrip(delta);
            return;
        }
        AnimateStrip(-delta * Stride, 0.28, () => CommitStrip(delta));
    }

    /// The opening zoom ends here at once: something is to happen to what it brings.
    void FinishOpening()
    {
        if (_flight is { Closing: false })
        {
            _flight = null;
            if (!_sourceHidden) { _sourceHidden = true; _options.ActiveMediaChanged?.Invoke(Current.MediaId); }
            SyncNeighborVisibility();
            ApplyTransitionVisual(CurrentRestFrame());
            SetUnderlayCovered(true);
        }
    }

    void BounceStrip(int delta) =>
        AnimateStrip(-delta * 30.0, 0.12, () => AnimateStrip(0, 0.22, null));

    void SettleStripSwipe(double velocityPxPerSec)
    {
        var (d, dur) = ViewerMath.SettleStrip(_stripOffset, velocityPxPerSec, _index, _items.Count, Stride);
        AnimateStrip(-d * Stride, dur, () => CommitStrip(d));
    }
}
