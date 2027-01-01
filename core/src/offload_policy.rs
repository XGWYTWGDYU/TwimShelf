//! The space policy of a device that removes originals (优化存储, plan task D1): when to remove
//! which, and switching the feature on and off. Every removal still goes through
//! `offloader::offload_one_at`, which applies all the rules; the policy only picks the order.
//!
//! Policy (local to this device, never synced), as `meta` key `offload_policy`:
//!  * `Target { bytes }`: keep the originals stored here under `bytes`;
//!  * `LowDisk { min_free }`: remove originals only while the disk's free space is under `min_free`.
//! Each pass first makes missing previews (a removal needs them), then removes the least recently
//! used originals (`offload::choose_evictions`: last viewed here, else when the post came in) until
//! enough is freed or nothing more may go. Last, originals never stored here that do not fit are
//! left on the devices that confirmed them (`offloader::leave_elsewhere_at`).
//!
//! The same policy says how much a sync session may bring in (`room`, `make_room`), so a device
//! never stores a whole library first and removes it after.
//!
//! Switching on needs two other full apps or a full server seen recently (`offloader::switch_role_now`);
//! switching off asks for every offloaded original again, and is refused when they would not fit
//! on the disk (with `OFF_MARGIN` to spare).
use crate::library::Library;
use crate::offload::{self, Candidate, Limit, Residency, Role};
use serde::{Deserialize, Serialize};
use std::fs;

const KEY: &str = "offload_policy";
/// Room left free when switching off: the originals coming back must not fill the disk.
pub const OFF_MARGIN: u64 = 1 << 30;
/// Previews made per pass (the rest in the next ones: a pass must not hold the app for long).
pub const PREVIEWS_PER_PASS: usize = 200;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "mode", rename_all = "snake_case")]
pub enum Policy {
    Target { bytes: u64 },
    LowDisk { min_free: u64 },
}

impl Default for Policy {
    /// Remove originals while the disk has under 5 GB free (decimal GB, as systems show disk sizes).
    fn default() -> Policy { Policy::LowDisk { min_free: 5_000_000_000 } }
}

/// What one pass did.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize)]
pub struct PassReport {
    pub previews_made: usize,
    pub removed: usize,
    pub freed_bytes: u64,
    /// Bytes the policy still wants freed after the pass (0: satisfied).
    pub still_needed: u64,
}

fn now_ms() -> u64 { std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64) }

pub fn policy(lib: &Library) -> anyhow::Result<Policy> {
    Ok(lib.db().meta_get(KEY)?.and_then(|v| serde_json::from_str(&v).ok()).unwrap_or_default())
}

pub fn set_policy(lib: &Library, p: Policy) -> anyhow::Result<()> {
    Ok(lib.db().meta_set(KEY, &serde_json::to_string(&p)?)?)
}

/// Live media whose original is here: (id, relative path, kind, last used ms).
fn present(lib: &Library) -> anyhow::Result<Vec<(String, String, String, u64)>> {
    let db = lib.db();
    let mut st = db.conn().prepare(&format!(
        "SELECT m.id, m.path, m.kind, max(coalesce(u.at, 0), coalesce(a.at, 0)) FROM media m \
         LEFT JOIN media_used u ON u.media_id=m.id LEFT JOIN post_added a ON a.post_id=m.post_id \
         WHERE {} AND NOT EXISTS(SELECT 1 FROM offload o WHERE o.media_id=m.id) \
         AND NOT EXISTS(SELECT 1 FROM bad_media b WHERE b.media_id=m.id AND b.reason IN ('missing','hash')) ORDER BY m.rowid", crate::store::LIVE_SQL))?;
    let v = st.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get::<_, i64>(3)?.max(0) as u64)))?.collect::<Result<_, _>>()?;
    Ok(v)
}

/// Photos whose preview could not be made in this run of the app (an undecodable or damaged
/// file): passed over until the app starts again, so they do not hold back the photos after them.
static PREVIEW_FAILED: std::sync::Mutex<Vec<String>> = std::sync::Mutex::new(Vec::new());

