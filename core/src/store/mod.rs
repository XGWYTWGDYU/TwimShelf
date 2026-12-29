//! SQLite-backed metadata store: the connection, its schema, and what every write shares (the clock,
//! the op log, transactions). Each part of the library has its own file below; tags have a module of
//! their own (`crate::tags`), as do the attempts of the tagging queue (`crate::tagging`).
use crate::library::FeedItem;
use crate::model::{MediaKind, PostMeta, SearchScope};
use rusqlite::{params, Connection};

mod browse;
mod folders;
mod jobs;
mod marks;
mod posts;
mod settings;
mod trash;
pub use browse::Stats;
pub use folders::FolderOverview;
pub use trash::TrashItem;

/// Every media has its size (`meta`): kept with `Store::sized`.
const ALL_SIZED: &str = "all_sized";

fn all_sized(conn: &Connection) -> std::sync::atomic::AtomicBool {
    use rusqlite::OptionalExtension;
    let v: Option<String> = conn.query_row("SELECT v FROM meta WHERE k=?1", [ALL_SIZED], |r| r.get(0)).optional().ok().flatten();
    std::sync::atomic::AtomicBool::new(v.as_deref() == Some("1"))
}

pub struct Store {
    conn: Connection,
    /// Every media had its size the last time that was asked (`media_without_size`), and no
    /// media came in since: the question needs no pass over the whole table (every feed asks it).
    sized: std::sync::atomic::AtomicBool,
}

/// SQL condition: media `m` is live (not in the recycle bin, not deleted).
pub const LIVE_SQL: &str = "NOT EXISTS(SELECT 1 FROM trash x WHERE x.media_id=m.id AND x.state!=0)";

/// Schema version. Versions from `OLDEST` (the first release's) on are migrated in place;
/// anything older, or a newer one (written by a newer app), is refused: a library is never
/// rebuilt from nothing or downgraded.
const VERSION: i64 = 21;

const OLDEST: i64 = 14;

const SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS post(id TEXT PRIMARY KEY, author_name TEXT, screen_name TEXT, text TEXT, created_at TEXT, url TEXT,
  h_author INTEGER NOT NULL DEFAULT 0, h_screen INTEGER NOT NULL DEFAULT 0, h_text INTEGER NOT NULL DEFAULT 0, h_created INTEGER NOT NULL DEFAULT 0, h_url INTEGER NOT NULL DEFAULT 0);
CREATE TABLE IF NOT EXISTS media(id TEXT PRIMARY KEY, post_id TEXT NOT NULL REFERENCES post(id) ON DELETE CASCADE, ordinal INTEGER, kind TEXT, path TEXT);
CREATE INDEX IF NOT EXISTS media_post ON media(post_id);
-- canon: the tag this label is shown as after rename rules (NULL = itself). Derived locally.
CREATE TABLE IF NOT EXISTS tag(id INTEGER PRIMARY KEY, label TEXT UNIQUE NOT NULL, canon INTEGER);
-- Per (media, tag): origin bits (0 = removed), each bit its own LWW register (h_user, h_ai;
-- crdt::merge_bits); hlc = the later of the two. No FK to media so tags that sync ahead of
-- their media blob are kept.
CREATE TABLE IF NOT EXISTS tag_media(media_id TEXT NOT NULL, tag_id INTEGER NOT NULL REFERENCES tag(id), origin INTEGER NOT NULL, hlc INTEGER NOT NULL DEFAULT 0,
  h_user INTEGER NOT NULL DEFAULT 0, h_ai INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(media_id, tag_id));
