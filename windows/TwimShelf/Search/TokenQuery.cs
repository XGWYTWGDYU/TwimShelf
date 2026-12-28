// The search field as a query: condition capsules (视频, 标签, 我的 …, a folder; "-用户" to take one
// away) and the words typed beside them ("-word" to leave out, "long hair" in quotes as one). What
// they mean is decided by the core, the same for every app (core/src/search.rs); these are its
// answers. Keys carry both, the words as "t:" keys, so a search is handed around as one list.
using System.Globalization;
using System.Text;
using System.Text.Json.Nodes;
using TwimShelf.Core;
using TwimShelf.Services;
using static TwimShelf.Services.Strings;

namespace TwimShelf.Search;

/// A condition word of the search field, as the core lists it for the app's language.
/// Key: that of its capsule; Excludable: whether it means something with a minus.
public sealed record SearchKeyword(string Id, string Key, bool Excludable, string Word, List<string> Aliases)
{
    static readonly Lazy<List<SearchKeyword>> All = new(TlCore.SearchConditions);
    public static IReadOnlyList<SearchKeyword> Values => All.Value;

    // i18n-keys: search.kw.*
    public string Hint => L($"search.kw.{Id}.hint");
    public string ExcludeHint => L($"search.kw.{Id}.exclude");
    public bool MatchesPrefix(string q) => Aliases.Prepend(Word).Any(s => s.ToLowerInvariant().StartsWith(q));

    public string Glyph => Id switch
    {
        "tags" => "\uE8EC",
        "text" => "\uE8D2",
        "author" => "\uE77B",
        "mine" => "\uE77B",
        "ai" => "\uE945",
        "common" => "\uE73E",
        "all" => "\uF0E2",
        "video" => "\uE714",
        "photo" => "\uEB9F",
        "folder" => "\uE8B7",
        "recent" => "\uE823",
        "external" => "\uE896",
        "album" => "\uE8F1",
        "favorite" => "\uE735",
        "reviewed" => "\uE73E",
        "unreviewed" => "\uE7BA",
        "damaged" => "\uE7BA",
        _ => "",
    };
}

/// One word of the text: as written, what it searches for, whether it has a minus.
public sealed class SearchWord
{
    public string Written { get; init; } = "";
    public string Term { get; init; } = "";
    public bool Negated { get; init; }
}

/// What the core reads in a search (`Reading` in core/src/search.rs).
public sealed class SearchReading
{
    public List<string> Keys { get; init; } = [];
    public List<SearchWord> Words { get; init; } = [];
    public SearchWord Typed { get; init; } = new();
    public List<string> Terms { get; init; } = [];
    public SearchScope Scope { get; init; } = SearchScope.Both;
    public SearchFields Fields { get; init; } = new() { Tags = true, Text = true, Author = true };
    public FeedFilter Filter { get; init; } = new();
    public bool Contradictory { get; init; }
}

/// Capsules and the text beside them, after a condition was taken out of the text.
public sealed class SearchSplit
{
    public List<string> Keys { get; init; } = [];
    public string Rest { get; init; } = "";
}

public sealed class SearchParts
{
    public List<string> Keys { get; init; } = [];
    public List<string> Words { get; init; } = [];
}

public sealed class TokenQuery
{
    readonly SearchReading _reading;
    TokenQuery(SearchReading reading) => _reading = reading;

    /// Nothing searched.
    public TokenQuery() : this(new SearchReading()) { }

    /// The capsules and the words of text beside them.
    public static TokenQuery WithText(IReadOnlyList<string> keys, string text) =>
        keys.Count == 0 && text.Length == 0 ? new() : new(TlCore.SearchRead(keys, text));

    /// A whole typed search (its conditions become capsules, the rest words).
    public static TokenQuery Parse(string text) => new(TlCore.SearchParse(text));

