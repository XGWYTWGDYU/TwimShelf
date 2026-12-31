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

/// The web build's functions that take no file or folder of the disk, in their arguments or in the
/// JSON of them. Every other function is refused unless `paths_allowed` checks its paths, so one
/// the core adds that takes a path cannot be called with any path before it is checked here
/// (`tests::every_function_that_takes_a_path_is_checked`).
pub(super) const NO_PATHS: &[&str] = &[
    "tl_fx_api_url", "tl_set_language", "tl_set_app_name", "tl_thumbnail_items", "tl_feed",
    "tl_feed_packed", "tl_download_start", "tl_download_status", "tl_post_links", "tl_activity",
    "tl_outbox", "tl_download_cancel", "tl_set_cookies", "tl_tag", "tl_untag", "tl_all_tags",
    "tl_stats", "tl_report_thumbnail_failed", "tl_model_catalog", "tl_model_source",
    "tl_set_model_source", "tl_hub_device", "tl_hub_search", "tl_hub_repo", "tl_hub_install",
    "tl_secret_key", "tl_secret_seal", "tl_secret_open", "tl_update_check", "tl_update_progress",
    "tl_wipe", "tl_sync_new_account", "tl_sync_start", "tl_sync_status", "tl_sync_restart_listener",
    "tl_sync_pair_begin", "tl_sync_pair_cancel", "tl_sync_join", "tl_sync_with", "tl_sync_reset",
    "tl_originals_away", "tl_offload_status", "tl_offload_switch", "tl_offload_set_policy",
    "tl_offload_run", "tl_media_ensure", "tl_media_ensure_status", "tl_media_ensure_cancel",
    "tl_media_hold", "tl_media_used", "tl_media_view_path", "tl_model_status", "tl_model_cancel",
    "tl_models_installed", "tl_models_interrupted", "tl_model_delete", "tl_ai_pending",
    "tl_ai_failures", "tl_ai_failures_clear", "tl_setting", "tl_set_setting", "tl_ai_counts",
    "tl_epoch", "tl_ai_apply", "tl_sync_peer_models", "tl_sync_pull_model", "tl_trash",
    "tl_trash_restore", "tl_trash_purge", "tl_trash_empty", "tl_trash_list", "tl_trash_keep_days",
    "tl_set_trash_keep_days", "tl_trash_expire", "tl_report_bad", "tl_repair", "tl_import_status",
    "tl_import_reports", "tl_rename_tag", "tl_media_tags", "tl_folders", "tl_delete_tag",
    "tl_remove_ai_tags", "tl_folder_overview", "tl_media_folders", "tl_create_folder",
    "tl_delete_folder", "tl_rename_folder", "tl_folder_add", "tl_folder_remove", "tl_record",
    "tl_diagnostics_preview", "tl_tag_to_folder", "tl_check_cookies", "tl_cookies_list",
    "tl_cookie_save", "tl_cookie_delete", "tl_export_status", "tl_export_cancel", "tl_post_scope",
    "tl_bin_snapshot", "tl_action", "tl_action_undo", "tl_download_stop", "tl_download_resume",
    "tl_download_failures", "tl_download_retry", "tl_download_forget", "tl_media_sizes_filling",
    "tl_thumbnails_warm_cancel", "tl_discovery_start", "tl_discovery_status",
    "tl_discovery_changed", "tl_discovery_rediscover", "tl_discovery_stop", "tl_ext_pair_begin",
    "tl_ext_pair_cancel", "tl_ext_clients", "tl_ext_remove", "tl_ext_managed_status",
    "tl_ext_managed_check", "tl_ext_managed_install", "tl_ext_take_open_settings", "tl_ai_cancel",
    "tl_tagging_control", "tl_tagging_status", "tl_ai_service_models", "tl_ai_services",
    "tl_ai_service_save", "tl_ai_service_check", "tl_ai_service_remove", "tl_ai_prompt",
    "tl_ai_prompt_save", "tl_ai_tagger", "tl_ai_default_prompt", "tl_search", "tl_search_suggest",
    "tl_ai_hardware", "tl_ai_cuda_offer", "tl_ai_cuda_install", "tl_ai_cuda_remove", "tl_ai_unload",
];

