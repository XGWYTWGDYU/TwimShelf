//! Imports, exports, backups, the share inbox and their records.
use super::*;

#[no_mangle]
pub extern "C" fn tl_import_legacy_dir(dir: *const c_char) -> *mut c_char {
    work("import", "folder", |l| l.import_legacy_dir(Path::new(&s(dir))))
}

/// Imports a ZIP of loose media (no structure; every file becomes its own loose-media post).
#[no_mangle]
pub extern "C" fn tl_import_loose_zip(path: *const c_char, folder: *const c_char) -> *mut c_char {
    work("import", "loose_zip", |l| { let f = s(folder); crate::import::import_loose_zip(l, Path::new(&s(path)), (!f.is_empty()).then_some(f.as_str())) })
}

#[no_mangle]
pub extern "C" fn tl_import_pack(path: *const c_char, folder: *const c_char) -> *mut c_char {
    work("import", "backup", |l| { let f = s(folder); crate::import::import_pack_into(l, Path::new(&s(path)), (!f.is_empty()).then_some(f.as_str())) })
}

/// `tl_import_pack` for a backup that has a password.
#[no_mangle]
pub extern "C" fn tl_import_pack_sealed(path: *const c_char, folder: *const c_char, password: *const c_char) -> *mut c_char {
    work("import", "sealed_backup", |l| { let f = s(folder); crate::import::import_pack_with(l, Path::new(&s(path)), (!f.is_empty()).then_some(f.as_str()), &s(password)) })
}

/// {"sealed": whether the pack has a password, "opens": whether this one ("" = none) opens it}
#[no_mangle]
pub extern "C" fn tl_pack_lock(path: *const c_char, password: *const c_char) -> *mut c_char {
    respond(|| crate::import::pack_lock(Path::new(&s(path)), &s(password)))
}

