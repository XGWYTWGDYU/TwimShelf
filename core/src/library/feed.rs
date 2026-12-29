//! The feed: what a request asks for, its items, and the compact form the apps read.
use super::*;

#[derive(Debug, Deserialize)]
pub struct FeedRequest {
    #[serde(default)] pub terms: Vec<String>,
    pub scope: SearchScope,
    /// Shuffle with this seed; None keeps a stable order (the apps order with the system RNG).
    #[serde(default)] pub seed: Option<u64>,
    /// By when it was added, newest first (instead of `seed`): a post's place is its newest media,
    /// its media stay in their order.
    #[serde(default)] pub newest_first: bool,
    /// The photo grids' order (instead of `seed` and `newest_first`): by when posts were added or
    /// published, newest or oldest first (`rules::FeedSort`); `none` keeps the library's order.
    #[serde(default)] pub sort: crate::rules::FeedSort,
    /// Where each term may match (any enabled field counts). Default: tags only.
    #[serde(default)] pub fields: SearchFields,
    #[serde(default)] pub filter: FeedFilter,
    /// Post cards: a post matches when any of its media does (a tag on one photo finds the post),
    /// and then comes with all its media — the ones the media filters (kind, folder, damaged,
    /// album, loose, recent) let through — so the card is the whole post, from its first media.
    /// Without it (the photo grid) only the matching media themselves.
    #[serde(default)] pub whole_posts: bool,
}

/// Extra feed filters (all must hold).
#[derive(Debug, Serialize, Deserialize, Clone, Default)]
pub struct FeedFilter {
    /// Only this author's posts (@handle, or the display name when a post has no handle).
    #[serde(default)] pub author: Option<String>,
    /// Only media carrying every one of these exact tags (within the search scope).
    #[serde(default)] pub labels: Vec<String>,
    /// Reviewed = has a tag you added or endorsed; unreviewed = has none.
    #[serde(default)] pub review: crate::tags::rules::Review,
    /// Only media in this folder.
    #[serde(default)] pub folder: Option<String>,
    /// Only loose media (imported without a post).
    #[serde(default)] pub loose_only: bool,
    /// Only media brought in through a share extension (从相册导入).
    #[serde(default)] pub album_only: bool,
    /// Only favorited media (收藏).
    #[serde(default)] pub favorite_only: bool,
    /// Only "最近添加" posts.
    #[serde(default)] pub recent_only: bool,
    /// Only photos or only videos.
    #[serde(default)] pub kind: Option<MediaKind>,
    /// Search words written with a minus ("-猫"): media where any of them occurs in a searched
    /// field (a tag of an allowed origin, the post text, the author) are left out. Plain
    /// "contains" matching (`rules::search_matches`): an exclusion never reaches by meaning.
    #[serde(default)] pub exclude_terms: Vec<String>,
    /// Which tag origins a search counts, overriding the scope's (1 = only mine, 2 = only the
    /// AI's, 3 = both together; "-我的", "-AI", "-共同" take theirs away). Some(empty): no tag.
    #[serde(default)] pub origins: Option<Vec<u8>>,
    /// Media in none of these folders ("-文件夹 名称").
    #[serde(default)] pub exclude_folders: Vec<String>,
    /// No "最近添加" posts ("-最近").
    #[serde(default)] pub exclude_recent: bool,
    /// No loose media ("-外部导入").
    #[serde(default)] pub exclude_loose: bool,
    /// No favorited media ("-收藏").
    #[serde(default)] pub exclude_favorite: bool,
    /// A search of conditions only, without words to find ("共同", "用户", "标签 我的"): the
    /// media must have something in one of these fields: a tag of an origin the search counts
    /// (the scope, or `origins`), post text, an author. All off: nothing matches.
    /// `rules::require_matches` is the same condition.
    #[serde(default)] pub require: Option<SearchFields>,
}

impl FeedFilter {
    /// Whether anything here picks media by what they are about (rather than where they are).
    fn content(&self) -> bool {
        self.author.as_ref().is_some_and(|a| !a.trim().is_empty()) || !self.labels.is_empty() || self.review != crate::tags::rules::Review::Any
            || self.exclude_terms.iter().any(|t| !t.trim().is_empty()) || self.origins.is_some() || self.require.is_some()
    }
    /// Only the filters on the media themselves (type, place, state), not the search.
    fn media_filters(&self) -> FeedFilter {
        // (exclusions stay: an excluded media is left out of its whole post too)
        FeedFilter { author: None, labels: vec![], review: crate::tags::rules::Review::Any, origins: None, require: None, ..self.clone() }
    }
}

