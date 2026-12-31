//! The encrypted channel between two devices of an account: frames, the handshake that proves both
//! know the account key, and every message a session can send.
use super::*;

/// Largest encrypted frame (after authentication). Ops are sent in batches of at most
/// OPS_BYTES, so a batch always fits; one op is never larger than a post (its fields are limited, see PostMeta::clamped).
const MAX_FRAME: usize = 16 << 20;

/// Largest frame before authentication: handshake messages are tiny, and a stranger on the
/// network must not make this device allocate megabytes per connection.
const MAX_HANDSHAKE_FRAME: usize = 64 << 10;

type HmacSha = Hmac<Sha256>;

pub(super) fn hmac(key: &[u8], parts: &[&[u8]]) -> Vec<u8> {
    let mut m = <HmacSha as Mac>::new_from_slice(key).unwrap();
    for p in parts { m.update(p); }
    m.finalize().into_bytes().to_vec()
}

pub(super) fn hmac_ok(key: &[u8], parts: &[&[u8]], tag: &[u8]) -> bool {
    let mut m = <HmacSha as Mac>::new_from_slice(key).unwrap();
    for p in parts { m.update(p); }
    m.verify_slice(tag).is_ok()
}

/// Anything a session can run over: a TCP connection in the app, an in-memory pipe with
/// injected faults in the simulation tests.
pub trait Wire: AsyncRead + AsyncWrite + Unpin + Send {}

impl<T: AsyncRead + AsyncWrite + Unpin + Send> Wire for T {}

async fn write_frame<S: AsyncWrite + Unpin + ?Sized>(s: &mut S, b: &[u8]) -> anyhow::Result<()> {
    if b.len() > MAX_FRAME { bail!("frame too large"); }
    s.write_all(&(b.len() as u32).to_be_bytes()).await?;
    s.write_all(b).await?;
    Ok(())
}

async fn read_frame<S: AsyncRead + Unpin + ?Sized>(s: &mut S, max: usize) -> anyhow::Result<Vec<u8>> {
    let mut len = [0u8; 4];
    s.read_exact(&mut len).await?;
    let n = u32::from_be_bytes(len) as usize;
    if n > max { bail!("frame too large"); }
    let mut b = vec![0u8; n];
    s.read_exact(&mut b).await?;
    Ok(b)
}

pub(super) async fn send_json<T: Serialize>(s: &mut TcpStream, v: &T) -> anyhow::Result<()> { write_frame(s, &serde_json::to_vec(v)?).await }

pub(super) async fn recv_json<T: for<'a> Deserialize<'a>>(s: &mut TcpStream) -> anyhow::Result<T> { Ok(serde_json::from_slice(&read_frame(s, MAX_HANDSHAKE_FRAME).await?)?) }

/// Encrypted, ordered channel. Nonce = 4 zero bytes || 64-bit counter; keys differ per direction.
pub(super) struct Channel { pub(super) s: Box<dyn Wire>, pub(super) tx: ChaCha20Poly1305, pub(super) rx: ChaCha20Poly1305, pub(super) tx_n: u64, pub(super) rx_n: u64,
    /// Library generation when the session began: writes stop if a wipe happened since.
    pub(super) epoch: u64,
    pub(super) revoked: tokio::sync::watch::Receiver<u64>,
    /// RTT-bounded `peer - local` clock offset measured during the fast HMAC handshake, if the
    /// peer sent `now_ms` in `Hello2`/`Hello3` and the round-trip stayed within `MAX_CLOCK_RTT_MS`.
    pub(super) handshake_skew_ms: Option<i64>,
    /// Local wall time when the handshake finished; bounds the fallback `Msg::Hello` reading for
    /// older peers so an iOS background suspension or slow disk scan never looks like clock skew.
    pub(super) handshake_done_ms: u64 }

impl Channel {
    pub(super) fn check(&self) -> anyhow::Result<()> {
        if self.revoked.has_changed().unwrap_or(true) { bail!(tr!("sync.accountGone")); }
        Ok(())
    }
    pub(super) fn nonce(n: u64) -> Nonce { let mut b = [0u8; 12]; b[4..].copy_from_slice(&n.to_be_bytes()); *Nonce::from_slice(&b) }
    pub(super) async fn send_raw(&mut self, b: &[u8]) -> anyhow::Result<()> {
        self.check()?;
        let n = crate::rules::take_channel_nonce(&mut self.tx_n).ok_or_else(|| anyhow!("channel nonce exhausted"))?;
        let c = self.tx.encrypt(&Self::nonce(n), b).map_err(|_| anyhow!("encrypt"))?;
        tokio::select! {
            biased;
            _ = self.revoked.changed() => bail!(tr!("sync.accountGone")),
            r = write_frame(&mut self.s, &c) => r,
        }
    }
    pub(super) async fn recv_raw(&mut self) -> anyhow::Result<Vec<u8>> {
        self.check()?;
        if self.rx_n == u64::MAX { bail!("channel nonce exhausted"); }
        let c = tokio::select! {
            biased;
            _ = self.revoked.changed() => bail!(tr!("sync.accountGone")),
            r = read_frame(&mut self.s, MAX_FRAME) => r?,
        };
        self.check()?;
        let p = self.rx.decrypt(&Self::nonce(self.rx_n), c.as_ref()).map_err(|_| anyhow!(tr!("sync.authFailed")))?;
        crate::rules::take_channel_nonce(&mut self.rx_n).ok_or_else(|| anyhow!("channel nonce exhausted"))?;
        Ok(p)
    }
    pub(super) async fn send(&mut self, m: &Msg) -> anyhow::Result<()> { self.send_raw(&serde_json::to_vec(m)?).await }
    pub(super) async fn recv(&mut self) -> anyhow::Result<Msg> { Ok(serde_json::from_slice(&self.recv_raw().await?)?) }
}

