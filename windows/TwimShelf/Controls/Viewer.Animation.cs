// The viewer opening out of its tile or card and closing back into it, and its frame loop.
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

        var chromeVisible = !(Current.IsVideo && _videoIdle);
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
}
