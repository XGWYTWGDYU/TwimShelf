import { Fragment, useEffect, useRef, useState, type ReactNode } from 'react';
import { L, type CookieCheck, type DownloadRequest, type DownloadStatus } from '@twimshelf/core';
import {
  CheckCircle2, ChevronDown, Download, FilePlus, FileText, Folder, GitBranch, Hash, KeyRound,
  Minus, Pause, Play, Plus, Route, ShieldCheck, Timer, TriangleAlert, X,
} from 'lucide-react';
import { Button, Spinner, TextField } from '../../components/ui';
import { change, errorText, LoadState, useTask } from '../../components/libraryControls';
import { alertMessage, choose, prompt } from '../../components/pickers';
import { toast } from '../../components/toast';
import { core } from '../../lib/core';
import { useAsync, useInterval, useStore } from '../../lib/hooks';
import { folders, libraryChanged } from '../../lib/library';
import { removeFile, upload, writeText } from './serverFiles';
import { FailedDownloads } from './FailedDownloads';
import {
  defaultDownloadOptions, downloadOptionFile, downloadRoutes,
  readDownloadOptionFile, type DownloadOptions,
} from './downloadLinks';
import {
  ActivityRow, Card, CardRow, PopupSelect, RowDivider, SectionGroup, SettingsScreen, type TileColor,
} from './settingsControls';

type Options = DownloadOptions;
const defaults = defaultDownloadOptions;
let optionWrites: Promise<void> = Promise.resolve();
const routes = downloadRoutes;
const optionFile = downloadOptionFile;
const readOptions = readDownloadOptionFile;