CREATE INDEX IF NOT EXISTS tag_media_tag ON tag_media(tag_id);
-- Which AI model proposed a tag: LWW register per (media, tag, model), present 0/1.
CREATE TABLE IF NOT EXISTS tag_src(media_id TEXT NOT NULL, tag_id INTEGER NOT NULL REFERENCES tag(id), model TEXT NOT NULL, present INTEGER NOT NULL, hlc INTEGER NOT NULL, PRIMARY KEY(media_id, tag_id, model));
-- Grow-only set: media analysed by a model (synced, so other devices don't redo the work).
CREATE TABLE IF NOT EXISTS ai_done(media_id TEXT NOT NULL, model TEXT NOT NULL, PRIMARY KEY(media_id, model));
DROP TABLE IF EXISTS tag_vec;
-- opts: per-link download options; epoch: a request counter
CREATE TABLE IF NOT EXISTS job(url TEXT PRIMARY KEY, status TEXT NOT NULL, error TEXT, updated INTEGER, opts TEXT, epoch INTEGER NOT NULL DEFAULT 0);
CREATE TABLE IF NOT EXISTS meta(k TEXT PRIMARY KEY, v TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS op(device TEXT NOT NULL, seq INTEGER NOT NULL, body TEXT NOT NULL, PRIMARY KEY(device, seq));
-- Every (post, ordinal) a media has been claimed by, from any device (grow-only, derived from
-- the Media records). The owner shown is the smallest claim whose post is known here.
CREATE TABLE IF NOT EXISTS media_claim(media_id TEXT NOT NULL, post_id TEXT NOT NULL, ordinal INTEGER NOT NULL, PRIMARY KEY(media_id, post_id, ordinal));
CREATE TABLE IF NOT EXISTS want_blob(media_id TEXT PRIMARY KEY, post_id TEXT NOT NULL, ordinal INTEGER NOT NULL, kind TEXT NOT NULL, ext TEXT NOT NULL);
-- Recycle bin: one register per media (rules::merge_trash). Absent = live, incarnation 0. Synced.
CREATE TABLE IF NOT EXISTS trash(media_id TEXT PRIMARY KEY, inc INTEGER NOT NULL, state INTEGER NOT NULL, hlc INTEGER NOT NULL);
CREATE INDEX IF NOT EXISTS trash_state ON trash(state);
-- Local only: permanently deleted media whose file still has to be removed from disk.
CREATE TABLE IF NOT EXISTS gc(media_id TEXT PRIMARY KEY);
-- Local only: media whose file failed verification ('missing', 'hash', 'decode').
-- Width and height of a media as displayed, from its file (0×0: the file says nothing). Local.
CREATE TABLE IF NOT EXISTS media_size(media_id TEXT PRIMARY KEY, w INTEGER NOT NULL, h INTEGER NOT NULL);
-- (unused now: older versions of the app expect it)
CREATE TABLE IF NOT EXISTS verified_media(media_id TEXT PRIMARY KEY, path TEXT NOT NULL, checked_at INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS bad_media(media_id TEXT PRIMARY KEY, reason TEXT NOT NULL, at INTEGER NOT NULL);
-- Rename rules: 「label src is now called dst」 (dst NULL = rule removed). LWW register, synced.
-- Tag registers keep their original labels; every read goes through the rules (view tag_c).
CREATE TABLE IF NOT EXISTS tag_alias(src TEXT PRIMARY KEY, dst TEXT, hlc INTEGER NOT NULL);
-- Folders, identified by name: an LWW register (deleted 0/1) and one LWW membership register
-- per (folder, media). Synced.
CREATE TABLE IF NOT EXISTS folder(name TEXT PRIMARY KEY, deleted INTEGER NOT NULL, hlc INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS folder_media(folder TEXT NOT NULL, media_id TEXT NOT NULL, present INTEGER NOT NULL, hlc INTEGER NOT NULL, PRIMARY KEY(folder, media_id));
CREATE INDEX IF NOT EXISTS folder_media_media ON folder_media(media_id);
-- Recently added (最近添加): when a post was batch-downloaded (ms). Grow-only register; expiry is computed.
CREATE TABLE IF NOT EXISTS recent(post_id TEXT PRIMARY KEY, at INTEGER NOT NULL);
-- When a post first came into the library (ms), on whichever device it was downloaded or imported
-- (v19). The earliest wins (`rules::merge_added`); synced, so 按添加时间排序 is the same everywhere.
-- A post from before v19 has none: it sorts by its tweet's own time (`rules::added_or_tweet_time`).
CREATE TABLE IF NOT EXISTS post_added(post_id TEXT PRIMARY KEY, at INTEGER NOT NULL);
-- Media brought in through a share extension as media (从相册导入). Grow-only, synced.
CREATE TABLE IF NOT EXISTS album(media_id TEXT PRIMARY KEY);
-- Favorites (收藏): one LWW register per media (present 0/1, hlc). Synced.
CREATE TABLE IF NOT EXISTS favorite(media_id TEXT PRIMARY KEY, present INTEGER NOT NULL, hlc INTEGER NOT NULL);
CREATE INDEX IF NOT EXISTS favorite_present ON favorite(present);
-- Settings shared by every device (the AI prompt…): LWW register (hlc, value), NULL = default. Synced.
CREATE TABLE IF NOT EXISTS setting(key TEXT PRIMARY KEY, value TEXT, hlc INTEGER NOT NULL);
-- AI analysis attempts that failed ON THIS DEVICE, per (media, model). LOCAL ONLY: never in the
-- op log, never synced, so another device can still analyse the media (and its result syncs
-- back as ai_done). An attempt is counted before the model runs, so an app crash during the
-- analysis counts too; after MAX_AI_ATTEMPTS this device skips the media (listed in settings).
CREATE TABLE IF NOT EXISTS ai_fail(media_id TEXT NOT NULL, model TEXT NOT NULL, attempts INTEGER NOT NULL, reason TEXT NOT NULL, at INTEGER NOT NULL, PRIMARY KEY(media_id, model));
-- Records from a newer app version: stored in op (passed on to peers), applied after an update.
CREATE TABLE IF NOT EXISTS op_pending(device TEXT NOT NULL, seq INTEGER NOT NULL, PRIMARY KEY(device, seq));
-- Optimize storage (v21), LOCAL ONLY: never in the op log, never synced, cleared by a wipe (see
-- residency.rs). Originals removed or being removed here (state: 2 = Marked, 3 = Offloaded, as
-- `residency::state_code`); no row = the media row and want_blob say where the original is.
CREATE TABLE IF NOT EXISTS offload(media_id TEXT PRIMARY KEY, state INTEGER NOT NULL, at INTEGER NOT NULL, bytes INTEGER NOT NULL DEFAULT 0);
-- When a media was last viewed here (ms): the space policy removes the least recently used first.
CREATE TABLE IF NOT EXISTS media_used(media_id TEXT PRIMARY KEY, at INTEGER NOT NULL);
-- Yes-I-have-the-original answers received: this device's role epoch when it asked, the
-- media's recycle-bin incarnation on the answering device, when it arrived (ms).
CREATE TABLE IF NOT EXISTS remote_copy(media_id TEXT NOT NULL, device TEXT NOT NULL, epoch INTEGER NOT NULL, inc INTEGER NOT NULL, at INTEGER NOT NULL, PRIMARY KEY(media_id, device));
CREATE INDEX IF NOT EXISTS remote_copy_device ON remote_copy(device);
-- Other devices of the account, as their authenticated Hello said (kind: 0 app, 1 server; full: 1
-- if it keeps every original), last seen (ms).
CREATE TABLE IF NOT EXISTS copy_peer(device TEXT PRIMARY KEY, kind INTEGER NOT NULL, seen_at INTEGER NOT NULL, full INTEGER NOT NULL DEFAULT 0);
-- Stored previews of a media, kept when its original is removed (path relative to the library).
CREATE TABLE IF NOT EXISTS preview(media_id TEXT NOT NULL, kind TEXT NOT NULL, side INTEGER NOT NULL, path TEXT NOT NULL, PRIMARY KEY(media_id, kind, side));
";

/// raw tag id → canonical (id, label) after rename rules.
const TAG_VIEW: &str = "CREATE VIEW IF NOT EXISTS tag_c AS SELECT r.id AS raw_id, c.id AS id, c.label AS label FROM tag r JOIN tag c ON c.id = coalesce(r.canon, r.id);";

impl Store {
    pub fn open(path: &str) -> rusqlite::Result<Store> {
        Ok(Self::open_reporting(path)?.0)
    }

    /// Opens the store; the flag is true when an older schema was discarded.
    ///
    /// The whole migration is one transaction, `user_version` included: interrupted at any
    /// point it leaves the old version, and every step checks the schema before changing it,
    /// so running it again is always safe.
    pub fn open_reporting(path: &str) -> rusqlite::Result<(Store, bool)> {
        let conn = Connection::open(path)?;
        // FULL: a committed transaction survives a power loss (not only an app crash)
        conn.execute_batch("PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL; PRAGMA foreign_keys=ON;")?;
        // lower() of SQLite knows ASCII only; terms are lowercased by Rust, for every script
        conn.create_scalar_function("ulower", 1, rusqlite::functions::FunctionFlags::SQLITE_UTF8 | rusqlite::functions::FunctionFlags::SQLITE_DETERMINISTIC, |c| {
            Ok(c.get_raw(0).as_str().map(|t| t.to_lowercase()).unwrap_or_default())
        })?;
        let version: i64 = conn.query_row("PRAGMA user_version", [], |r| r.get(0))?;
        let existed = conn.query_row("SELECT count(*) FROM sqlite_master WHERE type='table'", [], |r| r.get::<_, i64>(0))? > 0;
        if existed && version > VERSION {
            return Err(rusqlite::Error::SqliteFailure(rusqlite::ffi::Error::new(rusqlite::ffi::SQLITE_CANTOPEN),
                Some(tr!("store.newer", version = version, VERSION = VERSION))));
        }
        // A format from before any release, or a damaged version number: never rebuilt from nothing,
        // which would delete the library. It stays as it is, and the person is told.
        if existed && version < OLDEST {
            return Err(rusqlite::Error::SqliteFailure(rusqlite::ffi::Error::new(rusqlite::ffi::SQLITE_CANTOPEN),
                Some(tr!("store.tooOld", version = version))));
        }
        // up to date: opening writes nothing (a full disk must not keep the library from opening)
        if existed && version == VERSION { let sized = all_sized(&conn); return Ok((Store { conn, sized }, false)); }
        conn.execute_batch("BEGIN IMMEDIATE;")?;
        let r: rusqlite::Result<()> = (|| {
            // every table and index of the current format (a new library, and tables added since 14)
            conn.execute_batch(SCHEMA)?;
            // v14 → v15: triage mode is gone; its decisions were local to this device (never in
            // the op log), so the table simply goes.
            conn.execute_batch("DROP TABLE IF EXISTS triage;")?;
            // v15 → v16: every post that arrives looks up its claims by post
            conn.execute_batch("CREATE INDEX IF NOT EXISTS media_claim_post ON media_claim(post_id, media_id);")?;
            conn.execute_batch(TAG_VIEW)?;
            conn.execute_batch(&format!("PRAGMA user_version={VERSION};"))?;
            Ok(())
        })();
        match r {
            Ok(()) => conn.execute_batch("COMMIT;")?,
            Err(e) => { let _ = conn.execute_batch("ROLLBACK;"); return Err(e); }
        }
        let sized = all_sized(&conn);
        Ok((Store { conn, sized }, false))
    }

    /// This install's identity; regenerated after a wipe.
    pub fn device_id(&self) -> rusqlite::Result<String> {
        if let Some(d) = self.meta_get("device")? { return Ok(d); }
        let d = hex::encode(rand::random::<[u8; 8]>());
        self.meta_set("device", &d)?;
        Ok(d)
    }

    /// A new identity for this install, when another device turned out to have the same one (a
    /// library restored from its backup, or copied): every later record is this device's own,
    /// those before stay under the old id (which then shows as a device that went offline).
    /// The old one is kept for the sync page's note.
    pub fn renew_device_id(&self) -> rusqlite::Result<String> {
        let old = self.device_id()?;
        let d = hex::encode(rand::random::<[u8; 8]>());
        self.meta_set("device", &d)?;
        self.meta_set("device_renewed_from", &old)?;
        Ok(d)
    }

    /// The identity this install had before `renew_device_id`, if it was renewed.
    pub fn device_renewed_from(&self) -> rusqlite::Result<Option<String>> { self.meta_get("device_renewed_from") }

    pub fn next_hlc(&self) -> rusqlite::Result<u64> {
        let last: u64 = self.meta_get("hlc")?.and_then(|v| v.parse().ok()).unwrap_or(0);
        let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64);
        let n = crate::crdt::next_hlc(last, now);
        self.meta_set("hlc", &n.to_string())?;
        Ok(n)
    }

    /// Observes a remote clock so later local writes order after it.
    /// A clock far in the future (a wrong date, a forged op) is not adopted: see `rules::observe_clock`.
    pub fn observe_hlc(&self, remote: u64) -> rusqlite::Result<()> {
        let last: u64 = self.meta_get("hlc")?.and_then(|v| v.parse().ok()).unwrap_or(0);
        let next = crate::rules::observe_clock(last, remote, now_ms());
        if next != last { self.meta_set("hlc", &next.to_string())?; }
        Ok(())
    }

    pub(crate) fn record(&self, op: &crate::oplog::Op) -> rusqlite::Result<()> {
        let dev = self.device_id()?;
        let last: i64 = self.conn.query_row("SELECT coalesce(max(seq),0) FROM op WHERE device=?1", [&dev], |r| r.get(0))?;
        let seq = last.checked_add(1).ok_or_else(|| rusqlite::Error::ToSqlConversionFailure(tr!("store.seqExhausted").into()))?;
        let body = serde_json::to_string(op).unwrap();
        // the sync frame holds one op at most and sequence numbers have no gaps: a larger one could
        // never be sent, and everything after it would stay on this device
        if body.len() > crate::sync::MAX_OP_BYTES {
            return Err(rusqlite::Error::ToSqlConversionFailure(tr!("store.opTooLarge", bytes = body.len()).into()));
        }
        self.conn.execute("INSERT INTO op VALUES(?1,?2,?3)", params![dev, seq, body])?;
        Ok(())
    }

    /// Wipes every row. Never recorded in the sync log.
    pub fn wipe(&self) -> rusqlite::Result<()> {
        self.atomic(|| self.conn.execute_batch("DELETE FROM album; DELETE FROM favorite; DELETE FROM tag_src; DELETE FROM tag_media; DELETE FROM ai_done; DELETE FROM tag; DELETE FROM media; DELETE FROM post; DELETE FROM job; DELETE FROM op; DELETE FROM want_blob; DELETE FROM media_claim; DELETE FROM setting; DELETE FROM meta; DELETE FROM trash; DELETE FROM gc; DELETE FROM verified_media; DELETE FROM media_size; DELETE FROM bad_media; DELETE FROM tag_alias; DELETE FROM folder; DELETE FROM folder_media; DELETE FROM recent; DELETE FROM post_added; DELETE FROM op_pending; DELETE FROM ai_fail; DELETE FROM offload; DELETE FROM remote_copy; DELETE FROM copy_peer; DELETE FROM preview; DELETE FROM media_used;"))
    }

    pub fn conn(&self) -> &Connection { &self.conn }

    /// Runs a local change and the records that sync it as one unit (a savepoint, so it nests
    /// inside callers' transactions): killed at any moment, either both are on disk or neither.
    /// Without it a change could survive a crash without its record and never reach other devices.
    pub(crate) fn atomic<T>(&self, f: impl FnOnce() -> rusqlite::Result<T>) -> rusqlite::Result<T> {
        self.conn.execute_batch("SAVEPOINT local_change")?;
        struct Rollback<'a>(&'a Connection, bool);
        impl Drop for Rollback<'_> {
            fn drop(&mut self) { if self.1 { let _ = self.0.execute_batch("ROLLBACK TO local_change; RELEASE local_change"); } }
        }
        let mut rollback = Rollback(&self.conn, true);
        let v = f()?;
        self.conn.execute_batch("RELEASE local_change")?;
        rollback.1 = false;
        Ok(v)
    }
}

/// Wall-clock milliseconds since the Unix epoch.
pub fn now_ms() -> u64 { std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64) }

#[cfg(test)]
mod chatgpt_atomic_tests {
    use super::*;
    #[test]
    fn panic_in_nested_savepoint_rolls_back_and_releases_connection() {
        let db = Store::open(":memory:").unwrap();
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            let _: rusqlite::Result<()> = db.atomic(|| {
                db.set_setting("outer", Some("one"))?;
                db.atomic(|| {
                    db.set_setting("inner", Some("two"))?;
                    panic!("injected panic after writes")
                })
            });
        }));
        assert!(result.is_err());
        assert!(db.conn().is_autocommit());
        assert_eq!(db.setting("outer").unwrap(), None);
        assert_eq!(db.setting("inner").unwrap(), None);
        assert!(db.version_vector().unwrap().is_empty());
        db.set_setting("after", Some("ok")).unwrap();
        assert_eq!(db.setting("after").unwrap(), Some("ok".into()));
    }
}
