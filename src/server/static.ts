/**
 * Static files: the brand assets in public/ (both modes) and, in production,
 * the prebuilt client in dist/client (see scripts/build.ts). Client routes
 * fall back to index.html.
 */
import { extname, normalize, resolve, sep } from 'node:path';

export const PUBLIC_DIR = resolve(import.meta.dir, '../../public');
export const DIST_DIR = resolve(import.meta.dir, '../../dist/client');

const TYPES: Record<string, string> = {
  '.html': 'text/html; charset=utf-8',
  '.js': 'text/javascript; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.json': 'application/json; charset=utf-8',
  '.webmanifest': 'application/manifest+json; charset=utf-8',
  '.svg': 'image/svg+xml',
  '.png': 'image/png',
  '.ico': 'image/x-icon',
  '.woff2': 'font/woff2',
  '.woff': 'font/woff',
  '.wasm': 'application/wasm',
  '.map': 'application/json; charset=utf-8',
  '.txt': 'text/plain; charset=utf-8',
};

/**
 * Content Security Policy for the app's pages (Google sign-in is the only third party).
 * `scriptHashes` allow index.html's own inline scripts; the build lists them in csp.json.
 */
export function cspFor(scriptHashes: readonly string[]): string {
  return [
    "default-src 'self'",
    ["script-src 'self' 'wasm-unsafe-eval'", ...scriptHashes, 'https://accounts.google.com/gsi/client'].join(' '),
    "style-src 'self' 'unsafe-inline' https://accounts.google.com/gsi/style",
    "img-src 'self' data: blob: https://*.googleusercontent.com",
    "font-src 'self'",
    "connect-src 'self' https://accounts.google.com/gsi/",
    'frame-src https://accounts.google.com/gsi/',
    "worker-src 'self' blob:",
    "manifest-src 'self'",
    "base-uri 'self'",
    "form-action 'self' https://accounts.google.com",
    "frame-ancestors 'none'",
    "object-src 'none'",
  ].join('; ');
}

const HASH = /^'sha256-[A-Za-z0-9+/]{43}='$/;

/** The CSP for the built index.html, or null when the build is missing or incomplete. */
async function builtCsp(): Promise<string | null> {
  try {
    const raw: unknown = await Bun.file(resolve(DIST_DIR, 'csp.json')).json();
    const list = typeof raw === 'object' && raw !== null && 'scriptHashes' in raw ? raw.scriptHashes : null;
    if (!Array.isArray(list) || !list.every((h): h is string => typeof h === 'string' && HASH.test(h))) return null;
    return cspFor(list);
  } catch {
    return null;
  }
}

/** A file under `root`, or null (never outside it). */
async function fileUnder(root: string, pathname: string): Promise<Bun.BunFile | null> {
  let rel: string;
  try {
    rel = decodeURIComponent(pathname).replace(/^\/+/, '');
  } catch {
    return null;
  }
  if (rel === '' || rel.includes('\0')) return null;
  const full = resolve(root, normalize(rel));
  if (!full.startsWith(root + sep)) return null;
  const file = Bun.file(full);
  return (await file.exists()) ? file : null;
}

function typeOf(path: string): string {
  return TYPES[extname(path).toLowerCase()] ?? 'application/octet-stream';
}

/** Files from public/: icons, manifest, brand art. Revalidated daily (URLs carry ?v= when they change). */
export async function servePublic(pathname: string): Promise<Response | null> {
  const file = await fileUnder(PUBLIC_DIR, pathname);
  if (!file) return null;
  return new Response(file, { headers: { 'content-type': typeOf(file.name ?? pathname), 'cache-control': 'public, max-age=86400' } });
}

/** Production: hashed client assets (cached for a year) and index.html for every client route. */
export async function serveClient(pathname: string): Promise<Response> {
  if (pathname.startsWith('/assets/')) {
    const file = await fileUnder(DIST_DIR, pathname);
    if (!file) return new Response('Not found', { status: 404 });
    return new Response(file, { headers: { 'content-type': typeOf(file.name ?? pathname), 'cache-control': 'public, max-age=31536000, immutable' } });
  }
  const pub = await servePublic(pathname);
  if (pub) return pub;
  const index = Bun.file(resolve(DIST_DIR, 'index.html'));
  // Read for each page load (rare): a rebuild can't leave the policy out of step with the page.
  const csp = await builtCsp();
  if (!(await index.exists()) || csp === null) {
    return new Response('The client is not built. Run `bun run build` first.', { status: 503 });
  }
  return new Response(index, {
    headers: { 'content-type': 'text/html; charset=utf-8', 'cache-control': 'no-cache', 'content-security-policy': csp },
  });
}
