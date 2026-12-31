// What the quick download card (the button beside the search field) and the 下载帖子 page share,
// as DownloadModel does in the native app: the links typed so far, how a link is recognised, and
// the saved download options.
import { store } from '@twimshelf/core';
import type { DownloadRoute, DownloadStatus } from '@twimshelf/core';
import { core } from '../../lib/core';

/** The links being typed, one per line: the same text on the card and on the page. */
export const downloadLinks = store('');

const POST_URL_RE = /^https?:\/\/(?:(?:www\.|mobile\.)?(?:x|twitter|fxtwitter|vxtwitter|fixupx)\.com)\/(?:[^/\s]+\/status|i\/(?:web\/)?status)\/\d+/i;

export function isPostLink(text: string): boolean {
  return POST_URL_RE.test(text);
}

export function parseLinks(raw: string): { goodUrls: string[]; badUrls: string[]; good: number; bad: number } {
  const lines = raw.split(/\r?\n/).map((s) => s.trim()).filter(Boolean);
  const goodUrls: string[] = [];
  const badUrls: string[] = [];
  for (const line of lines) {
    if (isPostLink(line)) goodUrls.push(line);
    else badUrls.push(line);
  }
  return { goodUrls, badUrls, good: goodUrls.length, bad: badUrls.length };
}

/** The clipboard's post links that are not there yet, added on their own lines (a double click
 *  in the box, as on the native card). */
export function withPastedLinks(current: string, clipboard: string): string {
  const have = current.split(/\s+/).filter(Boolean);
  const fresh = clipboard.split(/\s+/).filter((t) => isPostLink(t) && !have.includes(t));
  return fresh.length ? [...have, ...fresh].join('\n') : current;
}

export type DownloadOptions = { route: DownloadRoute; concurrency: number; intervalMs: number; folder: string | null };
/** The options saved on the 下载帖子 page: the core keeps them (core/src/download/outbox.rs). */
export async function savedDownloadOptions(): Promise<DownloadOptions> {
  const { route, concurrency, intervalMs, folder } = await core.read<DownloadOptions>(core.b.tl_outbox());
  return { route, concurrency, intervalMs, folder };
}
export const saveDownloadOptions = (options: DownloadOptions) => core.read(core.b.tl_outbox_ask(JSON.stringify({ do: 'options', options })));

/** What the core's outbox shows: the options, the links waiting, the download itself. */
export type OutboxView = DownloadOptions & { queue: { url: string }[]; phase: string; damaged: string | null; status: DownloadStatus };
export const outboxView = () => core.read<OutboxView>(core.b.tl_outbox());

/** Asks the core's outbox (`do`: add, start, pause, resume, cancel, …), as the other apps do: links
 *  given while downloads are paused wait there, and links not handed over yet survive a restart.
 *  Its two refusals in this page's words. */
export async function askOutbox(what: Record<string, unknown>): Promise<OutboxView> {
  try {
    return await core.read<OutboxView>(core.b.tl_outbox_ask(JSON.stringify(what)));
  } catch (error) {
    const message = error instanceof Error ? error.message : '';
    if (message === 'downloads.unrecognized') throw new Error('settings.links.unrecognized');
    if (message === 'downloads.resumeFirst') throw new Error('settings.resume');
    throw error;
  }
}

/** Links typed or pasted (`recent`: read from a bookmarks file), handed to the outbox, then the
 *  download goes with the saved options. */
export async function downloadNow(urls: string[], recent = false): Promise<OutboxView> {
  await askOutbox({ do: 'add', links: urls, recent });
  return askOutbox({ do: 'start' });
}
