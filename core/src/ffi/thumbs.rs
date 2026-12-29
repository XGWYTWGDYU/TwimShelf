//! Portable grid thumbnails. One coordinator coalesces queued generations, so rapid requests do not
//! create a backlog of threads waiting for the warm lock.
use super::*;

#[no_mangle]
pub extern "C" fn tl_thumbnail_items() -> *mut c_char {
    with(|l| {
        let db = l.db();
        let mut st = db.conn().prepare("SELECT m.id,m.path,m.kind FROM media m WHERE NOT EXISTS(SELECT 1 FROM trash x WHERE x.media_id=m.id AND x.state!=0)")?;
        let items = st.query_map([], |r| Ok(serde_json::json!({"media_id": r.get::<_, String>(0)?, "path": l.dir.join(r.get::<_, String>(1)?).to_string_lossy(), "kind": r.get::<_, String>(2)?})))?.collect::<Result<Vec<_>, _>>()?;
        Ok(items)
    })
}

// Portable grid thumbnails. One coordinator coalesces queued generations, so
// rapid requests do not create a backlog of threads waiting for the warm lock.
struct ThumbWarmJob {
    lib: Arc<Library>,
    ids: Vec<String>,
    side: u32,
    directory: std::path::PathBuf,
    cancel: Arc<std::sync::atomic::AtomicBool>,
}

#[derive(Default)]
struct ThumbWarmState {
    pending: Option<ThumbWarmJob>,
    cancel: Option<Arc<std::sync::atomic::AtomicBool>>,
}

#[derive(Default)]
struct ThumbWarmQueue {
    state: Mutex<ThumbWarmState>,
    ready: std::sync::Condvar,
}

static THUMB_WARM_QUEUE: Mutex<Option<Arc<ThumbWarmQueue>>> = Mutex::new(None);

fn thumb_warm_queue() -> anyhow::Result<Arc<ThumbWarmQueue>> {
    let mut initialized = THUMB_WARM_QUEUE.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(queue) = initialized.as_ref() { return Ok(queue.clone()); }
    let queue = Arc::new(ThumbWarmQueue::default());
    let worker = queue.clone();
    std::thread::Builder::new().name("tl-thumbnails-warm".into()).spawn(move || loop {
        let job = {
            let mut state = worker.state.lock().unwrap_or_else(|e| e.into_inner());
            while state.pending.is_none() {
                state = worker.ready.wait(state).unwrap_or_else(|e| e.into_inner());
            }
            state.pending.take().unwrap()
        };
        guard((), || {
            crate::thumbs::warm(&job.lib, &job.ids, job.side, &job.directory, &job.cancel);
        });
    })?;
    *initialized = Some(queue.clone());
    Ok(queue)
}

#[no_mangle]
pub extern "C" fn tl_thumbnail(media_id: *const c_char, side: u32, cache_dir: *const c_char) -> *mut c_char {
    with(|l| crate::thumbs::thumbnail(&l, &s(media_id), side, Path::new(&s(cache_dir))))
}

/// A video's grid thumbnail made from a frame the front end took of it (`frame_path`, a picture),
/// kept in the cache so `tl_thumbnail` returns it from then on.
#[no_mangle]
pub extern "C" fn tl_thumbnail_store(media_id: *const c_char, side: u32, frame_path: *const c_char, cache_dir: *const c_char) -> *mut c_char {
    with(|l| crate::thumbs::store_video_thumbnail(&l, &s(media_id), side, Path::new(&s(frame_path)), Path::new(&s(cache_dir))))
}

/// A HEIC or AVIF file as a JPEG the front end can show; needs no open library.
#[no_mangle]
pub extern "C" fn tl_display_image(path: *const c_char, max_side: u32, cache_dir: *const c_char) -> *mut c_char {
    respond(|| crate::thumbs::display_image(Path::new(&s(path)), max_side, Path::new(&s(cache_dir))))
}

#[no_mangle]
pub extern "C" fn tl_thumbnails_warm(ids_json: *const c_char, side: u32, cache_dir: *const c_char) -> *mut c_char {
    with(|l| {
        crate::thumbs::check_side(side)?;
        let ids: Vec<String> = serde_json::from_str(&s(ids_json))?;
        let directory = std::path::PathBuf::from(s(cache_dir));
        let cancel = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let queue = thumb_warm_queue()?;
        let mut state = queue.state.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(previous) = state.cancel.replace(cancel.clone()) {
            previous.store(true, std::sync::atomic::Ordering::Release);
        }
        state.pending = Some(ThumbWarmJob { lib: l, ids, side, directory, cancel });
        queue.ready.notify_one();
        Ok(())
    })
}

#[no_mangle]
pub extern "C" fn tl_thumbnails_warm_cancel() {
    guard((), || {
        let queue = THUMB_WARM_QUEUE.lock().unwrap_or_else(|e| e.into_inner()).clone();
        if let Some(queue) = queue {
            let mut state = queue.state.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(cancel) = state.cancel.as_ref() {
                cancel.store(true, std::sync::atomic::Ordering::Release);
            }
            state.pending = None;
        }
    })
}
