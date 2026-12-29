//! Deterministic simulation of sync sessions. Three libraries on disk (with real files) edit
//! concurrently and sync over in-memory pipes on a single-threaded runtime; a fault wrapper cuts
//! a session after a chosen number of bytes in either direction (a dropped Wi-Fi, a peer that
//! quits). Every run is fixed by its inputs, so a failure replays exactly (proptest shrinks it).
//! After every session both libraries must pass the consistency checks; at the end, sessions
//! without faults must bring all three to the same state, every live media file included.
//!
//! Optimize storage takes part (plan C5): library 2 is the account's server (in half the runs; in
//! the others three apps, where two confirmations are needed), any library may
//! switch roles (at the same time as others, too) and remove originals it has confirmations for;
//! the confirmations travel in the sessions (`Have`), which faults cut like everything else. After
//! every step, a media live by the recycle-bin registers of all three merged has its original on
//! at least one of them (S1).
//!
//! A library that removes originals has a limit on what it stores, set by the steps. No session
//! may bring it above that limit (or above what it already had), measured after every file that
//! arrives. Any library may speak like an older version, which knows no previews.
mod common;
use common::{check, synced_state};
use proptest::prelude::*;
use std::pin::Pin;
use std::sync::Arc;
use std::task::{Context, Poll};
use tl_core::library::Library;
use tl_core::model::{MediaKind, Origin, PostMeta};
use tl_core::rules::TrashAction;
use tl_core::offload_policy::{set_policy, stored_bytes, Policy};
use tl_core::sync::SyncNode;
use tokio::io::{AsyncRead, AsyncWrite, DuplexStream, ReadBuf};