/// Whether every file path among a call's arguments stays inside the server's folders. A function
/// neither checked here nor in `NO_PATHS` is refused.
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
        // clearing the thumbnails and the cache by the core's rule (`storage::clear`: a running grid's
        // folders and a cache file in use stay), and only in the server's cache folder; the bin has no place
        "tl_storage_clear" => json(0).as_array().is_some_and(|keys| keys.iter().all(|k| matches!(k.as_str(), Some("thumbnails" | "cache" | "bin"))))
            && json(1).as_array().is_some_and(|a| a.iter().all(|e|
                matches!(e["key"].as_str(), Some("thumbnails" | "cache")) && e["path"].as_str().is_some_and(|p| in_dir("cache", p, false)))),
        "tl_delete_import_reports" => json(0)["reports"].as_array().is_some_and(|reports|
            reports.iter().all(|p| p.as_str().is_some_and(|p| core_path_allowed(cfg, p)))),
        // the server's own models folder, which `main::call` puts in place of the client's
        "tl_set_models_dir" => text(0) == cfg.dir("models").to_string_lossy(),
        _ => NO_PATHS.contains(&name),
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
        // storage is cleared only in the cache folder (thumbnails and cache), the bin without a place
        let clear = |keys: Value, places: Value| [json!(keys.to_string()), json!(places.to_string())];
        assert!(paths_allowed(&cfg, "tl_storage_clear", &clear(json!(["thumbnails"]), json!([{ "key": "thumbnails", "path": p("cache/256") }]))));
        assert!(paths_allowed(&cfg, "tl_storage_clear", &clear(json!(["cache"]), json!([{ "key": "cache", "path": p("cache/fonts") }]))));
        assert!(paths_allowed(&cfg, "tl_storage_clear", &clear(json!(["bin"]), json!([]))));
        assert!(!paths_allowed(&cfg, "tl_storage_clear", &clear(json!(["cache"]), json!([{ "key": "cache", "path": p("cache") }]))), "not the cache folder itself");
        assert!(!paths_allowed(&cfg, "tl_storage_clear", &clear(json!(["cache"]), json!([{ "key": "cache", "path": p("library") }]))));
        assert!(!paths_allowed(&cfg, "tl_storage_clear", &clear(json!(["cache"]), json!([{ "key": "cache", "path": "/etc" }]))));
        assert!(!paths_allowed(&cfg, "tl_storage_clear", &clear(json!(["libraryOther"]), json!([{ "key": "libraryOther", "path": p("uploads") }]))));
        assert!(!paths_allowed(&cfg, "tl_storage_clear", &clear(json!(["cache"]), json!("nonsense"))));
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

    /// A parameter of the core's that names a file or folder of the disk, by its name in the header
    /// (`folder` is a folder of the library, not of the disk).
    fn names_a_file(param: &str) -> bool {
        param.split('_').any(|w| matches!(w, "path" | "dir" | "file" | "out" | "report" | "zip" | "image" | "picture"))
    }

    /// The web build's functions (`dispatch::NAMES`) and their parameters' names, as
    /// core/include/tl_core.h declares them.
    fn web_functions() -> Vec<(String, Vec<String>)> {
        let header = std::fs::read_to_string(concat!(env!("CARGO_MANIFEST_DIR"), "/../core/include/tl_core.h")).unwrap();
        let last_word = |s: &str| s.rsplit(|c: char| !(c.is_ascii_alphanumeric() || c == '_')).next().unwrap_or("").to_string();
        header.lines().filter_map(|line| {
            let (head, rest) = line.split_once('(')?;
            let name = last_word(head);
            if !crate::dispatch::NAMES.contains(&name.as_str()) { return None; }
            let params = rest.split_once(')')?.0.split(',').map(str::trim).filter(|p| !p.is_empty() && *p != "void").map(last_word).collect();
            Some((name, params))
        }).collect()
    }

    /// A function that takes a path is refused one outside the data folder: a new one is checked
    /// here before the web front end can call it.
    #[test]
    fn every_function_that_takes_a_path_is_checked() {
        let dir = data_dir();
        let cfg = config(&dir);
        let functions = web_functions();
        assert_eq!(functions.len(), crate::dispatch::NAMES.len(), "every function of the web build is in the header");
        for (name, params) in functions.iter().filter(|(_, params)| params.iter().any(|p| names_a_file(p))) {
            assert!(!NO_PATHS.contains(&name.as_str()), "{name} takes a path: check it in paths_allowed, not in NO_PATHS");
            assert!(!paths_allowed(&cfg, name, &vec![json!("/etc/passwd"); params.len()]), "{name} takes a path outside the data folder");
        }
        std::fs::remove_dir_all(dir).unwrap();
    }

    /// Every function of the web build is one that takes no path, one whose paths are checked, or
    /// one only the server calls: a new one is placed in one of them, or the page cannot call it.
    #[test]
    fn every_function_of_the_web_build_is_placed() {
        // paths inside a JSON argument, checked in paths_allowed (the header cannot tell them)
        const PATHS_IN_JSON: &[&str] = &["tl_export_media", "tl_outbox_ask", "tl_storage_usage", "tl_storage_group", "tl_storage_clear",
            "tl_import_loose_dir", "tl_delete_import_reports", "tl_ai_tag"];
        for (name, params) in web_functions() {
            let name = name.as_str();
            assert!(params.iter().any(|p| names_a_file(p)) || NO_PATHS.contains(&name) || PATHS_IN_JSON.contains(&name)
                || crate::SET_BY_SERVER.contains(&name), "{name}: add it to NO_PATHS, or check its paths in paths_allowed");
        }
        for name in NO_PATHS { assert!(crate::dispatch::NAMES.contains(name), "{name} is not a function of the web build"); }
        let dir = data_dir();
        let cfg = config(&dir);
        assert!(!paths_allowed(&cfg, "tl_not_known_here", &[json!(dir.join("exports/a").to_string_lossy())]));
        assert!(paths_allowed(&cfg, "tl_set_models_dir", &[json!(cfg.dir("models").to_string_lossy())]));
        assert!(!paths_allowed(&cfg, "tl_set_models_dir", &[json!(dir.join("exports").to_string_lossy())]));
        std::fs::remove_dir_all(dir).unwrap();
    }
}