export default function DownloadsPage() {
  const folderList = useStore(folders);
  const options = useAsync(async () => {
    const saved = await readOptions(await optionFile());
    return {
      route: routes.find((route) => route === saved.route) ?? defaults.route,
      concurrency: Number(saved.concurrency) || defaults.concurrency,
      intervalMs: saved.intervalMs == null ? defaults.intervalMs : Number(saved.intervalMs),
      folder: typeof saved.folder === 'string' && saved.folder ? saved.folder : null,
    };
  }, []);
  const [localConcurrency, setLocalConcurrency] = useState<number>();
  const [localInterval, setLocalInterval] = useState<number>();
  const [batch, setBatch] = useState<{ name: string; urls: string[] }>();
  const [dropTargeted, setDropTargeted] = useState(false);
  const [batchOptionsExpanded, setBatchOptionsExpanded] = useState(false);
  const fileInput = useRef<HTMLInputElement>(null);
  const saveTimer = useRef<number | undefined>(undefined);
  const task = useTask();
  const status = useAsync(() => core.read<DownloadStatus>(core.b.tl_download_status()), []);
  useInterval(status.reload, status.loading ? null : 1200);
  const current = status.data;
  const done = current?.done ?? 0;
  useEffect(() => { if (done) libraryChanged(); }, [done, current?.generation]);

  async function save(next: Partial<Options>) {
    const write = optionWrites.then(async () => {
      const path = await optionFile();
      const saved = await readOptions(path);
      await writeText(path, JSON.stringify({ ...defaults, ...saved, ...next }));
    });
    optionWrites = write.catch(() => {});
    await write;
    options.reload();
  }

  const update = (next: Partial<Options>) => void task.run(() => save(next));

  // several quick changes (concurrency, then interval) are saved together
  const unsaved = useRef<Partial<Options>>({});
  const scheduleSave = (next: Partial<Options>) => {
    unsaved.current = { ...unsaved.current, ...next };
    if (saveTimer.current !== undefined) window.clearTimeout(saveTimer.current);
    saveTimer.current = window.setTimeout(() => {
      const all = unsaved.current;
      unsaved.current = {};
      void save(all).catch((error) => toast(errorText(error)));
    }, 250);
  };

  function download(urls: string[], bookmarks: boolean, resume = false) {
    if (!options.data) return;
    if (!resume && !urls.length) { toast(L('settings.links.empty')); return; }
    const config = options.data;
    const concurrency = localConcurrency ?? config.concurrency;
    const intervalMs = localInterval ?? config.intervalMs;
    void task.run(async () => {
      const request: DownloadRequest = {
        urls,
        route: config.route,
        concurrency,
        interval_ms: intervalMs,
        folder: config.folder,
        revive: !bookmarks && !resume,
        mark_recent: bookmarks && !resume,
      };
      await change(core.read(resume ? core.b.tl_download_resume(JSON.stringify(request)) : core.b.tl_download_start(JSON.stringify(request))));
      if (!resume && bookmarks) setBatch(undefined);
      status.reload();
    });
  }

  function loadBatchFile(file: File) {
    void task.run(async () => {
      const path = await upload(file);
      try {
        const urls = await core.read<string[]>(core.b.tl_parse_bookmarks(path));
        setBatch({ name: file.name, urls });
      } catch (e) {
        await alertMessage(L('settings.json.unreadable'), L(String((e as Error)?.message ?? 'common.notDone')));
      } finally {
        await removeFile(path).catch(() => {});
      }
    });
  }

  async function createNewFolder() {
    const n = (await prompt(L('common.newFolder'), { placeholder: L('common.folderName'), action: L('common.create') }))?.trim();
    if (!n) return;
    await task.run(async () => {
      const created = await change(core.read<string>(core.b.tl_create_folder(n)).catch(() => n));
      await save({ folder: created });
    });
  }

  const config = options.error ? undefined : options.data;
  const canConfigure = !!config && !task.busy;
  const concurrency = localConcurrency ?? config?.concurrency ?? defaults.concurrency;
  const intervalMs = localInterval ?? config?.intervalMs ?? defaults.intervalMs;

  const finishedCount = (current?.done ?? 0) + (current?.skipped ?? 0) + (current?.failed ?? 0);
  const recentPath = current?.recent.at(-1);

  const folderOptions = [
    { value: '', label: L('common.notIntoFolder') },
    ...(folderList?.folders ?? []).map((f) => ({ value: f.name, label: f.name })),
    ...(config?.folder && !(folderList?.folders ?? []).some((f) => f.name === config.folder) ? [{ value: config.folder, label: config.folder }] : []),
    'separator' as const,
    { value: NEW_FOLDER, label: L('common.newFolderEllipsis') },
  ];
  const stop = (pause: boolean) => void task.run(async () => {
    await change(core.read(core.b.tl_download_stop(pause)));
    status.reload();
  });

  // laid out as on iOS: the running download (what failed, what waits) first; the way and the
  // folder as two menu rows (they hold for the batch too); the batch as rows; the Cookies as rows
  return (
    <SettingsScreen title={L('common.downloadPosts')}>
      {current?.running && (
        <Card tint="accent" spacing={14}>
          <ActivityRow
            kind="download"
            title={L('activity.downloadingPosts')}
            detail={`${finishedCount} / ${current.total}${current.failed > 0 ? L('settings.failedSuffix', current.failed) : ''}${current.active.length ? L('activity.activeSuffix', current.active.length) : ''}`}
            progress={current.total > 0 ? finishedCount / current.total : undefined}
            previewPath={recentPath}
            previewIsVideo={recentPath ? /\.(mp4|mov|m4v|webm)$/i.test(recentPath) : false}
          />
          <RowDivider />
          <ActionRow icon={<Pause size={15} strokeWidth={2} />} color="orange" title={L('settings.pause')} disabled={task.busy} onClick={() => stop(true)} />
          <RowDivider inset={42} />
          <ActionRow icon={<X size={15} strokeWidth={2} />} danger title={L('settings.cancelDownload')} disabled={task.busy} onClick={() => stop(false)} />
        </Card>
      )}

      {current && !current.running && current.paused > 0 && (
        <SectionGroup title={L('settings.paused', current.paused)} note={L('settings.paused.footer')}>
          <Card spacing={14}>
            <ActionRow icon={<Play size={15} strokeWidth={2} />} color="blue" title={L('settings.resume')} disabled={!canConfigure} onClick={() => download([], false, true)} />
            <RowDivider inset={42} />
            <ActionRow icon={<X size={15} strokeWidth={2} />} danger title={L('settings.cancelJobs')} disabled={task.busy} onClick={() => stop(false)} />
          </Card>
        </SectionGroup>
      )}

      <FailedDownloads options={{ concurrency, intervalMs }} refreshKey={`${current?.generation ?? 0}/${current?.failed ?? 0}/${current?.running ?? false}`} />

      {!!options.error && <LoadState error={options.error} reload={options.reload} />}
      {!!status.error && <LoadState error={status.error} reload={status.reload} />}
      {/* the way and the folder first and apart: they hold for the batch import below too */}
      <SectionGroup title={L('settings.section.method')} footer={L('settings.method.footer')}>
        <Card spacing={14}>
          <CardRow icon={<Route size={15} strokeWidth={2} />} color="indigo" title={L('settings.method')}
            trailing={<PopupSelect label={L('settings.method')} value={config?.route ?? defaults.route} disabled={!canConfigure}
              options={[{ value: 'auto', label: L('common.auto') }, { value: 'fx', label: L('settings.method.fx') }, { value: 'cookie', label: L('settings.method.cookie') }]}
              onChange={(v) => update({ route: v as Options['route'] })} />} />
          <RowDivider inset={42} />
          <CardRow icon={<Folder size={15} strokeWidth={2} />} color="teal" title={L('settings.intoFolder')}
            trailing={<PopupSelect label={L('settings.intoFolder')} value={config?.folder ?? ''} disabled={!canConfigure} options={folderOptions}
              onChange={(v) => { if (v === NEW_FOLDER) void createNewFolder(); else update({ folder: v || null }); }} />} />
        </Card>
      </SectionGroup>

      <SectionGroup title={L('settings.batch')}>
        <Card spacing={14}>
          <input
            ref={fileInput}
            type="file"
            accept=".json,application/json"
            hidden
            onChange={(e) => {
              const file = e.target.files?.[0];
              e.target.value = '';
              if (file) loadBatchFile(file);
            }}
          />
          {/* the file: the row chooses it (or takes one dropped on it); the arrow shows the options */}
          <div
            className={`batch-pick-row${dropTargeted ? ' targeted' : ''}`}
            onDragEnter={(e) => { e.preventDefault(); e.stopPropagation(); setDropTargeted(true); }}
            onDragOver={(e) => { e.preventDefault(); e.stopPropagation(); setDropTargeted(true); }}
            onDragLeave={(e) => { e.preventDefault(); e.stopPropagation(); setDropTargeted(false); }}
            onDrop={(e) => {
              e.preventDefault();
              e.stopPropagation();
              setDropTargeted(false);
              const file = e.dataTransfer?.files?.[0];
              if (file) loadBatchFile(file);
            }}>
            <button type="button" className="row-btn" disabled={task.busy} onClick={() => fileInput.current?.click()}>
              <CardRow icon={<FilePlus size={15} strokeWidth={2} />} color="indigo" title={L('settings.batch.pick')} />
            </button>
            <button type="button" className="icon-btn" aria-label={L('models.expand')} aria-expanded={batchOptionsExpanded}
              onClick={() => setBatchOptionsExpanded((open) => !open)}>
              <ChevronDown size={15} strokeWidth={2.2} style={{ transform: batchOptionsExpanded ? 'rotate(180deg)' : undefined, transition: 'transform 160ms ease' }} />
            </button>
          </div>
          {batch && (
            <>
              <RowDivider inset={42} />
              <CardRow icon={<FileText size={15} strokeWidth={2} />} color="green" title={batch.name} trailing={<span className="row-value">{L('mac.batch.count', batch.urls.length)}</span>} />
            </>
          )}
          {batchOptionsExpanded && (
            <>
              <RowDivider inset={42} />
              <CardRow icon={<Hash size={15} strokeWidth={2} />} color="gray" title={L('settings.batch.posts')}
                trailing={<span className="row-value">{batch?.urls.length ? batch.urls.length : '—'}</span>} />
              <RowDivider inset={42} />
              <CardRow icon={<GitBranch size={15} strokeWidth={2} />} color="teal" title={L('settings.batch.concurrency')}
                trailing={<NumberStepper label={L('settings.batch.concurrency')} value={concurrency} min={1} max={16} step={1} disabled={!canConfigure}
                  display={config ? String(concurrency) : '–'}
                  onChange={(v) => { setLocalConcurrency(v); scheduleSave({ concurrency: v }); }} />} />
              <RowDivider inset={42} />
              <CardRow icon={<Timer size={15} strokeWidth={2} />} color="orange" title={L('settings.batch.interval')}
                trailing={<NumberStepper label={L('settings.batch.interval')} value={intervalMs} min={0} max={10000} step={250} disabled={!canConfigure}
                  display={config ? L('settings.batch.seconds', (intervalMs / 1000).toFixed(2)) : '–'}
                  onChange={(v) => { setLocalInterval(v); scheduleSave({ intervalMs: v }); }} />} />
            </>
          )}
          <RowDivider inset={42} />
          <ActionRow icon={<Download size={15} strokeWidth={2} />} color="green" title={L('settings.batch.start')}
            disabled={!canConfigure || !batch?.urls.length} onClick={() => batch && download(batch.urls, true)} />
        </Card>
      </SectionGroup>

      <CookieSettings />
    </SettingsScreen>
  );
}

