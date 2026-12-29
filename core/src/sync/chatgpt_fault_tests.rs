use super::*;
#[tokio::test(flavor="multi_thread")]
async fn regression_partial_ops_no_change_notification() {
 let dir=std::env::temp_dir().join(format!("tl-audit-notify-{}",std::process::id()));
 let lib=Arc::new(Library::open(dir).unwrap());let node=SyncNode::new(lib.clone());
 let (a,b)=tokio::io::duplex(1<<20);
 let (i2r,r2i)=session_keys(&[7;32],&[1;32],&[2;32]);
 let mut peer=Channel{s:Box::new(a),tx:i2r,rx:r2i,tx_n:0,rx_n:0,epoch:0,revoked:node.account_revision.subscribe(),handshake_skew_ms:None,handshake_done_ms:0};
 let n=node.clone();let task=tokio::spawn(async move {n.simulated_session(b,false).await});
 peer.send(&Msg::Hello{device:"peer".into(),name:"peer".into(),vv:Default::default(),now_ms:now_ms(),instance: None, replaces: None, offload:None}).await.unwrap();
 let _=peer.recv().await.unwrap();
 peer.send(&Msg::Ops{ops:vec![LoggedOp{device:"peer".into(),seq:1,op:crate::oplog::Op::Setting{key:"x".into(),value:Some("new".into()),hlc:now_ms()<<16}}]}).await.unwrap();
 drop(peer);assert!(task.await.unwrap().is_err());
 assert_eq!(lib.db().setting("x").unwrap(),Some("new".into()));
 assert!(node.status().changes > 0,"committed partial sync must notify observers");
}
#[tokio::test]
async fn regression_interrupted_blob_keeps_partial_file() {
 let dir=std::env::temp_dir().join(format!("tl-audit-partial-{}",std::process::id()));
 let lib=Arc::new(Library::open(&dir).unwrap());let node=SyncNode::new(lib);
 let (a,b)=tokio::io::duplex(1<<20);
 let (i2r,r2i)=session_keys(&[7;32],&[1;32],&[2;32]);
 let mut peer=Channel{s:Box::new(a),tx:i2r.clone(),rx:r2i.clone(),tx_n:0,rx_n:0,epoch:0,revoked:node.account_revision.subscribe(),handshake_skew_ms:None,handshake_done_ms:0};
 let mut ch=Channel{s:Box::new(b),tx:r2i,rx:i2r,tx_n:0,rx_n:0,epoch:0,revoked:node.account_revision.subscribe(),handshake_skew_ms:None,handshake_done_ms:0};
 let id="a".repeat(64);
 peer.send(&Msg::Blob{id:id.clone(),ext:"jpg".into(),size:1024}).await.unwrap();
 peer.send_raw(&[1;16]).await.unwrap();drop(peer);
 let asked=HashSet::from([id]);let mut got=false;let mut count=0;let mut notice=Instant::now();
 assert!(node.receive_blobs(&mut ch,&asked,None,&mut got,&mut count,&mut notice).await.is_err());
 let files:Vec<_>=std::fs::read_dir(dir.join("tmp")).unwrap().collect();
 assert_eq!(files.len(),0,"interrupted file must be cleaned up");
}

