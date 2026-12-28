//! What the core says about its own work: events and operations, for whoever listens. The core
//! only calls this; the listener (`diagnostics`, a module a build may leave out) registers itself
//! with `listen`. With no listener every call here does nothing.
//!
//! Text is cleaned (`scrub`) before a listener sees it, so no listener can keep what names the
//! user's content: links, paths, file names, ids, addresses.
use serde_json::Value;
use std::cell::RefCell;
use std::future::Future;
use std::path::{Path, PathBuf};
use std::sync::{Arc, OnceLock};
use std::time::{Duration, Instant};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Level { Info, Warn, Error }
impl Level {
    pub fn name(self) -> &'static str { match self { Self::Info => "info", Self::Warn => "warn", Self::Error => "error" } }
    pub fn from_name(s: &str) -> Self { match s { "error" => Self::Error, "warn" => Self::Warn, _ => Self::Info } }
}

pub struct Event<'a> {
    /// The library it happened in.
    pub dir: &'a Path,
    pub level: Level,
    pub module: &'a str,
    pub name: &'a str,
    /// The operation it belongs to, and the one that operation is part of.
    pub op: Option<&'a str>,
    pub parent: Option<&'a str>,
    pub took: Option<Duration>,
    pub error: Option<&'a anyhow::Error>,
    /// Numbers and causes, already cleaned.
    pub data: Value,
}

static LISTENER: OnceLock<fn(&Event)> = OnceLock::new();
/// Registers the one listener (the first stays).
pub fn listen(f: fn(&Event)) { let _ = LISTENER.set(f); }

thread_local!(static CURRENT: RefCell<Option<Arc<str>>> = const { RefCell::new(None) });
fn current() -> Option<Arc<str>> { CURRENT.with(|c| c.borrow().clone()) }

/// One event, in the operation running on this thread.
pub fn event(dir: &Path, level: Level, module: &str, name: &str, mut data: Value) {
    let Some(f) = LISTENER.get() else { return };
    scrub_json(&mut data, 200);
    f(&Event { dir, level, module, name, op: current().as_deref(), parent: None, took: None, error: None, data });
}

/// Which of its outcomes an operation is worth a line for.
#[derive(Clone, Copy, PartialEq)]
pub enum Keep { StartAndEnd, End, Failure }

/// One piece of work from its start to its end, under an id that every event inside it carries.
/// Dropped before it ended (stopped, or a panic), it is recorded as interrupted.
pub struct Op { dir: PathBuf, module: &'static str, name: &'static str, id: Arc<str>, parent: Option<Arc<str>>, started: Instant, keep: Keep, ended: bool }

pub fn begin(dir: &Path, module: &'static str, name: &'static str, keep: Keep) -> Op {
    let op = Op { dir: dir.into(), module, name, id: format!("{:08x}", rand::random::<u32>()).into(), parent: current(), started: Instant::now(), keep, ended: false };
    if keep == Keep::StartAndEnd { op.say(Level::Info, None, None, serde_json::json!({ "state": "start" })); }
    op
}

struct Entered(Option<Arc<str>>);
impl Drop for Entered { fn drop(&mut self) { CURRENT.with(|c| *c.borrow_mut() = self.0.take()); } }

impl Op {
    fn say(&self, level: Level, took: Option<Duration>, error: Option<&anyhow::Error>, data: Value) {
        let Some(f) = LISTENER.get() else { return };
        f(&Event { dir: &self.dir, level, module: self.module, name: self.name, op: Some(&self.id), parent: self.parent.as_deref(), took, error, data });
    }
    fn enter(&self) -> Entered { Entered(CURRENT.with(|c| c.borrow_mut().replace(self.id.clone()))) }
    fn end<T>(mut self, r: &anyhow::Result<T>) {
        self.ended = true;
        let took = Some(self.started.elapsed());
        match r {
            Ok(_) if self.keep == Keep::Failure => {}
            Ok(_) => self.say(Level::Info, took, None, serde_json::json!({ "state": "done" })),
            Err(e) => self.say(Level::Error, took, Some(e), serde_json::json!({ "state": "failed", "error": scrub(&format!("{e:#}")) })),
        }
    }
    pub fn run<T>(self, f: impl FnOnce() -> anyhow::Result<T>) -> anyhow::Result<T> {
        let r = { let _in = self.enter(); f() };
        self.end(&r);
        r
    }
    /// `run` for async work: the id is this work's on whichever thread it is polled.
    pub async fn run_async<T>(self, f: impl Future<Output = anyhow::Result<T>>) -> anyhow::Result<T> {
        let mut f = std::pin::pin!(f);
        let r = std::future::poll_fn(|cx| { let _in = self.enter(); f.as_mut().poll(cx) }).await;
        self.end(&r);
        r
    }
}
impl Drop for Op {
    fn drop(&mut self) {
        if !self.ended { self.say(Level::Warn, Some(self.started.elapsed()), None, serde_json::json!({ "state": "interrupted" })); }
    }
}

