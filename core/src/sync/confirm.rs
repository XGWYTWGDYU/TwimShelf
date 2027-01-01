//! Optimize storage in a session: asking which originals the other device keeps, answering the
//! same, and the space policy's pass after it.
use super::*;

/// The space policy runs after a session at most this often (seconds).
const OFFLOAD_PASS_EVERY_S: u64 = 600;

/// Ids per `Have` (the reply fits a frame many times over).
pub(super) const MAX_HAVE: usize = 5000;

impl SyncNode {
    /// One pass of the space policy after a session, off the async threads, on a device that
    /// removes originals (`offload_policy::run_pass`; every removal still checks every rule).
    /// `now`: there was no room for something, so ten times as often as every `OFFLOAD_PASS_EVERY_S`.
    pub(super) async fn offload_pass(&self, now: bool) {
        if self.keeps_originals() { return; }
        // a pass looks at the library's files: not after every session (they come every 20 s)
        let every = Duration::from_secs(if cfg!(test) { 0 } else { OFFLOAD_PASS_EVERY_S });
        {
            let mut last = self.last_pass.lock().unwrap();
            if last.is_some_and(|t| t.elapsed() < if now { every / 10 } else { every }) { return; }
            *last = Some(Instant::now());
        }
        if self.passing.swap(true, Ordering::SeqCst) { return; }
        let lib = self.lib.clone();
        let r = tokio::task::spawn_blocking(move || crate::offload_policy::run_pass(&lib)).await;
        self.passing.store(false, Ordering::SeqCst);
        match r {
            Ok(Ok(rep)) if rep.removed > 0 || rep.previews_made > 0 => {
                if rep.removed > 0 { self.changes.fetch_add(1, Ordering::SeqCst); }
                self.lib.diag("offload_pass", serde_json::json!({ "previews": rep.previews_made, "removed": rep.removed, "freed_bytes": rep.freed_bytes, "still_needed": rep.still_needed }));
            }
            Ok(Ok(_)) => {}
            Ok(Err(e)) => self.lib.diag("offload_pass_failed", serde_json::json!({ "error": crate::record::scrub(&format!("{e:#}")) })),
            Err(_) => {}
        }
    }

    /// Asks the peer which of the originals this device could remove it keeps, and records each
    /// "yes" with the role epoch this device has now (an answer to a question asked before a
    /// switch never counts, S2). A device keeping every original asks nothing (an empty `Have`).
    pub(super) async fn ask_have(&self, ch: &mut Channel, peer: &str) -> anyhow::Result<()> { self.ask_have_part(ch, peer, 0).await.map(|_| ()) }

    /// Asks until the peer has answered about everything (one that knows `receive`).
    pub(super) async fn ask_have_all(&self, ch: &mut Channel, peer: &str) -> anyhow::Result<()> {
        let mut skip = 0;
        loop {
            let (asked, confirmed) = self.ask_have_part(ch, peer, skip).await?;
            if asked < MAX_HAVE { return Ok(()); }
            skip += asked - confirmed;
        }
    }

    /// One `Have`: how many media were asked about, and how many of them the peer keeps.
    async fn ask_have_part(&self, ch: &mut Channel, peer: &str, skip: usize) -> anyhow::Result<(usize, usize)> {
        let (ids, epoch) = {
            let db = self.lib.db_at(ch.epoch)?;
            let (role, epoch) = db.offload_role()?;
            (if role == crate::offload::Role::Offloading { db.have_candidates_from(peer, skip, MAX_HAVE)? } else { vec![] }, epoch)
        };
        ch.send(&Msg::Have { ids: ids.clone() }).await?;
        let yes = match ch.recv().await? { Msg::HaveReply { yes } => yes, Msg::Busy => bail!(ALREADY_SYNCING), _ => bail!("protocol: have reply") };
        let asked: HashSet<String> = ids.into_iter().collect();
        let answer = (asked.len(), yes.iter().map(|(id, _)| id).filter(|id| asked.contains(*id)).collect::<HashSet<_>>().len());
        let now = now_ms();
        let _account = self.account.lock().unwrap();
        ch.check()?;
        let db = self.lib.db_at(ch.epoch)?;
        let tx = db.conn().unchecked_transaction()?;
        // only what was asked: a peer cannot make this device count media it did not ask about
        for (id, inc) in yes.into_iter().filter(|(id, _)| asked.contains(id)) { db.record_copy(&id, peer, epoch, inc, now)?; }
        tx.commit()?;
        Ok(answer)
    }

    /// Answers the peer's `Have` (`offload::answer_have`, S4).
    pub(super) async fn answer_have(&self, ch: &mut Channel) -> anyhow::Result<()> {
        let ids = match ch.recv().await? { Msg::Have { ids } => ids, Msg::Busy => bail!(ALREADY_SYNCING), _ => bail!("protocol: have") };
        self.reply_have(ch, ids).await
    }

    pub(super) async fn reply_have(&self, ch: &mut Channel, ids: Vec<String>) -> anyhow::Result<()> {
        if ids.len() > MAX_HAVE { bail!("protocol: have too large"); }
        let yes = {
            let db = self.lib.db_at(ch.epoch)?;
            let mut yes = vec![];
            for id in ids.into_iter().filter(|id| crate::rules::valid_blob_id(id.as_bytes())) {
                let there = |rel: &str| crate::rules::is_blob_path(rel.as_bytes()) && self.lib.dir.join(rel).is_file();
                if let Some(inc) = db.have_answer(&id, there)? { yes.push((id, inc)); }
            }
            yes
        };
        ch.send(&Msg::HaveReply { yes }).await
    }

