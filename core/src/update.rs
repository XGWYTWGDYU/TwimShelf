//! 检查更新 (GitHub builds only): the newest published release of this front end in the build's
//! repository, and its installer for this platform. Each front end has its own version and its own
//! releases, tagged `<product>-v<version>` (`apple-v2.3.0`, `windows-v2.2.1`); a release tagged
//! `v<version>` is from before that, when one release carried every front end. The front ends decide what "install" means there (iOS: the
//! release page; elsewhere the downloaded installer is opened). Only GitHub's public API is
//! contacted, without credentials, and only by a build that names its repository.
use crate::runtime::runtime;
use crate::net::client;
use anyhow::bail;
use futures_util::StreamExt;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use tokio::io::AsyncWriteExt;

/// What the front end looks for.
#[derive(Debug, Clone, Deserialize)]
pub struct UpdateQuery {
    /// `owner/name`, baked into GitHub builds only.
    pub repo: String,
    /// This build's version (`1.2.3`).
    pub current: String,
    /// Whose releases: `apple`, `flutter`, `windows`, `desktop`, `server` (the tag's prefix).
    #[serde(default)] pub product: String,
    /// Installer endings in order of preference (`.dmg`, `.apk`, `.msix`, `.exe`, `.AppImage`);
    /// empty: no installer (iOS opens the release page).
    #[serde(default)] pub suffixes: Vec<String>,
    /// The Flutter builds' installers carry "flutter" in their names; the native ones do not.
    #[serde(default)] pub flutter: bool,
    /// `x64` or `arm64`; an installer naming the other one is skipped.
    #[serde(default)] pub arch: Option<String>,
    #[serde(flatten)] pub ask: Ask,
}

/// Who asks for a check, and what this device remembers of earlier ones (each app keeps the two
/// values in its own settings). One rule for the apps and the browser extension they manage: a
/// check nobody asked for runs at most once a day and does not offer a version that was skipped.
#[derive(Debug, Clone, Default, Deserialize)]
pub struct Ask {
    /// 检查更新 was pressed: always looks, and also offers a skipped version.
    #[serde(default)] pub manual: bool,
    /// When the last check went through (Unix ms); 0: never.
    #[serde(default)] pub last_check: i64,
    /// The version 跳过此版本 was chosen for.
    #[serde(default)] pub skipped: Option<String>,
}

const CHECK_EVERY_MS: i64 = 86_400_000;

impl Ask {
    /// Whether to look now.
    pub fn due(&self, now_ms: i64) -> bool { self.manual || now_ms.saturating_sub(self.last_check) >= CHECK_EVERY_MS }
    /// Whether a newer `version` is shown.
    pub fn offers(&self, version: &str) -> bool { self.manual || self.skipped.as_deref() != Some(version) }
}

/// What a check gave: `checked` says it really looked (the app then remembers when).
#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct Checked { pub checked: bool, pub info: Option<UpdateInfo> }

#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct UpdateInfo {
    pub version: String,
    pub page_url: String,
    /// What the release says, as plain text (`plain_notes`).
    pub notes: String,
    pub asset_name: Option<String>,
    pub asset_url: Option<String>,
    pub asset_size: u64,
    /// `sha256:<hex>` as GitHub reports it, checked after the download.
    pub asset_digest: Option<String>,
}

#[derive(Deserialize)]
pub(crate) struct Release { pub tag_name: String, pub html_url: String, #[serde(default)] pub body: Option<String>, #[serde(default)] pub draft: bool, #[serde(default)] pub prerelease: bool, #[serde(default)] pub assets: Vec<Asset> }
#[derive(Deserialize)]
pub(crate) struct Asset { pub name: String, pub browser_download_url: String, #[serde(default)] pub size: u64, #[serde(default)] pub digest: Option<String> }

/// The version a release's tag gives `product`: `apple-v2.3.0` → `2.3.0` for `apple`; a tag from
/// before the front ends had their own versions (`v2.2.0`) carried all of them. None: another
/// front end's release.
pub(crate) fn tag_version<'a>(tag: &'a str, product: &str) -> Option<&'a str> {
    let legacy = |t: &'a str| t.strip_prefix(['v', 'V']).filter(|r| r.starts_with(|c: char| c.is_ascii_digit()));
    if product.is_empty() { return legacy(tag) }
    tag.strip_prefix(product).and_then(|r| r.strip_prefix('-')).and_then(legacy).or_else(|| legacy(tag))
}

