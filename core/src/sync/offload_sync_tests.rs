//! Optimize storage over the wire (plan C5): confirmations by `Have`, an original fetched back on
//! demand, and peers that are old, lie or send a wrong file.
use super::*;
use crate::model::{MediaKind, PostMeta};
use crate::offload::{DeviceKind, Residency, Role};

fn lib(name: &str) -> Arc<Library> {
    let d = std::env::temp_dir().join(format!("tl-offsync-{name}-{:016x}", rand::random::<u64>()));
    Arc::new(Library::open(&d).unwrap())
}
fn photo(lib: &Library, seed: u8) -> String {
    let img = image::RgbImage::from_fn(48, 32, |x, y| image::Rgb([x as u8 ^ seed, y as u8, seed]));
    let mut out = std::io::Cursor::new(Vec::new());
    image::codecs::jpeg::JpegEncoder::new_with_quality(&mut out, 90).encode_image(&img).unwrap();
    let (id, rel) = lib.put_blob(&out.into_inner(), "jpg").unwrap();
    let db = lib.db();
    db.upsert_post(&PostMeta { id: format!("p{seed}"), ..Default::default() }).unwrap();
    db.add_media(&id, &format!("p{seed}"), 0, &MediaKind::Photo, &rel, false).unwrap();
    id
}
fn file(lib: &Library, id: &str) -> std::path::PathBuf { lib.dir.join(blob_rel(id, "jpg")) }
/// Notes that every device that confirmed `id` read it again just now (what a session's `Check`
/// brings when the policy wants room; a test that removes by hand puts it in place).
fn checked(lib: &Library, id: &str) {
    let (_, epoch) = lib.db().offload_role().unwrap();
    let copies = lib.db().copies(id).unwrap();
    for c in copies { crate::offloader::note_checked(lib, id, &c.device, epoch, c.confirmation.incarnation, now_ms()); }
}

#[tokio::test(flavor = "multi_thread")]
async fn a_server_confirms_and_the_original_comes_back_on_demand() {
    let (la, lb) = (lib("a"), lib("b"));
    let (a, b) = (SyncNode::new(la.clone()), SyncNode::new(lb.clone()));
    a.set_kind(DeviceKind::Server);
    let acct = Account::generate();
    let pa = a.start(Some(acct.clone()), "Server".into()).await.unwrap();
    b.start(Some(acct), "Phone".into()).await.unwrap();
    let id = photo(&la, 1);
    b.sync_with("127.0.0.1", pa).await.unwrap();
    assert!(file(&lb, &id).exists(), "the phone received the original");
    // the phone learned what the server is
    assert_eq!(lb.db().full_peers(now_ms()).unwrap(), (0, true));
    assert!(crate::offloader::switch_role_now(&lb, Role::Offloading).unwrap(), "a full server in the account: allowed");
    // nothing to free: the pass after each session leaves the removal to this test
    crate::offload_policy::set_policy(&lb, crate::offload_policy::Policy::Target { bytes: u64::MAX }).unwrap();
    crate::previews::make_photo_preview(&lb, &id).unwrap();
    assert!(!crate::offloader::offload_one(&lb, &id).unwrap(), "not confirmed yet");
    b.sync_with("127.0.0.1", pa).await.unwrap();
    let copies = lb.db().copies(&id).unwrap();
    assert_eq!(copies.len(), 1, "the server said yes");
    assert_eq!((copies[0].kind, copies[0].confirmation.asked_in_epoch), (DeviceKind::Server, 1));
    assert!(!crate::offloader::offload_one(&lb, &id).unwrap(), "confirmed, not read again just now");
    checked(&lb, &id);
    assert!(crate::offloader::offload_one(&lb, &id).unwrap());
    assert!(!file(&lb, &id).exists());
    // the server knows the phone no longer keeps everything; the phone never confirms
    assert_eq!(la.db().full_peers(now_ms()).unwrap(), (0, false));
    assert!(la.db().copies(&id).unwrap().is_empty(), "a full server asks nothing");
    // background sync does not fetch it again
    b.sync_with("127.0.0.1", pa).await.unwrap();
    assert!(!file(&lb, &id).exists() && lb.db().residency(&id).unwrap() == Some(Residency::Offloaded));
    // on demand: from a peer that lacks it (the phone itself has no original), then the server
    let progress = FetchProgress::default();
    let pb = b.status().port.unwrap();
    assert!(a.fetch_original(&id, &[], &progress).await.unwrap(), "already here: nothing to fetch");
    assert!(b.fetch_original(&id, &[("127.0.0.1".into(), pb), ("127.0.0.1".into(), pa)], &progress).await.unwrap());
    assert_eq!(progress.done.load(Ordering::SeqCst), progress.size.load(Ordering::SeqCst));
    assert!(file(&lb, &id).exists() && lb.db().residency(&id).unwrap() == Some(Residency::Present));
}

#[tokio::test(flavor = "multi_thread")]
async fn an_offloading_device_serves_no_original_and_a_wrong_file_is_refused() {
    let (la, lb) = (lib("a2"), lib("b2"));
    let (a, b) = (SyncNode::new(la.clone()), SyncNode::new(lb.clone()));
    let acct = Account::generate();
    let pa = a.start(Some(acct.clone()), "A".into()).await.unwrap();
    let pb = b.start(Some(acct), "B".into()).await.unwrap();
    let id = photo(&la, 2);
    b.sync_with("127.0.0.1", pa).await.unwrap();
    // b offloads (its confirmations are put in place directly)
    crate::offloader::switch_role(&lb, Role::Offloading, 0, true).unwrap();
    crate::offload_policy::set_policy(&lb, crate::offload_policy::Policy::Target { bytes: u64::MAX }).unwrap();
    crate::previews::make_photo_preview(&lb, &id).unwrap();
    { let db = lb.db(); db.record_copy(&id, "srv", 1, 0, now_ms()).unwrap(); db.copy_peer_seen("srv", DeviceKind::Server, now_ms()).unwrap(); }
    checked(&lb, &id);
    assert!(crate::offloader::offload_one(&lb, &id).unwrap());
    // a's original is damaged on disk (unknown to a): b refuses what a sends
    std::fs::write(file(&la, &id), b"\xFF\xD8\xFF\xE0 not the original").unwrap();
    let progress = FetchProgress::default();
    assert!(!b.fetch_original(&id, &[("127.0.0.1".into(), pa)], &progress).await.unwrap(), "hash mismatch: refused");
    assert_eq!(lb.db().residency(&id).unwrap(), Some(Residency::Offloaded));
    // a lost its copy and asks b: b has no original to give
    std::fs::remove_file(file(&la, &id)).unwrap();
    la.db().note_missing_files(|p| la.dir.join(p).exists()).unwrap();
    assert!(!a.fetch_original(&id, &[("127.0.0.1".into(), pb)], &progress).await.unwrap());
    // cancelled before it starts
    progress.cancel.store(true, Ordering::SeqCst);
    assert!(b.fetch_original(&id, &[("127.0.0.1".into(), pa)], &progress).await.is_err());
}

