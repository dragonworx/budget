/**
 * Sharing: invitations by link, roles and removal. Memberships themselves
 * reach devices through sync; these endpoints change them on the server.
 *
 * Invite links carry a random token; only its HMAC is stored. An invite is
 * for one email address and expires after 14 days.
 */
import { createHmac, randomBytes } from 'node:crypto';
import { memberId, newId } from '../../shared/ids.ts';
import type { InviteDTO, InvitePreviewDTO, InviteStatus, PersonDTO, Role, ShareRole } from '../../shared/types.ts';
import type { AuthContext } from '../auth.ts';
import type { Config } from '../config.ts';
import { type Db, isoOrNull, withActor } from '../db/pg.ts';
import { ApiError, badRequest, conflict, forbidden, notFound } from '../http.ts';

export const INVITE_DAYS = 14;
const MAX_PENDING_INVITES = 50;

export function hashInviteToken(cfg: Config, token: string): string {
  return createHmac('sha256', cfg.sessionSecret).update(`invite:${token}`).digest('hex');
}

async function roleOn(db: Db, streamId: string, userId: string): Promise<Role | null> {
  const [row] = await db<{ role: Role }[]>`SELECT role FROM stream_members WHERE stream_id = ${streamId} AND user_id = ${userId}`;
  return row?.role ?? null;
}

async function requireOwner(db: Db, streamId: string, userId: string): Promise<void> {
  const role = await roleOn(db, streamId, userId);
  if (role === null) throw notFound('That stream was not found');
  if (role !== 'owner') throw forbidden('Only the owner can manage sharing');
}

interface InviteRow {
  id: string;
  stream_id: string;
  email: string;
  role: ShareRole;
  status: 'pending' | 'accepted' | 'revoked';
  created_at: Date | string;
  expires_at: Date | string;
  expired: boolean;
  by_id: string | null;
  by_email: string | null;
  by_name: string | null;
  by_picture: string | null;
}

const INVITE_SELECT = `
  SELECT i.id, i.stream_id, i.email, i.role, i.status, i.created_at, i.expires_at, i.expires_at <= now() AS expired,
         u.id AS by_id, u.email AS by_email, u.name AS by_name, u.picture_url AS by_picture
    FROM invites i LEFT JOIN users u ON u.id = i.created_by`;

function personOf(r: InviteRow): PersonDTO | null {
  return r.by_id ? { id: r.by_id, email: r.by_email ?? '', name: r.by_name, pictureUrl: r.by_picture } : null;
}

function inviteDTO(r: InviteRow, url?: string): InviteDTO {
  return {
    id: r.id,
    streamId: r.stream_id,
    email: r.email,
    role: r.role,
    invitedBy: personOf(r),
    createdAt: isoOrNull(r.created_at) ?? '',
    expiresAt: isoOrNull(r.expires_at) ?? '',
    ...(url ? { url } : {}),
  };
}

function inviteUrl(origin: string, token: string): string {
  return `${origin}/invite/${token}`;
}

export async function listInvites(db: Db, ctx: AuthContext, streamId: string): Promise<InviteDTO[]> {
  await requireOwner(db, streamId, ctx.user.id);
  const rows = await db.unsafe<InviteRow[]>(
    `${INVITE_SELECT} WHERE i.stream_id = $1 AND i.status = 'pending' AND i.expires_at > now() ORDER BY i.created_at`,
    [streamId],
  );
  return rows.map((r) => inviteDTO(r));
}

