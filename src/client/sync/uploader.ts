/**
 * Uploads the device's local changes, one transaction at a time, to the
 * app's write endpoint (never directly to PowerSync).
 *
 * - applied:  done.
 * - rejected: the server can never accept it. The change is dropped, the
 *             synced copy replaces the local one, and the person is told.
 * - stale:    the data was restored from a backup after the change was made;
 *             dropped the same way.
 * - retry, offline, server unavailable: thrown, so PowerSync retries later
 *             (the change stays queued and visible on this device).
 */
import type { CommonPowerSyncDatabase, CrudTransaction, UploadMutationsOptions } from '@powersync/web';
import type { UploadOp, UploadResult } from '../../shared/types.ts';
import { ApiFailure, api } from '../lib/api.ts';
import { notify } from '../lib/notices.ts';

/** Unexpected server failures of one transaction before it is given up. */
const MAX_SERVER_ERRORS = 6;

const NOUNS: Record<string, [string, string]> = {
  streams: ['stream', 'streams'],
  stream_members: ['stream order', 'stream order'],
  categories: ['category', 'categories'],
  events: ['transaction', 'transactions'],
  event_exceptions: ['occurrence', 'occurrences'],
};

/** "a transaction", "3 categories and a transaction". */
export function describeChanges(ops: readonly { table: string }[]): string {
  const counts = new Map<string, number>();
  for (const op of ops) counts.set(op.table, (counts.get(op.table) ?? 0) + 1);
  const parts = [...counts].map(([table, n]) => {
    const [one, many] = NOUNS[table] ?? [table, table];
    return n === 1 ? `${/^[aeiou]/.test(one) ? 'an' : 'a'} ${one}` : `${n} ${many}`;
  });
  return parts.length <= 1 ? (parts[0] ?? 'a change') : `${parts.slice(0, -1).join(', ')} and ${parts.at(-1)}`;
}

async function currentEpoch(db: CommonPowerSyncDatabase): Promise<number> {
  const row = await db.getOptional<{ data_epoch: number }>(`SELECT data_epoch FROM app_state WHERE id = 'global'`);
  return row?.data_epoch ?? 0;
}

export async function recordIssue(db: CommonPowerSyncDatabase, issue: { code: string; message: string; summary: string; detail: unknown }): Promise<void> {
  try {
    await db.execute(
      `INSERT INTO sync_issues (id, at, code, message, summary, detail, seen) VALUES (uuid(), ?, ?, ?, ?, ?, 0)`,
      [new Date().toISOString(), issue.code, issue.message, issue.summary, JSON.stringify(issue.detail).slice(0, 20_000)],
    );
  } catch {
    // The notice below still reaches the person.
  }
}

function opsOf(tx: CrudTransaction): UploadOp[] {
  return tx.crud.map((e) => ({ op: e.op, table: e.table, id: e.id, data: (e.opData as Record<string, unknown> | undefined) ?? null }));
}

export function createUploader(): (options: UploadMutationsOptions) => Promise<void> {
  const serverErrors = new Map<number, number>();
  let staleNoticeShown = false;

  async function drop(db: CommonPowerSyncDatabase, tx: CrudTransaction, ops: UploadOp[], code: string, message: string, quiet = false) {
    const summary = describeChanges(ops);
    await recordIssue(db, { code, message, summary, detail: ops.slice(0, 50) });
    await tx.complete();
    if (!quiet) {
      notify({
        kind: 'warning',
        title: `Your change to ${summary} wasn't saved`,
        message: `${message}. It has been undone on this device.`,
        sticky: true,
      });
    }
  }

  return async ({ database }) => {
    for (;;) {
      const tx = await database.getNextCrudTransaction();
      if (!tx) return;
      const ops = opsOf(tx);
      const key = tx.transactionId ?? -1;
      let result: UploadResult;
      try {
        result = await api.post<UploadResult>('/api/sync/upload', { epoch: await currentEpoch(database), txId: tx.transactionId ?? null, ops });
      } catch (e) {
        // The request itself can never succeed (too large, malformed): don't block the queue forever.
        if (e instanceof ApiFailure && (e.status === 400 || e.status === 413 || e.status === 422)) {
          await drop(database, tx, ops, e.code, e.message);
          continue;
        }
        throw e;
      }
      switch (result.status) {
        case 'applied':
          serverErrors.delete(key);
          await tx.complete();
          break;
        case 'rejected':
          serverErrors.delete(key);
          await drop(database, tx, ops, result.code, result.message);
          break;
        case 'stale':
          await drop(database, tx, ops, 'stale', 'The data was restored from a backup after this change was made', staleNoticeShown);
          if (!staleNoticeShown) {
            staleNoticeShown = true;
            notify({
              kind: 'warning',
              title: 'Data restored from a backup',
              message: 'Changes made on this device before the restore were discarded. Everything now matches the restored data.',
              sticky: true,
            });
          }
          break;
        case 'retry': {
          if (result.code === 'server_error') {
            const n = (serverErrors.get(key) ?? 0) + 1;
            serverErrors.set(key, n);
            if (n >= MAX_SERVER_ERRORS) {
              serverErrors.delete(key);
              await drop(database, tx, ops, result.code, `${result.message}, even after several tries`);
              break;
            }
          }
          throw new Error(result.message);
        }
      }
    }
  };
}