/// After a session the space policy runs by itself: the server's confirmation arrives and the
/// original goes, with no call from the app.
#[tokio::test(flavor = "multi_thread")]
async fn the_space_policy_runs_after_a_session() {
    let (la, lb) = (lib("auto-a"), lib("auto-b"));
    let (a, b) = (SyncNode::new(la.clone()), SyncNode::new(lb.clone()));
    a.set_kind(DeviceKind::Server);
    let acct = Account::generate();
    let pa = a.start(Some(acct.clone()), "Server".into()).await.unwrap();
    b.start(Some(acct), "Phone".into()).await.unwrap();
    let id = photo(&la, 5);
    b.sync_with("127.0.0.1", pa).await.unwrap();
    assert!(crate::offloader::switch_role_now(&lb, Role::Offloading).unwrap());
    crate::offload_policy::set_policy(&lb, crate::offload_policy::Policy::Target { bytes: 0 }).unwrap();
    // this session brings the confirmation; the pass after it makes the preview and removes
    b.sync_with("127.0.0.1", pa).await.unwrap();
    assert_eq!(lb.db().residency(&id).unwrap(), Some(Residency::Offloaded));
    assert!(!file(&lb, &id).exists());
    // the server keeps everything: no pass there
    assert_eq!(la.db().residency(&id).unwrap(), Some(Residency::Present));
}

/// A device that removes originals joins an account with a large library: what it stores while
/// the library arrives stays near its limit, not the whole library first and the removal after.
#[tokio::test(flavor = "multi_thread")]
async fn a_joining_device_that_removes_originals_never_stores_the_whole_library() {
    const PHOTOS: usize = 60;
    const LIMIT: usize = 10;
    let (la, lb) = (lib("join-a"), lib("join-b"));
    let (a, b) = (SyncNode::new(la.clone()), SyncNode::new(lb.clone()));
    a.set_kind(DeviceKind::Server);
    let acct = Account::generate();
    let pa = a.start(Some(acct.clone()), "Server".into()).await.unwrap();
    b.start(Some(acct), "Phone".into()).await.unwrap();
    let ids: Vec<String> = (0..PHOTOS).map(|i| photo(&la, i as u8)).collect();
    let size = std::fs::metadata(file(&la, &ids[0])).unwrap().len();
    crate::offloader::switch_role(&lb, Role::Offloading, 0, true).unwrap();
    crate::offload_policy::set_policy(&lb, crate::offload_policy::Policy::Target { bytes: size * LIMIT as u64 }).unwrap();
    let stored = { let lb = lb.clone(); move || ids.iter().filter(|id| file(&lb, id).exists()).count() };
    let done = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let watch = { let (done, stored) = (done.clone(), stored.clone()); std::thread::spawn(move || {
        let mut most = 0;
        while !done.load(Ordering::SeqCst) { most = most.max(stored()); }
        most
    }) };
    let mut after = vec![];
    for _ in 0..3 { b.sync_with("127.0.0.1", pa).await.unwrap(); after.push(stored()); }
    done.store(true, Ordering::SeqCst);
    let most = watch.join().unwrap();
    eprintln!("limit {LIMIT} of {PHOTOS} originals; most stored at once {most}; after each session {after:?}");
    assert!(most <= LIMIT + 5, "{most} originals were stored at once, the limit is {LIMIT}");
}

fn video(lib: &Library, seed: u8) -> String {
    let mut b = b"\0\0\0\x18ftypmp42\0\0\0\0mp42isom".to_vec();
    b.resize(4000, seed);
    let (id, rel) = lib.put_blob(&b, "mp4").unwrap();
    let db = lib.db();
    db.upsert_post(&PostMeta { id: format!("v{seed}"), ..Default::default() }).unwrap();
    db.add_media(&id, &format!("v{seed}"), 0, &MediaKind::Video, &rel, false).unwrap();
    id
}
fn state(lib: &Library, id: &str) -> Option<Residency> { lib.db().residency(id).unwrap() }
fn count(lib: &Library, ids: &[String], s: Residency) -> usize { ids.iter().filter(|id| state(lib, id) == Some(s)).count() }
/// `bytes` for `n` photos of these.
fn size_of(lib: &Library, ids: &[String], n: usize) -> u64 {
    ids.iter().map(|id| std::fs::metadata(file(lib, id)).unwrap().len()).max().unwrap() * n as u64
}
fn removes_originals(lib: &Library, bytes: u64) {
    crate::offloader::switch_role(lib, Role::Offloading, 0, true).unwrap();
    crate::offload_policy::set_policy(lib, crate::offload_policy::Policy::Target { bytes }).unwrap();
}
/// A full device with photos and one that removes originals, in one account.
async fn pair(name: &str, photos: usize, server: bool) -> (Arc<Library>, Arc<Library>, Arc<SyncNode>, Arc<SyncNode>, u16, Vec<String>) {
    let (la, lb) = (lib(&format!("{name}-a")), lib(&format!("{name}-b")));
    let (a, b) = (SyncNode::new(la.clone()), SyncNode::new(lb.clone()));
    if server { a.set_kind(DeviceKind::Server); }
    let acct = Account::generate();
    let pa = a.start(Some(acct.clone()), "A".into()).await.unwrap();
    b.start(Some(acct), "B".into()).await.unwrap();
    let ids = (0..photos).map(|i| photo(&la, i as u8)).collect();
    (la, lb, a, b, pa, ids)
}