    public IReadOnlyList<string> Keys => _reading.Keys;
    /// The finished words of the text, and the one being typed ("" when a space ended it).
    public IReadOnlyList<SearchWord> Words => _reading.Words;
    public SearchWord Typed => _reading.Typed;
    public IReadOnlyList<string> Terms => _reading.Terms;
    /// It asks for something and its opposite: nothing can match, no need to ask.
    public bool IsContradictory => _reading.Contradictory;

    /// Built even for a contradiction: the caller returns nothing without asking the core then.
    public FeedRequest Request(bool newestFirst = false, bool wholePosts = false) => new()
    {
        Terms = _reading.Terms,
        Scope = _reading.Scope,
        NewestFirst = newestFirst,
        Fields = _reading.Fields,
        Filter = _reading.Filter,
        WholePosts = wholePosts,
    };

    public SearchMarks Marks => new(_reading.Terms, _reading.Fields);

    const string PendingFolder = "p:folder";
    public static string TermKey(string term) => "t:" + term;
    public static string FolderKey(string name) => "d:" + name;
    public static bool IsExcluded(string key) => key.StartsWith('-');
    /// "文件夹" (or "-文件夹") still waiting for its name.
    public static bool IsPendingFolder(string? key) => key is PendingFolder or "-" + PendingFolder;

    /// What a filter asks for, as capsules.
    public static List<string> KeysFor(FeedFilter f) => TlCore.SearchKeysFor(f);

    /// old with the capsules of added: none twice, one folder (and one of 已认可 / 未认可) at a time.
    public static List<string> Adding(IEnumerable<string> added, IEnumerable<string> old) => TlCore.SearchAdd(added, old);

    /// Typed text after a space: every finished word that is a condition becomes a capsule, the
    /// other words stay. null when nothing became a capsule (the text is left as it is).
    public static SearchSplit? Split(string text, IEnumerable<string> existing) => TlCore.SearchSplit(existing, text);

    /// Keys split into conditions and words ("t:猫" → "猫", "-t:猫" → "-猫").
    public static SearchParts Separate(IEnumerable<string> keys) => TlCore.SearchSeparate(keys);

    /// text with add at the end as finished words (none twice); the word being typed is kept
    /// before them only when keepTyped.
    public static string Appending(IEnumerable<string> add, string text, bool keepTyped = true) => TlCore.SearchAppend(add, text, keepTyped);

    /// The search written out as one would type it (for the history).
    public static string Written(IEnumerable<string> keys, string text) => TlCore.SearchWrite(keys, text).Trim();

    public static string Title(string key)
    {
        var bare = IsExcluded(key) ? key[1..] : key;
        if (bare.StartsWith("t:")) return bare[2..];
        if (bare.StartsWith("d:")) return L("search.token.folder", bare[2..]);
        if (bare == PendingFolder) return L("search.token.folderPending");
        return SearchKeyword.Values.FirstOrDefault(k => k.Key == bare)?.Word ?? bare;
    }

    public static string Spoken(string key) => IsExcluded(key) ? L("search.token.excluded", Title(key)) : Title(key);
}

public sealed class SearchMarks(IReadOnlyList<string> terms, SearchFields fields)
{
    public static readonly SearchMarks None = new([], new SearchFields { Tags = true, Text = true, Author = true });
    public IReadOnlyList<string> Terms { get; } = terms;
    public IReadOnlyList<string> Tags => fields.Tags || (!fields.Text && !fields.Author) ? Terms : [];
    public IReadOnlyList<string> Text => fields.Text ? Terms : [];
    public IReadOnlyList<string> Author => fields.Author ? Terms : [];

    static string Fold(string value)
    {
        var source = value.Replace('ﾞ', '゛').Replace('ﾟ', '゜');   // i18n-exempt: characters the parser recognizes, not text
        var d = source.Normalize(NormalizationForm.FormKD).ToLowerInvariant();
        var sb = new StringBuilder(d.Length);
        foreach (var c in d) if (c < '̀' || c > 'ͯ') sb.Append(c);
        return sb.ToString().Replace("ß", "ss").Replace('ς', 'σ');
    }

