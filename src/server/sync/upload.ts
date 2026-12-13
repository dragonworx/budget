/**
 * The write path for PowerSync: applies one device transaction (a list of
 * PUT / PATCH / DELETE operations) to Postgres in one database transaction.
 *
 * - Idempotent: PUT inserts or replaces, PATCH or DELETE of a row that no
 *   longer exists does nothing. A retried upload has the same effect.
 * - Authorised per operation from the uploader's stream memberships, on the
 *   row as it is and as it would become.
 * - Validated with the shared row schemas; the schema's constraints and
 *   triggers check everything again.
 * - Outcomes: applied, rejected (never retried; the device drops the change
 *   and its synced copy replaces the local one), retry (temporary), or stale
 *   (the data was restored from a backup after the change was made).
 */
import type { z } from 'zod';
import { parseDay } from '../../shared/dates.ts';
import { exceptionId, isUuid, memberId, syncCategoryId } from '../../shared/ids.ts';
import { parseLoanTerms } from '../../shared/loan.ts';
import { firesOn, type EndRule, type FreqRule, type Frequency } from '../../shared/recurrence.ts';
import { parseDays } from '../../shared/rows.ts';
import {
  categoryRowSchema,
  eventRowSchema,
  exceptionRowSchema,
  memberRowSchema,
  streamRowSchema,
} from '../../shared/schemas.ts';
import { SYNC_COLOR } from '../../shared/palette.ts';
import { roleAtLeast, type Role, type UploadOp, type UploadRequest, type UploadResult, WRITABLE_TABLES, type WritableTable } from '../../shared/types.ts';
import { classifyDbError, type Db, toInt, toIntOrNull, type Tx, withActor } from '../db/pg.ts';

/** Limits that keep one account from exhausting the server. */
export const LIMITS = {
  streamsPerOwner: 200,
  categoriesPerStream: 500,
  eventsPerStream: 50_000,
};

/** A rule violation: the operation can never succeed as sent. */
export class Rejection extends Error {
  constructor(
    readonly code: string,
    message: string,
  ) {
    super(message);
  }
}

const reject = (code: string, message: string): never => {
  throw new Rejection(code, message);
};

const STAMPS = ['created_at', 'updated_at', 'created_by', 'updated_by'] as const;

/** Columns devices may set, and columns the server manages (accepted and ignored). */
const COLUMNS: Record<WritableTable, { writable: readonly string[]; managed: readonly string[] }> = {
  streams: {
    writable: ['owner_id', 'name', 'color', 'seed_date', 'seed_cents', 'alert_cents'],
    managed: [...STAMPS],
  },
  stream_members: {
    writable: ['position'],
    managed: ['stream_id', 'user_id', 'role', 'member_email', 'member_name', 'member_picture', ...STAMPS],
  },
  categories: {
    writable: ['stream_id', 'parent_id', 'name', 'color', 'hidden', 'position'],
    managed: ['system', ...STAMPS],
  },
  events: {
    writable: [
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
    ],
    managed: [...STAMPS],
  },
  event_exceptions: {
    writable: ['event_id', 'date', 'skip', 'amount_cents', 'direction'],
    managed: ['stream_id', 'to_stream_id', ...STAMPS],
  },
};

/** The writable columns present in `data`; unknown columns are refused. */
function pick(table: WritableTable, data: Record<string, unknown> | null | undefined): Record<string, unknown> {
  const out: Record<string, unknown> = {};
  if (!data) return out;
  const { writable, managed } = COLUMNS[table];
  for (const [k, v] of Object.entries(data)) {
    if (writable.includes(k)) out[k] = v;
    else if (k !== 'id' && !managed.includes(k)) reject('unknown_column', `Unknown field "${k.slice(0, 40)}"`);
  }
  return out;
}

function validate<S extends z.ZodType>(schema: S, values: unknown): z.output<S> {
  const r = schema.safeParse(values);
  if (r.success) return r.data;
  const issue = r.error.issues[0];
  return reject('invalid_data', issue?.message ?? 'That change is not valid');
}