/// The first session brings a preview of everything, originals up to the limit, and leaves the
/// rest on the server that confirmed them.
#[tokio::test(flavor = "multi_thread")]
async fn previews_come_first_and_originals_only_up_to_the_limit() {
    let (la, lb, _a, b, pa, ids) = pair("first", 60, true).await;
    let limit = size_of(&la, &ids, 10);
    removes_originals(&lb, limit);
    b.measure_stored();
    b.sync_with("127.0.0.1", pa).await.unwrap();
    let most = b.measure_stored();
    assert!(most > 0 && most <= limit, "{most} bytes stored at once, the limit is {limit}");
    let (here, away) = (count(&lb, &ids, Residency::Present), count(&lb, &ids, Residency::Offloaded));
    assert!(here >= 9 && here + away == 60, "{here} here, {away} left on the server");
    for id in &ids { assert!(crate::previews::previews_complete(&lb, &lb.db(), id).unwrap()); }
    // nothing looks damaged, and the originals away are told as such
    let db = lb.db();
    assert_eq!(db.stats().unwrap().bad, 0);
    let feed = db.feed_filtered(&[], &[], crate::model::SearchScope::Both, Default::default(), &Default::default()).unwrap();
    assert_eq!((feed.len(), feed.iter().filter(|i| i.offloaded).count(), feed.iter().filter(|i| i.bad.is_some()).count()), (60, away, 0));
    let (n, bytes) = db.offloaded_totals().unwrap();
    assert_eq!((n as usize, bytes), (away, ids.iter().filter(|id| db.residency(id).unwrap() == Some(Residency::Offloaded)).map(|id| std::fs::metadata(file(&la, id)).unwrap().len()).sum()));
    drop(db);
    // one is viewed: it comes, and its own preview replaces the one the server sent
    let id = ids.iter().find(|id| state(&lb, id) == Some(Residency::Offloaded)).unwrap();
    assert!(b.fetch_original(id, &[("127.0.0.1".into(), pa)], &FetchProgress::default()).await.unwrap());
    assert_eq!(state(&lb, id), Some(Residency::Present));
    // back to keeping everything: the next session brings all of it
    crate::offloader::switch_role(&lb, Role::Full, 0, true).unwrap();
    b.sync_with("127.0.0.1", pa).await.unwrap();
    assert_eq!(count(&lb, &ids, Residency::Present), 60);
    assert_eq!(lb.db().offloaded_totals().unwrap(), (0, 0));
}

/// Without enough confirmations nothing is called safe elsewhere: the previews are there, the
/// limit holds, and the rest stays wanted.
#[tokio::test(flavor = "multi_thread")]
async fn one_other_app_is_not_enough_to_leave_originals_there() {
    let (la, lb, _a, b, pa, ids) = pair("one", 30, false).await;
    let limit = size_of(&la, &ids, 5);
    removes_originals(&lb, limit);
    b.measure_stored();
    for _ in 0..3 { b.sync_with("127.0.0.1", pa).await.unwrap(); }
    assert!(b.measure_stored() <= limit);
    assert_eq!(count(&lb, &ids, Residency::Offloaded), 0);
    let here = count(&lb, &ids, Residency::Present);
    assert_eq!(here + count(&lb, &ids, Residency::Wanted), 30);
    let db = lb.db();
    assert_eq!(db.feed_filtered(&[], &[], crate::model::SearchScope::Both, Default::default(), &Default::default()).unwrap().iter().filter(|i| i.offloaded).count(), 30 - here);
    assert_eq!(db.stats().unwrap().bad, 0);
    assert_eq!(db.offloaded_totals().unwrap().0 as usize, 30 - here, "leaving the account would lose them here");
    // a restore from the bin needs the original (S11), wherever it was never stored
    let id = ids.iter().find(|id| db.is_awaited(id).unwrap()).unwrap().clone();
    drop(db);
    assert_eq!(lb.trash_apply(&[id.clone()], crate::rules::TrashAction::Trash).unwrap(), 1);
    assert_eq!(lb.trash_apply(&[id.clone()], crate::rules::TrashAction::Restore).unwrap(), 0);
    // it never says it keeps one it only has a preview of
    assert_eq!(lb.db().have_answer(&id, |p| lb.dir.join(p).exists()).unwrap(), None);
}

/// A server that knows no previews: the originals pass through in small amounts, each getting
/// its preview here, and never go over the limit.
#[tokio::test(flavor = "multi_thread")]
async fn an_older_server_has_its_originals_pass_through() {
    let (la, lb, a, b, pa, ids) = pair("older", 60, true).await;
    a.speak_as_older(true);
    let limit = size_of(&la, &ids, 10);
    removes_originals(&lb, limit);
    b.measure_stored();
    for _ in 0..12 { b.sync_with("127.0.0.1", pa).await.unwrap(); }
    // an older server cannot read an original again when asked (`Check`): nothing it keeps goes
    // here, so no more than the limit comes in
    assert_eq!(count(&lb, &ids, Residency::Offloaded), 0, "nothing removed on an older server's word");
    assert!(b.measure_stored() <= limit);
    // once it is updated, the rest is left on it, within the limit
    a.speak_as_older(false);
    for _ in 0..12 { b.sync_with("127.0.0.1", pa).await.unwrap(); }
    assert!(b.measure_stored() <= limit);
    assert_eq!(count(&lb, &ids, Residency::Offloaded) + count(&lb, &ids, Residency::Present), 60, "everything came by once");
    for id in &ids { assert!(crate::previews::previews_complete(&lb, &lb.db(), id).unwrap()); }
    // the other way round: an older device that keeps everything gets everything
    let lc = lib("older-c");
    let c = SyncNode::new(lc.clone());
    c.speak_as_older(true);
    a.speak_as_older(false);
    c.start(a.account(), "C".into()).await.unwrap();
    c.sync_with("127.0.0.1", pa).await.unwrap();
    assert_eq!(count(&lc, &ids, Residency::Present), 60);
}

