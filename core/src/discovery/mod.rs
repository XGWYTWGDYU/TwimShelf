//! Finding the account's other devices on the local network and deciding when to sync with
//! them — what the native apps' `SyncService` does with Bonjour, here once for every front end.
//!
//! * Advertises this device as `<type>.local.` (`_twlib._tcp`, the debug Mac build
//!   `_twlib-debug._tcp`) with the TXT fields the native apps use (`dev`, `name`, `acct`, `rev`),
//!   so native and Flutter devices find each other.
//! * Browses for the same type; every resolved service of another device is a peer, by device id.
//! * Every 20 s, and 3 s after a local change, syncs with the account's reachable peers. One side
//!   of each pair starts (the smaller device id), but either does when the pair has not synced
//!   for a minute (discovery can be one-sided); two sessions at once are refused by the node.
//! * An address whose last attempt failed is dropped and the device looked up again (an app that
//!   restarted listens on a new port).
//! * A device on several networks at once (Wi-Fi and Ethernet on different LANs, a VPN, a VM
//!   bridge) announces several addresses, and only some are reachable from here. Every address is
//!   kept; those on one of this device's own subnets come first, then the one that worked last,
//!   and a round tries them in that order until one connects.
//!
//! Sessions themselves (protocol, crypto, merging) are not known here: `Syncs` is all this module
//! needs of them, and `sync::SyncNode` implements it.
//!
//! mDNS itself is a backend: the system's Bonjour on Apple platforms (`dnssd.rs`, the daemon the
//! native apps use too), the `mdns-sd` responder elsewhere (`mdnssd.rs`).
use serde::Serialize;
use std::collections::{BTreeMap, HashMap};
use std::future::Future;
use std::net::Ipv4Addr;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::{channel, Sender};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// Discovery on Apple devices: the system's Bonjour.
#[cfg(target_vendor = "apple")]
mod dnssd;
/// Discovery on Android, Windows and Linux: mDNS of its own.
#[cfg(not(target_vendor = "apple"))]
mod mdnssd;

/// Whoever syncs with the devices found here.
pub trait Syncs: Send + Sync {
    fn state(&self) -> SyncState;
    /// This device keeps every original (announced as its role).
    fn keeps_originals(&self) -> bool;
    /// One session with the device at this address; whether it succeeded (a failure is in
    /// `SyncState::failed` from then on).
    fn sync_with(self: Arc<Self>, host: String, port: u16) -> Pin<Box<dyn Future<Output = bool> + Send>>;
}

/// What deciding whom to sync with takes.
pub struct SyncState {
    pub device_id: String,
    pub account_id: Option<String>,
    /// The port it listens on; none while it does not.
    pub port: Option<u16>,
    /// The devices a session is running with.
    pub in_session: Vec<String>,
    /// When each device last synced (Unix seconds).
    pub last_sync: HashMap<String, u64>,
    /// `address:port` → why the last session with it failed.
    pub failed: BTreeMap<String, String>,
}

/// What a backend reports: a service of the type resolved (again), or gone.
pub(crate) enum Found {
    Resolved { key: String, port: u16, txt: HashMap<String, String>, v4: Vec<Ipv4Addr> },
    Removed(String),
}

/// An mDNS implementation: advertise this device, browse for the others.
pub(crate) trait Backend: Send + Sync {
    /// Publishes (replacing the previous publication) `instance` on `port` with these TXT fields.
    fn register(&self, instance: &str, device: &str, port: u16, txt: &[(&str, String)]) -> anyhow::Result<()>;
    /// (Re)starts browsing; every service is resolved anew into `sink`.
    fn browse(&self, sink: Sender<Found>) -> anyhow::Result<()>;
    /// The network carries mDNS (a multicast join, or the system's daemon accepted the service).
    fn network_ok(&self) -> bool;
    /// Why the network does not carry it, as a catalog key (none: no specific reason known).
    fn error(&self) -> Option<String> { None }
    fn shutdown(&self);
}

fn backend(service_type: &str) -> anyhow::Result<Box<dyn Backend>> {
    #[cfg(target_vendor = "apple")]
    return Ok(Box::new(dnssd::DnsSd::new(service_type)?));
    #[cfg(not(target_vendor = "apple"))]
    return Ok(Box::new(mdnssd::MdnsSd::new(service_type)?));
}

