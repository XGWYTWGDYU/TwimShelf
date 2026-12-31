// The sync account of this device. A pairing is followed here, not on the sync page, so that its key
// is saved wherever the user goes meanwhile.
import { L, type SyncStatus } from '@twimshelf/core';
import { change, errorText } from '../components/libraryControls';
import { toast } from '../components/toast';
import { info, readSecret, updateSecrets } from '../pages/settings/serverFiles';
import { core } from './core';
import { takeJoined } from './joinRules';

export async function startSync(key: string): Promise<void> {
  const server = await info();
  await core.read(core.b.tl_sync_start(key, server.device_name));
  await core.read(core.b.tl_discovery_start(server.sync_service, server.device_name, 'linux'));
}

export async function adoptAccount(key: string): Promise<void> {
  await updateSecrets({ 'sync.key': key });
  await core.b.tl_discovery_stop();
  await startSync(key);
}

let following = false;

/** Waits for a pairing under way, if there is one, and takes on the account it gave. */
export async function followJoin(): Promise<void> {
  if (following) return;
  following = true;
  try {
    let { join } = await core.read<SyncStatus>(core.b.tl_sync_status());
    while (join.running) {
      await new Promise((done) => setTimeout(done, 1000));
      ({ join } = await core.read<SyncStatus>(core.b.tl_sync_status()));
    }
    if (await takeJoined(join, () => readSecret('sync.key'), (key) => change(adoptAccount(key)))) toast(L('sync.joined.message'));
  } catch (e) {
    toast(errorText(e));
  } finally {
    following = false;
  }
}
