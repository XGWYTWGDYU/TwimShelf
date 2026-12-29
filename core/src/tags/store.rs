//! Tags in the store: on media, under their current names, with the models that proposed them.
use crate::model::Origin;
use crate::store::{Store, LIVE_SQL};
use rusqlite::params;

#[derive(Debug, serde::Serialize)]
pub struct TagCount { pub label: String, pub count: i64, pub user: i64, pub ai: i64 }

impl Store {
    fn tag_reg(&self, media_id: &str, label: &str) -> rusqlite::Result<Option<crate::tags::rules::TagBits>> {
        use rusqlite::OptionalExtension;
        self.conn().query_row("SELECT tm.origin, tm.h_user, tm.h_ai FROM tag_media tm JOIN tag t ON t.id=tm.tag_id WHERE tm.media_id=?1 AND t.label=?2",
            params![media_id, label], |r| Ok(crate::tags::rules::TagBits { origin: r.get(0)?, h_user: r.get::<_, i64>(1)? as u64, h_ai: r.get::<_, i64>(2)? as u64 })).optional()
    }

    /// Writes a register value unconditionally (callers have already merged).
    fn put_tag_reg(&self, media_id: &str, label: &str, reg: crate::tags::rules::TagBits) -> rusqlite::Result<()> {
        self.ensure_tag(label)?;
        self.conn().execute("INSERT INTO tag_media(media_id, tag_id, origin, hlc, h_user, h_ai) SELECT ?1, id, ?3, ?4, ?5, ?6 FROM tag WHERE label=?2
            ON CONFLICT DO UPDATE SET origin=excluded.origin, hlc=excluded.hlc, h_user=excluded.h_user, h_ai=excluded.h_ai",
            params![media_id, label, reg.origin, reg.hlc() as i64, reg.h_user as i64, reg.h_ai as i64])?;
        Ok(())
    }

    /// The name a label is shown as after rename rules (the label itself when not renamed).
    pub fn canonical(&self, label: &str) -> rusqlite::Result<String> {
        use rusqlite::OptionalExtension;
        let l = label.trim().to_lowercase();
        Ok(self.conn().query_row("SELECT c.label FROM tag_c c JOIN tag r ON r.id=c.raw_id WHERE r.label=?1", [&l], |r| r.get(0)).optional()?
            .or(self.conn().query_row("SELECT dst FROM tag_alias WHERE src=?1 AND dst IS NOT NULL", [&l], |r| r.get(0)).optional()?)
            .unwrap_or(l))
    }

    /// Raw labels on a media that are shown as `canon`, with their registers.
    fn raws_of(&self, media_id: &str, canon: &str) -> rusqlite::Result<Vec<(String, u8)>> {
        let mut st = self.conn().prepare_cached("SELECT r.label, tm.origin FROM tag_media tm JOIN tag_c c ON c.raw_id=tm.tag_id JOIN tag r ON r.id=tm.tag_id WHERE tm.media_id=?1 AND c.label=?2")?;
        let v = st.query_map(params![media_id, canon], |r| Ok((r.get(0)?, r.get(1)?)))?.collect();
        v
    }

    /// Effective origin of a (renamed) tag on a media: the OR of every raw label shown as it.
    fn eff_origin(&self, media_id: &str, canon: &str) -> rusqlite::Result<u8> {
        Ok(self.raws_of(media_id, canon)?.iter().fold(0, |a, (_, o)| a | o) & 3)
    }

    /// Sets the origin bits of one raw label. Only the bits that change are written (so a
    /// concurrent change of the other bit on another device is kept); a removal writes both.
    fn write_raw(&self, media_id: &str, label: &str, origin: u8) -> rusqlite::Result<()> {
        let existing = self.tag_reg(media_id, label)?;
        let cur = existing.map_or(0, |r| r.origin);
        if cur == origin && (origin != 0 || existing.is_some()) { return Ok(()); }
        let mask = if origin == 0 || cur ^ origin == 0 { 3 } else { cur ^ origin };
        self.write_raw_bits(media_id, label, origin, mask)
    }

