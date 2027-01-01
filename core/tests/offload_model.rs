//! Model-based test of offloading on one device (plan task B6): a real library (files on disk) is
//! driven by random steps (imports, previews, confirmations from apps and a server, some stale or
//! from devices not seen for too long, leases, removals, crashes in the middle of a removal,
//! restarts, role switches, the recycle bin, files deleted by hand, originals fetched back).
//!
//! The model keeps its own account of the role, the confirmations, the leases and where each
//! original is, without calling the rules it checks. At every removal it predicts whether the
//! original may go (S2, S3, S6, S7) and the library must agree. After every step:
//!  * the residency the library reports is the model's;
//!  * the disk matches it: present ⇒ file, offloaded / wanted / purged ⇒ no file (S10);
//!  * an offloaded media has its preview on disk (S6);
//!  * a full device has nothing offloaded or marked (S3);
//!  * what background sync asks peers for is exactly the wanted media (never an offloaded one,
//!    S12), and nothing is reported missing;
//!  * an offloaded media is never recorded as damaged (a failed decode reports it), and is
//!    never restored from the bin here (S11);
//!  * steps that only concern this device (offloading, confirmations, previews, leases, crashes,
//!    restarts, role switches, fetches) add nothing to the op log (S9).
use image::RgbImage;
use proptest::prelude::*;
use std::collections::{BTreeMap, BTreeSet};
use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering::Relaxed};
use tl_core::library::Library;
use tl_core::model::{MediaKind, PostMeta};
use tl_core::offload::{DeviceKind, Residency, Role, UNSEEN_LIMIT_MS};
use tl_core::offloader::{self, Lease};
use tl_core::rules::{TrashAction, LIVE, PURGED};

const MEDIA: u8 = 3;
/// Confirming devices: two apps and a server.
const DEVICES: [(&str, DeviceKind); 3] = [("app-a", DeviceKind::App), ("app-b", DeviceKind::App), ("server", DeviceKind::Server)];

#[derive(Debug, Clone)]
enum Step {
    Import { m: u8 },
    Preview { m: u8 },
    /// A "yes" from a device; `stale_epoch` / `stale_inc`: asked before the last role switch, or
    /// given for an earlier incarnation; `unseen`: the device was last seen too long ago.
    Confirm { m: u8, dev: usize, stale_epoch: bool, stale_inc: bool, unseen: bool },
    /// Another device's records name the media, whose original is not here.
    Known { m: u8 },
    /// Another device sends a preview of it.
    PeerPreview { m: u8 },
    /// All that leaving an original elsewhere needs, in one step.
    ReadyElsewhere { m: u8 },
    /// Leave an original that is not here on the devices that confirmed it.
    Leave { m: u8 },
    /// A preview and a fresh "yes" from the server: what a removal needs, in one step.
    Ready { m: u8 },
    Lease { m: u8 },
    Unlease,
    Offload { m: u8 },
    /// The space policy's pass: every media in turn.
    OffloadAll,
    /// A crash in the middle of a removal (after the mark; `removed`: after the file went too).
    Crash { m: u8, removed: bool },
    Restart,
    Switch { offloading: bool },
    Bin { m: u8, action: u8 },
    /// Into the bin and straight out again.
    BinAndRestore { m: u8 },
    /// A front end could not decode the media and reports it.
    ReportBad { m: u8 },
    HandDelete { m: u8 },
    Fetch { m: u8 },
}

