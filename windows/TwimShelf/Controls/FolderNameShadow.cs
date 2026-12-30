// The name on a folder's cover. The picture stays as it is: only the letters have a shadow, to be
// read on a light picture. Without a picture the name is ordinary text.
using System.Numerics;
using Microsoft.UI.Composition;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Hosting;
using Microsoft.UI.Xaml.Media;

namespace TwimShelf.Controls;

public sealed class FolderNameShadow
{
    readonly TextBlock _label;
    readonly DropShadow _shadow;
    readonly SpriteVisual _visual;

    /// `host` lies behind `label`, at the same place.
    public FolderNameShadow(Border host, TextBlock label)
    {
        _label = label;
        var compositor = ElementCompositionPreview.GetElementVisual(host).Compositor;
        _shadow = compositor.CreateDropShadow();
        _shadow.Color = Microsoft.UI.Colors.Black;
        _shadow.Opacity = 0.9f;
        _shadow.BlurRadius = 5;
        _shadow.Offset = new Vector3(0, 1, 0);
        _visual = compositor.CreateSpriteVisual();
        _visual.Shadow = _shadow;
        _visual.IsVisible = false;
        ElementCompositionPreview.SetElementChildVisual(host, _visual);
        label.SizeChanged += (_, _) => Fit();
    }

    public void OnPicture(bool on)
    {
        if (on) _label.Foreground = new SolidColorBrush(Microsoft.UI.Colors.White);
        else _label.ClearValue(TextBlock.ForegroundProperty);
        _visual.IsVisible = on;
        if (on) Fit();
    }

    void Fit()
    {
        var size = new Vector2((float)_label.ActualWidth, (float)_label.ActualHeight);
        if (size.X <= 0 || size.Y <= 0) return;
        // the host has no size of its own and sits on the name's bottom left corner
        _visual.Size = size;
        _visual.Offset = new Vector3(0, -size.Y, 0);
        _shadow.Mask = _label.GetAlphaMask();
    }
}
