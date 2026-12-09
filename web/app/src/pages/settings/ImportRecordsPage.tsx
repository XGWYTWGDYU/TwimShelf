import { useDeferredValue, useEffect, useMemo, useState } from 'react';
import { L, type DeletedReports, type FeedItem, type ImportDuplicate, type ImportIssue, type ImportReport } from '@twimshelf/core';
import { Check, ChevronLeft, ImageOff, Play, TriangleAlert } from 'lucide-react';
import { Button, Dialog } from '../../components/ui';
import { change, LoadState, useTask } from '../../components/libraryControls';
import { alertMessage, choose } from '../../components/pickers';
import { core } from '../../lib/core';
import { useAsync, useStore } from '../../lib/hooks';
import { libraryVersion } from '../../lib/library';
import { mediaViewPath } from '../../lib/offload';
import { thumb } from '../../lib/thumbs';
import { exportFile, fileName, size } from './serverFiles';
import {
  Card, CardRow, Pill, PopupSelect, RowDivider,
  SectionGroup, SettingsScreen,
} from './settingsControls';

export type RecordRow = [file: string, date: number, source: string, issues: number];

const CATEGORY_ORDER = [
  'not_media', 'unsupported', 'unreadable', 'ignored_location', 'unsafe_path',
  'duplicate', 'in_bin', 'post_not_imported', 'post_hidden', 'post_merged', 'post_text_truncated',
] as const;
const KNOWN_CATEGORIES = new Set<string>(CATEGORY_ORDER);

export function sourceDisplay(source?: string | null): string {
  const trimmed = source?.trim();
  if (!trimmed) return L('import.source.unknown');
  return fileName(trimmed) || L('import.source.unknown');
}

export function categoryTitle(cat: string): string {
  return KNOWN_CATEGORIES.has(cat) ? L(`import.cat.${cat}`) : L('sidebar.other');
}

export function formatImportSummary(r: ImportReport): string {
  let t = L('import.summary.read', r.entries, r.sidecars, r.system_files);
  t += L('import.summary.added', Math.max(0, r.posts - r.merged_posts - r.posts_without_media), r.new_media);
  const byCat = new Map<string, number>();
  for (const issue of r.issues ?? []) {
    const key = KNOWN_CATEGORIES.has(issue.category) ? issue.category : '';
    byCat.set(key, (byCat.get(key) ?? 0) + 1);
  }
  const orderedKeys = [...byCat.keys()].sort((a, b) => {
    const ia = CATEGORY_ORDER.indexOf(a as typeof CATEGORY_ORDER[number]);
    const ib = CATEGORY_ORDER.indexOf(b as typeof CATEGORY_ORDER[number]);
    return (ia < 0 ? 999 : ia) - (ib < 0 ? 999 : ib);
  });
  for (const key of orderedKeys) {
    t += L('import.summary.issue', categoryTitle(key), byCat.get(key)!);
  }
  if (r.folder) t += L('import.summary.folder', r.folder, r.folder_added);
  if (r.to_bin > 0) t += L('import.summary.toBin', r.to_bin);
  if (r.renames_restored + r.folders_restored > 0) {
    t += L('import.summary.restored', r.renames_restored, r.folders_restored);
  }
  t += (r.issues?.length ?? 0) === 0 ? L('import.summary.allOK') : L('import.summary.canView');
  if (r.incomplete) t += `\n${r.incomplete}`;
  return t;
}

export async function deleteImportRecordsFlow(files: string[], what: string): Promise<boolean> {
  if (!files.length) return false;
  const ok = await choose(
    L('mac.importHistory.deleteTitle', what),
    L('import.deleteAll.message'),
    [L('common.delete')],
    { destructive: true },
  );
  if (ok == null) return false;
  const result = await change(
    core.readJson<DeletedReports>('tl_delete_import_reports', { reports: files }),
  );
  await alertMessage(
    L('mac.importHistory.deleted', result.reports),
    result.sources > 0 ? L('mac.importHistory.freed', result.sources, size(result.bytes)) : '',
  );
  return true;
}

type SortKey = 'cat' | 'path' | 'reason' | 'same';

/** What exporting the files unchanged writes (a duplicate is in the library already). */
export const isExported = (i: ImportIssue) => !i.category.startsWith('post_') && i.category !== 'duplicate' && i.category !== 'unsafe_path';

/** The file the browser can show of a library media: the original, or its preview when the
 *  original is on other devices. */
async function viewUrl(item: FeedItem): Promise<string | null> {
  if (item.kind === 'photo') return thumb(item, 1024, 0, 'whole').catch(() => null);
  if (!item.offloaded) return core.fileUrl(item.path);
  const vp = await mediaViewPath(item.media_id);
  return vp ? core.fileUrl(vp.path) : null;
}