/// A device of the network seen through discovery.
#[derive(Clone, Debug, Serialize, PartialEq)]
pub struct Peer {
    pub device: String,
    pub name: String,
    /// The sync account it belongs to (devices of other accounts are listed but never synced).
    pub account: Option<String>,
    /// What it is (`mac`, `iphone`, `ipad`, `android-phone`, `android-tablet`, `windows`,
    /// `linux`); none from an app that does not say.
    pub kind: Option<String>,
    /// Optimize storage: `full` (keeps every original) or `offloading`, as it announces it; none
    /// from an app that does not say. For display only: anyone on the network can write a TXT
    /// record, so what counts for confirmations is the authenticated Hello (`sync::PeerInfo`).
    #[serde(default)]
    pub role: Option<String>,
    pub host: Option<String>,
    pub port: Option<u16>,
    /// Every IPv4 address announced for it, best first (`host` is the first).
    #[serde(skip)]
    addrs: Vec<Ipv4Addr>,
    #[serde(skip)]
    fullname: String,
    #[serde(skip)]
    rev: String,
}

/// What the app shows: peers, and whether the network works at all.
#[derive(Clone, Debug, Serialize)]
pub struct DiscoveryStatus {
    pub running: bool,
    /// At least one non-loopback address successfully joined mDNS multicast.
    pub network_ok: bool,
    pub peers: Vec<Peer>,
    /// Why discovery could not start or stopped (no multicast on this network, …).
    pub error: Option<String>,
}

pub struct Discovery {
    node: Arc<dyn Syncs>,
    mdns: Box<dyn Backend>,
    sink: Mutex<Sender<Found>>,
    device_name: String,
    device_kind: String,
    peers: Mutex<HashMap<String, Peer>>,
    error: Mutex<Option<String>>,
    stop: AtomicBool,
    /// A local change asks for a sync this many ms after the epoch (0: none pending).
    change_at: AtomicU64,
    /// "立即同步": sync with everyone at the next tick, whichever side would normally start.
    force: AtomicBool,
    handled_failures: Mutex<Vec<String>>,
    /// The address each device was last reached at (tried first next time).
    reached: Mutex<HashMap<String, Ipv4Addr>>,
    /// The device id this device last published (its identity may be renewed: published again).
    published: Mutex<String>,
}

fn now_ms() -> u64 { SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64) }

impl Discovery {
    /// Starts advertising and browsing; the node must already be started (its listener has a
    /// port). `service_type` without the domain, e.g. `_twlib._tcp`.
    pub fn start(node: Arc<dyn Syncs>, service_type: &str, device_name: &str) -> anyhow::Result<Arc<Discovery>> {
        Self::start_as(node, service_type, device_name, "")
    }

    /// As `start`, also saying what kind of device this is (see `Peer::kind`).
    pub fn start_as(node: Arc<dyn Syncs>, service_type: &str, device_name: &str, device_kind: &str) -> anyhow::Result<Arc<Discovery>> {
        let mdns = backend(service_type).map_err(|_| anyhow::anyhow!("sync.err.paused"))?;
        let (sink, found) = channel();
        let d = Arc::new(Discovery {
            node,
            mdns,
            sink: Mutex::new(sink),
            device_name: device_name.to_string(),
            device_kind: device_kind.to_string(),
            peers: Mutex::new(HashMap::new()),
            error: Mutex::new(None),
            stop: AtomicBool::new(false),
            change_at: AtomicU64::new(0),
            force: AtomicBool::new(false),
            handled_failures: Mutex::new(Vec::new()),
            reached: Mutex::new(HashMap::new()),
            published: Mutex::new(String::new()),
        });
        let me = d.clone();
        std::thread::Builder::new().name("tl-discovery-found".into()).spawn(move || {
            while !me.stop.load(Ordering::Relaxed) {
                match found.recv_timeout(Duration::from_millis(500)) {
                    Ok(Found::Resolved { key, port, txt, v4 }) => me.resolved(key, port, &txt, v4),
                    Ok(Found::Removed(key)) => me.removed(&key),
                    Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => break,
                    Err(_) => {}
                }
            }
        }).map_err(|e| { d.stop(); e })?;
        // Stop spawned readers and the backend if initialization fails.
        if let Err(e) = d.advertise().and_then(|_| d.browse()) { d.stop(); return Err(e); }
        let me = d.clone();
        std::thread::Builder::new().name("tl-sync-schedule".into()).spawn(move || me.schedule()).map_err(|e| { d.stop(); e })?;
        Ok(d)
    }

