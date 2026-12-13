/**
 * Live reads from the device's database. Every hook re-runs when the rows
 * it reads change, whether the change was made here or arrived by sync.
 */
import { useQuery } from '@powersync/react';
import { useMemo } from 'react';
import { type Day, parseDay, todayLocal } from '../../shared/dates.ts';
import {
  type BalanceSeries,
  computeSeries,
  type EngineInput,
  engineInputFor,
  type EventView,
  insights,
  MAX_SERIES_DAYS,
  type OffsetSeries,
  offsetSeriesOf,
} from '../../shared/engine.ts';
import { loanTermEnd } from '../../shared/loan.ts';
import {
  type CategoryRow,
  categoryFromRow,
  type EventRow,
  eventsFromRows,
  type ExceptionRow,
  type MemberRow,
  memberFromRow,
  type PeerRow,
  peerFromRow,
  type StreamRow,
  streamFromRow,
} from '../../shared/rows.ts';
import type { CategoryDTO, EventDTO, MemberDTO, PeerDTO, Role, StreamDTO } from '../../shared/types.ts';
import type { SyncIssueRow } from '../sync/schema.ts';
import { loanEventOf, loanTermsOf } from '../stream/loanInfo.ts';

export interface MyStream extends StreamDTO {
  role: Role;
  /** This person's order of their streams. */
  position: number;
}

type MyStreamRow = StreamRow & { my_role: Role; my_position: number };

export function useMyStreams(userId: string): { streams: MyStream[]; loading: boolean } {
  const q = useQuery<MyStreamRow>(
    `SELECT s.*, m.role AS my_role, m.position AS my_position
       FROM stream_members m JOIN streams s ON s.id = m.stream_id
      WHERE m.user_id = ?
      ORDER BY m.position, s.name COLLATE NOCASE`,
    [userId],
  );
  const streams = useMemo(() => q.data.map((r) => ({ ...streamFromRow(r), role: r.my_role, position: r.my_position })), [q.data]);
  return { streams, loading: q.isLoading };
}

export interface StreamData {
  stream: StreamDTO;
  role: Role;
  categories: CategoryDTO[];
  /** This stream's transactions and the transfers coming into it. */
  events: EventDTO[];
  /** The streams at the other end of transfers, by id. */
  peers: Map<string, PeerDTO>;
  members: MemberDTO[];
}

export function useStreamData(streamId: string, userId: string): { data: StreamData | null; loading: boolean } {
  const streamQ = useQuery<StreamRow>('SELECT * FROM streams WHERE id = ?', [streamId]);
  const membersQ = useQuery<MemberRow>('SELECT * FROM stream_members WHERE stream_id = ? ORDER BY role = \'owner\' DESC, member_name, member_email', [streamId]);
  const catsQ = useQuery<CategoryRow>('SELECT * FROM categories WHERE stream_id = ? ORDER BY position, name COLLATE NOCASE', [streamId]);
  const eventsQ = useQuery<EventRow>('SELECT * FROM events WHERE stream_id = ? OR to_stream_id = ?', [streamId, streamId], { throttleMs: 60 });
  const exQ = useQuery<ExceptionRow>('SELECT * FROM event_exceptions WHERE stream_id = ? OR to_stream_id = ?', [streamId, streamId], {
    throttleMs: 60,
  });
  const peersQ = useQuery<PeerRow>('SELECT * FROM stream_peers WHERE stream_id = ?', [streamId]);

  const loading = streamQ.isLoading || membersQ.isLoading || catsQ.isLoading || eventsQ.isLoading || exQ.isLoading || peersQ.isLoading;
  const members = useMemo(() => membersQ.data.map(memberFromRow), [membersQ.data]);
  const categories = useMemo(() => catsQ.data.map(categoryFromRow), [catsQ.data]);
  const events = useMemo(() => eventsFromRows(eventsQ.data, exQ.data), [eventsQ.data, exQ.data]);
  const peers = useMemo(() => new Map(peersQ.data.map((r) => [r.peer_id, peerFromRow(r)])), [peersQ.data]);
  const row = streamQ.data[0];
  const data = useMemo<StreamData | null>(() => {
    if (!row) return null;
    const mine = members.find((m) => m.userId === userId);
    return { stream: streamFromRow(row), role: mine?.role ?? 'viewer', categories, events, peers, members };
  }, [row, members, categories, events, peers, userId]);
  return { data, loading };
}