/// Two servers at once share one limit.
#[tokio::test(flavor = "multi_thread")]
async fn sessions_at_the_same_time_share_one_limit() {
    let (la, lb, a, b, pa, ids) = pair("both", 40, true).await;
    let lc = lib("both-c");
    let c = SyncNode::new(lc.clone());
    c.set_kind(DeviceKind::Server);
    let pc = c.start(a.account(), "C".into()).await.unwrap();
    c.sync_with("127.0.0.1", pa).await.unwrap();
    assert_eq!(count(&lc, &ids, Residency::Present), 40);
    let limit = size_of(&la, &ids, 7);
    for older in [false, true] {
        c.speak_as_older(older);
        removes_originals(&lb, limit);
        b.measure_stored();
        for _ in 0..3 {
            let (x, y) = tokio::join!(b.sync_with("127.0.0.1", pa), b.sync_with("127.0.0.1", pc));
            x.unwrap();
            y.unwrap();
        }
        let most = b.measure_stored();
        assert!(most <= limit, "{most} bytes stored at once, the limit is {limit}");
    }
    for id in &ids { assert!(crate::previews::previews_complete(&lb, &lb.db(), id).unwrap()); }
}

/// The disk has little room: what comes in leaves it its free space, whatever the policy.
#[tokio::test(flavor = "multi_thread")]
async fn a_nearly_full_disk_keeps_its_free_space() {
    let (la, lb, _a, b, pa, ids) = pair("low", 40, true).await;
    // room for the previews, what the database writes, and the small originals
    let used = crate::storage::size_of(&lb.dir).0;
    crate::storage::simulate_disk(&lb.dir, Some(used + crate::offload::KEEP_FREE + 12_000_000));
    crate::offloader::switch_role(&lb, Role::Offloading, 0, true).unwrap();
    // one original too large for what is left
    let mut big = std::fs::read(file(&la, &ids[0])).unwrap();
    big.resize(13_000_000, 7);
    let (large, rel) = la.put_blob(&big, "jpg").unwrap();
    la.db().add_media(&large, "p0", 1, &MediaKind::Photo, &rel, false).unwrap();
    crate::offload_policy::set_policy(&lb, crate::offload_policy::Policy::LowDisk { min_free: 0 }).unwrap();
    for _ in 0..2 { b.sync_with("127.0.0.1", pa).await.unwrap(); }
    assert!(crate::storage::free_space(&lb.dir).unwrap() >= crate::offload::KEEP_FREE, "{:?}", crate::storage::free_space(&lb.dir));
    assert_eq!(state(&lb, &large), Some(Residency::Offloaded), "shown by its preview, left on the server");
    assert!(count(&lb, &ids, Residency::Present) > 0);
    crate::storage::simulate_disk(&lb.dir, None);
}

/// Previews take room too: a disk with less than what always stays free takes no more of them,
/// and the session still ends well.
#[tokio::test(flavor = "multi_thread")]
async fn previews_do_not_fill_the_disk_either() {
    let (_la, lb, _a, b, pa, ids) = pair("noroom", 30, true).await;
    crate::storage::simulate_disk(&lb.dir, Some(crate::offload::KEEP_FREE));
    removes_originals(&lb, u64::MAX);
    b.sync_with("127.0.0.1", pa).await.unwrap();
    assert_eq!(count(&lb, &ids, Residency::Wanted), 30);
    assert!(!ids.iter().any(|id| lb.db().has_preview(id).unwrap()));
    // with room again, everything is shown
    crate::storage::simulate_disk(&lb.dir, None);
    b.sync_with("127.0.0.1", pa).await.unwrap();
    assert!(ids.iter().all(|id| lb.db().has_preview(id).unwrap()));
}

/// Videos: a server makes no posters, so each passes through once the app has made one here.
/// Until then they stay, and no more are asked for than fit.
#[tokio::test(flavor = "multi_thread")]
async fn videos_without_a_poster_stop_at_the_limit() {
    let (la, lb, _a, b, pa, _) = pair("video", 0, true).await;
    let ids: Vec<String> = (0..12).map(|i| video(&la, i)).collect();
    removes_originals(&lb, 5 * 4000);
    b.measure_stored();
    for _ in 0..2 { b.sync_with("127.0.0.1", pa).await.unwrap(); }
    assert_eq!((count(&lb, &ids, Residency::Present), count(&lb, &ids, Residency::Wanted)), (5, 7));
    for _ in 0..6 {
        // what the app does: a poster and the size of every video here without one
        for id in ids.iter().filter(|id| state(&lb, id) == Some(Residency::Present)) {
            let jpeg = lb.dir.join("poster.jpg");
            image::RgbImage::new(64, 36).save(&jpeg).unwrap();
            crate::previews::store_poster(&lb, id, &jpeg).unwrap();
            lb.db().set_media_sizes(&[(id, 64, 36)]).unwrap();
        }
        b.sync_with("127.0.0.1", pa).await.unwrap();
    }
    assert!(b.measure_stored() <= 5 * 4000);
    assert_eq!(count(&lb, &ids, Residency::Wanted), 0, "all came by, the limit kept");
    // a device that removes originals gives its posters to the next one
    let away = ids.iter().find(|id| state(&lb, id) == Some(Residency::Offloaded)).unwrap();
    let p = crate::previews::share(&lb, away).unwrap().unwrap();
    assert_eq!((p.w, p.h, p.bytes), (64, 36, 4000));
}

/// What a peer sends as a preview is not believed: no picture, a purged or unknown media,
/// impossible sizes. And a preview never counts as the original.
#[test]
fn a_preview_from_a_peer_is_only_ever_a_preview() {
    let (la, lb) = (lib("prev-a"), lib("prev-b"));
    let id = photo(&la, 9);
    let ops = la.db().ops_since(&Default::default(), 100).unwrap();
    lb.db().apply_remote_counted(&ops, |_, _| false).unwrap();
    let sent = lb.dir.join("sent");
    let give = |id: &str, bytes: &[u8], w, h| { std::fs::write(&sent, bytes).unwrap(); crate::previews::store_from_peer(&lb, lb.epoch(), id, &sent, w, h, 5).unwrap() };
    let good = crate::previews::share(&la, &id).unwrap().unwrap();
    assert!(!give(&id, b"not a picture", 48, 32));
    assert!(!give(&id, &good.jpeg, 0, 32) && !give(&id, &good.jpeg, 1 << 20, 32));
    assert!(!give(&"a".repeat(64), &good.jpeg, 48, 32), "never heard of it");
    assert!(lb.db().media_row(&id).unwrap().is_none() && !lb.dir.join(crate::previews::preview_rel(&id, crate::previews::Kind::Display).unwrap()).exists());
    assert!(give(&id, &good.jpeg, good.w, good.h));
    assert_eq!(state(&lb, &id), Some(Residency::Wanted));
    assert!(!file(&lb, &id).exists());
    assert_eq!(lb.db().have_answer(&id, |p| lb.dir.join(p).exists()).unwrap(), None);
    assert!(crate::previews::store_from_peer(&lb, lb.epoch() + 1, &id, &sent, 48, 32, 5).is_err(), "the library was emptied meanwhile");
    // deleted permanently: nothing of it is kept, and nothing comes back
    assert_eq!(lb.trash_apply(&[id.clone()], crate::rules::TrashAction::Trash).unwrap(), 1);
    lb.trash_apply(&[id.clone()], crate::rules::TrashAction::Purge).unwrap();
    assert!(!give(&id, &good.jpeg, good.w, good.h));
    assert!(!lb.dir.join(crate::previews::preview_rel(&id, crate::previews::Kind::Display).unwrap()).exists());
    assert!(!lb.db().is_awaited(&id).unwrap() && lb.db().original_bytes(&id).unwrap().is_none());
}