function DuplicateTile({ d, index, onOpen }: { d: ImportDuplicate; index: number; onOpen: () => void }) {
  const [url, setUrl] = useState<string>();
  const item = d.item;
  useEffect(() => {
    if (!item) return;
    let live = true;
    thumb(item, 256, index).then((u) => { if (live) setUrl(u); }).catch(() => {});
    return () => { live = false; };
  }, [item, index]);
  const name = sourceDisplay(d.path);
  return (
    <button
      type="button"
      className="dup-tile"
      data-testid={`dup-${index}`}
      disabled={!item}
      title={d.path}
      aria-label={item ? name : `${name}${L('list.separator')}${L('import.dups.gone')}`}
      onClick={onOpen}>
      <span className="dup-picture">
        {item ? (url && <img src={url} alt="" />) : <ImageOff size={22} />}
        {item?.kind === 'video' && <span className="dup-play"><Play size={11} fill="currentColor" /></span>}
      </span>
      <span className="dup-name">{name}</span>
      {!item && <span className="dup-gone">{L('import.dups.gone')}</span>}
    </button>
  );
}

/** An import record's duplicates: the library's media with the same content as each file, as tiles
 *  of their own (not 浏览), the imported file's name under each; a tile shows the library's copy
 *  here, large. */
export function ImportDuplicatesDialog({ file, onClose }: { file: string; onClose: () => void }) {
  const list = useAsync(() => core.read<ImportDuplicate[]>(core.b.tl_import_duplicates(file)), [file]);
  const [open, setOpen] = useState<{ item: FeedItem; name: string; url: string | null }>();
  const count = list.data?.length ?? 0;
  return (
    <Dialog
      wide
      title={open ? open.name : L('format.nameDetail', categoryTitle('duplicate'), count)}
      onClose={open ? () => setOpen(undefined) : onClose}
      actions={
        <>
          {open && <Button onClick={() => setOpen(undefined)}><ChevronLeft size={14} /> {categoryTitle('duplicate')}</Button>}
          <Button kind="primary" onClick={onClose}>{L('common.close')}</Button>
        </>
      }>
      {open ? (
        <div className="dup-preview">
          {!open.url ? <ImageOff size={28} />
            : open.item.kind === 'video' ? <video src={open.url} controls autoPlay />
            : <img src={open.url} alt="" />}
        </div>
      ) : !list.data || list.error ? (
        <LoadState error={list.error} reload={list.reload} />
      ) : (
        <>
          <p className="dup-note">{L('import.dups.footer')}</p>
          <div className="dup-grid">
            {list.data.map((d, i) => (
              <DuplicateTile key={i} d={d} index={i} onOpen={() => {
                const item = d.item;
                if (!item) return;
                void viewUrl(item).then((url) => setOpen({ item, name: sourceDisplay(d.path), url }));
              }} />
            ))}
          </div>
        </>
      )}
    </Dialog>
  );
}