const NEW_FOLDER = '\u0000new-folder';

/** A row that is a button, as iOS's: the symbol and the title in the accent colour (red when it stops or deletes). */
function ActionRow({ icon, color = 'blue', title, danger, disabled, onClick }: {
  icon: ReactNode; color?: TileColor; title: string; danger?: boolean; disabled?: boolean; onClick: () => void;
}) {
  return (
    <button type="button" className={`row-btn action-row${danger ? ' danger' : ''}`} disabled={disabled} onClick={onClick}>
      <CardRow icon={icon} color={color} danger={danger} title={title} />
    </button>
  );
}

/** − and + on one piece, the value beside them (UIStepper with its value). */
function NumberStepper({ label, value, min, max, step, display, disabled, onChange }: {
  label: string; value: number; min: number; max: number; step: number; display: string; disabled?: boolean; onChange: (v: number) => void;
}) {
  return (
    <span className="number-stepper">
      <span className="row-value">{display}</span>
      <span className="number-stepper-buttons" role="group" aria-label={label}>
        <button type="button" aria-label="−" disabled={disabled || value <= min} onClick={() => onChange(Math.max(min, value - step))}><Minus size={13} strokeWidth={2.4} /></button>
        <button type="button" aria-label="+" disabled={disabled || value >= max} onClick={() => onChange(Math.min(max, value + step))}><Plus size={13} strokeWidth={2.4} /></button>
      </span>
    </span>
  );
}

