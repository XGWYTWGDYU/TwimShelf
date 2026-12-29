// The core's JSON shapes (core/src: serde, snake_case), as flutter/tl_core/lib/src/models.dart
// reads them. Property names map by the snake_case policy of CoreJson; defaults are the core's.
using System.Text.Json;
using System.Text.Json.Serialization;

namespace TwimShelf.Core;

/// Enums as the core writes them: snake_case strings (folder_add, replaced_new).
public sealed class SnakeEnum<T>() : JsonStringEnumConverter<T>(JsonNamingPolicy.SnakeCaseLower) where T : struct, Enum;

[JsonConverter(typeof(SnakeEnum<SearchScope>))]
public enum SearchScope { Mine, Ai, Both, Common }

[JsonConverter(typeof(SnakeEnum<MediaKind>))]
public enum MediaKind { Photo, Video }

[JsonConverter(typeof(SnakeEnum<ReviewFilter>))]
public enum ReviewFilter { Any, Unreviewed, Reviewed }

/// The photo grids' order: the library's own (None), or posts by when they were added or
/// published, newest or oldest first (core: rules::FeedSort).
[JsonConverter(typeof(SnakeEnum<FeedSort>))]
public enum FeedSort { None, AddedNewest, AddedOldest, PostedNewest, PostedOldest }

[JsonConverter(typeof(SnakeEnum<DownloadRoute>))]
public enum DownloadRoute { Auto, Fx, Cookie }

[JsonConverter(typeof(SnakeEnum<ActionKind>))]
public enum ActionKind { Trash, Restore, Purge, FolderAdd, FolderRemove, Tag, Favorite, Unfavorite }

[JsonConverter(typeof(SnakeEnum<RepairResult>))]
public enum RepairResult { Replaced, ReplacedNew, FromPeers }

/// A tag on a media: origin 1 is the person's, 2 an AI model's (models: which).
public sealed class TagView
{
    public string Label { get; init; } = "";
    public int Origin { get; init; }
    public IReadOnlyList<string> Models { get; init; } = [];
    public bool IsAi => Origin == 2;
}

/// One media of the feed, with its post's text and tags.
public sealed class FeedItem
{
    public required string MediaId { get; init; }
    public required string PostId { get; init; }
    public int Ordinal { get; init; }
    public MediaKind Kind { get; init; }
    public required string Path { get; init; }
    public string? Text { get; init; }
    public string? AuthorName { get; init; }
    public string? ScreenName { get; init; }
    public string? Url { get; init; }
    public IReadOnlyList<TagView> Tags { get; init; } = [];
    public string? CreatedAt { get; init; }
    public string? Bad { get; init; }
    public bool Recent { get; init; }
    public bool Album { get; init; }
    public bool Favorite { get; init; }
    public bool Offloaded { get; init; }
    /// Size as displayed, 0 until read from the file.
    public int Width { get; init; }
    public int Height { get; init; }

    public bool IsVideo => Kind == MediaKind.Video;
    public bool CanRedownload => Url != null || PostId.All(char.IsAsciiDigit) && PostId.Length > 0;

    /// A card's media, width per unit of height (4:5 until its size is known), kept within reason.
    public double CardAspectRatio => Width > 0 && Height > 0 ? Math.Clamp((double)Width / Height, 1 / 1.8, 1 / 0.3) : 4.0 / 5;
}

public sealed class Folder
{
    public required string Name { get; init; }
    public long Count { get; init; }
    public long Videos { get; init; }
    public string? CoverId { get; init; }
    public string? CoverPath { get; init; }
    public bool CoverVideo { get; init; }
}

public sealed class FolderOverview
{
    public List<Folder> Folders { get; init; } = [];
    public long Photos { get; init; }
    public long Videos { get; init; }
}

public sealed class SearchFields
{
    public bool Tags { get; set; } = true;
    public bool Text { get; set; }
    public bool Author { get; set; }
}

