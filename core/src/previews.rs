//! Durable previews (优化存储, plan task B3): what stays of a media on a device that removed its
//! original. A photo keeps a display preview (`DISPLAY_SIDE` on its long edge), enough to view it
//! full screen and to tag it with AI; a video keeps a poster, which the front ends make (the core
//! decodes no video) and hand over with `store_poster`. Thumbnails of any size are then made from
//! the preview (`thumbs::thumbnail`).
//!
//! Unlike the thumbnail cache, previews live in the library folder (`previews/ab/<id>.<kind>.jpg`)
//! and are flushed to disk before they are recorded: an original is removed only once its previews
//! are complete (`previews_complete`, S6), so they must survive a power loss. They are local only,
//! removed with the media's file when it is permanently deleted, and by a wipe.
use crate::library::Library;
use crate::store::Store;
use image::{imageops, ImageEncoder, RgbImage};
use std::fs::{self, OpenOptions};
use std::io::{BufWriter, Write};
use std::path::{Path, PathBuf};

/// The long edge of a photo's display preview and of a video's poster, in pixels.
pub const DISPLAY_SIDE: u32 = 1280;
/// The folder of the previews inside the library.
pub const DIR: &str = "previews";

/// The kinds of stored preview.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind { Display, Poster }
impl Kind {
    pub fn name(self) -> &'static str { match self { Kind::Display => "display", Kind::Poster => "poster" } }
    fn parse(s: &str) -> Option<Kind> { match s { "display" => Some(Kind::Display), "poster" => Some(Kind::Poster), _ => None } }
    /// The preview a media of this kind ("photo" or "video") needs.
    pub fn for_media(media_kind: &str) -> Kind { if media_kind == "video" { Kind::Poster } else { Kind::Display } }
}

/// Where a preview is kept, relative to the library; `None` for an id that is not a file id.
pub fn preview_rel(media_id: &str, kind: Kind) -> Option<String> {
    crate::rules::valid_blob_id(media_id.as_bytes()).then(|| format!("{DIR}/{}/{}.{}.jpg", &media_id[..2], media_id, kind.name()))
}

/// The recorded preview of a media, if its file is there (only the path the id and kind give is
/// ever used, whatever a row says).
pub fn stored(lib: &Library, db: &Store, media_id: &str, kind: Kind) -> rusqlite::Result<Option<PathBuf>> {
    let rel = preview_rel(media_id, kind);
    Ok(db.previews(media_id)?.into_iter()
        .find(|(k, _, p)| Kind::parse(k) == Some(kind) && Some(p) == rel.as_ref())
        .map(|(_, _, p)| lib.dir.join(p))
        .filter(|p| fs::metadata(p).map_or(false, |m| m.is_file() && m.len() > 0)))
}

/// Whether a media has all a device needs once its original is gone (S6): its preview (display
/// for a photo, poster for a video) on disk and its displayed size known.
pub fn previews_complete(lib: &Library, db: &Store, media_id: &str) -> rusqlite::Result<bool> {
    let Some((_, _, kind, _)) = db.media_row(media_id)? else { return Ok(false) };
    let sized = db.conn().prepare_cached("SELECT 1 FROM media_size WHERE media_id=?1 AND w>0 AND h>0")?.exists([media_id])?;
    Ok(sized && stored(lib, db, media_id, Kind::for_media(&kind))?.is_some())
}

/// What to show for a media: its original when it is here, else its stored preview.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize)]
pub struct ViewPath { pub path: String, pub original: bool }

pub fn view_path(lib: &Library, media_id: &str) -> anyhow::Result<Option<ViewPath>> {
    let db = lib.db();
    let Some((_, _, kind, rel)) = db.media_row(media_id)? else { return Ok(None) };
    let original = lib.dir.join(&rel);
    if crate::rules::is_blob_path(rel.as_bytes()) && original.is_file() {
        return Ok(Some(ViewPath { path: original.to_string_lossy().into_owned(), original: true }));
    }
    Ok(stored(lib, &db, media_id, Kind::for_media(&kind))?.map(|p| ViewPath { path: p.to_string_lossy().into_owned(), original: false }))
}

