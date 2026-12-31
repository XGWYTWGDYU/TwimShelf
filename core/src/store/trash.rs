//! The recycle bin.
use super::*;

/// A media in the recycle bin.
#[derive(Debug, serde::Serialize)]
pub struct TrashItem { #[serde(flatten)] pub item: FeedItem, /// When it was moved to the bin (ms since 1970).
    pub trashed_at_ms: u64 }

impl Store {
    pub fn trash_reg(&self, media_id: &str) -> rusqlite::Result<crate::rules::TrashReg> {
        use rusqlite::OptionalExtension;
        Ok(self.conn.query_row("SELECT inc, state, hlc FROM trash WHERE media_id=?1", [media_id],
            |r| Ok(crate::rules::TrashReg { inc: r.get::<_, i64>(0)? as u32, state: r.get(1)?, hlc: r.get::<_, i64>(2)? as u64 })).optional()?.unwrap_or_default())
    }

    fn put_trash(&self, media_id: &str, r: crate::rules::TrashReg, prev: crate::rules::TrashReg) -> rusqlite::Result<()> {
        self.conn.execute("INSERT INTO trash VALUES(?1,?2,?3,?4) ON CONFLICT(media_id) DO UPDATE SET inc=excluded.inc, state=excluded.state, hlc=excluded.hlc",
            params![media_id, r.inc as i64, r.state, r.hlc as i64])?;
        // Entering the deleted state schedules the file for removal on this device.
        if r.state == crate::rules::PURGED && prev.state != crate::rules::PURGED {
            self.conn.execute("INSERT OR IGNORE INTO gc VALUES(?1)", [media_id])?;
        }
        Ok(())
    }

    /// Applies a local recycle-bin action (see `rules::trash_step`); false when it does not apply.
    /// A restore is refused here while the media's original is removed on purpose (optimize
    /// storage, `offload::restore_allowed`): a restore wins over a concurrent permanent deletion
    /// elsewhere, so the device restoring must hold the original. It is fetched first. The same
    /// goes for an original never stored here, and for one asked for again after optimize storage
    /// was switched off that is not back yet (missing, with its preview kept: as
    /// `originals_away` counts it). (A file missing for another reason restores as before this
    /// feature: S11, plan §7.)
    pub fn trash_action(&self, media_id: &str, a: crate::rules::TrashAction) -> rusqlite::Result<bool> { self.atomic(|| {
        if a == crate::rules::TrashAction::Restore && (self.conn.prepare_cached("SELECT 1 FROM offload WHERE media_id=?1")?.exists([media_id])? || self.is_awaited(media_id)?
            || !self.originals_away(&[media_id.to_string()])?.is_empty()) {
            return Ok(false);
        }
        let cur = self.trash_reg(media_id)?;
        let Some(next) = crate::rules::trash_step(cur, a, self.next_hlc()?) else { return Ok(false) };
        self.put_trash(media_id, next, cur)?;
        self.record(&crate::oplog::Op::Trash { media_id: media_id.into(), inc: next.inc, state: next.state, hlc: next.hlc })?;
        Ok(true)
    }) }

    pub(crate) fn apply_trash(&self, media_id: &str, incoming: crate::rules::TrashReg) -> rusqlite::Result<()> {
        let cur = self.trash_reg(media_id)?;
        let m = crate::rules::merge_trash(cur, incoming);
        if m != cur { self.put_trash(media_id, m, cur)?; }
        Ok(())
    }

    /// Live media of a post (what "delete post" moves to the bin).
    pub fn live_media_of_post(&self, post_id: &str) -> rusqlite::Result<Vec<String>> {
        let mut st = self.conn.prepare(&format!("SELECT m.id FROM media m WHERE m.post_id=?1 AND {LIVE_SQL} ORDER BY m.ordinal"))?;
        let v = st.query_map([post_id], |r| r.get(0))?.collect();
        v
    }