// ---------------------------------------------------------------------------

interface Ctx {
  tx: Tx;
  userId: string;
  roles: Map<string, Role | null>;
  /** Events whose schedule changed: their exceptions are checked at the end. */
  rescheduled: Set<string>;
  /** Events inserted per stream in this transaction (for the limit). */
  eventCounts: Map<string, number>;
}

async function roleOf(ctx: Ctx, streamId: string): Promise<Role | null> {
  if (ctx.roles.has(streamId)) return ctx.roles.get(streamId) ?? null;
  const [row] = await ctx.tx<{ role: Role }[]>`
    SELECT role FROM stream_members WHERE stream_id = ${streamId} AND user_id = ${ctx.userId}`;
  const role = row?.role ?? null;
  ctx.roles.set(streamId, role);
  return role;
}

async function requireRole(ctx: Ctx, streamId: string | null, needed: Role, message: string): Promise<void> {
  if (streamId === null) return;
  if (!roleAtLeast(await roleOf(ctx, streamId), needed)) reject('forbidden', message);
}

const CANT_EDIT = "You can't change this stream: ask its owner for edit access";

// ---------------------------------------------------------------------------
// streams

interface StreamCurrent {
  owner_id: string;
  name: string;
  color: string;
  seed_date: string;
  seed_cents: number;
  alert_cents: number;
}

async function loadStream(tx: Tx, id: string): Promise<StreamCurrent | null> {
  const [r] = await tx<{ owner_id: string; name: string; color: string; seed_date: string; seed_cents: string; alert_cents: string }[]>`
    SELECT owner_id, name, color, seed_date::text AS seed_date, seed_cents, alert_cents
      FROM streams WHERE id = ${id} FOR UPDATE`;
  return r ? { ...r, seed_cents: toInt(r.seed_cents), alert_cents: toInt(r.alert_cents) } : null;
}

async function writeStream(ctx: Ctx, op: UploadOp): Promise<void> {
  const { tx, userId } = ctx;
  const id = op.id;
  if (!isUuid(id)) reject('invalid_id', 'Invalid stream id');
  const current = await loadStream(tx, id);
  if (op.op === 'DELETE') {
    if (!current) return;
    if ((await roleOf(ctx, id)) !== 'owner') reject('forbidden', 'Only the owner can delete a stream');
    await tx`DELETE FROM streams WHERE id = ${id}`;
    ctx.roles.set(id, null);
    return;
  }
  const data = pick('streams', op.data);
  if (!current) {
    if (op.op === 'PATCH') return;
    const v = validate(streamRowSchema, { alert_cents: 0, ...data, owner_id: data.owner_id ?? userId });
    if (v.owner_id !== userId) reject('forbidden', 'New streams belong to the person who creates them');
    const [count] = await tx<{ n: string }[]>`SELECT count(*) AS n FROM streams WHERE owner_id = ${userId}`;
    if (toInt(count?.n) >= LIMITS.streamsPerOwner) {
      reject('limit', `You can have up to ${LIMITS.streamsPerOwner} streams`);
    }
    await tx`
      INSERT INTO streams (id, owner_id, name, color, seed_date, seed_cents, alert_cents)
      VALUES (${id}, ${userId}, ${v.name}, ${v.color}, ${v.seed_date}, ${v.seed_cents}, ${v.alert_cents})`;
    ctx.roles.set(id, 'owner');
    return;
  }
  await requireRole(ctx, id, 'editor', CANT_EDIT);
  if (data.owner_id !== undefined && data.owner_id !== current.owner_id) {
    reject('owner_immutable', "A stream's owner can't be changed");
  }
  const base = op.op === 'PUT' ? { alert_cents: 0 } : current;
  const v = validate(streamRowSchema, { ...base, ...data, owner_id: current.owner_id });
  await tx`
    UPDATE streams
       SET name = ${v.name}, color = ${v.color}, seed_date = ${v.seed_date},
           seed_cents = ${v.seed_cents}, alert_cents = ${v.alert_cents}
     WHERE id = ${id}`;
}

