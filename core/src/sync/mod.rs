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
mod channel;
mod confirm;
mod pairing;
mod receive;
mod session;
mod transfer;
use channel::{hmac, hmac_ok, recv_json, send_json, session_keys, Channel, Hello1, Hello2, Hello3, Msg, OffloadHello};
use confirm::MAX_HAVE;
use pairing::{Pairing, PAIR_ATTEMPTS};
use receive::{Claims, Reserved, Room, NO_ROOM};
use session::ALREADY_SYNCING;
use transfer::CHUNK;
pub use channel::Wire;
pub use pairing::JoinState;
pub use transfer::{Ensure, EnsureState, EnsureStatus, FetchProgress, Transfer};

/// Largest op in the log, with room for the batch around it (see `Store::record`).
pub(crate) const MAX_OP_BYTES: usize = 15 << 20;

/// Connections being handshaken at once (more are closed at once), and how long a handshake may take.
const MAX_INCOMING: usize = 32;

const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(15);

#[derive(Clone)]
pub struct Account { pub key: [u8; 32], pub id: String }

impl Account {
    pub fn from_key(key: [u8; 32]) -> Account {
        let id = hex::encode(&Sha256::new().chain_update(b"tl-account-v1").chain_update(key).finalize()[..8]);
        Account { key, id }
    }
    pub fn generate() -> Account { Account::from_key(rand::random()) }
}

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

fn now_s() -> u64 { SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs()) }

fn now_ms() -> u64 { SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64) }

static IS_SERVER: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

/// Says what this process is: the server (an always-on device the account trusts with every
/// original; one confirmation from it is enough) or an app. The server sets it at startup.
pub fn set_device_kind(kind: crate::offload::DeviceKind) { IS_SERVER.store(kind == crate::offload::DeviceKind::Server, Ordering::SeqCst); }

/// Whether this process is the server (it never removes originals: the others rely on it).
pub fn is_server() -> bool { IS_SERVER.load(Ordering::SeqCst) }

fn process_kind() -> crate::offload::DeviceKind {
    if IS_SERVER.load(Ordering::SeqCst) { crate::offload::DeviceKind::Server } else { crate::offload::DeviceKind::App }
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
            self.lib.db().copies_belong_to(account.as_ref().map_or("", |a| &a.id))?;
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
        {
            let mut account = self.account.lock().unwrap();
            *account = None;
            // (should this fail, the next `start` does it)
            if let Err(e) = self.lib.db().copies_belong_to("") { log::debug(&format!("forgetting the account's devices: {e}")); }
        }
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
}

#[cfg(test)]
mod pairing_tests;

mod log {
    pub fn debug(_m: &str) { #[cfg(debug_assertions)] eprintln!("[sync] {_m}"); }
}

#[cfg(test)]
mod tests;

#[cfg(test)]
mod chatgpt_fault_tests;

#[cfg(test)]
mod offload_sync_tests;