public sealed class FeedFilter
{
    public string? Author { get; set; }
    public List<string> Labels { get; set; } = [];
    public ReviewFilter Review { get; set; } = ReviewFilter.Any;
    public string? Folder { get; set; }
    public bool LooseOnly { get; set; }
    public bool AlbumOnly { get; set; }
    public bool FavoriteOnly { get; set; }
    public bool RecentOnly { get; set; }
    public MediaKind? Kind { get; set; }
    public List<string> ExcludeTerms { get; set; } = [];
    public List<int>? Origins { get; set; }
    public List<string> ExcludeFolders { get; set; } = [];
    public bool ExcludeRecent { get; set; }
    public bool ExcludeLoose { get; set; }
    public bool ExcludeFavorite { get; set; }
    /// Conditions without words ("共同", "用户"): something in one of these fields (a tag that
    /// counts, post text, an author). All off: nothing.
    public SearchFields? Require { get; set; }
}

public sealed class FeedRequest
{
    public List<string> Terms { get; set; } = [];
    public SearchScope Scope { get; set; } = SearchScope.Both;
    public long? Seed { get; set; }
    public bool NewestFirst { get; set; }
    /// The photo grids' order (instead of Seed and NewestFirst).
    public FeedSort Sort { get; set; } = FeedSort.None;
    public SearchFields Fields { get; set; } = new();
    public FeedFilter Filter { get; set; } = new();
    /// Post cards: a post found through any of its media comes with all of them.
    public bool WholePosts { get; set; }
}

public sealed class ImportIssue
{
    public string Category { get; init; } = "";
    public string Path { get; init; } = "";
    public string Reason { get; init; } = "";
    public string? SameAs { get; init; }
    /// For a duplicate: the library's media with the same content.
    public string? MediaId { get; init; }
    /// What exporting the files unchanged writes (a duplicate is in the library already).
    public bool IsExported => !Category.StartsWith("post_") && Category != "duplicate" && Category != "unsafe_path";
}

/// A file an import found already in the library, and the library's media of that content
/// (Item null: no longer live, in the recycle bin or deleted since).
public sealed class ImportDuplicate
{
    public string Path { get; init; } = "";
    public string? SameAs { get; init; }
    public string MediaId { get; init; } = "";
    public FeedItem? Item { get; init; }
}

public sealed class ImportReport
{
    public long Posts { get; init; }
    public long Media { get; init; }
    public List<string> Skipped { get; init; } = [];
    public long Deleted { get; init; }
    public long DuplicateMedia { get; init; }
    public long MergedPosts { get; init; }
    public long PostsWithoutMedia { get; init; }
    public long Entries { get; init; }
    public long SystemFiles { get; init; }
    public long Sidecars { get; init; }
    public long NewMedia { get; init; }
    public long Folders { get; init; }
    public List<ImportIssue> Issues { get; init; } = [];
    public string? ReportFile { get; init; }
    public string? Source { get; init; }
    public string? Folder { get; init; }
    public long FolderAdded { get; init; }
    public long ToBin { get; init; }
    public long RenamesRestored { get; init; }
    public long FoldersRestored { get; init; }
    public string? Incomplete { get; init; }
}

public sealed class ImportProgress
{
    public string Outcome { get; init; } = "";
    public bool Running { get; init; }
    public string Kind { get; init; } = "";
    public long FoldersDone { get; init; }
    public long FoldersTotal { get; init; }
    public long FilesDone { get; init; }
    public long Issues { get; init; }
    public string? Current { get; init; }
    public bool Waiting { get; init; }
}

public sealed class ExportOptions
{
    public bool Tags { get; set; } = true;
    public bool Folders { get; set; } = true;
    public bool MediaOnly { get; set; }
}

public sealed class ExportSkip
{
    public string MediaId { get; init; } = "";
    public string PostId { get; init; } = "";
    public string Reason { get; init; } = "";
}

public sealed class ExportReport
{
    public long Posts { get; init; }
    public long Media { get; init; }
    public long Bytes { get; init; }
    public long Trashed { get; init; }
    public List<ExportSkip> Skipped { get; init; } = [];
}

public sealed class ExportProgress
{
    public bool Running { get; init; }
    public long Done { get; init; }
    public long Total { get; init; }
    public long Bytes { get; init; }
}

public sealed class TagCount
{
    public string Label { get; init; } = "";
    public long Count { get; init; }
    public long User { get; init; }
    public long Ai { get; init; }
    /// What a list of tags reads out (screen readers name a row by its item).
    public override string ToString() => Label;
}

