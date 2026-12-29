//! Downloads and the cookies they use.
use super::*;

/// Extracts the post links from a bookmark-export JSON file.
#[no_mangle]
pub extern "C" fn tl_parse_bookmarks(path: *const c_char) -> *mut c_char {
    with(|_| Ok(crate::download::link::parse_urls(&std::fs::read_to_string(s(path))?)?))
}

#[no_mangle]
pub extern "C" fn tl_download_start(request_json: *const c_char) -> *mut c_char {
    with(|l| { let req: DownloadRequest = serde_json::from_str(&s(request_json))?; crate::download::start(l, req) })
}

#[no_mangle]
pub extern "C" fn tl_download_status() -> *mut c_char { with(|l| crate::download::status_now(&l)) }

/// The post links in a text, each once, as `https://x.com/<user>/status/<id>`: `{"ok": [...]}`.
/// Works without a library.
#[no_mangle]
pub extern "C" fn tl_post_links(text: *const c_char) -> *mut c_char { respond(|| Ok(crate::download::link::in_text(&s(text)))) }

/// The links waiting to be downloaded, the options they go with and the download itself
/// (`download::outbox::View`).
#[no_mangle]
pub extern "C" fn tl_outbox() -> *mut c_char { with(|l| crate::download::outbox::view(&l)) }

/// Changes them: `{"do": "add" | "bookmarks" | "options" | "start" | "pause" | "resume" | "cancel" |
/// "hold" | "discard", …}` (`download::outbox::Ask`). Answers as `tl_outbox`; what was given is in
/// the library's file then. Errors with words of the app: `downloads.unrecognized`,
/// `downloads.resumeFirst`.
#[no_mangle]
pub extern "C" fn tl_outbox_ask(json: *const c_char) -> *mut c_char { with(|l| crate::download::outbox::ask(&l, serde_json::from_str(&s(json))?)) }

#[no_mangle]
pub extern "C" fn tl_download_cancel() { let p = tl_download_stop(false); tl_string_free(p); }

#[no_mangle]
pub extern "C" fn tl_download_stop(pause: bool) -> *mut c_char { with(|l| crate::download::stop(&l, pause)) }

#[no_mangle]
pub extern "C" fn tl_download_resume(json: *const c_char) -> *mut c_char { with(|l| crate::download::resume(l, serde_json::from_str(&s(json))?)) }

/// The links that failed, newest first: `[{url, reason, message, at}]` (`download::FailedLink`).
/// The reason is a code (private, maybe_private, needs_cookie, cookie_rejected, gone, no_media,
/// rate_limited, network, bad_link, other) that each app words itself.
#[no_mangle]
pub extern "C" fn tl_download_failures() -> *mut c_char { with(|l| crate::download::failures(&l)) }

/// Downloads failed links again: `{"urls": [...] | null (all), "concurrency", "interval_ms"}`.
/// Returns how many went back into the queue.
#[no_mangle]
pub extern "C" fn tl_download_retry(json: *const c_char) -> *mut c_char { with(|l| crate::download::retry(l, serde_json::from_str(&s(json))?)) }

/// Removes failed links from the queue: `{"urls": [...] | null (all)}`. Returns how many.
#[no_mangle]
pub extern "C" fn tl_download_forget(json: *const c_char) -> *mut c_char { with(|l| crate::download::forget(&l, serde_json::from_str(&s(json))?)) }

/// Legacy no-op: cookies are now synced in the library via `tl_cookies_list` / `tl_cookie_save` / `tl_cookie_delete`.
#[no_mangle]
pub extern "C" fn tl_set_cookies(_auth_token: *const c_char, _ct0: *const c_char) {}

/// Lists all synced X account cookies as a JSON array of `CookieAccount`.
#[no_mangle]
pub extern "C" fn tl_cookies_list() -> *mut c_char {
    with(|l| crate::download::cookies::list(&l))
}

/// Adds or updates one synced X account cookie (`CookieSaveInput` JSON); returns the saved `CookieAccount`.
#[no_mangle]
pub extern "C" fn tl_cookie_save(account_json: *const c_char) -> *mut c_char {
    with(|l| {
        let input: crate::download::cookies::CookieSaveInput = serde_json::from_str(&s(account_json))?;
        crate::download::cookies::save(&l, input)
    })
}

/// Deletes one synced X account cookie by id (syncs a tombstone to peers).
#[no_mangle]
pub extern "C" fn tl_cookie_delete(id: *const c_char) -> *mut c_char {
    with(|l| crate::download::cookies::delete(&l, &s(id)))
}

/// Checks the stored cookies (Settings → 检查 Cookie): {"screen_name", "name"?} or {"error"}.
#[no_mangle]
pub extern "C" fn tl_check_cookies(auth_token: *const c_char, ct0: *const c_char) -> *mut c_char { guard_ptr(|| {
    let c = crate::download::protected::Credentials { auth_token: s(auth_token), ct0: s(ct0) };
    let v = match crate::download::protected::check(&c) {
        Ok(a) => serde_json::json!({ "screen_name": a.screen_name, "name": a.name }),
        Err(e) => serde_json::json!({ "error": e.to_string() }),
    };
    out(serde_json::json!({ "ok": v }).to_string())
}) }