    /// (Re)starts browsing: every device is resolved again.
    fn browse(self: &Arc<Self>) -> anyhow::Result<()> {
        let sink = self.sink.lock().unwrap().clone();
        self.mdns.browse(sink)
    }

    pub fn stop(&self) {
        self.stop.store(true, Ordering::Relaxed);
        self.mdns.shutdown();
    }

    /// Publishes this device (again: a new `rev` tells the others to look its port up anew).
    fn advertise(&self) -> anyhow::Result<()> {
        let st = self.node.state();
        let port = st.port.ok_or_else(|| anyhow::anyhow!("sync listener not running"))?;
        let dev = st.device_id.clone();
        *self.published.lock().unwrap() = dev.clone();
        let short: String = dev.chars().take(4).collect();
        // a DNS-SD instance name is one label of at most 63 bytes: a long device name is cut (at a
        // character), or the registration fails and nobody finds this device
        let room = 63 - "·".len() - short.len();
        let mut name = self.device_name.clone();
        while name.len() > room { name.pop(); }
        let instance = format!("{name}·{short}");
        let mut props: Vec<(&str, String)> = vec![("dev", dev.clone()), ("name", self.device_name.clone()), ("rev", format!("{:x}", rand::random::<u64>()))];
        if let Some(a) = &st.account_id { props.push(("acct", a.clone())); }
        if !self.device_kind.is_empty() { props.push(("kind", self.device_kind.clone())); }
        props.push(("role", if self.node.keeps_originals() { "full" } else { "offloading" }.to_string()));
        self.mdns.register(&instance, &dev, port, &props)
    }

    /// Publishes this device again (its role changed). The others show the new one at their next
    /// look-up (every minute); their sync status has it at the next session (the Hello).
    pub fn readvertise(&self) {
        self.note(self.advertise());
    }

    fn resolved(&self, key: String, port: u16, txt: &HashMap<String, String>, v4: Vec<Ipv4Addr>) {
        let Some(dev) = txt.get("dev").filter(|d| !d.is_empty()).cloned() else { return };
        // this device's own publication (its listener's port); one with this id at another port
        // is either an old publication of its own (nothing answers there) or another install with
        // the same identity, which the session's Hello then tells apart (`sync_with`)
        let st = self.node.state();
        if dev == st.device_id && st.port == Some(port) { return; }
        let rev = txt.get("rev").cloned().unwrap_or_default();
        let mut peers = self.peers.lock().unwrap();
        // the same publication seen on another interface (or again): add its addresses; a new
        // publication (the app restarted, the network changed) starts over
        let mut addrs = match peers.get(&dev) {
            Some(old) if old.rev == rev && old.port == Some(port) => old.addrs.clone(),
            _ => vec![],
        };
        addrs.extend(v4);
        let reached = self.reached.lock().unwrap().get(&dev).copied();
        let addrs = rank_addresses(addrs, &local_v4_nets(), reached);
        // IPv4 only (link-local IPv6 needs a scope id the sync client does not keep)
        let Some(host) = addrs.first().map(|a| a.to_string()) else { return };
        let peer = Peer {
            device: dev.clone(),
            name: txt.get("name").filter(|n| !n.is_empty()).cloned().unwrap_or_else(|| key.clone()),
            account: txt.get("acct").filter(|a| !a.is_empty()).cloned(),
            kind: txt.get("kind").filter(|k| !k.is_empty()).cloned(),
            role: txt.get("role").filter(|r| matches!(r.as_str(), "full" | "offloading")).cloned(),
            host: Some(host),
            port: Some(port),
            addrs,
            fullname: key,
            rev,
        };
        peers.insert(dev, peer);
    }

    fn removed(&self, key: &str) {
        for p in self.peers.lock().unwrap().values_mut() {
            if p.fullname == key { p.host = None; p.port = None; p.addrs.clear(); }
        }
    }

