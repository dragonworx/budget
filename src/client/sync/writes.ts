/**
 * Every change a person makes, written to this device's database first.
 *
 * Each function is one local SQLite transaction, which PowerSync uploads to
 * the server as one unit (see uploader.ts): the server applies all of it or
 * none of it. The checks here mirror the server's rules so a mistake is
 * caught next to the field before anything is written; the server checks
 * everything again and its answer wins.
 */
import type { AbstractPowerSyncDatabase, Transaction } from '@powersync/web';
import type { z } from 'zod';
import { formatDay, parseDay } from '../../shared/dates.ts';
import { endOf, frequencyOf } from '../../shared/engine.ts';
import { exceptionId, memberId, newId, syncCategoryId } from '../../shared/ids.ts';
import { SYNC_COLOR } from '../../shared/palette.ts';
import { countFiresThrough, firesOn } from '../../shared/recurrence.ts';
import { type CategoryRow, endFromRow, type EventRow, eventValues, type EventValues, type ExceptionRow, parseDays } from '../../shared/rows.ts';
import { categoryRowSchema, eventRowSchema, exceptionRowSchema, streamRowSchema } from '../../shared/schemas.ts';
import { nameKey } from '../../shared/text.ts';
import type { Direction, EventDTO, UserDTO } from '../../shared/types.ts';

type Db = AbstractPowerSyncDatabase;

/** A change that breaks a rule. `fields` maps column names to messages. */
export class WriteError extends Error {
  constructor(
    message: string,
    readonly fields: Record<string, string> = {},
  ) {
    super(message);
    this.name = 'WriteError';
  }
}

function fail(message: string, field?: string): never {
  throw new WriteError(message, field ? { [field]: message } : {});
}

function check<S extends z.ZodType>(schema: S, values: unknown): z.output<S> {
  const r = schema.safeParse(values);
  if (r.success) return r.data;
  const fields: Record<string, string> = {};
  for (const issue of r.error.issues) {
    const key = String(issue.path[0] ?? '');
    if (key && !(key in fields)) fields[key] = issue.message;
  }
  throw new WriteError(r.error.issues[0]?.message ?? 'Check the highlighted fields', fields);
}

const now = () => new Date().toISOString();

function placeholders(n: number): string {
  return Array.from({ length: n }, () => '?').join(', ');
}

async function insert(tx: Transaction, table: string, row: Record<string, unknown>): Promise<void> {
  const cols = Object.keys(row);
  await tx.execute(`INSERT INTO ${table} (${cols.join(', ')}) VALUES (${placeholders(cols.length)})`, Object.values(row));
}

/** Updates the given columns (unchanged values are not uploaded). */
async function update(tx: Transaction, table: string, id: string, values: Record<string, unknown>): Promise<void> {
  const cols = Object.keys(values);
  if (cols.length === 0) return;
  await tx.execute(`UPDATE ${table} SET ${cols.map((c) => `${c} = ?`).join(', ')} WHERE id = ?`, [...Object.values(values), id]);
}

// ---------------------------------------------------------------------------
// Streams

export interface StreamInput {
  name: string;
  color: string;
  seedDate: string;
  seedCents: number;
  alertCents: number;
}

async function assertStreamNameFree(tx: Transaction, ownerId: string, name: string, exceptId: string | null): Promise<void> {
  const rows = await tx.getAll<{ id: string; name: string }>('SELECT id, name FROM streams WHERE owner_id = ?', [ownerId]);
  const key = nameKey(name);
  if (rows.some((r) => r.id !== exceptId && nameKey(r.name) === key)) {
    fail('You already have a stream with this name', 'name');
  }
}