/// The device begins to remove originals, or to keep them all, in the middle of a session: the
/// files not received yet follow the new role.
#[tokio::test(flavor = "multi_thread")]
async fn a_role_switched_in_the_middle_of_a_session_counts_from_the_next_file() {
    let (la, lb) = (lib("mid-a"), lib("mid-b"));
    let ids: Vec<String> = (0..30).map(|i| photo(&la, i)).collect();
    let node = SyncNode::new(lb.clone());
    let (mut peer, task) = peer_of(&node);
    let limit = size_of(&la, &ids, 8);
    let blobs = old_peer_until_want(&mut peer, &la, None).await;
    assert_eq!(blobs.len(), 30, "a device that keeps everything asks for everything");
    node.measure_stored();
    for (i, (id, ext)) in blobs.iter().enumerate() {
        if i == 4 {
            while count(&lb, &ids, Residency::Present) < 4 { tokio::time::sleep(Duration::from_millis(5)).await; }
            removes_originals(&lb, limit);
        }
        send_file(&mut peer, &la, id, ext).await;
    }
    peer.send(&Msg::BlobsEnd).await.unwrap();
    assert!(matches!(peer.recv().await.unwrap(), Msg::Bye));
    task.await.unwrap().unwrap();
    let most = node.measure_stored();
    assert!(most <= limit, "{most} bytes stored at once, the limit is {limit}");
    assert!(count(&lb, &ids, Residency::Present) >= 4 && count(&lb, &ids, Residency::Offloaded) == 0, "nobody confirmed anything");

    // and back, while the other device is sending previews
    let (_la, lb, _a, b, pa, ids) = pair("back", 120, true).await;
    removes_originals(&lb, 0);
    let (l, n) = (lb.clone(), ids.clone());
    let flip = tokio::task::spawn_blocking(move || {
        while !n.iter().any(|id| l.db().has_preview(id).unwrap()) { std::thread::sleep(Duration::from_millis(1)); }
        crate::offloader::switch_role(&l, Role::Full, 0, true).unwrap();
    });
    b.sync_with("127.0.0.1", pa).await.unwrap();
    flip.await.unwrap();
    b.sync_with("127.0.0.1", pa).await.unwrap();
    assert_eq!(count(&lb, &ids, Residency::Present), 120);
}

fn peer_of(node: &Arc<SyncNode>) -> (Channel, tokio::task::JoinHandle<anyhow::Result<()>>) {
    let (w1, w2) = tokio::io::duplex(1 << 20);
    let (i2r, r2i) = session_keys(&[7; 32], &[1; 32], &[2; 32]);
    let peer = Channel { s: Box::new(w1), tx: i2r, rx: r2i, tx_n: 0, rx_n: 0, epoch: 0, revoked: node.account_revision.subscribe(), handshake_skew_ms: None, handshake_done_ms: 0 };
    let n = node.clone();
    (peer, tokio::spawn(async move { n.simulated_session(w2, false).await }))
}
/// A hand-written peer with the records of `lib`, up to the other side's `Want`.
async fn old_peer_until_want(peer: &mut Channel, lib: &Library, offload: Option<OffloadHello>) -> Vec<(String, String)> {
    peer.send(&Msg::Hello { device: "old".into(), name: "Old".into(), vv: Default::default(), now_ms: now_ms(), instance: None, replaces: None, offload }).await.unwrap();
    peer.recv().await.unwrap();
    let ops = lib.db().ops_since(&Default::default(), 10_000).unwrap();
    for part in ops.chunks(100) { peer.send(&Msg::Ops { ops: part.to_vec() }).await.unwrap(); }
    peer.send(&Msg::OpsEnd).await.unwrap();
    loop { if matches!(peer.recv().await.unwrap(), Msg::OpsEnd) { break; } }
    peer.send(&Msg::Want { blobs: vec![] }).await.unwrap();
    loop { if matches!(peer.recv().await.unwrap(), Msg::BlobsEnd) { break; } }
    let Msg::Want { blobs } = peer.recv().await.unwrap() else { panic!("an older peer is sent one Want and nothing else") };
    blobs
}
async fn send_file(peer: &mut Channel, lib: &Library, id: &str, ext: &str) {
    let b = std::fs::read(lib.dir.join(blob_rel(id, ext))).unwrap();
    peer.send(&Msg::Blob { id: id.into(), ext: ext.into(), size: b.len() as u64 }).await.unwrap();
    for c in b.chunks(CHUNK) { peer.send_raw(c).await.unwrap(); }
}

