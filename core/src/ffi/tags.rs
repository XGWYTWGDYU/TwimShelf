//! Tags on media, and undoable actions on whole posts.
use super::*;

/// origin: 1 = user, 2 = AI. Adding a user tag to an AI tag endorses it.
#[no_mangle]
pub extern "C" fn tl_tag(media_id: *const c_char, label: *const c_char, origin: u8) -> *mut c_char {
    with(|l| l.tag(&s(media_id), &s(label), Origin(origin & 3)))
}

#[no_mangle]
pub extern "C" fn tl_untag(media_id: *const c_char, label: *const c_char) -> *mut c_char {
    with(|l| l.untag(&s(media_id), &s(label)))
}

/// Renames (or merges) a tag everywhere; synced, works during AI tagging.
/// Returns the new name.
#[no_mangle]
pub extern "C" fn tl_rename_tag(from: *const c_char, to: *const c_char) -> *mut c_char { with(|l| l.rename_tag(&s(from), &s(to))) }

/// Removes a tag from every media: returns how many media lost it.
#[no_mangle]
pub extern "C" fn tl_delete_tag(label: *const c_char) -> *mut c_char { with(|l| Ok(l.db().delete_label(&s(label))?)) }

/// Removes every AI tag (endorsed ones stay as mine): returns how many tags lost their AI part.
#[no_mangle]
pub extern "C" fn tl_remove_ai_tags() -> *mut c_char { with(|l| Ok(l.db().remove_ai_tags()?)) }

/// Current tags of one media (names after renames), live only: [[label, origin], …].
#[no_mangle]
pub extern "C" fn tl_media_tags(media_id: *const c_char) -> *mut c_char {
    with(|l| Ok(l.db().media_tags(&s(media_id))?.into_iter().filter(|(_, o)| *o != 0).collect::<Vec<_>>()))
}

#[no_mangle]
pub extern "C" fn tl_all_tags() -> *mut c_char { with(|l| Ok(l.db().all_tags()?)) }

#[derive(Deserialize)]
struct TagFolderArgs { label: String, folder: String }

/// Puts every media in the library that carries a tag (under its current name, any origin)
/// into a folder (created if needed). Returns how many were newly added.
#[no_mangle]
pub extern "C" fn tl_tag_to_folder(json: *const c_char) -> *mut c_char {
    with(|l| {
        let a: TagFolderArgs = serde_json::from_str(&s(json))?;
        let db = l.db();
        let ids: Vec<String> = db.export_items(&[a.label.clone()], &[])?.into_iter().map(|i| i.media_id).collect();
        let tx = db.conn().unchecked_transaction()?;
        let name = db.create_folder(&a.folder)?;
        let n = db.add_to_folder(&name, &ids)?;
        tx.commit()?;
        Ok(n)
    })
}

// UI actions: explicit scope, frozen confirmations, and conditional undo receipts.
#[no_mangle]
pub extern "C" fn tl_post_scope(post: *const c_char) -> *mut c_char { with(|l| Ok(l.db().post_scope(&s(post))?)) }

#[no_mangle]
pub extern "C" fn tl_bin_snapshot() -> *mut c_char { with(|l| l.bin_snapshot()) }

#[no_mangle]
pub extern "C" fn tl_action(json: *const c_char) -> *mut c_char { with(|l| l.apply_action(&serde_json::from_str(&s(json))?)) }

#[no_mangle]
pub extern "C" fn tl_action_undo(json: *const c_char) -> *mut c_char { with(|l| l.undo_action(&serde_json::from_str(&s(json))?)) }
