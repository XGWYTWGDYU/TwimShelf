#[tokio::test]
async fn channel_nonce_exhaustion_rejects_send_and_receive() {
    use super::*;
    let (a, b) = tokio::io::duplex(1024);
    let (tx, rx) = session_keys(&[7; 32], &[1; 32], &[2; 32]);
    let (_revision, revoked) = tokio::sync::watch::channel(0);
    let mut sender = Channel { s: Box::new(a), tx: tx.clone(), rx: rx.clone(),
        tx_n: u64::MAX - 1, rx_n: 0, epoch: 0, revoked: revoked.clone(), handshake_skew_ms: None, handshake_done_ms: 0 };
    let mut receiver = Channel { s: Box::new(b), tx: rx, rx: tx,
        tx_n: 0, rx_n: u64::MAX - 1, epoch: 0, revoked, handshake_skew_ms: None, handshake_done_ms: 0 };
    sender.send_raw(b"last permitted nonce").await.unwrap();
    assert_eq!(receiver.recv_raw().await.unwrap(), b"last permitted nonce");
    for _ in 0..2 {
        assert!(sender.send_raw(b"must not wrap").await.unwrap_err().to_string().contains("nonce exhausted"));
        // Reject before waiting for a frame, even while the peer is still connected.
        let err = tokio::time::timeout(Duration::from_secs(1), receiver.recv_raw()).await.unwrap().unwrap_err();
        assert!(err.to_string().contains("nonce exhausted"));
        assert_eq!((sender.tx_n, receiver.rx_n), (u64::MAX, u64::MAX));
    }
}
use super::*;
use crate::model::{Origin, SearchScope};
use crate::library::FeedRequest;

fn lib(name: &str) -> Arc<Library> {
    let d = std::env::temp_dir().join(format!("tl-sync-{}-{}", name, std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    Arc::new(Library::open(&d).unwrap())
}
fn seed(l: &Library, folder: &str, bytes: &[u8]) {
    let src = l.dir.join("src").join(folder);
    std::fs::create_dir_all(&src).unwrap();
    std::fs::write(src.join("1.jpg"), crate::testutil::jpg(bytes)).unwrap();
    l.import_legacy_dir(&l.dir.join("src")).unwrap();
    std::fs::remove_dir_all(l.dir.join("src")).unwrap();
}
fn feed(l: &Library, terms: &[&str]) -> Vec<crate::library::FeedItem> {
    l.feed(&FeedRequest { whole_posts: false, newest_first: false, sort: Default::default(), terms: terms.iter().map(|s| s.to_string()).collect(), scope: SearchScope::Both, seed: Some(0), fields: Default::default(), filter: Default::default() }).unwrap()
}

#[tokio::test(flavor = "multi_thread")]
async fn pair_then_three_devices_converge() {
    let (la, lb, lc) = (lib("a"), lib("b"), lib("c"));
    seed(&la, "来自A", b"photo-a");
    seed(&lb, "来自B", b"photo-b");
    let a_media = feed(&la, &[])[0].media_id.clone();
    la.tag(&a_media, "白墙", Origin::AI).unwrap();

    let (a, b, c) = (SyncNode::new(la.clone()), SyncNode::new(lb.clone()), SyncNode::new(lc.clone()));
    let pa = a.start(Some(Account::generate()), "A".into()).await.unwrap();
    let pb = b.start(None, "B".into()).await.unwrap();
    c.start(None, "C".into()).await.unwrap();

    // Wrong code fails, right code pairs B with A.
    let code = a.begin_pairing().unwrap();
    let wrong = if code == "000000" { "111111" } else { "000000" };
    assert!(b.do_join("127.0.0.1", pa, wrong).await.is_err());
    let acct = b.do_join("127.0.0.1", pa, &code).await.unwrap();
    assert_eq!(acct.id, a.account().unwrap().id);
    *b.account.lock().unwrap() = Some(acct.clone());
    // The code is single-use.
    assert!(c.do_join("127.0.0.1", pa, &code).await.is_err());

    b.sync_with("127.0.0.1", pa).await.unwrap();
    assert_eq!(feed(&la, &[]).len(), 2);
    assert_eq!(feed(&lb, &[]).len(), 2);
    assert_eq!(feed(&lb, &["白墙"]).len(), 1, "tag synced");

    // C joins via B (any paired device can admit new ones) and syncs only with B.
    let code_b = b.begin_pairing().unwrap();
    let acct_c = c.do_join("127.0.0.1", pb, &code_b).await.unwrap();
    *c.account.lock().unwrap() = Some(acct_c);
    c.sync_with("127.0.0.1", pb).await.unwrap();
    assert_eq!(feed(&lc, &[]).len(), 2, "A's media reaches C through B");
    assert_eq!(feed(&lc, &["白墙"]).len(), 1);

    // Endorse on C, remove on A concurrently-ish; after gossip all agree.
    lc.tag(&a_media, "白墙", Origin::USER).unwrap();
    c.sync_with("127.0.0.1", pb).await.unwrap();
    b.sync_with("127.0.0.1", pa).await.unwrap();
    let origin = |l: &Library| feed(l, &["白墙"]).first().map(|i| i.tags[0].origin).unwrap_or(0);
    assert_eq!((origin(&la), origin(&lb), origin(&lc)), (3, 3, 3));

    // AI provenance and analysed-by records travel too.
    la.apply_ai_tags(&a_media, "qwen-2b", &["天空".into()], false).unwrap();
    b.sync_with("127.0.0.1", pa).await.unwrap();
    c.sync_with("127.0.0.1", pb).await.unwrap();
    let sky = feed(&lc, &["天空"]);
    assert_eq!(sky.len(), 1);
    assert_eq!(sky[0].tags.iter().find(|t| t.label == "天空").unwrap().models, vec!["qwen-2b".to_string()]);
    assert!(lc.db().media_needing_ai(10).unwrap().iter().all(|m| m.media_id != a_media), "C does not re-analyse A's media");
    // Re-tag with replace on C drops the unendorsed AI tag everywhere but keeps the endorsed one.
    lc.apply_ai_tags(&a_media, "qwen-8b", &["海".into()], true).unwrap();
    c.sync_with("127.0.0.1", pb).await.unwrap();
    b.sync_with("127.0.0.1", pa).await.unwrap();
    assert!(feed(&la, &["天空"]).is_empty(), "removal synced to A");
    assert_eq!(feed(&la, &["白墙"]).len(), 1, "endorsed tag kept");
    assert_eq!(feed(&la, &["海"]).len(), 1);

    // An unpaired device with a different account is rejected.
    let stranger = SyncNode::new(lib("d"));
    stranger.start(Some(Account::generate()), "D".into()).await.unwrap();
    assert!(stranger.sync_with("127.0.0.1", pa).await.is_err());
    assert_eq!(feed(&la, &[]).len(), 2);
}
