/**
 * Name rules shared by the server (authoritative) and the client (live preview).
 */

/** Trim and collapse runs of whitespace to one space. */
export function squish(raw: string): string {
  return raw.trim().replace(/\s+/g, ' ');
}

function titleCaseWord(word: string): string {
  // A word that already has a capital (AGL, eBay, iCloud) is left alone.
  if (word !== word.toLowerCase()) return word;
  let out = '';
  let cap = true;
  for (const ch of word) {
    if (cap && ch !== ch.toUpperCase()) {
      out += ch.toUpperCase();
      cap = false;
    } else {
      out += ch;
      cap = ch === '-' || ch === '/';
    }
  }
  return out;
}

/**
 * Title-cases a name: the first letter of each word, and after "-" or "/".
 * Never lowercases (so acronyms and brand spellings survive).
 */
export function titleCase(raw: string): string {
  const s = squish(raw);
  if (s === '') return s;
  return s.split(' ').map(titleCaseWord).join(' ');
}

/** Case-insensitive key for uniqueness checks (matches SQLite lower() for ASCII, and folds more). */
export function nameKey(name: string): string {
  return squish(name).toLowerCase();
}

/** The reserved category every stream has for balance syncs. */
export const SYNC_CATEGORY_NAME = 'Sync';

export function pluralize(n: number, one: string, many = `${one}s`): string {
  return `${n} ${n === 1 ? one : many}`;
}
