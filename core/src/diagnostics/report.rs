//! What an export holds. `preview` and `export` are the same files, so what the user reads before
//! exporting is what gets exported. Every log is cleaned once more here: an app's own log and
//! lines of older versions were written without it.
use crate::library::{Library, TempFile};
use crate::record::{scrub_json, scrub_to};
use serde_json::{json, Value};
use std::fs::{self, File};
use std::io::Write;
use std::path::Path;

const LOGS: [&str; 6] = ["app.1.log", "app.log", "windows.log.1", "windows.log", "diagnostics.1.log", "diagnostics.log"];
/// A stack trace is long; a line that is longer than this is not one.
const LINE: usize = 8000;
const CRASH: usize = 4 << 20;

fn clean_line(l: &str) -> String {
    match serde_json::from_str::<Value>(l) {
        Ok(mut v) if v.is_object() => { scrub_json(&mut v, LINE); v.to_string() }
        _ => scrub_to(l, LINE),
    }
}

/// Numbers-only summary of the saved import records.
fn import_summary(lib: &Library) -> Value {
    let mut out = vec![];
    for (file, ms, source, _) in crate::import::reports(lib) {
        let Ok(r) = crate::import::load_report(Path::new(&file)) else { continue };
        let mut by: std::collections::BTreeMap<String, usize> = Default::default();
        for i in &r.issues { *by.entry(i.category.clone()).or_default() += 1; }
        let kind = if source.contains("/Shares/") { "share" } else if source.ends_with(".zip") || source.ends_with(".tlpack") { "archive" } else { "folder" };
        out.push(json!({ "at_ms": ms, "source_kind": kind, "entries": r.entries, "new_media": r.new_media,
            "duplicates": r.duplicate_media, "posts": r.posts, "issues_by_category": by }));
    }
    Value::Array(out)
}

/// The database's health, over a connection of its own: a large one takes seconds to check, and
/// the app goes on meanwhile.
fn database(lib: &Library) -> anyhow::Result<Value> {
    let file = lib.dir.join("library.sqlite");
    let c = rusqlite::Connection::open_with_flags(&file, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY | rusqlite::OpenFlags::SQLITE_OPEN_NO_MUTEX)?;
    let number = |q: &str| c.query_row(q, [], |r| r.get::<_, i64>(0));
    let check: Vec<String> = c.prepare("PRAGMA quick_check(20)")?.query_map([], |r| r.get(0))?.collect::<Result<_, _>>()?;
    let tables: Vec<String> = c.prepare("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name")?.query_map([], |r| r.get(0))?.collect::<Result<_, _>>()?;
    let mut rows = serde_json::Map::new();
    for t in tables { let n = number(&format!("SELECT count(*) FROM \"{t}\""))?; rows.insert(t, n.into()); }
    let size = |n: &str| fs::metadata(lib.dir.join(n)).map_or(0, |m| m.len());
    Ok(json!({ "schema": number("PRAGMA user_version")?, "check": check, "rows": rows,
        "indexes": number("SELECT count(*) FROM sqlite_master WHERE type='index'")?,
        "bytes": size("library.sqlite"), "wal_bytes": size("library.sqlite-wal"),
        "page_size": number("PRAGMA page_size")?, "free_pages": number("PRAGMA freelist_count")? }))
}

/// The last 500 operations and problems of the core and the app, oldest first.
fn recent(logs: &[(String, Vec<u8>)]) -> Value {
    let mut all: Vec<Value> = logs.iter().filter(|(n, _)| n != "windows.log" && n != "windows.log.1")
        .flat_map(|(_, b)| String::from_utf8_lossy(b).lines().filter_map(|l| serde_json::from_str::<Value>(l).ok()).collect::<Vec<_>>())
        .filter(|v| v.get("op").is_some() || v["level"] != "info").collect();
    let t = |v: &Value| v["t"].as_f64().unwrap_or(0.0);
    all.sort_by(|a, b| t(a).total_cmp(&t(b)));
    let from = all.len().saturating_sub(500);
    Value::Array(all.split_off(from))
}

