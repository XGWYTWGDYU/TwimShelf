//! Imports on a device that removes originals (optimize storage), and what a backup and an export
//! may do there. The import lock is the process's, so the tests in this file take turns.
mod common;

use std::path::{Path, PathBuf};
use std::sync::Mutex;
use tl_core::export::{export_backup, export_media, ExportOptions};
use tl_core::import::import_pack;
use tl_core::import::{import_dir, import_loose_dir};
use tl_core::library::Library;
use tl_core::model::{MediaKind, PostMeta};
use tl_core::offload::{DeviceKind, Residency, Role};

static ONE_AT_A_TIME: Mutex<()> = Mutex::new(());

fn temp(name: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("tl-offimport-{name}-{:016x}", rand::random::<u64>()));
    std::fs::create_dir_all(&d).unwrap();
    d
}

fn jpeg(seed: u8) -> Vec<u8> {
    let img = image::RgbImage::from_fn(48, 32, |x, y| image::Rgb([x as u8 ^ seed, y as u8, seed]));
    let mut out = std::io::Cursor::new(Vec::new());
    image::codecs::jpeg::JpegEncoder::new_with_quality(&mut out, 90).encode_image(&img).unwrap();
    out.into_inner()
}

fn add_photo(lib: &Library, post: &str, ordinal: i64, bytes: &[u8]) -> String {
    let (id, rel) = lib.put_blob(bytes, "jpg").unwrap();
    let db = lib.db();
    db.upsert_post(&PostMeta { id: post.into(), author_name: Some("A".into()), text: Some("t".into()), ..Default::default() }).unwrap();
    db.add_media(&id, post, ordinal, &MediaKind::Photo, &rel, false).unwrap();
    id
}

/// A library that removes originals (a server confirmed them) with `x`'s original offloaded.
fn offloading_with(dir: &Path, bytes: &[u8]) -> (Library, String) {
    let lib = Library::open(dir).unwrap();
    let x = add_photo(&lib, "p", 0, bytes);
    add_photo(&lib, "p", 1, &jpeg(99));
    assert!(tl_core::offloader::switch_role(&lib, Role::Offloading, 0, true).unwrap());
    tl_core::previews::make_photo_preview(&lib, &x).unwrap();
    let now = tl_core::store::now_ms();
    {
        let db = lib.db();
        let (_, epoch) = db.offload_role().unwrap();
        db.copy_peer_seen("srv", DeviceKind::Server, now).unwrap();
        db.set_peer_full("srv", true).unwrap();
        db.record_copy(&x, "srv", epoch, db.trash_reg(&x).unwrap().inc, now).unwrap();
    }
    { let (_, epoch) = lib.db().offload_role().unwrap(); let inc = lib.db().trash_reg(&x).unwrap().inc; tl_core::offloader::note_checked(&lib, &x, "srv", epoch, inc, now); }
    assert!(tl_core::offloader::offload_one(&lib, &x).unwrap());
    assert_eq!(lib.db().residency(&x).unwrap(), Some(Residency::Offloaded));
    (lib, x)
}

fn file_of(lib: &Library, id: &str) -> PathBuf { lib.dir.join(lib.db().media_row(id).unwrap().unwrap().3) }

#[test]
fn a_pack_with_an_offloaded_original_brings_it_back_and_a_backup_is_refused_until_then() {
    let _turn = ONE_AT_A_TIME.lock().unwrap_or_else(|e| e.into_inner());
    let bytes = jpeg(7);
    let (dir, other, out) = (temp("pack"), temp("pack-src"), temp("pack-out"));
    let (lib, x) = offloading_with(&dir, &bytes);
    // nothing is backed up while originals are elsewhere; what an export would have to fetch
    assert!(export_backup(&lib, &out.join("b.tlpack")).is_err(), "no backup while offloading");
    assert_eq!(lib.db().originals_away(&[x.clone(), "0".repeat(64)]).unwrap(), vec![x.clone()]);
    assert_eq!(lib.db().originals_away_count().unwrap(), 1);

    // the same photo in a pack made elsewhere
    let src = Library::open(&other).unwrap();
    assert_eq!(add_photo(&src, "p", 0, &bytes), x);
    let pack = out.join("x.tlpack");
    export_media(&src, &[x.clone()], ExportOptions::default(), &pack).unwrap();
    drop(src);

    let rep = import_pack(&lib, &pack).unwrap();
    assert_eq!(rep.duplicate_media, 1, "{rep:?}");
    assert_eq!(lib.db().residency(&x).unwrap(), Some(Residency::Present), "the original arrived");
    assert!(file_of(&lib, &x).is_file());
    assert!(lib.db().originals_away(&[x.clone()]).unwrap().is_empty());
    // still offloading: the backup stays refused (only a device keeping every original backs up)
    assert!(export_backup(&lib, &out.join("b.tlpack")).is_err());
    drop(lib);
    common::check(&dir, 0);
    for d in [dir, other, out] { let _ = std::fs::remove_dir_all(d); }
}

