/**
 * HTTP plumbing: typed API errors, JSON responses, validated bodies,
 * request ids, CSRF and rate limiting. Every API error has the shape
 * `{ error: { code, message, fields?, requestId } }` so the client can show
 * the message on screen.
 */
import type { z } from 'zod';
import type { ApiErrorBody } from '../shared/types.ts';
import { classifyDbError } from './db/pg.ts';

export class ApiError extends Error {
  constructor(
    readonly status: number,
    readonly code: string,
    message: string,
    readonly fields?: Record<string, string>,
  ) {
    super(message);
  }
}

export const badRequest = (message: string, fields?: Record<string, string>) =>
  new ApiError(400, 'bad_request', message, fields);
export const unauthorized = (message = 'Please sign in') => new ApiError(401, 'unauthorized', message);
export const forbidden = (message = "You don't have access to this") => new ApiError(403, 'forbidden', message);
export const notFound = (message = 'Not found') => new ApiError(404, 'not_found', message);
export const conflict = (message: string, code = 'conflict') => new ApiError(409, code, message);
export const unavailable = (message = 'The server is busy right now. Please try again in a moment.') =>
  new ApiError(503, 'unavailable', message);

const SECURITY_HEADERS: Record<string, string> = {
  'x-content-type-options': 'nosniff',
  'referrer-policy': 'strict-origin-when-cross-origin',
  'x-frame-options': 'DENY',
  'permissions-policy': 'camera=(), microphone=(), geolocation=(), payment=()',
  'cross-origin-opener-policy': 'same-origin-allow-popups',
};

export function withSecurityHeaders(res: Response, hsts: boolean): Response {
  for (const [k, v] of Object.entries(SECURITY_HEADERS)) if (!res.headers.has(k)) res.headers.set(k, v);
  if (hsts) res.headers.set('strict-transport-security', 'max-age=31536000; includeSubDomains');
  return res;
}

export function json(data: unknown, init: ResponseInit = {}): Response {
  const headers = new Headers(init.headers);
  headers.set('content-type', 'application/json; charset=utf-8');
  headers.set('cache-control', 'no-store');
  return new Response(JSON.stringify(data), { ...init, headers });
}

export function errorResponse(e: ApiError, requestId: string): Response {
  const body: ApiErrorBody = {
    error: {
      code: e.code,
      message: e.message,
      requestId,
      ...(e.fields ? { fields: e.fields } : {}),
    },
  };
  return json(body, { status: e.status });
}

/** Turns zod issues into `{ "path.to.field": "message" }`. */
export function zodFields(error: z.ZodError): Record<string, string> {
  const fields: Record<string, string> = {};
  for (const issue of error.issues) {
    const key = issue.path.map(String).join('.') || '_';
    if (!(key in fields)) fields[key] = issue.message;
  }
  return fields;
}

export function summarizeFields(fields: Record<string, string>): string {
  const entries = Object.entries(fields);
  if (entries.length === 0) return 'Some fields are invalid';
  const [first] = entries;
  const more = entries.length > 1 ? ` (and ${entries.length - 1} more)` : '';
  return `${first![1]}${more}`;
}

/** Reads and validates a JSON body against `schema`, with a size limit. */
export async function readBody<S extends z.ZodType>(req: Request, schema: S, maxBytes: number): Promise<z.infer<S>> {
  const len = Number(req.headers.get('content-length') ?? '0');
  if (len > maxBytes) throw new ApiError(413, 'too_large', 'That request is too large');
  const text = await req.text();
  if (text.length > maxBytes) throw new ApiError(413, 'too_large', 'That request is too large');
  let data: unknown;
  try {
    data = text === '' ? {} : JSON.parse(text);
  } catch {
    throw badRequest('The request body is not valid JSON');
  }
  const parsed = schema.safeParse(data);
  if (!parsed.success) {
    const fields = zodFields(parsed.error);
    throw badRequest(summarizeFields(fields), fields);
  }
  return parsed.data;
}

export function parseWith<S extends z.ZodType>(schema: S, data: unknown): z.infer<S> {
  const parsed = schema.safeParse(data);
  if (!parsed.success) {
    const fields = zodFields(parsed.error);
    throw badRequest(summarizeFields(fields), fields);
  }
  return parsed.data;
}

/** Maps database failures (the schema's own guards) to API errors; null when unexpected. */
export function translateDbError(e: unknown): ApiError | null {
  const f = classifyDbError(e);
  if (!f) return null;
  if (f.kind === 'retry') return new ApiError(503, f.code, `${f.message}. Please try again in a moment.`);
  const status = f.code === 'invalid_data' || f.code.startsWith('invalid_') || f.code === 'missing_value' ? 400 : 409;
  return new ApiError(status, f.code, f.message);
}

// ---------------------------------------------------------------------------
// Rate limiting: fixed one-minute windows per key (IP), in memory.

export class RateLimiter {
  private readonly hits = new Map<string, { windowStart: number; count: number }>();

  constructor(private readonly perMinute: number) {}

  /** True when the request may proceed. */
  take(key: string, now = Date.now()): boolean {
    const w = this.hits.get(key);
    if (!w || now - w.windowStart >= 60_000) {
      this.hits.set(key, { windowStart: now, count: 1 });
      if (this.hits.size > 50_000) this.prune(now);
      return true;
    }
    w.count++;
    return w.count <= this.perMinute;
  }

  private prune(now: number): void {
    for (const [k, w] of this.hits) if (now - w.windowStart >= 60_000) this.hits.delete(k);
  }
}

// ---------------------------------------------------------------------------
// Client IP (X-Forwarded-For only from trusted proxies).

/**
 * The address a request came from: the peer, or, when the peer is a trusted
 * proxy, the nearest X-Forwarded-For hop that is not one of ours.
 * `trusted` comes from `addressMatcher(cfg.trustedProxies)`.
 */
export function clientIp(req: Request, peer: string | null, trusted: (address: string) => boolean): string {
  const p = peer ?? 'unknown';
  if (!trusted(p)) return p;
  const xff = req.headers.get('x-forwarded-for');
  if (!xff) return p;
  const hops = xff
    .split(',')
    .map((s) => s.trim())
    .filter(Boolean);
  // Walk from the right, skipping our own trusted proxies.
  for (let i = hops.length - 1; i >= 0; i--) {
    if (!trusted(hops[i]!)) return hops[i]!.slice(0, 64);
  }
  return p;
}

// ---------------------------------------------------------------------------
// CSRF: state-changing API calls must come from our own pages.

export function checkCsrf(req: Request, expectedOrigin: string | null): ApiError | null {
  const m = req.method;
  if (m === 'GET' || m === 'HEAD' || m === 'OPTIONS') return null;
  if (req.headers.get('x-requested-with') !== 'budgie') {
    return new ApiError(403, 'csrf', 'Request blocked: missing app header. Reload the page and try again.');
  }
  const origin = req.headers.get('origin');
  if (origin && expectedOrigin && origin !== expectedOrigin) {
    return new ApiError(403, 'csrf', 'Request blocked: it came from another site.');
  }
  return null;
}

export function originOf(req: Request): string {
  const u = new URL(req.url);
  return `${u.protocol}//${u.host}`;
}

export function newRequestId(): string {
  return crypto.randomUUID().slice(0, 8);
}
