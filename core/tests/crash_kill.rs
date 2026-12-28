//! Crash consistency: a child process runs a realistic workload on a library on disk (imports
//! that store files, tagging, the recycle bin with permanent deletion, folders, records arriving
//! from another device) and is killed with SIGKILL at a random moment, again and again on the
//! same library. After every kill the library must open and satisfy:
//!  * SQLite's integrity check passes;
//!  * every device's log is contiguous;
//!  * every stored media has its file, with the content its id says;
//!  * no file in blobs/ is left unreferenced (startup sweeps them);
//!  * replaying the library's own logs into an empty store gives the same state: every change
//!    and the record that syncs it were written together, so nothing changed here can be missing
//!    from what other devices receive.
//!
//! A second workload removes originals (optimize storage) and fetches them back, so kills land
//! in the middle of a removal too: after opening, nothing is left marked, an offloaded media has
//! no file and keeps its preview, a full device has nothing offloaded (S10).
mod common;
use common::check;
use std::process::{Command, Stdio};
use std::time::Duration;
use tl_core::library::Library;
use tl_core::model::{MediaKind, Origin, PostMeta};
use tl_core::oplog::VersionVector;
use tl_core::rules::TrashAction;
use tl_core::store::Store;

const CHILD: &str = "TL_CRASH_CHILD_DIR";

/// The workload, run by the child until it is killed.
fn workload(dir: &std::path::Path, seed: u64) {
    let lib = Library::open(dir).unwrap();
    let mut x = seed | 1;
    let mut rnd = move |n: u64| { x ^= x << 13; x ^= x >> 7; x ^= x << 17; x % n };
    // a second device whose records keep arriving
    let peer = Store::open(":memory:").unwrap();
    let mut sent = VersionVector::new();
    let mut i: u64 = 0;
    loop {
        i += 1;
        match rnd(8) {
            0 | 1 => {
                // an import: the file, then the post and its media in one transaction (as downloads do)
                let mut bytes = vec![0xFF, 0xD8, 0xFF, 0xE0];
                bytes.extend_from_slice(format!("{seed}-{i}-{}", rnd(1 << 30)).as_bytes());
                let (sha, rel) = lib.put_blob(&bytes, "jpg").unwrap();
                let db = lib.db();
                let tx = db.conn().unchecked_transaction().unwrap();
                let post = format!("p{}", rnd(20));
                db.upsert_post(&PostMeta { id: post.clone(), text: Some(format!("正文{i}")), ..Default::default() }).unwrap();
                db.add_media(&sha, &post, rnd(4) as i64, &MediaKind::Photo, &rel, false).unwrap();
                tx.commit().unwrap();
            }
            2 => {
                let ids = media_ids(&lib);
                if let Some(id) = pick(&ids, rnd(1000)) { lib.tag(&id, &format!("l{}", rnd(5)), if rnd(2) == 0 { Origin::USER } else { Origin::AI }).unwrap(); }
            }
            3 => {
                let ids = media_ids(&lib);
                if let Some(id) = pick(&ids, rnd(1000)) { lib.db().untag_media(&id, &format!("l{}", rnd(5))).unwrap(); }
            }
            4 => {
                let ids = media_ids(&lib);
                if let Some(id) = pick(&ids, rnd(1000)) {
                    let a = [TrashAction::Trash, TrashAction::Restore, TrashAction::Purge][rnd(3) as usize];
                    lib.trash_apply(&[id], a).unwrap();
                }
            }
            5 => {
                let ids = media_ids(&lib);
                if let Some(id) = pick(&ids, rnd(1000)) { lib.db().add_to_folder(&format!("夹{}", rnd(3)), &[id]).unwrap(); }
            }
            _ => {
                // the other device edits, and its new records arrive here
                peer.upsert_post(&PostMeta { id: format!("q{}", rnd(10)), author_name: Some(format!("作者{}", rnd(5))), ..Default::default() }).unwrap();
                peer.tag_media(&format!("{:064x}", rnd(6)), &format!("l{}", rnd(5)), Origin::USER).unwrap();
                let ops = peer.ops_since(&sent, 1000).unwrap();
                for o in &ops { sent.insert(o.device.clone(), o.seq); }
                let d = dir.to_path_buf();
                lib.db().apply_remote_counted(&ops, |id, ext| d.join(tl_core::oplog::blob_rel(id, ext)).exists()).unwrap();
            }
        }
    }
}

