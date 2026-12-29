//! What runs in the background, one card per kind of work, for the panel the apps show it in:
//! downloads, a model's download, tagging, sync, an import. The rules are here (when a card comes
//! and goes, how far it is, how it ended, which picture it shows); the words are each app's.
use crate::ai::models::ModelDownloadStatus;
use crate::download::DownloadStatus;
use crate::import::ImportProgress;
use crate::sync::{SyncStatus, Transfer};
use crate::tagging::Status as TaggingStatus;
use serde::Serialize;
use std::sync::Mutex;
use std::time::{Duration, Instant};

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct Card {
    /// running, succeeded, partial, failed, cancelled, paused; ended: the work is over and it is not
    /// known how (a sync: its page says it).
    pub state: &'static str,
    /// 0…1; none while it cannot be told. A stopped worker is no proof of success: only an explicit
    /// success fills the bar.
    pub progress: Option<f64>,
    /// The media being worked on (absolute path).
    pub preview: Option<String>,
    pub preview_is_video: bool,
    #[serde(flatten)] pub work: Work,
}

/// The numbers for the app's words.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(tag = "kind", rename_all = "lowercase")]
pub enum Work {
    Download { done: usize, skipped: usize, failed: usize, total: usize, active: usize },
    Model { repo: String, done_bytes: u64, total_bytes: u64, verifying: bool, error: Option<String> },
    Tagging { title: String, done: i64, total: i64 },
    /// `receiving`: files are coming in: how many are here and how many are left, and how much of the
    /// one arriving (percent; told for a large one only). `trouble`: a device could not be synced;
    /// `last_sync`: when one last was (Unix seconds, 0: never).
    Sync { receiving: Option<Receiving>, trouble: bool, last_sync: i64 },
    Importing { waiting: bool, folders_done: usize, folders_total: usize, files_done: usize, issues: usize },
}

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct Receiving { pub received: u64, pub total: u64, pub left: u64, pub bytes: u64, pub total_bytes: u64, pub left_bytes: u64, pub current_percent: Option<u32> }

/// What the parts of the core say about themselves.
#[derive(Default)]
pub struct Now {
    pub download: DownloadStatus,
    pub model: Option<ModelDownloadStatus>,
    pub tagging: TaggingStatus,
    pub sync: Option<SyncStatus>,
    pub import: ImportProgress,
}

/// A card stays at least two seconds, so it is never gone before it can be read; work that ends
/// sooner shows how it ended for the rest of that time, and at least a moment.
const AT_LEAST: Duration = Duration::from_millis(2000);
const ENDED_FOR: Duration = Duration::from_millis(1200);

const KINDS: usize = 5;
#[derive(Default)]
pub struct Panel { cards: [Option<Shown>; KINDS] }
struct Shown { last: Card, since: Instant, until: Option<Instant> }

static PANEL: Mutex<Option<Panel>> = Mutex::new(None);
/// The cards to show now.
pub fn cards(now: Now) -> Vec<Card> { PANEL.lock().unwrap_or_else(|e| e.into_inner()).get_or_insert_with(Panel::default).at(Instant::now(), &now) }

fn is_video(path: &str) -> bool { path.rsplit('.').next().is_some_and(|e| ["mp4", "mov", "m4v", "webm"].contains(&e.to_ascii_lowercase().as_str())) }
fn part(done: f64, total: f64) -> Option<f64> { (total > 0.0).then(|| (done / total).clamp(0.0, 1.0)) }
fn card(state: &'static str, progress: Option<f64>, preview: Option<String>, work: Work) -> Card {
    Card { state, progress, preview_is_video: preview.as_deref().is_some_and(is_video), preview, work }
}

