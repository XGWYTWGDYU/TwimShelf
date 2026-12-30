//! What every import writes down about a post and its files, whichever way they came in
//! (`Library::record_post`): the marks a backup carries, a post met again, and a file that is
//! gone before it could be recorded.

use std::path::{Path, PathBuf};
use sha2::{Digest, Sha256};
use tl_core::export::export_backup;
use tl_core::import::{import_dir, import_pack, Stored};
use tl_core::library::{ImportReport, Library};
use tl_core::model::{MediaKind, PostMeta};
use tl_core::rules::{TrashAction, PURGED};

fn temp(name: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("tl-recording-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(&d).unwrap();
    d
}

fn photo(n: u8) -> Vec<u8> { [b"\xff\xd8\xff\xe0recording ".as_slice(), &[n]].concat() }
fn sha(b: &[u8]) -> String { hex::encode(Sha256::digest(b)) }

/// A folder with one post folder in it, holding these photos.
fn post(dir: &Path, folder: &str, id: &str, photos: &[u8]) {
    let d = dir.join(folder);
    std::fs::create_dir_all(&d).unwrap();
    std::fs::write(d.join("推文内容.txt"), format!("推文 ID: {id}\n【推文完整正文】\n{folder}")).unwrap();
    for n in photos { std::fs::write(d.join(format!("{n}.jpg")), photo(*n)).unwrap(); }
}

#[test]
fn a_backup_brings_back_favorites_and_what_came_from_the_album() {
    let d = temp("marks");
    post(&d.join("posts"), "帖子", "1", &[1, 2, 3]);
    let lib = Library::open(d.join("lib")).unwrap();
    import_dir(&lib, &d.join("posts"), None).unwrap();
    lib.db().set_favorite(&sha(&photo(1)), true).unwrap();
    lib.db().mark_album(&sha(&photo(2))).unwrap();
    export_backup(&lib, &d.join("b.tlpack")).unwrap();
    let back = Library::open(d.join("back")).unwrap();
    import_pack(&back, &d.join("b.tlpack")).unwrap();
    assert_eq!(back.db().favorite_media().unwrap(), [sha(&photo(1))].into());
    assert_eq!(back.db().album_media().unwrap(), [sha(&photo(2))].into());
    let _ = std::fs::remove_dir_all(d);
}

/// The report names the folder a post was first met in, or says it was in the library already.
#[test]
fn a_post_met_again_is_listed_as_merged() {
    let d = temp("merged");
    post(&d.join("posts"), "甲", "1", &[1]);
    post(&d.join("posts"), "乙", "1", &[2]);
    let lib = Library::open(d.join("lib")).unwrap();
    let merged = |r: &ImportReport| r.issues.iter().filter(|i| i.category == "post_merged").map(|i| (i.path.clone(), i.same_as.clone().unwrap())).collect::<Vec<_>>();
    let r = import_dir(&lib, &d.join("posts"), None).unwrap();
    let m = merged(&r);
    assert_eq!((r.merged_posts, m.len()), (1, 1), "{:?}", r.issues);
    let mut both = [m[0].0.clone(), m[0].1.clone()];
    both.sort();
    assert!(both[0].ends_with("乙") && both[1].ends_with("甲"), "the later folder, and the one it joined: {both:?}");
    let r = import_dir(&lib, &d.join("posts"), None).unwrap();
    assert_eq!((r.merged_posts, merged(&r).len()), (2, 2), "{:?}", r.issues);
    let _ = std::fs::remove_dir_all(d);
}

/// The bin was emptied between storing the file and recording it: the media must not come back
/// without its file.
#[test]
fn a_file_deleted_before_it_is_recorded_does_not_bring_its_media_back() {
    let d = temp("gone");
    post(&d.join("posts"), "帖子", "1", &[1]);
    let lib = Library::open(d.join("lib")).unwrap();
    import_dir(&lib, &d.join("posts"), None).unwrap();
    let x = sha(&photo(1));
    let (stored, rel) = lib.put_file(&d.join("posts/帖子/1.jpg"), &MediaKind::Photo, "jpg").unwrap();
    assert_eq!(stored, x);
    for a in [TrashAction::Trash, TrashAction::Purge] { lib.trash_apply(std::slice::from_ref(&x), a).unwrap(); }
    let _ = std::fs::remove_file(lib.dir.join(&rel));
    let mut r = ImportReport::default();
    lib.record_import(&PostMeta { id: "1".into(), ..Default::default() }, &[Stored { sha: x.clone(), rel, kind: MediaKind::Photo, src: "1.jpg".into() }], "帖子", &mut r).unwrap();
    assert_eq!((r.media, r.new_media), (0, 0));
    assert_eq!(r.issues.iter().filter(|i| i.category == "unreadable" && i.path == "1.jpg").count(), 1, "{:?}", r.issues);
    assert_eq!(lib.db().trash_reg(&x).unwrap().state, PURGED);
    assert!(lib.db().media_row(&x).unwrap().is_none());
    let _ = std::fs::remove_dir_all(d);
}
