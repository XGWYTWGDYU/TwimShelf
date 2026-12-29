//! Posts, their media, sizes and damage.
use super::*;

impl Store {
    /// Local import/download of a post: present fields are written with a fresh clock, so the
    /// latest import wins on every device; absent fields never erase anything.
    pub fn upsert_post(&self, p: &PostMeta) -> rusqlite::Result<()> { self.upsert_post_checked(p, |_, _| false) }

    /// `upsert_post`, and the media that name this post as a claimed owner follow it at once (see
    /// `post_arrived`); `blob_exists` tells whether an awaited file is already on disk.
    pub fn upsert_post_checked(&self, p: &PostMeta, blob_exists: impl Fn(&str, &str) -> bool) -> rusqlite::Result<()> { self.upsert_post_at(p, None, blob_exists) }

    /// `upsert_post_checked` for a post that was given to the app at `at` (ms) and only comes in now
    /// (a share that waited in the inbox, a backup); None: now; 0: not known, and left so (a post
    /// without a record goes by its tweet's time, see `posts_added`). A post already here keeps the earlier of its
    /// time and `at`, so it does not matter whether this or another device's record came first.
    pub fn upsert_post_at(&self, p: &PostMeta, at: Option<u64>, blob_exists: impl Fn(&str, &str) -> bool) -> rusqlite::Result<()> { self.atomic(|| {
        // a record that cannot be sent in one sync frame would block every later one: limits
        // are applied here whatever the source (importers report what they cut)
        let (p, _) = p.clamped();
        // a post new to the library: when it came in (a post imported again keeps its first time)
        let new: bool = !self.conn.prepare_cached("SELECT 1 FROM post WHERE id=?1")?.exists([&p.id])?;
        let hlc = self.next_hlc()?;
        self.apply_post(&p, hlc)?;
        self.record(&crate::oplog::Op::Post { meta: p.clone(), hlc })?;
        match (self.added_at(&p.id)?, at) {
            (None, Some(0)) => {}
            (None, _) if new => self.mark_added(&p.id, at.unwrap_or_else(now_ms))?,
            (Some(had), Some(at)) if at > 0 && at < had => self.mark_added(&p.id, at)?,
            _ => {}
        }
        self.post_arrived(&p.id, &blob_exists)
    }) }

