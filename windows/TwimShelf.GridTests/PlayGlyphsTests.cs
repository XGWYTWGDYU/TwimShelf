// Play and pause are never drawn as outlines, anywhere in the app.
using System.Runtime.CompilerServices;

namespace TwimShelf.GridTests;

static class PlayGlyphsTests
{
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
