import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { classifyDbError, type Db, toInt, withActor } from '../../src/server/db/pg.ts';
import { errorOf, freshDb, insertEvent, makeCategory, makeEvent, makeStream, makeUser, uuid } from './db.ts';

let db: Db;

beforeAll(async () => {
  db = await freshDb();
});

afterAll(async () => {
  await db.close();
});

/** Runs `fn` and returns how the server would classify the failure. */
async function failure(fn: () => Promise<unknown>): Promise<{ kind: string; code: string } | null> {
  try {
    await fn();
    return null;
  } catch (e) {
    const f = classifyDbError(e);
    if (!f) throw e;
    return { kind: f.kind, code: f.code };
  }
}

describe('streams', () => {
  test('a new stream gets its owner membership and Sync category', async () => {
    const u = await makeUser(db, { email: 'owner@example.com', name: 'Olive Owner' });
    const s1 = await makeStream(db, u);
    const s2 = await makeStream(db, u);

    const members = await db<{ id: string; role: string; position: number; member_email: string; member_name: string }[]>`
      SELECT id, role, position, member_email, member_name FROM stream_members WHERE user_id = ${u} ORDER BY position`;
    expect(members).toEqual([
      { id: `${s1}:${u}`, role: 'owner', position: 0, member_email: 'owner@example.com', member_name: 'Olive Owner' },
      { id: `${s2}:${u}`, role: 'owner', position: 1, member_email: 'owner@example.com', member_name: 'Olive Owner' },
    ]);

    const [sync] = await db<{ id: string; name: string; system: boolean; parent_id: string | null }[]>`
      SELECT id, name, system, parent_id FROM categories WHERE stream_id = ${s1}`;
    expect(sync).toEqual({ id: `${s1}:sync`, name: 'Sync', system: true, parent_id: null });
  });

  test('stamps record who created and who last changed a row', async () => {
    const a = await makeUser(db);
    const b = await makeUser(db);
    const s = await makeStream(db, a);
    await withActor(db, b, (tx) => tx`UPDATE streams SET name = 'Renamed' WHERE id = ${s}`);
    const [row] = await db<{ created_by: string; updated_by: string; name: string }[]>`
      SELECT created_by, updated_by, name FROM streams WHERE id = ${s}`;
    expect(row).toEqual({ created_by: a, updated_by: b, name: 'Renamed' });

    // Clients can't forge stamps.
    await withActor(db, b, (tx) => tx`UPDATE streams SET created_by = ${b}, seed_cents = 5 WHERE id = ${s}`);
    const [again] = await db<{ created_by: string }[]>`SELECT created_by FROM streams WHERE id = ${s}`;
    expect(again?.created_by).toBe(a);
  });

  test("a stream's owner can't change", async () => {
    const a = await makeUser(db);
    const b = await makeUser(db);
    const s = await makeStream(db, a);
    const f = await failure(() => withActor(db, a, (tx) => tx`UPDATE streams SET owner_id = ${b} WHERE id = ${s}`));
    expect(f).toEqual({ kind: 'rejected', code: 'owner_immutable' });
  });

  test('stream names are unique per owner, ignoring case', async () => {
    const a = await makeUser(db);
    const b = await makeUser(db);
    await makeStream(db, a, { name: 'Household' });
    expect(await failure(() => makeStream(db, a, { name: 'household' }))).toEqual({ kind: 'rejected', code: 'duplicate_name' });
    expect(await failure(() => makeStream(db, b, { name: 'Household' }))).toBeNull();
  });

  test('names are trimmed text without control characters', async () => {
    const a = await makeUser(db);
    for (const name of [' padded', '', 'x'.repeat(61), 'tab\there']) {
      expect(await failure(() => makeStream(db, a, { name }))).toEqual({ kind: 'rejected', code: 'invalid_data' });
    }
  });

  test('deleting a stream keeps the other side of its transfers', async () => {
    const u = await makeUser(db);
    const a = await makeStream(db, u, { name: 'Gone' });
    const b = await makeStream(db, u, { name: 'Kept' });
    const ca = await makeCategory(db, u, a, { name: 'Out' });
    const cb = await makeCategory(db, u, b, { name: 'In' });

    const outgoing = await makeEvent(db, u, { streamId: a, categoryId: ca, kind: 'transfer', toStreamId: b, toCategoryId: cb, amountCents: 500 });
    const incoming = await makeEvent(db, u, { streamId: b, categoryId: cb, kind: 'transfer', toStreamId: a, toCategoryId: ca, amountCents: 700 });
    const local = await makeEvent(db, u, { streamId: a, categoryId: ca, amountCents: 900 });
    await withActor(db, u, (tx) =>
      tx`INSERT INTO event_exceptions (id, event_id, date, amount_cents) VALUES (${`${outgoing}:2026-03-01`}, ${outgoing}, '2026-03-01', 650)`,
    );

    await withActor(db, u, (tx) => tx`DELETE FROM streams WHERE id = ${a}`);

    const events = await db<{ id: string; stream_id: string; kind: string; category_id: string; direction: string; to_stream_id: string | null }[]>`
      SELECT id, stream_id, kind, category_id, direction, to_stream_id FROM events WHERE id IN ${db([outgoing, incoming, local])} ORDER BY amount_cents`;
    expect(events).toEqual([
      // Money that left the deleted stream arrives in the survivor as a credit.
      { id: outgoing, stream_id: b, kind: 'standard', category_id: cb, direction: 'credit', to_stream_id: null },
      // Money the survivor sent stays a debit.
      { id: incoming, stream_id: b, kind: 'standard', category_id: cb, direction: 'debit', to_stream_id: null },
    ]);
    const [exception] = await db<{ stream_id: string; to_stream_id: string | null }[]>`
      SELECT stream_id, to_stream_id FROM event_exceptions WHERE event_id = ${outgoing}`;
    expect(exception).toEqual({ stream_id: b, to_stream_id: null });

    const leftovers = await db<{ n: string }[]>`
      SELECT (SELECT count(*) FROM categories WHERE stream_id = ${a})
           + (SELECT count(*) FROM stream_members WHERE stream_id = ${a}) AS n`;
    expect(toInt(leftovers[0]?.n)).toBe(0);
  });

  test('a restore inserts rows exactly as given, without side effects', async () => {
    const u = await makeUser(db);
    const s = uuid();
    await db.begin(async (tx) => {
      await tx`SELECT set_config('budgie.restoring', 'on', true)`;
      await tx`INSERT INTO streams (id, owner_id, name, color, seed_date, seed_cents, created_at, created_by)
               VALUES (${s}, ${u}, 'Restored', '#3D6FD8', '2025-07-01', 100, '2025-07-01T00:00:00Z', ${u})`;
      return null;
    });
    const [row] = await db<{ created_at: Date; members: string }[]>`
      SELECT created_at, (SELECT count(*) FROM stream_members WHERE stream_id = ${s}) AS members FROM streams WHERE id = ${s}`;
    expect(row?.created_at.toISOString()).toBe('2025-07-01T00:00:00.000Z');
    expect(toInt(row?.members)).toBe(0);
  });
});