// ---------------------------------------------------------------------------
// stream_members (a person's own order of their streams; sharing is REST)

async function writeMember(ctx: Ctx, op: UploadOp): Promise<void> {
  const { tx, userId } = ctx;
  const [current] = await tx<{ stream_id: string; user_id: string; role: Role }[]>`
    SELECT stream_id, user_id, role FROM stream_members WHERE id = ${op.id} FOR UPDATE`;
  if (op.op === 'DELETE') {
    if (!current) return;
    reject('forbidden', 'To leave a stream or remove someone, use its sharing settings');
  }
  const data = pick('stream_members', op.data);
  if (!current) {
    if (op.op === 'PATCH') return;
    // Devices create their owner membership alongside a new stream; the server's trigger
    // usually got there first. Anyone else is added through sharing.
    const streamId = typeof op.data?.stream_id === 'string' ? op.data.stream_id : '';
    if (op.id !== memberId(streamId, userId)) reject('forbidden', 'People are added to a stream by invitation');
    const [stream] = await tx<{ owner_id: string }[]>`SELECT owner_id FROM streams WHERE id = ${streamId}`;
    if (!stream) reject('missing_stream', 'That stream no longer exists');
    if (stream!.owner_id !== userId) reject('forbidden', 'People are added to a stream by invitation');
    const v = validate(memberRowSchema, { position: 0, ...data });
    await tx`
      INSERT INTO stream_members (id, stream_id, user_id, role, position)
      VALUES (${op.id}, ${streamId}, ${userId}, 'owner', ${v.position})
      ON CONFLICT (id) DO UPDATE SET position = EXCLUDED.position`;
    ctx.roles.set(streamId, 'owner');
    return;
  }
  if (current.user_id !== userId) reject('forbidden', 'You can only reorder your own streams');
  if (data.position === undefined) return;
  const v = validate(memberRowSchema, { position: data.position });
  await tx`UPDATE stream_members SET position = ${v.position} WHERE id = ${op.id}`;
}

// ---------------------------------------------------------------------------
// categories

interface CategoryCurrent {
  stream_id: string;
  parent_id: string | null;
  name: string;
  color: string;
  hidden: boolean;
  position: number;
  system: boolean;
}

