import { Fragment, useEffect, useRef, useState, type ReactNode } from 'react';
import { L, type IntegritySummary, type StorageGroup } from '@twimshelf/core';
import {
  AlertTriangle, AppWindow, CheckCircle2, Database, FileArchive, FileText, HardDrive, Image as ImageIcon, Images,
  ChevronRight, Info, LayoutGrid, RefreshCw, ShieldCheck, Sparkles, Trash2, Video,
} from 'lucide-react';
import { Button, Dialog, Empty, Row, Section, Spinner, TextField, Toggle } from '../../components/ui';
import { change, errorText, LoadState, useTask } from '../../components/libraryControls';
import { alertMessage, choose } from '../../components/pickers';
import { toast } from '../../components/toast';
import { showWelcomeModal } from '../../components/WelcomeModal';
import { core } from '../../lib/core';
import { clearVideoFrames, thumbnailDirectories } from '../../lib/thumbs';
import { useAsync, useInterval, useStore } from '../../lib/hooks';
import { libraryChanged, libraryVersion, stats } from '../../lib/library';
import { clearSecrets, dateStamp, exportFile, info, readText, removeFile, size } from './serverFiles';
import { setAuto, selectTagger, stopTagging } from './aiTagging';
import {
  Card, CardRow, NavRow, Pill, RowDivider, runWipeFlow, SectionGroup, SectionHeading, SettingsScreen, SlimBar, settings, ToggleRow,
  type TileColor,
} from './settingsControls';
import { checkForUpdate, updateRepo } from '../../lib/update';

const CLEARABLE_KEYS = new Set(['thumbnails', 'cache', 'bin']);

// one colour per group, the native app's (StorageRing.colors: indigo, orange, red, brown, blue,
// teal, purple, green, gray — the system colours, with their dark-mode values in settings.css)
const GROUP_COLORS: Record<string, string> = {
  app: 'var(--storage-indigo)',
  photos: 'var(--storage-orange)',
  videos: 'var(--storage-red)',
  previews: '#06b6d4',
  bin: 'var(--storage-brown)',
  database: 'var(--storage-blue)',
  libraryOther: 'var(--storage-teal)',
  models: 'var(--storage-purple)',
  thumbnails: 'var(--storage-green)',
  cache: 'var(--storage-gray)',
};

function groupColor(key: string): string {
  return GROUP_COLORS[key] ?? 'var(--storage-gray)';
}

const GROUP_ICONS: Record<string, ReactNode> = {
  app: <AppWindow size={14} strokeWidth={2.2} />,
  photos: <ImageIcon size={14} strokeWidth={2.2} />,
  videos: <Video size={14} strokeWidth={2.2} />,
  previews: <Images size={14} strokeWidth={2.2} />,
  bin: <Trash2 size={14} strokeWidth={2.2} />,
  database: <Database size={14} strokeWidth={2.2} />,
  libraryOther: <FileText size={14} strokeWidth={2.2} />,
  models: <Sparkles size={14} strokeWidth={2.2} />,
  thumbnails: <LayoutGrid size={14} strokeWidth={2.2} />,
  cache: <HardDrive size={14} strokeWidth={2.2} />,
};

function GroupBadge({ group, large }: { group: string; large?: boolean }) {
  return <span className={`storage-badge${large ? ' large' : ''}`} style={{ background: groupColor(group) }}>{GROUP_ICONS[group]}</span>;
}

/** The groups one at a time, quickest first (as the native apps): the page fills in as each comes. */
const MEASURE_ORDER = ['database', 'models', 'app', 'thumbnails', 'cache', 'previews', 'bin', 'videos', 'photos', 'libraryOther'];
/** Shown while measuring before they come, so the page has its shape from the start. */
const ALWAYS = new Set(['photos', 'videos', 'database', 'app']);
const LAST_KEY = 'storage.last';

function lastMeasured(): Record<string, StorageGroup> {
  try {
    const list = JSON.parse(localStorage.getItem(LAST_KEY) ?? '[]') as StorageGroup[];
    return Object.fromEntries(list.map((g) => [g.key, g]));
  } catch { return {}; }
}

function percentOf(part: number, total: number): string {
  if (total <= 0) return '—';
  const p = (part / total) * 100;
  if (p < 0.1) return '<0.1%';
  return p >= 10 ? `${Math.round(p)}%` : `${p.toFixed(1)}%`;
}

