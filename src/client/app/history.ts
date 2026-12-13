/**
 * In-app Back. Every history entry the app creates records how deep it is, so
 * a Back button can tell whether the previous entry is one of the app's own
 * pages. On the first page (opened from a link, a bookmark or an email) Back
 * goes up to the parent page instead of leaving the app.
 */
const KEY = 'budgieDepth';

function depthOf(state: unknown): number {
  if (state !== null && typeof state === 'object' && KEY in state) {
    const v = (state as Record<string, unknown>)[KEY];
    if (typeof v === 'number' && Number.isInteger(v) && v >= 0) return v;
  }
  return 0;
}

function withDepth(state: unknown, depth: number): Record<string, unknown> {
  const base = state !== null && typeof state === 'object' ? (state as Record<string, unknown>) : {};
  return { ...base, [KEY]: depth };
}

/** Call once at startup, before the router navigates. */
export function trackHistory(): void {
  const push = history.pushState.bind(history);
  const replace = history.replaceState.bind(history);
  history.pushState = (state: unknown, unused: string, url?: string | URL | null) => push(withDepth(state, depthOf(history.state) + 1), unused, url);
  history.replaceState = (state: unknown, unused: string, url?: string | URL | null) => replace(withDepth(state, depthOf(history.state)), unused, url);
}

/** Whether the previous history entry is one of the app's pages. */
export function canGoBack(): boolean {
  return depthOf(history.state) > 0;
}