/// A pipe end that fails after `budget` bytes written (None = never).
struct Faulty { inner: DuplexStream, budget: Option<usize> }
impl AsyncRead for Faulty {
    fn poll_read(mut self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &mut ReadBuf<'_>) -> Poll<std::io::Result<()>> { Pin::new(&mut self.inner).poll_read(cx, buf) }
}
impl AsyncWrite for Faulty {
    fn poll_write(mut self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &[u8]) -> Poll<std::io::Result<usize>> {
        let n = match self.budget { Some(0) => return Poll::Ready(Err(std::io::Error::new(std::io::ErrorKind::BrokenPipe, "simulated disconnect"))), Some(b) => buf.len().min(b), None => buf.len() };
        match Pin::new(&mut self.inner).poll_write(cx, &buf[..n]) {
            Poll::Ready(Ok(w)) => { if let Some(b) = self.budget.as_mut() { *b -= w; } Poll::Ready(Ok(w)) }
            o => o,
        }
    }
    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> { Pin::new(&mut self.inner).poll_flush(cx) }
    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> { Pin::new(&mut self.inner).poll_shutdown(cx) }
}

#[derive(Debug, Clone)]
enum Step {
    Import { n: usize, salt: u16, post: u8 },
    Tag { n: usize, pick: u8, label: u8, ai: bool },
    Untag { n: usize, pick: u8, label: u8 },
    Bin { n: usize, pick: u8, action: u8 },
    /// Switch role (the "enough other full devices" check is the app's: not applied here).
    Switch { n: usize, offloading: bool },
    /// Remove every original the rules allow (a stand-in preview is made first: these files do
    /// not decode).
    Offload { n: usize },
    /// How many bytes of originals a library that removes them may store.
    Limit { n: usize, bytes: u32 },
    /// The space policy's pass, as the app runs it after sessions.
    Pass { n: usize },
    /// What it takes for an original to be left where it is, in one step (`expand`): the other two
    /// keep everything, one gets a new photo, and `n` has a small limit and learns of it.
    Newcomer { n: usize, salt: u16, bytes: u32 },
    /// Speaks like a version without previews, or no longer.
    Older { n: usize, older: bool },
    /// A session from `a` to `b`; `cut` = (side, bytes): that side's writes fail after so many bytes.
    Session { a: usize, b: usize, cut: Option<(bool, u32)> },
}

fn step() -> impl Strategy<Value = Step> {
    prop_oneof![
        3 => (0..3usize, any::<u16>(), 0..6u8).prop_map(|(n, salt, post)| Step::Import { n, salt, post }),
        2 => (0..3usize, any::<u8>(), 0..4u8, any::<bool>()).prop_map(|(n, pick, label, ai)| Step::Tag { n, pick, label, ai }),
        1 => (0..3usize, any::<u8>(), 0..4u8).prop_map(|(n, pick, label)| Step::Untag { n, pick, label }),
        2 => (0..3usize, any::<u8>(), 0..3u8).prop_map(|(n, pick, action)| Step::Bin { n, pick, action }),
        // apps switch more often than the server (whose confirmations count alone)
        2 => (prop_oneof![3 => 0..2usize, 1 => Just(2usize)], prop::bool::weighted(0.75)).prop_map(|(n, offloading)| Step::Switch { n, offloading }),
        3 => (0..3usize).prop_map(|n| Step::Offload { n }),
        2 => (0..3usize, 0..150_000u32).prop_map(|(n, bytes)| Step::Limit { n, bytes }),
        2 => (0..3usize).prop_map(|n| Step::Pass { n }),
        2 => (0..2usize, any::<u16>(), 0..3_000u32).prop_map(|(n, salt, bytes)| Step::Newcomer { n, salt, bytes }),
        1 => (0..3usize, any::<bool>()).prop_map(|(n, older)| Step::Older { n, older }),
        6 => (0..3usize, 0..3usize, proptest::option::of((any::<bool>(), prop_oneof![3 => 0u32..3_000, 1 => 0u32..60_000]))).prop_map(|(a, b, cut)| Step::Session { a, b, cut }),
    ]
}

fn media(lib: &Library, pick: u8) -> Option<String> {
    let db = lib.db();
    let mut st = db.conn().prepare("SELECT id FROM media ORDER BY id").unwrap();
    let v: Vec<String> = st.query_map([], |r| r.get(0)).unwrap().map(|r| r.unwrap()).collect();
    if v.is_empty() { None } else { Some(v[pick as usize % v.len()].clone()) }
}

async fn session(nodes: &[Arc<SyncNode>], a: usize, b: usize, cut: Option<(bool, u32)>) {
    let (x, y) = tokio::io::duplex(16 << 10);
    let budget = |side: bool| cut.and_then(|(s, n)| (s == side).then_some(n as usize));
    let (wa, wb) = (Faulty { inner: x, budget: budget(true) }, Faulty { inner: y, budget: budget(false) });
    let (na, nb) = (nodes[a].clone(), nodes[b].clone());
    // either side may end with an error when cut; the other then sees a closed pipe
    let r = tokio::time::timeout(std::time::Duration::from_secs(60), async move {
        tokio::join!(na.simulated_session(wa, true), nb.simulated_session(wb, false))
    }).await;
    // how often the fault really cut a session short (reported at the end)
    let cut_short = !matches!(r, Ok((Ok(()), Ok(()))));
    if cut.is_some() { STATS[0].fetch_add(1, std::sync::atomic::Ordering::Relaxed); if cut_short { STATS[1].fetch_add(1, std::sync::atomic::Ordering::Relaxed); } }
}

fn expand(steps: &[Step]) -> Vec<Step> {
    steps.iter().flat_map(|s| match s {
        Step::Newcomer { n, salt, bytes } => {
            let (n, x, y) = (*n, 1 - *n, 2);
            let session = |a, b| Step::Session { a, b, cut: None };
            vec![Step::Switch { n: x, offloading: false }, Step::Switch { n: y, offloading: false }, Step::Import { n: y, salt: *salt, post: 0 }, session(x, y),
                Step::Switch { n, offloading: true }, Step::Limit { n, bytes: *bytes }, session(n, x), session(y, n), session(n, x), Step::Pass { n }]
        }
        s => vec![s.clone()],
    }).collect()
}

fn run(steps: &[Step], server: bool) -> Result<(), TestCaseError> {
    let base = std::env::temp_dir().join(format!("tl-sim-{}-{}", std::process::id(), next_id()));
    let _ = std::fs::remove_dir_all(&base);
    let dirs: Vec<std::path::PathBuf> = (0..3).map(|i| base.join(format!("lib{i}"))).collect();
    let libs: Vec<Arc<Library>> = dirs.iter().map(|d| Arc::new(Library::open(d).unwrap())).collect();
    let nodes: Vec<Arc<SyncNode>> = libs.iter().map(|l| SyncNode::new(l.clone())).collect();
    for l in &libs { set_policy(l, Policy::Target { bytes: u64::MAX }).unwrap(); }
    if server { nodes[2].set_kind(tl_core::offload::DeviceKind::Server); }
    let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
    for (i, st) in expand(steps).iter().enumerate() {
        match st {
            Step::Newcomer { .. } => unreachable!("expanded"),
            Step::Import { n, salt, post } => {
                // half of them are pictures (with something after the end), the others do not decode
                let mut bytes = if salt % 2 == 0 { picture(*salt) } else { vec![0xFF, 0xD8, 0xFF, 0xE0] };
                bytes.extend_from_slice(format!("file {salt}").as_bytes());
                bytes.resize(bytes.len().max(1000 + (*salt as usize % 50_000)), (*salt % 251) as u8);
                let lib = &libs[*n];
                let (sha, rel) = lib.put_blob(&bytes, "jpg").unwrap();
                let db = lib.db();
                let tx = db.conn().unchecked_transaction().unwrap();
                db.upsert_post(&PostMeta { id: format!("p{post}"), text: Some(format!("正文{post}")), ..Default::default() }).unwrap();
                db.add_media(&sha, &format!("p{post}"), (*salt % 3) as i64, &MediaKind::Photo, &rel, false).unwrap();
                tx.commit().unwrap();
            }
            Step::Tag { n, pick, label, ai } => if let Some(m) = media(&libs[*n], *pick) { libs[*n].tag(&m, &format!("l{label}"), if *ai { Origin::AI } else { Origin::USER }).unwrap(); },
            Step::Untag { n, pick, label } => if let Some(m) = media(&libs[*n], *pick) { libs[*n].db().untag_media(&m, &format!("l{label}")).unwrap(); },
            Step::Bin { n, pick, action } => if let Some(m) = media(&libs[*n], *pick) {
                libs[*n].trash_apply(&[m], [TrashAction::Trash, TrashAction::Restore, TrashAction::Purge][*action as usize]).unwrap();
            },
            Step::Switch { n, offloading } => {
                let role = if *offloading { tl_core::offload::Role::Offloading } else { tl_core::offload::Role::Full };
                tl_core::offloader::switch_role(&libs[*n], role, 0, true).unwrap();
            }
            Step::Offload { n } => {
                let lib = &libs[*n];
                let ids: Vec<String> = { let db = lib.db(); let mut st = db.conn().prepare("SELECT id FROM media ORDER BY id").unwrap(); let v = st.query_map([], |r| r.get(0)).unwrap().map(|r| r.unwrap()).collect(); v };
                for id in ids {
                    let rel = tl_core::previews::preview_rel(&id, tl_core::previews::Kind::Display).unwrap();
                    let p = lib.dir.join(&rel);
                    std::fs::create_dir_all(p.parent().unwrap()).unwrap();
                    std::fs::write(&p, b"stand-in preview").unwrap();
                    { let db = lib.db(); db.set_preview(&id, "display", 8, &rel).unwrap(); db.set_media_sizes(&[(&id, 8, 8)]).unwrap(); }
                    if tl_core::offloader::offload_one(lib, &id).unwrap() { STATS[2].fetch_add(1, std::sync::atomic::Ordering::Relaxed); }
                }
            }
            Step::Limit { n, bytes } => set_policy(&libs[*n], Policy::Target { bytes: *bytes as u64 }).unwrap(),
            Step::Pass { n } => {
                let away = |l: &Library| l.db().media_in(tl_core::offload::Residency::Offloaded).unwrap().len();
                let before = away(&libs[*n]);
                let r = tl_core::offload_policy::run_pass_at(&libs[*n], tl_core::store::now_ms()).unwrap();
                STATS[3].fetch_add(away(&libs[*n]) - before - r.removed as usize, std::sync::atomic::Ordering::Relaxed);
            }
            Step::Older { n, older } => nodes[*n].speak_as_older(*older),
            Step::Session { a, b, cut } => {
                if a == b { continue; }
                let before: Vec<u64> = libs.iter().map(|l| stored_bytes(l).unwrap()).collect();
                for n in &nodes { n.measure_stored(); }
                rt.block_on(session(&nodes, *a, *b, *cut));
                for n in [*a, *b] { prop_assert!(within_limit(&libs[n], &nodes[n], before[n]), "step {i} {st:?}: library {n} went over its limit"); }
                for n in [*a, *b] {
                    let r = std::panic::catch_unwind(|| check(&dirs[n], i));
                    prop_assert!(r.is_ok(), "step {i} {st:?}: library {n} inconsistent after the session");
                }
            }
        }
        let lost = no_last_copy_lost(&libs);
        prop_assert!(lost.is_none(), "step {i} {st:?}: S1: live media {:?} has no original anywhere", lost);
    }
    // with their limits as they are, first
    for _ in 0..2 { for a in 0..3 { for b in 0..3 { if a != b {
        let before: Vec<u64> = libs.iter().map(|l| stored_bytes(l).unwrap()).collect();
        for n in &nodes { n.measure_stored(); }
        rt.block_on(session(&nodes, a, b, None));
        for n in [a, b] { prop_assert!(within_limit(&libs[n], &nodes[n], before[n]), "at the end: library {n} went over its limit"); }
    } } } }
    let lost = no_last_copy_lost(&libs);
    prop_assert!(lost.is_none(), "at the end: S1: live media {:?} has no original anywhere", lost);
    for (n, d) in dirs.iter().enumerate() {
        let r = std::panic::catch_unwind(|| check(d, 9_000 + n));
        prop_assert!(r.is_ok(), "library {n} inconsistent with its limit");
        STATS[4].fetch_add(libs[n].db().awaited_with_preview().unwrap().len(), std::sync::atomic::Ordering::Relaxed);
    }
    // without faults and with room, everyone converges (files included)
    for l in &libs { set_policy(l, Policy::Target { bytes: u64::MAX }).unwrap(); }
    for _ in 0..4 { for a in 0..3 { for b in 0..3 { if a != b { rt.block_on(session(&nodes, a, b, None)); } } } }
    for (n, d) in dirs.iter().enumerate() {
        let r = std::panic::catch_unwind(|| check(d, 10_000 + n));
        prop_assert!(r.is_ok(), "library {n} inconsistent at the end");
    }
    let states: Vec<Vec<String>> = libs.iter().map(|l| synced_state(&l.db())).collect();
    for n in 1..3 { prop_assert_eq!(&states[n], &states[0], "library {} differs from library 0 after fault-free sessions", n); }
    let files = |l: &Library| -> Vec<String> {
        let db = l.db();
        let mut st = db.conn().prepare("SELECT m.id FROM media m WHERE NOT EXISTS(SELECT 1 FROM trash x WHERE x.media_id=m.id AND x.state!=0) ORDER BY 1").unwrap();
        let v = st.query_map([], |r| r.get(0)).unwrap().map(|r| r.unwrap()).collect(); v
    };
    let live0 = files(&libs[0]);
    for n in 1..3 { prop_assert_eq!(&files(&libs[n]), &live0, "live media (with files) of library {}", n); }
    drop(nodes); drop(libs);
    let _ = std::fs::remove_dir_all(&base);
    Ok(())
}

/// Whether a library that removes originals kept to its limit during a session that began with
/// `before` bytes of originals there.
fn within_limit(lib: &Library, node: &SyncNode, before: u64) -> bool {
    let most = node.measure_stored();
    if lib.db().offload_role().unwrap().0 == tl_core::offload::Role::Full { return true; }
    let Policy::Target { bytes } = tl_core::offload_policy::policy(lib).unwrap() else { unreachable!("every library has a target") };
    if most > bytes.max(before) { eprintln!("limit {bytes}, before {before}, most {most}"); }
    most <= bytes.max(before)
}

/// A small photo.
fn picture(salt: u16) -> Vec<u8> {
    let img = image::RgbImage::from_fn(24, 16, |x, y| image::Rgb([x as u8 * 9, y as u8 * 9, salt as u8]));
    let mut out = std::io::Cursor::new(Vec::new());
    image::codecs::jpeg::JpegEncoder::new_with_quality(&mut out, 80).encode_image(&img).unwrap();
    out.into_inner()
}

/// S1 across the three libraries: a media whose merged recycle-bin register says live has its
/// file on at least one of them. Returns one that has not.
fn no_last_copy_lost(libs: &[Arc<Library>]) -> Option<String> {
    let mut ids = std::collections::BTreeSet::new();
    for l in libs {
        let db = l.db();
        let mut st = db.conn().prepare("SELECT id FROM media UNION SELECT media_id FROM want_blob").unwrap();
        ids.extend(st.query_map([], |r| r.get::<_, String>(0)).unwrap().map(|r| r.unwrap()));
    }
    ids.into_iter().find(|id| {
        let merged = libs.iter().fold(tl_core::rules::TrashReg::default(), |a, l| tl_core::rules::merge_trash(a, l.db().trash_reg(id).unwrap()));
        merged.state != tl_core::rules::PURGED && !libs.iter().any(|l| l.dir.join(tl_core::oplog::blob_rel(id, "jpg")).exists())
    })
}

static STATS: [std::sync::atomic::AtomicUsize; 5] = [std::sync::atomic::AtomicUsize::new(0), std::sync::atomic::AtomicUsize::new(0), std::sync::atomic::AtomicUsize::new(0), std::sync::atomic::AtomicUsize::new(0), std::sync::atomic::AtomicUsize::new(0)];

fn next_id() -> u64 { use std::sync::atomic::{AtomicU64, Ordering}; static N: AtomicU64 = AtomicU64::new(0); N.fetch_add(1, Ordering::Relaxed) }

proptest! {
    #![proptest_config(ProptestConfig { cases: 64, max_shrink_iters: 300, ..ProptestConfig::default() })]

    #[test]
    fn sessions_with_faults_keep_libraries_consistent_and_converging(server in any::<bool>(), steps in proptest::collection::vec(step(), 1..40)) {
        run(&steps, server)?;
    }
}

/// Runs after the property (alphabetical order is not guaranteed, so it only reports).
#[test]
fn zz_report_how_often_faults_cut_sessions() {
    let (faulty, cut) = (STATS[0].load(std::sync::atomic::Ordering::Relaxed), STATS[1].load(std::sync::atomic::Ordering::Relaxed));
    eprintln!("sessions with a fault: {faulty}, of which ended early: {cut}; originals removed: {}, never stored and left elsewhere: {}, still waiting behind a preview at the end: {}", STATS[2].load(std::sync::atomic::Ordering::Relaxed), STATS[3].load(std::sync::atomic::Ordering::Relaxed), STATS[4].load(std::sync::atomic::Ordering::Relaxed));
}
