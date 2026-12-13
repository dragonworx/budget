/**
 * The stream's two lists: Activity (each occurrence in the selected period,
 * by day, with the day's closing balance) and Plan (every transaction, by
 * category). Activity is virtualised: only the rows on screen exist, so
 * years of daily transactions scroll smoothly.
 */
import { useVirtualizer, type Virtualizer } from '@tanstack/react-virtual';
import { type ReactNode, useImperativeHandle, useLayoutEffect, useRef } from 'react';
import { civilFromDays, type Day, formatDayLabel, formatRelativeDay, parseDay } from '../../shared/dates.ts';
import { endOf, type EventView, frequencyOf, OCC_INTEREST, OCC_SYNC } from '../../shared/engine.ts';
import { formatMoney } from '../../shared/money.ts';
import { describeEnd, describeFrequency, nextFireOnOrAfter } from '../../shared/recurrence.ts';
import type { PeerDTO } from '../../shared/types.ts';
import { Icon, type IconName } from '../ui/Icon.tsx';
import type { CategoryInfo } from './categories.ts';
import { loanDescription, loanTitle } from './loanInfo.ts';
import { amountLabel, eventName, isInterest, isOverridden, isSkipped, type LedgerRow, type OccRow, occurrenceName, type PlanGroup } from './model.ts';

const DAY_H = 36;
const OCC_H = 60;
const rowHeight = (r: LedgerRow): number => (r.type === 'day' ? DAY_H : OCC_H);

function iconOf(v: EventView, flags = 0): IconName {
  if (flags & OCC_INTEREST) return 'percent';
  if (v.event.kind === 'sync' || flags & OCC_SYNC) return 'sync';
  if (v.event.kind === 'loan') return 'loan';
  if (v.event.kind === 'transfer') return 'transfer';
  return v.sign > 0 ? 'income' : 'expense';
}

export interface LedgerHandle {
  scrollToDay(day: Day): void;
}

export function Ledger({
  rows,
  cats,
  peers,
  today,
  alertCents,
  syncColor,
  scroller,
  onOpen,
  empty,
  ref,
}: {
  rows: LedgerRow[];
  cats: Map<string, CategoryInfo>;
  peers: Map<string, PeerDTO>;
  today: Day;
  alertCents: number;
  syncColor: string;
  /** The element the list scrolls in (null until it mounts). */
  scroller: HTMLElement | null;
  onOpen: (row: OccRow) => void;
  empty: ReactNode;
  ref?: React.Ref<LedgerHandle>;
}) {
  if (rows.length === 0) return <>{empty}</>;
  if (!scroller) return null;
  return (
    <ElementLedger
      rows={rows}
      scroller={scroller}
      ref={ref}
      render={(row) => <LedgerRowView row={row} cats={cats} peers={peers} today={today} alertCents={alertCents} syncColor={syncColor} onOpen={onOpen} />}
    />
  );
}

interface ImplProps {
  rows: LedgerRow[];
  scroller: HTMLElement;
  render: (row: LedgerRow) => ReactNode;
  ref?: React.Ref<LedgerHandle> | undefined;
}

type AnyVirtualizer = Virtualizer<HTMLElement, Element>;

/**
 * Keeps the day at the top of the list in place when the rows change (a transaction added or
 * removed, a category hidden, a search typed): the list would otherwise keep its pixel
 * offset and show other days. Rows have fixed heights, so offsets are sums.
 */
function useDayAnchor(rows: LedgerRow[], v: AnyVirtualizer): void {
  const prev = useRef(rows);
  useLayoutEffect(() => {
    const before = prev.current;
    prev.current = rows;
    if (before === rows || before.length === 0 || rows.length === 0 || v.scrollOffset === null) return;
    const margin = v.options.scrollMargin;
    const offset = v.scrollOffset - margin;
    if (offset <= 0) return;
    // The day at the top before the change, and how far past its heading the list was.
    let start = 0;
    let day = before[0]!.day;
    let dayStart = 0;
    for (const r of before) {
      if (r.type === 'day') {
        day = r.day;
        dayStart = start;
      }
      start += rowHeight(r);
      if (start > offset) break;
    }
    const delta = offset - dayStart;
    // The same day (or the next one shown) after the change.
    let to = 0;
    for (const r of rows) {
      if (r.day >= day) {
        if (r.day === day) to += delta;
        v.scrollToOffset(margin + to);
        return;
      }
      to += rowHeight(r);
    }
    v.scrollToOffset(margin + to);
  });
}

function useHandle(ref: ImplProps['ref'], rows: LedgerRow[], v: AnyVirtualizer) {
  useImperativeHandle(
    ref,
    () => ({
      scrollToDay(day: Day) {
        let i = rows.findIndex((r) => r.day >= day);
        if (i < 0) i = rows.length - 1;
        v.scrollToIndex(i, { align: 'start' });
      },
    }),
    [rows, v],
  );
}

function ElementLedger({ rows, scroller, render, ref }: ImplProps) {
  const v = useVirtualizer({
    count: rows.length,
    getScrollElement: () => scroller,
    estimateSize: (i) => (rows[i]!.type === 'day' ? DAY_H : OCC_H),
    getItemKey: (i) => rows[i]!.key,
    overscan: 12,
  });
  useHandle(ref, rows, v);
  useDayAnchor(rows, v);
  return (
    <div className="ledger-inner" style={{ height: v.getTotalSize() }}>
      {v.getVirtualItems().map((it) => (
        <div key={it.key} className="ledger-row" style={{ transform: `translateY(${it.start}px)`, height: it.size }}>
          {render(rows[it.index]!)}
        </div>
      ))}
    </div>
  );
}