    fn write_raw_bits(&self, media_id: &str, label: &str, origin: u8, mask: u8) -> rusqlite::Result<()> {
        let existing = self.tag_reg(media_id, label)?.unwrap_or_default();
        if (existing.origin ^ origin) & mask == 0 && mask != 3 { return Ok(()); }
        let hlc = self.next_hlc()?;
        let reg = crate::tags::rules::merge_bits(existing, crate::tags::rules::TagBits::write(origin, mask, hlc));
        self.put_tag_reg(media_id, label, reg)?;
        self.record(&crate::oplog::Op::Tag { media_id: media_id.into(), label: label.into(), origin, mask, hlc })
    }

    /// Sets the effective origin of a tag on a media exactly: written under the current name,
    /// and the old (renamed) labels of the same tag on this media are cleared.
    fn set_effective(&self, media_id: &str, canon: &str, origin: u8) -> rusqlite::Result<()> {
        for (raw, o) in self.raws_of(media_id, canon)? { if raw != canon && o != 0 { self.write_raw(media_id, &raw, 0)?; } }
        let cur = self.tag_reg(media_id, canon)?.map_or(0, |r| r.origin);
        if cur != origin { self.write_raw(media_id, canon, origin)?; }
        Ok(())
    }

    /// Adds a tag locally (under its current name); existing origins are OR-ed, so a USER add on
    /// an AI tag endorses it.
    pub fn tag_media(&self, media_id: &str, label: &str, origin: Origin) -> rusqlite::Result<()> { self.atomic(|| {
        let label = self.canonical(label)?;
        if label.is_empty() { return Ok(()); }
        let cur = self.eff_origin(media_id, &label)?;
        let new = crate::tags::rules::add_origin(cur, origin.0);
        if new == cur { return Ok(()); }
        self.set_effective(media_id, &label, new)
    }) }

    /// A receipt tracks only the user bit, preserving AI tags and later edits.
    pub(crate) fn user_tag_stamp(&self, id: &str, label: &str) -> rusqlite::Result<Option<u64>> {
        Ok(self.tag_reg(id, label)?.filter(|r| r.origin & 1 != 0).map(|r| r.h_user))
    }

    pub(crate) fn undo_user_tag(&self, id: &str, label: &str, clock: u64) -> rusqlite::Result<bool> {
        if self.canonical(label)? != label || self.user_tag_stamp(id, label)? != Some(clock) { return Ok(false); }
        let reg = self.tag_reg(id, label)?.unwrap();
        let hlc = self.next_hlc()?;
        self.put_tag_reg(id, label, crate::tags::rules::merge_bits(reg, crate::tags::rules::TagBits::write(0, 1, hlc)))?;
        self.record(&crate::oplog::Op::Tag { media_id: id.into(), label: label.into(), origin: reg.origin & !1, mask: 1, hlc })?;
        Ok(true)
    }

    /// Removes a tag locally by writing tombstones (origin 0), for its current and old names.
    pub fn untag_media(&self, media_id: &str, label: &str) -> rusqlite::Result<()> { self.atomic(|| {
        let label = self.canonical(label)?;
        if self.eff_origin(media_id, &label)? == 0 { return Ok(()); }
        for (raw, o) in self.raws_of(media_id, &label)? { if o != 0 { self.write_raw(media_id, &raw, 0)?; } }
        Ok(())
    }) }

    /// Removes a tag (under every name it had) from every media carrying it, as one change.
    /// Each removal is an ordinary untag, so it syncs. Returns how many media lost the tag.
    pub fn delete_label(&self, label: &str) -> rusqlite::Result<usize> { self.atomic(|| {
        let canon = self.canonical(label)?;
        if canon.is_empty() { return Ok(0); }
        let ids: Vec<String> = {
            let mut st = self.conn().prepare("SELECT DISTINCT tm.media_id FROM tag_media tm JOIN tag_c t ON t.raw_id=tm.tag_id WHERE t.label=?1 AND tm.origin!=0")?;
            let v = st.query_map([&canon], |r| r.get(0))?.collect::<Result<_, _>>()?;
            v
        };
        for id in &ids { self.untag_media(id, &canon)?; }
        Ok(ids.len())
    }) }