    /// The outcome of publishing or looking up: a failure shows as paused until one succeeds.
    fn note(&self, r: anyhow::Result<()>) {
        *self.error.lock().unwrap() = r.is_err().then(|| "sync.err.paused".into());
    }

    /// A local change: sync in 3 s (more changes meanwhile push it back).
    pub fn changed(&self) { self.change_at.store(now_ms() + 3000, Ordering::Relaxed); }

    /// 立即同步: every device of the account, whichever side would normally start.
    pub fn sync_now(self: &Arc<Self>) {
        // look everyone up again: a restarted app has a new port
        self.note(self.browse());
        self.force.store(true, Ordering::Relaxed);
    }

    /// The network changed (wake from sleep, back to the foreground): advertise and look up again.
    pub fn rediscover(self: &Arc<Self>) {
        for p in self.peers.lock().unwrap().values_mut() { p.host = None; p.port = None; p.addrs.clear(); }
        self.note(self.advertise());
        self.sync_now();
    }

    pub fn status(&self) -> DiscoveryStatus {
        let mut peers: Vec<Peer> = self.peers.lock().unwrap().values().cloned().collect();
        peers.sort_by(|a, b| a.name.cmp(&b.name));
        let running = !self.stop.load(Ordering::Relaxed);
        let network_ok = running && self.mdns.network_ok();
        // the backend's own reason first (the system refused: the Local Network permission)
        DiscoveryStatus { running, network_ok, peers, error: if running && !network_ok {
            Some(self.mdns.error().unwrap_or_else(|| "sync.err.paused".into()))
        } else { self.error.lock().unwrap().clone() } }
    }

    fn schedule(self: Arc<Self>) {
        let mut last_round: Option<Instant> = None;
        let mut last_retry = Instant::now();
        let mut last_browse = Instant::now();
        while !self.stop.load(Ordering::Relaxed) {
            std::thread::sleep(Duration::from_millis(500));
            // the system's mDNS connection can go (iOS cuts a suspended app's): announce and look
            // again every 10 s until it works, rather than staying "paused"
            if !self.mdns.network_ok() && last_retry.elapsed() >= Duration::from_secs(10) {
                last_retry = Instant::now();
                if self.advertise().is_ok() { let _ = self.browse(); }
            }
            self.drop_failed();
            // the identity was renewed (another install had the same one): published anew
            if *self.published.lock().unwrap() != self.node.state().device_id { self.readvertise(); }
            // a device that joined or left an account announces itself again under the same name:
            // a browse alone may never report it anew, so its old TXT (no account) would stay.
            // Look everyone up again every minute (one mDNS query), sooner while a device is seen
            // without an account (it may be about to join this one).
            let unknown = self.peers.lock().unwrap().values().any(|p| p.account.is_none());
            let every = Duration::from_secs(if unknown { 15 } else { 60 });
            if last_browse.elapsed() >= every {
                last_browse = Instant::now();
                let _ = self.browse();
            }
            let change = self.change_at.load(Ordering::Relaxed);
            let due_change = change != 0 && now_ms() >= change;
            let forced = self.force.swap(false, Ordering::Relaxed);
            if forced || due_change || last_round.is_none_or(|last| last.elapsed() >= Duration::from_secs(20)) {
                if due_change { self.change_at.store(0, Ordering::Relaxed); }
                last_round = Some(Instant::now());
                self.sync_all(forced);
            }
        }
    }

    /// One round: the account's reachable peers, by the rule of who starts. A device with a
    /// session running already is left alone (a long first sync is not a pair that "has not
    /// synced for a minute").
    fn sync_all(self: &Arc<Self>, forced: bool) {
        let st = self.node.state();
        let Some(mine) = st.account_id.clone() else { return };
        let now = now_ms() / 1000;
        let targets: Vec<(String, Vec<Ipv4Addr>, u16)> = self.peers.lock().unwrap().values()
            .filter(|p| p.account.as_deref() == Some(mine.as_str()))
            .filter(|p| !st.in_session.contains(&p.device))
            .filter(|p| {
                let last = st.last_sync.get(&p.device).copied().unwrap_or(0);
                forced || st.device_id < p.device || now.saturating_sub(last) > 60
            })
            .filter(|p| p.host.is_some() && !p.addrs.is_empty())
            .filter_map(|p| Some((p.device.clone(), p.addrs.clone(), p.port?)))
            .collect();
        for (device, addrs, port) in targets {
            let me = self.clone();
            crate::runtime::runtime().spawn(async move {
                // one address: as before (its failure is reported). Several: the first that
                // accepts a connection is used, and remembered.
                let host = if addrs.len() == 1 { addrs[0] } else {
                    match first_reachable(&addrs, port).await { Some(a) => a, None => addrs[0] }
                };
                if me.node.clone().sync_with(host.to_string(), port).await {
                    me.reached_at(&device, host);
                }
            });
        }
    }

