/**
 * Signing keys for the tokens devices present to the PowerSync Service.
 *
 * One Ed25519 key signs; it is created on first start and kept in Postgres so
 * every app instance shares it. The PowerSync Service fetches the public half
 * from /api/powersync/jwks. A rotated key stays published for two days so
 * tokens it signed keep working until they expire.
 */
import { exportJWK, generateKeyPair, importJWK, type JWK, SignJWT } from 'jose';
import type { Config } from '../config.ts';
import type { Db } from '../db/pg.ts';

interface KeyRow {
  kid: string;
  private_jwk: string;
  public_jwk: string;
  retired: boolean;
}

export interface SignedToken {
  token: string;
  expiresAt: string;
}

export class SyncKeys {
  private signing: { kid: string; key: CryptoKey | Uint8Array } | null = null;
  private published: JWK[] = [];

  constructor(
    private readonly db: Db,
    private readonly cfg: Config,
  ) {}

  /** Loads the keys, creating the first one if needed. */
  async init(): Promise<void> {
    await this.db.begin(async (tx) => {
      await tx`SELECT pg_advisory_xact_lock(727372003)`;
      const [active] = await tx`SELECT kid FROM server_keys WHERE retired_at IS NULL LIMIT 1`;
      if (!active) {
        const { privateKey, publicKey } = await generateKeyPair('EdDSA', { crv: 'Ed25519', extractable: true });
        const kid = `budgie-${new Date().toISOString().slice(0, 10)}-${crypto.randomUUID().slice(0, 8)}`;
        const priv = await exportJWK(privateKey);
        const pub = await exportJWK(publicKey);
        await tx`
          INSERT INTO server_keys (kid, alg, private_jwk, public_jwk)
          VALUES (${kid}, 'EdDSA', ${JSON.stringify(priv)}::text::jsonb, ${JSON.stringify(pub)}::text::jsonb)`;
      }
      return null;
    });
    await this.reload();
  }

  /** Re-reads keys from the database (after a rotation by another instance). */
  async reload(): Promise<void> {
    const rows = await this.db<KeyRow[]>`
      SELECT kid, private_jwk::text AS private_jwk, public_jwk::text AS public_jwk, retired_at IS NOT NULL AS retired
        FROM server_keys
       WHERE retired_at IS NULL OR retired_at > now() - interval '2 days'
       ORDER BY created_at DESC`;
    const active = rows.find((r) => !r.retired);
    if (!active) throw new Error('No active signing key for PowerSync tokens');
    this.signing = { kid: active.kid, key: await importJWK(JSON.parse(active.private_jwk) as JWK, 'EdDSA') };
    this.published = rows.map((r) => ({ ...(JSON.parse(r.public_jwk) as JWK), kid: r.kid, alg: 'EdDSA', use: 'sig' }));
  }

  /** Retires the signing key and creates a new one. */
  async rotate(): Promise<void> {
    await this.db`UPDATE server_keys SET retired_at = now() WHERE retired_at IS NULL`;
    await this.init();
  }

  jwks(): { keys: JWK[] } {
    return { keys: this.published };
  }

  /** A short-lived token that lets `userId` sync their streams. */
  async sign(userId: string, issuer: string): Promise<SignedToken> {
    if (!this.signing) throw new Error('Signing keys are not loaded');
    const now = Math.floor(Date.now() / 1000);
    const exp = now + this.cfg.powersyncTokenTtlSeconds;
    const token = await new SignJWT({})
      .setProtectedHeader({ alg: 'EdDSA', kid: this.signing.kid, typ: 'JWT' })
      .setSubject(userId)
      .setAudience(this.cfg.powersyncAudience)
      .setIssuer(issuer)
      .setIssuedAt(now)
      .setExpirationTime(exp)
      .sign(this.signing.key);
    return { token, expiresAt: new Date(exp * 1000).toISOString() };
  }
}