/// Makes the display preview of a photo from its original, and records its size if missing.
/// Returns false when there was nothing to do (a video, or a preview already there).
pub fn make_photo_preview(lib: &Library, media_id: &str) -> anyhow::Result<bool> {
    let rel = {
        let db = lib.db();
        let Some((_, _, kind, rel)) = db.media_row(media_id)? else { anyhow::bail!(crate::thumbs::ThumbError::NotFound) };
        if kind == "video" || stored(lib, &db, media_id, Kind::Display)?.is_some() { return Ok(false); }
        rel
    };
    let original = lib.dir.join(&rel);
    // decoded outside the store's lock
    let picture = crate::thumbs::upright(&original)?;
    let size = crate::media_size::read(&original, false);
    save(lib, media_id, Kind::Display, picture)?;
    let db = lib.db();
    if let Some((w, h)) = size { fill_size(&db, media_id, w, h)?; }
    Ok(true)
}

/// Stores the picture a front end made of a media (a picture file it wrote anywhere): a video's
/// poster, or the display preview of a photo the core cannot decode (HEIC/AVIF where the core is
/// built without libheif, as in the Apple apps). Also the media's size from its original if missing.
pub fn store_poster(lib: &Library, media_id: &str, picture: &Path) -> anyhow::Result<()> {
    let (rel, kind) = {
        let db = lib.db();
        let Some((_, _, kind, rel)) = db.media_row(media_id)? else { anyhow::bail!(crate::thumbs::ThumbError::NotFound) };
        (rel, Kind::for_media(&kind))
    };
    let poster = crate::thumbs::upright(picture)?;
    let size = crate::media_size::read(&lib.dir.join(rel), kind == Kind::Poster);
    save(lib, media_id, kind, poster)?;
    if let Some((w, h)) = size { fill_size(&lib.db(), media_id, w, h)?; }
    Ok(())
}

/// The largest preview taken from another device (one of `DISPLAY_SIDE` at this quality is well
/// below it).
pub const MAX_BYTES: u64 = 4 << 20;

/// What another device needs to show a media without its original.
pub struct Shared {
    pub jpeg: Vec<u8>,
    /// The displayed size of the original.
    pub w: u32,
    pub h: u32,
    /// The bytes of the original (0: not known here).
    pub bytes: u64,
}

/// The preview of a media for another device: the one kept here, or for a photo one made from its
/// original (and not kept: a device with every original needs none). `None` when there is none to
/// give: a video without a poster, a photo the core cannot decode, a media deleted or not here.
pub fn share(lib: &Library, media_id: &str) -> anyhow::Result<Option<Shared>> {
    let (kind, rel, kept, size, noted) = {
        let db = lib.db();
        if db.trash_reg(media_id)?.state == crate::rules::PURGED { return Ok(None); }
        let Some((_, _, kind, rel)) = db.media_row(media_id)? else { return Ok(None) };
        if db.bad_reason(media_id)?.as_deref() == Some("hash") { return Ok(None); }
        let kind = Kind::for_media(&kind);
        use rusqlite::OptionalExtension;
        let size: Option<(u32, u32)> = db.conn().query_row("SELECT w, h FROM media_size WHERE media_id=?1 AND w>0 AND h>0", [media_id], |r| Ok((r.get(0)?, r.get(1)?))).optional()?;
        let noted: Option<i64> = db.conn().query_row("SELECT bytes FROM offload WHERE media_id=?1", [media_id], |r| r.get(0)).optional()?;
        let noted = noted.map(|n| n.max(0) as u64).or(db.original_bytes(media_id)?);
        (kind, rel, stored(lib, &db, media_id, kind)?, size, noted)
    };
    // (read and decoded outside the store's lock)
    let original = lib.dir.join(&rel);
    let bytes = fs::metadata(&original).map(|m| m.len()).ok().or(noted).unwrap_or(0);
    let Some((w, h)) = size.or_else(|| crate::media_size::read(&original, kind == Kind::Poster)) else { return Ok(None) };
    let jpeg = match kept {
        Some(p) => fs::read(p)?,
        None if kind == Kind::Display && original.is_file() => {
            let Ok(picture) = crate::thumbs::upright(&original) else { return Ok(None) };
            let mut out = Vec::new();
            encode(&scaled(picture)?, &mut out)?;
            out
        }
        None => return Ok(None),
    };
    Ok((jpeg.len() as u64 <= MAX_BYTES && !jpeg.is_empty()).then_some(Shared { jpeg, w, h, bytes }))
}

