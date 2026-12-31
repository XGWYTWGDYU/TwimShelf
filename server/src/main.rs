//! TwimShelf Linux server (in Docker, or on its own): the same Rust core as the apps, and the Flutter
//! app built for the web, on one port.
//!
//! * `/` — the web app (`TL_WEB`, default `/app/web`).
//! * `POST /api/call/<function>` — one call of the core: a JSON array of arguments in, `{"r": …}`
//!   out, or, for a request with `x-tl-text`, a text result as it is (the functions and their order
//!   are the C ABI's, see `dispatch.rs`, generated).
//! * `GET /api/info` — where the data lives, for the web app to pass on to the core.
//! * `GET /f/<path>` — a file of the data folder (media, thumbnails, exports), with ranges, so
//!   videos stream and seek.
//! * `POST /api/upload?name=…` — a file from the browser into the data folder (imports).
//! * `GET /gfonts/<path>` — the fonts the web app falls back on for scripts and emoji its own
//!   font lacks (Chinese, Japanese, …): fetched once from Google Fonts and kept in
//!   `cache/fonts`, so browsers on a LAN without internet show them once the server has.
//!
//! * `/ext/…` — the browser extension (token of its own, see the core's `extension.rs`).
//!
//! Everything is kept in `TL_DATA` (default `/data`): `library`, `models`, `cache`, `uploads`,
//! `exports`, `app`. `TL_PORT` (default 2778) is the port. Signing in: see `auth.rs` (a password,
//! `twimshelf passwd` to set it); who may connect: see `gate.rs` (the local network, or anyone
//! with `TL_ALLOW_PUBLIC=true`).
mod auth;
mod dispatch;
mod files;
mod gate;
mod paths;
mod pictures;
mod secrets;
mod tagger;
mod wire;

use files::{delete_file, file, gfont, move_file, put_file, upload};
use paths::{core_path_allowed, data_subpath, paths_allowed};
use pictures::scaled;

use axum::body::Body;
use axum::extract::{DefaultBodyLimit, Path as UrlPath, Request, State};
use axum::http::{header, HeaderMap, StatusCode};
use axum::middleware;
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Json, Router};
use serde_json::{json, Value};
use std::ffi::CString;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use tower::ServiceExt;
use tower_http::services::{ServeDir, ServeFile};

pub struct Config {
    data: PathBuf,
    web: PathBuf,
    auth: auth::Auth,
    secrets: secrets::Secrets,
    /// Answer requests from the internet too (`TL_ALLOW_PUBLIC`); the local network only otherwise.
    public: bool,
    /// The desktop (Electron) app's server: its window carries this token as a cookie instead of
    /// signing in (`TL_DESKTOP_TOKEN`, made by the app at each start).
    desktop: Option<String>,
}

impl Config {
    /// A data folder; the desktop app may keep the library and models where the Flutter app had
    /// them (`TL_LIBRARY`, `TL_MODELS`), so an upgrade finds them.
    fn dir(&self, name: &str) -> PathBuf {
        let over = match name { "library" => std::env::var_os("TL_LIBRARY"), "models" => std::env::var_os("TL_MODELS"), _ => None };
        over.filter(|v| !v.is_empty()).map(PathBuf::from).unwrap_or_else(|| self.data.join(name))
    }
}

pub type Shared = Arc<Config>;

fn env(name: &str, default: &str) -> String { std::env::var(name).ok().filter(|v| !v.is_empty()).unwrap_or_else(|| default.into()) }

