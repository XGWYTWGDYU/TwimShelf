// A settings card's click that is never lost. Now and then WinUI takes the mouse capture from the
// card in the very moment it is pressed (nothing in the app asks for it), and a button that lost its
// capture ignores the release: the card is hovered, pressed, and nothing happens. The press and the
// release still arrive, so the click is made here from them, for that case alone.
using CommunityToolkit.WinUI.Controls;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Input;

namespace TwimShelf.Controls;

public static class CardClick
{
    public static void OnClick(this SettingsCard card, Action action)
    {
        uint? pressed = null;
        var lost = false;
        card.Click += (_, _) => { pressed = null; action(); };
        card.AddHandler(UIElement.PointerPressedEvent, new PointerEventHandler((_, e) =>
        {
            lost = false;
            pressed = e.Pointer.PointerDeviceType == PointerDeviceType.Mouse && e.GetCurrentPoint(card).Properties.IsLeftButtonPressed ? e.Pointer.PointerId : null;
        }), true);
        card.AddHandler(UIElement.PointerCaptureLostEvent, new PointerEventHandler((_, e) =>
        {
            // the card's own capture, not that of a control inside it
            if (ReferenceEquals(e.OriginalSource, card) && e.Pointer.PointerId == pressed) lost = true;
        }), true);
        card.AddHandler(UIElement.PointerReleasedEvent, new PointerEventHandler((_, e) =>
        {
            var missed = lost && e.Pointer.PointerId == pressed;
            pressed = null;
            if (!missed || !card.IsLoaded || !card.IsEnabled || !card.IsClickEnabled) return;
            var at = e.GetCurrentPoint(card).Position;
            if (at.X < 0 || at.Y < 0 || at.X > card.ActualWidth || at.Y > card.ActualHeight) return;
            action();
        }), true);
    }
}
