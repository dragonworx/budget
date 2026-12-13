/**
 * Settings that persist on this device (localStorage), such as the theme and
 * the timeline's date range. Values are JSON; every read is validated, so a
 * corrupt or outdated value falls back to the default. Changes reach other
 * components and other tabs.
 */
import { useCallback, useSyncExternalStore } from 'react';

const PREFIX = 'budgie.prefs.v1.';

type Validator<T> = (v: unknown) => v is T;

const listeners = new Map<string, Set<() => void>>();
const cache = new Map<string, { raw: string | null; value: unknown }>();

function notify(key: string): void {
  for (const l of listeners.get(key) ?? []) l();
}

if (typeof window !== 'undefined') {
  window.addEventListener('storage', (e) => {
    if (e.key?.startsWith(PREFIX)) notify(e.key.slice(PREFIX.length));
  });
}

function readRaw(key: string): string | null {
  try {
    return localStorage.getItem(PREFIX + key);
  } catch {
    return null;
  }
}

export function getPref<T>(key: string, fallback: T, valid: Validator<T>): T {
  const raw = readRaw(key);
  const hit = cache.get(key);
  if (hit && hit.raw === raw) return hit.value as T;
  let value: T = fallback;
  if (raw !== null) {
    try {
      const parsed: unknown = JSON.parse(raw);
      if (valid(parsed)) value = parsed;
    } catch {
      // Fall back to the default.
    }
  }
  cache.set(key, { raw, value });
  return value;
}

export function setPref<T>(key: string, value: T): void {
  try {
    localStorage.setItem(PREFIX + key, JSON.stringify(value));
  } catch {
    // Storage full or blocked (private mode): the setting lasts for this visit only.
    cache.set(key, { raw: readRaw(key), value });
  }
  notify(key);
}

export function removePref(key: string): void {
  try {
    localStorage.removeItem(PREFIX + key);
  } catch {
    // Ignore.
  }
  cache.delete(key);
  notify(key);
}

export function usePref<T>(key: string, fallback: T, valid: Validator<T>): [T, (v: T) => void] {
  const subscribe = useCallback(
    (l: () => void) => {
      let set = listeners.get(key);
      if (!set) listeners.set(key, (set = new Set()));
      set.add(l);
      return () => set!.delete(l);
    },
    [key],
  );
  const value = useSyncExternalStore(
    subscribe,
    () => getPref(key, fallback, valid),
    () => fallback,
  );
  const set = useCallback((v: T) => setPref(key, v), [key]);
  return [value, set];
}

// Validators

export const isString = (v: unknown): v is string => typeof v === 'string';
export const isNumber = (v: unknown): v is number => typeof v === 'number' && Number.isFinite(v);
export const isBoolean = (v: unknown): v is boolean => typeof v === 'boolean';
export function oneOf<const T extends readonly string[]>(values: T): Validator<T[number]> {
  return (v: unknown): v is T[number] => typeof v === 'string' && (values as readonly string[]).includes(v);
}
export const isNullableString = (v: unknown): v is string | null => v === null || typeof v === 'string';