/// Keeps a preview another device sent (`picture`: the file as received) and shows the media by
/// it. The picture cannot be checked against the media's id, so it is only ever a preview: it is
/// decoded within the usual limits and written anew, and once the original is here its own preview
/// takes its place (`remake`). Nothing is kept of a media deleted meanwhile, unknown here, or after
/// a wipe (`epoch`). Returns whether it was kept.
pub fn store_from_peer(lib: &Library, epoch: u64, media_id: &str, picture: &Path, w: u32, h: u32, bytes: u64) -> anyhow::Result<bool> {
    const MAX_SIDE: u32 = 1 << 17;
    if w == 0 || h == 0 || w > MAX_SIDE || h > MAX_SIDE { return Ok(false); }
    let wanted = |db: &Store| -> rusqlite::Result<Option<Kind>> {
        if db.residency(media_id)? != Some(crate::offload::Residency::Wanted) { return Ok(None); }
        Ok(db.wanted_is_photo(media_id)?.map(|photo| if photo { Kind::Display } else { Kind::Poster }))
    };
    let Some(kind) = wanted(&*lib.db_at(epoch)?)? else { return Ok(false) };
    let Ok(picture) = crate::thumbs::upright(picture) else { return Ok(false) };
    let rel = preview_rel(media_id, kind).ok_or(crate::thumbs::ThumbError::InvalidId)?;
    let picture = scaled(picture)?;
    let side = picture.width().max(picture.height());
    write_durably(&picture, &lib.dir.join(&rel))?;
    let kept = (|| -> anyhow::Result<bool> {
        let db = lib.db_at(epoch)?;
        // (it may have arrived meanwhile: its preview is then as good as any)
        if db.trash_reg(media_id)?.state == crate::rules::PURGED { return Ok(false); }
        Ok(db.atomic(|| {
            if !db.show_awaited(media_id, bytes)? { return Ok(false); }
            db.set_preview(media_id, kind.name(), side, &rel)?;
            fill_size(&db, media_id, w, h)?;
            if bytes > 0 && db.is_awaited(media_id)? { db.note_original_bytes(media_id, bytes)?; }
            Ok(true)
        })?)
    })();
    if !matches!(kept, Ok(true)) {
        // nothing refers to the file (unless a preview was recorded meanwhile)
        let db = lib.db();
        if stored(lib, &db, media_id, kind)?.is_none() { let _ = fs::remove_file(lib.dir.join(&rel)); }
    }
    kept
}

/// Makes the display preview of a photo from its original again, in place of one another device
/// sent. One the core cannot decode keeps what it has.
pub fn remake(lib: &Library, media_id: &str) -> anyhow::Result<()> {
    let rel = match lib.db().media_row(media_id)? { Some((_, _, kind, rel)) if kind != "video" => rel, _ => return Ok(()) };
    let original = lib.dir.join(rel);
    let picture = crate::thumbs::upright(&original)?;
    save(lib, media_id, Kind::Display, picture)?;
    if let Some((w, h)) = crate::media_size::read(&original, false) { lib.db().set_media_sizes(&[(media_id, w, h)])?; }
    crate::thumbs::forget(lib, media_id);
    Ok(())
}

