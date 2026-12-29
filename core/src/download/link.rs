//! Links to posts: the forms people paste, the bookmark-export JSON, and what is asked for them.
use serde::Deserialize;

#[derive(Debug, Deserialize)]
pub struct BookmarkEntry {
    pub id: String,
    pub url: Option<String>,
    pub screen_name: Option<String>,
}

pub fn parse_urls(json: &str) -> Result<Vec<String>, serde_json::Error> {
    let entries: Vec<BookmarkEntry> = serde_json::from_str(json)?;
    Ok(entries.into_iter().map(|e| e.url.unwrap_or_else(|| {
        format!("https://x.com/{}/status/{}", e.screen_name.as_deref().unwrap_or("i"), e.id)
    })).collect())
}

/// Rewrites a twitter.com / x.com status link to the FxTwitter API endpoint. Accepts the forms
/// the share sheets and mirrors produce: any case, www./mobile./m. hosts, the fx/vx mirrors,
/// `/user/status/ID`, `/user/statuses/ID`, `/i/web/status/ID` and `/i/status/ID`.
pub fn to_fx_api(url: &str) -> Option<String> {
    let rest = url.trim().split("://").nth(1).unwrap_or(url.trim());
    let rest = rest.split(['?', '#']).next()?;
    let mut parts = rest.split('/').filter(|p| !p.is_empty());
    let host = parts.next()?.to_ascii_lowercase();
    let host = host.strip_prefix("www.").or_else(|| host.strip_prefix("mobile.")).or_else(|| host.strip_prefix("m.")).unwrap_or(&host).to_string();
    let known = ["twitter.com", "x.com", "fxtwitter.com", "fixupx.com", "vxtwitter.com", "fixvx.com"];
    if !known.contains(&host.as_str()) { return None; }
    let segs: Vec<&str> = parts.collect();
    let (user, id) = match segs.as_slice() {
        ["i", "web", "status", id, ..] | ["i", "status", id, ..] => ("i", *id),
        [user, s, id, ..] if s.eq_ignore_ascii_case("status") || s.eq_ignore_ascii_case("statuses") => (*user, *id),
        _ => return None,
    };
    if user.is_empty() || !user.chars().all(|c| c.is_ascii_alphanumeric() || c == '_') { return None; }
    let id: String = id.chars().take_while(|c| c.is_ascii_digit()).collect();
    if id.is_empty() || id.len() > 20 { return None; }
    Some(format!("https://api.fxtwitter.com/{user}/status/{id}"))
}

/// Parses `https://(x|twitter|fxtwitter…).com/<user>/status/<id>` into (user, id).
pub fn parse_status_url(url: &str) -> Option<(String, String)> {
    let api = to_fx_api(url)?;
    let rest = api.strip_prefix("https://api.fxtwitter.com/")?;
    let (user, id) = rest.split_once("/status/")?;
    Some((user.to_string(), id.to_string()))
}

/// `https://x.com/<user>/status/<id>` from any form of a post's link (x.com, twitter.com,
/// mobile., fxtwitter…, /i/web/status/…), as the apps store it; None for anything else.
pub fn canonical_post(url: &str) -> Option<String> {
    let url = url.trim();
    // (the scheme in any case: HTTPS://x.com/… too)
    let scheme_len = ["https://", "http://"].iter().find(|p| url.get(..p.len()).is_some_and(|h| h.eq_ignore_ascii_case(p))).map_or(0, |p| p.len());
    let rest = &url[scheme_len..];
    let (host, path) = rest.split_once('/')?;
    let host = host.to_ascii_lowercase();
    let host = ["www.", "mobile.", "m."].iter().fold(host.as_str(), |h, p| h.strip_prefix(p).unwrap_or(h)).to_string();
    if !["twitter.com", "x.com", "fxtwitter.com", "fixupx.com", "vxtwitter.com", "fixvx.com"].contains(&host.as_str()) { return None; }
    let path = path.split(['?', '#']).next().unwrap_or("");
    let parts: Vec<&str> = path.split('/').filter(|p| !p.is_empty()).collect();
    let (user, raw) = match parts.as_slice() {
        ["i", "web", "status", id, ..] => ("i", *id),
        ["i", "status", id, ..] => ("i", *id),
        [user, s, id, ..] if s.eq_ignore_ascii_case("status") || s.eq_ignore_ascii_case("statuses") => (*user, *id),
        _ => return None,
    };
    if user.is_empty() || !user.chars().all(|c| c.is_ascii_alphanumeric() || c == '_') { return None; }
    let id: String = raw.chars().take_while(|c| c.is_ascii_digit()).collect();
    if id.is_empty() || id.len() > 20 { return None; }
    Some(format!("https://x.com/{user}/status/{id}"))
}

