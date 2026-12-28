//! The diagnostics module as the apps use it: what is recorded, and that an export is what its
//! preview showed and names nobody.
#![cfg(feature = "diagnostics")]
use serde_json::Value;
use tl_core::library::Library;
use tl_core::record::{begin, Keep};
use tl_core::{diagnostics, tr};

fn tmp(n: &str) -> std::path::PathBuf {
    let d = std::env::temp_dir().join(format!("tl-diag-{n}-{}-{}", std::process::id(), rand::random::<u32>()));
    std::fs::create_dir_all(&d).unwrap();
    d
}
fn lines(lib: &Library, f: &str) -> Vec<Value> {
    std::fs::read_to_string(lib.dir.join("logs").join(f)).unwrap_or_default().lines().map(|l| serde_json::from_str(l).unwrap()).collect()
}

#[test]
fn operations_exports_and_privacy() {
    let d = tmp("all");
    diagnostics::from_app("error", "ui", r"before the library: C:\Users\Zhang San\a.png");
    diagnostics::start(&d);
    let lib = Library::open(&d).unwrap();
    diagnostics::from_app("nonsense", "ui", "hello");
    let app = lines(&lib, "app.log");
    assert_eq!(app.len(), 2, "a line from before the library was open waits for it");
    assert_eq!((app[0]["level"].as_str(), app[1]["level"].as_str()), (Some("error"), Some("info")));

    // an operation, an event inside it and one inside that, on two threads at once
    let work = |n: u64| {
        let _ = begin(&lib.dir, "test", "outer", Keep::StartAndEnd).run(|| {
            lib.diag("seen", serde_json::json!({ "n": n }));
            begin(&lib.dir, "test", "inner", Keep::End).run(|| -> anyhow::Result<()> { Err(std::io::Error::from(std::io::ErrorKind::PermissionDenied).into()) }).ok();
            Ok(())
        });
    };
    std::thread::scope(|s| { s.spawn(|| work(1)); s.spawn(|| work(2)); });
    drop(begin(&lib.dir, "test", "stopped", Keep::Failure));
    begin(&lib.dir, "test", "quiet", Keep::Failure).run(|| Ok(())).unwrap();
    let all = lines(&lib, "diagnostics.log");
    let named = |n: &str| all.iter().filter(|v| v["event"] == n).cloned().collect::<Vec<_>>();
    let outer = named("outer");
    assert_eq!(outer.len(), 4, "start and end, twice");
    for inner in named("inner") {
        assert_eq!((inner["code"].as_str(), inner["level"].as_str()), (Some("IO_DENIED"), Some("error")));
        assert!(inner["ms"].is_u64() && inner["op"] != inner["parent"]);
        assert_eq!(outer.iter().filter(|o| o["op"] == inner["parent"]).count(), 2);
    }
    let seen = named("seen");
    assert!(seen.len() == 2 && seen[0]["op"] != seen[1]["op"] && seen.iter().all(|s| outer.iter().any(|o| o["op"] == s["op"])));
    assert_eq!(named("stopped")[0]["data"]["state"], "interrupted");
    assert!(named("quiet").is_empty());

    // what other versions and other apps left in the logs, uncleaned
    std::fs::write(lib.dir.join("logs/windows.log"), "2026-12-01 10:00:00 open failed: C:\\Users\\Zhang San\\TwimShelf\\x at 10.20.30.40\n").unwrap();
    std::fs::create_dir_all(lib.dir.join("logs/crashes")).unwrap();
    std::fs::write(lib.dir.join("logs/crashes/a.txt"), "at /home/zhangsan/x and https://x.com/someone/status/1234567890123456789").unwrap();
    let info = r#"{"version":"1.0","home":"/home/zhangsan/x"}"#;
    let shown = diagnostics::preview(&lib, info).unwrap();
    let out = d.join("out.zip");
    let n = diagnostics::export(&lib, &out, info).unwrap();
    let mut z = zip::ZipArchive::new(std::fs::File::open(&out).unwrap()).unwrap();
    assert_eq!((z.len(), shown.as_array().unwrap().len() + 1), (n, n), "the same files, and the manifest");
    let mut read = |n: &str| std::io::read_to_string(z.by_name(n).unwrap()).unwrap();
    for f in shown.as_array().unwrap() {
        let (name, text) = (f["name"].as_str().unwrap(), f["text"].as_str().unwrap());
        // (free space moves between the two)
        if name != "environment.json" { assert_eq!(read(name), text, "{name}"); }
        for secret in ["Zhang San", "zhangsan", "someone", "1234567890123456789", "192.168"] { assert!(!text.contains(secret), "{secret} in {name}"); }
    }
    let db: Value = serde_json::from_str(&read("database.json")).unwrap();
    assert_eq!((db["check"][0].as_str(), db["rows"]["media"].as_i64()), (Some("ok"), Some(0)));
    let recent: Value = serde_json::from_str(&read("recent-operations.json")).unwrap();
    assert!(recent.as_array().unwrap().iter().any(|v| v["event"] == "inner") && recent.as_array().unwrap().iter().any(|v| v["cat"] == "ui"));
    assert!(read("manifest.json").contains("\"id\": \"TS-"));
    assert!(!read(&tr!("readme.name")).is_empty());
    std::fs::remove_dir_all(&d).unwrap();
}
