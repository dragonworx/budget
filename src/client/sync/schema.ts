/**
 * The device's SQLite schema, built from the shared list of synced columns,
 * plus local-only tables that never leave the device.
 */
import { column, Schema, Table } from '@powersync/web';
import { type ColumnType, SYNCED_COLUMNS } from '../../shared/rows.ts';

function table(cols: Record<string, ColumnType>, indexes: Record<string, string[]> = {}): Table {
  const columns = Object.fromEntries(Object.entries(cols).map(([name, type]) => [name, column[type]]));
  return new Table(columns, { indexes, ignoreEmptyUpdates: true });
}

export const AppSchema = new Schema({
  streams: table(SYNCED_COLUMNS.streams),
  stream_members: table(SYNCED_COLUMNS.stream_members, { by_user: ['user_id'], by_stream: ['stream_id'] }),
  categories: table(SYNCED_COLUMNS.categories, { by_stream: ['stream_id'] }),
  events: table(SYNCED_COLUMNS.events, { by_stream: ['stream_id'], by_to_stream: ['to_stream_id'] }),
  event_exceptions: table(SYNCED_COLUMNS.event_exceptions, {
    by_event: ['event_id'],
    by_stream: ['stream_id'],
    by_to_stream: ['to_stream_id'],
  }),
  stream_peers: table(SYNCED_COLUMNS.stream_peers, { by_stream: ['stream_id'] }),
  app_state: table(SYNCED_COLUMNS.app_state),
  /** Changes the server refused, kept so the person can see what was undone and why. */
  sync_issues: new Table(
    {
      at: column.text,
      code: column.text,
      message: column.text,
      summary: column.text,
      detail: column.text,
      seen: column.integer,
    },
    { localOnly: true },
  ),
});

export type Database = (typeof AppSchema)['types'];
export type SyncIssueRow = Database['sync_issues'];
