/**
 * Authentication: Google ID tokens in, opaque session cookies out.
 *
 * - Session tokens are 256-bit random values. Only HMAC-SHA256(secret, token)
 *   is stored, so a database copy cannot be replayed as a cookie.
 * - Cookies are HttpOnly, SameSite=Lax, Path=/ and Secure (+ `__Host-` prefix)
 *   whenever the site is served over https.
 * - Google ID tokens are verified locally against Google's published keys
 *   (signature, audience, issuer, expiry, verified email).
 * - The development sign-in uses a fixed local account. It does not exist in
 *   production: the route is not mounted and development sessions are refused.
 */
import { createHmac, randomBytes } from 'node:crypto';
import { createRemoteJWKSet, type JWTPayload, jwtVerify } from 'jose';
import { newId } from '../shared/ids.ts';
import type { MeDTO, UserDTO } from '../shared/types.ts';
import type { Config } from './config.ts';
import { type Db, isoOrNull } from './db/pg.ts';
import { ApiError, forbidden } from './http.ts';

export interface UserRecord {
  id: string;
  email: string;
  google_sub: string | null;
  name: string | null;
  picture_url: string | null;
  is_admin: boolean;
  disabled: boolean;
  created_at: string;
  last_login_at: string | null;
}

export interface AuthContext {
  user: UserRecord;
  sessionHash: string;
  isDev: boolean;
}

export function toUserDTO(u: UserRecord): UserDTO {
  return { id: u.id, email: u.email, name: u.name, pictureUrl: u.picture_url, isAdmin: u.is_admin };
}

export function meOf(ctx: AuthContext): MeDTO {
  return { user: toUserDTO(ctx.user), devSession: ctx.isDev };
}

const USER_COLUMNS = 'id, email, google_sub, name, picture_url, is_admin, disabled, created_at, last_login_at';

interface RawUser {
  id: string;
  email: string;
  google_sub: string | null;
  name: string | null;
  picture_url: string | null;
  is_admin: boolean;
  disabled: boolean;
  created_at: Date | string;
  last_login_at: Date | string | null;
}

function userFrom(r: RawUser): UserRecord {
  return {
    id: r.id,
    email: r.email,
    google_sub: r.google_sub,
    name: r.name,
    picture_url: r.picture_url,
    is_admin: r.is_admin,
    disabled: r.disabled,
    created_at: isoOrNull(r.created_at) ?? '',
    last_login_at: isoOrNull(r.last_login_at),
  };
}

async function userById(db: Db, id: string): Promise<UserRecord | null> {
  const [row] = await db.unsafe<RawUser[]>(`SELECT ${USER_COLUMNS} FROM users WHERE id = $1`, [id]);
  return row ? userFrom(row) : null;
}

// ---------------------------------------------------------------------------
// Cookies

export function cookieName(cfg: Config): string {
  return cfg.secureCookies ? '__Host-budgie_session' : 'budgie_session';
}

function sessionCookie(cfg: Config, token: string, maxAgeSeconds: number): string {
  const parts = [`${cookieName(cfg)}=${token}`, 'Path=/', 'HttpOnly', 'SameSite=Lax', `Max-Age=${maxAgeSeconds}`];
  if (cfg.secureCookies) parts.push('Secure');
  return parts.join('; ');
}

export function clearSessionCookie(cfg: Config): string {
  return sessionCookie(cfg, '', 0);
}

export function readCookie(req: Request, name: string): string | null {
  const header = req.headers.get('cookie');
  if (!header) return null;
  for (const part of header.split(';')) {
    const eq = part.indexOf('=');
    if (eq < 0) continue;
    if (part.slice(0, eq).trim() === name) return part.slice(eq + 1).trim();
  }
  return null;
}

// ---------------------------------------------------------------------------
// Sessions

export class Sessions {
  private readonly seenThrottleMs = 5 * 60_000;

  constructor(
    private readonly db: Db,
    private readonly cfg: Config,
  ) {}

  hash(token: string): string {
    return createHmac('sha256', this.cfg.sessionSecret).update(token).digest('hex');
  }

