// The Rust core, called through its C ABI (Native.g.cs). Complex values cross as UTF-8 JSON in an
// {"ok": …} / {"error": "…"} envelope; every returned string is freed with tl_string_free. The
// same calls as flutter/tl_core/lib/tl_core.dart. Calls block: the UI runs them with Task.Run
// (the *Async helpers), as the Flutter app runs them in another isolate.
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization.Metadata;

namespace TwimShelf.Core;

public sealed class CoreException(string message) : Exception(message);

/// Why the core could not tag a picture: Kind is badUrl, http, noModel, empty, invalidResponse,
/// transport, timeout, cancelled, unreadable, badTags, noTags, noGpu or engine.
public sealed class AiException(string kind, int? status, string detail) : Exception(kind)
{
    public string Kind { get; } = kind;
    public int? Status { get; } = status;
    public string Detail { get; } = detail;
}

/// A thumbnail the core could not decode (handled without reading a localized message).
public sealed class ThumbnailNotDecodableException() : Exception("not_decodable");

public static unsafe class TlCore
{
    static CoreJson J => CoreJson.Default;

    // ---- envelope -------------------------------------------------------------------------

    static JsonElement Ok(nint p)
    {
        if (p == 0) throw new CoreException("core.noResult");
        try
        {
            var bytes = MemoryMarshal.CreateReadOnlySpanFromNullTerminated((byte*)p).ToArray();
            using var doc = JsonDocument.Parse(bytes);
            var root = doc.RootElement;
            if (root.TryGetProperty("error", out var e)) throw new CoreException(e.GetString() ?? "");
            if (!root.TryGetProperty("ok", out var ok)) throw new CoreException("core.emptyResult");
            return ok.Clone();
        }
        finally
        {
            Native.tl_string_free(p);
        }
    }

    static T Ok<T>(nint p, JsonTypeInfo<T> type) => Ok(p).Deserialize(type)!;

    /// [Ok], with an [AiException] for what the tagging functions report (core/src/ai/error.rs).
    static JsonElement OkAi(nint p)
    {
        if (p == 0) throw new CoreException("core.noResult");
        try
        {
            var bytes = MemoryMarshal.CreateReadOnlySpanFromNullTerminated((byte*)p).ToArray();
            using var doc = JsonDocument.Parse(bytes);
            var root = doc.RootElement;
            if (root.TryGetProperty("ai", out var ai))
            {
                var kind = ai.TryGetProperty("kind", out var k) ? k.GetString() ?? "engine" : "engine";
                int? status = ai.TryGetProperty("status", out var st) && st.ValueKind == JsonValueKind.Number ? st.GetInt32() : null;
                var detail = ai.TryGetProperty("detail", out var d) ? d.GetString() ?? "" : "";
                throw new AiException(kind, status, detail);
            }
            if (root.TryGetProperty("error", out var e)) throw new CoreException(e.GetString() ?? "");
            if (!root.TryGetProperty("ok", out var ok)) throw new CoreException("core.emptyResult");
            return ok.Clone();
        }
        finally
        {
            Native.tl_string_free(p);
        }
    }
    static T? OkOrNull<T>(nint p, JsonTypeInfo<T> type) where T : class
    {
        var e = Ok(p);
        return e.ValueKind == JsonValueKind.Null ? null : e.Deserialize(type);
    }
    static long OkLong(nint p) => Ok(p).GetInt64();
    static string OkString(nint p) => Ok(p).GetString() ?? "";
    static string? OkStringOrNull(nint p)
    {
        var e = Ok(p);
        return e.ValueKind == JsonValueKind.Null ? null : e.GetString();
    }
    static bool OkBool(nint p) => Ok(p).GetBoolean();
    static void Done(nint p) => Ok(p);

    static string Json<T>(T value, JsonTypeInfo<T> type) => JsonSerializer.Serialize(value, type);
    static string Json(JsonNode node) => node.ToJsonString();
    public static JsonArray Strings(IEnumerable<string> v) => new(v.Select(s => (JsonNode?)JsonValue.Create(s)).ToArray());

    public static Task<T> Run<T>(Func<T> work) => Task.Run(work);
    public static Task Run(Action work) => Task.Run(work);

    // ---- library ----------------------------------------------------------------------------

    public static void SetLanguage(string tag) => Native.tl_set_language(tag);
    public static void SetAppName(string name) => Native.tl_set_app_name(name);
    public static bool Open(string dir) => Native.tl_open(dir);

    /// The feed, read in the core's compact form (PackedFeed in core/src/library/feed.rs).
    public static List<FeedItem> Feed(FeedRequest request) => UnpackFeed(Ok(Native.tl_feed_packed(Json(request, J.FeedRequest))));

    // ---- search (core/src/search/mod.rs): what the search field's capsules and words mean ----------

