//! The C ABI of optimize storage (plan task D2): the JSON every front end reads. One test, since
//! the C functions work on the one library the process has open.
use std::ffi::{CStr, CString};
use tl_core::{ffi::*, library::{Library, PackedFeed}, model::{MediaKind, PostMeta}, offload::{DeviceKind, Role}};

fn text(value: &str) -> CString { CString::new(value).unwrap() }
fn take(pointer: *mut std::ffi::c_char) -> String {
    assert!(!pointer.is_null());
    let value = unsafe { CStr::from_ptr(pointer) }.to_str().unwrap().to_owned();
    tl_string_free(pointer); value
}
fn ok(pointer: *mut std::ffi::c_char) -> serde_json::Value {
    let json: serde_json::Value = serde_json::from_str(&take(pointer)).unwrap();
    assert!(json.get("error").is_none(), "{json}"); json["ok"].clone()
}
fn photo(lib: &Library, seed: u8) -> String {
    let img = image::RgbImage::from_fn(40, 30, |x, y| image::Rgb([x as u8 ^ seed, y as u8, seed]));
    let mut out = std::io::Cursor::new(Vec::new());
    image::codecs::jpeg::JpegEncoder::new_with_quality(&mut out, 90).encode_image(&img).unwrap();
    let (id, rel) = lib.put_blob(&out.into_inner(), "jpg").unwrap();
    let db = lib.db();
    db.upsert_post(&PostMeta { id: "p".into(), ..Default::default() }).unwrap();
    db.add_media(&id, "p", seed as i64, &MediaKind::Photo, &rel, false).unwrap();
    id
}

