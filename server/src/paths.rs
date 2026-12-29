//! Which paths a request may name: inside the server's folders, never its internal state, and
//! writes only where files are staged.
use crate::Config;
use serde_json::Value;
use std::path::{Path, PathBuf};

/// Where the server's files are: the data folder, and the library and models where the desktop
/// app keeps them apart from it after an upgrade (`Config::dir`).
fn roots(cfg: &Config) -> Vec<PathBuf> {
    [cfg.data.clone(), cfg.dir("library"), cfg.dir("models")].iter().filter_map(|p| std::fs::canonicalize(p).ok()).collect()
}

/// An absolute path as it really is, links resolved, also when its last parts do not exist yet.
fn resolved(path: &Path) -> Option<PathBuf> {
    if !path.is_absolute() || path.as_os_str().as_encoded_bytes().contains(&0)
        || path.components().any(|c| matches!(c, std::path::Component::ParentDir)) { return None; }
    let mut rest = Vec::new();
    let mut at = path;
    loop {
        if let Ok(real) = std::fs::canonicalize(at) { return Some(rest.iter().rev().fold(real, |p, part| p.join(part))); }
        rest.push(at.file_name()?);
        at = at.parent()?;
    }
}

/// A path a read-only argument may use.
pub(super) fn core_path_allowed(cfg: &Config, path: &str) -> bool {
    let Some(real) = resolved(Path::new(path)) else { return false };
    roots(cfg).iter().any(|r| real.starts_with(r)) && !private(cfg, &real)
}

/// Resolve a path within a specific directory. Its descendants must be ordinary path entries.
pub(super) fn scoped_path(root: &Path, path: &Path, allow_root: bool) -> Option<PathBuf> {
    let mut target = resolved(root)?;
    let relative = path.strip_prefix(root).or_else(|_| path.strip_prefix(&target)).ok()?;
    if !allow_root && relative.as_os_str().is_empty() { return None; }
    for part in relative.components() {
        let std::path::Component::Normal(name) = part else { return None };
        target.push(name);
        match std::fs::symlink_metadata(&target) {
            Ok(info) if !info.is_symlink() => {}
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            _ => return None,
        }
    }
    Some(target)
}

pub(super) fn data_subpath(cfg: &Config, name: &str, path: &Path, allow_root: bool) -> Option<PathBuf> {
    let root = cfg.data.join(name);
    // Staging directories are managed by the server. A link at their root would give their
    // permissions to a different directory, including when it points inside the data folder.
    if root.is_symlink() { return None; }
    let real_root = resolved(&root)?;
    for protected in ["library", "models", "app"] {
        let protected = cfg.dir(protected);
        let protected = std::fs::canonicalize(&protected).ok().or_else(|| resolved(&protected))?;
        if real_root.starts_with(&protected) || protected.starts_with(&real_root) { return None; }
    }
    scoped_path(&root, path, allow_root)
}

