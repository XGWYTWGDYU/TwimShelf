//! Decentralized LAN sync. Every device is equal: each runs a listener, discovers peers via
//! Bonjour (done by the app), and periodically syncs pairwise with every visible peer of the same
//! account. Pairwise exchange of op-log suffixes (by version vector) makes all devices converge.
//!
//! Security: devices of one account share a 256-bit account key. A sync session starts with a
//! mutual HMAC challenge over fresh nonces, then derives per-direction ChaCha20-Poly1305 keys with
//! HKDF. A new device obtains the account key by entering a 6-digit code shown on a paired
//! device; the code is run through SPAKE2, so an eavesdropper cannot brute-force it offline and an
//! active attacker gets one guess per attempt (max 5 per code, 5-minute lifetime).
use crate::library::Library;
use crate::oplog::{blob_rel, LoggedOp, VersionVector};
use anyhow::{anyhow, bail, Context};
use chacha20poly1305::aead::{Aead, KeyInit};
use chacha20poly1305::{ChaCha20Poly1305, Key, Nonce};
use hmac::{Hmac, Mac};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use spake2::{Ed25519Group, Identity, Password, Spake2};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

/// Passing models on: the only part of sync that knows the AI module.
mod models;
mod receive;
use receive::{Claims, Reserved, Room, NO_ROOM};

/// Largest encrypted frame (after authentication). Ops are sent in batches of at most
/// OPS_BYTES, so a batch always fits; one op is never larger than a post (its fields are limited, see PostMeta::clamped).
const MAX_FRAME: usize = 16 << 20;

/// Largest op in the log, with room for the batch around it (see `Store::record`).
pub(crate) const MAX_OP_BYTES: usize = 15 << 20;

/// Largest frame before authentication: handshake messages are tiny, and a stranger on the
/// network must not make this device allocate megabytes per connection.
const MAX_HANDSHAKE_FRAME: usize = 64 << 10;

/// Batches of ops are cut at this many bytes as well as OPS_BATCH ops.
const OPS_BYTES: usize = 4 << 20;

/// Connections being handshaken at once (more are closed at once), and how long a handshake may take.
const MAX_INCOMING: usize = 32;

const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(15);

const CHUNK: usize = 256 << 10;

const OPS_BATCH: usize = 2000;

const PAIR_TTL: Duration = Duration::from_secs(300);

const PAIR_ATTEMPTS: u8 = 5;

type HmacSha = Hmac<Sha256>;

#[derive(Clone)]
pub struct Account { pub key: [u8; 32], pub id: String }

impl Account {
    pub fn from_key(key: [u8; 32]) -> Account {
        let id = hex::encode(&Sha256::new().chain_update(b"tl-account-v1").chain_update(key).finalize()[..8]);
        Account { key, id }
    }
    pub fn generate() -> Account { Account::from_key(rand::random()) }
}

struct Pairing { code: String, expires: Instant, attempts: u8 }

#[derive(Debug, Clone, Serialize, Default)]
pub struct PeerInfo { pub device: String, pub name: String, pub last_sync: u64, pub last_error: Option<String>, pub addr: String,
    /// Peer clock minus ours, in ms, at the last session (None before the first one).
    pub clock_skew_ms: Option<i64>,
    /// The difference is large enough to matter (recycle-bin expiry and last-writer-wins use wall time).
    pub clock_warning: bool,
    /// Optimize storage: whether it keeps every original (None: an older version that does not say).
    #[serde(default)] pub keeps_originals: Option<bool>,
    /// It is the account's server.
    #[serde(default)] pub server: bool }

#[derive(Debug, Clone, Serialize, Default)]
pub struct JoinState { pub running: bool, pub account_key: Option<String>, pub error: Option<String> }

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

#[derive(Debug, Clone, Serialize)]
pub struct SyncStatus {
    pub account_id: Option<String>,
    pub device_id: String,
    pub device_name: String,
    pub port: Option<u16>,
    pub pairing_code: Option<String>,
    pub pairing_seconds_left: Option<u64>,
    pub peers: Vec<PeerInfo>,
    pub syncing: usize,
    pub changes: u64,
    pub join: JoinState,
    pub receiving: Option<Transfer>,
    /// Addresses ("host:port") whose last attempt failed before or during a session, with the
    /// reason: the app then looks the device up again (its port changes when it restarts) and
    /// shows the reason instead of staying silent.
    pub failed: BTreeMap<String, String>,
    /// Devices with a session running now (the schedulers do not start another one with them).
    #[serde(default)]
    pub in_session: Vec<String>,
    /// This install's identity was renewed (another device had the same one): the id it had,
    /// which other devices may still show as an offline device.
    #[serde(default)]
    pub renewed_from: Option<String>,
}

/// The devices to sync with come from `discovery`, which knows sync only through this.
impl crate::discovery::Syncs for SyncNode {
    fn state(&self) -> crate::discovery::SyncState {
        let st = self.status();
        crate::discovery::SyncState {
            last_sync: st.peers.into_iter().map(|p| (p.device, p.last_sync)).collect(),
            device_id: st.device_id, account_id: st.account_id, port: st.port, in_session: st.in_session, failed: st.failed,
        }
    }
    fn keeps_originals(&self) -> bool { SyncNode::keeps_originals(self) }
    fn sync_with(self: Arc<Self>, host: String, port: u16) -> std::pin::Pin<Box<dyn std::future::Future<Output = bool> + Send>> {
        Box::pin(async move { SyncNode::sync_with(&self, &host, port).await.is_ok() })
    }
}

pub struct SyncNode {
    lib: Arc<Library>,
    /// This running node (random): the same device id with another instance in a Hello is
    /// another install with this identity, not this one connecting to itself.
    instance: String,
    /// What a device that removes originals still has room for, shared by its sessions.
    room: Room,
    /// See `speak_as_older`.
    as_older: std::sync::atomic::AtomicBool,
    account_revision: tokio::sync::watch::Sender<u64>,
    account: Mutex<Option<Account>>,
    device_name: Mutex<String>,
    port: Mutex<Option<u16>>,
    pairing: Mutex<Option<Pairing>>,
    peers: Mutex<BTreeMap<String, PeerInfo>>,
    active: Mutex<HashSet<String>>,
    /// Peer devices with a session in progress (one session per peer at a time).
    peer_sessions: Mutex<HashSet<String>>,
    /// Files being fetched by a running session: a session with another device asks for the
    /// rest, so a new device filling up from two peers at once never receives a file twice.
    claimed: Mutex<HashSet<String>>,
    failed: Mutex<BTreeMap<String, String>>,
    transfer: Mutex<Option<Transfer>>,
    join: Mutex<JoinState>,
    changes: AtomicU64,
    shutdown: Mutex<Option<tokio::sync::watch::Sender<bool>>>,
    /// This node's kind when it differs from the process's (tests run several nodes in one process).
    kind: Mutex<Option<crate::offload::DeviceKind>>,
    /// Addresses of the last successful sessions this node started, most recent first: where an
    /// original is fetched from on demand.
    recent_addrs: Mutex<Vec<(String, u16)>>,
    /// A space-policy pass is running (sessions with several peers end close together: one pass).
    passing: std::sync::atomic::AtomicBool,
    /// When the last pass after a session started: one every `OFFLOAD_PASS_EVERY` at most.
    last_pass: Mutex<Option<Instant>>,
    /// Originals being fetched on demand, by media id.
    ensures: Mutex<BTreeMap<String, Arc<Ensure>>>,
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

const ALREADY_SYNCING: &str = "already syncing with this device";

fn is_no_room(e: &anyhow::Error) -> bool { format!("{e:#}").contains(NO_ROOM) }
fn is_busy(e: &anyhow::Error) -> bool { format!("{e:#}").contains(ALREADY_SYNCING) }

fn now_s() -> u64 { SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs()) }

fn now_ms() -> u64 { SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64) }

fn hmac(key: &[u8], parts: &[&[u8]]) -> Vec<u8> {
    let mut m = <HmacSha as Mac>::new_from_slice(key).unwrap();
    for p in parts { m.update(p); }
    m.finalize().into_bytes().to_vec()
}

fn hmac_ok(key: &[u8], parts: &[&[u8]], tag: &[u8]) -> bool {
    let mut m = <HmacSha as Mac>::new_from_slice(key).unwrap();
    for p in parts { m.update(p); }
    m.verify_slice(tag).is_ok()
}

// ---------- framing ----------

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

async fn send_json<T: Serialize>(s: &mut TcpStream, v: &T) -> anyhow::Result<()> { write_frame(s, &serde_json::to_vec(v)?).await }

async fn recv_json<T: for<'a> Deserialize<'a>>(s: &mut TcpStream) -> anyhow::Result<T> { Ok(serde_json::from_slice(&read_frame(s, MAX_HANDSHAKE_FRAME).await?)?) }

