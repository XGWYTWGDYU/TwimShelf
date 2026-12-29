//! The recycle bin, and removing the files of what is permanently deleted.
use super::*;

fn checkpoint_wal(db: &Store) -> anyhow::Result<()> {
    let busy: i32 = db.conn().query_row("PRAGMA wal_checkpoint(FULL)", [], |row| row.get(0))?;
    anyhow::ensure!(busy == 0, "library WAL checkpoint could not complete");
    Ok(())
}

impl Library {
    /// Removes the files of permanently deleted media (local and synced deletions). The state
    /// check and the removal happen under the store lock, so a concurrent restore from a peer can
    /// never leave a live media without its file. Returns how many files were removed.
    pub fn settle(&self) -> anyhow::Result<usize> {
        let db = self.db();
        let pending = db.gc_pending()?;
        if pending.is_empty() { return Ok(0); }
        // Checkpoint the delete records before unlinking any of their files.
        checkpoint_wal(&db)?;
        let tx = db.conn().unchecked_transaction()?;
        let mut removed = 0;
        for (id, path) in pending {
            if db.trash_reg(&id)?.state == crate::rules::PURGED {
                // previews kept when the original was offloaded go with it (retried like the file)
                if crate::previews::remove(self, &db, &id).is_err() { continue; }
                // only files inside blobs/ are ever deleted, whatever a row says
                if let Some(p) = path.filter(|p| crate::rules::is_blob_path(p.as_bytes())) {
                    match fs::remove_file(self.dir.join(p)) {
                        Ok(()) => removed += 1,
                        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {},
                        Err(_) => continue, // retain the GC row and retry; never forget a failed deletion
                    }
                }
            }
            db.gc_done(&id)?;
        }
        let _ = db.gc_dead_tags();
        tx.commit()?;
        drop(db);
        self.diag("files_removed_after_deletion", serde_json::json!({ "files": removed }));
        Ok(removed)
    }

    /// Applies one recycle-bin action to each media; returns how many changed. On a full disk the
    /// space reserve is released and the action tried once more, so room can always be made.
    pub fn trash_apply(&self, ids: &[String], a: crate::rules::TrashAction) -> anyhow::Result<usize> {
        match self.trash_apply_once(ids, a) {
            Err(e) if Self::is_disk_full(&e) && self.reserve_path().exists() => {
                let _ = fs::remove_file(self.reserve_path());
                self.diag("space_reserve_released", serde_json::json!({ "action": format!("{a:?}") }));
                self.trash_apply_once(ids, a)
            }
            r => r,
        }
    }

    fn trash_apply_once(&self, ids: &[String], a: crate::rules::TrashAction) -> anyhow::Result<usize> {
        let n = {
            let db = self.db();
            let tx = db.conn().unchecked_transaction()?;
            let mut n = 0;
            for id in ids { if db.trash_action(id, a)? { n += 1; } }
            tx.commit()?;
            n
        };
        self.diag("bin", serde_json::json!({ "action": format!("{a:?}"), "requested": ids.len(), "changed": n }));
        if a == crate::rules::TrashAction::Purge { self.settle()?; }
        Ok(n)
    }

    /// Moves every live media of a post to the bin.
    pub fn trash_post(&self, post_id: &str) -> anyhow::Result<usize> {
        let ids = self.db().action_ids(&[], &[post_id.into()])?;
        self.trash_apply(&ids, crate::rules::TrashAction::Trash)
    }

    /// Empties the bin (every media in it is deleted permanently, on all devices).
    pub fn empty_trash(&self) -> anyhow::Result<usize> {
        let ids: Vec<String> = self.db().trashed_ids()?.into_iter().map(|(id, _)| id).collect();
        self.trash_apply(&ids, crate::rules::TrashAction::Purge)
    }

    /// Days a media stays in the bin before it is deleted automatically (0 = never). Default 30.
    pub fn trash_keep_days(&self) -> u32 {
        self.db().meta_get("trash_keep_days").ok().flatten().and_then(|v| v.parse().ok()).unwrap_or(30)
    }

    pub fn set_trash_keep_days(&self, days: u32) -> anyhow::Result<()> { Ok(self.db().meta_set("trash_keep_days", &days.to_string())?) }

