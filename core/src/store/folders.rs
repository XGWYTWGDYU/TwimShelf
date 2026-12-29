//! Folders and what is in them.
use super::*;

/// One folder on the folders page (`cover_path` is relative to the library until the library
/// resolves it).
#[derive(Debug, serde::Serialize, Clone)]
pub struct FolderOverview { pub name: String, pub count: i64, pub videos: i64, pub cover_id: Option<String>, pub cover_path: Option<String>, pub cover_video: bool }

impl Store {
    pub(crate) fn folder_reg(&self, name: &str) -> rusqlite::Result<Option<crate::crdt::TagReg>> {
        use rusqlite::OptionalExtension;
        self.conn.query_row("SELECT deleted, hlc FROM folder WHERE name=?1", [name], |r| Ok(crate::crdt::TagReg { origin: r.get(0)?, hlc: r.get::<_, i64>(1)? as u64 })).optional()
    }

    fn put_folder(&self, name: &str, r: crate::crdt::TagReg) -> rusqlite::Result<()> {
        self.conn.execute("INSERT INTO folder VALUES(?1,?2,?3) ON CONFLICT(name) DO UPDATE SET deleted=excluded.deleted, hlc=excluded.hlc", params![name, r.origin, r.hlc as i64])?;
        Ok(())
    }

    pub(crate) fn member_reg(&self, folder: &str, media_id: &str) -> rusqlite::Result<Option<crate::crdt::TagReg>> {
        use rusqlite::OptionalExtension;
        self.conn.query_row("SELECT present, hlc FROM folder_media WHERE folder=?1 AND media_id=?2", [folder, media_id],
            |r| Ok(crate::crdt::TagReg { origin: r.get(0)?, hlc: r.get::<_, i64>(1)? as u64 })).optional()
    }

    fn put_member(&self, folder: &str, media_id: &str, r: crate::crdt::TagReg) -> rusqlite::Result<()> {
        self.conn.execute("INSERT INTO folder_media VALUES(?1,?2,?3,?4) ON CONFLICT(folder, media_id) DO UPDATE SET present=excluded.present, hlc=excluded.hlc",
            params![folder, media_id, r.origin, r.hlc as i64])?;
        Ok(())
    }

    fn norm_folder(name: &str) -> String { name.trim().to_string() }

    /// Creates a folder (or brings back a deleted one, empty).
    pub fn create_folder(&self, name: &str) -> rusqlite::Result<String> { self.atomic(|| {
        let name = Self::norm_folder(name);
        if name.is_empty() { return Ok(name); }
        if self.folder_reg(&name)?.map_or(true, |r| r.origin != 0) {
            let r = crate::crdt::TagReg { origin: 0, hlc: self.next_hlc()? };
            self.put_folder(&name, r)?;
            self.record(&crate::oplog::Op::Folder { name: name.clone(), deleted: false, hlc: r.hlc })?;
        }
        Ok(name)
    }) }

    /// Deletes a folder (its media stay in the library). Its memberships are cleared, so a
    /// folder of the same name created later starts empty.
    pub fn delete_folder(&self, name: &str) -> rusqlite::Result<()> { self.atomic(|| {
        let name = Self::norm_folder(name);
        let members: Vec<String> = {
            let mut st = self.conn.prepare("SELECT media_id FROM folder_media WHERE folder=?1 AND present=1")?;
            let v = st.query_map([&name], |r| r.get(0))?.collect::<Result<_, _>>()?;
            v
        };
        for m in members { self.set_member(&name, &m, false)?; }
        let r = crate::crdt::TagReg { origin: 1, hlc: self.next_hlc()? };
        self.put_folder(&name, r)?;
        self.record(&crate::oplog::Op::Folder { name, deleted: true, hlc: r.hlc })
    }) }

    /// Renames a folder: its media go into `new` (created if needed, merged if it exists) and
    /// `old` is deleted, in one transaction. A folder is identified by its name in sync, so on
    /// other devices this arrives as those same ordinary folder records. Returns the media moved.
    pub fn rename_folder(&self, old: &str, new: &str) -> rusqlite::Result<usize> { self.atomic(|| {
        let (old, new) = (Self::norm_folder(old), Self::norm_folder(new));
        if old.is_empty() || new.is_empty() || old == new { return Ok(0); }
        let members: Vec<String> = {
            let mut st = self.conn.prepare("SELECT media_id FROM folder_media WHERE folder=?1 AND present=1")?;
            let v = st.query_map([&old], |r| r.get(0))?.collect::<Result<_, _>>()?;
            v
        };
        let new = self.create_folder(&new)?;
        let mut n = 0;
        for m in &members { if self.set_member(&new, m, true)? { n += 1; } }
        self.delete_folder(&old)?;
        Ok(n)
    }) }

    fn set_member(&self, folder: &str, media_id: &str, present: bool) -> rusqlite::Result<bool> {
        if self.member_reg(folder, media_id)?.map_or(0, |r| r.origin) == present as u8 { return Ok(false); }
        let r = crate::crdt::TagReg { origin: present as u8, hlc: self.next_hlc()? };
        self.put_member(folder, media_id, r)?;
        self.record(&crate::oplog::Op::FolderMedia { folder: folder.into(), media_id: media_id.into(), present, hlc: r.hlc })?;
        Ok(true)
    }

