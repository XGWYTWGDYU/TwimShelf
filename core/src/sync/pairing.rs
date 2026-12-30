//! Joining an account: the 6-digit code one device shows and another enters (SPAKE2).
use super::*;

const PAIR_TTL: Duration = Duration::from_secs(300);

pub(super) const PAIR_ATTEMPTS: u8 = 5;

pub(super) struct Pairing { pub(super) code: String, pub(super) expires: Instant, pub(super) attempts: u8 }

#[derive(Debug, Clone, Serialize, Default)]
pub struct JoinState { pub running: bool, pub account_key: Option<String>, pub error: Option<String> }

impl SyncNode {
    /// Shows a fresh 6-digit pairing code on this (already paired) device.
    pub fn begin_pairing(&self) -> anyhow::Result<String> {
        let account = self.account.lock().unwrap();
        if account.is_none() { bail!(tr!("sync.noAccountYet")); }
        let code = format!("{:06}", rand::random::<u32>() % 1_000_000);
        *self.pairing.lock().unwrap() = Some(Pairing { code: code.clone(), expires: Instant::now() + PAIR_TTL, attempts: 0 });
        Ok(code)
    }

    pub fn cancel_pairing(&self) { *self.pairing.lock().unwrap() = None; }

    pub(super) async fn host_pairing(&self, mut s: TcpStream, h: Hello1) -> anyhow::Result<()> {
        let (code, acct) = {
            let account = self.account.lock().unwrap();
            let mut p = self.pairing.lock().unwrap();
            match (p.as_mut(), account.clone()) {
                (Some(p), Some(a)) if p.expires > Instant::now() && p.attempts < PAIR_ATTEMPTS => { p.attempts += 1; (p.code.clone(), a) }
                _ => (String::new(), Account::from_key([0; 32])),
            }
        };
        if code.is_empty() { send_json(&mut s, &Hello2 { error: Some("no_pairing".into()), ..Default::default() }).await?; bail!("not pairing"); }
        let (st, msg_b) = Spake2::<Ed25519Group>::start_b(&Password::new(code.as_bytes()), &Identity::new(b"tl-joiner"), &Identity::new(b"tl-host"));
        let k = st.finish(&hex::decode(h.spake.unwrap_or_default())?).map_err(|_| anyhow!("spake"))?;
        let aead = ChaCha20Poly1305::new(Key::from_slice(&k[..32]));
        let payload = serde_json::to_vec(&serde_json::json!({ "key": hex::encode(acct.key) }))?;
        let sealed = aead.encrypt(&Channel::nonce(0), payload.as_ref()).map_err(|_| anyhow!("seal"))?;
        send_json(&mut s, &Hello2 { spake: Some(hex::encode(msg_b)), sealed: Some(hex::encode(sealed)), device: Some(self.device_id()), ..Default::default() }).await?;
        let h3: Hello3 = recv_json(&mut s).await?;
        if !hmac_ok(&k, &[b"paired"], &hex::decode(h3.ack.unwrap_or_default())?) { bail!("wrong code"); }
        *self.pairing.lock().unwrap() = None;
        Ok(())
    }

    /// Joins an account by pairing with `host:port` using the code shown there.
    pub fn join(self: &Arc<Self>, host: String, port: u16, code: String) {
        *self.join.lock().unwrap() = JoinState { running: true, ..Default::default() };
        let me = self.clone();
        let revision = self.account_revision.subscribe();
        tokio::spawn(async move {
            let r = tokio::time::timeout(Duration::from_secs(20), me.do_join(&host, port, code.trim())).await.unwrap_or_else(|_| Err(anyhow!(tr!("sync.timeout"))));
            let mut account = me.account.lock().unwrap();
            if revision.has_changed().unwrap_or(true) { return; }
            let mut j = me.join.lock().unwrap();
            j.running = false;
            // the devices of the account before are none of this one's
            match r.and_then(|acct| { me.lib.db().copies_belong_to(&acct.id)?; Ok(acct) }) {
                Ok(acct) => {
                    if account.as_ref().map(|a| a.key) != Some(acct.key) {
                        me.account_revision.send_modify(|r| *r = r.wrapping_add(1));
                    }
                    j.account_key = Some(hex::encode(acct.key)); *account = Some(acct);
                }
                Err(e) => j.error = Some(format!("{e:#}")),
            }
        });
    }

    pub(super) async fn do_join(&self, host: &str, port: u16, code: &str) -> anyhow::Result<Account> {
        if code.len() != 6 || !code.chars().all(|c| c.is_ascii_digit()) { bail!(tr!("sync.codeFormat")); }
        let mut s = TcpStream::connect((host, port)).await.context(tr!("sync.cannotConnect"))?;
        let (st, msg_a) = Spake2::<Ed25519Group>::start_a(&Password::new(code.as_bytes()), &Identity::new(b"tl-joiner"), &Identity::new(b"tl-host"));
        send_json(&mut s, &Hello1 { v: 1, mode: "pair".into(), account: None, device: self.device_id(), nonce: None, spake: Some(hex::encode(msg_a)) }).await?;
        let h2: Hello2 = recv_json(&mut s).await?;
        if let Some(e) = h2.error { bail!(if e == "no_pairing" { tr!("sync.codeNotShown").to_string() } else { e }); }
        let k = st.finish(&hex::decode(h2.spake.unwrap_or_default())?).map_err(|_| anyhow!(tr!("sync.pairFailed")))?;
        let aead = ChaCha20Poly1305::new(Key::from_slice(&k[..32]));
        let opened = aead.decrypt(&Channel::nonce(0), hex::decode(h2.sealed.unwrap_or_default())?.as_ref()).map_err(|_| anyhow!(tr!("sync.codeWrong")))?;
        let v: serde_json::Value = serde_json::from_slice(&opened)?;
        let key: [u8; 32] = hex::decode(v["key"].as_str().unwrap_or_default())?.try_into().map_err(|_| anyhow!("bad key"))?;
        send_json(&mut s, &Hello3 { mac: None, ack: Some(hex::encode(hmac(&k, &[b"paired"]))), ..Default::default() }).await?;
        Ok(Account::from_key(key))
    }
}
