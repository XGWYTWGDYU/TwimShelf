// The folder page: whatever the number of folders and the width, the rows are full and what follows
// stands right under the last one.
using TwimShelf.Controls;

namespace TwimShelf.GridTests;

static class FolderLayoutTests
{
    public static void RowsFillTheWidthAndNothingIsLeftUnderThem()
    {
        const double min = 170, gap = 16;
        for (var width = 120; width <= 4000; width += 7)
        {
            var l = FolderLayout.For(width, min, gap);
            var row = l.Columns * l.Side + (l.Columns - 1) * gap;
            Assert.True(row <= width && width - row < l.Columns, $"{width}: a full row fills it");
            Assert.True(l.Columns == 1 || l.Side >= min, $"{width}: no tile is under the least size");
            Assert.True(width + gap < (l.Columns + 1) * (min + gap), $"{width}: no more would fit");
            foreach (var count in new[] { 0, 1, 2, 3, 4, 5, 6, 7, 8, 25, 26, 500 })
            {
                double bottom = 0;
                for (var i = 0; i < count; i++)
                {
                    var (x, y) = l.At(i);
                    Assert.True(x >= 0 && x + l.Side <= width, $"{width}: tile {i} is inside");
                    bottom = Math.Max(bottom, y + l.Side);
                }
                Assert.True(Math.Abs(l.Height(count) - bottom) < 0.001, $"{width}: {count} folders take the height of their rows");
            }
        }
    }
}