fn files(lib: &Library, app_info: &str) -> anyhow::Result<Vec<(String, Vec<u8>)>> {
    let dir = lib.dir.join("logs");
    let mut out: Vec<(String, Vec<u8>)> = vec![];
    for f in LOGS {
        if let Ok(b) = fs::read(dir.join(f)) {
            let text = String::from_utf8_lossy(&b).lines().map(|l| clean_line(l) + "\n").collect::<String>();
            out.push((f.into(), text.into_bytes()));
        }
    }
    let recent = recent(&out);
    if let Ok(rd) = fs::read_dir(dir.join("crashes")) {
        let mut crashes: Vec<_> = rd.filter_map(|e| e.ok()).map(|e| e.path()).filter(|p| p.is_file()).collect();
        crashes.sort();
        for p in crashes.iter().rev().take(40) {
            if let (Some(n), Ok(b)) = (p.file_name().and_then(|n| n.to_str()), fs::read(p)) {
                out.push((format!("crashes/{n}"), scrub_to(&String::from_utf8_lossy(&b), CRASH).into_bytes()));
            }
        }
    }
    let mut app: Value = serde_json::from_str(app_info).unwrap_or(json!({ "raw": app_info }));
    scrub_json(&mut app, 400);
    let (stats, counts) = { let s = lib.db().stats()?; (s, lib.counts()) };
    let mut environment = json!({
        "app": app, "core_version": env!("CARGO_PKG_VERSION"), "commit": option_env!("GITHUB_SHA"),
        "os": std::env::consts::OS, "arch": std::env::consts::ARCH, "cores": std::thread::available_parallelism().map_or(0, |n| n.get()),
        "debug_build": cfg!(debug_assertions), "heif": cfg!(feature = "heif"), "language": crate::i18n::language(),
        "free_bytes": crate::storage::free_space(&lib.dir) });
    if let Some(o) = environment.as_object_mut() { o.retain(|_, v| !v.is_null()); }
    let database = database(lib).unwrap_or_else(|e| json!({ "code": super::code::of(&e), "error": crate::record::scrub(&format!("{e:#}")) }));
    let summary = json!({ "library": counts, "stats": stats,
        "download_jobs": { "pending": stats.pending_jobs, "failed": stats.failed_jobs }, "import_records": import_summary(lib) });
    for (n, v) in [("environment.json", environment), ("summary.json", summary), ("database.json", database), ("recent-operations.json", recent)] {
        out.push((n.into(), serde_json::to_vec_pretty(&v)?));
    }
    out.push((tr!("readme.name"), tr!("diag.readme").into_bytes()));
    Ok(out)
}

/// The files an export would hold, with their text (a long one's end).
pub fn preview(lib: &Library, app_info: &str) -> anyhow::Result<Value> {
    const SHOWN: usize = 100_000;
    Ok(files(lib, app_info)?.into_iter().map(|(name, b)| {
        let text = String::from_utf8_lossy(&b);
        let n = text.chars().count();
        json!({ "name": name, "bytes": b.len(), "text": text.chars().skip(n.saturating_sub(SHOWN)).collect::<String>(), "cut": n > SHOWN })
    }).collect())
}

/// Writes the diagnostics ZIP; returns how many files it holds.
pub fn export(lib: &Library, out: &Path, app_info: &str) -> anyhow::Result<usize> {
    let mut files = files(lib, app_info)?;
    // the id names this export in an issue, without saying whose it is
    let manifest = json!({ "format": 1, "id": format!("TS-{:08X}", rand::random::<u32>()),
        "files": files.iter().map(|(n, b)| json!({ "name": n, "bytes": b.len() })).collect::<Vec<_>>() });
    files.push(("manifest.json".into(), serde_json::to_vec_pretty(&manifest)?));
    let tmp = out.with_extension(format!("{:016x}.zip.partial", rand::random::<u64>()));
    let file = File::create_new(&tmp)?;
    let _cleanup = TempFile(tmp.clone());
    let mut z = zip::ZipWriter::new(std::io::BufWriter::new(file));
    for (name, bytes) in &files {
        z.start_file(name.as_str(), zip::write::SimpleFileOptions::default())?;
        z.write_all(bytes)?;
    }
    z.finish()?.flush()?;
    fs::rename(&tmp, out)?;
    Ok(files.len())
}
