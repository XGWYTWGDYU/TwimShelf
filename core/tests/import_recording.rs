//! What every import writes down about a post and its files, whichever way they came in
//! (`Library::record_post`): the marks a backup carries, a post met again, and a file that is
//! gone before it could be recorded. The decisions themselves are proved in `import::rules`; here
//! the database is held against them, over random histories.

use proptest::prelude::*;
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use sha2::{Digest, Sha256};
use tl_core::export::export_backup;
use tl_core::import::{import_dir, import_pack, rules, Stored};
use tl_core::library::{ImportReport, Library};
use tl_core::model::{MediaKind, PostMeta};
use tl_core::rules::{trash_step, TrashAction, TrashReg, PURGED};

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

#[derive(Debug, Clone)]
enum Act {
    Bin(u8, TrashAction),
    /// Another device's deletion of a media this library may never have had.
    BinUnseen(u8),
    /// Post folders with these photos; one may be in several.
    Folders(Vec<Vec<u8>>),
    /// A backup with these photos, and whether it had them in its bin.
    Backup(BTreeMap<u8, bool>),
}

fn act() -> impl Strategy<Value = Act> {
    let bin = prop::sample::select(vec![TrashAction::Trash, TrashAction::Restore, TrashAction::Purge]);
    prop_oneof![
        4 => (0..5u8, bin).prop_map(|(n, a)| Act::Bin(n, a)),
        1 => (0..5u8).prop_map(Act::BinUnseen),
        2 => prop::collection::vec(prop::collection::btree_set(0..5u8, 1..4).prop_map(|s| s.into_iter().collect()), 1..3).prop_map(Act::Folders),
        3 => prop::collection::btree_map(0..5u8, any::<bool>(), 1..5).prop_map(Act::Backup),
    ]
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 96, ..ProptestConfig::default() })]

    /// After every step the database holds exactly what the proved rules say, and every import
    /// reports exactly what they count.
    #[test]
    fn the_database_does_what_the_rules_say(acts in prop::collection::vec(act(), 1..9)) {
        use std::sync::atomic::{AtomicU32, Ordering};
        static N: AtomicU32 = AtomicU32::new(0);
        let d = temp(&format!("model{}", N.fetch_add(1, Ordering::SeqCst)));
        let lib = Library::open(d.join("lib")).unwrap();
        let mut model = BTreeMap::<u8, rules::Here>::new();
        let nothing = rules::Here { reg: TrashReg::default(), row: false, file: false };
        for (i, a) in acts.iter().enumerate() {
            let src = d.join(format!("src{i}"));
            // the files the import stores, in any order: the counts do not depend on it
            let (report, files): (Option<ImportReport>, Vec<(u8, bool)>) = match a {
                Act::Bin(n, a) => {
                    let h = model.entry(*n).or_insert(nothing);
                    if h.row {
                        lib.trash_apply(&[sha(&photo(*n))], *a).unwrap();
                        if let Some(reg) = trash_step(h.reg, *a, 1) { h.reg = reg; }
                        if h.reg.state == PURGED { h.row = false; }
                    }
                    (None, vec![])
                }
                Act::BinUnseen(n) => {
                    let h = model.entry(*n).or_insert(nothing);
                    if !h.row {
                        lib.db().trash_action(&sha(&photo(*n)), TrashAction::Trash).unwrap();
                        if let Some(reg) = trash_step(h.reg, TrashAction::Trash, 1) { h.reg = reg; }
                    }
                    (None, vec![])
                }
                Act::Folders(posts) => {
                    for (j, p) in posts.iter().enumerate() { post(&src, &format!("帖{j}"), &format!("{}", 10 * i + j + 1), p); }
                    (Some(import_dir(&lib, &src, None).unwrap()), posts.iter().flatten().map(|n| (*n, false)).collect())
                }
                Act::Backup(photos) => {
                    post(&src, "帖", &format!("{}", 10 * i + 1), &photos.keys().copied().collect::<Vec<_>>());
                    let from = Library::open(d.join(format!("from{i}"))).unwrap();
                    import_dir(&from, &src, None).unwrap();
                    let binned: Vec<_> = photos.iter().filter(|p| *p.1).map(|p| sha(&photo(*p.0))).collect();
                    from.trash_apply(&binned, TrashAction::Trash).unwrap();
                    let pack = d.join(format!("{i}.tlpack"));
                    export_backup(&from, &pack).unwrap();
                    (Some(import_pack(&lib, &pack).unwrap()), photos.iter().map(|(n, t)| (*n, *t)).collect())
                }
            };
            let mut t = rules::Tally::default();
            for (n, trashed) in files {
                let h = model.entry(n).or_insert(nothing);
                h.file = true;
                let step = rules::record_step(*h, trashed);
                *h = rules::after(*h, step, 1);
                t = rules::count(t, step);
            }
            if let Some(r) = report {
                let got = rules::Tally { taken: r.media, new: r.new_media, repeat: r.duplicate_media, in_bin: r.deleted, to_bin: r.to_bin };
                prop_assert_eq!(got, t, "step {} of {:?}", i, acts);
            }
            for (n, h) in &model {
                let id = sha(&photo(*n));
                let reg = lib.db().trash_reg(&id).unwrap();
                let row = lib.db().media_row(&id).unwrap().is_some();
                prop_assert_eq!((reg.inc, reg.state, row), (h.reg.inc, h.reg.state, h.row), "photo {} after step {} of {:?}", n, i, acts);
            }
            // whatever is listed has its file, whole
            for (id, rel) in lib.db().live_media_paths().unwrap() { prop_assert_eq!(lib.check_file(&id, &rel), None); }
        }
        drop(lib);
        let _ = std::fs::remove_dir_all(d);
    }
}
