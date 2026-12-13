import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { exceptionId, memberId, newId, syncCategoryId } from '../../src/shared/ids.ts';
import type { UploadOp, UploadResult } from '../../src/shared/types.ts';
import type { Db } from '../../src/server/db/pg.ts';
import { applyUpload } from '../../src/server/sync/upload.ts';
import { freshDb, makeUser } from './db.ts';

let db: Db;

beforeAll(async () => {
  db = await freshDb();
});

afterAll(async () => {
  await db.close();
});

async function upload(userId: string, ops: UploadOp[], epoch = 1): Promise<UploadResult> {
  const { result, error } = await applyUpload(db, userId, { epoch, txId: 1, ops });
  if (error) throw error;
  return result;
}

const applied: UploadResult = { status: 'applied' };

function rejected(code: string): Partial<UploadResult> {
  return { status: 'rejected', code } as Partial<UploadResult>;
}

/** What a device sends when someone creates a stream. */
function newStreamOps(userId: string, streamId: string, name = 'Everyday'): UploadOp[] {
  return [
    {
      op: 'PUT',
      table: 'streams',
      id: streamId,
      data: { owner_id: userId, name, color: '#3d6fd8', seed_date: '2026-01-01', seed_cents: 100_00, alert_cents: 0, created_at: 'x' },
    },
    { op: 'PUT', table: 'stream_members', id: memberId(streamId, userId), data: { stream_id: streamId, user_id: userId, role: 'owner', position: 3 } },
    { op: 'PUT', table: 'categories', id: syncCategoryId(streamId), data: { stream_id: streamId, name: 'Sync', color: '#5AA9A3', hidden: 0, position: -1, system: 1 } },
  ];
}

function categoryOp(streamId: string, id = newId(), extra: Record<string, unknown> = {}): UploadOp {
  return { op: 'PUT', table: 'categories', id, data: { stream_id: streamId, name: `Cat ${id.slice(0, 6)}`, color: '#9250C8', hidden: 0, position: 0, ...extra } };
}

function eventOp(streamId: string, categoryId: string, id = newId(), extra: Record<string, unknown> = {}): UploadOp {
  return {
    op: 'PUT',
    table: 'events',
    id,
    data: {
      stream_id: streamId,
      kind: 'standard',
      category_id: categoryId,
      direction: 'debit',
      amount_cents: 12_50,
      start_date: '2026-02-01',
      freq_rule: 'monthly',
      freq_interval: 1,
      freq_days: '[]',
      end_mode: 'never',
      enabled: 1,
      position: 0,
      ...extra,
    },
  };
}

async function share(streamId: string, userId: string, role: 'editor' | 'viewer'): Promise<void> {
  await db`INSERT INTO stream_members (id, stream_id, user_id, role) VALUES (${memberId(streamId, userId)}, ${streamId}, ${userId}, ${role})`;
}