#[derive(Deserialize)]
struct ExportArgs { media_ids: Vec<String>, #[serde(default)] options: export::ExportOptions, #[serde(default)] out: String }

/// args: {"media_ids": [...], "options": {"tags", "folders", "media_only"}, "out": path}. Exports
/// exactly those media (the result of a search); there is no other way to select.
#[no_mangle]
pub extern "C" fn tl_export_media(args_json: *const c_char) -> *mut c_char {
    work("export", "media", |l| { let a: ExportArgs = serde_json::from_str(&s(args_json))?; export::export_media(l, &a.media_ids, a.options, Path::new(&a.out)) })
}

/// A shared link: downloads into the staging folder `dir`, which is not the library (`share`).
/// `urls_json` is a list of links, `route` "auto", "fx" or "cookie". Blocks: off the main thread.
#[no_mangle]
pub extern "C" fn tl_share_stage(dir: *const c_char, urls_json: *const c_char, route: *const c_char) -> *mut c_char {
    let (dir, urls, route) = (s(dir), s(urls_json), s(route));
    respond(|| {
        let urls: Vec<String> = serde_json::from_str(&urls)?;
        let route = serde_json::from_value(serde_json::json!(route)).unwrap_or_default();
        let main = crate::library::current();
        crate::share::stage_with_cookies(Path::new(&dir), &urls, route, main.as_deref())
    })
}

/// The staging folder `dir` as a `.tlpack` at `out_path`, to import when the person says so.
#[no_mangle]
pub extern "C" fn tl_share_pack(dir: *const c_char, out_path: *const c_char) -> *mut c_char {
    let (dir, out_path) = (s(dir), s(out_path));
    respond(|| crate::share::pack(Path::new(&dir), Path::new(&out_path)))
}

/// Imports one share of the app's inbox (`share::take_in`): {"reports": […], "failed": null | why}.
#[no_mangle]
pub extern "C" fn tl_share_take_in(dir: *const c_char) -> *mut c_char {
    work("import", "share", |l| Ok(crate::share::take_in(l, Path::new(&s(dir)))))
}

#[no_mangle]
pub extern "C" fn tl_import_status() -> *mut c_char { guard_ptr(|| { out(serde_json::json!({ "ok": crate::import::progress() }).to_string()) }) }

/// Saved import reports, newest first: [[file, created_ms, source, issue_count], …].
#[no_mangle]
pub extern "C" fn tl_import_reports() -> *mut c_char { with(|l| Ok(crate::import::reports(&l))) }

#[no_mangle]
pub extern "C" fn tl_import_report(path: *const c_char) -> *mut c_char { with(|_| crate::import::load_report(Path::new(&s(path)))) }

/// The duplicates of a report with the library's media of the same content (`import::duplicates`).
#[no_mangle]
pub extern "C" fn tl_import_duplicates(report: *const c_char) -> *mut c_char { with(|l| crate::import::duplicates(&l, Path::new(&s(report)))) }

/// Writes the problem files of a report (unchanged, not the duplicates) plus 说明.txt into a ZIP; returns the file count.
#[no_mangle]
pub extern "C" fn tl_import_export_issues(report: *const c_char, out_zip: *const c_char) -> *mut c_char {
    with(|_| crate::import::export_issues(Path::new(&s(report)), Path::new(&s(out_zip))))
}

/// Whole-library cold backup into a `.tlpack` (everything but AI models).
#[no_mangle]
pub extern "C" fn tl_export_backup(out_path: *const c_char) -> *mut c_char {
    work("export", "backup", |l| export::export_backup(l, Path::new(&s(out_path))))
}

/// `tl_export_backup`, encrypted with a password.
#[no_mangle]
pub extern "C" fn tl_export_backup_sealed(out_path: *const c_char, password: *const c_char) -> *mut c_char {
    work("export", "sealed_backup", |l| export::export_backup_with(l, Path::new(&s(out_path)), Some(&s(password))))
}

#[no_mangle]
pub extern "C" fn tl_export_status() -> *mut c_char { guard_ptr(|| { out(serde_json::json!({ "ok": export::export_progress() }).to_string()) }) }

#[no_mangle]
pub extern "C" fn tl_export_cancel() -> *mut c_char { guard_ptr(|| { export::cancel_export(); out(serde_json::json!({ "ok": true }).to_string()) }) }

fn yes() -> bool { true }

#[derive(Deserialize)]
struct LooseDirArgs { dir: String, #[serde(default)] folder: Option<String>, #[serde(default)] consume: bool, #[serde(default)] keep_to: Option<String>, #[serde(default = "yes")] album: bool,
    /// Keep the problem files with the import record in the library (instead of `keep_to`).
    #[serde(default)] keep: bool }

/// Imports a folder of loose media (a share from Photos / Files); with `consume`, imported files
/// are removed from it afterwards and only problem files stay.
#[no_mangle]
pub extern "C" fn tl_import_loose_dir(json: *const c_char) -> *mut c_char {
    work("import", "loose_folder", |l| {
        let a: LooseDirArgs = serde_json::from_str(&s(json))?;
        let folder = a.folder.as_deref().filter(|f| !f.trim().is_empty());
        if a.keep { return crate::import::import_loose_dir_kept(l, Path::new(&a.dir), folder, a.consume, a.album); }
        crate::import::import_loose_dir_keep(l, Path::new(&a.dir), folder, a.consume, a.keep_to.as_deref().map(Path::new), a.album)
    })
}

#[derive(Deserialize)]
struct DeleteReportsArgs { reports: Vec<String>, #[serde(default)] owned: Vec<String> }

/// Deletes import records (and their source when it is one of the app's own copies, see
/// `import::delete_reports`).
#[no_mangle]
pub extern "C" fn tl_delete_import_reports(json: *const c_char) -> *mut c_char {
    with(|l| {
        let a: DeleteReportsArgs = serde_json::from_str(&s(json))?;
        let r: Vec<std::path::PathBuf> = a.reports.iter().map(std::path::PathBuf::from).collect();
        let o: Vec<std::path::PathBuf> = a.owned.iter().map(std::path::PathBuf::from).collect();
        crate::import::delete_reports(&l, &r, &o)
    })
}