#[derive(Debug, Serialize, Deserialize, Clone, Copy, PartialEq)]
pub struct SearchFields {
    #[serde(default = "yes")] pub tags: bool,
    #[serde(default)] pub text: bool,
    #[serde(default)] pub author: bool,
}

impl Default for SearchFields { fn default() -> Self { SearchFields { tags: true, text: false, author: false } } }

fn yes() -> bool { true }

#[derive(Debug, Serialize, Clone)]
pub struct FeedItem {
    pub media_id: String,
    pub post_id: String,
    pub ordinal: i64,
    pub kind: MediaKind,
    pub path: String,
    pub text: Option<String>,
    pub author_name: Option<String>,
    pub screen_name: Option<String>,
    pub url: Option<String>,
    pub created_at: Option<String>,
    pub tags: Vec<TagView>,
    /// Why the file is damaged ('missing', 'hash', 'decode'), if it failed verification.
    pub bad: Option<String>,
    /// The post is "最近添加" (batch-downloaded from a bookmarks JSON in the last 5 days).
    #[serde(default)] pub recent: bool,
    /// Brought in through a share extension (从相册导入).
    #[serde(default)] pub album: bool,
    /// Favorited (收藏).
    #[serde(default)] pub favorite: bool,
    /// Width and height as displayed, once read from the file (`media_size`).
    #[serde(default)] pub size: Option<(u32, u32)>,
    /// Optimize storage: the original is not on this device (show its preview, `tl_media_view_path`;
    /// `tl_media_ensure` fetches it).
    #[serde(default)] pub offloaded: bool,
}

/// A feed in a compact form for the apps: a library of a hundred thousand media listed item by
/// item repeats each post's text, author and link for every one of its media, each tag list, and
/// the library folder in every path (47 MB of JSON). Here each post and each distinct tag list
/// comes once and media refer to them by position; paths are relative to `root`. `unpack` (and
/// the apps' decoders) rebuild the same items.
#[derive(Debug, Serialize, Deserialize, Clone, PartialEq)]
pub struct PackedFeed {
    /// Prefix of every media path (the library folder, with its trailing separator).
    pub root: String,
    pub posts: Vec<PackedPost>,
    /// Distinct tag lists: [label, origin, models] per tag.
    pub tag_lists: Vec<Vec<(String, u8, Vec<String>)>>,
    /// One per media: [media id, post (index), ordinal, kind ("p"/"v"), path below root,
    /// tag list (index), damage or "", width and height (0 when not known), favorite ].
    pub media: Vec<(String, u32, i64, String, String, u32, String, u32, u32, bool)>,
    /// Positions in `media` of those whose original is not on this device (optimize storage).
    /// Its own list, so decoders that do not know it read the rest unchanged.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub offloaded: Vec<u32>,
}

#[derive(Debug, Serialize, Deserialize, Clone, PartialEq)]
pub struct PackedPost {
    pub id: String,
    pub text: Option<String>,
    pub author_name: Option<String>,
    pub screen_name: Option<String>,
    pub url: Option<String>,
    pub created_at: Option<String>,
    pub recent: bool,
    #[serde(default)] pub album: bool,
}

impl PackedFeed {
    pub fn pack(items: &[FeedItem], root: &str) -> PackedFeed {
        let mut posts: Vec<PackedPost> = Vec::new();
        let mut post_index: HashMap<&str, u32> = HashMap::new();
        let mut tag_lists: Vec<Vec<(String, u8, Vec<String>)>> = Vec::new();
        let mut tag_index: HashMap<Vec<(String, u8, Vec<String>)>, u32> = HashMap::new();
        let mut media = Vec::with_capacity(items.len());
        let mut offloaded = Vec::new();
        for it in items {
            if it.offloaded { offloaded.push(media.len() as u32); }
            let p = *post_index.entry(it.post_id.as_str()).or_insert_with(|| {
                posts.push(PackedPost { id: it.post_id.clone(), text: it.text.clone(), author_name: it.author_name.clone(), screen_name: it.screen_name.clone(), url: it.url.clone(), created_at: it.created_at.clone(), recent: it.recent, album: it.album });
                posts.len() as u32 - 1
            });
            let tags: Vec<(String, u8, Vec<String>)> = it.tags.iter().map(|t| (t.label.clone(), t.origin, t.models.clone())).collect();
            let t = match tag_index.get(&tags) { Some(&i) => i, None => { tag_lists.push(tags.clone()); let i = tag_lists.len() as u32 - 1; tag_index.insert(tags, i); i } };
            let path = it.path.strip_prefix(root).unwrap_or(&it.path).to_string();
            let kind = if matches!(it.kind, MediaKind::Video) { "v" } else { "p" };
            media.push((it.media_id.clone(), p, it.ordinal, kind.to_string(), path, t, it.bad.clone().unwrap_or_default(), it.size.map_or(0, |s| s.0), it.size.map_or(0, |s| s.1), it.favorite));
        }
        PackedFeed { root: root.to_string(), posts, tag_lists, media, offloaded }
    }

