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
}