    /// `device` answered at `addr`: try it first from now on.
    fn reached_at(&self, device: &str, addr: Ipv4Addr) {
        self.reached.lock().unwrap().insert(device.to_string(), addr);
        if let Some(p) = self.peers.lock().unwrap().get_mut(device) {
            if let Some(i) = p.addrs.iter().position(|a| *a == addr) {
                let a = p.addrs.remove(i);
                p.addrs.insert(0, a);
                p.host = Some(a.to_string());
            }
        }
    }

    /// An address whose last attempt failed may be stale: forget it so the device is resolved again.
    fn drop_failed(self: &Arc<Self>) {
        let st = self.node.state();
        let stale = new_failures(&mut self.handled_failures.lock().unwrap(), &st.failed);
        if stale.is_empty() { return; }
        let mut peers = self.peers.lock().unwrap();
        let mut lookup = false;
        for p in peers.values_mut() {
            let Some(port) = p.port else { continue };
            let before = p.addrs.len();
            p.addrs.retain(|a| !stale.contains(&format!("{a}:{port}")));
            if p.addrs.len() == before { continue; }
            // another address of the device may still work; none left: look it up again
            p.host = p.addrs.first().map(|a| a.to_string());
            if p.host.is_none() { p.port = None; lookup = true; }
        }
        drop(peers);
        if lookup { let _ = self.browse(); }
    }
}

/// This device's IPv4 networks (address, netmask), loopback excluded.
fn local_v4_nets() -> Vec<(Ipv4Addr, Ipv4Addr)> {
    if_addrs::get_if_addrs().unwrap_or_default().into_iter().filter_map(|i| match i.addr {
        if_addrs::IfAddr::V4(v4) if !v4.ip.is_loopback() => Some((v4.ip, v4.netmask)),
        _ => None,
    }).collect()
}

fn same_subnet(a: Ipv4Addr, (ip, mask): (Ipv4Addr, Ipv4Addr)) -> bool {
    let m = u32::from(mask);
    m != 0 && u32::from(a) & m == u32::from(ip) & m
}

/// A peer's addresses, best first: on a subnet of this device (directly reachable), the one it
/// was reached at last, a private LAN address, link-local, anything else, loopback last
/// (another device's 127.0.0.1 is this device — it only works when both run on one machine, as
/// in the tests). Otherwise the order they were announced in.
fn rank_addresses(mut addrs: Vec<Ipv4Addr>, local: &[(Ipv4Addr, Ipv4Addr)], reached: Option<Ipv4Addr>) -> Vec<Ipv4Addr> {
    let mut seen = std::collections::HashSet::new();
    addrs.retain(|a| !a.is_unspecified() && !a.is_multicast() && seen.insert(*a));
    addrs.sort_by_key(|a| (
        a.is_loopback(),
        !local.iter().any(|n| same_subnet(*a, *n)),
        Some(*a) != reached,
        a.is_link_local(),
        !a.is_private(),
    ));
    addrs
}

/// The first of `addrs` (in order) that accepts a TCP connection within a short time.
async fn first_reachable(addrs: &[Ipv4Addr], port: u16) -> Option<Ipv4Addr> {
    for a in addrs {
        let c = tokio::time::timeout(Duration::from_millis(1500), tokio::net::TcpStream::connect((*a, port))).await;
        if matches!(c, Ok(Ok(_))) { return Some(*a); }
    }
    None
}

