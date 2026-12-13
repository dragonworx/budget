/**
 * Dark / light theme: the saved choice, or the system's. index.html applies
 * it before first paint; this keeps it current.
 */
import { getPref, oneOf, setPref, usePref } from '../lib/prefs.ts';

export const THEMES = ['system', 'dark', 'light'] as const;
export type ThemePref = (typeof THEMES)[number];
const isTheme = oneOf(THEMES);

const media = typeof window !== 'undefined' ? window.matchMedia('(prefers-color-scheme: light)') : null;

export function resolvedTheme(pref: ThemePref): 'dark' | 'light' {
  if (pref === 'system') return media?.matches ? 'light' : 'dark';
  return pref;
}

function apply(): void {
  const theme = resolvedTheme(getPref('theme', 'system', isTheme));
  document.documentElement.setAttribute('data-theme', theme);
  document.querySelector('meta[name="theme-color"]')?.setAttribute('content', theme === 'light' ? '#F5F7FA' : '#0D1117');
}

export function startTheme(): void {
  apply();
  media?.addEventListener('change', apply);
  window.addEventListener('storage', (e) => {
    if (e.key === 'budgie.prefs.v1.theme') apply();
  });
}

export function useThemePref(): [ThemePref, (t: ThemePref) => void] {
  const [pref] = usePref<ThemePref>('theme', 'system', isTheme);
  return [
    pref,
    (t) => {
      setPref('theme', t);
      apply();
    },
  ];
}

/** The theme in effect, updating with the system setting. */
export function currentTheme(): 'dark' | 'light' {
  return document.documentElement.getAttribute('data-theme') === 'light' ? 'light' : 'dark';
}