/// A model offered for download (core catalog.rs); names and notes are catalog keys.
/// What an interrupted download left on the disk.
public sealed class InterruptedModel
{
    public string Repo { get; init; } = "";
    public long Bytes { get; init; }
}

public sealed class CatalogEntry
{
    public string Repo { get; init; } = "";
    public string Format { get; init; } = "";
    public string Role { get; init; } = "";
    public string NameKey { get; init; } = "";
    public string NoteKey { get; init; } = "";
    public string Folder { get; init; } = "";
    public string Tier { get; init; } = "unknown";
    public long Bytes { get; init; }
    public long RecommendGb { get; init; }
    public bool Uncensored { get; init; }
    public string? Weights { get; init; }
    public string? Projector { get; init; }
}

public sealed class HubDevice
{
    public long? MemoryBytes { get; init; }
    public long? FreeBytes { get; init; }
    public bool Mobile { get; init; }
    /// The GPU models run on; NoGpu: none, on-device models are off here.
    public string? Gpu { get; init; }
    public bool NoGpu { get; init; }
}

public sealed class HubRepo
{
    public string Repo { get; init; } = "";
    public string Format { get; init; } = "";
    public string Tier { get; init; } = "unknown";
    public string? Architecture { get; init; }
    public string? License { get; init; }
    public string? Sha { get; init; }
    public long? Params { get; init; }
    public long? EstimatedBytes { get; init; }
    public long Downloads { get; init; }
    public long Likes { get; init; }
    public bool ClaimsUncensored { get; init; }
}

public sealed class HubHidden
{
    public string Repo { get; init; } = "";
    public string Reason { get; init; } = "";
}

public sealed class HubPage
{
    public HubDevice Device { get; init; } = new();
    public List<HubRepo> Items { get; init; } = [];
    public List<HubHidden> Hidden { get; init; } = [];
    public string? Next { get; init; }
}

public sealed class HubVariant
{
    public string Label { get; init; } = "";
    public string Tier { get; init; } = "unknown";
    public string Folder { get; init; } = "";
    public string? Weights { get; init; }
    public string? Projector { get; init; }
    public long Bytes { get; init; }
    public bool Suggested { get; init; }
    public bool EnoughSpace { get; init; } = true;
}

public sealed class HubSkipped
{
    public string Name { get; init; } = "";
    public string Reason { get; init; } = "";
}

public sealed class HubDetail
{
    public HubRepo Repo { get; init; } = new();
    /// The repo's page on the site it comes from.
    public string PageUrl { get; init; } = "";
    public string Revision { get; init; } = "";
    public List<HubVariant> Variants { get; init; } = [];
    public List<HubSkipped> Skipped { get; init; } = [];
    public string? Problem { get; init; }
}

/// Whether the check really looked (once a day unless asked), and the newer release to offer.
public sealed class UpdateCheck
{
    public bool Checked { get; init; }
    public UpdateInfo? Info { get; init; }
}

public sealed class UpdateInfo
{
    public string Version { get; init; } = "";
    public string PageUrl { get; init; } = "";
    public string Notes { get; init; } = "";
    public string? AssetName { get; init; }
    public string? AssetUrl { get; init; }
    public long AssetSize { get; init; }
    public string? AssetDigest { get; init; }
}

public sealed class StorageGroup
{
    public string Key { get; init; } = "";
    public long Bytes { get; init; }
    public long Files { get; init; }
}

public sealed class StorageUsage
{
    public List<StorageGroup> Groups { get; init; } = [];
    public long Total { get; init; }
}

public sealed class LibraryStats
{
    public long Posts { get; init; }
    public long Photos { get; init; }
    public long Videos { get; init; }
    public long Tags { get; init; }
    public long PendingJobs { get; init; }
    public long FailedJobs { get; init; }
    public long Trashed { get; init; }
    public long Bad { get; init; }
    public long NewerOps { get; init; }
}

