/** What the stream page shows, derived from the computed series. */
import { type Day, formatDay, parseDay } from '../../shared/dates.ts';
import {
  type BalanceSeries,
  type EventView,
  flowBetween,
  insights,
  OCC_INTEREST,
  OCC_OVERRIDDEN,
  OCC_SKIPPED,
  OCC_SYNC,
} from '../../shared/engine.ts';
import { formatMoney } from '../../shared/money.ts';
import type { CategoryDTO, EventDTO, PeerDTO } from '../../shared/types.ts';
import type { ComputedStream } from '../data/hooks.ts';
import { type CategoryInfo, orderedTree } from './categories.ts';
import { interestName } from './loanInfo.ts';

export interface DayRow {
  type: 'day';
  key: string;
  day: Day;
  close: number;
}

export interface OccRow {
  type: 'occ';
  key: string;
  day: Day;
  view: EventView;
  /** Signed effect on the balance (sync: the drift). */
  cents: number;
  flags: number;
}

export type LedgerRow = DayRow | OccRow;

/** Day headers and occurrences over [from, to], oldest first. */
export function ledgerRows(c: ComputedStream, from: Day, to: Day, match: ((v: EventView) => boolean) | null): LedgerRow[] {
  const s = c.series;
  const rows: LedgerRow[] = [];
  const a = Math.max(from, s.startDay);
  const b = Math.min(to, s.endDay);
  for (let d = a; d <= b; d++) {
    const i = d - s.startDay;
    const lo = s.dayIndex[i]!;
    const hi = s.dayIndex[i + 1]!;
    if (lo === hi) continue;
    let header = false;
    for (let k = lo; k < hi; k++) {
      const view = c.views[s.occ.event[k]!]!;
      if (match && !match(view)) continue;
      if (!header) {
        rows.push({ type: 'day', key: `d${d}`, day: d, close: s.closes[i]! });
        header = true;
      }
      const flags = s.occ.flags[k]!;
      // A loan can charge interest more than once a day (start of day, month end, payout).
      const key = flags & OCC_INTEREST ? `i${view.event.id}:${d}:${k - lo}` : `o${view.event.id}:${d}`;
      rows.push({ type: 'occ', key, day: d, view, cents: s.occ.cents[k]!, flags });
    }
  }
  return rows;
}

/**
 * The occurrence of engine event `eventIndex` that a tap on `day` means: the latest on or
 * before the day, else the next one after it. Null when it has none in the series.
 */
export function occurrenceNear(c: Pick<ComputedStream, 'series' | 'views'>, eventIndex: number, day: Day): OccRow | null {
  const s = c.series;
  const row = (k: number, d: Day): OccRow => {
    const view = c.views[eventIndex]!;
    return { type: 'occ', key: `o${view.event.id}:${d}`, day: d, view, cents: s.occ.cents[k]!, flags: s.occ.flags[k]! };
  };
  const find = (d: Day): number => {
    const i = d - s.startDay;
    for (let k = s.dayIndex[i]!; k < s.dayIndex[i + 1]!; k++) if (s.occ.event[k] === eventIndex) return k;
    return -1;
  };
  const start = Math.min(Math.max(day, s.startDay), s.endDay);
  for (let d = start; d >= s.startDay && d > start - 4000; d--) {
    const k = find(d);
    if (k >= 0) return row(k, d);
  }
  for (let d = start + 1; d <= s.endDay && d < start + 4000; d++) {
    const k = find(d);
    if (k >= 0) return row(k, d);
  }
  return null;
}

export interface RangeSummary {
  from: Day;
  to: Day;
  opening: number | null;
  closing: number | null;
  inCents: number;
  outCents: number;
  lowest: { day: Day; cents: number } | null;
  /** First day, from today on, below the alert threshold. */
  alertDay: Day | null;
  /** First day, from today on, below zero. */
  zeroDay: Day | null;
}

export function summarize(s: BalanceSeries, seedCents: number, from: Day, to: Day, alertCents: number, today: Day): RangeSummary {
  const opening = from <= s.startDay ? (from === s.startDay ? seedCents : null) : from - 1 <= s.endDay ? s.closes[from - 1 - s.startDay]! : null;
  const closing = to >= s.startDay && to <= s.endDay ? s.closes[to - s.startDay]! : null;
  const flow = flowBetween(s, from, to);
  const ins = insights(s, from, to, alertCents);
  // Warnings look ahead: a dip that is already history shows in the chart and in "Lowest".
  const ahead = Math.max(from, today);
  const warn = ahead <= to ? insights(s, ahead, to, alertCents) : null;
  return {
    from,
    to,
    opening,
    closing,
    inCents: flow.inCents,
    outCents: flow.outCents,
    lowest: ins.lowest,
    alertDay: warn?.alertDay ?? null,
    zeroDay: warn?.zeroDay ?? null,
  };
}

