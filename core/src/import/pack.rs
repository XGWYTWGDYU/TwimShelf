//! Import of a `.tlpack` (see `crate::pack`), also of a backup with a password.
use super::ImportReport;
use crate::library::Library;
use crate::model::{MediaKind, Origin};
use crate::pack::*;
use crate::sealed_file::SealedReader;
use anyhow::{bail, Context};
use serde::Serialize;
use sha2::{Digest, Sha256};
use std::fs::{self, File};
use std::io::{BufReader, BufWriter, Read, Seek, Write};
use std::path::Path;

fn now() -> u64 { std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_secs()) }

/// Imports a `.tlpack`, verifying every media hash. Tags merge by OR-ing origins.
pub fn import_pack(lib: &Library, path: &Path) -> anyhow::Result<ImportReport> { import_pack_into(lib, path, None) }

/// Imports a `.tlpack`, restoring tags and folders it carries; with `folder`, every post it
/// touches also goes into that folder.
pub fn import_pack_into(lib: &Library, path: &Path, folder: Option<&str>) -> anyhow::Result<ImportReport> { import_pack_with(lib, path, folder, "") }

/// `import_pack_into`; the password is only looked at when the file has one.
pub fn import_pack_with(lib: &Library, path: &Path, folder: Option<&str>, password: &str) -> anyhow::Result<ImportReport> {
    let _g = super::begin_in(lib, "tlpack")?;
    let r = import_pack_inner(lib, path, folder, password);
    super::finish(&r);
    r
}

fn read_bounded(input: impl Read, limit: u64) -> anyhow::Result<Vec<u8>> {
    let mut bytes = Vec::new();
    input.take(limit + 1).read_to_end(&mut bytes)?;
    if bytes.len() as u64 > limit { bail!(tr!("pack.manifestTooBig")); }
    Ok(bytes)
}

/// Whether a pack has a password, and whether this one opens it.
#[derive(Debug, Serialize, PartialEq)]
pub struct PackLock { pub sealed: bool, pub opens: bool }

/// Asked before an import, so a wrong password can be typed again. A damaged file is an error.
pub fn pack_lock(path: &Path, password: &str) -> anyhow::Result<PackLock> {
    if !crate::sealed_file::is_sealed(path) { return Ok(PackLock { sealed: false, opens: true }); }
    if password.is_empty() { return Ok(PackLock { sealed: true, opens: false }); }
    match SealedReader::open(path, password) {
        Ok(_) => Ok(PackLock { sealed: true, opens: true }),
        Err(e) if e.is::<crate::sealed_file::WrongPassword>() => Ok(PackLock { sealed: true, opens: false }),
        Err(e) => Err(e),
    }
}

trait Source: Read + Seek {}
impl<T: Read + Seek> Source for T {}

