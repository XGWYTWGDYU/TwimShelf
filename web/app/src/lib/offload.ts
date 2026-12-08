import { L, type MediaEnsureStatus, type MediaViewPath, type OffloadStatus, type OffloadSwitchResult, type PeerInfo } from '@twimshelf/core';
import { core } from './core';
import { posterFrame } from './thumbs';
import { libraryChanged, libraryVersion } from './library';
import { alertMessage, choose } from '../components/pickers';
import { progressToast } from '../components/toast';
import { info, removeFile, serverFetch, upload } from '../pages/settings/serverFiles';
import { size } from '../pages/settings/serverFiles';

// decimal GB, as systems show disk sizes (shown as 5 GB, not 5.37 GB)
export const LOW_DISK_PRESETS = [2, 5, 10, 20, 50].map((g) => g * 1e9);
export const TARGET_PRESETS = [1, 5, 10, 20, 50, 100].map((g) => g * 1e9);

/** Too few devices keeping every original were seen in the last 10 days: nothing more is removed
 *  here (the core asks for 2 such apps or a server), and what was removed is only on them. */
export function fewFullWarning(st: OffloadStatus | null | undefined): string | null {
  if (!st || !st.offloading || st.full_server || st.full_apps >= 2) return null;
  return L('offload.fewFull.warning', st.full_apps);
}

/** For the leave-account question: originals that are only on the account's other devices. */
export function leaveWarning(st: OffloadStatus | null | undefined): string | null {
  if (!st || st.offloaded === 0) return null;
  return L('offload.leave.warning', st.offloaded, size(st.offloaded_bytes));
}

/** Outside an account Optimize Storage is shown only while it matters (on, or originals elsewhere). */
export function mattersOutsideAccount(st: OffloadStatus | null | undefined): boolean {
  return !!st && (st.offloading || st.offloaded > 0);
}

/** The 局域网同步 row's detail: off, on, or what was saved. */
export function entryDetail(st: OffloadStatus | null | undefined): string {
  if (!st || !st.offloading) return L('offload.status.off');
  const text = st.offloaded > 0 ? size(st.offloaded_bytes) : L('offload.status.on');
  return fewFullWarning(st) ? '⚠︎ ' + text : text;
}

export function roleText(p: PeerInfo): string {
  if (p.server) return L('offload.role.server');
  if (p.keeps_originals === true) return L('offload.role.full');
  if (p.keeps_originals === false) return L('offload.role.offloading');
  return L('offload.role.old');
}

export function refusalMessage(res: OffloadSwitchResult): { title: string; message: string } | null {
  if (res.switched) return null;
  if (res.reason === 'not_enough_full_devices') {
    return { title: L('offload.cannotEnable.title'), message: L('offload.cannotEnable.devices', res.full_apps ?? 0) };
  }
  if (res.reason === 'would_not_fit') {
    return { title: L('offload.cannotDisable.title'), message: L('offload.cannotDisable.space', size(res.needed ?? 0), size(res.free ?? 0)) };
  }
  return null;
}

export async function mediaViewPath(mediaId: string): Promise<MediaViewPath | null> {
  try {
    return await core.read<MediaViewPath | null>(core.b.tl_media_view_path(mediaId));
  } catch {
    return null;
  }
}

export type EnsureResult =
  | { kind: 'done'; path: string }
  | { kind: 'unavailable' }
  | { kind: 'cancelled' }
  | { kind: 'failed'; error?: string };

export async function ensureOriginal(
  mediaId: string,
  opts?: { signal?: AbortSignal; onProgress?: (st: MediaEnsureStatus) => void },
): Promise<EnsureResult> {
  const existing = await mediaViewPath(mediaId);
  if (existing?.original) return { kind: 'done', path: existing.path };
  try {
    await core.read(core.b.tl_media_ensure(mediaId));
  } catch (e) {
    return { kind: 'failed', error: String(e) };
  }
  while (!opts?.signal?.aborted) {
    const vp = await mediaViewPath(mediaId);
    if (vp?.original) return { kind: 'done', path: vp.path };
    const st = await core.read<MediaEnsureStatus | null>(core.b.tl_media_ensure_status(mediaId)).catch(() => null);
    if (st) {
      opts?.onProgress?.(st);
      if (st.state === 'done') {
        const done = await mediaViewPath(mediaId);
        return done?.original ? { kind: 'done', path: done.path } : { kind: 'failed' };
      }
      if (st.state === 'unavailable') return { kind: 'unavailable' };
      if (st.state === 'cancelled') return { kind: 'cancelled' };
      if (st.state === 'failed') return { kind: 'failed', error: st.error ?? undefined };
    }
    await new Promise((r) => setTimeout(r, 150));
  }
  void core.b.tl_media_ensure_cancel(mediaId);
  return { kind: 'cancelled' };
}