impl Now {
    /// The work of one kind, running or as it was left; none: nothing is known of it.
    fn work(&self, kind: usize) -> Option<(bool, Card)> {
        Some(match kind {
            0 => {
                let d = &self.download;
                let handled = d.done + d.skipped + d.failed;
                let state = if d.running { "running" } else if d.paused > 0 { "paused" } else { outcome(&d.outcome) };
                (d.running, card(state, part(handled as f64, d.total as f64), d.recent.back().cloned(),
                    Work::Download { done: d.done, skipped: d.skipped, failed: d.failed, total: d.total, active: d.active.len() }))
            }
            1 => {
                let m = self.model.as_ref()?;
                let state = if m.running { "running" } else if m.finished { "succeeded" } else if m.error.as_deref() == Some(&tr!("common.cancelled")) { "cancelled" } else { "failed" };
                let progress = part(m.done_bytes as f64, m.total_bytes as f64).filter(|_| !(m.running && m.verifying));
                (m.running, card(state, progress, None,
                    Work::Model { repo: m.repo.clone(), done_bytes: m.done_bytes, total_bytes: m.total_bytes, verifying: m.verifying, error: m.error.clone() }))
            }
            2 => {
                let t = &self.tagging;
                let state = if t.paused { "paused" } else if t.running { "running" } else { outcome(t.outcome) };
                let mut c = card(state, part(t.done as f64, t.total as f64), t.path.clone(), Work::Tagging { title: t.title.clone(), done: t.done, total: t.total.max(t.done) });
                c.preview_is_video = t.kind.as_deref() == Some("video");
                // (paused: the card goes, as the settings say it)
                (t.running && !t.paused, c)
            }
            3 => {
                let s = self.sync.as_ref()?;
                let t = s.receiving.as_ref().filter(|t| t.total > 0);
                let running = s.syncing > 0;
                (running, card(if running { "running" } else { "ended" }, t.and_then(received), t.and_then(|t| t.last_path.clone()), Work::Sync {
                    receiving: t.map(Receiving::of),
                    trouble: !s.failed.is_empty() || s.peers.iter().any(|p| p.last_error.is_some()),
                    last_sync: s.peers.iter().map(|p| p.last_sync as i64).max().unwrap_or(0),
                }))
            }
            _ => {
                let i = &self.import;
                (i.running, card(if i.running { "running" } else { outcome(&i.outcome) }, part(i.folders_done as f64, i.folders_total as f64), i.current.clone(),
                    Work::Importing { waiting: i.waiting, folders_done: i.folders_done, folders_total: i.folders_total, files_done: i.files_done, issues: i.issues }))
            }
        })
    }
}

fn outcome(o: &str) -> &'static str {
    ["succeeded", "partial", "failed", "cancelled", "paused"].into_iter().find(|k| *k == o).unwrap_or("ended")
}

fn received(t: &Transfer) -> Option<f64> {
    if t.total_bytes > 0 { return part(t.bytes as f64, t.total_bytes as f64); }
    let arriving = if t.current_size > 0 { t.current_done as f64 / t.current_size as f64 } else { 0.0 };
    part(t.received as f64 + arriving, t.total as f64)
}
impl Receiving {
    fn of(t: &Transfer) -> Receiving {
        Receiving {
            received: t.received, total: t.total, left: t.total.saturating_sub(t.received), bytes: t.bytes, total_bytes: t.total_bytes, left_bytes: t.total_bytes.saturating_sub(t.bytes),
            current_percent: (t.current_size > 8_000_000).then(|| (t.current_done as f64 * 100.0 / t.current_size as f64) as u32),
        }
    }
}

