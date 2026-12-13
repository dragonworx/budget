/**
 * The HTTP API. Every response carries security headers; every error is JSON
 * `{ error: { code, message, requestId } }` that the client shows on screen.
 *
 *   /api/auth/*        sign-in (Google, development), session, sign-out
 *   /api/powersync/*   sync tokens and the public keys that verify them
 *   /api/sync/upload   device changes (see sync/upload.ts)
 *   /api/streams/*     sharing and bulk operations
 *   /api/invites/*     invitations
 *   /api/admin/*       accounts and allowlist (administrators)
 *   /api/backup        backups and restores
 *   /powersync/*       the PowerSync Service, same origin (see powersync/proxy.ts)
 */
import type { Server } from 'bun';
import { z } from 'zod';
import {
  adminUserPatchSchema,
  allowPatternSchema,
  googleCredentialSchema,
  inviteSchema,
  shareRoleSchema,
  uploadRequestSchema,
} from '../shared/schemas.ts';
import type { AuthConfigDTO, BackupScope, MeDTO, SyncTokenDTO, UploadRequest } from '../shared/types.ts';
import {
  type AuthContext,
  clearSessionCookie,
  cookieName,
  devUser,
  googleVerifier,
  mayAccess,
  meOf,
  readCookie,
  Sessions,
  type TokenVerifier,
  toUserDTO,
  upsertUser,
  type UserRecord,
} from './auth.ts';
import type { Config } from './config.ts';
import type { Db } from './db/pg.ts';
import {
  ApiError,
  badRequest,
  checkCsrf,
  clientIp,
  errorResponse,
  forbidden,
  json,
  newRequestId,
  notFound,
  originOf,
  RateLimiter,
  readBody,
  translateDbError,
  unauthorized,
  withSecurityHeaders,
} from './http.ts';
import { addressMatcher } from './net.ts';
import { SyncKeys } from './powersync/keys.ts';
import { isPowerSyncPath, proxyPowerSync, servePowerSyncAsset } from './powersync/proxy.ts';
import { addAllowed, listAllowed, listUsers, patchUser, removeAllowed, requireAdmin } from './services/admin.ts';
import { backupFileName, exportBackup, parseBackup, restoreBackup, summarize } from './services/backup.ts';
import {
  acceptInvite,
  changeRole,
  createInvite,
  emptyStream,
  listInvites,
  previewInvite,
  removeMember,
  renewInvite,
  revokeInvite,
} from './services/sharing.ts';
import { applyUpload, recordRejectedWrite } from './sync/upload.ts';

export interface Logger {
  info(msg: string, extra?: Record<string, unknown>): void;
  warn(msg: string, extra?: Record<string, unknown>): void;
  error(msg: string, extra?: Record<string, unknown>): void;
}

export const consoleLogger: Logger = {
  info: (msg, extra) => console.log(JSON.stringify({ level: 'info', msg, ...extra })),
  warn: (msg, extra) => console.warn(JSON.stringify({ level: 'warn', msg, ...extra })),
  error: (msg, extra) => console.error(JSON.stringify({ level: 'error', msg, ...extra })),
};

interface Ctx {
  req: Request;
  url: URL;
  params: Record<string, string>;
  requestId: string;
  ip: string;
  server: Server<unknown>;
  /** The signed-in person (routes with auth 'user' or 'admin'). */
  auth: AuthContext;
}

type Access = 'public' | 'user' | 'admin';
type Limit = 'general' | 'auth' | 'upload';

interface Route {
  method: string;
  path: string[];
  access: Access;
  limit: Limit;
  /** Skip the CSRF header check (the route has its own protection). */
  noCsrf?: boolean;
  handler: (c: Ctx) => Promise<Response> | Response;
}

const ok = () => json({ ok: true });

function match(route: Route, method: string, segs: string[]): Record<string, string> | null {
  if (route.method !== method || route.path.length !== segs.length) return null;
  const params: Record<string, string> = {};
  for (let i = 0; i < segs.length; i++) {
    const p = route.path[i]!;
    const s = segs[i]!;
    if (p.startsWith(':')) {
      let v: string;
      try {
        v = decodeURIComponent(s);
      } catch {
        return null;
      }
      if (v.length === 0 || v.length > 200) return null;
      params[p.slice(1)] = v;
    } else if (p !== s) {
      return null;
    }
  }
  return params;
}