/// Encrypted, ordered channel. Nonce = 4 zero bytes || 64-bit counter; keys differ per direction.
struct Channel { s: Box<dyn Wire>, tx: ChaCha20Poly1305, rx: ChaCha20Poly1305, tx_n: u64, rx_n: u64,
    /// Library generation when the session began: writes stop if a wipe happened since.
    epoch: u64,
    revoked: tokio::sync::watch::Receiver<u64>,
    /// RTT-bounded `peer - local` clock offset measured during the fast HMAC handshake, if the
    /// peer sent `now_ms` in `Hello2`/`Hello3` and the round-trip stayed within `MAX_CLOCK_RTT_MS`.
    handshake_skew_ms: Option<i64>,
    /// Local wall time when the handshake finished; bounds the fallback `Msg::Hello` reading for
    /// older peers so an iOS background suspension or slow disk scan never looks like clock skew.
    handshake_done_ms: u64 }

impl Channel {
    fn check(&self) -> anyhow::Result<()> {
        if self.revoked.has_changed().unwrap_or(true) { bail!(tr!("sync.accountGone")); }
        Ok(())
    }
    fn nonce(n: u64) -> Nonce { let mut b = [0u8; 12]; b[4..].copy_from_slice(&n.to_be_bytes()); *Nonce::from_slice(&b) }
    async fn send_raw(&mut self, b: &[u8]) -> anyhow::Result<()> {
        self.check()?;
        let n = crate::rules::take_channel_nonce(&mut self.tx_n).ok_or_else(|| anyhow!("channel nonce exhausted"))?;
        let c = self.tx.encrypt(&Self::nonce(n), b).map_err(|_| anyhow!("encrypt"))?;
        tokio::select! {
            biased;
            _ = self.revoked.changed() => bail!(tr!("sync.accountGone")),
            r = write_frame(&mut self.s, &c) => r,
        }
    }
    async fn recv_raw(&mut self) -> anyhow::Result<Vec<u8>> {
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
    async fn send(&mut self, m: &Msg) -> anyhow::Result<()> { self.send_raw(&serde_json::to_vec(m)?).await }
    async fn recv(&mut self) -> anyhow::Result<Msg> { Ok(serde_json::from_slice(&self.recv_raw().await?)?) }
}

#[derive(Serialize, Deserialize, Debug)]
#[serde(tag = "m", rename_all = "snake_case")]
enum Msg {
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
struct OffloadHello { full: bool, server: bool,
    /// It knows the messages of `receive` (absent from older versions, which are never sent one).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")] previews: bool }

/// The space policy runs after a session at most this often (seconds).
const OFFLOAD_PASS_EVERY_S: u64 = 600;

/// Ids per `Have` (the reply fits a frame many times over).
const MAX_HAVE: usize = 5000;

static IS_SERVER: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

/// Says what this process is: the server (an always-on device the account trusts with every
/// original; one confirmation from it is enough) or an app. The server sets it at startup.
pub fn set_device_kind(kind: crate::offload::DeviceKind) { IS_SERVER.store(kind == crate::offload::DeviceKind::Server, Ordering::SeqCst); }

/// Whether this process is the server (it never removes originals: the others rely on it).
pub fn is_server() -> bool { IS_SERVER.load(Ordering::SeqCst) }

fn process_kind() -> crate::offload::DeviceKind {
    if IS_SERVER.load(Ordering::SeqCst) { crate::offload::DeviceKind::Server } else { crate::offload::DeviceKind::App }
}

/// Progress of one original fetched on demand, and a way to stop it.
#[derive(Debug, Default)]
pub struct FetchProgress { pub size: AtomicU64, pub done: AtomicU64, pub cancel: std::sync::atomic::AtomicBool }

#[derive(Serialize, Deserialize)]
struct Hello1 { v: u32, mode: String, account: Option<String>, device: String, nonce: Option<String>, spake: Option<String> }

#[derive(Serialize, Deserialize, Default)]
struct Hello2 { error: Option<String>, nonce: Option<String>, device: Option<String>, mac: Option<String>, spake: Option<String>, sealed: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")] now_ms: Option<u64> }

#[derive(Serialize, Deserialize, Default)]
struct Hello3 { mac: Option<String>, ack: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")] now_ms: Option<u64> }

fn session_keys(account: &[u8; 32], ni: &[u8], nr: &[u8]) -> (ChaCha20Poly1305, ChaCha20Poly1305) {
    let salt = [ni, nr].concat();
    let hk = hkdf::Hkdf::<Sha256>::new(Some(&salt), account);
    let (mut a, mut b) = ([0u8; 32], [0u8; 32]);
    hk.expand(b"tl-sync-v1 i2r", &mut a).unwrap();
    hk.expand(b"tl-sync-v1 r2i", &mut b).unwrap();
    (ChaCha20Poly1305::new(Key::from_slice(&a)), ChaCha20Poly1305::new(Key::from_slice(&b)))
}

impl SyncNode {
    pub fn new(lib: Arc<Library>) -> Arc<SyncNode> {
        Arc::new(SyncNode {
            account_revision: tokio::sync::watch::channel(0).0,
            lib, account: Mutex::new(None), device_name: Mutex::new(tr!("sync.defaultName").into()), port: Mutex::new(None),
            pairing: Mutex::new(None), peers: Mutex::new(BTreeMap::new()), active: Mutex::new(HashSet::new()), peer_sessions: Mutex::new(HashSet::new()), claimed: Mutex::new(HashSet::new()), failed: Mutex::new(BTreeMap::new()), transfer: Mutex::new(None),
            join: Mutex::new(JoinState::default()), changes: AtomicU64::new(0), shutdown: Mutex::new(None), kind: Mutex::new(None), recent_addrs: Mutex::new(Vec::new()), passing: std::sync::atomic::AtomicBool::new(false), last_pass: Mutex::new(None), ensures: Mutex::new(BTreeMap::new()),
            instance: hex::encode(rand::random::<[u8; 8]>()),
            room: Room::default(), as_older: std::sync::atomic::AtomicBool::new(false),
        })
    }

    /// Whether this device keeps every original (its role; `Full` when the store cannot say).
    pub fn keeps_originals(&self) -> bool {
        self.lib.db().offload_role().map_or(true, |(r, _)| r == crate::offload::Role::Full)
    }

    /// For tests: this node speaks like a version that does not know the messages of `receive`.
    #[doc(hidden)]
    pub fn speak_as_older(&self, older: bool) { self.as_older.store(older, Ordering::SeqCst); }

    /// For tests: starts measuring how many bytes of originals this device stores at once, looking
    /// at the files after each one that arrives; returns the most seen since the last call.
    #[doc(hidden)]
    pub fn measure_stored(&self) -> u64 { self.room.most.lock().unwrap().replace(0).unwrap_or(0) }

    /// This node's kind (`set_device_kind` for the whole process, unless set here).
    pub fn set_kind(&self, kind: crate::offload::DeviceKind) { *self.kind.lock().unwrap() = Some(kind); }

    fn device_kind(&self) -> crate::offload::DeviceKind { self.kind.lock().unwrap().unwrap_or_else(process_kind) }

    fn device_id(&self) -> String { self.lib.db().device_id().unwrap_or_default() }

    fn account(&self) -> Option<Account> { self.account.lock().unwrap().clone() }

    pub fn status(&self) -> SyncStatus {
        let (pairing_code, pairing_seconds_left) = {
            let pairing = self.pairing.lock().unwrap();
            let live = pairing.as_ref().filter(|p| p.expires > Instant::now() && p.attempts < PAIR_ATTEMPTS);
            (live.map(|p| p.code.clone()), live.map(|p| p.expires.saturating_duration_since(Instant::now()).as_secs()))
        };
        // (a guard taken inside the literal lives until its end: lock once, before it)
        let mut in_session: Vec<String> = self.peer_sessions.lock().unwrap().iter().cloned().collect();
        in_session.sort();
        SyncStatus {
            account_id: self.account().map(|a| a.id),
            device_id: self.device_id(),
            device_name: self.device_name.lock().unwrap().clone(),
            port: *self.port.lock().unwrap(),
            pairing_code,
            pairing_seconds_left,
            peers: self.peers.lock().unwrap().values().cloned().collect(),
            syncing: self.active.lock().unwrap().len().max(in_session.len()),
            receiving: self.transfer.lock().unwrap().clone(),
            changes: self.changes.load(Ordering::SeqCst),
            join: self.join.lock().unwrap().clone(),
            failed: self.failed.lock().unwrap().clone(),
            in_session,
            renewed_from: self.lib.db().device_renewed_from().ok().flatten(),
        }
    }

