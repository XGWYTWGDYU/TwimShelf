//! Download jobs.
use super::*;

/// Separates a failed job's reason code from its message in the error column.
const JOB_REASON_SEP: char = '\u{1f}';

/// (reason code, message) of a job's error column; errors written before reasons have none.
fn split_job_error(e: &str) -> (Option<String>, String) {
    match e.split_once(JOB_REASON_SEP) {
        Some((r, m)) if !r.is_empty() && r.bytes().all(|b| b.is_ascii_lowercase() || b == b'_') => (Some(r.to_string()), m.to_string()),
        _ => (None, e.to_string()),
    }
}

impl Store {
    /// Queues a URL, with no options (see `enqueue_job_with`).
    pub fn enqueue_job(&self, url: &str) -> rusqlite::Result<()> { self.enqueue_job_with(url, None) }

    /// Queues a link with its options (JSON). Every new request queues it again, also when an
    /// earlier request finished it: the request may differ (revive, folder, mark), and a link
    /// already in the library is settled without any network access. The epoch tells a worker
    /// that a link it already handled was asked for again.
    pub fn enqueue_job_with(&self, url: &str, opts: Option<&str>) -> rusqlite::Result<()> {
        if url.is_empty() { return Ok(()); }
        self.conn.execute("INSERT INTO job(url,status,updated,opts,epoch) VALUES(?1,'pending',unixepoch(),?2,1) ON CONFLICT(url) DO UPDATE SET status='pending', error=NULL, opts=excluded.opts, epoch=job.epoch+1, updated=unixepoch()", params![url, opts])?;
        Ok(())
    }

    /// Explicit pause/cancel survives process exit; increment epochs so in-flight workers
    /// cannot mark stopped jobs completed or failed afterwards.
    pub fn stop_jobs(&self, pause: bool) -> rusqlite::Result<usize> {
        self.conn.execute(if pause {
            "UPDATE job SET status='paused', epoch=epoch+1, error=NULL, updated=unixepoch() WHERE status='pending'"
        } else {
            "UPDATE job SET status='cancelled', epoch=epoch+1, error=NULL, updated=unixepoch() WHERE status IN ('pending','paused')"
        }, [])
    }

    pub fn resume_jobs(&self) -> rusqlite::Result<usize> {
        self.conn.execute("UPDATE job SET status='pending', epoch=epoch+1, updated=unixepoch() WHERE status='paused'", [])
    }

    pub fn paused_jobs(&self) -> rusqlite::Result<usize> {
        self.conn.query_row("SELECT count(*) FROM job WHERE status='paused'", [], |r| r.get(0))
    }

    pub fn pending_jobs(&self) -> rusqlite::Result<Vec<String>> {
        Ok(self.pending_jobs_epoch()?.into_iter().map(|(u, _, _)| u).collect())
    }

    /// Pending links with their request epoch and options.
    pub fn pending_jobs_epoch(&self) -> rusqlite::Result<Vec<(String, i64, Option<String>)>> {
        let mut st = self.conn.prepare("SELECT url, epoch, opts FROM job WHERE status='pending' ORDER BY rowid")?;
        let v = st.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?.collect();
        v
    }

    /// Finishes a link only if it was not asked for again meanwhile (then it stays pending).
    /// Returns false when the link was requested again meanwhile (a newer epoch): this run's
    /// result is then not counted, the newer request is.
    /// `error` is (reason code, message): kept in the error column as `reason` + U+001F + message,
    /// so the failure list can say why without a new column (an older app shows the text as is).
    pub fn finish_job_epoch(&self, url: &str, epoch: i64, error: Option<(&str, String)>) -> rusqlite::Result<bool> {
        use rusqlite::OptionalExtension;
        let now: Option<i64> = self.conn.query_row("SELECT epoch FROM job WHERE url=?1", [url], |r| r.get(0)).optional()?;
        if !now.map_or(false, |n| crate::rules::job_finishes(n, epoch)) { return Ok(false); }
        let error = error.map(|(reason, message)| format!("{reason}{JOB_REASON_SEP}{message}"));
        Ok(self.conn.execute("UPDATE job SET status=?2, error=?3, updated=unixepoch() WHERE url=?1 AND epoch=?4",
            params![url, if error.is_some() { "failed" } else { "done" }, error, epoch])? > 0)
    }

    /// A link's row in the queue: its status (pending, done, failed, paused, cancelled) and error.
    pub fn job_state(&self, url: &str) -> rusqlite::Result<Option<(String, Option<String>)>> {
        use rusqlite::OptionalExtension;
        self.conn.query_row("SELECT status, error FROM job WHERE url=?1", [url], |r| Ok((r.get(0)?, r.get::<_, Option<String>>(1)?.map(|e| split_job_error(&e).1)))).optional()
    }

    /// Failed links, newest first: (url, reason code, message, when it failed).
    pub fn failed_jobs(&self) -> rusqlite::Result<Vec<(String, Option<String>, String, i64)>> {
        let mut st = self.conn.prepare("SELECT url, error, updated FROM job WHERE status='failed' ORDER BY updated DESC, rowid DESC")?;
        let v = st.query_map([], |r| {
            let (reason, message) = split_job_error(&r.get::<_, Option<String>>(1)?.unwrap_or_default());
            Ok((r.get(0)?, reason, message, r.get::<_, Option<i64>>(2)?.unwrap_or(0)))
        })?.collect();
        v
    }

    /// Failed links back to pending (with their own options), all or these. Returns how many.
    pub fn retry_failed_jobs(&self, urls: Option<&[String]>) -> rusqlite::Result<usize> {
        self.on_failed_jobs("UPDATE job SET status='pending', error=NULL, epoch=epoch+1, updated=unixepoch() WHERE status='failed'", urls)
    }

    /// Failed links removed from the queue, all or these. Returns how many.
    pub fn forget_failed_jobs(&self, urls: Option<&[String]>) -> rusqlite::Result<usize> {
        self.on_failed_jobs("DELETE FROM job WHERE status='failed'", urls)
    }

    fn on_failed_jobs(&self, sql: &str, urls: Option<&[String]>) -> rusqlite::Result<usize> {
        match urls {
            None => self.conn.execute(sql, []),
            Some(urls) => self.atomic(|| {
                let mut st = self.conn.prepare(&format!("{sql} AND url=?1"))?;
                let mut n = 0;
                for u in urls { n += st.execute([u])?; }
                Ok(n)
            }),
        }
    }

    pub fn finish_job(&self, url: &str, error: Option<String>) -> rusqlite::Result<()> {
        self.conn.execute("UPDATE job SET status=?2, error=?3, updated=unixepoch() WHERE url=?1",
            params![url, if error.is_some() { "failed" } else { "done" }, error])?;
        Ok(())
    }
}