interface CookieAccount {
  id: string;
  label: string;
  auth_token: string;
  ct0: string;
  screen_name?: string | null;
  created_at: number;
}

function cookieDisplayName(a: CookieAccount): string {
  if (a.label.trim()) return a.label.trim();
  if (a.screen_name) return `@${a.screen_name}`;
  return L('cookie.unnamed');
}

/** The account Cookies, as on iOS: one card, a row for each account and one for 添加账号 Cookie;
 *  a row opens its editor under it (one at a time). */
function CookieSettings() {
  const accounts = useAsync(() => core.read<CookieAccount[]>(core.b.tl_cookies_list()), []);
  /** The open editor: an account's id, '' for a new one, null when every row is closed. */
  const [open, setOpen] = useState<string | null>(null);
  const list = accounts.data ?? [];
  // removed meanwhile (on another device): its editor goes with it
  useEffect(() => {
    if (open && accounts.data && !accounts.data.some((a) => a.id === open)) setOpen(null);
  }, [accounts.data, open]);

  async function removeAccount(acc: CookieAccount) {
    const ok = await choose(L('cookie.delete.title', cookieDisplayName(acc)), L('cookie.delete.message'), [L('common.delete')], { destructive: true });
    if (ok == null) return;
    try { await core.read(core.b.tl_cookie_delete(acc.id)); } catch (e) { await alertMessage(L('mac.deleteFailed'), errorText(e)); }
    setOpen(null);
    accounts.reload();
  }

  const row = (id: string, icon: ReactNode, color: TileColor, title: string, detail?: string) => (
    <button type="button" className="row-btn" aria-expanded={open === id} onClick={() => setOpen((o) => (o === id ? null : id))}>
      <CardRow icon={icon} color={color} title={title} detail={detail}
        trailing={<ChevronDown size={14} strokeWidth={2.2} style={{ transform: open === id ? 'rotate(180deg)' : undefined, transition: 'transform 0.18s' }} />} />
    </button>
  );

  return (
    <SectionGroup title={L('settings.cookie.header')} footer={L('cookie.multi.footer')}>
      {accounts.error ? (
        <LoadState error={accounts.error} reload={accounts.reload} />
      ) : (
        <Card spacing={14}>
          {list.map((acc) => (
            <Fragment key={acc.id}>
              {row(acc.id, <KeyRound size={15} strokeWidth={2} />, 'orange', cookieDisplayName(acc), cookieDetailLine(acc))}
              {open === acc.id && (
                <CookieAccountEditor account={acc} onChanged={accounts.reload}
                  onDone={() => { setOpen(null); accounts.reload(); }} onDelete={() => void removeAccount(acc)} />
              )}
              <RowDivider inset={42} />
            </Fragment>
          ))}
          {row('', <Plus size={15} strokeWidth={2.2} />, 'blue', L('cookie.add'))}
          {open === '' && (
            <CookieAccountEditor onChanged={accounts.reload} onDone={() => { setOpen(null); accounts.reload(); }} />
          )}
        </Card>
      )}
    </SectionGroup>
  );
}

function cookieDetailLine(a: CookieAccount): string {
  const parts: string[] = [];
  if (a.screen_name && a.label.trim()) parts.push(`@${a.screen_name}`);
  parts.push(a.auth_token.length > 4 ? `••••${a.auth_token.slice(-4)}` : '••••');
  return parts.join(' · ');
}

