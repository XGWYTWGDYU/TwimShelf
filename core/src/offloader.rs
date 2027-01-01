//! Removing originals and putting things right after a crash (优化存储, plan tasks B4 and B5):
//! the I/O around the pure rules of `offload.rs`.
//!
//! Removing one original is three durable steps, each decided under the store's lock (a restore,
//! a fetch or a purge cannot interleave with it):
//!  1. decide with `may_remove_original` and commit Marked;
//!  2. remove the file and flush its directory;
//!  3. commit Offloaded.
//! A crash between them leaves Marked with or without the file; `reconcile_at_startup` finishes or
//! cancels it with `offload::reconcile` (S10).
//!
//! Leases (S7): a media in use (open full screen, being exported or analysed) is never removed.
//! They live in memory only: after a restart nothing is in use.
use crate::library::Library;
use crate::offload::{self, FileAction, FileState, Residency, Role};
use std::collections::HashMap;
use std::fs;
use std::sync::Mutex;

fn now_ms() -> u64 { std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64) }

static LEASES: Mutex<Option<HashMap<String, usize>>> = Mutex::new(None);

/// Keeps a media's original while it lives (counted: several holders may lease one media).
#[must_use = "the lease ends when this is dropped"]
pub struct Lease(String);
impl Lease { pub fn media_id(&self) -> &str { &self.0 } }
impl Drop for Lease {
    fn drop(&mut self) { release(&self.0); }
}

/// Leases a media: its original is not removed until the lease is dropped.
pub fn lease(media_id: &str) -> Lease {
    hold(media_id);
    Lease(media_id.to_string())
}

/// A lease taken across the FFI (a front end opened the media): ended by `release`.
pub fn hold(media_id: &str) {
    *LEASES.lock().unwrap_or_else(|e| e.into_inner()).get_or_insert_with(HashMap::new).entry(media_id.to_string()).or_insert(0) += 1;
}

/// Ends one `hold` (an extra release is ignored).
pub fn release(media_id: &str) {
    let mut l = LEASES.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(m) = l.as_mut() {
        if let Some(n) = m.get_mut(media_id) { *n -= 1; if *n == 0 { m.remove(media_id); } }
    }
}

/// Whether a media is leased now.
pub fn leased(media_id: &str) -> bool {
    LEASES.lock().unwrap_or_else(|e| e.into_inner()).as_ref().map_or(false, |m| m.contains_key(media_id))
}

/// How long another device's check of an original counts for removing it here (ms). The check is
/// what a removal relies on, not the device's earlier answer: that answer only says the original is
/// worth asking about (an original damaged since, or a device that no longer has it, would
/// otherwise still count).
pub const CHECK_COUNTS_MS: u64 = 15 * 60 * 1000;

/// Another device read an original again and its content matched its id (the SHA-256), in role
/// epoch `epoch` and recycle-bin incarnation `inc` here, at `at_ms`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Checked { pub device: String, pub epoch: u32, pub inc: u32, pub at_ms: u64 }

/// Notes that `device` checked the original of `media_id` just now (memory only), asked in role
/// epoch `epoch`, for incarnation `inc` there.
pub fn note_checked(lib: &Library, media_id: &str, device: &str, epoch: u32, inc: u32, now: u64) {
    let mut checked = lib.checked.lock().unwrap_or_else(|e| e.into_inner());
    // (old checks go: the map stays as small as what is being removed)
    checked.retain(|_, v| { v.retain(|c| now.saturating_sub(c.at_ms) <= CHECK_COUNTS_MS); !v.is_empty() });
    let v = checked.entry(media_id.to_string()).or_default();
    v.retain(|c| c.device != device);
    v.push(Checked { device: device.to_string(), epoch, inc, at_ms: now });
}

/// Whether `device` checked the original of `media_id` recently enough to count (in this epoch and incarnation).
pub fn checked_by(lib: &Library, db: &crate::store::Store, media_id: &str, device: &str, now: u64) -> anyhow::Result<bool> {
    let (_, epoch) = db.offload_role()?;
    let inc = db.trash_reg(media_id)?.inc;
    let checked = lib.checked.lock().unwrap_or_else(|e| e.into_inner());
    Ok(checked.get(media_id).is_some_and(|v| v.iter().any(|c| c.device == device && fresh(c, epoch, inc, now))))
}

