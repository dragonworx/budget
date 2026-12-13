/**
 * Synced rows, as they live in each device's SQLite database (PowerSync).
 *
 * Column names match Postgres. Values use SQLite's representation of the
 * Postgres types (sync config edition 3): booleans are 0/1, dates are
 * `YYYY-MM-DD` text, timestamps are ISO 8601 text, jsonb is JSON text and
 * bigint is an integer.
 *
 * SYNCED_COLUMNS is the single list of synced columns: the client builds its
 * PowerSync schema from it and the server's write endpoint checks uploads
 * against it.
 */
import type {
  CategoryDTO,
  Direction,
  EndDTO,
  EventDTO,
  EventKind,
  ExceptionDTO,
  MemberDTO,
  PeerDTO,
  Role,
  StreamDTO,
} from './types.ts';
import type { FreqRule } from './recurrence.ts';

export type ColumnType = 'text' | 'integer' | 'real';

const STAMPS = { created_at: 'text', updated_at: 'text', created_by: 'text', updated_by: 'text' } as const;

export const SYNCED_COLUMNS = {
  streams: {
    owner_id: 'text',
    name: 'text',
    color: 'text',
    seed_date: 'text',
    seed_cents: 'integer',
    alert_cents: 'integer',
    ...STAMPS,
  },
  stream_members: {
    stream_id: 'text',
    user_id: 'text',
    role: 'text',
    position: 'integer',
    member_email: 'text',
    member_name: 'text',
    member_picture: 'text',
    ...STAMPS,
  },
  categories: {
    stream_id: 'text',
    parent_id: 'text',
    name: 'text',
    color: 'text',
    hidden: 'integer',
    position: 'integer',
    system: 'integer',
    ...STAMPS,
  },
  events: {
    stream_id: 'text',
    kind: 'text',
    category_id: 'text',
    label: 'text',
    direction: 'text',
    amount_cents: 'integer',
    start_date: 'text',
    freq_rule: 'text',
    freq_interval: 'integer',
    freq_days: 'text',
    end_mode: 'text',
    end_date: 'text',
    end_count: 'integer',
    enabled: 'integer',
    to_stream_id: 'text',
    to_category_id: 'text',
    position: 'real',
    /** Loans: the terms (JSON text). */
    loan: 'text',
    offset_stream_id: 'text',
    ...STAMPS,
  },
  event_exceptions: {
    event_id: 'text',
    date: 'text',
    skip: 'integer',
    amount_cents: 'integer',
    direction: 'text',
    stream_id: 'text',
    to_stream_id: 'text',
    ...STAMPS,
  },
  stream_peers: {
    stream_id: 'text',
    peer_id: 'text',
    name: 'text',
    color: 'text',
  },
  app_state: {
    data_epoch: 'integer',
    restored_at: 'text',
  },
} as const satisfies Record<string, Record<string, ColumnType>>;

export type SyncedTable = keyof typeof SYNCED_COLUMNS;

/** 0 or 1. */
export type Flag = number;

interface Stamped {
  created_at: string;
  updated_at: string;
  created_by: string | null;
  updated_by: string | null;
}

export interface StreamRow extends Stamped {
  id: string;
  owner_id: string;
  name: string;
  color: string;
  seed_date: string;
  seed_cents: number;
  alert_cents: number;
}

export interface MemberRow extends Stamped {
  id: string;
  stream_id: string;
  user_id: string;
  role: Role;
  position: number;
  member_email: string;
  member_name: string | null;
  member_picture: string | null;
}

export interface CategoryRow extends Stamped {
  id: string;
  stream_id: string;
  parent_id: string | null;
  name: string;
  color: string;
  hidden: Flag;
  position: number;
  system: Flag;
}

export interface EventRow extends Stamped {
  id: string;
  stream_id: string;
  kind: EventKind;
  category_id: string;
  label: string | null;
  direction: Direction;
  amount_cents: number;
  start_date: string;
  freq_rule: FreqRule;
  freq_interval: number;
  /** JSON array text, e.g. "[1, 15]". */
  freq_days: string;
  end_mode: EndDTO['mode'];
  end_date: string | null;
  end_count: number | null;
  enabled: Flag;
  to_stream_id: string | null;
  to_category_id: string | null;
  position: number;
  /** Loans: the terms as JSON text. */
  loan: string | null;
  offset_stream_id: string | null;
}

export interface ExceptionRow extends Stamped {
  id: string;
  event_id: string;
  date: string;
  skip: Flag;
  amount_cents: number | null;
  direction: Direction | null;
  stream_id: string;
  to_stream_id: string | null;
}

export interface PeerRow {
  id: string;
  stream_id: string;
  peer_id: string;
  name: string;
  color: string;
}

export interface AppStateRow {
  id: string;
  data_epoch: number;
  restored_at: string | null;
}

// ---------------------------------------------------------------------------
// Rows → DTOs

/** Parses a freq_days value: JSON text from SQLite, or an array already. */
export function parseDays(v: unknown): number[] {
  let arr: unknown = v;
  if (typeof v === 'string') {
    try {
      arr = JSON.parse(v);
    } catch {
      return [];
    }
  }
  if (!Array.isArray(arr)) return [];
  return arr.filter((d): d is number => typeof d === 'number' && Number.isInteger(d));
}