    /// The labels only `model` has given, anywhere: no mark of mine on them, no other model's,
    /// no AI tag of unknown source. They are not offered back to that model as the library's
    /// tags: a model that reads its own words as the library's copies its own mistakes onto
    /// more and more pictures (Gemma 4: "潔" in the list became "潔", "潔潔", "藍色t 潔", …).
    pub fn own_labels(&self, model: &str) -> rusqlite::Result<std::collections::HashSet<String>> {
        let mut st = self.conn().prepare(
            "SELECT c.label FROM tag_media tm JOIN tag_c c ON c.raw_id=tm.tag_id WHERE tm.origin!=0 GROUP BY c.label \
             HAVING SUM((tm.origin & 1)!=0)=0 \
             AND SUM(NOT EXISTS(SELECT 1 FROM tag_src s WHERE s.media_id=tm.media_id AND s.tag_id=tm.tag_id AND s.present=1 AND s.model=?1))=0 \
             AND SUM(EXISTS(SELECT 1 FROM tag_src s WHERE s.media_id=tm.media_id AND s.tag_id=tm.tag_id AND s.present=1 AND s.model!=?1))=0")?;
        let v = st.query_map([model], |r| r.get(0))?.collect();
        v
    }

    /// Removes what the AI added, everywhere: the AI bit of every tag (an AI-only tag goes, one
    /// I endorsed stays as mine) and every record of which model proposed it. All are ordinary
    /// writes, so they sync. What the AI has analysed stays recorded, so it does not tag the same
    /// media again by itself. Returns how many tags lost their AI part.
    pub fn remove_ai_tags(&self) -> rusqlite::Result<usize> { self.atomic(|| {
        let rows: Vec<(String, String, u8)> = {
            let mut st = self.conn().prepare("SELECT tm.media_id, r.label, tm.origin FROM tag_media tm JOIN tag r ON r.id=tm.tag_id WHERE (tm.origin & 2)!=0")?;
            let v = st.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?.collect::<Result<_, _>>()?;
            v
        };
        for (m, raw, o) in &rows { self.write_raw_bits(m, raw, o & 1, crate::tags::rules::AI)?; }
        let sources: Vec<(String, String, String)> = {
            let mut st = self.conn().prepare("SELECT s.media_id, r.label, s.model FROM tag_src s JOIN tag r ON r.id=s.tag_id WHERE s.present=1")?;
            let v = st.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?.collect::<Result<_, _>>()?;
            v
        };
        for (m, raw, model) in &sources { self.set_raw_source(m, raw, model, false)?; }
        Ok(rows.len())
    }) }

    /// Applies a remote tag write with the LWW merge rule.
    pub(crate) fn apply_tag(&self, media_id: &str, label: &str, incoming: crate::tags::rules::TagBits) -> rusqlite::Result<()> {
        let cur = self.tag_reg(media_id, label)?;
        let merged = crate::tags::rules::merge_bits(cur.unwrap_or_default(), incoming);
        if Some(merged) != cur { self.put_tag_reg(media_id, label, merged)?; }
        Ok(())
    }

    fn tag_id(&self, label: &str) -> rusqlite::Result<i64> {
        self.ensure_tag(label)?;
        self.conn().query_row("SELECT id FROM tag WHERE label=?1", [label], |r| r.get(0))
    }

    /// Inserts a label if new; a new label that a rename rule mentions gets its canonical name.
    pub(crate) fn ensure_tag(&self, label: &str) -> rusqlite::Result<()> {
        if self.conn().execute("INSERT OR IGNORE INTO tag(label) VALUES(?1)", [label])? > 0 {
            let ruled: bool = self.conn().prepare_cached("SELECT 1 FROM tag_alias WHERE (src=?1 OR dst=?1) AND dst IS NOT NULL")?.exists([label])?;
            if ruled { self.recompute_canon()?; }
        }
        Ok(())
    }

