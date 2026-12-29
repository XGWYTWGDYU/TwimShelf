//! The tag system: tags on media, mine and the models', their names and where they came from.
//!
//! `rules` decides (pure, model-checked), `store` keeps the rows and logs every change for the other
//! devices, and `Library` below is what the apps call. Nothing here asks a model anything: the queue
//! that does is `crate::tagging`, and it hands its answers over through `Library::apply_ai_tags`.
use crate::library::Library;
use crate::model::Origin;
use serde::Serialize;

pub mod rules;
mod store;
pub use store::TagCount;

/// An analysis's labels as the core accepts them (`apply_ai_tags_at`): at least one, and none
/// that is a fragment of a reply's syntax (`}`, `harley }`, `:`): a JSON or quoting character,
/// a control character, or nothing but ASCII punctuation. The apps' parsers refuse these
/// already (scripts/checks/ai_tags/cases.json); this keeps any caller from recording them.
pub fn check_ai_labels(labels: &[String]) -> anyhow::Result<()> {
    let labels: Vec<&str> = labels.iter().map(|l| l.trim()).filter(|l| !l.is_empty()).collect();
    if labels.is_empty() { anyhow::bail!(tr!("ai.noTags")); }
    let fragment = |l: &str| l.chars().any(|c| c.is_control() || "{}[]<>:\"\\`".contains(c))
        || l.chars().all(|c| c.is_ascii_punctuation() || c.is_whitespace());
    if labels.iter().any(|l| l.to_lowercase().chars().count() > 24 || fragment(l)) { anyhow::bail!(tr!("ai.badTags")); }
    Ok(())
}

#[derive(Debug, Serialize, Clone)]
pub struct TagView { pub label: String, pub origin: u8, /// AI models that proposed this tag.
    pub models: Vec<String> }

impl Library {
    /// Applies one model's labels to a media (see `rules::retag_plan`) and marks it analysed,
    /// atomically. `replace_old` drops unendorsed AI tags the model did not propose again.
    pub fn apply_ai_tags(&self, media_id: &str, model: &str, labels: &[String], replace_old: bool) -> anyhow::Result<()> {
        self.apply_ai_tags_at(self.epoch(), media_id, model, labels, replace_old)
    }

    pub fn apply_ai_tags_at(&self, epoch: u64, media_id: &str, model: &str, labels: &[String], replace_old: bool) -> anyhow::Result<()> {
        // what a model says is a result only as real tags: nothing, or pieces of its own syntax,
        // is a failed analysis (the app counts it as one), never tags and never `AiDone`
        check_ai_labels(labels)?;
        let db = self.db_at(epoch)?;
        if db.media_row(media_id)?.is_none() || db.trash_reg(media_id)?.state != crate::rules::LIVE {
            anyhow::bail!(tr!("library.mediaGone"));
        }
        let tx = db.conn().unchecked_transaction()?;
        db.retag(media_id, model, labels, replace_old)?;
        tx.commit()?;
        Ok(())
    }

    pub fn tag(&self, media_id: &str, label: &str, origin: Origin) -> anyhow::Result<()> {
        Ok(self.db().tag_media(media_id, label, origin)?)
    }

    /// Renames (or merges) a tag everywhere, atomically; see `Store::rename_tag`.
    pub fn rename_tag(&self, from: &str, to: &str) -> anyhow::Result<String> {
        let db = self.db();
        let tx = db.conn().unchecked_transaction()?;
        let n = db.rename_tag(from, to)?;
        tx.commit()?;
        drop(db);
        self.diag("rename_tag", serde_json::json!({ "renames_active": self.db().renames()?.len() }));
        Ok(n)
    }

    pub fn untag(&self, media_id: &str, label: &str) -> anyhow::Result<()> {
        Ok(self.db().untag_media(media_id, label)?)
    }

}

#[cfg(test)]
mod tests {
    use super::*;

    /// A model's nonsense is refused before anything is written: no tags, no source, no AiDone.
    #[test]
    fn an_analysis_without_real_tags_is_refused() {
        let ok = |v: &[&str]| check_ai_labels(&v.iter().map(|s| s.to_string()).collect::<Vec<_>>()).is_ok();
        assert!(ok(&["猫", "室内"]) && ok(&["c++", "3d", "初音 miku", "😺", "mac外国语"]));
        assert!(!ok(&[]) && !ok(&["  "]));
        assert!(check_ai_labels(&["猫".repeat(24)]).is_ok());
        assert!(check_ai_labels(&["猫".repeat(25)]).is_err());
        for bad in ["\u{7d}", ":", "harley \u{7d}", "mactw \u{7d}", "[猫]", "a\u{7}b", "..."] { assert!(!ok(&["猫", bad]), "{bad}"); }
        let d = std::env::temp_dir().join(format!("tl-badtags-{}", rand::random::<u64>()));
        let lib = Library::open(&d).unwrap();
        let e = lib.apply_ai_tags_at(lib.epoch(), "missing", "m", &["\u{7d}".into()], false).unwrap_err();
        assert_eq!(e.to_string(), tr!("ai.badTags").to_string());
        let e = lib.apply_ai_tags_at(lib.epoch(), "missing", "m", &[], false).unwrap_err();
        assert_eq!(e.to_string(), tr!("ai.noTags").to_string());
        std::fs::remove_dir_all(&d).unwrap();
    }

}