fn import_pack_inner(lib: &Library, path: &Path, folder: Option<&str>, password: &str) -> anyhow::Result<ImportReport> {
    lib.diag_import_start("tlpack");
    let source: Box<dyn Source> = if crate::sealed_file::is_sealed(path) { Box::new(SealedReader::open(path, password)?) } else { Box::new(BufReader::new(File::open(path)?)) };
    let mut z = zip::ZipArchive::new(source)?;
    if z.len() > MAX_PACK_ENTRIES { bail!(tr!("pack.tooManyFiles")); }
    let manifest: Manifest = serde_json::from_slice(&read_bounded(z.by_name("manifest.json").context(tr!("pack.noManifest"))?, MAX_MANIFEST_BYTES)?)?;
    if manifest.posts.len() > MAX_PACK_ENTRIES || manifest.posts.iter().map(|p| p.media.len()).sum::<usize>() > MAX_PACK_ENTRIES { bail!(tr!("pack.tooManyRecords")); }
    let mut remaining = MAX_PACK_BYTES;
    if manifest.format != FORMAT { bail!(tr!("pack.notPack")); }
    if manifest.version > VERSION { bail!(tr!("pack.newer", version = manifest.version)); }
    let mut rep = ImportReport::default();
    rep.source = path.to_string_lossy().into_owned();
    // a post downloaded on the share page (`share::pack`), waiting in its share's folder
    if path.file_name().is_some_and(|n| n == "post.tlpack") { rep.shared_at = path.parent().and_then(super::share_time); }
    // a restored post keeps the time it was added at (never one that has not come yet: a wrong clock)
    let now_ms = now() * 1000;
    let added = |at: u64| manifest.added_times.then_some(at.min(now_ms));
    let had: Vec<String> = lib.db().folders()?.into_iter().map(|(n, _)| n).collect();
    super::set_progress(|pr| pr.folders_total = manifest.posts.len());
    for p in &manifest.posts {
        if super::cancelled() { rep.incomplete = Some(tr!("import.cancelled")); break; }
        if p.meta.id.len() > MAX_POST_ID_BYTES { rep.issue("unreadable", &p.meta.id.chars().take(40).collect::<String>(), tr!("pack.badPostId"), None); continue; }
        let mut stored = vec![];
        for m in &p.media {
            if super::cancelled() { break; }
            rep.entries += 1;
            if safe_relative(&m.file).is_none() { rep.issue("unsafe_path", &m.file, tr!("pack.unsafePath"), None); continue; }
            let ext = Path::new(&m.file).extension().and_then(|e| e.to_str()).unwrap_or("bin").to_ascii_lowercase();
            if !crate::rules::valid_ext(ext.as_bytes()) { rep.issue("unsupported", &m.file, tr!("pack.badExt"), None); continue; }
            let tmp = lib.tmp_path();
            let _cleanup = crate::library::TempFile(tmp.clone());
            let mut h = Sha256::new();
            let mut head: Vec<u8> = Vec::with_capacity(16);
            let mut store_failed = None;
            let read = (|| -> anyhow::Result<()> {
                let mut e = z.by_name(&m.file).with_context(|| tr!("pack.missingFile", file = m.file))?;
                if crate::rules::pack_bytes_left(remaining, e.size(), MAX_MEDIA_BYTES).is_none() { bail!(tr!("pack.mediaTooBig")); }
                let mut media_bytes = 0u64;
                let file = File::create(&tmp).inspect_err(|e| store_failed = Some(e.to_string()))?;
                let mut w = BufWriter::new(file);
                let mut buf = vec![0u8; 1 << 20];
                loop {
                    if super::cancelled() { bail!(tr!("import.cancelled")); }
                    let n = e.read(&mut buf)?;
                    if n == 0 { break; }
                    media_bytes += n as u64;
                    if media_bytes > MAX_MEDIA_BYTES || n as u64 > remaining { bail!(tr!("pack.mediaTooBig")); }
                    remaining -= n as u64;
                    if head.len() < 16 { head.extend_from_slice(&buf[..n.min(16 - head.len())]); }
                    h.update(&buf[..n]); w.write_all(&buf[..n]).inspect_err(|e| store_failed = Some(e.to_string()))?;
                }
                w.flush().and_then(|_| w.get_ref().sync_all()).inspect_err(|e| store_failed = Some(e.to_string()))?;
                Ok(())
            })();
            if super::cancelled() { break; }
            if let Some(why) = store_failed { rep.incomplete = Some(why); }
            if let Err(e) = read { let _ = fs::remove_file(&tmp); rep.issue("unreadable", &m.file, format!("{e:#}"), None); continue; }
            let sha = hex::encode(h.finalize());
            if sha != m.sha256 { let _ = fs::remove_file(&tmp); rep.issue("unreadable", &m.file, tr!("pack.damaged"), None); continue; }
            // the same content check as downloads and imports: a matching checksum only proves the
            // file is what the package says, not that it is a picture or a video
            let photo = m.kind == MediaKind::Photo;
            let sn = crate::rules::sniff(&head);
            if !crate::rules::sniff_ok(sn, photo) { let _ = fs::remove_file(&tmp); rep.issue("not_media", &m.file, Library::not_media_reason(sn, photo), None); continue; }
            // optimize storage leaves this original alone from now until it is recorded below: a
            // file already here that it removed in between would be recorded as present
            let lease = crate::offloader::lease(&sha);
            let rel = lib.commit_tmp(&tmp, &sha, &ext)?;
            super::set_progress(|pr| { pr.files_done += 1; pr.current = Some(lib.dir.join(&rel).to_string_lossy().into_owned()); });
            stored.push((m, rel, lease));
        }
        super::set_progress(|pr| { pr.folders_done += 1; pr.issues = rep.issues.len(); });
        if stored.is_empty() { continue; }
        {
            let db = lib.db();
            let tx = db.conn().unchecked_transaction()?;
            let mut drop_files = vec![];
            if db.post_meta(&p.meta.id)?.is_some() { rep.merged_posts += 1; }
            // fields beyond their limits are cut (see `PostMeta::clamped`), and the report says so
            let (meta, cut) = p.meta.clamped();
            for field in cut { rep.issue("post_text_truncated", &p.meta.id, tr!("import.fieldCut", id = p.meta.id, field = crate::i18n::text(field)), None); }
            db.upsert_post_at(&meta, rep.shared_at.or_else(|| added(p.added_at)), |id, ext| lib.dir.join(crate::oplog::blob_rel(id, ext)).exists())?;
            for (m, rel, _) in &stored {
                rep.note_file(&m.sha256, &m.file, &p.meta.id);
                let existed = db.media_row(&m.sha256)?.is_some();
                // a backup's binned media goes back to the bin only when it is new here
                let new_here = crate::rules::restore_to_bin(true, db.media_row(&m.sha256)?.is_some(), db.trash_reg(&m.sha256)?);
                if db.media_row(&m.sha256)?.is_some() && db.trash_reg(&m.sha256)?.state == crate::rules::LIVE {
                    rep.duplicate_media += 1;
                    // listed like any import's repeat: the record shows the library's copy
                    rep.duplicate(&m.file, &m.sha256, None);
                }
                // Media in the recycle bin or deleted stay that way (restore them from the bin).
                if !db.add_media(&m.sha256, &p.meta.id, m.ordinal, &m.kind, rel, false)? {
                    rep.deleted += 1;
                    if db.trash_reg(&m.sha256)?.state == crate::rules::PURGED { drop_files.push((m.sha256.clone(), rel.clone())); }
                    else { lib.imported_blob_arrived(&db, &m.sha256, rel)?; }
                    continue;
                }
                for t in &m.tags {
                    db.tag_media(&m.sha256, &t.label, Origin(t.origin & 3))?;
                    for model in &t.models { db.set_tag_source(&m.sha256, &t.label, model, true)?; }
                }
                if !existed { rep.new_media += 1; }
                for model in &m.ai_models { db.mark_ai_done(&m.sha256, model)?; }
                for f in &m.folders { db.add_to_folder(f, &[m.sha256.clone()])?; }
                if m.album { db.mark_album(&m.sha256)?; }
                if m.favorite { db.set_favorite(&m.sha256, true)?; }
                if m.trashed && new_here { db.trash_action(&m.sha256, crate::rules::TrashAction::Trash)?; rep.to_bin += 1; }
                rep.media += 1;
            }
            if p.recent_at != 0 { db.mark_recent(&p.meta.id, p.recent_at)?; }
            tx.commit()?;
            // still under the store lock: the state is checked again as each copy is removed
            for (sha, rel) in drop_files { lib.drop_purged_copy(&db, &sha, &rel); }
        }
        rep.posts += 1;
        rep.ids.push(p.meta.id.clone());
    }
    if super::cancelled() {
        rep.incomplete = Some(tr!("import.cancelled"));
        lib.import_into_folder(&mut rep, folder)?;
        lib.finish_report(&mut rep)?;
        return Ok(rep);
    }
    // the other posts a media belongs to, for media that came in
    for c in &manifest.also_claimed {
        if c.post.id.len() > MAX_POST_ID_BYTES { continue; }
        let db = lib.db();
        let Some((_, _, kind, rel)) = db.media_row(&c.media)? else { continue };
            if db.trash_reg(&c.media)?.state == crate::rules::PURGED { continue; }
        let kind = if kind == "video" { MediaKind::Video } else { MediaKind::Photo };
        let tx = db.conn().unchecked_transaction()?;
        let (meta, _) = c.post.clamped();
        db.upsert_post_at(&meta, added(c.added_at), |id, ext| lib.dir.join(crate::oplog::blob_rel(id, ext)).exists())?;
            db.record_claim(&c.media, &meta.id, c.ordinal, &kind, &rel)?;
        tx.commit()?;
    }
    {
        let db = lib.db();
        let tx = db.conn().unchecked_transaction()?;
        let have: Vec<String> = db.folders()?.into_iter().map(|(n, _)| n).collect();
        for f in &manifest.folders_all {
            if !have.contains(f) { db.create_folder(f)?; }
            // (one that came back with its media is there by now: it counts too)
            if !had.contains(f) { rep.folders_restored += 1; }
        }
        for (old, shown) in &manifest.renames {
            // only where this library has no rule of its own for that name
            if db.restore_rename(old, shown)? { rep.renames_restored += 1; }
        }
        tx.commit()?;
    }
    if super::cancelled() { rep.incomplete = Some(tr!("import.cancelled")); }
    lib.import_into_folder(&mut rep, folder)?;
    lib.finish_report(&mut rep)?;
    Ok(rep)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::export::*;
    use crate::model::PostMeta;
    use std::path::PathBuf;

    /// A share's package goes away only when what is missing cannot come in later: a device that
    /// cannot store a file says so in `incomplete`, a damaged package only in `issues`.
    #[test]
    fn a_package_says_when_it_can_be_tried_again() {
        use std::os::unix::fs::PermissionsExt;
        let d = tmpdir("incomplete");
        let lib = Library::open(d.join("a")).unwrap();
        let file = d.join("x.png");
        fs::write(&file, b"\x89PNG\r\n\x1a\nsynthetic").unwrap();
        let (sha, rel) = lib.put_file(&file, &MediaKind::Photo, "png").unwrap();
        {
            let db = lib.db();
            db.upsert_post_checked(&PostMeta { id: "1".into(), ..Default::default() }, |_, _| true).unwrap();
            db.add_media(&sha, "1", 0, &MediaKind::Photo, &rel, false).unwrap();
        }
        let out = d.join("p.tlpack");
        export_backup(&lib, &out).unwrap();

        let other = Library::open(d.join("b")).unwrap();
        let tmp = other.dir.join("tmp");
        fs::create_dir_all(&tmp).unwrap();
        fs::set_permissions(&tmp, fs::Permissions::from_mode(0o500)).unwrap();
        let blocked = import_pack(&other, &out).unwrap();
        fs::set_permissions(&tmp, fs::Permissions::from_mode(0o700)).unwrap();
        assert!(blocked.incomplete.is_some(), "{blocked:?}");
        let again = import_pack(&other, &out).unwrap();
        assert_eq!((again.incomplete.clone(), again.new_media), (None, 1), "{again:?}");

        let damaged = d.join("damaged.tlpack");
        let (input, output) = (File::open(&out).unwrap(), File::create(&damaged).unwrap());
        let mut z = zip::ZipArchive::new(input).unwrap();
        let mut w = zip::ZipWriter::new(output);
        let stored = zip::write::SimpleFileOptions::default().compression_method(zip::CompressionMethod::Stored);
        for i in 0..z.len() {
            let mut e = z.by_index(i).unwrap();
            let name = e.name().to_string();
            let mut bytes = vec![];
            e.read_to_end(&mut bytes).unwrap();
            if name != "manifest.json" { bytes.push(0); }
            w.start_file(name, stored).unwrap();
            w.write_all(&bytes).unwrap();
        }
        w.finish().unwrap();
        let third = Library::open(d.join("c")).unwrap();
        let bad = import_pack(&third, &damaged).unwrap();
        assert!(bad.incomplete.is_none() && !bad.issues.is_empty(), "{bad:?}");
    }

    #[test]
    fn pack_budget_checks_both_limits_and_accepts_exact_boundaries() {
        let remaining = crate::rules::pack_bytes_left(12, 8, 8).unwrap();
        assert_eq!(remaining, 4);
        assert_eq!(crate::rules::pack_bytes_left(remaining, 4, 8), Some(0));
        assert_eq!(crate::rules::pack_bytes_left(remaining, 5, 8), None);
        assert_eq!(crate::rules::pack_bytes_left(12, 9, 8), None);
        assert_eq!(crate::rules::pack_bytes_left(u64::MAX, u64::MAX, u64::MAX), Some(0));
    }

    /// Two posts share one file: the backup keeps both, though a feed lists it under one.
    #[test]
    fn a_backup_keeps_every_post_a_media_belongs_to() {
        let d = tmpdir("claims");
        let lib = Library::open(d.join("a")).unwrap();
        let file = d.join("x.png");
        fs::write(&file, b"\x89PNG\r\n\x1a\nsynthetic").unwrap();
        let kind = MediaKind::Photo;
        let (sha, rel) = lib.put_file(&file, &kind, "png").unwrap();
        {
            let db = lib.db();
            for id in ["1", "2"] {
                let meta = PostMeta { id: id.into(), text: Some(format!("post {id}")), ..Default::default() };
                db.upsert_post_checked(&meta, |_, _| true).unwrap();
                db.add_media(&sha, id, 0, &kind, &rel, false).unwrap();
            }
        }
        use crate::rules::{LIVE, TRASHED, TrashAction};
        for state in [LIVE, TRASHED] {
            if state == TRASHED { lib.trash_apply(std::slice::from_ref(&sha), TrashAction::Trash).unwrap(); }
            let out = d.join(format!("backup-{state}.tlpack"));
            export_backup(&lib, &out).unwrap();
            let back = Library::open(d.join(format!("restored-{state}"))).unwrap();
            import_pack(&back, &out).unwrap();
            assert_eq!(back.db().trash_reg(&sha).unwrap().state, state);
            if state == TRASHED { back.trash_apply(std::slice::from_ref(&sha), TrashAction::Restore).unwrap(); }
            assert_eq!(back.check_file(&sha, &rel), None);
            let db = back.db();
            assert!(db.post_meta("1").unwrap().is_some());
            assert_eq!(db.post_meta("2").unwrap().and_then(|m| m.text).as_deref(), Some("post 2"));
            let claims = db.secondary_claims().unwrap();
            assert_eq!(claims.len(), 1);
            assert_eq!(claims[0].0, sha);
            assert_eq!(claims[0].2.id, "2");
        }
        fs::remove_dir_all(d).unwrap();
    }
    use crate::model::SearchScope;
    use crate::library::FeedRequest;

    fn tmpdir(n: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("tl-arch-{}-{}", n, std::process::id()));
        let _ = fs::remove_dir_all(&d); fs::create_dir_all(&d).unwrap(); d
    }

    #[test]
    fn safe_paths() {
        assert!(safe_relative("../x").is_none());
        assert!(safe_relative("/etc/passwd").is_none());
        assert_eq!(safe_relative("a/./b").unwrap(), PathBuf::from("a/b"));
    }

    #[test]
    fn zip_entry_names_in_gbk() {
        let d = tmpdir("zip");
        let zp = d.join("in.zip");
        {
            let mut z = zip::ZipWriter::new(File::create(&zp).unwrap());
            let o = zip::write::SimpleFileOptions::default();
            z.start_file("根文件夹/帖子A/1.jpg", o).unwrap(); z.write_all(&crate::testutil::jpg(b"x")).unwrap();
            z.start_file("根文件夹/帖子B/2.mp4", o).unwrap(); z.write_all(b"\0\0\0\x18ftypisomY").unwrap();
            z.start_file("根文件夹/帖子B/推文内容.txt", o).unwrap(); z.write_all("推文 ID: 5\n【推文完整正文】\n正文".as_bytes()).unwrap();
            z.start_file("__MACOSX/根文件夹/._x", o).unwrap(); z.write_all(b"junk").unwrap();
            z.finish().unwrap();
        }
        let lib = Library::open(d.join("lib")).unwrap();
        let r = crate::import::import_loose_zip(&lib, &zp, None).unwrap();
        assert_eq!((r.new_media, r.sidecars, r.system_files), (2, 0, 1), "what else a ZIP holds is listed, not read");
        assert!(r.issues.iter().any(|i| i.category == "unsupported" && i.path.ends_with("推文内容.txt")));
        assert_eq!(entry_name(&encoding_rs::GBK.encode("帖子").0), "帖子");
    }

    /// The zip importer streams entries (no extracted copy), ignores hidden
    /// and __MACOSX entries, and never brings back media from the recycle bin or deleted ones.
    #[test]
    fn zip_import_streams_and_respects_the_bin() {
        use crate::rules::TrashAction;
        let d = tmpdir("zipbin");
        let zp = d.join("in.zip");
        {
            let mut z = zip::ZipWriter::new(File::create(&zp).unwrap());
            let o = zip::write::SimpleFileOptions::default();
            z.start_file("包/帖子A/1.jpg", o).unwrap(); z.write_all(&crate::testutil::jpg(b"one")).unwrap();
            z.start_file("包/帖子A/2.mp4", o).unwrap(); z.write_all(b"\0\0\0\x18ftypisomTWO").unwrap();
            z.start_file("包/帖子A/.DS_Store", o).unwrap(); z.write_all(b"x").unwrap();
            z.start_file("包/.hidden/3.jpg", o).unwrap(); z.write_all(&crate::testutil::jpg(b"no")).unwrap();
            z.start_file("__MACOSX/包/._1.jpg", o).unwrap(); z.write_all(&crate::testutil::jpg(b"junk")).unwrap();
            z.finish().unwrap();
        }
        let lib = Library::open(d.join("lib")).unwrap();
        let import = || crate::import::import_loose_zip(&lib, &zp, None).unwrap();
        let r = import();
        assert_eq!((r.posts, r.media, r.deleted), (2, 2, 0));
        let tmp_left = fs::read_dir(lib.dir.join("tmp")).map_or(0, |rd| rd.count());
        assert_eq!(tmp_left, 0, "nothing extracted or left behind");
        let req = FeedRequest { whole_posts: false, newest_first: false, sort: Default::default(), terms: vec![], scope: SearchScope::Both, seed: None, fields: Default::default(), filter: Default::default() };
        assert_eq!(lib.feed(&req).unwrap().len(), 2);
        let one = hex::encode(Sha256::digest(crate::testutil::jpg(b"one")));
        lib.trash_apply(&[one.clone()], TrashAction::Trash).unwrap();
        let r = import();
        assert_eq!((r.media, r.deleted), (1, 1), "binned media stay in the bin");
        assert_eq!(lib.feed(&req).unwrap().len(), 1);
        lib.trash_apply(&[one.clone()], TrashAction::Purge).unwrap();
        let blob = lib.dir.join(crate::oplog::blob_rel(&one, "jpg"));
        assert!(!blob.exists());
        let r = import();
        assert_eq!(r.deleted, 1);
        assert!(!blob.exists(), "a deleted file is not left behind by a re-import");
        // retention: nothing expires early; a month later it does
        let two = hex::encode(Sha256::digest(crate::testutil::jpg(b"\0\0\0\x18ftypisomTWO")));
        lib.trash_apply(&[two.clone()], TrashAction::Trash).unwrap();
        let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis() as u64;
        assert_eq!(lib.expire_trash(now).unwrap(), 0);
        lib.set_trash_keep_days(0).unwrap();
        assert_eq!(lib.expire_trash(now + 400 * 86_400_000).unwrap(), 0, "0 = keep forever");
        lib.set_trash_keep_days(30).unwrap();
        assert_eq!(lib.expire_trash(now + 31 * 86_400_000).unwrap(), 1);
        assert_eq!(lib.db().stats().unwrap().trashed, 0);
    }

    /// What is shared from another app is 从相册导入; what is dropped on a window is only loose.
    #[test]
    fn dropped_media_is_loose_without_the_album_mark() {
        let d = tmpdir("dropped");
        for (name, album) in [("shared", true), ("dropped", false)] {
            let src = d.join(name);
            fs::create_dir_all(&src).unwrap();
            fs::write(src.join("1.jpg"), crate::testutil::jpg(name.as_bytes())).unwrap();
            let lib = Library::open(d.join(format!("lib-{name}"))).unwrap();
            crate::import::import_loose_dir_keep(&lib, &src, None, true, None, album).unwrap();
            let all = lib.feed(&FeedRequest { whole_posts: false, newest_first: false, sort: Default::default(), terms: vec![], scope: SearchScope::Both, seed: Some(0), fields: Default::default(), filter: Default::default() }).unwrap();
            assert_eq!(all.len(), 1);
            assert!(all[0].post_id.starts_with("loose:"), "both are loose");
            assert_eq!(all[0].album, album);
        }
    }

    /// Re-download of a damaged media from a post without a link falls back to peers.
    #[test]
    fn repair_without_link_asks_peers() {
        let d = tmpdir("repair");
        let src = d.join("src/没有链接的帖子");
        fs::create_dir_all(&src).unwrap();
        fs::write(src.join("1.jpg"), crate::testutil::jpg(b"orig")).unwrap();
        let lib = Library::open(d.join("lib")).unwrap();
        lib.import_legacy_dir(&d.join("src")).unwrap();
        let id = hex::encode(Sha256::digest(crate::testutil::jpg(b"orig")));
        let rt = crate::runtime::runtime();
        assert!(rt.block_on(crate::download::repair(&lib, &id)).is_err(), "intact file without a link: nothing to do");
        fs::write(lib.dir.join(crate::oplog::blob_rel(&id, "jpg")), b"damaged").unwrap();
        assert_eq!(rt.block_on(crate::download::repair(&lib, &id)).unwrap(), crate::download::Repair::FromPeers);
        assert_eq!(lib.db().bad_reason(&id).unwrap().as_deref(), Some("hash"));
        assert_eq!(lib.db().wanted_blobs(10).unwrap(), vec![(id.clone(), "jpg".to_string())], "a verified copy is requested from peers");
        // The app reporting an undecodable but intact file marks it 'decode' (not re-fetched).
        fs::write(lib.dir.join(crate::oplog::blob_rel(&id, "jpg")), crate::testutil::jpg(b"orig")).unwrap();
        assert_eq!(lib.report_bad(&id).unwrap().as_deref(), Some("decode"));
        assert!(lib.db().wanted_blobs(10).unwrap().is_empty());
    }

    #[test]
    fn export_only_the_given_media_with_post_text() {
        let d = tmpdir("pack");
        let src = d.join("src/帖子");
        fs::create_dir_all(&src).unwrap();
        for (n, b) in [("1.jpg", "a"), ("2.jpg", "b"), ("3.jpg", "c")] { fs::write(src.join(n), crate::testutil::jpg(b.as_bytes())).unwrap(); }
        let lib = Library::open(d.join("lib")).unwrap();
        lib.import_legacy_dir(&d.join("src")).unwrap();
        let all = lib.feed(&FeedRequest { whole_posts: false, newest_first: false, sort: Default::default(), terms: vec![], scope: SearchScope::Both, seed: Some(0), fields: Default::default(), filter: Default::default() }).unwrap();
        let mut ids: Vec<_> = all.iter().map(|i| (i.ordinal, i.media_id.clone())).collect(); ids.sort();
        lib.tag(&ids[0].1, "A", Origin::USER).unwrap();
        lib.tag(&ids[1].1, "A", Origin::AI).unwrap();
        let out = d.join("a.tlpack");
        let rep = export_media(&lib, &[ids[0].1.clone(), ids[1].1.clone()], Default::default(), &out).unwrap();
        assert_eq!((rep.posts, rep.media), (1, 2), "only the media asked for are exported, not the third");

        let lib2 = Library::open(d.join("lib2")).unwrap();
        let r = import_pack(&lib2, &out).unwrap();
        assert_eq!(r.media, 2);
        let got = lib2.feed(&FeedRequest { whole_posts: false, newest_first: false, sort: Default::default(), terms: vec!["a".into()], scope: SearchScope::Ai, seed: Some(0), fields: Default::default(), filter: Default::default() }).unwrap();
        assert_eq!(got.len(), 1);
        assert_eq!(got[0].text.as_deref(), Some("帖子"));
    }

    #[test]
    fn export_media_leaves_out_binned_and_unknown_ids_and_honours_the_switches() {
        let d = tmpdir("pack3");
        let src = d.join("src/帖子");
        fs::create_dir_all(&src).unwrap();
        for (n, b) in [("1.jpg", "a"), ("2.jpg", "b"), ("3.jpg", "c")] { fs::write(src.join(n), crate::testutil::jpg(b.as_bytes())).unwrap(); }
        let lib = Library::open(d.join("lib")).unwrap();
        lib.import_legacy_dir(&d.join("src")).unwrap();
        let ids: Vec<String> = lib.db().export_items(&[], &[]).unwrap().into_iter().map(|i| i.media_id).collect();
        lib.tag(&ids[0], "海", Origin::USER).unwrap();
        lib.db().add_to_folder("旅行", &[ids[0].clone()]).unwrap();
        lib.db().trash_action(&ids[1], crate::rules::TrashAction::Trash).unwrap();
        let asked = vec![ids[0].clone(), ids[1].clone(), "不存在".to_string()];
        // both switches off: the media and the post, nothing about tags or folders
        let out = d.join("plain.tlpack");
        let rep = export_media(&lib, &asked, ExportOptions { tags: false, folders: false, media_only: false }, &out).unwrap();
        assert_eq!(rep.media, 1, "the binned and the unknown id are not exported");
        let lib2 = Library::open(d.join("lib2")).unwrap();
        import_pack(&lib2, &out).unwrap();
        assert!(lib2.db().media_tags(&ids[0]).unwrap().is_empty() && lib2.db().folders_of(&ids[0]).unwrap().is_empty());
        // both on
        let out2 = d.join("full.tlpack");
        export_media(&lib, &asked, ExportOptions::default(), &out2).unwrap();
        let lib3 = Library::open(d.join("lib3")).unwrap();
        import_pack(&lib3, &out2).unwrap();
        assert_eq!(lib3.db().media_tags(&ids[0]).unwrap().len(), 1);
        assert_eq!(lib3.db().folders_of(&ids[0]).unwrap(), vec!["旅行".to_string()]);
        // nothing to export is an error, not an empty file
        assert!(export_media(&lib, &["不存在".to_string()], Default::default(), &d.join("none.tlpack")).is_err());
    }

    #[test]
    fn tags_and_provenance_roundtrip() {
        let d = tmpdir("pack2");
        let src = d.join("src/帖子");
        fs::create_dir_all(&src).unwrap();
        for (n, b) in [("1.jpg", "a"), ("2.jpg", "b"), ("3.jpg", "c")] { fs::write(src.join(n), crate::testutil::jpg(b.as_bytes())).unwrap(); }
        let lib = Library::open(d.join("lib")).unwrap();
        lib.import_legacy_dir(&d.join("src")).unwrap();
        let req = FeedRequest { whole_posts: false, newest_first: false, sort: Default::default(), terms: vec![], scope: SearchScope::Both, seed: Some(0), fields: Default::default(), filter: Default::default() };
        let mut ids: Vec<_> = lib.feed(&req).unwrap().iter().map(|i| (i.ordinal, i.media_id.clone())).collect(); ids.sort();
        // media0: A (AI, by model m1, endorsed) ; media1: A + B ; media2: B
        lib.apply_ai_tags(&ids[0].1, "m1", &["a".into()], false).unwrap();
        lib.tag(&ids[0].1, "a", Origin::USER).unwrap();
        lib.tag(&ids[1].1, "a", Origin::USER).unwrap();
        lib.tag(&ids[1].1, "b", Origin::USER).unwrap();
        lib.tag(&ids[2].1, "b", Origin::USER).unwrap();
        let out = d.join("x.tlpack");
        let rep = export_media(&lib, &[ids[0].1.clone()], Default::default(), &out).unwrap();
        assert_eq!(rep.media, 1);

        let lib2 = Library::open(d.join("lib2")).unwrap();
        import_pack(&lib2, &out).unwrap();
        let got = lib2.feed(&req).unwrap();
        assert_eq!(got.len(), 1);
        let t = &got[0].tags[0];
        assert_eq!((t.label.as_str(), t.origin, t.models.clone()), ("a", 3, vec!["m1".to_string()]), "origin and model provenance survive");
        assert!(lib2.db().media_needing_ai(10).unwrap().is_empty(), "analysed-by record survives");
    }

    /// A backup gives every post back its place: the time it was added, also with a password, also
    /// for a post that has no recorded time. A backup from before that is still read.
    #[test]
    fn a_backup_keeps_when_things_were_added() {
        let d = tmpdir("added-times");
        let src = d.join("src");
        for n in ["甲", "乙", "丙"] { fs::create_dir_all(src.join(n)).unwrap(); fs::write(src.join(n).join("1.jpg"), crate::testutil::jpg(n.as_bytes())).unwrap(); }
        let lib = Library::open(d.join("lib")).unwrap();
        lib.import_legacy_dir(&src).unwrap();
        let ids: Vec<String> = { let mut v: Vec<String> = lib.db().posts_added().unwrap().into_keys().collect(); v.sort(); v };
        lib.db().apply_added(&ids[0], 5_000).unwrap();
        lib.db().apply_added(&ids[1], 3_000).unwrap();
        lib.db().conn().execute("DELETE FROM post_added WHERE post_id=?1", [&ids[2]]).unwrap();
        let times = |l: &Library| { let mut v: Vec<_> = l.db().posts_added().unwrap().into_iter().collect(); v.sort(); v };
        let (plain, sealed) = (d.join("a.tlpack"), d.join("b.tlpack"));
        export_backup(&lib, &plain).unwrap();
        export_backup_with(&lib, &sealed, Some("口令")).unwrap();
        let a = Library::open(d.join("a")).unwrap();
        import_pack(&a, &plain).unwrap();
        assert_eq!(times(&a), times(&lib));
        // an export of chosen media keeps the times too
        let chosen: Vec<String> = lib.db().export_items(&[], &[]).unwrap().into_iter().map(|i| i.media_id).collect();
        export_media(&lib, &chosen, ExportOptions::default(), &d.join("chosen.tlpack")).unwrap();
        let e = Library::open(d.join("e")).unwrap();
        import_pack(&e, &d.join("chosen.tlpack")).unwrap();
        assert_eq!(times(&e), times(&lib));
        // sealed: asked for first, refused without it or with another, nothing of it readable
        assert_eq!(pack_lock(&plain, "").unwrap(), PackLock { sealed: false, opens: true });
        assert_eq!(pack_lock(&sealed, "").unwrap(), PackLock { sealed: true, opens: false });
        assert_eq!(pack_lock(&sealed, "别的").unwrap(), PackLock { sealed: true, opens: false });
        assert_eq!(pack_lock(&sealed, "口令").unwrap(), PackLock { sealed: true, opens: true });
        let raw = fs::read(&sealed).unwrap();
        for word in ["manifest.json", "media/", "甲"] { assert!(!raw.windows(word.len()).any(|w| w == word.as_bytes()), "{word}"); }
        let b = Library::open(d.join("b")).unwrap();
        assert!(import_pack(&b, &sealed).is_err() && import_pack_with(&b, &sealed, None, "别的").is_err());
        assert!(times(&b).is_empty());
        assert_eq!(import_pack_with(&b, &sealed, None, "口令").unwrap().new_media, 3);
        assert_eq!(times(&b), times(&lib));
        // where the content is already, an earlier time stays
        lib.db().apply_added(&ids[0], 1_000).unwrap();
        import_pack(&lib, &plain).unwrap();
        assert_eq!(lib.db().added_at(&ids[0]).unwrap(), Some(1_000));
        // a backup from before the times were kept: read as ever, added now
        let old = d.join("old.tlpack");
        {
            let mut z = zip::ZipArchive::new(File::open(&plain).unwrap()).unwrap();
            let mut w = zip::ZipWriter::new(File::create(&old).unwrap());
            for i in 0..z.len() {
                let mut e = z.by_index(i).unwrap();
                let mut bytes = vec![];
                e.read_to_end(&mut bytes).unwrap();
                if e.name() == "manifest.json" {
                    let mut m: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
                    m.as_object_mut().unwrap().remove("added_times").unwrap();
                    for p in m["posts"].as_array_mut().unwrap() { p.as_object_mut().unwrap().remove("added_at"); }
                    bytes = serde_json::to_vec(&m).unwrap();
                }
                w.start_file(e.name(), zip::write::SimpleFileOptions::default()).unwrap();
                w.write_all(&bytes).unwrap();
            }
            w.finish().unwrap();
        }
        let c = Library::open(d.join("c")).unwrap();
        assert_eq!(import_pack(&c, &old).unwrap().new_media, 3);
        assert!(times(&c).iter().all(|(_, at)| *at as u64 > 1_600_000_000_000));
    }

    /// However a repeat arrives (inside one import, against the library, part of it new, in the
    /// bin), each file is one media, nothing is lost, and the report accounts for every repeat.
    #[test]
    fn repeats_inside_an_import_and_against_the_library() {
        use crate::rules::TrashAction::Trash;
        let d = tmpdir("repeats");
        let lib = Library::open(d.join("lib")).unwrap();
        let live = |l: &Library| l.db().export_items(&[], &[]).unwrap().len();
        let (a, b, c) = (crate::testutil::jpg(b"a"), crate::testutil::jpg(b"b"), crate::testutil::jpg(b"c"));
        let zip_of = |name: &str, files: &[(&str, &Vec<u8>)]| {
            let zp = d.join(name);
            let mut z = zip::ZipWriter::new(File::create(&zp).unwrap());
            let o = zip::write::SimpleFileOptions::default();
            for (n, bytes) in files { z.start_file(*n, o).unwrap(); z.write_all(bytes).unwrap(); }
            z.finish().unwrap();
            zp
        };
        let dir_of = |name: &str, files: &[(&str, &Vec<u8>)]| {
            for (n, bytes) in files { let f = d.join(name).join(n); fs::create_dir_all(f.parent().unwrap()).unwrap(); fs::write(f, bytes).unwrap(); }
            d.join(name)
        };
        // the same file twice inside one post, and in two posts of one import
        let r = crate::import::import_dir(&lib, &dir_of("self", &[("根/甲/1.jpg", &a), ("根/甲/2.jpg", &a), ("根/乙/1.jpg", &a), ("根/乙/2.jpg", &b)]), None).unwrap();
        assert_eq!(r.new_media, 2);
        assert_eq!(live(&lib), 2);
        assert_eq!(r.new_media + r.duplicate_media, r.media, "every file counted once");
        assert!(r.duplicate_media >= 2 && r.issues.iter().filter(|i| i.category == "duplicate").count() == r.duplicate_media, "each repeat listed");
        // all of it again: nothing new, nothing lost
        let r = crate::import::import_dir(&lib, &dir_of("again", &[("根/甲/1.jpg", &a), ("根/甲/2.jpg", &a), ("根/乙/1.jpg", &a), ("根/乙/2.jpg", &b)]), None).unwrap();
        assert_eq!(r.new_media, 0);
        assert_eq!(live(&lib), 2);
        // partly new, under another extension too
        let r = crate::import::import_dir(&lib, &dir_of("part", &[("根/丙/1.jpeg", &a), ("根/丙/2.jpg", &c)]), None).unwrap();
        assert_eq!(r.new_media, 1);
        assert_eq!(live(&lib), 3);
        // loose: repeats inside the zip, and of what the library has
        let r = crate::import::import_loose_zip(&lib, &zip_of("loose.zip", &[("x.jpg", &a), ("y/x.jpg", &a), ("z.jpg", &crate::testutil::jpg(b"d")), ("w.jpg", &crate::testutil::jpg(b"d"))]), None).unwrap();
        assert_eq!(r.new_media, 1);
        assert_eq!(live(&lib), 4);
        // a media in the bin stays there, its repeat is reported
        let sha = hex::encode(Sha256::digest(&c));
        lib.trash_apply(&[sha.clone()], Trash).unwrap();
        let r = crate::import::import_loose_zip(&lib, &zip_of("bin.zip", &[("c.jpg", &c)]), None).unwrap();
        assert_eq!((r.new_media, r.deleted), (0, 1));
        assert_eq!(live(&lib), 3);
        assert!(lib.dir.join(lib.db().media_row(&sha).unwrap().unwrap().3).exists(), "its file is kept for a restore");
        // a pack of this library, imported into itself and into a library sharing part of it
        let out = d.join("all.tlpack");
        export_backup(&lib, &out).unwrap();
        let r = import_pack(&lib, &out).unwrap();
        assert_eq!(r.new_media, 0);
        assert_eq!(live(&lib), 3);
        let other = Library::open(d.join("other")).unwrap();
        crate::import::import_dir(&other, &dir_of("o", &[("根/甲/1.jpg", &a), ("根/新/1.jpg", &crate::testutil::jpg(b"own"))]), None).unwrap();
        let r = import_pack(&other, &out).unwrap();
        assert!(r.new_media >= 2, "{}", r.new_media);
        assert_eq!(live(&other), 4, "theirs, ours, the repeat once");
        // an import with a folder takes in the repeats too
        let r = crate::import::import_dir(&lib, &dir_of("f", &[("根/甲/1.jpg", &a)]), Some("夹")).unwrap();
        assert_eq!(r.new_media, 0);
        assert!(r.folder_added >= 1);
    }

    #[test]
    fn media_only_zip_has_every_file_at_its_root_and_no_manifest() {
        let d = tmpdir("plainzip");
        let src = d.join("src/今天/的帖子");
        fs::create_dir_all(&src).unwrap();
        let files = [("1.jpg", "a"), ("2.jpg", "b")];
        for (n, b) in files { fs::write(src.join(n), crate::testutil::jpg(b.as_bytes())).unwrap(); }
        let lib = Library::open(d.join("lib")).unwrap();
        lib.import_legacy_dir(&d.join("src/今天")).unwrap();
        let out = d.join("m.zip");
        let opts = ExportOptions { media_only: true, ..Default::default() };
        let all: Vec<String> = lib.db().export_items(&[], &[]).unwrap().into_iter().map(|i| i.media_id).collect();
        let rep = export_media(&lib, &all, opts, &out).unwrap();
        assert_eq!(rep.media, 2);
        let mut z = zip::ZipArchive::new(File::open(&out).unwrap()).unwrap();
        let mut names: Vec<String> = (0..z.len()).map(|i| z.by_index(i).unwrap().name().to_string()).collect();
        names.sort();
        assert_eq!(names.len(), 2, "{names:?}");
        assert!(names.iter().all(|n| !n.contains("manifest") && n.ends_with(".jpg") && !n.contains('/')), "{names:?}");
        assert!(names[0].ends_with(" - 1.jpg") && names[1].ends_with(" - 2.jpg"), "numbered in post order: {names:?}");
        // the files are the originals, byte for byte
        let mut got = vec![];
        z.by_name(&names[0]).unwrap().read_to_end(&mut got).unwrap();
        assert_eq!(got, crate::testutil::jpg(b"a"));
    }

    #[test]
    fn folder_overview_counts_covers_and_kind_filter() {
        let d = tmpdir("overview");
        let src = d.join("src/帖子");
        fs::create_dir_all(&src).unwrap();
        for (n, b) in [("1.jpg", "a"), ("2.jpg", "b")] { fs::write(src.join(n), crate::testutil::jpg(b.as_bytes())).unwrap(); }
        let lib = Library::open(d.join("lib")).unwrap();
        lib.import_legacy_dir(&d.join("src")).unwrap();
        let req = |kind| FeedRequest { whole_posts: false, newest_first: false, sort: Default::default(), terms: vec![], scope: SearchScope::Both, seed: Some(0), fields: Default::default(),
            filter: crate::library::FeedFilter { kind, ..Default::default() } };
        let all = lib.feed(&req(None)).unwrap();
        assert_eq!(all.len(), 2);
        assert_eq!(lib.feed(&req(Some(MediaKind::Photo))).unwrap().len(), 2);
        assert_eq!(lib.feed(&req(Some(MediaKind::Video))).unwrap().len(), 0);
        lib.db().create_folder("空").unwrap();
        lib.db().add_to_folder("夹", &[all[0].media_id.clone()]).unwrap();
        lib.db().add_to_folder("夹", &[all[1].media_id.clone()]).unwrap();
        let v = lib.folder_overview().unwrap();
        assert_eq!((v["photos"].as_i64(), v["videos"].as_i64()), (Some(2), Some(0)));
        let f = &v["folders"];
        assert_eq!(f[0]["name"], "夹");
        assert_eq!(f[0]["count"], 2);
        assert_eq!(f[0]["cover_id"], all[1].media_id.as_str(), "the cover is the media added last");
        assert!(Path::new(f[0]["cover_path"].as_str().unwrap()).exists(), "cover path resolved to the file");
        assert_eq!((f[1]["name"].as_str(), f[1]["count"].as_i64()), (Some("空"), Some(0)));
        assert!(f[1]["cover_path"].is_null(), "an empty folder has no cover");
        // a binned media no longer counts and is no longer the cover
        lib.trash_apply(&[all[1].media_id.clone()], crate::rules::TrashAction::Trash).unwrap();
        let v = lib.folder_overview().unwrap();
        assert_eq!(v["folders"][0]["count"], 1);
        assert_eq!(v["folders"][0]["cover_id"], all[0].media_id.as_str());
    }
}

#[cfg(test)]
mod chatgpt_limit_tests {
    use super::*;
    #[test]
    fn manifest_read_limit_is_enforced_on_actual_bytes() {
        assert_eq!(read_bounded(&b"1234"[..], 4).unwrap(), b"1234");
        assert!(read_bounded(&b"12345"[..], 4).is_err());
        assert!(read_bounded(std::io::repeat(0), 16).is_err());
    }
}