    /// Recomputes every label's canonical tag from the rename rules (`rules::resolve_alias`).
    /// A pure function of the rules, so every device derives the same names.
    fn recompute_canon(&self) -> rusqlite::Result<()> {
        let rules: Vec<(String, String)> = {
            let mut st = self.conn().prepare("SELECT src, dst FROM tag_alias WHERE dst IS NOT NULL")?;
            let v = st.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?.collect::<Result<_, _>>()?;
            v
        };
        for (a, b) in &rules { for l in [a, b] { self.conn().execute("INSERT OR IGNORE INTO tag(label) VALUES(?1)", [l])?; } }
        let tags: Vec<(i64, String, Option<i64>)> = {
            let mut st = self.conn().prepare("SELECT id, label, canon FROM tag ORDER BY label")?;
            let v = st.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?.collect::<Result<_, _>>()?;
            v
        };
        // indices in label order, so "smallest member of a cycle" means the same label everywhere
        let idx: std::collections::HashMap<&str, usize> = tags.iter().enumerate().map(|(i, t)| (t.1.as_str(), i)).collect();
        let mut next: Vec<Option<usize>> = vec![None; tags.len()];
        for (a, b) in &rules { if let (Some(&i), Some(&j)) = (idx.get(a.as_str()), idx.get(b.as_str())) { next[i] = Some(j); } }
        for (i, (id, _, canon)) in tags.iter().enumerate() {
            let c = tags[crate::tags::rules::resolve_alias(i, &next)].0;
            let want = (c != *id).then_some(c);
            if want != *canon { self.conn().execute("UPDATE tag SET canon=?2 WHERE id=?1", params![id, want])?; }
        }
        Ok(())
    }

    /// A rename rule from a backup ("`old` is shown as `shown`"), applied only where this library
    /// has no say of its own about `old`: no rule for it, and no rule the user removed. It points
    /// `old` at whatever `shown` is shown as now and never changes any other rule (a plain
    /// rename would clear a later rule of `shown`, e.g. the user's newer `shown → c`).
    pub fn restore_rename(&self, old: &str, shown: &str) -> rusqlite::Result<bool> { self.atomic(|| {
        let old = old.trim().to_lowercase();
        let shown = shown.trim().to_lowercase();
        if old.is_empty() || shown.is_empty() || self.alias_reg(&old)?.is_some() || self.canonical(&old)? != old { return Ok(false); }
        let target = self.canonical(&shown)?;
        if target == old { return Ok(false); }
        self.ensure_tag(&old)?;
        self.ensure_tag(&target)?;
        self.set_alias(&old, Some(&target))?;
        self.recompute_canon()?;
        Ok(true)
    }) }

    fn alias_reg(&self, src: &str) -> rusqlite::Result<Option<(u64, Option<String>)>> {
        use rusqlite::OptionalExtension;
        self.conn().query_row("SELECT hlc, dst FROM tag_alias WHERE src=?1", [src], |r| Ok((r.get::<_, i64>(0)? as u64, r.get(1)?))).optional()
    }

    fn put_alias(&self, src: &str, reg: (u64, Option<String>)) -> rusqlite::Result<()> {
        self.conn().execute("INSERT INTO tag_alias VALUES(?1,?2,?3) ON CONFLICT(src) DO UPDATE SET dst=excluded.dst, hlc=excluded.hlc",
            params![src, reg.1, reg.0 as i64])?;
        Ok(())
    }

    fn set_alias(&self, src: &str, dst: Option<&str>) -> rusqlite::Result<()> {
        let reg = (self.next_hlc()?, dst.map(|d| d.to_string()));
        self.put_alias(src, reg.clone())?;
        self.record(&crate::oplog::Op::Alias { src: src.into(), dst: reg.1, hlc: reg.0 })
    }

    pub(crate) fn apply_alias(&self, src: &str, incoming: (u64, Option<String>)) -> rusqlite::Result<()> {
        let cur = self.alias_reg(src)?;
        let merged = match cur.clone() { Some(c) => crate::tags::rules::merge_alias(c, incoming), None => incoming };
        if Some(&merged) != cur.as_ref() { self.put_alias(src, merged)?; self.recompute_canon()?; }
        Ok(())
    }

    /// Renames a tag everywhere (also merges it into an existing tag of that name). Implemented as
    /// synced rename rules: tags written later under the old name — by an AI tagging run on this
    /// or another device, or arriving from a peer — are shown under the new name too, and the
    /// rename can be undone because no tag record is rewritten. Returns the new name.
    pub fn rename_tag(&self, from: &str, to: &str) -> rusqlite::Result<String> { self.atomic(|| {
        let from = self.canonical(from)?;
        let to = to.trim().to_lowercase();
        if to.is_empty() || to == from { return Ok(from); }
        self.ensure_tag(&to)?;
        // every label currently shown as `from` now points at `to`
        let raws: Vec<String> = {
            let mut st = self.conn().prepare("SELECT r.label FROM tag r JOIN tag_c c ON c.raw_id=r.id WHERE c.label=?1")?;
            let v = st.query_map([&from], |r| r.get(0))?.collect::<Result<_, _>>()?;
            v
        };
        for r in raws.iter().filter(|r| **r != to) { self.set_alias(r, Some(&to))?; }
        // and `to` itself is a name of its own (renaming back simply reverses the earlier rule)
        if self.alias_reg(&to)?.map_or(false, |r| r.1.is_some()) { self.set_alias(&to, None)?; }
        self.recompute_canon()?;
        Ok(to)
    }) }