  /** Creates a session; returns the Set-Cookie header value. */
  async create(userId: string, meta: { userAgent: string | null; isDev: boolean }): Promise<string> {
    const token = randomBytes(32).toString('base64url');
    const ttlSeconds = this.cfg.sessionTtlDays * 86_400;
    await this.db`
      INSERT INTO sessions (token_hash, user_id, is_dev, user_agent, expires_at)
      VALUES (${this.hash(token)}, ${userId}, ${meta.isDev}, ${meta.userAgent?.slice(0, 400) ?? null},
              now() + make_interval(secs => ${ttlSeconds}))`;
    return sessionCookie(this.cfg, token, ttlSeconds);
  }

  /** The request's session, or null. Expired sessions and disabled accounts resolve to null. */
  async resolve(req: Request): Promise<AuthContext | null> {
    const token = readCookie(req, cookieName(this.cfg));
    if (!token || token.length < 20 || token.length > 100) return null;
    const h = this.hash(token);
    const [row] = await this.db.unsafe<(RawUser & { s_expired: boolean; s_seen_ms: string; s_dev: boolean })[]>(
      `SELECT ${USER_COLUMNS.split(', ')
        .map((c) => `u.${c}`)
        .join(', ')},
              s.expires_at <= now() AS s_expired,
              (extract(epoch FROM now() - s.last_seen_at) * 1000)::bigint AS s_seen_ms,
              s.is_dev AS s_dev
         FROM sessions s JOIN users u ON u.id = s.user_id
        WHERE s.token_hash = $1`,
      [h],
    );
    if (!row) return null;
    if (row.s_expired || row.disabled) {
      await this.db`DELETE FROM sessions WHERE token_hash = ${h}`;
      return null;
    }
    if (row.s_dev && (this.cfg.env === 'production' || !this.cfg.devBypass)) return null;
    if (Number(row.s_seen_ms) > this.seenThrottleMs) {
      await this.db`UPDATE sessions SET last_seen_at = now() WHERE token_hash = ${h}`;
    }
    return { user: userFrom(row), sessionHash: h, isDev: row.s_dev };
  }

  async revoke(hash: string): Promise<void> {
    await this.db`DELETE FROM sessions WHERE token_hash = ${hash}`;
  }

  async revokeAllFor(userId: string): Promise<number> {
    const rows = await this.db`DELETE FROM sessions WHERE user_id = ${userId} RETURNING 1`;
    return rows.length;
  }

  async purgeExpired(): Promise<number> {
    const rows = await this.db`DELETE FROM sessions WHERE expires_at <= now() RETURNING 1`;
    return rows.length;
  }
}

// ---------------------------------------------------------------------------
// Who may sign in

export function emailMatches(email: string, pattern: string): boolean {
  const e = email.toLowerCase();
  const p = pattern.toLowerCase();
  return p.startsWith('@') ? e.endsWith(p) : e === p;
}

export function isAdminEmail(cfg: Config, email: string): boolean {
  return cfg.adminEmails.includes(email.toLowerCase());
}

/**
 * New accounts need: an admin email, open sign-up, an allowlist match (env or
 * table), or a pending invite. People who already have an account may always
 * sign in unless an admin disabled them.
 */
export async function mayAccess(db: Db, cfg: Config, email: string): Promise<boolean> {
  const e = email.toLowerCase();
  if (isAdminEmail(cfg, e) || cfg.openSignup) return true;
  if (cfg.allowlist.some((p) => emailMatches(e, p))) return true;
  const [existing] = await db<{ disabled: boolean }[]>`SELECT disabled FROM users WHERE email = ${e}`;
  if (existing) return !existing.disabled;
  const patterns = await db<{ pattern: string }[]>`SELECT pattern FROM allowed_emails`;
  if (patterns.some((p) => emailMatches(e, p.pattern))) return true;
  if (cfg.invitesBypassAllowlist) {
    const [invite] = await db`
      SELECT 1 FROM invites WHERE email = ${e} AND status = 'pending' AND expires_at > now() LIMIT 1`;
    if (invite) return true;
  }
  return false;
}

