//! Diagnostics (a module; without it these do nothing).
use super::*;

/// A line for the diagnostics from the app itself: `level` "info", "warn" or "error", the part of
/// the app, and what happened. Links, paths and names are taken out. Works before `tl_open`.
#[no_mangle]
pub extern "C" fn tl_record(level: *const c_char, area: *const c_char, message: *const c_char) { guard((), || {
    #[cfg(feature = "diagnostics")]
    crate::diagnostics::from_app(&s(level), &s(area), &s(message));
    #[cfg(not(feature = "diagnostics"))]
    let _ = (level, area, message);
}) }

/// What `tl_export_diagnostics` would write now: [{"name", "bytes", "text", "cut"}].
#[no_mangle]
pub extern "C" fn tl_diagnostics_preview(app_info_json: *const c_char) -> *mut c_char {
    #[cfg(feature = "diagnostics")]
    return with(|l| crate::diagnostics::preview(&l, &s(app_info_json)));
    #[cfg(not(feature = "diagnostics"))]
    { let _ = app_info_json; respond::<()>(|| Err(anyhow::anyhow!("no diagnostics in this build"))) }
}

/// Diagnostics ZIP (logs, crash reports, environment, numbers-only summary), for the user to send
/// or not.
#[no_mangle]
pub extern "C" fn tl_export_diagnostics(out_path: *const c_char, app_info_json: *const c_char) -> *mut c_char {
    #[cfg(feature = "diagnostics")]
    return with(|l| crate::diagnostics::export(&l, Path::new(&s(out_path)), &s(app_info_json)));
    #[cfg(not(feature = "diagnostics"))]
    { let _ = (out_path, app_info_json); respond::<()>(|| Err(anyhow::anyhow!("no diagnostics in this build"))) }
}