/// Live photos whose original is here and that have no display preview recorded (at most `limit`,
/// those that failed in this run left out).
fn photos_without_preview(lib: &Library, limit: usize) -> anyhow::Result<Vec<String>> {
    let failed = PREVIEW_FAILED.lock().unwrap_or_else(|e| e.into_inner()).clone();
    let mut v = photos_without_preview_sql(lib, limit + failed.len())?;
    v.retain(|id| !failed.contains(id));
    v.truncate(limit);
    Ok(v)
}

fn photos_without_preview_sql(lib: &Library, limit: usize) -> anyhow::Result<Vec<String>> {
    let db = lib.db();
    let mut st = db.conn().prepare(&format!(
        "SELECT m.id FROM media m WHERE m.kind!='video' AND {} AND NOT EXISTS(SELECT 1 FROM offload o WHERE o.media_id=m.id) \
         AND NOT EXISTS(SELECT 1 FROM bad_media b WHERE b.media_id=m.id AND b.reason IN ('missing','hash')) \
         AND NOT EXISTS(SELECT 1 FROM preview p WHERE p.media_id=m.id AND p.kind='display') ORDER BY m.rowid LIMIT ?1", crate::store::LIVE_SQL))?;
    let v = st.query_map([limit as i64], |r| r.get(0))?.collect::<Result<_, _>>()?;
    Ok(v)
}

/// How many bytes the policy wants freed now, given the originals stored here, for `more` bytes
/// to come in on top.
pub fn needed(lib: &Library, p: Policy, stored_bytes: u64, more: u64) -> u64 {
    let short = |min_free: u64| crate::storage::free_space(&lib.dir).map_or(0, |free| min_free.saturating_add(more).saturating_sub(free));
    match p {
        // (what comes in must leave the disk its free space too, as `offload::receive_room` says)
        Policy::Target { bytes } => stored_bytes.saturating_add(more).saturating_sub(bytes).max(if more > 0 { short(offload::KEEP_FREE) } else { 0 }),
        Policy::LowDisk { min_free } => short(if more > 0 { min_free.max(offload::KEEP_FREE) } else { min_free }),
    }
}

/// One pass of the policy (nothing unless this device removes originals).
pub fn run_pass(lib: &Library) -> anyhow::Result<PassReport> { run_pass_at(lib, now_ms()) }

pub fn run_pass_at(lib: &Library, now: u64) -> anyhow::Result<PassReport> {
    match pass(lib, now) {
        // a full disk: even noting a removal needs a little room (as deleting does)
        Err(e) if Library::is_disk_full(&e) && lib.release_reserve() => {
            let r = pass(lib, now);
            lib.keep_reserve();
            r
        }
        r => r,
    }
}

fn pass(lib: &Library, now: u64) -> anyhow::Result<PassReport> {
    let mut report = PassReport::default();
    if lib.db().offload_role()?.0 != Role::Offloading { return Ok(report); }
    // previews first: without them nothing may go
    let full = make_previews(lib, &mut report)?;
    let p = policy(lib)?;
    report.still_needed = evict(lib, p, now, 0, 0, &mut report)?;
    if full && report.removed > 0 {
        // the disk was too full for a preview, and has room again
        make_previews(lib, &mut report)?;
        report.still_needed = evict(lib, p, now, 0, 0, &mut report)?;
    }
    leave_elsewhere(lib, now)?;
    Ok(report)
}

/// Previews of photos without one, found by the store (a pass must not look at every file of a
/// large library; posters come from the front ends). True when the disk was too full to go on.
fn make_previews(lib: &Library, report: &mut PassReport) -> anyhow::Result<bool> {
    for id in photos_without_preview(lib, PREVIEWS_PER_PASS)? {
        match crate::previews::make_photo_preview(lib, &id) {
            Ok(true) => report.previews_made += 1,
            Ok(false) => {}
            // nothing wrong with the photo: it is tried again when there is room
            Err(e) if Library::is_disk_full(&e) => return Ok(true),
            // (an Apple app then makes it, `store_poster`, if its system can decode the file)
            Err(_) => PREVIEW_FAILED.lock().unwrap_or_else(|e| e.into_inner()).push(id),
        }
    }
    Ok(false)
}

