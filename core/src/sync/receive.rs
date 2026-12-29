//! What a device that removes originals takes in during a session (优化存储): previews of
//! everything first, then originals only while its limit has room for them
//! (`offload::receive_room`). The rest stays on the devices that confirmed it and is fetched when
//! viewed. A device that keeps every original receives as it always did (`request_blobs`).
//!
//! With a peer that also knows the messages here (`OffloadHello::previews`), the asking side asks
//! as often as it likes and ends with `Enough`: confirmations, previews, sizes, then originals in
//! small batches. An older peer answers exactly one `Want` per session, with no sizes: it is asked
//! for a few files, and what turns out not to fit is read and dropped. Without its previews, the
//! originals pass through this device: each photo's preview is made as it arrives, and it goes
//! again when the next one needs its room.
//!
//! Every file coming in reserves its bytes first (`Room`), so sessions with several peers at once
//! share one limit.
use super::*;
use crate::offload::Residency;
use crate::residency::Awaited;

/// Previews asked for at a time.
const PREVIEWS_PER_ASK: usize = 100;
/// Originals asked for at a time: at least one, then as many as fit in this.
const BATCH_BYTES: u64 = 64 << 20;
const BATCH_FILES: usize = 100;
/// An older peer is asked for no more than this in a session (it says no sizes beforehand).
const OLD_PEER_FILES: usize = 200;
const OLD_PEER_BYTES: u64 = 512 << 20;
/// What a file whose size nobody said is taken to need.
const PHOTO_GUESS: u64 = 2 << 20;
const VIDEO_GUESS: u64 = 20 << 20;
/// With more than this still on the way and no room for it, the session ends instead of reading it all.
const DROP_BYTES: u64 = 64 << 20;
/// Room made beyond what is needed when originals pass through (finding
/// what may go looks at every original here: not for every file).
const SLACK_BYTES: u64 = 16 << 20;
/// How long a device is not asked again for a preview it does not have (sessions come every 20 s).
const NONE_FOR: Duration = Duration::from_secs(if cfg!(test) { 0 } else { 3600 });
/// How long the sum of the stored originals is relied on (what is stored meanwhile is added to it).
const COUNTED_FOR: Duration = Duration::from_secs(10);

/// The room shared by every session of this device.
#[derive(Default)]
pub(super) struct Room {
    /// What is here, as last counted.
    counted: tokio::sync::Mutex<Option<Counted>>,
    /// Reserved and not stored (or given up) yet.
    coming: Arc<AtomicU64>,
    /// There was no room for something: the space policy runs after the session, whenever it ran last.
    pub(super) short: std::sync::atomic::AtomicBool,
    /// For tests (`SyncNode::measure_stored`): the most bytes of originals there were right after one
    /// was stored.
    pub(super) most: Mutex<Option<u64>>,
    /// Per device: what it had no preview of, and since when that is kept.
    none: Mutex<HashMap<String, (Instant, HashSet<String>)>>,
}

/// The bytes of the originals here at a moment, and `Library::stored_in` then: what was stored since
/// is added. (What went since is not subtracted: when something does not fit, it is counted again.)
#[derive(Clone, Copy)]
struct Counted { stored: u64, stored_in: u64, at: Instant }

/// Bytes on their way in; given back when dropped (by then they are stored and counted, or not coming).
pub(super) struct Reserved(Arc<AtomicU64>, AtomicU64);
impl Reserved {
    /// The part of one file, given back on its own.
    pub(super) fn take(&self, bytes: u64) -> Reserved {
        let part = bytes.min(self.1.load(Ordering::SeqCst));
        self.1.fetch_sub(part, Ordering::SeqCst);
        Reserved(self.0.clone(), AtomicU64::new(part))
    }
}
impl Drop for Reserved { fn drop(&mut self) { self.0.fetch_sub(self.1.load(Ordering::SeqCst), Ordering::SeqCst); } }

