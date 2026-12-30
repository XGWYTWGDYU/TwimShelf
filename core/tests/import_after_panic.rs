//! An import that crashed must not hold up the ones after it.
use std::time::Duration;
use tl_core::library::Library;

#[test]
fn an_import_after_one_that_crashed_still_runs() {
    let d = std::env::temp_dir().join(format!("tl-after-panic-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(d.join("in")).unwrap();
    std::fs::write(d.join("in/1.jpg"), b"\xff\xd8\xff\xe0after a crash").unwrap();
    let crashed = std::thread::spawn(|| { let _lock = tl_core::import::begin("folder"); panic!("a crash during an import (on purpose)"); });
    assert!(crashed.join().is_err());
    let (done, wait) = std::sync::mpsc::channel();
    let dir = d.clone();
    std::thread::spawn(move || {
        let lib = Library::open(dir.join("lib")).unwrap();
        // twice: the first one after the crash must leave the lock free as well
        for _ in 0..2 { done.send(tl_core::import::import_loose_dir(&lib, &dir.join("in"), None, false).unwrap().media).unwrap(); }
    });
    for _ in 0..2 { assert_eq!(wait.recv_timeout(Duration::from_secs(20)), Ok(1), "the import never got its turn"); }
    let _ = std::fs::remove_dir_all(d);
}
