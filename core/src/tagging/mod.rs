//! Tagging a library with a vision model: the one queue every app uses.
//!
//! One job at a time: the media no model has analysed yet (`Scope::New`, also started by itself when
//! automatic tagging is on), chosen media, or everything. The run goes on without the app's help; the
//! app starts and stops it, shows `status`, and hands over what the core cannot read itself: a frame
//! of a video, or a picture this build has no decoder for (`Status::wants`, answered by `frame`).
//! With nobody there to ask (a server with no page open), a video's poster serves, and a video with
//! none waits for a later run.
//!
//! Tags I added or endorsed are never removed (`tags::rules::retag_plan`). A media that fails is counted
//! on this device only (`Store::ai_attempt_begin`), passed over for the rest of the run, and given up
//! after `MAX_AI_ATTEMPTS`. Several failures in a row mean the model or the device, not the
//! pictures: the run stops, and the attempts are given back (once per launch and media).
use crate::ai::error::{AiError, AiResult, Cancel, Kind};
use crate::ai::{ModelRef, TagRequest};
use crate::library::Library;
use serde::{Deserialize, Serialize};
use std::collections::{HashSet, VecDeque};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, OnceLock};
use std::time::{Duration, Instant};

mod attempts;
pub use attempts::{ai_skip, AiFailure, MediaRef, MAX_AI_ATTEMPTS};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Scope { New, Media, All }

/// What an app asks for (`tl_tagging_start`).
#[derive(Debug, Clone, Deserialize)]
pub struct Start {
    pub model: ModelRef,
    /// The model's name, for the progress.
    #[serde(default)]
    pub title: String,
    pub scope: Scope,
    /// The media of `Scope::Media`, in the order they are done.
    #[serde(default)]
    pub media: Vec<String>,
    /// Drop the model's old tags it does not propose again.
    #[serde(default)]
    pub replace_old: bool,
    /// Not asked for by a person: nothing happens after a stop, while something runs or is paused,
    /// or when nothing is left to analyse.
    #[serde(default)]
    pub auto: bool,
}

#[derive(Debug, Clone)]
struct Job { start: Start, after: String, done_before: i64 }

impl Job {
    fn whole_library(&self) -> bool { self.start.scope != Scope::Media }
    /// Rests while someone uses the computer (`Tagger::hold`): new media, with a model on this device.
    fn yields(&self) -> bool { self.start.scope == Scope::New && matches!(self.start.model, ModelRef::Local { .. }) }
    /// The same work, asked for twice.
    fn same(&self, o: &Job) -> bool {
        self.start.scope == o.start.scope && self.start.model.id() == o.start.model.id()
            && self.start.replace_old == o.start.replace_old && self.start.media == o.start.media && self.after == o.after
    }
}

/// Why a run stopped, or what it had to leave out.
#[derive(Debug, Clone, Serialize)]
pub struct Failure {
    #[serde(flatten)]
    pub ai: Option<AiError>,
    /// In the app's language.
    pub message: String,
}

impl Failure {
    fn new(e: AiError) -> Failure { Failure { message: message(&e), ai: Some(e) } }
}

/// A picture the app is asked for.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Want { pub media_id: String, pub path: String, pub kind: String }

#[derive(Debug, Clone, Default, Serialize)]
pub struct Status {
    /// Goes up with every change: `wait` returns once it is past the one given.
    pub version: u64,
    pub running: bool,
    pub paused: bool,
    /// idle, running, succeeded, partial, failed, cancelled.
    pub outcome: &'static str,
    pub scope: Option<Scope>,
    pub model: String,
    pub title: String,
    pub done: i64,
    pub total: i64,
    /// The picture being analysed.
    pub path: Option<String>,
    pub kind: Option<String>,
    pub error: Option<Failure>,
    pub wants: Option<Want>,
    /// Goes up when tags were written that the app does not show yet: at most once a second.
    pub written: u64,
}

