//! The services the person added (外部模型): a setting every device of the account shares
//! (`ai.external`), and the prompt each model tags with (`prompt.rs`). The keys are not here: each
//! device keeps its own in its secure storage, bound to the service's origin (`View::origin`), so
//! that a key never follows an address another device changed.
use super::catalog;
use super::error::AiResult;
use super::external::endpoint;
use super::models::ModelInfo;
use super::Prompt;
use crate::store::Store;
use serde::{Deserialize, Serialize};

const LIST: &str = "ai.external";
const PROMPT: &str = "ai.modelPrompt.";

/// A service as it is kept.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct Service {
    /// `ext:` and a random part, the same on every device.
    pub id: String,
    #[serde(default)] pub name: String,
    #[serde(default)] pub url: String,
    /// The model to ask for; empty: the first the service offers.
    #[serde(default)] pub model: String,
}

/// A service as the apps show it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct View {
    #[serde(flatten)] pub service: Service,
    /// Its name, else the model, else the host.
    pub title: String,
    pub host: String,
    /// `scheme://host:port`: what a key is bound to.
    pub origin: String,
}

pub fn is_external(id: &str) -> bool { id.starts_with("ext:") }

impl Service {
    fn parsed(&self) -> Option<reqwest::Url> {
        let v = self.url.trim();
        let with_scheme = if v.contains("://") { v.to_string() } else { format!("http://{v}") };
        reqwest::Url::parse(&with_scheme).ok().filter(|u| u.host_str().is_some_and(|h| !h.is_empty()))
    }

    pub fn view(&self) -> View {
        let u = self.parsed();
        let host = u.as_ref().and_then(|u| u.host_str()).map_or_else(|| self.url.clone(), str::to_string);
        let origin = match &u {
            Some(u) => match u.port_or_known_default() {
                Some(port) => format!("{}://{}:{port}", u.scheme(), u.host_str().unwrap_or_default().to_lowercase()),
                None => format!("{}://{}", u.scheme(), u.host_str().unwrap_or_default().to_lowercase()),
            },
            None => self.url.trim().to_lowercase(),
        };
        let title = [&self.name, &self.model, &host].into_iter().find(|t| !t.is_empty()).cloned().unwrap_or_default();
        View { service: self.clone(), title, host, origin }
    }

    /// The service as the apps show it, when its address can be asked at all.
    pub fn checked(&self) -> AiResult<View> { endpoint(&self.url, "models").map(|_| self.view()) }
}

/// An unreadable list reads as an empty one.
pub fn list(db: &Store) -> Vec<Service> {
    db.setting(LIST).ok().flatten().and_then(|j| serde_json::from_str(&j).ok()).unwrap_or_default()
}

fn store(db: &Store, all: &[Service]) -> anyhow::Result<()> {
    let json = if all.is_empty() { None } else { Some(serde_json::to_string(all)?) };
    Ok(db.set_setting(LIST, json.as_deref())?)
}

/// Adds a service, or changes the one with its id where it is in the list.
pub fn save(db: &Store, s: Service) -> anyhow::Result<View> {
    anyhow::ensure!(is_external(&s.id), "service id");
    if !s.url.trim().is_empty() { s.checked()?; }
    let mut all = list(db);
    match all.iter_mut().find(|o| o.id == s.id) { Some(o) => *o = s.clone(), None => all.push(s.clone()) }
    store(db, &all)?;
    Ok(s.view())
}

/// Removes a service and its prompt (its key is the app's to remove, first).
pub fn remove(db: &Store, id: &str) -> anyhow::Result<()> {
    let mut all = list(db);
    all.retain(|s| s.id != id);
    store(db, &all)?;
    Ok(db.set_setting(&format!("{PROMPT}{id}"), None)?)
}

/// The prompt `model` tags with, its defaults in `lang` (empty: the app's language).
pub fn prompt(db: &Store, model: &str, lang: &str) -> Prompt {
    Prompt::for_model_in(|k| db.setting(k).ok().flatten(), model, lang)
}

/// Also when it is the default: this model then stays on it, whatever an old setting says.
pub fn save_prompt(db: &Store, model: &str, p: &Prompt) -> anyhow::Result<()> {
    Ok(db.set_setting(&format!("{PROMPT}{model}"), Some(&serde_json::to_string(p)?))?)
}

