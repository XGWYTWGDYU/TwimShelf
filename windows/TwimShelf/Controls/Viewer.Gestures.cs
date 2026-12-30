// The mouse, wheel, trackpad and touch on the viewer.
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
        if (_items.Count <= 1 || !CanTurn) return;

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
            if (_items.Count > 1 && CanTurn && !_caption.IsExpanded &&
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
}
