/**
 * Server configuration from the environment (Bun loads `.env` files
 * automatically; real environment variables win).
 *
 * Variable names are prefixed where a generic name could collide with other
 * tools: BUDGIE_DATABASE_URL, not DATABASE_URL.
 *
 * Production is strict: the development sign-in bypass cannot be enabled, and
 * Google sign-in, a session secret, an https public origin, an administrator,
 * the database URL and the PowerSync URL are all required.
 */
import { join, resolve } from 'node:path';
import { parseAddressRange } from './net.ts';

export type AppEnv = 'development' | 'production' | 'test';

export interface Config {
  env: AppEnv;
  version: string;
  host: string;
  port: number;
  publicOrigin: string | null;
  databaseUrl: string;
  /** Where the app reaches the PowerSync Service (proxied to devices under /powersync). */
  powersyncUrl: string;
  powersyncAudience: string;
  powersyncTokenTtlSeconds: number;
  backupDir: string;
  googleClientId: string | null;
  sessionSecret: string;
  sessionTtlDays: number;
  adminEmails: string[];
  allowlist: string[];
  openSignup: boolean;
  invitesBypassAllowlist: boolean;
  devBypass: boolean;
  devUserEmail: string;
  trustedProxies: string[];
  rateLimitPerMinute: number;
  rateLimitAuthPerMinute: number;
  rateLimitUploadsPerMinute: number;
  maxBodyBytes: number;
  maxUploadBytes: number;
  maxRestoreBytes: number;
  secureCookies: boolean;
}

export class ConfigError extends Error {}

type Env = Record<string, string | undefined>;

const DEV_DATABASE_URL = 'postgres://budgie:budgie_dev@127.0.0.1:54329/budgie';
const TEST_DATABASE_URL = 'postgres://budgie:budgie_dev@127.0.0.1:54329/budgie_test';
const DEV_POWERSYNC_URL = 'http://127.0.0.1:8089';

function bool(v: string | undefined, fallback: boolean): boolean {
  if (v === undefined || v.trim() === '') return fallback;
  return ['1', 'true', 'yes', 'on'].includes(v.trim().toLowerCase());
}

function int(v: string | undefined, fallback: number, min: number, max: number, name: string): number {
  if (v === undefined || v.trim() === '') return fallback;
  const n = Number(v);
  if (!Number.isInteger(n) || n < min || n > max) throw new ConfigError(`${name} must be an integer ${min}..${max}`);
  return n;
}

function list(v: string | undefined): string[] {
  return (v ?? '')
    .split(',')
    .map((s) => s.trim().toLowerCase())
    .filter(Boolean);
}

function url(v: string | undefined, name: string, protocols: readonly string[]): string | null {
  const raw = v?.trim();
  if (!raw) return null;
  let parsed: URL;
  try {
    parsed = new URL(raw);
  } catch {
    throw new ConfigError(`${name} is not a valid URL`);
  }
  if (!protocols.includes(parsed.protocol)) throw new ConfigError(`${name} must use ${protocols.join(' or ')}`);
  return raw.replace(/\/+$/, '');
}

