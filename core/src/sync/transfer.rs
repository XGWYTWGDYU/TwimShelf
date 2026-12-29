//! Originals between devices: those a session asks for and serves, and one fetched on demand.
use super::*;

pub(super) const CHUNK: usize = 256 << 10;

/// Live progress of media being received in the current sessions.
#[derive(Debug, Clone, Serialize, Default)]
pub struct Transfer {
    /// Files received / wanted in this round.
    pub received: u64,
    pub total: u64,
    /// Total size of this round (known once the sender's plan arrives; 0 before).
    pub total_bytes: u64,
    /// Bytes received in this round (including the file in flight).
    pub bytes: u64,
    /// Size and progress of the file currently arriving.
    pub current_size: u64,
    pub current_done: u64,
    /// Absolute path of the most recently stored media (for previews).
    pub last_path: Option<String>,
}

/// One original fetched on demand (`SyncNode::ensure`), as `ensure_status` reports it.
#[derive(Debug, Default)]
pub struct Ensure { pub progress: FetchProgress, state: Mutex<EnsureState> }

#[derive(Debug, Clone, Default, Serialize, PartialEq, Eq)]
#[serde(tag = "state", rename_all = "snake_case")]
pub enum EnsureState {
    #[default]
    Running,
    /// The original is here.
    Done,
    /// No reachable device had it (or all sent a wrong file).
    Unavailable,
    Cancelled,
    Failed { error: String },
}

/// `ensure_status`: the state and, while running, the bytes.
#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct EnsureStatus { #[serde(flatten)] pub state: EnsureState, pub size: u64, pub done: u64 }

/// Progress of one original fetched on demand, and a way to stop it.
#[derive(Debug, Default)]
pub struct FetchProgress { pub size: AtomicU64, pub done: AtomicU64, pub cancel: std::sync::atomic::AtomicBool }

/// No answer for this long while fetching an original: the device is given up for this attempt
/// (the next address, or "could not fetch" with Retry), instead of waiting on a dead connection.
const FETCH_STALL: Duration = Duration::from_secs(30);

/// One frame of an on-demand fetch, given up on cancel or after `FETCH_STALL` of silence. The read
/// is kept (not restarted) while waiting, so a frame is never cut; on giving up the channel goes.
async fn fetch_recv(ch: &mut Channel, progress: &FetchProgress) -> anyhow::Result<Vec<u8>> {
    let started = std::time::Instant::now();
    let read = ch.recv_raw();
    tokio::pin!(read);
    loop {
        if progress.cancel.load(Ordering::SeqCst) { bail!(tr!("common.cancelled")); }
        tokio::select! {
            r = &mut read => return r,
            _ = tokio::time::sleep(Duration::from_millis(250)) => {
                if started.elapsed() > FETCH_STALL { bail!(tr!("sync.timeout")); }
            }
        }
    }
}

impl SyncNode {
    pub(super) async fn request_blobs(&self, ch: &mut Channel) -> anyhow::Result<bool> {
        // skip files another session is already fetching, and claim these until this ends
        let wanted = {
            let mut claimed = self.claimed.lock().unwrap();
            let all = self.lib.db().wanted_blobs(5000 + claimed.len() as i64)?;
            let mine: Vec<(String, String)> = all.into_iter().filter(|(id, _)| !claimed.contains(id)).take(5000).collect();
            claimed.extend(mine.iter().map(|(id, _)| id.clone()));
            mine
        };
        let claims = Claims(&self.claimed, wanted.iter().map(|(id, _)| id.clone()).collect());
        self.want(ch, wanted, claims, None).await
    }

