//! The links waiting to be downloaded and the options they go with, in one file of the library
//! (`downloads.queue.json`): an app writes a link here before it tells whoever sent it that it has
//! it, and hands it to the download queue (`super::start`) when the download goes. So nothing is
//! lost when the app closes in between, and links added while downloads are paused wait. Never a
//! cookie. The file is read each time: it is small, and there is nothing to keep in step.
use super::{link, DownloadRequest, DownloadStatus, Route};
use crate::library::Library;
use anyhow::{anyhow, bail, Context};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

const FILE: &str = "downloads.queue.json";

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Options {
    #[serde(default, deserialize_with = "route")] pub route: Route,
    #[serde(default = "three")] pub concurrency: usize,
    #[serde(default = "half_second")] pub interval_ms: u64,
    /// Where the posts go when a link does not say it; none: no folder.
    #[serde(default)] pub folder: Option<String>,
}
fn three() -> usize { 3 }
fn half_second() -> u64 { 500 }
/// A route this version does not know: the usual one.
fn route<'de, D: serde::Deserializer<'de>>(d: D) -> Result<Route, D::Error> {
    let v = serde_json::Value::deserialize(d)?;
    Ok(serde_json::from_value(v).unwrap_or_default())
}
impl Default for Options { fn default() -> Self { Options { route: Route::Auto, concurrency: three(), interval_ms: half_second(), folder: None } } }
impl Options {
    fn within_limits(mut self) -> Self {
        self.concurrency = self.concurrency.clamp(1, 16);
        self.interval_ms = self.interval_ms.min(600_000);
        self.folder = self.folder.filter(|f| !f.is_empty());
        self
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
enum Mode { #[default] Active, Paused, Cancelled }

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Link {
    /// As `link::canonical_post` gives it.
    pub url: String,
    /// What brought it: a bookmarks file, `share:<id>`, or nothing (pasted).
    #[serde(default)] pub source: Option<String>,
    /// Asked for by itself: media deleted before come back.
    pub revive: bool,
    /// Where the share page said it goes; none: the options' folder.
    #[serde(default)] pub folder: Option<String>,
    pub mark_recent: bool,
}
impl Link {
    fn post(&self) -> &str { self.url.rsplit('/').next().unwrap_or("") }
    /// One request takes the links that are asked for alike.
    fn alike(&self, o: &Link) -> bool { self.revive == o.revive && self.mark_recent == o.mark_recent && self.folder == o.folder }
}

#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Saved {
    #[serde(default = "one")] version: u32,
    #[serde(flatten)] options: Options,
    #[serde(default)] mode: Mode,
    #[serde(default)] queue: Vec<Link>,
    /// The shares whose links came in: one told again (it was not acknowledged in time) adds nothing.
    #[serde(default)] accepted_shares: Vec<String>,
}
fn one() -> u32 { 1 }

impl Saved {
    fn parse(json: &str) -> anyhow::Result<Saved> {
        let s: Saved = serde_json::from_str(json)?;
        if s.version != 1 { bail!("version {}", s.version); }
        let mut posts = std::collections::HashSet::new();
        for l in &s.queue {
            if link::canonical_post(&l.url).as_deref() != Some(&l.url) { bail!("not a post's link"); }
            if !posts.insert(l.post().to_string()) { bail!("a post twice"); }
        }
        Ok(Saved { options: s.options.within_limits(), ..s })
    }

    /// Adds links; one of a post already waiting keeps its place, its first address and folder, and
    /// what either asked for.
    fn add(&mut self, links: Vec<Link>) {
        for new in links {
            match self.queue.iter_mut().find(|l| l.post() == new.post()) {
                None => self.queue.push(new),
                Some(l) => {
                    l.revive |= new.revive;
                    l.mark_recent |= new.mark_recent;
                    if l.source.is_none() { l.source = new.source; }
                    if l.folder.is_none() { l.folder = new.folder; }
                }
            }
        }
        // links after a cancel are a new start; paused stays paused
        if self.mode == Mode::Cancelled { self.mode = Mode::Active; }
    }

    fn request(&self, batch: &[Link]) -> DownloadRequest {
        let (o, first) = (&self.options, batch.first());
        DownloadRequest {
            urls: batch.iter().map(|l| l.url.clone()).collect(), route: o.route, concurrency: o.concurrency, interval_ms: o.interval_ms,
            folder: first.and_then(|l| l.folder.clone()).or_else(|| o.folder.clone()),
            revive: first.is_some_and(|l| l.revive), mark_recent: first.is_some_and(|l| l.mark_recent),
        }
    }
}

/// What the download page shows.
#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct View {
    #[serde(flatten)] pub options: Options,
    pub queue: Vec<Link>,
    /// idle, queued, running, pausing, paused, cancelling, cancelled, failed.
    pub phase: &'static str,
    /// Links and options this version could not read: the file, kept under this name.
    pub damaged: Option<String>,
    pub status: DownloadStatus,
}

fn phase(s: &Saved, job: &DownloadStatus) -> &'static str {
    match (job.running, s.mode) {
        (true, Mode::Paused) => "pausing",
        (true, Mode::Cancelled) => "cancelling",
        (true, Mode::Active) => "running",
        (false, Mode::Paused) => "paused",
        _ if job.paused > 0 => "paused",
        _ if !s.queue.is_empty() => "queued",
        (false, Mode::Cancelled) => "cancelled",
        _ if job.outcome == "failed" => "failed",
        _ => "idle",
    }
}

