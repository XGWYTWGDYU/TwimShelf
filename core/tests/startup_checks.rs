//! What opening a library does at once and what it does at most once a day.
use tl_core::library::Library;
use tl_core::model::{MediaKind, PostMeta};

fn temp(name: &str) -> std::path::PathBuf {
    let d = std::env::temp_dir().join(format!("tl-startup-{name}-{:016x}", rand::random::<u64>()));
    std::fs::create_dir_all(&d).unwrap();
    d
}

#[test]
fn the_orphan_sweep_runs_once_a_day_and_when_due() {
    let dir = temp("sweep");
    drop(Library::open(&dir).unwrap());   // first open: the checks ran (now recorded)
    let orphan = dir.join("blobs/ab").join(format!("ab{}.jpg", "0".repeat(62)));
    std::fs::create_dir_all(orphan.parent().unwrap()).unwrap();
    std::fs::write(&orphan, b"x").unwrap();
    let lib = Library::open(&dir).unwrap();
    assert!(orphan.exists(), "within a day the sweep does not run");
    lib.file_checks_due();
    drop(lib);
    drop(Library::open(&dir).unwrap());
    assert!(!orphan.exists(), "when due, the sweep removes the unreferenced file");
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn every_size_known_is_remembered_and_forgotten_when_media_arrive() {
    let dir = temp("sized");
    let lib = Library::open(&dir).unwrap();
    let (id, rel) = lib.put_blob(b"photo one", "jpg").unwrap();
    {
        let db = lib.db();
        db.upsert_post(&PostMeta { id: "p".into(), ..Default::default() }).unwrap();
        db.add_media(&id, "p", 0, &MediaKind::Photo, &rel, false).unwrap();
        assert_eq!(db.media_without_size(5).unwrap().len(), 1);
        db.set_media_sizes(&[(id.as_str(), 10, 20)]).unwrap();
        assert!(db.media_without_size(5).unwrap().is_empty());
    }
    drop(lib);
    let lib = Library::open(&dir).unwrap();
    assert_eq!(lib.db().meta_get("all_sized").unwrap().as_deref(), Some("1"), "remembered across starts");
    let (id2, rel2) = lib.put_blob(b"photo two", "jpg").unwrap();
    lib.db().add_media(&id2, "p", 1, &MediaKind::Photo, &rel2, false).unwrap();
    assert_eq!(lib.db().meta_get("all_sized").unwrap(), None, "a new media clears it");
    assert_eq!(lib.db().media_without_size(5).unwrap().len(), 1, "and the new media is found");
    drop(lib);
    let lib = Library::open(&dir).unwrap();
    assert_eq!(lib.db().media_without_size(5).unwrap().len(), 1, "after a restart too");
    std::fs::remove_dir_all(&dir).unwrap();
}
