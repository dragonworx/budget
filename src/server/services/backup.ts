/**
 * Backups: the database as one JSON file, and restoring from one.
 *
 * Restores overwrite; they never merge.
 *
 * - full (administrators): every account, allowlist entry and stream. The
 *   restore replaces all of them in one transaction, keeps everyone signed in
 *   whose email is in the backup, and bumps the data epoch so devices drop
 *   offline changes made against the replaced data. A copy of the replaced
 *   data is saved on the server first.
 * - personal (anyone): the streams you own, with their members, categories
 *   and transactions. The restore deletes the streams you own and recreates
 *   the backup's streams, under their own ids where those are free (so
 *   restoring your own backup keeps links working) and fresh ones where
 *   another stream uses them (a backup from another account). Other people's
 *   streams keep their balances: a transfer between one of your streams and
 *   theirs is restored as a transfer where you can still edit their stream,
 *   and otherwise each side keeps its half as a plain transaction, never both.
 *
 * Rows are stored as Postgres renders them in JSON (dates "YYYY-MM-DD",
 * timestamps ISO 8601, booleans, numbers) and inserted with
 * jsonb_populate_recordset, so every column goes through the schema's types,
 * constraints and triggers.
 */
import { mkdir, readdir, unlink } from 'node:fs/promises';
import { join } from 'node:path';
import { z } from 'zod';
import { exceptionId, isUuid, memberId, newId, syncCategoryId } from '../../shared/ids.ts';
import { SYNC_COLOR } from '../../shared/palette.ts';
import type { BackupScope, BackupSummaryDTO, RestoreResultDTO } from '../../shared/types.ts';
import type { AuthContext } from '../auth.ts';
import type { Config } from '../config.ts';
import { classifyDbError, type Db, latestSchemaVersion, MIGRATIONS, pgErrorInfo, type Tx } from '../db/pg.ts';
import { ApiError, badRequest } from '../http.ts';
import { requireAdmin } from './admin.ts';

export const BACKUP_FORMAT = 'budgie-backup';
export const BACKUP_VERSION = 1;
const KEEP_SAFETY_BACKUPS = 20;

const STREAM_TABLES = ['streams', 'stream_members', 'categories', 'events', 'event_exceptions'] as const;
type StreamTable = (typeof STREAM_TABLES)[number];
type Row = Record<string, unknown>;

export interface BackupFile {
  format: typeof BACKUP_FORMAT;
  version: typeof BACKUP_VERSION;
  scope: BackupScope;
  exportedAt: string;
  appVersion: string;
  schema: string;
  data: Record<StreamTable, Row[]> & { users?: Row[]; allowed_emails?: Row[] };
}

const rows = z.array(z.record(z.string(), z.unknown())).max(2_000_000);

const backupSchema = z.object({
  format: z.literal(BACKUP_FORMAT, { error: 'This is not a Budgie backup file' }),
  version: z.literal(BACKUP_VERSION, { error: 'This backup was made by a newer version of Budgie' }),
  scope: z.enum(['full', 'personal']),
  exportedAt: z.string(),
  appVersion: z.string(),
  schema: z.string(),
  data: z.object({
    users: rows.optional(),
    allowed_emails: rows.optional(),
    streams: rows,
    stream_members: rows,
    categories: rows,
    events: rows,
    event_exceptions: rows,
  }),
});

// ---------------------------------------------------------------------------
// Export

async function tableJson(q: Db | Tx, sql: string, params: unknown[] = []): Promise<Row[]> {
  const [r] = await q.unsafe<{ j: string }[]>(`SELECT COALESCE(jsonb_agg(to_jsonb(t)), '[]'::jsonb)::text AS j FROM (${sql}) t`, params);
  return JSON.parse(r?.j ?? '[]') as Row[];
}