export async function createStream(db: Db, me: UserDTO, input: StreamInput): Promise<string> {
  const v = check(streamRowSchema, {
    owner_id: me.id,
    name: input.name,
    color: input.color,
    seed_date: input.seedDate,
    seed_cents: input.seedCents,
    alert_cents: input.alertCents,
  });
  const id = newId();
  const at = now();
  await db.writeTransaction(async (tx) => {
    await assertStreamNameFree(tx, me.id, v.name, null);
    const top = await tx.get<{ p: number | null }>('SELECT max(position) AS p FROM stream_members WHERE user_id = ?', [me.id]);
    const stamps = { created_at: at, updated_at: at, created_by: me.id, updated_by: me.id };
    await insert(tx, 'streams', {
      id,
      owner_id: me.id,
      name: v.name,
      color: v.color,
      seed_date: v.seed_date,
      seed_cents: v.seed_cents,
      alert_cents: v.alert_cents,
      ...stamps,
    });
    // The server creates these too; sending them keeps this device's copy complete while offline.
    await insert(tx, 'stream_members', {
      id: memberId(id, me.id),
      stream_id: id,
      user_id: me.id,
      role: 'owner',
      position: (top.p ?? -1) + 1,
      member_email: me.email,
      member_name: me.name,
      member_picture: me.pictureUrl,
      ...stamps,
    });
    await insert(tx, 'categories', {
      id: syncCategoryId(id),
      stream_id: id,
      parent_id: null,
      name: 'Sync',
      color: SYNC_COLOR,
      hidden: 0,
      position: -1,
      system: 1,
      ...stamps,
    });
  });
  return id;
}

export async function updateStream(db: Db, id: string, input: StreamInput): Promise<void> {
  await db.writeTransaction(async (tx) => {
    const current = await tx.getOptional<{ owner_id: string }>('SELECT owner_id FROM streams WHERE id = ?', [id]);
    if (!current) fail('This stream no longer exists');
    const v = check(streamRowSchema, {
      owner_id: current.owner_id,
      name: input.name,
      color: input.color,
      seed_date: input.seedDate,
      seed_cents: input.seedCents,
      alert_cents: input.alertCents,
    });
    await assertStreamNameFree(tx, current.owner_id, v.name, id);
    await update(tx, 'streams', id, {
      name: v.name,
      color: v.color,
      seed_date: v.seed_date,
      seed_cents: v.seed_cents,
      alert_cents: v.alert_cents,
    });
  });
}

/**
 * Deletes a stream (owner only). Only the stream row is removed here: the
 * server removes the rest and turns transfers with other streams into plain
 * transactions of those streams, and those results sync back.
 */
export async function deleteStream(db: Db, id: string): Promise<void> {
  await db.execute('DELETE FROM streams WHERE id = ?', [id]);
}

/** Saves this person's order of their streams. */
export async function reorderStreams(db: Db, userId: string, orderedStreamIds: readonly string[]): Promise<void> {
  await db.writeTransaction(async (tx) => {
    for (let i = 0; i < orderedStreamIds.length; i++) {
      await tx.execute('UPDATE stream_members SET position = ? WHERE id = ? AND position <> ?', [
        i,
        memberId(orderedStreamIds[i]!, userId),
        i,
      ]);
    }
  });
}

// ---------------------------------------------------------------------------
// Categories

export interface CategoryInput {
  name: string;
  color: string;
  parentId: string | null;
  hidden: boolean;
}

async function streamCategories(tx: Transaction, streamId: string): Promise<CategoryRow[]> {
  return tx.getAll<CategoryRow>('SELECT * FROM categories WHERE stream_id = ?', [streamId]);
}

async function categoryHasTransactions(tx: Transaction, ids: readonly string[]): Promise<boolean> {
  if (ids.length === 0) return false;
  const p = placeholders(ids.length);
  const row = await tx.getOptional(`SELECT 1 FROM events WHERE category_id IN (${p}) OR to_category_id IN (${p}) LIMIT 1`, [...ids, ...ids]);
  return row !== null;
}

function checkPlacement(all: readonly CategoryRow[], id: string | null, name: string, parentId: string | null): void {
  if (parentId !== null) {
    const parent = all.find((c) => c.id === parentId);
    if (!parent) fail('That parent category no longer exists', 'parent_id');
    if (parent.system === 1) fail("Categories can't go inside Sync", 'parent_id');
    if (parent.parent_id !== null) fail('Categories go at most two levels deep', 'parent_id');
    if (id !== null && parentId === id) fail("A category can't be inside itself", 'parent_id');
    if (id !== null && all.some((c) => c.parent_id === id)) {
      fail('This category has its own sub-categories, so it has to stay at the top level', 'parent_id');
    }
  }
  const key = nameKey(name);
  if (all.some((c) => c.id !== id && c.parent_id === parentId && nameKey(c.name) === key)) {
    fail(parentId === null ? 'There is already a category with this name' : 'This group already has a category with this name', 'name');
  }
}

