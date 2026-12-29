// Media dragged out of the window, as from the Mac app's grids: the desktop app hands the system the
// files themselves; a browser takes one file, which it downloads where it is dropped (Chrome, Edge).
import type { DragEvent } from 'react';
import { L, type FeedItem } from '@twimshelf/core';
import { toast } from '../components/toast';
import { core } from './core';
import { libraryChanged } from './library';
import { ensureOriginal } from './offload';

let until = 0;
/** What is over the window now came from it: not to be imported again. */
export const draggedFromHere = () => performance.now() < until;
window.addEventListener('dragend', () => { until = 0; });
// (the system's own drag ends without telling the page: the next press is after it)
window.addEventListener('mousedown', () => { until = 0; }, true);

const MIME: Record<string, string> = { jpg: 'image/jpeg', jpeg: 'image/jpeg', png: 'image/png', gif: 'image/gif', webp: 'image/webp', heic: 'image/heic', mp4: 'video/mp4', mov: 'video/quicktime', webm: 'video/webm' };

/** `first`: the media under the pointer; `picture`: drawn beside the pointer. */
export function dragOut(e: DragEvent, items: FeedItem[], first: FeedItem, picture?: HTMLCanvasElement): void {
  const away = items.filter((i) => i.offloaded);
  if (away.length) {
    // a drag cannot wait: they are fetched now, for the next one
    e.preventDefault();
    toast(L('offload.share.fetching'));
    void (async () => {
      let unavailable = 0;
      for (const i of away) if ((await ensureOriginal(i.media_id)).kind !== 'done') unavailable++;
      libraryChanged();
      toast(unavailable ? L('offload.share.someUnavailable', unavailable) : L('drag.readyAgain'));
    })();
    return;
  }
  until = performance.now() + 10 * 60_000;
  if (window.twimshelf?.dragFiles) {
    e.preventDefault();
    window.twimshelf.dragFiles(items.map((i) => i.path), picture?.toDataURL('image/png') ?? '');
    return;
  }
  const url = new URL(core.fileUrl(first.path), location.href).href;
  const name = first.path.split(/[\\/]/).pop() ?? 'media';
  const mime = MIME[name.split('.').pop()?.toLowerCase() ?? ''] ?? 'application/octet-stream';
  e.dataTransfer.effectAllowed = 'copy';
  e.dataTransfer.setData('DownloadURL', `${mime}:${name}:${url}`);
  e.dataTransfer.setData('text/uri-list', url);
  if (picture) e.dataTransfer.setDragImage(picture, picture.width / 2, picture.height / 2);
}
