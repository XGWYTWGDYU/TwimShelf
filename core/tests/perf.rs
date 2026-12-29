//! Performance checks at personal-library scale. Run: `cargo test --release --test perf -- --ignored --nocapture`
use std::time::Instant;
use tl_core::library::{FeedRequest, Library};
use tl_core::model::{MediaKind, Origin, PostMeta, SearchScope};

fn req(terms: &[&str]) -> FeedRequest {
    FeedRequest { whole_posts: false, newest_first: false, sort: Default::default(), terms: terms.iter().map(|s| s.to_string()).collect(), scope: SearchScope::Both, seed: Some(7), fields: Default::default(), filter: Default::default() }
}

#[test]
#[ignore]
fn feed_and_search_at_100k_media() {
    let dir = std::env::temp_dir().join(format!("tl-perf-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let lib = Library::open(&dir).unwrap();
    let words = ["墙", "白墙", "猫", "天空", "城市", "夜景", "人像", "风景", "蓝色", "红色", "插画", "照片", "室内", "海", "山", "花", "狗", "车", "食物", "截图"];
    let t = Instant::now();
    {
        let db = lib.db();
        let tx = db.conn().unchecked_transaction().unwrap();
        for p in 0..40_000u32 {
            db.upsert_post(&PostMeta { id: format!("p{p}"), text: Some(format!("帖子 {p}")), author_name: Some("作者".into()), screen_name: Some("user".into()), url: None, created_at: None }).unwrap();
            for k in 0..(1 + p % 4) {
                let id = format!("{:064x}", (p as u64) << 8 | k as u64);
                db.add_media(&id, &format!("p{p}"), k as i64, &MediaKind::Photo, &format!("blobs/00/{id}.jpg"), false).unwrap();
                for j in 0..3 { db.tag_media(&id, words[((p as usize) * 7 + k as usize * 3 + j) % words.len()], if j == 0 { Origin::USER } else { Origin::AI }).unwrap(); }
            }
        }
        tx.commit().unwrap();
    }
    let media: i64 = lib.db().conn().query_row("SELECT count(*) FROM media", [], |r| r.get(0)).unwrap();
    println!("built {media} media / {} tag rows in {:?}", lib.db().conn().query_row("SELECT count(*) FROM tag_media", [], |r| r.get::<_, i64>(0)).unwrap(), t.elapsed());

    let mut report = vec![];
    for (name, r) in [("full feed (shuffled)", req(&[])), ("search 墙", req(&["墙"])), ("search 墙+猫", req(&["墙", "猫"]))] {
        let _ = lib.feed(&r).unwrap();
        let t = Instant::now();
        let n = lib.feed(&r).unwrap().len();
        report.push(format!("{name}: {n} items in {:?}", t.elapsed()));
    }
    for l in &report { println!("{l}"); }
    let t = Instant::now();
    let n = lib.feed(&req(&[])).unwrap().len();
    assert!(t.elapsed().as_millis() < 2000, "full feed of {n} items took {:?}", t.elapsed());
    std::fs::remove_dir_all(&dir).unwrap();
}

/// From a closed library to the first cards, as the apps do it: open, then the first page's feed
/// (with the JSON the apps receive), the other order, and the statistics. A library with real
/// files and 40% of the originals offloaded (optimize storage).
#[test]
#[ignore]
fn cold_start_to_first_cards() {
    use tl_core::offload::Residency;
    let dir = std::env::temp_dir().join(format!("tl-perf-start-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let words = ["墙", "白墙", "猫", "天空", "城市", "夜景", "人像", "风景", "蓝色", "红色", "插画", "照片", "室内", "海", "山", "花", "狗", "车", "食物", "截图"];
    let t = Instant::now();
    {
        let lib = Library::open(&dir).unwrap();
        let db = lib.db();
        let tx = db.conn().unchecked_transaction().unwrap();
        for p in 0..20_000u32 {
            db.upsert_post(&PostMeta { id: format!("p{p}"), text: Some(format!("帖子 {p}")), author_name: Some("作者".into()), screen_name: Some("user".into()), url: None, created_at: None }).unwrap();
            for k in 0..(1 + p % 4) {
                let id = format!("{:064x}", ((p as u64) << 8 | k as u64).wrapping_mul(0x9E37_79B9_7F4A_7C15));
                let rel = format!("blobs/{}/{id}.jpg", &id[..2]);
                db.add_media(&id, &format!("p{p}"), k as i64, &MediaKind::Photo, &rel, false).unwrap();
                for j in 0..3 { db.tag_media(&id, words[((p as usize) * 7 + k as usize * 3 + j) % words.len()], if j == 0 { Origin::USER } else { Origin::AI }).unwrap(); }
                // (a real library knows nearly every media's size)
                db.set_media_sizes(&[(id.as_str(), 1200, 900)]).unwrap();
                if (p + k) % 5 < 2 {
                    db.set_residency(&id, Residency::Offloaded, 1).unwrap();
                } else {
                    let f = dir.join(&rel);
                    std::fs::create_dir_all(f.parent().unwrap()).unwrap();
                    std::fs::write(&f, b"jpg").unwrap();
                }
            }
        }
        tx.commit().unwrap();
    }
    println!("built in {:?}", t.elapsed());
    for round in 0..3 {
        // the first round: the day the file checks run (orphans, offloaded originals back on disk)
        if round == 0 { Library::open(&dir).unwrap().file_checks_due(); }
        let t = Instant::now();
        let lib = Library::open(&dir).unwrap();
        let open = t.elapsed();
        let t = Instant::now();
        let first = lib.feed_packed(&FeedRequest { newest_first: true, seed: None, ..req(&[]) }).unwrap();
        let json = serde_json::to_vec(&first).unwrap();
        let feed1 = t.elapsed();
        let t = Instant::now();
        let other = serde_json::to_vec(&lib.feed_packed(&req(&[])).unwrap()).unwrap();
        let feed2 = t.elapsed();
        let t = Instant::now();
        let _ = lib.db().stats().unwrap();
        let stats = t.elapsed();
        println!("round {round}: open {open:?} · first feed {feed1:?} ({} KB) · other order {feed2:?} ({} KB) · stats {stats:?}", json.len() / 1024, other.len() / 1024);
    }
    std::fs::remove_dir_all(&dir).unwrap();
}

/// What the screens ask for again and again: the statistics (50,000 media), a thumbnail that was
/// already made (also while something else holds the library), and the size of a new picture.
#[test]
#[ignore]
fn statistics_thumbnails_and_picture_sizes() {
    use image::{codecs::jpeg::JpegEncoder, Rgb, RgbImage};
    let dir = std::env::temp_dir().join(format!("tl-perf-small-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let lib = Library::open(&dir).unwrap();
    {
        let db = lib.db();
        let tx = db.conn().unchecked_transaction().unwrap();
        for p in 0..25_000u32 {
            db.upsert_post(&PostMeta { id: format!("p{p}"), ..Default::default() }).unwrap();
            for k in 0..2 {
                let id = format!("{:064x}", ((p as u64) << 8 | k).wrapping_mul(0x9E37_79B9_7F4A_7C15));
                let kind = if p % 9 == 0 { MediaKind::Video } else { MediaKind::Photo };
                db.add_media(&id, &format!("p{p}"), k as i64, &kind, &format!("blobs/{}/{id}.jpg", &id[..2]), false).unwrap();
                for j in 0..5 { db.tag_media(&id, &format!("标签{}", (p as usize * 7 + k as usize * 3 + j * j) % 2000), if j == 0 { Origin::USER } else { Origin::AI }).unwrap(); }
            }
        }
        tx.commit().unwrap();
    }
    let mean = |name: &str, n: u32, f: &mut dyn FnMut(u32)| {
        f(0);
        let t = Instant::now();
        for i in 0..n { f(i); }
        println!("{name}: {:?}", t.elapsed() / n);
    };
    mean("statistics, 50,000 media", 20, &mut |_| { lib.db().stats().unwrap(); });

    // 200 photos of 1200×900 (noise: as large as a photo's file)
    let ids: Vec<(String, std::path::PathBuf)> = (0..200u32).map(|n| {
        let mut x = n + 1;
        let image = RgbImage::from_fn(1200, 900, |_, _| { x ^= x << 13; x ^= x >> 17; x ^= x << 5; Rgb([x as u8, (x >> 8) as u8, (x >> 16) as u8]) });
        let mut bytes = vec![];
        JpegEncoder::new_with_quality(&mut bytes, 80).encode_image(&image).unwrap();
        let (sha, rel) = lib.put_blob(&bytes, "jpg").unwrap();
        lib.db().add_media(&sha, "p1", 10 + n as i64, &MediaKind::Photo, &rel, false).unwrap();
        (sha, lib.dir.join(rel))
    }).collect();
    let cache = dir.join("cache");
    for (id, _) in &ids { tl_core::thumbs::thumbnail(&lib, id, 384, &cache).unwrap(); }
    mean("a thumbnail already made", 2000, &mut |i| { tl_core::thumbs::thumbnail(&lib, &ids[i as usize % 200].0, 384, &cache).unwrap(); });
    mean("a picture's size", 200, &mut |i| { assert_eq!(tl_core::media_size::read(&ids[i as usize].1, false), Some((1200, 900))); });
    std::fs::remove_dir_all(&dir).unwrap();
}
