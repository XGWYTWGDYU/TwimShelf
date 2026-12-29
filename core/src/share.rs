//! A link shared to the app: the post is downloaded into a library of its own (a staging folder),
//! never the real one, so the share page can show it and ask where it goes. Nothing reaches the
//! real library until the person says so: `pack` makes a `.tlpack` of it for `import::import_pack_into`.
//! Closing the page is deleting the folder. It works without the app's library being open (a share
//! extension has none) and beside a running one (the Flutter apps show this page themselves).
//!
//! What the person said yes to waits in the app's inbox: a folder per share, with the files, the
//! downloaded post (`post.tlpack`) and the choice (`_share.json`). `take_in` brings one of them into
//! the library; watching the inbox and saying what came in is the app's.
use crate::export::{self, ExportOptions};
use crate::download::{self, Route};
use crate::library::{FeedItem, FeedRequest, Library};
use serde::{Deserialize, Serialize};
use crate::import::ImportReport;
use std::path::Path;
use std::sync::Arc;

#[derive(Debug, Serialize)]
pub struct Staged {
    /// Everything that came down, each post's media in order.
    pub items: Vec<FeedItem>,
    /// Links that did not, with why: (link, reason).
    pub failed: Vec<(String, String)>,
}

fn items(lib: &Library) -> anyhow::Result<Vec<FeedItem>> {
    let all: FeedRequest = serde_json::from_value(serde_json::json!({ "scope": "both" }))?;
    lib.feed(&all)
}

/// Downloads `urls` into the staging folder `dir`. Blocks until they are done: call it off the main
/// thread.
pub fn stage(dir: &Path, urls: &[String], route: Route) -> anyhow::Result<Staged> {
    stage_with_cookies(dir, urls, route, None)
}

pub fn stage_with_cookies(dir: &Path, urls: &[String], route: Route, cookie_lib: Option<&Library>) -> anyhow::Result<Staged> {
    let lib = Library::open(dir)?;
    let failed = urls
        .iter()
        .filter_map(|u| download::stage_link_with_cookies(&lib, cookie_lib, u, route).err().map(|e| (u.clone(), format!("{e:#}"))))
        .collect();
    Ok(Staged { items: items(&lib)?, failed })
}

/// What `dir` holds, as a `.tlpack` at `out`.
pub fn pack(dir: &Path, out: &Path) -> anyhow::Result<()> {
    let lib = Library::open(dir)?;
    let ids: Vec<String> = items(&lib)?.into_iter().map(|i| i.media_id).collect();
    export::export_media(&lib, &ids, ExportOptions::default(), out)?;
    Ok(())
}

/// `_share.json`: what was chosen on the share page.
#[derive(Debug, Default, Serialize, Deserialize)]
#[serde(default)]
struct Choice {
    /// Everything of the share goes into this folder ("": none).
    folder: String,
    /// Links the page could not download: for the download queue.
    links: Vec<String>,
    /// Dropped on a window: only loose, not 从相册导入 (`album` says it outright).
    dropped: bool,
    album: Option<bool>,
}

/// What came in of a share.
#[derive(Debug, Default, Serialize)]
pub struct Taken {
    /// One for the downloaded post, one for the files.
    pub reports: Vec<ImportReport>,
    /// Why the rest did not come in: it stays in the inbox with its choice, to be tried again (what
    /// is already in the library counts as a duplicate then).
    pub failed: Option<String>,
}

/// Imports the share in the inbox folder `dir` and removes the folder. Problem files are kept with
/// the import's record in the library.
pub fn take_in(lib: &Arc<Library>, dir: &Path) -> Taken {
    let mut taken = Taken::default();
    let file = dir.join("_share.json");
    let mut choice = std::fs::read(&file).ok().and_then(|b| serde_json::from_slice::<Choice>(&b).ok()).unwrap_or_default();
    let had_choice = file.exists();
    if let Err(e) = take(lib, dir, &mut choice, &mut taken.reports) {
        taken.failed = Some(format!("{e:#}"));
        // the folder chosen is still known when it is tried again
        if had_choice && dir.is_dir() {
            if let Ok(b) = serde_json::to_vec(&choice) { let _ = std::fs::write(&file, b); }
        }
    }
    taken
}

fn take(lib: &Arc<Library>, dir: &Path, choice: &mut Choice, reports: &mut Vec<ImportReport>) -> anyhow::Result<()> {
    // the page writes plain files only: a link could lead anywhere
    refuse_links(dir)?;
    let folder = Some(choice.folder.trim().to_string()).filter(|f| !f.is_empty());
    // (it is there already: fine; a real problem shows when the import uses it)
    if let Some(f) = &folder { let _ = lib.db().create_folder(f); }
    let pack = dir.join("post.tlpack");
    if pack.exists() {
        let rep = crate::import::import_pack_into(lib, &pack, folder.as_deref())?;
        if let Some(why) = rep.incomplete { anyhow::bail!(why); }
        std::fs::remove_file(&pack)?;
        reports.push(rep);
    }
    if !choice.links.is_empty() {
        download::start(lib.clone(), serde_json::from_value(serde_json::json!({ "urls": choice.links, "revive": true, "folder": folder }))?)?;
        choice.links.clear();
    }
    match std::fs::remove_file(dir.join("_share.json")) {
        Err(e) if e.kind() != std::io::ErrorKind::NotFound => return Err(e.into()),
        _ => {}
    }
    if std::fs::read_dir(dir)?.next().is_none() { return Ok(std::fs::remove_dir(dir)?); }
    let rep = crate::import::import_loose_dir_kept(lib, dir, folder.as_deref(), true, choice.album.unwrap_or(!choice.dropped))?;
    let why = rep.incomplete.clone();
    reports.push(rep);
    // never offered again as if it were new
    if dir.exists() { anyhow::bail!(why.unwrap_or_else(|| "the share is still in the inbox".into())); }
    Ok(())
}