fn step() -> impl Strategy<Value = Step> {
    let m = 0..MEDIA;
    prop_oneof![
        3 => m.clone().prop_map(|m| Step::Import { m }),
        4 => m.clone().prop_map(|m| Step::Known { m }),
        2 => m.clone().prop_map(|m| Step::PeerPreview { m }),
        4 => m.clone().prop_map(|m| Step::ReadyElsewhere { m }),
        5 => m.clone().prop_map(|m| Step::Leave { m }),
        3 => m.clone().prop_map(|m| Step::Preview { m }),
        6 => (m.clone(), 0..3usize, prop::bool::weighted(0.2), prop::bool::weighted(0.2), prop::bool::weighted(0.15))
            .prop_map(|(m, dev, stale_epoch, stale_inc, unseen)| Step::Confirm { m, dev, stale_epoch, stale_inc, unseen }),
        4 => m.clone().prop_map(|m| Step::Ready { m }),
        1 => m.clone().prop_map(|m| Step::Lease { m }),
        1 => Just(Step::Unlease),
        6 => m.clone().prop_map(|m| Step::Offload { m }),
        3 => Just(Step::OffloadAll),
        4 => (m.clone(), any::<bool>()).prop_map(|(m, removed)| Step::Crash { m, removed }),
        1 => Just(Step::Restart),
        2 => any::<bool>().prop_map(|offloading| Step::Switch { offloading }),
        2 => (m.clone(), 0..3u8).prop_map(|(m, action)| Step::Bin { m, action }),
        3 => m.clone().prop_map(|m| Step::BinAndRestore { m }),
        3 => m.clone().prop_map(|m| Step::ReportBad { m }),
        1 => m.clone().prop_map(|m| Step::HandDelete { m }),
        2 => m.clone().prop_map(|m| Step::Fetch { m }),
    ]
}

/// The records of another device that has media `m`: its post, when that was added, then the media.
fn other_device(m: u8) -> Vec<tl_core::oplog::LoggedOp> {
    use std::sync::OnceLock;
    static LOG: OnceLock<Vec<Vec<tl_core::oplog::LoggedOp>>> = OnceLock::new();
    LOG.get_or_init(|| (0..MEDIA).map(|m| {
        let s = tl_core::store::Store::open(":memory:").unwrap();
        let id = World::id(m);
        s.upsert_post(&PostMeta { id: "p".into(), ..Default::default() }).unwrap();
        s.add_media(&id, "p", m as i64, &MediaKind::Photo, &tl_core::oplog::blob_rel(&id, "jpg"), false).unwrap();
        let ops: Vec<tl_core::oplog::LoggedOp> = s.ops_since(&Default::default(), 100).unwrap().into_iter().map(|o| tl_core::oplog::LoggedOp { device: "other".into(), ..o }).collect();
        assert_eq!(ops.len(), 3, "{ops:?}");
        ops
    }).collect())[m as usize].clone()
}

fn bytes(m: u8) -> Vec<u8> {
    let img = RgbImage::from_fn(40 + m as u32, 30, |x, y| image::Rgb([x as u8 ^ m.wrapping_mul(37), y as u8, 200 - m]));
    let mut out = std::io::Cursor::new(Vec::new());
    image::codecs::jpeg::JpegEncoder::new_with_quality(&mut out, 90).encode_image(&img).unwrap();
    out.into_inner()
}

/// How often the interesting cases came up (printed at the end: a run that never reaches them
/// proves nothing about them).
struct Stats { left: AtomicUsize, not_left: AtomicUsize, removed: AtomicUsize, crashes: AtomicUsize, refused_restores: AtomicUsize, reports_on_offloaded: AtomicUsize }
static STATS: Stats = Stats { left: AtomicUsize::new(0), not_left: AtomicUsize::new(0), removed: AtomicUsize::new(0), crashes: AtomicUsize::new(0), refused_restores: AtomicUsize::new(0), reports_on_offloaded: AtomicUsize::new(0) };

fn now_ms() -> u64 { std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis() as u64 }

/// Where the model says a media's original is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Where { Present, Offloaded, Wanted, Purged }