/**
 * Adds a category. A transaction always sits on a category without
 * sub-categories, so when the new one goes inside a category that has
 * transactions, those move into the new one.
 */
export async function createCategory(db: Db, streamId: string, input: CategoryInput): Promise<{ id: string; moved: number }> {
  const v = check(categoryRowSchema, {
    stream_id: streamId,
    parent_id: input.parentId,
    name: input.name,
    color: input.color,
    hidden: input.hidden,
    position: 0,
  });
  const id = newId();
  let moved = 0;
  await db.writeTransaction(async (tx) => {
    const all = await streamCategories(tx, streamId);
    checkPlacement(all, null, v.name, v.parent_id);
    const siblings = all.filter((c) => c.parent_id === v.parent_id);
    const position = siblings.reduce((m, c) => Math.max(m, c.position), -1) + 1;
    const at = now();
    await insert(tx, 'categories', {
      id,
      stream_id: streamId,
      parent_id: v.parent_id,
      name: v.name,
      color: v.color,
      hidden: v.hidden ? 1 : 0,
      position,
      system: 0,
      created_at: at,
      updated_at: at,
    });
    if (v.parent_id !== null) {
      const a = await tx.execute('UPDATE events SET category_id = ? WHERE category_id = ?', [id, v.parent_id]);
      const b = await tx.execute('UPDATE events SET to_category_id = ? WHERE to_category_id = ?', [id, v.parent_id]);
      moved = (a.rowsAffected ?? 0) + (b.rowsAffected ?? 0);
    }
  });
  return { id, moved };
}

export async function updateCategory(db: Db, id: string, input: CategoryInput): Promise<void> {
  await db.writeTransaction(async (tx) => {
    const current = await tx.getOptional<CategoryRow>('SELECT * FROM categories WHERE id = ?', [id]);
    if (!current) fail('This category no longer exists');
    if (current.system === 1) {
      const color = check(categoryRowSchema.shape.color, input.color);
      await update(tx, 'categories', id, { color });
      return;
    }
    const v = check(categoryRowSchema, {
      stream_id: current.stream_id,
      parent_id: input.parentId,
      name: input.name,
      color: input.color,
      hidden: input.hidden,
      position: current.position,
    });
    const all = await streamCategories(tx, current.stream_id);
    checkPlacement(all, id, v.name, v.parent_id);
    if (v.parent_id !== null && v.parent_id !== current.parent_id && (await categoryHasTransactions(tx, [v.parent_id]))) {
      const parent = all.find((c) => c.id === v.parent_id);
      fail(`“${parent?.name ?? 'That category'}” has transactions of its own. Move them to another category first.`, 'parent_id');
    }
    let position = current.position;
    if (v.parent_id !== current.parent_id) {
      position = all.filter((c) => c.parent_id === v.parent_id).reduce((m, c) => Math.max(m, c.position), -1) + 1;
    }
    await update(tx, 'categories', id, {
      parent_id: v.parent_id,
      name: v.name,
      color: v.color,
      hidden: v.hidden ? 1 : 0,
      position,
    });
  });
}

export async function setCategoryHidden(db: Db, id: string, hidden: boolean): Promise<void> {
  await db.execute('UPDATE categories SET hidden = ? WHERE id = ? AND system = 0', [hidden ? 1 : 0, id]);
}

export async function reorderCategories(db: Db, orderedIds: readonly string[]): Promise<void> {
  await db.writeTransaction(async (tx) => {
    for (let i = 0; i < orderedIds.length; i++) {
      await tx.execute('UPDATE categories SET position = ? WHERE id = ? AND position <> ?', [i, orderedIds[i]!, i]);
    }
  });
}

