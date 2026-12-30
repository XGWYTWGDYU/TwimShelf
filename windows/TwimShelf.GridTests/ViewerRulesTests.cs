// The media viewer's rules: when its media are turned, what Esc puts away, when the controls go,
// where things stand, and how far the page underneath scrolls for the picture to go back into it.
using TwimShelf.Controls.ViewerEngine;

namespace TwimShelf.GridTests;

static class ViewerRulesTests
{
    public static void NoPageIsTurnedWhileTheTagsAreOpen()
    {
        Assert.True(ViewerRules.CanTurnPages(tagsOpen: false), "pages turn with the tags closed");
        Assert.True(!ViewerRules.CanTurnPages(tagsOpen: true), "no page turns with the tags open");
        Assert.True(ViewerRules.OnEscape(tagsOpen: true) == ViewerRules.Escape.CloseTags, "Esc closes the tags first");
        Assert.True(ViewerRules.OnEscape(tagsOpen: false) == ViewerRules.Escape.CloseViewer, "then the viewer");
    }

    public static void StripOfThePost()
    {
        static ViewerRules.Strip Of(int photos, int videos = 0) =>
            ViewerRules.StripOf([.. Enumerable.Repeat(false, photos), .. Enumerable.Repeat(true, videos)]);
        Assert.True(Of(1) == ViewerRules.Strip.None, "one media shows nothing");
        Assert.True(Of(0, 1) == ViewerRules.Strip.None, "nor does one video");
        Assert.True(Of(2) == ViewerRules.Strip.Squares && Of(7) == ViewerRules.Strip.Squares, "2 to 7 photos are squares");
        Assert.True(Of(8) == ViewerRules.Strip.Dots, "more are dots");
        Assert.True(Of(1, 1) == ViewerRules.Strip.Dots, "with a video too");
        Assert.Equal(ViewerRules.MarkAt(-5, 100, 4), 0, "before the first mark");
        Assert.Equal(ViewerRules.MarkAt(26, 100, 4), 1, "over the second mark");
        Assert.Equal(ViewerRules.MarkAt(400, 100, 4), 3, "past the last mark");
        Assert.Equal(ViewerRules.MarkAt(10, 0, 4), 0, "before it is laid out");
    }

    public static void ControlsGoOnlyOverAPlayingVideo()
    {
        Assert.True(!ViewerRules.ControlsStay(true, false, false, false), "they go over a playing video");
        Assert.True(ViewerRules.ControlsStay(false, false, false, false), "they stay while it is paused");
        Assert.True(ViewerRules.ControlsStay(true, true, false, false), "and while the position is dragged");
        Assert.True(ViewerRules.ControlsStay(true, false, true, false), "and with the tags open");
        Assert.True(ViewerRules.ControlsStay(true, false, false, true), "and with the text open");
    }

    /// The text is never under the bar: beside it with room to spare, or above it.
    public static void TextAndBarNeverMeet()
    {
        for (double media = 320; media <= 2600; media += 7)
        {
            var bar = ViewerRules.BarWidth(media);
            Assert.True(bar <= media - 40 && bar <= 520, $"the bar keeps off the edges at {media}");
            var (width, above) = ViewerRules.TextPlace(media, bar);
            if (!above) Assert.True(20 + width <= (media - bar) / 2 - 20, $"text beside the bar at {media}");
            var tags = ViewerRules.TagsWidth(media);
            Assert.True(tags is >= 220 and <= 300 && media - tags >= 100, $"tags leave room at {media}");
        }
        Assert.True(!ViewerRules.TextPlace(700, null).AboveBar, "a photo has no bar to stand above");
    }

    public static void ThePageScrollsToTheMediaTheViewerClosesOn()
    {
        Assert.True(ViewerRules.ScrollFor(300, 200, 100, 900) == null, "on screen: nothing moves");
        Assert.Close(ViewerRules.ScrollFor(50, 200, 100, 900) ?? -1, 38, 0.01, "above: its top");
        Assert.Close(ViewerRules.ScrollFor(1000, 200, 100, 900) ?? -1, 412, 0.01, "below: just all of it");
        Assert.Close(ViewerRules.ScrollFor(2000, 1200, 100, 900) ?? -1, 1988, 0.01, "taller than the page: from its top");
        Assert.True(ViewerRules.ScrollFor(50, 1200, 100, 900) == null, "a tall one that fills the page stays");
    }

    public static void TimesWhileDragging()
    {
        Assert.Equal(ViewerRules.ExactTime(65.3), "01:05.30");
        Assert.Equal(ViewerRules.ExactTime(3725.3), "1:02:05.30");
        Assert.Equal(ViewerRules.ExactTime(double.NaN), "00:00.00");
        Assert.Equal(ViewerRules.TimeLeft(10, 75), "\u221201:05");
        Assert.Equal(ViewerRules.TimeLeft(80, 75), "\u221200:00");
    }
}
