//! What the queue has still to do, and the attempts that failed. An attempt is counted on this
//! device only and never syncs; the record that a model has analysed a media does (`crate::tags`).
use crate::store::{Store, LIVE_SQL};
use rusqlite::params;

/// An AI attempt's earlier reason and time, held from `ai_attempt_begin` to `ai_attempt_undo`.
static AI_BEFORE: std::sync::Mutex<std::collections::BTreeMap<(String, String), (String, i64)>> = std::sync::Mutex::new(std::collections::BTreeMap::new());

/// A media row needing AI work.
#[derive(Debug, serde::Serialize)]
pub struct MediaRef {
    pub media_id: String,
    pub path: String,
    pub kind: String,
    /// The post's text (context for AI tagging; author fields are deliberately not included).
    pub text: Option<String>,
}

/// A media this device could not analyse (`Store::ai_failures`).
#[derive(Debug, serde::Serialize)]
pub struct AiFailure { pub media_id: String, pub model: String, pub attempts: i64, pub reason: String, pub at: i64 }

/// AI analysis attempts after which this device stops trying a media (another device still can).
pub const MAX_AI_ATTEMPTS: i64 = 2;

/// Whether this device skips a media for now: it failed `MAX_AI_ATTEMPTS` times here, or once
/// during the current run (the SQL in `Store::media_needing_ai_for` is the same condition).
/// `failed_at`/`run_start` are 0 when unknown.
pub fn ai_skip(attempts: i64, failed_at: i64, run_start: i64) -> bool {
    attempts >= MAX_AI_ATTEMPTS || (attempts > 0 && run_start > 0 && failed_at >= run_start)
}

impl Store {
    /// Media no model has analysed yet (switching the default model does not re-trigger work).
    pub fn media_needing_ai(&self, limit: i64) -> rusqlite::Result<Vec<MediaRef>> {
        self.media_needing_ai_for("", 0, limit)
    }