/// The tagger to use here when `current` is none or has gone; none installed: none.
/// `memory_gb` (the Apple devices, whose memory the model shares): the largest recommended model
/// that fits it when that one is installed, else the first installed. Without it: the installed
/// one that asks least of the device. Either way the person can choose another.
pub fn tagger(db: &Store, installed: &[ModelInfo], current: Option<&str>, memory_gb: Option<u32>) -> Option<String> {
    if let Some(id) = current.filter(|id| !id.is_empty()) {
        let there = if is_external(id) { list(db).iter().any(|s| s.id == id) } else { installed.iter().any(|m| m.id == id && m.vision) };
        if there { return Some(id.to_string()) }
    }
    let mut vision = installed.iter().filter(|m| m.vision);
    let Some(gb) = memory_gb else {
        let needs = |m: &ModelInfo| catalog::ALL.iter().find(|c| catalog::folder(c) == m.id || m.repo.as_deref() == Some(c.repo)).map_or(u32::MAX, |c| c.recommend_gb);
        return vision.min_by_key(|m| needs(m)).map(|m| m.id.clone());
    };
    let format = vision.clone().next()?.format.clone();
    let best = catalog::ALL.iter().filter(|c| c.format == format && c.recommend_gb <= gb).max_by_key(|c| c.recommend_gb);
    let recommended = best.and_then(|c| vision.clone().find(|m| m.repo.as_deref() == Some(c.repo)));
    recommended.or_else(|| vision.next()).map(|m| m.id.clone())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ai::error::Kind;

    fn service(url: &str) -> Service { Service { id: "ext:a".into(), url: url.into(), ..Default::default() } }

    #[test]
    fn keys_are_bound_to_scheme_host_and_port() {
        // the texts earlier versions of the apps bound their keys to: they must stay readable
        for (url, origin) in [
            ("https://API.x.ai/v1", "https://api.x.ai:443"), ("127.0.0.1:11434", "http://127.0.0.1:11434"),
            (" http://nas.local ", "http://nas.local:80"), ("https://h:8443/v1/chat/completions", "https://h:8443"),
            ("http://[::1]:1234", "http://[::1]:1234"), ("not a url", "not a url"),
        ] { assert_eq!(service(url).view().origin, origin, "{url}"); }
        assert_eq!(service("https://api.x.ai/v1").view().title, "api.x.ai");
        assert_eq!(Service { model: "m".into(), ..service("h") }.view().title, "m");
        assert_eq!(Service { model: "m".into(), name: "n".into(), ..service("h") }.view().title, "n");
        assert_eq!(service("https://u:p@h").checked().unwrap_err().kind, Kind::BadUrl);
    }

    #[test]
    fn services_and_prompts_are_kept_in_the_shared_settings() {
        let dir = std::env::temp_dir().join(format!("tl-services-{:016x}", rand::random::<u64>()));
        let lib = crate::library::Library::open(&dir).unwrap();
        let db = lib.db();
        assert!(list(&db).is_empty());
        save(&db, service("http://one")).unwrap();
        save(&db, Service { id: "ext:b".into(), ..service("http://two") }).unwrap();
        save(&db, Service { name: "first".into(), ..service("http://one") }).unwrap();
        assert_eq!(list(&db).iter().map(|s| (s.id.as_str(), s.name.as_str())).collect::<Vec<_>>(), [("ext:a", "first"), ("ext:b", "")]);
        // as the apps have always written it
        assert_eq!(db.setting(LIST).unwrap().unwrap(), r#"[{"id":"ext:a","name":"first","url":"http://one","model":""},{"id":"ext:b","name":"","url":"http://two","model":""}]"#);
        assert!(save(&db, service("https://h?x=1")).is_err());
        assert!(save(&db, Service { id: "plain".into(), ..service("h") }).is_err());

        let default = prompt(&db, "ext:a", "en");
        assert_eq!(default, Prompt::default_in("en"));
        let own = Prompt { prompt: "mine".into(), ..default.clone() };
        save_prompt(&db, "ext:a", &own).unwrap();
        assert_eq!(prompt(&db, "ext:a", "en"), own);
        assert_eq!(prompt(&db, "ext:b", "en"), default);
        remove(&db, "ext:a").unwrap();
        assert_eq!(prompt(&db, "ext:a", "en"), default);
        remove(&db, "ext:b").unwrap();
        assert_eq!(db.setting(LIST).unwrap(), None);
        db.set_setting(LIST, Some("not json")).unwrap();
        assert!(list(&db).is_empty());
        drop(db);
        drop(lib);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn a_tagger_that_has_gone_is_replaced_by_the_lightest_installed_one() {
        let dir = std::env::temp_dir().join(format!("tl-services-{:016x}", rand::random::<u64>()));
        let lib = crate::library::Library::open(&dir).unwrap();
        let db = lib.db();
        let of = |c: &catalog::CatalogModel| ModelInfo {
            id: catalog::folder(c), repo: Some(c.repo.into()), model_type: None, vision: true, bytes: 1, path: String::new(),
            format: c.format.into(), weights: None, projector: None };
        let mut installed: Vec<_> = catalog::for_format("gguf").iter().rev().map(of).collect();
        let lightest = catalog::folder(&catalog::for_format("gguf")[0]);
        assert_eq!(tagger(&db, &installed, None, None).as_ref(), Some(&lightest));
        assert_eq!(tagger(&db, &installed, Some("gone"), None).as_ref(), Some(&lightest));
        assert_eq!(tagger(&db, &installed, Some(&installed[0].id), None), Some(installed[0].id.clone()));
        assert_eq!(tagger(&db, &installed, Some("ext:a"), None).as_ref(), Some(&lightest));
        save(&db, service("http://one")).unwrap();
        assert_eq!(tagger(&db, &[], Some("ext:a"), None).as_deref(), Some("ext:a"));
        installed.iter_mut().for_each(|m| m.vision = false);
        assert_eq!(tagger(&db, &installed, None, None), None);

        // an Apple device: by its memory
        let mlx: Vec<_> = catalog::for_format("mlx").iter().map(of).collect();
        assert_eq!(tagger(&db, &mlx, None, Some(8)), Some(mlx[2].id.clone()), "4B from 7 GB");
        assert_eq!(tagger(&db, &mlx, None, Some(17)), Some(mlx[3].id.clone()));
        assert_eq!(tagger(&db, &mlx[..2], None, Some(17)), Some(mlx[0].id.clone()), "the recommended one is not installed: the first");
        drop(db);
        drop(lib);
        let _ = std::fs::remove_dir_all(dir);
    }
}
