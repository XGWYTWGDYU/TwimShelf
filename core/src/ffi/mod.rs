//! C ABI surface for the Swift apps. Complex values cross as UTF-8 JSON in an
//! `{"ok": …}` / `{"error": "…"}` envelope; every returned string is freed with `tl_string_free`.
use crate::export;
use crate::download::DownloadRequest;
use crate::library::{FeedRequest, Library, OPEN};
use crate::model::Origin;
use crate::record::{self, Keep};
use serde::Deserialize;
use std::ffi::{c_char, CStr, CString};
use std::path::Path;
use std::sync::{Arc, Mutex};

// One file for each part of the core, all of them names of one flat C interface.
mod ai;
mod diagnostics;
mod download;
mod extension;
mod folders;
mod import;
mod library;
mod models;
mod offload;
mod pet;
mod sync;
mod tagging;
mod tags;
mod thumbs;
mod trash;
mod update;
pub use ai::*;
pub use diagnostics::*;
pub use download::*;
pub use extension::*;
pub use folders::*;
pub use import::*;
pub use library::*;
pub use models::*;
pub use offload::*;
pub use pet::*;
pub use sync::*;
pub use tagging::*;
pub use tags::*;
pub use thumbs::*;
pub use trash::*;
pub use update::*;

fn s(p: *const c_char) -> String {
    if p.is_null() { return String::new(); }
    unsafe { CStr::from_ptr(p) }.to_string_lossy().into_owned()
}

fn out(v: String) -> *mut c_char { CString::new(v).map_or(std::ptr::null_mut(), CString::into_raw) }

/// `{"ok": …}` or `{"error": …}`, written straight to text: going through a `serde_json::Value`
/// first copied a whole feed (megabytes) once more.
fn respond_with<T: serde::Serialize>(r: anyhow::Result<T>) -> *mut c_char {
    #[derive(serde::Serialize)]
    struct Answer<'a, T> { ok: &'a T }
    let error = |e: String| serde_json::json!({ "error": e }).to_string();
    out(match r {
        Ok(v) => serde_json::to_string(&Answer { ok: &v }).unwrap_or_else(|e| error(format!("{e:#}"))),
        Err(e) => error(format!("{e:#}")),
    })
}

fn lib() -> anyhow::Result<Arc<Library>> {
    OPEN.lock().unwrap().clone().ok_or_else(|| anyhow::anyhow!("library not open"))
}

fn with<T: serde::Serialize>(f: impl FnOnce(Arc<Library>) -> anyhow::Result<T>) -> *mut c_char {
    // A Rust panic must never unwind into Swift (that aborts the app): report it as an error.
    let r = match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| lib().and_then(f))) {
        Ok(r) => r,
        Err(p) => Err(anyhow::anyhow!(tr!("ffi.internal", msg = p.downcast_ref::<&str>().map(|s| s.to_string()).or_else(|| p.downcast_ref::<String>().cloned()).unwrap_or_default()))),
    };
    respond_with(r)
}

/// `with`, as an operation of its own in the diagnostics: from its start to how it ended.
fn work<T: serde::Serialize>(module: &'static str, name: &'static str, f: impl FnOnce(&Arc<Library>) -> anyhow::Result<T>) -> *mut c_char {
    with(|l| record::begin(&l.dir, module, name, Keep::StartAndEnd).run(|| f(&l)))
}

/// `with` for functions that need no open library.
fn respond<T: serde::Serialize>(f: impl FnOnce() -> anyhow::Result<T>) -> *mut c_char {
    let r = std::panic::catch_unwind(std::panic::AssertUnwindSafe(f)).unwrap_or_else(|_| Err(anyhow::anyhow!(tr!("ffi.internal", msg = ""))));
    respond_with(r)
}

/// Every exported function runs under `catch_unwind` (directly or through `with`): a Rust panic
/// unwinding into Swift aborts the app. These are for functions that do not use `with`.
fn guard<T>(fallback: T, f: impl FnOnce() -> T) -> T {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(f)).unwrap_or(fallback)
}

fn guard_ptr(f: impl FnOnce() -> *mut c_char) -> *mut c_char {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(f)).unwrap_or_else(|p| {
        let m = p.downcast_ref::<&str>().map(|s| s.to_string()).or_else(|| p.downcast_ref::<String>().cloned()).unwrap_or_default();
        out(serde_json::json!({ "error": tr!("ffi.internal", msg = m) }).to_string())
    })
}

/// The app's language for the core's messages (errors, reports): a language tag such as
/// "en", "zh-Hans" or "ja". Called once at launch, before anything else.
#[no_mangle]
pub extern "C" fn tl_set_language(tag: *const c_char) { guard((), || crate::i18n::set_language(&s(tag))) }

/// This build's name, for the core's messages. Called once at launch.
#[no_mangle]
pub extern "C" fn tl_set_app_name(name: *const c_char) { guard((), || crate::i18n::set_app_name(&s(name))) }

/// Windows / Linux secrets (`sealed.rs`): a new key, and values sealed / opened with one.
#[no_mangle]
pub extern "C" fn tl_secret_key() -> *mut c_char { respond(|| Ok(crate::sealed::new_key())) }

#[no_mangle]
pub extern "C" fn tl_secret_seal(key: *const c_char, text: *const c_char) -> *mut c_char { respond(|| crate::sealed::seal(&s(key), &s(text))) }

#[no_mangle]
pub extern "C" fn tl_secret_open(key: *const c_char, blob: *const c_char) -> *mut c_char { respond(|| crate::sealed::open(&s(key), &s(blob))) }

#[no_mangle]
pub extern "C" fn tl_string_free(p: *mut c_char) {
    if !p.is_null() { unsafe { drop(CString::from_raw(p)) } }
}
