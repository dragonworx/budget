/**
 * Backups and restores against a real database: what a backup holds, and that a restore
 * overwrites (never merges), keeps ids and links, leaves other people's data alone, and
 * changes nothing when it fails.
 */
import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { mkdtemp, readdir, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import type { AuthContext } from '../../src/server/auth.ts';
import { type Config, loadConfig } from '../../src/server/config.ts';
import { type Db, withActor } from '../../src/server/db/pg.ts';
import { ApiError } from '../../src/server/http.ts';
import { type BackupFile, exportBackup, restoreBackup } from '../../src/server/services/backup.ts';
import { exceptionId, memberId, syncCategoryId } from '../../src/shared/ids.ts';
import type { BackupScope, RestoreResultDTO } from '../../src/shared/types.ts';
import { type EventSeed, freshDb, makeCategory, makeEvent, makeStream, makeUser } from './db.ts';

type Row = Record<string, unknown>;

let db: Db;
let cfg: Config;

beforeAll(async () => {
  db = await freshDb();
  cfg = { ...loadConfig(), backupDir: await mkdtemp(join(tmpdir(), 'budgie-backup-test-')) };
});

afterAll(async () => {
  await db.close();
  await rm(cfg.backupDir, { recursive: true, force: true });
});

// ---------------------------------------------------------------------------
// Helpers

async function ctx(userId: string): Promise<AuthContext> {
  const [u] = await db<{ id: string; email: string; google_sub: string | null; name: string | null; picture_url: string | null; is_admin: boolean; disabled: boolean }[]>`
    SELECT id, email, google_sub, name, picture_url, is_admin, disabled FROM users WHERE id = ${userId}`;
  if (!u) throw new Error(`No user ${userId}`);
  return { user: { ...u, created_at: '', last_login_at: null }, sessionHash: 'test-session', isDev: true };
}

async function backup(userId: string, scope: BackupScope = 'personal'): Promise<BackupFile> {
  return exportBackup(db, cfg, await ctx(userId), scope);
}

async function restore(userId: string, file: BackupFile | string, scope: BackupScope = 'personal'): Promise<RestoreResultDTO> {
  return restoreBackup(db, cfg, await ctx(userId), scope, typeof file === 'string' ? file : JSON.stringify(file));
}

async function failure(p: Promise<unknown>): Promise<ApiError> {
  try {
    await p;
  } catch (e) {
    if (e instanceof ApiError) return e;
    throw e;
  }
  throw new Error('Expected the call to fail');
}

/** Rows as Postgres renders them in JSON (as backups store them), ordered by id. */
async function rows(sql: string, ...params: unknown[]): Promise<Row[]> {
  const [r] = await db.unsafe<{ j: string }[]>(`SELECT COALESCE(jsonb_agg(to_jsonb(t) ORDER BY t.id), '[]')::text AS j FROM (${sql}) t`, params);
  return JSON.parse(r?.j ?? '[]') as Row[];
}

/** Everything Bob sees in House: its transactions, the transfers into it, their changes and its links. */
async function seenIn(house: string): Promise<Record<string, Row[]>> {
  return {
    events: await rows('SELECT * FROM events WHERE stream_id = $1 OR to_stream_id = $1', house),
    exceptions: await rows('SELECT * FROM event_exceptions WHERE stream_id = $1 OR to_stream_id = $1', house),
    peers: await rows('SELECT * FROM stream_peers WHERE stream_id = $1 OR peer_id = $1', house),
  };
}

async function share(owner: string, streamId: string, userId: string, role: 'editor' | 'viewer'): Promise<void> {
  await withActor(db, owner, async (tx) => {
    await tx`INSERT INTO stream_members (id, stream_id, user_id, role, position)
             VALUES (${memberId(streamId, userId)}, ${streamId}, ${userId}, ${role}, 7)`;
  });
}

async function change(actor: string, eventId: string, date: string, c: { skip: true } | { amountCents: number }): Promise<void> {
  await withActor(db, actor, async (tx) => {
    await tx`INSERT INTO event_exceptions (id, event_id, date, skip, amount_cents)
             VALUES (${exceptionId(eventId, date)}, ${eventId}, ${date}, ${'skip' in c}, ${'skip' in c ? null : c.amountCents})`;
  });
}

async function event(actor: string, e: EventSeed): Promise<string> {
  return makeEvent(db, actor, e);
}

async function session(userId: string): Promise<void> {
  const hash = Array.from(crypto.getRandomValues(new Uint8Array(32)), (b) => b.toString(16).padStart(2, '0')).join('');
  await db`INSERT INTO sessions (token_hash, user_id, expires_at) VALUES (${hash}, ${userId}, now() + interval '1 day')`;
}

interface World {
  alice: string;
  bob: string;
  everyday: string;
  savings: string;
  house: string;
  groceriesCategory: string;
  rentCategory: string;
  /** Events */
  groceries: string;
  saving: string;
  rent: string;
  bobPays: string;
}

/**
 * Alice owns Everyday and Savings and lets Bob edit Everyday; Bob owns House and lets Alice
 * edit it. Everyday pays for groceries, saves into Savings, pays rent into House and has a
 * balance sync; Bob pays into Everyday from House. Some occurrences are skipped or changed.
 */
async function world(): Promise<World> {
  const alice = await makeUser(db, { name: 'Alice' });
  const bob = await makeUser(db, { name: 'Bob' });
  const everyday = await makeStream(db, alice, { name: 'Everyday', seedCents: 1000_00 });
  const savings = await makeStream(db, alice, { name: 'Savings' });
  const house = await makeStream(db, bob, { name: 'House' });
  await share(alice, everyday, bob, 'editor');
  await share(bob, house, alice, 'editor');

  const food = await makeCategory(db, alice, everyday, { name: 'Food' });
  const groceriesCategory = await makeCategory(db, alice, everyday, { name: 'Groceries', parentId: food });
  const moves = await makeCategory(db, alice, everyday, { name: 'Moves' });
  const deposits = await makeCategory(db, alice, savings, { name: 'Deposits' });
  const rentCategory = await makeCategory(db, bob, house, { name: 'Rent' });

  const groceries = await event(alice, { streamId: everyday, categoryId: groceriesCategory, amountCents: 120_00 });
  const saving = await event(alice, { streamId: everyday, categoryId: moves, kind: 'transfer', toStreamId: savings, toCategoryId: deposits, amountCents: 200_00 });
  const rent = await event(alice, { streamId: everyday, categoryId: moves, kind: 'transfer', toStreamId: house, toCategoryId: rentCategory, amountCents: 300_00 });
  const bobPays = await event(bob, { streamId: house, categoryId: rentCategory, kind: 'transfer', toStreamId: everyday, toCategoryId: groceriesCategory, amountCents: 50_00 });
  await event(alice, {
    streamId: everyday,
    categoryId: syncCategoryId(everyday),
    kind: 'sync',
    direction: 'credit',
    amountCents: 1234_56,
    startDate: '2026-03-15',
    freqRule: 'once',
  });
  await change(alice, groceries, '2026-03-01', { skip: true });
  await change(alice, groceries, '2026-04-01', { amountCents: 150_00 });
  await change(alice, saving, '2026-05-01', { amountCents: 250_00 });
  await change(bob, bobPays, '2026-06-01', { skip: true });
  return { alice, bob, everyday, savings, house, groceriesCategory, rentCategory, groceries, saving, rent, bobPays };
}

// ---------------------------------------------------------------------------

describe('personal backups', () => {
  test('hold your streams with their shares, categories, transactions and changes, and nothing else', async () => {
    const w = await world();
    const file = await backup(w.alice);
    expect(file).toMatchObject({ format: 'budgie-backup', version: 1, scope: 'personal' });
    expect(file.data.users).toBeUndefined();
    expect(file.data.allowed_emails).toBeUndefined();

    const name: Record<string, string> = { [w.everyday]: 'Everyday', [w.savings]: 'Savings', [w.house]: 'House', [w.alice]: 'Alice', [w.bob]: 'Bob' };
    expect(file.data.streams.map((s) => name[s.id as string]).sort()).toEqual(['Everyday', 'Savings']);
    expect(file.data.stream_members.map((m) => `${name[m.stream_id as string]} ${name[m.user_id as string]} ${m.role}`).sort()).toEqual([
      'Everyday Alice owner',
      'Everyday Bob editor',
      'Savings Alice owner',
    ]);
    expect(file.data.categories.map((c) => c.name).sort()).toEqual(['Deposits', 'Food', 'Groceries', 'Moves', 'Sync', 'Sync']);
    expect(file.data.events).toHaveLength(4);
    expect(file.data.events.map((e) => e.id)).not.toContain(w.bobPays);
    expect(file.data.event_exceptions.map((x) => x.id).sort()).toEqual(
      [exceptionId(w.groceries, '2026-03-01'), exceptionId(w.groceries, '2026-04-01'), exceptionId(w.saving, '2026-05-01')].sort(),
    );
  });

  test('restoring your own backup puts everything back exactly, under the same ids', async () => {
    const w = await world();
    const file = await backup(w.alice);
    const house = await seenIn(w.house);

    const result = await restore(w.alice, file);

    expect(result.notes).toEqual([]);
    expect((await backup(w.alice)).data).toEqual(file.data);
    // House has Alice's rent once, still as a transfer, and Bob's transfer into Everyday is intact.
    expect(await seenIn(w.house)).toEqual(house);
  });

  test('a restore replaces what changed since the backup instead of merging, and keeps a copy of it', async () => {
    const w = await world();
    const file = await backup(w.alice);
    await withActor(db, w.alice, async (tx) => {
      await tx`UPDATE streams SET name = 'Renamed' WHERE id = ${w.everyday}`;
      await tx`UPDATE events SET amount_cents = 999 WHERE id = ${w.groceries}`;
      await tx`DELETE FROM event_exceptions WHERE id = ${exceptionId(w.groceries, '2026-03-01')}`;
      await tx`DELETE FROM events WHERE id = ${w.saving}`;
    });
    const holiday = await makeStream(db, w.alice, { name: 'Holiday' });

    const result = await restore(w.alice, file);

    expect((await backup(w.alice)).data).toEqual(file.data);
    expect(await rows('SELECT id FROM streams WHERE id = $1', holiday)).toEqual([]);
    const name = result.safetyBackup ?? '';
    expect(await readdir(cfg.backupDir)).toContain(name);
    const safety = JSON.parse(await Bun.file(join(cfg.backupDir, name)).text()) as BackupFile;
    expect(safety.data.streams.map((s) => s.name).sort()).toEqual(['Holiday', 'Renamed', 'Savings']);
  });

  test("brings back a deleted stream's transfer into someone else's stream without counting it twice", async () => {
    const w = await world();
    const file = await backup(w.alice);
    // Deleting Everyday leaves House the rent as a plain credit, and Bob's transfer as a plain debit.
    await withActor(db, w.alice, async (tx) => {
      await tx`DELETE FROM streams WHERE id = ${w.everyday}`;
    });
    expect(await rows('SELECT id, stream_id, kind, direction FROM events WHERE id = $1', w.rent)).toEqual([
      { id: w.rent, stream_id: w.house, kind: 'standard', direction: 'credit' },
    ]);

    await restore(w.alice, file);

    expect(await rows("SELECT id, stream_id, kind, to_stream_id FROM events WHERE id = $1 OR (stream_id = $2 AND direction = 'credit')", w.rent, w.house)).toEqual([
      { id: w.rent, stream_id: w.everyday, kind: 'transfer', to_stream_id: w.house },
    ]);
    // Bob's transfer lost its link when Everyday was deleted; it stays his plain transaction.
    expect(await rows('SELECT id, stream_id, kind, to_stream_id FROM events WHERE id = $1', w.bobPays)).toEqual([
      { id: w.bobPays, stream_id: w.house, kind: 'standard', to_stream_id: null },
    ]);
  });

  test("links other people's transfers into your streams again, and says when it can't", async () => {
    const w = await world();
    const file = await backup(w.alice);
    // After the backup, Bob starts paying into a new category of Everyday.
    const gifts = await makeCategory(db, w.alice, w.everyday, { name: 'Gifts' });
    const bobGives = await event(w.bob, { streamId: w.house, categoryId: w.rentCategory, kind: 'transfer', toStreamId: w.everyday, toCategoryId: gifts, amountCents: 20_00 });

    const result = await restore(w.alice, file);

    expect(result.notes).toEqual([
      "1 transfer from other people's streams into yours became plain transactions in their streams, because the backup doesn't have the stream or category it went to.",
    ]);
    expect(await rows('SELECT id, stream_id, kind, direction, to_stream_id, to_category_id FROM events WHERE id IN ($1, $2)', w.bobPays, bobGives)).toEqual(
      [
        { id: w.bobPays, stream_id: w.house, kind: 'transfer', direction: 'debit', to_stream_id: w.everyday, to_category_id: w.groceriesCategory },
        { id: bobGives, stream_id: w.house, kind: 'standard', direction: 'debit', to_stream_id: null, to_category_id: null },
      ].sort((a, b) => a.id.localeCompare(b.id)),
    );
    // The skipped occurrence of Bob's transfer still belongs to it.
    expect(await rows('SELECT id, stream_id, to_stream_id, skip FROM event_exceptions WHERE event_id = $1', w.bobPays)).toEqual([
      { id: exceptionId(w.bobPays, '2026-06-01'), stream_id: w.house, to_stream_id: w.everyday, skip: true },
    ]);
  });

  test('a backup from another account gets new ids and leaves the original alone', async () => {
    const w = await world();
    const file = await backup(w.alice);
    const house = await seenIn(w.house);
    const carol = await makeUser(db, { name: 'Carol' });

    const result = await restore(carol, file);

    expect(result.notes).toEqual(["1 transfer to streams you can't edit became plain transactions."]);
    expect((await backup(w.alice)).data).toEqual(file.data);
    expect(await seenIn(w.house)).toEqual(house);

    const copy = (await backup(carol)).data;
    const original = new Set([...file.data.streams, ...file.data.categories, ...file.data.events, ...file.data.event_exceptions].map((r) => r.id));
    expect([...copy.streams, ...copy.categories, ...copy.events, ...copy.event_exceptions].filter((r) => original.has(r.id))).toEqual([]);
    expect(copy.streams.map((s) => [s.name, s.owner_id]).sort()).toEqual([
      ['Everyday', carol],
      ['Savings', carol],
    ]);
    expect(copy.categories).toHaveLength(file.data.categories.length);
    expect(copy.events).toHaveLength(file.data.events.length);
    expect(copy.event_exceptions).toHaveLength(file.data.event_exceptions.length);

    const id = new Map(copy.streams.map((s) => [s.name as string, s.id as string]));
    const everyday = id.get('Everyday') ?? '';
    // Bob keeps his access, and the copies point at each other.
    expect(copy.stream_members.filter((m) => m.user_id === w.bob)).toMatchObject([{ stream_id: everyday, role: 'editor' }]);
    expect(copy.events.filter((e) => e.kind === 'transfer')).toMatchObject([{ stream_id: everyday, to_stream_id: id.get('Savings') }]);
    expect(copy.events.filter((e) => e.kind === 'sync')).toMatchObject([{ stream_id: everyday, category_id: syncCategoryId(everyday) }]);
    // Carol can't edit House, so the rent is a plain transaction in her copy.
    expect(copy.events.filter((e) => e.amount_cents === 300_00)).toMatchObject([{ kind: 'standard', direction: 'debit', to_stream_id: null }]);
  });

  test('a restore that fails changes nothing', async () => {
    const w = await world();
    const file = await backup(w.alice);
    const house = await seenIn(w.house);
    const broken = structuredClone(file);
    const first = broken.data.events[0];
    if (!first) throw new Error('No events in the backup');
    first.amount_cents = 0;

    const e = await failure(restore(w.alice, broken));

    expect(e.status).toBe(400);
    expect(e.code).toBe('invalid_backup');
    expect(e.message).toContain('Nothing was changed');
    expect((await backup(w.alice)).data).toEqual(file.data);
    expect(await seenIn(w.house)).toEqual(house);
  });

  test('refuses files it should not restore, with a reason', async () => {
    const w = await world();
    const file = await backup(w.alice);
    expect((await failure(restore(w.alice, 'not json'))).message).toBe('That file is not valid JSON. Pick a Budgie backup file.');
    expect((await failure(restore(w.alice, '{"format":"something-else"}'))).message).toBe('This is not a Budgie backup file (format)');
    expect((await failure(restore(w.alice, { ...file, version: 2 } as unknown as BackupFile))).message).toBe(
      'This backup was made by a newer version of Budgie (version)',
    );
    expect((await failure(restore(w.alice, { ...file, schema: '0000' }))).message).toContain("which this server can't read");
    expect((await failure(restore(w.alice, file, 'full'))).message).toBe('This is a personal backup: restore it from Settings');

    const orphan = structuredClone(file);
    const first = orphan.data.events[0];
    if (!first) throw new Error('No events in the backup');
    first.category_id = crypto.randomUUID();
    const e = await failure(restore(w.alice, orphan));
    expect(e.status).toBe(400);
    expect(e.message).toBe('The backup has a transaction whose stream or category it does not contain');
    expect((await backup(w.alice)).data).toEqual(file.data);
  });
});

// The full restore replaces every account, so these run last.
describe('full backups', () => {
  test('are for administrators only', async () => {
    const admin = await makeUser(db, { name: 'Admin', admin: true });
    const w = await world();
    expect((await failure(backup(w.alice, 'full'))).status).toBe(403);
    const file = await backup(admin, 'full');
    expect((await failure(restore(w.alice, file, 'full'))).status).toBe(403);
    expect((await failure(restore(admin, file))).message).toBe('This is a full backup: restore it from the administration page');
  });

  test('a full restore replaces every account and stream, and tells devices to start over', async () => {
    const admin = await makeUser(db, { name: 'Admin', admin: true });
    const w = await world();
    const file = await backup(admin, 'full');
    expect(file.data.users?.length).toBeGreaterThan(2);
    const [before] = await db<{ data_epoch: number }[]>`SELECT data_epoch FROM app_state WHERE id = 'global'`;

    // After the backup: someone new signs up, Bob deletes House, Alice renames Everyday.
    const dave = await makeUser(db, { name: 'Dave' });
    await session(w.alice);
    await session(dave);
    await withActor(db, w.bob, async (tx) => {
      await tx`DELETE FROM streams WHERE id = ${w.house}`;
    });
    await withActor(db, w.alice, async (tx) => {
      await tx`UPDATE streams SET name = 'Renamed' WHERE id = ${w.everyday}`;
    });
    await db`INSERT INTO allowed_emails (pattern) VALUES ('@example.org')`;

    const result = await restore(admin, file, 'full');

    expect((await backup(admin, 'full')).data).toEqual(file.data);
    const [after] = await db<{ data_epoch: number }[]>`SELECT data_epoch FROM app_state WHERE id = 'global'`;
    expect(after?.data_epoch).toBe((before?.data_epoch ?? 0) + 1);
    expect(result.notes).toEqual(['People whose accounts are not in the backup were signed out.']);
    expect((await db<{ user_id: string }[]>`SELECT user_id FROM sessions`).map((s) => s.user_id)).toEqual([w.alice]);
    // House is back, linked to Everyday by the transfers between them.
    expect((await rows('SELECT * FROM stream_peers WHERE stream_id = $1', w.house)).map((p) => p.name)).toEqual(['Everyday']);
  });
});
