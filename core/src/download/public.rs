//! Public posts, from FxTwitter. Posts of protected accounts come from `protected`.
use super::{fail, FailReason};
use crate::model::{MediaKind, PostMeta};
use crate::net::{client, read_limited};
use anyhow::{anyhow, Context};
use serde_json::Value;

#[derive(Debug, Clone)]
pub struct RemoteMedia { pub kind: MediaKind, pub url: String, pub headers: Vec<(String, String)> }

#[derive(Debug, Clone)]
pub struct RemotePost { pub meta: PostMeta, pub media: Vec<RemoteMedia> }

fn best_mp4(variants: &[Value]) -> Option<String> {
    variants.iter()
        .filter(|v| v["content_type"].as_str().map_or(false, |c| c == "video/mp4") || v["url"].as_str().map_or(false, |u| u.contains(".mp4")))
        .max_by_key(|v| v["bitrate"].as_u64().unwrap_or(0))
        .and_then(|v| v["url"].as_str().map(str::to_string))
}

pub fn parse_fx(v: &Value) -> anyhow::Result<RemotePost> {
    if v["code"].as_i64() != Some(200) {
        // FxTwitter: 401 PRIVATE_TWEET (a protected account), 404 NOT_FOUND (deleted or never there)
        let reason = match v["code"].as_i64() { Some(401) => FailReason::Private, Some(404) => FailReason::Gone, _ => FailReason::Other };
        return Err(fail(reason, format!("FxTwitter: {}", v["message"].as_str().unwrap_or("error"))));
    }
    let t = &v["tweet"];
    let meta = PostMeta {
        id: t["id"].as_str().context("tweet.id")?.to_string(),
        author_name: t["author"]["name"].as_str().map(str::to_string),
        screen_name: t["author"]["screen_name"].as_str().map(str::to_string),
        text: t["text"].as_str().map(str::to_string).filter(|s| !s.is_empty()),
        created_at: t["created_at"].as_str().map(str::to_string),
        url: t["url"].as_str().map(str::to_string),
    };
    let mut media = vec![];
    for m in t["media"]["all"].as_array().into_iter().flatten() {
        match m["type"].as_str() {
            Some("photo") => if let Some(u) = m["url"].as_str() { media.push(RemoteMedia { kind: MediaKind::Photo, url: orig_photo(u), headers: vec![] }) },
            Some("video") | Some("gif") => {
                let u = m["variants"].as_array().and_then(|vs| best_mp4(vs))
                    .or_else(|| m["url"].as_str().filter(|u| u.contains(".mp4")).map(str::to_string));
                if let Some(u) = u { media.push(RemoteMedia { kind: MediaKind::Video, url: u, headers: vec![] }) }
            }
            _ => {}
        }
    }
    Ok(RemotePost { meta, media })
}

fn orig_photo(u: &str) -> String {
    if u.contains("name=") { u.to_string() } else if u.contains('?') { format!("{u}&name=orig") } else { format!("{u}?name=orig") }
}

pub async fn fetch_fx(url: &str) -> anyhow::Result<RemotePost> {
    let api = super::link::to_fx_api(url).ok_or_else(|| anyhow!("not a status link: {url}"))?;
    let resp = client().get(&api).timeout(std::time::Duration::from_secs(30)).send().await?;
    let status = resp.status().as_u16();
    let body = read_limited(resp, 8 << 20).await?;
    // not FxTwitter's JSON (a web page, an empty answer): the HTTP status says what it can
    let v: Value = serde_json::from_slice(&body).map_err(|e| {
        let reason = match status { 401 | 403 => FailReason::Private, 404 => FailReason::Gone, 429 => FailReason::RateLimited, _ => FailReason::Other };
        fail(reason, format!("FxTwitter: HTTP {status}, {e}"))
    })?;
    parse_fx(&v)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn fx_photo_and_video() {
        let v = json!({"code":200,"tweet":{"id":"1","url":"https://x.com/a/status/1","text":"hi","created_at":"x",
            "author":{"name":"A","screen_name":"a"},
            "media":{"all":[{"type":"photo","url":"https://pbs.twimg.com/media/X.jpg?name=orig"},
                {"type":"video","url":"https://video.twimg.com/v/low.mp4","variants":[
                    {"content_type":"application/x-mpegURL","url":"https://video.twimg.com/v/pl.m3u8"},
                    {"content_type":"video/mp4","bitrate":256000,"url":"https://video.twimg.com/v/low.mp4"},
                    {"content_type":"video/mp4","bitrate":2176000,"url":"https://video.twimg.com/v/high.mp4"}]}]}}});
        let p = parse_fx(&v).unwrap();
        assert_eq!(p.meta.screen_name.as_deref(), Some("a"));
        assert_eq!(p.media.len(), 2);
        assert_eq!(p.media[1].url, "https://video.twimg.com/v/high.mp4");
    }
}