fn c(s: &Path) -> CString { CString::new(s.to_string_lossy().as_bytes()).unwrap_or_default() }

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    // absolute: paths handed to the web app come back in requests (`/f/<path>`)
    let data = std::path::absolute(env("TL_DATA", "/data"))?;
    let args: Vec<String> = std::env::args().skip(1).collect();
    // `twimshelf passwd`: in the container, sets the web password
    if args.first().map(String::as_str) == Some("passwd") {
        if let Err(e) = auth::passwd_command(&data, &args[1..]) { eprintln!("{e:#}"); std::process::exit(1); }
        return Ok(());
    }
    let public = matches!(env("TL_ALLOW_PUBLIC", "").to_ascii_lowercase().as_str(), "1" | "true" | "yes" | "on");
    let config = Arc::new(Config {
        auth: auth::Auth::new(&data),
        secrets: secrets::Secrets::new(data.join("app")),
        data,
        web: PathBuf::from(env("TL_WEB", "/app/web")),
        public,
        desktop: std::env::var("TL_DESKTOP_TOKEN").ok().filter(|t| t.len() >= 32),
    });
    let port: u16 = env("TL_PORT", "2778").parse()?;
    // the container's health check: is the server answering?
    if std::env::args().any(|a| a == "--health") {
        let ok = std::net::TcpStream::connect_timeout(&([127, 0, 0, 1], port).into(), std::time::Duration::from_secs(3)).is_ok();
        std::process::exit(if ok { 0 } else { 1 });
    }
    for d in ["library", "models", "cache", "uploads", "exports", "app"] { std::fs::create_dir_all(config.dir(d))?; }
    // video frames are taken by the page now: what earlier versions made here is not used any more
    let _ = std::fs::remove_dir_all(config.dir("cache").join("posters"));
    // the desktop app signs its window in with its token: no web password there
    if config.desktop.is_none() { config.auth.prepare(&config.data)?; }
    if config.public { eprintln!("access: from anywhere (TL_ALLOW_PUBLIC); put it behind HTTPS"); } else { eprintln!("access: local network only (TL_ALLOW_PUBLIC=true to allow the internet)"); }

    // the library is the server's: opened once here (a web client's own `tl_open` is answered
    // with this one, see `call`)
    tl_core::ffi::tl_set_app_name(c(Path::new("TwimShelf")).as_ptr());
    if !tl_core::ffi::tl_open(c(&config.dir("library")).as_ptr()) { anyhow::bail!("cannot open the library in {}", config.dir("library").display()); }
    // the account's always-on device: its Hello says so, and one confirmation from it is enough
    // for another device to remove an original (optimize storage). Not the desktop app's server:
    // that is a computer like the others (two of them must confirm).
    if config.desktop.is_none() {
        tl_core::sync::set_device_kind(tl_core::offload::DeviceKind::Server);
        // a library that removed originals elsewhere (a desktop app's data folder brought here):
        // the server keeps every one, so they are asked for again
        let _ = wire::take(tl_core::ffi::tl_offload_switch(false));
    }
    wire::take(tl_core::ffi::tl_set_models_dir(c(&config.dir("models")).as_ptr()));
    // (the core runs its own async runtime: called from a plain thread)
    { let cfg = config.clone(); tokio::task::spawn_blocking(move || { apply_cookies(&cfg); start_sync(&cfg); gate::refresh_extension_options(&cfg); }).await?; }
    tagger::watch(config.clone());

    let api = file_routes()
        .route("/api/info", get(info))
        .route("/api/scaled", get(scaled))
        .route("/api/ai/tag", post(ai_tag))
        .route("/api/ai/unload", post(ai_unload))
        .route("/gfonts/{*path}", get(gfont))
        .route("/api/ai/tagger", get(tagger::get).post(tagger::set))
        .route("/api/ai/tagging", post(tagger::run))
        .route("/api/ai/idle", post(tagger::idle))
        .route("/login", get(gate::login_page).post(gate::login).layer(DefaultBodyLimit::max(64 << 10)))
        .route("/logout", get(gate::logout))
        .route("/ext/{*rest}", axum::routing::any(gate::ext).layer(DefaultBodyLimit::max(1 << 20)))
        .layer(DefaultBodyLimit::max(64 << 20));
    let web = ServeDir::new(&config.web).fallback(ServeFile::new(config.web.join("index.html")));
    let app = api
        .fallback_service(web)
        .layer(middleware::from_fn_with_state(config.clone(), gate::gate))
        // (the desktop app's window is on this computer: compressing would only take time)
        .layer(tower_http::compression::CompressionLayer::new().gzip(config.desktop.is_none()))
        .with_state(config.clone());

    // the desktop app's server ends with the app, even when the app was killed: the app holds
    // its standard input open, and it closes when the app is gone
    if config.desktop.is_some() {
        std::thread::spawn(|| { let mut sink = Vec::new(); let _ = std::io::Read::read_to_end(&mut std::io::stdin(), &mut sink); std::process::exit(0); });
    }
    // the desktop app's server answers only this computer
    let host = if config.desktop.is_some() { "127.0.0.1" } else { "0.0.0.0" };
    let listener = tokio::net::TcpListener::bind((host, port)).await?;
    eprintln!("TwimShelf {VERSION} on port {port}, data in {}", config.data.display());
    axum::serve(listener, app.into_make_service_with_connect_info::<std::net::SocketAddr>()).with_graceful_shutdown(async { let _ = tokio::signal::ctrl_c().await; }).await?;
    Ok(())
}

