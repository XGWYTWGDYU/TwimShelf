//! Tagging on the server: which model tags new media, and whether it does so by itself, kept in
//! `app/tagger.json` for every page. The queue itself is the core's (`tl_core::tagging`); here is what
//! an app adds to it: finding the model (with a service's key, from the secrets) and looking every
//! 15 seconds for media to tag, with or without a page open.
use crate::{Config, Shared};
use axum::extract::State;
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use axum::Json;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::sync::Mutex;
use std::time::Duration;
use tl_core::ai::{self, services::Service};

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Choice {
    /// The tagger's id (empty: none).
    model: String,
    /// New media are tagged by themselves.
    auto: bool,
}
impl Default for Choice { fn default() -> Self { Choice { model: String::new(), auto: true } } }

static FILE: Mutex<()> = Mutex::new(());

fn path(cfg: &Config) -> std::path::PathBuf { cfg.dir("app").join("tagger.json") }

/// None until a page has said it: earlier versions kept it in each browser, where automatic tagging
/// may be off, so nothing starts before that is known.
fn read(cfg: &Config) -> Option<Choice> { serde_json::from_slice(&std::fs::read(path(cfg)).ok()?).ok() }

fn update(cfg: &Config, f: impl FnOnce(&mut Choice)) -> anyhow::Result<Choice> {
    let _one = FILE.lock().unwrap_or_else(|e| e.into_inner());
    let old = read(cfg);
    let mut new = old.clone().unwrap_or_default();
    f(&mut new);
    if old.as_ref() != Some(&new) { crate::secrets::write_atomic(&path(cfg), &serde_json::to_vec(&new)?)?; }
    Ok(new)
}

/// The services the account's devices share.
fn services() -> Vec<Service> { tl_core::library::current().map(|l| ai::services::list(&l.db())).unwrap_or_default() }

/// The key of a service, only for the address it was entered for: the list of services syncs, so
/// another device can change an address, and the key must not follow it there.
fn key(cfg: &Config, s: &Service) -> Option<String> {
    let [key, origin] = cfg.secrets.read([format!("ai.key.{}", s.id).as_str(), format!("ai.keyorigin.{}", s.id).as_str()]).ok()?;
    let here = ai::external::endpoint(&s.url, "models").ok()?.origin();
    let bound = reqwest::Url::parse(&origin?).ok()?.origin();
    if bound == here { key } else { None }
}

/// The model of this id as the core takes it, and its name.
fn resolve(cfg: &Config, id: &str) -> Option<(Value, String)> {
    if let Some(s) = services().into_iter().find(|s| s.id == id) {
        let title = s.view().title;
        return Some((json!({ "kind": "external", "id": s.id, "url": s.url, "model": s.model, "key": key(cfg, &s) }), title));
    }
    let dir = cfg.dir("models");
    let m = ai::models::installed(&dir).into_iter().find(|m| m.id == id && m.vision && m.format == "gguf")?;
    let h = ai::hardware(&dir);
    if !h.engine || h.gpus.is_empty() { return None; }
    let m = serde_json::to_value(&m).ok()?;
    let title = m["repo"].as_str().filter(|r| !r.is_empty()).unwrap_or(id).to_string();
    Some((json!({ "kind": "local", "id": id }), title))
}

/// A tagger when there is none or the chosen one has gone: of the installed models, the one that
/// asks least of the machine, as the other apps choose (the person can choose another).
fn adopt(cfg: &Config, now: Choice) -> Choice {
    let installed: Vec<_> = ai::models::installed(&cfg.dir("models")).into_iter().filter(|m| m.format == "gguf").collect();
    let Some(lib) = tl_core::library::current() else { return now };
    let best = ai::services::tagger(&lib.db(), &installed, Some(&now.model), None).unwrap_or_default();
    if best == now.model { return now; }
    let gone = now.model.clone();
    // (unless a page chose one meanwhile)
    update(cfg, |c| if c.model == gone { c.model = best }).unwrap_or(now)
}

fn start(cfg: &Config, id: &str, mut request: Value) -> Value {
    let Some((model, title)) = resolve(cfg, id) else {
        return json!({ "error": tl_core::i18n::text("ai.noModel") });
    };
    request["model"] = model;
    request["title"] = title.into();
    let json = std::ffi::CString::new(request.to_string()).unwrap_or_default();
    crate::core_json(crate::wire::take(tl_core::ffi::tl_tagging_start(json.as_ptr())))
}

fn look(cfg: &Config) {
    let Some(choice) = read(cfg) else { return };
    let choice = adopt(cfg, choice);
    if choice.auto && !choice.model.is_empty() { start(cfg, &choice.model, json!({ "scope": "new", "auto": true })); }
}

/// Looks for media to tag for as long as the server runs.
pub fn watch(cfg: Shared) {
    let _ = std::thread::Builder::new().name("tagger".into()).spawn(move || loop {
        let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| look(&cfg)));
        std::thread::sleep(Duration::from_secs(15));
    });
}

