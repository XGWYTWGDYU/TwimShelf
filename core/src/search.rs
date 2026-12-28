//! The search field's language, one for every app: words to find beside condition words (视频,
//! 文件夹 名字, 用户, 我的, AI, …, in the reader's language), either with a minus to exclude.
//!
//! A search is a list of capsule keys (`f:author`, `k:video`, `d:Trips`, `-r:recent`), which do not
//! depend on the language, and the text typed beside them. Only conditions become capsules; the
//! words to find stay text (older searches may still carry them as `t:` keys, which read the
//! same). The apps draw the field and its suggestions; what a search means is decided here
//! (`answer`), without a library: the same question always has the same answer.
use crate::i18n;
use crate::library::{FeedFilter, SearchFields};
use crate::model::{MediaKind, SearchScope};
use crate::rules::Review;
use serde::{Deserialize, Serialize};

/// "文件夹" alone: the next word names the folder.
pub const PENDING_FOLDER: &str = "p:folder";
/// The minus signs a word may start with (full-width ones from a Chinese keyboard too).
const MINUS_SIGNS: [char; 4] = ['-', '－', '−', '–'];
const QUOTES: [char; 3] = ['"', '\u{201C}', '\u{201D}'];
/// Half and full width spaces, line breaks, tabs.
const SEPARATORS: [char; 4] = [' ', '\u{3000}', '\n', '\t'];

/// (name, key, whether a minus means something). "全部" means nothing with a minus; neither do
/// 相册, 已认可 / 未认可 (the other one is the opposite) and 损坏.
const CONDITIONS: [(&str, &str, bool); 17] = [
    ("tags", "f:tags", true), ("text", "f:text", true), ("author", "f:author", true),
    ("mine", "s:mine", true), ("ai", "s:ai", true), ("common", "s:common", true), ("all", "s:both", false),
    ("video", "k:video", true), ("photo", "k:photo", true), ("folder", PENDING_FOLDER, true),
    ("recent", "r:recent", true), ("external", "x:external", true), ("album", "a:album", false),
    ("favorite", "fav:favorite", true), ("reviewed", "v:reviewed", false), ("unreviewed", "v:unreviewed", false),
    ("damaged", "b:damaged", false),
];

/// A condition word as the apps list it.
#[derive(Debug, Serialize, Clone, PartialEq)]
pub struct Condition { pub id: &'static str, pub key: &'static str, pub excludable: bool, pub word: String, pub aliases: Vec<String> }

/// The condition words of a language (`search.word.<id>` in the catalog: the word, then its aliases).
pub fn conditions(lang: &str) -> Vec<Condition> {
    CONDITIONS.iter().map(|&(id, key, excludable)| {
        let text = i18n::text_in(lang, &format!("search.word.{id}"));
        let mut words = text.split(',').map(|w| w.trim().to_string()).filter(|w| !w.is_empty());
        Condition { id, key, excludable, word: words.next().unwrap_or_default(), aliases: words.collect() }
    }).collect()
}

/// Reads and writes searches in one language.
pub struct Language { conditions: Vec<Condition> }

/// Typed text with its finished conditions taken out of it.
#[derive(Debug, Serialize, PartialEq)]
pub struct Split { pub keys: Vec<String>, pub rest: String }

/// One word of the text: as written, what it searches for (without quotes and minus), and whether
/// it has a minus (a minus alone: with one, and nothing to find).
#[derive(Debug, Serialize, PartialEq, Clone)]
pub struct Word { pub written: String, pub term: String, pub negated: bool }

/// What a search asks for.
#[derive(Debug, Serialize)]
pub struct Reading {
    /// The whole search as keys: the capsules, then the words of the text.
    pub keys: Vec<String>,
    /// The finished words of the text, and the one being typed ("" when a space ended it).
    pub words: Vec<Word>,
    pub typed: Word,
    /// What the feed is asked (`library::FeedRequest`).
    pub terms: Vec<String>,
    pub scope: SearchScope,
    pub fields: SearchFields,
    /// The page's own filter with the conditions over it.
    pub filter: FeedFilter,
    pub kind: Option<MediaKind>,
    /// It asks for something and its opposite: nothing can match, no need to ask.
    pub contradictory: bool,
    /// Nothing is asked for (at most a "文件夹" without its name yet).
    pub empty: bool,
}