async function collect(q: Db | Tx, scope: BackupScope, ownerId: string | null): Promise<BackupFile['data']> {
  if (scope === 'full') {
    return {
      users: await tableJson(
        q,
        'SELECT id, google_sub, email, name, picture_url, is_admin, disabled, created_at, last_login_at FROM users ORDER BY created_at, id',
      ),
      allowed_emails: await tableJson(q, 'SELECT pattern, created_at FROM allowed_emails ORDER BY pattern'),
      streams: await tableJson(q, 'SELECT * FROM streams ORDER BY created_at, id'),
      stream_members: await tableJson(q, 'SELECT * FROM stream_members ORDER BY stream_id, user_id'),
      categories: await tableJson(q, 'SELECT * FROM categories ORDER BY stream_id, position, id'),
      events: await tableJson(q, 'SELECT * FROM events ORDER BY stream_id, start_date, id'),
      event_exceptions: await tableJson(q, 'SELECT * FROM event_exceptions ORDER BY event_id, date'),
    };
  }
  const mine = 'SELECT id FROM streams WHERE owner_id = $1';
  return {
    streams: await tableJson(q, 'SELECT * FROM streams WHERE owner_id = $1 ORDER BY created_at, id', [ownerId]),
    stream_members: await tableJson(q, `SELECT * FROM stream_members WHERE stream_id IN (${mine}) ORDER BY stream_id, user_id`, [ownerId]),
    categories: await tableJson(q, `SELECT * FROM categories WHERE stream_id IN (${mine}) ORDER BY stream_id, position, id`, [ownerId]),
    events: await tableJson(q, `SELECT * FROM events WHERE stream_id IN (${mine}) ORDER BY stream_id, start_date, id`, [ownerId]),
    event_exceptions: await tableJson(
      q,
      `SELECT x.* FROM event_exceptions x JOIN events e ON e.id = x.event_id WHERE e.stream_id IN (${mine}) ORDER BY x.event_id, x.date`,
      [ownerId],
    ),
  };
}

export async function exportBackup(db: Db, cfg: Config, ctx: AuthContext, scope: BackupScope): Promise<BackupFile> {
  if (scope === 'full') requireAdmin(ctx);
  // One snapshot: every table as of the same moment.
  const data = await db.begin('ISOLATION LEVEL REPEATABLE READ READ ONLY', async (tx) => ({
    data: await collect(tx, scope, ctx.user.id),
  }));
  return {
    format: BACKUP_FORMAT,
    version: BACKUP_VERSION,
    scope,
    exportedAt: new Date().toISOString(),
    appVersion: cfg.version,
    schema: latestSchemaVersion(),
    data: data.data,
  };
}

export function backupFileName(scope: BackupScope, at = new Date()): string {
  const stamp = at.toISOString().replace(/[:]/g, '-').replace(/\..+$/, '');
  return `budgie-${scope}-backup-${stamp}.json`;
}

function countsOf(data: BackupFile['data']): Record<string, number> {
  const out: Record<string, number> = {};
  for (const [k, v] of Object.entries(data)) if (Array.isArray(v)) out[k] = v.length;
  return out;
}

/** Writes a copy of the current data to the backup folder (kept: the newest 20). */
async function saveSafetyCopy(cfg: Config, file: BackupFile, label: string): Promise<string> {
  await mkdir(cfg.backupDir, { recursive: true });
  const name = `safety-${label}-${backupFileName(file.scope)}`;
  const path = join(cfg.backupDir, name);
  await Bun.write(path, JSON.stringify(file));
  try {
    const old = (await readdir(cfg.backupDir)).filter((f) => f.startsWith('safety-')).sort();
    for (const f of old.slice(0, Math.max(0, old.length - KEEP_SAFETY_BACKUPS))) await unlink(join(cfg.backupDir, f));
  } catch {
    // Pruning is housekeeping only.
  }
  return name;
}

// ---------------------------------------------------------------------------
// Restore

export function parseBackup(text: string): BackupFile {
  let raw: unknown;
  try {
    raw = JSON.parse(text);
  } catch {
    throw badRequest('That file is not valid JSON. Pick a Budgie backup file.');
  }
  const r = backupSchema.safeParse(raw);
  if (!r.success) {
    const issue = r.error.issues[0];
    const where = issue?.path.length ? ` (${issue.path.join('.')})` : '';
    throw badRequest(`${issue?.message ?? 'This backup file is not valid'}${where}`);
  }
  // Older versions restore too: the columns added since are left empty.
  if (!MIGRATIONS.some((m) => m.id === r.data.schema)) {
    throw badRequest(`This backup uses data version ${r.data.schema}, which this server can't read`);
  }
  return r.data as BackupFile;
}

export function summarize(file: BackupFile): BackupSummaryDTO {
  return { scope: file.scope, exportedAt: file.exportedAt, appVersion: file.appVersion, counts: countsOf(file.data) };
}