/// A version from before optimize storage (nothing about it in its Hello): one `Want` of what
/// may fit, a file that does not is read and dropped, and the session ends well.
#[tokio::test(flavor = "multi_thread")]
async fn a_version_that_never_heard_of_it_is_asked_for_what_fits() {
    let (la, lb) = (lib("ancient-a"), lib("ancient-b"));
    let ids: Vec<String> = (0..20).map(|i| photo(&la, i)).collect();
    let limit = size_of(&la, &ids, 3);
    removes_originals(&lb, limit);
    let node = SyncNode::new(lb.clone());
    node.measure_stored();
    let mut asked = HashSet::new();
    for _ in 0..8 {
        let (mut peer, task) = peer_of(&node);
        let blobs = old_peer_until_want(&mut peer, &la, None).await;
        for (id, ext) in &blobs { asked.insert(id.clone()); send_file(&mut peer, &la, id, ext).await; }
        peer.send(&Msg::BlobsEnd).await.unwrap();
        assert!(matches!(peer.recv().await.unwrap(), Msg::Bye), "nothing more to an older peer");
        task.await.unwrap().unwrap();
    }
    let most = node.measure_stored();
    assert!(most > 0 && most <= limit, "{most} bytes stored at once, the limit is {limit}");
    assert_eq!(count(&lb, &ids, Residency::Offloaded), 0, "an older version confirms nothing");
    assert_eq!(count(&lb, &ids, Residency::Present) + count(&lb, &ids, Residency::Wanted), 20);
    assert!(count(&lb, &ids, Residency::Present) >= 2);
}

/// On a real disk that is really full: a session fails, and the originals that may go still do.
/// Needs a small volume of its own: `TL_SMALL_DISK=<its folder> cargo test … -- --ignored`.
#[tokio::test(flavor = "multi_thread")]
#[ignore = "needs a small volume (TL_SMALL_DISK)"]
async fn a_full_disk_is_freed_after_a_failed_session() {
    use std::io::Write;
    let disk = std::path::PathBuf::from(std::env::var("TL_SMALL_DISK").unwrap());
    let la = lib("full-a");
    let lb = Arc::new(Library::open(&disk.join(format!("lib-{:08x}", rand::random::<u32>()))).unwrap());
    let (a, b) = (SyncNode::new(la.clone()), SyncNode::new(lb.clone()));
    a.set_kind(DeviceKind::Server);
    let acct = Account::generate();
    let pa = a.start(Some(acct.clone()), "Server".into()).await.unwrap();
    b.start(Some(acct), "Phone".into()).await.unwrap();
    let ids: Vec<String> = (0..20).map(|i| photo(&la, i)).collect();
    b.sync_with("127.0.0.1", pa).await.unwrap();
    assert_eq!(count(&lb, &ids, Residency::Present), 20);
    crate::offloader::switch_role(&lb, Role::Offloading, 0, true).unwrap();
    crate::offload_policy::set_policy(&lb, crate::offload_policy::Policy::Target { bytes: u64::MAX }).unwrap();
    b.sync_with("127.0.0.1", pa).await.unwrap();   // confirmed, nothing removed yet
    crate::offload_policy::set_policy(&lb, crate::offload_policy::Policy::default()).unwrap();
    // many new records on the other device, and not a byte left here
    for i in 20..220 { photo(&la, i); }
    let filler = disk.join("filler");
    let mut f = std::fs::File::create(&filler).unwrap();
    for size in [1 << 20, 4096, 1] { let block = vec![1u8; size]; while f.write_all(&block).is_ok() {} }
    let _ = f.sync_all();
    let first = b.sync_with("127.0.0.1", pa).await;
    eprintln!("on the full disk: {first:?}; originals here {}", count(&lb, &ids, Residency::Present));
    assert!(first.is_err(), "the disk was not full enough");
    assert!(count(&lb, &ids, Residency::Offloaded) > 0, "nothing was freed");
    for id in &ids { assert!(file(&la, id).exists()); }
    drop(f);
    std::fs::remove_file(&filler).unwrap();
    // (the server may still be ending the session that failed)
    tokio::time::sleep(Duration::from_millis(500)).await;
    let next = b.sync_with("127.0.0.1", pa).await;
    assert!(next.is_ok(), "with room again: {next:?}");
}

/// Three apps that all switch to removing originals (S4): none of them confirms any other,
/// so nobody removes anything, whatever sessions run. (If devices that remove originals
/// confirmed each other, all three would delete the only copies.)
#[tokio::test(flavor = "multi_thread")]
async fn devices_that_remove_originals_never_confirm_each_other() {
    let libs: Vec<Arc<Library>> = (0..3).map(|i| lib(&format!("trio{i}"))).collect();
    let nodes: Vec<Arc<SyncNode>> = libs.iter().map(|l| SyncNode::new(l.clone())).collect();
    let acct = Account::generate();
    let mut ports = vec![];
    for (i, n) in nodes.iter().enumerate() { ports.push(n.start(Some(acct.clone()), format!("App{i}")).await.unwrap()); }
    let id = photo(&libs[0], 4);
    for _ in 0..2 { for a in 0..3 { for b in 0..3 { if a != b { nodes[a].sync_with("127.0.0.1", ports[b]).await.unwrap(); } } } }
    for l in &libs {
        assert!(l.dir.join(blob_rel(&id, "jpg")).exists());
        assert_eq!(l.db().full_peers(now_ms()).unwrap(), (2, false), "two other full apps: switching is allowed");
        assert!(crate::offloader::switch_role_now(l, Role::Offloading).unwrap());
        // wants everything gone: still nothing may go, nobody confirms
        crate::offload_policy::set_policy(l, crate::offload_policy::Policy::Target { bytes: 0 }).unwrap();
        crate::previews::make_photo_preview(l, &id).unwrap();
    }
    for _ in 0..2 { for a in 0..3 { for b in 0..3 { if a != b { nodes[a].sync_with("127.0.0.1", ports[b]).await.unwrap(); } } } }
    for l in &libs {
        assert!(l.db().copies(&id).unwrap().is_empty(), "no device that removes originals says yes");
        assert!(!crate::offloader::offload_one(l, &id).unwrap());
        assert_eq!(l.db().full_peers(now_ms()).unwrap(), (0, false));
        assert!(!crate::offloader::switch_role_now(l, Role::Offloading).unwrap(), "already offloading");
    }
    // one goes back to keeping everything: the others' next sessions get one "yes" each,
    // which is not enough for an app (two are needed)
    assert!(crate::offloader::switch_role_now(&libs[0], Role::Full).unwrap());
    for _ in 0..2 { for a in 0..3 { for b in 0..3 { if a != b { nodes[a].sync_with("127.0.0.1", ports[b]).await.unwrap(); } } } }
    for l in &libs[1..] {
        assert_eq!(l.db().copies(&id).unwrap().len(), 1);
        assert!(!crate::offloader::offload_one(l, &id).unwrap(), "one app's yes is not enough");
    }
}