/// Removes the least recently used originals until the policy is satisfied with `more` bytes on
/// top of what is here. Returns what it still wants freed. When something is to come in (`more`),
/// nothing goes unless that then fits, and `slack` bytes more go at once if they may.
fn evict(lib: &Library, p: Policy, now: u64, more: u64, slack: u64, report: &mut PassReport) -> anyhow::Result<u64> {
    // a disk with room enough: nothing to free, and nothing more to look at
    if matches!(p, Policy::LowDisk { .. }) && needed(lib, p, 0, more) == 0 { return Ok(0); }
    let list = present(lib)?;
    let sizes: Vec<u64> = list.iter().map(|(_, rel, _, _)| fs::metadata(lib.dir.join(rel)).map_or(0, |m| m.len())).collect();
    // (for something to come in, what is in the recycle bin counts too: see `stored_bytes`)
    let stored = if more > 0 { stored_bytes(lib)? } else { sizes.iter().sum() };
    let need = needed(lib, p, stored, more);
    if need == 0 { return Ok(0); }
    let candidates: Vec<Candidate> = {
        let db = lib.db();
        let (role, _) = db.offload_role()?;
        list.iter().zip(&sizes).map(|((id, _, _, used), &bytes)| -> anyhow::Result<Candidate> {
            // (only what the devices it relies on read again just now: `offloader::checked_enough`)
            let enough = db.enough_copies(id, now)? && crate::offloader::checked_enough(lib, &db, id, now)?;
            let complete = crate::previews::previews_complete(lib, &db, id)?;
            let eligible = offload::may_remove_original(role, Residency::Present, enough, complete, crate::offloader::leased(id));
            Ok(Candidate { eligible, last_used_ms: *used, bytes })
        }).collect::<anyhow::Result<_>>()?
    };
    if more > 0 && candidates.iter().filter(|c| c.eligible).map(|c| c.bytes).sum::<u64>() < need { return Ok(need); }
    let mut freed = 0u64;
    for i in offload::choose_evictions(&candidates, need.saturating_add(slack)) {
        match crate::offloader::offload_one_at(lib, &list[i].0, now) {
            Ok(true) => { report.removed += 1; report.freed_bytes += candidates[i].bytes; freed += candidates[i].bytes; }
            Ok(false) => {}
            Err(e) if Library::is_disk_full(&e) => return Err(e),
            // one file that cannot be removed now (open elsewhere) does not stop the others
            Err(_) => {}
        }
    }
    Ok(need.saturating_sub(freed))
}

// ---------- checking before removing ----------

/// Originals a session asks a device to read again at most (`to_check`).
pub const CHECK_FILES: usize = 200;
/// … and their bytes at most (the other device reads them all).
pub const CHECK_BYTES: u64 = 2 << 30;
/// Bytes checked beyond what the policy wants freed now, after a session that ran out of room
/// (what is to come in needs room too).
pub const CHECK_SLACK: u64 = 1 << 30;

/// The originals this device would remove next (least recently used first) that `peer` said it
/// keeps and has not read again recently: a session asks `peer` to read them again before any of
/// them may go (`offloader::checked_enough`). Empty unless this device removes originals and the
/// policy wants room, or room is wanted for what is to come in (the last session ran out of room,
/// `short`, or originals are wanted here: a session makes room for them as they come, `make_room`).
pub fn to_check(lib: &Library, peer: &str, short: bool, now: u64) -> anyhow::Result<Vec<String>> {
    if lib.db().offload_role()?.0 != Role::Offloading { return Ok(vec![]); }
    let short = short || !lib.db().awaited_originals()?.is_empty();
    let p = policy(lib)?;
    if !short && matches!(p, Policy::LowDisk { .. }) && needed(lib, p, 0, 0) == 0 { return Ok(vec![]); }
    let list = present(lib)?;
    let sizes: Vec<u64> = list.iter().map(|(_, rel, _, _)| fs::metadata(lib.dir.join(rel)).map_or(0, |m| m.len())).collect();
    let need = needed(lib, p, sizes.iter().sum(), 0).saturating_add(if short { CHECK_SLACK } else { 0 });
    if need == 0 { return Ok(vec![]); }
    // the least recently used first, as `offload::choose_evictions` picks them
    let mut order: Vec<usize> = (0..list.len()).collect();
    order.sort_by_key(|&i| (list[i].3, i));
    let db = lib.db();
    let (role, epoch) = db.offload_role()?;
    let mut out = vec![];
    let (mut bytes, mut covered) = (0u64, 0u64);
    for i in order {
        if covered >= need || out.len() >= CHECK_FILES { break; }
        let ((id, _, kind, _), size) = (&list[i], sizes[i]);
        let inc = db.trash_reg(id)?.inc;
        // asked only of a device whose answer still counts
        let by_peer = db.copies(id)?.iter().any(|c| c.device == peer && offload::confirmation_valid(&c.confirmation, epoch, role, inc, now));
        if !by_peer || !db.enough_copies(id, now)? || crate::offloader::leased(id) { continue; }
        // (a photo's preview is made by the pass after the session; a video's comes from the front
        // ends, and without it the original does not go)
        let complete = crate::previews::previews_complete(lib, &db, id)?;
        if !complete && kind == "video" { continue; }
        // what it read again a moment ago counts towards the room wanted, and is not read twice
        if crate::offloader::checked_by(lib, &db, id, peer, now)? { if complete { covered = covered.saturating_add(size); } continue; }
        if bytes.saturating_add(size) > CHECK_BYTES && !out.is_empty() { break; }
        bytes = bytes.saturating_add(size);
        covered = covered.saturating_add(size);
        out.push(id.clone());
    }
    Ok(out)
}