fn is_minus(c: char) -> bool { MINUS_SIGNS.contains(&c) }
fn is_quote(c: char) -> bool { QUOTES.contains(&c) }
fn is_separator(c: char) -> bool { SEPARATORS.contains(&c) }
fn lone_minus(w: &str) -> bool { let mut c = w.chars(); c.next().is_some_and(is_minus) && c.next().is_none() }
fn excluded(key: &str) -> bool { key.starts_with('-') }
/// A "文件夹" capsule waiting for its name: `Some(with a minus)`.
fn pending(key: Option<&String>) -> Option<bool> {
    match key?.strip_prefix('-') { None => (key? == PENDING_FOLDER).then_some(false), Some(k) => (k == PENDING_FOLDER).then_some(true) }
}

/// The word without its minus, when written with one ("-猫" → "猫"; a lone "-" is a word).
fn negated(w: &str) -> Option<&str> {
    let c = w.chars().next().filter(|c| is_minus(*c))?;
    Some(&w[c.len_utf8()..]).filter(|r| !r.is_empty())
}

/// The words of a text as written, in order (quotes keep words together as one).
fn words(text: &str) -> Vec<String> {
    let (mut out, mut cur, mut quoted) = (vec![], String::new(), false);
    for c in text.chars() {
        if is_quote(c) { quoted = !quoted; }
        if !quoted && is_separator(c) { if !cur.is_empty() { out.push(std::mem::take(&mut cur)); } } else { cur.push(c); }
    }
    if !cur.is_empty() { out.push(cur); }
    out
}

/// What a written word searches for: without its quotes.
fn term(word: &str) -> String { word.chars().filter(|c| !is_quote(*c)).collect::<String>().trim().to_string() }

fn word(written: &str) -> Word {
    if lone_minus(written) { return Word { written: written.into(), term: String::new(), negated: true }; }
    let rest = negated(written);
    Word { written: written.into(), term: term(rest.unwrap_or(written)), negated: rest.is_some() }
}

/// A word as it is written in the text: in quotes when it has spaces, its minus outside them.
fn quoted(w: &str) -> String {
    if w.contains(is_quote) || !w.contains(is_separator) { return w.into(); }
    match negated(w) { Some(r) => format!("-\"{r}\""), None => format!("\"{w}\"") }
}

/// The word being typed: the last one unless a space ended it; inside an open quote all of the
/// quoted word so far. Always the end of `text`.
fn typed(text: &str) -> String {
    let open = text.chars().filter(|c| is_quote(*c)).count() % 2 == 1;
    if text.chars().last().is_none_or(|c| is_separator(c) && !open) { return String::new(); }
    words(text).pop().unwrap_or_default()
}

fn finished(words: impl IntoIterator<Item = String>) -> String { words.into_iter().map(|w| w + " ").collect() }

/// The text with `add` at its end as finished words, none twice; the word being typed is kept
/// before them only when `keep_typed`.
pub fn append(add: &[String], text: &str, keep_typed: bool) -> String {
    let mut have = words(if keep_typed { text } else { &text[..text.len() - typed(text).len()] });
    let same = |a: &str, b: &str| { let (a, b) = (word(a), word(b)); a.negated == b.negated && a.term.to_lowercase() == b.term.to_lowercase() };
    for w in add.iter().map(|w| quoted(w)) {
        if !word(&w).term.is_empty() && !have.iter().any(|h| same(h, &w)) { have.push(w); }
    }
    finished(have)
}

/// The text with the word `old` (and "-old") renamed; `None` when it is not there.
pub fn rename(old: &str, new: &str, text: &str) -> Option<String> {
    let old = old.to_lowercase();
    let mut found = false;
    let out: Vec<String> = words(text).into_iter().map(|w| {
        let r = word(&w);
        if r.term.to_lowercase() != old { return w; }
        found = true;
        quoted(&format!("{}{new}", if r.negated { "-" } else { "" }))
    }).collect();
    found.then(|| finished(out))
}

/// `old` with `new` added: none twice, one folder and one of 已认可 / 未认可 at a time.
pub fn add(new: &[String], old: &[String]) -> Vec<String> {
    let mut out = old.to_vec();
    for key in new {
        if out.contains(key) { continue; }
        for one in ["d:", "v:"] { if key.starts_with(one) { out.retain(|k| !k.starts_with(one)); } }
        out.push(key.clone());
    }
    out
}

/// Keys split into conditions and words ("t:猫" → "猫", "-t:猫" → "-猫"): words given as keys (a
/// filter's author or tags, an older search) go into the text.
pub fn separate(keys: &[String]) -> (Vec<String>, Vec<String>) {
    let (mut conditions, mut words) = (vec![], vec![]);
    for k in keys {
        if let Some(w) = k.strip_prefix("t:") { words.push(w.to_string()) }
        else if let Some(w) = k.strip_prefix("-t:") { words.push(format!("-{w}")) }
        else { conditions.push(k.clone()) }
    }
    (conditions, words)
}