    /// The same for `model` on this device: media whose analysis failed here `MAX_AI_ATTEMPTS`
    /// times, or once since `since` (the current run), are left out, so one image that cannot
    /// be analysed never blocks the rest of the queue (`ai_skip`).
    pub fn media_needing_ai_for(&self, model: &str, since: i64, limit: i64) -> rusqlite::Result<Vec<MediaRef>> {
        let mut st = self.conn().prepare(&format!("SELECT m.id, m.path, m.kind, p.text FROM media m JOIN post p ON p.id=m.post_id WHERE m.id NOT IN (SELECT media_id FROM ai_done) AND NOT EXISTS(SELECT 1 FROM trash x WHERE x.media_id=m.id AND x.state!=0)
            AND NOT EXISTS(SELECT 1 FROM ai_fail f WHERE f.media_id=m.id AND f.model=?2 AND (f.attempts>={} OR (?3>0 AND f.attempts>0 AND f.at>=?3))) ORDER BY m.rowid LIMIT ?1", MAX_AI_ATTEMPTS))?;
        let v = st.query_map(params![limit, model, since], |r| Ok(MediaRef { media_id: r.get(0)?, path: r.get(1)?, kind: r.get(2)?, text: r.get(3)? }))?.collect();
        v
    }

    /// Counts an attempt before the model runs (so a crash during it counts too); `reason` is
    /// what is shown if nothing else is recorded. Local only.
    pub fn ai_attempt_begin(&self, media_id: &str, model: &str, now: i64) -> rusqlite::Result<()> { self.atomic(|| {
        use rusqlite::OptionalExtension;
        // what it was, for `ai_attempt_undo` (begin and undo come from the same run of the app)
        let before: Option<(String, i64)> = self.conn().query_row("SELECT reason, at FROM ai_fail WHERE media_id=?1 AND model=?2", params![media_id, model], |r| Ok((r.get(0)?, r.get(1)?))).optional()?;
        let mut held = AI_BEFORE.lock().unwrap_or_else(|e| e.into_inner());
        match before { Some(b) => { held.insert((media_id.to_string(), model.to_string()), b); } None => { held.remove(&(media_id.to_string(), model.to_string())); } }
        self.conn().execute("INSERT INTO ai_fail VALUES(?1,?2,1,'@ai.crashed',?3) ON CONFLICT(media_id, model) DO UPDATE SET attempts=attempts+1, reason='@ai.crashed', at=?3",
            params![media_id, model, now]).map(|_| ())
    }) }

    /// The attempt failed with an error (already counted by `ai_attempt_begin`).
    pub fn ai_attempt_failed(&self, media_id: &str, model: &str, reason: &str) -> rusqlite::Result<()> {
        self.conn().execute("UPDATE ai_fail SET reason=?3 WHERE media_id=?1 AND model=?2", params![media_id, model, reason]).map(|_| ())
    }

    /// The attempt did not count against the media (the run stopped for a reason of its own:
    /// cancelled, the model could not load): back to how it was before `ai_attempt_begin`.
    pub fn ai_attempt_undo(&self, media_id: &str, model: &str) -> rusqlite::Result<()> { self.atomic(|| {
        let before = AI_BEFORE.lock().unwrap_or_else(|e| e.into_inner()).remove(&(media_id.to_string(), model.to_string()));
        self.conn().execute("UPDATE ai_fail SET attempts=attempts-1 WHERE media_id=?1 AND model=?2", params![media_id, model])?;
        // the reason and time it had (not "crashed" and now, which would also pass it over in this run)
        if let Some((reason, at)) = before {
            self.conn().execute("UPDATE ai_fail SET reason=?3, at=?4 WHERE media_id=?1 AND model=?2", params![media_id, model, reason, at])?;
        }
        self.conn().execute("DELETE FROM ai_fail WHERE media_id=?1 AND model=?2 AND attempts<=0", params![media_id, model]).map(|_| ())
    }) }

    /// Media this device gave up on (live, not analysed by any device yet), with the reason.
    pub fn ai_failures(&self) -> rusqlite::Result<Vec<AiFailure>> {
        let mut st = self.conn().prepare(&format!("SELECT f.media_id, f.model, f.attempts, f.reason, f.at FROM ai_fail f JOIN media m ON m.id=f.media_id
            WHERE f.attempts>={} AND f.media_id NOT IN (SELECT media_id FROM ai_done) AND NOT EXISTS(SELECT 1 FROM trash x WHERE x.media_id=m.id AND x.state!=0) ORDER BY f.at DESC", MAX_AI_ATTEMPTS))?;
        let v = st.query_map([], |r| Ok(AiFailure { media_id: r.get(0)?, model: r.get(1)?, attempts: r.get(2)?, reason: Self::shown_reason(r.get(3)?), at: r.get(4)? }))?.collect();
        v
    }

    /// A stored reason that is a message key ("@ai.crashed") in the current language.
    fn shown_reason(r: String) -> String { match r.strip_prefix('@') { Some(k) => crate::i18n::text(k), None => r } }

    /// Lets this device try those media again.
    pub fn ai_failures_clear(&self) -> rusqlite::Result<usize> { self.conn().execute("DELETE FROM ai_fail", []) }

    /// Every media, in a stable order, for "re-tag all".
    /// Live media after `after` in id order (keyset paging: media added or deleted during a long
    /// run never make it skip or repeat any, as an OFFSET over a changing table would).
    pub fn media_page(&self, after: &str, limit: i64) -> rusqlite::Result<Vec<MediaRef>> {
        let mut st = self.conn().prepare("SELECT m.id, m.path, m.kind, p.text FROM media m JOIN post p ON p.id=m.post_id WHERE m.id > ?1 AND NOT EXISTS(SELECT 1 FROM trash x WHERE x.media_id=m.id AND x.state!=0) ORDER BY m.id LIMIT ?2")?;
        let v = st.query_map(params![after, limit], |r| Ok(MediaRef { media_id: r.get(0)?, path: r.get(1)?, kind: r.get(2)?, text: r.get(3)? }))?.collect();
        v
    }

    /// One live media, for "re-tag this".
    pub fn media_ref(&self, media_id: &str) -> rusqlite::Result<Option<MediaRef>> {
        use rusqlite::OptionalExtension;
        self.conn().query_row(&format!("SELECT m.id, m.path, m.kind, p.text FROM media m JOIN post p ON p.id=m.post_id WHERE m.id=?1 AND {LIVE_SQL}"), [media_id],
            |r| Ok(MediaRef { media_id: r.get(0)?, path: r.get(1)?, kind: r.get(2)?, text: r.get(3)? })).optional()
    }

    /// (media analysed by any model, total media).
    pub fn ai_counts(&self) -> rusqlite::Result<(i64, i64)> {
        let total = self.conn().query_row(&format!("SELECT count(*) FROM media m WHERE {LIVE_SQL}"), [], |r| r.get(0))?;
        let done = self.conn().query_row(&format!("SELECT count(DISTINCT a.media_id) FROM ai_done a JOIN media m ON m.id=a.media_id WHERE {LIVE_SQL}"), [], |r| r.get(0))?;
        Ok((done, total))
    }
}