fn file_routes() -> Router<Shared> {
    Router::new()
        .route("/api/call/{name}", post(call))
        .route("/api/secrets", post(secrets::update).delete(secrets::clear).layer(DefaultBodyLimit::max(256 << 10)))
        .route("/api/secrets/{name}", get(secrets::read))
        .route("/api/upload", post(upload).layer(DefaultBodyLimit::disable()))
        .route("/f/{*path}", get(file).put(put_file).delete(delete_file))
        .route("/api/move", post(move_file))
}

/// The server's own version (server/Cargo.toml), also the Docker image's.
const VERSION: &str = env!("CARGO_PKG_VERSION");

/// The name the account's other devices show for this server (`TL_DEVICE_NAME`).
pub fn device_name() -> String { env("TL_DEVICE_NAME", "TwimShelf Linux Server") }

/// The server is a device of its own: once the web app has joined it to a sync account (the key
/// sealed in `app/secrets.json`, as the desktop apps keep it), it syncs from start-up on, with
/// no browser open.
fn start_sync(cfg: &Config) {
    let account = cfg.secrets.read(["sync.key"]).inspect_err(|_| eprintln!("secrets: sync key cannot be read"));
    let Ok([Some(account)]) = account else { return };
    let name = device_name();
    let service = env("TL_SYNC_SERVICE", "_twlib._tcp");
    let r = wire::take(tl_core::ffi::tl_sync_start(c(Path::new(&account)).as_ptr(), c(Path::new(&name)).as_ptr()));
    let d = wire::take(tl_core::ffi::tl_discovery_start(c(Path::new(&service)).as_ptr(), c(Path::new(&name)).as_ptr(), c(Path::new("linux")).as_ptr()));
    eprintln!("sync: started as \"{name}\" ({r}, {d})");
}

/// No-op: X account cookies are now synced directly inside the library store (no local secrets encryption).
fn apply_cookies(_cfg: &Config) {}

/// A core function's answer (`wire::take`: its JSON text) as JSON. Fields read from the text itself
/// are all missing: on-device AI looked off, and every tag the page asked for looked failed.
fn core_json(answer: Value) -> Value {
    answer.as_str().and_then(|s| serde_json::from_str(s).ok()).unwrap_or(answer)
}

async fn info(State(cfg): State<Shared>) -> Json<Value> {
    let d = |n: &str| cfg.dir(n).to_string_lossy().into_owned();
    // on-device AI: a GPU the engine runs models on (never the processor)
    // the core answers with JSON text: read it (as text, every field below was missing, and
    // on-device AI looked off on every server and desktop app)
    let hardware = core_json(tokio::task::spawn_blocking(|| wire::take(tl_core::ffi::tl_ai_hardware())).await.unwrap_or(Value::Null));
    let gpus: Vec<String> = hardware["ok"]["gpus"].as_array().map(|g| g.iter().map(|d| format!("{} ({})", d["name"].as_str().unwrap_or(""), d["description"].as_str().unwrap_or(""))).collect()).unwrap_or_default();
    let local_ai_supported = hardware["ok"]["engine"].as_bool().unwrap_or(false) && !gpus.is_empty();
    let local_ai_devices = (!gpus.is_empty()).then(|| gpus.join(", "));
    Json(json!({
        "data": cfg.data.to_string_lossy(), "library": d("library"), "models": d("models"),
        "cache": d("cache"), "uploads": d("uploads"), "exports": d("exports"),
        "version": VERSION, "functions": dispatch::NAMES, "device_name": device_name(), "sync_service": env("TL_SYNC_SERVICE", "_twlib._tcp"),
        "local_ai": { "supported": local_ai_supported, "devices": local_ai_devices },
        // a GitHub build's repository (the page tells of newer releases); none for other builds
        "update_repo": option_env!("TL_UPDATE_REPO").filter(|r| r.contains('/')),
    }))
}

/// In a call: the page takes a text result as it is. In the answer: this is one.
const AS_TEXT: header::HeaderName = header::HeaderName::from_static("x-tl-text");