public sealed class TrashItem
{
    public string MediaId { get; init; } = "";
    public string PostId { get; init; } = "";
    public int Ordinal { get; init; }
    public MediaKind Kind { get; init; }
    public string Path { get; init; } = "";
    public string? Text { get; init; }
    public string? AuthorName { get; init; }
    public string? ScreenName { get; init; }
    public string? Url { get; init; }
    public List<TagView> Tags { get; init; } = [];
    public long TrashedAtMs { get; init; }
    // the rest of the media as the feed has it (the core flattens its FeedItem in)
    public string? CreatedAt { get; init; }
    public string? Bad { get; init; }
    public bool Album { get; init; }
    public bool Favorite { get; init; }
    public bool Offloaded { get; init; }
}

/// Something 存储空间 did not clear, and why (no reason: used within the last hour; the bin has no path).
public sealed class StorageKept
{
    public string Path { get; init; } = "";
    public string? Reason { get; init; }
}

/// A question to tl_search_suggest, and the list it answers with.
public sealed class SuggestAsk
{
    public List<string> Keys { get; init; } = [];
    public string Text { get; init; } = "";
    public List<string> History { get; init; } = [];
    public bool Reload { get; init; }
}
public sealed class SuggestedSection
{
    public string Id { get; init; } = "";
    public List<SuggestedRow> Rows { get; init; } = [];
}
public sealed class SuggestedRow
{
    public string Id { get; init; } = "";
    public string Kind { get; init; } = "";
    public string Name { get; init; } = "";
    public long? Count { get; init; }
    public bool Excluded { get; init; }
    public SuggestedField? Then { get; init; }
}
/// What the search field holds: its capsules and its text.
public sealed class SuggestedField
{
    public List<string> Keys { get; init; } = [];
    public string Text { get; init; } = "";
}

/// A card of the progress panel (tl_activity); the numbers depend on the kind.
public sealed class ActivityCard
{
    public string Kind { get; init; } = "";
    public string State { get; init; } = "";
    public double? Progress { get; init; }
    public string? Preview { get; init; }
    public bool PreviewIsVideo { get; init; }
    public long Done { get; init; }
    public long Skipped { get; init; }
    public long Failed { get; init; }
    public long Total { get; init; }
    public long Active { get; init; }
    public string Repo { get; init; } = "";
    public string? Error { get; init; }
    public string Title { get; init; } = "";
    public long DoneBytes { get; init; }
    public long TotalBytes { get; init; }
    public ReceivingFiles? Receiving { get; init; }
    public bool Trouble { get; init; }
    public long LastSync { get; init; }
    public bool Waiting { get; init; }
    public long FoldersDone { get; init; }
    public long FoldersTotal { get; init; }
    public long FilesDone { get; init; }
    public long Issues { get; init; }
}
public sealed class ReceivingFiles
{
    public long Received { get; init; }
    public long Total { get; init; }
    public long Left { get; init; }
    public long Bytes { get; init; }
    public long TotalBytes { get; init; }
    public long LeftBytes { get; init; }
    public int? CurrentPercent { get; init; }
}

public sealed class DownloadStatus
{
    public string Outcome { get; init; } = "";
    public long Paused { get; init; }
    public bool Running { get; init; }
    public long Total { get; init; }
    public long Done { get; init; }
    public long Skipped { get; init; }
    public long Failed { get; init; }
    public List<string> Active { get; init; } = [];
    public List<List<string>> Errors { get; init; } = [];
    public long Generation { get; init; }
    public List<string> Recent { get; init; } = [];
}

/// A link that failed (tl_download_failures), kept until retried or deleted. Reason is a code:
/// private, maybe_private, needs_cookie, cookie_rejected, gone, no_media, rate_limited, network,
/// bad_link, other.
public sealed class FailedLink
{
    public string Url { get; init; } = "";
    public string Reason { get; init; } = "other";
    public string Message { get; init; } = "";
    /// When it failed (Unix seconds).
    public long At { get; init; }
}

public sealed class DeletedReports
{
    public long Reports { get; init; }
    public long Sources { get; init; }
    public long Bytes { get; init; }
}

public sealed class ActionStamp
{
    public string Id { get; set; } = "";
    public long Hlc { get; set; }
    public long Inc { get; set; }
    public int State { get; set; }
}

public sealed class ActionReceipt
{
    public ActionKind Kind { get; set; }
    public string? Label { get; set; }
    public string? Folder { get; set; }
    public long? FolderHlc { get; set; }
    public long Epoch { get; set; }
    public List<ActionStamp> Changes { get; set; } = [];
}