    /// Media of a post still awaited from another device (not in the bin): deleting the post
    /// deletes them too, so they do not appear later as a "revived" post.
    pub fn pending_media_of_post(&self, post_id: &str) -> rusqlite::Result<Vec<String>> {
        let mut st = self.conn.prepare("SELECT w.media_id FROM want_blob w WHERE EXISTS(SELECT 1 FROM media_claim c WHERE c.media_id=w.media_id AND c.post_id=?1) AND NOT EXISTS(SELECT 1 FROM trash x WHERE x.media_id=w.media_id AND x.state>0) ORDER BY w.ordinal")?;
        let v = st.query_map([post_id], |r| r.get(0))?.collect();
        v
    }

    /// Media in the bin (state Trashed), newest first. Only media whose file is on this device.
    pub fn trash_items(&self) -> rusqlite::Result<Vec<TrashItem>> {
        let sql = "SELECT m.id, m.post_id, m.ordinal, m.kind, m.path, p.text, p.author_name, p.screen_name, p.url, p.created_at FROM media m JOIN post p ON p.id=m.post_id JOIN trash x ON x.media_id=m.id WHERE x.state=1 ORDER BY x.hlc DESC";
        let items = self.query_items(sql, &[])?;
        let mut out = Vec::with_capacity(items.len());
        for it in items {
            let r = self.trash_reg(&it.media_id)?;
            out.push(TrashItem { item: it, trashed_at_ms: r.hlc >> 16 });
        }
        Ok(out)
    }

    /// Every media currently in the bin (including ones whose file has not arrived here yet).
    pub fn trashed_ids(&self) -> rusqlite::Result<Vec<(String, crate::rules::TrashReg)>> {
        let mut st = self.conn.prepare("SELECT media_id, inc, state, hlc FROM trash WHERE state=1")?;
        let v = st.query_map([], |r| Ok((r.get(0)?, crate::rules::TrashReg { inc: r.get::<_, i64>(1)? as u32, state: r.get(2)?, hlc: r.get::<_, i64>(3)? as u64 })))?.collect();
        v
    }

    /// Deleted media whose file removal is pending, with the blob path (from the media row, or
    /// from the awaited-file record when the media was never shown here).
    pub fn gc_pending(&self) -> rusqlite::Result<Vec<(String, Option<String>)>> {
        let mut st = self.conn.prepare("SELECT g.media_id, m.path, w.ext FROM gc g LEFT JOIN media m ON m.id=g.media_id LEFT JOIN want_blob w ON w.media_id=g.media_id")?;
        let rows: Vec<(String, Option<String>, Option<String>)> = st.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?.collect::<Result<_, _>>()?;
        // a media that was never shown here (its post had not arrived) has no row, but its file may
        // be on disk under the name it would have: that is the file to remove
        Ok(rows.into_iter().map(|(id, path, ext)| { let p = path.or_else(|| ext.map(|e| crate::oplog::blob_rel(&id, &e))); (id, p) }).collect())
    }

    /// After the file of a deleted media was removed: its claim moves back to `want_blob` (so a
    /// later restore on another device can fetch it again; the purge filter keeps it unrequested).
    pub fn gc_done(&self, media_id: &str) -> rusqlite::Result<()> {
        if self.trash_reg(media_id)?.state == crate::rules::PURGED {
            self.conn.execute("INSERT OR REPLACE INTO want_blob SELECT id, post_id, ordinal, kind, substr(path, length(rtrim(path, replace(path, '.', ''))) + 1) FROM media WHERE id=?1", [media_id])?;
            self.conn.execute("DELETE FROM media WHERE id=?1", [media_id])?;
            self.conn.execute("DELETE FROM bad_media WHERE media_id=?1", [media_id])?;
            self.forget_offload(media_id)?;
        }
        self.conn.execute("DELETE FROM gc WHERE media_id=?1", [media_id])?;
        Ok(())
    }
}
