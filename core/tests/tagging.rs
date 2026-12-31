//! The tagging queue every app uses, on real libraries, with a stand-in for the model.
use std::collections::HashMap;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::time::Duration;
use tl_core::ai::error::{AiError, AiResult, Cancel, Kind};
use tl_core::ai::TagRequest;
use tl_core::library::Library;
use tl_core::model::{MediaKind, Origin, PostMeta};
use tl_core::tagging::{Start, Status, Tagger};

fn id(n: usize) -> String { format!("{n:064}") }

struct Bench { lib: Arc<Library>, dir: std::path::PathBuf }
impl Drop for Bench { fn drop(&mut self) { let _ = std::fs::remove_dir_all(&self.dir); } }

/// A library of photos, then videos.
fn bench(photos: usize, videos: usize) -> Bench {
    let dir = std::env::temp_dir().join(format!("tl-tagging-{:016x}", rand::random::<u64>()));
    let lib = Arc::new(Library::open(&dir).unwrap());
    {
        let db = lib.db();
        db.upsert_post(&PostMeta { id: "p".into(), text: Some("synthetic post".into()), ..Default::default() }).unwrap();
        for n in 0..photos + videos {
            let (kind, ext) = if n < photos { (MediaKind::Photo, "jpg") } else { (MediaKind::Video, "mp4") };
            let rel = format!("blobs/{}/{}.{ext}", &id(n)[..2], id(n));
            let path = dir.join(&rel);
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(path, n.to_string()).unwrap();
            db.add_media(&id(n), "p", n as i64, &kind, &rel, false).unwrap();
        }
    }
    Bench { lib, dir }
}

impl Bench {
    fn tags(&self, n: usize) -> Vec<String> {
        self.lib.db().media_tags(&id(n)).unwrap().into_iter().filter(|(_, o)| *o != 0).map(|(t, _)| t).collect()
    }
    fn tagged(&self) -> Vec<usize> { (0..64).filter(|n| !self.tags(*n).is_empty()).collect() }
    fn attempts(&self) -> HashMap<String, i64> {
        let db = self.lib.db();
        let mut st = db.conn().prepare("SELECT media_id, attempts FROM ai_fail").unwrap();
        let v = st.query_map([], |r| Ok((r.get(0)?, r.get(1)?))).unwrap().collect::<Result<_, _>>().unwrap();
        v
    }
}

/// Which picture it was: the test files hold their number.
fn number(r: &TagRequest) -> usize { std::fs::read_to_string(&r.image).unwrap().parse().unwrap() }

fn tagger(ask: impl Fn(&TagRequest, &Cancel) -> AiResult<Vec<String>> + Send + Sync + 'static) -> Arc<Tagger> {
    Arc::new(Tagger::new(Box::new(move |_, r, c| ask(r, c)), Duration::from_millis(400)))
}

fn start(scope: &str, media: &[usize], more: serde_json::Value) -> Start {
    let mut v = serde_json::json!({ "model": { "kind": "local", "id": "m" }, "title": "M", "scope": scope, "media": media.iter().map(|n| id(*n)).collect::<Vec<_>>() });
    v.as_object_mut().unwrap().extend(more.as_object().cloned().unwrap_or_default());
    serde_json::from_value(v).unwrap()
}
fn plain() -> serde_json::Value { serde_json::json!({}) }

fn settled(t: &Tagger) -> Status {
    let mut s = t.status(0, Duration::ZERO, false);
    for _ in 0..400 {
        if !s.running { std::thread::sleep(Duration::from_millis(15)); s = t.status(0, Duration::ZERO, false); if !s.running { return s; } }
        s = t.status(s.version, Duration::from_millis(100), false);
    }
    panic!("still running: {s:?}");
}

/// Holds the model at one picture until told to go on (or the run is called off).
#[derive(Clone, Default)]
struct Gate(Arc<(Mutex<(bool, bool)>, Condvar)>);
impl Gate {
    fn hold(&self, cancel: Option<&Cancel>) {
        let mut g = self.0 .0.lock().unwrap();
        g.0 = true;
        self.0 .1.notify_all();
        while !g.1 && !cancel.is_some_and(|c| c.cancelled()) { g = self.0 .1.wait_timeout(g, Duration::from_millis(5)).unwrap().0; }
    }
    fn entered(&self) { let mut g = self.0 .0.lock().unwrap(); while !g.0 { g = self.0 .1.wait(g).unwrap(); } }
    fn open(&self) { self.0 .0.lock().unwrap().1 = true; self.0 .1.notify_all(); }
}