async function writeCategory(ctx: Ctx, op: UploadOp): Promise<void> {
  const { tx } = ctx;
  const id = op.id;
  const [current] = await tx<CategoryCurrent[]>`
    SELECT stream_id, parent_id, name, color, hidden, position, system FROM categories WHERE id = ${id} FOR UPDATE`;
  if (op.op === 'DELETE') {
    if (!current) return;
    await requireRole(ctx, current.stream_id, 'editor', CANT_EDIT);
    if (current.system) reject('category_system', "The Sync category can't be deleted");
    const [used] = await tx`
      SELECT 1 FROM events
       WHERE category_id IN (SELECT id FROM categories WHERE id = ${id} OR parent_id = ${id})
          OR to_category_id IN (SELECT id FROM categories WHERE id = ${id} OR parent_id = ${id})
       LIMIT 1`;
    if (used) reject('category_in_use', 'This category still has transactions: move or delete them first');
    await tx`DELETE FROM categories WHERE id = ${id}`;
    return;
  }
  const data = pick('categories', op.data);
  if (!current) {
    if (op.op === 'PATCH') return;
    const streamId = typeof data.stream_id === 'string' ? data.stream_id : '';
    await requireRole(ctx, streamId || null, 'editor', CANT_EDIT);
    if (!streamId) reject('invalid_data', 'A category belongs to a stream');
    if (id === syncCategoryId(streamId)) {
      // Normally created with the stream; recreate it if it is somehow missing.
      const color = typeof data.color === 'string' ? data.color : SYNC_COLOR;
      const v = validate(categoryRowSchema, { parent_id: null, hidden: false, position: -1, ...data, name: 'Sync', color });
      await tx`
        INSERT INTO categories (id, stream_id, name, color, position, system)
        VALUES (${id}, ${streamId}, 'Sync', ${v.color}, ${v.position}, true)
        ON CONFLICT (id) DO NOTHING`;
      return;
    }
    if (!isUuid(id)) reject('invalid_id', 'Invalid category id');
    const v = validate(categoryRowSchema, { parent_id: null, hidden: false, position: 0, ...data });
    const [count] = await tx<{ n: string }[]>`SELECT count(*) AS n FROM categories WHERE stream_id = ${streamId}`;
    if (toInt(count?.n) >= LIMITS.categoriesPerStream) reject('limit', `A stream can have up to ${LIMITS.categoriesPerStream} categories`);
    await tx`
      INSERT INTO categories (id, stream_id, parent_id, name, color, hidden, position)
      VALUES (${id}, ${streamId}, ${v.parent_id}, ${v.name}, ${v.color}, ${v.hidden}, ${v.position})`;
    return;
  }
  await requireRole(ctx, current.stream_id, 'editor', CANT_EDIT);
  if (data.stream_id !== undefined && data.stream_id !== current.stream_id) {
    reject('category_immutable', "A category can't move to another stream");
  }
  const base = op.op === 'PUT' ? { parent_id: null, hidden: false, position: 0 } : current;
  if (current.system) {
    const merged = { ...base, ...data };
    if (
      ('name' in data && data.name !== 'Sync') ||
      ('parent_id' in data && data.parent_id !== null) ||
      ('hidden' in data && data.hidden !== false && data.hidden !== 0)
    ) {
      reject('category_system', "The Sync category can't be renamed, nested or hidden");
    }
    const v = validate(categoryRowSchema, { ...merged, stream_id: current.stream_id, parent_id: null, name: 'Sync', hidden: false });
    await tx`UPDATE categories SET color = ${v.color}, position = ${v.position} WHERE id = ${id}`;
    return;
  }
  const v = validate(categoryRowSchema, { ...base, ...data, stream_id: current.stream_id });
  await tx`
    UPDATE categories
       SET parent_id = ${v.parent_id}, name = ${v.name}, color = ${v.color}, hidden = ${v.hidden}, position = ${v.position}
     WHERE id = ${id}`;
}

// ---------------------------------------------------------------------------
// events

interface EventCurrentRaw {
  stream_id: string;
  kind: string;
  category_id: string;
  label: string | null;
  direction: string;
  amount_cents: string;
  start_date: string;
  freq_rule: string;
  freq_interval: number;
  freq_days: string;
  end_mode: string;
  end_date: string | null;
  end_count: number | null;
  enabled: boolean;
  to_stream_id: string | null;
  to_category_id: string | null;
  position: number;
  /** JSON text. */
  loan: string | null;
  offset_stream_id: string | null;
}

async function loadEvent(tx: Tx, id: string): Promise<(Omit<EventCurrentRaw, 'amount_cents'> & { amount_cents: number }) | null> {
  const [r] = await tx<EventCurrentRaw[]>`
    SELECT stream_id, kind, category_id, label, direction, amount_cents, start_date::text AS start_date,
           freq_rule, freq_interval, freq_days::text AS freq_days, end_mode, end_date::text AS end_date,
           end_count, enabled, to_stream_id, to_category_id, position, loan::text AS loan, offset_stream_id
      FROM events WHERE id = ${id} FOR UPDATE`;
  return r ? { ...r, amount_cents: toInt(r.amount_cents) } : null;
}

const EVENT_DEFAULTS = {
  label: null,
  freq_interval: 1,
  freq_days: '[]',
  end_mode: 'never',
  end_date: null,
  end_count: null,
  enabled: true,
  to_stream_id: null,
  to_category_id: null,
  position: 0,
  loan: null,
  offset_stream_id: null,
};

