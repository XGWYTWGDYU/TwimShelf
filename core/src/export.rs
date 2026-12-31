//! What leaves the library as a file: a `.tlpack` of chosen media, a backup of everything, or a
//! plain zip of the media files.
use crate::library::{FeedItem, Library};
use crate::model::{PostMeta, LOOSE_PREFIX};
use crate::pack::*;
use crate::sealed_file::SealedWriter;
use crate::store::Store;
use anyhow::bail;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, HashMap};
use std::fs::{self, File};
use std::io::{self, BufWriter, Seek, Write};
use std::path::Path;

/// What an export carries besides the media and post text.
#[derive(Debug, Clone, Copy, Deserialize)]
pub struct ExportOptions {
    /// Tags with their origin and the AI models, and analysed-by records.
    #[serde(default = "yes")] pub tags: bool,
    /// Folder memberships.
    #[serde(default = "yes")] pub folders: bool,
    /// A plain zip of the media files, readable without this app: all at its root, named after
    /// their post ("作者 - 帖子 ID - 1.jpg"). No manifest, so it cannot be imported back with
    /// tags or folders (use the .tlpack for that).
    #[serde(default)] pub media_only: bool,
}
fn yes() -> bool { true }
impl Default for ExportOptions { fn default() -> Self { ExportOptions { tags: true, folders: true, media_only: false } } }

/// A file or folder name that every system accepts: no path separators, reserved characters or
/// control characters, no leading/trailing dots or spaces, at most 60 characters.
fn plain_name(s: &str) -> String {
    let t: String = s.chars().map(|c| if c.is_control() || "/\\:*?\"<>|".contains(c) { '_' } else { c }).take(60).collect();
    let t = t.trim_matches(|c: char| c == '.' || c.is_whitespace()).to_string();
    if t.is_empty() { "_".into() } else { t }
}

/// Its name in a plain media zip: every file at the zip's root, so the post is in the name.
fn plain_entry(it: &FeedItem, index: usize, ext: &str) -> String {
    if it.post_id.starts_with(LOOSE_PREFIX) {
        return format!("{}.{ext}", &it.media_id[..it.media_id.len().min(16)]);
    }
    let who = it.author_name.as_deref().filter(|s| !s.trim().is_empty())
        .or(it.screen_name.as_deref().filter(|s| !s.trim().is_empty()));
    let post = match who { Some(w) => format!("{} - {}", plain_name(w), plain_name(&it.post_id)), None => plain_name(&it.post_id) };
    format!("{post} - {}.{ext}", index + 1)
}

#[derive(Debug, Serialize, Default)]
pub struct ExportReport {
    pub posts: usize, pub media: usize, pub bytes: u64,
    /// Media from the recycle bin included (backup only).
    pub trashed: usize,
    /// Media left out because their file is missing or damaged here (each with the reason).
    pub skipped: Vec<ExportSkip>,
}

#[derive(Debug, Serialize, Clone)]
pub struct ExportSkip { pub media_id: String, pub post_id: String, pub reason: String }

/// Progress of the running export (one at a time).
#[derive(Debug, Serialize, Clone, Default)]
pub struct ExportProgress { pub running: bool, pub done: usize, pub total: usize, pub bytes: u64 }
static EXPORT_PROGRESS: std::sync::Mutex<Option<ExportProgress>> = std::sync::Mutex::new(None);
static EXPORT_CANCEL: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
static EXPORT_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());
pub fn export_progress() -> ExportProgress { EXPORT_PROGRESS.lock().unwrap().clone().unwrap_or_default() }
pub fn cancel_export() { EXPORT_CANCEL.store(true, std::sync::atomic::Ordering::SeqCst); }
fn set_export(f: impl FnOnce(&mut ExportProgress)) { f(EXPORT_PROGRESS.lock().unwrap_or_else(|e| e.into_inner()).get_or_insert_with(Default::default)) }

