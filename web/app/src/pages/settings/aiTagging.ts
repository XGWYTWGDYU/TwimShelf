import { L, currentLanguage, store, type MediaRef, type ModelInfo } from '@twimshelf/core';
import { core } from '../../lib/core';
import { posterFrame } from '../../lib/thumbs';
import { libraryChanged } from '../../lib/library';
import { readSecret, removeFile, serverFetch, updateSecrets, upload } from './serverFiles';

export interface ExternalModel { id: string; name: string; url: string; model: string }
export interface TaggerChoice { id: string; title: string; kind: 'local' | 'external' }
export const promptFields = ['system', 'prompt', 'existing', 'vocabulary', 'context'] as const;
export type Prompt = Record<typeof promptFields[number], string>;
// where earlier versions kept the tagger and the switch, in each browser: the server has them now
const oldSelectionKey = 'twimshelf.ai.tagger';
const oldAutoKey = 'twimshelf.ai.auto';

export function modelTitle(model: ExternalModel): string {
  return model.name || model.model || model.url;
}

/** The services every device of the account shares, and what a key is bound to (core/src/ai/services.rs). */
type Service = ExternalModel & { title: string; host: string; origin: string };
export async function externalModels(): Promise<ExternalModel[]> {
  return (await core.read<Service[]>(core.b.tl_ai_services())).map(({ id, name, url, model }) => ({ id, name, url, model }));
}

/** The address as the core reaches it; an address that cannot be asked is an error. */
export async function checkService(model: ExternalModel): Promise<Service> {
  try {
    return await core.read<Service>(core.b.tl_ai_service_check(JSON.stringify(model)));
  } catch {
    throw new Error('models.external.err.url');
  }
}

/** CUDA on the server's computer (core/src/ai/cuda.rs): downloaded when asked for. */
export interface CudaInfo {
  state: 'absent' | 'driver' | 'ready' | 'failed' | 'unused' | 'removing';
  card: string | null;
  bytes: number;
}

interface Hardware { engine: boolean; gpus: { name: string; description: string }[]; cuda: CudaInfo | null }

/** On-device AI as it is now: CUDA downloaded meanwhile adds a GPU, or the first one. */
export async function localAIInfo(): Promise<{ supported: boolean; devices: string | null; cuda?: CudaInfo | null }> {
  try {
    const h = await core.read<Hardware>(core.b.tl_ai_hardware());
    return {
      supported: h.engine && h.gpus.length > 0,
      devices: h.gpus.map((g) => `${g.name} (${g.description})`).join(', ') || null,
      cuda: h.cuda,
    };
  } catch {
    return { supported: false, devices: null };
  }
}

export async function installedLocalModels(): Promise<ModelInfo[]> {
  try {
    const all = await core.read<ModelInfo[]>(core.b.tl_models_installed());
    return all.filter((m) => m.format === 'gguf');
  } catch {
    return [];
  }
}

export async function allTaggers(): Promise<TaggerChoice[]> {
  const [ext, local, ai] = await Promise.all([
    externalModels().catch(() => [] as ExternalModel[]),
    installedLocalModels(),
    localAIInfo(),
  ]);
  const out: TaggerChoice[] = [];
  if (ai.supported) {
    for (const m of local) {
      if (m.vision) out.push({ id: m.id, title: m.repo || m.id, kind: 'local' });
    }
  }
  for (const m of ext) {
    out.push({ id: m.id, title: modelTitle(m), kind: 'external' });
  }
  return out;
}

export async function unloadLocalModels(): Promise<void> {
  try {
    await serverFetch(`${core.transport.base}/api/ai/unload`, { method: 'POST' });
  } catch { /* ignore */ }
}

function credentialKeys(id: string) {
  return { key: `ai.key.${id}`, origin: `ai.keyorigin.${id}` };
}

async function modelCredential(model: ExternalModel): Promise<string | null> {
  const keys = credentialKeys(model.id);
  const origin = await readSecret(keys.origin);
  if (!origin || new URL(origin).origin !== new URL((await checkService(model)).origin).origin) return null;
  return readSecret(keys.key);
}

export async function saveModel(model: ExternalModel, key: string, clear: boolean) {
  const { origin } = await checkService(model);
  const models = await externalModels();
  const old = models.find((item) => item.id === model.id);
  const keys = credentialKeys(model.id);
  const before = old && await checkService(old).then((o) => o.origin, () => '');
  if (key || clear || (old && before !== origin)) {
    await updateSecrets({ [keys.key]: key || null, [keys.origin]: key ? origin : null });
  }
  await core.read(core.b.tl_ai_service_save(JSON.stringify(model)));
}

export async function deleteModel(model: ExternalModel) {
  const keys = credentialKeys(model.id);
  await updateSecrets({ [keys.key]: null, [keys.origin]: null });
  await core.read(core.b.tl_ai_service_remove(model.id));
}