public sealed class BinSnapshot
{
    public List<ActionStamp> Entries { get; set; } = [];
    public long PendingCount { get; set; }
    public long Epoch { get; set; }
}

public sealed class MediaScope
{
    public List<string> Ids { get; init; } = [];
    public long PendingCount { get; init; }
    public Dictionary<string, List<string>> UserTags { get; init; } = [];
}

public sealed class ModelInfo
{
    public string Id { get; init; } = "";
    public string? Repo { get; init; }
    public string? ModelType { get; init; }
    public bool Vision { get; init; }
    public long Bytes { get; init; }
    public string Path { get; init; } = "";
    public string Format { get; init; } = "";
    public string? Weights { get; init; }
    public string? Projector { get; init; }
}

public sealed class ModelDownloadStatus
{
    public string Repo { get; init; } = "";
    public bool Running { get; init; }
    public bool Verifying { get; init; }
    public long TotalBytes { get; init; }
    public long DoneBytes { get; init; }
    public string File { get; init; } = "";
    public string? Error { get; init; }
    public bool Finished { get; init; }
}

public sealed class MediaRef
{
    public string MediaId { get; init; } = "";
    public string Path { get; init; } = "";
    public string Kind { get; init; } = "";
    public string? Text { get; init; }
}

/// How far the tagging queue is (core/src/tagging/mod.rs `Status`).
public sealed class TaggingStatus
{
    public sealed class Failure { public string Message { get; init; } = ""; }
    public ulong Version { get; init; }
    public bool Running { get; init; }
    public bool Paused { get; init; }
    public string Outcome { get; init; } = "idle";
    public string Title { get; init; } = "";
    public long Done { get; init; }
    public long Total { get; init; }
    public string? Path { get; init; }
    public string? Kind { get; init; }
    public Failure? Error { get; init; }
    /// A picture the queue asks the app for.
    public MediaRef? Wants { get; init; }
    /// Goes up when tags were written that the app does not show yet.
    public ulong Written { get; init; }
}

public sealed class AiFailure
{
    public string MediaId { get; init; } = "";
    public string Model { get; init; } = "";
    public long Attempts { get; init; }
    public string Reason { get; init; } = "";
    public long At { get; init; }
}

public sealed class CookieCheck
{
    public string? ScreenName { get; init; }
    public string? Name { get; init; }
    public string? Error { get; init; }
}

public sealed class PeerInfo
{
    public string Device { get; init; } = "";
    public string Name { get; init; } = "";
    public long LastSync { get; init; }
    public string? LastError { get; init; }
    public string Addr { get; init; } = "";
    public long? ClockSkewMs { get; init; }
    public bool ClockWarning { get; init; }
    public bool? KeepsOriginals { get; init; }
    public bool Server { get; init; }
}

public sealed class JoinState
{
    public bool Running { get; init; }
    public string? AccountKey { get; init; }
    public string? Error { get; init; }
}

public sealed class Transfer
{
    public long Received { get; init; }
    public long Total { get; init; }
    public long TotalBytes { get; init; }
    public long Bytes { get; init; }
    public long CurrentSize { get; init; }
    public long CurrentDone { get; init; }
    public string? LastPath { get; init; }
}

public sealed class SyncStatus
{
    public string? AccountId { get; init; }
    /// The identity this install had, if another device turned out to have the same one.
    public string? RenewedFrom { get; init; }
    public string DeviceId { get; init; } = "";
    public string DeviceName { get; init; } = "";
    public int? Port { get; init; }
    public string? PairingCode { get; init; }
    public long? PairingSecondsLeft { get; init; }
    public List<PeerInfo> Peers { get; init; } = [];
    public long Syncing { get; init; }
    public long Changes { get; init; }
    public JoinState Join { get; init; } = new();
    public Transfer? Receiving { get; init; }
    public Dictionary<string, string> Failed { get; init; } = [];
    public List<string> InSession { get; init; } = [];
}

/// A device found on the local network (discovery::Peer).
public sealed class DiscoveredPeer
{
    public string Device { get; init; } = "";
    public string Name { get; init; } = "";
    public string? Account { get; init; }
    /// mac, iphone, ipad, android-phone, android-tablet, windows, linux (null: not said).
    public string? Kind { get; init; }
    public string? Host { get; init; }
    public int? Port { get; init; }
    public bool Reachable => Host != null && Port != null;
}