describe('streams', () => {
  test('creating a stream as a device does, and retrying it, gives one stream', async () => {
    const u = await makeUser(db);
    const s = newId();
    const ops = newStreamOps(u, s);
    expect(await upload(u, ops)).toEqual(applied);
    expect(await upload(u, ops)).toEqual(applied);
    const [row] = await db<{ name: string; color: string; members: string; cats: string }[]>`
      SELECT name, color,
             (SELECT count(*) FROM stream_members WHERE stream_id = ${s}) AS members,
             (SELECT count(*) FROM categories WHERE stream_id = ${s}) AS cats
        FROM streams WHERE id = ${s}`;
    expect(row).toEqual({ name: 'Everyday', color: '#3D6FD8', members: '1', cats: '1' });
    const [m] = await db<{ position: number; role: string }[]>`SELECT position, role FROM stream_members WHERE id = ${memberId(s, u)}`;
    expect(m).toEqual({ position: 3, role: 'owner' });
  });

  test("a stream can't be created for someone else", async () => {
    const u = await makeUser(db);
    const other = await makeUser(db);
    expect(await upload(u, newStreamOps(other, newId()))).toMatchObject(rejected('forbidden'));
  });

  test('viewers read, editors edit, owners delete', async () => {
    const owner = await makeUser(db);
    const editor = await makeUser(db);
    const viewer = await makeUser(db);
    const stranger = await makeUser(db);
    const s = newId();
    await upload(owner, newStreamOps(owner, s));
    await share(s, editor, 'editor');
    await share(s, viewer, 'viewer');
    const rename = (name: string): UploadOp[] => [{ op: 'PATCH', table: 'streams', id: s, data: { name } }];
    expect(await upload(viewer, rename('Viewer'))).toMatchObject(rejected('forbidden'));
    expect(await upload(stranger, rename('Stranger'))).toMatchObject(rejected('forbidden'));
    expect(await upload(editor, rename('  Renamed   by editor '))).toEqual(applied);
    const [row] = await db<{ name: string; updated_by: string }[]>`SELECT name, updated_by FROM streams WHERE id = ${s}`;
    expect(row).toEqual({ name: 'Renamed by editor', updated_by: editor });
    expect(await upload(editor, [{ op: 'DELETE', table: 'streams', id: s }])).toMatchObject(rejected('forbidden'));
    expect(await upload(owner, [{ op: 'DELETE', table: 'streams', id: s }])).toEqual(applied);
    // Deleting again is a no-op.
    expect(await upload(owner, [{ op: 'DELETE', table: 'streams', id: s }])).toEqual(applied);
  });

  test('changes to rows that no longer exist are ignored', async () => {
    const u = await makeUser(db);
    expect(await upload(u, [{ op: 'PATCH', table: 'streams', id: newId(), data: { name: 'Ghost' } }])).toEqual(applied);
    expect(await upload(u, [{ op: 'DELETE', table: 'events', id: newId() }])).toEqual(applied);
  });

  test('invalid values are rejected with a readable message', async () => {
    const u = await makeUser(db);
    const s = newId();
    const ops = newStreamOps(u, s);
    ops[0]!.data = { ...ops[0]!.data, name: '' };
    const r = await upload(u, ops);
    expect(r).toMatchObject({ status: 'rejected', code: 'invalid_data', message: 'Give the stream a name', opIndex: 0 });
  });

  test('the owner and server-managed fields cannot be forged', async () => {
    const u = await makeUser(db);
    const other = await makeUser(db);
    const s = newId();
    await upload(u, newStreamOps(u, s));
    expect(await upload(u, [{ op: 'PATCH', table: 'streams', id: s, data: { owner_id: other } }])).toMatchObject(rejected('owner_immutable'));
    expect(await upload(u, [{ op: 'PATCH', table: 'streams', id: s, data: { created_by: other, updated_at: 'x' } }])).toEqual(applied);
    expect(await upload(u, [{ op: 'PATCH', table: 'streams', id: s, data: { secret: 1 } }])).toMatchObject(rejected('unknown_column'));
    expect(await upload(u, [{ op: 'PUT', table: 'audit_log', id: '1', data: {} }])).toMatchObject(rejected('unknown_table'));
  });
});

describe('members', () => {
  test('people reorder only their own memberships and cannot add or remove anyone', async () => {
    const owner = await makeUser(db);
    const editor = await makeUser(db);
    const s = newId();
    await upload(owner, newStreamOps(owner, s));
    await share(s, editor, 'editor');
    expect(await upload(editor, [{ op: 'PATCH', table: 'stream_members', id: memberId(s, editor), data: { position: 7, role: 'owner' } }])).toEqual(applied);
    const [m] = await db<{ position: number; role: string }[]>`SELECT position, role FROM stream_members WHERE id = ${memberId(s, editor)}`;
    expect(m).toEqual({ position: 7, role: 'editor' });
    expect(await upload(editor, [{ op: 'PATCH', table: 'stream_members', id: memberId(s, owner), data: { position: 1 } }])).toMatchObject(
      rejected('forbidden'),
    );
    const stranger = await makeUser(db);
    expect(
      await upload(owner, [{ op: 'PUT', table: 'stream_members', id: memberId(s, stranger), data: { stream_id: s, user_id: stranger, role: 'editor' } }]),
    ).toMatchObject(rejected('forbidden'));
    expect(await upload(owner, [{ op: 'DELETE', table: 'stream_members', id: memberId(s, editor) }])).toMatchObject(rejected('forbidden'));
  });
});

