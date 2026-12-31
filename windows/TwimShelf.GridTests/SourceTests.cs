// What the app's sources must not go back to.
using System.Runtime.CompilerServices;

namespace TwimShelf.GridTests;

static class SourceTests
{
    /// The sidebar folded, a widest width left the right side of every settings page empty.
    public static void SettingsFillTheWindow()
    {
        var page = File.ReadAllText(Path.Combine(Path.GetDirectoryName(Here())!, "..", "TwimShelf", "Pages", "Settings", "SettingsPage.cs"));
        Assert.True(!page.Contains("MaxWidth"), "the settings pages have no widest width");
    }

    /// A menu without a side of its own opens above its button: at the window's top, over the title bar.
    public static void MenusAtTheTopOpenDownwards()
    {
        var page = File.ReadAllText(Path.Combine(Path.GetDirectoryName(Here())!, "..", "TwimShelf", "Pages", "GridPage.cs"));
        var menu = page[page.IndexOf("MenuFlyout MoreMenu()", StringComparison.Ordinal)..];
        Assert.True(menu[..menu.IndexOf("if (Bin)", StringComparison.Ordinal)].Contains("FlyoutPlacementMode.Bottom"), "the grid's More menu");
    }

    /// Play and pause are never drawn as outlines, anywhere in the app.
    public static void NoOutlinedPlayOrPause()
    {
        var app = Path.Combine(Path.GetDirectoryName(Here())!, "..", "TwimShelf");
        string[] outlined = ["\\u" + "E768", "\\u" + "E769", ((char)0xE768).ToString(), ((char)0xE769).ToString()];
        var files = Directory.EnumerateFiles(app, "*.*", SearchOption.AllDirectories)
            .Where(f => f.EndsWith(".cs") || f.EndsWith(".xaml")).ToList();
        Assert.True(files.Count > 50, "the app's sources are there");
        foreach (var f in files)
        {
            var text = File.ReadAllText(f);
            foreach (var g in outlined) Assert.True(!text.Contains(g, StringComparison.OrdinalIgnoreCase), $"{Path.GetFileName(f)} uses PlayGlyphs");
        }
    }

    static string Here([CallerFilePath] string path = "") => path;
}
