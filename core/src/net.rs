//! The HTTP clients every module asks the network with, and their limits.
use anyhow::bail;
use std::sync::OnceLock;

fn client_builder() -> reqwest::ClientBuilder {
    reqwest::Client::builder()
        .user_agent("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15")
        .connect_timeout(std::time::Duration::from_secs(15))
        .read_timeout(std::time::Duration::from_secs(60))
        .https_only(true)
}

pub fn client() -> reqwest::Client {
    static C: OnceLock<reqwest::Client> = OnceLock::new();
    C.get_or_init(|| client_builder().build().expect("http client")).clone()
}

pub(crate) fn media_client() -> &'static reqwest::Client {
    static C: OnceLock<reqwest::Client> = OnceLock::new();
    C.get_or_init(|| client_builder()
        .redirect(reqwest::redirect::Policy::custom(|attempt| {
            if attempt.previous().len() >= 10 || !crate::rules::media_url_ok(attempt.url().as_str()) {
                attempt.error("invalid media redirect")
            } else {
                attempt.follow()
            }
        }))
        .build().expect("media http client"))
}

/// Reads a response body up to `max` bytes (an answer larger than that is refused, not buffered).
pub async fn read_limited(resp: reqwest::Response, max: usize) -> anyhow::Result<Vec<u8>> {
    use futures_util::StreamExt;
    if resp.content_length().map_or(false, |n| n as usize > max) { bail!(tr!("net.tooLarge")); }
    let mut out = Vec::new();
    let mut s = resp.bytes_stream();
    while let Some(c) = s.next().await {
        let c = c?;
        if out.len() + c.len() > max { bail!(tr!("net.tooLarge")); }
        out.extend_from_slice(&c);
    }
    Ok(out)
}