function LedgerRowView({
  row,
  cats,
  peers,
  today,
  alertCents,
  syncColor,
  onOpen,
}: {
  row: LedgerRow;
  cats: Map<string, CategoryInfo>;
  peers: Map<string, PeerDTO>;
  today: Day;
  alertCents: number;
  syncColor: string;
  onOpen: (row: OccRow) => void;
}) {
  if (row.type === 'day') {
    const cls = row.close < 0 ? 'negative' : alertCents !== 0 && row.close < alertCents ? 'alert' : '';
    return (
      <div className={['day-head', row.day === today && 'today'].filter(Boolean).join(' ')}>
        <span>
          {row.day === today ? 'Today · ' : ''}
          {formatDayLabel(row.day, civilFromDays(today).y)}
        </span>
        <span className={['bal num', cls].filter(Boolean).join(' ')}>{formatMoney(row.close)}</span>
      </div>
    );
  }
  const v = row.view;
  const e = v.event;
  const info = cats.get(v.categoryId) ?? null;
  const sync = (row.flags & OCC_SYNC) !== 0;
  const color = sync ? syncColor : (info?.cat.color ?? syncColor);
  const skipped = isSkipped(row.flags);
  const overridden = isOverridden(row.flags);
  const interest = isInterest(row.flags);
  const repeating = e.frequency.rule !== 'once' && e.kind !== 'loan';
  const sub: string[] = [];
  if (sync) sub.push(`Balance set to ${formatMoney(e.amountCents)}`);
  else if (interest) sub.push(e.label ?? loanTitle(e, row.day));
  else if (e.kind === 'loan') sub.push(e.label ? loanTitle(e, row.day) : 'Amount borrowed');
  else {
    if (e.label && info) sub.push(info.path);
    if (repeating) sub.push(describeFrequency(frequencyOf(e), parseDay(e.startDate), true));
  }
  const name = occurrenceName(row, cats, peers);
  return (
    <button
      type="button"
      className={['occ', skipped && 'skipped'].filter(Boolean).join(' ')}
      onClick={() => onOpen(row)}
      aria-label={`${name}, ${amountLabel(row)}${skipped ? ', skipped' : ''}`}
    >
      <span className="cat-dot" style={{ ['--c' as string]: color }}>
        <Icon name={iconOf(v, row.flags)} />
      </span>
      <span className="what">
        <span className="name ellipsis">{name}</span>
        <span className="sub">
          {skipped && <span className="badge">Skipped</span>}
          {overridden && <span className="badge accent">Changed</span>}
          <span className="ellipsis">{sub.join(' · ')}</span>
        </span>
      </span>
      <span className={['amt num', !skipped && (sync ? 'sync' : row.cents > 0 ? 'credit' : row.cents < 0 ? 'debit' : '')].filter(Boolean).join(' ')}>
        {amountLabel(row)}
        {overridden && !skipped && <span className="was">{formatMoney(v.sign * e.amountCents, { signed: true })}</span>}
      </span>
    </button>
  );
}

export function PlanList({
  groups,
  cats,
  peers,
  today,
  onOpen,
  empty,
}: {
  groups: PlanGroup[];
  cats: Map<string, CategoryInfo>;
  peers: Map<string, PeerDTO>;
  today: Day;
  onOpen: (v: EventView) => void;
  empty: ReactNode;
}) {
  if (groups.length === 0) return <>{empty}</>;
  return (
    <div>
      {groups.map((g) => (
        <div key={g.key} className="plan-group">
          <div className="plan-group-head">
            <span className="swatch" style={{ background: g.color }} />
            <span className="ellipsis">{g.name}</span>
            <span className="total">{g.items.length}</span>
          </div>
          {g.items.map((v) => (
            <PlanRow key={v.event.id} v={v} cats={cats} peers={peers} today={today} onOpen={onOpen} />
          ))}
        </div>
      ))}
    </div>
  );
}

function PlanRow({
  v,
  cats,
  peers,
  today,
  onOpen,
}: {
  v: EventView;
  cats: Map<string, CategoryInfo>;
  peers: Map<string, PeerDTO>;
  today: Day;
  onOpen: (v: EventView) => void;
}) {
  const e = v.event;
  const sync = e.kind === 'sync';
  const info = cats.get(v.categoryId);
  const start = parseDay(e.startDate);
  const freq = frequencyOf(e);
  const end = endOf(e);
  const next = sync ? (start >= today ? start : null) : nextFireOnOrAfter(freq, start, end, today, 3660);
  const parts = sync
    ? [formatDayLabel(start, civilFromDays(today).y)]
    : e.kind === 'loan'
      ? [loanDescription(e, today)]
      : [describeFrequency(freq, start, false), describeEnd(end)].filter(Boolean);
  const color = sync ? 'var(--sync)' : (info?.cat.color ?? 'var(--text-faint)');
  const cents = sync ? e.amountCents : v.sign * e.amountCents;
  return (
    <button type="button" className={['occ', !e.enabled && 'inactive'].filter(Boolean).join(' ')} onClick={() => onOpen(v)}>
      <span className="cat-dot" style={{ ['--c' as string]: color }}>
        <Icon name={iconOf(v)} />
      </span>
      <span className="what">
        <span className="name ellipsis">{eventName(v, cats, peers)}</span>
        <span className="sub">
          {!e.enabled && <span className="badge">Paused</span>}
          <span className="ellipsis">
            {parts.join(', ')}
            {!sync && next !== null && e.frequency.rule !== 'once' ? ` · next ${formatRelativeDay(next, today)}` : ''}
          </span>
        </span>
      </span>
      <span className={['amt num', sync ? 'sync' : cents > 0 ? 'credit' : 'debit'].join(' ')}>
        {sync ? formatMoney(cents) : formatMoney(cents, { signed: true })}
      </span>
    </button>
  );
}
