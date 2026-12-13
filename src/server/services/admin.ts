/**
 * Administration: accounts and who may sign up.
 */
import type { AdminUserDTO, AllowEntryDTO } from '../../shared/types.ts';
import type { AuthContext, Sessions } from '../auth.ts';
import { type Db, isoOrNull, toInt } from '../db/pg.ts';
import { badRequest, forbidden, notFound } from '../http.ts';

export function requireAdmin(ctx: AuthContext): void {
  if (!ctx.user.is_admin) throw forbidden('Only administrators can do this');
}

interface AdminUserRow {
  id: string;
  email: string;
  name: string | null;
  picture_url: string | null;
  is_admin: boolean;
  disabled: boolean;
  created_at: Date | string;
  last_login_at: Date | string | null;
  stream_count: string;
}

export async function listUsers(db: Db): Promise<AdminUserDTO[]> {
  const rows = await db<AdminUserRow[]>`
    SELECT u.id, u.email, u.name, u.picture_url, u.is_admin, u.disabled, u.created_at, u.last_login_at,
           (SELECT count(*) FROM streams s WHERE s.owner_id = u.id) AS stream_count
      FROM users u
     ORDER BY u.last_login_at DESC NULLS LAST, u.email`;
  return rows.map((r) => ({
    id: r.id,
    email: r.email,
    name: r.name,
    pictureUrl: r.picture_url,
    isAdmin: r.is_admin,
    disabled: r.disabled,
    createdAt: isoOrNull(r.created_at) ?? '',
    lastLoginAt: isoOrNull(r.last_login_at),
    streamCount: toInt(r.stream_count),
  }));
}

export async function patchUser(
  db: Db,
  sessions: Sessions,
  ctx: AuthContext,
  userId: string,
  patch: { isAdmin?: boolean | undefined; disabled?: boolean | undefined },
): Promise<void> {
  if (userId === ctx.user.id && (patch.isAdmin === false || patch.disabled === true)) {
    throw badRequest("You can't remove your own administrator access or disable your own account");
  }
  const rows = await db`
    UPDATE users
       SET is_admin = COALESCE(${patch.isAdmin ?? null}::boolean, is_admin),
           disabled = COALESCE(${patch.disabled ?? null}::boolean, disabled)
     WHERE id = ${userId}
     RETURNING 1`;
  if (rows.length === 0) throw notFound('That account was not found');
  if (patch.disabled === true) await sessions.revokeAllFor(userId);
}

export async function listAllowed(db: Db): Promise<AllowEntryDTO[]> {
  const rows = await db<{ pattern: string; created_at: Date | string }[]>`
    SELECT pattern, created_at FROM allowed_emails ORDER BY pattern`;
  return rows.map((r) => ({ pattern: r.pattern, createdAt: isoOrNull(r.created_at) ?? '' }));
}

export async function addAllowed(db: Db, ctx: AuthContext, pattern: string): Promise<void> {
  await db`INSERT INTO allowed_emails (pattern, added_by) VALUES (${pattern}, ${ctx.user.id}) ON CONFLICT (pattern) DO NOTHING`;
}

export async function removeAllowed(db: Db, pattern: string): Promise<void> {
  await db`DELETE FROM allowed_emails WHERE pattern = ${pattern.toLowerCase()}`;
}