    static nint Search(string ask, JsonObject question)
    {
        question["ask"] = ask;
        return Native.tl_search(Json(question), Services.L10n.LanguageTag);
    }
    /// The list under the search field (core/src/search/suggest.rs).
    public static List<SuggestedSection> SearchSuggest(SuggestAsk ask) =>
        Ok(Native.tl_search_suggest(JsonSerializer.Serialize(ask, J.SuggestAsk), Services.L10n.LanguageTag), J.ListSuggestedSection);
    static T? SearchOr<T>(nint p, JsonTypeInfo<T> type) where T : class => Ok(p) is { ValueKind: not JsonValueKind.Null } e ? e.Deserialize(type) : null;

    public static List<global::TwimShelf.Search.SearchKeyword> SearchConditions() => Ok(Search("conditions", []), J.ListSearchKeyword);
    public static global::TwimShelf.Search.SearchReading SearchRead(IEnumerable<string> keys, string text) =>
        Ok(Search("read", new() { ["keys"] = Strings(keys), ["text"] = text }), J.SearchReading);
    public static global::TwimShelf.Search.SearchReading SearchParse(string text) => Ok(Search("parse", new() { ["text"] = text }), J.SearchReading);
    public static global::TwimShelf.Search.SearchSplit? SearchSplit(IEnumerable<string> keys, string text) =>
        SearchOr(Search("split", new() { ["keys"] = Strings(keys), ["text"] = text }), J.SearchSplit);
    public static global::TwimShelf.Search.SearchParts SearchSeparate(IEnumerable<string> keys) => Ok(Search("separate", new() { ["keys"] = Strings(keys) }), J.SearchParts);
    public static string SearchAppend(IEnumerable<string> add, string text, bool keepTyped) =>
        OkString(Search("append", new() { ["add"] = Strings(add), ["text"] = text, ["keep_typed"] = keepTyped }));
    public static string SearchWrite(IEnumerable<string> keys, string text) => OkString(Search("write", new() { ["keys"] = Strings(keys), ["text"] = text }));
    public static List<string> SearchAdd(IEnumerable<string> keys, IEnumerable<string> to) =>
        Ok(Search("add", new() { ["keys"] = Strings(keys), ["to"] = Strings(to) }), J.ListString);
    public static List<string> SearchKeysFor(FeedFilter filter) =>
        Ok(Search("keys_for", new() { ["filter"] = JsonSerializer.SerializeToNode(filter, J.FeedFilter) }), J.ListString);

    public static bool MediaSizesFilling() => Native.tl_media_sizes_filling();

