/**
 * Postgres access: connection pool, migrations, attributed transactions and
 * error classification. Bun's native client returns int8 and jsonb as strings
 * and date as a UTC Date, so queries cast dates to text and callers parse
 * numbers explicitly.
 */
import { SQL, type TransactionSQL } from 'bun';
import migration0001 from './migrations/0001_init.sql' with { type: 'text' };
import migration0002 from './migrations/0002_loans.sql' with { type: 'text' };

export type Db = SQL;
export type Tx = TransactionSQL;
/** Anything a query can run on: the pool or a transaction. */
export type Queryable = SQL | TransactionSQL;

export const MIGRATIONS: readonly { id: string; sql: string }[] = [
  { id: '0001_init', sql: migration0001 },
  { id: '0002_loans', sql: migration0002 },
];

export function latestSchemaVersion(): string {
  return MIGRATIONS[MIGRATIONS.length - 1]!.id;
}

export function openDb(url: string, opts: { max?: number } = {}): Db {
  return new SQL({
    url,
    max: opts.max ?? 10,
    idleTimeout: 30,
    connectionTimeout: 10,
    // Large numbers stay strings; we only use int8 for cents (well inside 2^53).
    bigint: false,
  });
}

/** Applies pending migrations, one transaction each, under an advisory lock. */
export async function migrate(db: Db, log: (msg: string) => void = () => {}): Promise<string[]> {
  const applied: string[] = [];
  await db.begin(async (tx) => {
    // Serialises concurrent starts (several app processes, tests).
    await tx`SELECT pg_advisory_xact_lock(727372001)`;
    await tx`CREATE TABLE IF NOT EXISTS schema_migrations (id text PRIMARY KEY, applied_at timestamptz NOT NULL DEFAULT now())`;
    const done = new Set((await tx<{ id: string }[]>`SELECT id FROM schema_migrations`).map((r) => r.id));
    for (const m of MIGRATIONS) {
      if (done.has(m.id)) continue;
      await tx.unsafe(m.sql);
      await tx`INSERT INTO schema_migrations (id) VALUES (${m.id})`;
      applied.push(m.id);
      log(`applied migration ${m.id}`);
    }
    return null;
  });
  return applied;
}

/**
 * Runs `fn` in a transaction attributed to `userId`: the stamping and audit
 * triggers read the actor from the transaction-local setting.
 */
export async function withActor<T>(db: Db, userId: string | null, fn: (tx: Tx) => Promise<T>): Promise<T> {
  const out = await db.begin(async (tx) => {
    await tx`SELECT set_config('budgie.user_id', ${userId ?? ''}, true)`;
    return { value: await fn(tx) };
  });
  return out.value;
}

export function toInt(v: unknown): number {
  if (typeof v === 'number') return v;
  if (typeof v === 'string' && /^-?\d+$/.test(v)) return Number(v);
  if (typeof v === 'bigint') return Number(v);
  throw new TypeError(`Expected an integer, got ${typeof v}`);
}

export function toIntOrNull(v: unknown): number | null {
  return v === null || v === undefined ? null : toInt(v);
}

export function isoOrNull(v: unknown): string | null {
  if (v === null || v === undefined) return null;
  if (v instanceof Date) return v.toISOString();
  return String(v);
}

// ---------------------------------------------------------------------------
// Errors

export interface PgErrorInfo {
  sqlstate: string | null;
  constraint: string | null;
  table: string | null;
  detail: string | null;
  message: string;
  /** Bun client code, e.g. ERR_POSTGRES_CONNECTION_CLOSED. */
  clientCode: string | null;
}

export function pgErrorInfo(e: unknown): PgErrorInfo | null {
  if (!(e instanceof SQL.SQLError)) return null;
  const pe = e instanceof SQL.PostgresError ? e : null;
  return {
    sqlstate: pe?.errno ?? null,
    constraint: pe?.constraint ?? null,
    table: pe?.table ?? null,
    detail: pe?.detail ?? null,
    message: e.message,
    clientCode: pe?.code ?? null,
  };
}

export type DbFailure =
  | { kind: 'rejected'; code: string; message: string }
  | { kind: 'retry'; code: string; message: string };

const RETRY_SQLSTATES = new Set([
  '40001', // serialization_failure
  '40P01', // deadlock_detected
  '55P03', // lock_not_available
  '57014', // query_canceled (statement timeout)
  '57P01', // admin_shutdown
  '57P02', // crash_shutdown
  '57P03', // cannot_connect_now
  '53300', // too_many_connections
  '53400', // configuration_limit_exceeded
]);

