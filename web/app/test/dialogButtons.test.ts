import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { test } from 'node:test';

const read = (f: string) => readFileSync(join(import.meta.dirname, '../src/components', f), 'utf8');

test('a question is as wide as its buttons in one row need, whatever the language', () => {
  assert.match(/function Choice\([\s\S]*?\n}/.exec(read('pickers.tsx'))![0], /<Dialog [^>]*\bfit\b/);
  assert.match(read('ui.css'), /\.dialog-fit \{ width: fit-content;/);
});