fn fresh(c: &Checked, epoch: u32, inc: u32, now: u64) -> bool {
    c.epoch == epoch && c.inc == inc && c.at_ms <= now && now - c.at_ms <= CHECK_COUNTS_MS
}

/// Whether enough devices checked the original of a media recently for it to be removed here:
/// the same count as `offload::enough_copies`, of devices whose confirmation is still valid
/// (`Store::enough_copies`) and that read the original again in this role epoch and incarnation
/// within `CHECK_COUNTS_MS`.
pub fn checked_enough(lib: &Library, db: &crate::store::Store, media_id: &str, now: u64) -> anyhow::Result<bool> {
    let (role, epoch) = db.offload_role()?;
    let inc = db.trash_reg(media_id)?.inc;
    let checks: Vec<Checked> = lib.checked.lock().unwrap_or_else(|e| e.into_inner()).get(media_id).cloned().unwrap_or_default();
    if checks.is_empty() { return Ok(false); }
    let valid: Vec<(String, offload::DeviceKind)> = db.copies(media_id)?.into_iter()
        .filter(|c| offload::confirmation_valid(&c.confirmation, epoch, role, inc, now))
        .filter(|c| checks.iter().any(|k| k.device == c.device && fresh(k, epoch, inc, now)))
        .map(|c| (c.device, c.kind)).collect();
    Ok(offload::enough_copies(&valid))
}

/// The file of a media as startup sees it: there or not (its content is checked by verification
/// and by the repair path, as for any file).
fn file_state(lib: &Library, rel: &str) -> FileState {
    if crate::rules::is_blob_path(rel.as_bytes()) && lib.dir.join(rel).is_file() { FileState::Good } else { FileState::Absent }
}

fn remove_file(lib: &Library, rel: &str) -> anyhow::Result<()> {
    // only files inside blobs/ are ever deleted, whatever a row says
    anyhow::ensure!(crate::rules::is_blob_path(rel.as_bytes()), "not a library file");
    let path = lib.dir.join(rel);
    match fs::remove_file(&path) {
        Ok(()) => {}
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => return Err(e.into()),
    }
    #[cfg(unix)]
    if let Some(dir) = path.parent() { fs::File::open(dir)?.sync_all()?; }
    Ok(())
}

/// Whether the original of a media may be removed now (every condition of
/// `may_remove_original`, read from the store, the previews and the leases).
fn removal_allowed(lib: &Library, db: &crate::store::Store, media_id: &str, as_if: Residency, now: u64) -> anyhow::Result<bool> {
    let (role, _) = db.offload_role()?;
    let enough = db.enough_copies(media_id, now)?;
    let complete = crate::previews::previews_complete(lib, db, media_id)?;
    // (in use: leased by a front end or the core, or any import running: see `import::busy`)
    Ok(offload::may_remove_original(role, as_if, enough, complete, leased(media_id) || crate::import::busy(lib)))
}

/// Removes the original of one media if every rule allows it now. Returns whether it was removed.
pub fn offload_one(lib: &Library, media_id: &str) -> anyhow::Result<bool> { offload_one_at(lib, media_id, now_ms()) }

/// `offload_one` at a given time (for tests and the space policy, which decide with one clock).
pub fn offload_one_at(lib: &Library, media_id: &str, now: u64) -> anyhow::Result<bool> {
    let db = lib.db();
    let Some(res) = db.residency(media_id)? else { return Ok(false) };
    if db.trash_reg(media_id)?.state != crate::rules::LIVE { return Ok(false); }
    // a file known to be damaged is no good original to rely on elsewhere: it is repaired first
    if db.bad_reason(media_id)?.as_deref() == Some("hash") { return Ok(false); }
    if !removal_allowed(lib, &db, media_id, res, now)? { return Ok(false); }
    // and the devices it relies on read the original again just now (a session asks them first)
    if !checked_enough(lib, &db, media_id, now)? { return Ok(false); }
    let Some((_, _, _, rel)) = db.media_row(media_id)? else { return Ok(false) };
    let bytes = fs::metadata(lib.dir.join(&rel)).map_or(0, |m| m.len());
    db.set_residency(media_id, offload::residency_next(res, offload::ResEvent::Mark).expect("allowed only when present"), now)?;
    db.set_offload_bytes(media_id, bytes)?;
    if let Err(e) = remove_file(lib, &rel) {
        // (Windows: a file open elsewhere cannot be deleted) not removed after all: present again
        // rather than marked until the next start
        db.set_residency(media_id, Residency::Present, now)?;
        return Err(e);
    }
    db.set_residency(media_id, Residency::Offloaded, now)?;
    Ok(true)
}

