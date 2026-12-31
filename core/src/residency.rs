//! Where originals are on this device (优化存储), as the store keeps it: the role, the residency of
//! each media, the confirmations received from other devices and the stored previews. Everything
//! here is LOCAL ONLY (never in the op log, never synced: S9) and cleared by a wipe. The decisions
//! themselves are the pure rules of `offload.rs`; this module only reads and writes their inputs.
//!
//! A media's residency is derived, so the old meaning of the tables stays true wherever this
//! feature is off: an `offload` row says Marked or Offloaded; otherwise a permanent deletion says
//! Purged, a `media` row says Present and a `want_blob` row says Wanted.
//!
//! A media whose original was never stored here, but whose preview came from another device, is
//! wanted and already shown: it has a `media` row, is noted as a missing file (so any version of
//! the app asks for it) and has an `awaited:<id>` entry in `meta`, which tells it from a file that
//! was here and got lost. `bytes:<id>` keeps the size of an original that is not here, once known.
use crate::offload::{self, Confirmation, DeviceKind, Residency, Role};
use crate::store::Store;
use rusqlite::{params, OptionalExtension};

const ROLE_KEY: &str = "offload_role";
const EPOCH_KEY: &str = "offload_epoch";

/// SQL: the media `{id}` is shown by a preview from another device, its original never stored here.
pub(crate) fn awaited_sql(id: &str) -> String {
    format!("(EXISTS(SELECT 1 FROM meta WHERE k='awaited:'||{id}) AND EXISTS(SELECT 1 FROM bad_media WHERE media_id={id} AND reason='missing'))")
}

/// An original this device does not have and wants.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Awaited {
    pub id: String,
    pub ext: String,
    pub video: bool,
    /// Its preview is recorded here.
    pub preview: bool,
    /// Its size, if a device said it.
    pub bytes: Option<u64>,
}

/// The code of an `offload` row (only these two are stored).
pub fn state_code(r: Residency) -> Option<i64> {
    match r { Residency::Marked => Some(2), Residency::Offloaded => Some(3), _ => None }
}
fn from_code(c: i64) -> Option<Residency> {
    match c { 2 => Some(Residency::Marked), 3 => Some(Residency::Offloaded), _ => None }
}
fn kind_code(k: DeviceKind) -> i64 { match k { DeviceKind::App => 0, DeviceKind::Server => 1 } }

/// One confirmation as stored, with the confirming device's kind.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StoredCopy { pub device: String, pub kind: DeviceKind, pub confirmation: Confirmation }

impl Store {
    /// This device's role and role epoch (`Full`, 0 for a library that never switched).
    pub fn offload_role(&self) -> rusqlite::Result<(Role, u32)> {
        let role = match self.meta_get(ROLE_KEY)?.as_deref() { Some("offloading") => Role::Offloading, _ => Role::Full };
        let epoch = self.meta_get(EPOCH_KEY)?.and_then(|v| v.parse().ok()).unwrap_or(0);
        Ok((role, epoch))
    }

    /// Records a role switch decided by `offload::role_switch` (role and epoch together).
    pub fn set_offload_role(&self, role: Role, epoch: u32) -> rusqlite::Result<()> {
        self.atomic(|| {
            self.meta_set(ROLE_KEY, match role { Role::Full => "full", Role::Offloading => "offloading" })?;
            self.meta_set(EPOCH_KEY, &epoch.to_string())
        })
    }

    /// The residency of a media here; `None` for a media this device knows nothing of.
    pub fn residency(&self, media_id: &str) -> rusqlite::Result<Option<Residency>> {
        let c = self.conn();
        // a permanent deletion first: its file and offload state are being removed (`settle`)
        if self.trash_reg(media_id)?.state == crate::rules::PURGED { return Ok(Some(Residency::Purged)); }
        if let Some(code) = c.prepare_cached("SELECT state FROM offload WHERE media_id=?1")?.query_row([media_id], |r| r.get::<_, i64>(0)).optional()? {
            if let Some(r) = from_code(code) { return Ok(Some(r)); }
        }
        if c.prepare_cached("SELECT 1 FROM media WHERE id=?1")?.exists([media_id])? {
            // a file found missing is asked for again: wanted, though the row stays
            return Ok(Some(if self.bad_reason(media_id)?.as_deref() == Some("missing") { Residency::Wanted } else { Residency::Present }));
        }
        if c.prepare_cached("SELECT 1 FROM want_blob WHERE media_id=?1")?.exists([media_id])? { return Ok(Some(Residency::Wanted)); }
        Ok(None)
    }