/// Where an archive is written: a plain file, or one sealed with a password.
enum Output { Plain(BufWriter<File>), Sealed(SealedWriter) }
impl Output {
    fn create(path: &Path, password: Option<&str>) -> anyhow::Result<Output> {
        Ok(match password {
            Some(p) => Output::Sealed(SealedWriter::create(path, p)?),
            None => Output::Plain(BufWriter::with_capacity(1 << 20, File::create(path)?)),
        })
    }
    fn truncate_here(&mut self) -> io::Result<()> {
        match self {
            Output::Plain(w) => { w.flush()?; let pos = w.stream_position()?; w.get_ref().set_len(pos) }
            Output::Sealed(w) => w.truncate_here(),
        }
    }
    fn finish(self) -> io::Result<()> {
        match self { Output::Plain(w) => w.into_inner().map_err(|e| e.into_error())?.sync_all(), Output::Sealed(w) => w.finish() }
    }
}
impl Write for Output {
    fn write(&mut self, b: &[u8]) -> io::Result<usize> { match self { Output::Plain(w) => w.write(b), Output::Sealed(w) => w.write(b) } }
    fn flush(&mut self) -> io::Result<()> { match self { Output::Plain(w) => w.flush(), Output::Sealed(w) => w.flush() } }
}
impl Seek for Output {
    fn seek(&mut self, p: io::SeekFrom) -> io::Result<u64> { match self { Output::Plain(w) => w.seek(p), Output::Sealed(w) => w.seek(p) } }
}

/// The archive file, shared with the export loop so a cut-out entry can be truncated away.
#[derive(Clone)]
struct SharedFile(std::rc::Rc<std::cell::RefCell<Output>>);
impl Write for SharedFile {
    fn write(&mut self, b: &[u8]) -> io::Result<usize> { self.0.borrow_mut().write(b) }
    fn flush(&mut self) -> io::Result<()> { self.0.borrow_mut().flush() }
}
impl io::Seek for SharedFile {
    fn seek(&mut self, p: io::SeekFrom) -> io::Result<u64> { self.0.borrow_mut().seek(p) }
}
impl SharedFile {
    /// Drops everything past the current position (the bytes of an entry just cut out).
    fn truncate_here(&self) -> io::Result<()> { self.0.borrow_mut().truncate_here() }
}

/// Writes everything it reads into the hash too (one read per media file).
struct Tee<'a, W: Write> { w: &'a mut W, h: Sha256, n: u64 }
impl<W: Write> Write for Tee<'_, W> {
    fn write(&mut self, b: &[u8]) -> io::Result<usize> { let k = self.w.write(b)?; self.h.update(&b[..k]); self.n += k as u64; Ok(k) }
    fn flush(&mut self) -> io::Result<()> { self.w.flush() }
}

fn now() -> u64 { std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_secs()) }

/// Exports exactly these media (what a search showed). Each still carries its parent post's
/// text, author and link; tags and folder memberships only when `opts` say so. Nothing else
/// selects media: there is no filter of its own, the search is the filter.
pub fn export_media(lib: &Library, media_ids: &[String], opts: ExportOptions, out: &Path) -> anyhow::Result<ExportReport> {
    let (items, snap) = {
        let db = lib.db();
        let items = db.items_of(media_ids)?;
        let snap = snapshot(&db, items.iter(), &opts, false)?;
        (items, snap)
    };
    if items.is_empty() { bail!(tr!("export.nothing")); }
    let extras = Extras { kind: "selection", ..Default::default() };
    write_pack(lib, items, vec![], opts, extras, snap, out, None)
}

/// What an export carries besides the media list and tags, read in the same hold of the store as
/// the list: writing a large pack takes a long time, and tagging, sync or the user keep changing
/// things meanwhile. Read file by file, a backup could carry a media's "analysed by this model"
/// record without the tags that analysis wrote, and a restore would never add them.
#[derive(Default)]
struct Snapshot { ai_models: HashMap<String, Vec<String>>, folders: HashMap<String, Vec<String>>, recent: HashMap<String, u64>, added: HashMap<String, u64> }