    /// One exchange of `Check` each way (both sides sent `check`), the initiator asking first.
    pub(super) async fn check_round(&self, ch: &mut Channel, peer: &str, initiator: bool) -> anyhow::Result<()> {
        if initiator { self.ask_check(ch, peer).await?; self.answer_check(ch).await }
        else { self.answer_check(ch).await?; self.ask_check(ch, peer).await }
    }

    /// Asks the peer to read again the originals this device would remove next and that the peer
    /// said it keeps (`offload_policy::to_check`). Each one it finds whole counts for a removal here
    /// for a while (`offloader::note_checked`); one it does not is no longer taken as kept there.
    /// A device that keeps every original asks nothing (an empty `Check`).
    pub(super) async fn ask_check(&self, ch: &mut Channel, peer: &str) -> anyhow::Result<()> {
        let (ids, epoch) = {
            let (lib, peer, short) = (self.lib.clone(), peer.to_string(), self.room.short.load(Ordering::SeqCst));
            // (it looks at the size of every original: off the async threads)
            tokio::task::spawn_blocking(move || -> anyhow::Result<(Vec<String>, u32)> {
                let ids = crate::offload_policy::to_check(&lib, &peer, short, now_ms())?;
                Ok((ids, lib.db().offload_role()?.1))
            }).await??
        };
        ch.send(&Msg::Check { ids: ids.clone() }).await?;
        let yes = match ch.recv().await? { Msg::CheckReply { yes } => yes, Msg::Busy => bail!(ALREADY_SYNCING), _ => bail!("protocol: check reply") };
        let yes: HashMap<String, u32> = yes.into_iter().collect();
        let now = now_ms();
        let _account = self.account.lock().unwrap();
        ch.check()?;
        for id in &ids {
            match yes.get(id) {
                // (memory only, no write: this works on a full disk too)
                Some(&inc) => crate::offloader::note_checked(&self.lib, id, peer, epoch, inc, now),
                // (its earlier answer is not asked about again; on a full disk this may not be
                // written, which changes nothing: only a check lets an original go)
                None => { let _ = self.lib.db_at(ch.epoch).and_then(|db| Ok(db.forget_copy(id, peer)?)); }
            }
        }
        Ok(())
    }

    /// Answers the peer's `Check`: yes for an original this device would confirm (`have_answer`)
    /// whose content, read again now, has its id as SHA-256.
    pub(super) async fn answer_check(&self, ch: &mut Channel) -> anyhow::Result<()> {
        let ids = match ch.recv().await? { Msg::Check { ids } => ids, Msg::Busy => bail!(ALREADY_SYNCING), _ => bail!("protocol: check") };
        if ids.len() > crate::offload_policy::CHECK_FILES { bail!("protocol: check too large"); }
        let listed: Vec<(String, String, u32)> = {
            let db = self.lib.db_at(ch.epoch)?;
            let mut v = vec![];
            for id in ids.into_iter().filter(|id| crate::rules::valid_blob_id(id.as_bytes())) {
                let there = |rel: &str| crate::rules::is_blob_path(rel.as_bytes()) && self.lib.dir.join(rel).is_file();
                if let Some(inc) = db.have_answer(&id, there)? {
                    if let Some((_, _, _, rel)) = db.media_row(&id)? { v.push((id, rel, inc)); }
                }
            }
            v
        };
        let dir = self.lib.dir.clone();
        // the files are read outside the store's lock and off the async threads
        let read = tokio::task::spawn_blocking(move || listed.into_iter().map(|(id, rel, inc)| { let w = whole(&dir.join(rel), &id); (id, inc, w) }).collect::<Vec<_>>()).await?;
        // one that turned out damaged is noted, as when the app finds one: this device asks for it
        // again and confirms it no more until it is whole
        let damaged: Vec<&String> = read.iter().filter(|(_, _, w)| *w == Some(false)).map(|(id, _, _)| id).collect();
        if !damaged.is_empty() {
            let _account = self.account.lock().unwrap();
            ch.check()?;
            let db = self.lib.db_at(ch.epoch)?;
            for id in &damaged { db.set_bad(id, Some("hash"))?; }
            self.changes.fetch_add(1, Ordering::SeqCst);
            self.lib.diag("check_found_damaged", serde_json::json!({ "files": damaged.len() }));
        }
        let yes = read.into_iter().filter(|(_, _, w)| *w == Some(true)).map(|(id, inc, _)| (id, inc)).collect();
        ch.send(&Msg::CheckReply { yes }).await
    }
}

/// Whether a file's content has `id` as its SHA-256; `None` when it could not be read to its end now
/// (a disk that is away is no damaged file).
fn whole(path: &std::path::Path, id: &str) -> Option<bool> {
    use sha2::Digest;
    let mut f = std::fs::File::open(path).ok()?;
    let mut h = sha2::Sha256::new();
    std::io::copy(&mut f, &mut h).ok()?;
    Some(hex::encode(h.finalize()) == id)
}