/// Leaves an original that was never stored here on the devices that confirmed it, if every rule
/// allows it now (`offload::may_leave_elsewhere`): background sync no longer asks for it, and it
/// is fetched when viewed. Returns whether it was.
pub fn leave_elsewhere_at(lib: &Library, media_id: &str, now: u64) -> anyhow::Result<bool> {
    let db = lib.db();
    let Some(res) = db.residency(media_id)? else { return Ok(false) };
    if db.trash_reg(media_id)?.state != crate::rules::LIVE { return Ok(false); }
    let Some((_, _, _, rel)) = db.media_row(media_id)? else { return Ok(false) };
    // a file that is there after all (stored, not recorded yet) is no original kept elsewhere
    if lib.dir.join(&rel).exists() { return Ok(false); }
    let (role, _) = db.offload_role()?;
    let enough = db.enough_copies(media_id, now)?;
    let complete = crate::previews::previews_complete(lib, &db, media_id)?;
    if !offload::may_leave_elsewhere(role, res, enough, complete, leased(media_id) || crate::import::busy(lib)) { return Ok(false); }
    let bytes = db.original_bytes(media_id)?.unwrap_or(0);
    db.atomic(|| {
        db.set_bad(media_id, None)?;
        db.set_residency(media_id, offload::residency_next(res, offload::ResEvent::LeaveElsewhere).expect("allowed only when wanted"), now)?;
        db.set_offload_bytes(media_id, bytes)
    })?;
    Ok(true)
}

/// Which offloaded media startup looks at for their original being back on disk.
pub enum OffloadedCheck<'a> {
    None,
    /// Every one (one query and a file check each: `Library::open` does it once a day).
    All,
    /// Those whose original was being stored when the app last stopped (`Library::ARRIVAL`).
    Only(&'a [String]),
}

/// At startup: every marked removal is finished or cancelled; an offloaded media (of `offloaded`)
/// whose original is back on disk (stored before it was recorded) is present again. Returns how
/// many media changed.
pub fn reconcile_at_startup(lib: &Library, offloaded: OffloadedCheck) -> anyhow::Result<usize> {
    use rusqlite::OptionalExtension;
    let now = now_ms();
    let db = lib.db();
    let mut changed = 0;
    for id in db.media_in(Residency::Marked)? {
        let Some((_, _, _, rel)) = db.media_row(&id)? else { db.set_residency(&id, Residency::Present, now)?; continue };
        let file = file_state(lib, &rel);
        // a marked removal goes on only if it would be decided again now (as `offload_one_at`): after a
        // restart no device has read the original again yet, so one still here stays
        let allowed = db.trash_reg(&id)?.state == crate::rules::LIVE
            && db.bad_reason(&id)?.as_deref() != Some("hash")
            && removal_allowed(lib, &db, &id, Residency::Present, now)?
            && checked_enough(lib, &db, &id, now)?;
        let (next, action) = offload::reconcile(Residency::Marked, file, allowed);
        if action == FileAction::Remove { remove_file(lib, &rel)?; }
        let next = if action == FileAction::Remove && next == Residency::Marked { Residency::Offloaded } else { next };
        if next != Residency::Marked { db.set_residency(&id, next, now)?; changed += 1; }
    }
    let code = crate::residency::state_code(Residency::Offloaded).unwrap_or(3);
    // the offloaded media and their paths in one query (a gone media row: present, no mark)
    let rows: Vec<(String, Option<String>)> = match offloaded {
        OffloadedCheck::None => vec![],
        OffloadedCheck::All => {
            let mut st = db.conn().prepare("SELECT o.media_id, m.path FROM offload o LEFT JOIN media m ON m.id=o.media_id WHERE o.state=?1")?;
            let v = st.query_map([code], |r| Ok((r.get(0)?, r.get(1)?)))?.collect::<Result<_, _>>()?;
            v
        }
        OffloadedCheck::Only(ids) => {
            let mut st = db.conn().prepare_cached("SELECT o.media_id, m.path FROM offload o LEFT JOIN media m ON m.id=o.media_id WHERE o.state=?1 AND o.media_id=?2")?;
            let mut v = vec![];
            for id in ids { if let Some(row) = st.query_row(rusqlite::params![code, id], |r| Ok((r.get(0)?, r.get(1)?))).optional()? { v.push(row); } }
            v
        }
    };
    {
        for (id, rel) in rows {
            let Some(rel) = rel else { db.set_residency(&id, Residency::Present, now)?; continue };
            let (next, action) = offload::reconcile(Residency::Offloaded, file_state(lib, &rel), false);
            if action == FileAction::Remove { remove_file(lib, &rel)?; }
            if next != Residency::Offloaded { db.set_residency(&id, next, now)?; changed += 1; }
        }
    }
    Ok(changed)
}

