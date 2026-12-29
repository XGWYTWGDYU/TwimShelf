//! Passing models from device to device, on request: nothing here happens by itself.
use super::*;
use crate::ai::models as store;

/// How long a model transfer may stay silent (no answer, no next chunk) before it is given up.
const MODEL_SILENCE: Duration = Duration::from_secs(60);

/// Waits for a peer's answer, for at most `MODEL_SILENCE`.
async fn silence_limited<T>(f: impl std::future::Future<Output = anyhow::Result<T>>) -> anyhow::Result<T> {
    tokio::time::timeout(MODEL_SILENCE, f).await.map_err(|_| anyhow!(tr!("sync.peerSilent")))?
}

/// A step of pulling a model from a peer: ends at once when the transfer is cancelled (not only
/// between chunks, as a peer that stops answering would otherwise hold the cancel back for as
/// long as it likes), and gives up after `MODEL_SILENCE`.
async fn model_wait<T>(f: impl std::future::Future<Output = anyhow::Result<T>>) -> anyhow::Result<T> {
    let cancelled = async { while !store::external_cancelled() { tokio::time::sleep(Duration::from_millis(100)).await; } };
    tokio::select! {
        biased;
        _ = cancelled => bail!(tr!("common.cancelled")),
        r = silence_limited(f) => r,
    }
}

impl SyncNode {
    /// Answers one model request: a list, or the files of one model.
    pub(super) async fn serve_models(&self, mut ch: Channel) -> anyhow::Result<()> {
        let dir = self.lib.models_dir();
        match ch.recv().await? {
            // every model here: the asking device keeps those of its own format (MLX on the Apple
            // devices, GGUF elsewhere)
            Msg::ListModels => ch.send(&Msg::Models { list: store::installed(&dir) }).await,
            Msg::FetchModel { id } => {
                let Ok(id) = store::checked_id(&id).map(str::to_string) else { return ch.send(&Msg::ModelError { message: tr!("models.badName").into() }).await };
                let mdir = dir.join(&id);
                if store::validate_dir(&mdir).is_err() { return ch.send(&Msg::ModelError { message: tr!("sync.noSuchModel").into() }).await; }
                let mut names: Vec<String> = std::fs::read_dir(&mdir)?.filter_map(|e| e.ok()).filter(|e| e.path().is_file())
                    .map(|e| e.file_name().to_string_lossy().into_owned()).filter(|n| store::is_wanted_file(n)).collect();
                names.sort();
                for n in names {
                    let mut f = tokio::fs::File::open(mdir.join(&n)).await?;
                    let size = f.metadata().await?.len();
                    ch.send(&Msg::ModelFile { name: n, size }).await?;
                    let mut buf = vec![0u8; CHUNK];
                    let mut left = size;
                    while left > 0 {
                        let k = f.read(&mut buf[..(CHUNK as u64).min(left) as usize]).await?;
                        if k == 0 { bail!("model file truncated"); }
                        ch.send_raw(&buf[..k]).await?;
                        left -= k as u64;
                    }
                }
                ch.send(&Msg::ModelEnd).await
            }
            _ => bail!("protocol: models"),
        }
    }

    /// Models installed on a peer (asks only; transfers nothing).
    pub async fn peer_models(&self, host: &str, port: u16) -> anyhow::Result<Vec<store::ModelInfo>> {
        let mut ch = self.connect_auth(host, port, "models").await?;
        silence_limited(ch.send(&Msg::ListModels)).await?;
        match silence_limited(ch.recv()).await? {
            Msg::Models { list } => Ok(list.into_iter().filter(|m| m.format == store::local_format()).collect()),
            _ => bail!("protocol: models"),
        }
    }

    /// Copies one model folder from a peer, validates it, then installs it. Progress is reported
    /// through the model-download status.
    pub async fn pull_model(&self, host: &str, port: u16, id: &str, label: &str, total: u64) -> anyhow::Result<()> {
        let operation = store::begin_external(label, total)?;
        self.pull_model_claimed(host, port, id, operation).await
    }

    pub(crate) async fn pull_model_claimed(&self, host: &str, port: u16, id: &str, operation: store::ModelOperation) -> anyhow::Result<()> {
        let r = self.pull_model_inner(host, port, id).await;
        operation.finish(&r);
        r
    }

    async fn pull_model_inner(&self, host: &str, port: u16, id: &str) -> anyhow::Result<()> {
        let id = store::checked_id(id)?.to_string();
        let dir = self.lib.models_dir();
        std::fs::create_dir_all(&dir)?;
        let staging = dir.join(store::staging_name(&format!("pull-{id}")));
        let _ = std::fs::remove_dir_all(&staging);
        std::fs::create_dir_all(&staging)?;
        let r: anyhow::Result<()> = async {
            let mut ch = model_wait(self.connect_auth(host, port, "models")).await?;
            model_wait(ch.send(&Msg::FetchModel { id: id.clone() })).await?;
            let mut done = 0u64;
            loop {
                match model_wait(ch.recv()).await? {
                    Msg::ModelFile { name, size } => {
                        if name.contains(['/', '\\', ':']) || name.contains("..") || !store::is_wanted_file(&name) { bail!(tr!("sync.badFileName", name = name)); }
                        let mut f = tokio::fs::File::create(staging.join(&name)).await?;
                        let mut left = size;
                        while left > 0 {
                            if store::external_cancelled() { bail!(tr!("common.cancelled")); }
                            let c = model_wait(ch.recv_raw()).await?;
                            if c.is_empty() || c.len() as u64 > left { bail!("protocol: invalid model chunk"); }
                            f.write_all(&c).await?;
                            left -= c.len() as u64;
                            done += c.len() as u64;
                            store::external_progress(done, &name);
                        }
                        f.sync_all().await?;
                    }
                    Msg::ModelEnd => break,
                    Msg::ModelError { message } => bail!(message),
                    _ => bail!("protocol: model"),
                }
            }
            let _account = self.account.lock().unwrap();
            ch.check()?;
            let _db = self.lib.db_at(ch.epoch)?;
            store::validate_dir(&staging)?;
            let dst = dir.join(&id);
            store::replace_dir(&staging, &dst)?;
            Ok(())
        }.await;
        if r.is_err() { let _ = std::fs::remove_dir_all(&staging); }
        r
    }

}