    pub fn unpack(&self) -> Vec<FeedItem> {
        let offloaded: std::collections::HashSet<u32> = self.offloaded.iter().copied().collect();
        self.media.iter().enumerate().filter_map(|(i, (id, p, ordinal, kind, path, t, bad, w, h, fav))| {
            let post = self.posts.get(*p as usize)?;
            let tags = self.tag_lists.get(*t as usize)?;
            Some(FeedItem {
                media_id: id.clone(), post_id: post.id.clone(), ordinal: *ordinal,
                kind: if kind == "v" { MediaKind::Video } else { MediaKind::Photo },
                path: if path.starts_with('/') || path.contains(':') { path.clone() } else { format!("{}{path}", self.root) },
                text: post.text.clone(), author_name: post.author_name.clone(), screen_name: post.screen_name.clone(),
                url: post.url.clone(), created_at: post.created_at.clone(),
                tags: tags.iter().map(|(label, origin, models)| TagView { label: label.clone(), origin: *origin, models: models.clone() }).collect(),
                bad: (!bad.is_empty()).then(|| bad.clone()), recent: post.recent, album: post.album, favorite: *fav,
                size: (*w > 0 && *h > 0).then_some((*w, *h)),
                offloaded: offloaded.contains(&(i as u32)),
            })
        }).collect()
    }
}

impl Library {
    /// Media matching every term (substring on tag labels within scope), shuffled by seed.
    pub fn feed(&self, req: &FeedRequest) -> anyhow::Result<Vec<FeedItem>> { self.feed_with_paths(req, true) }

    /// The feed; with `absolute` each path is joined to the library folder (`feed_packed` keeps them
    /// relative: the packed form strips the folder off again anyway).
    fn feed_with_paths(&self, req: &FeedRequest, absolute: bool) -> anyhow::Result<Vec<FeedItem>> {
        let terms: Vec<String> = req.terms.iter().map(|t| t.trim().to_lowercase()).filter(|t| !t.is_empty()).collect();
        let sets: Vec<Vec<String>> = if terms.is_empty() || (!req.fields.tags && !req.fields.text && req.fields.author) {
            vec![]
        } else {
            let labels = self.db().all_labels()?;
            terms.iter().map(|t| labels.iter().filter(|l| l.contains(t.as_str())).cloned().collect()).collect()
        };
        let mut items = self.db().feed_filtered(&sets, &terms, req.scope, req.fields, &req.filter)?;
        if req.whole_posts && (!terms.is_empty() || req.filter.content()) {
            let matched: std::collections::HashSet<String> = items.iter().map(|i| i.post_id.clone()).collect();
            let media_only = req.filter.media_filters();
            items = self.db().feed_filtered(&[], &[], req.scope, req.fields, &media_only)?;
            items.retain(|i| matched.contains(&i.post_id));
        }
        if req.sort != crate::rules::FeedSort::None {
            let added = self.db().posts_added()?;
            let mut keyed: Vec<(u64, FeedItem)> = items.into_iter().map(|it| {
                let at = added.get(&it.post_id).copied().unwrap_or(0).max(0) as u64;
                (crate::rules::sort_time(req.sort, &it.post_id, it.created_at.as_deref(), at), it)
            }).collect();
            keyed.sort_by(|(ta, a), (tb, b)| crate::rules::compare_sorted(req.sort, (*ta, &a.post_id, a.ordinal), (*tb, &b.post_id, b.ordinal)));
            items = keyed.into_iter().map(|(_, it)| it).collect();
        } else if req.newest_first {
            let added = self.db().posts_added()?;
            // each item's time looked up once (not twice in every comparison), then the same order
            let mut keyed: Vec<(i64, FeedItem)> = items.into_iter().map(|it| (added.get(&it.post_id).copied().unwrap_or(0), it)).collect();
            keyed.sort_by(|(ta, a), (tb, b)| tb.cmp(ta).then_with(|| a.post_id.cmp(&b.post_id)).then(a.ordinal.cmp(&b.ordinal)));
            items = keyed.into_iter().map(|(_, it)| it).collect();
        } else if let Some(seed) = req.seed {
            // from a fixed order (the database's is not one), so a seed always gives the same feed
            items.sort_by(|a, b| a.post_id.cmp(&b.post_id).then(a.ordinal.cmp(&b.ordinal)).then_with(|| a.media_id.cmp(&b.media_id)));
            let mut rng: rand::rngs::StdRng = rand::SeedableRng::seed_from_u64(seed);
            items.shuffle(&mut rng);
        }
        crate::media_size::read_few(self)?;
        let sizes = self.db().media_sizes()?;
        for it in &mut items {
            if absolute { it.path = self.dir.join(&it.path).to_string_lossy().into_owned(); }
            it.size = sizes.get(&it.media_id).copied();
        }
        Ok(items)
    }

