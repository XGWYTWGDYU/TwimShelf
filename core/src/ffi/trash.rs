//! The recycle bin.
use super::*;

#[derive(Deserialize)]
struct Ids { #[serde(default)] media: Vec<String>, #[serde(default)] post: Option<String> }

/// Moves media (and/or every live media of a post) to the recycle bin. Returns how many moved.
#[no_mangle]
pub extern "C" fn tl_trash(json: *const c_char) -> *mut c_char {
    with(|l| {
        let a: Ids = serde_json::from_str(&s(json))?;
        let mut n = l.trash_apply(&a.media, crate::rules::TrashAction::Trash)?;
        if let Some(p) = a.post { n += l.trash_post(&p)?; }
        Ok(n)
    })
}

#[no_mangle]
pub extern "C" fn tl_trash_restore(json: *const c_char) -> *mut c_char {
    with(|l| { let a: Ids = serde_json::from_str(&s(json))?; l.trash_apply(&a.media, crate::rules::TrashAction::Restore) })
}

/// Permanently deletes media that are in the recycle bin (on every device).
#[no_mangle]
pub extern "C" fn tl_trash_purge(json: *const c_char) -> *mut c_char {
    with(|l| { let a: Ids = serde_json::from_str(&s(json))?; l.trash_apply(&a.media, crate::rules::TrashAction::Purge) })
}

#[no_mangle]
pub extern "C" fn tl_trash_empty() -> *mut c_char { with(|l| l.empty_trash()) }

#[no_mangle]
pub extern "C" fn tl_trash_list() -> *mut c_char { with(|l| l.trash_list()) }

#[no_mangle]
pub extern "C" fn tl_trash_keep_days() -> *mut c_char { with(|l| Ok(l.trash_keep_days())) }

#[no_mangle]
pub extern "C" fn tl_set_trash_keep_days(days: u32) -> *mut c_char { with(|l| l.set_trash_keep_days(days)) }

/// Deletes media that stayed in the bin longer than the retention period.
#[no_mangle]
pub extern "C" fn tl_trash_expire() -> *mut c_char {
    with(|l| l.expire_trash(std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64)))
}
