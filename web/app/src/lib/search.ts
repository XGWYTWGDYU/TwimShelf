// Searches made elsewhere than in the search field: a tag, an author, a grid's own condition.
import { core } from './core';
import { go } from './router';

/** 浏览 with these keys searched, added to the written search `to`. */
export async function searchFor(keys: string[], to = ''): Promise<void> {
  const q = await core.search({ ask: 'extend', text: to, keys });
  go({ page: 'browse', q: q || undefined });
}
