import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { test } from 'node:test';

const css = (f: string) => readFileSync(join(import.meta.dirname, '../src/pages/settings', f), 'utf8');

test('settings rows show no icon, so the Cookie fields start where the titles do', () => {
  assert.match(css('SettingsPanel.css'), /\.card-row > \.icon-tile[^{]*\{ display: none; \}/);
  const padding = /\.cookie-editor \{[^}]*padding: ([^;]+);/.exec(css('settings.css'))?.[1].split(' ');
  assert.ok(padding);
  assert.equal(padding[3] ?? padding[1] ?? padding[0], '0');
});
