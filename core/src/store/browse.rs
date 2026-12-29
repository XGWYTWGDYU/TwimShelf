//! What the feed, the grid and exports read.
use super::*;
use crate::tags::TagView;

#[derive(Debug, serde::Serialize)]
pub struct Stats { pub posts: i64, pub photos: i64, pub videos: i64, pub tags: i64, pub pending_jobs: i64, pub failed_jobs: i64,
    /// Media in the recycle bin, and media whose file failed verification.
    pub trashed: i64, pub bad: i64,
    /// Sync records from a newer app version, kept until this device is updated.
    pub newer_ops: i64 }

/// SQL condition: media `m` is in folder ?N (live membership in a live folder).
fn in_folder_sql(k: usize) -> String {
    format!("EXISTS(SELECT 1 FROM folder_media fm JOIN folder f ON f.name=fm.folder WHERE fm.media_id=m.id AND fm.present=1 AND f.deleted=0 AND fm.folder=?{k})")
}

impl Store {
    /// Live media counts by kind (the folders page's media types).
    pub fn kind_counts(&self) -> rusqlite::Result<(i64, i64)> {
        self.conn.query_row(&format!("SELECT coalesce(sum(m.kind!='video'),0), coalesce(sum(m.kind='video'),0) FROM media m WHERE {LIVE_SQL}"), [], |r| Ok((r.get(0)?, r.get(1)?)))
    }