/// What a filter asks for, as the keys of a search ("only this author" is "名字 用户").
pub fn keys_for(f: &FeedFilter) -> Vec<String> {
    let mut k: Vec<String> = vec![];
    if let Some(a) = f.author.as_deref().map(str::trim).filter(|a| !a.is_empty()) {
        k.push(format!("t:{}", a.trim_start_matches('@').to_lowercase()));
        k.push("f:author".into());
    }
    let labels: Vec<String> = f.labels.iter().map(|l| l.trim().to_lowercase()).filter(|l| !l.is_empty()).map(|l| format!("t:{l}")).collect();
    if !labels.is_empty() { k.extend(labels); k.push("f:tags".into()); }
    if let Some(d) = f.folder.as_deref().filter(|d| !d.is_empty()) { k.push(format!("d:{d}")); }
    k.extend(f.exclude_folders.iter().filter(|d| !d.is_empty()).map(|d| format!("-d:{d}")));
    let mut on = |yes: bool, key: &str| if yes { k.push(key.into()) };
    on(f.kind == Some(MediaKind::Photo), "k:photo");
    on(f.kind == Some(MediaKind::Video), "k:video");
    on(f.recent_only, "r:recent");
    on(f.loose_only, "x:external");
    on(f.album_only, "a:album");
    on(f.favorite_only, "fav:favorite");
    on(f.exclude_favorite, "-fav:favorite");
    on(f.review == Review::Reviewed, "v:reviewed");
    on(f.review == Review::Unreviewed, "v:unreviewed");
    on(f.bad_only, "b:damaged");
    k
}

impl Language {
    pub fn new(lang: &str) -> Language { Language { conditions: conditions(lang) } }

    fn condition(&self, word: &str) -> Option<&Condition> {
        let w = word.trim().to_lowercase();
        if w.is_empty() { return None; }
        self.conditions.iter().find(|c| c.word.to_lowercase() == w || c.aliases.iter().any(|a| a.to_lowercase() == w))
    }

    /// The capsule a finished word becomes: a condition (with a minus, one that can be taken
    /// away), or `None` for a word to find, which stays text. A quoted word is never a condition.
    fn key_of(&self, w: &str) -> Option<String> {
        if w.contains(is_quote) { return None; }
        match negated(w) {
            Some(rest) => self.condition(rest).filter(|c| c.excludable).map(|c| format!("-{}", c.key)),
            None => self.condition(w).map(|c| c.key.to_string()),
        }
    }

    /// Typed text after a space: every finished word that is a condition becomes a capsule (a word
    /// right after "文件夹" / "-文件夹" names the folder); the other words stay in the text, in
    /// order, and so does the word being typed. `None` when nothing became a capsule.
    pub fn split(&self, text: &str, existing: &[String]) -> Option<Split> {
        let (last, sep) = text.char_indices().rev().find(|(_, c)| is_separator(*c))?;
        let (mut keys, mut kept, mut made) = (existing.to_vec(), vec![], false);
        for w in words(&text[..last]) {
            if let Some(minus) = pending(keys.last()) {
                keys.pop();
                let name = term(if minus { negated(&w).unwrap_or(&w) } else { &w });
                keys = add(&[format!("{}d:{name}", if minus { "-" } else { "" })], &keys);
            } else if let Some(k) = self.key_of(&w) {
                if !keys.contains(&k) { keys.push(k); }
            } else { kept.push(w); continue; }
            made = true;
        }
        made.then(|| Split { keys, rest: finished(kept) + &text[last + sep.len_utf8()..] })
    }

    /// A search written out as text alone (for a link, the clipboard); `parse` reads it back. A
    /// "文件夹" still without its name is left out.
    pub fn write(&self, keys: &[String], text: &str) -> String {
        let word_for = |key: &str| self.conditions.iter().find(|c| c.key == key).map(|c| c.word.clone());
        let mut out: Vec<String> = keys.iter().filter(|k| pending(Some(k)).is_none()).map(|key| {
            let (minus, key) = match key.strip_prefix('-') { Some(k) => ("-", k), None => ("", key.as_str()) };
            if let Some(w) = key.strip_prefix("t:") { return quoted(&format!("{minus}{w}")); }
            if let Some(d) = key.strip_prefix("d:") { return format!("{minus}{} {}", word_for(PENDING_FOLDER).unwrap_or_default(), quoted(d)); }
            format!("{minus}{}", word_for(key).unwrap_or_else(|| key.into()))
        }).collect();
        out.extend(words(text));
        out.join(" ")
    }

    /// The written search `text` with `keys` (conditions and "t:" words) added to it.
    pub fn extend(&self, text: &str, new: &[String]) -> String {
        let s = self.open(text);
        let (conditions, words) = separate(new);
        self.write(&add(&conditions, &s.keys), &append(&words, &s.rest, true))
    }