public sealed class DiscoveryStatus
{
    public bool NetworkOk { get; init; }
    public bool Running { get; init; }
    public List<DiscoveredPeer> Peers { get; init; } = [];
    public string? Error { get; init; }
}

/// A thumbnail: an image's cached JPEG, or a video (the app makes the poster).
public sealed class ThumbnailResult
{
    public string? Path { get; init; }
    public bool Video { get; init; }
}

public sealed class ShareTaken
{
    public List<ImportReport> Reports { get; init; } = [];
    /// Why the rest did not come in (it stays in the inbox).
    public string? Failed { get; init; }
}

public sealed class ShareStaged
{
    public required List<FeedItem> Items { get; init; }
    public required List<(string Link, string Reason)> Failed { get; init; }
}

public sealed class ExtensionClient
{
    public string Id { get; init; } = "";
    public string Name { get; init; } = "";
    public long Added { get; init; }
    public long Seen { get; init; }
}

public sealed class ExtensionPairing
{
    public string Code { get; init; } = "";
    public string Link { get; init; } = "";
    public List<string> Addresses { get; init; } = [];
    public long ExpiresIn { get; init; }
}

public sealed class ExtensionClients
{
    public List<ExtensionClient> Clients { get; init; } = [];
    public ExtensionPairing? Pairing { get; init; }
    public int? Port { get; init; }
}

public sealed class ExtensionManagedStatus
{
    public bool Installed { get; init; }
    public string? Version { get; init; }
    public string Dir { get; init; } = "";
}

public sealed class ExtensionUpdateCheck
{
    /// It really looked (not every call does: once a day unless asked).
    public bool Checked { get; init; }
    /// The newer version is to be shown (not one that was skipped).
    public bool Offer { get; init; }
    public bool Installed { get; init; }
    public string? Current { get; init; }
    public string Latest { get; init; } = "";
    public bool HasUpdate { get; init; }
    public string PageUrl { get; init; } = "";
    public string Dir { get; init; } = "";
}

public sealed class CookieAccount
{
    public string Id { get; init; } = "";
    public string Label { get; init; } = "";
    public string AuthToken { get; init; } = "";
    public string Ct0 { get; init; } = "";
    public string? ScreenName { get; init; }
    public long CreatedAt { get; init; }
}

