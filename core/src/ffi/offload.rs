//! Optimize storage (优化存储): originals kept elsewhere, and getting them back.
use super::sync::{node, DISCOVERY};
use super::*;

/// Of the media ids given (a JSON array), those whose original is on the account's other devices
/// (offloaded, or not back yet after switching off): fetch them before exporting.
#[no_mangle]
pub extern "C" fn tl_originals_away(ids_json: *const c_char) -> *mut c_char {
    with(|l| { let ids: Vec<String> = serde_json::from_str(&s(ids_json))?; Ok(l.db().originals_away(&ids)?) })
}

/// Role, policy, what is offloaded and whether switching on is allowed now.
#[no_mangle]
pub extern "C" fn tl_offload_status() -> *mut c_char { with(|l| crate::offload_policy::status(&l)) }

/// Switches this device to removing originals (`on`) or back to keeping every one. The answer is
/// `{"switched": true}` or why not (`reason`: not_enough_full_devices, would_not_fit, unchanged).
#[no_mangle]
pub extern "C" fn tl_offload_switch(on: bool) -> *mut c_char {
    with(|l| Ok(match crate::offload_policy::switch(&l, on)? {
        Ok(()) => {
            // the others' device lists show the new role
            if let Some(d) = DISCOVERY.lock().unwrap().as_ref() { d.readvertise(); }
            serde_json::json!({ "switched": true })
        }
        Err(r) => serde_json::to_value(r)?,
    }))
}

/// Sets the space policy: `{"mode":"target","bytes":N}` or `{"mode":"low_disk","min_free":N}`.
#[no_mangle]
pub extern "C" fn tl_offload_set_policy(policy_json: *const c_char) -> *mut c_char {
    with(|l| { let p: crate::offload_policy::Policy = serde_json::from_str(&s(policy_json))?; crate::offload_policy::set_policy(&l, p) })
}

/// One pass of the space policy: previews first, then the least recently used originals
/// (blocking; call off the main thread, e.g. after a sync round).
#[no_mangle]
pub extern "C" fn tl_offload_run() -> *mut c_char { with(|l| crate::offload_policy::run_pass(&l)) }

/// Starts fetching a media's original from the devices synced with recently; follow it with
/// `tl_media_ensure_status`. Nothing happens if it is already here.
#[no_mangle]
pub extern "C" fn tl_media_ensure(media_id: *const c_char) -> *mut c_char {
    with(|_| { let n = node()?; let _g = crate::runtime::runtime().enter(); n.ensure(&s(media_id)) })
}

/// `{"state": "running"|"done"|"unavailable"|"cancelled"|"failed", "size", "done", "error"?}`,
/// or null when no fetch of it was started.
#[no_mangle]
pub extern "C" fn tl_media_ensure_status(media_id: *const c_char) -> *mut c_char { with(|_| Ok(node()?.ensure_status(&s(media_id)))) }

#[no_mangle]
pub extern "C" fn tl_media_ensure_cancel(media_id: *const c_char) { guard((), || { if let Ok(n) = node() { n.ensure_cancel(&s(media_id)) } }) }

/// The media is open (full screen, exported, analysed): its original is not removed until the
/// matching call with `held` false.
#[no_mangle]
pub extern "C" fn tl_media_hold(media_id: *const c_char, held: bool) {
    guard((), || { let id = s(media_id); if held { crate::offloader::hold(&id) } else { crate::offloader::release(&id) } })
}

/// The media was viewed now (the space policy removes the least recently used first).
#[no_mangle]
pub extern "C" fn tl_media_used(media_id: *const c_char) -> *mut c_char {
    with(|l| { let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64); Ok(l.db().note_used(&s(media_id), now)?) })
}

/// What to show for a media: `{"path", "original": true}` when its original is here, else its
/// stored preview (`original` false), else null.
#[no_mangle]
pub extern "C" fn tl_media_view_path(media_id: *const c_char) -> *mut c_char { with(|l| crate::previews::view_path(&l, &s(media_id))) }

/// Keeps the poster a front end made of a video (a picture file anywhere), as its preview.
#[no_mangle]
pub extern "C" fn tl_store_poster(media_id: *const c_char, picture_path: *const c_char) -> *mut c_char {
    with(|l| crate::previews::store_poster(&l, &s(media_id), Path::new(&s(picture_path))))
}