    /// Asks for these files (claimed by this session) and stores what comes. `reserved`: the sizes
    /// the peer said, and the room the caller already reserved for all of them.
    pub(super) async fn want(&self, ch: &mut Channel, wanted: Vec<(String, String)>, claims: Claims<'_>, reserved: Option<(&HashMap<String, u64>, &Reserved)>) -> anyhow::Result<bool> {
        let total = wanted.len() as u64;
        let asked: HashSet<String> = wanted.iter().map(|(id, _)| id.clone()).collect();
        ch.send(&Msg::Want { blobs: wanted }).await?;
        let mut got = false;
        if total > 0 {
            // another session receiving at the same time: one progress for both
            let mut t = self.transfer.lock().unwrap();
            match t.as_mut() { Some(t) => t.total += total, None => *t = Some(Transfer { total, ..Default::default() }) }
        }
        let mut since_notice = 0u32;
        let mut last_notice = Instant::now();
        let result = self.receive_blobs(ch, &asked, reserved, &mut got, &mut since_notice, &mut last_notice).await;
        drop(claims);
        if self.claimed.lock().unwrap().is_empty() { *self.transfer.lock().unwrap() = None; }
        if got { self.changes.fetch_add(1, Ordering::SeqCst); }
        result.map(|_| got)
    }

    pub(super) async fn receive_blobs(&self, ch: &mut Channel, asked: &HashSet<String>, all: Option<(&HashMap<String, u64>, &Reserved)>, got: &mut bool, since_notice: &mut u32, last_notice: &mut Instant) -> anyhow::Result<()> {
        // a peer that sent its plan counted only the files it has: its NoBlobs are already out
        let mut planned = false;
        // what the peer still sends, once it said how much that is
        let mut coming: Option<u64> = None;
        loop {
            match ch.recv().await? {
                Msg::Blob { id, ext, size } => {
                    // only files this device asked for, with a well-formed name
                    if !asked.contains(&id) || !crate::rules::valid_blob_id(id.as_bytes()) || !crate::rules::valid_ext(ext.as_bytes()) { bail!("protocol: unrequested file"); }
                    if let Some(n) = coming.as_mut() { *n = n.saturating_sub(size); }
                    // a device that removes originals takes only what it has room for (asked each
                    // time: the role or the limit may have changed since the file was asked for)
                    let reserved = match all.filter(|(sizes, _)| sizes.get(&id) == Some(&size)) {
                        Some((_, r)) => self.still_fits(size).await?.then(|| r.take(size)),
                        None => { let evict = !self.lib.db().has_preview(&id)?; self.reserve(size, evict).await? }
                    };
                    let Some(reserved) = reserved else {
                        self.drop_blob(ch, &id, size, coming).await?;
                        if let Some(t) = self.transfer.lock().unwrap().as_mut() { t.total = t.total.saturating_sub(1); }
                        continue;
                    };
                    let tmp = self.lib.tmp_path();
                    let _cleanup = crate::library::TempFile(tmp.clone());
                    let mut f = tokio::fs::File::create(&tmp).await?;
                    let mut h = Sha256::new();
                    let mut head: Vec<u8> = Vec::with_capacity(16);
                    let mut left = size;
                    if let Some(t) = self.transfer.lock().unwrap().as_mut() { t.current_size = size; t.current_done = 0; }
                    while left > 0 {
                        let c = ch.recv_raw().await?;
                        if c.is_empty() || c.len() as u64 > left { bail!("protocol: invalid blob chunk"); }
                        if head.len() < 16 { head.extend_from_slice(&c[..c.len().min(16 - head.len())]); }
                        h.update(&c);
                        f.write_all(&c).await?;
                        left -= c.len() as u64;
                        if let Some(t) = self.transfer.lock().unwrap().as_mut() { t.current_done += c.len() as u64; t.bytes += c.len() as u64; }
                    }
                    f.sync_all().await?;
                    drop(f);
                    if hex::encode(h.finalize()) != id {
                        // The peer's copy is damaged: skip just this file (another peer may have it).
                        let _ = tokio::fs::remove_file(&tmp).await;
                        if let Some(t) = self.transfer.lock().unwrap().as_mut() { t.total = t.total.saturating_sub(1); }
                        self.lib.diag("sync_peer_file_rejected", serde_json::json!({ "reason": "hash_mismatch", "bytes": size }));
                        continue;
                    }
                    // the same content check as downloads and imports
                    let photo = self.lib.db().wanted_is_photo(&id)?.unwrap_or(true);
                    let sn = crate::rules::sniff(&head);
                    if !crate::rules::sniff_ok(sn, photo) {
                        let _ = tokio::fs::remove_file(&tmp).await;
                        if let Some(t) = self.transfer.lock().unwrap().as_mut() { t.total = t.total.saturating_sub(1); }
                        self.lib.diag("sync_peer_file_rejected", serde_json::json!({ "reason": "not_media", "bytes": size }));
                        self.lib.db_at(ch.epoch)?.give_up_blob(&id)?;
                        continue;
                    }
                    let epoch = ch.epoch;
                    if self.lib.epoch() != epoch { let _ = tokio::fs::remove_file(&tmp).await; bail!(tr!("library.wiped")); }
                    let stored_path;
                    {
                        let _account = self.account.lock().unwrap();
                        ch.check()?;
                        let db = self.lib.db_at(epoch)?;
                        if db.trash_reg(&id)?.state == crate::rules::PURGED { continue; }
                        // The sender may keep this content under another extension. Store it
                        // under our requested path so existing rows and pending rows stay valid.
                        let expected = db.wanted_extension(&id)?;
                        let Some(expected) = expected else { continue };
                        stored_path = self.lib.commit_tmp_locked(&db, &tmp, &id, &expected)?;
                        db.blob_arrived(&id, &stored_path)?;
                    }
                    drop(reserved);
                    self.preview_stored(&id).await;
                    *got = true;
                    if let Some(t) = self.transfer.lock().unwrap().as_mut() {
                        t.received += 1;
                        t.last_path = Some(self.lib.dir.join(stored_path).to_string_lossy().into_owned());
                    }
                    // Let the UI refresh as media arrive, not only when the whole round ends.
                    *since_notice += 1;
                    if *since_notice >= 5 || last_notice.elapsed() > Duration::from_secs(2) {
                        *since_notice = 0;
                        *last_notice = Instant::now();
                        self.changes.fetch_add(1, Ordering::SeqCst);
                    }
                }
                Msg::Plan { files, bytes } => {
                    planned = true;
                    coming = Some(bytes);
                    // the files this peer has of the ones asked (another session's share stays counted)
                    if let Some(t) = self.transfer.lock().unwrap().as_mut() { t.total = t.total.saturating_sub(asked.len() as u64).saturating_add(files); t.total_bytes = t.total_bytes.saturating_add(bytes); }
                }
                Msg::NoBlob { .. } if !planned => { if let Some(t) = self.transfer.lock().unwrap().as_mut() { t.total = t.total.saturating_sub(1); } }
                Msg::NoBlob { .. } => {}
                Msg::BlobsEnd => return Ok(()),
                Msg::Busy => bail!(ALREADY_SYNCING),
                _ => bail!("protocol: blobs"),
            }
        }
    }