fn media_ids(lib: &Library) -> Vec<String> {
    let db = lib.db();
    let mut st = db.conn().prepare("SELECT id FROM media ORDER BY id").unwrap();
    let v = st.query_map([], |r| r.get(0)).unwrap().map(|r| r.unwrap()).collect();
    v
}
fn pick(v: &[String], r: u64) -> Option<String> { if v.is_empty() { None } else { Some(v[r as usize % v.len()].clone()) } }

#[test]
fn killed_at_any_moment_the_library_stays_consistent() {
    if let Ok(d) = std::env::var(CHILD) {
        let seed: u64 = std::env::var("TL_CRASH_SEED").unwrap().parse().unwrap();
        workload(std::path::Path::new(&d), seed);
        return;
    }
    let rounds: usize = std::env::var("TL_CRASH_ROUNDS").ok().and_then(|v| v.parse().ok()).unwrap_or(40);
    let dir = std::env::temp_dir().join(format!("tl-crash-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let exe = std::env::current_exe().unwrap();
    let mut x: u64 = 0x9E3779B97F4A7C15;
    for round in 0..rounds {
        x ^= x << 13; x ^= x >> 7; x ^= x << 17;
        let mut child = Command::new(&exe)
            .args(["killed_at_any_moment_the_library_stays_consistent", "--exact", "--nocapture", "--test-threads=1"])
            .env(CHILD, &dir).env("TL_CRASH_SEED", (x % 1_000_000).to_string())
            .stdout(Stdio::null()).stderr(Stdio::null()).spawn().unwrap();
        // let it open the library (and migrate / sweep) and then work for a random while
        std::thread::sleep(Duration::from_millis(30 + x % 400));
        child.kill().unwrap();   // SIGKILL
        child.wait().unwrap();
        check(&dir, round);
    }
    let lib = Library::open(&dir).unwrap();
    let n: i64 = lib.db().conn().query_row("SELECT count(*) FROM op", [], |r| r.get(0)).unwrap();
    eprintln!("{rounds} kills, {n} records survived and replay identically");
    assert!(n > 0, "the workload ran");
    drop(lib);
    let _ = std::fs::remove_dir_all(&dir);
}

const OFFLOAD_CHILD: &str = "TL_CRASH_OFFLOAD_CHILD_DIR";

/// A small picture that decodes (previews are made from it), one of 24.
fn picture(k: u64) -> Vec<u8> {
    let img = image::RgbImage::from_fn(24 + k as u32, 16, |x, y| image::Rgb([(x as u8).wrapping_mul(k as u8 + 1), y as u8, k as u8]));
    let mut out = std::io::Cursor::new(Vec::new());
    image::codecs::jpeg::JpegEncoder::new_with_quality(&mut out, 90).encode_image(&img).unwrap();
    out.into_inner()
}

fn offload_workload(dir: &std::path::Path, seed: u64) {
    use tl_core::offload::{DeviceKind, Residency, Role};
    use tl_core::offloader;
    let lib = Library::open(dir).unwrap();
    let mut x = seed | 1;
    let mut rnd = move |n: u64| { x ^= x << 13; x ^= x >> 7; x ^= x << 17; x % n };
    let now = || std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis() as u64;
    let id_of = |k: u64| { use sha2::Digest; hex::encode(sha2::Sha256::digest(picture(k))) };
    loop {
        let k = rnd(24);
        let id = id_of(k);
        match rnd(10) {
            0 | 1 => {
                if lib.db().residency(&id).unwrap().is_none() {
                    let (sha, rel) = lib.put_blob(&picture(k), "jpg").unwrap();
                    let db = lib.db();
                    let tx = db.conn().unchecked_transaction().unwrap();
                    db.upsert_post(&PostMeta { id: format!("p{}", k % 5), ..Default::default() }).unwrap();
                    db.add_media(&sha, &format!("p{}", k % 5), k as i64, &MediaKind::Photo, &rel, false).unwrap();
                    tx.commit().unwrap();
                }
            }
            2 | 3 => {
                // ready to go: a preview and a fresh "yes" from the server
                if lib.db().residency(&id).unwrap() == Some(Residency::Present) {
                    tl_core::previews::make_photo_preview(&lib, &id).unwrap();
                    let db = lib.db();
                    let (_, epoch) = db.offload_role().unwrap();
                    let inc = db.trash_reg(&id).unwrap().inc;
                    db.record_copy(&id, "server", epoch, inc, now()).unwrap();
                    db.copy_peer_seen("server", DeviceKind::Server, now()).unwrap();
                    drop(db);
                    if rnd(2) == 0 { offloader::switch_role(&lib, Role::Offloading, 0, true).unwrap(); }
                }
            }
            // the space policy's pass: every media in turn
            4 | 5 => { for k in 0..24 { offloader::offload_one(&lib, &id_of(k)).unwrap(); } }
            6 => {
                // an offloaded or wanted original fetched back from another device
                if matches!(lib.db().residency(&id).unwrap(), Some(Residency::Offloaded | Residency::Wanted)) {
                    let (_, rel) = lib.put_blob(&picture(k), "jpg").unwrap();
                    lib.db().blob_arrived(&id, &rel).unwrap();
                }
            }
            7 => {
                let a = [TrashAction::Trash, TrashAction::Restore, TrashAction::Purge][rnd(3) as usize];
                if lib.db().residency(&id).unwrap().is_some() { lib.trash_apply(&[id], a).unwrap(); }
            }
            8 => {
                let role = if rnd(4) == 0 { Role::Full } else { Role::Offloading };
                offloader::switch_role(&lib, role, 0, true).unwrap();
            }
            _ => { let _lease = offloader::lease(&id); offloader::offload_one(&lib, &id).unwrap(); }
        }
    }
}

#[test]
fn killed_while_offloading_the_library_stays_consistent() {
    if let Ok(d) = std::env::var(OFFLOAD_CHILD) {
        let seed: u64 = std::env::var("TL_CRASH_SEED").unwrap().parse().unwrap();
        offload_workload(std::path::Path::new(&d), seed);
        return;
    }
    let rounds: usize = std::env::var("TL_CRASH_ROUNDS").ok().and_then(|v| v.parse().ok()).unwrap_or(40);
    let dir = std::env::temp_dir().join(format!("tl-crash-offload-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let exe = std::env::current_exe().unwrap();
    let mut x: u64 = 0xD1B54A32D192ED03;
    let (mut offloaded_seen, mut previews_seen) = (0, 0);
    for round in 0..rounds {
        x ^= x << 13; x ^= x >> 7; x ^= x << 17;
        let mut child = Command::new(&exe)
            .args(["killed_while_offloading_the_library_stays_consistent", "--exact", "--nocapture", "--test-threads=1"])
            .env(OFFLOAD_CHILD, &dir).env("TL_CRASH_SEED", (x % 1_000_000).to_string())
            .stdout(Stdio::null()).stderr(Stdio::null()).spawn().unwrap();
        std::thread::sleep(Duration::from_millis(30 + x % 400));
        child.kill().unwrap();
        child.wait().unwrap();
        check(&dir, round);
        let lib = Library::open(&dir).unwrap();
        offloaded_seen += lib.db().media_in(tl_core::offload::Residency::Offloaded).unwrap().len();
        previews_seen += std::fs::read_dir(dir.join(tl_core::previews::DIR)).map_or(0, |d| d.count());
    }
    eprintln!("{rounds} kills while offloading; offloaded media seen after them: {offloaded_seen}");
    assert!(offloaded_seen > 0 && previews_seen > 0, "the workload removed originals");
    let _ = std::fs::remove_dir_all(&dir);
}
