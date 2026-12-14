import 'package:powersync/powersync.dart';

/// The browser's SQLite copy of the user's data, as PowerSync syncs it
/// (powersync/sync-config.yaml decides which rows; columns mirror Postgres).
///
/// PowerSync stores Postgres values as SQLite values: numeric, date and
/// timestamp columns arrive as text (exact decimals, `YYYY-MM-DD`, ISO-8601
/// UTC), booleans as 0/1, arrays and jsonb as JSON text. Every table has an
/// `id` (tables keyed on two columns get `<a>:<b>`).
///
/// Read-only: changes go through the API, which checks them; PowerSync then
/// brings the result back. Nothing here is written by the app.
final syncSchema = Schema([
  Table('streams', [
    Column.text('owner_id'),
    Column.text('name'),
    Column.text('seed_balance'),
    Column.text('seed_date'),
    Column.integer('display_order'),
    Column.text('event_order'),
    Column.text('loss_threshold'),
    Column.integer('currency_scale'),
    Column.text('created_by'),
    Column.text('updated_by'),
    Column.text('updated_at'),
    Column.integer('version'),
    Column.text('seed_balance_expr'),
    Column.text('loss_threshold_expr'),
    Column.text('expr_errors'),
    Column.text('color'),
  ]),
  // Members of my streams (an owner sees them all; a member, their own row).
  Table(
    'stream_shares',
    [
      Column.text('stream_id'),
      Column.text('user_id'),
      Column.text('role'),
      Column.text('added_by'),
      Column.text('created_at'),
    ],
    indexes: [
      Index.ascending('by_stream', ['stream_id']),
      Index.ascending('by_user', ['user_id']),
    ],
  ),
  Table(
    'categories',
    [
      Column.text('stream_id'),
      Column.text('name'),
      Column.text('color'),
      Column.integer('hidden'),
      Column.integer('version'),
      Column.text('created_at'),
      Column.text('updated_at'),
      Column.text('parent_id'),
      Column.integer('sort_order'),
      Column.text('parent_key'),
    ],
    indexes: [
      Index.ascending('by_stream', ['stream_id']),
    ],
  ),
  Table(
    'events',
    [
      Column.text('stream_id'),
      Column.text('name'),
      Column.text('label'),
      Column.text('direction'),
      Column.text('amount'),
      Column.text('start_date'),
      Column.text('recurrence_mode'),
      Column.integer('interval'),
      Column.text('unit'),
      Column.text('end_mode'),
      Column.text('end_date'),
      Column.integer('occurrence_count'),
      Column.integer('enabled'),
      Column.text('created_at'),
      Column.text('transfer_id'),
      Column.text('created_by'),
      Column.text('updated_by'),
      Column.text('updated_at'),
      Column.integer('version'),
      Column.text('color'),
      Column.text('freq_rule'),
      Column.integer('freq_interval'),
      Column.text('freq_days'),
      Column.text('category_id'),
      Column.text('kind'),
      Column.text('loan'),
      Column.text('offset_stream_ids'),
      Column.text('amount_expr'),
      Column.text('interval_expr'),
      Column.text('count_expr'),
      Column.text('expr_errors'),
    ],
    indexes: [
      Index.ascending('by_stream', ['stream_id']),
      Index.ascending('by_category', ['category_id']),
      Index.ascending('by_transfer', ['transfer_id']),
    ],
  ),
  Table(
    'skipped_occurrences',
    [Column.text('event_id'), Column.text('date')],
    indexes: [
      Index.ascending('by_event', ['event_id']),
    ],
  ),
  Table(
    'occurrence_overrides',
    [
      Column.text('event_id'),
      Column.text('date'),
      Column.text('amount'),
      Column.text('direction'),
      Column.text('created_at'),
      Column.text('amount_expr'),
      Column.text('expr_error'),
    ],
    indexes: [
      Index.ascending('by_event', ['event_id']),
    ],
  ),
  Table(
    'scenarios',
    [
      Column.text('stream_id'),
      Column.text('name'),
      Column.integer('color_index'),
      Column.integer('included'),
      Column.text('request'),
      Column.text('created_at'),
      Column.text('created_by'),
      Column.text('updated_by'),
      Column.text('updated_at'),
      Column.integer('version'),
    ],
    indexes: [
      Index.ascending('by_stream', ['stream_id']),
    ],
  ),
  // My own variables.
  Table('variables', [
    Column.text('owner_id'),
    Column.text('name'),
    Column.text('unit'),
    Column.text('expr'),
    Column.text('value'),
    Column.text('description'),
    Column.integer('display_decimals'),
    Column.text('problem'),
    Column.integer('version'),
    Column.text('created_by'),
    Column.text('updated_by'),
    Column.text('created_at'),
    Column.text('updated_at'),
  ]),
  // My saved timeline view per stream.
  Table('stream_views', [
    Column.text('user_id'),
    Column.text('stream_id'),
    Column.real('start_day'),
    Column.real('visible_days'),
    Column.text('unit'),
    Column.real('y_min'),
    Column.real('y_max'),
    Column.text('updated_at'),
  ]),
  // Whose data this device holds: when someone else signs in, it is erased
  // before their sync starts (never synced; cleared with the rest).
  Table.localOnly(syncOwnerTable, [Column.text('user_id')]),
]);

/// Local-only table naming the user whose data this database holds.
const syncOwnerTable = 'device_sync_owner';
