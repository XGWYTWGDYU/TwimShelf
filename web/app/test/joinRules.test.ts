import assert from 'node:assert/strict';
import { test } from 'node:test';
import { takeJoined } from '../src/lib/joinRules.ts';

test('a pairing is taken on once, however often the page is opened after it', async () => {
  let key: string | null = null, adopted = 0;
  const look = (join: Parameters<typeof takeJoined>[0]) => takeJoined(join, async () => key, async (k) => { key = k; adopted++; });
  assert.equal(await look({ running: true }), false);
  assert.equal(await look({ running: false, error: 'wrong code' }), false);
  assert.equal(await look({ running: false, account_key: 'a1' }), true);
  // the core still has the result: the page opened again, or the app reloaded
  assert.equal(await look({ running: false, account_key: 'a1' }), false);
  assert.equal(await look({ running: false, account_key: 'a1' }), false);
  assert.equal(adopted, 1);
  assert.equal(await look({ running: false, account_key: 'b2' }), true);
});

test('a key that could not be saved is tried again', async () => {
  const joined = { running: false, account_key: 'a1' };
  await assert.rejects(takeJoined(joined, async () => null, async () => { throw new Error('full'); }));
  assert.equal(await takeJoined(joined, async () => null, async () => {}), true);
});