    /// Deletes media that stayed in the bin longer than the retention period.
    pub fn expire_trash(&self, now_ms: u64) -> anyhow::Result<usize> {
        let keep = self.trash_keep_days() as u64 * 86_400_000;
        let ids: Vec<String> = self.db().trashed_ids()?.into_iter()
            .filter(|(_, r)| crate::rules::trash_expired(*r, now_ms, keep)).map(|(id, _)| id).collect();
        self.trash_apply(&ids, crate::rules::TrashAction::Purge)
    }

    pub fn trash_list(&self) -> anyhow::Result<Vec<crate::store::TrashItem>> {
        let mut v = self.db().trash_items()?;
        for t in &mut v { t.item.path = self.dir.join(&t.item.path).to_string_lossy().into_owned(); }
        Ok(v)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn purge_leaves_file_when_checkpoint_is_blocked() {
        let dir = std::env::temp_dir().join(format!("tl-purge-checkpoint-{}", rand::random::<u64>()));
        let lib = Library::open(&dir).unwrap();
        let (id, rel) = lib.put_blob(&crate::testutil::jpg(b"keep until checkpoint"), "jpg").unwrap();
        {
            let db = lib.db();
            db.upsert_post(&crate::model::PostMeta { id: "p".into(), ..Default::default() }).unwrap();
            db.add_media(&id, "p", 0, &MediaKind::Photo, &rel, false).unwrap();
            db.conn().busy_timeout(std::time::Duration::ZERO).unwrap();
        }
        let ids = std::slice::from_ref(&id);
        lib.trash_apply(ids, crate::rules::TrashAction::Trash).unwrap();

        let reader = rusqlite::Connection::open(dir.join("library.sqlite")).unwrap();
        reader.execute_batch("BEGIN").unwrap();
        reader.query_row("SELECT count(*) FROM trash", [], |row| row.get::<_, i64>(0)).unwrap();
        assert!(lib.trash_apply(ids, crate::rules::TrashAction::Purge).is_err());
        assert!(dir.join(&rel).exists());
        assert_eq!(lib.db().gc_pending().unwrap().len(), 1);

        drop(reader);
        assert_eq!(lib.settle().unwrap(), 1);
        assert!(!dir.join(rel).exists());
        assert!(lib.db().gc_pending().unwrap().is_empty());
        drop(lib);
        std::fs::remove_dir_all(dir).unwrap();
    }

    /// A permanent deletion and a restore arriving in the same sync batch: the file of the
    /// (restored) live media must survive the clean-up of the deletion.
    #[test]
    fn deletion_then_restore_in_one_batch_keeps_the_file() {
        use crate::oplog::{LoggedOp, Op};
        let tmp = std::env::temp_dir().join(format!("tl-gc-{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(tmp.join("src/帖子")).unwrap();
        fs::write(tmp.join("src/帖子/1.jpg"), crate::testutil::jpg(b"x")).unwrap();
        let lib = Library::open(tmp.join("lib")).unwrap();
        lib.import_legacy_dir(&tmp.join("src")).unwrap();
        let id = hex::encode(Sha256::digest(crate::testutil::jpg(b"x")));
        let op = |dev: &str, inc, state, hlc| LoggedOp { device: dev.into(), seq: 1, op: Op::Trash { media_id: id.clone(), inc, state, hlc } };
        // device d1 deleted it (incarnation 0), device d2 restored it (incarnation 1)
        lib.db().apply_remote(&[op("d1", 0, crate::rules::PURGED, 10 << 16), op("d2", 1, crate::rules::LIVE, 11 << 16)], |_, _| true).unwrap();
        lib.settle().unwrap();
        assert!(lib.dir.join(crate::oplog::blob_rel(&id, "jpg")).exists(), "live media keeps its file");
        assert_eq!(lib.db().stats().unwrap().photos, 1);
        // the other order of arrival ends the same way
        lib.db().apply_remote(&[op("d3", 0, crate::rules::PURGED, 12 << 16)], |_, _| true).unwrap();
        lib.settle().unwrap();
        assert!(lib.dir.join(crate::oplog::blob_rel(&id, "jpg")).exists());
        fs::remove_dir_all(&tmp).unwrap();
    }
}