fn snapshot<'a>(db: &Store, items: impl Iterator<Item = &'a FeedItem>, opts: &ExportOptions, backup: bool) -> anyhow::Result<Snapshot> {
    // whole tables read once, not several queries per media: a large backup holds the store for
    // all of this, and every other part of the app waits for it
    let (mut media, mut posts) = (std::collections::HashSet::new(), std::collections::HashSet::new());
    for it in items { media.insert(it.media_id.as_str()); posts.insert(it.post_id.as_str()); }
    let mut s = Snapshot::default();
    if opts.tags {
        for (id, model) in db.all_ai_done()? { if media.contains(id.as_str()) { s.ai_models.entry(id).or_default().push(model); } }
        for id in &media { s.ai_models.entry(id.to_string()).or_default(); }
    }
    if opts.folders {
        for (id, folder) in db.all_folder_media()? { if media.contains(id.as_str()) { s.folders.entry(id).or_default().push(folder); } }
        for id in &media { s.folders.entry(id.to_string()).or_default(); }
    }
    if !opts.media_only { s.added = db.all_added()?.into_iter().collect(); }
    if backup {
        for (post, at) in db.all_recent()? { if posts.contains(post.as_str()) { s.recent.insert(post, at); } }
    }
    Ok(s)
}

/// Cold backup of the whole library: every media (also those in the recycle bin), post text,
/// tags with origin and AI provenance, analysed-by records, folders (also empty ones), rename
/// rules, when each post was added and "最近添加" marks. Not included: AI models (local by design),
/// sync identity and device pairings, import reports.
pub fn export_backup(lib: &Library, out: &Path) -> anyhow::Result<ExportReport> { export_backup_with(lib, out, None) }

/// `export_backup`, encrypted with a password when one is given (it cannot be recovered).
pub fn export_backup_with(lib: &Library, out: &Path, password: Option<&str>) -> anyhow::Result<ExportReport> {
    // a backup holds every original: none while some are only on the account's other devices
    {
        let db = lib.db();
        if db.offload_role()?.0 == crate::offload::Role::Offloading { bail!(tr!("export.backupOffloading")); }
        let away = db.originals_away_count()?;
        if away > 0 { bail!(tr!("export.backupComingBack", n = away)); }
    }
    let (live, bin, folders_all, renames, pending, snap, also_claimed) = {
        let db = lib.db();
        let live = db.export_items(&[], &[])?;
        let bin: Vec<FeedItem> = db.trash_items()?.into_iter().map(|t| t.item).collect();
        // media this device knows of but whose file has not arrived yet are not in the backup: say so
        let pending: Vec<(String, String)> = {
            let mut st = db.conn().prepare("SELECT w.media_id, w.post_id FROM want_blob w WHERE NOT EXISTS(SELECT 1 FROM trash x WHERE x.media_id=w.media_id AND x.state=2)")?;
            let v = st.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?.collect::<Result<_, _>>()?;
            v
        };
        let snap = snapshot(&db, live.iter().chain(bin.iter()), &ExportOptions::default(), true)?;
        let folders_all = db.folders()?.into_iter().map(|(n, _)| n).collect::<Vec<_>>();
        let also_claimed = db.secondary_claims()?.into_iter().map(|(media, ordinal, post)| PackClaim { added_at: snap.added.get(&post.id).copied().unwrap_or(0), media, ordinal, post }).collect::<Vec<_>>();
        (live, bin, folders_all, db.renames()?, pending, snap, also_claimed)
    };
    if live.is_empty() && bin.is_empty() { bail!(tr!("export.libraryEmpty")); }
    let mut rep = write_pack(lib, live, bin, ExportOptions::default(), Extras { kind: "backup", include: vec![], exclude: vec![], folders_all, renames, also_claimed, not_here: pending.len() }, snap, out, password)?;
    for (media_id, post_id) in pending {
        rep.skipped.push(ExportSkip { media_id, post_id, reason: tr!("export.notSyncedYet").into() });
    }
    Ok(rep)
}

#[derive(Default)]
struct Extras { kind: &'static str, include: Vec<String>, exclude: Vec<String>, folders_all: Vec<String>, renames: Vec<(String, String)>, also_claimed: Vec<PackClaim>,
    /// Media of the library left out before writing (a backup: not here yet).
    not_here: usize }