#[test]
fn an_automatic_run_tags_what_is_new_once_and_in_order() {
    let b = bench(12, 0);
    b.lib.apply_ai_tags(&id(0), "other", &["旧".into()], false).unwrap();
    b.lib.db().tag_media(&id(1), "mine", Origin::USER).unwrap();
    let seen = Arc::new(Mutex::new(vec![]));
    let s = seen.clone();
    let t = tagger(move |r, _| { s.lock().unwrap().push((number(r), r.existing.clone(), r.post_text.clone())); Ok(vec!["cat".into()]) });
    t.start(b.lib.clone(), start("new", &[], serde_json::json!({ "auto": true }))).unwrap();
    let st = settled(&t);
    assert_eq!((st.outcome, st.done, st.total, st.written > 0), ("succeeded", 11, 11, true), "{st:?}");
    let seen = seen.lock().unwrap();
    assert_eq!(seen.iter().map(|x| x.0).collect::<Vec<_>>(), (1..12).collect::<Vec<_>>());
    assert_eq!((seen[0].1.clone(), seen[0].2.as_deref()), (vec!["mine".to_string()], Some("synthetic post")));
    assert!(b.attempts().is_empty());
    // nothing left: no run at all
    let v = t.status(0, Duration::ZERO, false).version;
    t.start(b.lib.clone(), start("new", &[], serde_json::json!({ "auto": true }))).unwrap();
    assert_eq!(t.status(0, Duration::ZERO, false).version, v);
}

#[test]
fn a_model_is_not_fed_its_own_words_as_the_librarys() {
    let b = bench(3, 0);
    b.lib.apply_ai_tags(&id(0), "m", &["潔".into()], false).unwrap();
    b.lib.db().tag_media(&id(0), "mine", Origin::USER).unwrap();
    let t = tagger(|r, _| { assert_eq!(r.vocabulary, ["mine"]); Ok(vec!["cat".into()]) });
    t.start(b.lib.clone(), start("media", &[1], plain())).unwrap();
    assert_eq!(settled(&t).outcome, "succeeded");
}

#[test]
fn three_failures_of_the_model_end_a_run_and_count_only_the_second_time() {
    let b = bench(5, 0);
    let t = tagger(|_, _| Err(AiError { kind: Kind::Http, status: Some(503), detail: String::new() }));
    t.start(b.lib.clone(), start("new", &[], plain())).unwrap();
    let st = settled(&t);
    assert_eq!((st.outcome, st.done), ("failed", 0));
    assert!(st.error.unwrap().message.contains("503"));
    assert!(b.attempts().is_empty(), "given back");
    // automatic runs rest after that; a person's request does not
    t.start(b.lib.clone(), start("new", &[], serde_json::json!({ "auto": true }))).unwrap();
    assert!(!t.status(0, Duration::ZERO, false).running);
    t.start(b.lib.clone(), start("new", &[], plain())).unwrap();
    settled(&t);
    assert_eq!(b.attempts(), (0..3).map(|n| (id(n), 1)).collect());
}

#[test]
fn a_healthy_picture_behind_three_the_model_refuses_is_reached() {
    let b = bench(4, 0);
    let t = tagger(|r, _| if number(r) < 3 { Err(AiError::new(Kind::BadTags)) } else { Ok(vec!["cat".into()]) });
    for _ in 0..6 { t.start(b.lib.clone(), start("new", &[], plain())).unwrap(); settled(&t); }
    assert_eq!(b.tagged(), [3]);
}

#[test]
fn files_that_cannot_be_read_do_not_stop_a_run_unless_nothing_can() {
    let b = bench(5, 0);
    let t = tagger(|r, _| if number(r) < 4 { Err(AiError::new(Kind::Unreadable)) } else { Ok(vec!["cat".into()]) });
    t.start(b.lib.clone(), start("new", &[], plain())).unwrap();
    let st = settled(&t);
    assert_eq!((b.tagged(), st.outcome, b.attempts().len()), (vec![4], "succeeded", 4));
    // all of them, one after the other: this device, not the files
    let b = bench(15, 0);
    let t = tagger(|_, _| Err(AiError::new(Kind::Unreadable)));
    t.start(b.lib.clone(), start("new", &[], plain())).unwrap();
    assert_eq!((settled(&t).outcome, b.attempts().len()), ("failed", 0));
}