async function insertRows(tx: Tx, table: string, columns: readonly string[], data: Row[]): Promise<void> {
  if (data.length === 0) return;
  const cols = columns.join(', ');
  // Batches keep each parameter well under Postgres' 1 GB limit.
  for (let i = 0; i < data.length; i += 5000) {
    const batch = JSON.stringify(data.slice(i, i + 5000));
    await tx.unsafe(`INSERT INTO ${table} (${cols}) SELECT ${cols} FROM jsonb_populate_recordset(NULL::${table}, $1::text::jsonb)`, [batch]);
  }
}

const COLUMNS = {
  users: ['id', 'google_sub', 'email', 'name', 'picture_url', 'is_admin', 'disabled', 'created_at', 'last_login_at'],
  streams: ['id', 'owner_id', 'name', 'color', 'seed_date', 'seed_cents', 'alert_cents', 'created_at', 'updated_at', 'created_by', 'updated_by'],
  stream_members: ['id', 'stream_id', 'user_id', 'role', 'position', 'created_at', 'updated_at', 'created_by', 'updated_by'],
  categories: ['id', 'stream_id', 'parent_id', 'name', 'color', 'hidden', 'position', 'system', 'created_at', 'updated_at', 'created_by', 'updated_by'],
  events: [
    'id',
    'stream_id',
    'kind',
    'category_id',
    'label',
    'direction',
    'amount_cents',
    'start_date',
    'freq_rule',
    'freq_interval',
    'freq_days',
    'end_mode',
    'end_date',
    'end_count',
    'enabled',
    'to_stream_id',
    'to_category_id',
    'position',
    'loan',
    'offset_stream_id',
    'created_at',
    'updated_at',
    'created_by',
    'updated_by',
  ],
  event_exceptions: ['id', 'event_id', 'date', 'skip', 'amount_cents', 'direction', 'created_at', 'updated_at', 'created_by', 'updated_by'],
} as const;

/** Fills in stamps a hand-edited backup may lack. */
function withStamps(r: Row): Row {
  const now = new Date().toISOString();
  return { ...r, created_at: r.created_at ?? now, updated_at: r.updated_at ?? r.created_at ?? now };
}

function restoreError(e: unknown): ApiError {
  if (e instanceof ApiError) return e;
  const f = classifyDbError(e);
  const info = pgErrorInfo(e);
  if (f?.kind === 'rejected') {
    const table = info?.table ? ` (in ${info.table.replace(/_/g, ' ')})` : '';
    return new ApiError(400, 'invalid_backup', `The backup contains data that can't be restored: ${f.message}${table}. Nothing was changed.`);
  }
  if (f?.kind === 'retry') return new ApiError(503, f.code, `${f.message}. Nothing was changed; please try again.`);
  return new ApiError(500, 'restore_failed', 'The restore failed and nothing was changed. Check the server log for details.');
}

