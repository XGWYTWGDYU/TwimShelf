import { Fragment, useEffect, useState } from 'react';
import {
  L, type AiFailure, type DiscoveredPeer, type DiscoveryStatus,
  type ModelDownloadStatus, type ModelInfo, type SyncStatus,
} from '@twimshelf/core';
import { ChevronDown, Network, TriangleAlert } from 'lucide-react';
import { Button, Dialog, TextField, Toggle } from '../../components/ui';
import { change, errorText, LoadState, useTask } from '../../components/libraryControls';
import { alertMessage, choose } from '../../components/pickers';
import { core } from '../../lib/core';
import { useAsync, useInterval, useStore } from '../../lib/hooks';
import { libraryVersion } from '../../lib/library';
import {
  activeTagger, autoTag, checkService, defaultPrompt, deleteModel, externalModels, idleOnly, idleUnknown,
  checkAutoTagging, getPrompt, localAIInfo, modelTitle, promptFields, runTagging, saveModel, savePrompt, selectTagger,
  pauseTagging, setAuto, setIdleOnly, stopTagging, tagging, testModel, unloadLocalModels, type CudaInfo, type ExternalModel, type Prompt,
} from './aiTagging';
import { MODEL_SOURCES, ModelProgress } from './ModelHubPage';
import { readSecret, size } from './serverFiles';
import {
  ActivityRow, Banner, Card, CardRow, IconTile, PlaceholderEditor,
  PopupSelect, RowDivider, SectionGroup, SegmentedControl, settings, SettingsScreen, ToggleRow,
} from './settingsControls';

export { ModelProgress };

type PromptFieldKey = typeof promptFields[number];

function hostOf(rawUrl: string): string {
  try {
    const u = new URL(rawUrl.includes('://') ? rawUrl : `http://${rawUrl}`);
    return u.host;
  } catch {
    return rawUrl;
  }
}

function isLocalUrl(rawUrl: string): boolean {
  const h = hostOf(rawUrl).toLowerCase();
  return h.startsWith('127.0.0.1') || h.startsWith('localhost') || h.startsWith('192.168.') || h.startsWith('10.') || h.endsWith('.local');
}