function actionTitle(key: string): string {
  return key === 'bin' ? L('trash.emptyEllipsis') : key === 'thumbnails' ? L('storage.action.thumbnails') : key === 'cache' ? L('storage.action.cache') : L(`storage.group.${key}`);
}

/** 存储空间, as the system's Storage page on the Mac: the library's total over a bar of its parts,
 *  推荐 (what can be cleared and how much it frees), and a row for each part with its size and an ⓘ
 *  that opens the part's panel — what it is, its numbers, and what can be done about it. The last
 *  measurement shows at once; each group is replaced as it is measured again. */
export function StoragePage() {
  const version = useStore(libraryVersion);
  const libraryStats = useStore(stats);
  const [groups, setGroups] = useState<Record<string, StorageGroup>>(lastMeasured);
  const [fresh, setFresh] = useState<Set<string>>(() => new Set());
  const [measuring, setMeasuring] = useState(false);
  const [failure, setFailure] = useState<string | null>(null);
  const [panel, setPanel] = useState<string | null>(null);
  const [clearing, setClearing] = useState<string | null>(null);
  const places = useRef<{ extra: { key: string; path: string }[]; clearable: Record<string, string[]> } | null>(null);
  const round = useRef(0);

  async function placesOnce() {
    if (places.current) return places.current;
    const server = await info();
    const clearable: Record<string, string[]> = { thumbnails: thumbnailDirectories(server.cache), cache: [`${server.cache}/fonts`] };
    const extra = [
      ...Object.entries(clearable).flatMap(([key, paths]) => paths.map((path) => ({ key, path }))),
      { key: 'libraryOther', path: server.uploads },
      { key: 'libraryOther', path: server.exports },
    ];
    places.current = { extra, clearable };
    return places.current;
  }

  async function measureGroup(key: string): Promise<StorageGroup> {
    const { extra } = await placesOnce();
    return core.read<StorageGroup>(core.b.tl_storage_group(key, JSON.stringify(extra)));
  }

  async function measure() {
    const me = ++round.current;
    setMeasuring(true);
    setFailure(null);
    setFresh(new Set());
    const got: Record<string, StorageGroup> = {};
    let failed: string | null = null;
    for (const key of MEASURE_ORDER) {
      try {
        const g = await measureGroup(key);
        if (me !== round.current) return;
        got[key] = g;
        setGroups((prev) => ({ ...prev, [key]: g }));
        setFresh((prev) => new Set(prev).add(key));
      } catch (e) {
        failed ??= errorText(e);
      }
    }
    if (me !== round.current) return;
    setMeasuring(false);
    if (failed) setFailure(failed);
    else try { localStorage.setItem(LAST_KEY, JSON.stringify(MEASURE_ORDER.map((k) => got[k]).filter(Boolean))); } catch { /* private window */ }
  }

  // eslint-disable-next-line react-hooks/exhaustive-deps
  useEffect(() => { void measure(); }, [version]);

  const bytes = (key: string) => groups[key]?.bytes ?? 0;
  const parts = MEASURE_ORDER
    .filter((key) => bytes(key) > 0 || (measuring && !fresh.has(key) && ALWAYS.has(key)))
    .sort((a, b) => bytes(b) - bytes(a));
  const shown = parts.filter((key) => bytes(key) > 0);
  const total = shown.reduce((sum, key) => sum + bytes(key), 0);
  const recommendations = [...CLEARABLE_KEYS].filter((key) => bytes(key) > 0).sort((a, b) => bytes(b) - bytes(a));

  async function clearPart(key: string) {
    if (clearing) return;
    const before = bytes(key);
    const pick = await choose(
      key === 'bin' ? L('trash.emptyTitle') : L('storage.clearGroup.title', L(`storage.group.${key}`)),
      L('storage.clear.message', size(before)) + (key === 'bin' ? '\n' + L('storage.clear.binWarning') : ''),
      [L('storage.clear.confirm')],
      { destructive: true },
    );
    if (pick !== 0) return;
    setClearing(key);
    try {
      if (key === 'bin') {
        await change(core.read(core.b.tl_trash_empty()));
      } else {
        if (key === 'thumbnails') await clearVideoFrames();
        const { clearable } = await placesOnce();
        await Promise.all((clearable[key] ?? []).map(removeFile));
      }
      const g = await measureGroup(key);
      setGroups((prev) => ({ ...prev, [key]: g }));
      await alertMessage(L('storage.clear.done', size(Math.max(0, before - g.bytes))));
    } catch (err) {
      toast(errorText(err));
    } finally {
      setClearing(null);
    }
  }

  const sizeText = (key: string) => (groups[key] ? size(bytes(key)) : '—');
  const stale = (key: string) => measuring && !fresh.has(key);

  const wipe = useTask();
  return <SettingsScreen title={L('storage.title')}>
    <Card spacing={12} className="storage-gray">
      <div className="storage-head">
        <span className="storage-head-title">{L('common.library')}</span>
        <span className="storage-head-total">{measuring && <Spinner />}{total > 0 ? size(total) : L('storage.measuring')}</span>
      </div>
      <div className="storage-bar" aria-hidden="true">
        {shown.map((key) => <span key={key} style={{ flexGrow: bytes(key), background: groupColor(key) }} />)}
      </div>
      <div className="storage-legend">
        {shown.map((key) => <span key={key}><i style={{ background: groupColor(key) }} />{L(`storage.group.${key}`)}</span>)}
      </div>
    </Card>
    {failure && <div className="storage-failure">{L('storage.failed', failure)}</div>}

    {recommendations.length > 0 && <SectionGroup title={L('storage.recommendations')}>
      <Card spacing={0} className="storage-list storage-gray">
        {recommendations.map((key, i) => <Fragment key={key}>
          {i > 0 && <RowDivider inset={44} />}
          <button type="button" className="storage-line storage-rec" onClick={() => setPanel(key)}>
            <GroupBadge group={key} />
            <span className="storage-rec-texts">
              <span className="storage-line-title">{actionTitle(key)}</span>
              <span className="storage-rec-detail">{L('storage.rec.free', size(bytes(key)))} {L(`storage.group.${key}.detail`)}</span>
            </span>
            <ChevronRight size={14} strokeWidth={2.2} className="storage-chevron-right" />
          </button>
        </Fragment>)}
      </Card>
    </SectionGroup>}

    <Card spacing={0} className="storage-list storage-gray">
      {parts.map((key, i) => <Fragment key={key}>
        {i > 0 && <RowDivider inset={44} />}
        <div className="storage-line">
          <GroupBadge group={key} />
          <span className="storage-line-title">{L(`storage.group.${key}`)}</span>
          {stale(key) && <Spinner />}
          <span className={`storage-line-size${stale(key) ? ' stale' : ''}`}>{sizeText(key)}</span>
          <button type="button" className="storage-info" aria-label={L(`storage.group.${key}`)} data-testid={`storage-${key}`}
            onClick={() => setPanel(key)}><Info size={17} strokeWidth={1.8} /></button>
        </div>
      </Fragment>)}
    </Card>

    {/* clearing everything this device holds: the last thing on the page that measures it */}
    <Card>
      <CardRow
        title={L('mac.wipe.title')}
        trailing={<Button kind="danger" disabled={wipe.busy} onClick={() => void wipe.run(() => runWipeFlow())}>{L('mac.eraseEllipsis')}</Button>}
      />
    </Card>

    {panel && <StoragePartPanel
      part={panel}
      group={groups[panel]}
      total={total}
      stale={stale(panel)}
      clearing={clearing === panel}
      busy={!!clearing}
      posts={libraryStats?.posts}
      tags={libraryStats?.tags}
      onClear={() => void clearPart(panel)}
      onClose={() => setPanel(null)} />}
  </SettingsScreen>;
}