/// Whether every file path among a call's arguments stays inside the server's folders.
pub(super) fn paths_allowed(cfg: &Config, name: &str, args: &[Value]) -> bool {
    let text = |i: usize| args.get(i).and_then(Value::as_str).unwrap_or("");
    let json = |i: usize| serde_json::from_str::<Value>(text(i)).unwrap_or(Value::Null);
    let read = |i| core_path_allowed(cfg, text(i));
    let in_dir = |dir, path, allow_root| data_subpath(cfg, dir, Path::new(path), allow_root).is_some();
    let output = |path| in_dir("exports", path, false);
    match name {
        "tl_import_legacy_dir" | "tl_import_loose_zip" | "tl_import_pack_sealed" | "tl_pack_lock" | "tl_parse_bookmarks"
        | "tl_import_report" | "tl_import_duplicates" => read(0),
        "tl_db_snapshot" | "tl_export_backup" | "tl_export_backup_sealed" | "tl_export_diagnostics" => output(text(0)),
        "tl_update_download" => in_dir("exports", text(1), true),
        "tl_update_tidy" => in_dir("exports", text(0), true),
        "tl_share_stage" => in_dir("uploads", text(0), false),
        // a poster the web front end made of a video and uploaded
        "tl_store_poster" => in_dir("uploads", text(1), false),
        // a frame of a video, or a photo the core cannot decode, for the tagging queue (none: unreadable)
        "tl_tagging_frame" => text(1).is_empty() || in_dir("uploads", text(1), false),
        "tl_share_pack" => in_dir("uploads", text(0), false) && (output(text(1)) || in_dir("uploads", text(1), false)),
        "tl_thumbnail" | "tl_thumbnails_warm" => in_dir("cache", text(2), true),
        // a video's frame the web front end took and uploaded, made into its grid thumbnail
        "tl_thumbnail_store" => in_dir("uploads", text(2), false) && in_dir("cache", text(3), true),
        "tl_display_image" => read(0) && in_dir("cache", text(2), true),
        // a report names the folder its problem files are copied from
        "tl_import_export_issues" => read(0) && output(text(1)) && std::fs::read(text(0)).ok().and_then(|b| serde_json::from_slice::<Value>(&b).ok())
            .is_none_or(|r| r["source"].as_str().is_none_or(|s| core_path_allowed(cfg, s))),
        "tl_export_media" => {
            let args = json(0);
            output(args["out"].as_str().unwrap_or(""))
        }
        "tl_import_loose_dir" => {
            let args = json(0);
            let dir = args["dir"].as_str().unwrap_or("");
            let keep_to = args["keep_to"].as_str();
            if args["consume"].as_bool() == Some(true) || keep_to.is_some() {
                in_dir("uploads", dir, false) && keep_to.is_none_or(|p| in_dir("uploads", p, false))
            } else {
                core_path_allowed(cfg, dir)
            }
        }
        "tl_outbox_ask" => { let ask = json(0); ask["do"] != "bookmarks" || ask["path"].as_str().is_some_and(|p| core_path_allowed(cfg, p)) }
        "tl_ai_tag" => json(0)["image"].as_str().is_some_and(|p| core_path_allowed(cfg, p)),
        "tl_storage_usage" => json(0).as_array().is_none_or(|a| a.iter().all(|e|
            e["path"].as_str().filter(|p| !p.is_empty()).is_none_or(|p| core_path_allowed(cfg, p)))),
        "tl_storage_group" => json(1).as_array().is_none_or(|a| a.iter().all(|e|
            e["path"].as_str().filter(|p| !p.is_empty()).is_none_or(|p| core_path_allowed(cfg, p)))),
        "tl_delete_import_reports" => json(0)["reports"].as_array().is_some_and(|reports|
            reports.iter().all(|p| p.as_str().is_some_and(|p| core_path_allowed(cfg, p)))),
        _ => true,
    }
}

/// `path` resolved inside the server's folders, or None (outside them, or missing).
pub(super) fn inside_data(cfg: &Config, path: &str) -> Option<PathBuf> {
    let real = std::fs::canonicalize(file_path(path)).ok()?;
    (roots(cfg).iter().any(|r| real.starts_with(r)) && !private(cfg, &real)).then_some(real)
}

pub(super) fn file_path(path: &str) -> PathBuf {
    Path::new("/").join(path)
}