    /// Starts listening (idempotent). `account` may be None for a device waiting to join.
    pub async fn start(self: &Arc<Self>, account: Option<Account>, name: String) -> anyhow::Result<u16> {
        {
            let mut current = self.account.lock().unwrap();
            if current.as_ref().map(|a| a.key) != account.as_ref().map(|a| a.key) {
                self.account_revision.send_modify(|r| *r = r.wrapping_add(1));
                *self.pairing.lock().unwrap() = None;
                *self.join.lock().unwrap() = JoinState::default();
            }
            *current = account;
        }
        *self.device_name.lock().unwrap() = name;
        if let Some(p) = *self.port.lock().unwrap() { return Ok(p); }
        let v4 = TcpListener::bind("0.0.0.0:0").await?;
        let port = v4.local_addr()?.port();
        let v6 = TcpListener::bind(format!("[::]:{port}")).await.ok();
        let (tx, rx) = tokio::sync::watch::channel(false);
        *self.shutdown.lock().unwrap() = Some(tx);
        *self.port.lock().unwrap() = Some(port);
        let slots = Arc::new(tokio::sync::Semaphore::new(MAX_INCOMING));
        for l in std::iter::once(v4).chain(v6) {
            let me = self.clone();
            let mut rx = rx.clone();
            let slots = slots.clone();
            tokio::spawn(async move {
                loop {
                    tokio::select! {
                        _ = rx.changed() => break,
                        r = l.accept() => if let Ok((s, addr)) = r {
                            // too many connections at once (a flood): close this one right away
                            let Ok(slot) = slots.clone().try_acquire_owned() else { drop(s); continue };
                            let me = me.clone();
                            tokio::spawn(async move {
                                let _slot = slot;
                                let _ = s.set_nodelay(true);
                                if let Err(e) = tokio::time::timeout(Duration::from_secs(3600), me.handle_incoming(s)).await.unwrap_or_else(|_| Err(anyhow!("timeout"))) {
                                    log::debug(&format!("incoming {addr}: {e:#}"));
                                }
                            });
                        } else {
                            // iOS may invalidate a listener during suspension. Do not busy-loop
                            // on a permanently failed socket; foreground recovery rebinds it.
                            break;
                        }
                    }
                }
            });
        }
        Ok(port)
    }

    /// A suspended iOS process may retain its advertised port after the OS invalidated
    /// the listening socket. Rebind on foreground without revoking authenticated sessions.
    pub async fn restart_listener(self: &Arc<Self>) -> anyhow::Result<u16> {
        if let Some(tx) = self.shutdown.lock().unwrap().take() { let _ = tx.send(true); }
        *self.port.lock().unwrap() = None;
        let account = self.account();
        let name = self.device_name.lock().unwrap().clone();
        self.start(account, name).await
    }

    pub fn stop(&self) {
        let _account = self.account.lock().unwrap();
        self.account_revision.send_modify(|r| *r = r.wrapping_add(1));
        if let Some(tx) = self.shutdown.lock().unwrap().take() { let _ = tx.send(true); }
        *self.port.lock().unwrap() = None;
    }

    /// Forgets the account and everything learned about peers. Used by "清除所有数据".
    pub fn reset(&self) {
        self.stop();
        *self.account.lock().unwrap() = None;
        *self.pairing.lock().unwrap() = None;
        self.peers.lock().unwrap().clear();
        *self.join.lock().unwrap() = JoinState::default();
        // what belonged to the account that is gone: its devices' addresses and failures, the
        // fetches from them (called off), the time of the last pass
        self.recent_addrs.lock().unwrap().clear();
        self.failed.lock().unwrap().clear();
        for e in std::mem::take(&mut *self.ensures.lock().unwrap()).into_values() { e.progress.cancel.store(true, Ordering::SeqCst); }
        *self.last_pass.lock().unwrap() = None;
    }

    /// Shows a fresh 6-digit pairing code on this (already paired) device.
    pub fn begin_pairing(&self) -> anyhow::Result<String> {
        let account = self.account.lock().unwrap();
        if account.is_none() { bail!(tr!("sync.noAccountYet")); }
        let code = format!("{:06}", rand::random::<u32>() % 1_000_000);
        *self.pairing.lock().unwrap() = Some(Pairing { code: code.clone(), expires: Instant::now() + PAIR_TTL, attempts: 0 });
        Ok(code)
    }

    pub fn cancel_pairing(&self) { *self.pairing.lock().unwrap() = None; }

    // ---------- incoming ----------

    /// Everything before authentication (or the pairing exchange) must finish within
    /// HANDSHAKE_TIMEOUT: a connection that sends nothing is closed instead of held for an hour.
    async fn handle_incoming(self: &Arc<Self>, mut s: TcpStream) -> anyhow::Result<()> {
        let hs = |e| anyhow!("handshake: {e}");
        let h: Hello1 = tokio::time::timeout(HANDSHAKE_TIMEOUT, recv_json(&mut s)).await.map_err(hs)??;
        if h.v != 1 { bail!("unsupported version"); }
        match h.mode.as_str() {
            "pair" => tokio::time::timeout(HANDSHAKE_TIMEOUT, self.host_pairing(s, h)).await.map_err(hs)?,
            "sync" => {
                let addr = s.peer_addr().map(|a| a.to_string()).unwrap_or_default();
                let ch = tokio::time::timeout(HANDSHAKE_TIMEOUT, self.accept_auth(s, h)).await.map_err(hs)??;
                self.run_session(ch, false, addr).await
            }
            "models" => {
                let ch = tokio::time::timeout(HANDSHAKE_TIMEOUT, self.accept_auth(s, h)).await.map_err(hs)??;
                self.serve_models(ch).await
            }
            "fetch" => {
                let ch = tokio::time::timeout(HANDSHAKE_TIMEOUT, self.accept_auth(s, h)).await.map_err(hs)??;
                self.serve_fetch(ch).await
            }
            _ => bail!("unknown mode"),
        }
    }