/// A peer of an older version (no `offload` in its Hello): the session runs as before, no
/// `Have` is exchanged, and it never counts as a copy (S5).
#[tokio::test(flavor = "multi_thread")]
async fn an_old_peer_syncs_as_before_and_never_confirms() {
    let l = lib("old");
    let node = SyncNode::new(l.clone());
    crate::offloader::switch_role(&l, Role::Offloading, 0, true).unwrap();
    let (w1, w2) = tokio::io::duplex(1 << 20);
    let (i2r, r2i) = session_keys(&[7; 32], &[1; 32], &[2; 32]);
    let mut peer = Channel { s: Box::new(w1), tx: i2r, rx: r2i, tx_n: 0, rx_n: 0, epoch: 0, revoked: node.account_revision.subscribe(), handshake_skew_ms: None, handshake_done_ms: 0 };
    let n = node.clone();
    let task = tokio::spawn(async move { n.simulated_session(w2, false).await });
    peer.send(&Msg::Hello { device: "old".into(), name: "Old".into(), vv: Default::default(), now_ms: now_ms(), instance: None, replaces: None, offload: None }).await.unwrap();
    let Msg::Hello { offload, .. } = peer.recv().await.unwrap() else { panic!("hello") };
    assert_eq!(offload, Some(OffloadHello { full: false, server: false, previews: true, check: true }), "a new device says what it is");
    peer.send(&Msg::OpsEnd).await.unwrap();
    loop { if matches!(peer.recv().await.unwrap(), Msg::OpsEnd) { break; } }
    peer.send(&Msg::Want { blobs: vec![] }).await.unwrap();
    loop { if matches!(peer.recv().await.unwrap(), Msg::BlobsEnd) { break; } }
    assert!(matches!(peer.recv().await.unwrap(), Msg::Want { .. }));
    peer.send(&Msg::BlobsEnd).await.unwrap();
    assert!(matches!(peer.recv().await.unwrap(), Msg::Bye), "no Have to an old peer");
    task.await.unwrap().unwrap();
    assert_eq!(l.db().full_peers(now_ms()).unwrap(), (0, false), "an old peer is not counted");
}

/// A peer that answers "yes" for media it was not asked about: only what was asked counts.
#[tokio::test(flavor = "multi_thread")]
async fn yes_for_media_not_asked_about_is_ignored() {
    let l = lib("liar");
    let node = SyncNode::new(l.clone());
    let id = photo(&l, 3);
    crate::offloader::switch_role(&l, Role::Offloading, 0, true).unwrap();
    let (w1, w2) = tokio::io::duplex(1 << 20);
    let (i2r, r2i) = session_keys(&[7; 32], &[1; 32], &[2; 32]);
    let mut peer = Channel { s: Box::new(w1), tx: i2r, rx: r2i, tx_n: 0, rx_n: 0, epoch: 0, revoked: node.account_revision.subscribe(), handshake_skew_ms: None, handshake_done_ms: 0 };
    let n = node.clone();
    let task = tokio::spawn(async move { n.simulated_session(w2, false).await });
    peer.send(&Msg::Hello { device: "liar".into(), name: "Liar".into(), vv: Default::default(), now_ms: now_ms(), instance: None, replaces: None, offload: Some(OffloadHello { full: true, server: true, previews: false, check: false }) }).await.unwrap();
    peer.recv().await.unwrap();
    peer.send(&Msg::OpsEnd).await.unwrap();
    loop { if matches!(peer.recv().await.unwrap(), Msg::OpsEnd) { break; } }
    peer.send(&Msg::Want { blobs: vec![] }).await.unwrap();
    loop { if matches!(peer.recv().await.unwrap(), Msg::BlobsEnd) { break; } }
    assert!(matches!(peer.recv().await.unwrap(), Msg::Want { .. }));
    peer.send(&Msg::BlobsEnd).await.unwrap();
    // the responder answers our Have, then asks its own
    peer.send(&Msg::Have { ids: vec![id.clone()] }).await.unwrap();
    let Msg::HaveReply { yes } = peer.recv().await.unwrap() else { panic!("reply") };
    assert!(yes.is_empty(), "an offloading device never says yes (S4)");
    let Msg::Have { ids } = peer.recv().await.unwrap() else { panic!("have") };
    assert_eq!(ids, vec![id.clone()]);
    let other = "e".repeat(64);
    peer.send(&Msg::HaveReply { yes: vec![(id.clone(), 0), (other.clone(), 0)] }).await.unwrap();
    assert!(matches!(peer.recv().await.unwrap(), Msg::Bye));
    task.await.unwrap().unwrap();
    assert_eq!(l.db().copies(&id).unwrap().len(), 1);
    assert!(l.db().copies(&other).unwrap().is_empty(), "not asked: not recorded");
}

/// Devices of an account this device has left keep nothing for it any more: it could not fetch an
/// original back from them. Neither the switch nor a removal may count them, however the account
/// was left; starting again in the same account changes nothing.
#[tokio::test(flavor = "multi_thread")]
async fn devices_of_an_account_that_was_left_count_for_nothing() {
    for way in ["another account", "no account", "clear all data", "joined by a code", "the same account"] {
        let (_from, to, a, b, port, ids) = pair(&format!("left-{}", way.replace(' ', "-")), 3, true).await;
        b.sync_with("127.0.0.1", port).await.unwrap();   // (everything comes in, nothing is removed yet)
        crate::offloader::switch_role(&to, Role::Offloading, 0, true).unwrap();
        crate::offload_policy::set_policy(&to, crate::offload_policy::Policy::Target { bytes: 1 << 40 }).unwrap();
        b.sync_with("127.0.0.1", port).await.unwrap();
        let confirmed = |ids: &[String]| ids.iter().filter(|i| to.db().enough_copies(i, now_ms()).unwrap()).count();
        assert_eq!(confirmed(&ids), 3, "{way}: the server confirmed them");
        // and read them again just now: a check outlives no account either
        for id in &ids { checked(&to, id); }
        a.stop();
        let same = b.account();
        // (a second start is a restart of the app: the library alone knows whose they were)
        let fresh = SyncNode::new(to.clone());
        match way {
            "another account" => { fresh.start(Some(Account::generate()), "B".into()).await.unwrap(); }
            "no account" => { fresh.start(None, "B".into()).await.unwrap(); }
            "clear all data" => b.reset(),
            "joined by a code" => {
                let host = SyncNode::new(lib("left-host"));
                let port = host.start(Some(Account::generate()), "H".into()).await.unwrap();
                let code = host.begin_pairing().unwrap();
                b.join("127.0.0.1".into(), port, code);
                tokio::time::timeout(Duration::from_secs(20), async { while b.status().join.running { tokio::time::sleep(Duration::from_millis(20)).await; } }).await.unwrap();
                assert_eq!(b.status().join.error, None);
                host.stop();
            }
            _ => { fresh.start(same, "B".into()).await.unwrap(); }
        }
        let peers = to.db().full_peers(now_ms()).unwrap();
        crate::offload_policy::set_policy(&to, crate::offload_policy::Policy::Target { bytes: 0 }).unwrap();
        crate::offload_policy::run_pass(&to).unwrap();
        let gone = ids.iter().filter(|i| !file(&to, i).exists()).count();
        let expected = if way == "the same account" { ((0, true), 3) } else { ((0, false), 0) };
        assert_eq!((peers, gone), expected, "{way}: (full devices, originals removed)");
        b.stop(); fresh.stop();
    }
}