    /// The feed query: search terms plus the extra filters (author, exact tags, review state,
    /// damaged files). Only live media (never the recycle bin).
    pub fn feed_filtered(&self, label_sets: &[Vec<String>], terms: &[String], scope: SearchScope, fields: crate::library::SearchFields, f: &crate::library::FeedFilter) -> rusqlite::Result<Vec<FeedItem>> {
        // which tag origins count (1 = mine, 2 = AI; "common" needs both bits), or exactly the
        // origins the search allows (`rules::origins_for`)
        let origin_ok = match &f.origins {
            Some(set) => {
                let v: Vec<String> = set.iter().filter(|o| (1..=3).contains(*o)).map(|o| o.to_string()).collect();
                if v.is_empty() { "0".to_string() } else { format!("(tm.origin & 3) IN ({})", v.join(",")) }
            }
            None => match scope { SearchScope::Mine => "(tm.origin & 1)!=0", SearchScope::Ai => "(tm.origin & 2)!=0", SearchScope::Both => "(tm.origin & 3)!=0", SearchScope::Common => "(tm.origin & 3)=3" }.to_string(),
        };
        let mut sql = format!("SELECT m.id, m.post_id, m.ordinal, m.kind, m.path, p.text, p.author_name, p.screen_name, p.url, p.created_at FROM media m JOIN post p ON p.id=m.post_id WHERE {LIVE_SQL}");
        let mut args: Vec<String> = vec![];
        if let Some(a) = f.author.as_ref().map(|a| a.trim().trim_start_matches('@').to_lowercase()).filter(|a| !a.is_empty()) {
            args.push(a);
            let k = args.len();
            sql += &format!(" AND (ulower(coalesce(p.screen_name,''))=?{k} OR (p.screen_name IS NULL AND ulower(coalesce(p.author_name,''))=?{k}))");
        }
        for l in &f.labels {
            args.push(l.trim().to_lowercase());
            sql += &format!(" AND EXISTS(SELECT 1 FROM (SELECT raw.media_id, c.label, max(raw.origin & 1) | max(raw.origin & 2) AS origin FROM tag_media raw JOIN tag_c c ON c.raw_id=raw.tag_id GROUP BY raw.media_id, c.id) tm JOIN tag t ON t.label=tm.label WHERE tm.media_id=m.id AND {origin_ok} AND t.label=?{})", args.len());
        }
        match f.review {
            crate::tags::rules::Review::Any => {}
            crate::tags::rules::Review::Unreviewed => sql += " AND NOT EXISTS(SELECT 1 FROM tag_media tm WHERE tm.media_id=m.id AND (tm.origin & 1)!=0)",
            crate::tags::rules::Review::Reviewed => sql += " AND EXISTS(SELECT 1 FROM tag_media tm WHERE tm.media_id=m.id AND (tm.origin & 1)!=0)",
        }
        if f.loose_only { sql += " AND m.post_id LIKE 'loose:%'"; }
        if f.exclude_loose { sql += " AND m.post_id NOT LIKE 'loose:%'"; }
        if f.album_only { sql += " AND m.id IN (SELECT media_id FROM album)"; }
        if f.favorite_only { sql += " AND EXISTS(SELECT 1 FROM favorite fv WHERE fv.media_id=m.id AND fv.present=1)"; }
        if f.exclude_favorite { sql += " AND NOT EXISTS(SELECT 1 FROM favorite fv WHERE fv.media_id=m.id AND fv.present=1)"; }
        if f.recent_only { sql += " AND m.post_id IN (SELECT post_id FROM recent)"; }
        match f.kind { Some(MediaKind::Video) => sql += " AND m.kind='video'", Some(MediaKind::Photo) => sql += " AND m.kind!='video'", None => {} }
        if let Some(name) = f.folder.as_ref().filter(|n| !n.is_empty()) {
            args.push(name.clone());
            sql += &format!(" AND {}", in_folder_sql(args.len()));
        }
        for name in f.exclude_folders.iter().filter(|n| !n.is_empty()) {
            args.push(name.clone());
            sql += &format!(" AND NOT {}", in_folder_sql(args.len()));
        }
        // conditions without words: something in one of the required fields (`rules::require_matches`)
        if let Some(r) = f.require {
            let mut parts: Vec<String> = vec![];
            if r.tags { parts.push(format!("EXISTS(SELECT 1 FROM (SELECT raw.media_id, c.label, max(raw.origin & 1) | max(raw.origin & 2) AS origin FROM tag_media raw JOIN tag_c c ON c.raw_id=raw.tag_id GROUP BY raw.media_id, c.id) tm JOIN tag t ON t.label=tm.label WHERE tm.media_id=m.id AND {origin_ok})")); }
            if r.text { parts.push("trim(coalesce(p.text,''))!=''".into()); }
            if r.author { parts.push("(trim(coalesce(p.author_name,''))!='' OR trim(coalesce(p.screen_name,''))!='')".into()); }
            if parts.is_empty() { return Ok(vec![]); }
            sql += &format!(" AND ({})", parts.join(" OR "));
        }
        let fields = if !fields.text && !fields.author { crate::library::SearchFields { tags: true, text: false, author: false } } else { fields };
        // words with a minus: the media must not contain any of them in a searched field
        // ("contains" only: tags that contain the word, the text, the author)
        let excluded: Vec<String> = f.exclude_terms.iter().map(|t| t.trim().to_lowercase()).filter(|t| !t.is_empty()).collect();
        let labels = if excluded.is_empty() || !fields.tags { vec![] } else { self.all_labels()? };
        for term in &excluded {
            let mut parts: Vec<String> = vec![];
            if fields.tags {
                let set: Vec<&String> = labels.iter().filter(|l| l.contains(term.as_str())).collect();
                if !set.is_empty() {
                    let ph: Vec<String> = set.iter().map(|l| { args.push((*l).clone()); format!("?{}", args.len()) }).collect();
                    parts.push(format!("EXISTS(SELECT 1 FROM (SELECT raw.media_id, c.label, max(raw.origin & 1) | max(raw.origin & 2) AS origin FROM tag_media raw JOIN tag_c c ON c.raw_id=raw.tag_id GROUP BY raw.media_id, c.id) tm JOIN tag t ON t.label=tm.label WHERE tm.media_id=m.id AND {origin_ok} AND t.label IN ({}))", ph.join(",")));
                }
            }
            if fields.text || fields.author {
                args.push(term.clone());
                let k = args.len();
                if fields.text { parts.push(format!("instr(ulower(coalesce(p.text,'')), ?{k})>0")); }
                if fields.author { parts.push(format!("(instr(ulower(coalesce(p.author_name,'')), ?{k})>0 OR instr(ulower(coalesce(p.screen_name,'')), ?{k})>0)")); }
            }
            if !parts.is_empty() { sql += &format!(" AND NOT ({})", parts.join(" OR ")); }
        }
        for (i, term) in terms.iter().enumerate() {
            let mut parts: Vec<String> = vec![];
            if fields.tags {
                if let Some(set) = label_sets.get(i).filter(|s| !s.is_empty()) {
                    let ph: Vec<String> = set.iter().map(|l| { args.push(l.clone()); format!("?{}", args.len()) }).collect();
                    parts.push(format!("EXISTS(SELECT 1 FROM (SELECT raw.media_id, c.label, max(raw.origin & 1) | max(raw.origin & 2) AS origin FROM tag_media raw JOIN tag_c c ON c.raw_id=raw.tag_id GROUP BY raw.media_id, c.id) tm JOIN tag t ON t.label=tm.label WHERE tm.media_id=m.id AND {origin_ok} AND t.label IN ({}))", ph.join(",")));
                }
            }
            if !fields.text && !fields.author {
                // tags only: a term without matching labels matches nothing
                if parts.is_empty() { return Ok(vec![]); }
                sql += &format!(" AND ({})", parts.join(" OR "));
                continue;
            }
            args.push(term.clone());
            let k = args.len();
            if fields.text {
                parts.push(format!("instr(ulower(coalesce(p.text,'')), ?{k})>0"));
                // fuzzy search reaches the post text too: words close in meaning to the term (the
                // labels it expanded to) count as well. Never for authors or folders. (Labels that
                // contain the term add nothing: the term itself already matches there.)
                for l in label_sets.get(i).into_iter().flatten().filter(|l| !l.contains(term.as_str())).take(32) {
                    args.push(l.clone());
                    parts.push(format!("instr(ulower(coalesce(p.text,'')), ?{})>0", args.len()));
                }
            }
            if fields.author { parts.push(format!("(instr(ulower(coalesce(p.author_name,'')), ?{k})>0 OR instr(ulower(coalesce(p.screen_name,'')), ?{k})>0)")); }
            sql += &format!(" AND ({})", parts.join(" OR "));
        }
        let mut items = self.query_items(&sql, &args)?;
        // the window is decided by the verified rule, not by SQL arithmetic
        if f.recent_only { items.retain(|i| i.recent); }
        if f.exclude_recent { items.retain(|i| !i.recent); }
        Ok(items)
    }