#[tokio::test]
async fn account_switch_revokes_waiting_channel_and_blocks_writes() {
 let dir = std::env::temp_dir().join(format!("tl-revoke-{}", rand::random::<u64>()));
 let lib = Arc::new(Library::open(&dir).unwrap());
 let node = SyncNode::new(lib.clone());
 // Mark a listener as already running so start exercises account replacement
 // without binding a socket; transport is the real encrypted Channel over duplex.
 *node.port.lock().unwrap() = Some(1);
 node.start(Some(Account::generate()), "test".into()).await.unwrap();
 let (a,b) = tokio::io::duplex(1 << 20);
 let (i2r,r2i) = session_keys(&[7;32], &[1;32], &[2;32]);
 let mut ch = Channel { s: Box::new(b), tx:r2i, rx:i2r, tx_n:0, rx_n:0,
     epoch:lib.epoch(), revoked:node.account_revision.subscribe(), handshake_skew_ms: None, handshake_done_ms: 0 };
 let n = node.clone();
 let task = tokio::spawn(async move { n.recv_ops(&mut ch).await });
 tokio::task::yield_now().await;
 node.start(None, "test".into()).await.unwrap();
 assert!(tokio::time::timeout(Duration::from_secs(2), task).await.unwrap().unwrap().is_err());
 assert!(lib.db().version_vector().unwrap().is_empty());
 drop(a); drop(node); drop(lib);
 std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn clock_skew_measurement_rejects_stalled_and_detects_real_skew() {
 use crate::rules::{measure_clock_skew, skew_ms_warning, MAX_CLOCK_RTT_MS};
 let base = 1_700_000_000_000u64;
 // Normal 20ms RTT, clocks aligned -> ~0ms skew, no warning.
 let s = measure_clock_skew(base, base + 20, base + 10).unwrap();
 assert_eq!(s, 0);
 assert!(!skew_ms_warning(s));
 // Real 8-minute peer lag over a fast 10ms RTT -> accurately flagged.
 let eight_min = 8 * 60 * 1000;
 let real = measure_clock_skew(base, base + 10, base - eight_min).unwrap();
 assert_eq!(real, -(eight_min as i64) - 5);
 assert!(skew_ms_warning(real));
 // Simulated 8-minute iOS suspension between trigger and receive -> discarded (no false warning).
 assert_eq!(measure_clock_skew(base, base + eight_min, base), None);
 // Boundary: RTT right above MAX_CLOCK_RTT_MS is discarded; right at it is accepted.
 assert_eq!(measure_clock_skew(base, base + MAX_CLOCK_RTT_MS + 1, base), None);
 assert!(measure_clock_skew(base, base + MAX_CLOCK_RTT_MS, base + MAX_CLOCK_RTT_MS / 2).is_some());
 // Backwards wall clock step or missing peer timestamp -> discarded.
 assert_eq!(measure_clock_skew(base + 1000, base, base), None);
 assert_eq!(measure_clock_skew(base, base + 10, 0), None);
}

#[tokio::test]
async fn suspended_session_before_hello_does_not_false_warn_clock_skew() {
 let dir = std::env::temp_dir().join(format!("tl-skew-suspend-{}", rand::random::<u64>()));
 let lib = Arc::new(Library::open(&dir).unwrap());
 let node = SyncNode::new(lib.clone());
 let (a, b) = tokio::io::duplex(1 << 20);
 let (i2r, r2i) = session_keys(&[7; 32], &[1; 32], &[2; 32]);
 let eight_min = 8 * 60 * 1000u64;
 let now = now_ms();
 // Reproduce an 8-minute pause between handshake completion and receiving an older peer's Hello:
 // peer stamped Hello at `now - 8 min` right after handshake; local device woke up at `now`.
 let mut peer_ch = Channel { s: Box::new(a), tx: r2i, rx: i2r, tx_n: 0, rx_n: 0,
     epoch: 0, revoked: node.account_revision.subscribe(), handshake_skew_ms: None, handshake_done_ms: now - eight_min };
 let local_ch = Channel { s: Box::new(b), tx: session_keys(&[7; 32], &[1; 32], &[2; 32]).0, rx: session_keys(&[7; 32], &[1; 32], &[2; 32]).1,
     tx_n: 0, rx_n: 0, epoch: lib.epoch(), revoked: node.account_revision.subscribe(), handshake_skew_ms: None, handshake_done_ms: now - eight_min };
 let peer_task = tokio::spawn(async move {
     peer_ch.send(&Msg::Hello { device: "mac-peer".into(), name: "Mac".into(), vv: Default::default(), now_ms: now - eight_min, instance: None, replaces: None, offload: None }).await.unwrap();
     let _ = peer_ch.recv().await.unwrap(); // Hello
     let _ = peer_ch.recv().await.unwrap(); // OpsEnd
     peer_ch.send(&Msg::OpsEnd).await.unwrap();
     let _ = peer_ch.recv().await.unwrap(); // Want
     peer_ch.send(&Msg::BlobsEnd).await.unwrap();
     peer_ch.send(&Msg::Want { blobs: vec![] }).await.unwrap();
     let _ = peer_ch.recv().await.unwrap(); // BlobsEnd
     peer_ch.send(&Msg::Bye).await.unwrap();
 });
 node.run_session(local_ch, true, "127.0.0.1:1".into()).await.unwrap();
 peer_task.await.unwrap();
 let p = node.status().peers.into_iter().next().unwrap();
 assert!(!p.clock_warning, "8-minute pause before Hello must not report peer clock as 8 min slow");
 assert_eq!(p.clock_skew_ms, None);
 drop(node); drop(lib);
 std::fs::remove_dir_all(dir).unwrap();
}

#[tokio::test]
async fn genuine_clock_skew_over_fast_session_still_warns() {
 let dir = std::env::temp_dir().join(format!("tl-skew-real-{}", rand::random::<u64>()));
 let lib = Arc::new(Library::open(&dir).unwrap());
 let node = SyncNode::new(lib.clone());
 let (a, b) = tokio::io::duplex(1 << 20);
 let (i2r, r2i) = session_keys(&[7; 32], &[1; 32], &[2; 32]);
 let eight_min = 8 * 60 * 1000u64;
 let now = now_ms();
 // Fast handshake just finished (`handshake_done_ms = now`), yet peer's clock really is 8 min slow.
 let mut peer_ch = Channel { s: Box::new(a), tx: r2i, rx: i2r, tx_n: 0, rx_n: 0,
     epoch: 0, revoked: node.account_revision.subscribe(), handshake_skew_ms: None, handshake_done_ms: now };
 let local_ch = Channel { s: Box::new(b), tx: session_keys(&[7; 32], &[1; 32], &[2; 32]).0, rx: session_keys(&[7; 32], &[1; 32], &[2; 32]).1,
     tx_n: 0, rx_n: 0, epoch: lib.epoch(), revoked: node.account_revision.subscribe(), handshake_skew_ms: None, handshake_done_ms: now };
 let peer_task = tokio::spawn(async move {
     peer_ch.send(&Msg::Hello { device: "mac-peer".into(), name: "Mac".into(), vv: Default::default(), now_ms: now - eight_min, instance: None, replaces: None, offload: None }).await.unwrap();
     let _ = peer_ch.recv().await.unwrap(); // Hello
     let _ = peer_ch.recv().await.unwrap(); // OpsEnd
     peer_ch.send(&Msg::OpsEnd).await.unwrap();
     let _ = peer_ch.recv().await.unwrap(); // Want
     peer_ch.send(&Msg::BlobsEnd).await.unwrap();
     peer_ch.send(&Msg::Want { blobs: vec![] }).await.unwrap();
     let _ = peer_ch.recv().await.unwrap(); // BlobsEnd
     peer_ch.send(&Msg::Bye).await.unwrap();
 });
 node.run_session(local_ch, true, "127.0.0.1:1".into()).await.unwrap();
 peer_task.await.unwrap();
 let p = node.status().peers.into_iter().next().unwrap();
 assert!(p.clock_warning, "genuine 8-minute clock skew must still trigger warning");
 assert!((p.clock_skew_ms.unwrap() + eight_min as i64).abs() < 5000);
 drop(node); drop(lib);
 std::fs::remove_dir_all(dir).unwrap();
}