export default function AIPage() {
  const version = useStore(libraryVersion);
  const selected = useStore(activeTagger);
  const automatic = useStore(autoTag);
  const idle = useStore(idleOnly);
  const noIdleTime = useStore(idleUnknown);
  const activity = useStore(tagging);
  const models = useAsync(externalModels, [version]);
  const counts = useAsync(() => core.read<[number, number]>(core.b.tl_ai_counts()), [version, activity.done, activity.running]);
  const failures = useAsync(() => core.read<AiFailure[]>(core.b.tl_ai_failures()), [version, activity.running]);
  const status = useAsync(() => core.read<ModelDownloadStatus | null>(core.b.tl_model_status()), []);
  const source = useAsync(() => core.read<string>(core.b.tl_model_source()), []);
  const localAI = useAsync(localAIInfo, [status.data?.repo, status.data?.running]);
  const installed = useAsync(
    () => core.read<ModelInfo[]>(core.b.tl_models_installed()),
    [version, status.data?.repo, status.data?.finished],
  );
  // a model that came in starts tagging (and becomes the tagger when there is none)
  useEffect(() => { if (installed.data) checkAutoTagging(); }, [installed.data]);
  const syncState = useAsync(async () => {
    const [s, d] = await Promise.all([
      core.read<SyncStatus>(core.b.tl_sync_status()).catch(() => null),
      core.read<DiscoveryStatus>(core.b.tl_discovery_status()).catch(() => null),
    ]);
    return { s, d };
  }, [version]);

  const [expanded, setExpanded] = useState<Set<string>>(() => new Set());
  const [externalTests, setExternalTests] = useState<Record<string, string>>({});
  const [edit, setEdit] = useState<{ model: ExternalModel; isNew: boolean }>();
  const [remoteState, setRemoteState] = useState<'idle' | 'loading' | 'done' | 'error'>('idle');
  const [remoteModels, setRemoteModels] = useState<{ peer: DiscoveredPeer; info: ModelInfo }[]>([]);
  const [remoteError, setRemoteError] = useState<string>();
  const task = useTask();

  useInterval(status.reload, status.loading ? null : 1600);

  const localSupported = !!localAI.data?.supported;
  const localList = (installed.data ?? []).filter((m) => m.format === 'gguf');
  const localTaggers = localSupported ? localList.filter((m) => m.vision) : [];
  const modelList = models.data ?? [];
  const taggerOptions = [
    ...localTaggers.map((m) => ({ id: m.id, title: m.repo || m.id })),
    ...modelList.map((m) => ({ id: m.id, title: modelTitle(m) })),
  ];
  const activeChoice = taggerOptions.find((candidate) => candidate.id === selected);
  const [done = 0, total = 0] = counts.data ?? [0, 0];

  const toggleExpand = (id: string) => {
    setExpanded((prev) => {
      const next = new Set(prev);
      if (next.has(id)) next.delete(id);
      else next.add(id);
      return next;
    });
  };

  async function retagAllFlow(forcedModelId?: string) {
    if (!taggerOptions.length) return;
    let targetId = forcedModelId ?? activeChoice?.id ?? taggerOptions[0].id;
    if (!forcedModelId && taggerOptions.length > 1) {
      const idx = await choose(
        L('models.retagAll'),
        L('models.retagAll.message'),
        taggerOptions.map((m) => m.title),
      );
      if (idx == null) return;
      targetId = taggerOptions[idx].id;
    }
    const modeIdx = await choose(
      L('models.retag.oldTitle'),
      L('models.retag.oldMessage'),
      [L('models.retag.keep'), L('models.retag.replace')],
    );
    if (modeIdx == null) return;
    void runTagging({ retag: true, replace: modeIdx === 1, modelId: targetId });
  }

  async function runInlineTest(e: ExternalModel) {
    const title = modelTitle(e);
    setExternalTests((prev) => ({ ...prev, [e.id]: L('models.testing', title) }));
    try {
      const tags = await testModel(e, '', false);
      const text = L('models.testOK') + (tags.length === 0 ? L('models.external.noTags') : tags.join(L('list.separator')));
      setExternalTests((prev) => ({ ...prev, [e.id]: text }));
    } catch (err) {
      const msg = L((err as Error)?.message ?? 'common.notDone');
      setExternalTests((prev) => ({ ...prev, [e.id]: L('models.testFailed') + msg }));
    }
  }

  async function confirmDeleteExternal(e: ExternalModel) {
    const ok = await choose(
      L('models.external.delete.title', modelTitle(e)),
      L('models.external.delete.message'),
      [L('common.delete')],
      { destructive: true },
    );
    if (ok == null) return;
    await task.run(async () => {
      await change(deleteModel(e));
      if (e.id === selected) selectTagger('');
    });
  }

  async function confirmDeleteLocal(m: ModelInfo) {
    const title = m.repo || m.id;
    const ok = await choose(
      L('models.delete.title', title),
      L('models.delete.message'),
      [L('common.delete')],
      { destructive: true },
    );
    if (ok == null) return;
    await task.run(async () => {
      if (m.id === selected) { stopTagging(false); selectTagger(''); }
      await unloadLocalModels();
      await change(core.read(core.b.tl_model_delete(m.id)));
    });
  }

  async function queryRemoteModels() {
    const acct = syncState.data?.s?.account_id;
    const peers = (syncState.data?.d?.peers ?? []).filter((p) => p.account === acct && p.host && p.port);
    if (!peers.length) {
      setRemoteModels([]);
      setRemoteState('done');
      return;
    }
    setRemoteState('loading');
    setRemoteError(undefined);
    const have = new Set((installed.data ?? []).map((m) => m.id));
    const found: { peer: DiscoveredPeer; info: ModelInfo }[] = [];
    const errs: string[] = [];
    let anyOk = false;
    for (const p of peers) {
      try {
        const list = await core.read<ModelInfo[]>(core.b.tl_sync_peer_models(p.host!, p.port!));
        anyOk = true;
        for (const infoItem of list) {
          if (!have.has(infoItem.id) && !found.some((f) => f.info.id === infoItem.id)) {
            found.push({ peer: p, info: infoItem });
          }
        }
      } catch (e) {
        errs.push(L('format.labelValue', p.name, L((e as Error)?.message ?? 'common.notDone')));
      }
    }
    setRemoteModels(found);
    if (anyOk) {
      setRemoteState('done');
    } else {
      setRemoteError(errs.join(L('list.semicolon')));
      setRemoteState('error');
    }
  }

  const failList = failures.data ?? [];
  const failReasons = [...failList.reduce((map, f) => {
    map.set(f.reason, (map.get(f.reason) ?? 0) + 1);
    return map;
  }, new Map<string, number>()).entries()].sort((a, b) => b[1] - a[1]);

  const dl = status.data;
  // paused, nothing runs, and the card is the way back
  const tagRun = activity.running || activity.paused;
  const anyRunning = tagRun || !!dl?.running;

  return (
    <SettingsScreen title={L('common.aiModels')}>
      {anyRunning && (
        <Card tint="accent" spacing={14}>
          {tagRun && (
            <ActivityRow
              kind="tagging"
              title={L('ai.activity.new', activity.modelName || activeChoice?.title || L('models.tagging'))}
              detail={(activity.paused ? `${L('activity.paused')} · ` : '') + (activity.total > 0 ? `${activity.done} / ${Math.max(activity.total, activity.done)}` : L('web.ai.processed', activity.done))}
              progress={activity.total > 0 ? activity.done / Math.max(activity.total, activity.done) : (total > 0 ? done / total : undefined)}
              previewPath={activity.currentPath}
              previewIsVideo={activity.currentKind === 'video'}
            />
          )}
          {dl?.running && (
            <ActivityRow
              kind="model"
              title={L(dl.repo === CUDA ? 'cuda.downloading' : 'activity.downloadingModel', dl.repo)}
              detail={
                dl.verifying
                  ? L('models.verifying')
                  : dl.total_bytes
                    ? `${size(dl.done_bytes)} / ${size(dl.total_bytes)}`
                    : L('models.connecting')
              }
              progress={dl.total_bytes ? dl.done_bytes / dl.total_bytes : undefined}
            />
          )}
          <div style={{ display: 'flex', justifyContent: 'flex-end', gap: 8 }}>
            {tagRun && <>
              <Button onClick={() => pauseTagging(!activity.paused)}>{activity.paused ? L('models.tagging.continue') : L('common.pause')}</Button>
              <Button onClick={() => stopTagging()}>{L('models.stopTagging')}</Button>
            </>}
            {dl?.running && (
              <Button disabled={task.busy} onClick={() => void task.run(async () => {
                await core.b.tl_model_cancel();
                status.reload();
              })}>{L('models.cancelDownload')}</Button>
            )}
          </div>
        </Card>
      )}

      {/* tagging, as a plain list of rows (Claude's settings) */}
      <SectionGroup title={L('models.tagging')}>
        <Card>
          <ToggleRow
            title={L('models.autoTag')}
            detail={L('models.analysedCount', done, total)}
            checked={automatic}
            disabled={!activeChoice}
            onChange={(v) => {
              setAuto(v);
              if (v) void runTagging();
              else stopTagging();
            }}
          />
          <RowDivider />
          {idle !== null && <>
            <ToggleRow
              title={L('models.idleOnly')}
              detail={L(idle && noIdleTime ? 'models.idleOnly.unknown' : 'models.idleOnly.detail')}
              checked={idle}
              disabled={!activeChoice || !automatic}
              onChange={setIdleOnly}
            />
            <RowDivider />
          </>}
          <CardRow
            title={L('models.tagger')}
            trailing={!taggerOptions.length ? <span>{L('common.notInstalled')}</span> : (
              <PopupSelect
                label={L('models.tagger')}
                value={activeChoice?.id ?? ''}
                disabled={activity.running}
                options={[
                  ...(activeChoice ? [] : [{ value: '', label: L('common.notChosen') }]),
                  ...taggerOptions.map((entry) => ({ value: entry.id, label: entry.title })),
                ]}
                onChange={(id) => {
                  selectTagger(id);
                  if (id && automatic) void runTagging();
                }}
              />
            )}
          />
          {activity.error && (
            <>
              <RowDivider />
              <CardRow
                title={L('models.error')}
                detail={L(activity.error)}
                trailing={<Button onClick={() => void runTagging()}>{L('models.retry')}</Button>}
              />
            </>
          )}
          {failList.length > 0 && (
            <>
              <RowDivider />
              <CardRow
                title={L('models.failures')}
                detail={failReasons.slice(0, 2).map(([r, n]) => L('models.failures.group', n, L(r))).join(L('list.semicolon'))}
                trailing={(
                  <>
                    <Button
                      onClick={() => {
                        const lines = failList.slice(0, 30).map((f) => L('models.failure.line', f.media_id.slice(0, 12), f.attempts, L(f.reason)));
                        if (failList.length > 30) lines.push(L('models.failures.more', failList.length - 30));
                        void alertMessage(L('models.failures.title'), lines.join('\n') + L('models.failures.footer'));
                      }}>
                      {L('common.detailsEllipsis')}
                    </Button>
                    <Button
                      disabled={task.busy || activity.running}
                      onClick={() => void task.run(async () => {
                        await change(core.read(core.b.tl_ai_failures_clear()));
                        failures.reload();
                        void runTagging();
                      })}>
                      {L('models.retry')}
                    </Button>
                  </>
                )}
              />
            </>
          )}
          {taggerOptions.length > 0 && (
            <>
              <RowDivider />
              <CardRow
                title={L('models.retagAll')}
                detail={L('models.retagAll.message')}
                trailing={(
                  <>
                    {!activity.running && activeChoice && (
                      <Button onClick={() => void runTagging()}>{L('web.ai.tagNow')}</Button>
                    )}
                    <Button disabled={activity.running} onClick={() => void retagAllFlow()}>{L('models.retagAll.button')}</Button>
                  </>
                )}
              />
            </>
          )}
        </Card>
      </SectionGroup>

      {localAI.data?.cuda && (
        <CudaCard info={localAI.data.cuda} download={dl} onChange={() => { status.reload(); localAI.reload(); }} />
      )}

      <SectionGroup
        title={L('models.installed', installed.data?.length ?? 0)}
        note={localSupported && localAI.data?.devices ? localAI.data.devices : L('web.ai.local')}>
        {!installed.data || installed.error ? (
          <LoadState error={installed.error} reload={installed.reload} />
        ) : (
          <Card>
            {!installed.data.length && <CardRow title={L('models.noneInstalled')} />}
            {installed.data.map((item, i) => {
              const open = expanded.has(item.id);
              // (only a vision model runs here: search by meaning is the Apple apps' alone)
              const isDefault = item.vision && item.id === selected;
              const runnable = localSupported && item.format === 'gguf' && item.vision;
              return (
                <Fragment key={item.id}>
                  {i > 0 && <RowDivider />}
                  <ExpanderRow
                    title={item.repo || item.id}
                    detail={(isDefault ? L('models.defaultPrefix') : '') + size(item.bytes)}
                    open={open}
                    disabled={!item.vision}
                    onClick={() => toggleExpand(item.id)} />
                  {open && (
                    <>
                      <InlinePromptEditor modelId={item.id} onRetag={() => void retagAllFlow(runnable ? item.id : undefined)} />
                      {runnable && !isDefault && (
                        <>
                          <RowDivider />
                          <ActionRow title={L('models.setDefaultTagger')} disabled={activity.running}
                            onClick={() => { selectTagger(item.id); if (automatic) void runTagging(); }} />
                        </>
                      )}
                      <RowDivider />
                      <ActionRow title={L('common.delete')} danger onClick={() => void confirmDeleteLocal(item)} />
                    </>
                  )}
                </Fragment>
              );
            })}
          </Card>
        )}
      </SectionGroup>

      <SectionGroup title={L('models.external')} note={L('web.ai.browser')}>
        {!models.data || models.error ? (
          <LoadState error={models.error} reload={models.reload} />
        ) : (
          <Card>
            {models.data.map((e) => {
              const isDef = e.id === selected;
              const open = expanded.has(e.id);
              const local = isLocalUrl(e.url);
              const testRes = externalTests[e.id];
              return (
                <Fragment key={e.id}>
                  <ExpanderRow
                    title={modelTitle(e)}
                    detail={(isDef ? L('models.defaultPrefix') : '') + (local ? L('models.external.local') : L('models.external.cloud'))}
                    open={open}
                    onClick={() => toggleExpand(e.id)} />
                  {open && (
                    <>
                      <InlinePromptEditor modelId={e.id} onRetag={() => void retagAllFlow(e.id)} />
                      {!isDef && (
                        <>
                          <RowDivider />
                          <ActionRow title={L('models.setDefaultTagger')} disabled={activity.running}
                            onClick={() => { selectTagger(e.id); if (automatic) void runTagging(); }} />
                        </>
                      )}
                      <RowDivider />
                      <CardRow
                        title={L('models.external.connection')}
                        detail={hostOf(e.url)}
                        trailing={<Button disabled={activity.running} onClick={() => setEdit({ model: e, isNew: false })}>{L('common.editEllipsis')}</Button>} />
                      <RowDivider />
                      <CardRow
                        title={L('models.test')}
                        detail={testRes}
                        trailing={<Button onClick={() => void runInlineTest(e)}>{L('models.test')}</Button>} />
                      <RowDivider />
                      <ActionRow title={L('common.deleteEllipsis')} danger disabled={activity.running} onClick={() => void confirmDeleteExternal(e)} />
                    </>
                  )}
                  <RowDivider />
                </Fragment>
              );
            })}
            <ActionRow
              title={L('models.addExternalEllipsis')}
              onClick={() => setEdit({
                model: { id: `ext:${crypto.getRandomValues(new Uint32Array(4)).join('-')}`, name: '', url: '', model: '' },
                isNew: true,
              })} />
          </Card>
        )}
      </SectionGroup>

      <SectionGroup title={L('models.available')}>
        <Card>
          <CardRow
            title={L('hub.title')}
            detail={L('hub.entry.detail')}
            trailing={<Button onClick={() => settings('model-hub')}>{L('hub.open')}</Button>}
          />
          <RowDivider />
          <CardRow
            title={L('models.source')}
            detail={L('models.source.footer')}
            trailing={
              <SegmentedControl
                value={source.data ?? 'huggingface'}
                onChange={(v) => void core.read(core.b.tl_set_model_source(v)).then(source.reload, source.reload)}
                options={MODEL_SOURCES}
              />
            }
          />
        </Card>
      </SectionGroup>

      {syncState.data?.s?.account_id && (
        <SectionGroup title={L('models.peers.title')} footer={L('models.appleOnly')}>
          <Card>
            {remoteState === 'loading' ? (
              <CardRow title={L('models.peers.querying')} />
            ) : remoteModels.length === 0 ? (
              <CardRow title={remoteError ?? (remoteState === 'done' ? L('models.peers.nothing') : L('models.peers.tap'))} />
            ) : null}
            {remoteModels.map((r, i) => (
              <Fragment key={r.info.id}>
                {(i > 0 || remoteState === 'loading') && <RowDivider />}
                <CardRow
                  title={r.info.repo || r.info.id}
                  detail={`${r.peer.name} · ${size(r.info.bytes)}`}
                  trailing={
                    <Button
                      disabled={task.busy}
                      onClick={() => void task.run(async () => {
                        await core.read(
                          core.b.tl_sync_pull_model(
                            r.peer.host!,
                            r.peer.port!,
                            r.info.id,
                            L('sync.model.from', r.info.repo || r.info.id, r.peer.name),
                            r.info.bytes,
                          ),
                        );
                        setRemoteModels((prev) => prev.filter((x) => x.info.id !== r.info.id));
                        status.reload();
                      })}>
                      {L('models.pull')}
                    </Button>
                  }
                />
              </Fragment>
            ))}
            <RowDivider />
            <ActionRow title={L('models.peers.query')} disabled={remoteState === 'loading'} onClick={() => void queryRemoteModels()} />
          </Card>
        </SectionGroup>
      )}

      {edit && (
        <ExternalModelEditor
          initial={edit.model}
          isNew={edit.isNew}
          onClose={() => setEdit(undefined)}
        />
      )}
    </SettingsScreen>
  );
}