/** Friendly messages for constraints a person can actually run into. */
const CONSTRAINT_MESSAGES: Record<string, { code: string; message: string }> = {
  streams_owner_name_key: { code: 'duplicate_name', message: 'You already have a stream with that name' },
  categories_sibling_name_key: { code: 'duplicate_name', message: 'A category with that name already exists here' },
  events_one_sync_per_day: { code: 'duplicate_sync', message: 'This stream already has a balance sync on that day' },
  events_category_fk: { code: 'missing_category', message: 'The transaction’s category no longer exists' },
  events_to_category_fk: { code: 'missing_category', message: 'The receiving category no longer exists' },
  categories_parent_fk: { code: 'missing_category', message: 'The parent category no longer exists' },
  events_stream_id_fkey: { code: 'missing_stream', message: 'That stream no longer exists' },
  events_to_stream_id_fkey: { code: 'missing_stream', message: 'The receiving stream no longer exists' },
  categories_stream_id_fkey: { code: 'missing_stream', message: 'That stream no longer exists' },
  stream_members_stream_id_fkey: { code: 'missing_stream', message: 'That stream no longer exists' },
  event_exceptions_event_id_fkey: { code: 'missing_transaction', message: 'That transaction no longer exists' },
  stream_members_one_owner: { code: 'member_owner', message: 'A stream has exactly one owner' },
  events_end_shape: { code: 'invalid_end', message: 'The end of the repeat is not valid' },
  events_once_shape: { code: 'invalid_repeat', message: 'A one-off transaction has no repeat or end' },
  events_amount_range: { code: 'invalid_amount', message: 'That amount is out of range' },
  events_kind_shape: { code: 'invalid_transaction', message: 'That transaction is not valid' },
  events_one_loan_per_stream: { code: 'duplicate_loan', message: 'This stream already has a loan: a stream can hold one' },
  events_loan_shape: { code: 'invalid_loan', message: 'The loan’s terms are not valid' },
  events_offset_shape: { code: 'invalid_offset', message: 'Only a reducing-balance loan can have an offset account, and not its own stream' },
  events_offset_stream_id_fkey: { code: 'missing_stream', message: 'The offset account no longer exists' },
  events_days_valid: { code: 'invalid_repeat', message: 'Those repeat days are not valid' },
  event_exceptions_shape: { code: 'invalid_occurrence', message: 'That occurrence change is not valid' },
  categories_system_shape: { code: 'category_system', message: 'Only the Sync category is a system category' },
};

/**
 * Classifies a database failure: integrity and data errors can never succeed
 * (rejected); connection loss, deadlocks and the like may (retry). Anything
 * else is null: an unexpected server fault.
 */
export function classifyDbError(e: unknown): DbFailure | null {
  const info = pgErrorInfo(e);
  if (!info) return null;
  const state = info.sqlstate;
  if (state === null) {
    // Client-side failures: lost connections and timeouts are transient.
    if (info.clientCode && /CONNECTION|TIMEOUT|TLS|CLOSED/.test(info.clientCode)) {
      return { kind: 'retry', code: 'database_unavailable', message: 'The database is unavailable right now' };
    }
    return null;
  }
  if (RETRY_SQLSTATES.has(state) || state.startsWith('08')) {
    return { kind: 'retry', code: 'database_busy', message: 'The database is busy right now' };
  }
  if (state === 'P0001') {
    const m = /^integrity:([a-z_]+):(.*)$/s.exec(info.message);
    if (m) return { kind: 'rejected', code: m[1]!, message: m[2]!.trim() };
    return null;
  }
  if (state.startsWith('23')) {
    const known = info.constraint ? CONSTRAINT_MESSAGES[info.constraint] : undefined;
    if (known) return { kind: 'rejected', ...known };
    if (state === '23505') return { kind: 'rejected', code: 'duplicate', message: 'That already exists' };
    if (state === '23503') return { kind: 'rejected', code: 'missing_reference', message: 'Something this change refers to no longer exists' };
    if (state === '23514') return { kind: 'rejected', code: 'invalid_data', message: 'That change is not valid' };
    if (state === '23502') return { kind: 'rejected', code: 'missing_value', message: 'A required value is missing' };
    return { kind: 'rejected', code: 'integrity', message: 'That change would break the data’s integrity' };
  }
  if (state.startsWith('22')) {
    return { kind: 'rejected', code: 'invalid_data', message: 'A value in that change is not valid' };
  }
  return null;
}