    /// Where the terms are in text: case, width and accents folded, mapped back to whole characters.
    public static List<(int Start, int End)> Ranges(IReadOnlyList<string> terms, string text)
    {
        if (terms.Count == 0 || text.Length == 0) return [];
        var buffer = new StringBuilder();
        var starts = new List<int>();
        var ends = new List<int>();
        var e = StringInfo.GetTextElementEnumerator(text);
        while (e.MoveNext())
        {
            var g = (string)e.Current;
            var offset = e.ElementIndex;
            IEnumerable<string> pieces = g.Contains('ﾞ') || g.Contains('ﾟ') ? g.Select(c => c.ToString()) : [g];   // i18n-exempt: characters the parser recognizes, not text
            foreach (var piece in pieces)
            {
                var folded = Fold(piece);
                buffer.Append(folded);
                for (var i = 0; i < folded.Length; i++) { starts.Add(offset); ends.Add(offset + piece.Length); }
                offset += piece.Length;
            }
        }
        var haystack = buffer.ToString();
        var ranges = new List<(int, int)>();
        foreach (var term in terms.Select(s => s.Trim()).Where(s => s.Length > 0).Distinct())
        {
            var needle = Fold(term);
            if (needle.Length == 0) continue;
            var from = 0;
            while (from < haystack.Length)
            {
                var found = haystack.IndexOf(needle, from, StringComparison.Ordinal);
                if (found < 0) break;
                var end = found + needle.Length;
                if (end < haystack.Length && haystack[end] is '゙' or '゚') { from = end; continue; }   // i18n-exempt: characters the parser recognizes, not text
                ranges.Add((starts[found], ends[end - 1]));
                from = end;
            }
        }
        ranges.Sort();
        var merged = new List<(int Start, int End)>();
        foreach (var r in ranges)
        {
            if (merged.Count > 0 && r.Item1 < merged[^1].End) merged[^1] = (merged[^1].Start, Math.Max(r.Item2, merged[^1].End));
            else merged.Add(r);
        }
        return merged;
    }
}

/// Random feed order from the system's generator, as the other apps' FeedOrder: each media (or post)
/// gets a random rank the first time it is seen and keeps it until the next reshuffle.
public sealed class FeedOrder
{
    readonly Dictionary<string, long> _rank = [];
    static long Draw() => System.Security.Cryptography.RandomNumberGenerator.GetInt32(int.MaxValue) * (long)int.MaxValue + System.Security.Cryptography.RandomNumberGenerator.GetInt32(int.MaxValue);

    public void Reshuffle() => _rank.Clear();

    /// Posts in the order of items (the core's), each post's media in their order.
    public static List<List<FeedItem>> PostsInPlace(IEnumerable<FeedItem> items)
    {
        var byPost = new Dictionary<string, List<FeedItem>>();
        var order = new List<List<FeedItem>>();
        foreach (var i in items)
        {
            if (!byPost.TryGetValue(i.PostId, out var list)) { list = []; byPost[i.PostId] = list; order.Add(list); }
            list.Add(i);
        }
        foreach (var m in order) m.Sort((a, b) => a.Ordinal.CompareTo(b.Ordinal));
        return order;
    }

    /// Posts, each with one random rank of its own (never "the best of its media").
    public List<List<FeedItem>> Posts(IEnumerable<FeedItem> items)
    {
        var byPost = PostsInPlace(items);
        long Rank(string k) => _rank.TryGetValue(k, out var r) ? r : _rank[k] = Draw();
        return [.. byPost.Select(p => (Rank("post:" + p[0].PostId), p)).OrderBy(x => x.Item1).Select(x => x.p)];
    }

    public List<FeedItem> Apply(IEnumerable<FeedItem> items)
    {
        long Rank(string k) => _rank.TryGetValue(k, out var r) ? r : _rank[k] = Draw();
        return [.. items.Select(i => (Rank(i.MediaId), i)).OrderBy(x => x.Item1).Select(x => x.i)];
    }
}
