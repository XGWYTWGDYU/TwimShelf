//! The on-device engine: llama.cpp through `tl_llama` (core/engines/llama), loaded at run time so
//! the app still starts and uses services where it is missing. On the Apple devices MLX takes its
//! place through a function the app registers (`tl_ai_set_mlx`).
//!
//! One model is kept loaded (one job at a time) and unloaded 30 s after its last use.
use crate::ai::reply::Finish;
use super::error::{AiError, AiResult, Kind};
use serde::Deserialize;
use std::ffi::{c_char, c_void, CStr, CString};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

#[cfg(target_os = "windows")]
const LIB_NAME: &str = "tl_llama.dll";
#[cfg(target_os = "macos")]
const LIB_NAME: &str = "libtl_llama.dylib";
#[cfg(not(any(target_os = "windows", target_os = "macos")))]
const LIB_NAME: &str = "libtl_llama.so";

#[cfg(unix)]
pub(super) mod sys {
    use std::ffi::{c_char, c_int, c_void};
    extern "C" {
        fn dlopen(filename: *const c_char, flag: c_int) -> *mut c_void;
        fn dlsym(handle: *mut c_void, symbol: *const c_char) -> *mut c_void;
    }
    pub unsafe fn open(path: &std::path::Path) -> *mut c_void {
        let Ok(c) = std::ffi::CString::new(path.to_string_lossy().as_bytes()) else { return std::ptr::null_mut() };
        dlopen(c.as_ptr(), 2 /* RTLD_NOW */)
    }
    pub unsafe fn symbol(lib: *mut c_void, name: &std::ffi::CStr) -> *mut c_void { dlsym(lib, name.as_ptr()) }
}

#[cfg(windows)]
pub(super) mod sys {
    use std::ffi::c_void;
    use std::os::windows::ffi::OsStrExt;
    #[link(name = "kernel32")]
    extern "system" {
        fn LoadLibraryExW(name: *const u16, file: *mut c_void, flags: u32) -> *mut c_void;
        fn GetProcAddress(module: *mut c_void, name: *const std::ffi::c_char) -> *mut c_void;
    }
    // the library's own folder is searched for what it needs (ggml and the backends)
    const LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR: u32 = 0x100;
    const LOAD_LIBRARY_SEARCH_DEFAULT_DIRS: u32 = 0x1000;
    pub unsafe fn open(path: &std::path::Path) -> *mut c_void {
        let wide: Vec<u16> = path.as_os_str().encode_wide().chain(Some(0)).collect();
        // (Windows refuses that flag for a bare name, such as the graphics driver's: those are searched
        // for beside the app and in System32)
        let own = if path.is_absolute() { LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR } else { 0 };
        LoadLibraryExW(wide.as_ptr(), std::ptr::null_mut(), own | LOAD_LIBRARY_SEARCH_DEFAULT_DIRS)
    }
    pub unsafe fn symbol(lib: *mut c_void, name: &std::ffi::CStr) -> *mut c_void { GetProcAddress(lib, name.as_ptr()) }
}

/// Loads the backends in another folder (`tl_llama_add_backends`).
type AddFn = unsafe extern "C" fn(*const c_char) -> i32;
type InitFn = unsafe extern "C" fn(*const c_char);
type DevicesFn = unsafe extern "C" fn() -> *mut c_char;
type LoadFn = unsafe extern "C" fn(*const c_char, *const c_char, *const c_char, i32, i32, *mut *mut c_char) -> *mut c_void;
type DescribeFn = unsafe extern "C" fn(*mut c_void, *const c_char, *const c_char, *const c_char, i32, *mut *mut c_char) -> *mut c_char;
/// `tl_llama_describe_ex`: also why the answer ended (TL_FINISH_*).
type DescribeExFn = unsafe extern "C" fn(*mut c_void, *const c_char, *const c_char, *const c_char, i32, *mut i32, *mut *mut c_char) -> *mut c_char;
type UnloadFn = unsafe extern "C" fn(*mut c_void);
type FreeFn = unsafe extern "C" fn(*mut c_char);

struct Llama { add: Option<AddFn>, devices: DevicesFn, load: LoadFn, describe: DescribeFn, describe_ex: Option<DescribeExFn>, unload: UnloadFn, free: FreeFn }