#[test]
fn a_success_ends_a_row_of_failures() {
    let b = bench(6, 0);
    let t = tagger(|r, _| if number(r) % 3 != 2 { Err(AiError::new(Kind::Empty)) } else { Ok(vec!["ok".into()]) });
    t.start(b.lib.clone(), start("new", &[], plain())).unwrap();
    assert_eq!((settled(&t).outcome, b.tagged()), ("succeeded", vec![2, 5]));
}

#[test]
fn no_gpu_or_no_model_is_not_the_pictures_fault() {
    let b = bench(2, 0);
    let t = tagger(|_, _| Err(AiError::new(Kind::NoGpu)));
    t.start(b.lib.clone(), start("new", &[], plain())).unwrap();
    let st = settled(&t);
    assert_eq!((st.outcome, st.error.unwrap().ai.unwrap().kind), ("failed", Kind::NoGpu));
    assert!(b.attempts().is_empty());
}

#[test]
fn chosen_media_go_in_their_order_and_mine_stay() {
    let b = bench(3, 0);
    b.lib.apply_ai_tags(&id(0), "m", &["old".into()], false).unwrap();
    b.lib.db().tag_media(&id(0), "mine", Origin::USER).unwrap();
    let order = Arc::new(Mutex::new(vec![]));
    let o = order.clone();
    let t = tagger(move |r, _| { o.lock().unwrap().push(number(r)); Ok(vec!["new".into()]) });
    t.start(b.lib.clone(), start("media", &[2, 0], serde_json::json!({ "replace_old": true }))).unwrap();
    assert_eq!(settled(&t).total, 2);
    assert_eq!(*order.lock().unwrap(), [2, 0]);
    let mut tags = b.tags(0);
    tags.sort();
    assert_eq!(tags, ["mine", "new"]);
}

#[test]
fn a_retag_that_left_one_out_says_so() {
    let b = bench(2, 0);
    let t = tagger(|r, _| if number(r) == 0 { Err(AiError::new(Kind::Timeout)) } else { Ok(vec!["cat".into()]) });
    t.start(b.lib.clone(), start("media", &[0, 1], plain())).unwrap();
    let st = settled(&t);
    assert_eq!((st.outcome, st.done, st.error.is_some()), ("partial", 1, true));
}

#[test]
fn a_pause_goes_on_after_the_last_picture_done() {
    for scope in ["all", "media"] {
        let b = bench(3, 0);
        let (gate, calls) = (Gate::default(), Arc::new(Mutex::new(vec![])));
        let (g, c) = (gate.clone(), calls.clone());
        let t = tagger(move |r, cancel| {
            let n = number(r);
            c.lock().unwrap().push(n);
            if n == 1 { g.hold(Some(cancel)); cancel.check()?; }
            Ok(vec!["cat".into()])
        });
        t.start(b.lib.clone(), start(scope, &[0, 1, 2], plain())).unwrap();
        gate.entered();
        t.pause();
        let st = settled(&t);
        assert_eq!((st.paused, b.tagged()), (true, vec![0]), "{scope}");
        gate.open();
        t.resume(b.lib.clone());
        assert_eq!(settled(&t).outcome, "succeeded");
        assert_eq!((b.tagged(), calls.lock().unwrap().clone()), (vec![0, 1, 2], vec![0, 1, 1, 2]), "{scope}");
    }
}

#[test]
fn chosen_media_push_a_library_run_aside_and_it_goes_on_after_them() {
    let b = bench(3, 0);
    let (gate, calls) = (Gate::default(), Arc::new(Mutex::new(vec![])));
    let (g, c) = (gate.clone(), calls.clone());
    let t = tagger(move |r, cancel| {
        let n = number(r);
        let first = { let mut c = c.lock().unwrap(); c.push(n); c.len() == 1 };
        if first { g.hold(Some(cancel)); cancel.check()?; }
        Ok(vec!["cat".into()])
    });
    t.start(b.lib.clone(), start("all", &[], plain())).unwrap();
    gate.entered();
    t.start(b.lib.clone(), start("media", &[2], plain())).unwrap();
    settled(&t);
    assert_eq!(*calls.lock().unwrap(), [0, 2, 0, 1, 2]);
}