// ---------- receiving ----------

fn limit(p: Policy) -> Limit {
    match p { Policy::Target { bytes } => Limit::Stored { max: bytes }, Policy::LowDisk { min_free } => Limit::Free { min: min_free } }
}

/// The bytes of every original here, those in the recycle bin included (they take room too, though
/// the policy does not remove them).
pub fn stored_bytes(lib: &Library) -> anyhow::Result<u64> {
    let paths: Vec<String> = {
        let db = lib.db();
        let mut st = db.conn().prepare("SELECT m.path FROM media m WHERE NOT EXISTS(SELECT 1 FROM offload o WHERE o.media_id=m.id AND o.state=3) \
            AND NOT EXISTS(SELECT 1 FROM bad_media b WHERE b.media_id=m.id AND b.reason='missing')")?;
        let v = st.query_map([], |r| r.get(0))?.collect::<Result<_, _>>()?;
        v
    };
    Ok(paths.iter().map(|rel| fs::metadata(lib.dir.join(rel)).map_or(0, |m| m.len())).sum())
}

/// How many bytes of originals this device may still ask other devices for (`offload::receive_room`),
/// with `coming` bytes asked for and not stored yet. The role and the policy are read each time: a
/// change made during a session counts from the next file on.
pub fn room(lib: &Library, stored: u64, coming: u64) -> anyhow::Result<u64> {
    let (role, _) = lib.db().offload_role()?;
    if role == Role::Full { return Ok(u64::MAX); }
    Ok(offload::receive_room(role, limit(policy(lib)?), stored, coming, crate::storage::free_space(&lib.dir)))
}

/// Removes the least recently used originals so that `more` bytes fit (every removal by the usual
/// rules; nothing goes if that is not enough), and up to `slack` more, so that this is not done for
/// every file.
pub fn make_room(lib: &Library, more: u64, slack: u64) -> anyhow::Result<PassReport> {
    let mut report = PassReport::default();
    if lib.db().offload_role()?.0 != Role::Offloading { return Ok(report); }
    report.still_needed = evict(lib, policy(lib)?, now_ms(), more, slack, &mut report)?;
    Ok(report)
}

/// Originals never stored here for which there is no room are left on the devices that confirmed
/// them. Those without enough confirmations stay wanted. Returns how many were left.
pub fn leave_elsewhere(lib: &Library, now: u64) -> anyhow::Result<usize> {
    if lib.db().offload_role()?.0 != Role::Offloading { return Ok(0); }
    let waiting = lib.db().awaited_with_preview()?;
    if waiting.is_empty() { return Ok(0); }
    let room = room(lib, stored_bytes(lib)?, 0)?;
    let mut left = 0;
    for (id, bytes) in waiting {
        if !offload::may_request_original(Residency::Wanted, bytes.max(1), room) && crate::offloader::leave_elsewhere_at(lib, &id, now)? { left += 1; }
    }
    Ok(left)
}

