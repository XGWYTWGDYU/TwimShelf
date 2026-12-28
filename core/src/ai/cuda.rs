//! CUDA for NVIDIA cards: a pack downloaded when the person asks for it, not a part of the apps
//! (llama.cpp's CUDA backend, NVIDIA's runtime and cuBLAS: some 900 MB). Without it an NVIDIA card
//! runs models through Vulkan, slower.
//!
//! The pack is built with the engine and fits only it: its name (`core/engines/llama/cuda-pack.txt`)
//! carries llama.cpp's version, and a pack of another name is never loaded. It is published once
//! per name, in a release `cuda-<name>`: per platform a ZIP and a small JSON file with its size and
//! SHA-256. Here it lies in `<models>/.cuda/<name>`, so an update of the app (a new container
//! included) leaves it alone, and its space counts with the models'.
//!
//! The Windows app's versions up to 2.3.0 carried the same files beside the program. Their updates
//! keep them there (the installer), and they are used as before.
use super::engine::{self, Device};
use super::models;
use crate::runtime::runtime;
use anyhow::{bail, Context};
use serde::{Deserialize, Serialize};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, OnceLock};

/// The pack this engine takes.
pub fn pack() -> &'static str { include_str!("../../engines/llama/cuda-pack.txt").trim() }

#[cfg(target_os = "windows")]
const BACKEND: &str = "ggml-cuda.dll";
#[cfg(not(target_os = "windows"))]
const BACKEND: &str = "libggml-cuda.so";
/// What the backend needs, in the order it is loaded in.
#[cfg(target_os = "windows")]
const NEEDS: [&str; 3] = ["cudart64_12.dll", "cublasLt64_12.dll", "cublas64_12.dll"];
#[cfg(not(target_os = "windows"))]
const NEEDS: [&str; 3] = ["libcudart.so.12", "libcublasLt.so.12", "libcublas.so.12"];

/// The platform's pack, where there is one.
const PLATFORM: Option<&str> = if cfg!(all(target_os = "windows", target_arch = "x86_64")) { Some("windows-x64") }
    else if cfg!(all(target_os = "linux", target_arch = "x86_64")) { Some("linux-x64") }
    else if cfg!(all(target_os = "linux", target_arch = "aarch64")) { Some("linux-arm64") }
    else { None };

const DEFAULT_REPO: &str = "XGWYTWGDYU/TwimShelf";
/// Most a pack may take, as a ZIP and unpacked.
const MAX_BYTES: u64 = 4 << 30;
/// In the folder of the packs: remove everything at the next start (the files are in use now).
const REMOVE: &str = "remove";
/// In a pack while it is being loaded: found at a start, the load ended the app, and it is not
/// tried again.
const LOADING: &str = ".loading";

/// The card's name is what the download's progress shows (`ModelDownloadStatus.repo`).
pub const LABEL: &str = "NVIDIA CUDA";

static HOME: Mutex<Option<PathBuf>> = Mutex::new(None);
/// The pack was tried in this process (loaded or not).
static TRIED: AtomicBool = AtomicBool::new(false);

fn home(models_dir: &Path) -> PathBuf { models_dir.join(".cuda") }
fn folder(models_dir: &Path) -> PathBuf { home(models_dir).join(pack()) }
fn complete(dir: &Path) -> bool { dir.join(BACKEND).is_file() && NEEDS.iter().all(|n| dir.join(n).is_file()) }

/// CUDA's files beside the engine (what the Windows app came with).
pub fn bundled() -> Vec<PathBuf> {
    let Some(dir) = engine::folder() else { return vec![] };
    if !dir.join(BACKEND).is_file() { return vec![]; }
    NEEDS.iter().chain([&BACKEND]).map(|n| dir.join(n)).filter(|p| p.is_file()).collect()
}

/// The models folder came into use: finishes a removal, and clears packs of other engines and
/// what interrupted unpacking left. Not while CUDA is loaded or being fetched.
pub(super) fn tidy(models_dir: &Path) {
    *HOME.lock().unwrap_or_else(|e| e.into_inner()) = Some(models_dir.to_path_buf());
    if PLATFORM.is_none() || TRIED.load(Ordering::SeqCst) { return; }
    tidy_folder(&home(models_dir), &bundled());
}