    static List<FeedItem> UnpackFeed(JsonElement packed)
    {
        var root = packed.GetProperty("root").GetString() ?? "";
        var posts = packed.GetProperty("posts");
        var lists = new List<IReadOnlyList<TagView>>();
        foreach (var l in packed.GetProperty("tag_lists").EnumerateArray())
        {
            var tags = new List<TagView>(l.GetArrayLength());
            foreach (var t in l.EnumerateArray())
            {
                var models = new List<string>();
                foreach (var m in t[2].EnumerateArray()) models.Add(m.GetString() ?? "");
                tags.Add(new TagView { Label = t[0].GetString() ?? "", Origin = t[1].GetInt32(), Models = models });
            }
            lists.Add(tags);
        }
        var postList = posts.EnumerateArray().ToArray();
        var offloadedSet = new HashSet<int>();
        if (packed.TryGetProperty("offloaded", out var offArr) && offArr.ValueKind == JsonValueKind.Array)
            foreach (var o in offArr.EnumerateArray()) offloadedSet.Add(o.GetInt32());
        var media = packed.GetProperty("media");
        var items = new List<FeedItem>(media.GetArrayLength());
        var idx = 0;
        foreach (var f in media.EnumerateArray())
        {
            var p = postList[f[1].GetInt32()];
            var path = f[4].GetString() ?? "";
            var bad = f[6].GetString() ?? "";
            items.Add(new FeedItem
            {
                MediaId = f[0].GetString() ?? "",
                PostId = Str(p, "id") ?? "",
                Ordinal = f[2].GetInt32(),
                Kind = f[3].GetString() == "v" ? MediaKind.Video : MediaKind.Photo,
                Path = path.StartsWith('/') || path.Contains(':') ? path : root + path,
                Text = Str(p, "text"),
                AuthorName = Str(p, "author_name"),
                ScreenName = Str(p, "screen_name"),
                Url = Str(p, "url"),
                CreatedAt = Str(p, "created_at"),
                Tags = lists[f[5].GetInt32()],
                Bad = bad.Length == 0 ? null : bad,
                Recent = Bool(p, "recent"),
                Album = Bool(p, "album"),
                Favorite = f.GetArrayLength() > 9 && f[9].ValueKind == JsonValueKind.True,
                Offloaded = offloadedSet.Contains(idx),
                Width = f[7].GetInt32(),
                Height = f[8].GetInt32(),
            });
            idx++;
        }
        return items;

        static string? Str(JsonElement o, string k) => o.TryGetProperty(k, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;
        static bool Bool(JsonElement o, string k) => o.TryGetProperty(k, out var v) && v.ValueKind == JsonValueKind.True;
    }

    public static LibraryStats Stats() => Ok(Native.tl_stats(), J.LibraryStats);
    public static OffloadStatus OffloadStatus() => Ok(Native.tl_offload_status(), J.OffloadStatus);
    /// Of `ids`, those whose original is on the account's other devices (fetched before an export).
    public static List<string> OriginalsAway(IEnumerable<string> ids) => Ok(Native.tl_originals_away(Json(new JsonArray([.. ids.Select(i => (JsonNode?)JsonValue.Create(i))]))), J.ListString);
    public static OffloadSwitchResult OffloadSwitch(bool on) => Ok(Native.tl_offload_switch(on), J.OffloadSwitchResult);
    public static void OffloadSetPolicy(OffloadPolicy policy) => Done(Native.tl_offload_set_policy(Json(policy, J.OffloadPolicy)));
    public static OffloadRunResult OffloadRun() => Ok(Native.tl_offload_run(), J.OffloadRunResult);
    public static void MediaEnsure(string mediaId) => Done(Native.tl_media_ensure(mediaId));
    public static MediaEnsureStatus? MediaEnsureStatus(string mediaId) => OkOrNull(Native.tl_media_ensure_status(mediaId), J.MediaEnsureStatus);
    public static void MediaEnsureCancel(string mediaId) => Native.tl_media_ensure_cancel(mediaId);
    public static void MediaHold(string mediaId, bool held) => Native.tl_media_hold(mediaId, held);
    public static void MediaUsed(string mediaId) => Done(Native.tl_media_used(mediaId));
    public static MediaViewPath? MediaViewPath(string mediaId) => OkOrNull(Native.tl_media_view_path(mediaId), J.MediaViewPath);
    public static void StorePoster(string mediaId, string picturePath) => Done(Native.tl_store_poster(mediaId, picturePath));
    public static long Epoch() => OkLong(Native.tl_epoch());
    public static string? Setting(string key) => OkStringOrNull(Native.tl_setting(key));
    public static void SetSetting(string key, string? value) => Done(Native.tl_set_setting(key, value));
    public static void DbSnapshot(string outPath) => Done(Native.tl_db_snapshot(outPath));
    public static void Wipe(bool includeModels) => Done(Native.tl_wipe(includeModels));
    public static StorageUsage StorageUsage(Dictionary<string, List<string>> extra) => Ok(Native.tl_storage_usage(Places(extra)), J.StorageUsage);
    /// Clears groups of 存储空间 (thumbnails, cache, bin) among the app's own places; what stayed and why.
    public static List<StorageKept> StorageClear(IEnumerable<string> keys, Dictionary<string, List<string>> extra) =>
        Ok(Native.tl_storage_clear(Json(new JsonArray([.. keys.Select(k => (JsonNode?)JsonValue.Create(k))])), Places(extra)), J.ListStorageKept);
    static string Places(Dictionary<string, List<string>> extra)
    {
        var places = new JsonArray();
        foreach (var (key, paths) in extra)
            foreach (var p in paths) places.Add((JsonNode)new JsonObject { ["key"] = key, ["path"] = p });
        return Json(places);
    }

    // ---- tags -------------------------------------------------------------------------------

    public static void AddTag(string label, string mediaId, bool ai = false) => Done(Native.tl_tag(mediaId, label, (byte)(ai ? 2 : 1)));
    public static void RemoveTag(string label, string mediaId) => Done(Native.tl_untag(mediaId, label));
    /// What a media's tags are now (a list read before, such as the viewer's, may be behind).
    public static List<TagView> MediaTags(string mediaId) =>
        [.. Ok(Native.tl_media_tags(mediaId)).EnumerateArray().Select(r => new TagView { Label = r[0].GetString() ?? "", Origin = r[1].GetInt32() })];
    public static List<TagCount> AllTags() => Ok(Native.tl_all_tags(), J.ListTagCount);
    public static string RenameTag(string from, string to) => OkString(Native.tl_rename_tag(from, to));
    public static long DeleteTag(string label) => OkLong(Native.tl_delete_tag(label));
    public static long RemoveAiTags() => OkLong(Native.tl_remove_ai_tags());
    public static long TagToFolder(string label, string folder) => OkLong(Native.tl_tag_to_folder(Json(new JsonObject { ["label"] = label, ["folder"] = folder })));

    // ---- folders ----------------------------------------------------------------------------

    public static List<(string Name, long Count)> Folders() => [.. Ok(Native.tl_folders()).EnumerateArray().Select(r => (r[0].GetString() ?? "", r[1].GetInt64()))];
    public static FolderOverview FolderOverview() => Ok(Native.tl_folder_overview(), J.FolderOverview);
    public static List<string> MediaFolders(string mediaId) => Ok(Native.tl_media_folders(mediaId), J.ListString);
    public static string CreateFolder(string name) => OkString(Native.tl_create_folder(name));
    public static void DeleteFolder(string name) => Done(Native.tl_delete_folder(name));
    public static long RenameFolder(string old, string to) => OkLong(Native.tl_rename_folder(Json(new JsonObject { ["old"] = old, ["new"] = to })));
    public static long AddToFolder(string name, IEnumerable<string>? media = null, IEnumerable<string>? posts = null) =>
        OkLong(Native.tl_folder_add(Json(new JsonObject { ["name"] = name, ["media"] = Strings(media ?? []), ["posts"] = Strings(posts ?? []) })));
    public static List<string> MediaIds(string folder) => [.. Feed(new FeedRequest { Filter = new FeedFilter { Folder = folder } }).Select(i => i.MediaId)];

    // ---- actions, trash ------------------------------------------------------------------------

    public static ActionReceipt Action(ActionKind kind, IEnumerable<string>? media = null, IEnumerable<string>? posts = null, string? folder = null, string? label = null, BinSnapshot? snapshot = null)
    {
        var o = new JsonObject
        {
            ["kind"] = JsonNamingPolicy.SnakeCaseLower.ConvertName(kind.ToString()),
            ["media"] = Strings(media ?? []),
            ["posts"] = Strings(posts ?? []),
            ["folder"] = folder,
            ["label"] = label,
            ["expected"] = snapshot == null ? null : JsonNode.Parse(JsonSerializer.Serialize(snapshot, J.BinSnapshot))!["entries"]!.DeepClone(),
            ["epoch"] = snapshot?.Epoch,
        };
        return Ok(Native.tl_action(Json(o)), J.ActionReceipt);
    }
    public static long Undo(ActionReceipt receipt) => OkLong(Native.tl_action_undo(Json(receipt, J.ActionReceipt)));
    public static BinSnapshot BinSnapshot(IReadOnlyCollection<string>? media = null)
    {
        var s = Ok(Native.tl_bin_snapshot(), J.BinSnapshot);
        if (media == null) return s;
        var ids = media.ToHashSet();
        return new BinSnapshot { Entries = [.. s.Entries.Where(e => ids.Contains(e.Id))], PendingCount = 0, Epoch = s.Epoch };
    }
    public static MediaScope PostScope(string post) => Ok(Native.tl_post_scope(post), J.MediaScope);
    public static long Trash(IEnumerable<string>? media = null, string? post = null) => OkLong(Native.tl_trash(Json(new JsonObject { ["media"] = Strings(media ?? []), ["post"] = post })));
    public static long Restore(IEnumerable<string> media) => OkLong(Native.tl_trash_restore(Json(new JsonObject { ["media"] = Strings(media) })));
    public static long Purge(IEnumerable<string> media) => OkLong(Native.tl_trash_purge(Json(new JsonObject { ["media"] = Strings(media) })));
    public static long EmptyTrash() => OkLong(Native.tl_trash_empty());
    public static List<TrashItem> TrashList() => Ok(Native.tl_trash_list(), J.ListTrashItem);
    public static long TrashKeepDays() => OkLong(Native.tl_trash_keep_days());
    public static void SetTrashKeepDays(uint days) => Done(Native.tl_set_trash_keep_days(days));
    public static long ExpireTrash() => OkLong(Native.tl_trash_expire());

    // ---- downloads ----------------------------------------------------------------------------

    public static List<string> BookmarkUrls(string path) => Ok(Native.tl_parse_bookmarks(path), J.ListString);
    /// The post links in a text, each once, as https://x.com/<user>/status/<id>. Needs no library.
    public static List<string> PostLinks(string text) => Ok(Native.tl_post_links(text), J.ListString);
    /// What runs in the background, a card per kind of work (core/src/activity.rs).
    public static List<ActivityCard> Activity() => Ok(Native.tl_activity(), J.ListActivityCard);
    /// The links waiting to be downloaded, the options they go with and the download itself: {route,
    /// concurrency, intervalMs, folder, queue, phase, damaged, status}.
    public static JsonElement Outbox() => Ok(Native.tl_outbox());
    /// Changes them (core/src/download/outbox.rs, Ask); answers as Outbox.
    public static JsonElement OutboxAsk(JsonObject what) => Ok(Native.tl_outbox_ask(Json(what)));
    public static DownloadStatus? DownloadStatus() => OkOrNull(Native.tl_download_status(), J.DownloadStatus);
    public static void CancelDownload() => Native.tl_download_cancel();
    public static List<FailedLink> DownloadFailures() => Ok(Native.tl_download_failures(), J.ListFailedLink);
    /// Downloads failed links again (all when urls is null), each with the options it was asked with.
    public static long RetryDownloads(IReadOnlyList<string>? urls, int concurrency, int intervalMs) =>
        OkLong(Native.tl_download_retry(Json(new JsonObject { ["urls"] = UrlArray(urls), ["concurrency"] = concurrency, ["interval_ms"] = intervalMs })));
    /// Removes failed links from the queue (all when urls is null).
    public static long ForgetDownloads(IReadOnlyList<string>? urls) =>
        OkLong(Native.tl_download_forget(Json(new JsonObject { ["urls"] = UrlArray(urls) })));
    static JsonArray? UrlArray(IReadOnlyList<string>? urls) => urls == null ? null : Strings(urls);
    public static void SetCookies(string authToken, string ct0) => Native.tl_set_cookies(authToken, ct0);
    public static CookieCheck CheckCookies(string authToken, string ct0) => Ok(Native.tl_check_cookies(authToken, ct0), J.CookieCheck);
    public static List<CookieAccount> CookiesList() => Ok(Native.tl_cookies_list(), J.ListCookieAccount);
    public static CookieAccount CookieSave(string? id, string label, string authToken, string ct0, string? screenName = null) =>
        Ok(Native.tl_cookie_save(Json(new JsonObject
        {
            ["id"] = id,
            ["label"] = label,
            ["auth_token"] = authToken,
            ["ct0"] = ct0,
            ["screen_name"] = screenName,
        })), J.CookieAccount);
    public static bool CookieDelete(string id) => OkBool(Native.tl_cookie_delete(id));

    public static ShareStaged ShareStage(string dir, IEnumerable<string> urls, string route = "auto")
    {
        var v = Ok(Native.tl_share_stage(dir, Json(Strings(urls)), route));
        var items = new List<FeedItem>();
        foreach (var i in v.GetProperty("items").EnumerateArray()) items.Add(FeedItemFromJson(i));
        var failed = v.GetProperty("failed").EnumerateArray().Select(f => (f[0].GetString() ?? "", f[1].GetString() ?? "")).ToList();
        return new ShareStaged { Items = items, Failed = failed };
    }
    public static void SharePack(string dir, string outPath) => Done(Native.tl_share_pack(dir, outPath));

    /// Imports one share of the inbox and removes its folder.
    public static ShareTaken ShareTakeIn(string dir) => Ok(Native.tl_share_take_in(dir), J.ShareTaken);

    static FeedItem FeedItemFromJson(JsonElement j)
    {
        string? S(string k) => j.TryGetProperty(k, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;
        var tags = new List<TagView>();
        if (j.TryGetProperty("tags", out var ts) && ts.ValueKind == JsonValueKind.Array)
            foreach (var t in ts.EnumerateArray())
                tags.Add(new TagView
                {
                    Label = t.GetProperty("label").GetString() ?? "",
                    Origin = t.GetProperty("origin").GetInt32(),
                    Models = t.TryGetProperty("models", out var m) && m.ValueKind == JsonValueKind.Array ? m.EnumerateArray().Select(x => x.GetString() ?? "").ToList() : new List<string>(),
                });
        int w = 0, h = 0;
        if (j.TryGetProperty("size", out var size) && size.ValueKind == JsonValueKind.Array && size.GetArrayLength() == 2) { w = size[0].GetInt32(); h = size[1].GetInt32(); }
        return new FeedItem
        {
            MediaId = S("media_id") ?? "",
            PostId = S("post_id") ?? "",
            Ordinal = j.TryGetProperty("ordinal", out var o) ? o.GetInt32() : 0,
            Kind = S("kind") == "video" ? MediaKind.Video : MediaKind.Photo,
            Path = S("path") ?? "",
            Text = S("text"),
            AuthorName = S("author_name"),
            ScreenName = S("screen_name"),
            Url = S("url"),
            CreatedAt = S("created_at"),
            Bad = S("bad"),
            Recent = j.TryGetProperty("recent", out var r) && r.ValueKind == JsonValueKind.True,
            Album = j.TryGetProperty("album", out var a) && a.ValueKind == JsonValueKind.True,
            Favorite = j.TryGetProperty("favorite", out var fav) && fav.ValueKind == JsonValueKind.True,
            Offloaded = j.TryGetProperty("offloaded", out var off) && off.ValueKind == JsonValueKind.True,
            Tags = tags,
            Width = w,
            Height = h,
        };
    }

    // ---- import, export ----------------------------------------------------------------------

    public static ImportReport ImportPack(string path, string folder = "", string password = "") => Ok(Native.tl_import_pack_sealed(path, folder, password), J.ImportReport);
    /// Whether a pack's password (if it has one) is this one ("" = none).
    public static bool PackOpens(string path, string password) => Ok(Native.tl_pack_lock(path, password)).GetProperty("opens").GetBoolean();
    public static ImportReport ImportLooseZip(string path, string folder = "") => Ok(Native.tl_import_loose_zip(path, folder), J.ImportReport);
    /// keep: the problem files stay with the import record in the library (deleted with it).
    public static ImportReport ImportLooseDir(string dir, string? folder, bool consume, bool keep = false, bool album = true) =>
        Ok(Native.tl_import_loose_dir(Json(new JsonObject { ["dir"] = dir, ["folder"] = folder, ["consume"] = consume, ["keep"] = keep, ["album"] = album })), J.ImportReport);
    public static ImportProgress? ImportStatus() => OkOrNull(Native.tl_import_status(), J.ImportProgress);
    public static List<(string File, DateTime Date, string Source, long Issues)> ImportReports() =>
        [.. Ok(Native.tl_import_reports()).EnumerateArray().Select(r => (r[0].GetString() ?? "", DateTimeOffset.FromUnixTimeMilliseconds(r[1].GetInt64()).LocalDateTime, r[2].GetString() ?? "", r[3].GetInt64()))];
    public static ImportReport ImportReport(string path) => Ok(Native.tl_import_report(path), J.ImportReport);
    /// A record's duplicates with the library's media of the same content.
    public static List<ImportDuplicate> ImportDuplicates(string report)
    {
        static string? S(JsonElement j, string k) => j.TryGetProperty(k, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;
        return Ok(Native.tl_import_duplicates(report)).EnumerateArray().Select(d => new ImportDuplicate
        {
            Path = S(d, "path") ?? "",
            SameAs = S(d, "same_as"),
            MediaId = S(d, "media_id") ?? "",
            Item = d.TryGetProperty("item", out var i) && i.ValueKind == JsonValueKind.Object ? FeedItemFromJson(i) : null,
        }).ToList();
    }
    public static long ExportImportIssues(string report, string outZip) => OkLong(Native.tl_import_export_issues(report, outZip));
    public static DeletedReports DeleteImportReports(IEnumerable<string> files, IEnumerable<string> owned) =>
        Ok(Native.tl_delete_import_reports(Json(new JsonObject { ["reports"] = Strings(files), ["owned"] = Strings(owned) })), J.DeletedReports);

    public static ExportReport ExportMedia(IEnumerable<string> ids, string outPath, ExportOptions? options = null) =>
        Ok(Native.tl_export_media(Json(new JsonObject
        {
            ["media_ids"] = Strings(ids),
            ["out"] = outPath,
            ["options"] = JsonNode.Parse(Json(options ?? new ExportOptions(), J.ExportOptions)),
        })), J.ExportReport);
    /// Encrypted when there is a password.
    public static ExportReport ExportBackup(string outPath, string password = "") =>
        Ok(password.Length > 0 ? Native.tl_export_backup_sealed(outPath, password) : Native.tl_export_backup(outPath), J.ExportReport);
    /// A line for the core's diagnostics ("info", "warn" or "error"); works before Open.
    public static void Record(string level, string area, string message) => Native.tl_record(level, area, message);
    /// The files an export of the diagnostics would hold (Text: only its end when Cut).
    public static List<(string Name, long Bytes, string Text, bool Cut)> DiagnosticsPreview(JsonObject appInfo) =>
        [.. Ok(Native.tl_diagnostics_preview(Json(appInfo))).EnumerateArray().Select(f => (f.GetProperty("name").GetString() ?? "", f.GetProperty("bytes").GetInt64(), f.GetProperty("text").GetString() ?? "", f.GetProperty("cut").GetBoolean()))];
    public static long ExportDiagnostics(string outPath, JsonObject appInfo) => OkLong(Native.tl_export_diagnostics(outPath, Json(appInfo)));
    public static ExportProgress? ExportStatus() => OkOrNull(Native.tl_export_status(), J.ExportProgress);
    public static bool CancelExport() => OkBool(Native.tl_export_cancel());

    // ---- integrity ----------------------------------------------------------------------------

    public static RepairResult Repair(string mediaId) => OkString(Native.tl_repair(mediaId)) switch
    {
        "replaced_new" => RepairResult.ReplacedNew,
        "from_peers" => RepairResult.FromPeers,
        _ => RepairResult.Replaced,
    };
    public static string? ReportThumbnailFailed(string mediaId) => OkStringOrNull(Native.tl_report_thumbnail_failed(mediaId));

    // ---- thumbnails, images ----------------------------------------------------------------------

    public static ThumbnailResult Thumbnail(string mediaId, uint side, string cacheDir)
    {
        try { return Ok(Native.tl_thumbnail(mediaId, side, cacheDir), J.ThumbnailResult); }
        catch (CoreException e) when (e.Message == "not_decodable") { throw new ThumbnailNotDecodableException(); }
    }
    /// Warms missing square thumbnails on disk in the core's background coordinator.
    public static void WarmThumbnails(IEnumerable<string> mediaIds, uint side, string cacheDir) =>
        Done(Native.tl_thumbnails_warm(Json(Strings(mediaIds)), side, cacheDir));
    public static void CancelThumbnailsWarm() => Native.tl_thumbnails_warm_cancel();
    /// A HEIC or AVIF file as a JPEG Windows can show, at most maxSide on its long edge.
    public static string DisplayImage(string path, uint maxSide, string cacheDir) => OkString(Native.tl_display_image(path, maxSide, cacheDir));

    // ---- sync, discovery ----------------------------------------------------------------------

    public static string SyncNewAccount() => OkString(Native.tl_sync_new_account());
    public static long SyncStart(string accountKeyHex, string deviceName) => OkLong(Native.tl_sync_start(accountKeyHex, deviceName));
    public static SyncStatus SyncStatus() => Ok(Native.tl_sync_status(), J.SyncStatus);
    public static string SyncPairBegin() => OkString(Native.tl_sync_pair_begin());
    public static void SyncPairCancel() => Native.tl_sync_pair_cancel();
    public static void SyncJoin(string host, int port, string code) => Done(Native.tl_sync_join(host, (ushort)port, code));
    public static void SyncReset() => Native.tl_sync_reset();
    public static List<ModelInfo> SyncPeerModels(string host, int port) => Ok(Native.tl_sync_peer_models(host, (ushort)port), J.ListModelInfo);
    public static void SyncPullModel(string host, int port, string id, string label, ulong total) => Done(Native.tl_sync_pull_model(host, (ushort)port, id, label, total));
    public static void DiscoveryStart(string serviceType, string deviceName, string deviceKind = "") => Done(Native.tl_discovery_start(serviceType, deviceName, deviceKind));
    public static DiscoveryStatus DiscoveryStatus() => Ok(Native.tl_discovery_status(), J.DiscoveryStatus);
    public static void DiscoveryChanged() => Native.tl_discovery_changed();
    public static void DiscoveryStop() => Native.tl_discovery_stop();

    // ---- browser extension ------------------------------------------------------------------------

    /// The extension's receiver: this device's name, platform and download settings; with listen
    /// the listener starts (once). Its port, or null.
    public static int? ExtensionServe(JsonObject options)
    {
        var v = Ok(Native.tl_ext_serve(Json(options)));
        return v.ValueKind == JsonValueKind.Number ? v.GetInt32() : null;
    }
    public static ExtensionPairing ExtensionPairBegin(IEnumerable<string>? addresses = null) =>
        Ok(Native.tl_ext_pair_begin(addresses == null ? "null" : Json(Strings(addresses))), J.ExtensionPairing);
    public static void ExtensionPairCancel() => Native.tl_ext_pair_cancel();
    public static ExtensionClients ExtensionClients() => Ok(Native.tl_ext_clients(), J.ExtensionClients);
    public static bool ExtensionRemove(string id) => OkBool(Native.tl_ext_remove(id));
    public static ExtensionManagedStatus ExtensionManagedStatus() => Ok(Native.tl_ext_managed_status(), J.ExtensionManagedStatus);
    public static ExtensionUpdateCheck ExtensionManagedCheck(string repo, bool manual, long lastCheck = 0, string? skipped = null) =>
        Ok(Native.tl_ext_managed_check(Json(new JsonObject { ["repo"] = repo, ["manual"] = manual, ["last_check"] = lastCheck, ["skipped"] = skipped })), J.ExtensionUpdateCheck);
    public static ExtensionManagedStatus ExtensionManagedInstall(string repo) => Ok(Native.tl_ext_managed_install(repo), J.ExtensionManagedStatus);
    public static bool ExtensionTakeOpenSettings() => Native.tl_ext_take_open_settings();

    // ---- secrets (Windows: in the data folder, sealed by the core) -----------------------------------

    public static string SecretKey() => OkString(Native.tl_secret_key());
    public static string SecretSeal(string key, string text) => OkString(Native.tl_secret_seal(key, text));
    public static string SecretOpen(string key, string blob) => OkString(Native.tl_secret_open(key, blob));

    // ---- updates ----------------------------------------------------------------------------

    /// The newer release to offer (GitHub builds). The core decides whether it is time to look
    /// (once a day unless `manual`) and whether the version is shown (not a skipped one). Blocks
    /// on the network.
    public static UpdateCheck CheckUpdate(string repo, string current, IEnumerable<string> suffixes, string? arch, bool manual, long lastCheck, string? skipped) =>
        Ok(Native.tl_update_check(Json(new JsonObject
        {
            // the Windows app's own releases (windows-v<version>), as the version in TwimShelf.csproj
            ["repo"] = repo, ["current"] = current, ["suffixes"] = Strings(suffixes), ["flutter"] = false, ["arch"] = arch, ["product"] = "windows",
            ["manual"] = manual, ["last_check"] = lastCheck, ["skipped"] = skipped,
        })), J.UpdateCheck);
    /// At launch: removes what earlier updates left in dir (cut-off downloads, used installers).
    public static void TidyUpdates(string dir) => Done(Native.tl_update_tidy(dir));
    /// Downloads and checks the release's installer into dir; its path. Blocks.
    public static string DownloadUpdate(UpdateInfo info, string dir) => OkString(Native.tl_update_download(Json(info, J.UpdateInfo), dir));

    // ---- AI ----------------------------------------------------------------------------------

    public static void SetModelsDirectory(string dir) => Done(Native.tl_set_models_dir(dir));
    public static List<CatalogEntry> ModelCatalog(string format) => Ok(Native.tl_model_catalog(format), J.ListCatalogEntry);
    /// Where models come from: <c>huggingface</c> or <c>modelscope</c> (kept beside the models).
    public static string ModelSource() => OkString(Native.tl_model_source());
    public static void SetModelSource(string name) => Done(Native.tl_set_model_source(name));
    public static HubDevice? HubDevice() => OkOrNull(Native.tl_hub_device(), J.HubDevice);
    public static HubPage HubSearch(string format, string query, bool uncensored, string? next) =>
        Ok(Native.tl_hub_search(Json(new JsonObject { ["format"] = format, ["query"] = query, ["uncensored"] = uncensored, ["next"] = next })), J.HubPage);
    public static HubDetail HubRepo(string format, string repo) => Ok(Native.tl_hub_repo(format, repo), J.HubDetail);
    public static void HubInstall(string format, string repo, string? revision, string? weights, string? projector, long bytes, string folder) =>
        Done(Native.tl_hub_install(Json(new JsonObject
        {
            ["format"] = format, ["repo"] = repo, ["revision"] = revision, ["weights"] = weights, ["projector"] = projector, ["bytes"] = bytes, ["folder"] = folder,
        })));
    public static ModelDownloadStatus? ModelStatus() => OkOrNull(Native.tl_model_status(), J.ModelDownloadStatus);
    public static void CancelModelDownload() => Native.tl_model_cancel();
    /// What interrupted downloads left: downloading one again goes on from there.
    public static List<InterruptedModel> InterruptedModels() => Ok(Native.tl_models_interrupted(), J.ListInterruptedModel);
    public static List<ModelInfo> InstalledModels() => Ok(Native.tl_models_installed(), J.ListModelInfo);
    public static void DeleteModel(string id) => Done(Native.tl_model_delete(id));
    public static List<AiFailure> AiFailures() => Ok(Native.tl_ai_failures(), J.ListAiFailure);
    public static long AiFailuresClear() => OkLong(Native.tl_ai_failures_clear());
    public static (long Done, long Total) AiCounts()
    {
        var c = Ok(Native.tl_ai_counts(), J.ListInt64);
        return (c[0], c[1]);
    }
    // ---- the tagging queue (core/src/tagging/mod.rs)

    /// A Start: {model, title, scope: new | media | all, media, replace_old, auto}. Reads the library.
    public static TaggingStatus TaggingStart(JsonObject start) => Ok(Native.tl_tagging_start(Json(start)), J.TaggingStatus);
    /// "stop" (automatic runs too, until asked for), "cancel", "end" (blocks until the run is over), "pause", "resume".
    public static void TaggingControl(string step) => Done(Native.tl_tagging_control(step));
    /// Once it is past `seen`, or after `waitMs` (blocks meanwhile). Whoever asks answers `Wants`.
    public static TaggingStatus TaggingStatus(ulong seen, uint waitMs) => Ok(Native.tl_tagging_status(seen, waitMs, true), J.TaggingStatus);
    /// The picture the status wants (copied; null: it cannot be read).
    public static void TaggingFrame(string mediaId, string? picture) => Done(Native.tl_tagging_frame(mediaId, picture ?? ""));

    // ---- tagging with a vision model (core/src/ai): the core prepares the picture, asks the model
    // (this device's GPU, or a service) and reads the tags out of its reply


    /// The tags for one picture (a TagRequest, core/src/ai/mod.rs). Blocks: never on the UI thread.
    public static List<string> AiTag(JsonObject request) =>
        [.. OkAi(Native.tl_ai_tag(Json(request))).GetProperty("tags").EnumerateArray().Select(t => t.GetString() ?? "")];

    public static void AiCancel(string job) => Native.tl_ai_cancel(job);

    public static List<string> AiServiceModels(JsonObject service) =>
        [.. OkAi(Native.tl_ai_service_models(Json(service))).EnumerateArray().Select(t => t.GetString() ?? "")];

    /// The services the person added, the same on every device of the account: {id, name, url,
    /// model, title, host, origin}.
    public static JsonElement AiServices() => Ok(Native.tl_ai_services());
    /// Adds or changes one; an address that cannot be asked is an AiException badUrl.
    public static JsonElement AiServiceSave(JsonObject service) => OkAi(Native.tl_ai_service_save(Json(service)));
    /// One being typed, as AiServiceSave would give it back; nothing is kept.
    public static JsonElement AiServiceCheck(JsonObject service) => OkAi(Native.tl_ai_service_check(Json(service)));
    /// Removes one and its prompt (the app removes its key first).
    public static void AiServiceRemove(string id) => Done(Native.tl_ai_service_remove(id));
    /// The prompt a model tags with, as AiDefaultPrompt.
    public static JsonElement AiPrompt(string model, string language) => Ok(Native.tl_ai_prompt(model, language));
    public static void AiPromptSave(string model, JsonObject prompt) => Done(Native.tl_ai_prompt_save(model, Json(prompt)));
    /// The tagger to use here: `current` while it is there, else one of the installed (null: none).
    public static string? AiTagger(string? current)
    {
        var r = Ok(Native.tl_ai_tagger(current ?? "", 0));
        return r.ValueKind == JsonValueKind.String ? r.GetString() : null;
    }

    /// What this device has for on-device AI: {engine, gpus, memory, chosen, cuda}.
    public static JsonElement AiHardware() => Ok(Native.tl_ai_hardware());

    // CUDA for NVIDIA cards (core/src/ai/cuda.rs), from repo ("": the project's own)
    /// The size of its download. Asks the network.
    public static long CudaOffer(string repo) => Ok(Native.tl_ai_cuda_offer(repo)).GetProperty("size").GetInt64();
    /// Starts the download; ModelStatus follows it, CancelModelDownload stops it.
    public static void CudaInstall(string repo) => Done(Native.tl_ai_cuda_install(repo));
    /// True: it finishes at the next start.
    public static bool CudaRemove() => Ok(Native.tl_ai_cuda_remove()).GetBoolean();

    /// The default tagging prompt in a language (core/prompts/<language>.txt): {system, prompt,
    /// context, existing, vocabulary}.
    public static JsonElement AiDefaultPrompt(string language) => Ok(Native.tl_ai_default_prompt(language));

    public static void AiUnload() => Native.tl_ai_unload();
}