    /// Each post's place in the order things were added to this library: its newest media's row.
    /// When each post with media came into the library (ms): its synced record, or for a post
    /// from before they were kept, its tweet's own time (`rules::added_or_tweet_time`).
    pub fn posts_added(&self) -> rusqlite::Result<std::collections::HashMap<String, i64>> {
        let mut st = self.conn.prepare_cached("SELECT m.post_id, pa.at FROM (SELECT DISTINCT post_id FROM media) m LEFT JOIN post_added pa ON pa.post_id=m.post_id")?;
        let v = st.query_map([], |r| {
            let id: String = r.get(0)?;
            let at = crate::rules::added_or_tweet_time(r.get::<_, Option<i64>>(1)?.map(|a| a.max(0) as u64), &id);
            Ok((id, at.min(i64::MAX as u64) as i64))
        })?.collect();
        v
    }

    /// Live media carrying any of `include` (all when empty) and none of `exclude`
    /// (`rules::export_selected`), in post order. Paths stay relative.
    fn live_items_sql(narrower: &str) -> String {
        format!("SELECT m.id, m.post_id, m.ordinal, m.kind, m.path, p.text, p.author_name, p.screen_name, p.url, p.created_at FROM media m JOIN post p ON p.id=m.post_id WHERE {LIVE_SQL}{narrower} ORDER BY m.post_id, m.ordinal")
    }

    pub fn export_items(&self, include: &[String], exclude: &[String]) -> rusqlite::Result<Vec<FeedItem>> {
        let norm = |v: &[String]| -> Vec<String> { v.iter().map(|t| t.trim().to_lowercase()).filter(|t| !t.is_empty()).collect() };
        let (inc, exc) = (norm(include), norm(exclude));
        let items = self.query_items(&Self::live_items_sql(""), &[])?;
        Ok(items.into_iter().filter(|it| {
            let tags: Vec<(String, u8)> = it.tags.iter().map(|t| (t.label.clone(), t.origin)).collect();
            crate::rules::export_selected(&tags, &inc, &exc)
        }).collect())
    }

    /// The live media with these ids (what a search showed), in post order. Ids that are gone,
    /// in the recycle bin or unknown are left out.
    pub fn items_of(&self, ids: &[String]) -> rusqlite::Result<Vec<FeedItem>> {
        // through a temporary list of ids: a small export reads only what it takes
        self.conn.execute_batch("CREATE TEMP TABLE IF NOT EXISTS wanted_media(id TEXT PRIMARY KEY); DELETE FROM wanted_media;")?;
        {
            let mut st = self.conn.prepare_cached("INSERT OR IGNORE INTO wanted_media VALUES(?1)")?;
            for id in ids { st.execute([id])?; }
        }
        let items = self.query_items(&Self::live_items_sql(" AND m.id IN (SELECT id FROM wanted_media)"), &[]);
        self.conn.execute_batch("DELETE FROM wanted_media;")?;
        items
    }