/// Why switching failed.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "reason", rename_all = "snake_case")]
pub enum SwitchRefused {
    /// Switching on: fewer than two other full apps and no full server seen recently.
    NotEnoughFullDevices { full_apps: usize, full_server: bool },
    /// Switching off: the offloaded originals would not fit.
    WouldNotFit { needed: u64, free: u64 },
    /// Already in that role.
    Unchanged,
    /// This is the server: it keeps every original (the account relies on it).
    Server,
}

/// Switches this device to removing originals (`on`) or back to keeping every one.
pub fn switch(lib: &Library, on: bool) -> anyhow::Result<Result<(), SwitchRefused>> {
    let (role, _) = lib.db().offload_role()?;
    if (role == Role::Offloading) == on { return Ok(Err(SwitchRefused::Unchanged)); }
    if on && crate::sync::is_server() { return Ok(Err(SwitchRefused::Server)); }
    if on {
        let (full_apps, full_server) = lib.db().full_peers(now_ms())?;
        if !crate::offloader::switch_role_now(lib, Role::Offloading)? { return Ok(Err(SwitchRefused::NotEnoughFullDevices { full_apps, full_server })); }
        return Ok(Ok(()));
    }
    let (_, needed) = lib.db().offloaded_totals()?;
    if let Some(free) = crate::storage::free_space(&lib.dir) {
        if needed.saturating_add(OFF_MARGIN) > free { return Ok(Err(SwitchRefused::WouldNotFit { needed, free })); }
    }
    crate::offloader::switch_role_now(lib, Role::Full)?;
    Ok(Ok(()))
}