impl Panel {
    pub fn at(&mut self, now: Instant, what: &Now) -> Vec<Card> {
        let (mut running, mut ended) = (vec![], vec![]);
        for (kind, slot) in self.cards.iter_mut().enumerate() {
            let work = what.work(kind);
            if let Some((true, c)) = work {
                let since = slot.as_ref().filter(|s| s.until.is_none()).map_or(now, |s| s.since);
                *slot = Some(Shown { last: c.clone(), since, until: None });
                running.push(c);
                continue;
            }
            let Some(s) = slot else { continue };
            let until = *s.until.get_or_insert_with(|| (s.since + AT_LEAST).max(now + ENDED_FOR));
            if now >= until { *slot = None; continue; }
            // how it ended, with the last picture it was on
            let mut c = work.map_or_else(|| Card { state: "ended", ..s.last.clone() }, |(_, c)| c);
            if c.preview.is_none() { c.preview = s.last.preview.clone(); c.preview_is_video = s.last.preview_is_video; }
            if let Work::Sync { .. } = c.work { c.progress = None; } else { c.progress = if c.state == "succeeded" { Some(1.0) } else { c.progress.or(s.last.progress) }; }
            ended.push(c);
        }
        running.append(&mut ended);
        running
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn download(running: bool, outcome: &str) -> Now {
        Now { download: DownloadStatus { running, outcome: outcome.into(), total: 4, done: 1, failed: 1, recent: ["/a.MP4".to_string()].into(), ..Default::default() }, ..Default::default() }
    }

    #[test]
    fn a_card_can_be_read_and_then_goes() {
        let (mut p, t) = (Panel::default(), Instant::now());
        let ms = |n: u64| t + Duration::from_millis(n);
        assert!(p.at(t, &download(false, "succeeded")).is_empty(), "what ended before it was seen is not shown");
        let c = &p.at(t, &download(true, "running"))[0];
        assert_eq!((c.state, c.progress, c.preview_is_video), ("running", Some(0.5), true));
        // over at once: two seconds in all
        let c = &p.at(ms(100), &download(false, "partial"))[0];
        assert_eq!((c.state, c.progress), ("partial", Some(0.5)));
        assert_eq!(p.at(ms(1900), &download(false, "partial")).len(), 1);
        assert!(p.at(ms(2000), &download(false, "partial")).is_empty());
        // a long one: a moment more
        p.at(ms(3000), &download(true, "running"));
        assert_eq!(p.at(ms(9000), &download(false, "succeeded"))[0].progress, Some(1.0));
        assert_eq!(p.at(ms(10_100), &download(false, "succeeded")).len(), 1);
        assert!(p.at(ms(10_200), &download(false, "succeeded")).is_empty());
    }

    #[test]
    fn work_that_starts_again_is_running_again() {
        let (mut p, t) = (Panel::default(), Instant::now());
        p.at(t, &download(true, "running"));
        p.at(t + Duration::from_secs(5), &download(false, "cancelled"));
        assert_eq!(p.at(t + Duration::from_secs(6), &download(true, "running"))[0].state, "running");
        assert_eq!(p.at(t + Duration::from_millis(6100), &download(false, "succeeded")).len(), 1);
        assert_eq!(p.at(t + Duration::from_millis(7900), &download(false, "succeeded")).len(), 1, "its two seconds count from its new start");
    }

    #[test]
    fn a_paused_download_or_tagging_says_so() {
        let (mut p, t) = (Panel::default(), Instant::now());
        let tag = |running, paused, outcome| Now { tagging: TaggingStatus { running, paused, outcome, title: "m".into(), done: 3, total: 2, kind: Some("video".into()), ..Default::default() }, ..Default::default() };
        let c = &p.at(t, &tag(true, false, "running"))[0];
        assert_eq!((c.state, &c.work, c.preview_is_video), ("running", &Work::Tagging { title: "m".into(), done: 3, total: 3 }, true));
        assert_eq!(p.at(t, &tag(true, true, "running"))[0].state, "paused");
        p.at(t, &download(true, "running"));
        let mut paused = download(false, "paused");
        paused.download.paused = 2;
        assert!(p.at(t, &paused).iter().any(|c| c.state == "paused" && matches!(c.work, Work::Download { .. })));
    }

    #[test]
    fn what_is_received_is_measured_in_bytes_when_they_are_known() {
        let t = Transfer { received: 1, total: 4, current_size: 10_000_000, current_done: 5_000_000, ..Default::default() };
        assert_eq!(received(&t), Some(0.375));
        assert_eq!(Receiving::of(&t).current_percent, Some(50));
        assert_eq!(received(&Transfer { total_bytes: 100, bytes: 120, ..t }), Some(1.0));
    }

    #[test]
    fn a_model_download_that_was_cancelled_did_not_fail() {
        let (mut p, t) = (Panel::default(), Instant::now());
        let m = |running, error: Option<String>| Now { model: Some(ModelDownloadStatus { repo: "a/b".into(), running, total_bytes: 10, done_bytes: 5, file: String::new(), error, finished: false, ..Default::default() }), ..Default::default() };
        p.at(t, &m(true, None));
        assert_eq!(p.at(t, &m(false, Some(tr!("common.cancelled")))) [0].state, "cancelled");
        assert_eq!(p.at(t, &m(false, Some("x".into())))[0].state, "failed");
    }
}