    /// Writes the stored part of a residency: Marked or Offloaded get a row, anything else
    /// removes it (the other tables then say where the original is).
    pub fn set_residency(&self, media_id: &str, r: Residency, at_ms: u64) -> rusqlite::Result<()> {
        match state_code(r) {
            Some(code) => self.conn().execute("INSERT INTO offload(media_id, state, at) VALUES(?1,?2,?3) ON CONFLICT(media_id) DO UPDATE SET state=excluded.state, at=excluded.at", params![media_id, code, at_ms as i64])?,
            None => self.conn().execute("DELETE FROM offload WHERE media_id=?1", [media_id])?,
        };
        Ok(())
    }

    /// Asks for an offloaded original again (`ResEvent::Requeue`, when this device goes back to
    /// keeping every original): it becomes a missing file, which sync fetches like any other.
    pub fn requeue_offloaded(&self, media_id: &str) -> rusqlite::Result<bool> {
        if self.residency(media_id)? != Some(Residency::Offloaded) { return Ok(false); }
        self.atomic(|| {
            let bytes: i64 = self.conn().query_row("SELECT bytes FROM offload WHERE media_id=?1", [media_id], |r| r.get(0))?;
            self.conn().execute("DELETE FROM offload WHERE media_id=?1", [media_id])?;
            self.set_bad(media_id, Some("missing"))?;
            if bytes > 0 { self.note_original_bytes(media_id, bytes as u64)?; }
            Ok(true)
        })
    }

    /// The size of an original that is not here (as another device said).
    pub fn note_original_bytes(&self, media_id: &str, bytes: u64) -> rusqlite::Result<()> {
        self.meta_set(&format!("bytes:{media_id}"), &bytes.min(i64::MAX as u64).to_string())
    }
    pub fn original_bytes(&self, media_id: &str) -> rusqlite::Result<Option<u64>> {
        Ok(self.meta_get(&format!("bytes:{media_id}"))?.and_then(|v| v.parse().ok()))
    }

    /// Whether a preview of a media is recorded here.
    pub fn has_preview(&self, media_id: &str) -> rusqlite::Result<bool> {
        self.conn().prepare_cached("SELECT 1 FROM preview WHERE media_id=?1")?.exists([media_id])
    }

    /// Whether a media is shown by a preview from another device, its original never stored here.
    pub fn is_awaited(&self, media_id: &str) -> rusqlite::Result<bool> {
        self.conn().prepare_cached(&format!("SELECT {}", awaited_sql("?1")))?.query_row([media_id], |r| r.get(0))
    }

    /// The original arrived, or is gone for good: it is awaited no longer.
    pub(crate) fn forget_awaited(&self, media_id: &str) -> rusqlite::Result<()> {
        self.conn().prepare_cached("DELETE FROM meta WHERE k IN ('awaited:'||?1, 'bytes:'||?1)")?.execute([media_id]).map(|_| ())
    }

    /// Shows a media whose original has not arrived (its preview came from another device): it
    /// gets its `media` row and stays wanted. False when it cannot be shown: permanently deleted,
    /// unknown, or its post is not known yet.
    pub(crate) fn show_awaited(&self, media_id: &str, bytes: u64) -> rusqlite::Result<bool> {
        self.atomic(|| {
            if self.trash_reg(media_id)?.state == crate::rules::PURGED { return Ok(false); }
            if self.media_row(media_id)?.is_some() { return Ok(true); }
            let wanted: Option<(String, String)> = self.conn().query_row("SELECT kind, ext FROM want_blob WHERE media_id=?1", [media_id], |r| Ok((r.get(0)?, r.get(1)?))).optional()?;
            let (Some((kind, ext)), Some((post, ordinal))) = (wanted, self.known_owner(media_id)?) else { return Ok(false) };
            let kind = if kind == "video" { crate::model::MediaKind::Video } else { crate::model::MediaKind::Photo };
            self.apply_media(media_id, &post, ordinal, &kind, &crate::oplog::blob_rel(media_id, &ext))?;
            self.set_bad(media_id, Some("missing"))?;
            self.meta_set(&format!("awaited:{media_id}"), "1")?;
            if bytes > 0 { self.note_original_bytes(media_id, bytes)?; }
            Ok(true)
        })
    }