#[derive(Default)]
struct State {
    status: Status,
    queue: VecDeque<Job>,
    current: Option<Job>,
    cancel: Cancel,
    /// The cancelled run is queued again from where it got.
    again: bool,
    /// A stop holds until a person asks for tagging again: the next change to the library must not
    /// start it.
    stopped: bool,
    /// Someone uses the computer: `Job::yields` wait.
    held: bool,
    /// Where the run is: the last media done (`Scope::All`), how many of the chosen are through.
    after: String,
    handled: usize,
    /// Media whose attempts were given back, this launch.
    given_back: HashSet<String>,
    /// Videos nobody gave a frame of, this launch: automatic runs leave them.
    unanswered: HashSet<String>,
    /// When an app last asked for the status and could give a picture.
    listening: Option<Instant>,
    /// How many media waited when none of them could be read, and when that was: with nobody there,
    /// the same ones are not all looked at again at once.
    barren: Option<(usize, Instant)>,
    /// When a run last ended for a reason of the model or the device: automatic runs rest a while.
    ailing: Option<Instant>,
    /// The app's answer to `Status::wants`: a copy of its picture, or none.
    answer: Option<Option<PathBuf>>,
}

type Ask = dyn Fn(&Arc<Library>, &TagRequest, &Cancel) -> AiResult<Vec<String>> + Send + Sync;

pub struct Tagger {
    state: Mutex<State>,
    changed: Condvar,
    ask: Box<Ask>,
    /// How long an app may take over a frame, and how long after its last question it is there.
    patience: Duration,
}

const VOCABULARY: usize = 150;
/// Failures of the model in a row that end a run, and pictures in a row nothing could read.
const MODEL_FAILURES: usize = 3;
const UNREADABLE: usize = 10;
/// How long media that could not be read are left before all are looked at again (`State::barren`).
const BARREN: Duration = Duration::from_secs(300);

/// The queue of this app.
pub fn tagger() -> &'static Arc<Tagger> {
    static T: OnceLock<Arc<Tagger>> = OnceLock::new();
    T.get_or_init(|| Arc::new(Tagger::new(Box::new(ask), Duration::from_secs(30))))
}

/// The model's tags for a picture, with the library's own prompt and vocabulary rules.
fn ask(lib: &Arc<Library>, req: &TagRequest, cancel: &Cancel) -> AiResult<Vec<String>> {
    let setting = |k: &str| lib.db().setting(k).ok().flatten();
    crate::ai::tag_until(&lib.models_dir(), setting, req, cancel).map(|t| t.tags)
}

fn message(e: &AiError) -> String {
    let label = match e.kind {
        Kind::BadUrl => tr!("ai.badUrl"),
        Kind::Http => tr!("ai.http", status = e.status.unwrap_or(0)),
        Kind::NoModel => tr!("ai.noModel"),
        Kind::Empty | Kind::InvalidResponse => tr!("ai.empty"),
        Kind::Unreadable => tr!("ai.unreadable"),
        Kind::BadTags => tr!("ai.badTags"),
        Kind::NoTags => tr!("ai.noTags"),
        Kind::NoGpu => tr!("ai.noGpu"),
        Kind::Transport | Kind::Timeout | Kind::Cancelled | Kind::Engine => tr!("ai.notDone"),
    };
    if e.detail.is_empty() || e.kind == Kind::Unreadable { label } else { format!("{label}: {}", e.detail) }
}

fn now() -> i64 { std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_secs() as i64) }

/// What can be read of a media now.
enum Source {
    /// A picture the core reads.
    Picture(String),
    /// A video: its original, which the app takes a frame of.
    Video(String),
    /// Neither the original nor a preview is here.
    None,
}

fn source(lib: &Library, m: &MediaRef) -> Source {
    match crate::previews::view_path(lib, &m.media_id) {
        // a preview is a picture, whatever the media is
        Ok(Some(v)) if v.original && m.kind == "video" => Source::Video(v.path),
        Ok(Some(v)) => Source::Picture(v.path),
        _ => Source::None,
    }
}

fn poster(lib: &Library, media_id: &str) -> Option<String> {
    let db = lib.db();
    crate::previews::stored(lib, &db, media_id, crate::previews::Kind::Poster).ok().flatten().map(|p| p.to_string_lossy().into_owned())
}