fn refuse_links(dir: &Path) -> anyhow::Result<()> {
    for e in std::fs::read_dir(dir)? {
        let e = e?;
        let t = e.file_type()?;
        anyhow::ensure!(!t.is_symlink(), "a share holds a symbolic link");
        if t.is_dir() { refuse_links(&e.path())?; }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn png(shade: u8) -> Vec<u8> {
        let mut out = std::io::Cursor::new(vec![]);
        image::RgbImage::from_pixel(8, 8, image::Rgb([shade, 0, 0])).write_to(&mut out, image::ImageFormat::Png).unwrap();
        out.into_inner()
    }

    #[test]
    fn a_share_comes_in_with_its_choice_and_leaves_the_inbox() {
        let root = temp("take");
        let lib = Arc::new(Library::open(root.join("lib")).unwrap());
        let share = root.join("Inbox/one");
        std::fs::create_dir_all(&share).unwrap();
        std::fs::write(share.join("a.png"), png(1)).unwrap();
        std::fs::write(share.join("_share.json"), r#"{"version":1,"folder":"旅行","links":[],"dropped":true}"#).unwrap();
        let taken = take_in(&lib, &share);
        assert_eq!(taken.failed, None);
        assert_eq!(taken.reports.len(), 1);
        assert!(!share.exists());
        let got = items(&lib).unwrap();
        assert_eq!(got.len(), 1);
        assert_eq!(lib.db().folders().unwrap().iter().find(|f| f.0 == "旅行").map(|f| f.1), Some(1));
        assert!(!got[0].album, "dropped files are not 从相册导入");
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn a_share_that_fails_stays_with_its_choice() {
        let root = temp("stay");
        let lib = Arc::new(Library::open(root.join("lib")).unwrap());
        let share = root.join("Inbox/two");
        std::fs::create_dir_all(&share).unwrap();
        std::fs::write(share.join("post.tlpack"), "not a pack").unwrap();
        std::fs::write(share.join("_share.json"), r#"{"folder":"旅行"}"#).unwrap();
        assert!(take_in(&lib, &share).failed.is_some());
        let kept: Choice = serde_json::from_slice(&std::fs::read(share.join("_share.json")).unwrap()).unwrap();
        assert_eq!(kept.folder, "旅行");
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn a_symbolic_link_brings_nothing_in() {
        let root = temp("link");
        let lib = Arc::new(Library::open(root.join("lib")).unwrap());
        let share = root.join("Inbox/three");
        std::fs::create_dir_all(&share).unwrap();
        std::fs::write(root.join("outside.png"), png(2)).unwrap();
        std::os::unix::fs::symlink(root.join("outside.png"), share.join("a.png")).unwrap();
        assert!(take_in(&lib, &share).failed.is_some());
        assert!(items(&lib).unwrap().is_empty() && root.join("outside.png").exists());
        std::fs::remove_dir_all(&root).unwrap();
    }

    fn temp(name: &str) -> std::path::PathBuf {
        let d = std::env::temp_dir().join(format!("tl-share-{name}-{}", rand::random::<u64>()));
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn a_bad_link_is_reported_and_nothing_is_staged() {
        let dir = temp("bad");
        let s = stage(&dir, &["not a link".to_string()], Route::Fx).unwrap();
        assert!(s.items.is_empty());
        assert_eq!(s.failed.len(), 1);
        assert_eq!(s.failed[0].0, "not a link");
        assert!(pack(&dir, &dir.join("x.tlpack")).is_err(), "an empty stage makes no pack");
        std::fs::remove_dir_all(&dir).unwrap();
    }

    /// The real network: `cargo test --lib share -- --ignored`
    #[test]
    #[ignore]
    fn staged_post_reaches_the_library_only_through_its_pack() {
        let (stage_dir, lib_dir) = (temp("stage"), temp("lib"));
        // any public post with a photo or a video
        let url = std::env::var("TL_TEST_PUBLIC_POST_URL").expect("TL_TEST_PUBLIC_POST_URL");
        let s = stage(&stage_dir, &[url], Route::Fx).unwrap();
        assert!(s.failed.is_empty(), "{:?}", s.failed);
        assert!(!s.items.is_empty());
        assert!(std::path::Path::new(&s.items[0].path).exists());

        let real = Library::open(&lib_dir).unwrap();
        assert!(items(&real).unwrap().is_empty(), "staging leaves the real library alone");
        let pack_file = stage_dir.join("post.tlpack");
        pack(&stage_dir, &pack_file).unwrap();
        crate::import::import_pack_into(&real, &pack_file, Some("分享测试")).unwrap();
        assert_eq!(items(&real).unwrap().len(), s.items.len());
        assert_eq!(real.db().folders().unwrap().iter().find(|f| f.0 == "分享测试").map(|f| f.1), Some(s.items.len() as _));
        std::fs::remove_dir_all(&stage_dir).unwrap();
        std::fs::remove_dir_all(&lib_dir).unwrap();
    }
}
