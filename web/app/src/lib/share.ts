// 分享 as this app has it: copying and saving, for the viewers and the grids. Originals kept on the
// account's other devices are fetched first.
import { L, type ExportReport, type FeedItem } from '@twimshelf/core';
import type { MenuEntry } from '../components/Menu';
import { alertMessage } from '../components/pickers';
import { toast } from '../components/toast';
import { exportFile, size, skippedText } from '../pages/settings/serverFiles';
import { core } from './core';
import { libraryChanged } from './library';
import { ensureOriginal, fetchBeforeExport, mediaViewPath } from './offload';
import { saveFile } from './saveFile';

/** The original's path here: fetched first when it is on other devices (null, said why, if not). */
async function originalHere(id: string): Promise<string | null> {
  const vp = await mediaViewPath(id);
  if (vp?.original) return vp.path;
  toast(L('offload.share.fetching'));
  const res = await ensureOriginal(id);
  if (res.kind === 'done') { libraryChanged(); return res.path; }
  if (res.kind !== 'cancelled') toast(L('offload.share.unavailable'));
  return null;
}

async function loadImage(path: string): Promise<HTMLImageElement> {
  const im = new Image();
  im.src = core.fileUrl(path);
  await im.decode();
  return im;
}

/** A photo's picture on the clipboard (`shown`: already on screen), a video's path. */
export async function copyMedia(item: FeedItem, shown?: HTMLImageElement | null): Promise<void> {
  try {
    if (item.kind === 'photo' && 'ClipboardItem' in window) {
      let im = shown?.complete ? shown : null;
      if (!im) {
        const path = await originalHere(item.media_id);
        if (!path) return;
        im = await loadImage(path).catch(() => null);
      }
      if (im) {
        const c = document.createElement('canvas');
        c.width = im.naturalWidth; c.height = im.naturalHeight;
        c.getContext('2d')!.drawImage(im, 0, 0);
        const blob = await new Promise<Blob | null>((r) => c.toBlob(r, 'image/png'));
        if (blob) { await navigator.clipboard.write([new ClipboardItem({ 'image/png': blob })]); toast(L('viewer.copied')); return; }
      }
    }
    const path = await originalHere(item.media_id);
    if (!path) return;
    await navigator.clipboard.writeText(path);
    toast(L('viewer.copied'));
  } catch {
    toast(L('viewer.copyFailed'));
  }
}

async function saveMedia(item: FeedItem): Promise<void> {
  const path = await originalHere(item.media_id);
  if (path) void saveFile(path, path.split(/[\\/]/).pop() ?? 'media').catch(() => toast(L('common.notDone')));
}

/** The entries of 分享: one media is copied or saved, several are saved together as a ZIP. */
export function shareMenu(items: FeedItem[], shown?: () => HTMLImageElement | null | undefined): MenuEntry[] {
  if (items.length !== 1) return [{ label: L('windows.viewer.saveAs'), run: () => void exportMediaZip(items.map((i) => i.media_id), L('web.appName')) }];
  const [item] = items;
  const entries: MenuEntry[] = [
    { label: L('viewer.copy'), run: () => void copyMedia(item, shown?.()) },
    { label: L('windows.viewer.saveAs'), run: () => void saveMedia(item) },
  ];
  if (window.twimshelf?.showItemInFolder) entries.push('separator', {
    label: L('mac.showInFinder'),
    run: async () => { const path = await originalHere(item.media_id); if (path) window.twimshelf!.showItemInFolder!(path); },
  });
  return entries;
}

/** The media alone, as a ZIP called `name`; then what was exported and what was left out. */
export async function exportMediaZip(ids: string[], name: string): Promise<void> {
  if (!ids.length) { toast(L('export.search.none')); return; }
  // originals on other devices come back first, all of them (or nothing is exported)
  const release = await fetchBeforeExport(ids);
  if (!release) return;
  toast(L('export.running', ids.length));
  try {
    const { report, status } = await exportFile<ExportReport>(
      `${name.replace(/[\\/:*?"<>|]/g, '_')}.zip`,
      (out) => core.readJson<ExportReport>('tl_export_media', { media_ids: ids, options: { tags: false, folders: false, media_only: true }, out }),
    );
    if (status === 'cancelled') return;
    const summary = L('export.summaryMedia', report.media, size(report.bytes));
    // what was left out and why (an original on other devices, a damaged file…)
    if (report.skipped.length > 0) await alertMessage(L('export.doneIncomplete'), `${summary}\n\n${skippedText(report)}`);
    else toast(`${L('export.done')} · ${summary}`);
  } catch (e) {
    await alertMessage(L('export.failed'), e instanceof Error ? L(e.message) : L('common.notDone'));
  } finally {
    release();
  }
}
