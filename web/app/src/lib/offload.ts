import { L, type MediaEnsureStatus, type MediaViewPath, type OffloadStatus, type OffloadSwitchResult, type PeerInfo } from '@twimshelf/core';
import { core } from './core';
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