/// The function the Apple apps register: MLX's answer about the picture at `image` from the model in
/// `model_dir`, or null with `*error` set. Strings it returns are freed with the second function.
pub type MlxDescribe = unsafe extern "C" fn(model_dir: *const c_char, image: *const c_char, system: *const c_char, question: *const c_char, max_tokens: i32, error: *mut *mut c_char) -> *mut c_char;
pub type MlxFree = unsafe extern "C" fn(*mut c_char);

#[derive(Clone, Copy)]
struct Mlx { describe: MlxDescribe, free: MlxFree }

/// Where the app keeps `tl_llama` and its backends (empty: next to the program, or found by name).
static DIR: Mutex<Option<PathBuf>> = Mutex::new(None);
/// The engine once loaded. Not finding it is not kept: the app may set where it is (`set_dir`)
/// after something asked already.
static LLAMA: OnceLock<Llama> = OnceLock::new();
static LLAMA_LOADING: Mutex<()> = Mutex::new(());
static MLX: Mutex<Option<Mlx>> = Mutex::new(None);

pub fn set_dir(dir: &str) { *DIR.lock().unwrap_or_else(|e| e.into_inner()) = (!dir.is_empty()).then(|| PathBuf::from(dir)); }

pub fn set_mlx(describe: MlxDescribe, free: MlxFree) { *MLX.lock().unwrap_or_else(|e| e.into_inner()) = Some(Mlx { describe, free }); }

pub fn has_mlx() -> bool { MLX.lock().unwrap_or_else(|e| e.into_inner()).is_some() }

fn candidates() -> Vec<PathBuf> {
    let mut out = Vec::new();
    if let Some(d) = DIR.lock().unwrap_or_else(|e| e.into_inner()).clone() { out.push(d.join(LIB_NAME)); }
    if let Ok(d) = std::env::var("TL_LLAMA_DIR") { out.push(PathBuf::from(d).join(LIB_NAME)); }
    if let Ok(exe) = std::env::current_exe() {
        if let Some(d) = exe.parent() {
            out.push(d.join(LIB_NAME));
            out.push(d.join("llama").join(LIB_NAME));
            out.push(d.join("../llama").join(LIB_NAME));
        }
    }
    out.push(PathBuf::from("/app/llama").join(LIB_NAME));
    // Android: the app's own native libraries are found by name
    out.push(PathBuf::from(LIB_NAME));
    out
}

fn llama() -> Option<&'static Llama> {
    if let Some(l) = LLAMA.get() { return Some(l); }
    let _one = LLAMA_LOADING.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(l) = LLAMA.get() { return Some(l); }
    let found = unsafe { load_llama() }?;
    let _ = LLAMA.set(found);
    LLAMA.get()
}

unsafe fn load_llama() -> Option<Llama> {
    unsafe {
        // Windows on ARM: its GPUs are Qualcomm's, which this app does not run models on (and
        // llama.cpp's backends there are untried): no on-device AI; services still tag
        if cfg!(all(target_os = "windows", target_arch = "aarch64")) { return None; }
        for path in candidates() {
            if path.components().count() > 1 && !path.exists() { continue; }
            let lib = sys::open(&path);
            if lib.is_null() { continue; }
            macro_rules! sym { ($n:literal, $t:ty) => {{
                let p = sys::symbol(lib, CStr::from_bytes_with_nul($n).unwrap());
                if p.is_null() { None } else { Some(std::mem::transmute::<*mut c_void, $t>(p)) }
            }} }
            let (Some(init), Some(devices), Some(load), Some(describe), Some(unload), Some(free)) = (
                sym!(b"tl_llama_init\0", InitFn), sym!(b"tl_llama_devices\0", DevicesFn), sym!(b"tl_llama_load\0", LoadFn),
                sym!(b"tl_llama_describe\0", DescribeFn), sym!(b"tl_llama_unload\0", UnloadFn), sym!(b"tl_llama_free_string\0", FreeFn),
            ) else { continue };
            let dir = path.parent().filter(|p| !p.as_os_str().is_empty()).map(|p| CString::new(p.to_string_lossy().as_bytes()).unwrap_or_default());
            init(dir.as_ref().map_or(std::ptr::null(), |d| d.as_ptr()));
            eprintln!("local ai: loaded {}", path.display());
            let describe_ex = sym!(b"tl_llama_describe_ex\0", DescribeExFn);
            return Some(Llama { add: sym!(b"tl_llama_add_backends\0", AddFn), devices, load, describe, describe_ex, unload, free });
        }
        None
    }
}

