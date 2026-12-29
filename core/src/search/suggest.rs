//! The list under the search field: the conditions still available (completing what is typed), what
//! to search for, matching tags and folders, recent searches. Typed with a minus ("-", "-猫"), the
//! same as exclusions: conditions to take away, the word to leave out, folders to leave out.
//!
//! Which rows, in which order, and what the field holds once one is chosen; the words around them
//! ("搜索 …", "12 项") are the app's.
use super::{append, excluded as is_excluded, Language, PENDING_FOLDER};
use crate::i18n;
use serde::{Deserialize, Serialize};
use std::collections::HashSet;

#[derive(Debug, Deserialize)]
pub struct Suggest {
    /// The capsules, and all the text beside them: the suggestions are for its word being typed.
    #[serde(default)] pub keys: Vec<String>,
    #[serde(default)] pub text: String,
    /// Recent searches, newest first (each app keeps its own).
    #[serde(default)] pub history: Vec<String>,
    /// Read the library's tags and folders again (`tl_search_suggest`).
    #[serde(default)] pub reload: bool,
}

/// What the library has to offer: names, and how many media each holds.
#[derive(Debug, Default)]
pub struct Lists { pub tags: Vec<(String, i64)>, pub folders: Vec<(String, i64)> }

#[derive(Debug, Serialize)]
pub struct Section {
    /// conditions, exclude, content, folders, recent; pick_folder, pick_excluded_folder.
    pub id: &'static str,
    pub rows: Vec<Row>,
}

#[derive(Debug, Serialize)]
pub struct Row {
    pub id: String,
    /// keyword, term, tag, folder, history, clear_history; no_folders, no_match: nothing to choose.
    pub kind: &'static str,
    /// A keyword's id, the term, the tag, the folder, the recent search.
    pub name: String,
    pub count: Option<i64>,
    pub excluded: bool,
    /// The field once this is chosen: its capsules and its text (the other words stay; the one being
    /// typed gives way). None: nothing to choose, or the field stays (clear_history).
    pub then: Option<Then>,
}
#[derive(Debug, Serialize, Clone, PartialEq)]
pub struct Then { pub keys: Vec<String>, pub text: String }

const TAGS: usize = 8;
const TAGS_TO_EXCLUDE: usize = 6;
const RECENT: usize = 6;

pub fn suggest(ask: &Suggest, lists: &Lists, lang: &str) -> Vec<Section> {
    let lang = if lang.is_empty() { i18n::language() } else { i18n::LANGUAGES[i18n::resolve(lang)] };
    let language = Language::new(lang);
    let search = language.read(&ask.keys, &ask.text, Default::default());
    let (typed, negative) = (&search.typed.term, search.typed.negated);
    let q = typed.to_lowercase();
    let present: HashSet<&str> = ask.keys.iter().map(|k| k.as_str()).collect();
    // the words searched already (beside the one being typed)
    let terms: HashSet<String> = search.words.iter().filter(|w| !w.negated).map(|w| w.term.to_lowercase()).collect();

    let others = append(&[], &ask.text, false);
    let word = |w: &str| Some(Then { keys: ask.keys.clone(), text: append(&[w.to_string()], &ask.text, false) });
    let row = |id: String, kind, name: &str, count, then| Row { id, kind, name: name.into(), count, excluded: negative, then };
    let folder = |f: &(String, i64), excluded: bool, id: &str| {
        let key = format!("{}d:{}", if excluded { "-" } else { "" }, f.0);
        let mut keys = ask.keys.clone();
        // the pending 文件夹 gives way to the folder; one folder to look in at a time
        if keys.last().is_some_and(|k| is_pending(k)) { keys.pop(); }
        if !excluded { keys.retain(|k| !k.starts_with("d:")); }
        if !keys.contains(&key) { keys.push(key); }
        Row { id: format!("{id}{}", f.0), kind: "folder", name: f.0.clone(), count: Some(f.1), excluded, then: Some(Then { keys, text: others.clone() }) }
    };
    let named = |f: &&(String, i64)| f.0.to_lowercase().contains(&q);

    // right after 文件夹 / -文件夹: the folders (matching what is typed)
    if let Some(last) = ask.keys.last().filter(|k| is_pending(k)) {
        let excluded = is_excluded(last);
        let mut rows: Vec<Row> = lists.folders.iter().filter(named).map(|f| folder(f, excluded, "folder-")).collect();
        if rows.is_empty() {
            rows.push(Row { id: "noFolder".into(), kind: if lists.folders.is_empty() { "no_folders" } else { "no_match" }, name: String::new(), count: None, excluded, then: None });
        }
        return vec![Section { id: if excluded { "pick_excluded_folder" } else { "pick_folder" }, rows }];
    }

    let minus = if negative { "-" } else { "" };
    let mut out = vec![];
    let mut section = |id, rows: Vec<Row>| if !rows.is_empty() { out.push(Section { id, rows }) };

    section(if negative { "exclude" } else { "conditions" }, language.conditions.iter()
        .filter(|c| (!negative || c.excludable) && !present.contains(format!("{minus}{}", c.key).as_str()))
        .filter(|c| std::iter::once(&c.word).chain(&c.aliases).any(|w| w.to_lowercase().starts_with(&q)))
        .map(|c| {
            let mut keys = ask.keys.clone();
            keys.push(format!("{minus}{}", c.key));
            row(format!("kw-{}{}", if negative { "minus-" } else { "" }, c.id), "keyword", c.id, None, Some(Then { keys, text: others.clone() }))
        }).collect());

    if !q.is_empty() {
        let mut tags: Vec<&(String, i64)> = lists.tags.iter()
            .filter(|t| t.0.to_lowercase().contains(&q) && if negative { t.0 != q } else { !terms.contains(&t.0) }).collect();
        tags.sort_by_key(|t| std::cmp::Reverse(t.1));
        tags.truncate(if negative { TAGS_TO_EXCLUDE } else { TAGS });
        let (term, tag) = if negative { ("term-minus", "tag-minus-") } else { ("term", "tag-") };
        let mut rows = vec![row(term.into(), "term", if negative { &q } else { typed }, None, word(&format!("{minus}{q}")))];
        rows.extend(tags.into_iter().map(|t| row(format!("{tag}{}", t.0), "tag", &t.0, Some(t.1), word(&format!("{minus}{}", t.0.to_lowercase())))));
        section("content", rows);
        section("folders", lists.folders.iter().filter(named)
            .filter(|f| !negative || !present.contains(format!("-d:{}", f.0).as_str()))
            .map(|f| folder(f, negative, if negative { "folder-minus-" } else { "folder-" })).collect());
    } else if !negative {
        let mut rows: Vec<Row> = ask.history.iter().filter(|t| !terms.contains(*t)).take(RECENT)
            .map(|t| row(format!("recent-{t}"), "history", t, None, word(t))).collect();
        if !rows.is_empty() { rows.push(row("clearHistory".into(), "clear_history", "", None, None)); }
        section("recent", rows);
    }
    out
}

