//! Opening the library, its feed, search, settings and repair.
use super::sync::SYNC;
use super::*;
use std::path::PathBuf;

/// A setting shared by every device (`null` = the default).
#[no_mangle]
pub extern "C" fn tl_setting(key: *const c_char) -> *mut c_char { with(|l| Ok(l.db().setting(&s(key))?)) }

/// Changes a shared setting on every device; `value` NULL = back to the default.
#[no_mangle]
pub extern "C" fn tl_set_setting(key: *const c_char, value: *const c_char) -> *mut c_char {
    with(|l| { let v = (!value.is_null()).then(|| s(value)); l.db().set_setting(&s(key), v.as_deref())?; Ok(()) })
}

/// Returns the FxTwitter API URL for a status link, or NULL.
#[no_mangle]
pub extern "C" fn tl_fx_api_url(url: *const c_char) -> *mut c_char { guard_ptr(|| {
    crate::download::link::to_fx_api(&s(url)).map_or(std::ptr::null_mut(), out)
}) }

/// Opens (or creates) the library at `dir`. Returns true on success.
#[no_mangle]
pub extern "C" fn tl_open(dir: *const c_char) -> bool { guard(false, || {
    let d = s(dir);
    #[cfg(feature = "diagnostics")]
    crate::diagnostics::start(Path::new(&d));
    match record::begin(Path::new(&d), "library", "open", Keep::End).run(|| Library::open(&d)) {
        Ok(l) => { crate::ai::models::tidy(&l.models_dir()); *OPEN.lock().unwrap() = Some(Arc::new(l)); true }
        Err(_) => false,
    }
}) }

#[no_mangle]
pub extern "C" fn tl_feed(request_json: *const c_char) -> *mut c_char {
    with(|l| { let req: FeedRequest = serde_json::from_str(&s(request_json))?; l.feed(&req) })
}

/// The same feed in the compact form (`PackedFeed`: each post and tag list once, relative
/// paths): what the apps use, a fraction of the size for a large library.
#[no_mangle]
pub extern "C" fn tl_feed_packed(request_json: *const c_char) -> *mut c_char {
    with(|l| {
        let req: FeedRequest = serde_json::from_str(&s(request_json))?;
        let feed = l.feed_packed(&req)?;
        crate::media_size::fill_in_background(l);
        Ok(feed)
    })
}

/// Whether media sizes are still being read in the background (the next feed has more of them).
#[no_mangle]
pub extern "C" fn tl_media_sizes_filling() -> bool { guard(false, crate::media_size::filling) }

#[no_mangle]
pub extern "C" fn tl_stats() -> *mut c_char { with(|l| Ok(l.db().stats()?)) }

/// What a search means (`search::Question` in, its answer out), the condition words read in
/// `lang` (empty: the app's language). Needs no library; quick enough for every key typed.
#[no_mangle]
pub extern "C" fn tl_search(question_json: *const c_char, lang: *const c_char) -> *mut c_char {
    respond(|| Ok(crate::search::answer(serde_json::from_str(&s(question_json))?, &s(lang))?))
}

/// The list under the search field (`search::Suggest` in, its sections out), the condition words
/// read in `lang` (empty: the app's language). Quick enough for every key typed, except with
/// `reload`, which reads the library's tags and folders again (off the main thread, as the field opens).
#[no_mangle]
pub extern "C" fn tl_search_suggest(ask_json: *const c_char, lang: *const c_char) -> *mut c_char {
    static LISTS: Mutex<Option<(PathBuf, Arc<crate::search::Lists>)>> = Mutex::new(None);
    respond(|| {
        let ask: crate::search::Suggest = serde_json::from_str(&s(ask_json))?;
        if ask.reload {
            let l = lib()?;
            let db = l.db();
            let lists = crate::search::Lists { tags: db.all_tags()?.into_iter().map(|t| (t.label, t.count)).collect(), folders: db.folders()? };
            drop(db);
            *LISTS.lock().unwrap_or_else(|e| e.into_inner()) = Some((l.dir.clone(), Arc::new(lists)));
        }
        // (without a library, or before its first reading, the conditions are all there is)
        let open = lib().ok();
        let lists = LISTS.lock().unwrap_or_else(|e| e.into_inner()).as_ref().filter(|(dir, _)| open.is_some_and(|l| l.dir == *dir)).map(|(_, l)| l.clone());
        Ok(crate::search::suggest(&ask, &lists.unwrap_or_default(), &s(lang)))
    })
}

/// 存储空间: sizes by group. `extra_json` lists the front end's own places
/// (`[{"key":"app","path":…}]`); reading a large library's sizes takes a moment, so call it off
/// the main thread.
#[no_mangle]
pub extern "C" fn tl_storage_usage(extra_json: *const c_char) -> *mut c_char {
    with(|l| {
        let extra: Vec<crate::storage::ExtraPlace> = serde_json::from_str(&s(extra_json)).unwrap_or_default();
        crate::storage::usage(&l, &with_own(&l, extra))
    })
}