    fn served_blob_path(&self, id: &str, ext: &str) -> std::path::PathBuf {
        let db = self.lib.db();
        if let Ok(Some((_, _, _, path))) = db.media_row(id) {
            if crate::rules::is_blob_path(path.as_bytes()) { return self.lib.dir.join(path); }
        }
        self.lib.dir.join(blob_rel(id, ext))
    }

    pub(super) async fn serve_blobs(&self, ch: &mut Channel) -> anyhow::Result<()> {
        let blobs = match ch.recv().await? { Msg::Want { blobs } => blobs, Msg::Busy => bail!(ALREADY_SYNCING), _ => bail!("protocol: want") };
        self.serve_wanted(ch, blobs).await
    }

    pub(super) async fn serve_wanted(&self, ch: &mut Channel, blobs: Vec<(String, String)>) -> anyhow::Result<()> {
        let valid = |id: &str, ext: &str| crate::rules::valid_blob_id(id.as_bytes()) && crate::rules::valid_ext(ext.as_bytes());
        let (mut files, mut bytes) = (0u64, 0u64);
        for (id, ext) in &blobs {
            if !valid(id, ext) { continue; }
            if self.lib.db().bad_reason(id).ok().flatten().map_or(false, |r| r == "missing" || r == "hash") { continue; }
            if let Ok(m) = tokio::fs::metadata(self.served_blob_path(id, ext)).await { files += 1; bytes += m.len(); }
        }
        ch.send(&Msg::Plan { files, bytes }).await?;
        for (id, ext) in blobs {
            if !valid(&id, &ext) { continue; }
            self.send_blob(ch, id, ext).await?;
        }
        ch.send(&Msg::BlobsEnd).await
    }

