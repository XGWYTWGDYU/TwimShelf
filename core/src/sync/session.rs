//! One session with another device: who it is, the changes each lacks, then the files (`transfer`,
//! `receive`) and the confirmations (`confirm`).
use super::*;

/// Batches of ops are cut at this many bytes as well as OPS_BATCH ops.
const OPS_BYTES: usize = 4 << 20;

const OPS_BATCH: usize = 2000;

pub(super) const ALREADY_SYNCING: &str = "already syncing with this device";

fn is_no_room(e: &anyhow::Error) -> bool { format!("{e:#}").contains(NO_ROOM) }

fn is_busy(e: &anyhow::Error) -> bool { format!("{e:#}").contains(ALREADY_SYNCING) }

impl SyncNode {
    /// One sync session over any wire, with fixed keys (the handshake is tested separately): the
    /// deterministic simulation tests run sessions between libraries over in-memory pipes with
    /// injected faults. Not used by the app.
    #[doc(hidden)]
    pub async fn simulated_session<W: Wire + 'static>(self: &Arc<Self>, wire: W, initiator: bool) -> anyhow::Result<()> {
        let (i2r, r2i) = session_keys(&[7u8; 32], &[1u8; 32], &[2u8; 32]);
        let (tx, rx) = if initiator { (i2r, r2i) } else { (r2i, i2r) };
        let ch = Channel { s: Box::new(wire), tx, rx, tx_n: 0, rx_n: 0, epoch: self.lib.epoch(), revoked: self.account_revision.subscribe(), handshake_skew_ms: None, handshake_done_ms: now_ms() };
        self.run_session(ch, initiator, "simulated".into()).await
    }

    /// Syncs with one peer; concurrent requests for the same address are coalesced.
    pub async fn sync_with(self: &Arc<Self>, host: &str, port: u16) -> anyhow::Result<()> {
        let acct = self.account().ok_or_else(|| anyhow!(tr!("sync.notJoined")))?;
        let key = format!("{host}:{port}");
        if !self.active.lock().unwrap().insert(key.clone()) { return Ok(()); }
        // removed on every exit, panics included (a stuck entry would silently block this address)
        struct Active<'a>(&'a Mutex<HashSet<String>>, String);
        impl Drop for Active<'_> { fn drop(&mut self) { if let Ok(mut a) = self.0.lock() { a.remove(&self.1); } } }
        let _active = Active(&self.active, key.clone());
        let _ = &acct;
        let r = tokio::time::timeout(Duration::from_secs(3600), async {
            let ch = self.connect_auth(host, port, "sync").await?;
            self.run_session(ch, true, key.clone()).await
        }).await.unwrap_or_else(|_| Err(anyhow!(tr!("sync.syncTimeout"))));
        if r.is_ok() {
            let mut a = self.recent_addrs.lock().unwrap();
            a.retain(|(h, p)| !(h == host && *p == port));
            a.insert(0, (host.to_string(), port));
            a.truncate(16);
        }
        let mut failed = self.failed.lock().unwrap();
        match &r {
            Ok(()) => { failed.remove(&key); }
            // the other device started the same session first: not a failure
            Err(e) if is_busy(e) || is_no_room(e) => {}
            Err(e) => { failed.insert(key.clone(), crate::record::scrub(&format!("{e:#}"))); }
        }
        drop(failed);
        r
    }

    pub(super) async fn run_session(&self, ch: Channel, initiator: bool, addr: String) -> anyhow::Result<()> {
        let result = self.session(ch, initiator, addr).await;
        // new confirmations or new media may let the space policy act (optimize storage), after a
        // session that failed too, wherever it did: a disk that is full must not stay so (it can
        // stop a session before the first message)
        let full = matches!(&result, Err(e) if Library::is_disk_full(e));
        self.offload_pass(self.room.short.swap(false, Ordering::SeqCst) || full).await;
        result
    }

    async fn session(&self, mut ch: Channel, initiator: bool, addr: String) -> anyhow::Result<()> {
        // a wipe during the session stops it at its next write (see `Library::db_at`)
        ch.check()?;
        let my_vv = {
            let _account = self.account.lock().unwrap();
            ch.check()?;
            let db = self.lib.db_at(ch.epoch)?;
            let applied = db.retry_pending_ops(|id, ext| self.lib.dir.join(blob_rel(id, ext)).exists())?;
            if applied > 0 { self.changes.fetch_add(1, Ordering::SeqCst); }
            // files gone from this device are asked for again below, like files never received.
            // Looking at every file holds the library and takes long on a slow disk: every ten
            // minutes at most, however many devices connect every 20 seconds.
            let due = {
                static LAST: std::sync::Mutex<Option<std::time::Instant>> = std::sync::Mutex::new(None);
                let mut last = LAST.lock().unwrap_or_else(|e| e.into_inner());
                let every = std::time::Duration::from_secs(if cfg!(test) { 0 } else { 600 });
                let due = last.map_or(true, |t| t.elapsed() >= every);
                if due { *last = Some(std::time::Instant::now()); }
                due
            };
            let missing = if due { db.note_missing_files(|p| self.lib.dir.join(p).exists())? } else { 0 };
            if missing > 0 { self.lib.diag("files_missing_refetch", serde_json::json!({ "files": missing })); self.changes.fetch_add(1, Ordering::SeqCst); }
            db.version_vector()?
        };
        self.lib.settle()?;
        let me = self.device_id();
        let name = self.device_name.lock().unwrap().clone();
        let my_offload = OffloadHello { full: self.lib.db().offload_role()?.0 == crate::offload::Role::Full, server: self.device_kind() == crate::offload::DeviceKind::Server, previews: !self.as_older.load(Ordering::SeqCst), check: !self.as_older.load(Ordering::SeqCst) };
        let my_old_id = self.lib.db().device_renewed_from()?;
        ch.send(&Msg::Hello { device: me.clone(), name, vv: my_vv, now_ms: now_ms(), instance: Some(self.instance.clone()), replaces: my_old_id, offload: Some(my_offload) }).await?;
        let Msg::Hello { device: peer, name: peer_name, vv: their_vv, now_ms: their_now, instance: their_instance, replaces: their_old_id, offload: their_offload } = ch.recv().await? else { bail!("protocol: hello") };
        let my_now = now_ms();
        // Prefer the causally RTT-bounded reading from the HMAC handshake (immune to DB scans and
        // iOS background suspension between handshake and Hello). Fall back to Msg::Hello for older
        // peers only when the elapsed time since handshake stayed within MAX_CLOCK_RTT_MS.
        let measured_skew_ms = ch.handshake_skew_ms
            .or_else(|| crate::rules::measure_clock_skew(ch.handshake_done_ms, my_now, their_now));
        if peer == me {
            // another install of this account with this very identity (a library restored from
            // this device's backup, or copied): its records and this one's would collide under one
            // id. Both sides take a new one; what each wrote before stays under the old id.
            if their_instance.as_deref().is_some_and(|t| t != self.instance) {
                let _account = self.account.lock().unwrap();
                ch.check()?;
                let new = self.lib.db_at(ch.epoch)?.renew_device_id()?;
                self.lib.diag("sync_identity_renewed", serde_json::json!({ "old": &me[..me.len().min(4)], "new": &new[..4] }));
                self.changes.fetch_add(1, Ordering::SeqCst);
                bail!(tr!("sync.identityRenewed"));
            }
            bail!("connected to self");
        }
        // One session per peer: a second concurrent session would fetch the same files twice.
        // Both sides check, and the side that finds a duplicate tells the other (two devices may
        // start a session with each other at the same moment; then both end, without an error,
        // and the next round runs one).
        if !self.peer_sessions.lock().unwrap().insert(peer.clone()) {
            let _ = ch.send(&Msg::Busy).await;
            bail!(ALREADY_SYNCING);
        }
        struct Release<'a>(&'a Mutex<HashSet<String>>, String);
        impl Drop for Release<'_> { fn drop(&mut self) { self.0.lock().unwrap().remove(&self.1); } }
        let _release = Release(&self.peer_sessions, peer.clone());
        // a peer that took a new identity: its old one is no device any more (its confirmations
        // must not count beside the new id's, as two devices)
        if let Some(old) = their_old_id.filter(|o| *o != me && *o != peer) {
            let _account = self.account.lock().unwrap();
            ch.check()?;
            self.lib.db_at(ch.epoch)?.forget_copy_peer(&old)?;
        }
        // what this authenticated peer is (its kind and role count for confirmations and switches)
        if let Some(o) = their_offload {
            let _account = self.account.lock().unwrap();
            ch.check()?;
            let db = self.lib.db_at(ch.epoch)?;
            db.copy_peer_seen(&peer, if o.server { crate::offload::DeviceKind::Server } else { crate::offload::DeviceKind::App }, now_ms())?;
            db.set_peer_full(&peer, o.full)?;
        }
        let have = their_offload.is_some();
        let rounds = my_offload.previews && their_offload.is_some_and(|o| o.previews);
        // before anything is written here: a full disk that stops the session at its first write
        // can still be freed by what was checked (`offloader::checked_enough`)
        let check = my_offload.check && their_offload.is_some_and(|o| o.check);
        let mut changed = false;
        let result: anyhow::Result<()> = crate::record::begin(&self.lib.dir, "sync", "session", crate::record::Keep::Failure).run_async(async {
            if check { self.check_round(&mut ch, &peer, initiator).await?; }
            if initiator {
                self.send_ops(&mut ch, &their_vv).await?;
                changed |= self.recv_ops(&mut ch).await?;
                changed |= self.request_media(&mut ch, &peer, rounds).await?;
                self.serve_media(&mut ch, rounds).await?;
                if have { self.ask_have(&mut ch, &peer).await?; self.answer_have(&mut ch).await?; }
                // and again for what was confirmed in this session
                if check { self.check_round(&mut ch, &peer, initiator).await?; }
                // Wait until the responder has stored everything before reporting success.
                match ch.recv().await? { Msg::Bye => {} Msg::Busy => bail!(ALREADY_SYNCING), _ => bail!("protocol: bye") }
            } else {
                changed |= self.recv_ops(&mut ch).await?;
                self.send_ops(&mut ch, &their_vv).await?;
                self.serve_media(&mut ch, rounds).await?;
                changed |= self.request_media(&mut ch, &peer, rounds).await?;
                if have { self.answer_have(&mut ch).await?; self.ask_have(&mut ch, &peer).await?; }
                if check { self.check_round(&mut ch, &peer, initiator).await?; }
                ch.send(&Msg::Bye).await?;
            }
            Ok(())
        }).await;
        if changed { self.changes.fetch_add(1, Ordering::SeqCst); }
        // the other device was already in a session with this one: nothing went wrong
        let busy = matches!(&result, Err(e) if is_busy(e) || is_no_room(e));
        {
            // (a block, not drop(): the lock must visibly end before the await below)
            let mut peers = self.peers.lock().unwrap();
            let p = peers.entry(peer.clone()).or_default();
            p.device = peer; p.name = peer_name; p.addr = addr;
            p.keeps_originals = their_offload.map(|o| o.full);
            p.server = their_offload.is_some_and(|o| o.server);
            if let Some(skew) = measured_skew_ms {
                p.clock_skew_ms = Some(skew);
                p.clock_warning = crate::rules::skew_ms_warning(skew);
            }
            match &result { Ok(_) => { p.last_sync = now_s(); p.last_error = None; } Err(_) if busy => {} Err(e) => p.last_error = Some(format!("{e:#}")) }
        }
        if let (Err(e), false) = (&result, busy) { self.lib.diag("sync_error", serde_json::json!({ "error": crate::record::scrub(&format!("{e:#}")) })); }
        result
    }

    async fn send_ops(&self, ch: &mut Channel, their_vv: &VersionVector) -> anyhow::Result<()> {
        let mut vv = their_vv.clone();
        let upper = self.lib.db().version_vector()?;
        loop {
            let ops = self.lib.db().ops_since_until(&vv, &upper, OPS_BATCH)?;
            if ops.is_empty() { break; }
            for o in &ops { let e = vv.entry(o.device.clone()).or_insert(0); *e = crate::rules::vv_advance(*e, o.seq); }
            // cut by size too, in order (each device's ops stay in sequence across batches)
            let mut batch: Vec<LoggedOp> = vec![];
            let mut bytes = 0;
            for o in ops {
                let n = serde_json::to_vec(&o)?.len();
                if !batch.is_empty() && bytes + n > OPS_BYTES { ch.send(&Msg::Ops { ops: std::mem::take(&mut batch) }).await?; bytes = 0; }
                bytes += n;
                batch.push(o);
            }
            if !batch.is_empty() { ch.send(&Msg::Ops { ops: batch }).await?; }
        }
        ch.send(&Msg::OpsEnd).await
    }

    pub(super) async fn recv_ops(&self, ch: &mut Channel) -> anyhow::Result<bool> {
        let mut changed = false;
        let dir = self.lib.dir.clone();
        loop {
            match ch.recv().await? {
                Msg::Ops { ops } => {
                    let r = {
                        let _account = self.account.lock().unwrap();
                        ch.check()?;
                        self.lib.db_at(ch.epoch)?.apply_remote_counted(&ops, |id, ext| dir.join(blob_rel(id, ext)).exists())?
                    };
                    let n = r.applied;
                    // Each batch is already committed, even if the next read disconnects.
                    if n > 0 { self.changes.fetch_add(1, Ordering::SeqCst); }
                    // A disconnect before OpsEnd must not strand already-committed deletions.
                    self.lib.settle()?;
                    if r.refused + r.invalid > 0 {
                        self.lib.diag("sync_ops_refused", serde_json::json!({ "out_of_sequence_or_bad_device": r.refused, "invalid_media": r.invalid }));
                    }
                    // Counts per kind of change received (numbers only).
                    let mut kinds: BTreeMap<String, usize> = BTreeMap::new();
                    for o in &ops {
                        let k = match &o.op {
                            crate::oplog::Op::Post { .. } => "post".to_string(), crate::oplog::Op::Media { .. } => "media".into(),
                            crate::oplog::Op::Tag { .. } => "tag".into(), crate::oplog::Op::TagSrc { .. } => "tag_source".into(),
                            crate::oplog::Op::AiDone { .. } => "ai_done".into(),
                            crate::oplog::Op::Trash { state, .. } => format!("bin_state_{state}"),
                            crate::oplog::Op::Alias { .. } => "rename".to_string(),
                            crate::oplog::Op::Folder { .. } => "folder".to_string(),
                            crate::oplog::Op::FolderMedia { .. } => "folder_member".to_string(),
                            crate::oplog::Op::Recent { .. } => "recently_added".to_string(),
                            crate::oplog::Op::Setting { .. } => "setting".to_string(),
                            crate::oplog::Op::Album { .. } => "album".to_string(),
                            crate::oplog::Op::Favorite { .. } => "favorite".to_string(),
                            crate::oplog::Op::Added { .. } => "added_time".to_string(),
                            crate::oplog::Op::Unknown(_) => "from_newer_app_version".to_string(),
                        };
                        *kinds.entry(k).or_default() += 1;
                    }
                    self.lib.diag("sync_ops_received", serde_json::json!({ "received": ops.len(), "new": n, "by_kind": kinds }));
                    changed |= n > 0;
                }
                Msg::Busy => bail!(ALREADY_SYNCING),
                Msg::OpsEnd => {
                    // Remove files of media deleted elsewhere (state check and removal are atomic).
                    if changed { self.lib.settle()?; }
                    return Ok(changed);
                }
                _ => bail!("protocol: ops"),
            }
        }
    }
}
