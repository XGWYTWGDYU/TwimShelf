use tl_core::{library::{FeedFilter, SearchFields}, model::{MediaKind, Origin, PostMeta, SearchScope}, oplog::VersionVector, rules::TrashAction, store::Store};

#[test]
fn feed_details_preserve_sources_and_aliases_across_query_chunks() {
    let db = Store::open(":memory:").unwrap();
    let tx = db.conn().unchecked_transaction().unwrap();
    db.upsert_post(&PostMeta { id: "p".into(), ..Default::default() }).unwrap();
    for n in 0..405 {
        let id = format!("{n:064x}");
        db.add_media(&id, "p", n, &MediaKind::Photo, &format!("blobs/00/{id}.jpg"), false).unwrap();
        db.tag_media(&id, "old", Origin::USER).unwrap();
        db.retag(&id, "model-b", &["old".into()], false).unwrap();
        db.retag(&id, "model-a", &["new".into()], false).unwrap();
    }
    db.rename_tag("old", "new").unwrap();
    let last = format!("{:064x}",404);
    db.set_bad(&last, Some("decode")).unwrap();
    tx.commit().unwrap();
    let items = db.feed_filtered(&[], &[], SearchScope::Both, SearchFields::default(), &FeedFilter::default()).unwrap();
    assert_eq!(items.len(), 405);
    for item in &items {
        assert_eq!(item.tags.len(), 1);
        assert_eq!(item.tags[0].label, "new");
        assert_eq!(item.tags[0].origin, 3);
        assert_eq!(item.tags[0].models, ["model-a", "model-b"]);
        assert_eq!(item.bad.as_deref(), if item.media_id == last { Some("decode") } else { None });
    }
}

#[test]
fn outgoing_log_snapshot_is_bounded_and_next_session_sends_new_writes() {
    let db = Store::open(":memory:").unwrap();
    for id in ["first", "second", "third"] { db.upsert_post(&PostMeta { id: id.into(), ..Default::default() }).unwrap(); }
    let upper = db.version_vector().unwrap();
    db.upsert_post(&PostMeta { id: "later".into(), ..Default::default() }).unwrap();
    let mut cursor = VersionVector::new();
    let mut count = 0;
    loop {
        let batch = db.ops_since_until(&cursor, &upper, 1).unwrap();
        if batch.is_empty() { break; }
        for op in batch { count += 1; cursor.insert(op.device, op.seq); }
    }
    // each new post is two records: the post, and when it came into the library
    assert_eq!(count, 6);
    assert_eq!(cursor, upper);
    assert_eq!(db.ops_since(&cursor, 10).unwrap().len(), 2);
}

/// The statistics are counted on their own: they must always agree with the lists.
#[test]
fn statistics_agree_with_the_lists() {
    use rand::{Rng, SeedableRng};
    let mut rng = rand::rngs::StdRng::seed_from_u64(20261230);
    for _ in 0..40 {
        let db = Store::open(":memory:").unwrap();
        let (media, tags) = (rng.gen_range(0..25u32), rng.gen_range(1..8u32));
        for n in 0..media {
            let kind = if rng.gen_bool(0.3) { MediaKind::Video } else { MediaKind::Photo };
            db.upsert_post(&PostMeta { id: format!("p{}", n / 2), ..Default::default() }).unwrap();
            db.add_media(&format!("m{n}"), &format!("p{}", n / 2), n as i64, &kind, &format!("m{n}.jpg"), false).unwrap();
        }
        for _ in 0..60 {
            let (m, t, to) = (format!("m{}", rng.gen_range(0..media.max(1))), format!("t{}", rng.gen_range(0..tags)), format!("t{}", rng.gen_range(0..tags)));
            match rng.gen_range(0..12) {
                0..=6 => { if media > 0 { db.tag_media(&m, &t, if rng.gen_bool(0.5) { Origin::USER } else { Origin::AI }).unwrap(); } }
                7 => { let _ = db.untag_media(&m, &t); }
                8 => { let _ = db.rename_tag(&t, &to); }
                9 => { let _ = db.undo_rename(&t); }
                10 => { let _ = db.trash_action(&m, TrashAction::Trash); }
                _ => { let _ = db.trash_action(&m, if rng.gen_bool(0.6) { TrashAction::Restore } else { TrashAction::Purge }); }
            }
            let s = db.stats().unwrap();
            assert_eq!(s.tags, db.all_tags().unwrap().len() as i64);
            let live = |what: &str| db.conn().query_row(&format!("SELECT count({what}) FROM media m WHERE NOT EXISTS(SELECT 1 FROM trash x WHERE x.media_id=m.id AND x.state!=0)"), [], |r| r.get::<_, i64>(0)).unwrap();
            assert_eq!((s.posts, s.photos, s.videos), (live("DISTINCT post_id"), live("nullif(kind,'video')"), live("nullif(kind,'photo')")));
        }
    }
}