    /// Sends one file as `Blob` and its chunks, or `NoBlob` when it is not here (never one known
    /// to be damaged; an offloaded original is not here either).
    async fn send_blob(&self, ch: &mut Channel, id: String, ext: String) -> anyhow::Result<()> {
        let path = self.served_blob_path(&id, &ext);
        // Never serve a file known to be damaged (the receiver would reject it anyway).
        let damaged = self.lib.db().bad_reason(&id).ok().flatten().map_or(false, |r| r == "missing" || r == "hash");
        let opened = if damaged { None } else { tokio::fs::File::open(&path).await.ok() };
        let Some(mut f) = opened else { return ch.send(&Msg::NoBlob { id }).await };
        let size = f.metadata().await?.len();
        ch.send(&Msg::Blob { id, ext, size }).await?;
        let mut buf = vec![0u8; CHUNK];
        let mut left = size;
        while left > 0 {
            let n = f.read(&mut buf[..(CHUNK as u64).min(left) as usize]).await?;
            if n == 0 { bail!("blob truncated"); }
            ch.send_raw(&buf[..n]).await?;
            left -= n as u64;
        }
        Ok(())
    }

    /// Serves originals one at a time to a device that opened a `"fetch"` connection.
    pub(super) async fn serve_fetch(&self, mut ch: Channel) -> anyhow::Result<()> {
        loop {
            match ch.recv().await {
                Ok(Msg::FetchBlob { id, ext }) => {
                    if !crate::rules::valid_blob_id(id.as_bytes()) || !crate::rules::valid_ext(ext.as_bytes()) { ch.send(&Msg::NoBlob { id }).await?; continue; }
                    self.send_blob(&mut ch, id, ext).await?;
                }
                Ok(Msg::Bye) | Err(_) => return Ok(()),
                Ok(_) => bail!("protocol: fetch"),
            }
        }
    }

    /// Fetches the original of an offloaded (or awaited) media from the first of `peers` that
    /// has it, on a connection of its own (not the background session). Checked like every file
    /// received: its hash is its id and its content is a picture or video of its kind. Returns
    /// whether the original is here now; `progress` reports bytes and stops it when cancelled.
    pub async fn fetch_original(self: &Arc<Self>, media_id: &str, peers: &[(String, u16)], progress: &FetchProgress) -> anyhow::Result<bool> {
        if !crate::rules::valid_blob_id(media_id.as_bytes()) { bail!("invalid media id"); }
        let ext = {
            let db = self.lib.db();
            match db.residency(media_id)? {
                Some(crate::offload::Residency::Present | crate::offload::Residency::Marked) => return Ok(true),
                Some(crate::offload::Residency::Offloaded | crate::offload::Residency::Wanted) => {}
                _ => bail!(tr!("repair.notFound")),
            }
            db.wanted_extension(media_id)?.or(db.media_row(media_id)?.map(|r| r.3.rsplit('.').next().unwrap_or("bin").to_string())).unwrap_or_else(|| "bin".into())
        };
        let mut last_error = None;
        for (host, port) in peers {
            if progress.cancel.load(Ordering::SeqCst) { bail!(tr!("common.cancelled")); }
            match self.fetch_from(media_id, &ext, host, *port, progress).await {
                Ok(true) => return Ok(true),
                Ok(false) => {}
                Err(e) if progress.cancel.load(Ordering::SeqCst) => return Err(e),
                Err(e) => last_error = Some(e),
            }
        }
        match last_error { Some(e) => Err(e), None => Ok(false) }
    }