describe('members', () => {
  test('only the owner holds the owner role', async () => {
    const a = await makeUser(db);
    const b = await makeUser(db);
    const s = await makeStream(db, a);
    const f = await failure(() =>
      withActor(db, a, (tx) => tx`INSERT INTO stream_members (id, stream_id, user_id, role) VALUES (${`${s}:${b}`}, ${s}, ${b}, 'owner')`),
    );
    expect(f).toEqual({ kind: 'rejected', code: 'member_owner' });
    expect(
      await failure(() => withActor(db, a, (tx) => tx`UPDATE stream_members SET role = 'editor' WHERE id = ${`${s}:${a}`}`)),
    ).toEqual({ kind: 'rejected', code: 'member_owner' });
  });

  test('a membership id is its stream and person', async () => {
    const a = await makeUser(db);
    const b = await makeUser(db);
    const s = await makeStream(db, a);
    const f = await failure(() =>
      withActor(db, a, (tx) => tx`INSERT INTO stream_members (id, stream_id, user_id, role) VALUES (${uuid()}, ${s}, ${b}, 'editor')`),
    );
    expect(f).toEqual({ kind: 'rejected', code: 'invalid_data' });
  });

  test("profile changes reach the person's memberships", async () => {
    const a = await makeUser(db, { name: 'Before' });
    const s = await makeStream(db, a);
    await db`UPDATE users SET name = 'After', picture_url = 'https://example.com/p.png' WHERE id = ${a}`;
    const [m] = await db<{ member_name: string; member_picture: string }[]>`
      SELECT member_name, member_picture FROM stream_members WHERE stream_id = ${s}`;
    expect(m).toEqual({ member_name: 'After', member_picture: 'https://example.com/p.png' });
  });
});