/** The name the core gives the download of CUDA (core/src/ai/cuda.rs). */
const CUDA = 'NVIDIA CUDA';

/** CUDA for the NVIDIA card: its download, what it is doing, and its removal. */
function CudaCard({ info, download, onChange }: {
  info: CudaInfo; download: ModelDownloadStatus | null | undefined; onChange: () => void;
}) {
  const task = useTask();
  const wanted = info.state === 'absent' || info.state === 'failed';
  const offer = useAsync(
    () => (wanted ? core.read<{ size: number }>(core.b.tl_ai_cuda_offer('')) : Promise.resolve(null)),
    [wanted],
  );
  const mine = download?.repo === CUDA ? download : null;
  const card = info.card ?? 'NVIDIA';
  const detail = info.state === 'absent' || info.state === 'driver' ? L(`cuda.${info.state}`, card) // i18n-keys: cuda.*
    : info.state === 'removing' ? L('cuda.removing') : L(`cuda.${info.state}`, size(info.bytes)); // i18n-keys: cuda.*
  const error = mine?.error ?? (wanted && offer.error ? errorText(offer.error) : undefined);
  const label = mine?.error ? L('cuda.retry') : offer.data ? L('cuda.downloadSize', size(offer.data.size)) : L('cuda.download');

  async function remove() {
    if (await choose(L('cuda.delete.title'), L('cuda.delete.message'), [L('common.delete')], { destructive: true }) == null) return;
    await task.run(async () => {
      stopTagging(false);
      await core.read(core.b.tl_ai_cuda_remove());
      onChange();
    });
  }

  return (
    <SectionGroup>
      <Card>
        <CardRow
          title={L('cuda.title')}
          detail={error ? <>{detail}<div>{error}</div></> : detail}
          trailing={(
            <>
              {wanted && (
                <Button
                  disabled={task.busy || !!download?.running}
                  onClick={() => void task.run(async () => { await core.read(core.b.tl_ai_cuda_install('')); onChange(); })}>
                  {label}
                </Button>
              )}
              {info.state !== 'absent' && info.state !== 'driver' && info.state !== 'removing' && (
                <Button disabled={task.busy || !!download?.running} onClick={() => void remove()}>{L('common.delete')}</Button>
              )}
            </>
          )}
        />
      </Card>
    </SectionGroup>
  );
}

