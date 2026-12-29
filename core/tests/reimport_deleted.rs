//! Importing a file again after its media was deleted: a permanent deletion does not keep it out
//! (the user asked for it by importing), a media still in the recycle bin stays there, and the
//! report says which of the two happened.

use std::io::Write;
use std::path::{Path, PathBuf};
use sha2::{Digest, Sha256};
use tl_core::export::export_backup;
use tl_core::import::{import_dir, import_loose_dir, import_loose_zip, import_pack};
use tl_core::library::{ImportReport, Library};
use tl_core::rules::{TrashAction, LIVE, PURGED, TRASHED};

fn temp(name: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("tl-reimport-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(&d).unwrap();
    d
}

fn photo(n: u8) -> Vec<u8> { [b"\xff\xd8\xff\xe0reimport ".as_slice(), &[n]].concat() }
fn sha(b: &[u8]) -> String { hex::encode(Sha256::digest(b)) }

fn put(path: &Path, bytes: &[u8]) {
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(path, bytes).unwrap();
}

/// Every way a file comes in: a post folder, dragged or shared files, a zip, a package.
type Import = Box<dyn Fn(&Library) -> ImportReport>;
fn ways(d: &Path, bytes: &[u8]) -> Vec<(&'static str, Import)> {
    let (posts, loose, zip, pack) = (d.join("posts"), d.join("loose"), d.join("x.zip"), d.join("x.tlpack"));
    put(&posts.join("帖子/1.jpg"), bytes);
    put(&loose.join("1.jpg"), bytes);
    let mut z = zip::ZipWriter::new(std::fs::File::create(&zip).unwrap());
    z.start_file("1.jpg", zip::write::SimpleFileOptions::default()).unwrap();
    z.write_all(bytes).unwrap();
    z.finish().unwrap();
    let src = Library::open(d.join("src")).unwrap();
    import_dir(&src, &posts, None).unwrap();
    src.db().tag_media(&sha(bytes), "猫", tl_core::model::Origin::USER).unwrap();
    export_backup(&src, &pack).unwrap();
    vec![
        ("post folder", Box::new(move |l: &Library| import_dir(l, &posts, None).unwrap()) as Import),
        ("dragged files", Box::new({ let p = loose.clone(); move |l: &Library| import_loose_dir(l, &p, None, false).unwrap() })),
        ("zip", Box::new(move |l: &Library| import_loose_zip(l, &zip, None).unwrap())),
        ("package", Box::new(move |l: &Library| import_pack(l, &pack).unwrap())),
        ("shared files", Box::new(move |l: &Library| {
            // a share's files are taken in, not only copied
            let share = loose.with_file_name("share");
            put(&share.join("1.jpg"), &std::fs::read(loose.join("1.jpg")).unwrap());
            let r = import_loose_dir(l, &share, None, true).unwrap();
            let (x, state) = { let db = l.db(); let x = sha(&std::fs::read(loose.join("1.jpg")).unwrap()); let s = db.trash_reg(&x).unwrap().state; (x, s) };
            if state == LIVE {
                assert!(l.db().media_row(&x).unwrap().is_some());
                assert!(!share.join("1.jpg").exists(), "stored, so the share's copy goes");
            }
            r
        })),
    ]
}

#[test]
fn a_permanently_deleted_media_can_be_imported_again() {
    let d = temp("purged");
    let bytes = photo(1);
    let x = sha(&bytes);
    for (i, (way, import)) in ways(&d, &bytes).into_iter().enumerate() {
        let lib = Library::open(d.join(format!("lib-{i}"))).unwrap();
        assert_eq!(import(&lib).new_media, 1, "{way}");
        for a in [TrashAction::Trash, TrashAction::Purge] { lib.trash_apply(std::slice::from_ref(&x), a).unwrap(); }
        assert_eq!(lib.db().trash_reg(&x).unwrap().state, PURGED);
        let r = import(&lib);
        assert_eq!((r.new_media, r.duplicate_media, r.deleted, r.posts_without_media), (1, 0, 0, 0), "{way}: {:?}", r.issues);
        assert!(r.issues.iter().all(|i| i.category == "post_merged"), "{way}: {:?}", r.issues);
        assert_eq!(lib.db().trash_reg(&x).unwrap().state, LIVE, "{way}");
        let rel = lib.db().media_row(&x).unwrap().expect(way).3;
        assert_eq!(lib.check_file(&x, &rel), None, "{way}: the file is there and whole");
        if way == "package" { assert_eq!(lib.db().stats().unwrap().tags, 1, "its tags come back with it"); }
        // once more: now it really is in the library
        let r = import(&lib);
        assert_eq!((r.new_media, r.duplicate_media, r.deleted), (0, 1, 0), "{way}");
    }
    let _ = std::fs::remove_dir_all(d);
}

/// The bin has a way back of its own, so an import leaves it alone. The report says so, and does
/// not claim that the files belong to another post.
#[test]
fn a_media_in_the_bin_stays_there_and_the_report_says_why() {
    let d = temp("binned");
    let bytes = photo(2);
    let x = sha(&bytes);
    for (i, (way, import)) in ways(&d, &bytes).into_iter().enumerate() {
        let lib = Library::open(d.join(format!("lib-{i}"))).unwrap();
        import(&lib);
        lib.trash_apply(std::slice::from_ref(&x), TrashAction::Trash).unwrap();
        let r = import(&lib);
        assert_eq!((r.new_media, r.duplicate_media, r.deleted), (0, 0, 1), "{way}");
        assert_eq!(lib.db().trash_reg(&x).unwrap().state, TRASHED, "{way}");
        assert_eq!(r.issues.iter().filter(|i| i.category == "in_bin").count(), 1, "{way}: {:?}", r.issues);
        assert!(!r.issues.iter().any(|i| i.category == "post_hidden"), "{way}: {:?}", r.issues);
        lib.trash_apply(std::slice::from_ref(&x), TrashAction::Restore).unwrap();
        let rel = lib.db().media_row(&x).unwrap().unwrap().3;
        assert_eq!(lib.check_file(&x, &rel), None, "{way}: still restorable");
    }
    let _ = std::fs::remove_dir_all(d);
}

/// A backup's own bin: a media that was deleted for good here comes back to the bin, as the
/// backup had it, where it can be restored.
#[test]
fn a_binned_media_of_a_backup_comes_back_to_the_bin() {
    let d = temp("backup-bin");
    let bytes = photo(3);
    let x = sha(&bytes);
    put(&d.join("posts/帖子/1.jpg"), &bytes);
    let lib = Library::open(d.join("lib")).unwrap();
    import_dir(&lib, &d.join("posts"), None).unwrap();
    lib.trash_apply(std::slice::from_ref(&x), TrashAction::Trash).unwrap();
    let pack = d.join("b.tlpack");
    export_backup(&lib, &pack).unwrap();
    lib.trash_apply(std::slice::from_ref(&x), TrashAction::Purge).unwrap();
    let r = import_pack(&lib, &pack).unwrap();
    assert_eq!((r.new_media, r.to_bin, r.deleted), (1, 1, 0), "{:?}", r.issues);
    assert_eq!(lib.db().trash_reg(&x).unwrap().state, TRASHED);
    lib.trash_apply(std::slice::from_ref(&x), TrashAction::Restore).unwrap();
    let rel = lib.db().media_row(&x).unwrap().unwrap().3;
    assert_eq!(lib.check_file(&x, &rel), None);
    let _ = std::fs::remove_dir_all(d);
}