describe('categories', () => {
  test('categories nest one level deep', async () => {
    const u = await makeUser(db);
    const s = await makeStream(db, u);
    const parent = await makeCategory(db, u, s, { name: 'Home' });
    const child = await makeCategory(db, u, s, { name: 'Rent', parentId: parent });
    expect(await failure(() => makeCategory(db, u, s, { name: 'Deep', parentId: child }))).toEqual({
      kind: 'rejected',
      code: 'category_depth',
    });
  });

  test('sibling names are unique, ignoring case', async () => {
    const u = await makeUser(db);
    const s = await makeStream(db, u);
    const parent = await makeCategory(db, u, s, { name: 'Food' });
    await makeCategory(db, u, s, { name: 'Coffee', parentId: parent });
    expect(await failure(() => makeCategory(db, u, s, { name: 'coffee', parentId: parent }))).toEqual({
      kind: 'rejected',
      code: 'duplicate_name',
    });
    // The same name under another parent is fine.
    expect(await failure(() => makeCategory(db, u, s, { name: 'Coffee' }))).toBeNull();
  });

  test('a parent from another stream is refused', async () => {
    const u = await makeUser(db);
    const s1 = await makeStream(db, u);
    const s2 = await makeStream(db, u);
    const foreign = await makeCategory(db, u, s2);
    expect(await failure(() => makeCategory(db, u, s1, { parentId: foreign }))).toEqual({
      kind: 'rejected',
      code: 'missing_category',
    });
  });

  test('transactions sit on leaf categories only', async () => {
    const u = await makeUser(db);
    const s = await makeStream(db, u);
    const group = await makeCategory(db, u, s, { name: 'Group' });
    await makeCategory(db, u, s, { name: 'Leaf', parentId: group });
    expect(await failure(() => makeEvent(db, u, { streamId: s, categoryId: group }))).toEqual({
      kind: 'rejected',
      code: 'category_not_leaf',
    });

    const used = await makeCategory(db, u, s, { name: 'Used' });
    await makeEvent(db, u, { streamId: s, categoryId: used });
    expect(await failure(() => makeCategory(db, u, s, { name: 'Sub', parentId: used }))).toEqual({
      kind: 'rejected',
      code: 'category_not_leaf',
    });
  });

  test('the tree may pass through invalid shapes inside one transaction', async () => {
    const u = await makeUser(db);
    const s = await makeStream(db, u);
    const group = await makeCategory(db, u, s, { name: 'Bills' });
    const leaf = await makeCategory(db, u, s, { name: 'Power', parentId: group });
    const event = await makeEvent(db, u, { streamId: s, categoryId: leaf });
    // Turn "Bills" into a leaf: move the transaction, drop the child, all at once.
    await withActor(db, u, async (tx) => {
      await tx`UPDATE events SET category_id = ${group} WHERE id = ${event}`;
      await tx`DELETE FROM categories WHERE id = ${leaf}`;
    });
    const [row] = await db<{ category_id: string }[]>`SELECT category_id FROM events WHERE id = ${event}`;
    expect(row?.category_id).toBe(group);
  });

  test('a category with transactions cannot be deleted', async () => {
    const u = await makeUser(db);
    const s = await makeStream(db, u);
    const c = await makeCategory(db, u, s);
    await makeEvent(db, u, { streamId: s, categoryId: c });
    expect(await failure(() => withActor(db, u, (tx) => tx`DELETE FROM categories WHERE id = ${c}`))).toEqual({
      kind: 'rejected',
      code: 'missing_category',
    });
  });

  test('the Sync category is protected', async () => {
    const u = await makeUser(db);
    const s = await makeStream(db, u);
    const sync = `${s}:sync`;
    const rejected = { kind: 'rejected', code: 'category_system' };
    expect(await failure(() => withActor(db, u, (tx) => tx`UPDATE categories SET name = 'Mine' WHERE id = ${sync}`))).toEqual(rejected);
    expect(await failure(() => withActor(db, u, (tx) => tx`UPDATE categories SET hidden = true WHERE id = ${sync}`))).toEqual(rejected);
    expect(await failure(() => withActor(db, u, (tx) => tx`DELETE FROM categories WHERE id = ${sync}`))).toEqual(rejected);
    expect(await failure(() => makeCategory(db, u, s, { parentId: sync }))).toEqual(rejected);
    // Its colour and order can change.
    expect(
      await failure(() => withActor(db, u, (tx) => tx`UPDATE categories SET color = '#123456', position = 4 WHERE id = ${sync}`)),
    ).toBeNull();
  });
});