const PROMPT_META: Record<PromptFieldKey, { title: string; note: string }> = {
  system: { title: 'prompt.system', note: 'prompt.system.detail' },
  prompt: { title: 'prompt.question', note: 'prompt.question.detail' },
  existing: { title: 'prompt.existing', note: 'prompt.existing.detail' },
  vocabulary: { title: 'prompt.libraryTags', note: 'prompt.tags.detail' },
  context: { title: 'prompt.postText', note: 'prompt.text.detail' },
};

function InlinePromptEditor({ modelId, onRetag }: { modelId: string; onRetag: () => void }) {
  const [field, setField] = useState<PromptFieldKey>('system');
  const [saved, setSaved] = useState<Prompt>();
  const [texts, setTexts] = useState<Prompt>({ system: '', prompt: '', existing: '', vocabulary: '', context: '' });
  const task = useTask();

  useEffect(() => {
    let live = true;
    getPrompt(modelId).then((p) => {
      if (live) {
        setSaved(p);
        setTexts(p);
      }
    }, () => {});
    return () => { live = false; };
  }, [modelId]);

  const save = () => void task.run(async () => {
    const unchanged = saved && promptFields.every((k) => texts[k] === saved[k]);
    if (unchanged) return;
    await change(savePrompt(modelId, texts));
    setSaved(texts);
    const idx = await choose(
      L('prompt.saved'),
      L('prompt.saved.retag'),
      [L('prompt.saved.later'), L('prompt.saved.now')],
    );
    if (idx === 1) onRetag();
  });

  return (
    <div style={{ display: 'flex', flexDirection: 'column', gap: 10 }}>
      <div style={{ fontSize: 13, fontWeight: 600, color: 'var(--fg)' }}>{L('models.promptSection')}</div>
      <SegmentedControl<PromptFieldKey>
        value={field}
        onChange={setField}
        options={promptFields.map((k) => ({ value: k, label: L(PROMPT_META[k].title) }))}
      />
      <PlaceholderEditor
        value={texts[field]}
        onChange={(v) => setTexts({ ...texts, [field]: v })}
        placeholder={L(PROMPT_META[field].title)}
        minHeight={130}
        disabled={task.busy}
      />
      <div style={{ fontSize: 11, color: 'var(--fg-2)' }}>{L(PROMPT_META[field].note)}</div>
      <div style={{ display: 'flex', justifyContent: 'flex-end', gap: 8 }}>
        <Button disabled={task.busy} onClick={() => void task.run(async () => setTexts(await defaultPrompt()))}>{L('prompt.reset')}</Button>
        <Button kind="primary" disabled={task.busy} onClick={save}>{L('prompt.save')}</Button>
      </div>
    </div>
  );
}

