//! The files of the library: storing them by their hash, checking them, removing leftovers, and the
//! room kept free for a full disk.
use super::*;

/// Deletes incomplete temporary files on error, cancellation and task abort.
pub(crate) struct TempFile(pub PathBuf);

impl TempFile {
    pub fn into_path(mut self) -> PathBuf { std::mem::take(&mut self.0) }
}

impl Drop for TempFile { fn drop(&mut self) { let _ = fs::remove_file(&self.0); } }

/// A file refused because its content is not the media it claims to be (an HTML error page saved
/// as .jpg…): the import's "not_media" category, told apart by this type rather than by words.
#[derive(Debug)]
pub struct NotMedia(pub String);

impl std::fmt::Display for NotMedia { fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result { f.write_str(&self.0) } }

impl std::error::Error for NotMedia {}

/// Whether an error is (or wraps) a `NotMedia`.
pub fn is_not_media(e: &anyhow::Error) -> bool { e.chain().any(|c| c.is::<NotMedia>()) }

impl Library {
    /// A small placeholder file: on a full disk even deleting needs a little room (SQLite writes
    /// its log first), so deleting media to make room releases it and tries again.
    pub(crate) fn reserve_path(&self) -> PathBuf { self.dir.join(".space-reserve") }

    const RESERVE_BYTES: usize = 4 << 20;

    /// Creates the placeholder if it is missing and there is room (best effort).
    pub(crate) fn keep_reserve(&self) {
        let p = self.reserve_path();
        if fs::metadata(&p).map_or(false, |m| m.len() as usize == Self::RESERVE_BYTES) { return; }
        if fs::write(&p, vec![0u8; Self::RESERVE_BYTES]).is_err() { let _ = fs::remove_file(&p); }
    }

    /// Gives the placeholder's room back; false when there was none.
    pub(crate) fn release_reserve(&self) -> bool {
        let there = fs::remove_file(self.reserve_path()).is_ok();
        if there { self.diag("space_reserve_released", serde_json::json!({ "action": "offload" })); }
        there
    }

    /// Whether an error means the disk (or the database) is full.
    pub fn is_disk_full(e: &anyhow::Error) -> bool {
        let t = format!("{e:#}");
        t.contains("disk is full") || t.contains("No space left") || t.contains("os error 28") || t.contains("os error 112")
    }