/** A part's panel (its ⓘ), as the Mac's Storage page opens one: its size and numbers, what it is,
 *  and what can be done about it — clearing it (asked first, with what clearing means), the page
 *  where it is managed, or why it stays. */
function StoragePartPanel({ part, group, total, stale, clearing, busy, posts, tags, onClear, onClose }: {
  part: string; group?: StorageGroup; total: number; stale: boolean; clearing: boolean; busy: boolean;
  posts?: number; tags?: number; onClear: () => void; onClose: () => void;
}) {
  const bytes = group?.bytes ?? 0;
  const files = group?.files ?? 0;
  const canClear = CLEARABLE_KEYS.has(part);
  const note = ({
    bin: 'storage.after.bin', thumbnails: 'storage.after.thumbnails', cache: 'storage.after.cache',
    photos: 'storage.keep.media', videos: 'storage.keep.media', previews: 'storage.keep.previews',
    models: 'storage.keep.models', database: 'storage.keep.database', libraryOther: 'storage.keep.libraryOther',
  } as Record<string, string>)[part] ?? 'storage.keep.app';
  const link: [string, () => void] | null =
    part === 'photos' || part === 'videos' || part === 'previews' ? [L('offload.title'), () => settings('optimize-storage')]
    : part === 'models' ? [L('common.aiModels'), () => settings('ai')]
    : part === 'libraryOther' ? [L('common.importRecords'), () => settings('import-records')]
    : null;
  const facts: [string, string][] = [[L('storage.fact.share'), percentOf(bytes, total)]];
  if (files > 0 && part !== 'app') {
    facts.push([L('storage.fact.files'), String(files)]);
    if (['photos', 'videos', 'bin', 'previews', 'thumbnails'].includes(part)) facts.push([L('storage.fact.average'), size(bytes / files)]);
  }
  if (part === 'database' && posts != null && tags != null) facts.push([L('common.posts'), String(posts)], [L('common.tags'), String(tags)]);
  return <Dialog onClose={onClose} wide
    actions={<>{clearing && <Spinner />}<Button kind="primary" onClick={onClose}>{L('common.done')}</Button></>}>
    <div className="storage-panel">
      <GroupBadge group={part} large />
      <div className="storage-panel-texts">
        <div className="storage-panel-title"><b>{L(`storage.group.${part}`)}</b> – {group ? size(bytes) : L('storage.measuring')}{stale && <Spinner />}</div>
      </div>
    </div>
    <div className="storage-facts">
      {facts.map(([name, value]) => <div key={name} className="storage-fact"><span>{name}</span><span>{value}</span></div>)}
    </div>
    <h4 className="storage-panel-heading">{L('storage.section.about')}</h4>
    <p className="storage-panel-text">{L(`storage.group.${part}.detail`)}</p>
    <h4 className="storage-panel-heading">{L('storage.section.actions')}</h4>
    <p className="storage-panel-text">{L(note)}</p>
    {(canClear || link) && <div className="storage-panel-actions">
      {link && <Button onClick={() => { onClose(); link[1](); }}>{link[0]}</Button>}
      {canClear && <Button kind="danger" disabled={busy || bytes === 0} onClick={onClear}>{actionTitle(part)}</Button>}
    </div>}
  </Dialog>;
}