async function restoreFull(db: Db, cfg: Config, ctx: AuthContext, file: BackupFile): Promise<RestoreResultDTO> {
  requireAdmin(ctx);
  const d = file.data;
  if (!d.users) throw badRequest('This full backup has no accounts in it');
  const safety = await saveSafetyCopy(cfg, await exportBackup(db, cfg, ctx, 'full'), 'before-full-restore');
  const notes: string[] = [];
  try {
    await db.begin(async (tx) => {
      await tx`SELECT set_config('budgie.user_id', ${ctx.user.id}, true), set_config('budgie.restoring', 'on', true)`;
      // Sessions survive for every email the backup has an account for.
      const sessions = await tx<{ token_hash: string; is_dev: boolean; user_agent: string | null; created_at: Date; last_seen_at: Date; expires_at: Date; email: string }[]>`
        SELECT s.token_hash, s.is_dev, s.user_agent, s.created_at, s.last_seen_at, s.expires_at, u.email
          FROM sessions s JOIN users u ON u.id = s.user_id WHERE s.expires_at > now()`;

      // Transactions first: a transfer may point at a stream the same statement deletes, and
      // Postgres can check that reference before the cascade has removed the transfer.
      await tx`DELETE FROM events`;
      await tx`DELETE FROM streams`;
      await tx`DELETE FROM allowed_emails`;
      await tx`DELETE FROM users`;

      await insertRows(tx, 'users', COLUMNS.users, d.users!.map((u) => ({ ...u, created_at: u.created_at ?? new Date().toISOString() })));
      const [me] = await tx<{ id: string }[]>`SELECT id FROM users WHERE email = ${ctx.user.email}`;
      if (me) {
        await tx`UPDATE users SET is_admin = true, disabled = false WHERE id = ${me.id}`;
      } else {
        await tx`
          INSERT INTO users (id, google_sub, email, name, picture_url, is_admin, last_login_at)
          VALUES (${ctx.user.id}, ${ctx.user.google_sub}, ${ctx.user.email}, ${ctx.user.name}, ${ctx.user.picture_url}, true, now())`;
        notes.push(`Your account (${ctx.user.email}) was not in the backup, so it was kept as an administrator.`);
      }
      await tx.unsafe(
        `INSERT INTO allowed_emails (pattern, created_at)
         SELECT pattern, COALESCE(created_at, now()) FROM jsonb_populate_recordset(NULL::allowed_emails, $1::text::jsonb)`,
        [JSON.stringify(d.allowed_emails ?? [])],
      );
      await insertRows(tx, 'streams', COLUMNS.streams, d.streams.map(withStamps));
      await insertRows(tx, 'stream_members', COLUMNS.stream_members, d.stream_members.map(withStamps));
      await insertRows(tx, 'categories', COLUMNS.categories, d.categories.map(withStamps));
      await insertRows(tx, 'events', COLUMNS.events, d.events.map(withStamps));
      await insertRows(tx, 'event_exceptions', COLUMNS.event_exceptions, d.event_exceptions.map(withStamps));

      const ids = new Map((await tx<{ id: string; email: string }[]>`SELECT id, email FROM users`).map((u) => [u.email, u.id]));
      let kept = 0;
      for (const s of sessions) {
        const userId = ids.get(s.email);
        if (!userId) continue;
        await tx`
          INSERT INTO sessions (token_hash, user_id, is_dev, user_agent, created_at, last_seen_at, expires_at)
          VALUES (${s.token_hash}, ${userId}, ${s.is_dev}, ${s.user_agent}, ${s.created_at}, ${s.last_seen_at}, ${s.expires_at})
          ON CONFLICT (token_hash) DO NOTHING`;
        kept++;
      }
      if (kept < sessions.length) notes.push('People whose accounts are not in the backup were signed out.');
      await tx`UPDATE app_state SET data_epoch = data_epoch + 1, restored_at = now() WHERE id = 'global'`;
      return null;
    });
  } catch (e) {
    throw restoreError(e);
  }
  return { scope: 'full', counts: countsOf(file.data), safetyBackup: safety, notes };
}

const looseId = z.object({ id: z.string() }).loose();

