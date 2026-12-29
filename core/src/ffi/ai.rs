//! Asking a vision model (see `ai`): every app asks the core, the core asks the model.
use super::*;

/// `{"ok": …}`, or `{"error": message, "ai": {kind, status?, detail}}` for the apps to tell why.
fn respond_ai<T: serde::Serialize>(f: impl FnOnce() -> anyhow::Result<T>) -> *mut c_char {
    let r = std::panic::catch_unwind(std::panic::AssertUnwindSafe(f)).unwrap_or_else(|_| Err(anyhow::anyhow!(tr!("ffi.internal", msg = ""))));
    match r {
        Ok(v) => respond_with(Ok(v)),
        Err(e) => match e.downcast_ref::<crate::ai::error::AiError>() {
            Some(a) => out(serde_json::json!({ "error": a.to_string(), "ai": a }).to_string()),
            None => respond_with::<()>(Err(e)),
        },
    }
}

fn models_dir() -> std::path::PathBuf {
    crate::library::current().map(|l| l.models_dir()).unwrap_or_else(|| std::env::temp_dir().join("twimshelf-models"))
}

/// Where `tl_llama` and its backends are (empty: next to the program, or by name on Android).
#[no_mangle]
pub extern "C" fn tl_ai_set_engine_dir(dir: *const c_char) { guard((), || crate::ai::engine::set_dir(&s(dir))) }

/// The Apple apps: MLX as the on-device engine (see ai/engine.rs for the two functions), and the
/// memory their GPU has for a model (Metal's recommended working set).
#[no_mangle]
pub extern "C" fn tl_ai_set_mlx(describe: crate::ai::engine::MlxDescribe, free: crate::ai::engine::MlxFree, memory: u64) {
    guard((), || { crate::ai::engine::set_mlx(describe, free); crate::ai::devices::set_memory(memory); })
}

/// The tags for one picture. `request_json`: a `TagRequest` (ai/mod.rs). `{"ok": {tags, device?, ms}}`.
/// Blocks until the model answers: call it off the app's main thread.
#[no_mangle]
pub extern "C" fn tl_ai_tag(request_json: *const c_char) -> *mut c_char {
    respond_ai(|| {
        let req: crate::ai::TagRequest = serde_json::from_str(&s(request_json))?;
        let lib = crate::library::current();
        let setting = |k: &str| lib.as_ref().and_then(|l| l.db().setting(k).ok().flatten());
        let tag = || Ok(crate::ai::tag(&models_dir(), setting, &req)?);
        Ok(match lib.as_ref() { Some(l) => crate::record::begin(&l.dir, "ai", "tag", crate::record::Keep::Failure).run(tag)?, None => tag()? })
    })
}

/// Calls off the tagging job named `job`.
#[no_mangle]
pub extern "C" fn tl_ai_cancel(job: *const c_char) { guard((), || crate::ai::error::cancel(&s(job))) }

/// The models a service offers. `service_json`: `{url, model?, key?}`. `{"ok": [names]}`
#[no_mangle]
pub extern "C" fn tl_ai_service_models(service_json: *const c_char) -> *mut c_char {
    respond_ai(|| {
        let service: crate::ai::external::Service = serde_json::from_str(&s(service_json))?;
        let cancel = crate::ai::error::Cancel::default();
        Ok(crate::runtime::runtime().block_on(crate::ai::external::models(&service, &cancel))?)
    })
}

/// The services the person added, as every device of the account shares them (`ai::services`):
/// `{"ok": [{id, name, url, model, title, host, origin}]}`.
#[no_mangle]
pub extern "C" fn tl_ai_services() -> *mut c_char {
    with(|l| Ok(crate::ai::services::list(&l.db()).iter().map(|s| s.view()).collect::<Vec<_>>()))
}