/** Categories of any stream (for the receiving side of a transfer). */
export function useCategories(streamId: string | null): CategoryDTO[] {
  const q = useQuery<CategoryRow>('SELECT * FROM categories WHERE stream_id = ? ORDER BY position, name COLLATE NOCASE', [streamId ?? '']);
  return useMemo(() => q.data.map(categoryFromRow), [q.data]);
}

export interface ComputedStream {
  series: BalanceSeries;
  views: EventView[];
  /** Last computed day (inclusive). */
  to: Day;
  error: string | null;
}

/** A stream's events in the engine's terms: rebuilt only when its data changes. */
export interface StreamEngine {
  input: EngineInput;
  views: EventView[];
}

export function useStreamEngine(data: StreamData | null, offset: OffsetSeries | null = null): StreamEngine | null {
  return useMemo(
    () =>
      data
        ? engineInputFor(
            { streamId: data.stream.id, seedDate: data.stream.seedDate, seedCents: data.stream.seedCents },
            data.events,
            data.categories,
            offset,
          )
        : null,
    [data, offset],
  );
}

/** The days an offset account's balances are needed through: the loan's term end. */
function offsetThrough(e: EventDTO): Day | null {
  const terms = loanTermsOf(e);
  return terms && terms.interestType === 'reducing' ? loanTermEnd(terms, parseDay(e.startDate)) : null;
}

/**
 * The daily balances of the offset account linked to the stream's loan, through the loan's
 * term end; null without one, or when it isn't shared with this person.
 */
export function useOffset(data: StreamData | null): { offset: OffsetSeries | null; linked: boolean; visible: boolean } {
  const loan = data ? loanEventOf(data.events, data.stream.id) : null;
  const offsetId = loan?.offsetStreamId ?? '';
  const through = loan ? offsetThrough(loan) : null;
  const streamQ = useQuery<StreamRow>('SELECT * FROM streams WHERE id = ?', [offsetId]);
  const catsQ = useQuery<Pick<CategoryRow, 'id' | 'hidden'>>('SELECT id, hidden FROM categories WHERE stream_id = ?', [offsetId], { throttleMs: 150 });
  const eventsQ = useQuery<EventRow>('SELECT * FROM events WHERE stream_id = ? OR to_stream_id = ?', [offsetId, offsetId], { throttleMs: 150 });
  const exQ = useQuery<ExceptionRow>('SELECT * FROM event_exceptions WHERE stream_id = ? OR to_stream_id = ?', [offsetId, offsetId], {
    throttleMs: 150,
  });
  const row = streamQ.data[0];
  const offset = useMemo(() => {
    if (!row || through === null) return null;
    const st = streamFromRow(row);
    const cats = catsQ.data.map((c) => ({ id: c.id, hidden: c.hidden === 1 }));
    const { input } = engineInputFor({ streamId: st.id, seedDate: st.seedDate, seedCents: st.seedCents }, eventsFromRows(eventsQ.data, exQ.data), cats);
    const to = Math.min(through, input.seedDay + MAX_SERIES_DAYS - 1);
    try {
      return offsetSeriesOf(computeSeries(input, to), st.alertCents);
    } catch {
      return null;
    }
  }, [row, through, catsQ.data, eventsQ.data, exQ.data]);
  return { offset, linked: offsetId !== '', visible: row !== undefined };
}

/**
 * The stream's daily balances from its seed through `through`, rounded up to whole years so
 * small pans don't recompute. Gives back `reuse` when that already reaches far enough.
 */
export function useSeries(engine: StreamEngine | null, through: Day, reuse: ComputedStream | null = null): ComputedStream | null {
  const seedDay = engine?.input.seedDay ?? null;
  const to = seedDay === null ? through : Math.min(Math.ceil((through + 1) / 365) * 365, seedDay + MAX_SERIES_DAYS - 1);
  return useMemo(() => {
    if (!engine) return null;
    if (reuse && reuse.views === engine.views && reuse.to >= to) return reuse;
    try {
      return { series: computeSeries(engine.input, to), views: engine.views, to, error: null };
    } catch (e) {
      const empty = computeSeries(engine.input, engine.input.seedDay - 1);
      return { series: empty, views: engine.views, to, error: e instanceof Error ? e.message : String(e) };
    }
  }, [engine, to, reuse]);
}