    /// Reads a search; `base` is the filter of the page it is made on.
    pub fn read(&self, keys: &[String], text: &str, base: FeedFilter) -> Reading {
        let now = typed(text);
        let done = words(&text[..text.len() - now.len()]).iter().map(|w| word(w)).collect();
        let mut all = keys.to_vec();
        for w in words(text) {
            let r = word(&w);
            if !r.term.is_empty() { all.push(format!("{}t:{}", if r.negated { "-" } else { "" }, r.term)); }
        }
        let asked = Asked::of(&all);
        Reading {
            words: done, typed: word(&now),
            scope: asked.scope(), fields: asked.fields(), kind: asked.kind(), contradictory: asked.contradictory(),
            empty: all.iter().all(|k| pending(Some(k)).is_some()),
            filter: asked.filter(base), terms: asked.with.terms, keys: all,
        }
    }
}

impl Language {
    /// A search written out as text alone (a link's, an address bar's), as the field shows it.
    pub fn open(&self, text: &str) -> Split {
        self.split(&format!("{text} "), &[]).unwrap_or_else(|| Split { keys: vec![], rest: append(&[], text, true) })
    }
    pub fn parse(&self, text: &str, base: FeedFilter) -> Reading {
        let s = self.open(text);
        self.read(&s.keys, &s.rest, base)
    }
}

/// The conditions and words on one side of a search: asked for, or (with a minus) left out.
#[derive(Default)]
struct Side { fields: Vec<String>, scopes: Vec<String>, kinds: Vec<MediaKind>, terms: Vec<String>, folders: Vec<String>, reviews: Vec<Review>,
              recent: bool, loose: bool, album: bool, favorite: bool, damaged: bool }

#[derive(Default)]
struct Asked { with: Side, without: Side }

impl Asked {
    fn of(keys: &[String]) -> Asked {
        let mut a = Asked::default();
        for key in keys {
            let minus = excluded(key);
            let side = if minus { &mut a.without } else { &mut a.with };
            let Some((group, value)) = key.trim_start_matches('-').split_once(':') else { continue };
            let put = |list: &mut Vec<String>, v: String| if !list.contains(&v) { list.push(v) };
            match (group, value) {
                ("f", "tags" | "text" | "author") => put(&mut side.fields, value.into()),
                ("s", "both") if minus => {}
                ("s", "mine" | "ai" | "common" | "both") => put(&mut side.scopes, value.into()),
                ("k", "photo") => side.kinds.push(MediaKind::Photo),
                ("k", "video") => side.kinds.push(MediaKind::Video),
                ("t", "") => {}
                ("t", t) => put(&mut side.terms, t.to_lowercase()),
                ("d", d) => { side.folders.retain(|x| x != d); side.folders.push(d.into()); }
                ("r", "recent") => side.recent = true,
                ("x", "external") => side.loose = true,
                ("fav", "favorite") => side.favorite = true,
                ("a", "album") => side.album = true,
                ("b", "damaged") => side.damaged = true,
                ("v", "reviewed") if !side.reviews.contains(&Review::Reviewed) => side.reviews.push(Review::Reviewed),
                ("v", "unreviewed") if !side.reviews.contains(&Review::Unreviewed) => side.reviews.push(Review::Unreviewed),
                _ => {}
            }
        }
        a
    }

    fn scoped(&self, s: &str) -> bool { self.with.scopes.iter().any(|x| x == s) }

    /// "共同" wins (the narrowest); "我的" with "AI" is either; none = either.
    fn scope(&self) -> SearchScope {
        match (self.scoped("common"), self.scoped("mine"), self.scoped("ai")) {
            (true, ..) => SearchScope::Common,
            (_, true, false) => SearchScope::Mine,
            (_, false, true) => SearchScope::Ai,
            _ => SearchScope::Both,
        }
    }

    /// Where the words are looked for. No field capsule = everywhere; a field capsule limits it to
    /// those. 我的 / AI / 共同 are about who added a tag, so with only those it is tags. A field
    /// with a minus is taken away from whichever applies.
    fn fields(&self) -> SearchFields {
        let tags_only = self.with.scopes.iter().any(|s| s != "both");
        let on = |f: &str, default: bool| (if self.with.fields.is_empty() { default } else { self.with.fields.iter().any(|x| x == f) })
            && !self.without.fields.iter().any(|x| x == f);
        SearchFields { tags: on("tags", true), text: on("text", !tags_only), author: on("author", !tags_only) }
    }