/// The repository's published releases (not drafts or test versions), newest first: one page,
/// which reaches back far enough for every front end.
pub(crate) fn releases(repo: &str) -> anyhow::Result<Vec<Release>> {
    if !valid_repo(repo) { bail!(tr!("update.badRepo")) }
    let url = format!("https://api.github.com/repos/{repo}/releases?per_page=100");
    let list: Vec<Release> = runtime().block_on(async {
        let resp = client().get(&url).header("Accept", "application/vnd.github+json").header("X-GitHub-Api-Version", "2022-11-28")
            .timeout(std::time::Duration::from_secs(20)).send().await?;
        if !resp.status().is_success() { bail!(tr!("update.http", code = resp.status().as_u16())) }
        Ok::<_, anyhow::Error>(resp.json().await?)
    })?;
    Ok(list.into_iter().filter(|r| !r.draft && !r.prerelease).collect())
}

/// `product`'s newest release in `list`, with its version.
fn newest<'a>(list: &'a [Release], product: &str) -> Option<(&'a Release, &'a str)> {
    let mut best: Option<(&Release, &str)> = None;
    for r in list {
        let Some(v) = tag_version(&r.tag_name, product) else { continue };
        if best.map_or(true, |(_, b)| newer(v, b)) { best = Some((r, v)) }
    }
    best
}

/// `v1.10.0` > `1.9.2`: numeric parts compared in order, missing ones are 0, build data after `+`
/// ignored. A test version (`1.2.0-beta`) comes before its final release, never after it.
pub fn newer(candidate: &str, current: &str) -> bool {
    fn pre(v: &str) -> bool { v.split('+').next().unwrap_or("").contains('-') }
    fn parts(v: &str) -> Vec<u64> {
        v.trim().trim_start_matches(['v', 'V']).split(['-', '+']).next().unwrap_or("")
            .split('.').map(|p| p.parse().unwrap_or(0)).collect()
    }
    let (a, b) = (parts(candidate), parts(current));
    for i in 0..a.len().max(b.len()) {
        let (x, y) = (a.get(i).copied().unwrap_or(0), b.get(i).copied().unwrap_or(0));
        if x != y { return x > y }
    }
    pre(current) && !pre(candidate)
}

pub(crate) fn valid_repo(r: &str) -> bool {
    let mut it = r.split('/');
    let ok = |s: Option<&str>| s.map_or(false, |s| !s.is_empty() && s.len() <= 100 && s.chars().all(|c| c.is_ascii_alphanumeric() || "-_.".contains(c)) && s != "." && s != "..");
    ok(it.next()) && ok(it.next()) && it.next().is_none()
}

fn pick<'a>(q: &UpdateQuery, assets: &'a [Asset]) -> Option<&'a Asset> {
    let other_arch: &[&str] = match q.arch.as_deref() { Some("arm64") => &["x64", "x86_64", "amd64"], Some("x64") => &["arm64", "aarch64"], _ => &[] };
    for suffix in &q.suffixes {
        let found = assets.iter().find(|a| {
            let n = a.name.to_lowercase();
            n.ends_with(&suffix.to_lowercase()) && n.contains("flutter") == q.flutter && !other_arch.iter().any(|o| n.contains(o))
        });
        if found.is_some() { return found }
    }
    None
}

/// A check by the rule of `Ask`: `info` is the newer release to offer, None when this build is
/// current, the version was skipped, or it was not time to look yet.
pub fn check(q: &UpdateQuery) -> anyhow::Result<Checked> {
    if !q.ask.due(crate::store::now_ms() as i64) { return Ok(Checked { checked: false, info: None }) }
    let info = latest(q)?.filter(|i| q.ask.offers(&i.version));
    Ok(Checked { checked: true, info })
}