/// Streams media into a `.tlpack`, verifying each file against its id (the SHA-256 of its
/// content) on the way; a missing or damaged file is left out and listed with its reason.
#[allow(clippy::too_many_arguments)]
fn write_pack(lib: &Library, live: Vec<FeedItem>, bin: Vec<FeedItem>, opts: ExportOptions, extras: Extras, snap: Snapshot, out: &Path, password: Option<&str>) -> anyhow::Result<ExportReport> {
    // one export at a time: a second one waits for the first (like imports)
    let _one = EXPORT_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    EXPORT_CANCEL.store(false, std::sync::atomic::Ordering::SeqCst);
    *EXPORT_PROGRESS.lock().unwrap() = Some(ExportProgress { running: true, total: live.len() + bin.len(), ..Default::default() });
    // (also if writing panics: the next export is not refused as running)
    struct Done;
    impl Drop for Done { fn drop(&mut self) { set_export(|p| p.running = false); } }
    let _done = Done;
    let r = write_pack_inner(lib, live, bin, opts, extras, snap, out, password);
    if r.is_err() { let _ = fs::remove_file(out.with_extension("tlpack.partial")); }
    r
}

#[allow(clippy::too_many_arguments)]
fn write_pack_inner(lib: &Library, live: Vec<FeedItem>, bin: Vec<FeedItem>, opts: ExportOptions, extras: Extras, snap: Snapshot, out: &Path, password: Option<&str>) -> anyhow::Result<ExportReport> {
    if live.len() + bin.len() >= MAX_PACK_ENTRIES { bail!(tr!("export.tooLarge", detail = live.len() + bin.len())); }
    let mut by_post: BTreeMap<String, Vec<(FeedItem, bool)>> = BTreeMap::new();
    for it in live { by_post.entry(it.post_id.clone()).or_default().push((it, false)); }
    for it in bin { by_post.entry(it.post_id.clone()).or_default().push((it, true)); }

    let tmp = out.with_extension("tlpack.partial");
    let archive = SharedFile(std::rc::Rc::new(std::cell::RefCell::new(Output::create(&tmp, password)?)));
    let mut zw = zip::ZipWriter::new(archive.clone());
    let stored = zip::write::SimpleFileOptions::default().compression_method(zip::CompressionMethod::Stored).large_file(true);
    let mut rep = ExportReport::default();
    let mut posts = vec![];
    // a plain zip's names (cut, with characters replaced) could meet: never twice the same one
    let mut names: std::collections::HashSet<String> = std::collections::HashSet::new();
    for (_, mut group) in by_post {
        if EXPORT_CANCEL.load(std::sync::atomic::Ordering::SeqCst) { bail!(tr!("export.cancelled")); }
        group.sort_by_key(|(it, _)| it.ordinal);
        let f = &group[0].0;
        let meta = PostMeta { id: f.post_id.clone(), author_name: f.author_name.clone(), screen_name: f.screen_name.clone(),
            text: f.text.clone(), created_at: f.created_at.clone(), url: f.url.clone() };
        let mut media = vec![];
        for (index, (it, trashed)) in group.iter().enumerate() {
            set_export(|p| p.done += 1);
            let ext = Path::new(&it.path).extension().and_then(|e| e.to_str()).unwrap_or("bin");
            let mut file = if opts.media_only { plain_entry(it, index, ext) } else { format!("media/{}.{}", it.media_id, ext) };
            if opts.media_only {
                let stem = file.strip_suffix(&format!(".{ext}")).unwrap_or(&file).to_string();
                let mut n = 2;
                while !names.insert(file.to_lowercase()) { file = format!("{stem} ({n}).{ext}"); n += 1; }
            }
            // (optimize storage does not remove an original while it is being copied)
            let _lease = crate::offloader::lease(&it.media_id);
            let opened = if crate::rules::is_blob_path(it.path.as_bytes()) { File::open(lib.dir.join(&it.path)) } else { Err(std::io::Error::other("not a library file")) };
            let mut src = match opened {
                Ok(f) => f,
                Err(_) => {
                    let offloaded = { let db = lib.db(); db.residency(&it.media_id).ok().flatten() == Some(crate::offload::Residency::Offloaded) || db.is_awaited(&it.media_id).unwrap_or(false) };
                    let reason = if offloaded { tr!("export.offloaded") } else { tr!("export.notHere") };
                    rep.skipped.push(ExportSkip { media_id: it.media_id.clone(), post_id: it.post_id.clone(), reason: reason.into() });
                    continue;
                }
            };
            zw.start_file(&file, stored)?;
            let (n, sha) = { let mut tee = Tee { w: &mut zw, h: Sha256::new(), n: 0 }; io::copy(&mut src, &mut tee)?; (tee.n, hex::encode(tee.h.finalize())) };
            if sha != it.media_id {
                // cut the entry out and drop its bytes (later entries continue from here)
                zw.abort_file()?;
                archive.truncate_here()?;
                rep.skipped.push(ExportSkip { media_id: it.media_id.clone(), post_id: it.post_id.clone(), reason: tr!("export.damaged").into() });
                continue;
            }
            if !opts.media_only && crate::rules::pack_bytes_left(MAX_PACK_BYTES - rep.bytes, n, MAX_MEDIA_BYTES).is_none() {
                bail!(tr!("pack.mediaTooBig"));
            }
            rep.bytes += n;
            set_export(|p| p.bytes += n);
            rep.media += 1;
            if *trashed { rep.trashed += 1; }
            if opts.media_only { media.push(PackMedia { sha256: it.media_id.clone(), kind: it.kind.clone(), ordinal: it.ordinal, file, ai_models: vec![], tags: vec![], folders: vec![], trashed: false, album: false, favorite: false }); continue; }
            let ai_models = if opts.tags { snap.ai_models.get(&it.media_id).cloned().unwrap_or_default() } else { vec![] };
            let tags = if opts.tags { it.tags.iter().map(|t| PackTag { label: t.label.clone(), origin: t.origin, models: t.models.clone() }).collect() } else { vec![] };
            let folders = if opts.folders { snap.folders.get(&it.media_id).cloned().unwrap_or_default() } else { vec![] };
            media.push(PackMedia { sha256: it.media_id.clone(), kind: it.kind.clone(), ordinal: it.ordinal, file, ai_models, tags, folders, trashed: *trashed, album: it.album, favorite: it.favorite });
        }
        if media.is_empty() { continue; }
        let recent_at = if extras.kind == "backup" { snap.recent.get(&meta.id).copied().unwrap_or(0) } else { 0 };
        let added_at = snap.added.get(&meta.id).copied().unwrap_or(0);
        posts.push(PackPost { meta, media, recent_at, added_at });
        rep.posts += 1;
    }
    if rep.media == 0 { bail!(tr!("export.nothingDamaged", n = rep.skipped.len())); }
    if !opts.media_only {
        let manifest = Manifest { format: FORMAT.into(), version: VERSION, created_at: now(), include_tags: extras.include, exclude_tags: extras.exclude,
            kind: extras.kind.into(), added_times: true, also_claimed: extras.also_claimed, folders_all: extras.folders_all, renames: extras.renames, posts };
        let bytes = serde_json::to_vec(&manifest)?;
        if bytes.len() as u64 > MAX_MANIFEST_BYTES { bail!(tr!("export.tooLarge", detail = bytes.len())); }
        zw.start_file("manifest.json", zip::write::SimpleFileOptions::default())?;
        zw.write_all(&bytes)?;
    }
    let mut w = zw.finish()?;
    w.flush()?;
    drop(w);
    let inner = std::rc::Rc::try_unwrap(archive.0).map_err(|_| anyhow::anyhow!("archive still in use"))?.into_inner();
    inner.finish()?;
    // a backup that left something out never replaces a file already there (it may be a complete
    // backup, and the person chose this place before knowing): it is not saved, and they are told
    // (an empty file is one a save dialog made for this backup)
    let left_out = rep.skipped.len() + extras.not_here;
    if extras.kind == "backup" && left_out > 0 && fs::metadata(out).is_ok_and(|m| m.len() > 0) {
        bail!(tr!("export.backupKeptEarlier", n = left_out));
    }
    fs::rename(&tmp, out)?;
    Ok(rep)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn names_that_every_system_accepts() {
        assert_eq!(plain_name("a/b:c?.. "), "a_b_c_");
        assert_eq!(plain_name("..."), "_");
    }
}