fn fill_size(db: &Store, media_id: &str, w: u32, h: u32) -> rusqlite::Result<()> {
    let known = db.conn().prepare_cached("SELECT 1 FROM media_size WHERE media_id=?1 AND w>0 AND h>0")?.exists([media_id])?;
    if !known { db.set_media_sizes(&[(media_id, w, h)])?; }
    Ok(())
}

/// At most `DISPLAY_SIDE` on its long edge.
fn scaled(mut picture: RgbImage) -> anyhow::Result<RgbImage> {
    let long = picture.width().max(picture.height());
    if long == 0 { anyhow::bail!(crate::thumbs::ThumbError::NotDecodable); }
    if long > DISPLAY_SIDE {
        let scaled = |edge: u32| ((u64::from(edge) * u64::from(DISPLAY_SIDE) + u64::from(long) / 2) / u64::from(long)).max(1) as u32;
        picture = imageops::thumbnail(&picture, scaled(picture.width()), scaled(picture.height()));
    }
    Ok(picture)
}

/// Scales, writes durably, then records it.
fn save(lib: &Library, media_id: &str, kind: Kind, picture: RgbImage) -> anyhow::Result<()> {
    let rel = preview_rel(media_id, kind).ok_or(crate::thumbs::ThumbError::InvalidId)?;
    let picture = scaled(picture)?;
    let side = picture.width().max(picture.height());
    write_durably(&picture, &lib.dir.join(&rel))?;
    let db = lib.db();
    // the media may have been deleted meanwhile: its preview is then removed with it
    db.set_preview(media_id, kind.name(), side, &rel)?;
    Ok(())
}

fn encode(image: &RgbImage, out: impl Write) -> anyhow::Result<()> {
    let mut encoder = image::codecs::jpeg::JpegEncoder::new_with_quality(out, 85);
    encoder.set_icc_profile(moxcms::ColorProfile::new_srgb().encode()?)?;
    encoder.encode_image(image)?;
    Ok(())
}

fn write_durably(image: &RgbImage, path: &Path) -> anyhow::Result<()> {
    let dir = path.parent().ok_or(crate::thumbs::ThumbError::InvalidId)?;
    fs::create_dir_all(dir)?;
    let tmp = dir.join(format!(".preview-{}-{:032x}.tmp", std::process::id(), rand::random::<u128>()));
    struct Temp(PathBuf);
    impl Drop for Temp { fn drop(&mut self) { let _ = fs::remove_file(&self.0); } }
    let file = OpenOptions::new().write(true).create_new(true).open(&tmp)?;
    let tmp = Temp(tmp);
    let mut writer = BufWriter::new(file);
    encode(image, &mut writer)?;
    writer.flush()?;
    writer.into_inner().map_err(|e| e.into_error())?.sync_all()?;
    fs::rename(&tmp.0, path)?;
    #[cfg(unix)]
    fs::File::open(dir)?.sync_all()?;
    Ok(())
}

