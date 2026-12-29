import { useState } from 'react';
import { L } from '@twimshelf/core';
import { Button } from '../../components/ui';
import { LoadState, useTask } from '../../components/libraryControls';
import { alertMessage } from '../../components/pickers';
import { core } from '../../lib/core';
import { useAsync } from '../../lib/hooks';
import { dateStamp, exportFile, info, size } from './serverFiles';
import { Card, NavRow, SectionGroup, settings, SettingsScreen } from './settingsControls';

interface DiagnosticFile { name: string; bytes: number; text: string; cut: boolean }

const appInfo = async () => JSON.stringify({
  platform: window.twimshelf?.platform ?? 'web',
  version: window.twimshelf?.appVersion,
  server_version: (await info()).version,
  browser: navigator.userAgent,
  exported_at: new Date().toISOString(),
});

/** 诊断报告: what an export of the diagnostics holds, file by file, the problem log, and the export. */
export default function ReportPage() {
  const report = useAsync(async () => core.read<DiagnosticFile[]>(core.b.tl_diagnostics_preview(await appInfo())), []);
  const [chosen, setChosen] = useState<number>();
  const task = useTask();
  const files = report.data;
  const open = chosen ?? (files?.length ?? 0) - 1;
  const save = () => void task.run(async () => {
    const name = L('settings.diagnostics.fileName', dateStamp()).replaceAll('{app}', L('web.appName'));
    const result = await exportFile(name, async (path) => core.read<number>(core.b.tl_export_diagnostics(path, await appInfo())));
    if (result.status === 'saved') await alertMessage(L('diag.exported'), L('diag.exported.detail', result.report, result.savedName));
  });

  return <SettingsScreen title={L('diag.report')} parent="about">
    {!files ? <LoadState error={report.error} reload={report.reload} /> : <SectionGroup title={L('common.diagnostics')} note={L('diag.contents')}
      trailing={<Button kind="primary" disabled={task.busy} data-testid="export-diagnostics" onClick={save}>{L('common.exportEllipsis')}</Button>}>
      <div className="diagnostics-files">
        <div className="diagnostics-list">
          {files.map((f, i) => <button key={f.name} aria-pressed={i === open} onClick={() => setChosen(i)}>
            <span>{f.name}</span><small>{size(f.bytes)}</small>
          </button>)}
        </div>
        <pre className="selectable">{files[open]?.cut ? '…\n' : ''}{files[open]?.text}</pre>
      </div>
    </SectionGroup>}
    <SectionGroup>
      <Card><NavRow id="report-log" title={L('common.problemLog')} onClick={() => settings('problems')} /></Card>
    </SectionGroup>
  </SettingsScreen>;
}