async function restorePersonal(db: Db, cfg: Config, ctx: AuthContext, file: BackupFile): Promise<RestoreResultDTO> {
  const me = ctx.user.id;
  const d = file.data;
  const notes: string[] = [];
  const parse = <S extends z.ZodType>(schema: S, list: Row[], table: string): z.output<S>[] =>
    list.map((r, i) => {
      const p = schema.safeParse(r);
      if (!p.success) throw badRequest(`Row ${i + 1} of ${table} in the backup is not valid`);
      return p.data;
    });
  const streams = parse(looseId, d.streams, 'streams');
  const members = parse(z.object({ stream_id: z.string(), user_id: z.string(), role: z.enum(['owner', 'editor', 'viewer']), position: z.number() }).loose(), d.stream_members, 'stream members');
  const categories = parse(z.object({ id: z.string(), stream_id: z.string(), parent_id: z.string().nullable(), system: z.boolean() }).loose(), d.categories, 'categories');
  const events = parse(
    z.object({ id: z.string(), stream_id: z.string(), kind: z.string(), category_id: z.string(), to_stream_id: z.string().nullable(), to_category_id: z.string().nullable() }).loose(),
    d.events,
    'transactions',
  );
  const exceptions = parse(z.object({ event_id: z.string(), date: z.string() }).loose(), d.event_exceptions, 'occurrence changes');

  const inBackup = new Set(streams.map((s) => s.id));
  const categoriesInBackup = new Set(categories.map((c) => c.id));
  if (categories.some((c) => !inBackup.has(c.stream_id))) throw badRequest('The backup has a category for a stream it does not contain');
  if (events.some((e) => !inBackup.has(e.stream_id) || !categoriesInBackup.has(e.category_id))) {
    throw badRequest('The backup has a transaction whose stream or category it does not contain');
  }

  const safety = await saveSafetyCopy(cfg, await exportBackup(db, cfg, ctx, 'personal'), `before-personal-restore-${me.slice(0, 8)}`);
  try {
    await db.begin(async (tx) => {
      await tx`SELECT set_config('budgie.user_id', ${me}, true)`;
      // Transfers from other people's streams into yours. Deleting your streams turns them into plain
      // transactions in those streams; they become transfers again below where the backup brings
      // back the stream and category they went to.
      // Stamps as text keep Postgres' microseconds, so the rows end up exactly as they were.
      const incoming = await tx<IncomingTransfer[]>`
        SELECT id, stream_id, to_stream_id, to_category_id, updated_at::text AS updated_at, updated_by FROM events
         WHERE kind = 'transfer'
           AND to_stream_id IN (SELECT id FROM streams WHERE owner_id = ${me})
           AND stream_id NOT IN (SELECT id FROM streams WHERE owner_id = ${me})`;
      const incomingChanges = incoming.length
        ? await tx<Stamped[]>`
            SELECT id, event_id, updated_at::text AS updated_at, updated_by FROM event_exceptions
             WHERE event_id IN ${tx(incoming.map((t) => t.id))}`
        : [];
      // Deleting without the restore flag keeps the other side of transfers to other people's streams.
      await tx`DELETE FROM streams WHERE owner_id = ${me}`;

      // The backup's transfers to streams outside it stay transfers only where you can still edit the other stream.
      const outside = [...new Set(events.flatMap((e) => (e.kind === 'transfer' && e.to_stream_id && !inBackup.has(e.to_stream_id) ? [e.to_stream_id] : [])))];
      const editable = new Set(
        outside.length
          ? (
              await tx<{ stream_id: string }[]>`
                SELECT stream_id FROM stream_members WHERE user_id = ${me} AND role IN ('owner', 'editor') AND stream_id IN ${tx(outside)}`
            ).map((r) => r.stream_id)
          : [],
      );
      // Those transfers replace the plain transactions that deleting your streams (just now, or
      // earlier) left in the other stream, so it doesn't count them twice.
      const relinked = events.filter((e) => e.kind === 'transfer' && e.to_stream_id && editable.has(e.to_stream_id));
      if (relinked.length) {
        await tx.unsafe(
          `DELETE FROM events e USING jsonb_to_recordset($1::text::jsonb) AS b(id text, to_stream_id text)
            WHERE e.id = b.id AND e.stream_id = b.to_stream_id AND e.kind = 'standard' AND e.direction = 'credit'`,
          [JSON.stringify(relinked.map((e) => ({ id: e.id, to_stream_id: e.to_stream_id })))],
        );
      }
      await tx`SELECT set_config('budgie.restoring', 'on', true)`;

      const streamIds = await idsFor(tx, 'streams', streams.map((s) => s.id));
      const categoryIds = await idsFor(tx, 'categories', categories.filter((c) => !c.system).map((c) => c.id));
      for (const c of categories) if (c.system) categoryIds.set(c.id, syncCategoryId(streamIds.get(c.stream_id)!));
      const eventIds = await idsFor(tx, 'events', events.map((e) => e.id));

      const [next] = await tx<{ p: number }[]>`SELECT COALESCE(max(position) + 1, 0)::int AS p FROM stream_members WHERE user_id = ${me}`;
      const p = next?.p ?? 0;
      await insertRows(
        tx,
        'streams',
        COLUMNS.streams,
        streams.map((s) => withStamps({ ...s, id: streamIds.get(s.id), owner_id: me })),
      );
      const owners = new Map(members.filter((m) => m.role === 'owner').map((m) => [m.stream_id, m]));
      const memberRows: Row[] = streams.map((s, i) => {
        const sid = streamIds.get(s.id)!;
        const was = owners.get(s.id);
        // Your own backup keeps your list order; another account's goes after your other streams.
        const mine = was?.user_id === me;
        return withStamps({
          ...(mine ? was : {}),
          id: memberId(sid, me),
          stream_id: sid,
          user_id: me,
          role: 'owner',
          position: mine ? was.position : p + (was?.position ?? i),
        });
      });
      // Other people keep their access if their accounts exist here.
      const others = members.filter((m) => m.role !== 'owner' && m.user_id !== me);
      const existing = new Set(
        others.length
          ? (await tx<{ id: string }[]>`SELECT id FROM users WHERE id IN ${tx(others.map((m) => m.user_id))}`).map((u) => u.id)
          : [],
      );
      let dropped = 0;
      for (const m of others) {
        const sid = streamIds.get(m.stream_id);
        if (!sid) continue;
        if (!existing.has(m.user_id)) {
          dropped++;
          continue;
        }
        memberRows.push(withStamps({ ...m, id: memberId(sid, m.user_id), stream_id: sid }));
      }
      if (dropped) notes.push(`${dropped} share${dropped === 1 ? '' : 's'} could not be restored because those accounts don't exist here.`);
      await insertRows(tx, 'stream_members', COLUMNS.stream_members, memberRows);

      const categoryRows: Row[] = categories.map((c) =>
        withStamps({
          ...c,
          id: categoryIds.get(c.id),
          stream_id: streamIds.get(c.stream_id),
          parent_id: c.parent_id === null ? null : (categoryIds.get(c.parent_id) ?? null),
        }),
      );
      // Every stream has its Sync category, even if a hand-edited backup lost it.
      const withSync = new Set(categories.filter((c) => c.system).map((c) => c.stream_id));
      for (const s of streams) {
        if (withSync.has(s.id)) continue;
        const sid = streamIds.get(s.id)!;
        categoryRows.push(withStamps({ id: syncCategoryId(sid), stream_id: sid, parent_id: null, name: 'Sync', color: SYNC_COLOR, hidden: false, position: -1, system: true }));
      }
      await insertRows(tx, 'categories', COLUMNS.categories, categoryRows);

      let detached = 0;
      let unlinkedOffsets = 0;
      const eventRows: Row[] = [];
      for (const e of events) {
        const sid = streamIds.get(e.stream_id);
        const cid = categoryIds.get(e.category_id);
        if (!sid || !cid) throw badRequest('The backup has a transaction whose stream or category it does not contain');
        let toStream = e.to_stream_id;
        let toCategory = e.to_category_id;
        let kind = e.kind;
        if (kind === 'transfer' && toStream) {
          if (streamIds.has(toStream)) {
            toStream = streamIds.get(toStream)!;
            toCategory = toCategory ? (categoryIds.get(toCategory) ?? null) : null;
          } else if (!editable.has(toStream)) {
            kind = 'standard';
            toStream = null;
            toCategory = null;
            detached++;
          }
        }
        // A loan's offset account comes along when its stream is in the backup too.
        const offset = typeof e.offset_stream_id === 'string' ? (streamIds.get(e.offset_stream_id) ?? null) : null;
        if (typeof e.offset_stream_id === 'string' && offset === null) unlinkedOffsets++;
        eventRows.push(
          withStamps({ ...e, id: eventIds.get(e.id), stream_id: sid, category_id: cid, kind, to_stream_id: toStream, to_category_id: toCategory, offset_stream_id: offset }),
        );
      }
      if (detached) {
        notes.push(`${detached} transfer${detached === 1 ? '' : 's'} to streams you can't edit became plain transactions.`);
      }
      if (unlinkedOffsets) {
        notes.push(`${unlinkedOffsets} loan${unlinkedOffsets === 1 ? '' : 's'} lost the offset account, which isn't in the backup: link it again from the loan.`);
      }
      await insertRows(tx, 'events', COLUMNS.events, eventRows);
      const kinds = new Map(eventRows.map((r) => [r.id as string, r.kind as string]));
      await insertRows(
        tx,
        'event_exceptions',
        COLUMNS.event_exceptions,
        exceptions
          .filter((x) => eventIds.has(x.event_id))
          .map((x) => {
            const eid = eventIds.get(x.event_id)!;
            const row: Row = { ...x, id: exceptionId(eid, x.date), event_id: eid };
            if (kinds.get(eid) === 'transfer') row.direction = null;
            return withStamps(row);
          }),
      );

      // Transfers into your streams from other people's become transfers again, exactly as they were,
      // where the stream and category they went to came back under the same ids.
      const parents = new Set(categories.flatMap((c) => (c.parent_id === null ? [] : [c.parent_id])));
      const leaves = new Map(categories.filter((c) => !c.system && !parents.has(c.id)).map((c) => [c.id, c.stream_id]));
      const back = incoming.filter(
        (t) =>
          streamIds.get(t.to_stream_id) === t.to_stream_id &&
          categoryIds.get(t.to_category_id) === t.to_category_id &&
          leaves.get(t.to_category_id) === t.to_stream_id,
      );
      let relinkedIn = 0;
      if (back.length) {
        // Recorded in the audit log, like the change that deleting your streams made to them...
        await tx`SELECT set_config('budgie.restoring', 'off', true)`;
        const linked = await tx.unsafe<{ id: string }[]>(
          `UPDATE events e SET kind = 'transfer', to_stream_id = b.to_stream_id, to_category_id = b.to_category_id
             FROM jsonb_to_recordset($1::text::jsonb) AS b(id text, stream_id text, to_stream_id text, to_category_id text)
            WHERE e.id = b.id AND e.stream_id = b.stream_id AND e.kind = 'standard' AND e.to_stream_id IS NULL
        RETURNING e.id`,
          [JSON.stringify(back)],
        );
        relinkedIn = linked.length;
        // ...then with the stamps they had before the restore.
        await tx`SELECT set_config('budgie.restoring', 'on', true)`;
        const done = new Set(linked.map((r) => r.id));
        await restamp(tx, 'events', back.filter((t) => done.has(t.id)));
        await restamp(tx, 'event_exceptions', incomingChanges.filter((x) => done.has(x.event_id)));
      }
      const unlinked = incoming.length - relinkedIn;
      if (unlinked) {
        notes.push(
          `${unlinked} transfer${unlinked === 1 ? '' : 's'} from other people's streams into yours became plain transactions in their streams, because the backup doesn't have the stream or category ${unlinked === 1 ? 'it' : 'they'} went to.`,
        );
      }
      return null;
    });
  } catch (e) {
    throw restoreError(e);
  }
  return { scope: 'personal', counts: countsOf(file.data), safetyBackup: safety, notes };
}