public sealed class OffloadPolicy
{
    public string Mode { get; init; } = "low_disk";
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public ulong? MinFree { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public ulong? Bytes { get; init; }
    public bool IsTarget => Mode == "target";
    public ulong Value => IsTarget ? (Bytes ?? 0) : (MinFree ?? (5UL << 30));
    public static OffloadPolicy LowDisk(ulong minFree) => new() { Mode = "low_disk", MinFree = minFree };
    public static OffloadPolicy Target(ulong bytes) => new() { Mode = "target", Bytes = bytes };
}

public sealed class OffloadStatus
{
    public bool Offloading { get; init; }
    public OffloadPolicy Policy { get; init; } = new();
    public long Offloaded { get; init; }
    public ulong OffloadedBytes { get; init; }
    public long FullApps { get; init; }
    public bool FullServer { get; init; }
    public bool CanSwitchOn { get; init; }
    /// Originals not here (offloaded, or still coming back after switching off): no backup then.
    public long Away { get; init; }
    /// Too few devices that keep every original were seen: nothing more is removed here.
    public bool FewFull { get; init; }
    /// Why no backup can be made here now: offloading, coming_back.
    public string? NoBackup { get; init; }
    /// Worth showing outside an account: it is on, or originals are elsewhere.
    public bool Matters { get; init; }
}

public sealed class OffloadSwitchResult
{
    public bool? Switched { get; init; }
    public string? Reason { get; init; }
    public long? FullApps { get; init; }
    public bool? FullServer { get; init; }
    public ulong? Needed { get; init; }
    public ulong? Free { get; init; }
    public bool DidSwitch => Switched == true;
}

public sealed class OffloadRunResult
{
    public long PreviewsMade { get; init; }
    public long Removed { get; init; }
    public ulong FreedBytes { get; init; }
    public ulong StillNeeded { get; init; }
}

public sealed class MediaEnsureStatus
{
    public string State { get; init; } = "";
    public ulong Size { get; init; }
    public ulong Done { get; init; }
    public string? Error { get; init; }
}

public sealed class MediaViewPath
{
    public string Path { get; init; } = "";
    public bool Original { get; init; }
}

/// The source-generated serializers (Native AOT: no reflection).
[JsonSourceGenerationOptions(
    PropertyNamingPolicy = JsonKnownNamingPolicy.SnakeCaseLower,
    DefaultIgnoreCondition = JsonIgnoreCondition.Never,
    NumberHandling = JsonNumberHandling.AllowReadingFromString)]
[JsonSerializable(typeof(FeedRequest))]
[JsonSerializable(typeof(FeedFilter))]
[JsonSerializable(typeof(List<Search.SearchKeyword>))]
[JsonSerializable(typeof(Search.SearchReading))]
[JsonSerializable(typeof(Search.SearchSplit))]
[JsonSerializable(typeof(Search.SearchParts))]
[JsonSerializable(typeof(TaggingStatus))]
[JsonSerializable(typeof(FolderOverview))]
[JsonSerializable(typeof(ImportReport))]
[JsonSerializable(typeof(ImportProgress))]
[JsonSerializable(typeof(ExportOptions))]
[JsonSerializable(typeof(ExportReport))]
[JsonSerializable(typeof(ExportProgress))]
[JsonSerializable(typeof(List<TagCount>))]
[JsonSerializable(typeof(List<CatalogEntry>))]
[JsonSerializable(typeof(HubDevice))]
[JsonSerializable(typeof(HubPage))]
[JsonSerializable(typeof(HubDetail))]
[JsonSerializable(typeof(UpdateInfo))]
[JsonSerializable(typeof(UpdateCheck))]
[JsonSerializable(typeof(StorageUsage))]
[JsonSerializable(typeof(LibraryStats))]
[JsonSerializable(typeof(List<TrashItem>))]
[JsonSerializable(typeof(DownloadStatus))]
[JsonSerializable(typeof(List<ActivityCard>))]
[JsonSerializable(typeof(List<StorageKept>))]
[JsonSerializable(typeof(ShareTaken))]
[JsonSerializable(typeof(SuggestAsk))]
[JsonSerializable(typeof(List<SuggestedSection>))]
[JsonSerializable(typeof(List<FailedLink>))]
[JsonSerializable(typeof(DeletedReports))]
[JsonSerializable(typeof(ActionReceipt))]
[JsonSerializable(typeof(BinSnapshot))]
[JsonSerializable(typeof(MediaScope))]
[JsonSerializable(typeof(List<ModelInfo>))]
[JsonSerializable(typeof(List<InterruptedModel>))]
[JsonSerializable(typeof(ModelInfo))]
[JsonSerializable(typeof(ModelDownloadStatus))]
[JsonSerializable(typeof(List<MediaRef>))]
[JsonSerializable(typeof(List<AiFailure>))]
[JsonSerializable(typeof(CookieCheck))]
[JsonSerializable(typeof(SyncStatus))]
[JsonSerializable(typeof(DiscoveryStatus))]
[JsonSerializable(typeof(ThumbnailResult))]
[JsonSerializable(typeof(ExtensionClients))]
[JsonSerializable(typeof(ExtensionPairing))]
[JsonSerializable(typeof(ExtensionManagedStatus))]
[JsonSerializable(typeof(ExtensionUpdateCheck))]
[JsonSerializable(typeof(CookieAccount))]
[JsonSerializable(typeof(List<CookieAccount>))]
[JsonSerializable(typeof(OffloadPolicy))]
[JsonSerializable(typeof(OffloadStatus))]
[JsonSerializable(typeof(OffloadSwitchResult))]
[JsonSerializable(typeof(OffloadRunResult))]
[JsonSerializable(typeof(MediaEnsureStatus))]
[JsonSerializable(typeof(MediaViewPath))]
[JsonSerializable(typeof(List<string>))]
[JsonSerializable(typeof(List<long>))]
[JsonSerializable(typeof(Dictionary<string, JsonElement>))]
[JsonSerializable(typeof(JsonElement))]
public partial class CoreJson : JsonSerializerContext;
