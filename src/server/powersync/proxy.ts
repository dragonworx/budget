/**
 * Same-origin access to the PowerSync Service: devices talk to /powersync/*
 * on the app's own origin, and the app forwards those requests (streaming
 * responses included) to the service. This keeps one origin for cookies,
 * CORS, TLS and firewalls; the service still checks every request's token.
 *
 * Also serves PowerSync's prebuilt web workers and SQLite WebAssembly from
 * node_modules under /@powersync/ (the bundler cannot rewrite their URLs).
 */
import { normalize, resolve, sep } from 'node:path';
import type { Server } from 'bun';

/** The service paths the web SDK uses. */
const PATHS = new Set(['/sync/stream', '/sync/checkpoint-request', '/write-checkpoint2.json']);

const REQUEST_HEADERS = ['authorization', 'content-type', 'accept', 'x-user-agent', 'user-agent'];
const RESPONSE_HEADERS = ['content-type', 'www-authenticate', 'retry-after'];

/**
 * Aborted once, on shutdown: ends every open stream (devices reconnect to the next server).
 * Kept on globalThis so that streams opened before a `bun --hot` reload end too.
 */
const shared = globalThis as typeof globalThis & { budgieSyncStreams?: AbortController };
const closing = (shared.budgieSyncStreams ??= new AbortController());

export function endSyncStreams(): void {
  closing.abort();
}

export function isPowerSyncPath(pathname: string): boolean {
  return pathname === '/powersync' || pathname.startsWith('/powersync/');
}

export async function proxyPowerSync(req: Request, server: Server<unknown>, upstream: string): Promise<Response> {
  const url = new URL(req.url);
  const path = url.pathname.slice('/powersync'.length);
  if (!PATHS.has(path)) return new Response('Not found', { status: 404 });
  // A sync stream stays open for as long as the device is online.
  server.timeout(req, 0);

  const headers = new Headers();
  for (const h of REQUEST_HEADERS) {
    const v = req.headers.get(h);
    if (v !== null) headers.set(h, v);
  }
  // Bodies pass through untouched, so ask for them uncompressed.
  headers.set('accept-encoding', 'identity');

  let res: Response;
  try {
    res = await fetch(`${upstream}${path}${url.search}`, {
      method: req.method,
      headers,
      body: req.method === 'GET' || req.method === 'HEAD' ? undefined : await req.arrayBuffer(),
      signal: AbortSignal.any([req.signal, closing.signal]),
      redirect: 'manual',
    });
  } catch (e) {
    if (req.signal.aborted) return new Response(null, { status: 499 });
    return Response.json(
      { error: { code: 'sync_unavailable', message: 'The sync service is unreachable right now' } },
      { status: 502, headers: { 'cache-control': 'no-store', 'retry-after': '5' } },
    );
  }
  const out = new Headers({ 'cache-control': 'no-store', 'x-accel-buffering': 'no' });
  for (const h of RESPONSE_HEADERS) {
    const v = res.headers.get(h);
    if (v !== null) out.set(h, v);
  }
  return new Response(res.body, { status: res.status, statusText: res.statusText, headers: out });
}

// ---------------------------------------------------------------------------
// Worker assets

const WORKER_ROOT = resolve(import.meta.dir, '../../../node_modules/@powersync/web/dist');

const TYPES: Record<string, string> = {
  '.js': 'text/javascript; charset=utf-8',
  '.mjs': 'text/javascript; charset=utf-8',
  '.wasm': 'application/wasm',
  '.map': 'application/json; charset=utf-8',
};

/** Serves /@powersync/<path> from the SDK's dist folder (workers and wasm only). */
export async function servePowerSyncAsset(pathname: string, root = WORKER_ROOT): Promise<Response> {
  const rel = decodeURIComponent(pathname.slice('/@powersync/'.length));
  const ext = rel.slice(rel.lastIndexOf('.'));
  const type = TYPES[ext];
  if (!type || rel.includes('\0')) return new Response('Not found', { status: 404 });
  const full = resolve(root, normalize(rel));
  if (!full.startsWith(root + sep)) return new Response('Not found', { status: 404 });
  const file = Bun.file(full);
  if (!(await file.exists())) return new Response('Not found', { status: 404 });
  return new Response(file, {
    headers: {
      'content-type': type,
      // Versioned by the SDK version in the URL the client builds.
      'cache-control': 'public, max-age=86400',
      'cross-origin-resource-policy': 'same-origin',
    },
  });
}