struct Model {
    role: Role,
    epoch: u32,
    /// (media, device) → (epoch asked in, incarnation given for).
    yes: BTreeMap<(String, usize), (u32, u32)>,
    /// The same for the originals those devices read again (`Check`): memory only, gone at a restart.
    checked: BTreeMap<(String, usize), (u32, u32)>,
    /// Device → when it was last seen.
    seen: BTreeMap<usize, u64>,
    media: BTreeMap<String, Where>,
    /// Shown by another device's preview, the original never stored here.
    awaited: BTreeSet<String>,
}

impl Model {
    fn enough(&self, id: &str, inc: u32, now: u64) -> bool { self.enough_in(&self.yes, id, inc, now) }
    /// Enough of them also read the original again (what a removal needs).
    fn enough_checked(&self, id: &str, inc: u32, now: u64) -> bool {
        let both: BTreeMap<(String, usize), (u32, u32)> = self.checked.iter().filter(|(k, v)| self.yes.get(*k) == Some(*v)).map(|(k, v)| (k.clone(), *v)).collect();
        self.enough_in(&both, id, inc, now)
    }
    fn enough_in(&self, yes: &BTreeMap<(String, usize), (u32, u32)>, id: &str, inc: u32, now: u64) -> bool {
        let valid: BTreeSet<usize> = yes.iter()
            .filter(|((m, _), (e, i))| m == id && *e == self.epoch && *i == inc)
            .map(|((_, d), _)| *d)
            .filter(|d| self.seen.get(d).map_or(false, |s| now.saturating_sub(*s) <= UNSEEN_LIMIT_MS))
            .collect();
        let apps = valid.iter().filter(|d| DEVICES[**d].1 == DeviceKind::App).count();
        let servers = valid.len() - apps;
        self.role == Role::Offloading && (apps >= 2 || servers >= 1)
    }
}

struct World {
    dir: PathBuf,
    lib: Option<Library>,
    leases: Vec<Lease>,
    model: Model,
    /// Media another device's records named.
    known: i64,
}

impl Drop for World { fn drop(&mut self) { self.leases.clear(); self.lib = None; let _ = std::fs::remove_dir_all(&self.dir); } }

impl World {
    fn lib(&self) -> &Library { self.lib.as_ref().unwrap() }
    fn id(m: u8) -> String { hex::encode(<sha2::Sha256 as sha2::Digest>::digest(bytes(m))) }
    fn file(&self, id: &str) -> PathBuf { self.lib().dir.join(tl_core::oplog::blob_rel(id, "jpg")) }
    fn ops(&self) -> i64 { self.lib().db().conn().query_row("SELECT count(*) FROM op", [], |r| r.get(0)).unwrap() }
    fn leased(&self, id: &str) -> bool { self.leases.iter().any(|l| l.media_id() == id) }
    /// The model's S11: no restore where the original is not here because of optimize storage:
    /// offloaded, never stored here, or asked for again (missing, its preview kept).
    fn restore_refused(&self, id: &str, w: Where) -> bool {
        w == Where::Offloaded || self.model.awaited.contains(id)
            || (w == Where::Wanted && self.preview_there(id) && self.lib().db().media_row(id).unwrap().is_some())
    }
    fn preview_there(&self, id: &str) -> bool {
        let p = self.lib().dir.join(tl_core::previews::preview_rel(id, tl_core::previews::Kind::Display).unwrap());
        p.is_file() && std::fs::metadata(&p).unwrap().len() > 0
    }
    fn sized(&self, id: &str) -> bool { self.lib().db().media_sizes().unwrap().contains_key(id) }
    fn trash(&self, id: &str) -> tl_core::rules::TrashReg { self.lib().db().trash_reg(id).unwrap() }

    /// Whether the model says the original of `id` may be removed now.
    fn may_remove(&self, id: &str, now: u64) -> bool {
        let t = self.trash(id);
        self.model.media.get(id) == Some(&Where::Present) && t.state == LIVE
            && self.model.enough(id, t.inc, now) && self.model.enough_checked(id, t.inc, now) && self.preview_there(id) && self.sized(id) && !self.leased(id)
    }