/// The post links in a text (a paste, what a share sheet gave), each once, as `canonical_post`
/// writes them. Other sites, profile pages and addresses inside other words or addresses are not.
pub fn in_text(text: &str) -> Vec<String> {
    const HOSTS: [&str; 6] = ["twitter.com/", "x.com/", "fxtwitter.com/", "fixupx.com/", "vxtwitter.com/", "fixvx.com/"];
    fn after<'a>(s: &'a str, prefixes: &[&str]) -> Option<&'a str> {
        prefixes.iter().find(|p| s.get(..p.len()).is_some_and(|h| h.eq_ignore_ascii_case(p))).map(|p| &s[p.len()..])
    }
    let mut found: Vec<String> = vec![];
    for word in text.split(|c: char| c.is_whitespace() || "<>()".contains(c)) {
        let mut before = None;
        for (i, c) in word.char_indices() {
            let inside = before.replace(c).is_some_and(|b: char| b.is_ascii_alphanumeric() || "_.@/".contains(b));
            if inside { continue; }
            let rest = after(&word[i..], &["https://", "http://"]).unwrap_or(&word[i..]);
            let rest = after(rest, &["www.", "mobile.", "m."]).unwrap_or(rest);
            if after(rest, &HOSTS).is_none_or(str::is_empty) { continue; }
            if let Some(u) = canonical_post(&word[i..]).filter(|u| !found.contains(u)) { found.push(u); }
            break;
        }
    }
    found
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn share_sheet_and_mirror_links_are_understood() {
        for (u, want) in [
            ("https://x.com/a_b/status/123?s=20", "a_b/status/123"), ("https://X.COM/a/status/1", "a/status/1"),
            ("https://x.com/i/web/status/99", "i/status/99"), ("https://twitter.com/i/status/7", "i/status/7"),
            ("https://mobile.twitter.com/a/status/5/photo/1", "a/status/5"), ("https://m.twitter.com/a/statuses/6", "a/status/6"),
            ("https://vxtwitter.com/a/status/8", "a/status/8"), ("x.com/a/status/9", "a/status/9"),
        ] { assert_eq!(to_fx_api(u).as_deref(), Some(format!("https://api.fxtwitter.com/{want}").as_str()), "{u}"); }
        for bad in ["https://example.com/a/status/1", "https://x.com/a/likes", "https://x.com/a/status/", "https://x.com/../status/1"] {
            assert_eq!(to_fx_api(bad), None, "{bad}");
        }
    }
    #[test]
    fn sample_file_parses() {
        let j = r#"[{"id":"3104827561938472056","url":"https://twitter.com/UserAlpha102/status/3104827561938472056","screen_name":"UserAlpha102","media":[]}]"#;
        assert_eq!(parse_urls(j).unwrap()[0], "https://twitter.com/UserAlpha102/status/3104827561938472056");
    }
    #[test]
    fn fx_rewrite() {
        assert_eq!(to_fx_api("https://x.com/a/status/123?s=20").unwrap(), "https://api.fxtwitter.com/a/status/123");
        assert!(to_fx_api("https://example.com/a/status/1").is_none());
    }

    #[test]
    fn post_links_in_any_form_become_one() {
        for u in ["https://x.com/a_b/status/123", "https://twitter.com/a_b/status/123?s=20", "http://mobile.twitter.com/a_b/statuses/123/photo/1",
                  "https://fxtwitter.com/a_b/status/123#m", "x.com/a_b/status/123"] {
            assert_eq!(canonical_post(u).as_deref(), Some("https://x.com/a_b/status/123"), "{u}");
        }
        assert_eq!(canonical_post("https://x.com/i/web/status/9").as_deref(), Some("https://x.com/i/status/9"));
        for u in ["https://x.com/home", "https://evil.com/a/status/1", "https://x.com/a b/status/1", "https://x.com/a/status/x"] {
            assert_eq!(canonical_post(u), None, "{u}");
        }
    }

    #[test]
    fn links_are_found_in_a_text() {
        let t = "看这个：https://twitter.com/a/status/1?s=20，(x.com/b/status/2) HTTPS://WWW.X.COM/c/statuses/3/photo/1\nhttps://x.com/a/status/1 \"https://m.twitter.com/i/web/status/4\"";
        assert_eq!(in_text(t), ["https://x.com/a/status/1", "https://x.com/b/status/2", "https://x.com/c/status/3", "https://x.com/i/status/4"]);
        for none in ["", "https://x.com/home", "https://evil.org/x.com/a/status/1", "me@x.com/a/status/1", "https://user@x.com/a/status/1", "https://x.com:80/a/status/1", "netflix.com/a/status/1", "ftp://x.com/a/status/1"] {
            assert_eq!(in_text(none), Vec::<String>::new(), "{none}");
        }
    }
}