#[derive(Serialize, Deserialize, Debug)]
#[serde(tag = "m", rename_all = "snake_case")]
pub(super) enum Msg {
    Hello { device: String, name: String, vv: VersionVector, #[serde(default)] now_ms: u64,
        /// This running app (random per process): the same device id with another instance is
        /// another install with this identity, not this app (absent from older versions).
        #[serde(default, skip_serializing_if = "Option::is_none")] instance: Option<String>,
        /// The identity this device had before it took a new one: the others forget it.
        #[serde(default, skip_serializing_if = "Option::is_none")] replaces: Option<String>,
        /// Optimize storage: this device's role and kind. Absent from older versions, which then
        /// neither ask nor answer `Have` and never count as a copy (S5).
        #[serde(default, skip_serializing_if = "Option::is_none")] offload: Option<OffloadHello> },
    Ops { ops: Vec<LoggedOp> },
    OpsEnd,
    Want { blobs: Vec<(String, String)> },
    /// Sent once before the blobs: how many of the requested files the sender has and their total size.
    Plan { files: u64, bytes: u64 },
    Blob { id: String, ext: String, size: u64 },
    NoBlob { id: String },
    BlobsEnd,
    Bye,
    /// "A session with your device is already running": the side that finds the duplicate says
    /// so instead of hanging up, and neither side takes it for a failure.
    Busy,
    // ---- optimize storage: "do you keep the original of these?" (both sides sent `offload`) ----
    /// The media the sender could remove and wants confirmed (at most `MAX_HAVE`).
    Have { ids: Vec<String> },
    /// The ids of a `Have` this device keeps the verified original of, each with the media's
    /// recycle-bin incarnation here (`offload::Confirmation::incarnation`).
    HaveReply { yes: Vec<(String, u32)> },
    /// "Read these originals again" (both sides sent `check`): the media the sender would remove
    /// next, which this device said it keeps (at most `offload_policy::CHECK_FILES`).
    Check { ids: Vec<String> },
    /// The ids of a `Check` whose original this device read again and found whole (its content's
    /// SHA-256 is its id), each with its recycle-bin incarnation here, as in `HaveReply`.
    CheckReply { yes: Vec<(String, u32)> },
    // ---- what a device that removes originals asks for (`receive`; both sides sent `previews`):
    // any number of `Have`, `WantPreviews`, `Sizes` and `Want`, then `Enough` ----
    WantPreviews { ids: Vec<String> },
    /// A preview, followed by its `size` bytes of JPEG. `w`, `h`, `bytes`: of the original.
    Preview { id: String, w: u32, h: u32, bytes: u64, size: u64 },
    NoPreview { id: String },
    PreviewsEnd,
    /// Which of these originals do you have, and how large are they?
    Sizes { ids: Vec<String> },
    SizesReply { sizes: Vec<(String, u64)> },
    Enough,
    // ---- one original on demand (mode "fetch") ----
    FetchBlob { id: String, ext: String },
    // ---- on-demand model sharing (mode "models") ----
    ListModels,
    Models { list: Vec<crate::ai::models::ModelInfo> },
    FetchModel { id: String },
    ModelFile { name: String, size: u64 },
    ModelEnd,
    ModelError { message: String },
}

/// What a `Hello` says about optimize storage.
#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct OffloadHello { pub(super) full: bool, pub(super) server: bool,
    /// It knows the messages of `receive` (absent from older versions, which are never sent one).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")] pub(super) previews: bool,
    /// It knows `Check` (absent from older versions, which are never sent one: a device that
    /// removes originals then removes none that only such a device keeps).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")] pub(super) check: bool }

#[derive(Serialize, Deserialize)]
pub(super) struct Hello1 { pub(super) v: u32, pub(super) mode: String, pub(super) account: Option<String>, pub(super) device: String, pub(super) nonce: Option<String>, pub(super) spake: Option<String> }

#[derive(Serialize, Deserialize, Default)]
pub(super) struct Hello2 { pub(super) error: Option<String>, pub(super) nonce: Option<String>, pub(super) device: Option<String>, pub(super) mac: Option<String>, pub(super) spake: Option<String>, pub(super) sealed: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")] pub(super) now_ms: Option<u64> }

#[derive(Serialize, Deserialize, Default)]
pub(super) struct Hello3 { pub(super) mac: Option<String>, pub(super) ack: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")] pub(super) now_ms: Option<u64> }

pub(super) fn session_keys(account: &[u8; 32], ni: &[u8], nr: &[u8]) -> (ChaCha20Poly1305, ChaCha20Poly1305) {
    let salt = [ni, nr].concat();
    let hk = hkdf::Hkdf::<Sha256>::new(Some(&salt), account);
    let (mut a, mut b) = ([0u8; 32], [0u8; 32]);
    hk.expand(b"tl-sync-v1 i2r", &mut a).unwrap();
    hk.expand(b"tl-sync-v1 r2i", &mut b).unwrap();
    (ChaCha20Poly1305::new(Key::from_slice(&a)), ChaCha20Poly1305::new(Key::from_slice(&b)))
}

impl SyncNode {
    /// Responder side of the mutual HMAC handshake; returns the encrypted channel.
    pub(super) async fn accept_auth(&self, mut s: TcpStream, h: Hello1) -> anyhow::Result<Channel> {
        let revoked = self.account_revision.subscribe();
        let epoch = self.lib.epoch();
        let Some(acct) = self.account() else { send_json(&mut s, &Hello2 { error: Some("no_account".into()), ..Default::default() }).await?; bail!("no account") };
        if h.account.as_deref() != Some(&acct.id) { send_json(&mut s, &Hello2 { error: Some("account".into()), ..Default::default() }).await?; bail!("other account"); }
        let ni = hex::decode(h.nonce.unwrap_or_default())?;
        if ni.len() != 32 { bail!("bad nonce"); }
        let nr: [u8; 32] = rand::random();
        let me = self.device_id();
        let t_send = now_ms();
        send_json(&mut s, &Hello2 { nonce: Some(hex::encode(nr)), device: Some(me), mac: Some(hex::encode(hmac(&acct.key, &[b"R", &ni, &nr]))), now_ms: Some(t_send), ..Default::default() }).await?;
        let h3: Hello3 = recv_json(&mut s).await?;
        let t_recv = now_ms();
        if !hmac_ok(&acct.key, &[b"I", &ni, &nr], &hex::decode(h3.mac.unwrap_or_default())?) { bail!("peer failed authentication"); }
        let handshake_skew_ms = h3.now_ms.and_then(|their| crate::rules::measure_clock_skew(t_send, t_recv, their));
        let (i2r, r2i) = session_keys(&acct.key, &ni, &nr);
        Ok(Channel { s: Box::new(s), tx: r2i, rx: i2r, tx_n: 0, rx_n: 0, epoch, revoked, handshake_skew_ms, handshake_done_ms: t_recv })
    }