/// Removes the previews of a media (files first, then the records); only files at the paths its
/// id gives are touched. Called under the caller's store lock.
pub fn remove(lib: &Library, db: &Store, media_id: &str) -> anyhow::Result<()> {
    for kind in [Kind::Display, Kind::Poster] {
        let Some(rel) = preview_rel(media_id, kind) else { continue };
        match fs::remove_file(lib.dir.join(rel)) {
            Ok(()) => {}
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(e.into()),
        }
    }
    db.forget_previews(media_id)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::{MediaKind, PostMeta};

    struct Dir(PathBuf);
    impl Drop for Dir { fn drop(&mut self) { let _ = fs::remove_dir_all(&self.0); } }
    fn library() -> (Dir, Library) {
        let d = std::env::temp_dir().join(format!("tl-previews-{:016x}", rand::random::<u64>()));
        fs::create_dir_all(&d).unwrap();
        let lib = Library::open(&d).unwrap();
        (Dir(d), lib)
    }
    fn jpeg(w: u32, h: u32) -> Vec<u8> {
        let img = RgbImage::from_fn(w, h, |x, y| image::Rgb([(x % 256) as u8, (y % 256) as u8, 128]));
        let mut out = std::io::Cursor::new(Vec::new());
        image::codecs::jpeg::JpegEncoder::new_with_quality(&mut out, 90).encode_image(&img).unwrap();
        out.into_inner()
    }
    fn add(lib: &Library, bytes: &[u8], ext: &str, kind: MediaKind, ordinal: i64) -> String {
        let (id, rel) = lib.put_blob(bytes, ext).unwrap();
        let db = lib.db();
        db.upsert_post(&PostMeta { id: "p".into(), ..Default::default() }).unwrap();
        db.add_media(&id, "p", ordinal, &kind, &rel, false).unwrap();
        id
    }

    #[test]
    fn photo_preview_is_durable_scaled_and_complete() {
        let (_d, lib) = library();
        let id = add(&lib, &jpeg(3000, 1500), "jpg", MediaKind::Photo, 0);
        assert!(!previews_complete(&lib, &lib.db(), &id).unwrap());
        assert!(make_photo_preview(&lib, &id).unwrap());
        assert!(!make_photo_preview(&lib, &id).unwrap(), "made once");
        let path = stored(&lib, &lib.db(), &id, Kind::Display).unwrap().unwrap();
        assert_eq!(path, lib.dir.join(preview_rel(&id, Kind::Display).unwrap()));
        assert_eq!(image::image_dimensions(&path).unwrap(), (DISPLAY_SIDE, DISPLAY_SIDE / 2));
        assert_eq!(lib.db().media_sizes().unwrap().get(&id), Some(&(3000, 1500)));
        assert!(previews_complete(&lib, &lib.db(), &id).unwrap());
        // a small photo is not enlarged
        let small = add(&lib, &jpeg(400, 300), "jpg", MediaKind::Photo, 1);
        make_photo_preview(&lib, &small).unwrap();
        assert_eq!(image::image_dimensions(stored(&lib, &lib.db(), &small, Kind::Display).unwrap().unwrap()).unwrap(), (400, 300));
        // a preview whose file is gone does not count
        fs::remove_file(&path).unwrap();
        assert!(!previews_complete(&lib, &lib.db(), &id).unwrap());
        assert!(make_photo_preview(&lib, &id).unwrap(), "made again");
    }

    #[test]
    fn videos_need_a_poster_from_the_front_end() {
        let (_d, lib) = library();
        let id = add(&lib, b"\0\0\0\x18ftypmp42not really a movie", "mp4", MediaKind::Video, 0);
        assert!(!make_photo_preview(&lib, &id).unwrap(), "the core makes no video preview");
        let poster = lib.dir.join("poster-from-app.jpg");
        fs::write(&poster, jpeg(1920, 1080)).unwrap();
        store_poster(&lib, &id, &poster).unwrap();
        let p = stored(&lib, &lib.db(), &id, Kind::Poster).unwrap().unwrap();
        assert_eq!(image::image_dimensions(&p).unwrap(), (DISPLAY_SIDE, 720));
        // no size could be read from this fake movie: not complete
        assert!(!previews_complete(&lib, &lib.db(), &id).unwrap());
        lib.db().set_media_sizes(&[(&id, 1920, 1080)]).unwrap();
        assert!(previews_complete(&lib, &lib.db(), &id).unwrap());
        // a photo's picture from the front end (one the core cannot decode) is its display preview
        let photo = add(&lib, b"\0\0\0\x18ftypheicnot really a picture", "heic", MediaKind::Photo, 1);
        assert!(make_photo_preview(&lib, &photo).is_err(), "not decodable here");
        store_poster(&lib, &photo, &poster).unwrap();
        assert!(stored(&lib, &lib.db(), &photo, Kind::Display).unwrap().is_some());
        assert!(stored(&lib, &lib.db(), &photo, Kind::Poster).unwrap().is_none());
    }

    #[test]
    fn rows_pointing_elsewhere_are_ignored_and_removal_is_confined() {
        let (_d, lib) = library();
        let id = add(&lib, &jpeg(50, 50), "jpg", MediaKind::Photo, 0);
        let outside = lib.dir.join("keep.jpg");
        fs::write(&outside, jpeg(5, 5)).unwrap();
        lib.db().set_preview(&id, "display", 50, "keep.jpg").unwrap();
        assert!(stored(&lib, &lib.db(), &id, Kind::Display).unwrap().is_none(), "only the path the id gives");
        make_photo_preview(&lib, &id).unwrap();
        let db = lib.db();
        remove(&lib, &db, &id).unwrap();
        assert!(outside.exists(), "nothing outside previews/ is removed");
        assert!(!lib.dir.join(preview_rel(&id, Kind::Display).unwrap()).exists());
        assert!(db.previews(&id).unwrap().is_empty());
        assert_eq!(preview_rel("../x", Kind::Display), None);
    }

    #[test]
    fn thumbnails_of_offloaded_media_come_from_their_previews() {
        use crate::offload::Residency;
        use crate::thumbs::{thumbnail, ThumbError, ThumbResult};
        let (_d, lib) = library();
        let cache = lib.dir.join("cache");
        let photo = add(&lib, &jpeg(2000, 1000), "jpg", MediaKind::Photo, 0);
        let video = add(&lib, b"\0\0\0\x18ftypmp42not really a movie", "mp4", MediaKind::Video, 1);
        let bare = add(&lib, &jpeg(30, 30), "jpg", MediaKind::Photo, 2);
        make_photo_preview(&lib, &photo).unwrap();
        let poster = lib.dir.join("poster.jpg");
        fs::write(&poster, jpeg(640, 360)).unwrap();
        store_poster(&lib, &video, &poster).unwrap();
        // marked with the original still there: the original is used, a video stays a video
        for id in [&photo, &video, &bare] { lib.db().set_residency(id, Residency::Marked, 1).unwrap(); }
        assert_eq!(thumbnail(&lib, &video, 128, &cache).unwrap(), ThumbResult::Video { video: true });
        // originals gone
        for id in [&photo, &video, &bare] {
            let rel = lib.db().media_row(id).unwrap().unwrap().3;
            fs::remove_file(lib.dir.join(rel)).unwrap();
            lib.db().set_residency(id, Residency::Offloaded, 2).unwrap();
        }
        for id in [&photo, &video] {
            let ThumbResult::Image { path } = thumbnail(&lib, id, 128, &cache).unwrap() else { panic!("{id}: a picture") };
            assert_eq!(image::image_dimensions(&path).unwrap(), (128, 128));
        }
        let e = thumbnail(&lib, &bare, 128, &cache).unwrap_err();
        assert_eq!(e.downcast_ref::<ThumbError>(), Some(&ThumbError::NoPreview));
    }

    #[test]
    fn a_permanent_deletion_removes_the_previews() {
        let (_d, lib) = library();
        let id = add(&lib, &jpeg(100, 100), "jpg", MediaKind::Photo, 0);
        make_photo_preview(&lib, &id).unwrap();
        let p = stored(&lib, &lib.db(), &id, Kind::Display).unwrap().unwrap();
        {
            let db = lib.db();
            db.trash_action(&id, crate::rules::TrashAction::Trash).unwrap();
            db.trash_action(&id, crate::rules::TrashAction::Purge).unwrap();
        }
        lib.settle().unwrap();
        assert!(!p.exists());
        assert!(lib.db().previews(&id).unwrap().is_empty());
    }

    #[test]
    fn a_wipe_removes_the_previews() {
        let (_d, lib) = library();
        let id = add(&lib, &jpeg(100, 100), "jpg", MediaKind::Photo, 0);
        make_photo_preview(&lib, &id).unwrap();
        lib.wipe(false).unwrap();
        assert!(!lib.dir.join(DIR).exists());
    }
}