    /// With no words to find, what the field and tag-origin capsules alone ask for
    /// (`FeedFilter::require`).
    fn require(&self) -> Option<SearchFields> {
        if !self.with.terms.is_empty() { return None; }
        if !self.with.fields.is_empty() { return Some(self.fields()); }
        if self.with.scopes.is_empty() && self.without.scopes.is_empty() { return None; }
        Some(SearchFields { tags: !self.without.fields.iter().any(|f| f == "tags"), text: false, author: false })
    }

    /// Which tag origins count when a scope has a minus (1 = only mine, 2 = only the AI's, 3 =
    /// both together). `None`: the scope decides alone.
    fn origins(&self) -> Option<Vec<u8>> {
        if self.without.scopes.is_empty() { return None; }
        let no = |s: &str| self.without.scopes.iter().any(|x| x == s);
        let allowed: &[u8] = match self.scope() { SearchScope::Common => &[3], SearchScope::Mine => &[1, 3], SearchScope::Ai => &[2, 3], SearchScope::Both => &[1, 2, 3] };
        Some(allowed.iter().copied().filter(|o| !(no("mine") && o & 1 != 0) && !(no("ai") && o & 2 != 0) && !(no("common") && *o == 3)).collect())
    }

    fn kinds(&self) -> Vec<MediaKind> {
        [MediaKind::Photo, MediaKind::Video].into_iter()
            .filter(|k| (self.with.kinds.is_empty() || self.with.kinds.contains(k)) && !self.without.kinds.contains(k)).collect()
    }
    fn kind(&self) -> Option<MediaKind> { let mut k = self.kinds(); if k.len() == 1 { k.pop() } else { None } }

    fn contradictory(&self) -> bool {
        let (w, n, f) = (&self.with, &self.without, self.fields());
        self.kinds().is_empty() || (w.recent && n.recent) || (w.loose && n.loose) || (w.favorite && n.favorite) || w.reviews.len() > 1
            || w.folders.last().is_some_and(|d| n.folders.contains(d))
            || (!w.terms.is_empty() && !f.tags && !f.text && !f.author)
    }

    fn filter(&self, mut f: FeedFilter) -> FeedFilter {
        let (w, n) = (&self.with, &self.without);
        f.album_only |= w.album;
        f.favorite_only |= w.favorite;
        f.bad_only |= w.damaged;
        f.recent_only |= w.recent;
        f.loose_only |= w.loose;
        f.exclude_favorite |= n.favorite;
        if let [r] = w.reviews[..] { f.review = r; }
        if let Some(d) = w.folders.last() { f.folder = Some(d.clone()); }
        if let Some(k) = self.kind() { f.kind = Some(k); }
        let s = self.fields();
        // a minus-word with every field taken away has nowhere to be found: it excludes nothing
        if s.tags || s.text || s.author { f.exclude_terms = n.terms.clone(); }
        f.origins = self.origins();
        f.exclude_folders = n.folders.clone();
        f.exclude_recent = n.recent;
        f.exclude_loose = n.loose;
        f.require = self.require();
        f
    }
}