/** What deleting a category would take with it. */
export interface CategoryUsage {
  /** The category and its sub-categories. */
  categoryIds: string[];
  transactions: number;
  /** Transfers among them (removed from the other stream too when deleted). */
  transfers: number;
}

export async function categoryUsage(db: Db, id: string): Promise<CategoryUsage> {
  const children = await db.getAll<{ id: string }>('SELECT id FROM categories WHERE parent_id = ?', [id]);
  const ids = [id, ...children.map((c) => c.id)];
  const p = placeholders(ids.length);
  const row = await db.get<{ n: number; t: number }>(
    `SELECT count(*) AS n, coalesce(sum(kind = 'transfer'), 0) AS t FROM events WHERE category_id IN (${p}) OR to_category_id IN (${p})`,
    [...ids, ...ids],
  );
  return { categoryIds: ids, transactions: row.n, transfers: row.t };
}

/**
 * Deletes a category and its sub-categories. Their transactions move to
 * `moveTo`, or are deleted with it when `moveTo` is null.
 */
export async function deleteCategory(db: Db, id: string, moveTo: string | null): Promise<void> {
  await db.writeTransaction(async (tx) => {
    const current = await tx.getOptional<CategoryRow>('SELECT * FROM categories WHERE id = ?', [id]);
    if (!current) return;
    if (current.system === 1) fail("The Sync category can't be deleted");
    const all = await streamCategories(tx, current.stream_id);
    const ids = [id, ...all.filter((c) => c.parent_id === id).map((c) => c.id)];
    const p = placeholders(ids.length);
    if (moveTo !== null) {
      const target = all.find((c) => c.id === moveTo);
      if (!target || ids.includes(moveTo)) fail('Pick another category to move the transactions to', 'moveTo');
      if (target.system === 1) fail('The Sync category holds balance syncs only', 'moveTo');
      if (all.some((c) => c.parent_id === moveTo)) fail('Pick a category without sub-categories', 'moveTo');
      await tx.execute(`UPDATE events SET category_id = ? WHERE category_id IN (${p})`, [moveTo, ...ids]);
      await tx.execute(`UPDATE events SET to_category_id = ? WHERE to_category_id IN (${p})`, [moveTo, ...ids]);
    } else {
      const doomed = await tx.getAll<{ id: string }>(`SELECT id FROM events WHERE category_id IN (${p}) OR to_category_id IN (${p})`, [
        ...ids,
        ...ids,
      ]);
      for (const e of doomed) await removeEvent(tx, e.id);
    }
    for (const c of ids.slice(1)) await tx.execute('DELETE FROM categories WHERE id = ?', [c]);
    await tx.execute('DELETE FROM categories WHERE id = ?', [id]);
  });
}

// ---------------------------------------------------------------------------
// Transactions (events)

/** A transaction as the editor describes it. */
export type EventDraft = Parameters<typeof eventValues>[0];

async function removeEvent(tx: Transaction, id: string): Promise<void> {
  await tx.execute('DELETE FROM event_exceptions WHERE event_id = ?', [id]);
  await tx.execute('DELETE FROM events WHERE id = ?', [id]);
}