    fn restart(&mut self) {
        self.leases.clear();
        self.model.checked.clear();
        self.lib = None;
        self.lib = Some(Library::open(&self.dir).unwrap());
    }

    fn apply(&mut self, s: &Step) -> Result<(), TestCaseError> {
        let now = now_ms();
        let local_only = !matches!(s, Step::Import { .. } | Step::Known { .. } | Step::Bin { .. } | Step::BinAndRestore { .. } | Step::HandDelete { .. });
        let ops_before = self.ops();
        match *s {
            Step::Import { m } => {
                let id = Self::id(m);
                if !self.model.media.contains_key(&id) {
                    let (sha, rel) = self.lib().put_blob(&bytes(m), "jpg").unwrap();
                    let db = self.lib().db();
                    db.upsert_post(&PostMeta { id: "p".into(), ..Default::default() }).unwrap();
                    db.add_media(&sha, "p", m as i64, &MediaKind::Photo, &rel, false).unwrap();
                    drop(db);
                    self.model.media.insert(id, Where::Present);
                }
            }
            Step::Known { m } => {
                let id = Self::id(m);
                if !self.model.media.contains_key(&id) {
                    self.known += 1;
                    let ops: Vec<tl_core::oplog::LoggedOp> = other_device(m).into_iter().enumerate().map(|(i, op)| tl_core::oplog::LoggedOp { seq: self.known * 3 - 2 + i as i64, ..op }).collect();
                    self.lib().db().apply_remote_counted(&ops, |_, _| false).unwrap();
                    self.model.media.insert(id, Where::Wanted);
                }
            }
            Step::PeerPreview { m } => {
                let id = Self::id(m);
                let picture = self.dir.join("sent.jpg");
                std::fs::write(&picture, bytes(m)).unwrap();
                let shown = self.lib().db().media_row(&id).unwrap().is_some();
                let kept = tl_core::previews::store_from_peer(self.lib(), self.lib().epoch(), &id, &picture, 40 + m as u32, 30, 1000).unwrap();
                prop_assert_eq!(kept, self.model.media.get(&id) == Some(&Where::Wanted), "preview of {}", id);
                if kept && !shown { self.model.awaited.insert(id); }
            }
            Step::ReadyElsewhere { m } => {
                self.apply(&Step::Known { m })?;
                self.apply(&Step::PeerPreview { m })?;
                return self.apply(&Step::Confirm { m, dev: 2, stale_epoch: false, stale_inc: false, unseen: false });
            }
            Step::Leave { m } => {
                let id = Self::id(m);
                let t = self.trash(&id);
                let expected = self.model.media.get(&id) == Some(&Where::Wanted) && t.state == LIVE
                    && self.model.enough(&id, t.inc, now) && self.preview_there(&id) && self.sized(&id) && !self.leased(&id);
                let left = offloader::leave_elsewhere_at(self.lib(), &id, now).unwrap();
                prop_assert_eq!(left, expected, "leaving {} elsewhere", id);
                if left { self.model.awaited.remove(&id); self.model.media.insert(id, Where::Offloaded); STATS.left.fetch_add(1, Relaxed); }
                else if self.model.awaited.contains(&id) { STATS.not_left.fetch_add(1, Relaxed); }
            }
            Step::Preview { m } => {
                let id = Self::id(m);
                if self.model.media.get(&id) == Some(&Where::Present) { tl_core::previews::make_photo_preview(self.lib(), &id).unwrap(); }
            }
            Step::Confirm { m, dev, stale_epoch, stale_inc, unseen } => {
                let id = Self::id(m);
                let epoch = if stale_epoch { self.model.epoch.saturating_sub(1) } else { self.model.epoch };
                let inc = self.trash(&id).inc;
                let inc = if stale_inc { inc.saturating_sub(1) } else { inc };
                let seen = if unseen { now - UNSEEN_LIMIT_MS - 60_000 } else { now };
                let db = self.lib().db();
                db.record_copy(&id, DEVICES[dev].0, epoch, inc, now).unwrap();
                db.copy_peer_seen(DEVICES[dev].0, DEVICES[dev].1, seen).unwrap();
                drop(db);
                // (a session's yes comes with the original read again: `Check`)
                tl_core::offloader::note_checked(self.lib(), &id, DEVICES[dev].0, epoch, inc, now);
                self.model.checked.insert((id.clone(), dev), (epoch, inc));
                self.model.yes.insert((id, dev), (epoch, inc));
                let s = self.model.seen.entry(dev).or_insert(0);
                *s = (*s).max(seen);
            }
            Step::Ready { m } => {
                self.apply(&Step::Preview { m })?;
                return self.apply(&Step::Confirm { m, dev: 2, stale_epoch: false, stale_inc: false, unseen: false });
            }
            Step::Lease { m } => { let l = offloader::lease(&Self::id(m)); self.leases.push(l); }
            Step::Unlease => { self.leases.pop(); }
            Step::Offload { m } => {
                let id = Self::id(m);
                let expected = self.may_remove(&id, now);
                let removed = offloader::offload_one_at(self.lib(), &id, now).unwrap();
                prop_assert_eq!(removed, expected, "offload of {}", id);
                if removed { self.model.media.insert(id, Where::Offloaded); STATS.removed.fetch_add(1, Relaxed); }
            }
            Step::OffloadAll => {
                for m in 0..MEDIA { self.apply(&Step::Offload { m })?; }
                return Ok(());
            }
            Step::Crash { m, removed } => {
                let id = Self::id(m);
                // only a removal that would be decided can be interrupted; after the restart no
                // device has read the original again yet: one still here stays
                if self.may_remove(&id, now) {
                    self.lib().db().set_residency(&id, Residency::Marked, now).unwrap();
                    if removed { std::fs::remove_file(self.file(&id)).unwrap(); }
                    self.restart();
                    if removed { self.model.media.insert(id, Where::Offloaded); }
                    STATS.crashes.fetch_add(1, Relaxed);
                }
            }
            Step::Restart => self.restart(),
            Step::Switch { offloading } => {
                let wanted = if offloading { Role::Offloading } else { Role::Full };
                let ok = offloader::switch_role(self.lib(), wanted, 2, false).unwrap();
                prop_assert_eq!(ok, wanted != self.model.role);
                if ok {
                    self.model.role = wanted;
                    self.model.epoch += 1;
                    self.model.yes.clear();
                    self.model.checked.clear();
                    if wanted == Role::Full {
                        for w in self.model.media.values_mut() { if *w == Where::Offloaded { *w = Where::Wanted; } }
                    }
                }
            }
            Step::Bin { m, action } => {
                let id = Self::id(m);
                let Some(&w) = self.model.media.get(&id) else { return Ok(()) };
                let a = [TrashAction::Trash, TrashAction::Restore, TrashAction::Purge][action as usize];
                let before = self.trash(&id);
                let n = self.lib().trash_apply(&[id.clone()], a).unwrap();
                if a == TrashAction::Restore && self.restore_refused(&id, w) {
                    prop_assert_eq!(n, 0, "S11: no restore of an offloaded media");
                }
                if self.trash(&id).state == PURGED && before.state != PURGED { self.model.awaited.remove(&id); self.model.media.insert(id, Where::Purged); }
            }
            Step::BinAndRestore { m } => {
                let id = Self::id(m);
                let Some(&w) = self.model.media.get(&id) else { return Ok(()) };
                if self.trash(&id).state != LIVE { return Ok(()); }
                prop_assert_eq!(self.lib().trash_apply(&[id.clone()], TrashAction::Trash).unwrap(), 1);
                let n = self.lib().trash_apply(&[id.clone()], TrashAction::Restore).unwrap();
                let refused = self.restore_refused(&id, w);
                prop_assert_eq!(n, if refused { 0 } else { 1 }, "S11: restore of {} ({:?})", id, w);
                if w == Where::Offloaded { STATS.refused_restores.fetch_add(1, Relaxed); }
            }
            Step::ReportBad { m } => {
                let id = Self::id(m);
                if self.model.media.contains_key(&id) { self.lib().report_bad(&id).unwrap(); }
                if self.model.media.get(&id) == Some(&Where::Offloaded) { STATS.reports_on_offloaded.fetch_add(1, Relaxed); }
            }
            Step::HandDelete { m } => {
                let id = Self::id(m);
                if self.model.media.get(&id) == Some(&Where::Present) {
                    std::fs::remove_file(self.file(&id)).unwrap();
                    let lib = self.lib();
                    lib.db().note_missing_files(|p| lib.dir.join(p).exists()).unwrap();
                    self.model.media.insert(id, Where::Wanted);
                }
            }
            Step::Fetch { m } => {
                let id = Self::id(m);
                if matches!(self.model.media.get(&id), Some(Where::Offloaded | Where::Wanted)) {
                    let (_, rel) = self.lib().put_blob(&bytes(m), "jpg").unwrap();
                    self.lib().db().blob_arrived(&id, &rel).unwrap();
                    self.model.awaited.remove(&id);
                    self.model.media.insert(id, Where::Present);
                }
            }
        }
        if local_only { prop_assert_eq!(self.ops(), ops_before, "S9: {:?} wrote to the op log", s); }
        self.check()
    }