/// How one picture ended.
enum Done { Tags(Vec<String>), Failed(AiError), Cancelled, /// Nothing to read it from now.
    Passed }

/// How a run ended before its end.
struct Stop(Failure);

impl From<rusqlite::Error> for Stop { fn from(e: rusqlite::Error) -> Stop { Stop(Failure { ai: None, message: e.to_string() }) } }

impl Tagger {
    pub fn new(ask: Box<Ask>, patience: Duration) -> Tagger {
        let state = State { status: Status { outcome: "idle", ..Default::default() }, ..Default::default() };
        Tagger { state: Mutex::new(state), changed: Condvar::new(), ask, patience }
    }

    fn lock(&self) -> MutexGuard<'_, State> { self.state.lock().unwrap_or_else(|e| e.into_inner()) }

    fn change<R>(&self, f: impl FnOnce(&mut State) -> R) -> R {
        let mut s = self.lock();
        let r = f(&mut s);
        s.status.version += 1;
        drop(s);
        self.changed.notify_all();
        r
    }

    /// The status, once it is past `seen` or after `wait`. `frames`: whoever asks gives pictures when
    /// the status wants one.
    pub fn status(&self, seen: u64, wait: Duration, frames: bool) -> Status {
        let end = Instant::now() + wait;
        let mut s = self.lock();
        if frames { s.listening = Some(Instant::now()); }
        while s.status.version <= seen {
            let left = end.saturating_duration_since(Instant::now());
            if left.is_zero() { break; }
            s = self.changed.wait_timeout(s, left).unwrap_or_else(|e| e.into_inner()).0;
        }
        if frames { s.listening = Some(Instant::now()); }
        s.status.clone()
    }

    fn listening(&self, s: &State) -> bool { s.listening.is_some_and(|t| t.elapsed() < self.patience.min(Duration::from_secs(8))) }

    pub fn start(self: &Arc<Self>, lib: Arc<Library>, start: Start) -> anyhow::Result<()> {
        if start.auto {
            let idle = |s: &State| !s.stopped && !s.status.paused && s.current.is_none() && s.queue.is_empty()
                && s.ailing.is_none_or(|t| t.elapsed() > self.patience * 2);
            if !idle(&self.lock()) || !self.something_new(&lib, start.model.id())? { return Ok(()); }
            self.change(|s| if idle(s) { s.queue.push_back(Job { start, after: String::new(), done_before: 0 }) });
        } else {
            let job = Job { start, after: String::new(), done_before: 0 };
            self.change(|s| {
                s.stopped = false;
                s.ailing = None;
                s.unanswered.clear();
                if s.queue.iter().any(|j| j.same(&job)) { return; }
                let running = s.current.as_ref().is_some_and(Job::whole_library) && !s.cancel.cancelled();
                match job.start.scope {
                    Scope::New => s.queue.push_back(job),
                    // right away: a run over the library goes on after it
                    Scope::Media => { s.queue.push_front(job); if running { s.again = true; s.cancel.cancel(); } }
                    // instead of any other run over the library
                    Scope::All => {
                        s.queue.retain(|j| !j.whole_library());
                        s.queue.push_front(job);
                        if s.current.as_ref().is_some_and(Job::whole_library) { s.again = false; s.cancel.cancel(); }
                    }
                }
            });
        }
        self.pump(lib);
        Ok(())
    }

    /// Whether an automatic run would find something it can read.
    fn something_new(&self, lib: &Library, model: &str) -> anyhow::Result<bool> {
        // all of them: what cannot be read now must not hide what can
        let mut pending = lib.db().media_needing_ai_for(model, 0, -1)?;
        {
            let s = self.lock();
            if !self.listening(&s) && s.barren.is_some_and(|(n, at)| n == pending.len() && at.elapsed() < BARREN) { return Ok(false); }
        }
        // (the photos first: nearly always the first one answers)
        pending.sort_by_key(|m| m.kind == "video");
        let any = pending.iter().any(|m| self.readable(lib, m, &source(lib, m)));
        self.lock().barren = (!any).then(|| (pending.len(), Instant::now()));
        Ok(any)
    }

