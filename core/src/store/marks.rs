//! Favorites, the album, and when a post came in.
use super::*;

impl Store {
    /// Every (post, mark time) of 最近添加.
    pub(crate) fn all_recent(&self) -> rusqlite::Result<Vec<(String, u64)>> {
        let mut st = self.conn.prepare("SELECT post_id, at FROM recent")?;
        let v = st.query_map([], |r| Ok((r.get(0)?, r.get::<_, i64>(1)? as u64)))?.collect();
        v
    }

    /// Records when a post came into the library (ms), for sync.
    pub fn mark_added(&self, post_id: &str, at: u64) -> rusqlite::Result<()> { self.atomic(|| {
        self.apply_added(post_id, at)?;
        self.record(&crate::oplog::Op::Added { post_id: post_id.into(), at })
    }) }

    /// Every recorded time a post came into the library (ms).
    pub fn all_added(&self) -> rusqlite::Result<Vec<(String, u64)>> {
        let mut st = self.conn.prepare("SELECT post_id, at FROM post_added")?;
        let v = st.query_map([], |r| Ok((r.get(0)?, r.get::<_, i64>(1)?.max(0) as u64)))?.collect();
        v
    }

    pub(crate) fn added_at(&self, post_id: &str) -> rusqlite::Result<Option<u64>> {
        use rusqlite::OptionalExtension;
        self.conn.prepare_cached("SELECT at FROM post_added WHERE post_id=?1")?.query_row([post_id], |r| r.get::<_, i64>(0)).optional().map(|v| v.map(|a| a.max(0) as u64))
    }

    pub(crate) fn apply_added(&self, post_id: &str, at: u64) -> rusqlite::Result<()> {
        if at == 0 { return Ok(()) }    // no time: nothing to keep
        let at = crate::rules::merge_added(self.added_at(post_id)?.unwrap_or(0), at).min(i64::MAX as u64) as i64;
        self.conn.execute("INSERT INTO post_added VALUES(?1,?2) ON CONFLICT(post_id) DO UPDATE SET at=excluded.at", params![post_id, at])?;
        Ok(())
    }

    /// Marks a post "最近添加" at `at` (ms) and records it for sync.
    pub fn mark_recent(&self, post_id: &str, at: u64) -> rusqlite::Result<()> { self.atomic(|| {
        self.apply_recent(post_id, at)?;
        self.record(&crate::oplog::Op::Recent { post_id: post_id.into(), at })
    }) }

    /// Marks a media as brought in through a share extension (从相册导入); synced.
    pub fn mark_album(&self, media_id: &str) -> rusqlite::Result<()> { self.atomic(|| {
        if self.conn.execute("INSERT OR IGNORE INTO album VALUES(?1)", [media_id])? > 0 {
            self.record(&crate::oplog::Op::Album { media_id: media_id.into() })?;
        }
        Ok(())
    }) }

    pub(crate) fn apply_album(&self, media_id: &str) -> rusqlite::Result<()> {
        self.conn.execute("INSERT OR IGNORE INTO album VALUES(?1)", [media_id])?;
        Ok(())
    }

    pub fn album_media(&self) -> rusqlite::Result<std::collections::HashSet<String>> {
        let mut st = self.conn.prepare_cached("SELECT media_id FROM album")?;
        let v = st.query_map([], |r| r.get(0))?.collect();
        v
    }

    pub(crate) fn favorite_reg(&self, media_id: &str) -> rusqlite::Result<Option<crate::crdt::TagReg>> {
        use rusqlite::OptionalExtension;
        self.conn.query_row("SELECT present, hlc FROM favorite WHERE media_id=?1", [media_id],
            |r| Ok(crate::crdt::TagReg { origin: r.get(0)?, hlc: r.get::<_, i64>(1)? as u64 })).optional()
    }

    fn put_favorite(&self, media_id: &str, r: crate::crdt::TagReg) -> rusqlite::Result<()> {
        self.conn.execute("INSERT INTO favorite VALUES(?1,?2,?3) ON CONFLICT(media_id) DO UPDATE SET present=excluded.present, hlc=excluded.hlc",
            params![media_id, r.origin, r.hlc as i64])?;
        Ok(())
    }

    /// Sets or clears a media's favorite mark locally (LWW register, synced). Returns whether it changed.
    pub fn set_favorite(&self, media_id: &str, present: bool) -> rusqlite::Result<bool> { self.atomic(|| {
        if self.favorite_reg(media_id)?.map_or(0, |r| r.origin) == present as u8 { return Ok(false); }
        let r = crate::crdt::TagReg { origin: present as u8, hlc: self.next_hlc()? };
        self.put_favorite(media_id, r)?;
        self.record(&crate::oplog::Op::Favorite { media_id: media_id.into(), present, hlc: r.hlc })?;
        Ok(true)
    }) }

    pub(crate) fn apply_favorite(&self, media_id: &str, incoming: crate::crdt::TagReg) -> rusqlite::Result<()> {
        let cur = self.favorite_reg(media_id)?;
        let m = cur.map_or(incoming, |c| crate::crdt::merge_tag(c, incoming));
        if Some(m) != cur { self.put_favorite(media_id, m)?; }
        Ok(())
    }

    pub fn favorite_media(&self) -> rusqlite::Result<std::collections::HashSet<String>> {
        let mut st = self.conn.prepare_cached("SELECT media_id FROM favorite WHERE present=1")?;
        let v = st.query_map([], |r| r.get(0))?.collect();
        v
    }

    /// Merges a mark (max of the two times, `rules::merge_recent`).
    pub(crate) fn apply_recent(&self, post_id: &str, at: u64) -> rusqlite::Result<()> {
        let cur = self.recent_at(post_id)?;
        let at = crate::rules::merge_recent(cur, at).min(i64::MAX as u64) as i64;
        self.conn.execute("INSERT INTO recent VALUES(?1,?2) ON CONFLICT(post_id) DO UPDATE SET at=excluded.at", params![post_id, at])?;
        Ok(())
    }

    /// Mark time of a post (0 = none).
    pub fn recent_at(&self, post_id: &str) -> rusqlite::Result<u64> {
        use rusqlite::OptionalExtension;
        Ok(self.conn.query_row("SELECT at FROM recent WHERE post_id=?1", [post_id], |r| r.get::<_, i64>(0)).optional()?.unwrap_or(0).max(0) as u64)
    }

    /// Posts whose mark is active at `now` (`rules::recent_active`).
    pub fn recent_posts(&self, now: u64) -> rusqlite::Result<std::collections::HashSet<String>> {
        let mut st = self.conn.prepare_cached("SELECT post_id, at FROM recent")?;
        let rows = st.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?.max(0) as u64)))?;
        let mut out = std::collections::HashSet::new();
        for r in rows { let (p, at) = r?; if crate::rules::recent_active(at, now) { out.insert(p); } }
        Ok(out)
    }

    /// Drops local rows of marks expired for over a day. Not an op: the register only grows, so
    /// a re-delivered old mark is merely expired again.
    pub fn prune_recent(&self, now: u64) -> rusqlite::Result<usize> {
        let cutoff = now.saturating_sub(crate::rules::RECENT_MS + 86_400_000).min(i64::MAX as u64) as i64;
        self.conn.execute("DELETE FROM recent WHERE at < ?1", [cutoff])
    }
}