/** Brings the originals of `ids` here (those on other devices are fetched) and keeps them from
 *  being removed until `release` (restoring, sharing, saving). Returns those that could not be
 *  fetched. */
export async function holdOriginals(ids: string[], opts?: { onFetching?: () => void }): Promise<{ unavailable: Set<string>; release: () => void }> {
  const unavailable = new Set<string>();
  for (const id of ids) void core.b.tl_media_hold(id, true);
  const release = () => { for (const id of ids) void core.b.tl_media_hold(id, false); };
  let told = false;
  for (const id of ids) {
    const vp = await mediaViewPath(id);
    if (vp?.original) continue;
    if (!told) { told = true; opts?.onFetching?.(); }
    if ((await ensureOriginal(id)).kind !== 'done') unavailable.add(id);
  }
  return { unavailable, release };
}

/** Before an export of `ids`: originals on the account's other devices are fetched first, when
 *  the person agrees. Returns what to call when the export is over (the originals are kept from
 *  being removed until then), or null: cancelled, or one could not be fetched (said so), and
 *  nothing is to be exported. */
export async function fetchBeforeExport(ids: string[]): Promise<(() => void) | null> {
  const away = await core.read<string[]>(core.b.tl_originals_away(JSON.stringify(ids))).catch(() => [] as string[]);
  if (!away.length) return () => {};
  const go = await choose(L('export.fetch.title'), L('export.fetch.message', away.length), [L('export.fetch.continue')]);
  if (go == null) return null;
  for (const id of ids) void core.b.tl_media_hold(id, true);
  const release = () => { for (const id of ids) void core.b.tl_media_hold(id, false); };
  const ac = new AbortController();
  const shown = progressToast(L('export.fetch.progress', 0, away.length), { label: L('common.cancel'), run: () => ac.abort() });
  let failed = 0;
  for (let i = 0; i < away.length && !ac.signal.aborted; i++) {
    const r = await ensureOriginal(away[i], { signal: ac.signal });
    if (r.kind === 'cancelled' && ac.signal.aborted) break;
    if (r.kind !== 'done') failed++;
    shown.update(L('export.fetch.progress', i + 1, away.length));
  }
  shown.close();
  libraryChanged();
  if (ac.signal.aborted) { release(); return null; }
  if (failed) { release(); await alertMessage(L('export.failed'), L('export.fetch.failed', failed)); return null; }
  return release;
}

/** Why a backup is not possible here now (null: it is): offloading, or originals still coming
 *  back after switching off. A backup holds every original. */
export function backupBlocked(st: OffloadStatus | null | undefined): string | null {
  if (!st) return null;
  if (st.offloading) return L('settings.backup.offloading');
  if ((st.away ?? 0) > 0) return L('settings.backup.comingBack', st.away ?? 0);
  return null;
}

let postersRunning = false;

/** While this device removes originals: a poster for every video here that has none. The core
 *  makes photos' previews itself; a video's frame needs a decoder, here the browser's, and a video
 *  without its poster is never removed. The frame is uploaded and handed to `tl_store_poster`. */
export async function ensureVideoPosters(): Promise<number> {
  if (postersRunning) return 0;
  postersRunning = true;
  let made = 0;
  try {
    const status = await core.read<OffloadStatus>(core.b.tl_offload_status()).catch(() => null);
    if (!status?.offloading) return 0;
    const library = (await info()).library;
    for (const item of await core.feed({})) {
      if (item.kind !== 'video' || item.offloaded || item.media_id.length < 2) continue;
      const poster = `${library}/previews/${item.media_id.slice(0, 2)}/${item.media_id}.poster.jpg`;
      const there = await serverFetch(core.fileUrl(poster), { method: 'HEAD' }).then((r) => r.ok).catch(() => false);
      if (there) continue;
      try {
        const frame = await posterFrame(item.path, 1280);
        const uploaded = await upload(new File([frame], `poster-${item.media_id.slice(0, 16)}.jpg`, { type: 'image/jpeg' }));
        try { await core.read(core.b.tl_store_poster(item.media_id, uploaded)); made++; } finally { void removeFile(uploaded).catch(() => {}); }
      } catch { /* not playable here: tried again next time */ }
    }
  } finally {
    postersRunning = false;
  }
  return made;
}

/** Makes posters as the library changes (a download, a sync), while optimizing storage. */
export function watchVideoPosters(): () => void {
  let timer = 0;
  const later = () => { window.clearTimeout(timer); timer = window.setTimeout(() => void ensureVideoPosters(), 5000); };
  later();
  return libraryVersion.subscribe(later);
}