/** The checks the database makes when the change commits, made here first. */
async function checkEventPlacement(tx: Transaction, id: string | null, v: z.output<typeof eventRowSchema>): Promise<void> {
  const cats = await streamCategories(tx, v.stream_id);
  if (v.kind !== 'sync') {
    const cat = cats.find((c) => c.id === v.category_id);
    if (!cat) fail('Pick a category', 'category_id');
    if (cats.some((c) => c.parent_id === cat.id)) fail('Pick a category without sub-categories', 'category_id');
  }
  if (v.kind === 'transfer' && v.to_stream_id) {
    const theirs = await streamCategories(tx, v.to_stream_id);
    const cat = theirs.find((c) => c.id === v.to_category_id);
    if (!cat || cat.system === 1) fail('Pick a category in the receiving stream', 'to_category_id');
    if (theirs.some((c) => c.parent_id === cat.id)) fail('Pick a category without sub-categories', 'to_category_id');
  }
  if (v.kind === 'sync') {
    const clash = await tx.getOptional(
      "SELECT 1 FROM events WHERE stream_id = ? AND kind = 'sync' AND start_date = ? AND id <> ?",
      [v.stream_id, v.start_date, id ?? ''],
    );
    if (clash) fail('This stream already has a balance sync on that day', 'start_date');
  }
  if (v.kind === 'loan') {
    const other = await tx.getOptional("SELECT 1 FROM events WHERE stream_id = ? AND kind = 'loan' AND id <> ?", [v.stream_id, id ?? '']);
    if (other) fail('This stream already has a loan: a stream can hold one');
    const offsetOf = await tx.getOptional('SELECT 1 FROM events WHERE offset_stream_id = ? AND id <> ?', [v.stream_id, id ?? '']);
    if (offsetOf) fail('This stream is the offset account of a loan, so it can’t hold a loan itself');
  }
  if (v.offset_stream_id) {
    const owners = await tx.getAll<{ id: string; owner_id: string }>('SELECT id, owner_id FROM streams WHERE id IN (?, ?)', [v.stream_id, v.offset_stream_id]);
    const owner = (sid: string) => owners.find((o) => o.id === sid)?.owner_id;
    if (!owner(v.offset_stream_id) || owner(v.offset_stream_id) !== owner(v.stream_id)) {
      fail('An offset account must be another of the loan owner’s own streams', 'offset_stream_id');
    }
    const hasLoan = await tx.getOptional("SELECT 1 FROM events WHERE stream_id = ? AND kind = 'loan'", [v.offset_stream_id]);
    if (hasLoan) fail('That stream has a loan, so it can’t be an offset account', 'offset_stream_id');
  }
}

function rowValues(v: z.output<typeof eventRowSchema>): EventValues {
  return {
    stream_id: v.stream_id,
    kind: v.kind,
    category_id: v.category_id,
    label: v.label,
    direction: v.direction,
    amount_cents: v.amount_cents,
    start_date: v.start_date,
    freq_rule: v.freq_rule,
    freq_interval: v.freq_interval,
    freq_days: JSON.stringify(v.freq_days),
    end_mode: v.end_mode,
    end_date: v.end_date,
    end_count: v.end_count,
    enabled: v.enabled ? 1 : 0,
    to_stream_id: v.to_stream_id,
    to_category_id: v.to_category_id,
    position: v.position,
    loan: v.loan,
    offset_stream_id: v.offset_stream_id,
  };
}

function scheduleKey(r: Pick<EventValues, 'kind' | 'start_date' | 'freq_rule' | 'freq_interval' | 'freq_days' | 'end_mode' | 'end_date' | 'end_count'>): string {
  return JSON.stringify([r.kind, r.start_date, r.freq_rule, r.freq_interval, r.freq_days, r.end_mode, r.end_date, r.end_count]);
}

/** After a schedule change: drops occurrence changes that no longer fall on an occurrence. */
async function tidyExceptions(tx: Transaction, id: string, row: EventValues): Promise<void> {
  const xs = await tx.getAll<ExceptionRow>('SELECT * FROM event_exceptions WHERE event_id = ?', [id]);
  if (xs.length === 0) return;
  if (row.kind === 'sync' || row.kind === 'loan') {
    await tx.execute('DELETE FROM event_exceptions WHERE event_id = ?', [id]);
    return;
  }
  const freq = frequencyOf({ frequency: { rule: row.freq_rule, interval: row.freq_interval, days: parseDays(row.freq_days) } });
  const end = endOf({ end: endFromRow(row) });
  const start = parseDay(row.start_date);
  for (const x of xs) {
    if (!firesOn(freq, start, end, parseDay(x.date))) await tx.execute('DELETE FROM event_exceptions WHERE id = ?', [x.id]);
    else if (row.kind === 'transfer' && x.direction !== null) await tx.execute('UPDATE event_exceptions SET direction = NULL WHERE id = ?', [x.id]);
  }
}

