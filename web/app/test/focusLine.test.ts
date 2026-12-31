import assert from 'node:assert/strict';
import { readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { test } from 'node:test';

const src = join(import.meta.dirname, '../src');
const rules = readdirSync(src, { recursive: true, encoding: 'utf8' })
  .filter((f) => f.endsWith('.css'))
  .flatMap((f) => [...readFileSync(join(src, f), 'utf8').replace(/\/\*[\s\S]*?\*\//g, '').matchAll(/([^{}]+)\{([^{}]*)\}/g)]
    .map((m) => ({ at: `${f}: ${m[1].trim()}`, selector: m[1], body: m[2] })))
  .filter((r) => r.selector.includes(':focus'));

test('what has the focus shows one line: no ring set apart from the edge, none around it', () => {
  assert.ok(rules.length > 5);
  for (const { at, body } of rules) {
    if (/outline(-color)?:(?!\s*(none|0)\b)/.test(body) && /outline:/.test(body)) assert.match(body, /outline-offset:\s*-/, at);
    const shadow = /box-shadow:([^;]*)/.exec(body)?.[1] ?? '';
    for (const one of shadow.split(/,(?![^(]*\))/)) assert.ok(!/\b0 0 0 [\d.]+px/.test(one) || /inset/.test(one), at);
  }
});