async fn blocking(f: impl FnOnce() -> Value + Send + 'static) -> Response {
    match tokio::task::spawn_blocking(f).await {
        Ok(v) => Json(v).into_response(),
        Err(e) => (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()).into_response(),
    }
}

/// `{model, auto, known}`; `known` false: no page has said it yet.
pub async fn get(State(cfg): State<Shared>) -> Response {
    blocking(move || { let c = read(&cfg); json!({ "known": c.is_some(), "model": c.clone().unwrap_or_default().model, "auto": c.unwrap_or_default().auto }) }).await
}

#[derive(Default, Deserialize)]
#[serde(default)]
pub struct Change {
    model: Option<String>,
    auto: Option<bool>,
    /// What this browser kept before: only taken when nothing is known yet.
    first: bool,
}

fn apply(cfg: &Config, change: Change) -> anyhow::Result<Choice> {
    let known = read(cfg).is_some();
    // a page that only wants another look says nothing: what a browser kept before is still to come
    if !known && change.model.is_none() && change.auto.is_none() { return Ok(Choice::default()); }
    update(cfg, |c| {
        if change.first && known { return; }
        if let Some(m) = change.model { c.model = m; }
        if let Some(a) = change.auto { c.auto = a; }
    })
}

pub async fn set(State(cfg): State<Shared>, Json(change): Json<Change>) -> Response {
    blocking(move || {
        match apply(&cfg, change) {
            Ok(c) => { look(&cfg); json!({ "known": true, "model": read(&cfg).map_or(c.model, |n| n.model), "auto": c.auto }) }
            Err(e) => json!({ "error": format!("{e:#}") }),
        }
    }).await
}

#[derive(Deserialize)]
pub struct Run {
    /// Empty: the chosen tagger.
    #[serde(default)]
    model: String,
    scope: String,
    #[serde(default)]
    media: Vec<String>,
    #[serde(default)]
    replace_old: bool,
}

/// Tagging a person asked for; answers the queue's status.
pub async fn run(State(cfg): State<Shared>, Json(r): Json<Run>) -> Response {
    blocking(move || {
        let id = if r.model.is_empty() { read(&cfg).unwrap_or_default().model } else { r.model };
        start(&cfg, &id, json!({ "scope": r.scope, "media": r.media, "replace_old": r.replace_old }))
    }).await
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_choice_is_one_for_every_page_and_a_browsers_old_one_counts_once() {
        let dir = std::env::temp_dir().join(format!("tl-tagger-{:016x}", rand::random::<u64>()));
        std::fs::create_dir_all(dir.join("app")).unwrap();
        let cfg = crate::tests::config(&dir);
        assert_eq!(read(&cfg), None);
        update(&cfg, |c| c.auto = false).unwrap();
        assert_eq!(read(&cfg), Some(Choice { model: String::new(), auto: false }));
        update(&cfg, |c| c.model = "ext:a".into()).unwrap();
        assert_eq!(read(&cfg), Some(Choice { model: "ext:a".into(), auto: false }));
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn asking_for_another_look_does_not_use_up_a_browsers_old_choice() {
        let dir = std::env::temp_dir().join(format!("tl-tagger-{:016x}", rand::random::<u64>()));
        std::fs::create_dir_all(dir.join("app")).unwrap();
        let cfg = crate::tests::config(&dir);
        apply(&cfg, Change::default()).unwrap();
        assert_eq!(read(&cfg), None);
        let old = |auto| Change { model: Some("ext:a".into()), auto: Some(auto), first: true };
        apply(&cfg, old(false)).unwrap();
        assert_eq!(read(&cfg), Some(Choice { model: "ext:a".into(), auto: false }));
        // only the first browser's counts
        apply(&cfg, old(true)).unwrap();
        assert_eq!(read(&cfg), Some(Choice { model: "ext:a".into(), auto: false }));
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn a_key_stays_with_the_address_it_was_entered_for() {
        let dir = std::env::temp_dir().join(format!("tl-tagger-{:016x}", rand::random::<u64>()));
        std::fs::create_dir_all(dir.join("app")).unwrap();
        let cfg = crate::tests::config(&dir);
        cfg.secrets.update([("ai.key.ext:a", "k"), ("ai.keyorigin.ext:a", "https://api.example.com")].into_iter().map(|(k, v)| (k.to_string(), Some(v.to_string()))).collect()).unwrap();
        let s = |url: &str| Service { id: "ext:a".into(), name: String::new(), url: url.into(), model: String::new() };
        assert_eq!(key(&cfg, &s("https://api.example.com/v1")).as_deref(), Some("k"));
        assert_eq!(key(&cfg, &s("https://api.example.com:443")).as_deref(), Some("k"));
        assert_eq!(key(&cfg, &s("https://evil.example.com/v1")), None);
        assert_eq!(key(&cfg, &s("http://api.example.com/v1")), None);
        std::fs::remove_dir_all(dir).unwrap();
    }
}