#[test]
fn post_folders_and_loose_files_with_an_offloaded_original_bring_it_back() {
    let _turn = ONE_AT_A_TIME.lock().unwrap_or_else(|e| e.into_inner());
    let bytes = jpeg(11);
    let (dir, work) = (temp("zip"), temp("zip-work"));
    let (lib, x) = offloading_with(&dir, &bytes);

    // a folder of posts: <post folder>/<media>
    let posts = work.join("posts");
    std::fs::create_dir_all(posts.join("p")).unwrap();
    std::fs::write(posts.join("p/1.jpg"), &bytes).unwrap();
    let _ = import_dir(&lib, &posts, None).unwrap();
    assert_eq!(lib.db().residency(&x).unwrap(), Some(Residency::Present), "the post folder brought the original back");
    assert!(file_of(&lib, &x).is_file());

    // offloaded again, then the same file imported as a loose file
    {
        let db = lib.db();
        let (_, epoch) = db.offload_role().unwrap();
        db.record_copy(&x, "srv", epoch, db.trash_reg(&x).unwrap().inc, tl_core::store::now_ms()).unwrap();
    }
    { let (_, epoch) = lib.db().offload_role().unwrap(); let inc = lib.db().trash_reg(&x).unwrap().inc; tl_core::offloader::note_checked(&lib, &x, "srv", epoch, inc, tl_core::store::now_ms()); }
    assert!(tl_core::offloader::offload_one(&lib, &x).unwrap());
    let loose = work.join("loose");
    std::fs::create_dir_all(&loose).unwrap();
    std::fs::write(loose.join("same.jpg"), &bytes).unwrap();
    let _ = import_loose_dir(&lib, &loose, None, false).unwrap();
    assert_eq!(lib.db().residency(&x).unwrap(), Some(Residency::Present), "the loose import brought it back");
    assert!(file_of(&lib, &x).is_file());
    drop(lib);
    common::check(&dir, 0);
    for d in [dir, work] { let _ = std::fs::remove_dir_all(d); }
}

#[test]
fn an_offloaded_original_in_the_bin_comes_back_in_the_bin() {
    let _turn = ONE_AT_A_TIME.lock().unwrap_or_else(|e| e.into_inner());
    let bytes = jpeg(23);
    let (dir, other, out) = (temp("bin"), temp("bin-src"), temp("bin-out"));
    let (lib, x) = offloading_with(&dir, &bytes);
    lib.db().trash_action(&x, tl_core::rules::TrashAction::Trash).unwrap();
    let src = Library::open(&other).unwrap();
    add_photo(&src, "p", 0, &bytes);
    let pack = out.join("x.tlpack");
    export_media(&src, &[x.clone()], ExportOptions::default(), &pack).unwrap();
    drop(src);
    let rep = import_pack(&lib, &pack).unwrap();
    assert_eq!(rep.deleted, 1, "it stays in the bin: {rep:?}");
    assert_eq!(lib.db().trash_reg(&x).unwrap().state, tl_core::rules::TRASHED);
    assert_eq!(lib.db().residency(&x).unwrap(), Some(Residency::Present), "with its original here again (restorable)");
    assert!(file_of(&lib, &x).is_file());
    drop(lib);
    common::check(&dir, 0);
    for d in [dir, other, out] { let _ = std::fs::remove_dir_all(d); }
}