    /// The originals this device wants, in the order a device that removes originals takes them:
    /// live ones before those in the bin, the newest posts first. Only media whose post is known.
    pub fn awaited_originals(&self) -> rusqlite::Result<Vec<Awaited>> {
        let mut st = self.conn().prepare(
            "SELECT x.id, x.ext, x.kind, EXISTS(SELECT 1 FROM preview p WHERE p.media_id=x.id AND p.kind=CASE x.kind WHEN 'video' THEN 'poster' ELSE 'display' END),
                    (SELECT v FROM meta WHERE k='bytes:'||x.id)
             FROM (SELECT w.media_id AS id, w.ext AS ext, w.kind AS kind, w.post_id AS post FROM want_blob w
                     WHERE EXISTS(SELECT 1 FROM media_claim c JOIN post p ON p.id=c.post_id WHERE c.media_id=w.media_id)
                   UNION ALL SELECT m.id, m.path, m.kind, m.post_id FROM bad_media b JOIN media m ON m.id=b.media_id
                     WHERE b.reason IN ('missing','hash') AND NOT EXISTS(SELECT 1 FROM offload o WHERE o.media_id=m.id)) x
             LEFT JOIN trash t ON t.media_id=x.id LEFT JOIN post_added a ON a.post_id=x.post
             WHERE coalesce(t.state,0)!=2 ORDER BY coalesce(t.state,0), coalesce(a.at,0) DESC, x.id")?;
        let v = st.query_map([], |r| Ok(Awaited {
            id: r.get(0)?,
            ext: r.get::<_, String>(1)?.rsplit('.').next().unwrap_or("bin").to_string(),
            video: r.get::<_, String>(2)? == "video",
            preview: r.get(3)?,
            bytes: r.get::<_, Option<String>>(4)?.and_then(|v| v.parse().ok()),
        }))?.collect();
        v
    }

    /// `awaited_originals` that are live and have a preview: those that may be left elsewhere.
    pub fn awaited_with_preview(&self) -> rusqlite::Result<Vec<(String, u64)>> {
        let mut st = self.conn().prepare(&format!("SELECT m.id, (SELECT v FROM meta WHERE k='bytes:'||m.id) FROM bad_media b JOIN media m ON m.id=b.media_id
            WHERE b.reason='missing' AND {} AND NOT EXISTS(SELECT 1 FROM offload o WHERE o.media_id=m.id) AND EXISTS(SELECT 1 FROM preview p WHERE p.media_id=m.id)", crate::store::LIVE_SQL))?;
        let v = st.query_map([], |r| Ok((r.get(0)?, r.get::<_, Option<String>>(1)?.and_then(|v| v.parse().ok()).unwrap_or(0))))?.collect();
        v
    }

    /// The size of a marked media's original, kept for when it is asked for again.
    pub fn set_offload_bytes(&self, media_id: &str, bytes: u64) -> rusqlite::Result<()> {
        self.conn().execute("UPDATE offload SET bytes=?2 WHERE media_id=?1", params![media_id, bytes as i64]).map(|_| ())
    }

    /// How many originals are only on other devices and their total size: offloaded here, or
    /// never stored here and shown by a preview.
    pub fn offloaded_totals(&self) -> rusqlite::Result<(u64, u64)> {
        let sum = |sql: &str| self.conn().query_row(sql, [], |r| Ok((r.get::<_, i64>(0)?.max(0) as u64, r.get::<_, i64>(1)?.max(0) as u64)));
        let off = sum("SELECT count(*), coalesce(sum(bytes), 0) FROM offload WHERE state=3")?;
        let awaited = sum(&format!("SELECT count(*), coalesce(sum((SELECT CAST(v AS INTEGER) FROM meta WHERE k='bytes:'||m.id)), 0) FROM media m \
            WHERE {} AND NOT EXISTS(SELECT 1 FROM trash x WHERE x.media_id=m.id AND x.state=2)", awaited_sql("m.id")))?;
        Ok((off.0 + awaited.0, off.1.saturating_add(awaited.1)))
    }

    /// How many originals are not on this device because of optimize storage: offloaded, or
    /// asked for again after it was switched off and not back yet (a missing file with the
    /// preview kept for it).
    pub fn originals_away_count(&self) -> rusqlite::Result<u64> {
        self.conn().query_row(
            "SELECT (SELECT count(*) FROM offload WHERE state=3) + (SELECT count(*) FROM bad_media b WHERE b.reason='missing' AND EXISTS(SELECT 1 FROM preview p WHERE p.media_id=b.media_id) AND EXISTS(SELECT 1 FROM media m WHERE m.id=b.media_id))",
            [], |r| r.get::<_, i64>(0)).map(|n| n.max(0) as u64)
    }

    /// Of `ids`, those whose original is away in that sense (in the order given).
    pub fn originals_away(&self, ids: &[String]) -> rusqlite::Result<Vec<String>> {
        let mut st = self.conn().prepare_cached(
            "SELECT EXISTS(SELECT 1 FROM offload WHERE media_id=?1 AND state=3) OR (EXISTS(SELECT 1 FROM bad_media WHERE media_id=?1 AND reason='missing') AND EXISTS(SELECT 1 FROM preview WHERE media_id=?1))")?;
        let mut out = vec![];
        for id in ids { if st.query_row([id], |r| r.get::<_, bool>(0))? { out.push(id.clone()); } }
        Ok(out)
    }

    /// The original of an offloaded media is being stored (`Library::open` looks at it next time).
    pub fn note_arrival(&self, media_id: &str) -> rusqlite::Result<()> {
        self.meta_set(&format!("arrival:{media_id}"), "1")
    }
    pub fn arrivals(&self) -> rusqlite::Result<Vec<String>> {
        let mut st = self.conn().prepare("SELECT substr(k, 9) FROM meta WHERE k LIKE 'arrival:%'")?;
        let v = st.query_map([], |r| r.get(0))?.collect();
        v
    }
    pub fn forget_arrivals(&self, ids: &[String]) -> rusqlite::Result<()> {
        self.atomic(|| { for id in ids { self.conn().execute("DELETE FROM meta WHERE k=?1", [format!("arrival:{id}")])?; } Ok(()) })
    }

    /// A media was viewed now (for the least-recently-used order).
    pub fn note_used(&self, media_id: &str, at_ms: u64) -> rusqlite::Result<()> {
        self.conn().execute("INSERT INTO media_used VALUES(?1,?2) ON CONFLICT(media_id) DO UPDATE SET at=max(at, excluded.at)", params![media_id, at_ms as i64]).map(|_| ())
    }

    /// Media whose stored residency is `r` (Marked or Offloaded).
    pub fn media_in(&self, r: Residency) -> rusqlite::Result<Vec<String>> {
        let Some(code) = state_code(r) else { return Ok(Vec::new()) };
        let mut st = self.conn().prepare("SELECT media_id FROM offload WHERE state=?1 ORDER BY media_id")?;
        let v = st.query_map([code], |r| r.get(0))?.collect();
        v
    }

    /// A device answered yes for a media: kept with this device's epoch when it asked and the
    /// incarnation the answer was given for. A newer answer from the same device replaces it.
    pub fn record_copy(&self, media_id: &str, device: &str, asked_in_epoch: u32, incarnation: u32, at_ms: u64) -> rusqlite::Result<()> {
        self.conn().execute("INSERT OR REPLACE INTO remote_copy VALUES(?1,?2,?3,?4,?5)",
            params![media_id, device, asked_in_epoch as i64, incarnation as i64, at_ms as i64]).map(|_| ())
    }

    /// A confirming device was seen in an authenticated session, as the kind its Hello said.
    pub fn copy_peer_seen(&self, device: &str, kind: DeviceKind, at_ms: u64) -> rusqlite::Result<()> {
        self.conn().execute("INSERT INTO copy_peer(device, kind, seen_at) VALUES(?1,?2,?3) ON CONFLICT(device) DO UPDATE SET kind=excluded.kind, seen_at=max(seen_at, excluded.seen_at)",
            params![device, kind_code(kind), at_ms as i64]).map(|_| ())
    }

    /// A device's role as its last Hello said (whether it keeps every original). One that now
    /// removes originals may no longer have what it confirmed: its confirmations go (asked again,
    /// they come back only once it keeps every original again).
    pub fn set_peer_full(&self, device: &str, full: bool) -> rusqlite::Result<()> {
        self.atomic(|| {
            self.conn().execute("UPDATE copy_peer SET full=?2 WHERE device=?1", params![device, full as i64])?;
            if !full { self.conn().execute("DELETE FROM remote_copy WHERE device=?1", [device])?; }
            Ok(())
        })
    }

    /// The other devices that keep every original and were seen within `offload::UNSEEN_LIMIT_MS`:
    /// (apps, whether a server is among them), for `offload::role_switch`.
    pub fn full_peers(&self, now_ms: u64) -> rusqlite::Result<(usize, bool)> {
        let since = now_ms.saturating_sub(offload::UNSEEN_LIMIT_MS) as i64;
        let apps: i64 = self.conn().query_row("SELECT count(*) FROM copy_peer WHERE full=1 AND kind=0 AND seen_at>=?1", [since], |r| r.get(0))?;
        let servers: i64 = self.conn().query_row("SELECT count(*) FROM copy_peer WHERE full=1 AND kind=1 AND seen_at>=?1", [since], |r| r.get(0))?;
        Ok((apps as usize, servers > 0))
    }

    /// Media `device` has not confirmed for the current epoch and incarnation (what a `Have`
    /// asks), live only: those this device could remove (original present and not known to be
    /// damaged), and those it never stored, which it may leave elsewhere once confirmed.
    pub fn have_candidates(&self, device: &str, limit: usize) -> rusqlite::Result<Vec<String>> { self.have_candidates_from(device, 0, limit) }

    /// `have_candidates` after the first `skip` (those the device has just not confirmed).
    pub fn have_candidates_from(&self, device: &str, skip: usize, limit: usize) -> rusqlite::Result<Vec<String>> {
        let (_, epoch) = self.offload_role()?;
        let mut st = self.conn().prepare(&format!("SELECT id FROM (SELECT m.id AS id, 0 AS n, m.rowid AS r FROM media m WHERE {live} AND NOT EXISTS(SELECT 1 FROM offload o WHERE o.media_id=m.id) \
            AND NOT EXISTS(SELECT 1 FROM bad_media b WHERE b.media_id=m.id AND b.reason='hash') \
            UNION ALL SELECT m.media_id, 1, m.rowid FROM want_blob m WHERE NOT EXISTS(SELECT 1 FROM trash x WHERE x.media_id=m.media_id AND x.state!=0)) c \
            WHERE NOT EXISTS(SELECT 1 FROM remote_copy r WHERE r.media_id=c.id AND r.device=?1 AND r.epoch=?2 AND r.inc=coalesce((SELECT t.inc FROM trash t WHERE t.media_id=c.id), 0)) \
            ORDER BY c.n, c.r LIMIT ?3 OFFSET ?4", live = crate::store::LIVE_SQL))?;
        let v = st.query_map(params![device, epoch as i64, limit as i64, skip as i64], |r| r.get(0))?.collect();
        v
    }

    /// The answer to one id of a peer's `Have` (`offload::answer_have`): this device keeps every
    /// original, the media is present here, its file is on disk and not known to be damaged.
    /// Returns the incarnation the answer is for.
    pub fn have_answer(&self, media_id: &str, file_there: impl Fn(&str) -> bool) -> rusqlite::Result<Option<u32>> {
        let (role, _) = self.offload_role()?;
        let Some(res) = self.residency(media_id)? else { return Ok(None) };
        let Some((_, _, _, rel)) = self.media_row(media_id)? else { return Ok(None) };
        let verified = file_there(&rel) && !matches!(self.bad_reason(media_id)?.as_deref(), Some("missing" | "hash"));
        if !offload::answer_have(role, res, verified) { return Ok(None); }
        Ok(Some(self.trash_reg(media_id)?.inc))
    }

    /// The confirmations held for a media. One whose device was never seen in a session counts
    /// as an app last seen at 0, so it never counts.
    pub fn copies(&self, media_id: &str) -> rusqlite::Result<Vec<StoredCopy>> {
        let mut st = self.conn().prepare_cached("SELECT r.device, r.epoch, r.inc, coalesce(p.kind, 0), coalesce(p.seen_at, 0) FROM remote_copy r LEFT JOIN copy_peer p ON p.device=r.device WHERE r.media_id=?1 ORDER BY r.device")?;
        let v = st.query_map([media_id], |r| Ok(StoredCopy {
            device: r.get(0)?,
            kind: if r.get::<_, i64>(3)? == 1 { DeviceKind::Server } else { DeviceKind::App },
            confirmation: Confirmation { asked_in_epoch: r.get::<_, i64>(1)? as u32, incarnation: r.get::<_, i64>(2)? as u32, confirmer_last_seen_ms: r.get::<_, i64>(4)?.max(0) as u64 },
        }))?.collect();
        v
    }

    /// Whether the confirmations held for a media are enough to remove its original now: each one
    /// judged by `offload::confirmation_valid` against this device's role, epoch and the media's
    /// incarnation here, then counted by `offload::enough_copies`.
    pub fn enough_copies(&self, media_id: &str, now_ms: u64) -> rusqlite::Result<bool> {
        let (role, epoch) = self.offload_role()?;
        let inc = self.trash_reg(media_id)?.inc;
        let valid: Vec<(String, DeviceKind)> = self.copies(media_id)?.into_iter()
            .filter(|c| offload::confirmation_valid(&c.confirmation, epoch, role, inc, now_ms))
            .map(|c| (c.device, c.kind)).collect();
        Ok(offload::enough_copies(&valid))
    }

    /// A device that took a new identity (another install had the same one): its old id is no
    /// device any more. Its confirmations and its place among the full devices go at once, or
    /// the old and the new id would count as two devices keeping an original (they are one).
    pub fn forget_copy_peer(&self, device: &str) -> rusqlite::Result<()> {
        self.conn().execute("DELETE FROM remote_copy WHERE device=?1", [device])?;
        self.conn().execute("DELETE FROM copy_peer WHERE device=?1", [device])?;
        Ok(())
    }

    /// The confirmations and devices known here are those of this account ("" for none). When it is
    /// another one than before, all of them go: an original could not be fetched back from a device
    /// of an account this one has left. Kept with the library, so it also holds after a restart.
    pub fn copies_belong_to(&self, account: &str) -> rusqlite::Result<()> {
        if self.meta_get("copy_account")?.as_deref() == Some(account) { return Ok(()); }
        self.atomic(|| {
            self.forget_copies()?;
            self.conn().execute("DELETE FROM copy_peer", [])?;
            self.meta_set("copy_account", account)
        })
    }

    /// Drops every confirmation (after a role switch they can never count again; kept small).
    pub fn forget_copies(&self) -> rusqlite::Result<()> {
        self.conn().execute("DELETE FROM remote_copy", []).map(|_| ())
    }

    /// Drops one device's confirmation of one media (it no longer has the original whole).
    pub fn forget_copy(&self, media_id: &str, device: &str) -> rusqlite::Result<()> {
        self.conn().execute("DELETE FROM remote_copy WHERE media_id=?1 AND device=?2", [media_id, device]).map(|_| ())
    }

    /// A permanently deleted media: its offload state and confirmations go (previews stay until
    /// their files are removed).
    pub fn forget_offload(&self, media_id: &str) -> rusqlite::Result<()> {
        self.conn().execute("DELETE FROM offload WHERE media_id=?1", [media_id])?;
        self.conn().execute("DELETE FROM remote_copy WHERE media_id=?1", [media_id])?;
        self.forget_awaited(media_id)
    }

    /// Records a stored preview of a media (`kind` such as "thumb", "display", "poster"; `side`
    /// its longer side in pixels; `path` relative to the library).
    pub fn set_preview(&self, media_id: &str, kind: &str, side: u32, path: &str) -> rusqlite::Result<()> {
        self.conn().execute("INSERT OR REPLACE INTO preview VALUES(?1,?2,?3,?4)", params![media_id, kind, side as i64, path]).map(|_| ())
    }

    /// The stored previews of a media: (kind, side, path), smallest first.
    pub fn previews(&self, media_id: &str) -> rusqlite::Result<Vec<(String, u32, String)>> {
        let mut st = self.conn().prepare_cached("SELECT kind, side, path FROM preview WHERE media_id=?1 ORDER BY side, kind")?;
        let v = st.query_map([media_id], |r| Ok((r.get(0)?, r.get::<_, i64>(1)? as u32, r.get(2)?)))?.collect();
        v
    }

    /// Forgets the previews of a media (after their files were removed).
    pub fn forget_previews(&self, media_id: &str) -> rusqlite::Result<()> {
        self.conn().execute("DELETE FROM preview WHERE media_id=?1", [media_id]).map(|_| ())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::PostMeta;

    struct Dir(std::path::PathBuf);
    impl Drop for Dir { fn drop(&mut self) { let _ = std::fs::remove_dir_all(&self.0); } }
    fn dir() -> Dir {
        let d = std::env::temp_dir().join(format!("tl-residency-{:016x}", rand::random::<u64>()));
        std::fs::create_dir_all(&d).unwrap();
        Dir(d)
    }
    fn store() -> (Dir, Store) {
        let d = dir();
        let s = Store::open(d.0.join("db.sqlite").to_str().unwrap()).unwrap();
        (d, s)
    }

    #[test]
    fn role_defaults_to_full_and_round_trips() {
        let (_d, s) = store();
        assert_eq!(s.offload_role().unwrap(), (Role::Full, 0));
        s.set_offload_role(Role::Offloading, 1).unwrap();
        assert_eq!(s.offload_role().unwrap(), (Role::Offloading, 1));
    }

    #[test]
    fn residency_is_derived_from_the_tables() {
        let (_d, s) = store();
        assert_eq!(s.residency("x").unwrap(), None);
        s.conn().execute_batch("INSERT INTO post(id) VALUES('p'); INSERT INTO media(id, post_id, ordinal, kind, path) VALUES('m','p',0,'photo','blobs/m.jpg'); INSERT INTO want_blob VALUES('w','p',1,'photo','jpg');").unwrap();
        assert_eq!(s.residency("m").unwrap(), Some(Residency::Present));
        assert_eq!(s.residency("w").unwrap(), Some(Residency::Wanted));
        s.set_residency("m", Residency::Marked, 5).unwrap();
        assert_eq!(s.residency("m").unwrap(), Some(Residency::Marked));
        s.set_residency("m", Residency::Offloaded, 6).unwrap();
        assert_eq!(s.residency("m").unwrap(), Some(Residency::Offloaded));
        assert_eq!(s.media_in(Residency::Offloaded).unwrap(), vec!["m".to_string()]);
        s.set_residency("m", Residency::Present, 7).unwrap();
        assert_eq!(s.residency("m").unwrap(), Some(Residency::Present));
        s.conn().execute_batch("INSERT INTO trash VALUES('m', 0, 2, 1);").unwrap();
        assert_eq!(s.residency("m").unwrap(), Some(Residency::Purged));
    }

    #[test]
    fn copies_count_through_the_rules() {
        let (_d, s) = store();
        let now = 100 * 24 * 3600 * 1000;
        s.set_offload_role(Role::Offloading, 1).unwrap();
        s.record_copy("m", "a", 1, 0, now).unwrap();
        // a device never seen counts as last seen at 0: too long ago
        assert!(!s.enough_copies("m", now).unwrap());
        s.copy_peer_seen("a", DeviceKind::App, now).unwrap();
        assert!(!s.enough_copies("m", now).unwrap(), "one app is not enough");
        s.record_copy("m", "b", 1, 0, now).unwrap();
        s.copy_peer_seen("b", DeviceKind::App, now).unwrap();
        assert!(s.enough_copies("m", now).unwrap());
        // seen-at never goes back
        s.copy_peer_seen("b", DeviceKind::App, 0).unwrap();
        assert!(s.enough_copies("m", now).unwrap());
        assert!(!s.enough_copies("m", now + offload::UNSEEN_LIMIT_MS + 1).unwrap(), "unseen for too long");
        // a restore makes a new incarnation: the answers were for the old one
        s.conn().execute_batch("INSERT INTO trash VALUES('m', 1, 0, 9);").unwrap();
        assert!(!s.enough_copies("m", now).unwrap());
        // one server is enough, in the current epoch and incarnation only
        s.record_copy("m", "srv", 1, 1, now).unwrap();
        s.copy_peer_seen("srv", DeviceKind::Server, now).unwrap();
        assert!(s.enough_copies("m", now).unwrap());
        s.set_offload_role(Role::Offloading, 2).unwrap();
        assert!(!s.enough_copies("m", now).unwrap(), "asked in an earlier epoch");
        s.set_offload_role(Role::Full, 3).unwrap();
        s.record_copy("m", "srv", 3, 1, now).unwrap();
        assert!(!s.enough_copies("m", now).unwrap(), "a full device never removes");
        s.forget_copies().unwrap();
        assert!(s.copies("m").unwrap().is_empty());
    }

    #[test]
    fn previews_and_forgetting() {
        let (_d, s) = store();
        s.set_preview("m", "display", 896, "previews/m.d.jpg").unwrap();
        s.set_preview("m", "thumb", 256, "previews/m.t.jpg").unwrap();
        assert_eq!(s.previews("m").unwrap(), vec![("thumb".into(), 256, "previews/m.t.jpg".into()), ("display".into(), 896, "previews/m.d.jpg".into())]);
        s.set_residency("m", Residency::Offloaded, 1).unwrap();
        s.record_copy("m", "a", 0, 0, 1).unwrap();
        s.forget_offload("m").unwrap();
        assert!(s.media_in(Residency::Offloaded).unwrap().is_empty() && s.copies("m").unwrap().is_empty());
        assert_eq!(s.previews("m").unwrap().len(), 2, "previews stay until their files are gone");
        s.forget_previews("m").unwrap();
        assert!(s.previews("m").unwrap().is_empty());
    }

    #[test]
    fn local_state_is_never_recorded_and_a_wipe_clears_it() {
        let (_d, s) = store();
        s.upsert_post(&PostMeta { id: "p".into(), ..Default::default() }).unwrap();
        let ops = |s: &Store| s.conn().query_row("SELECT count(*) FROM op", [], |r| r.get::<_, i64>(0)).unwrap();
        let before = ops(&s);
        s.set_offload_role(Role::Offloading, 1).unwrap();
        s.set_residency("m", Residency::Offloaded, 1).unwrap();
        s.record_copy("m", "a", 1, 0, 1).unwrap();
        s.copy_peer_seen("a", DeviceKind::Server, 1).unwrap();
        s.set_preview("m", "thumb", 256, "p.jpg").unwrap();
        assert_eq!(ops(&s), before, "nothing of it goes into the op log (S9)");
        s.wipe().unwrap();
        assert_eq!(s.offload_role().unwrap(), (Role::Full, 0));
        for t in ["offload", "remote_copy", "copy_peer", "preview"] {
            assert_eq!(s.conn().query_row(&format!("SELECT count(*) FROM {t}"), [], |r| r.get::<_, i64>(0)).unwrap(), 0, "{t}");
        }
    }

    /// B2 (S12): an offloaded media is not missing, not checked, not fetched in the background;
    /// asked for again it is fetched like a missing file; its original arriving makes it present.
    #[test]
    fn offloaded_media_are_not_missing_and_come_back_when_fetched_or_imported() {
        use crate::model::MediaKind;
        let (_d, s) = store();
        s.upsert_post(&PostMeta { id: "p".into(), ..Default::default() }).unwrap();
        let ids: Vec<String> = (0..3).map(|i| format!("{:064x}", i + 1)).collect();
        let rel = |id: &str| crate::oplog::blob_rel(id, "jpg");
        for (i, id) in ids.iter().enumerate() { s.add_media(id, "p", i as i64, &MediaKind::Photo, &rel(id), false).unwrap(); }
        let (a, b, c) = (&ids[0], &ids[1], &ids[2]);
        s.set_residency(a, Residency::Offloaded, 1).unwrap();
        s.set_residency(b, Residency::Marked, 1).unwrap();
        // no file on disk for a or b; c's file is there
        let on_disk = |p: &str| p == rel(c);
        assert_eq!(s.note_missing_files(on_disk).unwrap(), 0, "offloaded and marked media are not missing");
        assert_eq!(s.residency(a).unwrap(), Some(Residency::Offloaded));
        let checked: Vec<String> = s.live_media_paths().unwrap().into_iter().map(|(id, _)| id).collect();
        assert_eq!(checked, vec![c.clone()], "verification skips media without an original on purpose");
        assert!(s.wanted_blobs(100).unwrap().is_empty(), "nothing is fetched in the background");
        // a missing file of a present media is still noticed and fetched
        assert_eq!(s.note_missing_files(|_| false).unwrap(), 1);
        assert_eq!(s.residency(c).unwrap(), Some(Residency::Wanted));
        assert_eq!(s.wanted_blobs(100).unwrap(), vec![(c.clone(), "jpg".into())]);
        // switching back to full: the offloaded one is asked for again
        assert!(s.requeue_offloaded(a).unwrap());
        assert!(!s.requeue_offloaded(b).unwrap(), "a marked removal is not requeued here");
        assert_eq!(s.residency(a).unwrap(), Some(Residency::Wanted));
        let mut wanted: Vec<String> = s.wanted_blobs(100).unwrap().into_iter().map(|(id, _)| id).collect();
        wanted.sort();
        assert_eq!(wanted, vec![a.clone(), c.clone()]);
        // it arrives
        s.blob_arrived(a, &rel(a)).unwrap();
        assert_eq!(s.residency(a).unwrap(), Some(Residency::Present));
        // an offloaded original fetched on demand, and one imported again, are present
        s.set_residency(a, Residency::Offloaded, 2).unwrap();
        s.blob_arrived(a, &rel(a)).unwrap();
        assert_eq!(s.residency(a).unwrap(), Some(Residency::Present));
        s.set_residency(a, Residency::Offloaded, 3).unwrap();
        s.add_media(a, "p", 0, &MediaKind::Photo, &rel(a), false).unwrap();
        assert_eq!(s.residency(a).unwrap(), Some(Residency::Present));
        // a failed decode or check of an offloaded media records nothing (no refetch loop)
        s.set_residency(a, Residency::Offloaded, 4).unwrap();
        s.set_bad(a, Some("missing")).unwrap();
        s.set_bad(a, Some("decode")).unwrap();
        assert_eq!(s.bad_reason(a).unwrap(), None);
        assert!(s.wanted_blobs(100).unwrap().iter().all(|(id, _)| id != a));
        // a marked one stays marked when its file arrives: the removal finishes it
        s.blob_arrived(b, &rel(b)).unwrap();
        assert_eq!(s.residency(b).unwrap(), Some(Residency::Marked));
    }

    #[test]
    fn a_v20_library_gets_the_tables() {
        let d = dir();
        let p = d.0.join("db.sqlite");
        {
            let s = Store::open(p.to_str().unwrap()).unwrap();
            s.upsert_post(&PostMeta { id: "keep".into(), ..Default::default() }).unwrap();
            s.conn().execute_batch("DROP TABLE offload; DROP TABLE remote_copy; DROP TABLE copy_peer; DROP TABLE preview; PRAGMA user_version=20;").unwrap();
        }
        let s = Store::open(p.to_str().unwrap()).unwrap();
        assert_eq!(s.conn().query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0)).unwrap(), 21);
        s.set_residency("m", Residency::Offloaded, 1).unwrap();
        assert!(s.conn().prepare("SELECT 1 FROM post WHERE id='keep'").unwrap().exists([]).unwrap());
    }
}