fn tidy_folder(home: &Path, bundled: &[PathBuf]) {
    if home.join(REMOVE).is_file() {
        for f in bundled { let _ = fs::remove_file(f); }
        let _ = fs::remove_dir_all(home);
        let _ = fs::remove_file(home.join(REMOVE)); // tried once: a file that cannot go leaves CUDA as it was
        return;
    }
    for e in fs::read_dir(home).into_iter().flatten().flatten() {
        let name = e.file_name().to_string_lossy().into_owned();
        // (the ZIP of a download that was stopped goes on from there)
        if name == pack() || name.starts_with(&format!("{}-", archive_stem())) { continue; }
        let _ = if e.path().is_dir() { fs::remove_dir_all(e.path()) } else { fs::remove_file(e.path()) };
    }
}

fn archive_stem() -> String { format!("TwimShelf-cuda-{}", pack()) }

/// The pack's backend and what to load before it, once per process; None when there is no pack.
pub(super) fn to_load() -> Option<(Vec<PathBuf>, PathBuf)> {
    PLATFORM?;
    let models_dir = HOME.lock().unwrap_or_else(|e| e.into_inner()).clone()?;
    let dir = folder(&models_dir);
    if !complete(&dir) || dir.join(LOADING).exists() || !bundled().is_empty() { return None; }
    if TRIED.swap(true, Ordering::SeqCst) { return None; }
    Some((NEEDS.iter().map(|n| dir.join(n)).collect(), dir.join(BACKEND)))
}

/// Runs `f`, which loads the backend at `backend`, so that a load that ends the app is not tried
/// again at every start.
pub(super) fn guarded(backend: &Path, f: impl FnOnce() -> bool) -> bool {
    let mark = backend.with_file_name(LOADING);
    let _ = fs::write(&mark, "");
    let ok = f();
    let _ = fs::remove_file(&mark);
    ok
}

/// An NVIDIA card as its driver describes it.
#[derive(Debug, Clone, PartialEq)]
struct Card { name: String, driver: i32, compute: (i32, i32) }

impl Card {
    /// CUDA 12's libraries run with any driver of CUDA 12 on (525 and later).
    fn driver_ok(&self) -> bool { self.driver >= 12000 }
    /// What the backend is built for (CMakeLists.txt): Turing (RTX 20) and later.
    fn fits(&self) -> bool { self.compute >= (7, 5) }
}

/// The best NVIDIA card, asked of the driver itself: in a container Vulkan may not show it.
fn card() -> Option<&'static Card> {
    static CARD: OnceLock<Option<Card>> = OnceLock::new();
    CARD.get_or_init(|| if PLATFORM.is_some() { unsafe { ask_driver() } } else { None }).as_ref()
}