    /// Active rename rules (old name, current name), for listing and undo.
    pub fn renames(&self) -> rusqlite::Result<Vec<(String, String)>> {
        let mut st = self.conn().prepare("SELECT a.src, c.label FROM tag_alias a JOIN tag r ON r.label=a.src JOIN tag_c c ON c.raw_id=r.id WHERE a.dst IS NOT NULL AND c.label != a.src ORDER BY c.label, a.src")?;
        let v = st.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?.collect();
        v
    }

    /// Undoes a rename: the old name is shown on its own again.
    pub fn undo_rename(&self, old: &str) -> rusqlite::Result<()> { self.atomic(|| {
        let old = old.trim().to_lowercase();
        if self.alias_reg(&old)?.map_or(false, |r| r.1.is_some()) { self.set_alias(&old, None)?; self.recompute_canon()?; }
        Ok(())
    }) }

    fn src_reg(&self, media_id: &str, tag_id: i64, model: &str) -> rusqlite::Result<Option<crate::crdt::TagReg>> {
        use rusqlite::OptionalExtension;
        self.conn().query_row("SELECT present, hlc FROM tag_src WHERE media_id=?1 AND tag_id=?2 AND model=?3", params![media_id, tag_id, model],
            |r| Ok(crate::crdt::TagReg { origin: r.get(0)?, hlc: r.get::<_, i64>(1)? as u64 })).optional()
    }

    fn put_src_reg(&self, media_id: &str, tag_id: i64, model: &str, reg: crate::crdt::TagReg) -> rusqlite::Result<()> {
        self.conn().execute("INSERT INTO tag_src VALUES(?1,?2,?3,?4,?5) ON CONFLICT DO UPDATE SET present=excluded.present, hlc=excluded.hlc",
            params![media_id, tag_id, model, reg.origin, reg.hlc as i64])?;
        Ok(())
    }

    /// Records locally that `model` does (or no longer does) propose `label` for a media.
    /// Clearing also clears the old (renamed) names of the same tag.
    pub fn set_tag_source(&self, media_id: &str, label: &str, model: &str, present: bool) -> rusqlite::Result<()> { self.atomic(|| {
        let label = self.canonical(label)?;
        if !present {
            let olds: Vec<String> = {
                let mut st = self.conn().prepare_cached("SELECT r.label FROM tag_src s JOIN tag_c c ON c.raw_id=s.tag_id JOIN tag r ON r.id=s.tag_id WHERE s.media_id=?1 AND c.label=?2 AND s.model=?3 AND s.present=1 AND r.label!=?2")?;
                let v = st.query_map(params![media_id, &label, model], |r| r.get(0))?.collect::<Result<_, _>>()?;
                v
            };
            for o in olds { self.set_raw_source(media_id, &o, model, false)?; }
        }
        self.set_raw_source(media_id, &label, model, present)
    }) }

    fn set_raw_source(&self, media_id: &str, label: &str, model: &str, present: bool) -> rusqlite::Result<()> {
        let label = label.to_string();
        let tid = self.tag_id(&label)?;
        let cur = self.src_reg(media_id, tid, model)?.map_or(0, |r| r.origin);
        if cur == present as u8 { return Ok(()); }
        let reg = crate::crdt::TagReg { origin: present as u8, hlc: self.next_hlc()? };
        self.put_src_reg(media_id, tid, model, reg)?;
        self.record(&crate::oplog::Op::TagSrc { media_id: media_id.into(), label, model: model.into(), present, hlc: reg.hlc })
    }