#[test]
fn everything_again_replaces_an_automatic_run_even_one_the_engine_cannot_stop() {
    let b = bench(5, 0);
    let (gate, calls) = (Gate::default(), Arc::new(AtomicUsize::new(0)));
    let (g, c) = (gate.clone(), calls.clone());
    let t = tagger(move |_, _| { if c.fetch_add(1, Ordering::SeqCst) == 0 { g.hold(None); } Ok(vec!["cat".into()]) });
    t.start(b.lib.clone(), start("new", &[], plain())).unwrap();
    gate.entered();
    t.start(b.lib.clone(), start("all", &[], plain())).unwrap();
    gate.open();
    let st = settled(&t);
    assert_eq!((st.outcome, st.done, calls.load(Ordering::SeqCst)), ("succeeded", 5, 6));
}

#[test]
fn a_stop_gives_the_attempt_back_and_holds_until_someone_asks() {
    let b = bench(2, 0);
    let gate = Gate::default();
    let g = gate.clone();
    let t = tagger(move |_, cancel| { g.hold(Some(cancel)); cancel.check()?; Ok(vec!["cat".into()]) });
    t.start(b.lib.clone(), start("new", &[], plain())).unwrap();
    gate.entered();
    t.start(b.lib.clone(), start("new", &[], serde_json::json!({ "replace_old": true }))).unwrap();
    t.stop(true);
    assert_eq!(settled(&t).outcome, "cancelled");
    assert!(b.tagged().is_empty() && b.attempts().is_empty());
    gate.open();
    t.start(b.lib.clone(), start("new", &[], serde_json::json!({ "auto": true }))).unwrap();
    settled(&t);
    assert!(b.tagged().is_empty(), "a change to the library does not undo a stop");
    t.start(b.lib.clone(), start("new", &[], plain())).unwrap();
    settled(&t);
    assert_eq!(b.tagged(), [0, 1]);
    // stopped while paused: nothing is stuck
    t.pause();
    t.stop(true);
    t.start(b.lib.clone(), start("media", &[0], plain())).unwrap();
    assert_eq!(settled(&t).outcome, "succeeded");
}

/// Automatic tagging switched off and on: a stop pressed before no longer holds.
#[test]
fn switching_automatic_tagging_off_lets_go_of_a_stop() {
    let b = bench(2, 0);
    let t = tagger(|_, _| Ok(vec!["cat".into()]));
    t.stop(true);
    t.start(b.lib.clone(), start("new", &[], serde_json::json!({ "auto": true }))).unwrap();
    settled(&t);
    assert!(b.tagged().is_empty(), "stopped");
    t.forget_stop();
    t.start(b.lib.clone(), start("new", &[], serde_json::json!({ "auto": true }))).unwrap();
    settled(&t);
    assert_eq!(b.tagged(), [0, 1], "on again: what is new is tagged");
}

#[test]
fn a_wipe_waits_for_the_picture_and_nothing_is_written_after_it() {
    let b = bench(2, 0);
    let gate = Gate::default();
    let g = gate.clone();
    let t = tagger(move |_, _| { g.hold(None); Ok(vec!["cat".into()]) });
    t.start(b.lib.clone(), start("new", &[], plain())).unwrap();
    gate.entered();
    let t2 = t.clone();
    let waiting = std::thread::spawn(move || t2.stop_and_wait());
    std::thread::sleep(Duration::from_millis(30));
    assert!(!waiting.is_finished());
    gate.open();
    waiting.join().unwrap();
    assert!(b.tagged().is_empty());
}

#[test]
fn a_panic_in_the_engine_ends_nothing_but_that_picture() {
    let b = bench(2, 0);
    let t = tagger(|r, _| { assert_ne!(number(r), 0); Ok(vec!["cat".into()]) });
    t.start(b.lib.clone(), start("new", &[], plain())).unwrap();
    settled(&t);
    assert_eq!(b.tagged(), [1]);
}

/// An app that answers what the queue wants, until dropped.
fn app(t: &Arc<Tagger>, dir: &std::path::Path, answer: impl Fn(&str) -> Option<String> + Send + 'static) -> Arc<()> {
    let (alive, t, dir) = (Arc::new(()), t.clone(), dir.to_path_buf());
    let here = Arc::downgrade(&alive);
    t.status(0, Duration::ZERO, true);
    std::thread::spawn(move || {
        let mut seen = 0;
        while here.upgrade().is_some() {
            let s = t.status(seen, Duration::from_millis(20), true);
            seen = s.version;
            if let Some(w) = s.wants {
                let file = dir.join("frame.jpg");
                let got = answer(&w.kind).map(|text| std::fs::write(&file, text).unwrap());
                t.frame(&w.media_id, got.map(|_| file.as_path()));
            }
        }
    });
    alive
}

