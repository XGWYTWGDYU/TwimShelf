//! Looking for a new version of the app.
use super::*;

/// 检查更新: `{"checked", "info"}` (`update::Checked`): the newer release to offer, null when this
/// build is current, its version was skipped or it is not time to look yet. `query_json` is an
/// `update::UpdateQuery`. Blocks on the network: call it off the main thread. Needs no library.
#[no_mangle]
pub extern "C" fn tl_update_check(query_json: *const c_char) -> *mut c_char {
    respond(|| { let q: crate::update::UpdateQuery = serde_json::from_str(&s(query_json))?; crate::update::check(&q) })
}

/// The installer being downloaded: `{"running", "done", "total"}` in bytes. Cheap: may be polled.
#[no_mangle]
pub extern "C" fn tl_update_progress() -> *mut c_char { respond(|| Ok(crate::update::progress())) }

/// At launch: removes what earlier updates left in `dir` (downloads cut off by closing the app,
/// installers that have done their work); files of the last hour stay.
#[no_mangle]
pub extern "C" fn tl_update_tidy(dir: *const c_char) -> *mut c_char {
    respond(|| { crate::update::tidy(std::path::Path::new(&s(dir)), std::time::Duration::from_secs(3600)); Ok(()) })
}

/// Downloads the installer of `info_json` (what `tl_update_check` returned) into `dir`; the
/// file's path. Blocks: call it off the main thread.
#[no_mangle]
pub extern "C" fn tl_update_download(info_json: *const c_char, dir: *const c_char) -> *mut c_char {
    respond(|| {
        let v: serde_json::Value = serde_json::from_str(&s(info_json))?;
        let info = crate::update::UpdateInfo {
            version: v["version"].as_str().unwrap_or_default().into(), page_url: v["page_url"].as_str().unwrap_or_default().into(),
            notes: String::new(), asset_name: v["asset_name"].as_str().map(Into::into), asset_url: v["asset_url"].as_str().map(Into::into),
            asset_size: v["asset_size"].as_u64().unwrap_or(0), asset_digest: v["asset_digest"].as_str().map(Into::into),
        };
        Ok(crate::update::download(&info, std::path::Path::new(&s(dir)))?.to_string_lossy().into_owned())
    })
}