    pub(crate) fn query_items(&self, sql: &str, args: &[String]) -> rusqlite::Result<Vec<FeedItem>> {
        let mut st = self.conn.prepare(sql)?;
        let mut items: Vec<FeedItem> = st.query_map(rusqlite::params_from_iter(args.iter()), |r| Ok(FeedItem {
            media_id: r.get(0)?, post_id: r.get(1)?, ordinal: r.get(2)?,
            kind: if r.get::<_, String>(3)? == "video" { MediaKind::Video } else { MediaKind::Photo },
            path: r.get(4)?, text: r.get(5)?, author_name: r.get(6)?, screen_name: r.get(7)?, url: r.get(8)?, created_at: r.get(9)?, tags: vec![], bad: None, recent: false, album: false, favorite: false, size: None, offloaded: false,
        }))?.collect::<Result<_, _>>()?;
        {
            let recent = self.recent_posts(now_ms())?;
            if !recent.is_empty() { for it in &mut items { it.recent = recent.contains(&it.post_id); } }
            let album = self.album_media()?;
            if !album.is_empty() { for it in &mut items { it.album = album.contains(&it.media_id); } }
            let fav = self.favorite_media()?;
            if !fav.is_empty() { for it in &mut items { it.favorite = fav.contains(&it.media_id); } }
        }
        // Limit detail queries to this result set, including narrow searches and exports.
        // Chunking stays below SQLite's parameter limit and avoids one query per media.
        // The rows are read as they are stored and put together here: joining, grouping and
        // sorting them in SQL (temporary B-trees per chunk) took most of a whole-library feed.
        use std::collections::HashMap;
        // every raw tag → its canonical tag (rename rules), numbered in label order (so that
        // ordering by number orders by label), and the labels by number
        let (canon, labels) = {
            let mut q = self.conn.prepare_cached("SELECT r.id, c.id, c.label FROM tag r JOIN tag c ON c.id = coalesce(r.canon, r.id)")?;
            let mut rows = q.query([])?;
            let mut raw: Vec<(i64, i64, String)> = Vec::new();
            while let Some(r) = rows.next()? { raw.push((r.get(0)?, r.get(1)?, r.get(2)?)); }
            let mut labels: Vec<(String, i64)> = raw.iter().map(|(_, c, l)| (l.clone(), *c)).collect();
            labels.sort();
            labels.dedup_by(|a, b| a.1 == b.1);
            let number: HashMap<i64, u32> = labels.iter().enumerate().map(|(i, (_, c))| (*c, i as u32)).collect();
            let canon: HashMap<i64, u32> = raw.iter().map(|(r, c, _)| (*r, number[c])).collect();
            (canon, labels.into_iter().map(|(l, _)| l).collect::<Vec<String>>())
        };
        // A large result (the whole feed) reads both tables once, from start to end; a small one
        // (a narrow search, an export) looks its media up through the index, a chunk at a time.
        let whole = items.len() >= 1000;
        let chunk_len = if whole { items.len() } else { 400 };
        for chunk in items.chunks_mut(chunk_len.max(1)) {
            let ids: Vec<String> = chunk.iter().map(|i| i.media_id.clone()).collect();
            // the chunk's media, numbered by position
            let at: HashMap<&str, u32> = ids.iter().enumerate().rev().map(|(i, id)| (id.as_str(), i as u32)).collect();
            let args: &[String] = if whole { &[] } else { &ids };
            let ph = vec!["?"; args.len()].join(",");
            let filter = if whole { String::new() } else { format!("media_id IN ({ph}) AND ") };
            // (media, canonical tag, origin) of every tagging; a media's raw tags of one canonical
            // tag become one tag with all their origin bits
            let mut tags: Vec<(u32, u32, u8)> = Vec::new();
            let mut tq = self.conn.prepare(&format!("SELECT media_id, tag_id, origin FROM tag_media WHERE {filter}origin != 0"))?;
            let mut rows = tq.query(rusqlite::params_from_iter(args.iter()))?;
            while let Some(r) = rows.next()? {
                let Some(&m) = at.get(r.get_ref(0)?.as_str()?) else { continue };
                let Some(&t) = canon.get(&r.get::<_, i64>(1)?) else { continue };
                tags.push((m, t, (r.get::<_, i64>(2)? & 3) as u8));
            }
            tags.sort_unstable();
            // (media, canonical tag, model) of the models that proposed each tag, models numbered
            let mut models: Vec<String> = Vec::new();
            let mut model_no: HashMap<String, u32> = HashMap::new();
            let mut src: Vec<(u32, u32, u32)> = Vec::new();
            let mut sq = self.conn.prepare(&format!("SELECT media_id, tag_id, model FROM tag_src WHERE {filter}present=1"))?;
            let mut rows = sq.query(rusqlite::params_from_iter(args.iter()))?;
            while let Some(r) = rows.next()? {
                let Some(&m) = at.get(r.get_ref(0)?.as_str()?) else { continue };
                let Some(&t) = canon.get(&r.get::<_, i64>(1)?) else { continue };
                let name = r.get_ref(2)?.as_str()?;
                let k = match model_no.get(name) { Some(&k) => k, None => {
                    models.push(name.to_string());
                    model_no.insert(name.to_string(), (models.len() - 1) as u32);
                    (models.len() - 1) as u32
                } };
                src.push((m, t, k));
            }
            src.sort_unstable();
            src.dedup();
            let mut bq = self.conn.prepare(&if whole { "SELECT media_id, reason FROM bad_media".to_string() } else { format!("SELECT media_id, reason FROM bad_media WHERE media_id IN ({ph})") })?;
            let bad: HashMap<String, String> = bq.query_map(rusqlite::params_from_iter(args.iter()), |r| Ok((r.get(0)?, r.get(1)?)))?.collect::<Result<_, _>>()?;
            let mut oq = self.conn.prepare(&if whole { "SELECT media_id FROM offload WHERE state=3".to_string() } else { format!("SELECT media_id FROM offload WHERE state=3 AND media_id IN ({ph})") })?;
            // never stored here and shown by a preview from another device: not a damaged file
            let awaited: std::collections::HashSet<String> = self.conn.prepare_cached("SELECT substr(k, 9) FROM meta WHERE k>='awaited:' AND k<'awaited;'")?.query_map([], |r| r.get(0))?.collect::<Result<_, _>>()?;
            let offloaded: std::collections::HashSet<String> = oq.query_map(rusqlite::params_from_iter(args.iter()), |r| r.get(0))?.collect::<Result<_, _>>()?;
            let (mut ti, mut si) = (0, 0);
            for (n, it) in chunk.iter_mut().enumerate() {
                let n = n as u32;
                it.bad = bad.get(&it.media_id).cloned();
                it.offloaded = offloaded.contains(&it.media_id);
                if it.bad.as_deref() == Some("missing") && awaited.contains(&it.media_id) { it.bad = None; it.offloaded = true; }
                let mut list: Vec<TagView> = Vec::new();
                while ti < tags.len() && tags[ti].0 == n {
                    let (_, t, mut origin) = tags[ti];
                    ti += 1;
                    while ti < tags.len() && tags[ti].0 == n && tags[ti].1 == t { origin |= tags[ti].2; ti += 1; }
                    // the models of this tag (those of tags the media does not carry are skipped)
                    while si < src.len() && (src[si].0, src[si].1) < (n, t) { si += 1; }
                    let mut names: Vec<String> = Vec::new();
                    while si < src.len() && src[si].0 == n && src[si].1 == t { names.push(models[src[si].2 as usize].clone()); si += 1; }
                    names.sort();
                    list.push(TagView { label: labels[t as usize].clone(), origin, models: names });
                }
                while si < src.len() && src[si].0 == n { si += 1; }
                it.tags = list;
            }
        }
        Ok(items)
    }

    pub fn stats(&self) -> rusqlite::Result<Stats> {
        let q = |sql: &str| self.conn.query_row(sql, [], |r| r.get::<_, i64>(0));
        let (posts, photos, videos) = self.conn.query_row(
            &format!("SELECT count(*), coalesce(sum(photos),0), coalesce(sum(videos),0) FROM (\
                SELECT count(*) FILTER (WHERE m.kind='photo') AS photos, count(*) FILTER (WHERE m.kind='video') AS videos FROM media m WHERE {LIVE_SQL} GROUP BY m.post_id)"),
            [], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?;
        Ok(Stats { posts, photos, videos,
            tags: self.tag_count()?,
            pending_jobs: q("SELECT count(*) FROM job WHERE status='pending'")?, failed_jobs: q("SELECT count(*) FROM job WHERE status='failed'")?,
            trashed: q("SELECT count(*) FROM trash x JOIN media m ON m.id=x.media_id WHERE x.state=1")?,   // as listed (awaited files are not shown)
            bad: q(&format!("SELECT count(*) FROM bad_media b JOIN media m ON m.id=b.media_id WHERE {LIVE_SQL} AND NOT {}", crate::residency::awaited_sql("m.id")))?,
            newer_ops: self.newer_op_count()? })
    }
}