export function ImportReportModal({ file, report, date, onClose, onDeleted }: {
  file: string; report: ImportReport; date?: number; onClose: () => void; onDeleted: () => void;
}) {
  const task = useTask();
  const [duplicates, setDuplicates] = useState(false);
  const [catFilter, setCatFilter] = useState('');
  const [query, setQuery] = useState('');
  const deferredQuery = useDeferredValue(query);
  const [sort, setSort] = useState<{ key: SortKey; asc: boolean }>({ key: 'cat', asc: true });

  const issues = report.issues ?? [];
  const addedPosts = Math.max(0, report.posts - report.merged_posts - report.posts_without_media);
  const addedMedia = report.new_media;
  const readCount = report.entries > 0 ? report.entries : addedMedia + issues.length;
  const incomplete = report.incomplete?.trim() || '';

  const grouped = useMemo(() => {
    const map = new Map<string, ImportIssue[]>();
    for (const issue of issues) {
      const k = KNOWN_CATEGORIES.has(issue.category) ? issue.category : 'other';
      if (!map.has(k)) map.set(k, []);
      map.get(k)!.push(issue);
    }
    return [...map.entries()].sort(([a], [b]) => {
      const ia = CATEGORY_ORDER.indexOf(a as typeof CATEGORY_ORDER[number]);
      const ib = CATEGORY_ORDER.indexOf(b as typeof CATEGORY_ORDER[number]);
      return (ia < 0 ? 999 : ia) - (ib < 0 ? 999 : ib);
    });
  }, [issues]);

  const rows = useMemo(() => {
    let base = !catFilter
      ? issues
      : grouped.find(([k]) => k === catFilter)?.[1] ?? [];
    const q = deferredQuery.trim().toLowerCase();
    if (q) {
      base = base.filter((i) =>
        i.path.toLowerCase().includes(q)
        || L(i.reason).toLowerCase().includes(q)
        || categoryTitle(i.category).toLowerCase().includes(q)
        || (i.same_as ?? '').toLowerCase().includes(q));
    }
    const val = (i: ImportIssue): string => {
      switch (sort.key) {
        case 'cat': return categoryTitle(i.category);
        case 'path': return i.path;
        case 'reason': return L(i.reason);
        case 'same': return i.same_as ?? '';
      }
    };
    return [...base].sort((a, b) => {
      const cmp = val(a).localeCompare(val(b));
      return sort.asc ? cmp : -cmp;
    });
  }, [issues, grouped, catFilter, deferredQuery, sort]);

  const filterOptions = [
    { value: '', label: L('import.allIssues', issues.length) },
    ...grouped.map(([k, list]) => ({
      value: k,
      label: L('format.nameDetail', categoryTitle(k), list.length),
    })),
  ];

  const toggleSort = (key: SortKey) => {
    setSort((prev) => (prev.key === key ? { key, asc: !prev.asc } : { key, asc: true }));
  };
  const sortArrow = (key: SortKey) => (sort.key === key ? (sort.asc ? ' ↑' : ' ↓') : '');

  // the library's copies of the duplicates, in place of the record (records from before
  // duplicates named their media have only the list)
  const hasDuplicates = issues.some((i) => i.category === 'duplicate' && i.media_id);
  const hasExportable = issues.some(isExported);
  if (duplicates) return <ImportDuplicatesDialog file={file} onClose={() => setDuplicates(false)} />;

  const metaLines: string[] = [];
  if (report.folder) metaLines.push(L('import.summary.folder', report.folder, report.folder_added).trim());
  if (report.to_bin > 0) metaLines.push(L('import.summary.toBin', report.to_bin).trim());
  if (report.renames_restored + report.folders_restored > 0) {
    metaLines.push(L('import.summary.restored', report.renames_restored, report.folders_restored).trim());
  }
  const sourceLabel = L('import.source').replace(/[:\uFF1A\s]+$/, '');

  return (
    <Dialog
      wide
      title={`${L('import.details')} — ${sourceDisplay(report.source)}`}
      onClose={onClose}
      actions={
        <>
          <Button
            kind="danger"
            disabled={task.busy}
            onClick={() => void task.run(async () => {
              if (await deleteImportRecordsFlow([file], L('mac.importHistory.this'))) {
                onDeleted();
                onClose();
              }
            })}>
            {L('common.delete')}
          </Button>
          <Button kind="primary" onClick={onClose}>{L('common.close')}</Button>
        </>
      }>
      <div className="report-kpi-grid">
        <div className="report-kpi">
          <div className="report-kpi-label">{L('import.summary.readCount')}</div>
          <div className="report-kpi-val">{readCount}</div>
        </div>
        <div className="report-kpi">
          <div className="report-kpi-label">{L('import.summary.addedMedia')}</div>
          <div className="report-kpi-val accent">+{addedMedia}</div>
        </div>
        <div className="report-kpi">
          <div className="report-kpi-label">{L('import.summary.issuesLabel')}</div>
          <div className={`report-kpi-val ${issues.length === 0 ? 'ok' : 'warn'}`}>{issues.length}</div>
        </div>
        <div className="report-kpi" title={report.source ?? undefined}>
          <div className="report-kpi-label">{sourceLabel}</div>
          <div className="report-kpi-val source">{sourceDisplay(report.source)}</div>
          {date != null && <div className="report-kpi-sub">{new Date(date).toLocaleString()}</div>}
        </div>
      </div>

      {metaLines.length > 0 && (
        <p className="report-meta-notes">{metaLines.join('\n')}</p>
      )}
      {incomplete && (
        <p className="report-meta-warn">{incomplete}</p>
      )}

      {issues.length === 0 ? (
        !incomplete && (
          <div className="report-ok-card">
            <span className="report-ok-icon"><Check size={16} strokeWidth={2.5} /></span>
            <div>
              <div className="report-ok-title">{L('import.summary.allOK').trim()}</div>
              <div className="report-ok-detail">{L('import.summary.okDetail', addedPosts, addedMedia)}</div>
            </div>
          </div>
        )
      ) : (
        <>
          <div className="report-toolbar">
            <div className="report-toolbar-group">
              <PopupSelect
                label={L('import.col.category')}
                value={catFilter}
                options={filterOptions}
                onChange={setCatFilter}
              />
              <input
                type="search"
                className="report-search"
                placeholder={L('import.searchPlaceholder')}
                value={query}
                onChange={(e) => setQuery(e.target.value)}
              />
            </div>
            <div className="report-toolbar-group">
              {hasDuplicates && (
                <Button data-testid="importDuplicates" onClick={() => setDuplicates(true)}>{L('import.dups.view')}</Button>
              )}
              {/* (the duplicates are in the library: they are shown, not exported) */}
              {hasExportable && (
                <Button
                  kind="primary"
                  disabled={task.busy}
                  onClick={() => void task.run(async () => {
                    const name = L('import.problemsZip');
                    const { report: count, status } = await exportFile(name, (path) => core.read<number>(core.b.tl_import_export_issues(file, path)));
                    if (status === 'saved') await alertMessage(L('mac.models.exported'), L('import.exported.message', count));
                  })}>
                  {L('import.export')}
                </Button>
              )}
            </div>
          </div>

          <div className="report-table-wrap">
            <table className="report-table">
              <thead>
                <tr>
                  <th style={{ width: 140 }} onClick={() => toggleSort('cat')}>{L('import.col.category')}{sortArrow('cat')}</th>
                  <th style={{ width: 280 }} onClick={() => toggleSort('path')}>{L('import.col.path')}{sortArrow('path')}</th>
                  <th style={{ width: 220 }} onClick={() => toggleSort('reason')}>{L('import.col.reason')}{sortArrow('reason')}</th>
                  <th style={{ width: 150 }} onClick={() => toggleSort('same')}>{L('import.col.match')}{sortArrow('same')}</th>
                </tr>
              </thead>
              <tbody>
                {rows.length === 0 ? (
                  <tr>
                    <td colSpan={4} style={{ textAlign: 'center', color: 'var(--fg-2)', padding: 20 }}>
                      {L('import.noMatch')}
                    </td>
                  </tr>
                ) : (
                  rows.map((issue, idx) => (
                    <tr key={idx}>
                      <td className="selectable">{categoryTitle(issue.category)}</td>
                      <td className="selectable">{issue.path}</td>
                      <td className="selectable">{L(issue.reason)}</td>
                      <td className="selectable">{issue.same_as ?? ''}</td>
                    </tr>
                  ))
                )}
              </tbody>
            </table>
          </div>
        </>
      )}
    </Dialog>
  );
}