export function streamFromRow(r: StreamRow): StreamDTO {
  return {
    id: r.id,
    ownerId: r.owner_id,
    name: r.name,
    color: r.color,
    seedDate: r.seed_date,
    seedCents: r.seed_cents,
    alertCents: r.alert_cents,
    createdAt: r.created_at,
    updatedAt: r.updated_at,
  };
}

export function memberFromRow(r: MemberRow): MemberDTO {
  return {
    id: r.id,
    streamId: r.stream_id,
    userId: r.user_id,
    role: r.role,
    position: r.position,
    email: r.member_email,
    name: r.member_name,
    pictureUrl: r.member_picture,
    createdAt: r.created_at,
  };
}

export function categoryFromRow(r: CategoryRow): CategoryDTO {
  return {
    id: r.id,
    streamId: r.stream_id,
    parentId: r.parent_id,
    name: r.name,
    color: r.color,
    hidden: r.hidden === 1,
    position: r.position,
    system: r.system === 1,
  };
}

export function exceptionFromRow(r: ExceptionRow): ExceptionDTO {
  return {
    id: r.id,
    date: r.date,
    skip: r.skip === 1,
    amountCents: r.amount_cents,
    direction: r.direction,
  };
}

export function endFromRow(r: Pick<EventRow, 'end_mode' | 'end_date' | 'end_count'>): EndDTO {
  if (r.end_mode === 'until' && r.end_date) return { mode: 'until', until: r.end_date };
  if (r.end_mode === 'count' && r.end_count !== null) return { mode: 'count', count: r.end_count };
  return { mode: 'never' };
}

export function eventFromRow(r: EventRow, exceptions: ExceptionDTO[] = []): EventDTO {
  return {
    id: r.id,
    streamId: r.stream_id,
    kind: r.kind,
    categoryId: r.category_id,
    label: r.label,
    direction: r.direction,
    amountCents: r.amount_cents,
    startDate: r.start_date,
    frequency: { rule: r.freq_rule, interval: r.freq_interval, days: parseDays(r.freq_days) },
    end: endFromRow(r),
    enabled: r.enabled === 1,
    toStreamId: r.to_stream_id,
    toCategoryId: r.to_category_id,
    position: r.position,
    loan: r.loan ?? null,
    offsetStreamId: r.offset_stream_id ?? null,
    createdAt: r.created_at,
    updatedAt: r.updated_at,
    createdBy: r.created_by,
    updatedBy: r.updated_by,
    exceptions,
  };
}

/** Events with their exceptions attached (exceptions sorted by date). */
export function eventsFromRows(events: readonly EventRow[], exceptions: readonly ExceptionRow[]): EventDTO[] {
  const byEvent = new Map<string, ExceptionDTO[]>();
  for (const x of exceptions) {
    let list = byEvent.get(x.event_id);
    if (!list) byEvent.set(x.event_id, (list = []));
    list.push(exceptionFromRow(x));
  }
  for (const list of byEvent.values()) list.sort((a, b) => (a.date < b.date ? -1 : a.date > b.date ? 1 : 0));
  return events.map((e) => eventFromRow(e, byEvent.get(e.id) ?? []));
}

export function peerFromRow(r: PeerRow): PeerDTO {
  return { streamId: r.stream_id, peerId: r.peer_id, name: r.name, color: r.color };
}

// ---------------------------------------------------------------------------
// DTOs → row values (for local writes)

/** The writable columns of an event row, from an event definition. */
export interface EventValues {
  stream_id: string;
  kind: EventKind;
  category_id: string;
  label: string | null;
  direction: Direction;
  amount_cents: number;
  start_date: string;
  freq_rule: FreqRule;
  freq_interval: number;
  freq_days: string;
  end_mode: EndDTO['mode'];
  end_date: string | null;
  end_count: number | null;
  enabled: Flag;
  to_stream_id: string | null;
  to_category_id: string | null;
  position: number;
  loan: string | null;
  offset_stream_id: string | null;
}

export function eventValues(e: Omit<EventDTO, 'id' | 'createdAt' | 'updatedAt' | 'createdBy' | 'updatedBy' | 'exceptions'>): EventValues {
  return {
    stream_id: e.streamId,
    kind: e.kind,
    category_id: e.categoryId,
    label: e.label,
    direction: e.direction,
    amount_cents: e.amountCents,
    start_date: e.startDate,
    freq_rule: e.frequency.rule,
    freq_interval: e.frequency.interval,
    freq_days: JSON.stringify(e.frequency.days),
    end_mode: e.end.mode,
    end_date: e.end.mode === 'until' ? e.end.until : null,
    end_count: e.end.mode === 'count' ? e.end.count : null,
    enabled: e.enabled ? 1 : 0,
    to_stream_id: e.toStreamId,
    to_category_id: e.toCategoryId,
    position: e.position,
    loan: e.loan,
    offset_stream_id: e.offsetStreamId,
  };
}