    pub(crate) fn apply_tag_source(&self, media_id: &str, label: &str, model: &str, incoming: crate::crdt::TagReg) -> rusqlite::Result<()> {
        let tid = self.tag_id(label)?;
        let cur = self.src_reg(media_id, tid, model)?;
        let merged = cur.map_or(incoming, |c| crate::crdt::merge_tag(c, incoming));
        if Some(merged) != cur { self.put_src_reg(media_id, tid, model, merged)?; }
        Ok(())
    }

    /// Models currently recorded as sources of a media's label.
    pub fn tag_sources(&self, media_id: &str, label: &str) -> rusqlite::Result<Vec<String>> {
        let label = self.canonical(label)?;
        let mut st = self.conn().prepare_cached("SELECT DISTINCT s.model FROM tag_src s JOIN tag_c t ON t.raw_id=s.tag_id WHERE s.media_id=?1 AND t.label=?2 AND s.present=1 ORDER BY s.model")?;
        let v = st.query_map(params![media_id, label], |r| r.get(0))?.collect();
        v
    }

    /// Marks a media as analysed by a model (grow-only, synced).
    pub fn mark_ai_done(&self, media_id: &str, model: &str) -> rusqlite::Result<()> { self.atomic(|| {
        if self.conn().execute("INSERT OR IGNORE INTO ai_done VALUES(?1,?2)", params![media_id, model])? > 0 {
            self.record(&crate::oplog::Op::AiDone { media_id: media_id.into(), model: model.into() })?;
        }
        // analysed: earlier failed attempts on this device no longer matter
        self.conn().execute("DELETE FROM ai_fail WHERE media_id=?1", [media_id])?;
        Ok(())
    }) }

    pub(crate) fn apply_ai_done(&self, media_id: &str, model: &str) -> rusqlite::Result<()> {
        self.conn().execute("INSERT OR IGNORE INTO ai_done VALUES(?1,?2)", params![media_id, model]).map(|_| ())
    }

    /// Tags of one media as (current name, effective origin) for rule evaluation (0 = removed).
    pub fn media_tags(&self, media_id: &str) -> rusqlite::Result<Vec<(String, u8)>> {
        let mut st = self.conn().prepare_cached("SELECT t.label, max(tm.origin & 1) | max(tm.origin & 2) FROM tag_media tm JOIN tag_c t ON t.raw_id=tm.tag_id WHERE tm.media_id=?1 GROUP BY t.id ORDER BY t.label")?;
        let v = st.query_map([media_id], |r| Ok((r.get(0)?, r.get(1)?)))?.collect();
        v
    }

    /// Changes only the AI register, including for raw labels shown under an alias.
    fn set_ai_origin(&self, media_id: &str, label: &str, origin: u8) -> rusqlite::Result<()> {
        if origin & crate::tags::rules::AI != 0 {
            return self.write_raw_bits(media_id, label, origin, crate::tags::rules::AI);
        }
        for (raw, bits) in self.raws_of(media_id, label)? {
            if bits & crate::tags::rules::AI != 0 {
                self.write_raw_bits(media_id, &raw, bits & crate::tags::rules::USER, crate::tags::rules::AI)?;
            }
        }
        Ok(())
    }

    /// Re-tags one media with `model`'s labels following `rules::retag_plan`, atomically
    /// (callers hold the store lock; wrap in a transaction).
    pub fn retag(&self, media_id: &str, model: &str, labels: &[String], replace_old: bool) -> rusqlite::Result<()> { self.atomic(|| {
        let mut names: Vec<String> = vec![];
        for l in labels.iter().map(|l| l.trim().to_lowercase()).filter(|l| !l.is_empty() && l.chars().count() <= 24) {
            let c = self.canonical(&l)?;   // a model answering with an old name gets the new one
            if !names.contains(&c) { names.push(c); }
        }
        if names.is_empty() && !labels.is_empty() {
            return Err(rusqlite::Error::InvalidParameterName(tr!("ai.badTags").to_string()));
        }
        let labels = names;
        let existing = self.media_tags(media_id)?;
        for c in crate::tags::rules::retag_plan(&existing, &labels, replace_old) {
            if let Some(o) = c.origin { self.set_ai_origin(media_id, &c.label, o)?; }
            if c.model_source == Some(true) { self.set_tag_source(media_id, &c.label, model, true)?; }
            if c.clear_sources {
                for m in self.tag_sources(media_id, &c.label)? { self.set_tag_source(media_id, &c.label, &m, false)?; }
            }
        }
        self.mark_ai_done(media_id, model)
    }) }

