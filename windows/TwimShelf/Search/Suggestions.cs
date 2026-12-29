// What the search field suggests while typing. The core says which rows there are, in which order,
// and what the field holds once one is chosen (core/src/search/suggest.rs); the words are the app's.
using TwimShelf.Core;
using TwimShelf.Services;
using static TwimShelf.Services.Strings;

namespace TwimShelf.Search;

public enum SuggestionKind { Keyword, Term, Tag, Folder, History, ClearHistory, Empty }
public enum SuggestionTint { Accent, Folder, Secondary, Exclude }

/// Name: the tag, folder or recent search it is about. Then: the field once it is chosen.
public sealed record Suggestion(string Id, SuggestionKind Kind, string Name, string Label, string? Detail, string Glyph, SuggestionTint Tint, SuggestedField? Then)
{
    public bool Destructive => Kind == SuggestionKind.ClearHistory;
}

public sealed record SuggestionSection(string Title, List<Suggestion> Rows);

public static class Suggestions
{
    const string Minus = "", FolderGlyph = "", TagGlyph = "", Clock = "", Clear = "", Magnifier = "";

    /// `text` is all the text beside the capsules; the suggestions are for its word being typed.
    public static List<SuggestionSection> Sections(string text, IReadOnlyList<string> keys, IReadOnlyList<string> history) =>
        [.. TlCore.SearchSuggest(new() { Keys = [.. keys], Text = text, History = [.. history] })
            .Select(s => new SuggestionSection(Title(s.Id), [.. s.Rows.Select(r => Row(r, s.Id))]))];

    /// The library's tags and folders, read again (as the field opens; off the UI thread).
    public static Task Reload() => TlCore.Run(() => TlCore.SearchSuggest(new() { Reload = true }));

    static string Title(string section) => section switch
    {
        "conditions" => L("search.section.conditions"),
        "exclude" => L("search.section.exclude"),
        "content" => L("search.section.content"),
        "folders" => L("search.section.folders"),
        "recent" => L("search.section.recent"),
        "pick_folder" => L("search.section.pickFolder"),
        _ => L("search.section.pickExcludedFolder"),
    };

    static Suggestion Row(SuggestedRow r, string section)
    {
        var keyword = r.Kind == "keyword" ? SearchKeyword.Values.First(k => k.Id == r.Name) : null;
        var x = r.Excluded;
        string Count() => L("search.row.mediaCount", r.Count ?? 0);
        var (kind, label, detail, glyph, tint) = r.Kind switch
        {
            "keyword" => (SuggestionKind.Keyword, x ? "−" + keyword!.Word : keyword!.Word, x ? keyword.ExcludeHint : keyword.Hint, keyword.Glyph, SuggestionTint.Accent),
            "term" => (SuggestionKind.Term, L(x ? "search.row.exclude" : "search.row.searchFor", r.Name), null, Magnifier, SuggestionTint.Accent),
            "tag" => (SuggestionKind.Tag, x ? L("search.row.excludeTag", r.Name) : r.Name, Count(), TagGlyph, SuggestionTint.Accent),
            "folder" => (SuggestionKind.Folder, r.Name, section == "folders" && !x ? L("search.row.onlyFolder", r.Count ?? 0) : Count(), FolderGlyph, SuggestionTint.Folder),
            "history" => (SuggestionKind.History, r.Name, (string?)null, Clock, SuggestionTint.Secondary),
            "clear_history" => (SuggestionKind.ClearHistory, L("search.clearHistory"), null, Clear, SuggestionTint.Accent),
            "no_folders" => (SuggestionKind.Empty, L("search.noFolders"), null, FolderGlyph, SuggestionTint.Accent),
            _ => (SuggestionKind.Empty, L("search.noMatchingFolders"), null, FolderGlyph, SuggestionTint.Accent),
        };
        if (x && kind != SuggestionKind.Empty) { tint = SuggestionTint.Exclude; if (kind != SuggestionKind.Tag) glyph = Minus; }
        return new(r.Id, kind, r.Name, label, detail, glyph, tint, r.Then);
    }
}

/// This device's recent searches (the other apps' key, at most 12, newest first).
public static class SearchHistory
{
    const string Key = "search.history";
    public static List<string> Items => Prefs.Instance.Raw(Key) is System.Text.Json.Nodes.JsonArray a ? [.. a.Select(n => (string?)n ?? "").Where(s => s.Length > 0)] : [];

    public static void Add(string value)
    {
        var text = value.Trim();
        if (text.Length == 0) return;
        var next = new[] { text }.Concat(Items.Where(s => s != text)).Take(12);
        Prefs.Instance.Set(Key, new System.Text.Json.Nodes.JsonArray([.. next.Select(s => (System.Text.Json.Nodes.JsonNode?)System.Text.Json.Nodes.JsonValue.Create(s))]), notify: false);
    }

    public static void Clear() => Prefs.Instance.Set(Key, null, notify: false);
}
