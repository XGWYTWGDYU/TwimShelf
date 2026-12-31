//! The tagging queue (see `tagging`).
use super::*;

/// Media no model has analysed yet (the default model can change without re-tagging).
#[no_mangle]
pub extern "C" fn tl_ai_pending(limit: i64) -> *mut c_char {
    with(|l| Ok(abs(&l, l.db().media_needing_ai(limit)?)))
}

/// The media to tag with the picture each can be read from: its original, or for an offloaded one
/// its preview (`tl_media_view_path`); one with neither (a video without its poster yet) waits.
fn abs(l: &Library, v: Vec<crate::tagging::MediaRef>) -> Vec<crate::tagging::MediaRef> {
    v.into_iter().filter_map(|mut m| {
        let original = l.dir.join(&m.path);
        if original.is_file() { m.path = original.to_string_lossy().into_owned(); return Some(m); }
        let view = crate::previews::view_path(l, &m.media_id).ok().flatten()?;
        m.path = view.path;
        // a preview is a picture, whatever the media is: the app reads it as a photo
        if !view.original { m.kind = "photo".into(); }
        Some(m)
    }).collect()
}

/// Media this device gave up analysing, with the reason.
#[no_mangle]
pub extern "C" fn tl_ai_failures() -> *mut c_char { with(|l| Ok(l.db().ai_failures()?)) }

/// Try them again on this device.
#[no_mangle]
pub extern "C" fn tl_ai_failures_clear() -> *mut c_char { with(|l| Ok(l.db().ai_failures_clear()?)) }

/// (analysed by any model, total).
#[no_mangle]
pub extern "C" fn tl_ai_counts() -> *mut c_char { with(|l| Ok(l.db().ai_counts()?)) }

#[derive(Deserialize)]
struct AiApply { epoch: u64, media_id: String, model: String, labels: Vec<String>, #[serde(default)] replace_old: bool }

/// Applies one model's labels; `replace_old` removes unendorsed AI tags not proposed again.
#[no_mangle]
pub extern "C" fn tl_ai_apply(json: *const c_char) -> *mut c_char {
    with(|l| { let a: AiApply = serde_json::from_str(&s(json))?; l.apply_ai_tags_at(a.epoch, &a.media_id, &a.model, &a.labels, a.replace_old) })
}

/// Tags the library, or chosen media, in the background. `json`: a `Start` (tagging/mod.rs): `{model,
/// title, scope: "new" | "media" | "all", media: [id], replace_old, auto}`. Returns the status.
#[no_mangle]
pub extern "C" fn tl_tagging_start(json: *const c_char) -> *mut c_char {
    with(|l| {
        let t = crate::tagging::tagger();
        t.start(l, serde_json::from_str(&s(json))?)?;
        Ok(t.status(0, std::time::Duration::ZERO, false))
    })
}

/// `step`: "stop" (what runs and what waits; automatic runs too, until someone asks again), "cancel"
/// (without holding those off), "end" (the same, and back once the run is over), "pause" (goes on from the
/// picture it was on with), "resume"; "hold" (someone uses the computer: new media wait, unless a service
/// tags them) and "release". Returns the status.
#[no_mangle]
pub extern "C" fn tl_tagging_control(step: *const c_char) -> *mut c_char {
    // (these count before a library is open too)
    let held = s(step);
    if held == "hold" || held == "release" || held == "auto_off" {
        return respond(|| {
            let t = crate::tagging::tagger();
            // ("auto_off": automatic tagging was switched off, a stop no longer holds)
            match held.as_str() { "hold" => t.hold(), "release" => t.release(crate::library::current()), _ => t.forget_stop() }
            Ok(t.status(0, std::time::Duration::ZERO, false))
        });
    }
    with(|l| {
        let t = crate::tagging::tagger();
        match s(step).as_str() {
            "stop" => t.stop(true),
            "cancel" => t.stop(false),
            "end" => t.stop_and_wait(),
            "pause" => t.pause(),
            "resume" => t.resume(l),
            other => anyhow::bail!("unknown step {other}"),
        }
        Ok(t.status(0, std::time::Duration::ZERO, false))
    })
}

/// The queue's `Status` (tagging/mod.rs), once its version is past `seen` or after `wait_ms`.
/// `frames`: the caller answers `wants` with `tl_tagging_frame`.
#[no_mangle]
pub extern "C" fn tl_tagging_status(seen: u64, wait_ms: u32, frames: bool) -> *mut c_char {
    respond(|| Ok(crate::tagging::tagger().status(seen, std::time::Duration::from_millis(wait_ms.min(30_000) as u64), frames)))
}

/// The picture the status `wants`: a frame of a video, or a photo the core cannot decode, as a JPEG or
/// PNG file (copied: the caller removes its own). Empty: it cannot be read here either.
#[no_mangle]
pub extern "C" fn tl_tagging_frame(media_id: *const c_char, picture_path: *const c_char) -> *mut c_char {
    respond(|| { let p = s(picture_path); crate::tagging::tagger().frame(&s(media_id), (!p.is_empty()).then(|| Path::new(&p))); Ok(()) })
}
