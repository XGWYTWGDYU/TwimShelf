// What the media viewer does, apart from how it is drawn (no XAML here: the tests link this file).
using System.Globalization;

namespace TwimShelf.Controls.ViewerEngine;

public static class ViewerRules
{
    /// The media are not turned while the tags are open: the tags belong to the one on screen.
    public static bool CanTurnPages(bool tagsOpen) => !tagsOpen;

    public enum Escape { CloseTags, CloseViewer }
    /// Esc puts the tags away first, then the viewer.
    public static Escape OnEscape(bool tagsOpen) => tagsOpen ? Escape.CloseTags : Escape.CloseViewer;

    // ---- where the media is among its post's ----

    public enum Strip { None, Squares, Dots }
    public const int MaxSquares = 7;

    /// One media shows nothing; a few photos are small squares; many, or any video, dots.
    public static Strip StripOf(IReadOnlyList<bool> videos) =>
        videos.Count < 2 ? Strip.None
        : videos.Count <= MaxSquares && !videos.Contains(true) ? Strip.Squares
        : Strip.Dots;

    /// The media under a pointer sliding along `count` marks that share `width`.
    public static int MarkAt(double x, double width, int count) =>
        width <= 0 ? 0 : Math.Clamp((int)Math.Floor(x / width * count), 0, count - 1);

    // ---- the controls going while a video plays ----

    public const double RestAfter = 2.0;

    /// Only over a video that plays, with its text closed and no tags beside it, do the controls go.
    public static bool ControlsStay(bool videoPlaying, bool scrubbing, bool tagsOpen, bool textOpen) =>
        !videoPlaying || scrubbing || tagsOpen || textOpen;

    // ---- where things go in a window ----

    /// The width of the tags beside the media. A narrow window gives them less, never the media nothing.
    public static double TagsWidth(double available) => Math.Min(300, Math.Max(220, Math.Round(available * 0.45)));

    /// The video's bar in a media area this wide.
    public static double BarWidth(double media) => Math.Min(520, Math.Max(0, media - 40));

    /// The post's text at the bottom left: beside the bar where there is room for it, else above.
    public static (double Width, bool AboveBar) TextPlace(double media, double? bar)
    {
        if (bar is not { } b) return (680, false);
        var beside = (media - b) / 2 - 20 - 24;
        return beside >= 260 ? (Math.Min(680, beside), false) : (680, true);
    }

    // ---- bringing a card back on screen for the media the viewer closes on ----

    /// Where the page has to begin so that the media (at `top`, `height` tall) is on screen; null
    /// when it is already. As little as possible is scrolled; one taller than the page shows from its top.
    public static double? ScrollFor(double top, double height, double visibleTop, double visibleBottom, double margin = 12)
    {
        var room = visibleBottom - visibleTop;
        if (room <= 0) return null;
        if (height + margin * 2 > room)
            // (part of a tall one is enough, when that part is most of the page)
            return Math.Min(top + height, visibleBottom) - Math.Max(top, visibleTop) >= room * 0.6 ? null : top - margin;
        if (top < visibleTop) return top - margin;
        if (top + height > visibleBottom) return top + height + margin - room;
        return null;
    }

    // ---- the video's time while it is dragged ----

    /// "01:05.30", or "1:02:05.30" from an hour on: the exact place.
    public static string ExactTime(double seconds)
    {
        var hundredths = (long)Math.Floor((double.IsFinite(seconds) && seconds > 0 ? seconds : 0) * 100 + 1e-6);
        var whole = hundredths / 100;
        var h = whole / 3600;
        return string.Create(CultureInfo.InvariantCulture, $"{(h > 0 ? h + ":" : "")}{whole / 60 % 60:00}:{whole % 60:00}.{hundredths % 100:00}");
    }

    /// What is left: "−01:05".
    public static string TimeLeft(double seconds, double duration)
    {
        var left = (long)Math.Max(0, Math.Round((double.IsFinite(duration) ? duration : 0) - seconds));
        var h = left / 3600;
        return string.Create(CultureInfo.InvariantCulture, $"\u2212{(h > 0 ? h + ":" : "")}{left / 60 % 60:00}:{left % 60:00}");
    }
}