unsafe fn ask_driver() -> Option<Card> {
    use std::ffi::{c_char, c_int, CStr};
    let lib = engine::sys::open(Path::new(if cfg!(windows) { "nvcuda.dll" } else { "libcuda.so.1" }));
    if lib.is_null() { return None; }
    macro_rules! sym { ($n:literal, $t:ty) => {{
        let p = engine::sys::symbol(lib, $n);
        if p.is_null() { return None }
        std::mem::transmute::<*mut std::ffi::c_void, $t>(p)
    }} }
    let init = sym!(c"cuInit", unsafe extern "system" fn(u32) -> c_int);
    let version = sym!(c"cuDriverGetVersion", unsafe extern "system" fn(*mut c_int) -> c_int);
    let count = sym!(c"cuDeviceGetCount", unsafe extern "system" fn(*mut c_int) -> c_int);
    let get = sym!(c"cuDeviceGet", unsafe extern "system" fn(*mut c_int, c_int) -> c_int);
    let name = sym!(c"cuDeviceGetName", unsafe extern "system" fn(*mut c_char, c_int, c_int) -> c_int);
    let attribute = sym!(c"cuDeviceGetAttribute", unsafe extern "system" fn(*mut c_int, c_int, c_int) -> c_int);
    let (mut driver, mut n) = (0, 0);
    if init(0) != 0 || version(&mut driver) != 0 || count(&mut n) != 0 { return None; }
    (0..n).filter_map(|i| {
        let (mut d, mut major, mut minor) = (0, 0, 0);
        let mut text = [0 as c_char; 256];
        // 75, 76: CU_DEVICE_ATTRIBUTE_COMPUTE_CAPABILITY_MAJOR and _MINOR
        if get(&mut d, i) != 0 || name(text.as_mut_ptr(), 255, d) != 0 || attribute(&mut major, 75, d) != 0 || attribute(&mut minor, 76, d) != 0 { return None; }
        Some(Card { name: CStr::from_ptr(text.as_ptr()).to_string_lossy().into_owned(), driver, compute: (major, minor) })
    }).max_by_key(|c| c.compute)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum State {
    /// The card can use CUDA and it is not here: the app offers the download.
    Absent,
    /// The same, but the card's driver is too old for it.
    Driver,
    /// Loaded; models can run on it.
    Ready,
    /// Here, but it did not load: models run through Vulkan.
    Failed,
    /// Here without a card that uses it.
    Unused,
    /// Removed at the next start.
    Removing,
}

/// CUDA on this device, for the AI page. None: no NVIDIA card it is for, and none of its files.
#[derive(Debug, Clone, Serialize)]
pub struct Cuda { pub state: State, pub card: Option<String>, pub bytes: u64 }

pub fn status(models_dir: &Path, gpus: &[Device]) -> Option<Cuda> {
    PLATFORM?;
    let bundled = bundled();
    let here = !bundled.is_empty() || complete(&folder(models_dir));
    let bytes = crate::storage::size_of(&home(models_dir)).0 + bundled.iter().map(|p| crate::storage::size_of(p).0).sum::<u64>();
    let state = state_of(home(models_dir).join(REMOVE).is_file(), here, gpus.iter().any(|g| g.backend == "CUDA"), card())?;
    Some(Cuda { state, card: card().map(|c| c.name.clone()), bytes })
}

fn state_of(removing: bool, here: bool, loaded: bool, card: Option<&Card>) -> Option<State> {
    let usable = card.filter(|c| c.fits());
    Some(match (removing, loaded, here, usable) {
        (true, ..) => State::Removing,
        (_, true, ..) => State::Ready,
        (_, _, true, None) => State::Unused,
        (_, _, true, Some(_)) => State::Failed,
        (_, _, _, Some(c)) => if c.driver_ok() { State::Absent } else { State::Driver },
        _ => return None,
    })
}

/// A pack as its JSON file describes it.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Offer {
    pub file: String,
    pub size: u64,
    /// What it takes once unpacked.
    pub unpacked: u64,
    pub sha256: String,
}

fn check_offer(o: Offer, platform: &str) -> anyhow::Result<Offer> {
    let ok = o.file == format!("{}-{platform}.zip", archive_stem()) && (1..=MAX_BYTES).contains(&o.size) && (1..=MAX_BYTES).contains(&o.unpacked)
        && o.sha256.len() == 64 && o.sha256.bytes().all(|b| b.is_ascii_hexdigit());
    if !ok { bail!(tr!("cuda.err.unavailable")); }
    Ok(o)
}

/// Where the packs are: the release of this build's repository. `TL_CUDA_URL` stands a local
/// server in for it (tests).
fn address(repo: &str) -> anyhow::Result<(reqwest::Client, String)> {
    if let Some(u) = std::env::var("TL_CUDA_URL").ok().filter(|u| u.starts_with("http")) {
        return Ok((models::plain_client(), u.trim_end_matches('/').to_string()));
    }
    let repo = if repo.is_empty() { DEFAULT_REPO } else { repo };
    if !super::hub::valid_repo(repo) { bail!(tr!("cuda.err.unavailable")); }
    Ok((crate::net::client(), format!("https://github.com/{repo}/releases/download/cuda-{}", pack())))
}