    /// Hashes a stored file and compares it with its id: None = intact, else the reason.
    pub fn check_file(&self, id: &str, rel: &str) -> Option<&'static str> {
        use std::io::Read;
        if !crate::rules::is_blob_path(rel.as_bytes()) { return Some("missing"); }   // never read outside blobs/
        let Ok(mut f) = fs::File::open(self.dir.join(rel)) else { return Some("missing") };
        let mut h = Sha256::new();
        let mut buf = vec![0u8; 1 << 20];
        let mut head: Vec<u8> = vec![];
        loop {
            match f.read(&mut buf) { Ok(0) => break, Ok(n) => { if head.len() < 16 { head.extend_from_slice(&buf[..n.min(16 - head.len())]); } h.update(&buf[..n]) } Err(_) => return Some("missing") }
        }
        if hex::encode(h.finalize()) != id { return Some("hash"); }
        // intact, but is it really media? (files imported before content checks existed)
        let photo = !crate::rules::is_video_path(rel);
        if !crate::rules::sniff_ok(crate::rules::sniff(&head), photo) { return Some("not_media"); }
        None
    }

    /// The app could not decode a media: verify its file and record why it is damaged.
    /// An intact file that does not decode was broken at the source ('decode').
    pub fn report_bad(&self, media_id: &str) -> anyhow::Result<Option<String>> {
        let Some((_, _, _, rel)) = self.db().media_row(media_id)? else { return Ok(None) };
        let reason = self.check_file(media_id, &rel).unwrap_or("decode");
        self.db().set_bad(media_id, Some(reason))?;
        Ok(Some(reason.to_string()))
    }

    /// A grid could not make a thumbnail, with this core's decoders. A format it does not decode
    /// (HEIC, AVIF…) is no sign of damage: only the file itself is checked then.
    pub fn report_thumbnail_failed(&self, media_id: &str) -> anyhow::Result<Option<String>> {
        let Some((_, _, _, rel)) = self.db().media_row(media_id)? else { return Ok(None) };
        let ext = Path::new(&rel).extension().and_then(|e| e.to_str()).unwrap_or("").to_ascii_lowercase();
        if ["jpg", "jpeg", "png", "gif", "webp"].contains(&ext.as_str()) { return self.report_bad(media_id); }
        let Some(reason) = self.check_file(media_id, &rel) else { return Ok(None) };
        self.db().set_bad(media_id, Some(reason))?;
        Ok(Some(reason.to_string()))
    }

    /// Removes the copy of a file that an import or a backup restore stored for a media that is
    /// permanently deleted here (nothing refers to it any more). Called with the store locked
    /// (`db`), like `settle`: the check and the removal cannot interleave with a revival, or a
    /// restore from another device, which would otherwise leave a live media without its file.
    /// Returns whether the file was removed.
    pub fn drop_purged_copy(&self, db: &Store, sha: &str, rel: &str) -> bool {
        let purged = db.trash_reg(sha).map_or(false, |r| r.state == crate::rules::PURGED);
        let unused = db.media_row(sha).map_or(false, |m| m.is_none());
        purged && unused && crate::rules::is_blob_path(rel.as_bytes()) && fs::remove_file(self.dir.join(rel)).is_ok()
    }

    /// Files in blobs/ that no media (live, in the bin, or still awaited from a peer) refers to:
    /// left by a download, import or sync that stopped between storing the file and recording it.
    /// Runs at startup, when nothing is writing. Returns how many were removed.
    pub(super) fn sweep_orphan_blobs(&self) -> anyhow::Result<usize> {
        let known: std::collections::HashSet<String> = {
            let db = self.db();
            let mut st = db.conn().prepare("SELECT id FROM media UNION SELECT media_id FROM want_blob")?;
            let v = st.query_map([], |r| r.get::<_, String>(0))?.collect::<Result<_, _>>()?;
            v
        };
        let mut removed = 0;
        let Ok(dirs) = fs::read_dir(self.dir.join("blobs")) else { return Ok(0) };
        for d in dirs.flatten() {
            let Ok(files) = fs::read_dir(d.path()) else { continue };
            for f in files.flatten() {
                let name = f.file_name().to_string_lossy().into_owned();
                let rel = format!("blobs/{}/{}", d.file_name().to_string_lossy(), name);
                // only well-formed library files are ever considered, and only unreferenced ones go
                if !crate::rules::is_blob_path(rel.as_bytes()) { continue; }
                let id = name.split('.').next().unwrap_or_default();
                if !known.contains(id) && fs::remove_file(f.path()).is_ok() { removed += 1; }
            }
        }
        Ok(removed)
    }

    /// Keep an intact registered copy if this import used a different extension.
    pub(crate) fn imported_blob_arrived(&self, db: &Store, id: &str, path: &str) -> anyhow::Result<()> {
        if let Some((_, _, _, previous)) = db.media_row(id)? {
            if previous != path && self.check_file(id, &previous).is_none() {
                return Ok(db.blob_arrived(id, &previous)?);
            }
        }
        Ok(db.blob_arrived(id, path)?)
    }

    /// Copies bytes into blobs/ab/<sha>.<ext> atomically; returns (sha, relative path). How tests
    /// put a file in place: the app stores through a temporary file and the media checks instead.
    pub fn put_blob(&self, bytes: &[u8], ext: &str) -> anyhow::Result<(String, String)> {
        let sha = hex::encode(Sha256::digest(bytes));
        let rel = format!("blobs/{}/{}.{}", &sha[..2], sha, ext);
        let dst = self.dir.join(&rel);
        if !dst.exists() {
            fs::create_dir_all(dst.parent().unwrap())?;
            // written in tmp/ (emptied at every start): a quit midway leaves nothing in blobs/
            let tmp = self.tmp_path();
            let mut f = fs::File::create(&tmp)?;
            f.write_all(bytes)?;
            f.sync_all()?;
            self.stored_in.fetch_add(bytes.len() as u64, std::sync::atomic::Ordering::SeqCst);
            fs::rename(&tmp, &dst)?;
        }
        Ok((sha, rel))
    }

    /// A fresh temp path inside the library (same volume as blobs, so the final rename is atomic).
    pub fn tmp_path(&self) -> PathBuf {
        use std::sync::atomic::{AtomicU64, Ordering};
        static N: AtomicU64 = AtomicU64::new(0);
        let d = self.dir.join("tmp");
        let _ = fs::create_dir_all(&d);
        d.join(format!("{}-{}.partial", std::process::id(), N.fetch_add(1, Ordering::Relaxed)))
    }

    /// Moves a fully written, fsynced temp file into the blob store under its hash. An existing
    /// file is kept, unless it failed verification: then the verified copy atomically replaces it.
    pub fn commit_tmp(&self, tmp: &Path, sha: &str, ext: &str) -> anyhow::Result<String> {
        let db = self.db();
        self.commit_tmp_locked(&db, tmp, sha, ext)
    }

    pub(crate) fn commit_tmp_locked(&self, db: &Store, tmp: &Path, sha: &str, ext: &str) -> anyhow::Result<String> {
        if !crate::rules::valid_blob_id(sha.as_bytes()) || !crate::rules::valid_ext(ext.as_bytes()) { anyhow::bail!("invalid file name"); }
        let rel = format!("blobs/{}/{}.{}", &sha[..2], sha, ext);
        let dst = self.dir.join(&rel);
        let damaged = || db.bad_reason(sha).ok().flatten().map_or(false, |r| r == "missing" || r == "hash");
        // the original of an offloaded media: startup looks at it if the app stops before it is recorded
        if db.residency(sha)? == Some(crate::offload::Residency::Offloaded) { db.note_arrival(sha)?; }
        // A copy we know is right takes the place of a file that is not, marked as such or not. The
        // length is cheap, so the content is read only when it is the same.
        let intact = || -> bool {
            let same_len = fs::metadata(&dst).ok().map(|m| m.len()) == fs::metadata(tmp).ok().map(|m| m.len());
            if !same_len { return false; }
            self.check_file(sha, &rel).is_none()
        };
        if dst.exists() && !damaged() && intact() {
            fs::OpenOptions::new().write(true).open(&dst)?.sync_all()?;
            fs::remove_file(tmp)?;
        } else {
            fs::create_dir_all(dst.parent().unwrap())?;
            self.stored_in.fetch_add(fs::metadata(tmp)?.len(), std::sync::atomic::Ordering::SeqCst);
            fs::rename(tmp, &dst)?;
            crate::thumbs::forget(self, sha);
        }
        // The file and its directory entries must be durable before the caller records the media.
        #[cfg(unix)]
        {
            let shard = dst.parent().unwrap();
            fs::File::open(shard)?.sync_all()?;
            fs::File::open(self.dir.join("blobs"))?.sync_all()?;
            fs::File::open(&self.dir)?.sync_all()?;
        }
        Ok(rel)
    }

    /// Streams a file into the blob store (constant memory, any size), hashing while copying.
    /// Videos must really be MP4 (`ftyp` box). Runs without holding the database lock.
    pub fn put_file(&self, src: &Path, kind: &MediaKind, ext: &str) -> anyhow::Result<(String, String)> {
        self.put_reader(&mut fs::File::open(src)?, kind, ext)
    }

    /// Why a file was refused as media (shown in import reports; returned as a `NotMedia`
    /// error, which the import tells apart by type).
    /// names the actual content.
    pub fn not_media_reason(sn: crate::rules::Sniff, photo: bool) -> String {
        use crate::rules::Sniff::*;
        let want = if photo { tr!("media.want.photo") } else { tr!("media.want.video") };
        let actual = match sn { Html => tr!("media.actual.html"), Text => tr!("media.actual.text"), Empty => tr!("media.actual.empty"),
            Jpeg | Png | Gif | Webp | Heif => tr!("media.actual.photoAsVideo"), Mp4 | Mov => tr!("media.actual.videoAsPhoto"), Unknown => tr!("media.actual.unknown") };
        tr!("media.notMedia", want = want, actual = actual)
    }

    /// Streams any reader (a file, a zip entry) into the blob store with constant memory.
    pub fn put_reader(&self, input: &mut dyn std::io::Read, kind: &MediaKind, ext: &str) -> anyhow::Result<(String, String)> {
        self.put_reader_limited(input, kind, ext, u64::MAX, &|| false)
    }

    /// `put_reader` for a source that can inflate on the way (a zip entry): at most `max_bytes`
    /// are written, a stop request (`cancelled`) is honoured after every chunk, and content that
    /// is not the media it claims to be is refused from its first bytes on, before the rest of it
    /// is written. The partial file is always removed again.
    pub fn put_reader_limited(&self, input: &mut dyn std::io::Read, kind: &MediaKind, ext: &str, max_bytes: u64, cancelled: &dyn Fn() -> bool) -> anyhow::Result<(String, String)> {
        let tmp = self.tmp_path();
        let _cleanup = TempFile(tmp.clone());
        let r = (|| -> anyhow::Result<String> {
            let mut out = std::io::BufWriter::with_capacity(1 << 20, fs::File::create(&tmp)?);
            let mut h = Sha256::new();
            let mut buf = vec![0u8; 1 << 20];
            let mut head: Vec<u8> = Vec::new();
            let mut total = 0u64;
            let mut checked = false;
            // Check the content, not the extension (e.g. an HTML error page saved as .jpg).
            let photo = *kind == MediaKind::Photo;
            let check = |head: &[u8]| -> anyhow::Result<()> {
                let sn = crate::rules::sniff(head);
                if !crate::rules::sniff_ok(sn, photo) { anyhow::bail!(NotMedia(Self::not_media_reason(sn, photo))); }
                Ok(())
            };
            loop {
                if cancelled() { anyhow::bail!(tr!("common.cancelled")); }
                let n = input.read(&mut buf)?;
                if n == 0 { break; }
                total += n as u64;
                if total > max_bytes { anyhow::bail!(tr!("library.tooLarge", gb = max_bytes >> 30)); }
                if head.len() < 16 { head.extend_from_slice(&buf[..n.min(16 - head.len())]); }
                if !checked && head.len() >= 16 { check(&head)?; checked = true; }
                h.update(&buf[..n]);
                out.write_all(&buf[..n])?;
            }
            let file = out.into_inner()?;
            file.sync_all()?;
            if !checked { check(&head)?; }
            Ok(hex::encode(h.finalize()))
        })();
        let sha = r?;
        let rel = self.commit_tmp(&tmp, &sha, ext)?;
        Ok((sha, rel))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_right_copy_heals_a_file_that_went_bad_unnoticed() {
        let d = std::env::temp_dir().join(format!("tl-heal-{}", rand::random::<u64>()));
        let lib = Library::open(&d).unwrap();
        let src = d.join("src.png");
        std::fs::write(&src, b"\x89PNG\r\n\x1a\nsynthetic").unwrap();
        let (sha, rel) = lib.put_file(&src, &MediaKind::Photo, "png").unwrap();
        std::fs::write(d.join(&rel), b"\x89PNG\r\n\x1a\nsynthetiX").unwrap();   // same length
        lib.put_file(&src, &MediaKind::Photo, "png").unwrap();
        assert!(lib.check_file(&sha, &rel).is_none());
        std::fs::remove_dir_all(&d).unwrap();
    }
}