/// A device that removes originals and a server that confirmed one of them, nothing removed yet.
async fn confirmed_by_server(name: &str, seed: u8) -> (Arc<Library>, Arc<Library>, Arc<SyncNode>, u16, String) {
    let (la, lb) = (lib(&format!("{name}-srv")), lib(&format!("{name}-ph")));
    let (a, b) = (SyncNode::new(la.clone()), SyncNode::new(lb.clone()));
    a.set_kind(DeviceKind::Server);
    let acct = Account::generate();
    let pa = a.start(Some(acct.clone()), "Server".into()).await.unwrap();
    b.start(Some(acct), "Phone".into()).await.unwrap();
    let id = photo(&la, seed);
    b.sync_with("127.0.0.1", pa).await.unwrap();
    assert!(crate::offloader::switch_role_now(&lb, Role::Offloading).unwrap());
    crate::offload_policy::set_policy(&lb, crate::offload_policy::Policy::Target { bytes: u64::MAX }).unwrap();
    b.sync_with("127.0.0.1", pa).await.unwrap();
    assert_eq!(lb.db().copies(&id).unwrap().len(), 1, "the server said yes");
    assert_eq!(lb.db().residency(&id).unwrap(), Some(Residency::Present));
    (la, lb, b, pa, id)
}
fn whole(lib: &Library, id: &str) -> bool {
    use sha2::Digest;
    std::fs::read(file(lib, id)).is_ok_and(|b| hex::encode(sha2::Sha256::digest(&b)) == id)
}
fn damage(lib: &Library, id: &str) {
    let mut b = std::fs::read(file(lib, id)).unwrap();
    let n = b.len() / 2;
    b[n] ^= 0xff;
    std::fs::write(file(lib, id), b).unwrap();
}

/// The server's copy was damaged after it said yes (one byte, the same size, nothing noticed on the
/// server): before removing, the phone asks it to read the original again, and keeps its own.
#[tokio::test(flavor = "multi_thread")]
async fn an_original_damaged_on_the_server_since_its_yes_is_not_removed_here() {
    let (la, lb, b, pa, id) = confirmed_by_server("damaged", 31).await;
    damage(&la, &id);
    crate::offload_policy::set_policy(&lb, crate::offload_policy::Policy::Target { bytes: 0 }).unwrap();
    b.sync_with("127.0.0.1", pa).await.unwrap();
    assert!(file(&lb, &id).exists() && whole(&lb, &id), "the last whole original stays");
    assert_eq!(lb.db().residency(&id).unwrap(), Some(Residency::Present));
    assert!(lb.db().copies(&id).unwrap().is_empty(), "its yes no longer counts");
    // whole again on the server (repaired): it is asked again, reads it, and the original goes
    std::fs::write(file(&la, &id), std::fs::read(file(&lb, &id)).unwrap()).unwrap();
    b.sync_with("127.0.0.1", pa).await.unwrap();
    b.sync_with("127.0.0.1", pa).await.unwrap();
    assert_eq!(lb.db().residency(&id).unwrap(), Some(Residency::Offloaded));
    assert!(whole(&la, &id));
}

/// A session that fails removes nothing on a yes from before: only an original read again just now
/// may go.
#[tokio::test(flavor = "multi_thread")]
async fn a_failed_session_removes_nothing_on_an_old_yes() {
    let (la, lb, b, _pa, id) = confirmed_by_server("failed", 32).await;
    damage(&la, &id);
    crate::offload_policy::set_policy(&lb, crate::offload_policy::Policy::Target { bytes: 0 }).unwrap();
    let (x, y) = tokio::io::duplex(1 << 16);
    drop(y);
    assert!(b.simulated_session(x, true).await.is_err());
    assert!(file(&lb, &id).exists(), "kept");
    assert_eq!(lb.db().residency(&id).unwrap(), Some(Residency::Present));
    // nor by a pass of its own (the app's button), with no check
    crate::offload_policy::run_pass(&lb).unwrap();
    assert!(file(&lb, &id).exists());
}

/// A yes from the server stays good for a while: a whole original read again then may go.
#[tokio::test(flavor = "multi_thread")]
async fn a_check_counts_for_a_while_only() {
    let (_la, lb, b, pa, id) = confirmed_by_server("while", 33).await;
    crate::offload_policy::set_policy(&lb, crate::offload_policy::Policy::Target { bytes: 0 }).unwrap();
    crate::previews::make_photo_preview(&lb, &id).unwrap();
    // checked in a session, then older than it may be
    let old = now_ms() - crate::offloader::CHECK_COUNTS_MS - 1;
    let (_, epoch) = lb.db().offload_role().unwrap();
    let srv = lb.db().copies(&id).unwrap()[0].device.clone();
    crate::offloader::note_checked(&lb, &id, &srv, epoch, 0, old);
    crate::offload_policy::run_pass(&lb).unwrap();
    assert_eq!(lb.db().residency(&id).unwrap(), Some(Residency::Present), "a check from long ago does not count");
    // a session reads it again
    b.sync_with("127.0.0.1", pa).await.unwrap();
    assert_eq!(lb.db().residency(&id).unwrap(), Some(Residency::Offloaded));
}