/// The front end's places and those the core knows: CUDA's files beside the program count as the
/// models' space, the browser extension kept here as the app's.
fn with_own(l: &Library, mut extra: Vec<crate::storage::ExtraPlace>) -> Vec<crate::storage::ExtraPlace> {
    let mut add = |key: &str, p: PathBuf| extra.push(crate::storage::ExtraPlace { key: key.into(), path: p.to_string_lossy().into_owned() });
    for p in crate::ai::cuda::bundled() { add("models", p) }
    let extension = crate::extension::managed_dir(l);
    if crate::extension::managed_version(&extension).is_some() { add("app", extension) }
    extra
}

/// Clears groups of 存储空间: `keys_json` (`["thumbnails","cache","bin"]`, others are left alone)
/// among the front end's own places. The answer is what stayed and why (`storage::Kept`). Off the main thread.
#[no_mangle]
pub extern "C" fn tl_storage_clear(keys_json: *const c_char, extra_json: *const c_char) -> *mut c_char {
    with(|l| {
        let keys: Vec<String> = serde_json::from_str(&s(keys_json))?;
        let extra: Vec<crate::storage::ExtraPlace> = serde_json::from_str(&s(extra_json))?;
        Ok(crate::storage::clear(&l, &extra, &keys))
    })
}

/// 存储空间, one group at a time (`storage::GROUP_ORDER`, quickest first, then the front end's own
/// keys): `{"key","bytes","files"}`. A page shows each group as it comes rather than a spinner
/// until `tl_storage_usage` has read everything. Off the main thread.
#[no_mangle]
pub extern "C" fn tl_storage_group(key: *const c_char, extra_json: *const c_char) -> *mut c_char {
    let key = s(key);
    with(|l| {
        let extra: Vec<crate::storage::ExtraPlace> = serde_json::from_str(&s(extra_json)).unwrap_or_default();
        crate::storage::usage_group(&l, &with_own(&l, extra), &key)
    })
}

/// Deletes all local data (AI models only when `include_models`). Never synced.
#[no_mangle]
pub extern "C" fn tl_wipe(include_models: bool) -> *mut c_char { guard_ptr(|| {
    crate::download::cancel();
    crate::ai::models::cancel();
    crate::tagging::tagger().stop_and_wait();
    if let Some(n) = SYNC.lock().unwrap().as_ref() { n.reset(); }
    // a running import stops after its current post folder; wipe only once it has left
    let _import = crate::import::stop_and_wait();
    with(|l| l.wipe(include_models))
}) }

/// The app failed to decode a media: verify its file and record the damage. Returns the reason.
#[no_mangle]
pub extern "C" fn tl_report_bad(media_id: *const c_char) -> *mut c_char { with(|l| l.report_bad(&s(media_id))) }

#[no_mangle]
pub extern "C" fn tl_report_thumbnail_failed(media_id: *const c_char) -> *mut c_char { with(|l| l.report_thumbnail_failed(&s(media_id))) }

/// A consistent copy of the database at `out_path`, whatever is being written: moving the data
/// folder of the running app copies this instead of the live files.
#[no_mangle]
pub extern "C" fn tl_db_snapshot(out_path: *const c_char) -> *mut c_char {
    let out = s(out_path);
    with(|l| { l.db().conn().execute("VACUUM INTO ?1", [&out])?; Ok(()) })
}

/// Downloads a damaged media again (blocking; call off the main thread).
#[no_mangle]
pub extern "C" fn tl_repair(media_id: *const c_char) -> *mut c_char {
    with(|l| {
        let id = s(media_id);
        crate::runtime::runtime().block_on(async { tokio::time::timeout(std::time::Duration::from_secs(300), crate::download::repair(&l, &id)).await })
            .map_err(|_| anyhow::anyhow!(tr!("ffi.downloadTimeout")))?
    })
}

/// Capture before starting asynchronous work; writes must supply this generation.
#[no_mangle]
pub extern "C" fn tl_epoch() -> *mut c_char { with(|l| Ok(l.epoch())) }

/// What runs in the background, a card per kind of work (`activity::Card`): `{"ok": [...]}`. Asked
/// again and again while the app shows it (each card stays long enough to be read).
#[no_mangle]
pub extern "C" fn tl_activity() -> *mut c_char {
    with(|l| Ok(crate::activity::cards(crate::activity::Now {
        download: crate::download::status_now(&l)?,
        model: crate::ai::models::status(),
        tagging: crate::tagging::tagger().status(0, std::time::Duration::ZERO, false),
        sync: super::sync::started().map(|n| n.status()),
        import: crate::import::progress(),
    })))
}
