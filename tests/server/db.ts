/**
 * Test database helpers. Tests run against BUDGIE_TEST_DATABASE_URL (by default
 * the `budgie_test` database of the dev Postgres from `bun run infra:up`).
 * The schema is dropped and rebuilt for each test file.
 */
import { loadConfig } from '../../src/server/config.ts';
import { type Db, type Tx, migrate, openDb, withActor } from '../../src/server/db/pg.ts';

export async function freshDb(): Promise<Db> {
  const config = loadConfig();
  const db = openDb(config.databaseUrl, { max: 6 });
  const [row] = await db<{ name: string }[]>`SELECT current_database() AS name`;
  const name = row?.name ?? '';
  if (!name.endsWith('_test')) {
    throw new Error(`Refusing to reset "${name}": test databases must end with _test`);
  }
  await db.unsafe('DROP PUBLICATION IF EXISTS powersync; DROP SCHEMA IF EXISTS public CASCADE; CREATE SCHEMA public;');
  await migrate(db);
  return db;
}

let counter = 0;

export function uuid(): string {
  return crypto.randomUUID();
}

export async function makeUser(db: Db, opts: { email?: string; name?: string; admin?: boolean } = {}): Promise<string> {
  const id = uuid();
  counter += 1;
  const email = opts.email ?? `person${counter}@example.com`;
  await db`INSERT INTO users (id, email, name, is_admin) VALUES (${id}, ${email}, ${opts.name ?? `Person ${counter}`}, ${opts.admin ?? false})`;
  return id;
}

export async function makeStream(
  db: Db,
  ownerId: string,
  opts: { name?: string; seedDate?: string; seedCents?: number } = {},
): Promise<string> {
  const id = uuid();
  counter += 1;
  await withActor(db, ownerId, async (tx) => {
    await tx`INSERT INTO streams (id, owner_id, name, color, seed_date, seed_cents)
             VALUES (${id}, ${ownerId}, ${opts.name ?? `Stream ${counter}`}, '#3D6FD8', ${opts.seedDate ?? '2026-01-01'}, ${opts.seedCents ?? 0})`;
  });
  return id;
}

export async function makeCategory(
  db: Db,
  actor: string,
  streamId: string,
  opts: { name?: string; parentId?: string | null } = {},
): Promise<string> {
  const id = uuid();
  counter += 1;
  await withActor(db, actor, async (tx) => {
    await tx`INSERT INTO categories (id, stream_id, parent_id, name, color)
             VALUES (${id}, ${streamId}, ${opts.parentId ?? null}, ${opts.name ?? `Category ${counter}`}, '#9250C8')`;
  });
  return id;
}

export interface EventSeed {
  streamId: string;
  categoryId: string;
  kind?: 'standard' | 'transfer' | 'sync';
  direction?: 'credit' | 'debit';
  amountCents?: number;
  startDate?: string;
  freqRule?: string;
  toStreamId?: string | null;
  toCategoryId?: string | null;
}

export async function insertEvent(tx: Tx, e: EventSeed): Promise<string> {
  const id = uuid();
  await tx`INSERT INTO events (id, stream_id, kind, category_id, direction, amount_cents, start_date, freq_rule, to_stream_id, to_category_id)
           VALUES (${id}, ${e.streamId}, ${e.kind ?? 'standard'}, ${e.categoryId}, ${e.direction ?? 'debit'}, ${e.amountCents ?? 1000},
                   ${e.startDate ?? '2026-02-01'}, ${e.freqRule ?? 'monthly'}, ${e.toStreamId ?? null}, ${e.toCategoryId ?? null})`;
  return id;
}

export async function makeEvent(db: Db, actor: string, e: EventSeed): Promise<string> {
  return withActor(db, actor, (tx) => insertEvent(tx, e));
}

/** Runs `fn` and returns the database error message it raised (or null). */
export async function errorOf(fn: () => Promise<unknown>): Promise<string | null> {
  try {
    await fn();
    return null;
  } catch (e) {
    return e instanceof Error ? e.message : String(e);
  }
}
