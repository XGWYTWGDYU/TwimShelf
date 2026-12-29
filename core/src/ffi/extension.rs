//! The browser extension (see `extension`).
use super::*;

/// This device for the browser extension: its name, platform and download settings, and with
/// `"listen": true` the listener (started once). `{"ok": port or null}`.
#[no_mangle]
pub extern "C" fn tl_ext_serve(options_json: *const c_char) -> *mut c_char {
    respond(|| crate::extension::serve(serde_json::from_str(&s(options_json))?))
}

/// A new binding code: `{code, link, addresses, expires_in}`. `addresses_json`: a JSON array of
/// "host:port" the browser reaches this device at, or null for this device's own LAN addresses.
#[no_mangle]
pub extern "C" fn tl_ext_pair_begin(addresses_json: *const c_char) -> *mut c_char {
    with(|l| crate::extension::pair_begin(&l, serde_json::from_str::<Option<Vec<String>>>(&s(addresses_json)).unwrap_or(None)))
}

#[no_mangle]
pub extern "C" fn tl_ext_pair_cancel() { guard((), crate::extension::pair_cancel) }

/// `{clients: [{id, name, added, seen}], pairing: {code, link, expires_in} | null, port}`
#[no_mangle]
pub extern "C" fn tl_ext_clients() -> *mut c_char { with(|l| Ok(crate::extension::clients(&l))) }

/// Unbinds a browser. `{"ok": whether it was bound}`
#[no_mangle]
pub extern "C" fn tl_ext_remove(id: *const c_char) -> *mut c_char { with(|l| crate::extension::remove(&l, &s(id))) }

/// Status of the app-hosted extension folder: `{"ok": {"installed": bool, "version": string|null, "dir": string}}`.
#[no_mangle]
pub extern "C" fn tl_ext_managed_status() -> *mut c_char { with(|l| Ok(crate::extension::managed_status(&l))) }

/// Checks GitHub Releases for a newer extension vs the app-hosted copy. `query_json`: `{"repo",
/// "manual", "last_check", "skipped"}` (`update::Ask`); the reply's `checked` says it looked,
/// `offer` that the newer version is to be shown. Blocks: call off main thread.
#[no_mangle]
pub extern "C" fn tl_ext_managed_check(query_json: *const c_char) -> *mut c_char { with(|l| crate::extension::managed_check(&l, &serde_json::from_str(&s(query_json))?)) }

/// Downloads and extracts the latest extension into the app-hosted folder in-place. Blocks: call off main thread.
#[no_mangle]
pub extern "C" fn tl_ext_managed_install(repo: *const c_char) -> *mut c_char { with(|l| crate::extension::managed_install(&l, &s(repo))) }

/// True once when a paired browser extension asks this desktop app to open its Extension settings page.
#[no_mangle]
pub extern "C" fn tl_ext_take_open_settings() -> bool { guard(false, crate::extension::take_open_settings) }
