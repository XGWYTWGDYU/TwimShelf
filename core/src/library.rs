//! A library directory: SQLite metadata + content-addressed blobs.
use crate::legacy::{meta_from_folder_name, parse_sidecar};
use crate::model::{MediaKind, SearchScope};
use std::collections::HashMap;
use crate::store::Store;
use crate::tags::TagView;
use rand::seq::SliceRandom;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, MutexGuard};

mod feed;
mod files;
mod trash;
pub use feed::{FeedFilter, FeedItem, FeedRequest, PackedFeed, PackedPost, SearchFields};
pub use files::{is_not_media, NotMedia};
pub(crate) use files::TempFile;

/// The library the app or the server has open: the C interface opens it, and the core's own listeners
/// (the browser extension's) ask for it.
pub(crate) static OPEN: Mutex<Option<std::sync::Arc<Library>>> = Mutex::new(None);
pub fn current() -> Option<std::sync::Arc<Library>> { OPEN.lock().ok()?.clone() }

pub struct Library {
    pub dir: PathBuf,
    store: Mutex<Store>,
    /// Model folders live outside the library by default so tests and resets don't re-download them.
    models: Mutex<PathBuf>,
    /// Bumped by `wipe` while it holds the store: work started before (a download whose media
    /// are already fetched, a sync session) checks it with `db_at` and stops instead of writing
    /// the old content into the emptied library.
    epoch: std::sync::atomic::AtomicU64,
    /// Imports into this library running now (see `import::ImportGuard`): optimize storage
    /// removes no original meanwhile.
    pub(crate) importing: std::sync::atomic::AtomicUsize,
    /// Bytes of originals stored since the library was opened, by whatever way they came: a sync
    /// session that must keep within a limit adds them to what it counted.
    pub(crate) stored_in: std::sync::atomic::AtomicU64,
    /// The folders its thumbnails are made in (see `thumbs::remember`).
    thumbnail_dirs: Mutex<Vec<PathBuf>>,
    /// Originals another device read again and found whole just now, by media (see
    /// `offloader::checked_enough`). Memory only: a restart forgets them, and none counts for long.
    pub(crate) checked: Mutex<std::collections::HashMap<String, Vec<crate::offloader::Checked>>>,
}

/// When the daily file checks of `open` last ran (ms), and how often they run.
const FILE_CHECKS_AT: &str = "file_checks_at";

/// `arrival:<id>` in meta: the original of an offloaded media is being stored. Startup looks at
/// those media at once (not only in the daily check): a quit between storing the file and
/// recording it must not leave it marked offloaded with its file there.
const FILE_CHECKS_EVERY_MS: u64 = 24 * 3600 * 1000;

pub use crate::import::ImportReport;

/// Post metadata of a legacy folder: the sidecar when present, else the folder name is the text.
pub fn legacy_post_meta(folder_name: &str, sidecar: Option<String>) -> crate::model::PostMeta {
    let mut meta = match sidecar { Some(t) => parse_sidecar(&t), None => meta_from_folder_name(folder_name) };
    if meta.id.is_empty() { meta.id = format!("legacy:{folder_name}"); }
    if meta.text.is_none() { meta.text = Some(folder_name.to_string()); }
    meta
}

/// Text of a sidecar file: UTF-8 when valid, otherwise GBK (files written on Chinese Windows).
pub fn decode_text(b: &[u8]) -> String {
    match std::str::from_utf8(b) { Ok(s) => s.to_string(), Err(_) => encoding_rs::GBK.decode(b).0.into_owned() }
}

