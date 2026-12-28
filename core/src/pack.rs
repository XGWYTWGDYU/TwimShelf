//! The `.tlpack` format, which `export` writes and `import` reads.
//!
//! `.tlpack` = zip { manifest.json, media/<sha256>.<ext> }. Media entries are stored uncompressed
//! (photos/MP4 are already compressed) so export is I/O-bound and import can verify hashes.
//! A backup with a password is the same zip inside an encrypted file (`sealed_file`).
use crate::model::{MediaKind, PostMeta};
use serde::{Deserialize, Serialize};
use std::path::PathBuf;

pub const FORMAT: &str = "twitter-library-pack";
pub const VERSION: u32 = 4;

#[derive(Debug, Serialize, Deserialize)]
pub struct Manifest {
    pub format: String,
    pub version: u32,
    pub created_at: u64,
    /// Selection used for this export (empty = whole library).
    #[serde(default)] pub include_tags: Vec<String>,
    #[serde(default)] pub exclude_tags: Vec<String>,
    /// "selection" (tags / folders chosen) or "backup" (the whole library, for cold storage).
    #[serde(default)] pub kind: String,
    /// `added_at` is given for every post that has one. False in packs from before it was kept.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")] pub added_times: bool,
    /// Backup: media that also belong to other posts than the one they are listed under.
    #[serde(default, skip_serializing_if = "Vec::is_empty")] pub also_claimed: Vec<PackClaim>,
    /// Backup: every folder, also empty ones, and the tag rename rules (old name → shown name).
    #[serde(default)] pub folders_all: Vec<String>,
    #[serde(default)] pub renames: Vec<(String, String)>,
    pub posts: Vec<PackPost>,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct PackClaim {
    pub media: String, pub ordinal: i64, pub post: PostMeta,
    #[serde(default, skip_serializing_if = "is_zero")] pub added_at: u64,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct PackPost {
    #[serde(flatten)] pub meta: PostMeta,
    pub media: Vec<PackMedia>,
    /// "最近添加" mark time (ms), 0 = none. Restored as is, so it expires on schedule.
    #[serde(default, skip_serializing_if = "is_zero")] pub recent_at: u64,
    /// When the post came into the library (ms), 0 = no record of it (see `Manifest::added_times`).
    #[serde(default, skip_serializing_if = "is_zero")] pub added_at: u64,
}
fn is_zero(v: &u64) -> bool { *v == 0 }

#[derive(Debug, Serialize, Deserialize)]
pub struct PackMedia {
    pub sha256: String,
    pub kind: MediaKind,
    pub ordinal: i64,
    pub file: String,
    /// Every tag with its origin (1 = mine, 2 = AI, 3 = endorsed) and the AI models that proposed it.
    pub tags: Vec<PackTag>,
    /// Models that already analysed this media (so the importer does not redo the work).
    #[serde(default)] pub ai_models: Vec<String>,
    /// Folders the media is in (restored on import).
    #[serde(default)] pub folders: Vec<String>,
    /// Backup: the media was in the recycle bin (it goes back there when it is new on import).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")] pub trashed: bool,
    /// Came in through a share extension (从相册导入).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")] pub album: bool,
    /// Favorited (收藏).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")] pub favorite: bool,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct PackTag { pub label: String, pub origin: u8, #[serde(default)] pub models: Vec<String> }

// What a package may hold when imported; an export that would pass them is refused at once, so
// the app never makes a backup it cannot restore.
pub(crate) const MAX_MANIFEST_BYTES: u64 = 1024 * 1024 * 1024;
pub(crate) const MAX_PACK_ENTRIES: usize = 2_000_000;
/// Longer than any real post id: a post id is in every record of the post and in the sync log.
pub(crate) const MAX_POST_ID_BYTES: usize = 512;
pub(crate) const MAX_MEDIA_BYTES: u64 = 8 * 1024 * 1024 * 1024;
pub(crate) const MAX_PACK_BYTES: u64 = 1024 * 1024 * 1024 * 1024;

/// Decodes a zip entry name: UTF-8 when valid, otherwise GBK (Chinese Windows zips).
pub fn entry_name(raw: &[u8]) -> String {
    match std::str::from_utf8(raw) {
        Ok(s) => s.to_string(),
        Err(_) => encoding_rs::GBK.decode(raw).0.into_owned(),
    }
}

/// Rejects absolute paths and `..` so an archive cannot write outside the target directory.
pub fn safe_relative(name: &str) -> Option<PathBuf> {
    let v = crate::rules::safe_relative_bytes(name.as_bytes())?;
    String::from_utf8(v).ok().map(PathBuf::from)
}