/// What the server itself sets (the AI engine's folder is loaded as code; the extension listener's
/// options include the folder an extension update replaces; tagging starts through `/api/ai/tagging`,
/// which knows the services' keys; a share takes any folder and empties it): never a client's.
/// (Clearing storage is checked in `paths_allowed`: only places in the cache folder.)
pub(crate) const SET_BY_SERVER: &[&str] = &["tl_ai_set_engine_dir", "tl_ext_serve", "tl_tagging_start", "tl_share_take_in"];

/// One call of the core, on a blocking thread (some calls import or export for minutes).
async fn call(State(cfg): State<Shared>, UrlPath(name): UrlPath<String>, headers: HeaderMap, body: axum::body::Bytes) -> Response {
    if !dispatch::NAMES.contains(&name.as_str()) { return (StatusCode::NOT_FOUND, "no such function").into_response(); }
    let args: Vec<Value> = if body.is_empty() { vec![] } else {
        match serde_json::from_slice(&body) { Ok(Value::Array(a)) => a, _ => return (StatusCode::BAD_REQUEST, "arguments: a JSON array").into_response() }
    };
    // the library was opened at start-up: opening it again would replace it under running work
    if name == "tl_open" { return Json(json!({ "r": true })).into_response(); }
    if SET_BY_SERVER.contains(&name.as_str()) { return (StatusCode::FORBIDDEN, "set by the server").into_response(); }
    // the app-hosted extension is the desktop app's (it writes a folder of the app)
    if matches!(name.as_str(), "tl_ext_managed_check" | "tl_ext_managed_install") && cfg.desktop.is_none() { return (StatusCode::FORBIDDEN, "desktop app only").into_response(); }
    let mut args = args;
    // the data folders are the server's: a client cannot point the core elsewhere
    if name == "tl_set_models_dir" { args = vec![Value::String(cfg.dir("models").to_string_lossy().into_owned())]; }
    // CUDA is code this server loads: from its own build's repository, never one a client names
    if matches!(name.as_str(), "tl_ai_cuda_offer" | "tl_ai_cuda_install") { args = vec![json!(option_env!("TL_UPDATE_REPO").unwrap_or_default())]; }
    if !paths_allowed(&cfg, &name, &args) { return (StatusCode::FORBIDDEN, "outside the data folder").into_response(); }
    // (the app itself: a group the server knows, not the page; one group at a time takes its place too)
    let storage_arg = match name.as_str() { "tl_storage_usage" => Some(0), "tl_storage_group" => Some(1), _ => None };
    let storage_paths = storage_arg.map(|_| {
        let desktop_paths: Option<Vec<PathBuf>> = cfg.desktop.as_ref().and_then(|_| {
            serde_json::from_str(&std::env::var("TL_DESKTOP_APP_PATHS").ok()?).ok()
        });
        let mut paths = desktop_paths.unwrap_or_else(|| {
            let mut paths = vec![cfg.web.clone()];
            paths.extend(std::env::current_exe().ok());
            paths
        });
        // its settings and its log, beside the data folders
        paths.extend(std::fs::read_dir(&cfg.data).into_iter().flatten().flatten().map(|e| e.path()).filter(|p| p.is_file()));
        paths.push(cfg.dir("app"));
        paths
    });
    let r = tokio::task::spawn_blocking(move || {
        let mut args = args;
        if name == "tl_delete_import_reports" {
            let mut options: serde_json::Map<String, Value> = serde_json::from_str(args.first().and_then(Value::as_str).unwrap_or_default())?;
            let uploads = data_subpath(&cfg, "uploads", &cfg.dir("uploads"), true);
            options.insert("owned".into(), json!(uploads.into_iter().collect::<Vec<_>>()));
            args = vec![Value::String(serde_json::to_string(&options)?)];
        }
        if let (Some(paths), Some(at)) = (storage_paths, storage_arg) {
            let mut extra: Vec<Value> = args.get(at).and_then(Value::as_str)
                .and_then(|text| serde_json::from_str(text).ok()).unwrap_or_default();
            extra.extend(paths.into_iter().map(|path| json!({ "key": "app", "path": path })));
            while args.len() <= at { args.push(Value::Null); }
            args[at] = Value::String(serde_json::to_string(&extra)?);
        }
        dispatch::call(&name, &wire::Args(args))
    }).await;
    match r {
        // most results are JSON texts, some of many megabytes (the feed): not wrapped and escaped
        // in another JSON, which the page would have to take apart again
        Ok(Ok(Value::String(text))) if headers.contains_key(AS_TEXT) =>
            ([(header::CONTENT_TYPE, "text/plain; charset=utf-8"), (AS_TEXT, "1")], text).into_response(),
        Ok(Ok(v)) => Json(json!({ "r": v })).into_response(),
        Ok(Err(e)) => (StatusCode::BAD_REQUEST, format!("{e:#}")).into_response(),
        Err(e) => (StatusCode::INTERNAL_SERVER_ERROR, format!("{e}")).into_response(),
    }
}

