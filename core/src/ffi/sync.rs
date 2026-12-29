//! Sync over the local network, and finding the other devices.
use super::*;

pub(super) static SYNC: Mutex<Option<Arc<crate::sync::SyncNode>>> = Mutex::new(None);

/// The sync node if something asked for it already (asking for the running work does not make one).
pub(super) fn started() -> Option<Arc<crate::sync::SyncNode>> { SYNC.lock().unwrap().clone() }

pub(super) fn node() -> anyhow::Result<Arc<crate::sync::SyncNode>> {
    let mut g = SYNC.lock().unwrap();
    if g.is_none() { *g = Some(crate::sync::SyncNode::new(lib()?)); }
    Ok(g.clone().unwrap())
}

fn key_from_hex(h: &str) -> anyhow::Result<[u8; 32]> {
    hex::decode(h.trim())?.try_into().map_err(|_| anyhow::anyhow!("bad account key"))
}

/// Generates a new account key (hex). The app stores it in the Keychain.
#[no_mangle]
pub extern "C" fn tl_sync_new_account() -> *mut c_char { guard_ptr(|| {
    out(serde_json::json!({ "ok": hex::encode(crate::sync::Account::generate().key) }).to_string())
}) }

/// Starts (or reconfigures) the node; empty key = not yet joined. Returns the listening port.
#[no_mangle]
pub extern "C" fn tl_sync_start(account_key_hex: *const c_char, device_name: *const c_char) -> *mut c_char {
    with(|_| {
        let n = node()?;
        let k = s(account_key_hex);
        let acct = if k.is_empty() { None } else { Some(crate::sync::Account::from_key(key_from_hex(&k)?)) };
        crate::runtime::runtime().block_on(n.start(acct, s(device_name)))
    })
}

#[no_mangle]
pub extern "C" fn tl_sync_restart_listener() -> *mut c_char {
    with(|_| { let n = node()?; crate::runtime::runtime().block_on(n.restart_listener()) })
}

#[no_mangle]
pub extern "C" fn tl_sync_status() -> *mut c_char { with(|_| Ok(node()?.status())) }

#[no_mangle]
pub extern "C" fn tl_sync_pair_begin() -> *mut c_char { with(|_| node()?.begin_pairing()) }

#[no_mangle]
pub extern "C" fn tl_sync_pair_cancel() { guard((), || { if let Ok(n) = node() { n.cancel_pairing() } }) }

#[no_mangle]
pub extern "C" fn tl_sync_join(host: *const c_char, port: u16, code: *const c_char) -> *mut c_char {
    with(|_| { let n = node()?; let _g = crate::runtime::runtime().enter(); n.join(s(host), port, s(code)); Ok(()) })
}

/// Fire-and-forget sync with one peer; progress shows up in `tl_sync_status`.
#[no_mangle]
pub extern "C" fn tl_sync_with(host: *const c_char, port: u16) -> *mut c_char {
    with(|_| {
        let n = node()?;
        let host = s(host);
        crate::runtime::runtime().spawn(async move { let _ = n.sync_with(&host, port).await; });
        Ok(())
    })
}

/// Models installed on a same-account peer (blocking, ≤ 10 s; call off the main thread).
#[no_mangle]
pub extern "C" fn tl_sync_peer_models(host: *const c_char, port: u16) -> *mut c_char {
    with(|_| {
        let n = node()?;
        let host = s(host);
        crate::runtime::runtime().block_on(async { tokio::time::timeout(std::time::Duration::from_secs(10), n.peer_models(&host, port)).await })
            .map_err(|_| anyhow::anyhow!(tr!("sync.timeout")))?
    })
}

/// Starts copying one model from a peer; progress via `tl_model_status`.
#[no_mangle]
pub extern "C" fn tl_sync_pull_model(host: *const c_char, port: u16, id: *const c_char, label: *const c_char, total: u64) -> *mut c_char {
    with(|_| {
        let n = node()?;
        let (host, id, label) = (s(host), s(id), s(label));
        crate::ai::models::checked_id(&id)?;
        let operation = crate::ai::models::begin_external(&label, total)?;
        crate::runtime::runtime().spawn(async move { let _ = n.pull_model_claimed(&host, port, &id, operation).await; });
        Ok(())
    })
}

/// Leaves sync entirely (used by wipe). Never sends anything to peers.
#[no_mangle]
pub extern "C" fn tl_sync_reset() { guard((), || { if let Ok(n) = node() { n.reset() } }) }

pub(super) static DISCOVERY: Mutex<Option<Arc<crate::discovery::Discovery>>> = Mutex::new(None);

/// Starts advertising this device and finding the account's others, and syncing with them on
/// its own (after `tl_sync_start`: the listener's port is advertised). `service_type` like
/// `_twlib._tcp`. Restarting replaces a running discovery.
#[no_mangle]
pub extern "C" fn tl_discovery_start(service_type: *const c_char, device_name: *const c_char, device_kind: *const c_char) -> *mut c_char {
    with(|_| {
        let kind = if device_kind.is_null() { String::new() } else { s(device_kind) };
        let d = crate::discovery::Discovery::start_as(node()?, &s(service_type), &s(device_name), &kind).map_err(|_| anyhow::anyhow!("sync.err.paused"))?;
        if let Some(old) = DISCOVERY.lock().unwrap().replace(d) { old.stop(); }
        Ok(())
    })
}

/// The devices found, and whether discovery runs (`{"running":false,…}` before it started).
#[no_mangle]
pub extern "C" fn tl_discovery_status() -> *mut c_char {
    with(|_| Ok(match DISCOVERY.lock().unwrap().as_ref() {
        Some(d) => d.status(),
        None => crate::discovery::DiscoveryStatus { running: false, network_ok: false, peers: vec![], error: None },
    }))
}

/// The library changed here: sync in a few seconds.
#[no_mangle]
pub extern "C" fn tl_discovery_changed() { guard((), || if let Some(d) = DISCOVERY.lock().unwrap().as_ref() { d.changed() }) }

/// The network may have changed (wake, back to the foreground): advertise and look up again.
#[no_mangle]
pub extern "C" fn tl_discovery_rediscover() { guard((), || if let Some(d) = DISCOVERY.lock().unwrap().as_ref() { d.rediscover() }) }

#[no_mangle]
pub extern "C" fn tl_discovery_stop() { guard((), || if let Some(d) = DISCOVERY.lock().unwrap().take() { d.stop() }) }