unsafe fn take(l: &Llama, p: *mut c_char) -> Option<String> {
    if p.is_null() { return None; }
    let s = CStr::from_ptr(p).to_string_lossy().into_owned();
    (l.free)(p);
    Some(s)
}

/// A device llama.cpp found (`tl_llama_devices`).
#[derive(Debug, Clone, Deserialize, serde::Serialize, PartialEq, Eq)]
pub struct Device {
    pub name: String,
    pub backend: String,
    pub description: String,
    #[serde(rename = "type")]
    pub kind: String,
    pub free: u64,
    pub total: u64,
    #[serde(default)]
    pub id: String,
}

impl Device {
    pub fn is_gpu(&self) -> bool { self.kind == "gpu" || self.kind == "igpu" }
}

/// Whether the engine is there at all.
pub fn available() -> bool { llama().is_some() }

/// The devices llama.cpp found, with their memory as of now.
pub fn devices() -> Vec<Device> {
    let Some(l) = llama() else { return Vec::new() };
    add_cuda(l);
    let raw = unsafe { take(l, (l.devices)()) }.unwrap_or_default();
    serde_json::from_str(&raw).unwrap_or_default()
}

/// The CUDA pack, when one is here (also one that has just been downloaded). Not while a model
/// runs: the engine's list of devices changes.
fn add_cuda(l: &Llama) {
    let Some(add) = l.add else { return };
    let Some((needs, backend)) = super::cuda::to_load() else { return };
    let _idle = state().lock().unwrap_or_else(|e| e.into_inner());
    let ok = super::cuda::guarded(&backend, || unsafe {
        // by their paths: found then by name when the backend asks for them, as the system does not
        // look in its folder
        needs.iter().all(|n| !sys::open(n).is_null()) && !sys::open(&backend).is_null() && backend.parent().is_some_and(|d| add(cpath(d).as_ptr()) != 0)
    });
    eprintln!("local ai: CUDA {}", if ok { "loaded" } else { "did not load" });
}

/// The folder the engine is in, loaded or not.
pub fn folder() -> Option<PathBuf> {
    candidates().into_iter().find(|p| p.components().count() > 1 && p.exists()).and_then(|p| p.parent().map(Path::to_path_buf))
}

struct Loaded { key: String, handle: *mut c_void }
unsafe impl Send for Loaded {}

/// `load`: what the latest load took, until [`take_load_time`] reads it.
struct State { loaded: Option<Loaded>, last_used: Instant, load: Duration }

fn state() -> &'static Mutex<State> {
    static S: OnceLock<Mutex<State>> = OnceLock::new();
    S.get_or_init(|| {
        std::thread::spawn(|| loop {
            std::thread::sleep(Duration::from_secs(5));
            let Some(l) = LLAMA.get() else { continue };
            let Ok(mut g) = state().lock() else { continue };
            if g.loaded.is_some() && g.last_used.elapsed() >= Duration::from_secs(30) {
                if let Some(m) = g.loaded.take() { unsafe { (l.unload)(m.handle) }; }
            }
        });
        Mutex::new(State { loaded: None, last_used: Instant::now(), load: Duration::ZERO })
    })
}

fn cstr(s: &str) -> CString { CString::new(s.replace('\0', "")).unwrap_or_default() }
fn cpath(p: &Path) -> CString { cstr(&p.to_string_lossy()) }

/// The files of a GGUF vision model.
#[derive(Debug, Clone)]
pub struct Gguf { pub weights: PathBuf, pub projector: Option<PathBuf> }

/// What loading a model took since this was last asked (nothing loaded: zero), for the GPU trial,
/// which times the GPU and not the reading of the model file.
pub fn take_load_time() -> Duration { std::mem::take(&mut state().lock().unwrap_or_else(|e| e.into_inner()).load) }