describe('transactions', () => {
  test('a stream has at most one balance sync a day', async () => {
    const u = await makeUser(db);
    const s = await makeStream(db, u);
    const sync = { streamId: s, categoryId: `${s}:sync`, kind: 'sync', direction: 'credit', freqRule: 'once', startDate: '2026-05-01' } as const;
    await makeEvent(db, u, { ...sync, amountCents: -2500 });
    expect(await failure(() => makeEvent(db, u, { ...sync, amountCents: 100 }))).toEqual({ kind: 'rejected', code: 'duplicate_sync' });
    expect(await failure(() => makeEvent(db, u, { ...sync, startDate: '2026-05-02' }))).toBeNull();
  });

  test('each kind of transaction has its own shape', async () => {
    const u = await makeUser(db);
    const s = await makeStream(db, u);
    const other = await makeStream(db, u);
    const c = await makeCategory(db, u, s);
    const oc = await makeCategory(db, u, other);
    const invalid = { kind: 'rejected', code: 'invalid_transaction' };
    // A sync outside the Sync category, a standard one inside it, a credit transfer, a transfer to itself.
    expect(await failure(() => makeEvent(db, u, { streamId: s, categoryId: c, kind: 'sync', direction: 'credit', freqRule: 'once' }))).toEqual(invalid);
    expect(await failure(() => makeEvent(db, u, { streamId: s, categoryId: `${s}:sync` }))).toEqual(invalid);
    expect(
      await failure(() => makeEvent(db, u, { streamId: s, categoryId: c, kind: 'transfer', direction: 'credit', toStreamId: other, toCategoryId: oc })),
    ).toEqual(invalid);
    expect(
      await failure(() => makeEvent(db, u, { streamId: s, categoryId: c, kind: 'transfer', toStreamId: s, toCategoryId: c })),
    ).toEqual(invalid);
    // A receiving category from a different stream than the receiving stream.
    expect(
      await failure(() => makeEvent(db, u, { streamId: s, categoryId: c, kind: 'transfer', toStreamId: other, toCategoryId: c })),
    ).toEqual({ kind: 'rejected', code: 'missing_category' });
  });

  test('amounts, repeats and ends are validated', async () => {
    const u = await makeUser(db);
    const s = await makeStream(db, u);
    const c = await makeCategory(db, u, s);
    expect(await failure(() => makeEvent(db, u, { streamId: s, categoryId: c, amountCents: 0 }))).toEqual({
      kind: 'rejected',
      code: 'invalid_amount',
    });
    expect(await failure(() => makeEvent(db, u, { streamId: s, categoryId: c, amountCents: 10_000_000_001 }))).toEqual({
      kind: 'rejected',
      code: 'invalid_amount',
    });
    const bad = async (sets: string): Promise<{ kind: string; code: string } | null> =>
      failure(() =>
        withActor(db, u, async (tx) => {
          const id = await insertEvent(tx, { streamId: s, categoryId: c });
          await tx.unsafe(`UPDATE events SET ${sets} WHERE id = '${id}'`);
        }),
      );
    expect(await bad(`freq_rule = 'weekly', freq_days = '[0]'`)).toEqual({ kind: 'rejected', code: 'invalid_repeat' });
    expect(await bad(`freq_rule = 'monthly', freq_days = '[32]'`)).toEqual({ kind: 'rejected', code: 'invalid_repeat' });
    expect(await bad(`freq_rule = 'daily', freq_days = '[1]'`)).toEqual({ kind: 'rejected', code: 'invalid_repeat' });
    expect(await bad(`freq_rule = 'once', freq_interval = 2`)).toEqual({ kind: 'rejected', code: 'invalid_repeat' });
    expect(await bad(`end_mode = 'until'`)).toEqual({ kind: 'rejected', code: 'invalid_end' });
    expect(await bad(`end_mode = 'until', end_date = '2025-01-01'`)).toEqual({ kind: 'rejected', code: 'invalid_end' });
    expect(await bad(`end_mode = 'count', end_count = 0`)).toEqual({ kind: 'rejected', code: 'invalid_end' });
    expect(await bad(`freq_rule = 'weekly', freq_days = '[1, 3, 5]', end_mode = 'count', end_count = 12`)).toBeNull();
  });

  test('an event moved to another stream takes its occurrence changes along', async () => {
    const u = await makeUser(db);
    const s1 = await makeStream(db, u);
    const s2 = await makeStream(db, u);
    const c1 = await makeCategory(db, u, s1);
    const c2 = await makeCategory(db, u, s2);
    const e = await makeEvent(db, u, { streamId: s1, categoryId: c1 });
    await withActor(db, u, (tx) => tx`INSERT INTO event_exceptions (id, event_id, date, skip) VALUES (${`${e}:2026-04-01`}, ${e}, '2026-04-01', true)`);
    await withActor(db, u, (tx) => tx`UPDATE events SET stream_id = ${s2}, category_id = ${c2} WHERE id = ${e}`);
    const [x] = await db<{ stream_id: string }[]>`SELECT stream_id FROM event_exceptions WHERE event_id = ${e}`;
    expect(x?.stream_id).toBe(s2);
  });
});