describe('categories and transactions', () => {
  test('a category and its transactions arrive in one upload', async () => {
    const u = await makeUser(db);
    const s = newId();
    const c = newId();
    const e = newId();
    expect(await upload(u, [...newStreamOps(u, s), categoryOp(s, c), eventOp(s, c, e, { label: '  Rent ' })])).toEqual(applied);
    const [row] = await db<{ label: string; amount_cents: string; freq_days: string }[]>`
      SELECT label, amount_cents, freq_days::text AS freq_days FROM events WHERE id = ${e}`;
    expect(row).toEqual({ label: 'Rent', amount_cents: '1250', freq_days: '[]' });
  });

  test('a failing operation rolls back the whole upload', async () => {
    const u = await makeUser(db);
    const s = newId();
    const c = newId();
    const r = await upload(u, [...newStreamOps(u, s), categoryOp(s, c), eventOp(s, c, newId(), { amount_cents: 0 })]);
    expect(r).toMatchObject({ status: 'rejected', code: 'invalid_data', opIndex: 4 });
    const found = await db`SELECT 1 FROM streams WHERE id = ${s}`;
    expect(found).toHaveLength(0);
  });

  test('commit-time rules reject the upload without an operation index', async () => {
    const u = await makeUser(db);
    const s = newId();
    const a = newId();
    const b = newId();
    const r = await upload(u, [...newStreamOps(u, s), categoryOp(s, a), categoryOp(s, b, { parent_id: a }), categoryOp(s, newId(), { parent_id: b })]);
    expect(r).toMatchObject({ status: 'rejected', code: 'category_depth', opIndex: null });
  });

  test('the Sync category keeps its name but may change colour', async () => {
    const u = await makeUser(db);
    const s = newId();
    await upload(u, newStreamOps(u, s));
    expect(await upload(u, [{ op: 'PATCH', table: 'categories', id: syncCategoryId(s), data: { name: 'Mine' } }])).toMatchObject(rejected('category_system'));
    expect(await upload(u, [{ op: 'PATCH', table: 'categories', id: syncCategoryId(s), data: { color: '#123456' } }])).toEqual(applied);
    expect(await upload(u, [{ op: 'DELETE', table: 'categories', id: syncCategoryId(s) }])).toMatchObject(rejected('category_system'));
  });

  test('a category with transactions is not deleted', async () => {
    const u = await makeUser(db);
    const s = newId();
    const c = newId();
    await upload(u, [...newStreamOps(u, s), categoryOp(s, c), eventOp(s, c)]);
    expect(await upload(u, [{ op: 'DELETE', table: 'categories', id: c }])).toMatchObject(rejected('category_in_use'));
  });

  test('transfers need edit access to both streams', async () => {
    const a = await makeUser(db);
    const b = await makeUser(db);
    const sa = newId();
    const sb = newId();
    const ca = newId();
    const cb = newId();
    await upload(a, [...newStreamOps(a, sa), categoryOp(sa, ca)]);
    await upload(b, [...newStreamOps(b, sb), categoryOp(sb, cb)]);
    const transfer = eventOp(sa, ca, newId(), { kind: 'transfer', to_stream_id: sb, to_category_id: cb });
    expect(await upload(a, [transfer])).toMatchObject(rejected('forbidden'));
    await share(sb, a, 'viewer');
    expect(await upload(a, [transfer])).toMatchObject(rejected('forbidden'));
    await db`UPDATE stream_members SET role = 'editor' WHERE id = ${memberId(sb, a)}`;
    expect(await upload(a, [transfer])).toEqual(applied);
    // b can't edit a's side either.
    expect(await upload(b, [{ op: 'PATCH', table: 'events', id: transfer.id, data: { amount_cents: 5 } }])).toMatchObject(rejected('forbidden'));
  });

  test('occurrence changes must fall on an occurrence', async () => {
    const u = await makeUser(db);
    const s = newId();
    const c = newId();
    const e = newId();
    await upload(u, [...newStreamOps(u, s), categoryOp(s, c), eventOp(s, c, e)]);
    const skip = (date: string): UploadOp => ({ op: 'PUT', table: 'event_exceptions', id: exceptionId(e, date), data: { event_id: e, date, skip: 1 } });
    expect(await upload(u, [skip('2026-03-02')])).toMatchObject(rejected('exception_date'));
    expect(await upload(u, [skip('2026-03-01')])).toEqual(applied);
    expect(await upload(u, [skip('2026-03-01')])).toEqual(applied);
    expect(
      await upload(u, [{ op: 'PUT', table: 'event_exceptions', id: exceptionId(e, '2026-04-01'), data: { event_id: e, date: '2026-05-01', skip: 1 } }]),
    ).toMatchObject(rejected('invalid_id'));
  });

  test('rescheduling removes occurrence changes that no longer match', async () => {
    const u = await makeUser(db);
    const s = newId();
    const c = newId();
    const e = newId();
    await upload(u, [
      ...newStreamOps(u, s),
      categoryOp(s, c),
      eventOp(s, c, e),
      { op: 'PUT', table: 'event_exceptions', id: exceptionId(e, '2026-03-01'), data: { event_id: e, date: '2026-03-01', amount_cents: 99 } },
      { op: 'PUT', table: 'event_exceptions', id: exceptionId(e, '2026-04-01'), data: { event_id: e, date: '2026-04-01', skip: 1 } },
    ]);
    // Every second month from Feb: April still occurs, March no longer does.
    expect(await upload(u, [{ op: 'PATCH', table: 'events', id: e, data: { freq_interval: 2 } }])).toEqual(applied);
    const left = await db<{ date: string }[]>`SELECT date::text AS date FROM event_exceptions WHERE event_id = ${e} ORDER BY date`;
    expect(left.map((x) => x.date)).toEqual(['2026-04-01']);
  });

  test('a balance sync per day', async () => {
    const u = await makeUser(db);
    const s = newId();
    await upload(u, newStreamOps(u, s));
    const sync = (id: string) =>
      eventOp(s, syncCategoryId(s), id, { kind: 'sync', direction: 'credit', freq_rule: 'once', amount_cents: -500_00, start_date: '2026-06-01' });
    expect(await upload(u, [sync(newId())])).toEqual(applied);
    expect(await upload(u, [sync(newId())])).toMatchObject(rejected('duplicate_sync'));
  });
});

