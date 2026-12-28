//! File-system faults: writes that fail must come back as errors (never a panic, never a half
//! state), leave the library consistent, and work again once the fault is gone.
//!  * folders that cannot be written (permissions);
//!  * a file where a folder is expected;
//!  * a full disk: a real 16 MB volume (hdiutil), filled until the system reports no space.
//!  * a full disk while a preview is made or an offloaded original is fetched back (optimize
//!    storage): an error, no preview recorded without its file, the media still offloaded.
//! The disk-full cases mount a disk image, so they run only with TL_DISKFULL=1.
mod common;
use common::check;
use std::os::unix::fs::PermissionsExt;
use tl_core::library::Library;
use tl_core::model::{MediaKind, PostMeta};

fn jpeg(n: usize, salt: u64) -> Vec<u8> {
    let mut b = vec![0xFF, 0xD8, 0xFF, 0xE0];
    let mut x = salt | 1;
    b.extend((0..n).map(|_| { x ^= x << 13; x ^= x >> 7; x ^= x << 17; x as u8 }));
    b
}

/// An import as the app does it: the file, then the post and media in one transaction.
fn import(lib: &Library, bytes: &[u8], post: &str) -> anyhow::Result<String> {
    let (sha, rel) = lib.put_blob(bytes, "jpg")?;
    let db = lib.db();
    let tx = db.conn().unchecked_transaction()?;
    db.upsert_post(&PostMeta { id: post.into(), text: Some("正文".into()), ..Default::default() })?;
    db.add_media(&sha, post, 0, &MediaKind::Photo, &rel, false)?;
    tx.commit()?;
    Ok(sha)
}

fn set_mode(p: &std::path::Path, mode: u32) { std::fs::set_permissions(p, std::fs::Permissions::from_mode(mode)).unwrap(); }