    /// Whether there is a picture of `m` to be had now: its own, a video's frame from an app that is
    /// there, or its poster.
    fn readable(&self, lib: &Library, m: &MediaRef, source: &Source) -> bool {
        match source {
            Source::Picture(_) => true,
            Source::Video(_) => {
                let asked = { let s = self.lock(); self.listening(&s) && !s.unanswered.contains(&m.media_id) };
                asked || poster(lib, &m.media_id).is_some()
            }
            Source::None => false,
        }
    }

    /// Ends what runs and drops what waits. `hold`: until a person asks again.
    pub fn stop(&self, hold: bool) {
        self.change(|s| {
            s.stopped |= hold;
            s.queue.clear();
            s.status.paused = false;
            s.again = false;
            s.cancel.cancel();
        });
    }

    /// Automatic tagging was switched off: a person's stop no longer holds (switched on again, it
    /// tags what is new as when it was first switched on).
    pub fn forget_stop(&self) { self.change(|s| s.stopped = false); }

    /// `stop`, back once the run is over (before the library is wiped or closed).
    pub fn stop_and_wait(&self) {
        self.stop(false);
        let mut s = self.lock();
        while s.current.is_some() { s = self.changed.wait(s).unwrap_or_else(|e| e.into_inner()); }
    }

    /// After the picture it is on; `resume` goes on from there.
    pub fn pause(&self) {
        self.change(|s| {
            if s.status.paused { return; }
            s.status.paused = true;
            if s.current.is_some() && !s.cancel.cancelled() { s.again = true; }
            s.cancel.cancel();
        });
    }

    pub fn resume(self: &Arc<Self>, lib: Arc<Library>) {
        self.change(|s| s.status.paused = false);
        self.pump(lib);
    }

    /// Someone uses the computer: new media wait for `release`, after the picture that is being looked
    /// at, and the model gives its memory back. What a person chose, and services, go on.
    pub fn hold(&self) {
        if self.lock().held { return; }
        self.change(|s| {
            s.held = true;
            if s.current.as_ref().is_some_and(Job::yields) && !s.cancel.cancelled() { s.again = true; s.cancel.cancel(); }
        });
    }

    pub fn release(self: &Arc<Self>, lib: Option<Arc<Library>>) {
        if !self.lock().held { return; }
        self.change(|s| s.held = false);
        if let Some(lib) = lib { self.pump(lib); }
    }

    /// The picture `Status::wants` asked for (none: it cannot be read). The file is the caller's again
    /// when this returns.
    pub fn frame(&self, media_id: &str, picture: Option<&Path>) {
        if self.lock().status.wants.as_ref().is_none_or(|w| w.media_id != media_id) { return; }
        let copy = picture.and_then(|p| {
            let to = std::env::temp_dir().join(format!("tl-frame-{:016x}.jpg", rand::random::<u64>()));
            std::fs::copy(p, &to).ok().map(|_| to)
        });
        let left = self.change(|s| {
            if s.status.wants.as_ref().is_none_or(|w| w.media_id != media_id) { return copy; }
            s.status.wants = None;
            s.answer = Some(copy);
            None
        });
        if let Some(p) = left { let _ = std::fs::remove_file(p); }
    }

