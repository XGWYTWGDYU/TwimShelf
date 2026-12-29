//! Models: finding, downloading and removing them (standard Hugging Face / MLX folders).
use super::*;

#[no_mangle]
pub extern "C" fn tl_set_models_dir(dir: *const c_char) -> *mut c_char {
    with(|l| { l.set_models_dir(s(dir).into())?; crate::ai::models::tidy(&l.models_dir()); Ok(()) })
}

/// Where models come from: `huggingface` or `modelscope` (`models::Source`), kept beside the models.
#[no_mangle]
pub extern "C" fn tl_model_source() -> *mut c_char { with(|l| Ok(crate::ai::models::Source::of(&l.models_dir()).name())) }

#[no_mangle]
pub extern "C" fn tl_set_model_source(name: *const c_char) -> *mut c_char {
    with(|l| crate::ai::models::Source::parse(&s(name)).ok_or_else(|| anyhow::anyhow!(tr!("models.badName")))?.set(&l.models_dir()))
}

/// The models offered for download in `format` (`mlx` or `gguf`), with the folder each installs into.
#[no_mangle]
pub extern "C" fn tl_model_catalog(format: *const c_char) -> *mut c_char {
    // read once at launch, possibly before a library is open
    let d = crate::ai::hub::memory_profile();
    respond(|| Ok(crate::ai::catalog::for_format(&s(format)).into_iter().map(|m| {
        let folder = crate::ai::catalog::folder(&m);
        let tier = crate::ai::hub::tier(m.bytes, &d);
        let mut v = serde_json::to_value(&m).unwrap(); v["folder"] = folder.into(); v["tier"] = tier.into(); v
    }).collect::<Vec<_>>()))
}

/// This device as the model store sees it.
#[no_mangle]
pub extern "C" fn tl_hub_device() -> *mut c_char { with(|l| Ok(crate::ai::hub::device(&l.models_dir()))) }

/// The model store's results. Network: call off the main thread. `json` =
/// `{"format","query","uncensored","next"}`.
#[no_mangle]
pub extern "C" fn tl_hub_search(json: *const c_char) -> *mut c_char {
    #[derive(Deserialize)] struct A { format: String, #[serde(default)] query: String, #[serde(default)] uncensored: bool, #[serde(default)] next: Option<String> }
    with(|l| { let a: A = serde_json::from_str(&s(json))?; crate::ai::hub::search(&l.models_dir(), &a.format, &a.query, a.uncensored, a.next.as_deref()) })
}

/// One repo's real files and sizes, as what can be installed. Network: off the main thread.
#[no_mangle]
pub extern "C" fn tl_hub_repo(format: *const c_char, repo: *const c_char) -> *mut c_char {
    with(|l| crate::ai::hub::detail(&l.models_dir(), &s(format), &s(repo)))
}

/// Starts a model's download from the store; progress via `tl_model_status`.
#[no_mangle]
pub extern "C" fn tl_hub_install(json: *const c_char) -> *mut c_char {
    with(|l| crate::ai::hub::install(&l.models_dir(), serde_json::from_str(&s(json))?))
}

#[no_mangle]
pub extern "C" fn tl_model_status() -> *mut c_char { guard_ptr(|| { out(serde_json::json!({ "ok": crate::ai::models::status() }).to_string()) }) }

#[no_mangle]
pub extern "C" fn tl_model_cancel() { guard((), || { crate::ai::models::cancel() }) }

#[no_mangle]
pub extern "C" fn tl_models_interrupted() -> *mut c_char { with(|l| Ok(crate::ai::models::interrupted(&l.models_dir()))) }

#[no_mangle]
pub extern "C" fn tl_models_installed() -> *mut c_char { with(|l| Ok(crate::ai::models::installed(&l.models_dir()))) }

#[no_mangle]
pub extern "C" fn tl_model_delete(id: *const c_char) -> *mut c_char { with(|l| crate::ai::models::delete(&l.models_dir(), &s(id))) }