/** Changing a transaction needs edit access to every stream it touches. */
async function requireEventAccess(ctx: Ctx, e: { stream_id: string; to_stream_id: string | null }): Promise<void> {
  await requireRole(ctx, e.stream_id, 'editor', CANT_EDIT);
  await requireRole(ctx, e.to_stream_id, 'editor', "You can't change the other stream of this transfer: ask its owner for edit access");
}

interface ScheduleFields {
  start_date: string;
  freq_rule: string;
  freq_interval: number;
  freq_days: string | readonly number[];
  end_mode: string;
  end_date: string | null;
  end_count: number | null;
}

/** The recurrence of a stored or validated event (stored rows are already valid). */
function scheduleOf(e: ScheduleFields): { freq: Frequency; start: number; end: EndRule } {
  const end: EndRule =
    e.end_mode === 'until' && e.end_date
      ? { mode: 'until', until: parseDay(e.end_date) }
      : e.end_mode === 'count' && e.end_count !== null
        ? { mode: 'count', count: e.end_count }
        : { mode: 'never' };
  const days = [...new Set(parseDays(e.freq_days))].sort((a, b) => a - b);
  return { freq: { rule: e.freq_rule as FreqRule, interval: e.freq_interval, days }, start: parseDay(e.start_date), end };
}

function sameSchedule(a: ScheduleFields, b: ScheduleFields): boolean {
  const x = scheduleOf(a);
  const y = scheduleOf(b);
  return x.start === y.start && JSON.stringify(x.freq) === JSON.stringify(y.freq) && JSON.stringify(x.end) === JSON.stringify(y.end);
}

async function writeEvent(ctx: Ctx, op: UploadOp): Promise<void> {
  const { tx } = ctx;
  const id = op.id;
  if (!isUuid(id)) reject('invalid_id', 'Invalid transaction id');
  const current = await loadEvent(tx, id);
  if (op.op === 'DELETE') {
    if (!current) return;
    await requireEventAccess(ctx, current);
    await tx`DELETE FROM events WHERE id = ${id}`;
    return;
  }
  const data = pick('events', op.data);
  if (!current && op.op === 'PATCH') return;
  const base = op.op === 'PUT' || !current ? EVENT_DEFAULTS : current;
  const v = validate(eventRowSchema, { ...base, ...data });
  await requireEventAccess(ctx, v);
  if (current) await requireEventAccess(ctx, current);
  // An offset account is the owner's own stream: only they link one (or change it).
  if (v.offset_stream_id !== null && v.offset_stream_id !== (current?.offset_stream_id ?? null)) {
    await requireRole(ctx, v.stream_id, 'owner', 'Only the owner of this stream can pick its offset account');
    await requireRole(ctx, v.offset_stream_id, 'owner', 'An offset account must be another of your own streams');
  }
  // Stored canonically: the parsed terms, defaults filled.
  const loan = v.loan === null ? null : canonicalLoan(v.loan);

  const days = JSON.stringify(v.freq_days);
  if (!current) {
    const counted = ctx.eventCounts.get(v.stream_id);
    let n = counted;
    if (n === undefined) {
      const [row] = await tx<{ n: string }[]>`SELECT count(*) AS n FROM events WHERE stream_id = ${v.stream_id}`;
      n = toInt(row?.n);
    }
    if (n >= LIMITS.eventsPerStream) reject('limit', `A stream can have up to ${LIMITS.eventsPerStream.toLocaleString('en-AU')} transactions`);
    ctx.eventCounts.set(v.stream_id, n + 1);
    await tx`
      INSERT INTO events (id, stream_id, kind, category_id, label, direction, amount_cents, start_date,
                          freq_rule, freq_interval, freq_days, end_mode, end_date, end_count, enabled,
                          to_stream_id, to_category_id, position, loan, offset_stream_id)
      VALUES (${id}, ${v.stream_id}, ${v.kind}, ${v.category_id}, ${v.label}, ${v.direction}, ${v.amount_cents}, ${v.start_date},
              ${v.freq_rule}, ${v.freq_interval}, ${days}::text::jsonb, ${v.end_mode}, ${v.end_date}, ${v.end_count}, ${v.enabled},
              ${v.to_stream_id}, ${v.to_category_id}, ${v.position}, ${loan}::text::jsonb, ${v.offset_stream_id})`;
    return;
  }
  await tx`
    UPDATE events
       SET stream_id = ${v.stream_id}, kind = ${v.kind}, category_id = ${v.category_id}, label = ${v.label},
           direction = ${v.direction}, amount_cents = ${v.amount_cents}, start_date = ${v.start_date},
           freq_rule = ${v.freq_rule}, freq_interval = ${v.freq_interval}, freq_days = ${days}::text::jsonb,
           end_mode = ${v.end_mode}, end_date = ${v.end_date}, end_count = ${v.end_count}, enabled = ${v.enabled},
           to_stream_id = ${v.to_stream_id}, to_category_id = ${v.to_category_id}, position = ${v.position},
           loan = ${loan}::text::jsonb, offset_stream_id = ${v.offset_stream_id}
     WHERE id = ${id}`;
  if (current.kind !== v.kind || !sameSchedule(current, v)) ctx.rescheduled.add(id);
}