pub fn kind_for(path: &Path) -> Option<(MediaKind, &'static str)> {
    let ext = path.extension()?.to_str()?.to_ascii_lowercase();
    match ext.as_str() {
        "jpg" | "jpeg" => Some((MediaKind::Photo, "jpg")),
        "png" => Some((MediaKind::Photo, "png")),
        "webp" => Some((MediaKind::Photo, "webp")),
        "gif" => Some((MediaKind::Photo, "gif")),
        "heic" | "heif" | "hif" => Some((MediaKind::Photo, "heic")),
        "avif" => Some((MediaKind::Photo, "avif")),
        "mp4" | "m4v" => Some((MediaKind::Video, "mp4")),
        "mov" | "qt" => Some((MediaKind::Video, "mov")),
        _ => None,
    }
}

impl Library {
    /// Forgets when the daily file checks last ran: the next open runs them (tests, repair).
    pub fn file_checks_due(&self) { let _ = self.db().conn().execute("DELETE FROM meta WHERE k=?1", [FILE_CHECKS_AT]); }

    pub fn open(dir: impl Into<PathBuf>) -> anyhow::Result<Library> {
        let dir = dir.into();
        fs::create_dir_all(dir.join("blobs"))?;
        let db = dir.join("library.sqlite");
        let had_media = fs::read_dir(dir.join("blobs")).map_or(false, |mut r| r.next().is_some());
        let missing_db = match fs::metadata(&db) {
            Ok(info) => info.len() == 0,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => true,
            Err(e) => return Err(e.into()),
        };
        let (store, _) = Store::open_reporting(db.to_str().unwrap())?;
        // media files on disk but no media in the database (the database was deleted): the files
        // stay — they are not orphans. Sync brings the library's records back from the account's
        // other devices and finds the files already here.
        // Remember the decision before any writes can populate a replacement database. An
        // older unmarked database with no rows might already be awaiting recovery.
        let sweep_mode = store.meta_get("blob_sweep_mode")?;
        let has_rows = sweep_mode.is_none() && store.conn().prepare("SELECT 1 FROM media LIMIT 1")?.exists([])?;
        let recovering = crate::rules::preserve_unclaimed_blobs(sweep_mode.as_deref().map(|mode| mode != "normal"), had_media, missing_db, has_rows);
        if sweep_mode.is_none() {
            let saved = store.meta_set("blob_sweep_mode", if recovering { "preserve" } else { "normal" });
            if recovering { saved?; }
        }
        // Leftovers from interrupted downloads/syncs/imports: nothing is mid-write at startup.
        let _ = fs::remove_dir_all(dir.join("tmp"));
        let models = dir.join("models");
        let thumbnail_dirs = Mutex::new(crate::thumbs::directories(&store));
        let lib = Library { dir, store: Mutex::new(store), models: Mutex::new(models), epoch: Default::default(), importing: Default::default(), stored_in: Default::default(), thumbnail_dirs, checked: Default::default() };
        // Replay ready records before settling deletes or sweeping files they may still reference.
        let applied = lib.db().retry_pending_ops(|id, ext| lib.dir.join(crate::oplog::blob_rel(id, ext)).exists());
        if let Ok(n) = applied {
            if n > 0 { lib.diag("pending_ops_applied", serde_json::json!({ "applied": n })); }
        }
        // Housekeeping below writes to the database; on a full disk it fails, and the library must
        // still open (so media can be deleted to make room). Each step is retried at the next start.
        if let Err(e) = lib.settle() { lib.diag("maintenance_skipped", serde_json::json!({ "step": "settle", "error": crate::record::scrub(&format!("{e:#}")) })); } // finish file removals interrupted by a quit
        // The slow checks that look at every file (orphans, offloaded originals back on disk) run at
        // most once a day: what they find is only a little space or a stale mark, and the library
        // opens (and its first cards show) without them. They stay here, where nothing is writing
        // files yet; done in the background they could take a file a download is about to record.
        let now = crate::store::now_ms();
        let last = lib.db().meta_get(FILE_CHECKS_AT).ok().flatten().and_then(|v| v.parse::<u64>().ok());
        let file_checks = last.map_or(true, |at| at > now || now - at >= FILE_CHECKS_EVERY_MS);
        // removals of originals interrupted by a quit (optimize storage): finished or cancelled
        let arrivals = lib.db().arrivals().unwrap_or_default();
        let check = if file_checks { crate::offloader::OffloadedCheck::All } else { crate::offloader::OffloadedCheck::Only(&arrivals) };
        let mut checked = match crate::offloader::reconcile_at_startup(&lib, check) {
            Ok(n) => { if n > 0 { lib.diag("offload_reconciled", serde_json::json!({ "media": n })); } true }
            Err(e) => { lib.diag("maintenance_skipped", serde_json::json!({ "step": "offload", "error": crate::record::scrub(&format!("{e:#}")) })); false }
        };
        if checked { let _ = lib.db().forget_arrivals(&arrivals); }
        if file_checks && recovering { checked = false; }
        if !recovering && file_checks {
            match lib.sweep_orphan_blobs() {
                Ok(n) => if n > 0 { lib.diag("orphan_files_removed", serde_json::json!({ "files": n })); },
                Err(_) => checked = false,
            }
        }
        // (a check that failed or was skipped is tried again at the next start)
        if file_checks && checked { let _ = lib.db().meta_set(FILE_CHECKS_AT, &now.to_string()); }
        lib.keep_reserve();
        let _ = lib.db().prune_recent(crate::store::now_ms());
        let _ = lib.db().gc_dead_tags();
        Ok(lib)
    }

