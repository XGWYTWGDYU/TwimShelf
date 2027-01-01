// What runs in the background (downloads, a model's download, AI tagging, sync, an import, a
// check of the files) floats over every page in a panel at the bottom right, as MacActivityPanel
// does in the native app: one card per kind of work, gone a moment after the work ends, and out of
// the way while the media viewer covers the window.
import { useEffect, useRef, useState } from 'react';
import { L, type DownloadStatus, type LibraryStats } from '@twimshelf/core';
import { core } from '../lib/core';
import { useStore } from '../lib/hooks';
import { libraryChanged, refreshLibrary } from '../lib/library';
import { viewerState } from '../viewer/Viewer';
import { tagging } from '../pages/settings/aiTagging';
import { askOutbox } from '../pages/settings/downloadLinks';
import { size } from '../pages/settings/serverFiles';
import { ActivityRow, type ActivityKind } from '../pages/settings/settingsControls';
import './ActivityPanel.css';

type Activity = {
  kind: ActivityKind;
  title: string;
  detail?: string;
  progress?: number;
  previewPath?: string | null;
  previewIsVideo?: boolean;
};

/** A card as the core gives it (core/src/activity.rs: when it comes and goes, how far it is, how it ended). */
type Card = { state: string; progress: number | null; preview: string | null; preview_is_video: boolean } & (
  | { kind: 'download'; done: number; skipped: number; failed: number; total: number; active: number }
  | { kind: 'model'; repo: string; done_bytes: number; total_bytes: number; verifying: boolean; error: string | null }
  | { kind: 'tagging'; title: string; done: number; total: number }
  | { kind: 'sync'; receiving: { received: number; total: number; left: number; bytes: number; total_bytes: number; left_bytes: number; current_percent: number | null } | null; trouble: boolean; last_sync: number }
  | { kind: 'importing'; waiting: boolean; folders_done: number; folders_total: number; files_done: number; issues: number }
);

function words(c: Card): { title: string; detail: string } {
  const running = c.state === 'running';
  switch (c.kind) {
    case 'download': return {
      title: L('activity.downloadingPosts'),
      detail: running
        ? `${c.done + c.skipped + c.failed} / ${c.total}${c.failed > 0 ? L('settings.failedSuffix', c.failed) : ''}${c.active ? L('activity.activeSuffix', c.active) : ''}`
        : L('activity.downloadSummary', c.done, c.skipped, c.failed, c.total),
    };
    case 'model': return {
      title: L('activity.downloadingModel', c.repo),
      detail: c.error ? L(c.error) : running && c.verifying ? L('models.verifying')
        : c.total_bytes > 0 ? `${size(c.done_bytes)} / ${size(c.total_bytes)}` : L('models.connecting'),
    };
    case 'tagging': return {
      title: c.title,
      detail: !running && tagging.get().error ? L(tagging.get().error ?? '') : `${c.done} / ${c.total}`,
    };
    case 'importing': return {
      title: c.waiting ? L('activity.importWaiting') : L('activity.importing'),
      detail: running
        ? L('activity.importProgress', c.folders_done, c.folders_total, c.files_done) + (c.issues > 0 ? L('activity.importIssues', c.issues) : '')
        : L('activity.importSummary', c.folders_done, c.folders_total, c.files_done, c.issues),
    };
    case 'sync': {
      const r = c.receiving;
      if (!r) return { title: L('activity.syncing'), detail: L('activity.syncDetail') };
      return {
        title: L('activity.receiving'),
        detail: L('activity.filesLeft', r.left)
          + (r.total_bytes > 0
            ? ` · ${size(r.left_bytes)}${L('activity.received', r.received, r.total, size(r.bytes), size(r.total_bytes))}`
            : L('activity.receivedShort', r.received, r.total, size(r.bytes)))
          + (r.current_percent == null ? '' : L('activity.currentFile', r.current_percent)),
      };
    }
  }
}

const endings: Record<string, string> = {
  succeeded: 'activity.done', partial: 'activity.partial', failed: 'activity.failed', cancelled: 'models.cancelled', paused: 'activity.paused',
};

function syncState(c: { trouble: boolean; last_sync: number }): string {
  if (c.trouble) return L('sync.state.failed');
  if (!c.last_sync) return L('sync.state.waiting');
  return L('sync.state.lastOK') + new Date(c.last_sync * 1000).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit', hourCycle: 'h23' });
}

function activity(c: Card): Activity {
  const { title, detail } = words(c);
  // no success signal for a sync session as a whole: its page says how each device went
  const over = c.kind === 'sync'
    ? { title: syncState(c), detail: L('activity.syncSeePage') }
    : { title: `${L(endings[c.state] ?? 'activity.stopped')} · ${title.replace(L('activity.running'), '')}`, detail };
  return {
    kind: c.kind, ...(c.state === 'running' ? { title, detail } : over),
    progress: c.progress ?? undefined, previewPath: c.preview, previewIsVideo: c.preview_is_video,
  };
}

export function ActivityPanel() {
  const viewer = useStore(viewerState);
  const [list, setList] = useState<Activity[]>([]);
  const lastDlRecent = useRef<string | null>(null);
  const wasRunning = useRef(new Set<ActivityKind>());

  // Resume interrupted downloads 3s after startup (matching ActivityCenter.resumeInterruptedDownloads)
  useEffect(() => {
    const t = window.setTimeout(async () => {
      try {
        const s = await core.read<LibraryStats>(core.b.tl_stats());
        if (s.pending_jobs > 0) {
          const dl = await core.read<DownloadStatus>(core.b.tl_download_status()).catch(() => null);
          // through the core's outbox, with the saved options: what waits there goes too, and
          // nothing goes while downloads are paused (it answers "resume first" then)
          if (!dl?.running) await askOutbox({ do: 'continue' }).catch(() => null);
        }
      } catch { /* ignore */ }
    }, 3000);
    return () => window.clearTimeout(t);
  }, []);

  useEffect(() => {
    let live = true;
    let timer = 0;
    const tick = async () => {
      // a hidden window asks for nothing (it is read again as soon as it is shown)
      if (!document.hidden) {
        const cards = await core.read<Card[]>(core.b.tl_activity()).catch(() => []);
        if (!live) return;
        const recent = cards.find((c) => c.kind === 'download' && c.state === 'running')?.preview;
        if (recent && recent !== lastDlRecent.current) {
          lastDlRecent.current = recent;
          void refreshLibrary();
        }
        const running = new Set(cards.filter((c) => c.state === 'running').map((c) => c.kind));
        if ([...wasRunning.current].some((kind) => kind !== 'tagging' && !running.has(kind))) libraryChanged();
        wasRunning.current = running;
        setList(cards.map(activity));
      }
      if (live) timer = window.setTimeout(tick, 500);
    };
    void tick();
    return () => { live = false; window.clearTimeout(timer); };
  }, []);

  const show = list.length > 0 && !viewer;
  // the last cards stay while the panel fades out
  const [shown, setShown] = useState<Activity[]>([]);
  useEffect(() => { if (list.length > 0) setShown(list); }, [list]);

  return (
    <div className={`activity-panel${show ? ' is-shown' : ''}`} aria-live="polite" aria-hidden={!show}>
      {(list.length > 0 ? list : shown).map((a) => (
        <ActivityRow
          key={a.kind}
          kind={a.kind}
          title={a.title}
          detail={a.detail}
          progress={a.progress}
          previewPath={a.previewPath}
          previewIsVideo={a.previewIsVideo}
        />
      ))}
    </div>
  );
}