/// Trying a model (a plain grey picture): the core's request (`tl_ai_tag`) and its answer. The library
/// is tagged by the queue (`tagger`).
async fn ai_tag(State(cfg): State<Shared>, Json(request): Json<Value>) -> Response {
    // a picture of the library (or one the page uploaded), never any file of the server
    let image = request["image"].as_str().unwrap_or("");
    if !image.is_empty() && !core_path_allowed(&cfg, image) { return Json(json!({ "error": "outside the data folder" })).into_response(); }
    let json = c(Path::new(&request.to_string()));
    // the core answers with JSON text: the page reads it as JSON (`ok`, `ai`, `error`)
    match tokio::task::spawn_blocking(move || core_json(wire::take(tl_core::ffi::tl_ai_tag(json.as_ptr())))).await {
        Ok(v) => Json(v).into_response(),
        Err(e) => (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()).into_response(),
    }
}

async fn ai_unload() -> Response {
    let _ = tokio::task::spawn_blocking(|| tl_core::ffi::tl_ai_unload()).await;
    StatusCode::NO_CONTENT.into_response()
}


#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    pub(crate) fn config(data: &Path) -> Config {
        Config { auth: auth::Auth::new(data), secrets: secrets::Secrets::new(data.join("app")), data: data.to_path_buf(), web: PathBuf::new(), public: false, desktop: Some("test-desktop-token".into()) }
    }

    pub(super) fn data_dir() -> PathBuf {
        let dir = std::env::temp_dir().join(format!("tl-paths-{:016x}", rand::random::<u64>()));
        for d in ["library", "models", "cache", "uploads", "exports", "app"] { std::fs::create_dir_all(dir.join(d)).unwrap(); }
        std::fs::canonicalize(dir).unwrap()
    }

    pub(super) fn routes(dir: &Path) -> Router {
        let cfg = Arc::new(config(dir));
        file_routes().layer(middleware::from_fn_with_state(cfg.clone(), gate::gate)).with_state(cfg)
    }

    pub(super) async fn request(app: &Router, method: &str, uri: &str, body: impl Into<Body>, signed_in: bool) -> Response {
        let mut request = Request::builder().method(method).uri(uri)
            .header(header::CONTENT_TYPE, "application/json")
            .extension(axum::extract::ConnectInfo(std::net::SocketAddr::from(([127, 0, 0, 1], 1000))));
        if signed_in { request = request.header(header::COOKIE, "tl_desktop=test-desktop-token"); }
        app.clone().oneshot(request.body(body.into()).unwrap()).await.unwrap()
    }

    #[tokio::test]
    async fn deleting_a_report_only_deletes_server_owned_uploads() {
        let dir = data_dir();
        let library = dir.join("library");
        assert!(tl_core::ffi::tl_open(c(&library).as_ptr()));
        let reports = library.join("logs/import-reports");
        std::fs::create_dir_all(&reports).unwrap();
        let archive = dir.join("exports/keep.tlpack");
        let upload = dir.join("uploads/remove.zip");
        for path in [&archive, &upload] { std::fs::write(path, "contents").unwrap(); }
        let mut paths = vec![];
        for (n, source) in [archive.as_path(), upload.as_path()].into_iter().enumerate() {
            let path = reports.join(format!("import-{n}.json"));
            let mut report = tl_core::import::ImportReport::default();
            report.source = source.to_string_lossy().into_owned();
            std::fs::write(&path, serde_json::to_vec(&report).unwrap()).unwrap();
            paths.push(path);
        }
        let payload = json!([json!({ "reports": paths, "owned": [dir] }).to_string()]).to_string();
        let result = request(&routes(&dir), "POST", "/api/call/tl_delete_import_reports", payload, true).await;
        assert_eq!(result.status(), StatusCode::OK);
        assert!(paths.iter().all(|path| !path.exists()));
        assert!(archive.is_file());
        assert!(!upload.exists());
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn a_text_result_comes_as_it_is_only_when_asked_for() {
        let dir = data_dir();
        let app = routes(&dir);
        let ask = |name: &str, args: Value, plain: bool| {
            let mut request = Request::builder().method("POST").uri(format!("/api/call/{name}")).header(header::COOKIE, "tl_desktop=test-desktop-token")
                .extension(axum::extract::ConnectInfo(std::net::SocketAddr::from(([127, 0, 0, 1], 1000))));
            if plain { request = request.header(AS_TEXT, "1"); }
            let answer = app.clone().oneshot(request.body(Body::from(args.to_string())).unwrap());
            async move {
                let answer = answer.await.unwrap();
                assert_eq!(answer.status(), StatusCode::OK);
                let as_text = answer.headers().contains_key(AS_TEXT);
                (as_text, String::from_utf8(axum::body::to_bytes(answer.into_body(), 1 << 20).await.unwrap().to_vec()).unwrap())
            }
        };
        let (as_text, text) = ask("tl_search", json!(["{\"ask\":\"nothing \\\"known\\\" 墙\"}", "zh-Hans"]), true).await;
        assert!(as_text && serde_json::from_str::<Value>(&text).unwrap().is_object());
        let (as_text, wrapped) = ask("tl_search", json!(["{\"ask\":\"nothing \\\"known\\\" 墙\"}", "zh-Hans"]), false).await;
        assert!(!as_text);
        assert_eq!(serde_json::from_str::<Value>(&wrapped).unwrap(), json!({ "r": text }));
        // a result that is no text (or none) is always wrapped
        for plain in [true, false] {
            let (as_text, none) = ask("tl_set_language", json!(["zh-Hans"]), plain).await;
            assert!(!as_text);
            assert_eq!(none, r#"{"r":null}"#);
        }
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn concurrent_first_secret_writes_survive_reopen() {
        let dir = data_dir();
        let app = routes(&dir);
        let account = r#"{"sync.key":"account"}"#;
        assert_eq!(request(&app, "POST", "/api/secrets", account, false).await.status(), StatusCode::UNAUTHORIZED);
        assert_eq!(request(&app, "GET", "/api/secrets/sync.key", Body::empty(), false).await.status(), StatusCode::UNAUTHORIZED);
        let (sync, cookies) = tokio::join!(
            request(&app, "POST", "/api/secrets", account, true),
            request(&app, "POST", "/api/secrets", r#"{"auth_token":"token","ct0":"cookie"}"#, true)
        );
        assert_eq!(sync.status(), StatusCode::NO_CONTENT);
        assert_eq!(cookies.status(), StatusCode::NO_CONTENT);
        drop(app);
        let reopened = routes(&dir);
        for (name, expected) in [("sync.key", "account"), ("auth_token", "token"), ("ct0", "cookie")] {
            let response = request(&reopened, "GET", &format!("/api/secrets/{name}"), Body::empty(), true).await;
            assert_eq!(response.status(), StatusCode::OK);
            assert_eq!(response.headers()[header::CACHE_CONTROL], "no-store");
            let body = axum::body::to_bytes(response.into_body(), 100).await.unwrap();
            assert_eq!(serde_json::from_slice::<String>(&body).unwrap(), expected);
        }
        assert_eq!(request(&reopened, "POST", "/api/secrets", r#"{"auth_token":null}"#, true).await.status(), StatusCode::NO_CONTENT);
        assert_eq!(config(&dir).secrets.read(["auth_token", "sync.key"]).unwrap(), [None, Some("account".into())]);
        assert_eq!(request(&reopened, "DELETE", "/api/secrets", Body::empty(), true).await.status(), StatusCode::NO_CONTENT);
        assert_eq!(config(&dir).secrets.read(["sync.key", "ct0"]).unwrap(), [None, None]);
        std::fs::remove_dir_all(dir).unwrap();
    }
}

#[cfg(test)]
mod core_answer_tests {
    use super::*;

    #[test]
    fn a_core_answer_is_read_as_json() {
        let hardware = core_json(Value::String(r#"{"ok":{"engine":true,"gpus":[{"name":"CUDA0"}]}}"#.into()));
        assert_eq!(hardware["ok"]["engine"], true);
        assert_eq!(hardware["ok"]["gpus"][0]["name"], "CUDA0");
        let tagged = core_json(Value::String(r#"{"ok":{"tags":["cat"]}}"#.into()));
        assert_eq!(tagged["ok"]["tags"][0], "cat");
        assert_eq!(core_json(Value::Null), Value::Null);
    }
}