/// A question about a search, as the apps ask it (`tl_search`).
#[derive(Debug, Deserialize)]
#[serde(tag = "ask", rename_all = "snake_case")]
pub enum Question {
    Conditions,
    Read { #[serde(default)] keys: Vec<String>, #[serde(default)] text: String, #[serde(default)] base: FeedFilter },
    Open { text: String },
    Parse { text: String, #[serde(default)] base: FeedFilter },
    Split { #[serde(default)] keys: Vec<String>, text: String },
    Write { #[serde(default)] keys: Vec<String>, #[serde(default)] text: String },
    Extend { text: String, keys: Vec<String> },
    Append { add: Vec<String>, text: String, #[serde(default = "yes")] keep_typed: bool },
    Rename { old: String, new: String, text: String },
    Add { keys: Vec<String>, to: Vec<String> },
    Separate { keys: Vec<String> },
    KeysFor { filter: FeedFilter },
}
fn yes() -> bool { true }

/// Answers a question in a language (empty: the app's).
pub fn answer(q: Question, lang: &str) -> serde_json::Result<serde_json::Value> {
    use serde_json::to_value;
    let lang = if lang.is_empty() { i18n::language() } else { i18n::LANGUAGES[i18n::resolve(lang)] };
    match q {
        Question::Conditions => to_value(conditions(lang)),
        Question::Read { keys, text, base } => to_value(Language::new(lang).read(&keys, &text, base)),
        Question::Open { text } => to_value(Language::new(lang).open(&text)),
        Question::Parse { text, base } => to_value(Language::new(lang).parse(&text, base)),
        Question::Split { keys, text } => to_value(Language::new(lang).split(&text, &keys)),
        Question::Write { keys, text } => to_value(Language::new(lang).write(&keys, &text)),
        Question::Extend { text, keys } => to_value(Language::new(lang).extend(&text, &keys)),
        Question::Append { add, text, keep_typed } => to_value(append(&add, &text, keep_typed)),
        Question::Rename { old, new, text } => to_value(rename(&old, &new, &text)),
        Question::Add { keys, to } => to_value(add(&keys, &to)),
        Question::Separate { keys } => { let (keys, words) = separate(&keys); Ok(serde_json::json!({ "keys": keys, "words": words })) }
        Question::KeysFor { filter } => to_value(keys_for(&filter)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{json, Value};

    fn zh() -> Language { Language::new("zh-Hans") }
    fn parse(t: &str) -> Reading { zh().parse(t, Default::default()) }
    fn v(s: &[&str]) -> Vec<String> { s.iter().map(|s| s.to_string()).collect() }

    /// What the feed is asked, with everything that asks for nothing left out.
    fn asked(t: &str) -> Value {
        let r = parse(t);
        assert!(!r.contradictory, "{t}");
        let none = serde_json::to_value(FeedFilter::default()).unwrap();
        let mut f = serde_json::to_value(&r.filter).unwrap();
        f.as_object_mut().unwrap().retain(|k, x| none[k] != *x);
        json!([r.terms, r.scope, [r.fields.tags, r.fields.text, r.fields.author], f])
    }

    #[test]
    fn words_and_conditions_ask_for() {
        let (all, tags) = (json!([true, true, true]), json!([true, false, false]));
        let only = |t, x, a| json!({ "require": { "tags": t, "text": x, "author": a } });
        let tagged = || only(true, false, false);
        for (text, want) in [
            ("用户 al", json!([["al"], "both", [false, false, true], {}])),
            ("猫", json!([["猫"], "both", all, {}])),
            ("墙 -猫", json!([["墙"], "both", all, { "exclude_terms": ["猫"] }])),
            ("-al", json!([[], "both", all, { "exclude_terms": ["al"] }])),
            ("墙 -用户", json!([["墙"], "both", [true, true, false], {}])),
            ("墙 -AI", json!([["墙"], "both", all, { "origins": [1] }])),
            ("标签 墙 -我的", json!([["墙"], "both", tags, { "origins": [2] }])),
            ("贴文 猫", json!([["猫"], "both", [false, true, false], {}])),
            ("标签 猫", json!([["猫"], "both", tags, {}])),
            ("我的 猫", json!([["猫"], "mine", tags, {}])),
            ("AI 猫", json!([["猫"], "ai", tags, {}])),
            ("猫 -贴文", json!([["猫"], "both", [true, false, true], {}])),
            ("-共同", json!([[], "both", all, { "origins": [1, 2], "require": tagged()["require"] }])),
            ("-全部", json!([[], "both", all, { "exclude_terms": ["全部"] }])),
            // conditions alone, without words, still ask for everything they stand for
            ("标签", json!([[], "both", tags, tagged()])),
            ("贴文", json!([[], "both", [false, true, false], only(false, true, false)])),
            ("贴文 用户", json!([[], "both", [false, true, true], only(false, true, true)])),
            ("标签 -标签", json!([[], "both", [false, false, false], only(false, false, false)])),
            ("我的", json!([[], "mine", tags, tagged()])),
            ("我的 AI", json!([[], "both", tags, tagged()])),
            ("共同", json!([[], "common", tags, tagged()])),
            ("全部", json!([[], "both", all, tagged()])),
            ("-我的", json!([[], "both", all, { "origins": [2], "require": tagged()["require"] }])),
            ("共同 照片", json!([[], "common", tags, { "kind": "photo", "require": tagged()["require"] }])),
            ("共同 猫", json!([["猫"], "common", tags, {}])),
            ("-用户", json!([[], "both", [true, true, false], {}])),
            ("视频", json!([[], "both", all, { "kind": "video" }])),
            ("-视频", json!([[], "both", all, { "kind": "photo" }])),
            ("视频 照片", json!([[], "both", all, {}])),
            ("最近", json!([[], "both", all, { "recent_only": true }])),
            ("-最近", json!([[], "both", all, { "exclude_recent": true }])),
            ("散装", json!([[], "both", all, { "loose_only": true }])),
            ("-外部导入", json!([[], "both", all, { "exclude_loose": true }])),
            ("文件夹 旅行", json!([[], "both", all, { "folder": "旅行" }])),
            ("-文件夹 旅行", json!([[], "both", all, { "exclude_folders": ["旅行"] }])),
            ("相册", json!([[], "both", all, { "album_only": true }])),
            ("收藏", json!([[], "both", all, { "favorite_only": true }])),
            ("-收藏", json!([[], "both", all, { "exclude_favorite": true }])),
            ("已认可", json!([[], "both", all, { "review": "reviewed" }])),
            ("损坏", json!([[], "both", all, { "bad_only": true }])),
        ] { assert_eq!(asked(text), want, "{text}"); }
    }

    #[test]
    fn a_word_and_its_opposite_match_nothing() {
        for t in ["视频 -视频", "最近 -最近", "外部导入 -外部导入", "收藏 -收藏", "文件夹 旅行 -文件夹 旅行", "猫 -标签 -贴文 -用户", "已认可 未认可"] {
            assert!(parse(t).contradictory, "{t}");
        }
        assert_eq!(parse("视频 照片 -视频").kind, Some(MediaKind::Photo));
        assert_eq!(parse("AI -AI 猫").filter.origins, Some(vec![]));
        assert!(!parse("AI -AI 猫").contradictory);
        assert!(parse("-猫 -标签 -贴文 -用户").filter.exclude_terms.is_empty());
    }

    #[test]
    fn every_minus_and_a_lone_one() {
        for m in ['-', '－', '−', '–'] {
            assert_eq!(parse(&format!("{m}猫 {m}用户")).keys, v(&["-f:author", "-t:猫"]));
            let lone = parse(&m.to_string());
            assert!(lone.keys.is_empty() && lone.empty, "a lone minus asks for nothing");
        }
        assert_eq!(zh().read(&[], "猫 -", Default::default()).typed, Word { written: "-".into(), term: "".into(), negated: true });
        assert_eq!(parse("-相册").keys, v(&["-t:相册"]), "nothing to take away: a word");
    }

    #[test]
    fn only_conditions_become_capsules() {
        let l = zh();
        assert_eq!(l.split("猫 狗 ", &[]), None);
        assert_eq!(l.split("视频", &[]), None, "still being typed");
        assert_eq!(l.split("猫 视频 狗 -猫咪 -用户 鱼", &v(&["f:tags"])).unwrap(), Split { keys: v(&["f:tags", "k:video", "-f:author"]), rest: "猫 狗 -猫咪 鱼".into() });
        assert_eq!(l.split("用户\u{3000}al", &[]).unwrap(), Split { keys: v(&["f:author"]), rest: "al".into() });
        assert_eq!(l.split("旅行 猫 ", &v(&["k:video", "p:folder"])).unwrap(), Split { keys: v(&["k:video", "d:旅行"]), rest: "猫 ".into() });
        assert_eq!(l.split("\"Seed · collection\" ", &v(&["p:folder"])).unwrap().keys, v(&["d:Seed · collection"]));
        assert_eq!(l.split("\"视频\" 猫 ", &[]), None, "quoted: a word");
        assert_eq!(parse("-文件夹 −旅行 文件夹 -literal").keys, v(&["-d:旅行", "d:-literal"]));
        assert_eq!(parse("文件夹 一 文件夹 二 文件夹 一").filter.folder.as_deref(), Some("一"));
        assert!(parse("文件夹").empty);
    }

    #[test]
    fn the_text_keeps_quoted_words_together() {
        let r = zh().read(&[], "\"Long Hair\" -\"blue sky\" 猫 “a b", Default::default());
        assert_eq!((r.terms, r.filter.exclude_terms), (v(&["long hair", "猫", "a b"]), v(&["blue sky"])));
        assert_eq!(r.typed, Word { written: "“a b".into(), term: "a b".into(), negated: false });
        assert_eq!(r.words[1], Word { written: "-\"blue sky\"".into(), term: "blue sky".into(), negated: true });
        assert_eq!(zh().read(&[], "猫 ", Default::default()).typed.written, "");
        assert_eq!(zh().read(&v(&["k:video"]), "猫 -\"a b\" -", Default::default()).keys, v(&["k:video", "t:猫", "-t:a b"]));
    }

    #[test]
    fn words_are_added_and_renamed_in_the_text() {
        assert_eq!(append(&v(&["al", "-seed · ai"]), "猫 ", true), "猫 al -\"seed · ai\" ");
        assert_eq!(append(&v(&["猫"]), "CAT 猫 ", true), "CAT 猫 ", "not twice");
        assert_eq!(append(&v(&["条纹 背景"]), "猫 条", false), "猫 \"条纹 背景\" ");
        assert_eq!(rename("猫", "小 猫", "狗 -猫 猫 ").unwrap(), "狗 -\"小 猫\" \"小 猫\" ");
        assert_eq!(rename("鱼", "x", "狗 "), None);
        assert_eq!(separate(&v(&["t:al", "f:author", "-t:seed · ai", "k:video"])), (v(&["f:author", "k:video"]), v(&["al", "-seed · ai"])));
        assert_eq!(add(&v(&["d:b", "t:x"]), &v(&["t:x", "d:a"])), v(&["t:x", "d:b"]));
        assert_eq!(add(&v(&["v:reviewed"]), &v(&["v:unreviewed"])), v(&["v:reviewed"]));
    }

    #[test]
    fn a_search_is_written_out_and_read_back() {
        let l = zh();
        let keys = v(&["f:author", "-k:video", "d:长 途", "-d:家", "-t:a b", "p:folder"]);
        let text = l.write(&keys, "猫 -\"c d\" ");
        assert_eq!(text, "用户 -视频 文件夹 \"长 途\" -文件夹 家 -\"a b\" 猫 -\"c d\"");
        assert_eq!(parse(&text).keys, v(&["f:author", "-k:video", "d:长 途", "-d:家", "-t:a b", "t:猫", "-t:c d"]));
        assert_eq!(l.extend("猫 视频", &v(&["t:long hair", "f:tags", "t:猫"])), "视频 标签 猫 \"long hair\"");
        assert_eq!(l.open("猫 视频"), Split { keys: v(&["k:video"]), rest: "猫 ".into() });
        assert_eq!(l.open("猫  狗"), Split { keys: vec![], rest: "猫 狗 ".into() });
        assert_eq!(l.extend("", &v(&["fav:favorite"])), "收藏");
    }

    #[test]
    fn a_filter_and_its_search_ask_for_the_same() {
        let f = |j: Value| -> FeedFilter { serde_json::from_value(j).unwrap() };
        assert_eq!(keys_for(&f(json!({ "author": "@Al" }))), v(&["t:al", "f:author"]));
        assert_eq!(keys_for(&f(json!({ "labels": ["猫"] }))), v(&["t:猫", "f:tags"]));
        let all = json!({ "folder": "旅行", "exclude_folders": ["家"], "kind": "video", "recent_only": true, "loose_only": true, "album_only": true, "favorite_only": true, "review": "reviewed", "bad_only": true });
        let keys = keys_for(&f(all.clone()));
        assert_eq!(keys, v(&["d:旅行", "-d:家", "k:video", "r:recent", "x:external", "a:album", "fav:favorite", "v:reviewed", "b:damaged"]));
        let back = serde_json::to_value(zh().read(&keys, "", Default::default()).filter).unwrap();
        for (k, x) in all.as_object().unwrap() { assert_eq!(&back[k], x, "{k}"); }
        // a page's own filter stays under the search
        let r = zh().parse("-最近 猫", f(json!({ "author": "alice", "labels": ["mine"], "kind": "video", "folder": "旅行" })));
        assert_eq!((r.filter.author.as_deref(), r.filter.labels, r.filter.kind, r.filter.folder.as_deref(), r.filter.exclude_recent), (Some("alice"), v(&["mine"]), Some(MediaKind::Video), Some("旅行"), true));
    }

    #[test]
    fn condition_words_are_those_of_the_language() {
        let en = Language::new("en");
        assert_eq!(en.parse("User AL", Default::default()).keys, v(&["f:author", "t:AL"]));
        assert_eq!(en.parse("用户", Default::default()).terms, v(&["用户"]));
        assert_eq!(en.parse("Photo", Default::default()).kind, Some(MediaKind::Photo));
        for l in i18n::LANGUAGES {
            let mut seen = std::collections::HashSet::new();
            for c in conditions(l) {
                assert!(!c.word.is_empty() && !c.word.starts_with("search."), "{l} {}", c.id);
                for w in std::iter::once(&c.word).chain(&c.aliases).map(|w| w.to_lowercase()).collect::<std::collections::HashSet<_>>() { assert!(seen.insert(w.clone()), "{l}: {w} stands for two conditions"); }
            }
        }
    }

    #[test]
    fn questions_come_as_json() {
        let ask = |q: Value, l: &str| answer(serde_json::from_value(q).unwrap(), l).unwrap();
        assert_eq!(ask(json!({ "ask": "conditions" }), "ja").as_array().unwrap().len(), 17);
        assert_eq!(ask(json!({ "ask": "split", "text": "video " }), "en"), json!({ "keys": ["k:video"], "rest": "" }));
        assert_eq!(ask(json!({ "ask": "split", "text": "cat " }), "en"), Value::Null);
        assert_eq!(ask(json!({ "ask": "read", "keys": ["k:photo"], "text": "cat" }), "en")["filter"]["kind"], "photo");
        assert_eq!(ask(json!({ "ask": "keys_for", "filter": { "folder": "a" } }), ""), json!(["d:a"]));
    }
}