async fn ask(repo: &str, platform: &str) -> anyhow::Result<Offer> {
    let (client, base) = address(repo)?;
    let r = client.get(format!("{base}/{}-{platform}.json", archive_stem())).timeout(std::time::Duration::from_secs(20)).send().await?;
    if !r.status().is_success() { bail!(tr!("cuda.err.unavailable")); }
    let body = crate::net::read_limited(r, 64 << 10).await?;
    check_offer(serde_json::from_slice(&body).context(tr!("cuda.err.unavailable"))?, platform)
}

/// The pack for this device, so the app can say how large it is before anything is fetched.
pub fn offer(repo: &str) -> anyhow::Result<Offer> {
    let Some(platform) = PLATFORM else { bail!(tr!("cuda.err.unavailable")) };
    runtime().block_on(ask(repo, platform))
}

/// Downloads, checks and loads the pack, as a model's download: one at a time, with the same
/// progress and the same cancel. A download that was stopped goes on where it was.
pub fn install(models_dir: &Path, repo: &str) -> anyhow::Result<()> {
    let Some(platform) = PLATFORM else { bail!(tr!("cuda.err.unavailable")) };
    if home(models_dir).join(REMOVE).is_file() || !bundled().is_empty() { bail!(tr!("cuda.err.restart")); }
    let operation = models::begin_external(LABEL, 0)?;
    let (models_dir, repo) = (models_dir.to_path_buf(), repo.to_string());
    runtime().spawn(async move {
        let r = fetch(&models_dir, &repo, platform).await;
        operation.finish(&r);
    });
    Ok(())
}

async fn fetch(models_dir: &Path, repo: &str, platform: &str) -> anyhow::Result<()> {
    let zip = fetch_zip(models_dir, repo, platform).await?;
    let dir = models_dir.to_path_buf();
    tokio::task::spawn_blocking(move || {
        unpack(&zip, &home(&dir), &folder(&dir))?;
        let _ = fs::remove_file(&zip);
        // loaded now, without a restart
        *HOME.lock().unwrap_or_else(|e| e.into_inner()) = Some(dir);
        TRIED.store(false, Ordering::SeqCst);
        if engine::devices().iter().any(|d| d.backend == "CUDA") { Ok(()) } else { bail!(tr!("cuda.err.load")) }
    }).await?
}

async fn fetch_zip(models_dir: &Path, repo: &str, platform: &str) -> anyhow::Result<PathBuf> {
    let o = models::or_cancel(ask(repo, platform)).await??;
    let home = home(models_dir);
    fs::create_dir_all(&home)?;
    let have = crate::storage::size_of(&home).0.min(o.size);
    super::hub::check_space(models_dir, (o.size - have).saturating_add(o.unpacked))?;
    models::external_total(o.size);
    let (client, base) = address(repo)?;
    let f = models::ModelFile { name: o.file.clone(), size: o.size, sha256: Some(o.sha256) };
    models::fetch_url(&client, &format!("{base}/{}", o.file), &home, &f, 0).await?;
    Ok(home.join(o.file))
}

/// The pack's files, and only those, into `to`: whole or not at all.
fn unpack(zip: &Path, home: &Path, to: &Path) -> anyhow::Result<()> {
    let staging = home.join(models::staging_name("unpack"));
    let _cleanup = Staging(staging.clone());
    fs::create_dir_all(&staging)?;
    let mut z = zip::ZipArchive::new(fs::File::open(zip)?)?;
    let mut left = MAX_BYTES;
    for name in NEEDS.iter().chain([&BACKEND]) {
        if models::external_cancelled() { bail!(tr!("common.cancelled")); }
        let entry = z.by_name(name).with_context(|| tr!("models.verifyFailed"))?;
        let size = entry.size();
        if size > left { bail!(tr!("models.verifyFailed")); }
        left -= size;
        let mut out = fs::File::create(staging.join(name))?;
        if std::io::copy(&mut std::io::Read::take(entry, size), &mut out)? != size { bail!(tr!("models.verifyFailed")); }
        out.sync_all()?;
    }
    // NVIDIA's terms go with its files
    if let Ok(mut e) = z.by_name("LICENSE.txt") {
        if e.size() < 1 << 20 { std::io::copy(&mut e, &mut fs::File::create(staging.join("LICENSE.txt"))?)?; }
    }
    if to.exists() { fs::remove_dir_all(to)?; }
    fs::rename(&staging, to)?;
    Ok(())
}