export function loadConfig(env: Env = process.env, pkgVersion = '2.0.0'): Config {
  const rawEnv = (env.APP_ENV ?? (env.NODE_ENV === 'production' ? 'production' : 'development')).trim();
  if (rawEnv !== 'development' && rawEnv !== 'production' && rawEnv !== 'test') {
    throw new ConfigError('APP_ENV must be development, production or test');
  }
  const appEnv: AppEnv = rawEnv;
  const prod = appEnv === 'production';

  const publicOrigin = url(env.PUBLIC_ORIGIN, 'PUBLIC_ORIGIN', ['http:', 'https:']);
  const googleClientId = env.GOOGLE_CLIENT_ID?.trim() || null;
  const adminEmails = list(env.ADMIN_EMAILS);
  const devBypass = bool(env.AUTH_DEV_BYPASS, !prod);
  const databaseUrl =
    url(appEnv === 'test' ? env.BUDGIE_TEST_DATABASE_URL : env.BUDGIE_DATABASE_URL, 'BUDGIE_DATABASE_URL', ['postgres:', 'postgresql:']) ??
    (prod ? null : appEnv === 'test' ? TEST_DATABASE_URL : DEV_DATABASE_URL);
  const powersyncUrl = url(env.POWERSYNC_URL, 'POWERSYNC_URL', ['http:', 'https:']) ?? (prod ? null : DEV_POWERSYNC_URL);

  // Addresses or CIDR ranges whose X-Forwarded-For is believed (behind Docker, the bridge network's gateway).
  const trustedProxies = list(env.TRUSTED_PROXIES ?? (prod ? '127.0.0.1,::1' : ''));
  const badProxies = trustedProxies.filter((p) => parseAddressRange(p) === null);
  if (badProxies.length) {
    throw new ConfigError(`TRUSTED_PROXIES must list IP addresses or CIDR ranges; not understood: ${badProxies.join(', ')}`);
  }

  let sessionSecret = env.SESSION_SECRET?.trim() ?? '';
  if (prod) {
    const problems: string[] = [];
    if (devBypass) problems.push('AUTH_DEV_BYPASS must be false in production');
    if (!googleClientId) problems.push('GOOGLE_CLIENT_ID is required in production');
    if (sessionSecret.length < 32) problems.push('SESSION_SECRET (at least 32 characters) is required in production');
    if (!publicOrigin || !publicOrigin.startsWith('https://')) problems.push('PUBLIC_ORIGIN must be an https:// URL in production');
    if (adminEmails.length === 0) problems.push('ADMIN_EMAILS must name at least one admin in production');
    if (!databaseUrl) problems.push('BUDGIE_DATABASE_URL is required in production');
    if (!powersyncUrl) problems.push('POWERSYNC_URL is required in production');
    if (problems.length) throw new ConfigError(`Refusing to start:\n  - ${problems.join('\n  - ')}`);
  } else if (sessionSecret.length < 32) {
    // Development and tests: a fixed secret is fine (sessions are local).
    sessionSecret = 'dev-only-session-secret-not-for-production-use';
  }

  return {
    env: appEnv,
    version: env.APP_VERSION?.trim() || pkgVersion,
    host: env.HOST?.trim() || (prod ? '0.0.0.0' : '127.0.0.1'),
    port: int(env.PORT, appEnv === 'test' ? 0 : 8000, 0, 65535, 'PORT'),
    publicOrigin,
    databaseUrl: databaseUrl!,
    powersyncUrl: powersyncUrl!,
    powersyncAudience: 'budgie-powersync',
    powersyncTokenTtlSeconds: int(env.POWERSYNC_TOKEN_TTL_SECONDS, 600, 60, 3600, 'POWERSYNC_TOKEN_TTL_SECONDS'),
    backupDir: env.BACKUP_DIR?.trim() ? resolve(env.BACKUP_DIR.trim()) : join(process.cwd(), 'data', 'backups'),
    googleClientId,
    sessionSecret,
    sessionTtlDays: int(env.SESSION_TTL_DAYS, 30, 1, 365, 'SESSION_TTL_DAYS'),
    adminEmails,
    allowlist: list(env.AUTH_ALLOWLIST),
    openSignup: bool(env.AUTH_OPEN_SIGNUP, false),
    invitesBypassAllowlist: bool(env.AUTH_INVITES_BYPASS_ALLOWLIST, true),
    devBypass: prod ? false : devBypass,
    devUserEmail: env.DEV_USER_EMAIL?.trim().toLowerCase() || adminEmails[0] || 'dev@budgie.local',
    trustedProxies,
    rateLimitPerMinute: int(env.RATE_LIMIT_PER_MIN, 1200, 10, 100000, 'RATE_LIMIT_PER_MIN'),
    rateLimitAuthPerMinute: int(env.RATE_LIMIT_AUTH_PER_MIN, 30, 1, 10000, 'RATE_LIMIT_AUTH_PER_MIN'),
    rateLimitUploadsPerMinute: int(env.RATE_LIMIT_UPLOADS_PER_MIN, 600, 10, 100000, 'RATE_LIMIT_UPLOADS_PER_MIN'),
    maxBodyBytes: 1024 * 1024,
    maxUploadBytes: 8 * 1024 * 1024,
    maxRestoreBytes: int(env.MAX_RESTORE_MB, 64, 1, 1024, 'MAX_RESTORE_MB') * 1024 * 1024,
    secureCookies: prod || (publicOrigin?.startsWith('https://') ?? false),
  };
}