describe('transfer peers', () => {
  test('follow the transfers between two streams and their names', async () => {
    const a = await makeUser(db);
    const b = await makeUser(db);
    const sa = await makeStream(db, a, { name: 'Savings' });
    const sb = await makeStream(db, b, { name: 'Household' });
    const ca = await makeCategory(db, a, sa);
    const cb = await makeCategory(db, b, sb);
    const peers = async () =>
      db<{ id: string; name: string }[]>`SELECT id, name FROM stream_peers WHERE stream_id IN ${db([sa, sb])} ORDER BY id`;

    const t1 = await makeEvent(db, a, { streamId: sa, categoryId: ca, kind: 'transfer', toStreamId: sb, toCategoryId: cb });
    const t2 = await makeEvent(db, b, { streamId: sb, categoryId: cb, kind: 'transfer', toStreamId: sa, toCategoryId: ca });
    expect(await peers()).toEqual(
      [
        { id: `${sa}:${sb}`, name: 'Household' },
        { id: `${sb}:${sa}`, name: 'Savings' },
      ].sort((x, y) => (x.id < y.id ? -1 : 1)),
    );

    await withActor(db, a, (tx) => tx`UPDATE streams SET name = 'Rainy day' WHERE id = ${sa}`);
    expect((await peers()).find((p) => p.id === `${sb}:${sa}`)?.name).toBe('Rainy day');

    // One transfer gone: the pair stays while another remains.
    await withActor(db, a, (tx) => tx`DELETE FROM events WHERE id = ${t1}`);
    expect(await peers()).toHaveLength(2);
    // Turned into a plain transaction: no transfers left between them.
    await withActor(db, b, (tx) => tx`UPDATE events SET kind = 'standard', to_stream_id = NULL, to_category_id = NULL WHERE id = ${t2}`);
    expect(await peers()).toHaveLength(0);
  });
});