/** The stored form of terms the row schema has already validated. */
function canonicalLoan(text: string): string {
  const parsed = parseLoanTerms(text);
  if (parsed.ok) return JSON.stringify(parsed.terms);
  return reject('invalid_loan', parsed.issue.message);
}

/**
 * After a schedule change, occurrence changes that no longer match an
 * occurrence are removed (and transfers keep no per-occurrence direction).
 */
async function tidyExceptions(ctx: Ctx): Promise<void> {
  for (const id of ctx.rescheduled) {
    const e = await loadEvent(ctx.tx, id);
    if (!e) continue;
    if (e.kind === 'sync' || e.kind === 'loan') {
      await ctx.tx`DELETE FROM event_exceptions WHERE event_id = ${id}`;
      continue;
    }
    if (e.kind === 'transfer') {
      await ctx.tx`UPDATE event_exceptions SET direction = NULL WHERE event_id = ${id} AND direction IS NOT NULL`;
    }
    const s = scheduleOf(e);
    const rows = await ctx.tx<{ id: string; date: string }[]>`
      SELECT id, date::text AS date FROM event_exceptions WHERE event_id = ${id}`;
    const orphans = rows.filter((x) => !firesOn(s.freq, s.start, s.end, parseDay(x.date))).map((x) => x.id);
    if (orphans.length > 0) await ctx.tx`DELETE FROM event_exceptions WHERE id IN ${ctx.tx(orphans)}`;
  }
}

// ---------------------------------------------------------------------------
// event_exceptions

async function writeException(ctx: Ctx, op: UploadOp): Promise<void> {
  const { tx } = ctx;
  const [current] = await tx<{ event_id: string; date: string; skip: boolean; amount_cents: string | null; direction: string | null }[]>`
    SELECT event_id, date::text AS date, skip, amount_cents, direction FROM event_exceptions WHERE id = ${op.id} FOR UPDATE`;
  const eventOf = async (eventId: string) => {
    const e = await loadEvent(tx, eventId);
    if (!e) reject('missing_transaction', 'That transaction was deleted, so the change to one of its occurrences was not saved');
    return e!;
  };
  if (op.op === 'DELETE') {
    if (!current) return;
    await requireEventAccess(ctx, await eventOf(current.event_id));
    await tx`DELETE FROM event_exceptions WHERE id = ${op.id}`;
    return;
  }
  const data = pick('event_exceptions', op.data);
  if (!current && op.op === 'PATCH') return;
  const base =
    op.op === 'PUT' || !current
      ? { skip: false, amount_cents: null, direction: null }
      : { ...current, amount_cents: toIntOrNull(current.amount_cents) };
  const v = validate(exceptionRowSchema, { ...base, ...data });
  if (op.id !== exceptionId(v.event_id, v.date)) reject('invalid_id', 'An occurrence change must be identified by its transaction and date');
  if (current && current.event_id !== v.event_id) reject('invalid_id', 'An occurrence change belongs to one transaction');
  const event = await eventOf(v.event_id);
  await requireEventAccess(ctx, event);
  if (event.kind === 'sync') reject('exception_sync', 'A balance sync has a single occurrence: edit it instead');
  if (event.kind === 'loan') reject('exception_loan', 'A loan is changed through its terms, not per occurrence');
  const s = scheduleOf(event);
  if (!firesOn(s.freq, s.start, s.end, parseDay(v.date))) {
    reject('exception_date', 'That date is not an occurrence of this transaction');
  }
  const direction = event.kind === 'transfer' ? null : v.direction;
  await tx`
    INSERT INTO event_exceptions (id, event_id, date, skip, amount_cents, direction)
    VALUES (${op.id}, ${v.event_id}, ${v.date}, ${v.skip}, ${v.amount_cents}, ${direction})
    ON CONFLICT (id) DO UPDATE
       SET skip = EXCLUDED.skip, amount_cents = EXCLUDED.amount_cents, direction = EXCLUDED.direction`;
}

