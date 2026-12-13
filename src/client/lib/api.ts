/**
 * The REST client. Every failure becomes an ApiFailure with a message fit to
 * show on screen; a 401 also tells the app the session has ended.
 */
import type { ApiErrorBody } from '../../shared/types.ts';

export class ApiFailure extends Error {
  constructor(
    readonly status: number,
    readonly code: string,
    message: string,
    readonly fields?: Record<string, string>,
    readonly requestId?: string,
  ) {
    super(message);
    this.name = 'ApiFailure';
  }

  /** No response at all: offline, or the server is unreachable. */
  get offline(): boolean {
    return this.status === 0;
  }
}

type Listener = () => void;
const sessionEndedListeners = new Set<Listener>();

export function onSessionEnded(l: Listener): () => void {
  sessionEndedListeners.add(l);
  return () => sessionEndedListeners.delete(l);
}

function isErrorBody(v: unknown): v is ApiErrorBody {
  if (typeof v !== 'object' || v === null || !('error' in v)) return false;
  const err = (v as { error: unknown }).error;
  return typeof err === 'object' && err !== null && typeof (err as { message?: unknown }).message === 'string';
}

export interface RequestOptions {
  signal?: AbortSignal;
  headers?: Record<string, string>;
  /** Send this text as the body instead of JSON. */
  rawBody?: string | Blob;
  /** Return the response itself (downloads). */
  rawResponse?: boolean;
}

export async function request<T>(method: string, path: string, body?: unknown, opts: RequestOptions = {}): Promise<T> {
  const headers: Record<string, string> = { 'x-requested-with': 'budgie', ...opts.headers };
  let payload: BodyInit | undefined;
  if (opts.rawBody !== undefined) {
    payload = opts.rawBody;
  } else if (body !== undefined) {
    headers['content-type'] = 'application/json';
    payload = JSON.stringify(body);
  }
  let res: Response;
  try {
    res = await fetch(path, { method, headers, body: payload, credentials: 'same-origin', signal: opts.signal ?? null, cache: 'no-store' });
  } catch (e) {
    if (e instanceof DOMException && e.name === 'AbortError') throw e;
    throw new ApiFailure(0, 'offline', navigator.onLine ? "Can't reach the server. Check your connection and try again." : "You're offline. This needs a connection.");
  }
  if (res.ok) {
    if (opts.rawResponse) return res as T;
    if (res.status === 204) return undefined as T;
    return (await res.json()) as T;
  }
  let data: unknown = null;
  try {
    data = await res.json();
  } catch {
    // Not JSON (a proxy's error page).
  }
  if (res.status === 401) for (const l of sessionEndedListeners) l();
  if (isErrorBody(data)) {
    const e = data.error;
    throw new ApiFailure(res.status, e.code, e.message, e.fields, e.requestId);
  }
  const message =
    res.status === 502 || res.status === 503 || res.status === 504
      ? 'The server is unavailable right now. Please try again in a moment.'
      : `The server answered ${res.status} ${res.statusText}`.trim();
  throw new ApiFailure(res.status, 'http_error', message);
}

export const api = {
  get: <T>(path: string, opts?: RequestOptions) => request<T>('GET', path, undefined, opts),
  post: <T>(path: string, body?: unknown, opts?: RequestOptions) => request<T>('POST', path, body ?? {}, opts),
  patch: <T>(path: string, body: unknown, opts?: RequestOptions) => request<T>('PATCH', path, body, opts),
  del: <T>(path: string, opts?: RequestOptions) => request<T>('DELETE', path, undefined, opts),
};