/// Adds or changes a service (`{id: "ext:…", name, url, model}`). `{"ok": …}` as in
/// `tl_ai_services`; `ai.kind` `badUrl` when its address cannot be asked.
#[no_mangle]
pub extern "C" fn tl_ai_service_save(service_json: *const c_char) -> *mut c_char {
    respond_ai(|| {
        let service = serde_json::from_str(&s(service_json))?;
        let l = lib()?;
        let saved = crate::ai::services::save(&l.db(), service)?;
        Ok(saved)
    })
}

/// A service being typed, as `tl_ai_service_save` would give it back; nothing is kept.
#[no_mangle]
pub extern "C" fn tl_ai_service_check(service_json: *const c_char) -> *mut c_char {
    respond_ai(|| Ok(serde_json::from_str::<crate::ai::services::Service>(&s(service_json))?.checked()?))
}

/// Removes a service and its prompt. The app removes its key first.
#[no_mangle]
pub extern "C" fn tl_ai_service_remove(id: *const c_char) -> *mut c_char { with(|l| crate::ai::services::remove(&l.db(), &s(id))) }

/// The prompt a model tags with: `{system, prompt, context, existing, vocabulary}`, what it does
/// not set itself in `lang` (empty: the app's language).
#[no_mangle]
pub extern "C" fn tl_ai_prompt(model: *const c_char, lang: *const c_char) -> *mut c_char { with(|l| Ok(crate::ai::services::prompt(&l.db(), &s(model), &s(lang)))) }

/// Keeps a model's prompt, for every device of the account.
#[no_mangle]
pub extern "C" fn tl_ai_prompt_save(model: *const c_char, prompt_json: *const c_char) -> *mut c_char {
    with(|l| crate::ai::services::save_prompt(&l.db(), &s(model), &serde_json::from_str(&s(prompt_json))?))
}

/// The tagger to use here: `current` (a model's id; empty: none chosen) while it is there, else one
/// of the installed (`ai::services::tagger`). `memory_gb`: the Apple devices; 0 elsewhere.
#[no_mangle]
pub extern "C" fn tl_ai_tagger(current: *const c_char, memory_gb: u32) -> *mut c_char {
    with(|l| {
        let installed = crate::ai::models::installed(&l.models_dir());
        let id = crate::ai::services::tagger(&l.db(), &installed, Some(&s(current)), (memory_gb > 0).then_some(memory_gb));
        Ok(id)
    })
}

/// The default prompt in a language (`zh-Hans`, `en`, …; empty: the app's).
#[no_mangle]
pub extern "C" fn tl_ai_default_prompt(lang: *const c_char) -> *mut c_char {
    respond(|| Ok(crate::ai::Prompt::default_in(&s(lang))))
}

/// What this device has for on-device AI: `{"ok": {engine, gpus, memory, chosen}}`.
#[no_mangle]
pub extern "C" fn tl_ai_hardware() -> *mut c_char { respond(|| Ok(crate::ai::hardware(&models_dir()))) }

/// How large the CUDA pack for this device is: `{"ok": {file, size, unpacked, sha256}}`. Asks the
/// network: off the main thread.
#[no_mangle]
pub extern "C" fn tl_ai_cuda_offer(repo: *const c_char) -> *mut c_char { respond(|| crate::ai::cuda::offer(&s(repo))) }

/// Starts the download of CUDA; its progress is `tl_model_status`'s.
#[no_mangle]
pub extern "C" fn tl_ai_cuda_install(repo: *const c_char) -> *mut c_char { respond(|| crate::ai::cuda::install(&models_dir(), &s(repo))) }

/// Removes CUDA: `{"ok": true}` when that finishes at the next start.
#[no_mangle]
pub extern "C" fn tl_ai_cuda_remove() -> *mut c_char { respond(|| crate::ai::cuda::remove(&models_dir())) }

/// Frees the on-device model now.
#[no_mangle]
pub extern "C" fn tl_ai_unload() { guard((), crate::ai::engine::unload) }