    /// Applies post metadata with the per-field LWW rule (`rules::merge_field`).
    pub(crate) fn apply_post(&self, p: &PostMeta, hlc: u64) -> rusqlite::Result<()> {
        use rusqlite::OptionalExtension;
        type F = Option<(u64, String)>;
        let cur: Option<[F; 5]> = self.conn.query_row(
            "SELECT author_name, h_author, screen_name, h_screen, text, h_text, created_at, h_created, url, h_url FROM post WHERE id=?1", [&p.id],
            |r| {
                let f = |v: usize, h: usize| -> rusqlite::Result<F> { Ok(r.get::<_, Option<String>>(v)?.map(|s| (r.get::<_, i64>(h).unwrap_or(0) as u64, s))) };
                Ok([f(0, 1)?, f(2, 3)?, f(4, 5)?, f(6, 7)?, f(8, 9)?])
            }).optional()?;
        // an empty value is no value: a newer "" (an empty 作者: line, an empty field in a package)
        // must not replace a real one. Normalized the same way on every device, so merges still agree.
        let incoming: [F; 5] = [&p.author_name, &p.screen_name, &p.text, &p.created_at, &p.url]
            .map(|v| v.clone().filter(|s| !s.trim().is_empty()).map(|s| (hlc, s)));
        let base: [F; 5] = cur.unwrap_or_default();
        let m: Vec<F> = base.into_iter().zip(incoming).map(|(a, b)| crate::rules::merge_field(a, b)).collect();
        let v = |i: usize| m[i].as_ref().map(|x| x.1.clone());
        let h = |i: usize| m[i].as_ref().map_or(0, |x| x.0 as i64);
        self.conn.execute("INSERT INTO post(id, author_name, h_author, screen_name, h_screen, text, h_text, created_at, h_created, url, h_url)
            VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11) ON CONFLICT(id) DO UPDATE SET
            author_name=excluded.author_name, h_author=excluded.h_author, screen_name=excluded.screen_name, h_screen=excluded.h_screen,
            text=excluded.text, h_text=excluded.h_text, created_at=excluded.created_at, h_created=excluded.h_created, url=excluded.url, h_url=excluded.h_url",
            params![p.id, v(0), h(0), v(1), h(1), v(2), h(2), v(3), h(3), v(4), h(4)])?;
        Ok(())
    }

    /// Records a locally imported/downloaded file as media of a post. A media that is in the
    /// recycle bin or was deleted is left alone (Ok(false)) unless `revive` (the user explicitly
    /// asked for this post again), which restores it — even after a permanent deletion.
    pub fn add_media(&self, id: &str, post_id: &str, ordinal: i64, kind: &MediaKind, path: &str, revive: bool) -> rusqlite::Result<bool> { self.atomic(|| {
        if self.trash_reg(id)?.state != crate::rules::LIVE {
            if !revive { return Ok(false); }
            self.trash_action(id, crate::rules::TrashAction::Reimport)?;
        }
        self.record_stored_media(id, post_id, ordinal, kind, path)?;
        Ok(true)
    }) }

    /// Records a claim inside the caller's transaction without changing the trash state.
    /// Records that a media already here also belongs to another post (no file comes with it: an
    /// offloaded or missing original stays so). Logged like a new file's claim.
    pub(crate) fn record_claim(&self, id: &str, post_id: &str, ordinal: i64, kind: &MediaKind, path: &str) -> rusqlite::Result<()> {
        if self.conn.prepare_cached("SELECT 1 FROM media_claim WHERE media_id=?1 AND post_id=?2 AND ordinal=?3")?.exists(params![id, post_id, ordinal])? { return Ok(()); }
        self.add_claim(id, post_id, ordinal)?;
        self.refresh_owner(id)?;
        let ext = path.rsplit('.').next().unwrap_or("bin").to_string();
        self.record(&crate::oplog::Op::Media { id: id.into(), post_id: post_id.into(), ordinal, kind: kind.clone(), ext })
    }

    pub(crate) fn record_stored_media(&self, id: &str, post_id: &str, ordinal: i64, kind: &MediaKind, path: &str) -> rusqlite::Result<()> {
        // Log every new claim (a file seen in another post too), not only new files, so all
        // devices see the same set of claims and pick the same owner.
        let new_claim = !self.conn.prepare_cached("SELECT 1 FROM media_claim WHERE media_id=?1 AND post_id=?2 AND ordinal=?3")?.exists(params![id, post_id, ordinal])?;
        self.apply_media(id, post_id, ordinal, kind, path)?;
        if new_claim {
            let ext = path.rsplit('.').next().unwrap_or("bin").to_string();
            self.record(&crate::oplog::Op::Media { id: id.into(), post_id: post_id.into(), ordinal, kind: kind.clone(), ext })?;
        }
        Ok(())
    }

    /// A media without a size may exist again (one arrived, or a size was dropped).
    fn not_all_sized(&self) -> rusqlite::Result<()> {
        if self.sized.swap(false, std::sync::atomic::Ordering::SeqCst) { self.conn.execute("DELETE FROM meta WHERE k=?1", [ALL_SIZED])?; }
        Ok(())
    }

    /// Media whose size has not been read yet: (id, path, kind).
    pub fn media_without_size(&self, limit: usize) -> rusqlite::Result<Vec<(String, String, String)>> {
        use std::sync::atomic::Ordering;
        if self.sized.load(Ordering::SeqCst) { return Ok(vec![]); }
        let mut st = self.conn.prepare_cached("SELECT m.id, m.path, m.kind FROM media m WHERE NOT EXISTS(SELECT 1 FROM media_size s WHERE s.media_id=m.id) LIMIT ?1")?;
        let rows: Vec<(String, String, String)> = st.query_map([limit as i64], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?.collect::<rusqlite::Result<_>>()?;
        // remembered in the library too: the first feed after a start then needs no look at every
        // media (cleared, with the flag, whenever a media arrives or a size is dropped)
        if rows.is_empty() && !self.sized.swap(true, Ordering::SeqCst) { let _ = self.meta_set(ALL_SIZED, "1"); }
        Ok(rows)
    }

    pub fn set_media_sizes(&self, sizes: &[(&str, u32, u32)]) -> rusqlite::Result<()> {
        self.atomic(|| {
            let mut st = self.conn.prepare_cached("INSERT OR REPLACE INTO media_size(media_id, w, h) VALUES(?1, ?2, ?3)")?;
            for (id, w, h) in sizes { st.execute(rusqlite::params![id, w, h])?; }
            Ok(())
        })
    }

    /// The sizes that are known (never 0×0).
    pub fn media_sizes(&self) -> rusqlite::Result<std::collections::HashMap<String, (u32, u32)>> {
        let mut st = self.conn.prepare_cached("SELECT media_id, w, h FROM media_size WHERE w>0 AND h>0")?;
        let rows = st.query_map([], |r| Ok((r.get::<_, String>(0)?, (r.get(1)?, r.get(2)?))))?;
        rows.collect()
    }

    /// Records why a media's file is damaged (or clears it). A media whose original was removed on
    /// purpose (optimize storage: an `offload` row) is never recorded: there is no file to be
    /// damaged, and a record would make sync fetch it again and again (S12). Whatever reports it
    /// (verification, a failed decode, a repair) is ignored.
    pub fn set_bad(&self, media_id: &str, reason: Option<&str>) -> rusqlite::Result<()> {
        match reason {
            Some(_) if self.conn.prepare_cached("SELECT 1 FROM offload WHERE media_id=?1")?.exists([media_id])? => 0,
            Some(r) => self.conn.execute("INSERT OR REPLACE INTO bad_media VALUES(?1,?2,unixepoch())", params![media_id, r])?,
            None => {
                // the file is good again: a size that could not be read while it was missing or
                // damaged (0×0) is read again
                if self.conn.execute("DELETE FROM media_size WHERE media_id=?1 AND (w=0 OR h=0)", [media_id])? > 0 {
                    self.not_all_sized()?;
                }
                self.forget_awaited(media_id)?;
                self.conn.execute("DELETE FROM bad_media WHERE media_id=?1", [media_id])?
            }
        };
        Ok(())
    }

    /// What this device lacks, as part of working out what to ask peers for: a media whose file
    /// is gone (deleted by hand, a cleaning tool) is marked `missing`, which `wanted_blobs` asks
    /// peers for; one whose file came back is unmarked. Nothing is sent to peers: a missing file
    /// is not a deletion, so the others never lose theirs. Returns how many were newly missing.
    /// A media whose original was removed on purpose (optimize storage: an `offload` row) is
    /// never missing (S12).
    pub fn note_missing_files(&self, exists: impl Fn(&str) -> bool) -> rusqlite::Result<usize> {
        let rows: Vec<(String, String, Option<String>)> = {
            let mut st = self.conn.prepare("SELECT m.id, m.path, b.reason FROM media m LEFT JOIN bad_media b ON b.media_id=m.id WHERE m.path IS NOT NULL AND NOT EXISTS(SELECT 1 FROM trash x WHERE x.media_id=m.id AND x.state=2) AND NOT EXISTS(SELECT 1 FROM offload o WHERE o.media_id=m.id)")?;
            let v = st.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?.collect::<Result<_, _>>()?;
            v
        };
        let mut newly = 0;
        self.atomic(|| {
            for (id, path, reason) in &rows {
                let there = exists(path);
                match (there, reason.as_deref()) {
                    (false, Some("missing")) | (true, None) => {}
                    (false, _) => { self.set_bad(id, Some("missing"))?; newly += 1; }
                    (true, Some("missing")) => self.set_bad(id, None)?,
                    (true, Some(_)) => {}
                }
            }
            Ok(())
        })?;
        Ok(newly)
    }

    pub fn bad_reason(&self, media_id: &str) -> rusqlite::Result<Option<String>> {
        use rusqlite::OptionalExtension;
        self.conn.query_row("SELECT reason FROM bad_media WHERE media_id=?1", [media_id], |r| r.get(0)).optional()
    }

    /// Live media rows (id, relative path), for verification; not those whose original was
    /// removed on purpose (optimize storage), which have no file to check (S12).
    pub fn live_media_paths(&self) -> rusqlite::Result<Vec<(String, String)>> {
        let mut st = self.conn.prepare(&format!("SELECT m.id, m.path FROM media m WHERE {LIVE_SQL} AND NOT EXISTS(SELECT 1 FROM offload o WHERE o.media_id=m.id) ORDER BY m.rowid"))?;
        let v = st.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?.collect();
        v
    }

    /// One media row: (post id, ordinal, kind, relative path).
    pub fn media_row(&self, media_id: &str) -> rusqlite::Result<Option<(String, i64, String, String)>> {
        use rusqlite::OptionalExtension;
        self.conn.query_row("SELECT post_id, ordinal, kind, path FROM media WHERE id=?1", [media_id], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?))).optional()
    }

    pub fn post_meta(&self, post_id: &str) -> rusqlite::Result<Option<PostMeta>> {
        use rusqlite::OptionalExtension;
        self.conn.query_row("SELECT id, author_name, screen_name, text, created_at, url FROM post WHERE id=?1", [post_id],
            |r| Ok(PostMeta { id: r.get(0)?, author_name: r.get(1)?, screen_name: r.get(2)?, text: r.get(3)?, created_at: r.get(4)?, url: r.get(5)? })).optional()
    }

    /// Inserts a media row; returns whether it was new.
    /// Records a claim (`post_id`, `ordinal`) of a stored file and makes the media row show the
    /// owner: the smallest claim whose post is known (`rules::merge_owner` over every claim).
    /// Returns whether the media row is new.
    pub(crate) fn apply_media(&self, id: &str, post_id: &str, ordinal: i64, kind: &MediaKind, path: &str) -> rusqlite::Result<bool> {
        let k = match kind { MediaKind::Photo => "photo", MediaKind::Video => "video" };
        use rusqlite::OptionalExtension;
        self.add_claim(id, post_id, ordinal)?;
        let owner = self.known_owner(id)?.unwrap_or((post_id.to_string(), ordinal));
        let cur: Option<(String, i64)> = self.conn.query_row("SELECT post_id, ordinal FROM media WHERE id=?1", [id], |r| Ok((r.get(0)?, r.get(1)?))).optional()?;
        match cur {
            None => {
                self.conn.execute("DELETE FROM offload WHERE media_id=?1", [id])?;
                self.not_all_sized()?;
                self.conn.execute("INSERT INTO media VALUES(?1,?2,?3,?4,?5)", params![id, owner.0, owner.1, k, path])?;
                self.conn.execute("DELETE FROM want_blob WHERE media_id=?1", [id])?;
                Ok(true)
            }
            Some(c) => {
                // the file was just stored here again (an import of it; a claim alone goes through
                // `record_claim`): an offloaded original has arrived, a missing one is back, and it
                // may be under another extension (as `blob_arrived` does for a fetched one)
                self.conn.execute("DELETE FROM offload WHERE media_id=?1 AND state=3", [id])?;
                if owner != c { self.conn.execute("UPDATE media SET post_id=?2, ordinal=?3 WHERE id=?1", params![id, owner.0, owner.1])?; }
                self.conn.execute("UPDATE media SET path=?2 WHERE id=?1 AND path IS NOT ?2", params![id, path])?;
                if self.conn.execute("DELETE FROM bad_media WHERE media_id=?1 AND reason='missing'", [id])? > 0 {
                    self.set_bad(id, None)?;
                }
                Ok(false)
            }
        }
    }

    pub(crate) fn add_claim(&self, id: &str, post_id: &str, ordinal: i64) -> rusqlite::Result<()> {
        self.conn.prepare_cached("INSERT OR IGNORE INTO media_claim VALUES(?1,?2,?3)")?.execute(params![id, post_id, ordinal]).map(|_| ())
    }

    /// The owner of a media: the smallest of its claims whose post is known here.
    pub(crate) fn known_owner(&self, id: &str) -> rusqlite::Result<Option<(String, i64)>> {
        let mut st = self.conn.prepare_cached("SELECT c.post_id, c.ordinal FROM media_claim c JOIN post p ON p.id=c.post_id WHERE c.media_id=?1")?;
        let claims: Vec<(String, i64)> = st.query_map([id], |r| Ok((r.get(0)?, r.get(1)?)))?.collect::<Result<_, _>>()?;
        Ok(claims.into_iter().reduce(crate::rules::merge_owner))
    }

    /// Re-derives the owner shown for a stored media (after a claim's post arrived).
    pub(crate) fn refresh_owner(&self, id: &str) -> rusqlite::Result<()> {
        if let Some(o) = self.known_owner(id)? {
            self.conn.execute("UPDATE media SET post_id=?2, ordinal=?3 WHERE id=?1 AND (post_id, ordinal) IS NOT (?2, ?3)", params![id, o.0, o.1])?;
        }
        Ok(())
    }

    /// The claims of media by posts other than the one shown as their owner, with those posts: what
    /// a feed does not list, and a backup must keep. (media, ordinal, post)
    pub fn secondary_claims(&self) -> rusqlite::Result<Vec<(String, i64, PostMeta)>> {
        let mut st = self.conn.prepare("SELECT c.media_id, c.ordinal, c.post_id FROM media_claim c JOIN media m ON m.id=c.media_id JOIN post p ON p.id=c.post_id WHERE NOT (c.post_id=m.post_id AND c.ordinal=m.ordinal) ORDER BY c.post_id, c.ordinal")?;
        let rows: Vec<(String, i64, String)> = st.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?.collect::<Result<_, _>>()?;
        let mut out = Vec::with_capacity(rows.len());
        for (media, ordinal, post) in rows {
            if let Some(meta) = self.post_meta(&post)? { out.push((media, ordinal, meta)); }
        }
        Ok(out)
    }

    /// Media this device knows for a post: every claim (live, binned, deleted, or still arriving).
    pub fn post_media_count(&self, post_id: &str) -> rusqlite::Result<i64> {
        self.conn.query_row("SELECT (SELECT count(*) FROM media WHERE post_id=?1) + (SELECT count(*) FROM want_blob WHERE post_id=?1)", [post_id], |r| r.get(0))
    }

    /// Live media of a post.
    pub fn post_live_count(&self, post_id: &str) -> rusqlite::Result<i64> {
        self.conn.query_row(&format!("SELECT count(*) FROM media m WHERE m.post_id=?1 AND {LIVE_SQL}"), [post_id], |r| r.get(0))
    }
}