function integrityText(summary: IntegritySummary): string {
  const last = summary.last;
  if (!last) return L('verify.never', summary.unchecked) + (summary.bad ? L('verify.knownBad', summary.bad) : '');
  if (last.running) return L('verify.checking', last.checked, last.total);
  if (!last.completed_at || ['interrupted', 'failed', 'cancelled'].includes(last.outcome)) {
    return L('verify.stopped', L(last.outcome === 'failed' ? 'verify.failed' : 'verify.interrupted'), last.checked, last.total);
  }
  if (summary.bad) return L('verify.foundBad', summary.bad, summary.unchecked);
  if (summary.unchecked) return L('verify.newSince', summary.unchecked);
  return last.outcome === 'succeeded' ? L('verify.lastOK').trim() : L('verify.lastBad', last.bad);
}

function integrityTone(summary?: IntegritySummary | null): TileColor {
  if (!summary) return 'secondary';
  if (summary.last?.running) return 'accent';
  if (summary.bad > 0) return 'orange';
  if (summary.last?.outcome === 'succeeded' && summary.unchecked === 0) return 'green';
  return 'secondary';
}

/** The project's page (关于 › GitHub). */
const PROJECT_URL = 'https://github.com/XGWYTWGDYU/TwimShelf';

export function AboutPage() {
  const server = useAsync(info, []);
  const [loginItem, setLoginItem] = useState(false);
  const [checkingUpdate, setCheckingUpdate] = useState(false);
  // the server's page: 检查更新 is offered when the server is a GitHub build (it only tells)
  const serverRepo = useAsync(async () => (window.twimshelf?.desktop ? null : (await info()).update_repo ?? null), []);
  useEffect(() => { window.twimshelf?.getLoginItem?.().then(setLoginItem, () => {}); }, []);
  const hasLogin = !!(window.twimshelf?.desktop && window.twimshelf.getLoginItem);
  const hasUpdate = !!updateRepo() || !!serverRepo.data;
  const [extras, setExtras] = useState(() => localStorage.getItem('about.extras') === 'true');
  const [, setTaps] = useState(0);
  const [diagnostics, setDiagnostics] = useState<DiagnosticFile[]>();
  const task = useTask();
  const integrity = useAsync(() => extras ? core.read<IntegritySummary>(core.b.tl_integrity_summary()) : Promise.resolve(null), [extras]);
  const status = integrity.data?.last;
  useInterval(integrity.reload, extras && status?.running && !integrity.loading ? 1000 : null);
  const stopped = !!status?.finished;
  useEffect(() => { if (stopped) libraryChanged(); }, [stopped]);

  const handleIconTap = () => {
    setTaps((prev) => {
      if (prev + 1 >= 10) {
        const next = !extras;
        setExtras(next);
        localStorage.setItem('about.extras', String(next));
        return 0;
      }
      return prev + 1;
    });
  };

  const tone = integrityTone(integrity.data);

  return <SettingsScreen title={L('settings.about')}>
    <div className="about-hero">
      <button
        type="button"
        className="about-icon-btn"
        aria-label={L('web.appName')}
        onClick={handleIconTap}
      >
        {/* Electron passes its own bundled icon; the web app serves its own public icon */}
        <img src={window.twimshelf?.appIcon || './icons/Icon-512.png'} alt="" width="128" height="128" />
      </button>
      <div className="about-title">{L('web.appName')}</div>
      {server.data && <Pill text={L('about.version', server.data.version)} color="secondary" />}
    </div>

    <div className="section-group">
      {/* the welcome opens at once (no "show it next time" switch), and the project's page */}
      <Card>
        <NavRow id="about-welcome" title={L('menu.welcome').replace('{app}', L('web.appName'))} onClick={showWelcomeModal} />
        <RowDivider />
        <NavRow id="about-github" title="GitHub" onClick={() => window.open(PROJECT_URL, '_blank', 'noopener,noreferrer')} />
      </Card>
    </div>

    {/* the app itself: its updates, starting it with the computer, and (in a browser) signing out */}
    {(hasUpdate || hasLogin || !window.twimshelf) && <div className="section-group">
      <Card>
        {hasUpdate && <CardRow
          title={L('update.check')}
          trailing={<Button disabled={checkingUpdate} onClick={() => {
            setCheckingUpdate(true);
            void checkForUpdate(true).finally(() => setCheckingUpdate(false));
          }}>{checkingUpdate ? L('update.checking') : L('update.check')}</Button>} />}
        {hasUpdate && (hasLogin || !window.twimshelf) && <RowDivider />}
        {hasLogin && <ToggleRow
          title={L('settings.launchAtLogin')}
          checked={loginItem}
          onChange={(v) => { void window.twimshelf?.setLoginItem?.(v).then(setLoginItem, () => {}); }} />}
        {!window.twimshelf && <CardRow
          title={L('settings.signOut')}
          detail={L('settings.signOut.footer')}
          trailing={<Button onClick={() => { location.href = '/logout'; }}>{L('settings.signOut')}</Button>} />}
      </Card>
    </div>}

    <div className="section-group">
      <SectionHeading title={L('about.acknowledgments')} />
      <Card>
        <CardRow title="Claude · ChatGPT · Gemini" />
      </Card>
    </div>

    {diagnostics && <DiagnosticsDialog files={diagnostics} close={() => setDiagnostics(undefined)} save={() => {
      setDiagnostics(undefined);
      void task.run(async () => {
        const name = L('settings.diagnostics.fileName', dateStamp()).replaceAll('{app}', L('web.appName'));
        const result = await exportFile(name, async (path) => core.read<number>(core.b.tl_export_diagnostics(path, await appInfo())));
        if (result.status === 'saved') await alertMessage(L('diag.exported'), L('diag.exported.detail', result.report, result.savedName));
      });
    }} />}

    {extras && <div className="section-group">
      <SectionHeading title={L('settings.section.maintenance')} />
      <Card>
        <CardRow
          icon={<ShieldCheck size={17} />}
          color={tone === 'secondary' ? 'green' : tone}
          mascot={!status?.running && integrity.data?.last && integrity.data.bad === 0 && integrity.data.unchecked === 0 ? 'shield' : undefined}
          title={L('mac.integrity')}
          detail={integrity.data ? integrityText(integrity.data) : integrity.error ? L('settings.checkUnreadable') : undefined}
          trailing={status?.running
            ? <Button onClick={() => void task.run(async () => {
              await core.b.tl_verify_cancel();
              integrity.reload();
            })}>{L('settings.stopCheck')}</Button>
            : <Button disabled={task.busy || integrity.loading} onClick={() => void task.run(async () => {
              await core.read(core.b.tl_verify_start());
              integrity.reload();
            })}>{L('settings.check')}</Button>}
        />
        {status?.running && <div style={{ paddingTop: 4 }}>
          <SlimBar value={status.total ? status.checked / status.total : 0} color="accent" />
        </div>}
        <RowDivider />

        <CardRow
          icon={<AlertTriangle size={17} />}
          color="orange"
          title={L('common.problemLog')}
          detail={L('mac.problems.footer')}
          trailing={<Button onClick={() => settings('problems')}>{L('common.view')}</Button>}
        />
        <RowDivider />

        <CardRow
          icon={<FileArchive size={17} />}
          color="accent"
          title={L('mac.diagnostics')}
          detail={L('settings.maintenance.footer')}
          trailing={<Button disabled={task.busy} onClick={() => void task.run(async () => {
            setDiagnostics(await core.read<DiagnosticFile[]>(core.b.tl_diagnostics_preview(await appInfo())));
          })}>{L('mac.exportEllipsis')}</Button>}
        />
      </Card>
    </div>}
  </SettingsScreen>;
}