    /// The feed in the compact form the apps read (`PackedFeed`).
    pub fn feed_packed(&self, req: &FeedRequest) -> anyhow::Result<PackedFeed> {
        let items = self.feed_with_paths(req, false)?;
        Ok(PackedFeed::pack(&items, &self.dir.join("").to_string_lossy()))
    }

    /// The folders page: folders with counts and covers (paths resolved), plus photo and video totals.
    pub fn folder_overview(&self) -> anyhow::Result<serde_json::Value> {
        let mut folders = self.db().folder_overview()?;
        for f in &mut folders {
            // a cover path that is not a library file is dropped, never resolved; an offloaded
            // original's cover is its preview (what `tl_media_view_path` gives)
            let blob = f.cover_path.take().filter(|p| crate::rules::is_blob_path(p.as_bytes()));
            f.cover_path = match (&blob, &f.cover_id) {
                (Some(p), Some(id)) if !self.dir.join(p).is_file() => crate::previews::view_path(self, id)?.map(|v| v.path),
                (Some(p), _) => Some(self.dir.join(p).to_string_lossy().into_owned()),
                (None, _) => None,
            };
        }
        let db = self.db();
        let (photos, videos) = db.kind_counts()?;
        Ok(serde_json::json!({ "folders": folders, "photos": photos, "videos": videos }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::Origin;

    #[test]
    fn whole_posts_keep_exclusions() {
        let dir = std::env::temp_dir().join(format!("tl-feed-filters-{:016x}", rand::random::<u64>()));
        let lib = Library::open(&dir).unwrap();
        let a = "a".repeat(64);
        let b = "b".repeat(64);
        {
            let db = lib.db();
            db.upsert_post(&crate::model::PostMeta { id: "post".into(), ..Default::default() }).unwrap();
            for (ordinal, id, label) in [(0, &a, "cat"), (1, &b, "dog")] {
                db.add_media(id, "post", ordinal, &MediaKind::Photo, &crate::oplog::blob_rel(id, "jpg"), false).unwrap();
                db.tag_media(id, label, Origin::USER).unwrap();
            }
        }
        let exclude: FeedRequest = serde_json::from_value(serde_json::json!({
            "scope": "both", "whole_posts": true, "filter": {"exclude_terms": ["cat"]},
        })).unwrap();
        assert_eq!(lib.feed(&exclude).unwrap().iter().map(|item| &item.media_id).collect::<Vec<_>>(), [&b]);
        fs::remove_dir_all(dir).unwrap();
    }

    /// The grids' time orders: posts by when they were added or published, newest or oldest
    /// first, a post's media together in their order; a post without a date by when it was added.
    #[test]
    fn grid_sorts_by_added_and_posted_time() {
        let dir = std::env::temp_dir().join(format!("tl-feed-sort-{:016x}", rand::random::<u64>()));
        let lib = Library::open(&dir).unwrap();
        // X ids carry their time: 1900… is from 2025, 1500… from 2022
        let (new_x, old_x) = ("1900000000000000001", "1500000000000000001");
        let posts: [(&str, Option<&str>, u64); 4] = [
            (new_x, None, 1_000),                                      // published last, added first
            (old_x, None, 3_000),                                      // published earliest, added last
            ("site:1", Some("2024-03-01T00:00:00Z"), 2_000),           // dated by its source only
            ("loose:x", None, 500),                                    // neither: when it was added
        ];
        let mut want_media = vec![];
        {
            let db = lib.db();
            for (n, (post, date, added)) in posts.iter().enumerate() {
                db.upsert_post(&crate::model::PostMeta { id: (*post).into(), created_at: date.map(str::to_string), ..Default::default() }).unwrap();
                for ordinal in [1, 0] {
                    let id = format!("{n}{ordinal}").repeat(32);
                    db.add_media(&id, post, ordinal, &MediaKind::Photo, &crate::oplog::blob_rel(&id, "jpg"), false).unwrap();
                    want_media.push((post.to_string(), id));
                }
                db.mark_added(post, *added).unwrap();
            }
        }
        let order = |sort: &str| -> Vec<(String, i64)> {
            let req: FeedRequest = serde_json::from_value(serde_json::json!({ "scope": "both", "sort": sort })).unwrap();
            lib.feed(&req).unwrap().into_iter().map(|i| (i.post_id, i.ordinal)).collect()
        };
        let posts_of = |v: Vec<(String, i64)>| -> Vec<String> {
            for pair in v.chunks(2) { assert_eq!((pair[0].1, pair[1].1), (0, 1), "a post's media stay together in order"); assert_eq!(pair[0].0, pair[1].0); }
            v.into_iter().step_by(2).map(|p| p.0).collect()
        };
        assert_eq!(posts_of(order("posted_newest")), [new_x, "site:1", old_x, "loose:x"]);
        assert_eq!(posts_of(order("posted_oldest")), ["loose:x", old_x, "site:1", new_x]);
        assert_eq!(posts_of(order("added_newest")), [old_x, "site:1", new_x, "loose:x"]);
        assert_eq!(posts_of(order("added_oldest")), ["loose:x", new_x, "site:1", old_x]);
        // no sort: the library's own order, as before
        let plain: FeedRequest = serde_json::from_value(serde_json::json!({ "scope": "both" })).unwrap();
        assert_eq!(lib.feed(&plain).unwrap().len(), want_media.len());
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn search_ignores_case_in_every_script() {
        let d = std::env::temp_dir().join(format!("tl-case-{}", rand::random::<u64>()));
        let lib = Library::open(&d).unwrap();
        let s: String = lib.db().conn().query_row("SELECT ulower('ÄÉΣA')", [], |r| r.get(0)).unwrap();
        assert_eq!(s, "ÄÉΣA".to_lowercase());
        assert_eq!(s, "äéσa");
        std::fs::remove_dir_all(&d).unwrap();
    }

    /// A post with four photos, only the second tagged 猫: a search for 猫 shows the whole post
    /// (from its first photo) on a card, but only the tagged photo in the grid.
    #[test]
    fn a_match_on_one_media_finds_the_whole_post() {
        let tmp = std::env::temp_dir().join(format!("tl-whole-{}", rand::random::<u64>()));
        for i in 1..=4 {
            fs::create_dir_all(tmp.join("src/帖子")).unwrap();
            fs::write(tmp.join(format!("src/帖子/{i}.jpg")), crate::testutil::jpg(format!("a{i}").as_bytes())).unwrap();
        }
        fs::create_dir_all(tmp.join("src/别的")).unwrap();
        fs::write(tmp.join("src/别的/1.jpg"), crate::testutil::jpg(b"other")).unwrap();
        let lib = Library::open(tmp.join("lib")).unwrap();
        lib.import_legacy_dir(&tmp.join("src")).unwrap();
        let a2 = hex::encode(Sha256::digest(crate::testutil::jpg(b"a2")));
        lib.db().tag_media(&a2, "猫", crate::model::Origin::USER).unwrap();
        let req = |whole: bool, kind: Option<MediaKind>| FeedRequest { terms: vec!["猫".into()], scope: SearchScope::Both, seed: None, newest_first: false, sort: Default::default(),
            fields: SearchFields::default(),
            filter: FeedFilter { kind, ..Default::default() }, whole_posts: whole };
        let grid = lib.feed(&req(false, None)).unwrap();
        assert_eq!(grid.iter().map(|i| i.media_id.clone()).collect::<Vec<_>>(), vec![a2.clone()]);
        let mut cards = lib.feed(&req(true, None)).unwrap();
        cards.sort_by_key(|i| i.ordinal);
        assert_eq!(cards.len(), 4, "the whole post, not the other one");
        assert!(cards.iter().all(|i| i.post_id == grid[0].post_id));
        assert_eq!(cards[0].ordinal, grid[0].ordinal - 1, "starts at the post's first photo");
        assert!(lib.feed(&req(true, Some(MediaKind::Video))).unwrap().is_empty(), "media filters still apply");
        // no search: the plain feed, unchanged
        let mut all = req(true, None); all.terms.clear();
        assert_eq!(lib.feed(&all).unwrap().len(), 5);
        let _ = fs::remove_dir_all(&tmp);
    }
}