describe('epochs', () => {
  test('changes made before a full restore are stale', async () => {
    const u = await makeUser(db);
    await db`UPDATE app_state SET data_epoch = 2`;
    expect(await upload(u, newStreamOps(u, newId()), 1)).toEqual({ status: 'stale', epoch: 2 });
    expect(await upload(u, newStreamOps(u, newId()), 2)).toEqual(applied);
    await db`UPDATE app_state SET data_epoch = 1`;
  });
});

describe('loans', () => {
  const terms = (extra: Record<string, unknown> = {}) =>
    JSON.stringify({
      v: 1,
      mode: 'simple',
      interestType: 'reducing',
      termMonths: 360,
      repaymentFrequency: 'monthly',
      ratePeriods: [{ from: '2026-02-01', ratePct: '5.89', type: 'variable', interestOnly: false, offsetApplies: true }],
      ...extra,
    });

  function loanOp(streamId: string, categoryId: string, id = newId(), extra: Record<string, unknown> = {}): UploadOp {
    return eventOp(streamId, categoryId, id, {
      kind: 'loan',
      amount_cents: 600_000_00,
      freq_rule: 'once',
      loan: terms(),
      ...extra,
    });
  }

  async function streamWithCategory(owner: string, name: string): Promise<{ s: string; c: string }> {
    const s = newId();
    const c = newId();
    expect(await upload(owner, [...newStreamOps(owner, s, name), categoryOp(s, c)])).toEqual(applied);
    return { s, c };
  }

  test('a loan is stored with its terms, filled in', async () => {
    const u = await makeUser(db);
    const { s, c } = await streamWithCategory(u, 'Mortgage');
    const id = newId();
    expect(await upload(u, [loanOp(s, c, id)])).toEqual(applied);
    const [row] = await db<{ kind: string; loan: string; direction: string }[]>`SELECT kind, loan::text AS loan, direction FROM events WHERE id = ${id}`;
    expect(row?.kind).toBe('loan');
    expect(row?.direction).toBe('debit');
    const stored = JSON.parse(row!.loan) as Record<string, unknown>;
    expect(stored).toMatchObject({ v: 1, chargeSchedule: 'monthly', chargeDay: 'anniversary', dayCount: '365' });
  });

  test('a stream holds one loan', async () => {
    const u = await makeUser(db);
    const { s, c } = await streamWithCategory(u, 'Mortgage');
    expect(await upload(u, [loanOp(s, c)])).toEqual(applied);
    expect(await upload(u, [loanOp(s, c)])).toMatchObject(rejected('duplicate_loan'));
  });

  test('terms are checked: shape, the first rate from the start, the kind', async () => {
    const u = await makeUser(db);
    const { s, c } = await streamWithCategory(u, 'Mortgage');
    expect(await upload(u, [loanOp(s, c, newId(), { loan: '{"v":1}' })])).toMatchObject(rejected('invalid_data'));
    expect(await upload(u, [loanOp(s, c, newId(), { start_date: '2026-03-01' })])).toMatchObject(rejected('invalid_data'));
    expect(await upload(u, [loanOp(s, c, newId(), { loan: null })])).toMatchObject(rejected('invalid_data'));
    expect(await upload(u, [loanOp(s, c, newId(), { freq_rule: 'monthly' })])).toMatchObject(rejected('invalid_data'));
    expect(await upload(u, [eventOp(s, c, newId(), { loan: terms() })])).toMatchObject(rejected('invalid_data'));
  });

  test('an offset account is another of the owner’s streams, without a loan', async () => {
    const owner = await makeUser(db);
    const editor = await makeUser(db);
    const stranger = await makeUser(db);
    const { s, c } = await streamWithCategory(owner, 'Mortgage');
    const { s: savings } = await streamWithCategory(owner, 'Savings');
    const { s: theirs } = await streamWithCategory(stranger, 'Theirs');
    const { s: otherLoan, c: otherCat } = await streamWithCategory(owner, 'Car loan');
    expect(await upload(owner, [loanOp(otherLoan, otherCat)])).toEqual(applied);
    await share(s, editor, 'editor');

    expect(await upload(owner, [loanOp(s, c, newId(), { offset_stream_id: theirs })])).toMatchObject(rejected('forbidden'));
    expect(await upload(owner, [loanOp(s, c, newId(), { offset_stream_id: otherLoan })])).toMatchObject(rejected('offset_loan'));
    expect(await upload(owner, [loanOp(s, c, newId(), { offset_stream_id: s })])).toMatchObject(rejected('invalid_data'));
    expect(await upload(owner, [loanOp(s, c, newId(), { offset_stream_id: savings, loan: terms({ interestType: 'flat', ratePeriods: [{ from: '2026-02-01', ratePct: '7', type: 'fixed', interestOnly: false, offsetApplies: false }] }) })])).toMatchObject(
      rejected('invalid_data'),
    );
    // An editor can't link one; the owner can.
    const id = newId();
    expect(await upload(editor, [loanOp(s, c, id, { offset_stream_id: savings })])).toMatchObject(rejected('forbidden'));
    expect(await upload(owner, [loanOp(s, c, id, { offset_stream_id: savings })])).toEqual(applied);
    // The editor can still change the loan, keeping its offset.
    expect(await upload(editor, [{ op: 'PATCH', table: 'events', id, data: { amount_cents: 550_000_00 } }])).toEqual(applied);
    // The offset account can't take a loan now.
    const savingsCat = newId();
    expect(await upload(owner, [categoryOp(savings, savingsCat)])).toEqual(applied);
    expect(await upload(owner, [loanOp(savings, savingsCat)])).toMatchObject(rejected('loan_on_offset'));
    // Deleting the offset account unlinks it.
    expect(await upload(owner, [{ op: 'DELETE', table: 'streams', id: savings }])).toEqual(applied);
    const [row] = await db<{ offset_stream_id: string | null }[]>`SELECT offset_stream_id FROM events WHERE id = ${id}`;
    expect(row?.offset_stream_id).toBeNull();
  });

  test('a loan has no occurrence changes', async () => {
    const u = await makeUser(db);
    const { s, c } = await streamWithCategory(u, 'Mortgage');
    const id = newId();
    expect(await upload(u, [loanOp(s, c, id)])).toEqual(applied);
    const x: UploadOp = { op: 'PUT', table: 'event_exceptions', id: exceptionId(id, '2026-02-01'), data: { event_id: id, date: '2026-02-01', skip: 1 } };
    expect(await upload(u, [x])).toMatchObject(rejected('exception_loan'));
  });
});