export const defaultPrompt = () => core.read<Prompt>(core.b.tl_ai_default_prompt(currentLanguage()));
/** The prompt a model tags with, as every device of the account has it. */
export const getPrompt = (id: string) => core.read<Prompt>(core.b.tl_ai_prompt(id, currentLanguage()));
export const savePrompt = (id: string, prompt: Prompt) => core.read(core.b.tl_ai_prompt_save(id, JSON.stringify(prompt)));

/** The model a picture is tagged with, as the core takes it (core/src/ai/mod.rs). */
type ModelRef = { kind: 'external'; id: string; url: string; model: string; key: string | null };

/** Why the core could not tag a picture (its `ai.kind`), as the message the page shows. */
const aiMessages: Record<string, string> = {
  badUrl: 'models.external.err.url',
  http: 'models.external.err.status',
  noModel: 'models.external.err.noModel',
  empty: 'models.external.err.empty',
  invalidResponse: 'models.external.err.empty',
  unreadable: 'ai.err.unreadable',
  badTags: 'ai.err.badReply',
  noTags: 'ai.err.noTags',
  noGpu: 'ai.err.noGpu',
};

/** What a model answers for a plain grey picture, from the core on the server. */
async function coreTry(model: ModelRef): Promise<string[]> {
  const response = await serverFetch(`${core.transport.base}/api/ai/tag`, {
    method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ model, image: '' }),
  });
  if (!response.ok) throw new Error('common.notDone');
  const reply = await response.json() as { ok?: { tags: string[] }; error?: string; ai?: { kind: string; status?: number; detail?: string } };
  if (reply.ok) return reply.ok.tags;
  const key = reply.ai ? aiMessages[reply.ai.kind] ?? 'common.notDone' : reply.error ?? 'common.notDone';
  const status = reply.ai?.status;
  throw Object.assign(new Error(key === 'models.external.err.status' ? L(key, status ?? 0) : key), { status });
}

/** Why the queue stopped or left something out, in this page's language: the server holds one
 *  language for every page, so its `message` is only used when no kind comes with it. */
function failureText(f: { kind?: string; status?: number; detail?: string; message?: string }): string {
  if (!f.kind) return f.message ?? 'common.notDone';
  const key = aiMessages[f.kind] ?? 'common.notDone';
  const label = key === 'models.external.err.status' ? L(key, f.status ?? 0) : L(key);
  // (as the core words it: the service's own text after the label, never for an unreadable file)
  return f.detail && f.kind !== 'unreadable' ? `${label}: ${f.detail}` : label;
}

export async function testModel(model: ExternalModel, key: string, clear: boolean) {
  return coreTry({ kind: 'external', id: model.id, url: model.url, model: model.model, key: key || (clear ? null : await modelCredential(model)) });
}

// ---- the queue: the core's, on the server, for every page (core/src/tagging/mod.rs, server/src/tagger.rs).
// It runs with no page open; an open page shows how far it is and gives it the frames of videos.

export const activeTagger = store('');
export const autoTag = store(true);
/** Only while nobody uses the computer; null: not the desktop app, there is no such choice. */
export const idleOnly = store<boolean | null>(null);
/** This desktop does not say how long it is idle. */
export const idleUnknown = store(false);

export interface TaggingState {
  running: boolean;
  paused: boolean;
  modelName: string;
  done: number;
  total: number;
  currentPath: string | null;
  currentKind: string;
  error: string;
}

export const tagging = store<TaggingState>({ running: false, paused: false, modelName: '', done: 0, total: 0, currentPath: null, currentKind: '', error: '' });

interface Choice { known: boolean; model: string; auto: boolean; idle?: boolean; idle_unknown?: boolean }
interface Status {
  running: boolean;
  paused: boolean;
  title: string;
  done: number;
  total: number;
  path: string | null;
  kind: string | null;
  error: { message: string; kind?: string; status?: number; detail?: string } | null;
  wants: { media_id: string; path: string; kind: string } | null;
  written: number;
}

async function ask<T>(path: string, body?: unknown): Promise<T> {
  const response = await serverFetch(`${core.transport.base}/api/ai/${path}`, body === undefined ? { cache: 'no-store' } : {
    method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify(body),
  });
  if (!response.ok) throw new Error('common.notDone');
  const reply = await response.json() as T & { error?: unknown; ai?: { kind: string } };
  if (reply.ai?.kind) throw new Error(failureText(reply.ai));
  if (typeof reply.error === 'string') throw new Error(reply.error);
  return reply;
}

function chosen(c: Choice) {
  if (activeTagger.get() !== c.model) activeTagger.set(c.model);
  if (autoTag.get() !== c.auto) autoTag.set(c.auto);
  if (idleOnly.get() !== (c.idle ?? null)) idleOnly.set(c.idle ?? null);
  if (idleUnknown.get() !== !!c.idle_unknown) idleUnknown.set(!!c.idle_unknown);
}