    /// Starts the next job, unless one runs.
    fn pump(self: &Arc<Self>, lib: Arc<Library>) {
        let job = self.change(|s| {
            if s.current.is_some() || s.status.paused { return None; }
            let next = s.queue.iter().position(|j| !(s.held && j.yields()))?;
            let job = s.queue.remove(next)?;
            s.cancel = Cancel::default();
            s.again = false;
            s.after = job.after.clone();
            s.handled = 0;
            s.status = Status {
                version: s.status.version, written: s.status.written, running: true, outcome: "running",
                scope: Some(job.start.scope), model: job.start.model.id().to_string(), title: job.start.title.clone(),
                done: job.done_before, ..Default::default()
            };
            s.current = Some(job.clone());
            Some((job, s.cancel.clone()))
        });
        let Some((job, cancel)) = job else { return };
        let me = self.clone();
        let spawned = std::thread::Builder::new().name("tagging".into()).spawn(move || {
            // a panic ends this run, not the queue
            let end = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| me.run(&lib, &job, &cancel)))
                .unwrap_or_else(|_| Err(Stop(Failure { ai: None, message: tr!("ai.notDone") })));
            me.ended(job, &cancel, end.err());
            // (not at its next idle moment, 30 s on)
            if me.resting() { crate::ai::engine::unload(); }
            me.pump(lib);
        });
        if spawned.is_err() { self.change(|s| { s.current = None; s.status.running = false; s.status.outcome = "failed"; }); }
    }

    /// Whether what is left waits for `release`.
    fn resting(&self) -> bool { let s = self.lock(); s.held && !s.queue.is_empty() && s.queue.iter().all(Job::yields) }

    fn ended(&self, mut job: Job, cancel: &Cancel, stop: Option<Stop>) {
        self.change(|s| {
            let waits = cancel.cancelled() && s.again && s.held && job.yields();
            if cancel.cancelled() && s.again {
                match job.start.scope {
                    Scope::New => {}
                    Scope::All => { job.after = s.after.clone(); job.done_before = s.status.done; }
                    Scope::Media => { let n = s.handled.min(job.start.media.len()); job.start.media.drain(..n); }
                }
                // after the chosen media that pushed it aside; paused, it is the next
                let at = if s.status.paused { 0 } else { s.queue.iter().take_while(|j| !j.whole_library()).count() };
                s.queue.insert(at, job);
            }
            s.again = false;
            if let Some(Stop(f)) = stop { s.status.error = Some(f); s.ailing = Some(Instant::now()); }
            s.status.outcome = if waits { "idle" }
                else if cancel.cancelled() { "cancelled" }
                else if s.status.error.is_none() { "succeeded" }
                else if s.status.done > 0 { "partial" } else { "failed" };
            s.status.running = false;
            s.status.path = None;
            s.status.kind = None;
            s.status.wants = None;
            s.current = None;
        });
    }

    fn run(&self, lib: &Arc<Library>, job: &Job, cancel: &Cancel) -> Result<(), Stop> {
        let epoch = lib.epoch();
        let (scope, model) = (job.start.scope, job.start.model.id());
        // only the automatic scope counts attempts: a re-tag was asked for, whatever failed before
        let counted = scope == Scope::New;
        let since = now() - 1;
        let mut chosen: VecDeque<String> = job.start.media.iter().cloned().collect();
        let mut after = job.after.clone();
        let mut passed: HashSet<String> = HashSet::new();
        let (mut failed, mut unreadable): (Vec<String>, Vec<String>) = (vec![], vec![]);
        let (mut any, mut left_out) = (false, None);
        let mut vocabulary: Arc<Vec<String>> = Arc::default();
        let mut asked = 0usize;
        // the grid shows the tags as they come: at most once a second (a model on the device takes a
        // second or more a picture), and at least every 12 (a fast service)
        let (mut unshown, mut shown) = (0, Instant::now());
        let show = |n: &mut i32| if *n > 0 { *n = 0; self.change(|s| s.status.written += 1) };
        let undo = |id: &str| if counted { let _ = lib.db().ai_attempt_undo(id, model); };
        let result = (|| -> Result<(), Stop> {
            if scope == Scope::Media { let n = chosen.len() as i64; self.change(|s| s.status.total = n); }
            while !cancel.cancelled() {
                let batch: Vec<MediaRef> = match scope {
                    Scope::New => lib.db().media_needing_ai_for(model, since, 32 + passed.len() as i64)?
                        .into_iter().filter(|m| !passed.contains(&m.media_id))
                        // (more at a time behind many that were passed over: they are read again with each batch)
                        .take((passed.len() / 2).clamp(16, 512)).collect(),
                    Scope::All => lib.db().media_page(&after, 16)?,
                    Scope::Media => {
                        let Some(id) = chosen.pop_front() else { break };
                        match lib.db().media_ref(&id)? { Some(m) => vec![m], None => { self.change(|s| s.handled += 1); continue } }
                    }
                };
                let Some(last) = batch.last() else { break };
                after = last.media_id.clone();
                // media imported, synced or deleted meanwhile change what is left to do
                if scope != Scope::Media {
                    let (analysed, all, gave_up) = { let db = lib.db(); let (a, b) = db.ai_counts()?; (a, b, db.ai_failures()?.len() as i64) };
                    self.change(|s| s.status.total = if counted { s.status.done + (all - analysed - gave_up - passed.len() as i64).max(0) } else { all.max(s.status.done) });
                }
                for m in &batch {
                    if cancel.cancelled() { return Ok(()); }
                    // its original is not removed while it is read (optimize storage)
                    let _lease = crate::offloader::lease(&m.media_id);
                    let source = source(lib, m);
                    if !self.readable(lib, m, &source) {
                        passed.insert(m.media_id.clone());
                        self.through(scope, m, false);
                        continue;
                    }
                    if asked % 10 == 0 {
                        // without the tags only this model gave: it must not be fed its own words back
                        let db = lib.db();
                        let own = db.own_labels(model)?;
                        vocabulary = Arc::new(db.all_tags()?.into_iter().take(VOCABULARY).map(|t| t.label).filter(|t| !own.contains(t)).collect());
                    }
                    asked += 1;
                    let existing = lib.db().media_tags(&m.media_id)?.into_iter().filter(|(_, o)| *o != 0).map(|(t, _)| t).collect();
                    // counted before the model runs, so a crash during it counts too
                    if counted { lib.db().ai_attempt_begin(&m.media_id, model, now())?; }
                    let request = TagRequest {
                        job: String::new(), model: job.start.model.clone(), image: String::new(), existing,
                        vocabulary: vocabulary.to_vec(), post_text: m.text.clone(), prompt: None,
                    };
                    match self.one(lib, m, source, request, cancel) {
                        Done::Cancelled => { undo(&m.media_id); return Ok(()); }
                        Done::Passed => {
                            undo(&m.media_id);
                            passed.insert(m.media_id.clone());
                            self.through(scope, m, false);
                        }
                        Done::Failed(e) if matches!(e.kind, Kind::NoGpu | Kind::NoModel) => {
                            // the device, not this picture: nothing is counted against it
                            undo(&m.media_id);
                            return Err(Stop(Failure::new(e)));
                        }
                        Done::Failed(e) => {
                            let unread = e.kind == Kind::Unreadable;
                            let f = Failure::new(e);
                            if counted { lib.db().ai_attempt_failed(&m.media_id, model, &f.message)?; }
                            // a file that cannot be read says nothing of the model; all of them, before
                            // any success, says something of this device
                            let row = if unread { &mut unreadable } else { &mut failed };
                            if !unread || !any { row.push(m.media_id.clone()); }
                            if row.len() >= if unread { UNREADABLE } else { MODEL_FAILURES } {
                                // given back only once: the next run takes the same ones first, and
                                // pictures the model cannot do would hold up all behind them for good
                                let back: Vec<_> = self.change(|s| row.drain(..).filter(|id| s.given_back.insert(id.clone())).collect());
                                for id in &back { undo(id); }
                                return Err(Stop(f));
                            }
                            // a re-tag keeps no record of what failed: it says so at its end
                            if !counted { left_out = Some(f); }
                            self.through(scope, m, false);
                        }
                        Done::Tags(labels) => {
                            if let Err(e) = lib.apply_ai_tags_at(epoch, &m.media_id, model, &labels, job.start.replace_old) {
                                undo(&m.media_id);
                                // deleted while the model looked at it: only this one is over
                                if lib.epoch() == epoch && lib.db().media_ref(&m.media_id)?.is_none() {
                                    passed.insert(m.media_id.clone());
                                    self.through(scope, m, false);
                                    continue;
                                }
                                return Err(Stop(Failure { ai: None, message: format!("{e:#}") }));
                            }
                            failed.clear();
                            unreadable.clear();
                            any = true;
                            unshown += 1;
                            self.through(scope, m, true);
                            if unshown >= 12 || shown.elapsed() >= Duration::from_secs(1) { show(&mut unshown); shown = Instant::now(); }
                        }
                    }
                }
            }
            Ok(())
        })();
        show(&mut unshown);
        result?;
        match left_out { Some(f) if !cancel.cancelled() => Err(Stop(f)), _ => Ok(()) }
    }

    /// The run is past `m`.
    fn through(&self, scope: Scope, m: &MediaRef, tagged: bool) {
        self.change(|s| {
            s.handled += 1;
            if scope == Scope::All { s.after = m.media_id.clone(); }
            if tagged { s.status.done += 1; s.status.total = s.status.total.max(s.status.done); }
        });
    }

    fn one(&self, lib: &Arc<Library>, m: &MediaRef, source: Source, mut request: TagRequest, cancel: &Cancel) -> Done {
        let (path, kind) = match source { Source::Picture(p) => (p, "photo"), Source::Video(p) => (p, "video"), Source::None => return Done::Passed };
        self.change(|s| { s.status.path = Some(path.clone()); s.status.kind = Some(kind.into()); });
        let ask = |request: &TagRequest| {
            let r = std::panic::catch_unwind(std::panic::AssertUnwindSafe(||
                crate::record::begin(&lib.dir, "ai", "tag", crate::record::Keep::Failure).run(|| Ok((self.ask)(lib, request, cancel)?))));
            let r = r.unwrap_or_else(|_| Err(AiError::new(Kind::Engine).into()));
            if cancel.cancelled() { return Done::Cancelled; }
            match r {
                Ok(tags) if tags.is_empty() => Done::Failed(AiError::new(Kind::NoTags)),
                Ok(tags) => Done::Tags(tags),
                Err(e) => match e.downcast::<AiError>() {
                    Ok(e) if e.kind == Kind::Cancelled => Done::Cancelled,
                    Ok(e) => Done::Failed(e),
                    Err(e) => Done::Failed(AiError::detail(Kind::Engine, format!("{e:#}"))),
                },
            }
        };
        if kind == "photo" {
            request.image = path.clone();
            match ask(&request) {
                // no decoder for it here (HEIF without libheif): the app may have one
                Done::Failed(e) if e.kind == Kind::Unreadable => match self.picture(m, &path, kind, cancel) {
                    Some(Some(p)) => { request.image = p.0.to_string_lossy().into_owned(); ask(&request) }
                    _ if cancel.cancelled() => Done::Cancelled,
                    _ => Done::Failed(e),
                },
                d => d,
            }
        } else {
            match self.picture(m, &path, kind, cancel) {
                Some(Some(p)) => { request.image = p.0.to_string_lossy().into_owned(); ask(&request) }
                _ if cancel.cancelled() => Done::Cancelled,
                Some(None) => Done::Failed(AiError::new(Kind::Unreadable)),
                None => match poster(lib, &m.media_id) { Some(p) => { request.image = p; ask(&request) } None => Done::Passed },
            }
        }
    }

    /// The app's picture of a media: `Some(None)` when it could not read it either, `None` when nobody
    /// answers.
    fn picture(&self, m: &MediaRef, path: &str, kind: &str, cancel: &Cancel) -> Option<Option<Temporary>> {
        {
            let s = self.lock();
            if !self.listening(&s) || s.unanswered.contains(&m.media_id) { return None; }
        }
        self.change(|s| { s.answer = None; s.status.wants = Some(Want { media_id: m.media_id.clone(), path: path.into(), kind: kind.into() }); });
        let end = Instant::now() + self.patience;
        let mut s = self.lock();
        loop {
            if let Some(a) = s.answer.take() { return Some(a.map(Temporary)); }
            let left = end.saturating_duration_since(Instant::now());
            if cancel.cancelled() || left.is_zero() || !self.listening(&s) {
                if !cancel.cancelled() { s.unanswered.insert(m.media_id.clone()); }
                s.status.wants = None;
                return None;
            }
            s = self.changed.wait_timeout(s, left.min(Duration::from_millis(500))).unwrap_or_else(|e| e.into_inner()).0;
        }
    }
}

/// A picture of the app's, removed after use.
struct Temporary(PathBuf);
impl Drop for Temporary { fn drop(&mut self) { let _ = std::fs::remove_file(&self.0); } }
