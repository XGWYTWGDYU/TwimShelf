//! Folders.
use super::*;

#[derive(Deserialize)]
struct FolderArgs { name: String, #[serde(default)] media: Vec<String>, #[serde(default)] posts: Vec<String> }

/// Live folders with their media counts: [[name, count], …].
#[no_mangle]
pub extern "C" fn tl_folders() -> *mut c_char { with(|l| Ok(l.db().folders()?)) }

/// The folders page: {"folders":[{name,count,videos,cover_id,cover_path,cover_video}],"photos","videos"}.
#[no_mangle]
pub extern "C" fn tl_folder_overview() -> *mut c_char { with(|l| l.folder_overview()) }

#[no_mangle]
pub extern "C" fn tl_media_folders(media_id: *const c_char) -> *mut c_char { with(|l| Ok(l.db().folders_of(&s(media_id))?)) }

#[no_mangle]
pub extern "C" fn tl_create_folder(name: *const c_char) -> *mut c_char { with(|l| Ok(l.db().create_folder(&s(name))?)) }

#[no_mangle]
pub extern "C" fn tl_delete_folder(name: *const c_char) -> *mut c_char {
    with(|l| { let db = l.db(); let tx = db.conn().unchecked_transaction()?; db.delete_folder(&s(name))?; tx.commit()?; Ok(()) })
}

/// Adds media, and every live media of the given posts, to a folder (created if needed).
#[derive(Deserialize)]
struct FolderRename { old: String, new: String }

/// Renames a folder (merging into an existing one of that name); returns the media moved.
#[no_mangle]
pub extern "C" fn tl_rename_folder(json: *const c_char) -> *mut c_char {
    with(|l| { let a: FolderRename = serde_json::from_str(&s(json))?; Ok(l.db().rename_folder(&a.old, &a.new)?) })
}

#[no_mangle]
pub extern "C" fn tl_folder_add(json: *const c_char) -> *mut c_char {
    with(|l| {
        let a: FolderArgs = serde_json::from_str(&s(json))?;
        let db = l.db(); let tx = db.conn().unchecked_transaction()?;
        let n = db.add_to_folder(&a.name, &a.media)? + db.add_posts_to_folder(&a.name, &a.posts)?;
        tx.commit()?; Ok(n)
    })
}

#[no_mangle]
pub extern "C" fn tl_folder_remove(json: *const c_char) -> *mut c_char {
    with(|l| {
        let a: FolderArgs = serde_json::from_str(&s(json))?;
        let db = l.db(); let tx = db.conn().unchecked_transaction()?;
        let mut media = a.media.clone();
        for p in &a.posts { media.extend(db.action_ids(&[], &[p.clone()])?); }
        let n = db.remove_from_folder(&a.name, &media)?;
        tx.commit()?; Ok(n)
    })
}