/// The model's answer about the picture at `image`, from the model loaded on `device`.
pub fn describe_gguf(model: &Gguf, device: &str, image: &Path, system: &str, question: &str, max_tokens: i32) -> AiResult<(String, Finish)> {
    let l = llama().ok_or_else(|| AiError::new(Kind::NoGpu))?;
    let key = format!("{device}\n{}\n{}", model.weights.display(), model.projector.as_deref().map(|p| p.display().to_string()).unwrap_or_default());
    let mut g = state().lock().unwrap_or_else(|e| e.into_inner());
    if g.loaded.as_ref().map(|m| &m.key) != Some(&key) {
        if let Some(m) = g.loaded.take() { unsafe { (l.unload)(m.handle) }; }
        let (w, p, d) = (cpath(&model.weights), model.projector.as_deref().map(cpath), cstr(device));
        let mut err: *mut c_char = std::ptr::null_mut();
        let started = Instant::now();
        let handle = unsafe { (l.load)(w.as_ptr(), p.as_ref().map_or(std::ptr::null(), |p| p.as_ptr()), d.as_ptr(), 4096, 0, &mut err) };
        if handle.is_null() {
            let why = unsafe { take(l, err) }.unwrap_or_default();
            return Err(AiError::detail(Kind::Engine, why));
        }
        g.loaded = Some(Loaded { key, handle });
        g.load = started.elapsed();
    }
    let handle = g.loaded.as_ref().map(|m| m.handle).unwrap_or(std::ptr::null_mut());
    let (i, s, q) = (cpath(image), cstr(system), cstr(question));
    let mut err: *mut c_char = std::ptr::null_mut();
    // a bridge without tl_llama_describe_ex cannot say: taken as ended, the list checks still apply
    let mut why: i32 = 0;
    let answer = match l.describe_ex {
        Some(ex) => unsafe { ex(handle, i.as_ptr(), s.as_ptr(), q.as_ptr(), max_tokens, &mut why, &mut err) },
        None => unsafe { (l.describe)(handle, i.as_ptr(), s.as_ptr(), q.as_ptr(), max_tokens, &mut err) },
    };
    g.last_used = Instant::now();
    let finish = match why { 0 => Finish::Ended, 1 => Finish::Length, 2 => Finish::Control, _ => Finish::Decode };
    match unsafe { take(l, answer) } {
        // only a budget that ran out can end inside a character; a broken character anywhere
        // else is kept, and reply::malformed leaves its label out
        Some(a) if finish == Finish::Length => Ok((a.trim_end_matches('\u{FFFD}').to_string(), finish)),
        Some(a) => Ok((a, finish)),
        None => {
            let why = unsafe { take(l, err) }.unwrap_or_default();
            // a GPU that gave up leaves the model unusable: loaded afresh next time
            if let Some(m) = g.loaded.take() { unsafe { (l.unload)(m.handle) }; }
            Err(AiError::detail(Kind::Engine, why))
        }
    }
}

/// MLX's answer about the picture at `image` from the model in `dir` (the Apple apps).
pub fn describe_mlx(dir: &Path, image: &Path, system: &str, question: &str, max_tokens: i32) -> AiResult<String> {
    let Some(m) = *MLX.lock().unwrap_or_else(|e| e.into_inner()) else { return Err(AiError::new(Kind::NoGpu)) };
    let (d, i, s, q) = (cpath(dir), cpath(image), cstr(system), cstr(question));
    let mut err: *mut c_char = std::ptr::null_mut();
    let answer = unsafe { (m.describe)(d.as_ptr(), i.as_ptr(), s.as_ptr(), q.as_ptr(), max_tokens, &mut err) };
    let take = |p: *mut c_char| -> Option<String> {
        if p.is_null() { return None; }
        let s = unsafe { CStr::from_ptr(p) }.to_string_lossy().into_owned();
        unsafe { (m.free)(p) };
        Some(s)
    };
    take(answer).ok_or_else(|| AiError::detail(Kind::Engine, take(err).unwrap_or_default()))
}

/// Frees the loaded model now (the app goes to the background, the library closes).
pub fn unload() {
    let Some(l) = LLAMA.get() else { return };
    let mut g = state().lock().unwrap_or_else(|e| e.into_inner());
    if let Some(m) = g.loaded.take() { unsafe { (l.unload)(m.handle) }; }
}