/// Switches this device's role with what it knows of the account: the other devices that keep
/// every original and were seen within `offload::UNSEEN_LIMIT_MS` (their authenticated Hello).
pub fn switch_role_now(lib: &Library, wanted: Role) -> anyhow::Result<bool> {
    let (apps, server) = lib.db().full_peers(now_ms())?;
    switch_role(lib, wanted, apps, server)
}

/// Switches this device's role (`offload::role_switch`); `other_full_apps` and `full_server`
/// are what this device knows of the account. Every confirmation held is dropped (the epoch moved
/// on); switching back to `Full` cancels marked removals and asks for every offloaded original
/// again. Returns false when the switch is not allowed.
pub fn switch_role(lib: &Library, wanted: Role, other_full_apps: usize, full_server: bool) -> anyhow::Result<bool> {
    let db = lib.db();
    let (cur, epoch) = db.offload_role()?;
    let Some((role, epoch)) = offload::role_switch(cur, wanted, epoch, other_full_apps, full_server) else { return Ok(false) };
    let now = now_ms();
    let tx = db.conn().unchecked_transaction()?;
    db.set_offload_role(role, epoch)?;
    db.forget_copies()?;
    if role == Role::Full {
        for id in db.media_in(Residency::Marked)? {
            let there = db.media_row(&id)?.map_or(false, |(_, _, _, rel)| file_state(lib, &rel) == FileState::Good);
            db.set_residency(&id, if there { Residency::Present } else { Residency::Offloaded }, now)?;
        }
        for id in db.media_in(Residency::Offloaded)? { db.requeue_offloaded(&id)?; }
    }
    tx.commit()?;
    Ok(true)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::{MediaKind, PostMeta};
    use crate::offload::DeviceKind;
    use crate::rules::TrashAction;
    use image::RgbImage;
    use std::path::PathBuf;

    struct Dir(PathBuf);
    impl Drop for Dir { fn drop(&mut self) { let _ = fs::remove_dir_all(&self.0); } }
    fn library() -> (Dir, Library) {
        let d = std::env::temp_dir().join(format!("tl-offloader-{:016x}", rand::random::<u64>()));
        fs::create_dir_all(&d).unwrap();
        let lib = Library::open(&d).unwrap();
        (Dir(d), lib)
    }
    fn photo(lib: &Library, seed: u8) -> (String, PathBuf) {
        let img = RgbImage::from_fn(64, 48, |x, y| image::Rgb([x as u8 ^ seed, y as u8, seed]));
        let mut out = std::io::Cursor::new(Vec::new());
        image::codecs::jpeg::JpegEncoder::new_with_quality(&mut out, 90).encode_image(&img).unwrap();
        let (id, rel) = lib.put_blob(&out.into_inner(), "jpg").unwrap();
        let db = lib.db();
        db.upsert_post(&PostMeta { id: "p".into(), ..Default::default() }).unwrap();
        db.add_media(&id, "p", seed as i64, &MediaKind::Photo, &rel, false).unwrap();
        drop(db);
        (id.clone(), lib.dir.join(rel))
    }
    /// An offloading device with the confirmations of a server for `id`, and its preview made.
    fn ready(lib: &Library, id: &str) {
        let db = lib.db();
        if db.offload_role().unwrap().0 == Role::Full { db.set_offload_role(Role::Offloading, 1).unwrap(); }
        let (_, epoch) = db.offload_role().unwrap();
        let inc = db.trash_reg(id).unwrap().inc;
        db.record_copy(id, "srv", epoch, inc, now_ms()).unwrap();
        db.copy_peer_seen("srv", DeviceKind::Server, now_ms()).unwrap();
        drop(db);
        // and the server read it again just now (what a session's `Check` brings)
        note_checked(lib, id, "srv", epoch, inc, now_ms());
        crate::previews::make_photo_preview(lib, id).unwrap();
    }
    fn res(lib: &Library, id: &str) -> Residency { lib.db().residency(id).unwrap().unwrap() }

    #[test]
    fn an_original_is_removed_only_when_every_rule_allows() {
        let (_d, lib) = library();
        // the lease table is global: this media appears in no other test (seed 200)
        let (id, file) = photo(&lib, 200);
        // full device: never
        assert!(!offload_one(&lib, &id).unwrap());
        lib.db().set_offload_role(Role::Offloading, 1).unwrap();
        assert!(!offload_one(&lib, &id).unwrap(), "no confirmations");
        let db = lib.db();
        db.record_copy(&id, "srv", 1, 0, now_ms()).unwrap();
        db.copy_peer_seen("srv", DeviceKind::Server, now_ms()).unwrap();
        drop(db);
        assert!(!offload_one(&lib, &id).unwrap(), "no preview yet (S6)");
        crate::previews::make_photo_preview(&lib, &id).unwrap();
        {
            let _in_use = lease(&id);
            let _twice = lease(&id);
            assert!(!offload_one(&lib, &id).unwrap(), "leased (S7)");
        }
        assert!(!leased(&id), "every lease ended");
        lib.db().trash_action(&id, TrashAction::Trash).unwrap();
        assert!(!offload_one(&lib, &id).unwrap(), "in the bin: not removed (its restore needs the original)");
        lib.db().trash_action(&id, TrashAction::Restore).unwrap();
        // the restore made a new incarnation: the server's answer was for the old one
        assert!(!offload_one(&lib, &id).unwrap());
        ready(&lib, &id);
        assert!(offload_one(&lib, &id).unwrap());
        assert!(!file.exists());
        assert_eq!(res(&lib, &id), Residency::Offloaded);
        assert!(!offload_one(&lib, &id).unwrap(), "once");
        // nothing of it went into the op log as a deletion: the media is live everywhere
        assert_eq!(lib.db().trash_reg(&id).unwrap().state, crate::rules::LIVE);
    }

    #[test]
    fn startup_finishes_or_cancels_an_interrupted_removal() {
        let (_d, lib) = library();
        let (a, fa) = photo(&lib, 1);
        let (b, fb) = photo(&lib, 2);
        let (c, fc) = photo(&lib, 3);
        let (e, fe) = photo(&lib, 4);
        for id in [&a, &b, &c, &e] { ready(&lib, id); }
        let db = lib.db();
        // a: crashed after the mark, before the removal, still allowed → removed now
        db.set_residency(&a, Residency::Marked, 1).unwrap();
        // b: crashed after the removal, before the commit → offloaded
        db.set_residency(&b, Residency::Marked, 1).unwrap();
        drop(db);
        fs::remove_file(&fb).unwrap();
        // c: marked, then no longer allowed (its confirmations expired) → unmarked, file kept
        let db = lib.db();
        db.set_residency(&c, Residency::Marked, 1).unwrap();
        db.conn().execute("DELETE FROM remote_copy WHERE media_id=?1", [&c]).unwrap();
        // e: offloaded, but a fetch put its original back before it was recorded → present
        db.set_residency(&e, Residency::Offloaded, 1).unwrap();
        drop(db);
        assert_eq!(reconcile_at_startup(&lib, OffloadedCheck::All).unwrap(), 4);
        assert!(!fa.exists() && res(&lib, &a) == Residency::Offloaded);
        assert_eq!(res(&lib, &b), Residency::Offloaded);
        assert!(fc.exists() && res(&lib, &c) == Residency::Present);
        assert!(fe.exists() && res(&lib, &e) == Residency::Present);
        assert_eq!(reconcile_at_startup(&lib, OffloadedCheck::All).unwrap(), 0, "settled");
    }

    /// A removal that was interrupted does not go on after a restart on what was confirmed before
    /// it: nobody has read the original again since. One whose file is gone already is recorded.
    #[test]
    fn library_open_removes_nothing_on_an_old_confirmation() {
        let (d, lib) = library();
        let (a, fa) = photo(&lib, 1);
        let (b, fb) = photo(&lib, 2);
        for id in [&a, &b] { ready(&lib, id); lib.db().set_residency(id, Residency::Marked, 1).unwrap(); }
        fs::remove_file(&fb).unwrap();
        drop(lib);
        let lib = Library::open(&d.0).unwrap();
        assert!(fa.exists(), "kept until a device reads it again");
        assert_eq!(res(&lib, &a), Residency::Present);
        assert_eq!(res(&lib, &b), Residency::Offloaded);
    }

    #[test]
    fn switching_back_to_full_asks_for_every_original_again() {
        let (_d, lib) = library();
        assert!(!switch_role(&lib, Role::Offloading, 1, false).unwrap(), "needs two other full apps or a server");
        assert!(switch_role(&lib, Role::Offloading, 0, true).unwrap());
        let (a, _) = photo(&lib, 1);
        let (b, _) = photo(&lib, 2);
        let (c, fc) = photo(&lib, 3);
        for id in [&a, &b] { ready(&lib, id); assert!(offload_one(&lib, id).unwrap()); }
        lib.db().set_residency(&c, Residency::Marked, 1).unwrap();
        assert_eq!(lib.db().offload_role().unwrap(), (Role::Offloading, 1));
        assert!(switch_role(&lib, Role::Full, 0, false).unwrap(), "always allowed");
        assert_eq!(lib.db().offload_role().unwrap(), (Role::Full, 2));
        assert_eq!(res(&lib, &a), Residency::Wanted);
        assert_eq!(res(&lib, &b), Residency::Wanted);
        assert!(fc.exists() && res(&lib, &c) == Residency::Present, "a pending removal is cancelled");
        let mut wanted: Vec<String> = lib.db().wanted_blobs(10).unwrap().into_iter().map(|(id, _)| id).collect();
        wanted.sort();
        let mut want = vec![a.clone(), b.clone()];
        want.sort();
        assert_eq!(wanted, want);
        assert!(lib.db().copies(&a).unwrap().is_empty(), "confirmations of the old epoch are dropped");
    }

    /// Switched back to keeping every original: one that was removed here and is not back yet
    /// cannot be restored from the bin (a restore wins over a deletion elsewhere at the same time,
    /// and then no device would have it: S11).
    #[test]
    fn switched_back_to_full_a_removed_original_is_restored_only_once_it_is_back() {
        let (_d, lib) = library();
        let (a, fa) = photo(&lib, 7);
        ready(&lib, &a);
        let bytes = fs::read(&fa).unwrap();
        assert!(offload_one(&lib, &a).unwrap());
        assert_eq!(lib.trash_apply(&[a.clone()], TrashAction::Trash).unwrap(), 1);
        assert!(switch_role(&lib, Role::Full, 0, false).unwrap());
        assert_eq!(res(&lib, &a), Residency::Wanted);
        assert_eq!(lib.trash_apply(&[a.clone()], TrashAction::Restore).unwrap(), 0, "S11: not back yet");
        assert_eq!(lib.db().trash_reg(&a).unwrap().state, crate::rules::TRASHED);
        // back (as sync stores it): the restore is allowed
        fs::write(&fa, bytes).unwrap();
        lib.db().set_bad(&a, None).unwrap();
        assert_eq!(lib.trash_apply(&[a.clone()], TrashAction::Restore).unwrap(), 1);
    }

    #[test]
    fn offloaded_media_can_be_binned_and_deleted_but_not_restored_here() {
        let (_d, lib) = library();
        let (a, _) = photo(&lib, 1);
        ready(&lib, &a);
        assert!(offload_one(&lib, &a).unwrap());
        assert_eq!(lib.trash_apply(&[a.clone()], TrashAction::Trash).unwrap(), 1);
        assert_eq!(lib.trash_apply(&[a.clone()], TrashAction::Restore).unwrap(), 0, "S11: no restore without the original here");
        assert_eq!(lib.db().trash_reg(&a).unwrap().state, crate::rules::TRASHED);
        let preview = lib.dir.join(crate::previews::preview_rel(&a, crate::previews::Kind::Display).unwrap());
        assert!(preview.exists());
        assert_eq!(lib.trash_apply(&[a.clone()], TrashAction::Purge).unwrap(), 1);
        assert_eq!(res(&lib, &a), Residency::Purged);
        assert!(!preview.exists(), "its preview went with it");
        assert!(lib.db().media_in(Residency::Offloaded).unwrap().is_empty());
    }
}
