//! Files of the data folder over HTTP: reading them, uploads, the staged ones moved and deleted,
//! and the fallback fonts.
use crate::paths::{data_subpath, file_path, inside_data, scoped_path};
use crate::{Config, Shared};
use axum::body::Body;
use axum::extract::{Path as UrlPath, Query, Request, State};
use axum::http::{header, HeaderValue, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::Json;
use futures_util::TryStreamExt;
use serde::Deserialize;
use serde_json::json;
use std::path::{Path, PathBuf};
use tokio::io::AsyncWriteExt;
use tower::ServiceExt;
use tower_http::services::ServeFile;

/// A file of the data folder, with ranges and conditional requests (a video seeks by ranges).
pub(super) async fn file(State(cfg): State<Shared>, UrlPath(path): UrlPath<String>, req: Request) -> Response {
    let Some(p) = inside_data(&cfg, &path) else { return StatusCode::NOT_FOUND.into_response() };
    if !p.is_file() { return StatusCode::NOT_FOUND.into_response(); }
    let mut res = match ServeFile::new(&p).oneshot(req).await {
        Ok(r) => r.into_response(),
        Err(_) => return StatusCode::INTERNAL_SERVER_ERROR.into_response(),
    };
    // whatever was uploaded is shown as a file, never run as a page of this site
    res.headers_mut().insert(header::CONTENT_SECURITY_POLICY, HeaderValue::from_static("sandbox"));
    res.headers_mut().insert(header::X_CONTENT_TYPE_OPTIONS, HeaderValue::from_static("nosniff"));
    // media files are named by their hash: they never change under the same name
    // (both sides resolved: `p` is, and a data folder behind a symbolic link would never match)
    let real = |d: PathBuf| std::fs::canonicalize(&d).unwrap_or(d);
    if p.starts_with(real(cfg.dir("library").join("blobs"))) || p.starts_with(real(cfg.dir("cache"))) {
        res.headers_mut().insert(header::CACHE_CONTROL, HeaderValue::from_static("private, max-age=31536000, immutable"));
    }
    res
}

pub(super) fn library_file(cfg: &Config, path: &Path, relative: &str) -> Option<PathBuf> {
    let library = cfg.dir("library");
    let file = scoped_path(&library, &library.join(relative), false)?;
    (scoped_path(&library, path, false)? == file).then_some(file)
}

/// Browser-managed download options. Central library files are only written by the core.
pub(super) async fn put_file(State(cfg): State<Shared>, UrlPath(path): UrlPath<String>, body: axum::body::Bytes) -> Response {
    let Some(p) = library_file(&cfg, &file_path(&path), "downloads.queue.json") else { return StatusCode::FORBIDDEN.into_response() };
    let tmp = p.with_extension(format!("tmp{:08x}", rand::random::<u32>()));
    let mut file = match tokio::fs::File::create_new(&tmp).await {
        Ok(file) => file,
        Err(e) => return (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()).into_response(),
    };
    let r = async {
        file.write_all(&body).await?;
        file.sync_all().await?;
        drop(file);
        tokio::fs::rename(&tmp, &p).await
    }.await;
    match r { Ok(()) => StatusCode::NO_CONTENT.into_response(), Err(e) => { let _ = tokio::fs::remove_file(&tmp).await; (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()).into_response() } }
}

pub(super) async fn delete_file(State(cfg): State<Shared>, UrlPath(path): UrlPath<String>) -> Response {
    let path = file_path(&path);
    let staging = ["uploads", "exports", "cache"].into_iter().find_map(|name| {
        let path = data_subpath(&cfg, name, &path, true)?;
        let root = data_subpath(&cfg, name, &cfg.dir(name), true)?;
        Some((path == root, path))
    });
    let result = if let Some((keep_root, staged)) = staging {
        remove_staging(&staged, keep_root).await
    } else if let Some(file) = ["downloads.queue.json", "logs/app.log", "logs/app.1.log", "logs/diagnostics.log", "logs/diagnostics.1.log"]
        .into_iter().find_map(|name| library_file(&cfg, &path, name))
    {
        tokio::fs::remove_file(file).await
    } else {
        return StatusCode::FORBIDDEN.into_response();
    };
    match result {
        Ok(()) => StatusCode::NO_CONTENT.into_response(),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => StatusCode::NO_CONTENT.into_response(),
        Err(e) => (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()).into_response(),
    }
}

async fn remove_staging(path: &Path, keep_root: bool) -> std::io::Result<()> {
    async fn remove_entry(path: &Path) -> std::io::Result<()> {
        let meta = tokio::fs::symlink_metadata(path).await?;
        if meta.is_dir() { tokio::fs::remove_dir_all(path).await } else { tokio::fs::remove_file(path).await }
    }
    if !keep_root { return remove_entry(path).await; }
    let mut entries = tokio::fs::read_dir(path).await?;
    while let Some(entry) = entries.next_entry().await? {
        match remove_entry(&entry.path()).await {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            result => result?,
        }
    }
    Ok(())
}

#[derive(Deserialize)]
pub(super) struct MoveRequest { from: String, to: String }

pub(super) async fn move_file(State(cfg): State<Shared>, Json(m): Json<MoveRequest>) -> Response {
    let staged = |path: &str| data_subpath(&cfg, "uploads", Path::new(path), false);
    let (Some(from), Some(to)) = (staged(&m.from), staged(&m.to)) else { return StatusCode::FORBIDDEN.into_response() };
    if !from.is_file() || !to.parent().is_some_and(|p| p.is_dir()) { return StatusCode::NOT_FOUND.into_response(); }
    // Publish the new name without replacing an existing upload, then release the old name.
    let result = async { tokio::fs::hard_link(&from, &to).await?; tokio::fs::remove_file(&from).await }.await;
    match result {
        Ok(()) => StatusCode::NO_CONTENT.into_response(),
        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => StatusCode::CONFLICT.into_response(),
        Err(e) => (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()).into_response(),
    }
}

#[derive(Deserialize)]
pub(super) struct UploadQuery { name: String }

/// A file from the browser, streamed to `uploads/<random>/<name>`; answers its path on the server.
pub(super) async fn upload(State(cfg): State<Shared>, Query(q): Query<UploadQuery>, body: Body) -> Response {
    let name: String = Path::new(&q.name).file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    if name.is_empty() || name.starts_with('.') { return (StatusCode::BAD_REQUEST, "file name").into_response(); }
    let uploads = cfg.dir("uploads");
    let Some(uploads) = data_subpath(&cfg, "uploads", &uploads, true) else { return StatusCode::FORBIDDEN.into_response(); };
    let dir = uploads.join(format!("{:016x}", rand::random::<u64>()));
    if let Err(e) = tokio::fs::create_dir(&dir).await {
        return (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()).into_response();
    }
    // a browser that goes away mid-upload ends this request here: nothing half-written stays
    struct Unfinished(Option<PathBuf>);
    impl Drop for Unfinished { fn drop(&mut self) { if let Some(d) = self.0.take() { let _ = std::fs::remove_dir_all(d); } } }
    let mut unfinished = Unfinished(Some(dir.clone()));
    let r: anyhow::Result<PathBuf> = async {
        let path = dir.join(&name);
        let mut f = tokio::fs::File::create_new(&path).await?;
        let mut stream = body.into_data_stream();
        while let Some(chunk) = stream.try_next().await? { f.write_all(&chunk).await?; }
        f.sync_all().await?;
        Ok(path)
    }.await;
    match r {
        Ok(p) => { unfinished.0 = None; Json(json!({ "path": p.to_string_lossy() })).into_response() }
        Err(e) => (StatusCode::INTERNAL_SERVER_ERROR, format!("{e:#}")).into_response(),
    }
}

/// A response's body, refused when it grows past `max` bytes (it is held in memory).
async fn read_capped(mut resp: reqwest::Response, max: usize) -> anyhow::Result<Vec<u8>> {
    let mut body = Vec::new();
    while let Some(chunk) = resp.chunk().await? {
        anyhow::ensure!(body.len() + chunk.len() <= max, "the answer is too large");
        body.extend_from_slice(&chunk);
    }
    Ok(body)
}

/// A fallback font for the web app (see the top): from `cache/fonts`, or fetched from Google
/// Fonts the first time and kept there.
pub(super) async fn gfont(State(cfg): State<Shared>, UrlPath(path): UrlPath<String>) -> Response {
    let ok = !path.is_empty()
        && path.len() < 300
        && path.split('/').all(|p| !p.is_empty() && p != "." && p != "..")
        && path.chars().all(|c| c.is_ascii_alphanumeric() || "._-/".contains(c));
    if !ok { return StatusCode::NOT_FOUND.into_response(); }
    let file = cfg.dir("cache").join("fonts").join(&path);
    let Some(file) = data_subpath(&cfg, "cache", &file, false) else { return StatusCode::FORBIDDEN.into_response(); };
    let bytes = match tokio::fs::read(&file).await {
        Ok(b) => b,
        Err(_) => {
            let fetched: anyhow::Result<Vec<u8>> = async {
                let resp = reqwest::Client::builder().timeout(std::time::Duration::from_secs(60)).build()?
                    .get(format!("https://fonts.gstatic.com/s/{path}")).send().await?.error_for_status()?;
                read_capped(resp, 32 << 20).await
            }.await;
            match fetched {
                Ok(b) => {
                    // written aside and moved in: a half-written font is never served
                    if let Some(dir) = file.parent() { let _ = tokio::fs::create_dir_all(dir).await; }
                    let tmp = file.with_extension(format!("part{:08x}", rand::random::<u32>()));
                    if tokio::fs::write(&tmp, &b).await.is_ok() { let _ = tokio::fs::rename(&tmp, &file).await; }
                    b
                }
                Err(e) => return (StatusCode::BAD_GATEWAY, format!("{e:#}")).into_response(),
            }
        }
    };
    let kind = if path.ends_with(".woff2") { "font/woff2" } else if path.ends_with(".ttf") { "font/ttf" } else { "application/octet-stream" };
    ([(header::CONTENT_TYPE, kind), (header::CACHE_CONTROL, "public, max-age=31536000, immutable")], bytes).into_response()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tests::{data_dir, request, routes};
    use serde_json::Value;

    #[tokio::test]
    async fn file_routes_protect_library_data_and_keep_staged_operations_working() {
        let dir = data_dir();
        let app = routes(&dir);
        let path = |rel| dir.join(rel).to_string_lossy().into_owned();
        let uri = |rel| format!("/f{}", path(rel));
        let mv = |from, to| json!({ "from": path(from), "to": path(to) }).to_string();
        for (rel, bytes) in [
            ("library/library.sqlite", "database"),
            ("library/blobs/example.jpg", "media"),
            ("library/logs/app.log", "log"),
            ("app/secrets.key", "key"),
            ("app/secrets.json", "{}"),
            ("uploads/one/a.jpg", "a"),
            ("uploads/two/b.jpg", "b"),
            ("exports/old.tlpack", "backup"),
        ] {
            let file = dir.join(rel);
            std::fs::create_dir_all(file.parent().unwrap()).unwrap();
            std::fs::write(file, bytes).unwrap();
        }
        assert_eq!(request(&app, "PUT", &uri("library/library.sqlite"), "overwritten", true).await.status(), StatusCode::FORBIDDEN);
        assert_eq!(request(&app, "DELETE", &uri("library/blobs"), Body::empty(), true).await.status(), StatusCode::FORBIDDEN);
        assert_eq!(request(&app, "POST", "/api/move", mv("uploads/one/a.jpg", "library/library.sqlite"), true).await.status(), StatusCode::FORBIDDEN);
        assert_eq!(request(&app, "POST", "/api/move", mv("library/blobs/example.jpg", "uploads/two/out.jpg"), true).await.status(), StatusCode::FORBIDDEN);
        assert_eq!(request(&app, "GET", &uri("app/secrets.key"), Body::empty(), true).await.status(), StatusCode::NOT_FOUND);
        assert_eq!(request(&app, "GET", &uri("app/secrets.json"), Body::empty(), true).await.status(), StatusCode::NOT_FOUND);
        assert_eq!(request(&app, "DELETE", &uri("app/secrets.json"), Body::empty(), true).await.status(), StatusCode::FORBIDDEN);
        assert_eq!(std::fs::read_to_string(dir.join("library/library.sqlite")).unwrap(), "database");
        let response = request(&app, "GET", &uri("library/blobs/example.jpg"), Body::empty(), true).await;
        assert_eq!(response.status(), StatusCode::OK);
        assert_eq!(axum::body::to_bytes(response.into_body(), 100).await.unwrap(), "media");

        assert_eq!(request(&app, "POST", "/api/move", mv("uploads/one/a.jpg", "uploads/two/b.jpg"), true).await.status(), StatusCode::CONFLICT);
        assert_eq!(std::fs::read_to_string(dir.join("uploads/two/b.jpg")).unwrap(), "b");
        assert_eq!(request(&app, "POST", "/api/move", mv("uploads/one/a.jpg", "uploads/two/a.jpg"), true).await.status(), StatusCode::NO_CONTENT);
        assert!(!dir.join("uploads/one/a.jpg").exists());
        assert_eq!(std::fs::read_to_string(dir.join("uploads/two/a.jpg")).unwrap(), "a");
        assert_eq!(request(&app, "PUT", &uri("library/downloads.queue.json"), "{}", true).await.status(), StatusCode::NO_CONTENT);
        assert_eq!(request(&app, "DELETE", &uri("library/logs/app.log"), Body::empty(), true).await.status(), StatusCode::NO_CONTENT);
        assert_eq!(request(&app, "DELETE", &uri("exports"), Body::empty(), true).await.status(), StatusCode::NO_CONTENT);
        assert!(dir.join("exports").is_dir());
        assert!(!dir.join("exports/old.tlpack").exists());
        let uploaded = request(&app, "POST", "/api/upload?name=upload.jpg", "upload", true).await;
        assert_eq!(uploaded.status(), StatusCode::OK);
        let body = axum::body::to_bytes(uploaded.into_body(), 4096).await.unwrap();
        let reply: Value = serde_json::from_slice(&body).unwrap();
        let uploaded_path = Path::new(reply["path"].as_str().unwrap());
        assert!(uploaded_path.starts_with(dir.join("uploads")));
        assert_eq!(std::fs::read_to_string(uploaded_path).unwrap(), "upload");
        std::fs::remove_dir_all(dir).unwrap();
    }
}
