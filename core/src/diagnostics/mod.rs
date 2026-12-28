//! The diagnostics module: keeps what the core and the apps report (`record`) in the library's
//! logs, and collects it for the user to look at and export. Nothing is ever sent anywhere, and
//! nothing in it is library content: no media, post text, tag names or file names.
//!
//! The core works without it (Cargo feature `diagnostics`): it only knows `record`.
mod code;
mod report;
pub use report::{export, preview};

use crate::record::{scrub_to, Event, Level};
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

const CORE_LOG: &str = "diagnostics.log";
/// What the apps report, a line each: {"t", "level", "cat", "msg"}.
const APP_LOG: &str = "app.log";

struct State { dir: Option<PathBuf>, waiting: Vec<String> }
static STATE: Mutex<State> = Mutex::new(State { dir: None, waiting: vec![] });
fn state() -> std::sync::MutexGuard<'static, State> { STATE.lock().unwrap_or_else(|e| e.into_inner()) }

fn now() -> f64 { std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0.0, |d| d.as_millis() as f64 / 1000.0) }
fn logs(library: &Path) -> PathBuf { library.join("logs") }

/// Starts listening. `library`: where the apps' lines and panics go from now on.
pub fn start(library: &Path) {
    crate::record::listen(write_event);
    let waiting = { let mut s = state(); s.dir = Some(library.into()); std::mem::take(&mut s.waiting) };
    for l in waiting { append_capped(&logs(library).join(APP_LOG), &l); }
    install_panic_hook();
}

fn write_event(e: &Event) {
    let mut line = serde_json::json!({ "t": now(), "level": e.level.name(), "module": e.module, "event": e.name });
    let mut put = |k: &str, v: serde_json::Value| { line[k] = v; };
    if let Some(op) = e.op { put("op", op.into()); }
    if let Some(p) = e.parent { put("parent", p.into()); }
    if let Some(t) = e.took { put("ms", (t.as_millis() as u64).into()); }
    if let Some(err) = e.error { put("code", code::of(err).into()); }
    put("data", e.data.clone());
    append_capped(&logs(e.dir).join(CORE_LOG), &line.to_string());
}

/// A line from the app itself (an error of its interface, say). Before a library is open it waits.
pub fn from_app(level: &str, area: &str, message: &str) {
    let line = serde_json::json!({ "t": now(), "level": Level::from_name(level).name(), "cat": scrub_to(area, 40), "msg": scrub_to(message, 2000) }).to_string();
    let dir = {
        let mut s = state();
        if s.dir.is_none() && s.waiting.len() < 200 { s.waiting.push(line.clone()); }
        s.dir.clone()
    };
    if let Some(d) = dir { append_capped(&logs(&d).join(APP_LOG), &line); }
}

/// Records every panic of the core (the app keeps running: the FFI turns panics into errors),
/// then runs the default hook.
fn install_panic_hook() {
    static ONCE: std::sync::Once = std::sync::Once::new();
    ONCE.call_once(|| {
        let default = std::panic::take_hook();
        std::panic::set_hook(Box::new(move |info| {
            // not `state()`: a panic must never wait for a lock
            let dir = STATE.try_lock().ok().and_then(|s| s.dir.clone());
            if let Some(d) = dir {
                let msg = info.payload().downcast_ref::<&str>().map(|s| s.to_string())
                    .or_else(|| info.payload().downcast_ref::<String>().cloned()).unwrap_or_default();
                let at = info.location().map(|l| format!("{}:{}", l.file(), l.line())).unwrap_or_default();
                let thread = std::thread::current().name().unwrap_or("?").to_string();
                crate::record::event(&d, Level::Error, "core", "panic", serde_json::json!({ "message": msg, "at": at, "thread": thread }));
            }
            default(info);
        }));
    });
}

/// Appends a line to a log; past 2 MB the file becomes `<name>.1.log` (replacing the older one),
/// so every log stays under 4 MB in all.
fn append_capped(path: &Path, line: &str) {
    static WRITING: Mutex<()> = Mutex::new(());
    let _one = WRITING.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(d) = path.parent() { let _ = fs::create_dir_all(d); }
    if fs::metadata(path).map_or(false, |m| m.len() > 2 << 20) {
        let _ = fs::rename(path, path.with_extension("1.log"));
    }
    if let Ok(mut f) = fs::OpenOptions::new().create(true).append(true).open(path) { let _ = f.write_all(format!("{line}\n").as_bytes()); }
}