export default function ImportRecordsPage() {
  const version = useStore(libraryVersion);
  const records = useAsync(() => core.read<RecordRow[]>(core.b.tl_import_reports()), [version]);
  const [detail, setDetail] = useState<{ file: string; report: ImportReport; date: number }>();
  const task = useTask();

  return (
    <SettingsScreen title={L('common.importRecords')} parent="import-backup">
      {!records.data || records.error ? (
        <LoadState error={records.error} reload={records.reload} />
      ) : (
        <SectionGroup
          title={L('common.importRecords')}
          note={L('import.history.footer')}
          trailing={
            records.data.length > 0 ? (
              <Button
                kind="danger"
                disabled={task.busy}
                onClick={() => void task.run(async () => {
                  const files = records.data!.map(([f]) => f);
                  if (await deleteImportRecordsFlow(files, L('mac.importHistory.all', files.length))) {
                    records.reload();
                  }
                })}>
                {L('mac.deleteAll')}
              </Button>
            ) : undefined
          }>
          <Card spacing={12}>
            {!records.data.length && (
              <div style={{ fontSize: 13, color: 'var(--fg-2)' }}>{L('import.history.none')}</div>
            )}
            {records.data.map(([file, date, source, issues], i) => (
              <div key={file} style={{ display: 'flex', flexDirection: 'column', gap: 12 }}>
                {i > 0 && <RowDivider inset={42} />}
                <CardRow
                  icon={issues === 0 ? <Check size={15} strokeWidth={2.5} /> : <TriangleAlert size={15} strokeWidth={2.2} />}
                  color={issues === 0 ? 'green' : 'orange'}
                  title={sourceDisplay(source)}
                  detail={new Date(date).toLocaleString()}
                  trailing={
                    <>
                      <Pill
                        text={issues === 0 ? L('mac.importHistory.ok') : L('mac.importHistory.issues', issues)}
                        color={issues === 0 ? 'green' : 'orange'}
                      />
                      <Button
                        disabled={task.busy}
                        onClick={() => void task.run(async () => {
                          const report = await core.read<ImportReport>(core.b.tl_import_report(file));
                          setDetail({ file, report, date });
                        })}>
                        {L('mac.viewEllipsis')}
                      </Button>
                      <Button
                        disabled={task.busy}
                        onClick={() => void task.run(async () => {
                          if (await deleteImportRecordsFlow([file], L('mac.importHistory.this'))) {
                            records.reload();
                          }
                        })}>
                        {L('common.delete')}
                      </Button>
                    </>
                  }
                />
              </div>
            ))}
          </Card>
        </SectionGroup>
      )}

      {detail && (
        <ImportReportModal
          file={detail.file}
          report={detail.report}
          date={detail.date}
          onClose={() => setDetail(undefined)}
          onDeleted={() => records.reload()}
        />
      )}
    </SettingsScreen>
  );
}