    // ---------- diagnostics (counts only) ----------

    /// Reports something the library did: an event name and numbers. Never post text, authors,
    /// tags, file names or media — only counts and causes — so totals can be looked into without
    /// looking at the library's content.
    pub fn diag(&self, event: &str, data: serde_json::Value) {
        use crate::record::{event as report, Level};
        let module = ["sync", "download", "offload", "import"].into_iter().find(|m| event.starts_with(m)).unwrap_or("library");
        let wrong = ["error", "failed", "refused", "rejected", "unreadable", "skipped"].iter().any(|w| event.ends_with(w));
        report(&self.dir, if wrong { Level::Warn } else { Level::Info }, module, event, data);
    }

    /// Library totals for the diagnostics log (numbers only).
    pub fn counts(&self) -> serde_json::Value {
        let db = self.db();
        let q = |sql: &str| db.conn().query_row(sql, [], |r| r.get::<_, i64>(0)).unwrap_or(-1);
        let st = db.stats().ok();
        serde_json::json!({
            "posts_with_live_media": st.as_ref().map(|s| s.posts), "photos": st.as_ref().map(|s| s.photos), "videos": st.as_ref().map(|s| s.videos),
            "post_rows": q("SELECT count(*) FROM post"),
            "post_rows_without_media": q("SELECT count(*) FROM post p WHERE NOT EXISTS(SELECT 1 FROM media m WHERE m.post_id=p.id)"),
            "media_rows": q("SELECT count(*) FROM media"),
            "media_trashed": q("SELECT count(*) FROM trash WHERE state=1"), "media_purged": q("SELECT count(*) FROM trash WHERE state=2"),
            "waiting_for_file": q("SELECT count(*) FROM want_blob"), "pending_file_removal": q("SELECT count(*) FROM gc"),
            "damaged": q(&format!("SELECT count(*) FROM bad_media b WHERE NOT {}", crate::residency::awaited_sql("b.media_id"))),
            "ops_local": q("SELECT count(*) FROM op WHERE device=(SELECT v FROM meta WHERE k='device')"),
            "ops_remote": q("SELECT count(*) FROM op WHERE device!=(SELECT v FROM meta WHERE k='device')"),
        })
    }

    /// Logs the start of an import with the totals before it.
    pub fn diag_import_start(&self, kind: &str) { self.diag("import_start", serde_json::json!({ "kind": kind, "before": self.counts() })); }

    pub(crate) fn thumbnail_dirs(&self) -> MutexGuard<'_, Vec<PathBuf>> { self.thumbnail_dirs.lock().unwrap_or_else(|e| e.into_inner()) }

