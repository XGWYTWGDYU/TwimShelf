//! The server keeps every original: it never switches to removing them (a process of its own:
//! the device kind is set for the whole process).
use tl_core::{library::Library, offload::DeviceKind, offload_policy::{switch, status, SwitchRefused}};

#[test]
fn the_server_never_removes_originals() {
    let root = std::env::temp_dir().join(format!("tl-server-role-{}", rand::random::<u64>()));
    let lib = Library::open(&root).unwrap();
    tl_core::sync::set_device_kind(DeviceKind::Server);
    // even with other devices that would allow it
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis() as u64;
    for d in ["a", "b"] { lib.db().copy_peer_seen(d, DeviceKind::App, now).unwrap(); lib.db().set_peer_full(d, true).unwrap(); }
    assert_eq!(switch(&lib, true).unwrap(), Err(SwitchRefused::Server));
    let s = status(&lib).unwrap();
    assert!(s.server && !s.can_switch_on && !s.offloading);
    let _ = std::fs::remove_dir_all(&root);
}
