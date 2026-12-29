//! Values of this device (`meta`) and settings shared by every device.
use super::*;

impl Store {
    pub fn meta_get(&self, k: &str) -> rusqlite::Result<Option<String>> {
        use rusqlite::OptionalExtension;
        self.conn.query_row("SELECT v FROM meta WHERE k=?1", [k], |r| r.get(0)).optional()
    }

    pub fn meta_set(&self, k: &str, v: &str) -> rusqlite::Result<()> {
        self.conn.execute("INSERT OR REPLACE INTO meta VALUES(?1,?2)", [k, v]).map(|_| ())
    }

    pub(crate) fn settings_with_prefix(&self, prefix: &str) -> rusqlite::Result<Vec<(String, String)>> {
        let mut st = self.conn.prepare("SELECT key, value FROM setting WHERE value IS NOT NULL AND substr(key, 1, length(?1))=?1")?;
        let v = st.query_map([prefix], |r| Ok((r.get(0)?, r.get(1)?)))?.collect();
        v
    }

    /// A setting shared by every device (None = the default).
    pub fn setting(&self, key: &str) -> rusqlite::Result<Option<String>> {
        use rusqlite::OptionalExtension;
        Ok(self.conn.query_row("SELECT value FROM setting WHERE key=?1", [key], |r| r.get::<_, Option<String>>(0)).optional()?.flatten())
    }

    /// Changes a shared setting here and on every device (None = back to the default).
    pub fn set_setting(&self, key: &str, value: Option<&str>) -> rusqlite::Result<()> { self.atomic(|| {
        if self.setting(key)?.as_deref() == value { return Ok(()); }
        let reg = (self.next_hlc()?, value.map(str::to_string));
        self.apply_setting(key, reg.clone())?;
        self.record(&crate::oplog::Op::Setting { key: key.into(), value: reg.1, hlc: reg.0 })
    }) }

    pub(crate) fn apply_setting(&self, key: &str, incoming: (u64, Option<String>)) -> rusqlite::Result<()> {
        use rusqlite::OptionalExtension;
        let cur: Option<(u64, Option<String>)> = self.conn.query_row("SELECT hlc, value FROM setting WHERE key=?1", [key], |r| Ok((r.get::<_, i64>(0)? as u64, r.get(1)?))).optional()?;
        let m = cur.clone().map_or(incoming.clone(), |c| crate::tags::rules::merge_alias(c, incoming));
        if Some(&m) != cur.as_ref() {
            self.conn.execute("INSERT INTO setting VALUES(?1,?2,?3) ON CONFLICT(key) DO UPDATE SET value=excluded.value, hlc=excluded.hlc", params![key, m.1, m.0 as i64])?;
        }
        Ok(())
    }
}