#[test]
fn a_videos_frame_comes_from_the_app() {
    let b = bench(1, 2);
    let t = tagger(|r, _| Ok(vec![if number(r) == 700 { "video".into() } else { "photo".into() }]));
    let app = app(&t, &b.dir, |_| Some("700".into()));
    t.start(b.lib.clone(), start("new", &[], serde_json::json!({ "auto": true }))).unwrap();
    assert_eq!(settled(&t).outcome, "succeeded");
    assert_eq!((b.tags(0), b.tags(1), b.tags(2)), (vec!["photo".into()], vec!["video".into()], vec!["video".into()]));
    drop(app);
}

#[test]
fn a_photo_the_core_cannot_decode_is_asked_of_the_app_too() {
    let b = bench(1, 0);
    let t = tagger(|r, _| if number(r) == 0 { Err(AiError::new(Kind::Unreadable)) } else { Ok(vec!["cat".into()]) });
    let app = app(&t, &b.dir, |kind| { assert_eq!(kind, "photo"); Some("9".into()) });
    t.start(b.lib.clone(), start("new", &[], plain())).unwrap();
    assert_eq!((settled(&t).outcome, b.tagged()), ("succeeded", vec![0]));
    drop(app);
}

#[test]
fn with_nobody_there_photos_are_tagged_and_videos_wait_uncounted() {
    let b = bench(1, 20);
    let t = tagger(|_, _| Ok(vec!["cat".into()]));
    let auto = || start("new", &[], serde_json::json!({ "auto": true }));
    t.start(b.lib.clone(), auto()).unwrap();
    let st = settled(&t);
    assert_eq!((st.outcome, b.tagged()), ("succeeded", vec![0]), "{st:?}");
    assert!(b.attempts().is_empty());
    // only videos left and still nobody: no run
    let v = t.status(0, Duration::ZERO, false).version;
    t.start(b.lib.clone(), auto()).unwrap();
    assert_eq!(t.status(0, Duration::ZERO, false).version, v);
    // an app comes: they are done
    let app = app(&t, &b.dir, |_| Some("1".into()));
    t.start(b.lib.clone(), auto()).unwrap();
    settled(&t);
    assert_eq!(b.tagged().len(), 21);
    drop(app);
}

#[test]
fn an_app_that_never_answers_holds_nothing_up() {
    let b = bench(1, 1);
    // the video first
    b.lib.db().conn().execute("UPDATE media SET rowid=0 WHERE kind='video'", []).unwrap();
    let t = tagger(|_, _| Ok(vec!["cat".into()]));
    t.status(0, Duration::ZERO, true);
    t.start(b.lib.clone(), start("new", &[], serde_json::json!({ "auto": true }))).unwrap();
    assert_eq!((settled(&t).outcome, b.tagged()), ("succeeded", vec![0]));
    assert!(b.attempts().is_empty());
}

#[test]
fn a_photo_behind_thousands_nobody_can_read_now_still_starts_a_run() {
    // (videos with nobody to take a frame of them, as on a server with no page open)
    let b = bench(0, 1);
    {
        let db = b.lib.db();
        let tx = db.conn().unchecked_transaction().unwrap();
        for n in 1..2100 { db.add_media(&id(n), "p", n as i64, &MediaKind::Video, &format!("blobs/00/{}.mp4", id(n)), false).unwrap(); }
        db.add_media(&id(2100), "p", 2100, &MediaKind::Photo, &format!("blobs/00/{}.jpg", id(2100)), false).unwrap();
        tx.commit().unwrap();
    }
    std::fs::write(b.dir.join(format!("blobs/00/{}.jpg", id(2100))), "2100").unwrap();
    let t = tagger(|_, _| Ok(vec!["cat".into()]));
    t.start(b.lib.clone(), start("new", &[], serde_json::json!({ "auto": true }))).unwrap();
    // (each one passed over is a change of the status: waited for by time)
    let end = std::time::Instant::now() + Duration::from_secs(30);
    while b.tags(2100).is_empty() && std::time::Instant::now() < end && t.status(0, Duration::ZERO, false).running { std::thread::sleep(Duration::from_millis(10)); }
    let st = settled(&t);
    assert_eq!((st.outcome, b.tags(2100)), ("succeeded", vec!["cat".to_string()]), "{st:?}");
}