async function readText(req: Request, maxBytes: number): Promise<string> {
  const len = Number(req.headers.get('content-length') ?? '0');
  if (len > maxBytes) throw new ApiError(413, 'too_large', `That file is too large (the limit is ${Math.round(maxBytes / 1048576)} MB)`);
  const text = await req.text();
  if (text.length > maxBytes) throw new ApiError(413, 'too_large', `That file is too large (the limit is ${Math.round(maxBytes / 1048576)} MB)`);
  return text;
}

export interface AppOptions {
  db: Db;
  cfg: Config;
  log?: Logger;
  /** Replaces Google token verification (tests). */
  verifyGoogle?: TokenVerifier;
}

export interface App {
  handle(req: Request, server: Server<unknown>): Promise<Response>;
  sessions: Sessions;
  keys: SyncKeys;
  /** Starts periodic clean-up; returns a function that stops it. */
  startMaintenance(): () => void;
}

export async function createApp(opts: AppOptions): Promise<App> {
  const { db, cfg } = opts;
  const log = opts.log ?? consoleLogger;
  const sessions = new Sessions(db, cfg);
  const keys = new SyncKeys(db, cfg);
  await keys.init();
  const verifyGoogle = opts.verifyGoogle ?? (cfg.googleClientId ? googleVerifier(cfg.googleClientId) : null);
  const limiters: Record<Limit, RateLimiter> = {
    general: new RateLimiter(cfg.rateLimitPerMinute),
    auth: new RateLimiter(cfg.rateLimitAuthPerMinute),
    upload: new RateLimiter(cfg.rateLimitUploadsPerMinute),
  };
  const hsts = cfg.publicOrigin?.startsWith('https://') ?? false;
  const originFor = (req: Request) => cfg.publicOrigin ?? originOf(req);
  const trustedProxy = addressMatcher(cfg.trustedProxies);

  async function signIn(c: Ctx, userId: string, isDev: boolean): Promise<string> {
    return sessions.create(userId, { userAgent: c.req.headers.get('user-agent'), isDev });
  }

  async function googleSignIn(credential: string): Promise<UserRecord> {
    if (!verifyGoogle) throw new ApiError(400, 'google_disabled', 'Google sign-in is not configured on this server');
    const identity = await verifyGoogle(credential);
    if (!(await mayAccess(db, cfg, identity.email))) {
      throw forbidden(`${identity.email} doesn't have access to Budgie yet. Ask an administrator to add you, or use an invite link.`);
    }
    return upsertUser(db, cfg, identity);
  }

  const routes: Route[] = [];
  const add = (method: string, path: string, access: Access, handler: Route['handler'], extra: Partial<Route> = {}) =>
    routes.push({ method, path: path.split('/').filter(Boolean), access, limit: 'general', handler, ...extra });

  // ── Health and auth ──────────────────────────────────────────────────────
  add('GET', '/api/health', 'public', async () => {
    let database = 'ok';
    try {
      await db`SELECT 1`;
    } catch {
      database = 'down';
    }
    let sync = 'ok';
    try {
      const r = await fetch(`${cfg.powersyncUrl}/probes/liveness`, { signal: AbortSignal.timeout(2000) });
      if (!r.ok) sync = 'down';
    } catch {
      sync = 'down';
    }
    return json({ ok: database === 'ok', version: cfg.version, database, sync }, { status: database === 'ok' ? 200 : 503 });
  });

  add('GET', '/api/auth/config', 'public', () => {
    const body: AuthConfigDTO = { env: cfg.env, googleClientId: cfg.googleClientId, devLogin: cfg.devBypass, version: cfg.version };
    return json(body);
  });

  add('GET', '/api/auth/me', 'user', (c) => json(meOf(c.auth)));

  add(
    'POST',
    '/api/auth/google',
    'public',
    async (c) => {
      const { credential } = await readBody(c.req, googleCredentialSchema, cfg.maxBodyBytes);
      const user = await googleSignIn(credential);
      const cookie = await signIn(c, user.id, false);
      const me: MeDTO = { user: toUserDTO(user), devSession: false };
      return json(me, { headers: { 'set-cookie': cookie } });
    },
    { limit: 'auth' },
  );

  // Google's redirect mode (in-app browsers, installed apps): a form post with a double-submit cookie.
  add(
    'POST',
    '/api/auth/google/redirect',
    'public',
    async (c) => {
      const back = (q: string) => new Response(null, { status: 303, headers: { location: `/signin?${q}` } });
      try {
        const form = await c.req.formData();
        const credential = form.get('credential');
        const bodyToken = form.get('g_csrf_token');
        const cookieToken = readCookie(c.req, 'g_csrf_token');
        if (typeof credential !== 'string' || typeof bodyToken !== 'string' || !cookieToken || bodyToken !== cookieToken) {
          return back('error=google_csrf');
        }
        const user = await googleSignIn(credential);
        const cookie = await signIn(c, user.id, false);
        return new Response(null, { status: 303, headers: { location: '/', 'set-cookie': cookie } });
      } catch (e) {
        const code = e instanceof ApiError ? e.code : 'google_failed';
        const message = e instanceof ApiError ? e.message : 'Google sign-in failed. Please try again.';
        return back(`error=${encodeURIComponent(code)}&message=${encodeURIComponent(message)}`);
      }
    },
    { limit: 'auth', noCsrf: true },
  );

  if (cfg.devBypass && cfg.env !== 'production') {
    add(
      'POST',
      '/api/auth/dev-login',
      'public',
      async (c) => {
        const user = await devUser(db, cfg);
        const cookie = await signIn(c, user.id, true);
        const me: MeDTO = { user: toUserDTO(user), devSession: true };
        return json(me, { headers: { 'set-cookie': cookie } });
      },
      { limit: 'auth' },
    );
  }

  add('POST', '/api/auth/logout', 'public', async (c) => {
    const token = readCookie(c.req, cookieName(cfg));
    if (token) await sessions.revoke(sessions.hash(token));
    return json({ ok: true }, { headers: { 'set-cookie': clearSessionCookie(cfg) } });
  });

  add('POST', '/api/auth/logout-all', 'user', async (c) => {
    const n = await sessions.revokeAllFor(c.auth.user.id);
    return json({ ok: true, signedOut: n }, { headers: { 'set-cookie': clearSessionCookie(cfg) } });
  });

  // ── Sync ─────────────────────────────────────────────────────────────────
  add('GET', '/api/powersync/jwks', 'public', () =>
    json(keys.jwks(), { headers: { 'cache-control': 'public, max-age=300' } }),
  );

  add('GET', '/api/powersync/token', 'user', async (c) => {
    const signed = await keys.sign(c.auth.user.id, originFor(c.req));
    const body: SyncTokenDTO = { token: signed.token, endpoint: '/powersync', expiresAt: signed.expiresAt };
    return json(body);
  });

  add(
    'POST',
    '/api/sync/upload',
    'user',
    async (c) => {
      const req = (await readBody(c.req, uploadRequestSchema, cfg.maxUploadBytes)) as UploadRequest;
      const { result, error } = await applyUpload(db, c.auth.user.id, req);
      if (result.status === 'rejected') {
        log.warn('upload rejected', { requestId: c.requestId, user: c.auth.user.id, code: result.code, op: result.opIndex });
        await recordRejectedWrite(db, c.auth.user.id, req, result.code, result.message, result.opIndex);
      } else if (error) {
        log.error('upload failed', { requestId: c.requestId, user: c.auth.user.id, error: String(error instanceof Error ? (error.stack ?? error.message) : error) });
        await recordRejectedWrite(db, c.auth.user.id, req, 'server_error', String(error instanceof Error ? error.message : error), null);
      }
      return json(result);
    },
    { limit: 'upload' },
  );

  // ── Streams: sharing and bulk operations ─────────────────────────────────
  add('GET', '/api/streams/:id/invites', 'user', async (c) => json(await listInvites(db, c.auth, c.params.id!)));
  add('POST', '/api/streams/:id/invites', 'user', async (c) => {
    const input = await readBody(c.req, inviteSchema, cfg.maxBodyBytes);
    return json(await createInvite(db, cfg, c.auth, c.params.id!, input, originFor(c.req)), { status: 201 });
  });
  add('PATCH', '/api/streams/:id/members/:userId', 'user', async (c) => {
    const { role } = await readBody(c.req, shareRoleSchema, cfg.maxBodyBytes);
    await changeRole(db, c.auth, c.params.id!, c.params.userId!, role);
    return ok();
  });
  add('DELETE', '/api/streams/:id/members/:userId', 'user', async (c) => {
    await removeMember(db, c.auth, c.params.id!, c.params.userId!);
    return ok();
  });
  add('POST', '/api/streams/:id/empty', 'user', async (c) => json(await emptyStream(db, c.auth, c.params.id!)));

  // ── Invites ──────────────────────────────────────────────────────────────
  add('POST', '/api/invites/:id/renew', 'user', async (c) => json(await renewInvite(db, cfg, c.auth, c.params.id!, originFor(c.req))));
  add('DELETE', '/api/invites/:id', 'user', async (c) => {
    await revokeInvite(db, c.auth, c.params.id!);
    return ok();
  });
  const tokenBody = z.object({ token: z.string().min(20).max(200) });
  add('POST', '/api/invites/preview', 'user', async (c) => {
    const { token } = await readBody(c.req, tokenBody, cfg.maxBodyBytes);
    return json(await previewInvite(db, cfg, c.auth, token));
  });
  add(
    'POST',
    '/api/invites/accept',
    'user',
    async (c) => {
      const { token } = await readBody(c.req, tokenBody, cfg.maxBodyBytes);
      return json(await acceptInvite(db, cfg, c.auth, token));
    },
    { limit: 'auth' },
  );

  // ── Administration ───────────────────────────────────────────────────────
  add('GET', '/api/admin/users', 'admin', async () => json(await listUsers(db)));
  add('PATCH', '/api/admin/users/:id', 'admin', async (c) => {
    const patch = await readBody(c.req, adminUserPatchSchema, cfg.maxBodyBytes);
    await patchUser(db, sessions, c.auth, c.params.id!, patch);
    return ok();
  });
  add('GET', '/api/admin/allowlist', 'admin', async () => json(await listAllowed(db)));
  add('POST', '/api/admin/allowlist', 'admin', async (c) => {
    const { pattern } = await readBody(c.req, allowPatternSchema, cfg.maxBodyBytes);
    await addAllowed(db, c.auth, pattern);
    return json(await listAllowed(db), { status: 201 });
  });
  add('DELETE', '/api/admin/allowlist/:pattern', 'admin', async (c) => {
    await removeAllowed(db, c.params.pattern!);
    return json(await listAllowed(db));
  });

  // ── Backups ──────────────────────────────────────────────────────────────
  const scopeOf = (c: Ctx): BackupScope => {
    const s = c.url.searchParams.get('scope') ?? 'personal';
    if (s !== 'full' && s !== 'personal') throw badRequest('Unknown backup scope');
    if (s === 'full') requireAdmin(c.auth);
    return s;
  };
  add('GET', '/api/backup', 'user', async (c) => {
    const scope = scopeOf(c);
    const file = await exportBackup(db, cfg, c.auth, scope);
    log.info('backup exported', { requestId: c.requestId, user: c.auth.user.id, scope });
    return new Response(JSON.stringify(file), {
      headers: {
        'content-type': 'application/json; charset=utf-8',
        'content-disposition': `attachment; filename="${backupFileName(scope)}"`,
        'cache-control': 'no-store',
      },
    });
  });
  add('POST', '/api/backup/inspect', 'user', async (c) => {
    scopeOf(c);
    return json(summarize(parseBackup(await readText(c.req, cfg.maxRestoreBytes))));
  });
  add(
    'POST',
    '/api/backup/restore',
    'user',
    async (c) => {
      const scope = scopeOf(c);
      if (c.req.headers.get('x-budgie-confirm') !== 'overwrite') {
        throw badRequest('Confirm that the restore replaces your data');
      }
      const text = await readText(c.req, cfg.maxRestoreBytes);
      const result = await restoreBackup(db, cfg, c.auth, scope, text);
      log.warn('backup restored', { requestId: c.requestId, user: c.auth.user.id, scope, counts: result.counts, safety: result.safetyBackup });
      return json(result);
    },
    { limit: 'auth' },
  );

  // ── Dispatch ─────────────────────────────────────────────────────────────
  async function dispatch(req: Request, server: Server<unknown>, url: URL, requestId: string, ip: string): Promise<Response> {
    const segs = url.pathname.split('/').filter(Boolean);
    let route: Route | null = null;
    let params: Record<string, string> = {};
    let pathMatched = false;
    for (const r of routes) {
      const p = match(r, req.method, segs);
      if (p) {
        route = r;
        params = p;
        break;
      }
      if (!pathMatched && match({ ...r, method: req.method }, req.method, segs)) pathMatched = true;
    }
    if (!route) {
      if (pathMatched) throw new ApiError(405, 'method_not_allowed', 'That method is not allowed here');
      throw notFound('There is no such API endpoint');
    }
    if (!limiters[route.limit].take(`${route.limit}:${ip}`)) {
      throw new ApiError(429, 'rate_limited', 'Too many requests. Please wait a moment and try again.');
    }
    if (!route.noCsrf) {
      const csrf = checkCsrf(req, cfg.publicOrigin ?? originOf(req));
      if (csrf) throw csrf;
    }
    let auth: AuthContext | null = null;
    if (route.access !== 'public') {
      auth = await sessions.resolve(req);
      if (!auth) throw unauthorized('Your session has ended. Please sign in again.');
      if (route.access === 'admin') requireAdmin(auth);
    }
    return route.handler({ req, url, params, requestId, ip, server, auth: auth as AuthContext });
  }

  async function handle(req: Request, server: Server<unknown>): Promise<Response> {
    const url = new URL(req.url);
    const requestId = newRequestId();
    const ip = clientIp(req, server.requestIP(req)?.address ?? null, trustedProxy);
    try {
      if (isPowerSyncPath(url.pathname)) {
        if (!limiters.general.take(`general:${ip}`)) throw new ApiError(429, 'rate_limited', 'Too many requests');
        return await proxyPowerSync(req, server, cfg.powersyncUrl);
      }
      if (url.pathname.startsWith('/@powersync/')) return withSecurityHeaders(await servePowerSyncAsset(url.pathname), hsts);
      const res = await dispatch(req, server, url, requestId, ip);
      res.headers.set('x-request-id', requestId);
      return withSecurityHeaders(res, hsts);
    } catch (e) {
      let err: ApiError;
      if (e instanceof ApiError) {
        err = e;
      } else {
        const translated = translateDbError(e);
        if (translated) {
          err = translated;
        } else {
          log.error('request failed', {
            requestId,
            method: req.method,
            path: url.pathname,
            error: e instanceof Error ? (e.stack ?? e.message) : String(e),
          });
          err = new ApiError(500, 'internal', `Something went wrong on the server (reference ${requestId}). Please try again.`);
        }
      }
      return withSecurityHeaders(errorResponse(err, requestId), hsts);
    }
  }

  function startMaintenance(): () => void {
    const run = async () => {
      try {
        await sessions.purgeExpired();
        await db`DELETE FROM invites WHERE status <> 'pending' AND created_at < now() - interval '90 days'`;
        await db`DELETE FROM invites WHERE status = 'pending' AND expires_at < now() - interval '30 days'`;
        await db`DELETE FROM audit_log WHERE at < now() - interval '180 days'`;
        await db`DELETE FROM rejected_writes WHERE at < now() - interval '90 days'`;
        await keys.reload();
      } catch (e) {
        log.warn('maintenance failed', { error: e instanceof Error ? e.message : String(e) });
      }
    };
    const timer = setInterval(run, 60 * 60_000);
    void run();
    return () => clearInterval(timer);
  }

  return { handle, sessions, keys, startMaintenance };
}