// changes go to the server one after the other, in the order they were made
let changes: Promise<unknown> = Promise.resolve();
function choose(change: { model?: string; auto?: boolean; idle?: boolean }) {
  changes = changes.then(() => ask<Choice>('tagger', change)).then(() => wake()).catch(() => {});
}

export function selectTagger(id: string) {
  activeTagger.set(id);
  choose({ model: id });
}

export function setAuto(enabled: boolean) {
  autoTag.set(enabled);
  choose({ auto: enabled });
}

export function setIdleOnly(on: boolean) {
  idleOnly.set(on);
  choose({ idle: on });
}

let written = -1;
/** Why the last request of this page was refused, until the next one. */
let refused = '';
let framing = '';

function show(s: Status) {
  tagging.set({
    running: s.running, paused: s.paused, modelName: s.title, done: s.done, total: s.total,
    currentPath: s.path, currentKind: s.kind ?? '', error: s.error ? failureText(s.error) : refused,
  });
  if (written >= 0 && written !== s.written) libraryChanged();
  written = s.written;
  if (s.wants && framing !== s.wants.media_id) void giveFrame(s.wants);
}

/** A picture the core cannot read itself: a video's frame, by the browser's decoder. */
async function giveFrame(want: NonNullable<Status['wants']>) {
  framing = want.media_id;
  let uploaded = '';
  try {
    if (want.kind === 'video') {
      const frame = await posterFrame(want.path, 896);
      uploaded = await upload(new File([frame], 'frame.jpg', { type: 'image/jpeg' }));
    }
  } catch { /* it cannot be played here: the queue is told so */ }
  try { await core.read(core.b.tl_tagging_frame(want.media_id, uploaded)); } catch { /* asked again */ }
  if (uploaded) void removeFile(uploaded).catch(() => {});
  framing = '';
}

let timer: number | undefined;
let watching = false;
let round = 0;

/** Reads the status now, and from then on: every second while the queue runs, every five otherwise. */
function wake() {
  if (!watching) return;
  window.clearTimeout(timer);
  const mine = ++round;
  void (async () => {
    try {
      show(await core.read<Status>(core.b.tl_tagging_status(0, 0, true)));
      // (another page may have chosen another tagger)
      if (!tagging.get().running) { await changes; const c = await ask<Choice>('tagger'); if (mine === round) chosen(c); }
    } catch { /* the server is away: asked again */ }
    if (mine === round && watching) timer = window.setTimeout(wake, tagging.get().running ? 1000 : 5000);
  })();
}

/** Follows the queue for as long as the page is open. */
export function enableAutoTagging() {
  if (watching) return;
  watching = true;
  void (async () => {
    try {
      const c = await ask<Choice>('tagger');
      if (!c.known) {
        await ask<Choice>('tagger', { first: true, model: localStorage.getItem(oldSelectionKey) ?? '', auto: localStorage.getItem(oldAutoKey) !== 'false' });
      }
      localStorage.removeItem(oldSelectionKey);
      localStorage.removeItem(oldAutoKey);
    } catch { /* the next page tells it */ }
    wake();
  })();
}

/** A model came in, or went: the server chooses a tagger when there is none and tags what waits. */
export function checkAutoTagging() { choose({}); }

/** `hold`: the person's stop, automatic tagging too until they ask again; otherwise only what runs now. */
export function stopTagging(hold = true) {
  void core.read(core.b.tl_tagging_control(hold ? 'stop' : 'cancel')).catch(() => {}).then(wake);
}

/** Rests where it is until `resume`: the run goes on from there. */
export function pauseTagging(on: boolean) {
  void core.read(core.b.tl_tagging_control(on ? 'pause' : 'resume')).catch(() => {}).then(wake);
}

/** Tags what is new (or everything, `retag`) because someone asked. */
export async function runTagging(opts: { retag?: boolean; replace?: boolean; modelId?: string; media?: string[] } = {}): Promise<void> {
  const { retag = false, replace = false, modelId = '', media } = opts;
  refused = '';
  try {
    await changes;
    show(await askStart({ model: modelId, scope: media ? 'media' : retag ? 'all' : 'new', media: media ?? [], replace_old: replace }));
  } catch (error) {
    refused = error instanceof Error ? error.message : 'common.notDone';
  }
  wake();
}

async function askStart(run: { model: string; scope: string; media: string[]; replace_old: boolean }): Promise<Status> {
  return (await ask<{ ok: Status }>('tagging', run)).ok;
}

export async function retagMedia(items: MediaRef[], modelId: string, replaceOld: boolean): Promise<void> {
  if (items.length && modelId) await runTagging({ modelId, replace: replaceOld, media: items.map((m) => m.media_id) });
}