interface DiagnosticFile { name: string; bytes: number; text: string; cut: boolean }

const appInfo = async () => JSON.stringify({
  platform: window.twimshelf?.platform ?? 'web',
  version: window.twimshelf?.appVersion,
  server_version: (await info()).version,
  browser: navigator.userAgent,
  exported_at: new Date().toISOString(),
});

/** What the export of the diagnostics holds, file by file, before anything is written. */
function DiagnosticsDialog({ files, save, close }: { files: DiagnosticFile[]; save: () => void; close: () => void }) {
  const [open, setOpen] = useState(files.length - 1);
  return <Dialog wide title={L('mac.diagnostics')} onClose={close} actions={<>
    <Button onClick={close}>{L('common.cancel')}</Button>
    <Button kind="primary" onClick={save}>{L('mac.exportEllipsis')}</Button>
  </>}>
    <div className="diagnostics-files">
      <div className="diagnostics-list">
        {files.map((f, i) => <button key={f.name} aria-pressed={i === open} onClick={() => setOpen(i)}>
          <span>{f.name}</span><small>{size(f.bytes)}</small>
        </button>)}
      </div>
      <pre className="selectable">{files[open]?.cut ? '…\n' : ''}{files[open]?.text}</pre>
    </div>
    <p className="diagnostics-note">{L('diag.contents')}</p>
  </Dialog>;
}