    /// Responder side of the mutual HMAC handshake; returns the encrypted channel.
    async fn accept_auth(&self, mut s: TcpStream, h: Hello1) -> anyhow::Result<Channel> {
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
    async fn connect_auth(&self, host: &str, port: u16, mode: &str) -> anyhow::Result<Channel> {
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

    async fn host_pairing(&self, mut s: TcpStream, h: Hello1) -> anyhow::Result<()> {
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

    // ---------- outgoing ----------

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
            match r {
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

    async fn do_join(&self, host: &str, port: u16, code: &str) -> anyhow::Result<Account> {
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

    // ---------- session ----------

    async fn run_session(&self, ch: Channel, initiator: bool, addr: String) -> anyhow::Result<()> {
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
        let my_offload = OffloadHello { full: self.lib.db().offload_role()?.0 == crate::offload::Role::Full, server: self.device_kind() == crate::offload::DeviceKind::Server, previews: !self.as_older.load(Ordering::SeqCst) };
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
        let mut changed = false;
        let result: anyhow::Result<()> = crate::record::begin(&self.lib.dir, "sync", "session", crate::record::Keep::Failure).run_async(async {
            if initiator {
                self.send_ops(&mut ch, &their_vv).await?;
                changed |= self.recv_ops(&mut ch).await?;
                changed |= self.request_media(&mut ch, &peer, rounds).await?;
                self.serve_media(&mut ch, rounds).await?;
                if have { self.ask_have(&mut ch, &peer).await?; self.answer_have(&mut ch).await?; }
                // Wait until the responder has stored everything before reporting success.
                match ch.recv().await? { Msg::Bye => {} Msg::Busy => bail!(ALREADY_SYNCING), _ => bail!("protocol: bye") }
            } else {
                changed |= self.recv_ops(&mut ch).await?;
                self.send_ops(&mut ch, &their_vv).await?;
                self.serve_media(&mut ch, rounds).await?;
                changed |= self.request_media(&mut ch, &peer, rounds).await?;
                if have { self.answer_have(&mut ch).await?; self.ask_have(&mut ch, &peer).await?; }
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

    /// One pass of the space policy after a session, off the async threads, on a device that
    /// removes originals (`offload_policy::run_pass`; every removal still checks every rule).
    /// `now`: there was no room for something, so ten times as often as every `OFFLOAD_PASS_EVERY_S`.
    async fn offload_pass(&self, now: bool) {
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

    async fn recv_ops(&self, ch: &mut Channel) -> anyhow::Result<bool> {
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

    async fn request_blobs(&self, ch: &mut Channel) -> anyhow::Result<bool> {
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
    async fn want(&self, ch: &mut Channel, wanted: Vec<(String, String)>, claims: Claims<'_>, reserved: Option<(&HashMap<String, u64>, &Reserved)>) -> anyhow::Result<bool> {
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

    async fn receive_blobs(&self, ch: &mut Channel, asked: &HashSet<String>, all: Option<(&HashMap<String, u64>, &Reserved)>, got: &mut bool, since_notice: &mut u32, last_notice: &mut Instant) -> anyhow::Result<()> {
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

    async fn serve_blobs(&self, ch: &mut Channel) -> anyhow::Result<()> {
        let blobs = match ch.recv().await? { Msg::Want { blobs } => blobs, Msg::Busy => bail!(ALREADY_SYNCING), _ => bail!("protocol: want") };
        self.serve_wanted(ch, blobs).await
    }

    async fn serve_wanted(&self, ch: &mut Channel, blobs: Vec<(String, String)>) -> anyhow::Result<()> {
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

    // ---------- optimize storage ----------

    /// Asks the peer which of the originals this device could remove it keeps, and records each
    /// "yes" with the role epoch this device has now (an answer to a question asked before a
    /// switch never counts, S2). A device keeping every original asks nothing (an empty `Have`).
    async fn ask_have(&self, ch: &mut Channel, peer: &str) -> anyhow::Result<()> { self.ask_have_part(ch, peer, 0).await.map(|_| ()) }

    /// Asks until the peer has answered about everything (one that knows `receive`).
    async fn ask_have_all(&self, ch: &mut Channel, peer: &str) -> anyhow::Result<()> {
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
    async fn answer_have(&self, ch: &mut Channel) -> anyhow::Result<()> {
        let ids = match ch.recv().await? { Msg::Have { ids } => ids, Msg::Busy => bail!(ALREADY_SYNCING), _ => bail!("protocol: have") };
        self.reply_have(ch, ids).await
    }

    async fn reply_have(&self, ch: &mut Channel, ids: Vec<String>) -> anyhow::Result<()> {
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

    /// Serves originals one at a time to a device that opened a `"fetch"` connection.
    async fn serve_fetch(&self, mut ch: Channel) -> anyhow::Result<()> {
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

#[cfg(test)]
mod pairing_tests {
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
}

mod log {
    pub fn debug(_m: &str) { #[cfg(debug_assertions)] eprintln!("[sync] {_m}"); }
}

#[cfg(test)]
mod tests {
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
}

#[cfg(test)]
mod chatgpt_fault_tests {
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

}

/// Optimize storage over the wire (plan C5): confirmations by `Have`, an original fetched back on
/// demand, and peers that are old, lie or send a wrong file.
#[cfg(test)]
mod offload_sync_tests {
    use super::*;
    use crate::model::{MediaKind, PostMeta};
    use crate::offload::{DeviceKind, Residency, Role};

    fn lib(name: &str) -> Arc<Library> {
        let d = std::env::temp_dir().join(format!("tl-offsync-{name}-{:016x}", rand::random::<u64>()));
        Arc::new(Library::open(&d).unwrap())
    }
    fn photo(lib: &Library, seed: u8) -> String {
        let img = image::RgbImage::from_fn(48, 32, |x, y| image::Rgb([x as u8 ^ seed, y as u8, seed]));
        let mut out = std::io::Cursor::new(Vec::new());
        image::codecs::jpeg::JpegEncoder::new_with_quality(&mut out, 90).encode_image(&img).unwrap();
        let (id, rel) = lib.put_blob(&out.into_inner(), "jpg").unwrap();
        let db = lib.db();
        db.upsert_post(&PostMeta { id: format!("p{seed}"), ..Default::default() }).unwrap();
        db.add_media(&id, &format!("p{seed}"), 0, &MediaKind::Photo, &rel, false).unwrap();
        id
    }
    fn file(lib: &Library, id: &str) -> std::path::PathBuf { lib.dir.join(blob_rel(id, "jpg")) }

    #[tokio::test(flavor = "multi_thread")]
    async fn a_server_confirms_and_the_original_comes_back_on_demand() {
        let (la, lb) = (lib("a"), lib("b"));
        let (a, b) = (SyncNode::new(la.clone()), SyncNode::new(lb.clone()));
        a.set_kind(DeviceKind::Server);
        let acct = Account::generate();
        let pa = a.start(Some(acct.clone()), "Server".into()).await.unwrap();
        b.start(Some(acct), "Phone".into()).await.unwrap();
        let id = photo(&la, 1);
        b.sync_with("127.0.0.1", pa).await.unwrap();
        assert!(file(&lb, &id).exists(), "the phone received the original");
        // the phone learned what the server is
        assert_eq!(lb.db().full_peers(now_ms()).unwrap(), (0, true));
        assert!(crate::offloader::switch_role_now(&lb, Role::Offloading).unwrap(), "a full server in the account: allowed");
        // nothing to free: the pass after each session leaves the removal to this test
        crate::offload_policy::set_policy(&lb, crate::offload_policy::Policy::Target { bytes: u64::MAX }).unwrap();
        crate::previews::make_photo_preview(&lb, &id).unwrap();
        assert!(!crate::offloader::offload_one(&lb, &id).unwrap(), "not confirmed yet");
        b.sync_with("127.0.0.1", pa).await.unwrap();
        let copies = lb.db().copies(&id).unwrap();
        assert_eq!(copies.len(), 1, "the server said yes");
        assert_eq!((copies[0].kind, copies[0].confirmation.asked_in_epoch), (DeviceKind::Server, 1));
        assert!(crate::offloader::offload_one(&lb, &id).unwrap());
        assert!(!file(&lb, &id).exists());
        // the server knows the phone no longer keeps everything; the phone never confirms
        assert_eq!(la.db().full_peers(now_ms()).unwrap(), (0, false));
        assert!(la.db().copies(&id).unwrap().is_empty(), "a full server asks nothing");
        // background sync does not fetch it again
        b.sync_with("127.0.0.1", pa).await.unwrap();
        assert!(!file(&lb, &id).exists() && lb.db().residency(&id).unwrap() == Some(Residency::Offloaded));
        // on demand: from a peer that lacks it (the phone itself has no original), then the server
        let progress = FetchProgress::default();
        let pb = b.status().port.unwrap();
        assert!(a.fetch_original(&id, &[], &progress).await.unwrap(), "already here: nothing to fetch");
        assert!(b.fetch_original(&id, &[("127.0.0.1".into(), pb), ("127.0.0.1".into(), pa)], &progress).await.unwrap());
        assert_eq!(progress.done.load(Ordering::SeqCst), progress.size.load(Ordering::SeqCst));
        assert!(file(&lb, &id).exists() && lb.db().residency(&id).unwrap() == Some(Residency::Present));
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn an_offloading_device_serves_no_original_and_a_wrong_file_is_refused() {
        let (la, lb) = (lib("a2"), lib("b2"));
        let (a, b) = (SyncNode::new(la.clone()), SyncNode::new(lb.clone()));
        let acct = Account::generate();
        let pa = a.start(Some(acct.clone()), "A".into()).await.unwrap();
        let pb = b.start(Some(acct), "B".into()).await.unwrap();
        let id = photo(&la, 2);
        b.sync_with("127.0.0.1", pa).await.unwrap();
        // b offloads (its confirmations are put in place directly)
        crate::offloader::switch_role(&lb, Role::Offloading, 0, true).unwrap();
        crate::offload_policy::set_policy(&lb, crate::offload_policy::Policy::Target { bytes: u64::MAX }).unwrap();
        crate::previews::make_photo_preview(&lb, &id).unwrap();
        { let db = lb.db(); db.record_copy(&id, "srv", 1, 0, now_ms()).unwrap(); db.copy_peer_seen("srv", DeviceKind::Server, now_ms()).unwrap(); }
        assert!(crate::offloader::offload_one(&lb, &id).unwrap());
        // a's original is damaged on disk (unknown to a): b refuses what a sends
        std::fs::write(file(&la, &id), b"\xFF\xD8\xFF\xE0 not the original").unwrap();
        let progress = FetchProgress::default();
        assert!(!b.fetch_original(&id, &[("127.0.0.1".into(), pa)], &progress).await.unwrap(), "hash mismatch: refused");
        assert_eq!(lb.db().residency(&id).unwrap(), Some(Residency::Offloaded));
        // a lost its copy and asks b: b has no original to give
        std::fs::remove_file(file(&la, &id)).unwrap();
        la.db().note_missing_files(|p| la.dir.join(p).exists()).unwrap();
        assert!(!a.fetch_original(&id, &[("127.0.0.1".into(), pb)], &progress).await.unwrap());
        // cancelled before it starts
        progress.cancel.store(true, Ordering::SeqCst);
        assert!(b.fetch_original(&id, &[("127.0.0.1".into(), pa)], &progress).await.is_err());
    }

    /// After a session the space policy runs by itself: the server's confirmation arrives and the
    /// original goes, with no call from the app.
    #[tokio::test(flavor = "multi_thread")]
    async fn the_space_policy_runs_after_a_session() {
        let (la, lb) = (lib("auto-a"), lib("auto-b"));
        let (a, b) = (SyncNode::new(la.clone()), SyncNode::new(lb.clone()));
        a.set_kind(DeviceKind::Server);
        let acct = Account::generate();
        let pa = a.start(Some(acct.clone()), "Server".into()).await.unwrap();
        b.start(Some(acct), "Phone".into()).await.unwrap();
        let id = photo(&la, 5);
        b.sync_with("127.0.0.1", pa).await.unwrap();
        assert!(crate::offloader::switch_role_now(&lb, Role::Offloading).unwrap());
        crate::offload_policy::set_policy(&lb, crate::offload_policy::Policy::Target { bytes: 0 }).unwrap();
        // this session brings the confirmation; the pass after it makes the preview and removes
        b.sync_with("127.0.0.1", pa).await.unwrap();
        assert_eq!(lb.db().residency(&id).unwrap(), Some(Residency::Offloaded));
        assert!(!file(&lb, &id).exists());
        // the server keeps everything: no pass there
        assert_eq!(la.db().residency(&id).unwrap(), Some(Residency::Present));
    }

    /// A device that removes originals joins an account with a large library: what it stores while
    /// the library arrives stays near its limit, not the whole library first and the removal after.
    #[tokio::test(flavor = "multi_thread")]
    async fn a_joining_device_that_removes_originals_never_stores_the_whole_library() {
        const PHOTOS: usize = 60;
        const LIMIT: usize = 10;
        let (la, lb) = (lib("join-a"), lib("join-b"));
        let (a, b) = (SyncNode::new(la.clone()), SyncNode::new(lb.clone()));
        a.set_kind(DeviceKind::Server);
        let acct = Account::generate();
        let pa = a.start(Some(acct.clone()), "Server".into()).await.unwrap();
        b.start(Some(acct), "Phone".into()).await.unwrap();
        let ids: Vec<String> = (0..PHOTOS).map(|i| photo(&la, i as u8)).collect();
        let size = std::fs::metadata(file(&la, &ids[0])).unwrap().len();
        crate::offloader::switch_role(&lb, Role::Offloading, 0, true).unwrap();
        crate::offload_policy::set_policy(&lb, crate::offload_policy::Policy::Target { bytes: size * LIMIT as u64 }).unwrap();
        let stored = { let lb = lb.clone(); move || ids.iter().filter(|id| file(&lb, id).exists()).count() };
        let done = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let watch = { let (done, stored) = (done.clone(), stored.clone()); std::thread::spawn(move || {
            let mut most = 0;
            while !done.load(Ordering::SeqCst) { most = most.max(stored()); }
            most
        }) };
        let mut after = vec![];
        for _ in 0..3 { b.sync_with("127.0.0.1", pa).await.unwrap(); after.push(stored()); }
        done.store(true, Ordering::SeqCst);
        let most = watch.join().unwrap();
        eprintln!("limit {LIMIT} of {PHOTOS} originals; most stored at once {most}; after each session {after:?}");
        assert!(most <= LIMIT + 5, "{most} originals were stored at once, the limit is {LIMIT}");
    }

    fn video(lib: &Library, seed: u8) -> String {
        let mut b = b"\0\0\0\x18ftypmp42\0\0\0\0mp42isom".to_vec();
        b.resize(4000, seed);
        let (id, rel) = lib.put_blob(&b, "mp4").unwrap();
        let db = lib.db();
        db.upsert_post(&PostMeta { id: format!("v{seed}"), ..Default::default() }).unwrap();
        db.add_media(&id, &format!("v{seed}"), 0, &MediaKind::Video, &rel, false).unwrap();
        id
    }
    fn state(lib: &Library, id: &str) -> Option<Residency> { lib.db().residency(id).unwrap() }
    fn count(lib: &Library, ids: &[String], s: Residency) -> usize { ids.iter().filter(|id| state(lib, id) == Some(s)).count() }
    /// `bytes` for `n` photos of these.
    fn size_of(lib: &Library, ids: &[String], n: usize) -> u64 {
        ids.iter().map(|id| std::fs::metadata(file(lib, id)).unwrap().len()).max().unwrap() * n as u64
    }
    fn removes_originals(lib: &Library, bytes: u64) {
        crate::offloader::switch_role(lib, Role::Offloading, 0, true).unwrap();
        crate::offload_policy::set_policy(lib, crate::offload_policy::Policy::Target { bytes }).unwrap();
    }
    /// A full device with photos and one that removes originals, in one account.
    async fn pair(name: &str, photos: usize, server: bool) -> (Arc<Library>, Arc<Library>, Arc<SyncNode>, Arc<SyncNode>, u16, Vec<String>) {
        let (la, lb) = (lib(&format!("{name}-a")), lib(&format!("{name}-b")));
        let (a, b) = (SyncNode::new(la.clone()), SyncNode::new(lb.clone()));
        if server { a.set_kind(DeviceKind::Server); }
        let acct = Account::generate();
        let pa = a.start(Some(acct.clone()), "A".into()).await.unwrap();
        b.start(Some(acct), "B".into()).await.unwrap();
        let ids = (0..photos).map(|i| photo(&la, i as u8)).collect();
        (la, lb, a, b, pa, ids)
    }

    /// The first session brings a preview of everything, originals up to the limit, and leaves the
    /// rest on the server that confirmed them.
    #[tokio::test(flavor = "multi_thread")]
    async fn previews_come_first_and_originals_only_up_to_the_limit() {
        let (la, lb, _a, b, pa, ids) = pair("first", 60, true).await;
        let limit = size_of(&la, &ids, 10);
        removes_originals(&lb, limit);
        b.measure_stored();
        b.sync_with("127.0.0.1", pa).await.unwrap();
        let most = b.measure_stored();
        assert!(most > 0 && most <= limit, "{most} bytes stored at once, the limit is {limit}");
        let (here, away) = (count(&lb, &ids, Residency::Present), count(&lb, &ids, Residency::Offloaded));
        assert!(here >= 9 && here + away == 60, "{here} here, {away} left on the server");
        for id in &ids { assert!(crate::previews::previews_complete(&lb, &lb.db(), id).unwrap()); }
        // nothing looks damaged, and the originals away are told as such
        let db = lb.db();
        assert_eq!(db.stats().unwrap().bad, 0);
        let feed = db.feed_filtered(&[], &[], crate::model::SearchScope::Both, Default::default(), &Default::default()).unwrap();
        assert_eq!((feed.len(), feed.iter().filter(|i| i.offloaded).count(), feed.iter().filter(|i| i.bad.is_some()).count()), (60, away, 0));
        let (n, bytes) = db.offloaded_totals().unwrap();
        assert_eq!((n as usize, bytes), (away, ids.iter().filter(|id| db.residency(id).unwrap() == Some(Residency::Offloaded)).map(|id| std::fs::metadata(file(&la, id)).unwrap().len()).sum()));
        drop(db);
        // one is viewed: it comes, and its own preview replaces the one the server sent
        let id = ids.iter().find(|id| state(&lb, id) == Some(Residency::Offloaded)).unwrap();
        assert!(b.fetch_original(id, &[("127.0.0.1".into(), pa)], &FetchProgress::default()).await.unwrap());
        assert_eq!(state(&lb, id), Some(Residency::Present));
        // back to keeping everything: the next session brings all of it
        crate::offloader::switch_role(&lb, Role::Full, 0, true).unwrap();
        b.sync_with("127.0.0.1", pa).await.unwrap();
        assert_eq!(count(&lb, &ids, Residency::Present), 60);
        assert_eq!(lb.db().offloaded_totals().unwrap(), (0, 0));
    }

    /// Without enough confirmations nothing is called safe elsewhere: the previews are there, the
    /// limit holds, and the rest stays wanted.
    #[tokio::test(flavor = "multi_thread")]
    async fn one_other_app_is_not_enough_to_leave_originals_there() {
        let (la, lb, _a, b, pa, ids) = pair("one", 30, false).await;
        let limit = size_of(&la, &ids, 5);
        removes_originals(&lb, limit);
        b.measure_stored();
        for _ in 0..3 { b.sync_with("127.0.0.1", pa).await.unwrap(); }
        assert!(b.measure_stored() <= limit);
        assert_eq!(count(&lb, &ids, Residency::Offloaded), 0);
        let here = count(&lb, &ids, Residency::Present);
        assert_eq!(here + count(&lb, &ids, Residency::Wanted), 30);
        let db = lb.db();
        assert_eq!(db.feed_filtered(&[], &[], crate::model::SearchScope::Both, Default::default(), &Default::default()).unwrap().iter().filter(|i| i.offloaded).count(), 30 - here);
        assert_eq!(db.stats().unwrap().bad, 0);
        assert_eq!(db.offloaded_totals().unwrap().0 as usize, 30 - here, "leaving the account would lose them here");
        // a restore from the bin needs the original (S11), wherever it was never stored
        let id = ids.iter().find(|id| db.is_awaited(id).unwrap()).unwrap().clone();
        drop(db);
        assert_eq!(lb.trash_apply(&[id.clone()], crate::rules::TrashAction::Trash).unwrap(), 1);
        assert_eq!(lb.trash_apply(&[id.clone()], crate::rules::TrashAction::Restore).unwrap(), 0);
        // it never says it keeps one it only has a preview of
        assert_eq!(lb.db().have_answer(&id, |p| lb.dir.join(p).exists()).unwrap(), None);
    }

    /// A server that knows no previews: the originals pass through in small amounts, each getting
    /// its preview here, and never go over the limit.
    #[tokio::test(flavor = "multi_thread")]
    async fn an_older_server_has_its_originals_pass_through() {
        let (la, lb, a, b, pa, ids) = pair("older", 60, true).await;
        a.speak_as_older(true);
        let limit = size_of(&la, &ids, 10);
        removes_originals(&lb, limit);
        b.measure_stored();
        for _ in 0..12 { b.sync_with("127.0.0.1", pa).await.unwrap(); }
        let most = b.measure_stored();
        assert!(most > 0 && most <= limit, "{most} bytes stored at once, the limit is {limit}");
        assert_eq!(count(&lb, &ids, Residency::Offloaded) + count(&lb, &ids, Residency::Present), 60, "everything came by once");
        for id in &ids { assert!(crate::previews::previews_complete(&lb, &lb.db(), id).unwrap()); }
        // the other way round: an older device that keeps everything gets everything
        let lc = lib("older-c");
        let c = SyncNode::new(lc.clone());
        c.speak_as_older(true);
        a.speak_as_older(false);
        c.start(a.account(), "C".into()).await.unwrap();
        c.sync_with("127.0.0.1", pa).await.unwrap();
        assert_eq!(count(&lc, &ids, Residency::Present), 60);
    }

    /// Two servers at once share one limit.
    #[tokio::test(flavor = "multi_thread")]
    async fn sessions_at_the_same_time_share_one_limit() {
        let (la, lb, a, b, pa, ids) = pair("both", 40, true).await;
        let lc = lib("both-c");
        let c = SyncNode::new(lc.clone());
        c.set_kind(DeviceKind::Server);
        let pc = c.start(a.account(), "C".into()).await.unwrap();
        c.sync_with("127.0.0.1", pa).await.unwrap();
        assert_eq!(count(&lc, &ids, Residency::Present), 40);
        let limit = size_of(&la, &ids, 7);
        for older in [false, true] {
            c.speak_as_older(older);
            removes_originals(&lb, limit);
            b.measure_stored();
            for _ in 0..3 {
                let (x, y) = tokio::join!(b.sync_with("127.0.0.1", pa), b.sync_with("127.0.0.1", pc));
                x.unwrap();
                y.unwrap();
            }
            let most = b.measure_stored();
            assert!(most <= limit, "{most} bytes stored at once, the limit is {limit}");
        }
        for id in &ids { assert!(crate::previews::previews_complete(&lb, &lb.db(), id).unwrap()); }
    }

    /// The disk has little room: what comes in leaves it its free space, whatever the policy.
    #[tokio::test(flavor = "multi_thread")]
    async fn a_nearly_full_disk_keeps_its_free_space() {
        let (la, lb, _a, b, pa, ids) = pair("low", 40, true).await;
        // room for the previews, what the database writes, and the small originals
        let used = crate::storage::size_of(&lb.dir).0;
        crate::storage::simulate_disk(&lb.dir, Some(used + crate::offload::KEEP_FREE + 12_000_000));
        crate::offloader::switch_role(&lb, Role::Offloading, 0, true).unwrap();
        // one original too large for what is left
        let mut big = std::fs::read(file(&la, &ids[0])).unwrap();
        big.resize(13_000_000, 7);
        let (large, rel) = la.put_blob(&big, "jpg").unwrap();
        la.db().add_media(&large, "p0", 1, &MediaKind::Photo, &rel, false).unwrap();
        crate::offload_policy::set_policy(&lb, crate::offload_policy::Policy::LowDisk { min_free: 0 }).unwrap();
        for _ in 0..2 { b.sync_with("127.0.0.1", pa).await.unwrap(); }
        assert!(crate::storage::free_space(&lb.dir).unwrap() >= crate::offload::KEEP_FREE, "{:?}", crate::storage::free_space(&lb.dir));
        assert_eq!(state(&lb, &large), Some(Residency::Offloaded), "shown by its preview, left on the server");
        assert!(count(&lb, &ids, Residency::Present) > 0);
        crate::storage::simulate_disk(&lb.dir, None);
    }

    /// Previews take room too: a disk with less than what always stays free takes no more of them,
    /// and the session still ends well.
    #[tokio::test(flavor = "multi_thread")]
    async fn previews_do_not_fill_the_disk_either() {
        let (_la, lb, _a, b, pa, ids) = pair("noroom", 30, true).await;
        crate::storage::simulate_disk(&lb.dir, Some(crate::offload::KEEP_FREE));
        removes_originals(&lb, u64::MAX);
        b.sync_with("127.0.0.1", pa).await.unwrap();
        assert_eq!(count(&lb, &ids, Residency::Wanted), 30);
        assert!(!ids.iter().any(|id| lb.db().has_preview(id).unwrap()));
        // with room again, everything is shown
        crate::storage::simulate_disk(&lb.dir, None);
        b.sync_with("127.0.0.1", pa).await.unwrap();
        assert!(ids.iter().all(|id| lb.db().has_preview(id).unwrap()));
    }

    /// Videos: a server makes no posters, so each passes through once the app has made one here.
    /// Until then they stay, and no more are asked for than fit.
    #[tokio::test(flavor = "multi_thread")]
    async fn videos_without_a_poster_stop_at_the_limit() {
        let (la, lb, _a, b, pa, _) = pair("video", 0, true).await;
        let ids: Vec<String> = (0..12).map(|i| video(&la, i)).collect();
        removes_originals(&lb, 5 * 4000);
        b.measure_stored();
        for _ in 0..2 { b.sync_with("127.0.0.1", pa).await.unwrap(); }
        assert_eq!((count(&lb, &ids, Residency::Present), count(&lb, &ids, Residency::Wanted)), (5, 7));
        for _ in 0..6 {
            // what the app does: a poster and the size of every video here without one
            for id in ids.iter().filter(|id| state(&lb, id) == Some(Residency::Present)) {
                let jpeg = lb.dir.join("poster.jpg");
                image::RgbImage::new(64, 36).save(&jpeg).unwrap();
                crate::previews::store_poster(&lb, id, &jpeg).unwrap();
                lb.db().set_media_sizes(&[(id, 64, 36)]).unwrap();
            }
            b.sync_with("127.0.0.1", pa).await.unwrap();
        }
        assert!(b.measure_stored() <= 5 * 4000);
        assert_eq!(count(&lb, &ids, Residency::Wanted), 0, "all came by, the limit kept");
        // a device that removes originals gives its posters to the next one
        let away = ids.iter().find(|id| state(&lb, id) == Some(Residency::Offloaded)).unwrap();
        let p = crate::previews::share(&lb, away).unwrap().unwrap();
        assert_eq!((p.w, p.h, p.bytes), (64, 36, 4000));
    }

    /// What a peer sends as a preview is not believed: no picture, a purged or unknown media,
    /// impossible sizes. And a preview never counts as the original.
    #[test]
    fn a_preview_from_a_peer_is_only_ever_a_preview() {
        let (la, lb) = (lib("prev-a"), lib("prev-b"));
        let id = photo(&la, 9);
        let ops = la.db().ops_since(&Default::default(), 100).unwrap();
        lb.db().apply_remote_counted(&ops, |_, _| false).unwrap();
        let sent = lb.dir.join("sent");
        let give = |id: &str, bytes: &[u8], w, h| { std::fs::write(&sent, bytes).unwrap(); crate::previews::store_from_peer(&lb, lb.epoch(), id, &sent, w, h, 5).unwrap() };
        let good = crate::previews::share(&la, &id).unwrap().unwrap();
        assert!(!give(&id, b"not a picture", 48, 32));
        assert!(!give(&id, &good.jpeg, 0, 32) && !give(&id, &good.jpeg, 1 << 20, 32));
        assert!(!give(&"a".repeat(64), &good.jpeg, 48, 32), "never heard of it");
        assert!(lb.db().media_row(&id).unwrap().is_none() && !lb.dir.join(crate::previews::preview_rel(&id, crate::previews::Kind::Display).unwrap()).exists());
        assert!(give(&id, &good.jpeg, good.w, good.h));
        assert_eq!(state(&lb, &id), Some(Residency::Wanted));
        assert!(!file(&lb, &id).exists());
        assert_eq!(lb.db().have_answer(&id, |p| lb.dir.join(p).exists()).unwrap(), None);
        assert!(crate::previews::store_from_peer(&lb, lb.epoch() + 1, &id, &sent, 48, 32, 5).is_err(), "the library was emptied meanwhile");
        // deleted permanently: nothing of it is kept, and nothing comes back
        assert_eq!(lb.trash_apply(&[id.clone()], crate::rules::TrashAction::Trash).unwrap(), 1);
        lb.trash_apply(&[id.clone()], crate::rules::TrashAction::Purge).unwrap();
        assert!(!give(&id, &good.jpeg, good.w, good.h));
        assert!(!lb.dir.join(crate::previews::preview_rel(&id, crate::previews::Kind::Display).unwrap()).exists());
        assert!(!lb.db().is_awaited(&id).unwrap() && lb.db().original_bytes(&id).unwrap().is_none());
    }

    /// The device begins to remove originals, or to keep them all, in the middle of a session: the
    /// files not received yet follow the new role.
    #[tokio::test(flavor = "multi_thread")]
    async fn a_role_switched_in_the_middle_of_a_session_counts_from_the_next_file() {
        let (la, lb) = (lib("mid-a"), lib("mid-b"));
        let ids: Vec<String> = (0..30).map(|i| photo(&la, i)).collect();
        let node = SyncNode::new(lb.clone());
        let (mut peer, task) = peer_of(&node);
        let limit = size_of(&la, &ids, 8);
        let blobs = old_peer_until_want(&mut peer, &la, None).await;
        assert_eq!(blobs.len(), 30, "a device that keeps everything asks for everything");
        node.measure_stored();
        for (i, (id, ext)) in blobs.iter().enumerate() {
            if i == 4 {
                while count(&lb, &ids, Residency::Present) < 4 { tokio::time::sleep(Duration::from_millis(5)).await; }
                removes_originals(&lb, limit);
            }
            send_file(&mut peer, &la, id, ext).await;
        }
        peer.send(&Msg::BlobsEnd).await.unwrap();
        assert!(matches!(peer.recv().await.unwrap(), Msg::Bye));
        task.await.unwrap().unwrap();
        let most = node.measure_stored();
        assert!(most <= limit, "{most} bytes stored at once, the limit is {limit}");
        assert!(count(&lb, &ids, Residency::Present) >= 4 && count(&lb, &ids, Residency::Offloaded) == 0, "nobody confirmed anything");

        // and back, while the other device is sending previews
        let (_la, lb, _a, b, pa, ids) = pair("back", 120, true).await;
        removes_originals(&lb, 0);
        let (l, n) = (lb.clone(), ids.clone());
        let flip = tokio::task::spawn_blocking(move || {
            while !n.iter().any(|id| l.db().has_preview(id).unwrap()) { std::thread::sleep(Duration::from_millis(1)); }
            crate::offloader::switch_role(&l, Role::Full, 0, true).unwrap();
        });
        b.sync_with("127.0.0.1", pa).await.unwrap();
        flip.await.unwrap();
        b.sync_with("127.0.0.1", pa).await.unwrap();
        assert_eq!(count(&lb, &ids, Residency::Present), 120);
    }

    fn peer_of(node: &Arc<SyncNode>) -> (Channel, tokio::task::JoinHandle<anyhow::Result<()>>) {
        let (w1, w2) = tokio::io::duplex(1 << 20);
        let (i2r, r2i) = session_keys(&[7; 32], &[1; 32], &[2; 32]);
        let peer = Channel { s: Box::new(w1), tx: i2r, rx: r2i, tx_n: 0, rx_n: 0, epoch: 0, revoked: node.account_revision.subscribe(), handshake_skew_ms: None, handshake_done_ms: 0 };
        let n = node.clone();
        (peer, tokio::spawn(async move { n.simulated_session(w2, false).await }))
    }
    /// A hand-written peer with the records of `lib`, up to the other side's `Want`.
    async fn old_peer_until_want(peer: &mut Channel, lib: &Library, offload: Option<OffloadHello>) -> Vec<(String, String)> {
        peer.send(&Msg::Hello { device: "old".into(), name: "Old".into(), vv: Default::default(), now_ms: now_ms(), instance: None, replaces: None, offload }).await.unwrap();
        peer.recv().await.unwrap();
        let ops = lib.db().ops_since(&Default::default(), 10_000).unwrap();
        for part in ops.chunks(100) { peer.send(&Msg::Ops { ops: part.to_vec() }).await.unwrap(); }
        peer.send(&Msg::OpsEnd).await.unwrap();
        loop { if matches!(peer.recv().await.unwrap(), Msg::OpsEnd) { break; } }
        peer.send(&Msg::Want { blobs: vec![] }).await.unwrap();
        loop { if matches!(peer.recv().await.unwrap(), Msg::BlobsEnd) { break; } }
        let Msg::Want { blobs } = peer.recv().await.unwrap() else { panic!("an older peer is sent one Want and nothing else") };
        blobs
    }
    async fn send_file(peer: &mut Channel, lib: &Library, id: &str, ext: &str) {
        let b = std::fs::read(lib.dir.join(blob_rel(id, ext))).unwrap();
        peer.send(&Msg::Blob { id: id.into(), ext: ext.into(), size: b.len() as u64 }).await.unwrap();
        for c in b.chunks(CHUNK) { peer.send_raw(c).await.unwrap(); }
    }

    /// A version from before optimize storage (nothing about it in its Hello): one `Want` of what
    /// may fit, a file that does not is read and dropped, and the session ends well.
    #[tokio::test(flavor = "multi_thread")]
    async fn a_version_that_never_heard_of_it_is_asked_for_what_fits() {
        let (la, lb) = (lib("ancient-a"), lib("ancient-b"));
        let ids: Vec<String> = (0..20).map(|i| photo(&la, i)).collect();
        let limit = size_of(&la, &ids, 3);
        removes_originals(&lb, limit);
        let node = SyncNode::new(lb.clone());
        node.measure_stored();
        let mut asked = HashSet::new();
        for _ in 0..8 {
            let (mut peer, task) = peer_of(&node);
            let blobs = old_peer_until_want(&mut peer, &la, None).await;
            for (id, ext) in &blobs { asked.insert(id.clone()); send_file(&mut peer, &la, id, ext).await; }
            peer.send(&Msg::BlobsEnd).await.unwrap();
            assert!(matches!(peer.recv().await.unwrap(), Msg::Bye), "nothing more to an older peer");
            task.await.unwrap().unwrap();
        }
        let most = node.measure_stored();
        assert!(most > 0 && most <= limit, "{most} bytes stored at once, the limit is {limit}");
        assert_eq!(count(&lb, &ids, Residency::Offloaded), 0, "an older version confirms nothing");
        assert_eq!(count(&lb, &ids, Residency::Present) + count(&lb, &ids, Residency::Wanted), 20);
        assert!(count(&lb, &ids, Residency::Present) >= 2);
    }

    /// On a real disk that is really full: a session fails, and the originals that may go still do.
    /// Needs a small volume of its own: `TL_SMALL_DISK=<its folder> cargo test … -- --ignored`.
    #[tokio::test(flavor = "multi_thread")]
    #[ignore = "needs a small volume (TL_SMALL_DISK)"]
    async fn a_full_disk_is_freed_after_a_failed_session() {
        use std::io::Write;
        let disk = std::path::PathBuf::from(std::env::var("TL_SMALL_DISK").unwrap());
        let la = lib("full-a");
        let lb = Arc::new(Library::open(&disk.join(format!("lib-{:08x}", rand::random::<u32>()))).unwrap());
        let (a, b) = (SyncNode::new(la.clone()), SyncNode::new(lb.clone()));
        a.set_kind(DeviceKind::Server);
        let acct = Account::generate();
        let pa = a.start(Some(acct.clone()), "Server".into()).await.unwrap();
        b.start(Some(acct), "Phone".into()).await.unwrap();
        let ids: Vec<String> = (0..20).map(|i| photo(&la, i)).collect();
        b.sync_with("127.0.0.1", pa).await.unwrap();
        assert_eq!(count(&lb, &ids, Residency::Present), 20);
        crate::offloader::switch_role(&lb, Role::Offloading, 0, true).unwrap();
        crate::offload_policy::set_policy(&lb, crate::offload_policy::Policy::Target { bytes: u64::MAX }).unwrap();
        b.sync_with("127.0.0.1", pa).await.unwrap();   // confirmed, nothing removed yet
        crate::offload_policy::set_policy(&lb, crate::offload_policy::Policy::default()).unwrap();
        // many new records on the other device, and not a byte left here
        for i in 20..220 { photo(&la, i); }
        let filler = disk.join("filler");
        let mut f = std::fs::File::create(&filler).unwrap();
        for size in [1 << 20, 4096, 1] { let block = vec![1u8; size]; while f.write_all(&block).is_ok() {} }
        let _ = f.sync_all();
        let first = b.sync_with("127.0.0.1", pa).await;
        eprintln!("on the full disk: {first:?}; originals here {}", count(&lb, &ids, Residency::Present));
        assert!(first.is_err(), "the disk was not full enough");
        assert!(count(&lb, &ids, Residency::Offloaded) > 0, "nothing was freed");
        for id in &ids { assert!(file(&la, id).exists()); }
        drop(f);
        std::fs::remove_file(&filler).unwrap();
        // (the server may still be ending the session that failed)
        tokio::time::sleep(Duration::from_millis(500)).await;
        let next = b.sync_with("127.0.0.1", pa).await;
        assert!(next.is_ok(), "with room again: {next:?}");
    }

    /// Three apps that all switch to removing originals (S4): none of them confirms any other,
    /// so nobody removes anything, whatever sessions run. (If devices that remove originals
    /// confirmed each other, all three would delete the only copies.)
    #[tokio::test(flavor = "multi_thread")]
    async fn devices_that_remove_originals_never_confirm_each_other() {
        let libs: Vec<Arc<Library>> = (0..3).map(|i| lib(&format!("trio{i}"))).collect();
        let nodes: Vec<Arc<SyncNode>> = libs.iter().map(|l| SyncNode::new(l.clone())).collect();
        let acct = Account::generate();
        let mut ports = vec![];
        for (i, n) in nodes.iter().enumerate() { ports.push(n.start(Some(acct.clone()), format!("App{i}")).await.unwrap()); }
        let id = photo(&libs[0], 4);
        for _ in 0..2 { for a in 0..3 { for b in 0..3 { if a != b { nodes[a].sync_with("127.0.0.1", ports[b]).await.unwrap(); } } } }
        for l in &libs {
            assert!(l.dir.join(blob_rel(&id, "jpg")).exists());
            assert_eq!(l.db().full_peers(now_ms()).unwrap(), (2, false), "two other full apps: switching is allowed");
            assert!(crate::offloader::switch_role_now(l, Role::Offloading).unwrap());
            // wants everything gone: still nothing may go, nobody confirms
            crate::offload_policy::set_policy(l, crate::offload_policy::Policy::Target { bytes: 0 }).unwrap();
            crate::previews::make_photo_preview(l, &id).unwrap();
        }
        for _ in 0..2 { for a in 0..3 { for b in 0..3 { if a != b { nodes[a].sync_with("127.0.0.1", ports[b]).await.unwrap(); } } } }
        for l in &libs {
            assert!(l.db().copies(&id).unwrap().is_empty(), "no device that removes originals says yes");
            assert!(!crate::offloader::offload_one(l, &id).unwrap());
            assert_eq!(l.db().full_peers(now_ms()).unwrap(), (0, false));
            assert!(!crate::offloader::switch_role_now(l, Role::Offloading).unwrap(), "already offloading");
        }
        // one goes back to keeping everything: the others' next sessions get one "yes" each,
        // which is not enough for an app (two are needed)
        assert!(crate::offloader::switch_role_now(&libs[0], Role::Full).unwrap());
        for _ in 0..2 { for a in 0..3 { for b in 0..3 { if a != b { nodes[a].sync_with("127.0.0.1", ports[b]).await.unwrap(); } } } }
        for l in &libs[1..] {
            assert_eq!(l.db().copies(&id).unwrap().len(), 1);
            assert!(!crate::offloader::offload_one(l, &id).unwrap(), "one app's yes is not enough");
        }
    }

    /// A peer of an older version (no `offload` in its Hello): the session runs as before, no
    /// `Have` is exchanged, and it never counts as a copy (S5).
    #[tokio::test(flavor = "multi_thread")]
    async fn an_old_peer_syncs_as_before_and_never_confirms() {
        let l = lib("old");
        let node = SyncNode::new(l.clone());
        crate::offloader::switch_role(&l, Role::Offloading, 0, true).unwrap();
        let (w1, w2) = tokio::io::duplex(1 << 20);
        let (i2r, r2i) = session_keys(&[7; 32], &[1; 32], &[2; 32]);
        let mut peer = Channel { s: Box::new(w1), tx: i2r, rx: r2i, tx_n: 0, rx_n: 0, epoch: 0, revoked: node.account_revision.subscribe(), handshake_skew_ms: None, handshake_done_ms: 0 };
        let n = node.clone();
        let task = tokio::spawn(async move { n.simulated_session(w2, false).await });
        peer.send(&Msg::Hello { device: "old".into(), name: "Old".into(), vv: Default::default(), now_ms: now_ms(), instance: None, replaces: None, offload: None }).await.unwrap();
        let Msg::Hello { offload, .. } = peer.recv().await.unwrap() else { panic!("hello") };
        assert_eq!(offload, Some(OffloadHello { full: false, server: false, previews: true }), "a new device says what it is");
        peer.send(&Msg::OpsEnd).await.unwrap();
        loop { if matches!(peer.recv().await.unwrap(), Msg::OpsEnd) { break; } }
        peer.send(&Msg::Want { blobs: vec![] }).await.unwrap();
        loop { if matches!(peer.recv().await.unwrap(), Msg::BlobsEnd) { break; } }
        assert!(matches!(peer.recv().await.unwrap(), Msg::Want { .. }));
        peer.send(&Msg::BlobsEnd).await.unwrap();
        assert!(matches!(peer.recv().await.unwrap(), Msg::Bye), "no Have to an old peer");
        task.await.unwrap().unwrap();
        assert_eq!(l.db().full_peers(now_ms()).unwrap(), (0, false), "an old peer is not counted");
    }

    /// A peer that answers "yes" for media it was not asked about: only what was asked counts.
    #[tokio::test(flavor = "multi_thread")]
    async fn yes_for_media_not_asked_about_is_ignored() {
        let l = lib("liar");
        let node = SyncNode::new(l.clone());
        let id = photo(&l, 3);
        crate::offloader::switch_role(&l, Role::Offloading, 0, true).unwrap();
        let (w1, w2) = tokio::io::duplex(1 << 20);
        let (i2r, r2i) = session_keys(&[7; 32], &[1; 32], &[2; 32]);
        let mut peer = Channel { s: Box::new(w1), tx: i2r, rx: r2i, tx_n: 0, rx_n: 0, epoch: 0, revoked: node.account_revision.subscribe(), handshake_skew_ms: None, handshake_done_ms: 0 };
        let n = node.clone();
        let task = tokio::spawn(async move { n.simulated_session(w2, false).await });
        peer.send(&Msg::Hello { device: "liar".into(), name: "Liar".into(), vv: Default::default(), now_ms: now_ms(), instance: None, replaces: None, offload: Some(OffloadHello { full: true, server: true, previews: false }) }).await.unwrap();
        peer.recv().await.unwrap();
        peer.send(&Msg::OpsEnd).await.unwrap();
        loop { if matches!(peer.recv().await.unwrap(), Msg::OpsEnd) { break; } }
        peer.send(&Msg::Want { blobs: vec![] }).await.unwrap();
        loop { if matches!(peer.recv().await.unwrap(), Msg::BlobsEnd) { break; } }
        assert!(matches!(peer.recv().await.unwrap(), Msg::Want { .. }));
        peer.send(&Msg::BlobsEnd).await.unwrap();
        // the responder answers our Have, then asks its own
        peer.send(&Msg::Have { ids: vec![id.clone()] }).await.unwrap();
        let Msg::HaveReply { yes } = peer.recv().await.unwrap() else { panic!("reply") };
        assert!(yes.is_empty(), "an offloading device never says yes (S4)");
        let Msg::Have { ids } = peer.recv().await.unwrap() else { panic!("have") };
        assert_eq!(ids, vec![id.clone()]);
        let other = "e".repeat(64);
        peer.send(&Msg::HaveReply { yes: vec![(id.clone(), 0), (other.clone(), 0)] }).await.unwrap();
        assert!(matches!(peer.recv().await.unwrap(), Msg::Bye));
        task.await.unwrap().unwrap();
        assert_eq!(l.db().copies(&id).unwrap().len(), 1);
        assert!(l.db().copies(&other).unwrap().is_empty(), "not asked: not recorded");
    }
}
