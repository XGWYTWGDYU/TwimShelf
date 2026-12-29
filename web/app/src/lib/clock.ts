// Another device whose clock is off: said on the sync page, and once per device in a message, as in
// the other apps (automatic deletion and merging go by the time).
import { L, type PeerInfo, type SyncStatus } from '@twimshelf/core';
import { toast } from '../components/toast';
import { core } from './core';

export function clockSkewText(p?: PeerInfo): string | null {
  if (!p?.clock_warning || p.clock_skew_ms == null) return null;
  const mins = Math.abs(p.clock_skew_ms) / 60_000;
  const amount = mins >= 120
    ? L('time.hoursValue', Math.round(mins / 60))
    : L('time.minutesValue', Math.round(mins));
  return L('sync.clock.skew', p.clock_skew_ms > 0 ? L('sync.clock.ahead', amount) : L('sync.clock.behind', amount));
}

export function watchClocks(): () => void {
  const said = new Set<string>();
  const look = () => void core.read<SyncStatus>(core.b.tl_sync_status()).then((s) => {
    for (const p of s.peers) {
      const skew = clockSkewText(p);
      if (skew && !said.has(p.device)) { said.add(p.device); toast(L('sync.clock.warning', p.name, skew)); }
    }
  }).catch(() => {});
  const id = window.setInterval(look, 60_000);
  look();
  return () => window.clearInterval(id);
}
