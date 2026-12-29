use super::*;

fn node(name: &str) -> Arc<SyncNode> {
    let d = std::env::temp_dir().join(format!("tl-pair-{}-{}", name, std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    SyncNode::new(Arc::new(Library::open(&d).unwrap()))
}

#[tokio::test(flavor = "multi_thread")]
async fn two_installs_with_one_identity_both_take_a_new_one_then_sync() {
    let (a, b) = (node("dup-a"), node("dup-b"));
    // b's library is a copy of a's (restored from its backup): the same device id
    let shared = a.device_id();
    b.lib.db().meta_set("device", &shared).unwrap();
    let acct = Account::generate();
    let port = a.start(Some(acct.clone()), "Phone".into()).await.unwrap();
    b.start(Some(acct.clone()), "Phone".into()).await.unwrap();
    let first = b.sync_with("127.0.0.1", port).await;
    assert!(first.is_err(), "the first session stops: {first:?}");
    // both sides saw it in the Hello and renewed (the other side as it answered)
    tokio::time::timeout(Duration::from_secs(5), async {
        while a.device_id() == shared || b.device_id() == shared { tokio::time::sleep(Duration::from_millis(20)).await; }
    }).await.expect("both renewed");
    assert_ne!(a.device_id(), b.device_id());
    assert_eq!(a.status().renewed_from.as_deref(), Some(shared.as_str()));
    assert_eq!(b.status().renewed_from.as_deref(), Some(shared.as_str()));
    b.sync_with("127.0.0.1", port).await.expect("then they sync as two devices");
    // a third device held a confirmation from the old id: it is forgotten as soon as one of
    // them says it replaced that id (old and new must never count as two copies)
    let c = node("dup-c");
    let now = now_ms();
    c.lib.db().copy_peer_seen(&shared, crate::offload::DeviceKind::App, now).unwrap();
    c.lib.db().set_peer_full(&shared, true).unwrap();
    c.lib.db().record_copy(&"e".repeat(64), &shared, 1, 0, now).unwrap();
    let c_port = c.start(Some(acct.clone()), "Mac".into()).await.unwrap();
    b.sync_with("127.0.0.1", c_port).await.expect("c syncs with b");
    assert!(c.lib.db().copies(&"e".repeat(64)).unwrap().is_empty(), "the old id's confirmation is gone");
    assert_eq!(c.lib.db().full_peers(now).unwrap().0, 1, "only b counts, once");
    c.stop();
    // the same app connecting to itself is not taken for another install
    let mine = a.device_id();
    let _ = a.sync_with("127.0.0.1", port).await;
    assert_eq!(a.device_id(), mine, "a self-connection renews nothing");
    a.stop(); b.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn foreground_listener_rebind_preserves_account_and_active_channels() {
    let (host, client) = (node("rebind-host"), node("rebind-client"));
    let acct = Account::generate();
    let old = host.start(Some(acct.clone()), "Phone".into()).await.unwrap();
    client.start(Some(acct.clone()), "Mac".into()).await.unwrap();
    let channel = client.connect_auth("127.0.0.1", old, "sync").await.unwrap();
    let revision = *host.account_revision.borrow();
    let new = host.restart_listener().await.unwrap();
    assert_ne!(old, new);
    assert_eq!(*host.account_revision.borrow(), revision, "listener recovery must not revoke active transfers");
    assert_eq!(host.status().account_id.as_deref(), Some(acct.id.as_str()));
    channel.check().unwrap();
    assert!(client.peer_models("127.0.0.1", new).await.unwrap().is_empty());
    drop(channel);
    client.sync_with("127.0.0.1", new).await.unwrap();
    tokio::time::timeout(Duration::from_secs(2), async {
        loop {
            if TcpStream::connect(("127.0.0.1", old)).await.is_err() { break; }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    }).await.unwrap();
    host.stop(); client.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn attempts_are_limited_and_codes_expire() {
    let (host, joiner) = (node("h"), node("j"));
    let port = host.start(Some(Account::generate()), "H".into()).await.unwrap();
    joiner.start(None, "J".into()).await.unwrap();
    let code = host.begin_pairing().unwrap();
    let wrong = if code == "000000" { "111111" } else { "000000" };
    for _ in 0..PAIR_ATTEMPTS { assert!(joiner.do_join("127.0.0.1", port, wrong).await.is_err()); }
    // After 5 wrong attempts even the right code is refused.
    assert!(joiner.do_join("127.0.0.1", port, &code).await.is_err());
    assert!(host.status().pairing_code.is_none(), "code no longer shown");
    // A fresh code works; an expired one does not.
    let code2 = host.begin_pairing().unwrap();
    host.pairing.lock().unwrap().as_mut().unwrap().expires = Instant::now() - Duration::from_secs(1);
    assert!(joiner.do_join("127.0.0.1", port, &code2).await.is_err());
    let code3 = host.begin_pairing().unwrap();
    assert!(joiner.do_join("127.0.0.1", port, &code3).await.is_ok());
    // Malformed codes are rejected before connecting.
    assert!(joiner.do_join("127.0.0.1", port, "12a456").await.is_err());
    assert!(joiner.do_join("127.0.0.1", port, "12345").await.is_err());
}

#[tokio::test(flavor = "multi_thread")]
async fn only_one_session_per_peer_at_a_time() {
    let (a, b) = (node("sa"), node("sb"));
    let acct = Account::generate();
    let pa = a.start(Some(acct.clone()), "A".into()).await.unwrap();
    b.start(Some(acct), "B".into()).await.unwrap();
    // Two concurrent sessions from B to A via different addresses (so the address de-dup does not apply).
    let (b1, b2) = (b.clone(), b.clone());
    let (r1, r2) = tokio::join!(b1.sync_with("127.0.0.1", pa), b2.sync_with("localhost", pa));
    assert!(r1.is_ok() || r2.is_ok());
    // The initiator has finished, but the responder task may still be draining
    // its final frame. Check eventual cleanup instead of assuming scheduler order.
    tokio::time::timeout(Duration::from_secs(2), async {
        loop {
            if a.peer_sessions.lock().unwrap().is_empty() && b.peer_sessions.lock().unwrap().is_empty() { break; }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    }).await.expect("session locks must be released");
    assert!(b.sync_with("127.0.0.1", pa).await.is_ok(), "next session runs normally");
}

/// Two devices starting a session with each other at the same moment (or one during the
/// other's long first sync) must not show each other as failed: the duplicate is refused
/// with Busy, which neither side records as an error.
#[tokio::test(flavor = "multi_thread")]
async fn crossing_sessions_are_not_failures() {
    let (a, b) = (node("xa"), node("xb"));
    let acct = Account::generate();
    let pa = a.start(Some(acct.clone()), "A".into()).await.unwrap();
    let pb = b.start(Some(acct), "B".into()).await.unwrap();
    let src = a.lib.dir.join("src");
    for i in 0..40 {
        let d = src.join(format!("p{i}"));
        std::fs::create_dir_all(&d).unwrap();
        std::fs::write(d.join("1.jpg"), crate::testutil::jpg(format!("x{i}").as_bytes())).unwrap();
    }
    a.lib.import_legacy_dir(&src).unwrap();
    for i in 0..20 {
        let (a2, b2) = (a.clone(), b.clone());
        let r = tokio::time::timeout(Duration::from_secs(20), async { tokio::join!(a2.sync_with("127.0.0.1", pb), b2.sync_with("127.0.0.1", pa)) }).await;
        assert!(r.is_ok(), "round {i} must end");
    }
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let busy = !a.peer_sessions.lock().unwrap().is_empty() || !b.peer_sessions.lock().unwrap().is_empty();
            if !busy { break; }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    }).await.unwrap();
    for n in [&a, &b] {
        let st = n.status();
        assert!(st.failed.is_empty(), "no failed address: {:?}", st.failed);
        assert!(st.peers.iter().all(|p| p.last_error.is_none()), "no peer error: {:?}", st.peers);
        assert!(st.in_session.is_empty());
    }
    assert_eq!(b.lib.db().wanted_blobs(1000).unwrap().len(), 0, "everything arrived");
}

/// A new device filling up from two peers at once asks each for different files.
#[tokio::test(flavor = "multi_thread")]
async fn two_sessions_never_fetch_the_same_file() {
    let (a, b, c) = (node("ta"), node("tb"), node("tc"));
    let acct = Account::generate();
    let pa = a.start(Some(acct.clone()), "A".into()).await.unwrap();
    let pb = b.start(Some(acct.clone()), "B".into()).await.unwrap();
    c.start(Some(acct), "C".into()).await.unwrap();
    let src = a.lib.dir.join("src");
    for i in 0..60 {
        let d = src.join(format!("p{i}"));
        std::fs::create_dir_all(&d).unwrap();
        std::fs::write(d.join("1.jpg"), crate::testutil::jpg(format!("y{i}").as_bytes())).unwrap();
    }
    a.lib.import_legacy_dir(&src).unwrap();
    b.sync_with("127.0.0.1", pa).await.unwrap();
    let (c1, c2) = (c.clone(), c.clone());
    let (r1, r2) = tokio::join!(c1.sync_with("127.0.0.1", pa), c2.sync_with("127.0.0.1", pb));
    r1.unwrap(); r2.unwrap();
    for _ in 0..3 { c.sync_with("127.0.0.1", pa).await.unwrap(); }
    assert_eq!(c.lib.db().wanted_blobs(1000).unwrap().len(), 0);
    assert!(c.claimed.lock().unwrap().is_empty() && c.transfer.lock().unwrap().is_none());
}

/// Throughput of the sync protocol alone over loopback (run with --ignored --nocapture).
#[tokio::test(flavor = "multi_thread")]
#[ignore]
async fn blob_throughput() {
    let la = { let d = std::env::temp_dir().join(format!("tl-tp-a-{}", std::process::id())); let _ = std::fs::remove_dir_all(&d); Arc::new(Library::open(&d).unwrap()) };
    let lb = { let d = std::env::temp_dir().join(format!("tl-tp-b-{}", std::process::id())); let _ = std::fs::remove_dir_all(&d); Arc::new(Library::open(&d).unwrap()) };
    let src = la.dir.join("src");
    for i in 0..20 {
        let d = src.join(format!("p{i}"));
        std::fs::create_dir_all(&d).unwrap();
        let mut v = vec![0u8; 16 << 20];
        v[..8].copy_from_slice(&(i as u64).to_le_bytes());
        v[4..8].copy_from_slice(b"ftyp");
        std::fs::write(d.join("1.mp4"), v).unwrap();
    }
    la.import_legacy_dir(&src).unwrap();
    let (a, b) = (SyncNode::new(la), SyncNode::new(lb.clone()));
    let acct = Account::generate();
    let pa = a.start(Some(acct.clone()), "A".into()).await.unwrap();
    b.start(Some(acct), "B".into()).await.unwrap();
    let t = Instant::now();
    b.sync_with("127.0.0.1", pa).await.unwrap();
    let secs = t.elapsed().as_secs_f64();
    let n: i64 = lb.db().conn().query_row("SELECT count(*) FROM media", [], |r| r.get(0)).unwrap();
    println!("THROUGHPUT {n} files, 320 MB in {secs:.2}s = {:.0} MB/s", 320.0 / secs);
}

/// Imports (with overlapping posts/files and conflicting text) run on both devices *while*
/// sync sessions run between them; afterwards both libraries are identical.
#[tokio::test(flavor = "multi_thread")]
async fn concurrent_imports_and_sync_converge() {
    let (a, b) = (node("ca"), node("cb"));
    let acct = Account::generate();
    let pa = a.start(Some(acct.clone()), "A".into()).await.unwrap();
    b.start(Some(acct), "B".into()).await.unwrap();
    // Overlapping trees: same post ids with different text, the same image in different posts.
    let make = |lib: &Library, tag: &str, n: usize| {
        let root = lib.dir.join(format!("src-{tag}"));
        for i in 0..n {
            let d = root.join(format!("帖子{i}"));
            std::fs::create_dir_all(&d).unwrap();
            std::fs::write(d.join("1.jpg"), crate::testutil::jpg(format!("shared-{}", i % 7).as_bytes())).unwrap();      // shared across posts and devices
            std::fs::write(d.join("2.jpg"), crate::testutil::jpg(format!("{tag}-{i}").as_bytes())).unwrap();             // device-specific
            std::fs::write(d.join(crate::legacy::SIDECAR_NAME), format!("推文 ID: {}\n【推文完整正文】\n{tag} 版本 {i}", 1000 + i)).unwrap();
        }
        root
    };
    let (ra, rb) = (make(&a.lib, "A", 30), make(&b.lib, "B", 30));
    let (la, lb) = (a.lib.clone(), b.lib.clone());
    let ia = tokio::task::spawn_blocking(move || {
        for i in 0..30 { let one = ra.join(format!("帖子{i}")); let tmp = ra.join(format!("one{i}")); std::fs::create_dir_all(&tmp).unwrap(); std::fs::rename(&one, tmp.join("x")).unwrap(); la.import_legacy_dir(&tmp).unwrap(); }
    });
    let ib = tokio::task::spawn_blocking(move || {
        for i in 0..30 { let one = rb.join(format!("帖子{i}")); let tmp = rb.join(format!("one{i}")); std::fs::create_dir_all(&tmp).unwrap(); std::fs::rename(&one, tmp.join("x")).unwrap(); lb.import_legacy_dir(&tmp).unwrap(); }
    });
    let syncer = { let b = b.clone(); tokio::spawn(async move { for _ in 0..15 { let _ = b.sync_with("127.0.0.1", pa).await; tokio::time::sleep(Duration::from_millis(20)).await; } }) };
    ia.await.unwrap(); ib.await.unwrap(); syncer.await.unwrap();
    for _ in 0..3 { b.sync_with("127.0.0.1", pa).await.unwrap(); }
    let snapshot = |l: &Library| -> Vec<String> {
        let db = l.db();
        let mut v = vec![];
        let mut st = db.conn().prepare("SELECT id, coalesce(text,'') FROM post ORDER BY 1").unwrap();
        for r in st.query_map([], |r| Ok(format!("P {} {}", r.get::<_, String>(0)?, r.get::<_, String>(1)?))).unwrap() { v.push(r.unwrap()); }
        let mut st = db.conn().prepare("SELECT id, post_id, ordinal FROM media ORDER BY 1").unwrap();
        for r in st.query_map([], |r| Ok(format!("M {} {} {}", r.get::<_, String>(0)?, r.get::<_, String>(1)?, r.get::<_, i64>(2)?))).unwrap() { v.push(r.unwrap()); }
        assert_eq!(db.wanted_blobs(1000).unwrap().len(), 0, "every blob arrived");
        v
    };
    let (sa, sb) = (snapshot(&a.lib), snapshot(&b.lib));
    assert_eq!(sa.iter().filter(|l| l.starts_with("P ")).count(), 30);
    assert_eq!(sa.iter().filter(|l| l.starts_with("M ")).count(), 7 + 60, "shared files stored once, device files kept");
    assert_eq!(sa, sb, "both devices converge");
}

#[tokio::test(flavor = "multi_thread")]
async fn models_are_listed_and_pulled_on_demand() {
    let (a, b) = (node("ma"), node("mb"));
    // a fake standard model on A
    let mdir = a.lib.models_dir().join("org--tiny");
    std::fs::create_dir_all(&mdir).unwrap();
    std::fs::write(mdir.join("config.json"), br#"{"model_type":"qwen3_vl","vision_config":{}}"#).unwrap();
    let hdr = br#"{"w":{"dtype":"F32","shape":[2],"data_offsets":[0,8]}}"#;
    let mut w = (hdr.len() as u64).to_le_bytes().to_vec(); w.extend_from_slice(hdr); w.extend_from_slice(&[0u8; 8]);
    std::fs::write(mdir.join("model.safetensors"), w).unwrap();
    let acct = Account::generate();
    let pa = a.start(Some(acct.clone()), "A".into()).await.unwrap();
    b.start(Some(acct), "B".into()).await.unwrap();
    assert!(crate::ai::models::installed(&b.lib.models_dir()).is_empty(), "nothing is pushed automatically");
    b.sync_with("127.0.0.1", pa).await.unwrap();
    assert!(crate::ai::models::installed(&b.lib.models_dir()).is_empty(), "library sync does not move models");
    let list = b.peer_models("127.0.0.1", pa).await.unwrap();
    assert_eq!(list.len(), 1);
    b.pull_model("127.0.0.1", pa, &list[0].id, "tiny", list[0].bytes).await.unwrap();
    let got = crate::ai::models::installed(&b.lib.models_dir());
    assert_eq!(got.len(), 1);
    assert_eq!(got[0].id, "org--tiny");
    assert!(b.pull_model("127.0.0.1", pa, "../etc", "x", 0).await.is_err(), "path traversal refused");
    // a stranger cannot list models
    let s = node("ms");
    s.start(Some(Account::generate()), "S".into()).await.unwrap();
    assert!(s.peer_models("127.0.0.1", pa).await.is_err());
}

fn put(l: &Library, folder: &str, files: &[(&str, &[u8])]) -> crate::library::ImportReport {
    let root = l.dir.join(format!("in-{}", rand::random::<u32>()));
    let d = root.join(folder);
    std::fs::create_dir_all(&d).unwrap();
    for (n, b) in files { std::fs::write(d.join(n), crate::testutil::jpg(b)).unwrap(); }
    let r = l.import_legacy_dir(&root).unwrap();
    std::fs::remove_dir_all(&root).unwrap();
    r
}
fn sha(b: &[u8]) -> String { hex::encode(Sha256::digest(crate::testutil::jpg(b))) }
fn visible(l: &Library) -> Vec<String> {
    let mut v: Vec<String> = l.db().feed_filtered(&[], &[], crate::model::SearchScope::Both, Default::default(), &Default::default()).unwrap().into_iter().map(|i| i.media_id).collect();
    v.sort(); v
}
fn file(l: &Library, id: &str) -> std::path::PathBuf { l.dir.join(blob_rel(id, "jpg")) }
async fn pair() -> (Arc<SyncNode>, Arc<SyncNode>, u16) {
    let (a, b) = (node(&format!("bin{}", rand::random::<u32>())), node(&format!("bin{}", rand::random::<u32>())));
    let acct = Account::generate();
    let pa = a.start(Some(acct.clone()), "A".into()).await.unwrap();
    b.start(Some(acct), "B".into()).await.unwrap();
    (a, b, pa)
}

/// Leaving the account and keeping the library, changing things on both sides meanwhile, then
/// joining again: nothing is lost, each side gets what the other did, and a repeat of the same
/// file on both sides stays one media.
#[tokio::test(flavor = "multi_thread")]
async fn leaving_keeping_the_library_and_joining_again_loses_nothing() {
    use crate::rules::TrashAction::*;
    let (a, b) = (node(&format!("re{}", rand::random::<u32>())), node(&format!("re{}", rand::random::<u32>())));
    let acct = Account::generate();
    let pa = a.start(Some(acct.clone()), "A".into()).await.unwrap();
    b.start(Some(acct.clone()), "B".into()).await.unwrap();
    put(&a.lib, "共有", &[("1.jpg", b"shared"), ("2.jpg", b"binned-on-a"), ("3.jpg", b"tagged-on-b")]);
    b.sync_with("127.0.0.1", pa).await.unwrap();
    assert_eq!(visible(&b.lib).len(), 3);

    // B leaves, keeping everything
    b.stop();
    b.start(None, "B".into()).await.unwrap();
    assert_eq!(visible(&b.lib).len(), 3, "leaving removes nothing");
    // apart: both add, one bins, one tags, and both add the same new file
    put(&a.lib, "只在A", &[("a.jpg", b"only-a"), ("same.jpg", b"both")]);
    put(&b.lib, "只在B", &[("b.jpg", b"only-b"), ("same.jpg", b"both")]);
    a.lib.trash_apply(&[sha(b"binned-on-a")], Trash).unwrap();
    b.lib.tag(&sha(b"tagged-on-b"), "猫", crate::model::Origin(1)).unwrap();

    // B joins again (the same account key)
    b.stop();
    b.start(Some(acct), "B".into()).await.unwrap();
    b.sync_with("127.0.0.1", pa).await.unwrap();
    b.sync_with("127.0.0.1", pa).await.unwrap();
    let (va, vb) = (visible(&a.lib), visible(&b.lib));
    assert_eq!(va, vb, "the same library on both");
    for id in [sha(b"shared"), sha(b"tagged-on-b"), sha(b"only-a"), sha(b"only-b"), sha(b"both")] {
        assert!(va.contains(&id), "{id} is there");
        assert!(file(&a.lib, &id).exists() && file(&b.lib, &id).exists(), "{id} has its file on both");
    }
    assert_eq!(va.len(), 5);
    assert_eq!(a.lib.trash_list().unwrap().len(), 1, "the bin came along, and the file is kept");
    assert!(file(&b.lib, &sha(b"binned-on-a")).exists());
    let tags = |l: &Library| l.db().feed_filtered(&[], &[], crate::model::SearchScope::Both, Default::default(), &Default::default()).unwrap()
        .into_iter().find(|i| i.media_id == sha(b"tagged-on-b")).unwrap().tags.len();
    assert_eq!((tags(&a.lib), tags(&b.lib)), (1, 1));
}

/// Joining another account with a library of its own merges the two: nobody loses media.
#[tokio::test(flavor = "multi_thread")]
async fn joining_another_account_merges_the_libraries() {
    let (a, b) = (node(&format!("mj{}", rand::random::<u32>())), node(&format!("mj{}", rand::random::<u32>())));
    let (one, two) = (Account::generate(), Account::generate());
    let pa = a.start(Some(one), "A".into()).await.unwrap();
    b.start(Some(two.clone()), "B".into()).await.unwrap();
    put(&a.lib, "A的", &[("a.jpg", b"from-a")]);
    put(&b.lib, "B的", &[("b.jpg", b"from-b")]);
    assert!(b.sync_with("127.0.0.1", pa).await.is_err() || visible(&b.lib).len() == 1, "another account's device gives nothing");
    a.stop();
    let pa = a.start(Some(two), "A".into()).await.unwrap();
    b.sync_with("127.0.0.1", pa).await.unwrap();
    assert_eq!(visible(&a.lib), visible(&b.lib));
    assert_eq!(visible(&a.lib).len(), 2);
}

/// 从相册导入 travels with the media, and only what a share brought in has it.
#[tokio::test(flavor = "multi_thread")]
async fn the_album_mark_syncs() {
    let (a, b, pa) = pair().await;
    put(&a.lib, "帖子", &[("1.jpg", b"from-a-post")]);
    let share = a.lib.dir.join("share");
    std::fs::create_dir_all(&share).unwrap();
    std::fs::write(share.join("p.jpg"), crate::testutil::jpg(b"from-album")).unwrap();
    crate::import::import_loose_dir(&a.lib, &share, None, true).unwrap();
    b.sync_with("127.0.0.1", pa).await.unwrap();
    let filter = crate::library::FeedFilter { album_only: true, ..Default::default() };
    for l in [&a.lib, &b.lib] {
        let v = l.db().feed_filtered(&[], &[], crate::model::SearchScope::Both, Default::default(), &filter).unwrap();
        assert_eq!(v.len(), 1);
        assert_eq!(v[0].media_id, sha(b"from-album"));
        assert!(v[0].album);
        assert_eq!(visible(l).len(), 2);
    }
}

/// A file deleted by hand on one device (not through the app) comes back from another device
/// at the next sync, and the other device keeps its own: missing is not a deletion.
#[tokio::test(flavor = "multi_thread")]
async fn files_lost_on_one_device_come_back_from_another() {
    let (a, b, pa) = pair().await;
    put(&a.lib, "帖子", &[("1.jpg", b"one"), ("2.jpg", b"two")]);
    b.sync_with("127.0.0.1", pa).await.unwrap();
    let x = sha(b"one");
    assert!(file(&b.lib, &x).exists());
    // B loses a file outside the app
    std::fs::remove_file(file(&b.lib, &x)).unwrap();
    b.sync_with("127.0.0.1", pa).await.unwrap();
    assert!(file(&b.lib, &x).exists(), "fetched again from A");
    assert!(file(&a.lib, &x).exists(), "A keeps its file");
    assert_eq!(b.lib.db().bad_reason(&x).unwrap(), None);
    assert_eq!(visible(&a.lib).len(), 2);
    assert_eq!(visible(&b.lib).len(), 2);
}

/// Binning, permanent deletion and explicit re-download all travel between devices, and a
/// permanent deletion removes the file everywhere without it ever being requested again.
#[tokio::test(flavor = "multi_thread")]
async fn recycle_bin_syncs_and_deletion_removes_files_everywhere() {
    use crate::rules::TrashAction::*;
    let (a, b, pa) = pair().await;
    put(&a.lib, "帖子", &[("1.jpg", b"one"), ("2.jpg", b"two")]);
    b.sync_with("127.0.0.1", pa).await.unwrap();
    let x = sha(b"one");
    assert_eq!(visible(&b.lib).len(), 2);
    // B moves X to the bin: A hides it but keeps the file (it can be restored).
    assert_eq!(b.lib.trash_apply(&[x.clone()], Trash).unwrap(), 1);
    b.sync_with("127.0.0.1", pa).await.unwrap();
    assert_eq!(visible(&a.lib), vec![sha(b"two")]);
    assert_eq!(a.lib.trash_list().unwrap().len(), 1);
    assert!(file(&a.lib, &x).exists());
    // A deletes it permanently: the file disappears on both devices and is never wanted again.
    a.lib.trash_apply(&[x.clone()], Purge).unwrap();
    assert!(!file(&a.lib, &x).exists());
    b.sync_with("127.0.0.1", pa).await.unwrap();
    assert!(!file(&b.lib, &x).exists(), "deletion removed the peer's file");
    for l in [&a.lib, &b.lib] {
        assert!(l.db().wanted_blobs(100).unwrap().is_empty());
        assert_eq!(l.db().stats().unwrap().trashed, 0);
        assert!(l.trash_list().unwrap().is_empty());
    }
    // A batch import of the same file does not bring it back (and leaves no file behind)...
    let r = put(&b.lib, "帖子", &[("1.jpg", b"one")]);
    assert_eq!((r.media, r.deleted), (0, 1));
    assert!(!file(&b.lib, &x).exists() && visible(&b.lib) == vec![sha(b"two")]);
    // ...an explicit re-download does, on every device (A fetches the file again from B).
    let (id, rel) = b.lib.put_reader(&mut &crate::testutil::jpg(b"one")[..], &crate::model::MediaKind::Photo, "jpg").unwrap();
    assert!(b.lib.db().add_media(&id, "legacy:帖子", 0, &crate::model::MediaKind::Photo, &rel, true).unwrap());
    b.sync_with("127.0.0.1", pa).await.unwrap();
    assert_eq!(visible(&a.lib).len(), 2);
    assert_eq!(a.lib.check_file(&x, &blob_rel(&x, "jpg")), None, "re-fetched file is intact");
}

/// Restoring on one device while another empties the bin: the restore wins on both, and the
/// device that had already deleted the file gets a verified copy back.
#[tokio::test(flavor = "multi_thread")]
async fn restore_beats_concurrent_permanent_deletion() {
    use crate::rules::TrashAction::*;
    for restore_on_initiator in [false, true] {
        let (a, b, pa) = pair().await;
        put(&a.lib, "帖子", &[("1.jpg", b"keep me")]);
        let x = sha(b"keep me");
        b.sync_with("127.0.0.1", pa).await.unwrap();
        a.lib.trash_apply(&[x.clone()], Trash).unwrap();
        b.sync_with("127.0.0.1", pa).await.unwrap();
        // offline: one empties the bin, the other restores
        let (purger, restorer) = if restore_on_initiator { (&a, &b) } else { (&b, &a) };
        assert_eq!(purger.lib.empty_trash().unwrap(), 1);
        assert!(!file(&purger.lib, &x).exists());
        assert_eq!(restorer.lib.trash_apply(&[x.clone()], Restore).unwrap(), 1);
        b.sync_with("127.0.0.1", pa).await.unwrap();
        b.sync_with("127.0.0.1", pa).await.unwrap(); // the file travels in the second round
        for l in [&a.lib, &b.lib] {
            assert_eq!(visible(l), vec![x.clone()], "restore won");
            assert_eq!(l.check_file(&x, &blob_rel(&x, "jpg")), None);
        }
    }
}

/// A damaged local file is replaced by a peer's verified copy; a
/// peer's damaged copy is never served and never breaks the session.
#[tokio::test(flavor = "multi_thread")]
async fn damaged_files_are_detected_and_replaced_from_peers() {
    let (a, b, pa) = pair().await;
    put(&a.lib, "帖子", &[("1.jpg", b"photo x"), ("2.jpg", b"photo y")]);
    b.sync_with("127.0.0.1", pa).await.unwrap();
    let (x, y) = (sha(b"photo x"), sha(b"photo y"));
    std::fs::write(file(&a.lib, &x), b"bit rot").unwrap();   // A's X is damaged
    std::fs::remove_file(file(&b.lib, &y)).unwrap();          // B's Y is missing
    for l in [&a.lib, &b.lib] {
        let files = l.db().live_media_paths().unwrap();
        for (id, rel) in files { if l.check_file(&id, &rel).is_some() { l.report_bad(&id).unwrap(); } }
        assert_eq!(l.db().stats().unwrap().bad, 1);
    }
    let flagged: Vec<_> = a.lib.db().feed_filtered(&[], &[], crate::model::SearchScope::Both, Default::default(), &Default::default()).unwrap().into_iter().filter(|i| i.bad.is_some()).collect();
    assert_eq!((flagged.len(), flagged[0].bad.as_deref()), (1, Some("hash")));
    b.sync_with("127.0.0.1", pa).await.unwrap();
    for l in [&a.lib, &b.lib] {
        assert_eq!(l.check_file(&x, &blob_rel(&x, "jpg")), None);
        assert_eq!(l.check_file(&y, &blob_rel(&y, "jpg")), None);
        assert_eq!(l.db().stats().unwrap().bad, 0, "repaired copies cleared the damage records");
    }
    // Peers report each other's clocks; same machine, so no warning.
    let p = a.status().peers.into_iter().next().unwrap();
    assert!(p.clock_skew_ms.unwrap().abs() < 5000 && !p.clock_warning);
}

#[tokio::test(flavor = "multi_thread")]
async fn device_without_account_refuses_sync() {
    let (a, b) = (node("na"), node("nb"));
    let pa = a.start(None, "A".into()).await.unwrap();
    b.start(Some(Account::generate()), "B".into()).await.unwrap();
    assert!(b.sync_with("127.0.0.1", pa).await.is_err());
}