/// What the settings page shows.
#[derive(Debug, Clone, Serialize)]
pub struct Status {
    pub offloading: bool,
    pub policy: Policy,
    pub offloaded: u64,
    pub offloaded_bytes: u64,
    /// Other devices keeping every original, seen within 10 days.
    pub full_apps: usize,
    pub full_server: bool,
    /// Switching on would be allowed now.
    pub can_switch_on: bool,
    /// This device is the server: it keeps every original, and has no switch.
    pub server: bool,
    /// Originals not here: offloaded, or still coming back after switching off. A backup is
    /// refused while this is above 0 or while offloading.
    pub away: u64,
    /// Offloading while too few devices that keep every original were seen: nothing more is removed
    /// here, and what was removed is only on them. The pages warn.
    pub few_full: bool,
    /// Why no backup can be made here now (it holds every original).
    pub no_backup: Option<NoBackup>,
    /// There is something to set or to see outside an account too: it is on, or originals are elsewhere.
    pub matters: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum NoBackup { Offloading, ComingBack }

pub fn status(lib: &Library) -> anyhow::Result<Status> {
    let db = lib.db();
    let (role, _) = db.offload_role()?;
    let (offloaded, offloaded_bytes) = db.offloaded_totals()?;
    let (full_apps, full_server) = db.full_peers(now_ms())?;
    let away = db.originals_away_count()?;
    drop(db);
    let offloading = role == Role::Offloading;
    let enough = full_apps >= offload::FULL_COPIES_REQUIRED || full_server;
    Ok(Status { away,
        few_full: offloading && !enough,
        no_backup: if offloading { Some(NoBackup::Offloading) } else if away > 0 { Some(NoBackup::ComingBack) } else { None },
        matters: offloading || offloaded > 0,
        offloading, policy: policy(lib)?, offloaded, offloaded_bytes, full_apps, full_server,
        can_switch_on: role == Role::Full && !crate::sync::is_server() && enough,
        server: crate::sync::is_server(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::{MediaKind, PostMeta};
    use crate::offload::DeviceKind;
    use std::path::PathBuf;

    struct Dir(PathBuf);
    impl Drop for Dir { fn drop(&mut self) { let _ = fs::remove_dir_all(&self.0); } }
    fn library() -> (Dir, Library) {
        let d = std::env::temp_dir().join(format!("tl-policy-{:016x}", rand::random::<u64>()));
        fs::create_dir_all(&d).unwrap();
        let lib = Library::open(&d).unwrap();
        (Dir(d), lib)
    }
    /// A photo of about `side`² bytes (noise), confirmed by a server.
    fn photo(lib: &Library, seed: u8, side: u32) -> String {
        let mut x = seed as u64 * 7919 + 1;
        let img = image::RgbImage::from_fn(side, side, |_, _| { x ^= x << 13; x ^= x >> 7; x ^= x << 17; image::Rgb([x as u8, (x >> 8) as u8, (x >> 16) as u8]) });
        let mut out = std::io::Cursor::new(Vec::new());
        image::codecs::jpeg::JpegEncoder::new_with_quality(&mut out, 95).encode_image(&img).unwrap();
        let (id, rel) = lib.put_blob(&out.into_inner(), "jpg").unwrap();
        let db = lib.db();
        db.upsert_post(&PostMeta { id: format!("p{seed}"), ..Default::default() }).unwrap();
        db.add_media(&id, &format!("p{seed}"), 0, &MediaKind::Photo, &rel, false).unwrap();
        id
    }
    fn confirm(lib: &Library, id: &str, now: u64) {
        let db = lib.db();
        let (_, epoch) = db.offload_role().unwrap();
        let inc = db.trash_reg(id).unwrap().inc;
        db.record_copy(id, "srv", epoch, inc, now).unwrap();
        db.copy_peer_seen("srv", DeviceKind::Server, now).unwrap();
        db.set_peer_full("srv", true).unwrap();
        drop(db);
        // and the server read it again just now (what a session's `Check` brings)
        crate::offloader::note_checked(lib, id, "srv", epoch, inc, now);
    }
    fn size(lib: &Library, id: &str) -> u64 { fs::metadata(lib.dir.join(lib.db().media_row(id).unwrap().unwrap().3)).unwrap().len() }

    /// What a device read again already counts towards the room wanted: the next sessions do not go on
    /// asking about one original after the other until the whole library was read.
    #[test]
    fn no_more_is_read_again_than_the_room_wanted_needs() {
        let (_d, lib) = library();
        let now = now_ms();
        lib.db().set_offload_role(Role::Offloading, 1).unwrap();
        let ids: Vec<String> = (0..4).map(|i| photo(&lib, 40 + i, 64)).collect();
        for (i, id) in ids.iter().enumerate() {
            crate::previews::make_photo_preview(&lib, id).unwrap();
            let db = lib.db();
            db.record_copy(id, "srv", 1, 0, now).unwrap();
            db.copy_peer_seen("srv", DeviceKind::Server, now).unwrap();
            db.note_used(id, 4_000_000_000_000 + i as u64).unwrap();
        }
        let total: u64 = ids.iter().map(|id| size(&lib, id)).sum();
        set_policy(&lib, Policy::Target { bytes: total - 1 }).unwrap();
        assert_eq!(to_check(&lib, "srv", false, now).unwrap(), [ids[0].clone()], "the least recently used, and no more");
        crate::offloader::note_checked(&lib, &ids[0], "srv", 1, 0, now);
        assert!(to_check(&lib, "srv", false, now).unwrap().is_empty(), "that one is enough");
        // too long ago: it is read again, not another one
        assert_eq!(to_check(&lib, "srv", false, now + crate::offloader::CHECK_COUNTS_MS + 1).unwrap(), [ids[0].clone()]);
    }

    #[test]
    fn a_photo_whose_preview_fails_does_not_hold_back_the_others() {
        let (_d, lib) = library();
        let now = now_ms();
        // first (lowest rowid) a photo the core cannot decode, then a good one
        let (bad, rel) = lib.put_blob(b"\0\0\0\x18ftypheicnot really a picture", "heic").unwrap();
        {
            let db = lib.db();
            db.upsert_post(&PostMeta { id: "pb".into(), ..Default::default() }).unwrap();
            db.add_media(&bad, "pb", 0, &MediaKind::Photo, &rel, false).unwrap();
        }
        let good = photo(&lib, 9, 40);
        lib.db().copy_peer_seen("srv", DeviceKind::Server, now).unwrap();
        lib.db().set_peer_full("srv", true).unwrap();
        assert_eq!(switch(&lib, true).unwrap(), Ok(()));
        assert_eq!(photos_without_preview(&lib, 1).unwrap(), vec![bad.clone()]);
        assert_eq!(run_pass_at(&lib, now).unwrap().previews_made, 1);
        // the failed one is passed over (until the app starts again): nothing waits behind it
        assert!(photos_without_preview(&lib, 1).unwrap().is_empty());
        assert!(crate::previews::previews_complete(&lib, &lib.db(), &good).unwrap());
    }

    #[test]
    fn a_pass_makes_previews_then_removes_the_least_recently_used_until_under_the_target() {
        let (_d, lib) = library();
        let now = now_ms();
        let ids: Vec<String> = (0..4).map(|i| photo(&lib, i, 120)).collect();
        // a full device: nothing happens
        assert_eq!(run_pass_at(&lib, now).unwrap(), PassReport::default());
        lib.db().copy_peer_seen("srv", DeviceKind::Server, now).unwrap();
        lib.db().set_peer_full("srv", true).unwrap();
        assert_eq!(switch(&lib, true).unwrap(), Ok(()));
        for id in &ids { confirm(&lib, id, now); }
        // used: 2 most recently, then 0, then 3; 1 never (oldest)
        lib.db().note_used(&ids[3], 1).unwrap();
        lib.db().note_used(&ids[0], now - 2000).unwrap();
        lib.db().note_used(&ids[2], now - 1000).unwrap();
        lib.db().conn().execute("UPDATE post_added SET at=0", []).unwrap();
        let total: u64 = ids.iter().map(|i| size(&lib, i)).sum();
        // keep under total minus about two originals
        let target = total - size(&lib, &ids[1]) - size(&lib, &ids[3]);
        set_policy(&lib, Policy::Target { bytes: target }).unwrap();
        let r = run_pass_at(&lib, now).unwrap();
        assert_eq!(r.previews_made, 4);
        assert_eq!(r.removed, 2);
        assert_eq!(r.still_needed, 0);
        let off = lib.db().media_in(Residency::Offloaded).unwrap();
        let mut want = vec![ids[1].clone(), ids[3].clone()];
        want.sort();
        assert_eq!(off, want, "the least recently used went first");
        let totals = lib.db().offloaded_totals().unwrap();
        assert_eq!(totals, (2, size_was(&want, &lib)));
        // satisfied: the next pass does nothing
        assert_eq!(run_pass_at(&lib, now).unwrap(), PassReport::default());
        // a target nothing can meet: everything eligible goes, the rest is reported
        set_policy(&lib, Policy::Target { bytes: 0 }).unwrap();
        { let _in_use = crate::offloader::lease(&ids[2]); let r = run_pass_at(&lib, now).unwrap(); assert_eq!(r.removed, 1); assert!(r.still_needed > 0, "a leased one stays"); }
        fn size_was(ids: &[String], lib: &Library) -> u64 {
            ids.iter().map(|id| lib.db().conn().query_row("SELECT bytes FROM offload WHERE media_id=?1", [id], |r| r.get::<_, i64>(0)).unwrap() as u64).sum()
        }
    }

    /// A media in use is not a candidate: the next least recently used goes in its place (were it
    /// picked, its removal would be refused and nothing freed).
    #[test]
    fn a_leased_media_is_passed_over_for_the_next_one() {
        let (_d, lib) = library();
        let now = now_ms();
        lib.db().copy_peer_seen("srv", DeviceKind::Server, now).unwrap();
        lib.db().set_peer_full("srv", true).unwrap();
        assert_eq!(switch(&lib, true).unwrap(), Ok(()));
        // seeds of their own: leases are global to the process
        let (old, newer) = (photo(&lib, 101, 100), photo(&lib, 102, 100));
        for id in [&old, &newer] { confirm(&lib, id, now); crate::previews::make_photo_preview(&lib, id).unwrap(); }
        lib.db().conn().execute("UPDATE post_added SET at=0", []).unwrap();
        lib.db().note_used(&old, 1).unwrap();
        lib.db().note_used(&newer, 2).unwrap();
        let target = size(&lib, &old) + size(&lib, &newer) - size(&lib, &newer).min(size(&lib, &old));
        set_policy(&lib, Policy::Target { bytes: target }).unwrap();
        let _in_use = crate::offloader::lease(&old);
        let r = run_pass_at(&lib, now).unwrap();
        assert_eq!(r.removed, 1);
        assert_eq!(lib.db().media_in(Residency::Offloaded).unwrap(), vec![newer.clone()]);
    }

    #[test]
    fn switching_on_needs_full_devices_and_off_needs_room() {
        let (_d, lib) = library();
        let now = now_ms();
        assert_eq!(switch(&lib, true).unwrap(), Err(SwitchRefused::NotEnoughFullDevices { full_apps: 0, full_server: false }));
        assert!(!status(&lib).unwrap().can_switch_on);
        for d in ["a", "b"] { lib.db().copy_peer_seen(d, DeviceKind::App, now).unwrap(); lib.db().set_peer_full(d, true).unwrap(); }
        assert!(status(&lib).unwrap().can_switch_on);
        assert_eq!(switch(&lib, true).unwrap(), Ok(()));
        assert_eq!(switch(&lib, true).unwrap(), Err(SwitchRefused::Unchanged));
        let id = photo(&lib, 9, 64);
        crate::previews::make_photo_preview(&lib, &id).unwrap();
        for d in ["a", "b"] { lib.db().record_copy(&id, d, 1, 0, now).unwrap(); crate::offloader::note_checked(&lib, &id, d, 1, 0, now); }
        assert!(crate::offloader::offload_one_at(&lib, &id, now).unwrap());
        let s = status(&lib).unwrap();
        assert!(s.offloading && s.offloaded == 1 && s.offloaded_bytes > 0);
        // pretend the originals are larger than the disk
        lib.db().conn().execute("UPDATE offload SET bytes=?1", [i64::MAX / 2]).unwrap();
        assert!(matches!(switch(&lib, false).unwrap(), Err(SwitchRefused::WouldNotFit { .. })));
        assert!(lib.db().offload_role().unwrap().0 == Role::Offloading);
        lib.db().conn().execute("UPDATE offload SET bytes=10", []).unwrap();
        assert_eq!(switch(&lib, false).unwrap(), Ok(()));
        assert_eq!(lib.db().residency(&id).unwrap(), Some(Residency::Wanted), "asked for again");
    }

    #[test]
    fn the_status_says_what_the_pages_warn_about() {
        let (_d, lib) = library();
        let now = now_ms();
        let told = |lib: &Library| { let s = status(lib).unwrap(); (s.few_full, s.no_backup, s.matters) };
        assert_eq!(told(&lib), (false, None, false));
        for d in ["a", "b"] { lib.db().copy_peer_seen(d, DeviceKind::App, now).unwrap(); lib.db().set_peer_full(d, true).unwrap(); }
        assert_eq!(switch(&lib, true).unwrap(), Ok(()));
        assert_eq!(told(&lib), (false, Some(NoBackup::Offloading), true));
        // one of the two no longer keeps every original
        lib.db().set_peer_full("b", false).unwrap();
        assert_eq!(told(&lib), (true, Some(NoBackup::Offloading), true));
        let id = photo(&lib, 11, 64);
        crate::previews::make_photo_preview(&lib, &id).unwrap();
        lib.db().set_peer_full("b", true).unwrap();
        for d in ["a", "b"] { lib.db().record_copy(&id, d, 1, 0, now).unwrap(); crate::offloader::note_checked(&lib, &id, d, 1, 0, now); }
        assert!(crate::offloader::offload_one_at(&lib, &id, now).unwrap());
        // off again, with an original still to come back
        assert_eq!(switch(&lib, false).unwrap(), Ok(()));
        let s = status(&lib).unwrap();
        assert!(!s.offloading && s.away == 1 && !s.few_full && s.no_backup == Some(NoBackup::ComingBack));
    }

    #[test]
    fn the_default_policy_waits_for_a_low_disk() {
        let (_d, lib) = library();
        assert_eq!(policy(&lib).unwrap(), Policy::LowDisk { min_free: 5_000_000_000 });
        assert_eq!(needed(&lib, Policy::LowDisk { min_free: 0 }, 1 << 40, 0), 0);
        assert!(needed(&lib, Policy::LowDisk { min_free: u64::MAX }, 0, 0) > 0);
        assert_eq!(needed(&lib, Policy::Target { bytes: 100 }, 250, 0), 150);
        let json = serde_json::to_string(&Policy::Target { bytes: 7 }).unwrap();
        assert_eq!(json, r#"{"mode":"target","bytes":7}"#);
    }
}
