namespace TwimShelf.Controls;

/// Where the folder page's square tiles go in a width: as many columns as fit at the least size,
/// the tiles as wide as fills the row, and exactly the height their rows take.
public readonly record struct FolderLayout(double Side, int Columns, double Gap)
{
    public static FolderLayout For(double width, double minSide, double gap)
    {
        var columns = Math.Max(1, (int)((width + gap) / (minSide + gap)));
        return new(Math.Max(1, Math.Floor((width - gap * (columns - 1)) / columns)), columns, gap);
    }

    public (double X, double Y) At(int index) => (index % Columns * (Side + Gap), index / Columns * (Side + Gap));

    public double Height(int count) => count <= 0 ? 0 : ((count - 1) / Columns + 1) * (Side + Gap) - Gap;
}