/// One change at a time; with it, the libraries whose file was set aside and where to.
static ONE: Mutex<BTreeMap<PathBuf, String>> = Mutex::new(BTreeMap::new());

fn read(dir: &Path, damaged: &mut BTreeMap<PathBuf, String>) -> anyhow::Result<Saved> {
    let file = dir.join(FILE);
    // (a file that cannot be read now is not a damaged one: nothing is set aside)
    let text = match std::fs::read(&file) {
        Ok(b) => String::from_utf8(b).unwrap_or_default(),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Saved { version: 1, ..Default::default() }),
        Err(e) => return Err(e).context(FILE),
    };
    Saved::parse(&text).or_else(|_| {
        let kept = dir.join(format!("{FILE}.damaged-{}", crate::store::now_ms()));
        std::fs::rename(&file, &kept)?;
        damaged.insert(dir.to_path_buf(), kept.to_string_lossy().into_owned());
        Ok(Saved { version: 1, ..Default::default() })
    })
}

fn write(dir: &Path, s: &Saved) -> anyhow::Result<()> {
    use std::io::Write;
    let tmp = dir.join(format!("{FILE}.{:016x}.partial", rand::random::<u64>()));
    let done = (|| {
        let mut f = std::fs::OpenOptions::new().write(true).create_new(true).open(&tmp)?;
        f.write_all(&serde_json::to_vec(s)?)?;
        f.sync_all()?;
        std::fs::rename(&tmp, dir.join(FILE))?;
        Ok(())
    })();
    if done.is_err() { let _ = std::fs::remove_file(&tmp); }
    done
}

/// The download itself, as the outbox needs it (the tests stand in for it).
trait Job {
    fn start(&self, req: DownloadRequest) -> anyhow::Result<()>;
    fn resume(&self, req: DownloadRequest) -> anyhow::Result<()>;
    fn stop(&self, pause: bool) -> anyhow::Result<()>;
    fn status(&self) -> anyhow::Result<DownloadStatus>;
}
struct Queue<'a>(&'a Arc<Library>);
impl Job for Queue<'_> {
    fn start(&self, req: DownloadRequest) -> anyhow::Result<()> { super::start(self.0.clone(), req).map(|_| ()) }
    fn resume(&self, req: DownloadRequest) -> anyhow::Result<()> { super::resume(self.0.clone(), req).map(|_| ()) }
    fn stop(&self, pause: bool) -> anyhow::Result<()> { super::stop(self.0, pause).map(|_| ()) }
    fn status(&self) -> anyhow::Result<DownloadStatus> { super::status_now(self.0) }
}