interface ProblemEntry {
  id: string;
  ts: string;
  area: string;
  message: string;
  detail?: string;
}

function parseProblemLines(raw: string, startIdx: number): ProblemEntry[] {
  const out: ProblemEntry[] = [];
  const lines = raw.split(/\r?\n/);
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i].trim();
    if (!line) continue;
    if (line.startsWith('{') && line.endsWith('}')) {
      try {
        const obj = JSON.parse(line) as Record<string, unknown>;
        // (the core's older lines have no level: mostly counts)
        const level = String(obj.level ?? 'info');
        if (level === 'info') continue;
        out.push({
          id: `${startIdx}-${i}`,
          ts: typeof obj.t === 'number' ? new Date(obj.t * 1000).toLocaleString() : '',
          // the app's lines have "cat" and "msg", the core's "event", "code" and "data"
          area: String(obj.cat ?? obj.module ?? 'core'),
          message: String(obj.msg ?? [obj.event, obj.code].filter(Boolean).join(' · ')),
          detail: obj.data ? JSON.stringify(obj.data) : undefined,
        });
        continue;
      } catch {
        // fall through to text parser
      }
    }
    const bracket = line.match(/^\[([^\]]+)\]\s*(?:\[([^\]]+)\]\s*)?(.*)$/);
    if (bracket) {
      out.push({
        id: `${startIdx}-${i}`,
        ts: bracket[1] ?? '',
        area: bracket[2] ?? 'log',
        message: bracket[3] || line,
      });
    } else if (/error|warn|fail|问题|错误|失败/i.test(line)) {   // i18n-exempt: words looked for in log lines, not text
      out.push({
        id: `${startIdx}-${i}`,
        ts: '',
        area: 'log',
        message: line,
      });
    }
  }
  return out;
}

