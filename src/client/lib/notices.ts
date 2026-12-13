/**
 * On-screen messages. Phones have no console, so every failure the person
 * should know about ends up here: toasts for transient news, sticky notices
 * for problems that need attention.
 */
import { createStore } from './store.ts';

export type NoticeKind = 'info' | 'success' | 'warning' | 'error';

export interface Notice {
  id: number;
  kind: NoticeKind;
  title?: string;
  message: string;
  /** Technical detail, shown on request. */
  detail?: string;
  action?: { label: string; run: () => void };
  /** Stays until dismissed. Errors are sticky by default. */
  sticky: boolean;
  at: number;
  /** Repeated identical notices collapse into one with a count. */
  count: number;
}

export const notices = createStore<Notice[]>([]);

let nextId = 1;
const timers = new Map<number, ReturnType<typeof setTimeout>>();

export function dismiss(id: number): void {
  const t = timers.get(id);
  if (t) clearTimeout(t);
  timers.delete(id);
  notices.set((list) => list.filter((n) => n.id !== id));
}

export function notify(input: {
  kind?: NoticeKind;
  title?: string;
  message: string;
  detail?: string;
  action?: Notice['action'];
  sticky?: boolean;
}): number {
  const kind = input.kind ?? 'info';
  const sticky = input.sticky ?? kind === 'error';
  const list = notices.get();
  const same = list.find((n) => n.kind === kind && n.message === input.message && n.title === input.title);
  if (same) {
    notices.set(list.map((n) => (n.id === same.id ? { ...n, count: n.count + 1, at: Date.now() } : n)));
    return same.id;
  }
  const id = nextId++;
  const notice: Notice = { id, kind, sticky, at: Date.now(), count: 1, ...input };
  // Keep the list short: drop the oldest non-sticky first.
  let next = [...list, notice];
  while (next.length > 5) {
    const i = next.findIndex((n) => !n.sticky);
    next.splice(i >= 0 ? i : 0, 1);
  }
  notices.set(next);
  // Warnings and anything with an action (Undo) stay long enough to read and use.
  if (!sticky) timers.set(id, setTimeout(() => dismiss(id), kind === 'warning' || input.action ? 8000 : 4500));
  return id;
}

/** A readable message for anything thrown. */
export function messageOf(e: unknown): string {
  if (e instanceof Error) return e.message || e.name;
  if (typeof e === 'string') return e;
  try {
    return JSON.stringify(e);
  } catch {
    return String(e);
  }
}

export function reportError(e: unknown, title = 'Something went wrong'): void {
  const detail = e instanceof Error && e.stack ? e.stack.split('\n').slice(0, 6).join('\n') : undefined;
  notify({ kind: 'error', title, message: messageOf(e), ...(detail ? { detail } : {}) });
}

/** Surfaces errors nothing else caught (they would only reach the console). */
export function captureGlobalErrors(): void {
  window.addEventListener('error', (e) => {
    // Resource load failures have no error object; the boot loader reports those during startup.
    if (!e.error) return;
    reportError(e.error, 'Unexpected error');
  });
  window.addEventListener('unhandledrejection', (e) => {
    const reason: unknown = e.reason;
    if (reason instanceof DOMException && reason.name === 'AbortError') return;
    reportError(reason, 'Unexpected error');
  });
}