/// What a person or an app asks for.
#[derive(Debug, Clone, Deserialize)]
#[serde(tag = "do", rename_all = "camelCase")]
pub enum Ask {
    /// The options, all of them.
    Options { options: Options },
    /// Texts with post links in them (each must have one), pasted or shared. `share`: the id of a
    /// share, whose links are taken once. `recent`: the links of a bookmarks file an app read
    /// itself (as `Bookmarks`: posts deleted before stay deleted, new ones are 最近添加).
    Add { links: Vec<String>, #[serde(default)] folder: Option<String>, #[serde(default)] share: Option<String>, #[serde(default)] recent: bool },
    /// The links of a bookmarks file: posts deleted before stay deleted, new ones are 最近添加.
    Bookmarks { path: String },
    /// Downloads what waits, and what an earlier run left.
    Start,
    /// After a launch: `Start`, unless downloads were paused (also with links waiting since).
    Continue,
    Pause,
    /// Goes on with what was paused, then with what waits.
    Resume,
    /// Stops; what waits here is dropped.
    Cancel,
    /// Stops for now without saying so in the file: the library is about to move.
    Hold,
    /// 清除所有数据: nothing waits, no share is remembered.
    Discard,
}

/// A refusal the apps say in their own words.
pub const UNRECOGNIZED: &str = "downloads.unrecognized";
pub const RESUME_FIRST: &str = "downloads.resumeFirst";

pub fn view(lib: &Arc<Library>) -> anyhow::Result<View> {
    let mut damaged = ONE.lock().unwrap_or_else(|e| e.into_inner());
    let s = read(&lib.dir, &mut damaged)?;
    shown(&lib.dir, s, &Queue(lib), &damaged)
}

/// The options alone (the server gives them to the browser extension's receiver).
pub fn options(dir: &Path) -> Options { read(dir, &mut ONE.lock().unwrap_or_else(|e| e.into_inner())).map(|s| s.options).unwrap_or_default() }

pub fn ask(lib: &Arc<Library>, what: Ask) -> anyhow::Result<View> {
    let mut damaged = ONE.lock().unwrap_or_else(|e| e.into_inner());
    act(&lib.dir, what, &Queue(lib), &mut damaged)
}

fn shown(dir: &Path, s: Saved, job: &dyn Job, damaged: &BTreeMap<PathBuf, String>) -> anyhow::Result<View> {
    let status = job.status()?;
    Ok(View { phase: phase(&s, &status), options: s.options, queue: s.queue, damaged: damaged.get(dir).cloned(), status })
}

/// Hands the links to the download queue, those asked for alike together. One leaves the file only
/// after the queue has it: a failure in between downloads it twice at worst (the second is skipped).
fn hand_over(dir: &Path, s: &mut Saved, job: &dyn Job) -> anyhow::Result<()> {
    while let Some(first) = s.queue.first().cloned() {
        let n = s.queue.iter().take_while(|l| l.alike(&first)).count();
        job.start(s.request(&s.queue[..n]))?;
        let mut left = s.clone();
        left.queue.drain(..n);
        write(dir, &left)?;
        *s = left;
    }
    Ok(())
}

fn act(dir: &Path, what: Ask, job: &dyn Job, damaged: &mut BTreeMap<PathBuf, String>) -> anyhow::Result<View> {
    let mut s = read(dir, damaged)?;
    let found = |texts: &[String], folder: Option<String>, source: Option<String>, revive: bool| -> anyhow::Result<Vec<Link>> {
        let mut all = vec![];
        for t in texts {
            let urls = link::in_text(t);
            if urls.is_empty() { bail!(UNRECOGNIZED); }
            all.extend(urls.into_iter().map(|url| Link { url, source: source.clone(), revive, folder: folder.clone(), mark_recent: !revive }));
        }
        Ok(all)
    };
    match what {
        Ask::Options { options } => { s.options = options.within_limits(); write(dir, &s)?; }
        Ask::Add { links, folder, share, recent } => {
            if share.as_ref().is_some_and(|id| s.accepted_shares.contains(id)) { return shown(dir, s, job, damaged); }
            s.add(found(&links, folder, share.as_ref().map(|id| format!("share:{id}")), !recent)?);
            let shared = share.is_some();
            s.accepted_shares.extend(share);
            write(dir, &s)?;
            // (a share waits for the person, or for the next start: it may come while the app opens)
            if !shared && s.mode == Mode::Active && job.status()?.running { hand_over(dir, &mut s, job)?; }
        }
        Ask::Bookmarks { path } => {
            let urls = link::parse_urls(&std::fs::read_to_string(&path)?)?;
            s.add(found(&urls, None, Some(path), false)?);
            write(dir, &s)?;
            if s.mode == Mode::Active && job.status()?.running { hand_over(dir, &mut s, job)?; }
        }
        Ask::Start | Ask::Continue => {
            if (s.queue.is_empty() || matches!(what, Ask::Continue)) && (s.mode == Mode::Paused || job.status()?.paused > 0) { return Err(anyhow!(RESUME_FIRST)); }
            s.mode = Mode::Active;
            write(dir, &s)?;
            if s.queue.is_empty() { job.start(s.request(&[]))?; } else { hand_over(dir, &mut s, job)?; }
        }
        Ask::Resume => {
            s.mode = Mode::Active;
            write(dir, &s)?;
            job.resume(s.request(&[]))?;
            hand_over(dir, &mut s, job)?;
        }
        // (the file first: a crash in between must not start them again on the next launch)
        Ask::Pause => { s.mode = Mode::Paused; write(dir, &s)?; job.stop(true)?; }
        Ask::Cancel => { s.queue.clear(); s.mode = Mode::Cancelled; write(dir, &s)?; job.stop(false)?; }
        Ask::Hold => job.stop(true)?,
        Ask::Discard => { s.queue.clear(); s.accepted_shares.clear(); s.mode = Mode::Active; write(dir, &s)?; job.stop(false)?; }
    }
    shown(dir, s, job, damaged)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::{Cell, RefCell};

    #[derive(Default)]
    struct Fake { starts: RefCell<Vec<DownloadRequest>>, resumes: Cell<usize>, stops: RefCell<Vec<bool>>, now: RefCell<DownloadStatus>, refuse: Cell<bool>, then: RefCell<Option<Box<dyn Fn()>>> }
    impl Job for Fake {
        fn start(&self, r: DownloadRequest) -> anyhow::Result<()> {
            if self.refuse.get() { bail!("refused"); }
            *self.now.borrow_mut() = DownloadStatus { running: true, outcome: "running".into(), total: r.urls.len(), ..Default::default() };
            self.starts.borrow_mut().push(r);
            if let Some(f) = &*self.then.borrow() { f(); }
            Ok(())
        }
        fn resume(&self, _: DownloadRequest) -> anyhow::Result<()> {
            self.resumes.set(self.resumes.get() + 1);
            *self.now.borrow_mut() = DownloadStatus { running: true, outcome: "running".into(), total: 1, ..Default::default() };
            Ok(())
        }
        fn stop(&self, pause: bool) -> anyhow::Result<()> {
            self.stops.borrow_mut().push(pause);
            *self.now.borrow_mut() = DownloadStatus { outcome: if pause { "paused" } else { "cancelled" }.into(), paused: pause as usize, ..Default::default() };
            Ok(())
        }
        fn status(&self) -> anyhow::Result<DownloadStatus> { Ok(self.now.borrow().clone()) }
    }
    struct Box_ { dir: PathBuf, job: Fake, damaged: RefCell<BTreeMap<PathBuf, String>> }
    impl Box_ {
        fn new() -> Self {
            let dir = std::env::temp_dir().join(format!("tl-outbox-{:016x}", rand::random::<u64>()));
            std::fs::create_dir_all(&dir).unwrap();
            Box_ { dir, job: Fake::default(), damaged: Default::default() }
        }
        fn ask(&self, a: Ask) -> anyhow::Result<View> { act(&self.dir, a, &self.job, &mut self.damaged.borrow_mut()) }
        fn add(&self, links: &[&str]) -> anyhow::Result<View> { self.ask(Ask::Add { links: links.iter().map(|l| l.to_string()).collect(), folder: None, share: None, recent: false }) }
        fn share(&self, id: &str, link: &str) -> anyhow::Result<View> { self.ask(Ask::Add { links: vec![link.into()], folder: Some("f".into()), share: Some(id.into()), recent: false }) }
        fn saved(&self) -> Saved { read(&self.dir, &mut BTreeMap::new()).unwrap() }
        fn urls(&self) -> Vec<String> { self.saved().queue.into_iter().map(|l| l.url).collect() }
    }
    impl Drop for Box_ { fn drop(&mut self) { let _ = std::fs::remove_dir_all(&self.dir); } }
    const A: &str = "https://x.com/s/status/1";
    const B: &str = "https://x.com/s/status/2";

    #[test]
    fn links_are_kept_once_per_post_and_go_with_the_options() {
        let b = Box_::new();
        assert_eq!(b.add(&["https://X.COM/s/status/1?s=20", "https://fxtwitter.com/other/status/1", "Text https://x.com/s/status/2"]).unwrap().phase, "queued");
        assert_eq!(b.urls(), [A, B]);
        b.ask(Ask::Options { options: Options { route: Route::Fx, concurrency: 50, interval_ms: 1200, folder: Some("g".into()) } }).unwrap();
        assert!(b.job.starts.borrow().is_empty(), "nothing goes by itself");
        let v = b.ask(Ask::Start).unwrap();
        assert_eq!((v.phase, v.queue.len()), ("running", 0));
        let s = b.job.starts.borrow();
        assert_eq!((s.len(), s[0].route, s[0].concurrency, s[0].interval_ms, s[0].folder.as_deref(), s[0].revive, s[0].mark_recent), (1, Route::Fx, 16, 1200, Some("g"), true, false));
    }

    #[test]
    fn one_bad_link_keeps_them_all_out() {
        let b = Box_::new();
        assert_eq!(b.add(&[A, "https://evil.org/a"]).unwrap_err().to_string(), UNRECOGNIZED);
        assert!(!b.dir.join(FILE).exists());
    }

    #[test]
    fn a_link_leaves_the_file_only_when_the_queue_has_it() {
        let b = Box_::new();
        b.add(&[A]).unwrap();
        b.job.refuse.set(true);
        assert!(b.ask(Ask::Start).is_err());
        assert_eq!(b.urls(), [A]);
        b.job.refuse.set(false);
        // the file cannot be written once the queue has the link: it stays, to be skipped later
        let (dir, aside) = (b.dir.clone(), b.dir.with_extension("aside"));
        let to = aside.clone();
        *b.job.then.borrow_mut() = Some(Box::new(move || std::fs::rename(&dir, &to).unwrap()));
        assert!(b.ask(Ask::Start).is_err());
        std::fs::rename(&aside, &b.dir).unwrap();
        *b.job.then.borrow_mut() = None;
        assert_eq!((b.urls(), b.job.starts.borrow().len()), (vec![A.to_string()], 1));
        b.ask(Ask::Start).unwrap();
        assert!(b.urls().is_empty());
    }

    #[test]
    fn bookmarks_go_apart_from_pasted_links() {
        let b = Box_::new();
        let file = b.dir.join("bookmarks.json");
        std::fs::write(&file, r#"[{"id":"2","screen_name":"s"}]"#).unwrap();
        b.add(&[A]).unwrap();
        b.ask(Ask::Bookmarks { path: file.to_string_lossy().into() }).unwrap();
        b.ask(Ask::Start).unwrap();
        let s = b.job.starts.borrow();
        assert_eq!(s.iter().map(|r| (r.revive, r.mark_recent)).collect::<Vec<_>>(), [(true, false), (false, true)]);
    }

    #[test]
    fn links_an_app_read_from_bookmarks_go_as_bookmarks_do() {
        let b = Box_::new();
        b.add(&[A]).unwrap();
        b.ask(Ask::Add { links: vec![B.into()], folder: None, share: None, recent: true }).unwrap();
        b.ask(Ask::Start).unwrap();
        let s = b.job.starts.borrow();
        assert_eq!(s.iter().map(|r| (r.urls.clone(), r.revive, r.mark_recent)).collect::<Vec<_>>(),
            [(vec![A.to_string()], true, false), (vec![B.to_string()], false, true)]);
    }

    #[test]
    fn a_launch_does_not_go_on_with_what_was_paused() {
        let b = Box_::new();
        b.ask(Ask::Pause).unwrap();
        b.share("s", A).unwrap();
        assert_eq!(b.ask(Ask::Continue).unwrap_err().to_string(), RESUME_FIRST, "links that came while paused wait on");
        assert!(b.job.starts.borrow().is_empty() && b.urls() == [A]);
        b.ask(Ask::Resume).unwrap();
        assert_eq!(b.job.starts.borrow().len(), 1);
        // nothing paused: a launch goes on
        let b = Box_::new();
        b.share("s", A).unwrap();
        b.ask(Ask::Continue).unwrap();
        assert_eq!(b.job.starts.borrow().len(), 1);
    }

    #[test]
    fn a_share_counts_once_even_after_its_links_have_gone() {
        let b = Box_::new();
        b.share("1", A).unwrap();
        assert_eq!(b.saved().queue[0].source.as_deref(), Some("share:1"));
        b.ask(Ask::Start).unwrap();
        assert_eq!(b.job.starts.borrow()[0].folder.as_deref(), Some("f"));
        b.share("1", A).unwrap();
        assert!(b.urls().is_empty());
        b.share("2", B).unwrap();
        assert_eq!(b.urls(), [B], "a share waits, even beside a running download");
        b.ask(Ask::Discard).unwrap();
        assert_eq!(b.saved(), Saved { version: 1, ..Default::default() });
    }

    #[test]
    fn pause_resume_and_cancel() {
        let b = Box_::new();
        b.add(&[A]).unwrap();
        b.ask(Ask::Start).unwrap();
        b.add(&[B]).unwrap();
        assert!(b.urls().is_empty(), "joins the running download");
        assert_eq!(b.ask(Ask::Pause).unwrap().phase, "paused");
        assert_eq!(b.ask(Ask::Start).unwrap_err().to_string(), RESUME_FIRST);
        assert_eq!(b.add(&[B]).unwrap().phase, "paused");
        assert_eq!(b.urls(), [B]);
        assert_eq!(b.ask(Ask::Resume).unwrap().phase, "running");
        assert_eq!((b.job.resumes.get(), b.urls().len()), (1, 0));
        assert_eq!(b.ask(Ask::Cancel).unwrap().phase, "cancelled");
        assert_eq!(b.add(&[A]).unwrap().phase, "queued");
        b.ask(Ask::Hold).unwrap();
        assert_eq!((b.saved().mode, b.job.stops.borrow().as_slice()), (Mode::Active, &[true, false, true][..]));
    }

    #[test]
    fn new_links_go_while_older_ones_stay_paused() {
        let b = Box_::new();
        b.add(&[A]).unwrap();
        b.ask(Ask::Start).unwrap();
        b.ask(Ask::Pause).unwrap();
        b.add(&[B]).unwrap();
        b.ask(Ask::Start).unwrap();
        assert_eq!((b.job.resumes.get(), b.job.starts.borrow()[1].urls.as_slice()), (0, &[B.to_string()][..]));
    }

    #[test]
    fn a_file_of_the_earlier_apps_is_read_and_a_damaged_one_kept() {
        let b = Box_::new();
        let file = b.dir.join(FILE);
        std::fs::write(&file, format!(r#"{{"version":1,"route":"cookie","mode":"paused","concurrency":5,"intervalMs":0,"folder":null,"queue":[{{"url":"{A}","source":null,"revive":true,"folder":"f","markRecent":false}}],"acceptedShares":["x"]}}"#)).unwrap();
        let s = b.saved();
        assert_eq!((s.options, s.mode, s.queue.len(), s.accepted_shares.len()), (Options { route: Route::Cookie, concurrency: 5, interval_ms: 0, folder: None }, Mode::Paused, 1, 1));
        // what the web page wrote: the options alone
        std::fs::write(&file, r#"{"route":"fx","concurrency":2}"#).unwrap();
        assert_eq!(b.saved().options, Options { route: Route::Fx, concurrency: 2, ..Default::default() });
        for bad in ["not json", r#"{"version":2}"#, r#"{"version":1,"queue":[{"url":"https://evil.org/","revive":true,"markRecent":false}]}"#, r#"{"version":1,"mode":"other"}"#] {
            std::fs::write(&file, bad).unwrap();
            let v = b.add(&[A]).unwrap();
            assert_eq!(std::fs::read_to_string(v.damaged.unwrap()).unwrap(), bad);
            assert_eq!(b.urls(), [A]);
        }
    }
}