export async function createInvite(
  db: Db,
  cfg: Config,
  ctx: AuthContext,
  streamId: string,
  input: { email: string; role: ShareRole },
  origin: string,
): Promise<InviteDTO> {
  await requireOwner(db, streamId, ctx.user.id);
  const email = input.email.toLowerCase();
  const [member] = await db`
    SELECT 1 FROM stream_members m JOIN users u ON u.id = m.user_id WHERE m.stream_id = ${streamId} AND u.email = ${email}`;
  if (member) throw conflict('That person already has access to this stream', 'already_member');
  const token = randomBytes(24).toString('base64url');
  const id = newId();
  await withActor(db, ctx.user.id, async (tx) => {
    const [pending] = await tx<{ n: string }[]>`
      SELECT count(*) AS n FROM invites WHERE stream_id = ${streamId} AND status = 'pending' AND expires_at > now()`;
    if (Number(pending?.n ?? 0) >= MAX_PENDING_INVITES) {
      throw conflict(`A stream can have up to ${MAX_PENDING_INVITES} open invites`, 'limit');
    }
    // A new invite for the same address replaces the old one.
    await tx`
      UPDATE invites SET status = 'revoked', revoked_at = now()
       WHERE stream_id = ${streamId} AND email = ${email} AND status = 'pending'`;
    await tx`
      INSERT INTO invites (id, stream_id, email, role, token_hash, created_by, expires_at)
      VALUES (${id}, ${streamId}, ${email}, ${input.role}, ${hashInviteToken(cfg, token)}, ${ctx.user.id},
              now() + make_interval(days => ${INVITE_DAYS}))`;
  });
  const [row] = await db.unsafe<InviteRow[]>(`${INVITE_SELECT} WHERE i.id = $1`, [id]);
  if (!row) throw new ApiError(500, 'internal', 'The invite could not be created');
  return inviteDTO(row, inviteUrl(origin, token));
}

async function ownedInvite(db: Db, ctx: AuthContext, inviteId: string): Promise<InviteRow> {
  const [row] = await db.unsafe<InviteRow[]>(`${INVITE_SELECT} WHERE i.id = $1`, [inviteId]);
  if (!row) throw notFound('That invite was not found');
  await requireOwner(db, row.stream_id, ctx.user.id);
  return row;
}

/** A fresh link (and expiry) for a pending invite; the old link stops working. */
export async function renewInvite(db: Db, cfg: Config, ctx: AuthContext, inviteId: string, origin: string): Promise<InviteDTO> {
  const row = await ownedInvite(db, ctx, inviteId);
  if (row.status !== 'pending') throw conflict('That invite is no longer open', 'invite_closed');
  const token = randomBytes(24).toString('base64url');
  await db`
    UPDATE invites SET token_hash = ${hashInviteToken(cfg, token)}, expires_at = now() + make_interval(days => ${INVITE_DAYS})
     WHERE id = ${inviteId}`;
  const [fresh] = await db.unsafe<InviteRow[]>(`${INVITE_SELECT} WHERE i.id = $1`, [inviteId]);
  return inviteDTO(fresh ?? row, inviteUrl(origin, token));
}

export async function revokeInvite(db: Db, ctx: AuthContext, inviteId: string): Promise<void> {
  const row = await ownedInvite(db, ctx, inviteId);
  if (row.status === 'pending') await db`UPDATE invites SET status = 'revoked', revoked_at = now() WHERE id = ${inviteId}`;
}

async function inviteByToken(db: Db, cfg: Config, token: string): Promise<InviteRow & { stream_name: string }> {
  if (token.length < 20 || token.length > 200) throw notFound('This invite link is not valid');
  const [row] = await db.unsafe<(InviteRow & { stream_name: string })[]>(
    `SELECT q.*, s.name AS stream_name FROM (${INVITE_SELECT} WHERE i.token_hash = $1) q JOIN streams s ON s.id = q.stream_id`,
    [hashInviteToken(cfg, token)],
  );
  if (!row) throw notFound('This invite link is not valid. Ask for a new one.');
  return row;
}

function statusOf(r: InviteRow): InviteStatus {
  if (r.status !== 'pending') return r.status;
  return r.expired ? 'expired' : 'pending';
}

export async function previewInvite(db: Db, cfg: Config, ctx: AuthContext, token: string): Promise<InvitePreviewDTO> {
  const row = await inviteByToken(db, cfg, token);
  return {
    streamId: row.stream_id,
    streamName: row.stream_name,
    role: row.role,
    invitedBy: personOf(row),
    email: row.email,
    expiresAt: isoOrNull(row.expires_at) ?? '',
    status: statusOf(row),
    emailMismatch: row.email !== ctx.user.email,
    alreadyMember: (await roleOn(db, row.stream_id, ctx.user.id)) !== null,
  };
}