#[test]
fn a_picture_deleted_while_the_model_looks_at_it_does_not_end_the_run() {
    let b = bench(3, 0);
    let gate = Gate::default();
    let g = gate.clone();
    let t = tagger(move |r, c| { if number(r) == 1 { g.hold(Some(c)); } Ok(vec!["cat".into()]) });
    t.start(b.lib.clone(), start("new", &[], plain())).unwrap();
    gate.entered();
    b.lib.trash_apply(&[id(1)], tl_core::rules::TrashAction::Trash).unwrap();
    gate.open();
    let st = settled(&t);
    assert_eq!((st.outcome, st.done, b.tagged()), ("succeeded", 2, vec![0, 2]), "{st:?}");
    assert!(b.attempts().is_empty());
}

#[test]
fn new_media_wait_while_someone_uses_the_computer_and_go_on_after() {
    let b = bench(4, 0);
    let (gate, calls) = (Gate::default(), Arc::new(Mutex::new(vec![])));
    let (g, c) = (gate.clone(), calls.clone());
    let t = tagger(move |r, cancel| {
        let n = number(r);
        c.lock().unwrap().push(n);
        if n == 1 { g.hold(Some(cancel)); cancel.check()?; }
        Ok(vec!["cat".into()])
    });
    let auto = || start("new", &[], serde_json::json!({ "auto": true }));
    t.start(b.lib.clone(), auto()).unwrap();
    gate.entered();
    t.hold();
    let st = settled(&t);
    assert_eq!((st.outcome, st.paused, b.tagged()), ("idle", false, vec![0]));
    assert!(b.attempts().is_empty(), "nothing is counted against the picture it was on");
    // looked at again and again meanwhile: still at rest
    for _ in 0..3 { t.start(b.lib.clone(), auto()).unwrap(); assert!(!settled(&t).running); }
    // what a person chose runs all the same, and the rest goes on waiting after it
    t.start(b.lib.clone(), start("media", &[3], plain())).unwrap();
    assert_eq!(settled(&t).outcome, "succeeded");
    assert_eq!(b.tagged(), [0, 3]);
    gate.open();
    t.release(Some(b.lib.clone()));
    assert_eq!(settled(&t).outcome, "succeeded");
    assert_eq!((b.tagged(), calls.lock().unwrap().clone()), (vec![0, 1, 2, 3], vec![0, 1, 3, 1, 2]));
}

#[test]
fn a_run_asked_for_while_the_computer_is_used_starts_when_it_is_not() {
    let b = bench(2, 0);
    let t = tagger(|_, _| Ok(vec!["cat".into()]));
    t.hold();
    t.start(b.lib.clone(), start("new", &[], serde_json::json!({ "auto": true }))).unwrap();
    assert!(!settled(&t).running && b.tagged().is_empty());
    t.release(Some(b.lib.clone()));
    settled(&t);
    assert_eq!(b.tagged(), [0, 1]);
}

#[test]
fn a_stop_or_a_pause_outlasts_the_wait_for_an_idle_computer() {
    for step in ["stop", "pause"] {
        let b = bench(2, 0);
        let gate = Gate::default();
        let g = gate.clone();
        let t = tagger(move |_, cancel| { g.hold(Some(cancel)); cancel.check()?; Ok(vec!["cat".into()]) });
        t.start(b.lib.clone(), start("new", &[], plain())).unwrap();
        gate.entered();
        t.hold();
        if step == "stop" { t.stop(true) } else { t.pause() }
        settled(&t);
        gate.open();
        t.release(Some(b.lib.clone()));
        t.start(b.lib.clone(), start("new", &[], serde_json::json!({ "auto": true }))).unwrap();
        settled(&t);
        assert!(b.tagged().is_empty(), "{step}");
        if step == "pause" { t.resume(b.lib.clone()); settled(&t); assert_eq!(b.tagged(), [0, 1]); }
    }
}

#[test]
fn a_service_and_a_run_over_everything_do_not_wait() {
    let b = bench(2, 0);
    let t = tagger(|_, _| Ok(vec!["cat".into()]));
    t.hold();
    let service = serde_json::json!({ "model": { "kind": "external", "id": "ext:a", "url": "http://127.0.0.1:9", "model": "m", "key": null }, "auto": true });
    t.start(b.lib.clone(), start("new", &[], service)).unwrap();
    settled(&t);
    assert_eq!(b.tagged(), [0, 1]);
    t.start(b.lib.clone(), start("all", &[], plain())).unwrap();
    assert_eq!(settled(&t).done, 2);
}