    /// Initiator side of the handshake for `mode` ("sync" or "models").
    pub(super) async fn connect_auth(&self, host: &str, port: u16, mode: &str) -> anyhow::Result<Channel> {
        let revoked = self.account_revision.subscribe();
        let epoch = self.lib.epoch();
        let acct = self.account().ok_or_else(|| anyhow!(tr!("sync.notJoined")))?;
        let mut s = tokio::time::timeout(Duration::from_secs(5), TcpStream::connect((host, port))).await.map_err(|_| anyhow!(tr!("sync.timeout")))??;
        let _ = s.set_nodelay(true);
        let ni: [u8; 32] = rand::random();
        // A peer may accept the connection and then say nothing: its answer is waited for a
        // limited time only, and leaving the account (or "clear all data") ends the wait at once
        // (the channel's own checks only start once the handshake is done).
        let mut leaving = revoked.clone();
        let handshake = async {
            let t_send = now_ms();
            send_json(&mut s, &Hello1 { v: 1, mode: mode.into(), account: Some(acct.id.clone()), device: self.device_id(), nonce: Some(hex::encode(ni)), spake: None }).await?;
            let h2: Hello2 = recv_json(&mut s).await?;
            let t_recv = now_ms();
            if let Some(e) = h2.error { bail!(tr!("sync.refused", e = e)); }
            let nr = hex::decode(h2.nonce.unwrap_or_default())?;
            if !hmac_ok(&acct.key, &[b"R", &ni, &nr], &hex::decode(h2.mac.unwrap_or_default())?) { bail!(tr!("sync.peerUnauthenticated")); }
            let skew = h2.now_ms.and_then(|their| crate::rules::measure_clock_skew(t_send, t_recv, their));
            send_json(&mut s, &Hello3 { mac: Some(hex::encode(hmac(&acct.key, &[b"I", &ni, &nr]))), ack: None, now_ms: Some(now_ms()) }).await?;
            Ok::<_, anyhow::Error>((nr, skew))
        };
        let (nr, handshake_skew_ms) = tokio::select! {
            biased;
            _ = leaving.changed() => bail!(tr!("sync.accountGone")),
            r = tokio::time::timeout(HANDSHAKE_TIMEOUT, handshake) => r.map_err(|_| anyhow!(tr!("sync.handshakeTimeout")))??,
        };
        let (i2r, r2i) = session_keys(&acct.key, &ni, &nr);
        Ok(Channel { s: Box::new(s), tx: i2r, rx: r2i, tx_n: 0, rx_n: 0, epoch, revoked, handshake_skew_ms, handshake_done_ms: now_ms() })
    }
}