export async function acceptInvite(db: Db, cfg: Config, ctx: AuthContext, token: string): Promise<{ streamId: string }> {
  const row = await inviteByToken(db, cfg, token);
  const status = statusOf(row);
  if (status === 'expired') throw new ApiError(410, 'invite_expired', 'This invite has expired. Ask for a new one.');
  if (status === 'revoked') throw new ApiError(410, 'invite_revoked', 'This invite was withdrawn.');
  if (status === 'accepted') {
    if ((await roleOn(db, row.stream_id, ctx.user.id)) !== null) return { streamId: row.stream_id };
    throw new ApiError(410, 'invite_used', 'This invite has already been used.');
  }
  if (row.email !== ctx.user.email) {
    throw forbidden(`This invite is for ${row.email}. Sign in with that Google account to accept it.`);
  }
  await withActor(db, ctx.user.id, async (tx) => {
    const [existing] = await tx<{ role: Role }[]>`
      SELECT role FROM stream_members WHERE stream_id = ${row.stream_id} AND user_id = ${ctx.user.id} FOR UPDATE`;
    if (!existing) {
      const [pos] = await tx<{ p: number }[]>`
        SELECT COALESCE(max(position) + 1, 0)::int AS p FROM stream_members WHERE user_id = ${ctx.user.id}`;
      await tx`
        INSERT INTO stream_members (id, stream_id, user_id, role, position)
        VALUES (${memberId(row.stream_id, ctx.user.id)}, ${row.stream_id}, ${ctx.user.id}, ${row.role}, ${pos?.p ?? 0})`;
    } else if (existing.role === 'viewer' && row.role === 'editor') {
      await tx`UPDATE stream_members SET role = 'editor' WHERE stream_id = ${row.stream_id} AND user_id = ${ctx.user.id}`;
    }
    await tx`UPDATE invites SET status = 'accepted', accepted_by = ${ctx.user.id}, accepted_at = now() WHERE id = ${row.id}`;
  });
  return { streamId: row.stream_id };
}

export async function changeRole(db: Db, ctx: AuthContext, streamId: string, userId: string, role: ShareRole): Promise<void> {
  await requireOwner(db, streamId, ctx.user.id);
  if (userId === ctx.user.id) throw badRequest("The owner's role can't change");
  await withActor(db, ctx.user.id, async (tx) => {
    const rows = await tx`UPDATE stream_members SET role = ${role} WHERE stream_id = ${streamId} AND user_id = ${userId} RETURNING 1`;
    if (rows.length === 0) throw notFound('That person does not have access to this stream');
  });
}

/** The owner removes someone, or a member leaves. */
export async function removeMember(db: Db, ctx: AuthContext, streamId: string, userId: string): Promise<void> {
  const myRole = await roleOn(db, streamId, ctx.user.id);
  if (myRole === null) throw notFound('That stream was not found');
  const leaving = userId === ctx.user.id;
  if (leaving && myRole === 'owner') throw badRequest("The owner can't leave their own stream. Delete it instead.");
  if (!leaving && myRole !== 'owner') throw forbidden('Only the owner can remove people');
  await withActor(db, ctx.user.id, async (tx) => {
    const rows = await tx`
      DELETE FROM stream_members WHERE stream_id = ${streamId} AND user_id = ${userId} AND role <> 'owner' RETURNING 1`;
    if (rows.length === 0) throw notFound('That person does not have access to this stream');
  });
}

/** Deletes a stream's own transactions (balance syncs and outgoing transfers included). */
export async function emptyStream(db: Db, ctx: AuthContext, streamId: string): Promise<{ deleted: number }> {
  const role = await roleOn(db, streamId, ctx.user.id);
  if (role === null) throw notFound('That stream was not found');
  if (role === 'viewer') throw forbidden("You can't change this stream: ask its owner for edit access");
  return withActor(db, ctx.user.id, async (tx) => {
    const [peer] = await tx`
      SELECT 1 FROM events e
       WHERE e.stream_id = ${streamId} AND e.kind = 'transfer'
         AND NOT EXISTS (SELECT 1 FROM stream_members m WHERE m.stream_id = e.to_stream_id AND m.user_id = ${ctx.user.id} AND m.role <> 'viewer')
       LIMIT 1`;
    if (peer) throw forbidden('Some transfers go to streams you can’t edit, so they can’t be deleted from here');
    const rows = await tx`DELETE FROM events WHERE stream_id = ${streamId} RETURNING 1`;
    return { deleted: rows.length };
  });
}