describe('occurrence changes', () => {
  test('are identified by their transaction and date, and copy its streams', async () => {
    const u = await makeUser(db);
    const s = await makeStream(db, u);
    const other = await makeStream(db, u);
    const c = await makeCategory(db, u, s);
    const oc = await makeCategory(db, u, other);
    const t = await makeEvent(db, u, { streamId: s, categoryId: c, kind: 'transfer', toStreamId: other, toCategoryId: oc });
    expect(
      await failure(() => withActor(db, u, (tx) => tx`INSERT INTO event_exceptions (id, event_id, date, skip) VALUES (${uuid()}, ${t}, '2026-03-01', true)`)),
    ).toEqual({ kind: 'rejected', code: 'exception_id' });
    await withActor(db, u, (tx) =>
      tx`INSERT INTO event_exceptions (id, event_id, date, skip, stream_id) VALUES (${`${t}:2026-03-01`}, ${t}, '2026-03-01', true, 'forged')`,
    );
    const [x] = await db<{ stream_id: string; to_stream_id: string }[]>`SELECT stream_id, to_stream_id FROM event_exceptions WHERE event_id = ${t}`;
    expect(x).toEqual({ stream_id: s, to_stream_id: other });
  });

  test('follow the rules of their transaction', async () => {
    const u = await makeUser(db);
    const s = await makeStream(db, u);
    const other = await makeStream(db, u);
    const c = await makeCategory(db, u, s);
    const oc = await makeCategory(db, u, other);
    const plain = await makeEvent(db, u, { streamId: s, categoryId: c, startDate: '2026-02-01' });
    const transfer = await makeEvent(db, u, { streamId: s, categoryId: c, kind: 'transfer', toStreamId: other, toCategoryId: oc });
    const sync = await makeEvent(db, u, { streamId: s, categoryId: `${s}:sync`, kind: 'sync', direction: 'credit', freqRule: 'once' });
    const add = (event: string, date: string, extra: { skip?: boolean; amount?: number | null; direction?: string | null }) =>
      failure(() =>
        withActor(db, u, (tx) =>
          tx`INSERT INTO event_exceptions (id, event_id, date, skip, amount_cents, direction)
             VALUES (${`${event}:${date}`}, ${event}, ${date}, ${extra.skip ?? false}, ${extra.amount ?? null}, ${extra.direction ?? null})`,
        ),
      );
    expect(await add(sync, '2026-02-01', { skip: true })).toEqual({ kind: 'rejected', code: 'exception_sync' });
    expect(await add(transfer, '2026-03-01', { amount: 5, direction: 'credit' })).toEqual({ kind: 'rejected', code: 'exception_direction' });
    expect(await add(plain, '2026-01-01', { skip: true })).toEqual({ kind: 'rejected', code: 'exception_date' });
    expect(await add(plain, '2026-03-01', { skip: true, amount: 5 })).toEqual({ kind: 'rejected', code: 'invalid_occurrence' });
    expect(await add(plain, '2026-03-01', { amount: 0 })).toEqual({ kind: 'rejected', code: 'invalid_occurrence' });
    expect(await add(plain, '2026-03-01', { amount: 5, direction: 'credit' })).toBeNull();
    expect(await add(plain, '2026-03-01', { skip: true })).toEqual({ kind: 'rejected', code: 'duplicate' });
  });
});

describe('audit', () => {
  test('records who changed what', async () => {
    const u = await makeUser(db);
    const s = await makeStream(db, u);
    await withActor(db, u, (tx) => tx`UPDATE streams SET alert_cents = 100, name = 'Audited' WHERE id = ${s}`);
    const rows = await db<{ action: string; user_id: string; detail: string | null }[]>`
      SELECT action, user_id, detail::text AS detail FROM audit_log WHERE entity = 'streams' AND entity_id = ${s} ORDER BY id`;
    expect(rows.map((r) => r.action)).toEqual(['insert', 'update']);
    expect(rows.every((r) => r.user_id === u)).toBe(true);
    expect(JSON.parse(rows[1]?.detail ?? 'null')).toEqual({ changed: ['alert_cents', 'name'] });
  });
});

test('database errors carry their constraint and code', async () => {
  const message = await errorOf(() => db`INSERT INTO app_state (id) VALUES ('other')`);
  expect(message).toContain('app_state_id_check');
});
