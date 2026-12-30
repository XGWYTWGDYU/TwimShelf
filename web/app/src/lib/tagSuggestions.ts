// The library's tags offered while one is typed: those not there yet, the user's own first.
import type { TagCount } from '@twimshelf/core';

export function suggestTags(all: TagCount[], typed: string, has: (label: string) => boolean): TagCount[] {
  const q = typed.trim().toLowerCase();
  return all
    .filter((t) => !has(t.label) && (!q || t.label.toLowerCase().includes(q)))
    .sort((a, b) => Number(b.user > 0) - Number(a.user > 0) || b.count - a.count || a.label.localeCompare(b.label))
    .slice(0, 40);
}
