/**
 * Budgie server: API, PowerSync bridge and the web client.
 *
 * Development (`bun run dev`): the client is bundled on the fly with hot
 * reload. Production: the client is prebuilt into dist/client.
 */
import type { Server } from 'bun';
import { consoleLogger as log, createApp } from './app.ts';
import { ConfigError, loadConfig } from './config.ts';
import { migrate, openDb } from './db/pg.ts';
import { withSecurityHeaders } from './http.ts';
import { endSyncStreams } from './powersync/proxy.ts';
import { serveClient, servePublic } from './static.ts';

// `bun --hot` runs this module again, in the same process, after every server-side change:
// undo the previous run's timers and signal handlers first, and close its database pool once
// this run's server has taken over its requests (below).
const hot = globalThis as typeof globalThis & { budgieDispose?: () => void; budgieRetire?: () => Promise<void> };
hot.budgieDispose?.();

let cfg;
try {
  cfg = loadConfig();
} catch (e) {
  if (e instanceof ConfigError) {
    console.error(e.message);
    process.exit(1);
  }
  throw e;
}

const db = openDb(cfg.databaseUrl);
try {
  await migrate(db, (m) => log.info(m));
} catch (e) {
  console.error(`Could not prepare the database at ${cfg.databaseUrl.replace(/\/\/[^@]*@/, '//…@')}:\n  ${e instanceof Error ? e.message : String(e)}`);
  console.error('Is it running? Start the development services with `bun run infra:up`.');
  process.exit(1);
}

const app = await createApp({ db, cfg });
const stopMaintenance = app.startMaintenance();
const dev = cfg.env !== 'production';

const api = (req: Request, server: Server<unknown>) => app.handle(req, server);

const hsts = cfg.publicOrigin?.startsWith('https://') ?? false;

/** Pages and static files, with the same security headers as the API. */
async function fallback(req: Request): Promise<Response> {
  const { pathname } = new URL(req.url);
  const res = dev ? ((await servePublic(pathname)) ?? new Response('Not found', { status: 404 })) : await serveClient(pathname);
  return withSecurityHeaders(res, hsts);
}

const clientRoutes: Record<string, unknown> = {};
if (dev) {
  const { default: page } = await import('../client/index.html');
  for (const path of ['/', '/signin', '/settings', '/admin', '/s/*', '/invite/*']) clientRoutes[path] = page;
}

const server = Bun.serve({
  hostname: cfg.host,
  port: cfg.port,
  // Restores can be large; every other body is checked against its own limit.
  maxRequestBodySize: Math.max(cfg.maxRestoreBytes, cfg.maxUploadBytes) + 1024 * 1024,
  idleTimeout: 60,
  development: dev ? { hmr: true, console: true } : false,
  routes: {
    ...clientRoutes,
    '/api/*': api,
    '/powersync/*': api,
    '/@powersync/*': api,
  },
  fetch: fallback,
  error(e) {
    log.error('unhandled', { error: e.stack ?? e.message });
    return new Response('Internal error', { status: 500 });
  },
});

log.info(`Budgie ${cfg.version} (${cfg.env}) listening on ${server.url}`, {
  sync: cfg.powersyncUrl,
  devSignIn: cfg.devBypass,
  google: cfg.googleClientId !== null,
});

// After a hot reload: the previous run's requests in flight get 5 s to finish their queries.
const retire = hot.budgieRetire;
hot.budgieRetire = () => db.close({ timeout: 5 });
if (retire) {
  retire().catch((e: unknown) => log.warn('closing the previous database pool failed', { error: e instanceof Error ? e.message : String(e) }));
}

/** Whether `p` settles (either way) within `ms`. */
function within(p: Promise<unknown>, ms: number): Promise<boolean> {
  return Promise.race([p.then(() => true, () => true), Bun.sleep(ms).then(() => false)]);
}

let stopping = false;
async function shutdown(signal: string): Promise<void> {
  if (stopping) return;
  stopping = true;
  log.info(`${signal}: shutting down`);
  stopMaintenance();
  // Never hang: exit even if something below stalls.
  setTimeout(() => process.exit(1), 15_000).unref();
  // Sync streams never end on their own: end them, then let other requests in flight finish.
  endSyncStreams();
  if (!(await within(server.stop(), 5_000))) void server.stop(true);
  await within(db.close({ timeout: 5 }), 6_000);
  process.exit(0);
}
const onSignal = (signal: string) => void shutdown(signal);
process.on('SIGINT', onSignal);
process.on('SIGTERM', onSignal);
hot.budgieDispose = () => {
  stopMaintenance();
  process.off('SIGINT', onSignal);
  process.off('SIGTERM', onSignal);
};