// ---------------------------------------------------------------------------

const HANDLERS: Record<WritableTable, (ctx: Ctx, op: UploadOp) => Promise<void>> = {
  streams: writeStream,
  stream_members: writeMember,
  categories: writeCategory,
  events: writeEvent,
  event_exceptions: writeException,
};

function isWritable(table: string): table is WritableTable {
  return (WRITABLE_TABLES as readonly string[]).includes(table);
}

export interface UploadOutcome {
  result: UploadResult;
  /** Unexpected failures, for the server log. */
  error?: unknown;
}

/** Applies one device transaction. Never throws. */
export async function applyUpload(db: Db, userId: string, req: UploadRequest): Promise<UploadOutcome> {
  let opIndex: number | null = null;
  try {
    const [state] = await db<{ data_epoch: number }[]>`SELECT data_epoch FROM app_state WHERE id = 'global'`;
    const epoch = state?.data_epoch ?? 1;
    // 0: the device has not synced app_state yet, so it cannot hold pre-restore data.
    if (req.epoch !== 0 && req.epoch !== epoch) return { result: { status: 'stale', epoch } };

    await withActor(db, userId, async (tx) => {
      const ctx: Ctx = { tx, userId, roles: new Map(), rescheduled: new Set(), eventCounts: new Map() };
      for (let i = 0; i < req.ops.length; i++) {
        opIndex = i;
        const op = req.ops[i]!;
        if (!isWritable(op.table)) reject('unknown_table', `"${op.table.slice(0, 40)}" can't be changed from a device`);
        await HANDLERS[op.table as WritableTable](ctx, op);
      }
      opIndex = null; // failures from here on (tidying, commit-time checks) belong to the whole transaction
      await tidyExceptions(ctx);
    });
    return { result: { status: 'applied' } };
  } catch (e) {
    if (e instanceof Rejection) return { result: { status: 'rejected', code: e.code, message: e.message, opIndex } };
    const f = classifyDbError(e);
    if (f?.kind === 'rejected') return { result: { status: 'rejected', code: f.code, message: f.message, opIndex } };
    if (f?.kind === 'retry') return { result: { status: 'retry', code: f.code, message: f.message } };
    return {
      result: { status: 'retry', code: 'server_error', message: 'The server could not save this change right now' },
      error: e,
    };
  }
}

/** Keeps a copy of a refused upload for diagnosis (best effort). */
export async function recordRejectedWrite(
  db: Db,
  userId: string,
  req: UploadRequest,
  code: string,
  message: string,
  opIndex: number | null,
): Promise<void> {
  try {
    await db`
      INSERT INTO rejected_writes (user_id, code, message, op_index, payload)
      VALUES (${userId}, ${code}, ${message.slice(0, 500)}, ${opIndex}, ${JSON.stringify(req)}::text::jsonb)`;
  } catch {
    // Diagnostics must never turn an answer into a failure.
  }
}
