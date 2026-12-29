//! Pictures made smaller for the page and for AI tagging.
use crate::paths::{data_subpath, inside_data};
use crate::{c, wire, Shared};
use axum::extract::{Query, State};
use axum::http::{header, StatusCode};
use axum::response::{IntoResponse, Response};
use serde::Deserialize;
use serde_json::Value;
use std::path::PathBuf;

#[derive(Deserialize)]
pub(super) struct ScaledQuery { path: String, side: u32, #[serde(default)] whole: Option<u8> }

/// Pictures scaled at the same time.
static PICTURES: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(6);

/// The largest picture decoded here (the core's own limit for HEIF).
const MAX_PIXELS: u64 = 200_000_000;

/// Fits a picture for vision models (same rules as native macOS ModelInput & Windows TaggingImage):
/// long side <= `side`, short side >= 112 (without exceeding `side`), black-padded to <= 4:1.
fn fit_for_model(picture: image::DynamicImage, side: u32) -> image::DynamicImage {
    use image::imageops::FilterType;
    let (mut w, mut h) = (picture.width() as f64, picture.height() as f64);
    if w <= 0.0 || h <= 0.0 { return picture; }
    let limit = side as f64;
    let fit = (limit / w.max(h)).min(1.0);
    w *= fit;
    h *= fit;
    let short_side = w.min(h);
    let long_side = w.max(h);
    let max_grow = if long_side > 0.0 { (limit / long_side).max(1.0) } else { 1.0 };
    let grow = (112.0 / short_side).clamp(1.0, max_grow);
    let sw = (w * grow).round().max(1.0) as u32;
    let sh = (h * grow).round().max(1.0) as u32;
    let scaled = if sw != picture.width() || sh != picture.height() {
        picture.resize_exact(sw, sh, FilterType::Triangle)
    } else {
        picture
    };
    let cw = sw.max((sh as f64 / 4.0).ceil() as u32);
    let ch = sh.max((sw as f64 / 4.0).ceil() as u32);
    if cw == sw && ch == sh { return scaled; }
    let mut canvas = image::RgbImage::new(cw, ch);
    let rgb = scaled.to_rgb8();
    let ox = (cw - sw) / 2;
    let oy = (ch - sh) / 2;
    image::imageops::overlay(&mut canvas, &rgb, i64::from(ox), i64::from(oy));
    image::DynamicImage::ImageRgb8(canvas)
}

/// A picture of the data folder upright (its EXIF orientation applied) and no longer than
/// `side` on its long edge, as a JPEG: what AI tagging sends, made here so the page decodes a
/// small picture rather than the original (the apps do this in a background isolate).
pub(super) async fn scaled(State(cfg): State<Shared>, Query(q): Query<ScaledQuery>) -> Response {
    let Some(src) = inside_data(&cfg, &q.path) else { return StatusCode::NOT_FOUND.into_response() };
    let side = q.side.clamp(32, 4096);
    let whole = q.whole.unwrap_or(0) != 0;
    let Some(cache_dir) = data_subpath(&cfg, "cache", &cfg.dir("cache"), true) else { return StatusCode::FORBIDDEN.into_response(); };
    // Disk cache for display thumbnails (!whole) under cache/display so repeat visits skip decoding
    // and Storage page accounts for / clears them alongside grid thumbnails.
    let cache_file = if !whole {
        use sha2::{Digest, Sha256};
        let hash = hex::encode(&Sha256::digest(src.to_string_lossy().as_bytes())[..8]);
        let path = cache_dir.join("display").join(format!("scaled_{hash}_{side}.jpg"));
        let src_mtime = std::fs::metadata(&src).and_then(|m| m.modified()).ok();
        if let Ok(meta) = std::fs::metadata(&path) {
            if meta.is_file() && meta.len() > 0 && meta.modified().ok() >= src_mtime {
                if let Ok(bytes) = tokio::fs::read(&path).await {
                    return (
                        [(header::CONTENT_TYPE, "image/jpeg"), (header::CACHE_CONTROL, "private, max-age=86400")],
                        bytes,
                    ).into_response();
                }
            }
        }
        Some(path)
    } else {
        None
    };
    // a page of cards asks for many at once: each one decodes a whole picture
    let Ok(_turn) = PICTURES.acquire().await else { return StatusCode::SERVICE_UNAVAILABLE.into_response() };
    let made = tokio::task::spawn_blocking(move || -> anyhow::Result<Vec<u8>> {
        use image::ImageDecoder;
        // HEIC/HEIF/AVIF go through the core's libheif first so `image` can decode the JPEG
        let ext = src.extension().and_then(|e| e.to_str()).unwrap_or("").to_ascii_lowercase();
        let decode_path = if matches!(ext.as_str(), "heic" | "heif" | "avif") {
            let raw = wire::take(tl_core::ffi::tl_display_image(
                c(&src).as_ptr(),
                side,
                c(&cache_dir).as_ptr(),
            ));
            raw.as_str()
                .and_then(|s| serde_json::from_str::<Value>(s).ok())
                .and_then(|v| v.get("ok").and_then(Value::as_str).map(PathBuf::from))
                .unwrap_or_else(|| src.clone())
        } else {
            src.clone()
        };
        let mut decoder = image::ImageReader::open(&decode_path)?.with_guessed_format()?.into_decoder()?;
        let (w, h) = decoder.dimensions();
        anyhow::ensure!(u64::from(w) * u64::from(h) <= MAX_PIXELS, "picture too large");
        let orientation = decoder.orientation().unwrap_or(image::metadata::Orientation::NoTransforms);
        let mut picture = image::DynamicImage::from_decoder(decoder)?;
        picture.apply_orientation(orientation);
        let quality = if whole {
            picture = fit_for_model(picture, side);
            80
        } else {
            if picture.width().max(picture.height()) > side { picture = picture.thumbnail(side, side); }
            95
        };
        let mut out = std::io::Cursor::new(Vec::new());
        image::codecs::jpeg::JpegEncoder::new_with_quality(&mut out, quality).encode_image(&picture.to_rgb8())?;
        let bytes = out.into_inner();
        if let Some(ref dest) = cache_file {
            if let Some(parent) = dest.parent() { let _ = std::fs::create_dir_all(parent); }
            let tmp = dest.with_extension(format!("tmp.{:08x}", rand::random::<u32>()));
            if std::fs::write(&tmp, &bytes).is_ok() {
                if std::fs::rename(&tmp, dest).is_err() { let _ = std::fs::remove_file(&tmp); }
            }
        }
        Ok(bytes)
    }).await;
    match made {
        Ok(Ok(bytes)) => (
            [(header::CONTENT_TYPE, "image/jpeg"), (header::CACHE_CONTROL, "private, max-age=86400")],
            bytes,
        ).into_response(),
        Ok(Err(e)) => (StatusCode::UNPROCESSABLE_ENTITY, format!("{e:#}")).into_response(),
        Err(e) => (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()).into_response(),
    }
}