export function ProblemsPage() {
  const task = useTask();
  const problems = useAsync(async () => {
    const { library } = await info();
    const files = [
      `${library}/logs/app.1.log`,
      `${library}/logs/app.log`,
      `${library}/logs/diagnostics.log`,
    ];
    const entries: ProblemEntry[] = [];
    for (let i = 0; i < files.length; i++) {
      const text = await readText(files[i]);
      if (text) entries.push(...parseProblemLines(text, i));
    }
    return entries.reverse().slice(0, 200);
  }, []);

  const clearLogs = () => void task.run(async () => {
    const { library } = await info();
    await Promise.allSettled([
      removeFile(`${library}/logs/app.1.log`),
      removeFile(`${library}/logs/app.log`),
      removeFile(`${library}/logs/diagnostics.log`),
      removeFile(`${library}/logs/diagnostics.1.log`),
    ]);
    await problems.reload();
  });

  const list = problems.data ?? [];

  return <SettingsScreen
    title={L('common.problemLog')}
    subtitle={L('mac.problems.footer')}
    parent="about"
    actions={<>
      <Button onClick={problems.reload} disabled={problems.loading}>
        <RefreshCw size={14} /> {L('storage.refresh')}
      </Button>
      {list.length > 0 && <Button kind="danger" disabled={task.busy} onClick={clearLogs}>
        <Trash2 size={14} /> {L('common.clear')}
      </Button>}
    </>}
  >
    {!problems.data || problems.error ? <LoadState error={problems.error} reload={problems.reload} /> : list.length === 0 ? <Card>
      <Empty
        icon={<CheckCircle2 size={32} />}
        title={L('mac.problems.none')}
      >
        <span>{L('mac.problems.footer')}</span>
      </Empty>
    </Card> : <Card>
      {list.map((entry, idx) => <div key={entry.id}>
        {idx > 0 && <RowDivider />}
        <div className="problem-row">
          <div className="problem-row-head">
            <Pill text={entry.area} color="orange" />
            {entry.ts && <span className="problem-row-time">{entry.ts}</span>}
          </div>
          <div className="problem-row-msg">{entry.message}</div>
          {entry.detail && <div className="problem-row-detail">{entry.detail}</div>}
        </div>
      </div>)}
    </Card>}
  </SettingsScreen>;
}

export function WipePage() {
  const [text, setText] = useState('');
  const [models, setModels] = useState(false);
  const task = useTask();
  const word = L('settings.wipe.word');

  const erase = () => {
    if (text.trim() !== word) return;
    void task.run(async () => {
      const server = await info();
      setAuto(false);
      selectTagger('');
      stopTagging();
      await core.b.tl_set_cookies('', '');
      await core.b.tl_discovery_stop();
      await core.b.tl_ext_pair_cancel();
      await change(core.read(core.b.tl_wipe(models)));
      const cleanup = await Promise.allSettled([
        clearSecrets(),
        removeFile(`${server.library}/downloads.queue.json`),
        removeFile(server.uploads),
        removeFile(server.exports),
        removeFile(server.cache),
      ]);
      if (cleanup.some((result) => result.status === 'rejected')) throw new Error('web.wipe.cleanup');
      toast(L('settings.wipe.doneMessage'));
      settings();
    });
  };

  return <SettingsScreen title={L('settings.wipe.button')}>
    <Section footer={L('settings.wipe.footer')}>
      <div className="control-padded control-stack">
        <div className="control-wrap">{L('settings.wipe.message')}{models && L('settings.wipe.modelsToo')}</div>
        <label className="control-field-label">{L('settings.wipe.typeToConfirm', word)}
          <TextField value={text} onChange={setText} onEnter={erase} />
        </label>
      </div>
      <Row title={L('settings.wipe.withModels')} trailing={<Toggle checked={models} onChange={setModels}
        label={L('settings.wipe.withModels')} disabled={task.busy} />} />
      <Row title={L('settings.wipe.title')} danger trailing={<Button kind="danger" disabled={task.busy || text.trim() !== word} onClick={erase}>
        {L(task.busy ? 'settings.wipe.erasing' : 'settings.wipe.confirm')}
      </Button>} />
    </Section>
  </SettingsScreen>;
}