/** A transaction's display name from this stream's side. */
export function eventName(v: EventView, cats: Map<string, CategoryInfo>, peers: Map<string, PeerDTO>): string {
  const e = v.event;
  if (e.kind === 'sync') return e.label ?? 'Balance sync';
  if (e.label) return e.label;
  if (e.kind === 'loan') return 'Loan';
  if (e.kind === 'transfer') {
    const peer = v.peerStreamId ? (peers.get(v.peerStreamId)?.name ?? 'another stream') : 'another stream';
    return v.sign < 0 ? `Transfer to ${peer}` : `Transfer from ${peer}`;
  }
  return cats.get(v.categoryId)?.cat.name ?? 'Transaction';
}

/** An occurrence's name: the transaction's, or the interest its loan charged. */
export function occurrenceName(row: Pick<OccRow, 'view' | 'flags'>, cats: Map<string, CategoryInfo>, peers: Map<string, PeerDTO>): string {
  return row.flags & OCC_INTEREST ? interestName(row.flags) : eventName(row.view, cats, peers);
}

export function isInterest(flags: number): boolean {
  return (flags & OCC_INTEREST) !== 0;
}

export function categoryOf(v: EventView, cats: Map<string, CategoryInfo>): CategoryInfo | null {
  return cats.get(v.categoryId) ?? null;
}

export interface DayDetail {
  balance: number | null;
  items: { name: string; cents: number; flags: number; color: string }[];
}

export function dayDetail(
  c: ComputedStream,
  day: Day,
  cats: Map<string, CategoryInfo>,
  peers: Map<string, PeerDTO>,
  syncColor: string,
): DayDetail {
  const s = c.series;
  if (day < s.startDay || day > s.endDay) return { balance: null, items: [] };
  const i = day - s.startDay;
  const items: DayDetail['items'] = [];
  for (let k = s.dayIndex[i]!; k < s.dayIndex[i + 1]!; k++) {
    const v = c.views[s.occ.event[k]!]!;
    const flags = s.occ.flags[k]!;
    items.push({
      name: occurrenceName({ view: v, flags }, cats, peers),
      cents: s.occ.cents[k]!,
      flags,
      color: flags & OCC_SYNC ? syncColor : (cats.get(v.categoryId)?.cat.color ?? syncColor),
    });
  }
  return { balance: s.closes[i]!, items };
}

export function amountLabel(row: OccRow): string {
  if (row.flags & OCC_SYNC) {
    return row.cents === 0 ? 'No change' : formatMoney(row.cents, { signed: true });
  }
  return formatMoney(row.cents, { signed: true });
}

export function isSkipped(flags: number): boolean {
  return (flags & OCC_SKIPPED) !== 0;
}

export function isOverridden(flags: number): boolean {
  return (flags & OCC_OVERRIDDEN) !== 0;
}

/** The last date anything is scheduled (one-offs, syncs, ends of finite series). */
export function lastScheduledDay(events: readonly EventDTO[]): Day {
  let last = -Infinity;
  for (const e of events) {
    last = Math.max(last, parseDay(e.startDate));
    if (e.end.mode === 'until') last = Math.max(last, parseDay(e.end.until));
  }
  return Number.isFinite(last) ? last : -Infinity;
}

/** Plan list: every transaction of the stream, grouped by its category here. */
export interface PlanGroup {
  key: string;
  name: string;
  color: string;
  items: EventView[];
}

export function planGroups(views: readonly EventView[], cats: Map<string, CategoryInfo>, categories: readonly CategoryDTO[]): PlanGroup[] {
  const groups = new Map<string, PlanGroup>();
  const order = new Map(orderedTree(categories).map((x, i) => [x.cat.id, i]));
  for (const v of views) {
    const info = cats.get(v.categoryId);
    const key = v.event.kind === 'sync' ? 'sync' : (info?.cat.id ?? 'unknown');
    let g = groups.get(key);
    if (!g) {
      g = {
        key,
        name: v.event.kind === 'sync' ? 'Balance syncs' : (info?.path ?? 'Other'),
        color: info?.cat.color ?? '#7F8A9A',
        items: [],
      };
      groups.set(key, g);
    }
    g.items.push(v);
  }
  const list = [...groups.values()];
  list.sort((a, b) => {
    if (a.key === 'sync') return 1;
    if (b.key === 'sync') return -1;
    return (order.get(a.key) ?? 1e9) - (order.get(b.key) ?? 1e9) || a.name.localeCompare(b.name);
  });
  for (const g of list) {
    g.items.sort((x, y) => (x.event.startDate < y.event.startDate ? 1 : x.event.startDate > y.event.startDate ? -1 : 0));
  }
  return list;
}

export function isoOf(day: Day): string {
  return formatDay(day);
}