struct Staging(PathBuf);
impl Drop for Staging { fn drop(&mut self) { let _ = fs::remove_dir_all(&self.0); } }

/// Removes CUDA: now where it is not loaded, else at the next start. True: that start is needed.
pub fn remove(models_dir: &Path) -> anyhow::Result<bool> {
    models::claimed(LABEL, || {
        engine::unload();
        let home = home(models_dir);
        if engine::devices().iter().any(|d| d.backend == "CUDA") || !bundled().is_empty() {
            fs::create_dir_all(&home)?;
            fs::write(home.join(REMOVE), "")?;
            return Ok(true);
        }
        if home.exists() { fs::remove_dir_all(&home)?; }
        TRIED.store(false, Ordering::SeqCst);
        Ok(false)
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use sha2::{Digest, Sha256};
    use std::io::Write;

    fn tmp(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("tl-cuda-{name}-{:016x}", rand::random::<u64>()));
        fs::create_dir_all(&d).unwrap();
        d
    }

    fn zip_of(path: &Path, names: &[&str]) {
        let mut z = zip::ZipWriter::new(fs::File::create(path).unwrap());
        for n in names {
            z.start_file(*n, zip::write::SimpleFileOptions::default()).unwrap();
            z.write_all(n.as_bytes()).unwrap();
        }
        z.finish().unwrap();
    }

    #[test]
    fn the_pack_is_named_after_the_engine_it_fits() {
        let cmake = include_str!("../../engines/llama/CMakeLists.txt");
        let tag = cmake.split("TL_LLAMA_TAG \"").nth(1).unwrap().split('"').next().unwrap();
        assert!(pack().starts_with(&format!("{tag}-cuda")), "llama.cpp is {tag}: name a new pack in cuda-pack.txt");
        assert!(crate::rules::portable_basename(pack()));
    }

    #[test]
    fn what_the_page_shows() {
        let card = |driver, compute| Card { name: "RTX".into(), driver, compute };
        let (new, old_driver, old_card) = (card(12090, (8, 9)), card(11080, (8, 9)), card(12090, (6, 1)));
        assert_eq!(state_of(false, false, false, None), None, "no NVIDIA card: nothing about CUDA");
        assert_eq!(state_of(false, false, false, Some(&old_card)), None);
        assert_eq!(state_of(false, false, false, Some(&new)), Some(State::Absent));
        assert_eq!(state_of(false, false, false, Some(&old_driver)), Some(State::Driver));
        assert_eq!(state_of(false, true, true, Some(&new)), Some(State::Ready));
        assert_eq!(state_of(false, true, false, Some(&new)), Some(State::Failed));
        assert_eq!(state_of(false, true, false, None), Some(State::Unused));
        assert_eq!(state_of(true, true, true, Some(&new)), Some(State::Removing));
    }

    #[test]
    fn a_pack_is_unpacked_whole_or_not_at_all() {
        let d = tmp("unpack");
        let (zip, to) = (d.join("p.zip"), d.join("pack"));
        let mut names: Vec<&str> = NEEDS.to_vec();
        zip_of(&zip, &names); // without the backend
        assert!(unpack(&zip, &d, &to).is_err());
        assert!(!to.exists());
        names.extend([BACKEND, "../outside", "other.dll"]);
        zip_of(&zip, &names);
        unpack(&zip, &d, &to).unwrap();
        assert!(complete(&to));
        assert_eq!(fs::read_dir(&to).unwrap().count(), 4, "only the pack's own files");
        assert_eq!(fs::read_dir(&d).unwrap().count(), 2, "nothing left of the unpacking");
        fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn a_start_clears_other_packs_and_keeps_a_stopped_download() {
        let d = tmp("tidy");
        let partial = d.join(format!("{}-linux-x64.zip.partial", archive_stem()));
        for dir in [pack(), "v0.1-cuda1-1", ".unpack-1"] { fs::create_dir_all(d.join(dir)).unwrap(); }
        fs::write(&partial, "x").unwrap();
        tidy_folder(&d, &[]);
        assert!(d.join(pack()).exists() && partial.exists());
        assert_eq!(fs::read_dir(&d).unwrap().count(), 2);
        // asked to remove: everything goes, the files beside the program too
        let beside = tmp("beside").join(BACKEND);
        fs::write(&beside, "x").unwrap();
        fs::write(d.join(REMOVE), "").unwrap();
        tidy_folder(&d, std::slice::from_ref(&beside));
        assert!(!d.exists() && !beside.exists());
        fs::remove_dir_all(beside.parent().unwrap()).unwrap();
    }

    #[test]
    fn a_load_that_ended_the_app_leaves_its_mark() {
        let d = tmp("load");
        let b = d.join(BACKEND);
        assert!(guarded(&b, || d.join(LOADING).exists()));
        assert!(!d.join(LOADING).exists());
        fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn only_this_engines_pack_is_taken() {
        let good = Offer { file: format!("{}-linux-x64.zip", archive_stem()), size: 10, unpacked: 20, sha256: "a".repeat(64) };
        assert!(check_offer(good.clone(), "linux-x64").is_ok());
        assert!(check_offer(good.clone(), "windows-x64").is_err());
        for bad in [Offer { file: "../x.zip".into(), ..good.clone() }, Offer { size: 0, ..good.clone() }, Offer { size: MAX_BYTES + 1, ..good.clone() }, Offer { sha256: "x".into(), ..good }] {
            assert!(check_offer(bad, "linux-x64").is_err());
        }
    }

    /// A real download from a local server: a damaged one is refused, a good one comes whole.
    #[test]
    fn a_download_is_checked_before_it_is_used() {
        let d = tmp("fetch");
        let name = format!("{}-linux-x64.zip", archive_stem());
        let zip = d.join("source.zip");
        let mut names: Vec<&str> = NEEDS.to_vec();
        names.push(BACKEND);
        zip_of(&zip, &names);
        let bytes = fs::read(&zip).unwrap();
        let serve = |sha: String| {
            let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
            let url = format!("http://{}", l.local_addr().unwrap());
            let json = serde_json::to_vec(&Offer { file: name.clone(), size: bytes.len() as u64, unpacked: 100, sha256: sha }).unwrap();
            let bytes = bytes.clone();
            std::thread::spawn(move || for s in l.incoming() {
                let mut s = s.unwrap();
                let mut head = String::new();
                let mut r = std::io::BufReader::new(s.try_clone().unwrap());
                while !head.ends_with("\r\n\r\n") { if std::io::BufRead::read_line(&mut r, &mut head).unwrap_or(0) == 0 { break } }
                let body = if head.lines().next().unwrap_or("").contains(".json") { &json } else { &bytes };
                let _ = write!(s, "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", body.len());
                let _ = s.write_all(body);
            });
            url
        };
        let models_dir = d.join("models");
        // (the only test that sets it)
        std::env::set_var("TL_CUDA_URL", serve("0".repeat(64)));
        assert!(runtime().block_on(fetch_zip(&models_dir, "", "linux-x64")).is_err());
        assert!(!home(&models_dir).join(&name).exists());
        std::env::set_var("TL_CUDA_URL", serve(hex::encode(Sha256::digest(&bytes))));
        let got = runtime().block_on(fetch_zip(&models_dir, "", "linux-x64"));
        std::env::remove_var("TL_CUDA_URL");
        unpack(&got.unwrap(), &home(&models_dir), &folder(&models_dir)).unwrap();
        assert!(complete(&folder(&models_dir)));
        fs::remove_dir_all(d).unwrap();
    }
}