export interface GoogleIdentity {
  sub: string;
  email: string;
  name: string | null;
  picture: string | null;
}

/** Finds or creates the account for a verified identity and records the sign-in. */
export async function upsertUser(db: Db, cfg: Config, id: GoogleIdentity): Promise<UserRecord> {
  const email = id.email.toLowerCase();
  const admin = isAdminEmail(cfg, email);
  const userId = await db.begin(async (tx) => {
    const [found] = await tx<{ id: string; disabled: boolean }[]>`
      SELECT id, disabled FROM users WHERE google_sub = ${id.sub} OR email = ${email}
       ORDER BY (google_sub = ${id.sub}) DESC NULLS LAST LIMIT 1 FOR UPDATE`;
    if (found) {
      if (found.disabled) throw forbidden('This account has been disabled. Ask an administrator for access.');
      await tx`
        UPDATE users
           SET google_sub = ${id.sub}, email = ${email},
               name = COALESCE(${id.name}, name), picture_url = COALESCE(${id.picture}, picture_url),
               is_admin = is_admin OR ${admin}, last_login_at = now()
         WHERE id = ${found.id}`;
      return { id: found.id };
    }
    const created = newId();
    await tx`
      INSERT INTO users (id, email, google_sub, name, picture_url, is_admin, last_login_at)
      VALUES (${created}, ${email}, ${id.sub}, ${id.name}, ${id.picture}, ${admin}, now())`;
    return { id: created };
  });
  const user = await userById(db, userId.id);
  if (!user) throw new ApiError(500, 'internal', 'The account could not be loaded');
  return user;
}

/** The fixed local account the development sign-in uses. */
export async function devUser(db: Db, cfg: Config): Promise<UserRecord> {
  if (cfg.env === 'production' || !cfg.devBypass) throw forbidden('Development sign-in is disabled');
  const email = cfg.devUserEmail;
  await db`
    INSERT INTO users (id, email, name, is_admin, last_login_at)
    VALUES (${newId()}, ${email}, 'Dev User', true, now())
    ON CONFLICT (email) DO UPDATE SET is_admin = true, disabled = false, last_login_at = now()`;
  const [row] = await db.unsafe<RawUser[]>(`SELECT ${USER_COLUMNS} FROM users WHERE email = $1`, [email]);
  if (!row) throw new ApiError(500, 'internal', 'The development account could not be created');
  return userFrom(row);
}

// ---------------------------------------------------------------------------
// Google ID token verification

const GOOGLE_ISSUERS = ['https://accounts.google.com', 'accounts.google.com'];

export type TokenVerifier = (credential: string) => Promise<GoogleIdentity>;

export function googleVerifier(clientId: string): TokenVerifier {
  const jwks = createRemoteJWKSet(new URL('https://www.googleapis.com/oauth2/v3/certs'), {
    cooldownDuration: 30_000,
    cacheMaxAge: 6 * 60 * 60_000,
  });
  return async (credential: string) => {
    let payload: JWTPayload & { email?: unknown; email_verified?: unknown; name?: unknown; picture?: unknown };
    try {
      ({ payload } = await jwtVerify(credential, jwks, { audience: clientId, issuer: GOOGLE_ISSUERS, clockTolerance: 60 }));
    } catch {
      throw new ApiError(401, 'google_invalid', 'Google sign-in could not be verified. Please try again.');
    }
    const email = typeof payload.email === 'string' ? payload.email.toLowerCase() : null;
    if (!payload.sub || !email) throw new ApiError(401, 'google_invalid', 'Google did not share an email address.');
    if (payload.email_verified !== true && payload.email_verified !== 'true') {
      throw new ApiError(401, 'google_unverified', 'Your Google email address is not verified.');
    }
    return {
      sub: payload.sub,
      email,
      name: typeof payload.name === 'string' ? payload.name.slice(0, 200) : null,
      picture: typeof payload.picture === 'string' && payload.picture.startsWith('https://') ? payload.picture.slice(0, 2000) : null,
    };
  };
}