    /// Adds media to a folder (created if needed); returns how many were newly added.
    pub fn add_to_folder(&self, name: &str, media: &[String]) -> rusqlite::Result<usize> { self.atomic(|| {
        let name = self.create_folder(name)?;
        if name.is_empty() { return Ok(0); }
        let mut n = 0;
        for m in media { if self.set_member(&name, m, true)? { n += 1; } }
        Ok(n)
    }) }

    pub fn remove_from_folder(&self, name: &str, media: &[String]) -> rusqlite::Result<usize> { self.atomic(|| {
        let name = Self::norm_folder(name);
        let mut n = 0;
        for m in media { if self.set_member(&name, m, false)? { n += 1; } }
        Ok(n)
    }) }

    /// Puts every live media of these posts into a folder (imports and downloads into a folder:
    /// also media of those posts that were already in the library; `rules::import_folder_member`).
    /// Media of a post that another device recorded and whose file has not arrived yet go in too:
    /// it is the whole post that is meant, and they belong to the folder when they appear.
    pub fn add_posts_to_folder(&self, name: &str, posts: &[String]) -> rusqlite::Result<usize> { self.atomic(|| {
        self.add_to_folder(name, &self.action_ids(&[], posts)?)
    }) }

    pub(crate) fn apply_folder(&self, name: &str, incoming: crate::crdt::TagReg) -> rusqlite::Result<()> {
        let cur = self.folder_reg(name)?;
        let m = cur.map_or(incoming, |c| crate::crdt::merge_tag(c, incoming));
        if Some(m) != cur { self.put_folder(name, m)?; }
        Ok(())
    }

    pub(crate) fn apply_member(&self, folder: &str, media_id: &str, incoming: crate::crdt::TagReg) -> rusqlite::Result<()> {
        let cur = self.member_reg(folder, media_id)?;
        let m = cur.map_or(incoming, |c| crate::crdt::merge_tag(c, incoming));
        if Some(m) != cur { self.put_member(folder, media_id, m)?; }
        Ok(())
    }

    /// Live folders with how many live media each holds.
    pub fn folders(&self) -> rusqlite::Result<Vec<(String, i64)>> {
        let mut st = self.conn.prepare(&format!("SELECT f.name, (SELECT count(*) FROM folder_media fm JOIN media m ON m.id=fm.media_id WHERE fm.folder=f.name AND fm.present=1 AND {LIVE_SQL}) FROM folder f WHERE f.deleted=0 ORDER BY f.name"))?;
        let v = st.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?.collect();
        v
    }

    /// The folders page: every live folder with its live media count, how many are videos, and
    /// a cover (the media put in most recently whose file is here: id, path, kind).
    pub fn folder_overview(&self) -> rusqlite::Result<Vec<FolderOverview>> {
        let mut st = self.conn.prepare(&format!("SELECT f.name,
            (SELECT count(*) FROM folder_media fm JOIN media m ON m.id=fm.media_id WHERE fm.folder=f.name AND fm.present=1 AND {LIVE_SQL}),
            (SELECT count(*) FROM folder_media fm JOIN media m ON m.id=fm.media_id WHERE fm.folder=f.name AND fm.present=1 AND m.kind='video' AND {LIVE_SQL}),
            (SELECT m.id || char(9) || m.kind || char(9) || m.path FROM folder_media fm JOIN media m ON m.id=fm.media_id
               WHERE fm.folder=f.name AND fm.present=1 AND {LIVE_SQL} AND NOT EXISTS(SELECT 1 FROM want_blob w WHERE w.media_id=m.id)
               ORDER BY fm.hlc DESC LIMIT 1)
            FROM folder f WHERE f.deleted=0 ORDER BY f.name"))?;
        let v = st.query_map([], |r| {
            let cover: Option<String> = r.get(3)?;
            let cover = cover.and_then(|c| { let mut p = c.splitn(3, '\t'); Some((p.next()?.to_string(), p.next()?.to_string(), p.next()?.to_string())) });
            Ok(FolderOverview { name: r.get(0)?, count: r.get(1)?, videos: r.get(2)?,
                cover_id: cover.as_ref().map(|c| c.0.clone()), cover_video: cover.as_ref().map_or(false, |c| c.1 == "video"), cover_path: cover.map(|c| c.2) })
        })?.collect();
        v
    }

    /// Live folders a media is in.
    pub fn folders_of(&self, media_id: &str) -> rusqlite::Result<Vec<String>> {
        let mut st = self.conn.prepare_cached("SELECT fm.folder FROM folder_media fm JOIN folder f ON f.name=fm.folder WHERE fm.media_id=?1 AND fm.present=1 AND f.deleted=0 ORDER BY fm.folder")?;
        let v = st.query_map([media_id], |r| r.get(0))?.collect();
        v
    }

    /// Every (media, folder), as `folders_of` lists them.
    pub(crate) fn all_folder_media(&self) -> rusqlite::Result<Vec<(String, String)>> {
        let mut st = self.conn.prepare("SELECT fm.media_id, fm.folder FROM folder_media fm JOIN folder f ON f.name=fm.folder WHERE fm.present=1 AND f.deleted=0 ORDER BY fm.media_id, fm.folder")?;
        let v = st.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?.collect();
        v
    }
}