/// The addresses whose failure has not been acted on yet. A failure that is gone (the address
/// worked again) is forgotten, so the same failure coming back later counts as new.
fn new_failures(handled: &mut Vec<String>, failed: &std::collections::BTreeMap<String, String>) -> Vec<String> {
    let current: Vec<String> = failed.iter().map(|(addr, err)| format!("{addr} {err}")).collect();
    handled.retain(|key| current.contains(key));
    let mut stale = Vec::new();
    for (key, addr) in current.into_iter().zip(failed.keys()) {
        if !handled.contains(&key) { handled.push(key); stale.push(addr.clone()); }
    }
    stale
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn a_failure_is_acted_on_once_until_the_address_has_worked_again() {
        let failed = std::collections::BTreeMap::from([("10.0.0.5:7000".to_string(), "timeout".to_string())]);
        let mut handled = Vec::new();
        assert_eq!(new_failures(&mut handled, &failed), ["10.0.0.5:7000"]);
        assert!(new_failures(&mut handled, &failed).is_empty(), "the same failure again: nothing new");
        assert!(new_failures(&mut handled, &Default::default()).is_empty());
        assert!(handled.is_empty(), "it worked: forgotten");
        assert_eq!(new_failures(&mut handled, &failed), ["10.0.0.5:7000"], "it failed again later");
    }

    #[test]
    fn status_reports_the_error_key() {
        let status = DiscoveryStatus { running: true, network_ok: false, peers: vec![], error: Some("sync.err.paused".into()) };
        let json = serde_json::to_value(status).unwrap();
        assert_eq!(json["network_ok"], false);
        assert_eq!(json["error"], "sync.err.paused");
    }

    fn ips(v: &[&str]) -> Vec<Ipv4Addr> { v.iter().map(|s| s.parse().unwrap()).collect() }

    #[test]
    fn a_lan_address_beats_loopback_and_link_local() {
        let v = rank_addresses(ips(&["127.0.0.1", "169.254.3.4", "8.8.8.8", "192.168.1.20", "10.0.0.5", "192.168.1.20"]), &[], None);
        assert_eq!(v, ips(&["192.168.1.20", "10.0.0.5", "8.8.8.8", "169.254.3.4", "127.0.0.1"]), "announced order among equals, duplicates once");
    }

    #[test]
    fn a_multi_homed_peer_is_reached_on_this_devices_subnet() {
        // the peer is on Ethernet 10.0.0.0/24 and Wi-Fi 192.168.1.0/24; this device on Wi-Fi only
        let local = [("192.168.1.7".parse().unwrap(), "255.255.255.0".parse().unwrap())];
        let v = rank_addresses(ips(&["10.0.0.5", "192.168.1.20"]), &local, None);
        assert_eq!(v[0].to_string(), "192.168.1.20");
        // a VPN / bridge address is never preferred over the shared LAN
        let v = rank_addresses(ips(&["172.17.0.1", "100.100.1.2", "192.168.1.20"]), &local, None);
        assert_eq!(v[0].to_string(), "192.168.1.20");
        // no shared subnet (routed networks): the address that worked last comes first
        let v = rank_addresses(ips(&["10.0.0.5", "10.8.0.9"]), &[], Some("10.8.0.9".parse().unwrap()));
        assert_eq!(v[0].to_string(), "10.8.0.9");
        // but a directly reachable address still beats it
        let v = rank_addresses(ips(&["10.8.0.9", "192.168.1.20"]), &local, Some("10.8.0.9".parse().unwrap()));
        assert_eq!(v[0].to_string(), "192.168.1.20");
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn the_first_address_that_answers_is_used() {
        let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = l.local_addr().unwrap().port();
        // 192.0.2.1 (TEST-NET-1) never answers, except behind a VPN that takes every connection itself
        let test_net = tokio::net::TcpStream::connect(("192.0.2.1", port));
        if matches!(tokio::time::timeout(Duration::from_secs(1), test_net).await, Ok(Ok(_))) {
            eprintln!("not checked: a VPN on this computer answers for every address");
            return;
        }
        let got = first_reachable(&ips(&["192.0.2.1", "127.0.0.1"]), port).await;
        assert_eq!(got, Some("127.0.0.1".parse().unwrap()));
        assert_eq!(first_reachable(&ips(&["192.0.2.1"]), port).await, None);
    }
}
