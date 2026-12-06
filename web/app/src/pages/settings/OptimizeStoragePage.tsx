import { useState } from 'react';
import { L, type OffloadPolicy, type OffloadRunResult, type OffloadStatus, type OffloadSwitchResult, type SyncStatus } from '@twimshelf/core';
import { CloudDownload, HardDrive, Laptop, Play, Server, SlidersHorizontal } from 'lucide-react';
import { Button, Toggle } from '../../components/ui';
import { Select } from '../../components/libraryControls';
import { alertMessage } from '../../components/pickers';
import { toast } from '../../components/toast';
import { core } from '../../lib/core';
import { useAsync, useInterval, useStore } from '../../lib/hooks';
import { libraryChanged, libraryVersion } from '../../lib/library';
import { ensureVideoPosters, LOW_DISK_PRESETS, refusalMessage, roleText, TARGET_PRESETS } from '../../lib/offload';
import { size } from './serverFiles';
import { Card, CardRow, RowDivider, SectionGroup, SettingsScreen } from './settingsControls';

export default function OptimizeStoragePage() {
  const version = useStore(libraryVersion);
  const [running, setRunning] = useState(false);
  const [lastNote, setLastNote] = useState<string | null>(null);

  const live = useAsync(async () => {
    const [status, sync] = await Promise.all([
      core.read<OffloadStatus>(core.b.tl_offload_status()).catch(() => null),
      core.read<SyncStatus>(core.b.tl_sync_status()).catch(() => null),
    ]);
    return { status, sync };
  }, [version]);

  // the counts change without a notification (a pass after a sync): read them every few seconds
  useInterval(live.reload, 5000);

  const status = live.data?.status ?? null;
  const sync = live.data?.sync ?? null;
  const isOn = status?.offloading === true;

  const runPolicy = async () => {
    if (running) return;
    setRunning(true);
    setLastNote(null);
    try {
      // videos first get their posters (without one a video is never removed)
      await ensureVideoPosters();
      const r = await core.read<OffloadRunResult>(core.b.tl_offload_run());
      setLastNote(r.removed > 0 ? L('offload.policy.done', r.removed, size(r.freed_bytes)) : L('offload.policy.doneNone'));
      libraryChanged();
      live.reload();
    } catch (e) {
      setLastNote(String(e));
    } finally {
      setRunning(false);
    }
  };

  const switchRole = async (on: boolean) => {
    try {
      const res = await core.read<OffloadSwitchResult>(core.b.tl_offload_switch(on));
      const refusal = refusalMessage(res);
      if (refusal) {
        await alertMessage(refusal.title, refusal.message);
        live.reload();
        return;
      }
      if (res.switched) {
        libraryChanged();
        live.reload();
        if (on) void runPolicy();
      }
    } catch (e) {
      toast(String(e));
    }
  };

  const setPolicy = async (policy: OffloadPolicy) => {
    try {
      await core.read(core.b.tl_offload_set_policy(JSON.stringify(policy)));
      live.reload();
      void runPolicy();
    } catch (e) {
      toast(String(e));
    }
  };

  const isTarget = status?.policy.mode === 'target';
  const currentBytes = status
    ? (status.policy.mode === 'target' ? status.policy.bytes : status.policy.min_free)
    : LOW_DISK_PRESETS[1];
  const presets = isTarget ? TARGET_PRESETS : LOW_DISK_PRESETS;
  const peers = sync?.peers ?? [];

  // the server keeps every original (the other devices rely on it): no switch, only what it is
  if (status?.server) {
    return (
      <SettingsScreen title={L('offload.title')} parent="sync">
        <SectionGroup footer={L('offload.devices.footer')}>
          <Card spacing={12}>
            <CardRow icon={<Server size={15} strokeWidth={2} />} color="green" title={L('offload.server.note')} />
          </Card>
        </SectionGroup>
      </SettingsScreen>
    );
  }

  return (
    <SettingsScreen title={L('offload.title')} parent="sync">
      <SectionGroup footer={L('offload.footer')}>
        <Card spacing={12}>
          <CardRow
            icon={<CloudDownload size={15} strokeWidth={2} />}
            color="blue"
            title={L('offload.toggle')}
            trailing={<Toggle label={L('offload.toggle')} checked={isOn} onChange={(v) => void switchRole(v)} />}
          />
          {status && (isOn || status.offloaded > 0) && (
            <>
              <RowDivider inset={42} />
              <CardRow
                icon={<HardDrive size={15} strokeWidth={2} />}
                color="teal"
                title={status.offloaded > 0
                  ? L('offload.summary.saved', status.offloaded, size(status.offloaded_bytes))
                  : L('offload.summary.none')}
              />
            </>
          )}
        </Card>
      </SectionGroup>

      {status && isOn && (
        <SectionGroup title={L('offload.section.policy')}>
          <Card spacing={12}>
            <CardRow
              icon={<SlidersHorizontal size={15} strokeWidth={2} />}
              color="indigo"
              title={L('offload.policy.mode')}
              trailing={
                <Select
                  label={L('offload.policy.mode')}
                  value={isTarget ? 'target' : 'low_disk'}
                  options={[
                    { value: 'low_disk', label: L('offload.policy.lowDisk') },
                    { value: 'target', label: L('offload.policy.target') },
                  ]}
                  onChange={(v) => void setPolicy(
                    v === 'target'
                      ? { mode: 'target', bytes: TARGET_PRESETS[2] }
                      : { mode: 'low_disk', min_free: LOW_DISK_PRESETS[1] },
                  )}
                />
              }
            />
            <RowDivider inset={42} />
            <CardRow
              icon={<HardDrive size={15} strokeWidth={2} />}
              color="orange"
              title={isTarget ? L('offload.policy.maxBytes') : L('offload.policy.minFree')}
              trailing={
                <Select
                  label={isTarget ? L('offload.policy.maxBytes') : L('offload.policy.minFree')}
                  value={String(presets.includes(currentBytes) ? currentBytes : presets[1])}
                  options={presets.map((b) => ({ value: String(b), label: size(b) }))}
                  onChange={(v) => {
                    const n = Number(v);
                    void setPolicy(isTarget ? { mode: 'target', bytes: n } : { mode: 'low_disk', min_free: n });
                  }}
                />
              }
            />
            <RowDivider inset={42} />
            <CardRow
              icon={<Play size={15} strokeWidth={2} />}
              color="green"
              title={running ? L('offload.policy.running') : L('offload.policy.runNow')}
              detail={lastNote ?? undefined}
              trailing={<Button disabled={running} onClick={() => void runPolicy()}>{L('offload.policy.runNow')}</Button>}
            />
          </Card>
        </SectionGroup>
      )}

      <SectionGroup title={L('offload.section.devices')} footer={L('offload.devices.footer')}>
        <Card spacing={12}>
          <CardRow
            icon={<Laptop size={15} strokeWidth={2} />}
            color={isOn ? 'blue' : 'green'}
            title={sync?.device_name ? L('offload.thisDeviceNamed', sync.device_name) : L('offload.thisDevice')}
            trailing={<span style={{ color: 'var(--fg-2)', fontSize: 'var(--text-sm)' }}>{isOn ? L('offload.role.offloading') : L('offload.role.full')}</span>}
          />
          {peers.map((p) => (
            <div key={p.device}>
              <RowDivider inset={42} />
              <CardRow
                icon={p.server ? <Server size={15} strokeWidth={2} /> : <Laptop size={15} strokeWidth={2} />}
                color={p.server || p.keeps_originals ? 'green' : 'gray'}
                title={p.name}
                trailing={<span style={{ color: 'var(--fg-2)', fontSize: 'var(--text-sm)' }}>{roleText(p)}</span>}
              />
            </div>
          ))}
        </Card>
      </SectionGroup>
    </SettingsScreen>
  );
}
