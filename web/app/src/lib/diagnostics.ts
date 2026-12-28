// The page's errors, in the library's diagnostics (on the server this page came from, which is
// the user's own; the user exports them or not).
import { core } from './core';

let written = 0;

export function recordError(area: string, e: unknown, more = ''): void {
  // an error on every frame must not push everything else out of the log
  if (++written > 100) return;
  const head = e instanceof Error ? `${e.name}: ${e.message}` : String(e);
  // (Chromium's stack begins with the message, Safari's and Firefox's do not)
  const stack = e instanceof Error ? e.stack ?? '' : '';
  const text = stack.startsWith(head) ? stack : `${head}\n${stack}`;
  // the page's own address says nothing, and without it the file and line stay readable
  const line = `${text}${more}`.replaceAll(`${location.origin}/`, '').split('\n').slice(0, 24).join('\n');
  void core.b.tl_record('error', area, line).catch(() => {});
}

/** From now on every error nothing else catches is written down. */
export function watchErrors(): void {
  window.addEventListener('error', (e) => {
    // the browser's own notice, not a fault
    if (e.message?.startsWith('ResizeObserver loop')) return;
    if (e.message) recordError('ui', e.error ?? `${e.message} (${e.filename}:${e.lineno}:${e.colno})`);
  });
  window.addEventListener('unhandledrejection', (e) => {
    // work that was called off
    if (e.reason instanceof DOMException && e.reason.name === 'AbortError') return;
    recordError('async', e.reason);
  });
}