    /// Labels a search term can match: only tags that are on at least one media in the library
    /// (a tag whose media are all gone no longer exists for the user).
    pub fn all_labels(&self) -> rusqlite::Result<Vec<String>> {
        let mut st = self.conn().prepare_cached(&format!("SELECT DISTINCT t.label FROM tag_c t JOIN tag_media tm ON tm.tag_id=t.raw_id JOIN media m ON m.id=tm.media_id WHERE tm.origin != 0 AND {LIVE_SQL}"))?;
        let v = st.query_map([], |r| r.get(0))?.collect();
        v
    }

    /// Every (media, model) analysed, by media and model.
    pub(crate) fn all_ai_done(&self) -> rusqlite::Result<Vec<(String, String)>> {
        let mut st = self.conn().prepare("SELECT media_id, model FROM ai_done ORDER BY media_id, model")?;
        let v = st.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?.collect();
        v
    }

    /// Models that analysed a media.
    pub fn ai_models_for(&self, media_id: &str) -> rusqlite::Result<Vec<String>> {
        let mut st = self.conn().prepare_cached("SELECT model FROM ai_done WHERE media_id=?1 ORDER BY model")?;
        let v = st.query_map([media_id], |r| r.get(0))?.collect();
        v
    }

    /// How many tags `all_tags` lists, without counting their media: each tag is looked at only
    /// until a live media that carries it is found.
    pub fn tag_count(&self) -> rusqlite::Result<i64> {
        self.conn().query_row(&format!("SELECT count(DISTINCT t.id) FROM tag_c t WHERE EXISTS(\
            SELECT 1 FROM tag_media x JOIN media m ON m.id=x.media_id WHERE x.tag_id=t.raw_id AND x.origin!=0 AND {})", crate::store::LIVE_SQL), [], |r| r.get(0))
    }

    /// Every tag with how many live media carry it, by origin bit; most used first.
    ///
    /// Counted here rather than in SQL: a GROUP BY with three DISTINCT counts over every tagging
    /// joined to its media by text id took most of a second in a library of 50,000 media (all of
    /// it at launch); one pass over the rows, numbered and sorted, takes a fraction of that.
    pub fn all_tags(&self) -> rusqlite::Result<Vec<TagCount>> {
        use std::collections::{HashMap, HashSet};
        let trashed: HashSet<String> = {
            let mut st = self.conn().prepare("SELECT media_id FROM trash WHERE state!=0")?;
            let v = st.query_map([], |r| r.get(0))?.collect::<rusqlite::Result<_>>()?;
            v
        };
        // live media, numbered
        let mut live: HashMap<String, u32> = HashMap::new();
        {
            let mut st = self.conn().prepare("SELECT id FROM media")?;
            let mut rows = st.query([])?;
            while let Some(r) = rows.next()? {
                let id: String = r.get(0)?;
                if !trashed.contains(&id) { let n = live.len() as u32; live.insert(id, n); }
            }
        }
        // every raw tag's canonical tag, numbered, with its label
        let mut canon: HashMap<i64, u32> = HashMap::new();
        let mut labels: Vec<String> = Vec::new();
        {
            let mut ids: HashMap<i64, u32> = HashMap::new();
            let mut st = self.conn().prepare("SELECT r.id, c.id, c.label FROM tag r JOIN tag c ON c.id = coalesce(r.canon, r.id)")?;
            let mut rows = st.query([])?;
            while let Some(r) = rows.next()? {
                let c: i64 = r.get(1)?;
                let n = *ids.entry(c).or_insert_with(|| { labels.push(String::new()); (labels.len() - 1) as u32 });
                if labels[n as usize].is_empty() { labels[n as usize] = r.get(2)?; }
                canon.insert(r.get(0)?, n);
            }
        }
        // (tag, media, origin) of every live tagging; a media tagged under two spellings of one
        // tag counts once, with both origins
        let mut rows: Vec<(u32, u32, u8)> = Vec::new();
        {
            let mut st = self.conn().prepare("SELECT media_id, tag_id, origin FROM tag_media WHERE origin != 0")?;
            let mut q = st.query([])?;
            while let Some(r) = q.next()? {
                let Some(&m) = live.get(r.get_ref(0)?.as_str()?) else { continue };
                let Some(&t) = canon.get(&r.get::<_, i64>(1)?) else { continue };
                rows.push((t, m, r.get::<_, i64>(2)? as u8));
            }
        }
        rows.sort_unstable();
        let mut counts: Vec<(i64, i64, i64)> = vec![(0, 0, 0); labels.len()];
        let mut i = 0;
        while i < rows.len() {
            let (t, m, mut origin) = rows[i];
            i += 1;
            while i < rows.len() && rows[i].0 == t && rows[i].1 == m { origin |= rows[i].2; i += 1; }
            let c = &mut counts[t as usize];
            c.0 += 1;
            if origin & 1 != 0 { c.1 += 1; }
            if origin & 2 != 0 { c.2 += 1; }
        }
        let mut v: Vec<TagCount> = labels.into_iter().zip(counts).filter(|(_, c)| c.0 > 0)
            .map(|(label, (count, user, ai))| TagCount { label, count, user, ai }).collect();
        v.sort_by(|a, b| b.count.cmp(&a.count).then_with(|| a.label.cmp(&b.label)));
        Ok(v)
    }