    /// Exclusive access to the metadata store.
    pub fn db(&self) -> MutexGuard<'_, Store> { self.store.lock().unwrap_or_else(|e| e.into_inner()) }

    /// The store if no one else holds it now (for status a screen polls: it must never wait for a
    /// feed being read).
    pub fn try_db(&self) -> Option<MutexGuard<'_, Store>> {
        match self.store.try_lock() {
            Ok(g) => Some(g),
            Err(std::sync::TryLockError::Poisoned(e)) => Some(e.into_inner()),
            Err(std::sync::TryLockError::WouldBlock) => None,
        }
    }

    /// The current library generation (see `epoch`).
    pub fn epoch(&self) -> u64 { self.epoch.load(std::sync::atomic::Ordering::SeqCst) }

    /// The store, if the library has not been wiped since `epoch` was read.
    pub fn db_at(&self, epoch: u64) -> anyhow::Result<MutexGuard<'_, Store>> {
        let db = self.db();
        if self.epoch() != epoch { anyhow::bail!(tr!("library.wiped")); }
        Ok(db)
    }

    /// Imports an unzipped legacy tree: root/<post folder>/{media…, 推文内容.txt?} (see `import`).
    pub fn import_legacy_dir(&self, root: &Path) -> anyhow::Result<ImportReport> { crate::import::import_dir(self, root, None) }

    /// Where the AI models are (`ai::models`): the library counts the folder's size and removes
    /// it with everything else when asked, and knows nothing of what is in it.
    pub fn models_dir(&self) -> PathBuf { self.models.lock().unwrap().clone() }

    pub fn set_models_dir(&self, p: PathBuf) -> anyhow::Result<()> {
        fs::create_dir_all(&p)?;
        *self.models.lock().unwrap() = p;
        Ok(())
    }

    /// Deletes all local data (metadata, blobs, temp files). Never recorded or synced.
    /// Deletes posts, media, tags and sync state. AI model folders are kept unless
    /// `include_models` (they are large to download again, and hold no library data).
    pub fn wipe(&self, include_models: bool) -> anyhow::Result<()> {
        let db = self.db();
        // from here on, work started before the wipe can no longer write (see `db_at`)
        self.epoch.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        // the models stay: so do their prompts and the external models' settings, freshly recorded
        let kept = if include_models { vec![] } else { db.settings_with_prefix("ai.")? };
        db.wipe()?;
        for (key, value) in kept { db.set_setting(&key, Some(&value))?; }
        // Logical deletion is committed even if optional compaction cannot allocate space.
        let _ = db.conn().execute_batch("VACUUM");
        // import records list source paths and problem files: they are library content too
        let mut dirs = vec![self.dir.join("blobs"), self.dir.join("tmp"), self.dir.join("logs").join("import-reports"), self.dir.join("logs").join("import-kept"), self.dir.join(crate::previews::DIR)];
        if include_models { dirs.push(self.models_dir()); }
        for p in dirs {
            if p.exists() { fs::remove_dir_all(&p)?; }
        }
        fs::create_dir_all(self.dir.join("blobs"))?;
        drop(db);
        Ok(())
    }

}

#[cfg(test)]
mod tests {
    #[test]
    fn a_library_of_an_ancient_format_is_refused_not_rebuilt() {
        let d = std::env::temp_dir().join(format!("tl-old-{}", rand::random::<u64>()));
        std::fs::create_dir_all(d.join("blobs/ab")).unwrap();
        std::fs::write(d.join("blobs/ab/keep"), b"x").unwrap();
        {
            let c = rusqlite::Connection::open(d.join("library.sqlite")).unwrap();
            c.execute_batch("CREATE TABLE post(id TEXT); INSERT INTO post VALUES('mine'); PRAGMA user_version=2;").unwrap();
        }
        assert!(Library::open(&d).is_err());
        assert!(d.join("blobs/ab/keep").exists());
        let c = rusqlite::Connection::open(d.join("library.sqlite")).unwrap();
        assert_eq!(c.query_row("SELECT count(*) FROM post", [], |r| r.get::<_, i64>(0)).unwrap(), 1);
        std::fs::remove_dir_all(&d).unwrap();
    }