async function writeEvent(tx: Transaction, me: UserDTO, id: string | null, draft: EventDraft): Promise<string> {
  const v = check(eventRowSchema, eventValues(draft));
  await checkEventPlacement(tx, id, v);
  const row = rowValues(v);
  const at = now();
  if (id === null) {
    const newIdValue = newId();
    await insert(tx, 'events', { id: newIdValue, ...row, created_at: at, updated_at: at, created_by: me.id, updated_by: me.id });
    return newIdValue;
  }
  const current = await tx.getOptional<EventRow>('SELECT * FROM events WHERE id = ?', [id]);
  if (!current) fail('This transaction was deleted (perhaps on another device)');
  await update(tx, 'events', id, { ...row, updated_at: at, updated_by: me.id });
  if (current.stream_id !== row.stream_id || current.to_stream_id !== row.to_stream_id) {
    await tx.execute('UPDATE event_exceptions SET stream_id = ?, to_stream_id = ? WHERE event_id = ?', [row.stream_id, row.to_stream_id, id]);
  }
  if (scheduleKey(current) !== scheduleKey(row)) await tidyExceptions(tx, id, row);
  return id;
}

/** Adds (id null) or replaces a transaction. Returns its id. */
export async function saveEvent(db: Db, me: UserDTO, id: string | null, draft: EventDraft): Promise<string> {
  return db.writeTransaction((tx) => writeEvent(tx, me, id, draft));
}

export async function setEventEnabled(db: Db, id: string, enabled: boolean): Promise<void> {
  await db.execute('UPDATE events SET enabled = ? WHERE id = ?', [enabled ? 1 : 0, id]);
}

export async function deleteEvent(db: Db, id: string): Promise<void> {
  await db.writeTransaction((tx) => removeEvent(tx, id));
}

const dayBefore = (iso: string) => formatDay(parseDay(iso) - 1);

/**
 * "This and following": the series ends the day before `date`, and a new
 * series from `draft` takes over. Occurrence changes on or after `date` move
 * to the new series when they still fall on one of its occurrences.
 */
export async function splitEvent(db: Db, me: UserDTO, event: EventDTO, date: string, draft: EventDraft): Promise<string> {
  if (date <= event.startDate) return saveEvent(db, me, event.id, draft);
  return db.writeTransaction(async (tx) => {
    const current = await tx.getOptional<EventRow>('SELECT * FROM events WHERE id = ?', [event.id]);
    if (!current) fail('This transaction was deleted (perhaps on another device)');
    // A count-limited series keeps its remaining count.
    let next = draft;
    if (event.end.mode === 'count' && draft.end.mode === 'count' && draft.end.count === event.end.count) {
      const done = countFiresThrough(frequencyOf(event), parseDay(event.startDate), endOf(event), parseDay(date) - 1);
      next = { ...draft, end: { mode: 'count', count: Math.max(1, event.end.count - done) } };
    }
    const newIdValue = await writeEvent(tx, me, null, next);
    await update(tx, 'events', event.id, { end_mode: 'until', end_date: dayBefore(date), end_count: null, updated_at: now(), updated_by: me.id });
    const later = await tx.getAll<ExceptionRow>('SELECT * FROM event_exceptions WHERE event_id = ? AND date >= ?', [event.id, date]);
    const freq = frequencyOf(next);
    const end = endOf(next);
    const start = parseDay(next.startDate);
    for (const x of later) {
      await tx.execute('DELETE FROM event_exceptions WHERE id = ?', [x.id]);
      if (next.kind === 'sync' || next.kind === 'loan' || !firesOn(freq, start, end, parseDay(x.date))) continue;
      await insert(tx, 'event_exceptions', {
        id: exceptionId(newIdValue, x.date),
        event_id: newIdValue,
        date: x.date,
        skip: x.skip,
        amount_cents: x.amount_cents,
        direction: next.kind === 'transfer' ? null : x.direction,
        stream_id: next.streamId,
        to_stream_id: next.toStreamId,
        created_at: x.created_at,
        updated_at: now(),
      });
    }
    return newIdValue;
  });
}