/// Files no other session asks for meanwhile.
pub(super) struct Claims<'a>(pub(super) &'a Mutex<HashSet<String>>, pub(super) Vec<String>);
impl Drop for Claims<'_> { fn drop(&mut self) { if let Ok(mut c) = self.0.lock() { for id in &self.1 { c.remove(id); } } } }

/// A session ended because what the peer was still sending has no room here (optimize storage was
/// switched on, or its limit lowered, in the middle of it). Not a failure.
pub(super) const NO_ROOM: &str = "sync-no-room-left";

impl SyncNode {
    fn claim(&self, ids: impl Iterator<Item = String>) -> Claims<'_> {
        let mut claimed = self.claimed.lock().unwrap();
        let mine: Vec<String> = ids.filter(|id| claimed.insert(id.clone())).collect();
        Claims(&self.claimed, mine)
    }

    /// Reserves room for `bytes` of originals; with `evict`, others may go to make it (only ever by
    /// the rules for removing one). `None`: there is no room.
    pub(super) async fn reserve(&self, bytes: u64, evict: bool) -> anyhow::Result<Option<Reserved>> {
        if self.keeps_originals() { return Ok(Some(self.reserved(0))); }
        // one at a time: two sessions must not both take the last room
        let mut counted = self.room.counted.lock().await;
        if counted.is_some_and(|c| c.at.elapsed() < COUNTED_FOR) && self.fits(&counted, 0, bytes)? { return Ok(Some(self.reserved(bytes))); }
        *counted = Some(self.count(None).await?);
        if self.fits(&counted, 0, bytes)? { return Ok(Some(self.reserved(bytes))); }
        self.room.short.store(true, Ordering::SeqCst);
        if !evict { return Ok(None); }
        *counted = Some(self.count(Some(self.room.coming.load(Ordering::SeqCst).saturating_add(bytes))).await?);
        self.changes.fetch_add(1, Ordering::SeqCst);
        Ok(if self.fits(&counted, 0, bytes)? { Some(self.reserved(bytes)) } else { None })
    }

    /// Adds up the originals here; `make_room`: after removing what may go for so many bytes to come.
    async fn count(&self, make_room: Option<u64>) -> anyhow::Result<Counted> {
        let lib = self.lib.clone();
        tokio::task::spawn_blocking(move || {
            if let Some(more) = make_room {
                let slack = match crate::offload_policy::policy(&lib)? { crate::offload_policy::Policy::Target { bytes } => SLACK_BYTES.min(bytes / 10), _ => SLACK_BYTES };
                crate::offload_policy::make_room(&lib, more, slack)?;
            }
            // (read first: what is stored meanwhile counts twice rather than not at all)
            let stored_in = lib.stored_in.load(Ordering::SeqCst);
            Ok(Counted { stored: crate::offload_policy::stored_bytes(&lib)?, stored_in, at: Instant::now() })
        }).await?
    }

    /// Whether `bytes` more fit, with everything on its way in except `except` of it.
    fn fits(&self, counted: &Option<Counted>, except: u64, bytes: u64) -> anyhow::Result<bool> {
        let Some(c) = counted else { return Ok(false) };
        let since = self.lib.stored_in.load(Ordering::SeqCst).saturating_sub(c.stored_in);
        let coming = self.room.coming.load(Ordering::SeqCst).saturating_sub(except);
        let room = crate::offload_policy::room(&self.lib, c.stored.saturating_add(since), coming)?;
        Ok(crate::offload::may_request_original(Residency::Wanted, bytes, room))
    }

    /// Whether a file whose room is reserved may still come in: the limit may have changed since.
    pub(super) async fn still_fits(&self, bytes: u64) -> anyhow::Result<bool> {
        if self.keeps_originals() { return Ok(true); }
        let mut counted = self.room.counted.lock().await;
        if self.fits(&counted, bytes, bytes)? { return Ok(true); }
        *counted = Some(self.count(None).await?);
        self.fits(&counted, bytes, bytes)
    }

    fn reserved(&self, bytes: u64) -> Reserved {
        self.room.coming.fetch_add(bytes, Ordering::SeqCst);
        Reserved(self.room.coming.clone(), AtomicU64::new(bytes))
    }

    /// The room there is now, for choosing what to ask for (each file still reserves its own).
    async fn room_now(&self) -> anyhow::Result<u64> {
        let coming = self.room.coming.load(Ordering::SeqCst);
        let lib = self.lib.clone();
        tokio::task::spawn_blocking(move || { let stored = crate::offload_policy::stored_bytes(&lib)?; crate::offload_policy::room(&lib, stored, coming) }).await?
    }

    /// The files phase, asking side. `rounds`: the peer knows the messages of this module.
    pub(super) async fn request_media(&self, ch: &mut Channel, peer: &str, rounds: bool) -> anyhow::Result<bool> {
        if !rounds {
            return if self.keeps_originals() { self.request_blobs(ch).await } else { self.request_few(ch).await };
        }
        let mut got = false;
        if !self.keeps_originals() { got |= self.request_within_limit(ch, peer).await?; }
        // (also when the device went back to keeping every original in the middle of that)
        if self.keeps_originals() { got |= self.request_blobs(ch).await?; }
        ch.send(&Msg::Enough).await?;
        Ok(got)
    }

    /// The files phase, answering side.
    pub(super) async fn serve_media(&self, ch: &mut Channel, rounds: bool) -> anyhow::Result<()> {
        if !rounds { return self.serve_blobs(ch).await; }
        loop {
            match ch.recv().await? {
                Msg::Want { blobs } => self.serve_wanted(ch, blobs).await?,
                Msg::WantPreviews { ids } => self.serve_previews(ch, ids).await?,
                Msg::Sizes { ids } => {
                    if ids.len() > MAX_HAVE { bail!("protocol: too many sizes"); }
                    let mut sizes = vec![];
                    for id in ids.into_iter().filter(|id| crate::rules::valid_blob_id(id.as_bytes())) {
                        if let Some(n) = self.original_size(&id).await { sizes.push((id, n)); }
                    }
                    ch.send(&Msg::SizesReply { sizes }).await?;
                }
                Msg::Have { ids } => self.reply_have(ch, ids).await?,
                Msg::Enough => return Ok(()),
                Msg::Busy => bail!(ALREADY_SYNCING),
                _ => bail!("protocol: media"),
            }
        }
    }

    /// The size of an original this device would serve.
    async fn original_size(&self, id: &str) -> Option<u64> {
        let path = {
            let db = self.lib.db();
            if db.residency(id).ok()?? != Residency::Present || db.bad_reason(id).ok()?.is_some_and(|r| r == "hash") { return None; }
            db.media_row(id).ok()??.3
        };
        if !crate::rules::is_blob_path(path.as_bytes()) { return None; }
        tokio::fs::metadata(self.lib.dir.join(path)).await.ok().filter(|m| m.is_file()).map(|m| m.len())
    }

    async fn serve_previews(&self, ch: &mut Channel, ids: Vec<String>) -> anyhow::Result<()> {
        use futures_util::StreamExt;
        if ids.len() > PREVIEWS_PER_ASK { bail!("protocol: too many previews"); }
        // making one from a photo takes a moment: a few at once, sent in the order asked
        let at_once = std::thread::available_parallelism().map_or(1, |n| (n.get() / 2).clamp(1, 4));
        let mut made = futures_util::stream::iter(ids.into_iter().map(|id| {
            let lib = self.lib.clone();
            async move {
                if !crate::rules::valid_blob_id(id.as_bytes()) { return (id, None); }
                let asked = id.clone();
                // (one that fails is one this device does not have)
                (id, tokio::task::spawn_blocking(move || crate::previews::share(&lib, &asked).ok().flatten()).await.ok().flatten())
            }
        })).buffered(at_once);
        while let Some((id, preview)) = made.next().await {
            let Some(p) = preview else { ch.send(&Msg::NoPreview { id }).await?; continue };
            ch.send(&Msg::Preview { id, w: p.w, h: p.h, bytes: p.bytes, size: p.jpeg.len() as u64 }).await?;
            for part in p.jpeg.chunks(CHUNK) { ch.send_raw(part).await?; }
        }
        ch.send(&Msg::PreviewsEnd).await
    }

    /// Those of `ids` this device did not say it has no preview of, within the last hour.
    fn not_refused(&self, peer: &str, ids: Vec<String>) -> Vec<String> {
        let mut none = self.room.none.lock().unwrap();
        if none.get(peer).is_some_and(|(since, _)| since.elapsed() > NONE_FOR) { none.remove(peer); }
        match none.get(peer) { Some((_, no)) => ids.into_iter().filter(|id| !no.contains(id)).collect(), None => ids }
    }

    /// Asks for previews and keeps them; whether any came.
    async fn request_previews(&self, ch: &mut Channel, peer: &str, ids: Vec<String>) -> anyhow::Result<bool> {
        let mut asked: HashSet<String> = ids.iter().cloned().collect();
        ch.send(&Msg::WantPreviews { ids }).await?;
        let mut got = false;
        loop {
            match ch.recv().await? {
                Msg::Preview { id, w, h, bytes, size } => {
                    if !asked.remove(&id) { bail!("protocol: unrequested preview"); }
                    if size == 0 || size > crate::previews::MAX_BYTES { bail!("protocol: preview size"); }
                    let mut jpeg = Vec::with_capacity(size as usize);
                    while (jpeg.len() as u64) < size {
                        let c = ch.recv_raw().await?;
                        if c.is_empty() || jpeg.len() as u64 + c.len() as u64 > size { bail!("protocol: invalid preview chunk"); }
                        jpeg.extend_from_slice(&c);
                    }
                    ch.check()?;
                    let (lib, epoch) = (self.lib.clone(), ch.epoch);
                    let kept = tokio::task::spawn_blocking(move || -> anyhow::Result<bool> {
                        let tmp = lib.tmp_path();
                        let _cleanup = crate::library::TempFile(tmp.clone());
                        std::fs::write(&tmp, &jpeg)?;
                        crate::previews::store_from_peer(&lib, epoch, &id, &tmp, w, h, bytes)
                    }).await??;
                    got |= kept;
                }
                Msg::NoPreview { id } => {
                    if !asked.remove(&id) { bail!("protocol: unrequested preview"); }
                    self.room.none.lock().unwrap().entry(peer.to_string()).or_insert_with(|| (Instant::now(), HashSet::new())).1.insert(id);
                }
                Msg::PreviewsEnd => break,
                Msg::Busy => bail!(ALREADY_SYNCING),
                _ => bail!("protocol: previews"),
            }
        }
        if got { self.changes.fetch_add(1, Ordering::SeqCst); }
        Ok(got)
    }

    /// A device that removes originals, with a peer that knows the messages of this module.
    async fn request_within_limit(&self, ch: &mut Channel, peer: &str) -> anyhow::Result<bool> {
        let epoch = ch.epoch;
        // which originals the peer keeps: what may be left there, or go again after it arrived
        self.ask_have_all(ch, peer).await?;
        let mut got = false;
        let bare: Vec<String> = self.lib.db_at(epoch)?.awaited_originals()?.into_iter().filter(|a| !a.preview).map(|a| a.id).collect();
        let bare = self.not_refused(peer, bare);
        for ids in bare.chunks(PREVIEWS_PER_ASK) {
            if self.keeps_originals() { return Ok(got); }
            // previews take room too: with less than what always stays free, first originals that
            // may go make room, and without that no more previews come
            if crate::storage::free_space(&self.lib.dir).is_some_and(|f| f < crate::offload::KEEP_FREE) && self.reserve(1, true).await?.is_none() { break; }
            let mine = self.claim(ids.iter().cloned());
            if !mine.1.is_empty() { got |= self.request_previews(ch, peer, mine.1.clone()).await?; }
        }
        // which of the originals the peer has, and their sizes
        let list = self.lib.db_at(epoch)?.awaited_originals()?;
        let mut sizes: HashMap<String, u64> = HashMap::new();
        for part in list.chunks(MAX_HAVE) {
            let ids: Vec<String> = part.iter().map(|a| a.id.clone()).collect();
            let asked: HashSet<String> = ids.iter().cloned().collect();
            ch.send(&Msg::Sizes { ids }).await?;
            match ch.recv().await? {
                Msg::SizesReply { sizes: s } => sizes.extend(s.into_iter().filter(|(id, _)| asked.contains(id))),
                Msg::Busy => bail!(ALREADY_SYNCING),
                _ => bail!("protocol: sizes"),
            }
        }
        {
            let db = self.lib.db_at(epoch)?;
            let tx = db.conn().unchecked_transaction()?;
            for a in &list { if let Some(n) = sizes.get(&a.id).filter(|n| a.bytes != Some(**n)) { db.note_original_bytes(&a.id, *n)?; } }
            tx.commit()?;
        }
        let (shown, bare): (Vec<Awaited>, Vec<Awaited>) = list.into_iter().filter(|a| sizes.contains_key(&a.id)).partition(|a| a.preview);
        // those with a preview while there is room, the newest first; one too large for what is
        // left is passed over
        let mut shown: std::collections::VecDeque<Awaited> = shown.into();
        while !shown.is_empty() && !self.keeps_originals() {
            let mut room = self.room_now().await?.min(BATCH_BYTES.max(shown.iter().map(|a| sizes[&a.id]).min().unwrap_or(0)));
            let mut batch = vec![];
            let mut rest = std::collections::VecDeque::new();
            for a in shown.drain(..) {
                let n = sizes[&a.id];
                if batch.len() < BATCH_FILES && n <= room { room -= n; batch.push(a); } else { rest.push_back(a); }
            }
            shown = rest;
            if batch.is_empty() {
                // nothing fits a whole batch: the next one alone, if there is room for it
                let real = self.room_now().await?;
                let Some(i) = shown.iter().position(|a| sizes[&a.id] <= real) else { break };
                batch.push(shown.remove(i).expect("just found"));
            }
            let total = batch.iter().map(|a| sizes[&a.id]).sum();
            let Some(reserved) = self.reserve(total, false).await? else { break };
            got |= self.request_batch(ch, batch, Some((&sizes, &reserved))).await?;
        }
        if !shown.is_empty() { self.room.short.store(true, Ordering::SeqCst); }
        // those the peer has no preview of: they pass through, in small amounts
        let mut bare: std::collections::VecDeque<Awaited> = bare.into();
        let mut refused = 0;
        while let Some(first) = bare.pop_front() {
            if self.keeps_originals() { break; }
            let mut batch = vec![first];
            let mut total = sizes[&batch[0].id];
            let most = match crate::offload_policy::policy(&self.lib)? { crate::offload_policy::Policy::Target { bytes } => BATCH_BYTES.min(bytes / 4), _ => BATCH_BYTES };
            while batch.len() < BATCH_FILES {
                let Some(n) = bare.front().map(|a| sizes[&a.id]) else { break };
                if total + n > most { break; }
                total += n;
                batch.push(bare.pop_front().expect("just seen"));
            }
            let reserved = match self.reserve(total, true).await? {
                Some(r) => r,
                None => {
                    // not all of them: the first alone, and after a few without room no more
                    bare.extend(batch.drain(1..));
                    match self.reserve(sizes[&batch[0].id], true).await? { Some(r) => r, None => { refused += 1; if refused >= 3 { break; } continue; } }
                }
            };
            got |= self.request_batch(ch, batch, Some((&sizes, &reserved))).await?;
        }
        Ok(got)
    }

    /// A device that removes originals, with an older peer: one `Want` of a few files.
    async fn request_few(&self, ch: &mut Channel) -> anyhow::Result<bool> {
        let (list, confirmed) = {
            let db = self.lib.db_at(ch.epoch)?;
            let list = db.awaited_originals()?;
            let mut confirmed = HashSet::new();
            for a in list.iter().filter(|a| !a.preview && !a.video) { if db.enough_copies(&a.id, now_ms())? { confirmed.insert(a.id.clone()); } }
            (list, confirmed)
        };
        let need = |a: &Awaited| a.bytes.unwrap_or(if a.video { VIDEO_GUESS } else { PHOTO_GUESS });
        let room = self.room_now().await?;
        // what stays here takes room; a confirmed photo without a preview passes through
        let (mut held, mut total) = (0u64, 0u64);
        let mut batch: Vec<Awaited> = vec![];
        // the largest known one that would pass through: if others cannot make room for it, it
        // would only be read and dropped
        let largest = list.iter().filter(|a| confirmed.contains(&a.id)).filter_map(|a| a.bytes).filter(|n| *n <= OLD_PEER_BYTES).max().unwrap_or(0);
        let largest = if self.reserve(largest, true).await?.is_some() { largest.max(room) } else { room };
        // those without a preview first: until they came once they cannot be shown
        for a in list.iter().filter(|a| !a.preview).chain(list.iter().filter(|a| a.preview)) {
            if batch.len() >= OLD_PEER_FILES { break; }
            let n = need(a);
            if !batch.is_empty() && total + n > OLD_PEER_BYTES { break; }
            let passes = confirmed.contains(&a.id) && a.bytes.map_or(true, |b| b <= largest);
            // one file whose size nobody said is always worth a try while there is any room: the
            // peer says it with the file
            let probe = batch.is_empty() && a.bytes.is_none() && room > 0;
            if !passes && held + n > room && !probe { continue; }
            if !passes { held += n; }
            total += n;
            batch.push(a.clone());
        }
        if batch.len() < list.len() { self.room.short.store(true, Ordering::SeqCst); }
        self.request_batch(ch, batch, None).await
    }

    /// One `Want` and its files. `reserved`: the sizes the peer said and the room already taken for
    /// all of them (else each file reserves its own as it comes).
    async fn request_batch(&self, ch: &mut Channel, batch: Vec<Awaited>, reserved: Option<(&HashMap<String, u64>, &Reserved)>) -> anyhow::Result<bool> {
        let mine = self.claim(batch.iter().map(|a| a.id.clone()));
        let taken: HashSet<&String> = mine.1.iter().collect();
        let wanted: Vec<(String, String)> = batch.iter().filter(|a| taken.contains(&a.id)).map(|a| (a.id.clone(), a.ext.clone())).collect();
        self.want(ch, wanted, mine, reserved).await
    }

    /// Reads a file there is no room for and drops it, keeping its size, so that it is not asked for
    /// again until it fits. `left`: what the peer still sends after it, if it said.
    pub(super) async fn drop_blob(&self, ch: &mut Channel, id: &str, size: u64, left: Option<u64>) -> anyhow::Result<()> {
        self.room.short.store(true, Ordering::SeqCst);
        self.lib.db_at(ch.epoch)?.note_original_bytes(id, size)?;
        if left.unwrap_or(0).saturating_add(size) > DROP_BYTES { bail!(NO_ROOM); }
        self.lib.diag("sync_no_room", serde_json::json!({ "bytes": size }));
        let mut n = size;
        while n > 0 {
            let c = ch.recv_raw().await?;
            if c.is_empty() || c.len() as u64 > n { bail!("protocol: invalid blob chunk"); }
            n -= c.len() as u64;
        }
        Ok(())
    }

    /// An original was just stored: on a device that removes originals its preview is made at once,
    /// so it can go again when room is needed. On any device it takes the place of one another
    /// device sent.
    pub(super) async fn preview_stored(&self, id: &str) {
        if let Some(most) = self.room.most.lock().unwrap().as_mut() { *most = (*most).max(crate::offload_policy::stored_bytes(&self.lib).unwrap_or(u64::MAX)); }
        if self.keeps_originals() && !self.lib.db().has_preview(id).unwrap_or(false) { return; }
        let (lib, id) = (self.lib.clone(), id.to_string());
        // (one the core cannot decode keeps what it has, or waits for the app to make it)
        let _ = tokio::task::spawn_blocking(move || crate::previews::remake(&lib, &id)).await;
    }
}