    fn check(&self) -> Result<(), TestCaseError> {
        let lib = self.lib();
        let mut wanted_model = BTreeSet::new();
        for (id, &w) in &self.model.media {
            let real = lib.db().residency(id).unwrap();
            let expect = match w { Where::Present => Residency::Present, Where::Offloaded => Residency::Offloaded, Where::Wanted => Residency::Wanted, Where::Purged => Residency::Purged };
            prop_assert_eq!(real, Some(expect), "residency of {}", id);
            prop_assert_eq!(self.file(id).exists(), w == Where::Present, "disk of {} ({:?})", id, w);
            if w == Where::Offloaded {
                prop_assert!(self.preview_there(id), "S6: {} offloaded without its preview", id);
                // ('decode', broken at the source, may stay: it is never fetched again)
                let bad = lib.db().bad_reason(id).unwrap();
                prop_assert!(!matches!(bad.as_deref(), Some("missing" | "hash")), "S12: {} offloaded and recorded as {:?}", id, bad);
            }
            prop_assert_eq!(lib.db().is_awaited(id).unwrap(), self.model.awaited.contains(id), "awaited {}", id);
            if w == Where::Wanted { wanted_model.insert(id.clone()); }
        }
        if self.model.role == Role::Full {
            prop_assert!(lib.db().media_in(Residency::Offloaded).unwrap().is_empty() && lib.db().media_in(Residency::Marked).unwrap().is_empty(), "S3");
        }
        let wanted: BTreeSet<String> = lib.db().wanted_blobs(100).unwrap().into_iter().map(|(id, _)| id).collect();
        prop_assert_eq!(wanted, wanted_model, "S12: what sync asks for");
        let missing = lib.db().note_missing_files(|p| lib.dir.join(p).exists()).unwrap();
        prop_assert_eq!(missing, 0, "S12: nothing newly missing");
        Ok(())
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 512, ..ProptestConfig::default() })]
    #[test]
    fn offloading_matches_the_model(offloading in any::<bool>(), steps in proptest::collection::vec(step(), 1..60)) {
        let dir = std::env::temp_dir().join(format!("tl-offload-model-{:016x}", rand::random::<u64>()));
        std::fs::create_dir_all(&dir).unwrap();
        let lib = Library::open(&dir).unwrap();
        let mut w = World { known: 0, dir, lib: Some(lib), leases: vec![], model: Model { role: Role::Full, epoch: 0, yes: BTreeMap::new(), checked: BTreeMap::new(), seen: BTreeMap::new(), media: BTreeMap::new(), awaited: BTreeSet::new() } };
        if offloading { w.apply(&Step::Switch { offloading: true })?; }
        for s in &steps { w.apply(s)?; }
    }
}