/** Deletes the occurrences on and after `date` (the whole series when that is its start). */
export async function deleteFollowing(db: Db, me: UserDTO, event: EventDTO, date: string): Promise<void> {
  if (date <= event.startDate) return deleteEvent(db, event.id);
  await db.writeTransaction(async (tx) => {
    await update(tx, 'events', event.id, { end_mode: 'until', end_date: dayBefore(date), end_count: null, updated_at: now(), updated_by: me.id });
    await tx.execute('DELETE FROM event_exceptions WHERE event_id = ? AND date >= ?', [event.id, date]);
  });
}

// ---------------------------------------------------------------------------
// One occurrence of a repeating transaction

export type OccurrenceChange = { skip: true } | { skip: false; amountCents: number; direction: Direction | null };

/** Skips or changes one occurrence. Matching the series again removes the change. */
export async function setOccurrence(db: Db, event: EventDTO, date: string, change: OccurrenceChange): Promise<void> {
  if (event.kind === 'sync') fail('A balance sync has a single occurrence: edit it instead');
  if (event.kind === 'loan') fail('A loan is changed through its terms, not per occurrence');
  if (!firesOn(frequencyOf(event), parseDay(event.startDate), endOf(event), parseDay(date))) {
    fail('That date is not an occurrence of this transaction');
  }
  const direction = event.kind === 'transfer' || change.skip ? null : change.direction;
  const amount = change.skip ? null : change.amountCents;
  const values = check(exceptionRowSchema, { event_id: event.id, date, skip: change.skip, amount_cents: amount, direction });
  const id = exceptionId(event.id, date);
  const same = !change.skip && amount === event.amountCents && (direction === null || direction === event.direction);
  await db.writeTransaction(async (tx) => {
    const existing = await tx.getOptional<{ id: string }>('SELECT id FROM event_exceptions WHERE id = ?', [id]);
    if (same) {
      if (existing) await tx.execute('DELETE FROM event_exceptions WHERE id = ?', [id]);
      return;
    }
    const row = { skip: values.skip ? 1 : 0, amount_cents: values.amount_cents, direction, updated_at: now() };
    if (existing) {
      await update(tx, 'event_exceptions', id, row);
      return;
    }
    await insert(tx, 'event_exceptions', {
      id,
      event_id: event.id,
      date,
      ...row,
      stream_id: event.streamId,
      to_stream_id: event.toStreamId,
      created_at: now(),
    });
  });
}

export async function clearOccurrence(db: Db, eventId: string, date: string): Promise<void> {
  await db.execute('DELETE FROM event_exceptions WHERE id = ?', [exceptionId(eventId, date)]);
}

// ---------------------------------------------------------------------------
// Undo

/** A transaction and its occurrence changes, as they were. */
export interface EventSnapshot {
  event: EventRow;
  exceptions: ExceptionRow[];
}

/** The transaction's rows as they are now, for restoreEvent to put back. */
export async function snapshotEvent(db: Db, id: string): Promise<EventSnapshot | null> {
  const event = await db.getOptional<EventRow>('SELECT * FROM events WHERE id = ?', [id]);
  if (!event) return null;
  const exceptions = await db.getAll<ExceptionRow>('SELECT * FROM event_exceptions WHERE event_id = ?', [id]);
  return { event, exceptions };
}

/** Puts a transaction back exactly as snapshotEvent found it, even after it was deleted. */
export async function restoreEvent(db: Db, snap: EventSnapshot): Promise<void> {
  await db.writeTransaction(async (tx) => {
    const { id, ...values } = snap.event;
    const at = now();
    const exists = await tx.getOptional<{ id: string }>('SELECT id FROM events WHERE id = ?', [id]);
    if (exists) await update(tx, 'events', id, { ...values, updated_at: at });
    else await insert(tx, 'events', { ...snap.event, updated_at: at });
    await tx.execute('DELETE FROM event_exceptions WHERE event_id = ?', [id]);
    for (const x of snap.exceptions) await insert(tx, 'event_exceptions', { ...x, updated_at: at });
  });
}

// ---------------------------------------------------------------------------
// Sync issues (changes the server refused)

export async function markIssuesSeen(db: Db): Promise<void> {
  await db.execute('UPDATE sync_issues SET seen = 1 WHERE seen = 0');
}

export async function clearIssues(db: Db): Promise<void> {
  await db.execute('DELETE FROM sync_issues');
}