    /// Deletes tag names nothing refers to any more (no media record, no AI source, no rename
    /// rule, no other name shown as it) and search vectors of names no live media carries.
    /// Records of permanently deleted media are kept on purpose: they are sync state (a media
    /// imported again later must look the same on every device). Tags without live media are
    /// never shown anywhere — see `all_tags` / `all_labels`.
    pub fn gc_dead_tags(&self) -> rusqlite::Result<usize> {
        let n = self.conn().execute("DELETE FROM tag WHERE NOT EXISTS(SELECT 1 FROM tag_media tm WHERE tm.tag_id=tag.id)
            AND NOT EXISTS(SELECT 1 FROM tag_src s WHERE s.tag_id=tag.id)
            AND NOT EXISTS(SELECT 1 FROM tag_alias a WHERE a.src=tag.label OR a.dst=tag.label)
            AND NOT EXISTS(SELECT 1 FROM tag o WHERE o.canon=tag.id)", [])?;
        Ok(n)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::PostMeta;
    #[test]
    fn own_labels_are_what_only_that_model_gave() {
        let s = Store::open(":memory:").unwrap();
        s.upsert_post(&PostMeta { id: "1".into(), ..Default::default() }).unwrap();
        for m in ["a", "b", "c"] { s.conn().execute("INSERT INTO media VALUES(?1,'1',0,'photo','p')", [m]).unwrap(); }
        let v = |l: &[&str]| l.iter().map(|x| x.to_string()).collect::<Vec<_>>();
        s.retag("a", "gemma", &v(&["潔", "藍色", "猫", "雨"]), false).unwrap();
        s.retag("b", "gemma", &v(&["潔", "白墙"]), false).unwrap();
        s.retag("b", "qwen", &v(&["猫"]), false).unwrap();          // another model gave it too
        s.tag_media("c", "雨", Origin::USER).unwrap();               // and this one is mine
        s.tag_media("c", "白墙", Origin::AI).unwrap();               // an AI tag of unknown source
        let mut own: Vec<String> = s.own_labels("gemma").unwrap().into_iter().collect();
        own.sort();
        assert_eq!(own, ["潔", "藍色"]);
        assert_eq!(s.own_labels("qwen").unwrap().len(), 0);           // 猫 is gemma's too
        // a rename keeps the rule: the label is the tag's current name
        s.rename_tag("藍色", "蓝色").unwrap();
        assert!(s.own_labels("gemma").unwrap().contains("蓝色"));
    }

    #[test]
    fn endorse_via_user_add() {
        let s = Store::open(":memory:").unwrap();
        s.upsert_post(&PostMeta { id: "1".into(), ..Default::default() }).unwrap();
        s.conn().execute("INSERT INTO media VALUES('m','1',0,'photo','p')", []).unwrap();
        s.tag_media("m", "白墙", Origin::AI).unwrap();
        s.tag_media("m", "白墙", Origin::USER).unwrap();
        let o: u8 = s.conn().query_row("SELECT origin FROM tag_media", [], |r| r.get(0)).unwrap();
        assert_eq!(o, 3);
    }
}