    /// Starts fetching a media's original from the devices this node synced with recently (the
    /// most recent first), unless that is already running. Follow it with `ensure_status`.
    pub fn ensure(self: &Arc<Self>, media_id: &str) -> anyhow::Result<()> {
        if !crate::rules::valid_blob_id(media_id.as_bytes()) { bail!("invalid media id"); }
        let e = {
            let mut m = self.ensures.lock().unwrap();
            if let Some(e) = m.get(media_id) { if *e.state.lock().unwrap() == EnsureState::Running { return Ok(()); } }
            let e = Arc::new(Ensure::default());
            m.insert(media_id.to_string(), e.clone());
            e
        };
        let (n, id, peers) = (self.clone(), media_id.to_string(), self.recent_addrs.lock().unwrap().clone());
        tokio::spawn(async move {
            let r = n.fetch_original(&id, &peers, &e.progress).await;
            *e.state.lock().unwrap() = match r {
                Ok(true) => EnsureState::Done,
                Ok(false) => EnsureState::Unavailable,
                Err(_) if e.progress.cancel.load(Ordering::SeqCst) => EnsureState::Cancelled,
                Err(err) => EnsureState::Failed { error: crate::record::scrub(&format!("{err:#}")) },
            };
        });
        Ok(())
    }

    /// Where a fetch started by `ensure` is; None when none was started.
    pub fn ensure_status(&self, media_id: &str) -> Option<EnsureStatus> {
        let m = self.ensures.lock().unwrap();
        let e = m.get(media_id)?;
        let state = e.state.lock().unwrap().clone();
        Some(EnsureStatus { state, size: e.progress.size.load(Ordering::SeqCst), done: e.progress.done.load(Ordering::SeqCst) })
    }

    /// Stops a fetch started by `ensure` (the partial file is removed).
    pub fn ensure_cancel(&self, media_id: &str) {
        if let Some(e) = self.ensures.lock().unwrap().get(media_id) { e.progress.cancel.store(true, Ordering::SeqCst); }
    }

    async fn fetch_from(&self, id: &str, ext: &str, host: &str, port: u16, progress: &FetchProgress) -> anyhow::Result<bool> {
        let mut ch = self.connect_auth(host, port, "fetch").await?;
        ch.send(&Msg::FetchBlob { id: id.into(), ext: ext.into() }).await?;
        let size = match serde_json::from_slice(&fetch_recv(&mut ch, progress).await?)? {
            Msg::Blob { id: got, size, .. } if got == id => size,
            Msg::NoBlob { .. } => { let _ = ch.send(&Msg::Bye).await; return Ok(false); }
            _ => bail!("protocol: fetch"),
        };
        progress.size.store(size, Ordering::SeqCst);
        progress.done.store(0, Ordering::SeqCst);
        let tmp = self.lib.tmp_path();
        let _cleanup = crate::library::TempFile(tmp.clone());
        let mut f = tokio::fs::File::create(&tmp).await?;
        let mut h = Sha256::new();
        let mut head: Vec<u8> = Vec::with_capacity(16);
        let mut left = size;
        while left > 0 {
            let c = fetch_recv(&mut ch, progress).await?;
            if c.is_empty() || c.len() as u64 > left { bail!("protocol: invalid blob chunk"); }
            if head.len() < 16 { head.extend_from_slice(&c[..c.len().min(16 - head.len())]); }
            h.update(&c);
            f.write_all(&c).await?;
            left -= c.len() as u64;
            progress.done.fetch_add(c.len() as u64, Ordering::SeqCst);
        }
        f.sync_all().await?;
        drop(f);
        let _ = ch.send(&Msg::Bye).await;
        if hex::encode(h.finalize()) != id {
            self.lib.diag("sync_peer_file_rejected", serde_json::json!({ "reason": "hash_mismatch", "bytes": size }));
            return Ok(false);
        }
        let photo = self.lib.db().wanted_is_photo(id)?.unwrap_or(true);
        if !crate::rules::sniff_ok(crate::rules::sniff(&head), photo) {
            self.lib.diag("sync_peer_file_rejected", serde_json::json!({ "reason": "not_media", "bytes": size }));
            return Ok(false);
        }
        {
            let _account = self.account.lock().unwrap();
            ch.check()?;
            let db = self.lib.db_at(ch.epoch)?;
            if db.trash_reg(id)?.state == crate::rules::PURGED { return Ok(false); }
            let stored = self.lib.commit_tmp_locked(&db, &tmp, id, ext)?;
            db.blob_arrived(id, &stored)?;
            // asked for now: the least recently used, it would be the first removed again
            let _ = db.note_used(id, now_ms());
        }
        self.preview_stored(id).await;
        self.changes.fetch_add(1, Ordering::SeqCst);
        Ok(true)
    }
}