function ExternalModelEditor({ initial, isNew, onClose }: {
  initial: ExternalModel; isNew: boolean; onClose: () => void;
}) {
  const [model, setModel] = useState(initial);
  const [key, setKey] = useState('');
  const [hasKey, setHasKey] = useState(false);
  const [clear, setClear] = useState(false);
  const [error, setError] = useState<string>();
  const task = useTask();

  useEffect(() => {
    if (isNew) return;
    let live = true;
    readSecret(`ai.key.${initial.id}`)
      .then((k) => { if (live) setHasKey(!!k); })
      .catch(() => {});
    return () => { live = false; };
  }, [initial.id, isNew]);

  const validate = async (): Promise<ExternalModel | null> => {
    const normalized: ExternalModel = {
      ...model,
      name: model.name.trim(),
      url: model.url.trim(),
      model: model.model.trim(),
    };
    if (!normalized.url) {
      setError(L('models.external.needURL'));
      return null;
    }
    try {
      await checkService(normalized);
    } catch {
      setError(L('models.external.needURL'));
      return null;
    }
    if ((key.trim() || (hasKey && !clear)) && !normalized.model) {
      setError(L('models.external.needModel'));
      return null;
    }
    setError(undefined);
    return normalized;
  };

  return (
    <Dialog
      title={isNew ? L('models.addExternal') : L('models.edit', modelTitle(initial))}
      onClose={() => { if (!task.busy) onClose(); }}
      actions={
        <>
          <Button disabled={task.busy} onClick={onClose}>{L('common.cancel')}</Button>
          <Button
            disabled={task.busy}
            onClick={() => {
              void task.run(async () => {
                const norm = await validate();
                if (!norm) return;
                const labels = await testModel(norm, key.trim(), clear);
                await alertMessage(
                  L('models.external.success'),
                  labels.length ? labels.join(L('list.separator')) : L('models.external.noTags'),
                );
              });
            }}>
            {L('models.external.test')}
          </Button>
          <Button
            kind="primary"
            disabled={task.busy}
            onClick={() => {
              void task.run(async () => {
                const norm = await validate();
                if (!norm) return;
                await change(saveModel(norm, key.trim(), clear));
                if (!activeTagger.get()) selectTagger(norm.id);
                onClose();
              });
            }}>
            {L('common.save')}
          </Button>
        </>
      }>
      <div style={{ display: 'flex', flexDirection: 'column', gap: 14 }}>
        <div style={{ display: 'flex', alignItems: 'center', gap: 12 }}>
          <IconTile icon={<Network size={19} strokeWidth={2} />} color="accent" size={40} />
          <div className="card-row-texts">
            <div className="card-row-detail" style={{ fontSize: 13 }}>{L('models.external.hint')}</div>
          </div>
        </div>

        <div style={{ display: 'flex', flexDirection: 'column', gap: 10 }}>
          <TextField
            value={model.name}
            onChange={(name) => setModel({ ...model, name })}
            placeholder={L('models.external.name')}
          />
          <TextField
            value={model.url}
            onChange={(url) => setModel({ ...model, url })}
            placeholder={L('models.external.urlPlaceholder')}
          />
          <TextField
            type="password"
            value={key}
            onChange={setKey}
            placeholder={hasKey && !clear ? `${L('models.external.key')} ••••••` : L('models.external.key')}
          />
          <TextField
            value={model.model}
            onChange={(m) => setModel({ ...model, model: m })}
            placeholder={L('models.external.model')}
          />
          {!isNew && hasKey && (
            <div style={{ display: 'flex', alignItems: 'center', justifyContent: 'space-between', padding: '4px 2px' }}>
              <span style={{ fontSize: 13, color: 'var(--fg-2)' }}>{L('web.ai.clearKey')}</span>
              <Toggle label={L('web.ai.clearKey')} checked={clear} onChange={setClear} />
            </div>
          )}
        </div>

        {error && <Banner text={error} icon={<TriangleAlert size={15} />} color="accent" />}
      </div>
    </Dialog>
  );
}

/** A model's row: the whole row opens and closes its prompt and actions under it. */
function ExpanderRow({ title, detail, open, disabled, onClick }: { title: string; detail?: string; open: boolean; disabled?: boolean; onClick: () => void }) {
  return (
    <button type="button" className="nav-row-btn" aria-expanded={open} disabled={disabled} onClick={onClick}>
      <CardRow title={title} detail={detail} trailing={disabled ? undefined : (
        <ChevronDown size={15} strokeWidth={2} style={{ transform: open ? 'rotate(180deg)' : undefined, transition: 'transform 0.18s' }} />
      )} />
    </button>
  );
}

/** A row that is itself the action (accent text, red for what deletes). */
function ActionRow({ title, danger, disabled, onClick }: { title: string; danger?: boolean; disabled?: boolean; onClick: () => void }) {
  return (
    <button type="button" className={`nav-row-btn action-row${danger ? ' danger' : ''}`} disabled={disabled} onClick={onClick}>
      <CardRow title={title} />
    </button>
  );
}
