// The search field's vocabulary. What a search means is the core's to say (core/src/search/mod.rs):
// `Core.search` asks it. A search is a list of capsule keys (f:author, k:video, d:Trips,
// -r:recent), which do not depend on the language, and the text typed beside them.
import { L } from './i18n';
import type { FeedFilter, MediaKind, SearchFields, SearchScope } from './models';

/** A condition word, as the core lists it. */
export interface SearchKeyword { id: string; key: string; excludable: boolean; word: string; aliases: string[] }

/** A word of the text: as written, what it searches for, and whether it has a minus. */
export interface SearchWord { written: string; term: string; negated: boolean }

/** What a search asks for (`Reading` in core/src/search/mod.rs). */
export interface SearchReading {
  keys: string[];
  words: SearchWord[];
  typed: SearchWord;
  terms: string[];
  scope: SearchScope;
  fields: SearchFields;
  filter: FeedFilter;
  kind: MediaKind | null;
  /** Nothing can match (a word and its opposite): the caller shows nothing without asking. */
  contradictory: boolean;
  empty: boolean;
}

export interface SearchText { keys: string[]; rest: string }

/** A row under the search field (core/src/search/suggest.rs): what it is about, and what the field
 *  holds once it is chosen. */
export interface SuggestedRow {
  id: string;
  kind: 'keyword' | 'term' | 'tag' | 'folder' | 'history' | 'clear_history' | 'no_folders' | 'no_match';
  name: string;
  count: number | null;
  excluded: boolean;
  then: { keys: string[]; text: string } | null;
}
export interface SuggestedSection {
  id: 'conditions' | 'exclude' | 'content' | 'folders' | 'recent' | 'pick_folder' | 'pick_excluded_folder';
  rows: SuggestedRow[];
}

/** The core's questions (`Question` in core/src/search/mod.rs) and their answers. */
export interface SearchAnswers {
  conditions: { ask: 'conditions'; answer: SearchKeyword[] };
  read: { ask: 'read'; keys: string[]; text: string; base?: Partial<FeedFilter>; answer: SearchReading };
  /** A search written out as text: read, or taken apart for the field. */
  parse: { ask: 'parse'; text: string; base?: Partial<FeedFilter>; answer: SearchReading };
  open: { ask: 'open'; text: string; answer: SearchText };
  /** The finished conditions of the text become capsules; null: there are none. */
  split: { ask: 'split'; keys: string[]; text: string; answer: SearchText | null };
  write: { ask: 'write'; keys: string[]; text: string; answer: string };
  /** The written search with more keys (conditions, "t:" words). */
  extend: { ask: 'extend'; text: string; keys: string[]; answer: string };
  append: { ask: 'append'; add: string[]; text: string; keep_typed: boolean; answer: string };
}

let keywords: SearchKeyword[] = [];
export function setKeywords(list: SearchKeyword[]): void { keywords = list; }
/** The condition words of the page's language (asked for as the page starts). */
export function searchKeywords(): SearchKeyword[] { return keywords; }
export function keywordHint(k: SearchKeyword): string { return L(`search.kw.${k.id}.hint`); }

export const PENDING_FOLDER = 'p:folder';
export const termKey = (t: string) => `t:${t}`;
export const folderKey = (n: string) => `d:${n}`;
export const isExcluded = (k: string) => k.startsWith('-');
/** "文件夹" (or "-文件夹") still waiting for its name. */

/** A key as shown in its capsule. */
export function keyTitle(key: string): string {
  const bare = isExcluded(key) ? key.slice(1) : key;
  if (bare.startsWith('t:')) return bare.slice(2);
  if (bare.startsWith('d:')) return L('search.token.folder', bare.slice(2));
  if (bare === PENDING_FOLDER) return L('search.token.folderPending');
  return keywords.find((x) => x.key === bare)?.word ?? bare;
}