/// Error text for logs and for lists of problems: what names the user's content becomes a
/// placeholder, at most 200 characters.
pub fn scrub(s: &str) -> String { scrub_to(s, 200) }

pub fn scrub_to(s: &str, cap: usize) -> String {
    static R: OnceLock<[regex::Regex; 7]> = OnceLock::new();
    let r = R.get_or_init(|| [
        // links, of any scheme
        r#"(?i)\b[a-z][a-z0-9+.-]{1,15}://[^\s)"']+"#,
        // Windows paths (C:\, C:/, \\server), with the spaces a folder's name can have
        r#"(?i)(?:(?-u:\b)[a-z]:(?:\\|/)|\\\\)[^\s"'<>|:]*(?: [^"'<>|:\\\n]{0,60}\\[^\s"'<>|:]*)*"#,
        // absolute and home-relative paths
        r#"(?:~|/(?:Users|home|root|private|var|tmp|Volumes|mnt|media|data|storage|sdcard|srv))/[^\s)"':]*(?: [^"':\n/]{0,60}/[^\s)"':]*)*"#,
        r#"(?i)[^\s/\\"'“”「」<>]+\.(?:jpe?g|png|gif|webp|heic|heif|avif|mp4|mov|m4v|webm|zip|tlpack)(?-u:\b)"#,
        // post and account numbers, content hashes, tokens; @names; addresses in the network
        r"(?-u:\b)(?:\d{15,20}|[0-9a-fA-F]{32,})(?-u:\b)",
        r"@[A-Za-z0-9_]{2,}",
        r"(?-u:\b)(?:\d{1,3}\.){3}\d{1,3}(?-u:\b)",
    ].map(|p| regex::Regex::new(p).unwrap()));
    let with = [tr!("diag.link"), tr!("diag.path2"), tr!("diag.path2"), tr!("diag.file"), "<id>".into(), "<id>".into(), "<addr>".into()];
    let mut out = s.to_string();
    for (r, w) in r.iter().zip(&with) {
        if let std::borrow::Cow::Owned(o) = r.replace_all(&out, regex::NoExpand(w)) { out = o; }
    }
    if out.chars().nth(cap).is_some() { out = out.chars().take(cap).collect(); }
    out
}

/// Every text in a value, cleaned.
pub fn scrub_json(v: &mut Value, cap: usize) {
    match v {
        Value::String(s) => *s = scrub_to(s, cap),
        Value::Array(a) => a.iter_mut().for_each(|v| scrub_json(v, cap)),
        Value::Object(o) => o.values_mut().for_each(|v| scrub_json(v, cap)),
        _ => {}
    }
}

#[cfg(test)]
mod tests {
    use super::scrub;
    #[test]
    fn scrub_keeps_the_cause_and_drops_what_names_content() {
        for (from, to) in [
            ("error sending request for url (https://api.fxtwitter.com/a/status/123): timeout", "error sending request for url (<链接>): timeout"),
            ("no links", "no links"),
            (r"open C:\Users\Zhang San\TwimShelf\library.sqlite: denied", "open <路径>: denied"),
            (r"at X in C:\src\a.cs:line 3", "at X in <路径>:line 3"),
            (r"\\nas\share\x failed", "<路径> failed"),
            ("cannot read /mnt/My Disk/Lib/a: gone", "cannot read <路径>: gone"),
            ("帖子1234567890123456789 of @someone at 10.20.30.40:4000", "帖子<id> of <id> at <addr>:4000"),
            ("猫.jpg is not media", "<文件名> is not media"),
            ("core/src/ffi.rs:12 took 4000 ms", "core/src/ffi.rs:12 took 4000 ms"),
        ] { assert_eq!(scrub(from), to); }
        assert_eq!(scrub(&"a".repeat(64)), "<id>");
    }
}