// ---------------------------------------------------------------------------
// Home: a summary of every stream at once.

export interface StreamSummary {
  todayCents: number | null;
  /** First day in the next 90 days below the alert threshold. */
  alertDay: Day | null;
  /** First day in the next 90 days below zero. */
  zeroDay: Day | null;
  /** Lowest balance in the next 90 days. */
  lowest: { day: Day; cents: number } | null;
  transactions: number;
  /** Closing balances from 30 days ago to 90 days ahead (every second day), for a sparkline. */
  spark: number[];
  /** Streams holding a loan: what is owed today (their balance is the debt). */
  loan: { owedCents: number | null } | null;
}

export function useStreamSummaries(streams: readonly MyStream[]): Map<string, StreamSummary> {
  const eventsQ = useQuery<EventRow>('SELECT * FROM events', [], { throttleMs: 150 });
  const exQ = useQuery<ExceptionRow>('SELECT * FROM event_exceptions', [], { throttleMs: 150 });
  const catsQ = useQuery<Pick<CategoryRow, 'id' | 'stream_id' | 'hidden'>>('SELECT id, stream_id, hidden FROM categories', [], { throttleMs: 150 });
  return useMemo(() => {
    const today = todayLocal();
    const horizon = today + 90;
    const events = eventsFromRows(eventsQ.data, exQ.data);
    const out = new Map<string, StreamSummary>();
    const computed = new Map<string, { series: BalanceSeries; alertCents: number }>();
    const summarizeOne = (s: MyStream) => {
      const mine = events.filter((e) => e.streamId === s.id || e.toStreamId === s.id);
      const loan = loanEventOf(mine, s.id);
      const cats = catsQ.data.filter((c) => c.stream_id === s.id).map((c) => ({ id: c.id, hidden: c.hidden === 1 }));
      // A loan's offset account holds no loan itself, so it was computed in the first pass.
      const off = loan?.offsetStreamId ? computed.get(loan.offsetStreamId) : undefined;
      const offset = off ? offsetSeriesOf(off.series, off.alertCents) : null;
      const { input } = engineInputFor({ streamId: s.id, seedDate: s.seedDate, seedCents: s.seedCents }, mine, cats, offset);
      const none: StreamSummary = { todayCents: null, alertDay: null, zeroDay: null, lowest: null, transactions: mine.length, spark: [], loan: loan ? { owedCents: null } : null };
      if (horizon < input.seedDay) {
        out.set(s.id, none);
        return;
      }
      try {
        const series = computeSeries(input, Math.min(horizon, input.seedDay + MAX_SERIES_DAYS - 1));
        computed.set(s.id, { series, alertCents: s.alertCents });
        const ins = insights(series, today, horizon, s.alertCents);
        const todayCents = today >= series.startDay && today <= series.endDay ? series.closes[today - series.startDay]! : null;
        const spark: number[] = [];
        for (let d = Math.max(today - 30, series.startDay); d <= Math.min(horizon, series.endDay); d += 2) spark.push(series.closes[d - series.startDay]!);
        out.set(s.id, {
          todayCents,
          // A loan's balance is below zero by design: no warnings for it.
          alertDay: loan ? null : ins.alertDay,
          zeroDay: loan ? null : ins.zeroDay,
          lowest: loan ? null : ins.lowest,
          transactions: mine.length,
          spark,
          loan: loan ? { owedCents: todayCents === null ? null : Math.max(0, -todayCents) } : null,
        });
      } catch {
        out.set(s.id, none);
      }
    };
    const hasLoan = (s: MyStream) => events.some((e) => e.kind === 'loan' && e.streamId === s.id);
    for (const s of streams) if (!hasLoan(s)) summarizeOne(s);
    for (const s of streams) if (hasLoan(s)) summarizeOne(s);
    return out;
  }, [streams, eventsQ.data, exQ.data, catsQ.data]);
}

export function useSyncIssues(): SyncIssueRow[] {
  const q = useQuery<SyncIssueRow>('SELECT * FROM sync_issues ORDER BY at DESC LIMIT 100');
  return q.data;
}

export function useUnseenIssueCount(): number {
  const q = useQuery<{ n: number }>('SELECT count(*) AS n FROM sync_issues WHERE seen = 0');
  return q.data[0]?.n ?? 0;
}