/// Runs after the property (test names sort): every interesting case must have come up.
#[test]
fn zz_the_cases_came_up() {
    // the property runs in the same process only when both are selected; alone this says nothing
    if STATS.removed.load(Relaxed) == 0 { return; }
    let s = [STATS.removed.load(Relaxed), STATS.crashes.load(Relaxed), STATS.refused_restores.load(Relaxed), STATS.reports_on_offloaded.load(Relaxed), STATS.left.load(Relaxed), STATS.not_left.load(Relaxed)];
    eprintln!("removed {}, crashes {}, refused restores {}, reports on offloaded media {}, never stored: left elsewhere {}, not allowed {}", s[0], s[1], s[2], s[3], s[4], s[5]);
    assert!(s.iter().all(|&n| n >= 10), "some case came up fewer than 10 times: {s:?}");
}

/// S9: everything optimize storage does on a device (switching roles, confirmations, previews,
/// removals, a crash in the middle of one, fetching back) leaves the op log byte for byte as it
/// was: other devices cannot tell whether a device offloads.
#[test]
fn the_op_log_is_byte_identical_with_and_without_offloading() {
    let dir = std::env::temp_dir().join(format!("tl-offload-s9-{:016x}", rand::random::<u64>()));
    std::fs::create_dir_all(&dir).unwrap();
    let log = |lib: &Library| -> Vec<(String, i64, String)> {
        let db = lib.db();
        let mut st = db.conn().prepare("SELECT device, seq, body FROM op ORDER BY device, seq").unwrap();
        let v = st.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?))).unwrap().map(|r| r.unwrap()).collect();
        v
    };
    let mut lib = Library::open(&dir).unwrap();
    let ids: Vec<String> = (0..MEDIA).map(|m| {
        let (sha, rel) = lib.put_blob(&bytes(m), "jpg").unwrap();
        let db = lib.db();
        db.upsert_post(&PostMeta { id: "p".into(), ..Default::default() }).unwrap();
        db.add_media(&sha, "p", m as i64, &MediaKind::Photo, &rel, false).unwrap();
        sha
    }).collect();
    let before = log(&lib);
    assert!(offloader::switch_role(&lib, Role::Offloading, 0, true).unwrap());
    for id in &ids {
        tl_core::previews::make_photo_preview(&lib, id).unwrap();
        let db = lib.db();
        db.record_copy(id, "server", 1, 0, now_ms()).unwrap();
        db.copy_peer_seen("server", DeviceKind::Server, now_ms()).unwrap();
        drop(db);
        offloader::note_checked(&lib, id, "server", 1, 0, now_ms());
    }
    assert!(offloader::offload_one(&lib, &ids[0]).unwrap());
    lib.db().set_residency(&ids[1], Residency::Marked, now_ms()).unwrap();
    let (_, _, _, rel) = lib.db().media_row(&ids[1]).unwrap().unwrap();
    std::fs::remove_file(lib.dir.join(rel)).unwrap();
    drop(lib);
    lib = Library::open(&dir).unwrap();   // records the interrupted removal
    assert_eq!(lib.db().residency(&ids[1]).unwrap(), Some(Residency::Offloaded));
    let (_, rel) = lib.put_blob(&bytes(0), "jpg").unwrap();
    lib.db().blob_arrived(&ids[0], &rel).unwrap();
    assert!(offloader::switch_role(&lib, Role::Full, 0, false).unwrap());
    assert_eq!(log(&lib), before);
    drop(lib);
    let _ = std::fs::remove_dir_all(&dir);
}