/** The editor under a Cookie row, as on iOS: the three fields with their names above them, what
 *  the last check found (in place, not in a dialog), and 检查 Cookie on the left (not the accent
 *  colour), 取消 or 删除 and 保存 on the right. 保存 waits for both tokens. */
function CookieAccountEditor({ account, onChanged, onDone, onDelete }: {
  account?: CookieAccount;
  onChanged: () => void;
  onDone: () => void;
  onDelete?: () => void;
}) {
  const [current, setCurrent] = useState(account);
  const [label, setLabel] = useState(account?.label ?? '');
  const [authToken, setAuthToken] = useState(account?.auth_token ?? '');
  const [ct0, setCt0] = useState(account?.ct0 ?? '');
  const [screenName, setScreenName] = useState<string | null>(account?.screen_name ?? null);
  const [checking, setChecking] = useState(false);
  const [result, setResult] = useState<{ ok: boolean; text: string } | null>(null);
  const [saving, setSaving] = useState(false);
  const tokens = authToken.trim() && ct0.trim() ? { a: authToken.trim(), c: ct0.trim() } : null;

  // what was checked is not what is typed now
  const typed = (set: (v: string) => void) => (v: string) => {
    set(v);
    if (result) { setResult(null); setScreenName(current?.screen_name ?? null); }
  };

  async function save() {
    if (!tokens) { await alertMessage(L('cookie.fillBoth')); return; }
    setSaving(true);
    try {
      await core.read<CookieAccount>(core.b.tl_cookie_save(JSON.stringify({
        id: current?.id ?? null, label: label.trim(), auth_token: tokens.a, ct0: tokens.c, screen_name: screenName,
      })));
      toast(L('settings.cookie.saved'));
      onDone();
    } catch (e) {
      await alertMessage(L('settings.cookie.notSaved'), errorText(e));
    } finally {
      setSaving(false);
    }
  }

  async function check() {
    if (!tokens) { await alertMessage(L('cookie.fillBoth')); return; }
    setChecking(true);
    setResult(null);
    try {
      const r = await core.read<CookieCheck>(core.b.tl_check_cookies(tokens.a, tokens.c));
      if (!r.error && r.screen_name) {
        setScreenName(r.screen_name);
        setResult({ ok: true, text: L('cookie.signedIn', r.screen_name) });
        // a saved account learns whom it signs in as right away
        if (current) {
          const saved = await core.read<CookieAccount>(core.b.tl_cookie_save(JSON.stringify({
            id: current.id, label: label.trim(), auth_token: tokens.a, ct0: tokens.c, screen_name: r.screen_name,
          })));
          setCurrent(saved);
          onChanged();
        }
      } else {
        const detail = r.error ? L(r.error) : (r.name ?? '');
        setResult({ ok: false, text: detail ? `${L('cookie.invalid')}\n${detail}` : L('cookie.invalid') });
      }
    } catch (e) {
      setResult({ ok: false, text: `${L('cookie.checkFailed')}\n${errorText(e)}` });
    } finally {
      setChecking(false);
    }
  }

  const busy = checking || saving;
  return (
    <div className="cookie-editor">
      <label className="cookie-field"><span>{L('cookie.label')}</span><TextField value={label} onChange={setLabel} /></label>
      <label className="cookie-field mono"><span>auth_token</span><TextField value={authToken} onChange={typed(setAuthToken)} /></label>
      <label className="cookie-field mono"><span>ct0</span><TextField value={ct0} onChange={typed(setCt0)} /></label>
      {result && (
        <div className={`cookie-result${result.ok ? ' ok' : ' bad'}`}>
          {result.ok ? <CheckCircle2 size={15} strokeWidth={2.2} /> : <TriangleAlert size={15} strokeWidth={2.2} />}
          <span>{result.text}</span>
        </div>
      )}
      <div className="cookie-editor-bar">
        <Button disabled={busy} onClick={() => void check()}>
          {checking ? <Spinner /> : <ShieldCheck size={14} strokeWidth={2.2} />}
          <span>{checking ? L('settings.cookie.checking') : L('settings.cookie.check')}</span>
        </Button>
        <div style={{ flex: 1 }} />
        {onDelete
          ? <Button kind="danger" disabled={busy} onClick={onDelete}>{L('common.delete')}</Button>
          : <Button disabled={busy} onClick={onDone}>{L('common.cancel')}</Button>}
        <Button kind="primary" disabled={busy || !tokens} onClick={() => void save()}>{L('common.save')}</Button>
      </div>
    </div>
  );
}