/// Internal application state is accessed through its own API.
fn private(cfg: &Config, p: &Path) -> bool {
    resolved(&cfg.dir("app")).is_some_and(|app| p.starts_with(app))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::files::library_file;
    use crate::tests::{config, data_dir};
    use serde_json::json;

    #[test]
    fn calls_of_the_core_stay_inside_the_data_folder() {
        let dir = data_dir();
        let cfg = config(&dir);
        let p = |s: &str| dir.join(s).to_string_lossy().into_owned();
        assert!(paths_allowed(&cfg, "tl_export_backup", &[json!(p("exports/new/a.tlpack"))]));
        assert!(paths_allowed(&cfg, "tl_import_pack_sealed", &[json!(p("uploads/1/a.tlpack")), json!(""), json!("")]));
        assert!(paths_allowed(&cfg, "tl_stats", &[]));
        assert!(!paths_allowed(&cfg, "tl_export_backup", &[json!("/etc/x.tlpack")]));
        assert!(!paths_allowed(&cfg, "tl_export_backup", &[json!(p("exports/../../x"))]));
        assert!(!paths_allowed(&cfg, "tl_db_snapshot", &[json!(p("app/auth.json"))]));
        assert!(!paths_allowed(&cfg, "tl_update_download", &[json!("{}"), json!("/root/.ssh")]));
        assert!(!paths_allowed(&cfg, "tl_import_loose_dir", &[json!(json!({ "dir": p("app") }).to_string())]));
        assert!(!paths_allowed(&cfg, "tl_export_media", &[json!(json!({ "media_ids": [], "out": "/tmp/x" }).to_string())]));
        std::fs::write(dir.join("exports/r.json"), json!({ "source": p("app") }).to_string()).unwrap();
        assert!(!paths_allowed(&cfg, "tl_import_export_issues", &[json!(p("exports/r.json")), json!(p("exports/o.zip"))]));
        // refused writes make nothing, and the top folders cannot be deleted
        let outside = std::env::temp_dir().join(format!("tl-outside-{:08x}", rand::random::<u32>()));
        assert!(library_file(&cfg, &outside.join("a/b"), "downloads.queue.json").is_none());
        assert!(!outside.exists());
        assert!(!paths_allowed(&cfg, "tl_export_backup", &[json!(p("library/library.sqlite"))]));
        assert!(!paths_allowed(&cfg, "tl_thumbnail", &[json!("media"), json!(256), json!(p("library"))]));
        assert!(!paths_allowed(&cfg, "tl_share_stage", &[json!(p("library"))]));
        assert!(!paths_allowed(&cfg, "tl_import_loose_dir", &[json!(json!({ "dir": p("library/blobs"), "consume": true }).to_string())]));
        assert!(paths_allowed(&cfg, "tl_import_loose_dir", &[json!(json!({ "dir": p("uploads/share"), "consume": true }).to_string())]));
        // the download queue reads a file of bookmarks too
        std::fs::write(dir.join("uploads/b.json"), "[]").unwrap();
        let bookmarks = |path: String| [json!(json!({ "do": "bookmarks", "path": path }).to_string())];
        assert!(paths_allowed(&cfg, "tl_outbox_ask", &bookmarks(p("uploads/b.json"))));
        assert!(!paths_allowed(&cfg, "tl_outbox_ask", &bookmarks("/etc/passwd".into())));
        assert!(!paths_allowed(&cfg, "tl_outbox_ask", &bookmarks(p("app/secrets.json"))));
        assert!(paths_allowed(&cfg, "tl_outbox_ask", &[json!(json!({ "do": "start" }).to_string())]));
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn scoped_paths_refuse_symlinks_even_inside_the_data_folder() {
        let dir = data_dir();
        let cfg = config(&dir);
        let link = dir.join("exports/link");
        std::os::unix::fs::symlink(dir.join("library"), &link).unwrap();
        assert!(data_subpath(&cfg, "exports", &link.join("library.sqlite"), false).is_none());
        assert!(data_subpath(&cfg, "exports", &dir.join("exports/../library"), false).is_none());
        std::fs::remove_dir(dir.join("uploads")).unwrap();
        std::os::unix::fs::symlink(dir.join("library"), dir.join("uploads")).unwrap();
        assert!(data_subpath(&cfg, "uploads", &dir.join("uploads"), true).is_none());
        std::fs::remove_dir_all(dir).unwrap();
    }
}