/// A release's text (Markdown, as written on GitHub) as the dialogs show it: plain text. Heading
/// marks, emphasis and link addresses go; list items get a bullet.
pub fn plain_notes(markdown: &str) -> String {
    let mut text = markdown.replace("\r\n", "\n");
    while let Some(a) = text.find("<!--") {
        let b = text[a..].find("-->").map_or(text.len(), |b| a + b + 3);
        text.replace_range(a..b, "");
    }
    let mut out: Vec<String> = vec![];
    for line in text.lines() {
        let body = line.trim_start();
        let indent = &line[..line.len() - body.len()];
        let hashes = body.chars().take_while(|c| *c == '#').count();
        let line = if (1..=6).contains(&hashes) && body[hashes..].starts_with(' ') { body[hashes..].trim().to_string() }
            else if let Some(item) = ["- ", "* ", "+ "].iter().find_map(|m| body.strip_prefix(m)) { format!("{indent}• {}", item.trim_start()) }
            else { line.trim_end().to_string() };
        let line = plain_links(&line.replace("**", "").replace('`', ""));
        // one empty line at most between two paragraphs
        if line.trim().is_empty() && out.last().is_none_or(|l| l.is_empty()) { continue }
        out.push(if line.trim().is_empty() { String::new() } else { line });
    }
    out.join("\n").trim_end().to_string()
}

/// `[text](https://…)` → `text`.
fn plain_links(s: &str) -> String {
    let mut out = String::new();
    let mut rest = s;
    while let Some(a) = rest.find('[') {
        let link = rest[a..].find("](").and_then(|m| rest[a + m..].find(')').map(|e| (a + m, a + m + e)));
        match link {
            Some((m, e)) if !rest[a + 1..m].contains('[') => { out += &rest[..a]; out += &rest[a + 1..m]; rest = &rest[e + 1..]; }
            _ => { out += &rest[..a + 1]; rest = &rest[a + 1..]; }
        }
    }
    out + rest
}

/// This front end's newest release when it is newer than this build; None when this build is current.
fn latest(q: &UpdateQuery) -> anyhow::Result<Option<UpdateInfo>> {
    let list = releases(&q.repo)?;
    let Some((r, version)) = newest(&list, &q.product) else { return Ok(None) };
    if !newer(version, &q.current) { return Ok(None) }
    let asset = pick(q, &r.assets);
    Ok(Some(UpdateInfo {
        version: version.to_string(),
        page_url: r.html_url.clone(),
        notes: plain_notes(r.body.as_deref().unwrap_or_default()),
        asset_name: asset.map(|a| a.name.clone()),
        asset_url: asset.map(|a| a.browser_download_url.clone()),
        asset_size: asset.map_or(0, |a| a.size),
        asset_digest: asset.and_then(|a| a.digest.clone()),
    }))
}

/// The installer being downloaded, for a progress line: bytes so far and in all (0: not told).
#[derive(Debug, Clone, Default, Serialize)]
pub struct Progress { pub running: bool, pub done: u64, pub total: u64 }

static PROGRESS: Mutex<Progress> = Mutex::new(Progress { running: false, done: 0, total: 0 });
pub fn progress() -> Progress { PROGRESS.lock().unwrap_or_else(|e| e.into_inner()).clone() }
fn set_progress(running: bool, done: u64, total: u64) { *PROGRESS.lock().unwrap_or_else(|e| e.into_inner()) = Progress { running, done, total }; }

/// Is `name`, in the folder updates are downloaded to, one of ours: an unfinished download, or an
/// installer of this app (`like`: only of that kind, `.exe`)?
fn leftover(name: &str, like: Option<&str>) -> bool {
    let n = name.to_ascii_lowercase();
    (n.starts_with(".update-") && n.ends_with(".partial"))
        || (n.starts_with("twimshelf") && [".exe", ".apk", ".dmg", ".appimage"].iter().any(|e| n.ends_with(e) && like.is_none_or(|l| l.eq_ignore_ascii_case(e))))
}

/// Removes what earlier updates left in `dir`: downloads cut off when the app was closed, and
/// installers that have done their work. `older_than`: files touched since stay (an installer
/// that has just been started may still be running). A file in use stays for the next time.
pub fn tidy(dir: &Path, older_than: std::time::Duration) { sweep(dir, older_than, None) }

fn sweep(dir: &Path, older_than: std::time::Duration, like: Option<&str>) {
    let Ok(rd) = std::fs::read_dir(dir) else { return };
    for e in rd.flatten() {
        let old = older_than.is_zero() || e.metadata().ok().filter(|m| m.is_file()).and_then(|m| m.modified().ok()).and_then(|t| t.elapsed().ok()).is_some_and(|a| a >= older_than);
        if old && e.file_type().is_ok_and(|t| t.is_file()) && leftover(&e.file_name().to_string_lossy(), like) { let _ = std::fs::remove_file(e.path()); }
    }
}

