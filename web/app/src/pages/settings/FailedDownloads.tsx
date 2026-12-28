// The links that failed (kept in the library until retried or deleted), as on the native Mac's
// download page: why, what can be done (for a private post: the cookie of an account that can see
// it, in 账号 Cookie above), the link and the core's message, each retried or deleted on its own
// or all at once.
import { useState } from 'react';
import { AlertTriangle, Clock, HelpCircle, Lock, MoreHorizontal, RotateCw, Trash2, WifiOff } from 'lucide-react';
import { L } from '@twimshelf/core';
import { Button } from '../../components/ui';
import { openMenuBelow } from '../../components/Menu';
import { choose } from '../../components/pickers';
import { toast } from '../../components/toast';
import { change, errorText } from '../../components/libraryControls';
import { core } from '../../lib/core';
import { useAsync, useInterval } from '../../lib/hooks';
import { copyText, openExternal } from './serverFiles';
import { Card, SectionGroup } from './settingsControls';

/** A failed link (`tl_download_failures`); `reason` is a code worded here. */
export interface FailedLink { url: string; reason: string; message: string; at: number }

const known = new Set(['private', 'maybe_private', 'needs_cookie', 'cookie_rejected', 'gone', 'no_media', 'rate_limited', 'network', 'bad_link']);
const cookieReasons = new Set(['private', 'maybe_private', 'needs_cookie', 'cookie_rejected']);
// i18n-keys: download.reason.*
const code = (f: FailedLink) => (known.has(f.reason) ? f.reason : 'other');

function ReasonIcon({ f }: { f: FailedLink }) {
  const c = code(f);
  const color = cookieReasons.has(c) ? 'var(--purple, #a259d9)' : 'var(--orange, #f0932b)';
  const props = { size: 16, color, strokeWidth: 2.2 };
  if (cookieReasons.has(c)) return <Lock {...props} />;
  if (c === 'gone') return <Trash2 {...props} />;
  if (c === 'no_media' || c === 'bad_link') return <HelpCircle {...props} />;
  if (c === 'rate_limited') return <Clock {...props} />;
  if (c === 'network') return <WifiOff {...props} />;
  return <AlertTriangle {...props} />;
}

function when(at: number): string {
  const t = new Date(at * 1000);
  const two = (n: number) => String(n).padStart(2, '0');
  return `${t.getFullYear()}-${two(t.getMonth() + 1)}-${two(t.getDate())} ${two(t.getHours())}:${two(t.getMinutes())}`;
}

const first = 8;

/** `generation` and `failed` of the current run: the list is read again when they move on. */
export function FailedDownloads({ options, refreshKey }: { options: { concurrency: number; intervalMs: number }; refreshKey: string }) {
  const list = useAsync(() => core.read<FailedLink[]>(core.b.tl_download_failures()), [refreshKey]);
  useInterval(list.reload, list.loading ? null : 3000);
  const [expanded, setExpanded] = useState(false);
  const failures = list.data ?? [];
  if (!failures.length) return null;

  async function retry(urls: string[] | null) {
    try {
      const n = await change(core.read<number>(core.b.tl_download_retry(JSON.stringify({ urls, concurrency: options.concurrency, interval_ms: options.intervalMs }))));
      if (urls === null || n > 1) toast(L('download.failed.retried', n));
    } catch (e) {
      toast(errorText(e));
    }
    list.reload();
  }

  async function remove(urls: string[] | null) {
    try {
      await core.read<number>(core.b.tl_download_forget(JSON.stringify({ urls })));
    } catch (e) {
      toast(errorText(e));
    }
    list.reload();
  }

  async function confirmRemoveAll() {
    const choice = await choose(L('download.failed.removeAll'), L('download.failed.removeAll.confirm', failures.length), [L('download.failed.removeAll')], { destructive: true });
    if (choice === 0) await remove(null);
  }

  const shown = expanded ? failures : failures.slice(0, first);
  return (
    <SectionGroup
      title={L('download.failed.summary', failures.length)}
      note={L('download.failed.footer')}
      trailing={
        <div style={{ display: 'flex', gap: 8 }}>
          <Button onClick={() => void retry(null)}><RotateCw size={13} /> {L('download.failed.retryAll')}</Button>
          <Button kind="danger" onClick={() => void confirmRemoveAll()}><Trash2 size={13} /> {L('download.failed.removeAll')}</Button>
        </div>
      }>
      <Card tint="orange" spacing={0}>
        {shown.map((f, i) => (
          <div key={f.url}>
            {i > 0 && <div style={{ height: 1, background: 'var(--separator, rgba(127,127,127,.2))', margin: '12px 0' }} />}
            <div style={{ display: 'flex', gap: 12, alignItems: 'flex-start' }}>
              <div style={{ width: 20, paddingTop: 1, flex: 'none' }}><ReasonIcon f={f} /></div>
              <div style={{ display: 'flex', flexDirection: 'column', gap: 4, flex: 1, minWidth: 0 }}>
                <div style={{ fontSize: 13, fontWeight: 600, color: 'var(--fg)' }}>{L(`download.reason.${code(f)}`)}</div>
                <div style={{ fontSize: 13, color: 'var(--fg)' }}>{L(`download.reason.${code(f)}.hint`)}</div>
                <div className="selectable" style={{ fontSize: 11, color: 'var(--fg-2)', overflow: 'hidden', textOverflow: 'ellipsis', whiteSpace: 'nowrap' }} title={f.url}>{f.url}</div>
                <div className="selectable" style={{ fontSize: 11, color: 'var(--fg-2)', overflowWrap: 'anywhere' }}>
                  {L('download.failed.details', L(f.message))} · {when(f.at)}
                </div>
              </div>
              <div style={{ display: 'flex', gap: 6, flex: 'none' }}>
                <Button onClick={() => void retry([f.url])}>{L('download.failed.retry')}</Button>
                <button
                  type="button"
                  className="btn btn-plain"
                  aria-label={L('grid.more')}
                  title={L('grid.more')}
                  onClick={(e) => openMenuBelow(e.currentTarget, [
                    ...(/^https?:\/\//.test(f.url) ? [{ label: L('download.failed.openPost'), run: () => openExternal(f.url) }] : []),
                    { label: L('download.failed.copyLink'), run: () => void copyText(f.url) },
                    'separator',
                    { label: L('download.failed.remove'), danger: true, run: () => void remove([f.url]) },
                  ])}>
                  <MoreHorizontal size={15} />
                </button>
              </div>
            </div>
          </div>
        ))}
        {failures.length > first && (
          <>
            <div style={{ height: 1, background: 'var(--separator, rgba(127,127,127,.2))', margin: '12px 0' }} />
            <button type="button" className="btn btn-plain" style={{ alignSelf: 'flex-start' }} onClick={() => setExpanded(!expanded)}>
              {expanded ? L('download.failed.showLess') : L('download.failed.showAll', failures.length)}
            </button>
          </>
        )}
      </Card>
    </SectionGroup>
  );
}