#[test]
fn nothing_is_removed_while_an_import_runs() {
    let _turn = ONE_AT_A_TIME.lock().unwrap_or_else(|e| e.into_inner());
    let dir = temp("busy");
    let lib = Library::open(&dir).unwrap();
    let y = add_photo(&lib, "p", 0, &jpeg(31));
    assert!(tl_core::offloader::switch_role(&lib, Role::Offloading, 0, true).unwrap());
    tl_core::previews::make_photo_preview(&lib, &y).unwrap();
    let now = tl_core::store::now_ms();
    {
        let db = lib.db();
        let (_, epoch) = db.offload_role().unwrap();
        db.copy_peer_seen("srv", DeviceKind::Server, now).unwrap();
        db.set_peer_full("srv", true).unwrap();
        db.record_copy(&y, "srv", epoch, db.trash_reg(&y).unwrap().inc, now).unwrap();
    }
    { let (_, epoch) = lib.db().offload_role().unwrap(); let inc = lib.db().trash_reg(&y).unwrap().inc; tl_core::offloader::note_checked(&lib, &y, "srv", epoch, inc, now); }
    {
        let _import = tl_core::import::begin_in(&lib, "folder").unwrap();
        assert!(!tl_core::offloader::offload_one(&lib, &y).unwrap(), "an import stores, then records: nothing goes meanwhile");
        tl_core::import::end();
    }
    assert!(tl_core::offloader::offload_one(&lib, &y).unwrap(), "once it is over, the original may go");
    drop(lib);
    let _ = std::fs::remove_dir_all(dir);
}

#[test]
fn after_switching_off_a_backup_waits_for_every_original() {
    let _turn = ONE_AT_A_TIME.lock().unwrap_or_else(|e| e.into_inner());
    let bytes = jpeg(41);
    let (dir, out) = (temp("off"), temp("off-out"));
    let (lib, x) = offloading_with(&dir, &bytes);
    assert!(tl_core::offloader::switch_role(&lib, Role::Full, 2, true).unwrap());
    // asked for again: a missing file until it arrives
    assert_eq!(lib.db().originals_away(&[x.clone()]).unwrap(), vec![x.clone()]);
    let refused = export_backup(&lib, &out.join("b.tlpack")).unwrap_err().to_string();
    assert!(refused.contains('1'), "says how many are still coming back: {refused}");
    // it arrives (as a fetch stores it)
    let (id, rel) = lib.put_blob(&bytes, "jpg").unwrap();
    assert_eq!(id, x);
    lib.db().blob_arrived(&x, &rel).unwrap();
    assert!(lib.db().originals_away(&[x.clone()]).unwrap().is_empty());
    export_backup(&lib, &out.join("b.tlpack")).unwrap();
    drop(lib);
    for d in [dir, out] { let _ = std::fs::remove_dir_all(d); }
}

/// For checking the apps by hand, not a test: makes the library at TL_PREP_DIR (a copy of a test
/// library, never a real one) remove originals, with a server's confirmations, and removes the
/// first 40. `cargo test --test offload_import prepare -- --ignored`
#[test]
#[ignore]
fn prepare_an_offloading_library_for_ui_checks() {
    let Ok(dir) = std::env::var("TL_PREP_DIR") else { return };
    let lib = Library::open(Path::new(&dir)).unwrap();
    assert!(tl_core::offloader::switch_role(&lib, Role::Offloading, 0, true).unwrap() || lib.db().offload_role().unwrap().0 == Role::Offloading);
    let now = tl_core::store::now_ms();
    let ids: Vec<String> = {
        let db = lib.db();
        let mut st = db.conn().prepare("SELECT id FROM media WHERE kind='photo' ORDER BY id LIMIT 40").unwrap();
        let v = st.query_map([], |r| r.get(0)).unwrap().collect::<Result<_, _>>().unwrap();
        v
    };
    let mut removed = 0;
    for id in &ids {
        let _ = tl_core::previews::make_photo_preview(&lib, id);
        {
            let db = lib.db();
            let (_, epoch) = db.offload_role().unwrap();
            db.copy_peer_seen("srv", DeviceKind::Server, now).unwrap();
            db.set_peer_full("srv", true).unwrap();
            db.record_copy(id, "srv", epoch, db.trash_reg(id).unwrap().inc, now).unwrap();
        }
        { let (_, epoch) = lib.db().offload_role().unwrap(); let inc = lib.db().trash_reg(id).unwrap().inc; tl_core::offloader::note_checked(&lib, id, "srv", epoch, inc, now); }
        if tl_core::offloader::offload_one(&lib, id).unwrap() { removed += 1; }
    }
    println!("removed {removed} originals in {dir}");
}