/// Whether `file` is the release's installer, complete: its size and SHA-256.
fn is_whole(file: &Path, size: u64, digest: &str) -> bool {
    let Ok(mut f) = std::fs::File::open(file) else { return false };
    if size > 0 && f.metadata().map_or(true, |m| m.len() != size) { return false; }
    let mut hash = Sha256::new();
    std::io::copy(&mut f, &mut hash).is_ok() && hex::encode(hash.finalize()).eq_ignore_ascii_case(digest)
}

/// Downloads the release's installer into `dir`, checks its size and digest, and returns the
/// file. Only GitHub's own download hosts are accepted. One at a time. The same installer already
/// there, whole by its digest, is used again; anything else an earlier download left goes first.
pub fn download(info: &UpdateInfo, dir: &Path) -> anyhow::Result<PathBuf> {
    let (Some(url), Some(name)) = (info.asset_url.as_deref(), info.asset_name.as_deref()) else { bail!(tr!("update.noInstaller")) };
    let u = reqwest::Url::parse(url).map_err(|_| anyhow::anyhow!(tr!("update.badUrl")))?;
    if u.scheme() != "https" || u.host_str() != Some("github.com") { bail!(tr!("update.badUrl")) }
    if !crate::rules::portable_basename(name) { bail!(tr!("update.badUrl")) }
    const MAX_INSTALLER_BYTES: u64 = 16 << 30;
    anyhow::ensure!(info.asset_size <= MAX_INSTALLER_BYTES, tr!("update.sizeMismatch"));
    let limit = if info.asset_size > 0 { info.asset_size } else { MAX_INSTALLER_BYTES };
    let digest = info.asset_digest.as_deref().map(|value| {
        value.strip_prefix("sha256:").filter(|digest| digest.len() == 64 && digest.bytes().all(|b| b.is_ascii_hexdigit()))
            .ok_or_else(|| anyhow::anyhow!(tr!("update.digestMismatch")))
    }).transpose()?;
    static ONE: Mutex<()> = Mutex::new(());
    let _one = ONE.lock().unwrap_or_else(|e| e.into_inner());
    std::fs::create_dir_all(dir)?;
    let out = dir.join(name);
    if digest.is_some_and(|want| is_whole(&out, info.asset_size, want)) { return Ok(out); }
    sweep(dir, std::time::Duration::ZERO, Path::new(name).extension().and_then(|e| e.to_str()).map(|e| format!(".{e}")).as_deref());
    set_progress(true, 0, info.asset_size);
    struct Ended;
    impl Drop for Ended { fn drop(&mut self) { set_progress(false, 0, 0) } }
    let _ended = Ended;
    let part = dir.join(format!(".update-{:016x}.partial", rand::random::<u64>()));
    runtime().block_on(async {
        let resp = client().get(url).send().await?;
        if !resp.status().is_success() { bail!(tr!("update.http", code = resp.status().as_u16())) }
        anyhow::ensure!(resp.content_length().is_none_or(|n| n <= limit), tr!("update.sizeMismatch"));
        let total = if info.asset_size > 0 { info.asset_size } else { resp.content_length().unwrap_or(0) };
        let mut file = tokio::fs::File::create_new(&part).await?;
        let _cleanup = crate::library::TempFile(part.clone());
        let mut hash = Sha256::new();
        let mut n = 0u64;
        let mut body = resp.bytes_stream();
        while let Some(chunk) = body.next().await {
            let chunk = chunk?;
            n += chunk.len() as u64;
            anyhow::ensure!(n <= limit, tr!("update.sizeMismatch"));
            hash.update(&chunk);
            file.write_all(&chunk).await?;
            set_progress(true, n, total);
        }
        if info.asset_size > 0 && n != info.asset_size { bail!(tr!("update.sizeMismatch")) }
        if digest.is_some_and(|want| !hex::encode(hash.finalize()).eq_ignore_ascii_case(want)) {
            bail!(tr!("update.digestMismatch"));
        }
        file.sync_all().await?;
        drop(file);
        tokio::fs::rename(&part, &out).await?;
        Ok::<_, anyhow::Error>(())
    })?;
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn unsafe_installer_metadata_is_rejected_before_staging() {
        let dir = std::env::temp_dir().join(format!("tl-update-metadata-{:016x}", rand::random::<u64>()));
        let mut info = UpdateInfo {
            version: "1".into(), page_url: String::new(), notes: String::new(),
            asset_name: Some("".into()), asset_url: Some("https://github.com/".into()),
            asset_size: 1, asset_digest: None,
        };
        assert_eq!(download(&info, &dir).unwrap_err().to_string(), tr!("update.badUrl").to_string());
        info.asset_name = Some("TwimShelf.AppImage".into());
        info.asset_digest = Some("sha512:invalid".into());
        assert_eq!(download(&info, &dir).unwrap_err().to_string(), tr!("update.digestMismatch").to_string());
        info.asset_digest = None;
        info.asset_size = u64::MAX;
        assert_eq!(download(&info, &dir).unwrap_err().to_string(), tr!("update.sizeMismatch").to_string());
        assert!(!dir.exists());
    }

    #[test] fn an_installer_already_there_is_used_again_only_when_whole() {
        let dir = std::env::temp_dir().join(format!("tl-update-again-{:016x}", rand::random::<u64>()));
        std::fs::create_dir_all(&dir).unwrap();
        let info = UpdateInfo {
            version: "1".into(), page_url: String::new(), notes: String::new(),
            asset_name: Some("TwimShelf-1.apk".into()), asset_url: Some("https://github.com/a/b.apk".into()),
            asset_size: 3, asset_digest: Some(format!("sha256:{}", hex::encode(Sha256::digest(b"abc")))),
        };
        let file = dir.join("TwimShelf-1.apk");
        std::fs::write(&file, b"abc").unwrap();
        assert_eq!(download(&info, &dir).unwrap(), file);
        let want = hex::encode(Sha256::digest(b"abc"));
        std::fs::write(&file, b"abd").unwrap();
        assert!(!is_whole(&file, 3, &want));
        std::fs::write(&file, b"ab").unwrap();
        assert!(!is_whole(&file, 3, &want));
        assert!(!is_whole(&dir.join("other"), 3, &want));
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test] fn a_check_nobody_asked_for_runs_once_a_day_and_respects_a_skip() {
        let ask = |manual, last_check, skipped: Option<&str>| Ask { manual, last_check, skipped: skipped.map(Into::into) };
        let day = CHECK_EVERY_MS;
        assert!(ask(false, 0, None).due(day * 20_000));
        assert!(!ask(false, 1000, None).due(1000 + day - 1));
        assert!(ask(false, 1000, None).due(1000 + day));
        assert!(ask(true, 1000, None).due(1001));
        assert!(!ask(false, 0, Some("2.0")).offers("2.0"));
        assert!(ask(false, 0, Some("2.0")).offers("2.1"));
        assert!(ask(true, 0, Some("2.0")).offers("2.0"));
        // the query carries it beside its own fields
        let q: UpdateQuery = serde_json::from_str(r#"{"repo":"o/r","current":"1","manual":false,"last_check":5,"skipped":"2"}"#).unwrap();
        assert_eq!((q.ask.manual, q.ask.last_check, q.ask.skipped.as_deref()), (false, 5, Some("2")));
        // not due: it says so and asks nobody
        let q = UpdateQuery { ask: ask(false, crate::store::now_ms() as i64, None), ..q };
        assert_eq!(check(&q).unwrap(), Checked { checked: false, info: None });
    }

    #[test] fn notes_are_plain_text() {
        assert_eq!(plain_notes("## 新功能\r\n\r\n\r\n- **播放器**：最高 3x\r\n  * `a` [说明](https://github.com/x)\r\n<!-- 内部 -->\r\n#不是标题 [x] 1 * 2\n\n"),
            "新功能\n\n• 播放器：最高 3x\n  • a 说明\n\n#不是标题 [x] 1 * 2");
        assert_eq!(plain_notes(""), "");
        assert_eq!(plain_notes("a <!-- never closed"), "a");
    }

    #[test] fn leftovers_of_earlier_updates_go() {
        let d = std::env::temp_dir().join(format!("tl-update-tidy-{:016x}", rand::random::<u64>()));
        std::fs::create_dir_all(d.join("TwimShelf-folder.exe")).unwrap();
        let all = [".update-0123456789abcdef.partial", "TwimShelf-2.2.0-windows-x64-Setup.exe", "TwimShelf-1.apk", "notes.exe", "TwimShelf-backup.zip"];
        for n in all { std::fs::write(d.join(n), b"x").unwrap(); }
        let left = || { let mut v: Vec<String> = std::fs::read_dir(&d).unwrap().map(|e| e.unwrap().file_name().into_string().unwrap()).collect(); v.sort(); v };
        tidy(&d, std::time::Duration::from_secs(3600));
        assert_eq!(left().len(), 6, "just written: an installer may be running");
        sweep(&d, std::time::Duration::ZERO, Some(".exe"));
        assert_eq!(left(), ["TwimShelf-1.apk", "TwimShelf-backup.zip", "TwimShelf-folder.exe", "notes.exe"]);
        tidy(&d, std::time::Duration::ZERO);
        assert_eq!(left(), ["TwimShelf-backup.zip", "TwimShelf-folder.exe", "notes.exe"]);
        std::fs::remove_dir_all(&d).unwrap();
    }

    #[test] fn versions() {
        assert!(newer("v1.10.0", "1.9.2"));
        assert!(newer("1.0.1", "1.0"));
        assert!(!newer("v1.0.0", "1.0"));
        assert!(!newer("1.0.0-beta", "1.0.0"));
        assert!(newer("1.0.0", "1.0.0-beta"), "the final release replaces its test version");
        assert!(!newer("1.0.0+2", "1.0.0"));
        assert!(!newer("1.0.0-rc.2", "1.0.0-rc.1"));
        assert!(!newer("0.9", "1.0"));
    }
    #[test] fn tags() {
        assert_eq!(tag_version("apple-v2.3.0", "apple"), Some("2.3.0"));
        assert_eq!(tag_version("windows-v2.3.0", "apple"), None);
        assert_eq!(tag_version("v2.2.0", "apple"), Some("2.2.0"), "a release from before carried every front end");
        assert_eq!(tag_version("apple-vx", "apple"), None);
        assert_eq!(tag_version("v2.2.0", ""), Some("2.2.0"));
        let r = |tag: &str| Release { tag_name: tag.into(), html_url: String::new(), body: None, draft: false, prerelease: false, assets: vec![] };
        let list = [r("windows-v3.0.0"), r("apple-v2.10.0"), r("apple-v2.9.0"), r("v2.2.0")];
        assert_eq!(newest(&list, "apple").map(|x| x.1), Some("2.10.0"));
        assert_eq!(newest(&list, "flutter").map(|x| x.1), Some("2.2.0"));
        assert_eq!(newest(&list, "windows").map(|x| x.1), Some("3.0.0"));
    }
    #[test] fn repos() {
        assert!(valid_repo("owner/TwimShelf"));
        for bad in ["owner", "a/b/c", "../x", "a/..", "a b/c", ""] { assert!(!valid_repo(bad), "{bad}") }
    }
    #[test] fn assets() {
        let a = |n: &str| Asset { name: n.into(), browser_download_url: String::new(), size: 0, digest: None };
        let list = [a("App-1.2-macos.dmg"), a("App-Flutter-1.2-macos.dmg"), a("App-Flutter-1.2-windows-arm64.msix"), a("App-Flutter-1.2-windows-x64.msix"), a("App-Flutter-1.2-android.apk")];
        let q = |s: &[&str], flutter: bool, arch: Option<&str>| UpdateQuery { repo: "o/r".into(), current: "1".into(), product: String::new(), suffixes: s.iter().map(|x| x.to_string()).collect(), flutter, arch: arch.map(Into::into), ask: Ask::default() };
        assert_eq!(pick(&q(&[".dmg"], false, None), &list).unwrap().name, "App-1.2-macos.dmg");
        assert_eq!(pick(&q(&[".dmg"], true, None), &list).unwrap().name, "App-Flutter-1.2-macos.dmg");
        assert_eq!(pick(&q(&[".msix", ".exe"], true, Some("x64")), &list).unwrap().name, "App-Flutter-1.2-windows-x64.msix");
        assert!(pick(&q(&[".AppImage"], true, Some("x64")), &list).is_none());
    }
}