/** A row's last-change stamp, with the timestamp as Postgres text (exact to the microsecond). */
interface Stamped {
  id: string;
  event_id: string;
  updated_at: string;
  updated_by: string | null;
}

interface IncomingTransfer {
  id: string;
  stream_id: string;
  to_stream_id: string;
  to_category_id: string;
  updated_at: string;
  updated_by: string | null;
}

/** Puts back rows' stamps; needs the restore flag, which stops the stamp trigger overwriting them. */
async function restamp(tx: Tx, table: 'events' | 'event_exceptions', list: readonly { id: string; updated_at: string; updated_by: string | null }[]): Promise<void> {
  if (list.length === 0) return;
  await tx.unsafe(
    `UPDATE ${table} t SET updated_at = b.updated_at, updated_by = b.updated_by
       FROM jsonb_to_recordset($1::text::jsonb) AS b(id text, updated_at timestamptz, updated_by text)
      WHERE t.id = b.id`,
    [JSON.stringify(list.map((r) => ({ id: r.id, updated_at: r.updated_at, updated_by: r.updated_by })))],
  );
}

/**
 * The id each of `ids` gets in a restore: itself where it is a UUID no row of `table` uses
 * (once your own streams are deleted), else a fresh one, so nothing collides.
 */
async function idsFor(tx: Tx, table: 'streams' | 'categories' | 'events', ids: readonly string[]): Promise<Map<string, string>> {
  const taken = new Set(
    ids.length === 0
      ? []
      : (
          await tx.unsafe<{ id: string }[]>(`SELECT id FROM ${table} WHERE id IN (SELECT jsonb_array_elements_text($1::text::jsonb))`, [
            JSON.stringify(ids),
          ])
        ).map((r) => r.id),
  );
  return new Map(ids.map((id) => [id, isUuid(id) && !taken.has(id) ? id : newId()]));
}

export async function restoreBackup(db: Db, cfg: Config, ctx: AuthContext, scope: BackupScope, text: string): Promise<RestoreResultDTO> {
  const file = parseBackup(text);
  if (file.scope !== scope) {
    throw badRequest(
      file.scope === 'full'
        ? 'This is a full backup: restore it from the administration page'
        : 'This is a personal backup: restore it from Settings',
    );
  }
  return scope === 'full' ? restoreFull(db, cfg, ctx, file) : restorePersonal(db, cfg, ctx, file);
}