fn is_pending(key: &str) -> bool { key.trim_start_matches('-') == PENDING_FOLDER }

#[cfg(test)]
mod tests {
    use super::*;
    fn v(s: &[&str]) -> Vec<String> { s.iter().map(|s| s.to_string()).collect() }
    fn ask(keys: &[&str], text: &str) -> Suggest { Suggest { keys: v(keys), text: text.into(), history: v(&["cat", "dog"]), reload: false } }
    fn lists() -> Lists {
        let n = |l: &[(&str, i64)]| l.iter().map(|(a, b)| (a.to_string(), *b)).collect();
        Lists { tags: n(&[("猫咪", 2), ("小猫", 8), ("猫", 5)]), folders: n(&[("旅行", 3), ("猫相册", 4)]) }
    }
    fn at(keys: &[&str], text: &str) -> Vec<Section> { suggest(&ask(keys, text), &lists(), "zh-Hans") }
    fn ids(s: &[Section]) -> Vec<&str> { s.iter().map(|s| s.id).collect() }
    fn rows(s: &Section) -> Vec<&str> { s.rows.iter().map(|r| r.id.as_str()).collect() }
    fn then(r: &Row) -> (Vec<&str>, &str) { let t = r.then.as_ref().unwrap(); (t.keys.iter().map(|k| k.as_str()).collect(), &t.text) }

    #[test]
    fn an_empty_field_offers_conditions_and_recent_searches() {
        let s = at(&["k:video"], "");
        assert_eq!(ids(&s), ["conditions", "recent"]);
        assert!(!rows(&s[0]).contains(&"kw-video"), "it is there already");
        assert_eq!(rows(&s[1]), ["recent-cat", "recent-dog", "clearHistory"]);
        assert_eq!(then(&s[0].rows[0]), (vec!["k:video", "f:tags"], ""));
        assert!(s[1].rows[2].then.is_none());
        // a word searched already is not offered again
        assert_eq!(rows(&at(&[], "cat ")[1]), ["recent-dog", "clearHistory"]);
    }

    #[test]
    fn what_is_typed_finds_words_tags_and_folders() {
        let s = at(&["d:旧"], "狗 猫");
        assert_eq!(ids(&s), ["content", "folders"]);
        assert_eq!(rows(&s[0]), ["term", "tag-小猫", "tag-猫", "tag-猫咪"], "the most used first");
        assert_eq!(then(&s[0].rows[1]), (vec!["d:旧"], "狗 小猫 "), "it takes the place of the word being typed");
        assert_eq!(then(&s[1].rows[0]), (vec!["d:猫相册"], "狗 "), "one folder at a time");
        assert_eq!(rows(&at(&[], "猫 猫")[0]), ["term", "tag-小猫", "tag-猫咪"]);
        assert_eq!(rows(&at(&[], "视")[0]), ["kw-video"]);
    }

    #[test]
    fn a_minus_offers_what_to_leave_out() {
        let s = at(&[], "-");
        assert_eq!(ids(&s), ["exclude"]);
        assert!(!rows(&s[0]).contains(&"kw-minus-all"), "全部 means nothing with a minus");
        assert_eq!(then(&s[0].rows[0]).0, ["-f:tags"]);
        let s = at(&[], "-猫");
        assert_eq!(ids(&s), ["content", "folders"]);
        assert_eq!(rows(&s[0]), ["term-minus", "tag-minus-小猫", "tag-minus-猫咪"]);
        assert_eq!(then(&s[0].rows[1]).1, "-小猫 ");
        assert_eq!(then(&s[1].rows[0]).0, ["-d:猫相册"]);
        assert_eq!(ids(&at(&["-d:猫相册"], "-猫")), ["content"]);
    }

    #[test]
    fn a_pending_folder_asks_for_its_name() {
        let s = at(&["k:video", "-p:folder"], "旅");
        assert_eq!((ids(&s), rows(&s[0])), (vec!["pick_excluded_folder"], vec!["folder-旅行"]));
        assert_eq!(then(&s[0].rows[0]), (vec!["k:video", "-d:旅行"], ""));
        assert_eq!(rows(&at(&["p:folder"], "")[0]).len(), 2);
        assert_eq!(at(&["p:folder"], "x")[0].rows[0].kind, "no_match");
        assert_eq!(suggest(&ask(&["p:folder"], ""), &Lists::default(), "")[0].rows[0].kind, "no_folders");
    }
}