    use super::*;
    use crate::model::Origin;
    use crate::legacy::SIDECAR_NAME;

    /// The import report explains why library totals can be lower than what was imported:
    /// identical files are stored once and folders of the same post ID merge.
    #[test]
    fn import_report_explains_duplicates() {
        let tmp = std::env::temp_dir().join(format!("tl-dup-{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        let src = tmp.join("src");
        for (d, files) in [("A", vec![("1.jpg", "same"), ("2.jpg", "a2")]), ("B", vec![("1.jpg", "same")]), ("C", vec![("1.jpg", "c1"), ("2.jpg", "c1")])] {
            fs::create_dir_all(src.join(d)).unwrap();
            for (n, b) in files { fs::write(src.join(d).join(n), crate::testutil::jpg(b.as_bytes())).unwrap(); }
        }
        // D and E are two folders of the same post (same ID in their sidecars)
        for d in ["D", "E"] {
            fs::create_dir_all(src.join(d)).unwrap();
            fs::write(src.join(d).join("1.jpg"), crate::testutil::jpg(format!("{d}-img").as_bytes())).unwrap();
            fs::write(src.join(d).join(SIDECAR_NAME), "推文 ID: 99\n【推文完整正文】\nx").unwrap();
        }
        let lib = Library::open(tmp.join("lib")).unwrap();
        let r = lib.import_legacy_dir(&src).unwrap();
        assert_eq!((r.posts, r.media), (5, 7), "every folder and file is reported");
        assert_eq!(r.duplicate_media, 2, "B's file equals A's; C has the same file twice");
        assert_eq!(r.merged_posts, 1, "E merged into D's post");
        assert_eq!(r.posts_without_media, 1, "B owns no media of its own");
        let st = lib.db().stats().unwrap();
        assert_eq!(st.photos as usize, r.media - r.duplicate_media);
        assert_eq!(st.posts as usize, r.posts - r.merged_posts - r.posts_without_media);
        fs::remove_dir_all(&tmp).unwrap();
    }

    /// Clearing all data keeps installed AI models unless they are explicitly included.
    #[test]
    fn wipe_keeps_models_unless_asked() {
        let tmp = std::env::temp_dir().join(format!("tl-wipe-{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(tmp.join("src/帖子")).unwrap();
        fs::write(tmp.join("src/帖子/1.jpg"), crate::testutil::jpg(b"w")).unwrap();
        let lib = Library::open(tmp.join("lib")).unwrap();
        lib.set_models_dir(tmp.join("models")).unwrap();
        fs::create_dir_all(tmp.join("models/some-model")).unwrap();
        fs::write(tmp.join("models/some-model/config.json"), b"{}").unwrap();
        lib.import_legacy_dir(&tmp.join("src")).unwrap();
        lib.wipe(false).unwrap();
        assert_eq!(lib.db().stats().unwrap().photos, 0, "library data is gone");
        assert!(tmp.join("models/some-model/config.json").exists(), "models are kept by default");
        lib.wipe(true).unwrap();
        assert!(!tmp.join("models").exists(), "and removed when asked");
        fs::remove_dir_all(&tmp).unwrap();
    }

    #[test]
    fn import_and_search() {
        let tmp = std::env::temp_dir().join(format!("tl-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        let src = tmp.join("src");
        fs::create_dir_all(src.join("帖子A")).unwrap();
        fs::create_dir_all(src.join("帖子B")).unwrap();
        fs::write(src.join("帖子A/1.jpg"), crate::testutil::jpg(b"a")).unwrap();
        fs::write(src.join("帖子A/2.mp4"), b"\0\0\0\x18ftypisomB").unwrap();
        fs::write(src.join("帖子A/3.mov"), b"c").unwrap();
        fs::write(src.join("帖子B/1.png"), crate::testutil::jpg(b"d")).unwrap();
        fs::write(src.join("帖子B").join(SIDECAR_NAME), "作者: X (@x)\n推文 ID: 42\n【推文完整正文】\nhi").unwrap();
        let lib = Library::open(tmp.join("lib")).unwrap();
        let rep = lib.import_legacy_dir(&src).unwrap();
        assert_eq!((rep.posts, rep.media, rep.skipped.len()), (2, 3, 1));
        // a ".mp4" that is not MP4 is skipped, not imported
        fs::create_dir_all(src.join("帖子C")).unwrap();
        fs::write(src.join("帖子C/fake.mp4"), b"not a video").unwrap();
        let rep2 = lib.import_legacy_dir(&src).unwrap();
        assert!(rep2.skipped.iter().any(|s| s.contains("fake.mp4")));
        let all = lib.feed(&FeedRequest { whole_posts: false, newest_first: false, sort: Default::default(), terms: vec![], scope: SearchScope::Both, seed: Some(1), fields: Default::default(), filter: Default::default() }).unwrap();
        assert_eq!(all.len(), 3);
        let b = all.iter().find(|i| i.post_id == "42").unwrap();
        assert_eq!(b.text.as_deref(), Some("hi"));
        lib.tag(&b.media_id, "白墙", Origin::AI).unwrap();
        let q = |t: &str, s| lib.feed(&FeedRequest { whole_posts: false, newest_first: false, sort: Default::default(), terms: vec![t.into()], scope: s, seed: Some(0), fields: Default::default(), filter: Default::default() }).unwrap().len();
        assert_eq!(q("墙", SearchScope::Both), 1);
        assert_eq!(q("墙", SearchScope::Mine), 0);
        assert_eq!(q("墙", SearchScope::Common), 0, "an AI-only tag is not common");
        lib.tag(&b.media_id, "白墙", Origin::USER).unwrap();
        assert_eq!(q("墙", SearchScope::Mine), 1);
        // text / author search
        let f = |t: &str, fields: SearchFields| lib.feed(&FeedRequest { whole_posts: false, newest_first: false, sort: Default::default(), terms: vec![t.into()], scope: SearchScope::Both, seed: Some(0), fields, filter: Default::default() }).unwrap().len();
        let text = SearchFields { tags: false, text: true, author: false };
        let author = SearchFields { tags: false, text: false, author: true };
        assert_eq!(f("hi", text), 1, "post text");
        assert_eq!(f("帖子a", text), 2, "legacy folder name is the text");
        assert_eq!(f("x", author), 1, "@handle");
        assert_eq!(f("hi", author), 0);
        assert_eq!(f("墙", SearchFields { tags: true, text: true, author: false }), 1, "tag OR text");
        assert_eq!(f("hi", SearchFields::default()), 0, "default is tags only");
        assert_eq!(q("墙", SearchScope::Ai), 1);
        // "common": only where the tag is both mine and the AI's
        assert_eq!(q("墙", SearchScope::Common), 1, "the AI tag I also added is common");
        let exact = lib.feed(&FeedRequest { whole_posts: false, newest_first: false, sort: Default::default(), terms: vec!["墙".into()], scope: SearchScope::Both, seed: Some(0), fields: Default::default(), filter: Default::default() }).unwrap();
        assert!(!exact.is_empty(), "a term matches the tags that contain it");
        let none = lib.feed(&FeedRequest { whole_posts: false, newest_first: false, sort: Default::default(), terms: vec!["不存在的词".into()], scope: SearchScope::Both, seed: Some(0), fields: Default::default(), filter: Default::default() }).unwrap();
        assert!(none.is_empty());
        fs::remove_dir_all(&tmp).unwrap();
    }

}