#[test]
fn offload_functions_answer_what_the_front_ends_read() {
    let root = std::env::temp_dir().join(format!("tl-offload-ffi-{}", rand::random::<u64>()));
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis() as u64;
    // a library where one original is offloaded (a server confirmed it) and one is not
    let (kept, gone, video) = {
        let lib = Library::open(&root).unwrap();
        let (kept, gone) = (photo(&lib, 1), photo(&lib, 2));
        let (video, rel) = lib.put_blob(b"\0\0\0\x18ftypmp42not really a movie", "mp4").unwrap();
        lib.db().add_media(&video, "p", 9, &MediaKind::Video, &rel, false).unwrap();
        assert!(tl_core::offloader::switch_role(&lib, Role::Offloading, 0, true).unwrap());
        tl_core::previews::make_photo_preview(&lib, &gone).unwrap();
        let db = lib.db();
        db.record_copy(&gone, "srv", 1, 0, now).unwrap();
        db.copy_peer_seen("srv", DeviceKind::Server, now).unwrap();
        db.set_peer_full("srv", true).unwrap();
        drop(db);
        tl_core::offloader::note_checked(&lib, &gone, "srv", 1, 0, now);
        assert!(tl_core::offloader::offload_one(&lib, &gone).unwrap());
        (kept, gone, video)
    };
    assert!(tl_open(text(root.to_str().unwrap()).as_ptr()));

    let s = ok(tl_offload_status());
    assert_eq!(s["offloading"], true);
    assert_eq!(s["offloaded"], 1);
    assert!(s["offloaded_bytes"].as_u64().unwrap() > 0);
    assert_eq!(s["full_server"], true);
    assert_eq!(s["policy"], serde_json::json!({"mode": "low_disk", "min_free": 5_000_000_000u64}));
    assert_eq!(ok(tl_offload_switch(true)), serde_json::json!({"reason": "unchanged"}));

    ok(tl_offload_set_policy(text(r#"{"mode":"target","bytes":123}"#).as_ptr()));
    assert_eq!(ok(tl_offload_status())["policy"], serde_json::json!({"mode": "target", "bytes": 123}));
    let bad: serde_json::Value = serde_json::from_str(&take(tl_offload_set_policy(text(r#"{"mode":"never"}"#).as_ptr()))).unwrap();
    assert!(bad.get("error").is_some(), "an unknown policy is refused");

    // what to show: the original, or the preview
    let v = ok(tl_media_view_path(text(&kept).as_ptr()));
    assert_eq!(v["original"], true);
    assert!(std::path::Path::new(v["path"].as_str().unwrap()).is_file());
    let v = ok(tl_media_view_path(text(&gone).as_ptr()));
    assert_eq!(v["original"], false);
    assert!(v["path"].as_str().unwrap().contains("previews"));
    assert_eq!(ok(tl_media_view_path(text(&"0".repeat(64)).as_ptr())), serde_json::Value::Null);

    // the feed marks the offloaded one (its own list; nothing else changes)
    let req = text(r#"{"scope":"both","seed":42}"#);
    let packed: serde_json::Value = serde_json::from_str(&take(tl_feed_packed(req.as_ptr()))).unwrap();
    let feed: PackedFeed = serde_json::from_value(packed["ok"].clone()).unwrap();
    let items = feed.unpack();
    assert_eq!(items.iter().filter(|i| i.offloaded).map(|i| i.media_id.clone()).collect::<Vec<_>>(), vec![gone.clone()]);
    assert_eq!(feed.offloaded.len(), 1);
    let plain = ok(tl_feed(req.as_ptr()));
    let flags: Vec<(String, bool)> = plain.as_array().unwrap().iter().map(|i| (i["media_id"].as_str().unwrap().to_string(), i["offloaded"].as_bool().unwrap())).collect();
    assert!(flags.contains(&(gone.clone(), true)) && flags.contains(&(kept.clone(), false)));

    // in use, viewed, and a pass of the policy (target 123 bytes: the kept one may not go, no confirmations)
    tl_media_hold(text(&kept).as_ptr(), true);
    assert!(tl_core::offloader::leased(&kept));
    tl_media_hold(text(&kept).as_ptr(), false);
    assert!(!tl_core::offloader::leased(&kept));
    ok(tl_media_used(text(&kept).as_ptr()));
    let r = ok(tl_offload_run());
    assert_eq!(r["removed"], 0);
    assert_eq!(r["previews_made"], 1, "the kept photo got its preview first (a video's poster comes from the app)");
    assert!(r["still_needed"].as_u64().unwrap() > 0);

    // fetching on demand: no device was synced with, so nothing can be fetched
    assert_eq!(ok(tl_media_ensure_status(text(&gone).as_ptr())), serde_json::Value::Null);
    ok(tl_media_ensure(text(&gone).as_ptr()));
    let mut status = serde_json::Value::Null;
    for _ in 0..200 {
        status = ok(tl_media_ensure_status(text(&gone).as_ptr()));
        if status["state"] != "running" { break; }
        std::thread::sleep(std::time::Duration::from_millis(10));
    }
    assert_eq!(status["state"], "unavailable", "{status}");
    tl_media_ensure_cancel(text(&gone).as_ptr());

    // a video's poster from the front end: kept as its preview
    let img = image::RgbImage::from_fn(64, 36, |x, _| image::Rgb([x as u8, 0, 0]));
    let poster = root.join("poster.jpg");
    img.save(&poster).unwrap();
    let missing: serde_json::Value = serde_json::from_str(&take(tl_store_poster(text(&"0".repeat(64)).as_ptr(), text(poster.to_str().unwrap()).as_ptr()))).unwrap();
    assert!(missing.get("error").is_some(), "no such media: refused");
    ok(tl_store_poster(text(&video).as_ptr(), text(poster.to_str().unwrap()).as_ptr()));
    assert!(root.join(tl_core::previews::preview_rel(&video, tl_core::previews::Kind::Poster).unwrap()).is_file());
    assert_eq!(ok(tl_media_view_path(text(&video).as_ptr()))["original"], true, "the video itself is still here");

    // switching back: the offloaded original is asked for again
    assert_eq!(ok(tl_offload_switch(false)), serde_json::json!({"switched": true}));
    let s = ok(tl_offload_status());
    assert_eq!((s["offloading"].as_bool(), s["offloaded"].as_u64()), (Some(false), Some(0)));
    assert_eq!(ok(tl_offload_switch(false)), serde_json::json!({"reason": "unchanged"}));
    let _ = std::fs::remove_dir_all(&root);
}