#[test]
fn unwritable_folders_fail_cleanly_and_recover() {
    let dir = std::env::temp_dir().join(format!("tl-fsfault-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    {
        let lib = Library::open(&dir).unwrap();
        for i in 0..5 { import(&lib, &jpeg(2000, i), &format!("p{i}")).unwrap(); }
        let before: i64 = lib.db().conn().query_row("SELECT count(*) FROM media", [], |r| r.get(0)).unwrap();
        // 1. blobs/ and its subfolders read-only: every new file fails
        let blobs = dir.join("blobs");
        let subs: Vec<_> = std::fs::read_dir(&blobs).unwrap().flatten().map(|e| e.path()).collect();
        for s in &subs { set_mode(s, 0o555); }
        set_mode(&blobs, 0o555);
        let mut failed = 0;
        for i in 10..20 { if import(&lib, &jpeg(2000, i), &format!("q{i}")).is_err() { failed += 1; } }
        assert_eq!(failed, 10, "every import into a read-only folder fails (as an error)");
        let after: i64 = lib.db().conn().query_row("SELECT count(*) FROM media", [], |r| r.get(0)).unwrap();
        assert_eq!(after, before, "no media row without its file");
        set_mode(&blobs, 0o755);
        for s in &subs { set_mode(s, 0o755); }
        // 2. a file where a subfolder of blobs/ should be
        let probe = jpeg(2000, 99);
        let sha = { use sha2::Digest; hex::encode(sha2::Sha256::digest(&probe)) };
        let sub = blobs.join(&sha[..2]);
        if !sub.exists() { std::fs::write(&sub, b"not a folder").unwrap(); }
        let r = import(&lib, &probe, "r");
        if std::fs::metadata(&sub).unwrap().is_file() {
            assert!(r.is_err(), "storing under a file instead of a folder fails as an error");
            std::fs::remove_file(&sub).unwrap();
        }
        // recovered: imports work again
        for i in 30..33 { import(&lib, &jpeg(2000, i), &format!("s{i}")).unwrap(); }
    }
    check(&dir, 0);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_full_disk_fails_cleanly_and_recovers() {
    if std::env::var("TL_DISKFULL").is_err() { eprintln!("skipped: set TL_DISKFULL=1 (mounts a 16 MB disk image)"); return; }
    let base = std::env::temp_dir().join(format!("tl-diskfull-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&base);
    std::fs::create_dir_all(&base).unwrap();
    let img = base.join("full.dmg");
    let mnt = base.join("vol");
    std::fs::create_dir_all(&mnt).unwrap();
    let run = |args: &[&str]| { let o = std::process::Command::new("hdiutil").args(args).output().unwrap(); assert!(o.status.success(), "hdiutil {:?}: {}", args, String::from_utf8_lossy(&o.stderr)); };
    run(&["create", "-size", "16m", "-fs", "HFS+", "-volname", "tlfull", img.to_str().unwrap()]);
    run(&["attach", "-nobrowse", "-mountpoint", mnt.to_str().unwrap(), img.to_str().unwrap()]);
    let dir = mnt.join("lib");
    let result = std::panic::catch_unwind(|| {
        let lib = Library::open(&dir).unwrap();
        let mut stored = vec![];
        let mut err = None;
        for i in 0..200 {
            match import(&lib, &jpeg(400_000, i), &format!("p{i}")) {
                Ok(sha) => stored.push(sha),
                Err(e) => { err = Some(format!("{e:#}")); break; }
            }
        }
        let err = err.expect("the volume filled up");
        eprintln!("full after {} imports: {err}", stored.len());
        assert!(err.contains("No space left") || err.contains("space") || err.contains("disk full") || err.contains("SQLITE_FULL") || err.contains("full"), "{err}");
        drop(lib);
        check(&dir, 1);
        // free space by deleting media permanently, then imports work again
        let lib = Library::open(&dir).unwrap();
        lib.trash_apply(&stored[..stored.len().min(8)], tl_core::rules::TrashAction::Trash).unwrap();
        lib.trash_apply(&stored[..stored.len().min(8)], tl_core::rules::TrashAction::Purge).unwrap();
        import(&lib, &jpeg(400_000, 9999), "again").expect("imports work once there is space again");
        drop(lib);
        check(&dir, 2);
    });
    let _ = std::process::Command::new("hdiutil").args(["detach", "-force", mnt.to_str().unwrap()]).output();
    let _ = std::fs::remove_dir_all(&base);
    if let Err(p) = result { std::panic::resume_unwind(p); }
}

/// A photo that decodes, of about `kb` kilobytes (noise does not compress).
fn noisy_photo(kb: usize, salt: u64) -> Vec<u8> {
    let side = ((kb * 1024 / 3) as f64).sqrt() as u32;
    let mut x = salt | 1;
    let img = image::RgbImage::from_fn(side, side, |_, _| { x ^= x << 13; x ^= x >> 7; x ^= x << 17; image::Rgb([x as u8, (x >> 8) as u8, (x >> 16) as u8]) });
    let mut out = std::io::Cursor::new(Vec::new());
    image::codecs::jpeg::JpegEncoder::new_with_quality(&mut out, 100).encode_image(&img).unwrap();
    out.into_inner()
}

#[test]
fn a_full_disk_while_making_previews_or_fetching_back_fails_cleanly() {
    use tl_core::offload::{DeviceKind, Residency, Role};
    if std::env::var("TL_DISKFULL").is_err() { eprintln!("skipped: set TL_DISKFULL=1 (mounts a 16 MB disk image)"); return; }
    let base = std::env::temp_dir().join(format!("tl-diskfull-offload-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&base);
    std::fs::create_dir_all(&base).unwrap();
    let img = base.join("full.dmg");
    let mnt = base.join("vol");
    std::fs::create_dir_all(&mnt).unwrap();
    let run = |args: &[&str]| { let o = std::process::Command::new("hdiutil").args(args).output().unwrap(); assert!(o.status.success(), "hdiutil {:?}: {}", args, String::from_utf8_lossy(&o.stderr)); };
    run(&["create", "-size", "16m", "-fs", "HFS+", "-volname", "tlfull", img.to_str().unwrap()]);
    run(&["attach", "-nobrowse", "-mountpoint", mnt.to_str().unwrap(), img.to_str().unwrap()]);
    let dir = mnt.join("lib");
    let result = std::panic::catch_unwind(|| {
        let lib = Library::open(&dir).unwrap();
        let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis() as u64;
        let (a_bytes, b_bytes) = (noisy_photo(1500, 1), noisy_photo(1500, 2));
        let a = import(&lib, &a_bytes, "pa").unwrap();
        let b = import(&lib, &b_bytes, "pb").unwrap();
        // a is offloaded while there is room
        assert!(tl_core::offloader::switch_role(&lib, Role::Offloading, 0, true).unwrap());
        tl_core::previews::make_photo_preview(&lib, &a).unwrap();
        { let db = lib.db(); db.record_copy(&a, "server", 1, 0, now).unwrap(); db.copy_peer_seen("server", DeviceKind::Server, now).unwrap(); }
        assert!(tl_core::offloader::offload_one(&lib, &a).unwrap());
        // fill the volume
        let filler = dir.join("filler");
        {
            use std::io::Write;
            let mut f = std::fs::File::create(&filler).unwrap();
            let chunk = vec![0x5Au8; 64 * 1024];
            while f.write_all(&chunk).is_ok() {}
            let _ = f.sync_all();
        }
        // a preview cannot be written: an error, nothing recorded, no file left half-written
        let e = tl_core::previews::make_photo_preview(&lib, &b).expect_err("no room for a preview");
        eprintln!("preview on a full disk: {e:#}");
        assert!(lib.db().previews(&b).unwrap().is_empty(), "no preview recorded without its file");
        assert!(!tl_core::previews::previews_complete(&lib, &lib.db(), &b).unwrap());
        assert!(!tl_core::offloader::offload_one(&lib, &b).unwrap(), "b keeps its original");
        // fetching a back cannot be written either: still offloaded, no half file
        let tmp = lib.tmp_path();
        let wrote = std::fs::write(&tmp, &a_bytes);
        let fetched = wrote.map_err(anyhow::Error::from).and_then(|_| lib.commit_tmp(&tmp, &a, "jpg"));
        assert!(fetched.is_err(), "no room for the original");
        let _ = std::fs::remove_file(&tmp);
        assert_eq!(lib.db().residency(&a).unwrap(), Some(Residency::Offloaded));
        drop(lib);
        check(&dir, 1);
        // room again: both work
        std::fs::remove_file(&filler).unwrap();
        let lib = Library::open(&dir).unwrap();
        assert!(tl_core::previews::make_photo_preview(&lib, &b).unwrap());
        let tmp = lib.tmp_path();
        std::fs::write(&tmp, &a_bytes).unwrap();
        let rel = lib.commit_tmp(&tmp, &a, "jpg").unwrap();
        lib.db().blob_arrived(&a, &rel).unwrap();
        assert_eq!(lib.db().residency(&a).unwrap(), Some(Residency::Present));
        drop(lib);
        check(&dir, 2);
    });
    let _ = std::process::Command::new("hdiutil").args(["detach", "-force", mnt.to_str().unwrap()]).output();
    let _ = std::fs::remove_dir_all(&base);
    if let Err(p) = result { std::panic::resume_unwind(p); }
}
