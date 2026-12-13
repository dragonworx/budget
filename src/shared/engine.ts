/**
 * The balance engine: a pure, deterministic daily closing-balance walk.
 *
 * Rules
 * - The series starts on the stream's seed date with the seed balance as the
 *   opening balance; nothing is drawn or counted before the seed.
 * - closing(D) = opening(D) + Σ signed deltas of D's active, non-skipped
 *   occurrences; opening(D + 1) = closing(D).
 * - A sync pins the balance at the START of its day: opening(D) becomes the
 *   sync's amount (its "drift" is amount − the previous close), then D's
 *   other transactions apply. With several syncs on one day the last-ranked
 *   wins and the others are superseded (the database allows only one).
 * - Occurrences of a day are ordered syncs first, then by rank (position,
 *   then creation time, then id).
 * - Inactive events (disabled, or in a hidden category) contribute nothing.
 *
 * Loans (spec 002 "Daily walk"): a loan event is a once-off debit of the
 * principal on its start date, ordered like any other occurrence. On a stream
 * with an active loan ({@link EngineInput.loan}) each day is walked as
 *   1. syncs pin the opening balance (as above);
 *   2. the start-of-day interest charge (accrual through yesterday, or the
 *      flat instalment due today);
 *   3. the day's other occurrences in rank order;
 *   4. a day's interest accrues on what is then owed, max(0, −balance), less
 *      the usable offset balance;
 *   5. the month-end charge (accrual through today) for `monthEnd` loans;
 *   6. the payout charge when step 3 left nothing owed;
 *   7. payoff tracking and the balances owed at rate changes.
 * Charges are derived occurrences of the loan event ({@link OCC_INTEREST})
 * and count as money out.
 *
 * Output is struct-of-arrays (typed arrays) so a multi-decade series with
 * hundreds of thousands of occurrences stays compact and fast to scan.
 */
import { type Day, parseDay } from './dates.ts';
import {
  type FlatPlan,
  LoanAccrual,
  type LoanTerms,
  type MinimumRepayment,
  minimums,
  offsetUsable,
  parseLoanTerms,
  validateLoanTerms,
  withLoanDefaults,
} from './loan.ts';
import { forEachFire, ONCE, type EndRule, type Frequency } from './recurrence.ts';
import type { CategoryDTO, Direction, EventDTO, EventKind } from './types.ts';

export const OCC_SKIPPED = 1;
export const OCC_OVERRIDDEN = 2;
export const OCC_SYNC = 4;
export const OCC_SUPERSEDED = 8;
export const OCC_TRANSFER = 16;
/** Derived: interest a loan charged (every derived occurrence has it). */
export const OCC_INTEREST = 32;
/** Derived: the payout interest charged when the loan was cleared. */
export const OCC_PAYOUT = 64;
/** Derived: a flat-rate loan's instalment (or its payout of the rest). */
export const OCC_FLAT = 128;

/** Longest walk one computation may do (≈ 219 years). */
export const MAX_SERIES_DAYS = 80_000;

export interface EngineException {
  skip: boolean;
  /** Signed replacement amount from this stream's perspective (null: keep the series amount). */
  signedCents: number | null;
}

export interface EngineEvent {
  id: string;
  /** A `loan` event is a once-off debit of its principal (`amountCents`). */
  kind: EventKind;
  /** +1 money in, −1 money out, from this stream's perspective (unused for sync). */
  sign: 1 | -1;
  /** Magnitude (standard / transfer) or the pinned balance (sync, signed). */
  amountCents: number;
  start: Day;
  freq: Frequency;
  end: EndRule;
  active: boolean;
  /** Same-day order: lower first. */
  rank: number;
  exceptions: ReadonlyMap<Day, EngineException>;
}

/** An offset account's closing balances (another stream's series). */
export interface OffsetSeries {
  startDay: Day;
  /** Inclusive. */
  endDay: Day;
  /** closes[i] = closing balance of startDay + i (cents). */
  closes: ArrayLike<number>;
  /** The offset stream's alert threshold: its "zero" (negative counts as 0). */
  thresholdCents: number;
}

/** The stream's active loan: the walk charges its interest. */
export interface EngineLoan {
  /** Index of the loan event in {@link EngineInput.events}. */
  eventIndex: number;
  /** Valid for `start`, first repayment filled. */
  terms: LoanTerms;
  start: Day;
  principalCents: number;
  /** Reducing loans only (flat loans ignore offsets). */
  offset: OffsetSeries | null;
}

export interface EngineInput {
  seedDay: Day;
  seedCents: number;
  events: readonly EngineEvent[];
  /** The stream's active loan, if any (see {@link engineInputFor}). */
  loan: EngineLoan | null;
}

export interface SyncRecord {
  eventIndex: number;
  day: Day;
  /** The pinned balance. */
  target: number;
  /** The balance just before the pin (previous day's close). */
  calculated: number;
  /** target − calculated */
  drift: number;
  superseded: boolean;
}

export interface OccurrenceTable {
  readonly count: number;
  readonly day: Int32Array;
  /** Index into {@link EngineInput.events}. */
  readonly event: Int32Array;
  /** Signed delta this occurrence applies (sync: the drift; skipped: the would-be delta). */
  readonly cents: Float64Array;
  readonly flags: Uint8Array;
}

export interface BalanceSeries {
  readonly seedDay: Day;
  /** First computed day (the seed). */
  readonly startDay: Day;
  /** Last computed day (inclusive); `startDay − 1` when nothing was computed. */
  readonly endDay: Day;
  /** closes[i] = closing balance of startDay + i (cents). */
  readonly closes: Float64Array;
  readonly occ: OccurrenceTable;
  /** Occurrences of startDay + i are occ[dayIndex[i] .. dayIndex[i + 1]). */
  readonly dayIndex: Int32Array;
  /** inPrefix[i] = Σ money in over days [startDay, startDay + i) (skips and syncs excluded). */
  readonly inPrefix: Float64Array;
  readonly outPrefix: Float64Array;
  readonly syncs: readonly SyncRecord[];
  /** A balance exceeded exact integer range (absurd inputs); values are approximate. */
  readonly overflow: boolean;
  /** The active loan's results; null without one (or when nothing was computed). */
  readonly loan: LoanOutcome | null;
}

export interface LoanOutcome {
  /**
   * First day after the loan start from which the close stays ≥ 0 through
   * the computed range; null when negative at the end (or not reached).
   */
  readonly payoffDay: Day | null;
  /**
   * For each later rate period's start the walk reached: owed at the end of
   * the day before plus the accrued (uncharged) interest in cents — the
   * minimum calculator's starting balance.
   */
  readonly owedAtBoundary: ReadonlyMap<Day, number>;
  /** Total interest charged over the computed range. */
  readonly interestCents: number;
  /** Accrued and not yet charged at the end of the range, rounded to the cent. */
  readonly accruedCents: number;
  /** Suggested minimum repayments (see loan.ts `minimums`). */
  readonly minimums: readonly MinimumRepayment[];
  /** Flat-rate loans: the fixed plan. */
  readonly flat: FlatPlan | null;
}

const EMPTY_OCC: OccurrenceTable = {
  count: 0,
  day: new Int32Array(0),
  event: new Int32Array(0),
  cents: new Float64Array(0),
  flags: new Uint8Array(0),
};

function emptySeries(seedDay: Day): BalanceSeries {
  return {
    seedDay,
    startDay: seedDay,
    endDay: seedDay - 1,
    closes: new Float64Array(0),
    occ: EMPTY_OCC,
    dayIndex: new Int32Array(1),
    inPrefix: new Float64Array(1),
    outPrefix: new Float64Array(1),
    syncs: [],
    overflow: false,
    loan: null,
  };
}

/** The input's loan when its event is active (else the stream walks as a plain one). */
function activeLoan(input: EngineInput): EngineLoan | null {
  const loan = input.loan ?? null;
  if (loan === null) return null;
  const e = input.events[loan.eventIndex];
  return e !== undefined && e.kind === 'loan' && e.active ? loan : null;
}

/** The fixed occurrences of [startDay, startDay + days), counting-sorted by day. */
interface FixedOccurrences {
  readonly n: number;
  readonly dayIndex: Int32Array;
  readonly day: Int32Array;
  readonly event: Int32Array;
  readonly cents: Float64Array;
  readonly flags: Uint8Array;
}

/**
 * Computes the closing balance of every day from the seed through `to`
 * (inclusive), with every occurrence on those days.
 */
export function computeSeries(input: EngineInput, to: Day): BalanceSeries {
  const startDay = input.seedDay;
  if (to < startDay) return emptySeries(startDay);
  const days = to - startDay + 1;
  if (days > MAX_SERIES_DAYS) throw new RangeError(`Range too long: at most ${MAX_SERIES_DAYS} days`);
  const fixed = fixedOccurrences(input, startDay, to, days);
  const loan = activeLoan(input);
  if (loan !== null) return walkWithLoan(input, loan, startDay, to, fixed);

  // The walk. Sync occurrences get their drift (and superseded flag) in place.
  const { n, dayIndex, day, event, cents, flags } = fixed;
  const closes = new Float64Array(days);
  const inPrefix = new Float64Array(days + 1);
  const outPrefix = new Float64Array(days + 1);
  const syncs: SyncRecord[] = [];
  let balance = input.seedCents;
  let overflow = false;
  let inSum = 0;
  let outSum = 0;
  for (let i = 0; i < days; i++) {
    const lo = dayIndex[i]!;
    const hi = dayIndex[i + 1]!;
    if (lo < hi) {
      // Syncs lead the day; the last one wins. `lastSync` stays `lo − 1`
      // when the day has none, so the moves below start at `lo`.
      let lastSync = lo - 1;
      for (let k = lo; k < hi && flags[k]! & OCC_SYNC; k++) lastSync = k;
      if (lastSync >= lo) {
        const opening = balance;
        for (let k = lo; k <= lastSync; k++) {
          const e = input.events[event[k]!]!;
          const won = k === lastSync;
          cents[k] = won ? e.amountCents - opening : 0;
          if (!won) flags[k]! |= OCC_SUPERSEDED;
          syncs.push({
            eventIndex: event[k]!,
            day: day[k]!,
            target: e.amountCents,
            calculated: opening,
            drift: e.amountCents - opening,
            superseded: !won,
          });
        }
        balance = input.events[event[lastSync]!]!.amountCents;
      }
      for (let k = lastSync + 1; k < hi; k++) {
        if (flags[k]! & OCC_SKIPPED) continue;
        const c = cents[k]!;
        balance += c;
        if (c > 0) inSum += c;
        else outSum -= c;
      }
      if (!overflow && !Number.isSafeInteger(balance)) overflow = true;
    }
    closes[i] = balance;
    inPrefix[i + 1] = inSum;
    outPrefix[i + 1] = outSum;
  }

  return {
    seedDay: input.seedDay,
    startDay,
    endDay: to,
    closes,
    occ: { count: n, day, event, cents, flags },
    dayIndex,
    inPrefix,
    outPrefix,
    syncs,
    overflow,
    loan: null,
  };
}

/** Every active event's occurrences on [startDay, to], in within-day order. */
function fixedOccurrences(input: EngineInput, startDay: Day, to: Day, days: number): FixedOccurrences {
  // Events in emission order: syncs first, then by rank. The counting sort
  // below is stable, so this becomes the within-day order.
  const order = input.events
    .map((_, i) => i)
    .filter((i) => input.events[i]!.active)
    .sort((a, b) => {
      const ea = input.events[a]!;
      const eb = input.events[b]!;
      const sa = ea.kind === 'sync' ? 0 : 1;
      const sb = eb.kind === 'sync' ? 0 : 1;
      return sa - sb || ea.rank - eb.rank || a - b;
    });

  const oDay: number[] = [];
  const oEv: number[] = [];
  const oCents: number[] = [];
  const oFlags: number[] = [];

  for (const i of order) {
    const e = input.events[i]!;
    if (e.kind === 'sync') {
      if (e.start >= startDay && e.start <= to) {
        oDay.push(e.start);
        oEv.push(i);
        oCents.push(0);
        oFlags.push(OCC_SYNC);
      }
      continue;
    }
    const base = e.sign * e.amountCents;
    const transferFlag = e.kind === 'transfer' ? OCC_TRANSFER : 0;
    const ex = e.exceptions;
    const hasEx = ex.size > 0;
    forEachFire(e.freq, e.start, { from: startDay, to, end: e.end }, (d) => {
      let cents = base;
      let flags = transferFlag;
      if (hasEx) {
        const x = ex.get(d);
        if (x) {
          if (x.skip) flags |= OCC_SKIPPED;
          else if (x.signedCents !== null) {
            cents = x.signedCents;
            flags |= OCC_OVERRIDDEN;
          }
        }
      }
      oDay.push(d);
      oEv.push(i);
      oCents.push(cents);
      oFlags.push(flags);
    });
  }

  // Stable counting sort by day.
  const n = oDay.length;
  const dayIndex = new Int32Array(days + 1);
  for (let k = 0; k < n; k++) dayIndex[oDay[k]! - startDay + 1]!++;
  for (let k = 1; k <= days; k++) dayIndex[k]! += dayIndex[k - 1]!;
  const cursor = dayIndex.slice(0, days);
  const day = new Int32Array(n);
  const event = new Int32Array(n);
  const cents = new Float64Array(n);
  const flags = new Uint8Array(n);
  for (let k = 0; k < n; k++) {
    const slot = cursor[oDay[k]! - startDay]!++;
    day[slot] = oDay[k]!;
    event[slot] = oEv[k]!;
    cents[slot] = oCents[k]!;
    flags[slot] = oFlags[k]!;
  }
  return { n, dayIndex, day, event, cents, flags };
}

/**
 * The walk of a stream with an active loan (see the module comment for the
 * day's steps). Copies the fixed occurrences into a new table with the
 * derived interest occurrences in their places.
 */
function walkWithLoan(input: EngineInput, loan: EngineLoan, startDay: Day, to: Day, fixed: FixedOccurrences): BalanceSeries {
  const days = to - startDay + 1;
  const acc = new LoanAccrual(loan.terms, loan.start, loan.principalCents);
  const derivedFlags = OCC_INTEREST | (acc.flat !== null ? OCC_FLAT : 0);
  const off = acc.flat === null ? loan.offset : null;
  const boundaries = new Set<Day>(loan.terms.ratePeriods.slice(1).map((p) => parseDay(p.from)));

  // At most three derived occurrences a day (start, month end, payout).
  const cap = fixed.n + 3 * days;
  const day = new Int32Array(cap);
  const event = new Int32Array(cap);
  const cents = new Float64Array(cap);
  const flags = new Uint8Array(cap);
  const dayIndex = new Int32Array(days + 1);
  let w = 0;
  const derive = (d: Day, amount: number, extra: number): void => {
    day[w] = d;
    event[w] = loan.eventIndex;
    cents[w] = -amount;
    flags[w] = derivedFlags | extra;
    w++;
  };

  const closes = new Float64Array(days);
  const inPrefix = new Float64Array(days + 1);
  const outPrefix = new Float64Array(days + 1);
  const syncs: SyncRecord[] = [];
  const owedAtBoundary = new Map<Day, number>();
  let payoffDay: Day | null = null;
  let balance = input.seedCents;
  let overflow = false;
  let inSum = 0;
  let outSum = 0;
  let interest = 0;
  for (let i = 0; i < days; i++) {
    const d = startDay + i;
    const hi = fixed.dayIndex[i + 1]!;
    let k = fixed.dayIndex[i]!;
    dayIndex[i] = w;

    // 1. Syncs pin the opening balance; the last one wins.
    if (k < hi && fixed.flags[k]! & OCC_SYNC) {
      let lastSync = k;
      while (lastSync + 1 < hi && fixed.flags[lastSync + 1]! & OCC_SYNC) lastSync++;
      const opening = balance;
      for (; k <= lastSync; k++) {
        const ev = fixed.event[k]!;
        const target = input.events[ev]!.amountCents;
        const won = k === lastSync;
        day[w] = d;
        event[w] = ev;
        cents[w] = won ? target - opening : 0;
        flags[w] = won ? fixed.flags[k]! : fixed.flags[k]! | OCC_SUPERSEDED;
        w++;
        syncs.push({ eventIndex: ev, day: d, target, calculated: opening, drift: target - opening, superseded: !won });
      }
      balance = input.events[fixed.event[lastSync]!]!.amountCents;
    }

    // 2. Start-of-day charge.
    const c1 = acc.chargeAtStartOfDay(d);
    if (c1 !== null) {
      balance -= c1;
      outSum += c1;
      interest += c1;
      derive(d, c1, 0);
    }

    // 3. The day's other occurrences.
    for (; k < hi; k++) {
      const c = fixed.cents[k]!;
      const f = fixed.flags[k]!;
      day[w] = d;
      event[w] = fixed.event[k]!;
      cents[w] = c;
      flags[w] = f;
      w++;
      if (f & OCC_SKIPPED) continue;
      balance += c;
      if (c > 0) inSum += c;
      else outSum -= c;
    }

    // 4. Accrue on what is owed now, less the offset's usable close.
    const owed = balance < 0 ? -balance : 0;
    let usable: number | null = null;
    if (off !== null && d >= off.startDay && d <= off.endDay) {
      const close = off.closes[d - off.startDay];
      if (close !== undefined) usable = offsetUsable(close, off.thresholdCents);
    }
    acc.accrue(d, owed, usable);

    // 5. Month-end charge.
    const c2 = acc.chargeAtEndOfDay(d);
    if (c2 !== null) {
      balance -= c2;
      outSum += c2;
      interest += c2;
      derive(d, c2, 0);
    }

    // 6. Payout interest when step 3 cleared the loan.
    const c3 = acc.payout(d, owed);
    if (c3 !== null) {
      balance -= c3;
      outSum += c3;
      interest += c3;
      derive(d, c3, OCC_PAYOUT);
    }

    // 7. Record.
    if (d > loan.start) {
      if (balance >= 0) payoffDay ??= d;
      else payoffDay = null;
    }
    if (!overflow && !Number.isSafeInteger(balance)) overflow = true;
    closes[i] = balance;
    inPrefix[i + 1] = inSum;
    outPrefix[i + 1] = outSum;
    if (boundaries.has(d + 1)) owedAtBoundary.set(d + 1, (balance < 0 ? -balance : 0) + acc.accruedCents());
  }
  dayIndex[days] = w;

  return {
    seedDay: input.seedDay,
    startDay,
    endDay: to,
    closes,
    occ: { count: w, day: day.subarray(0, w), event: event.subarray(0, w), cents: cents.subarray(0, w), flags: flags.subarray(0, w) },
    dayIndex,
    inPrefix,
    outPrefix,
    syncs,
    overflow,
    loan: {
      payoffDay,
      owedAtBoundary,
      interestCents: interest,
      accruedCents: acc.accruedCents(),
      minimums: minimums(loan.terms, loan.start, loan.principalCents, owedAtBoundary),
      flat: acc.flat,
    },
  };
}

/** Closing balance on `day`, or null before the seed / past the computed range. */
export function balanceOn(s: BalanceSeries, day: Day): number | null {
  if (day < s.startDay || day > s.endDay) return null;
  return s.closes[day - s.startDay]!;
}

/** Opening balance of `day` (the previous close, or the seed on the seed day). */
export function openingOn(s: BalanceSeries, day: Day, seedCents: number): number | null {
  if (day < s.startDay || day > s.endDay) return null;
  if (day === s.startDay) return seedCents;
  return s.closes[day - 1 - s.startDay]!;
}

/** Money in and out over [from, to] (inclusive), clamped to the series. */
export function flowBetween(s: BalanceSeries, from: Day, to: Day): { inCents: number; outCents: number } {
  const a = Math.max(from, s.startDay) - s.startDay;
  const b = Math.min(to, s.endDay) - s.startDay + 1;
  if (b <= a) return { inCents: 0, outCents: 0 };
  return { inCents: s.inPrefix[b]! - s.inPrefix[a]!, outCents: s.outPrefix[b]! - s.outPrefix[a]! };
}

export interface Insights {
  /** Lowest close over the scan window. */
  lowest: { day: Day; cents: number } | null;
  /** First day below the alert threshold (strictly below). */
  alertDay: Day | null;
  /** First day below zero. */
  zeroDay: Day | null;
}

/** Lowest point and runway over [from, to]. */
export function insights(s: BalanceSeries, from: Day, to: Day, alertCents: number): Insights {
  const a = Math.max(from, s.startDay);
  const b = Math.min(to, s.endDay);
  let lowest: Insights['lowest'] = null;
  let alertDay: Day | null = null;
  let zeroDay: Day | null = null;
  for (let d = a; d <= b; d++) {
    const v = s.closes[d - s.startDay]!;
    if (lowest === null || v < lowest.cents) lowest = { day: d, cents: v };
    if (alertDay === null && v < alertCents) alertDay = d;
    if (zeroDay === null && v < 0) zeroDay = d;
  }
  return { lowest, alertDay, zeroDay };
}

// ---------------------------------------------------------------------------
// From wire DTOs to engine input.

export interface StreamPerspective {
  streamId: string;
  seedDate: string;
  seedCents: number;
}

/** How an event looks from one stream: its side's category and sign. */
export interface EventView {
  event: EventDTO;
  /** Category on this stream's side. */
  categoryId: string;
  /** Money in (+1) or out (−1) for this stream. */
  sign: 1 | -1;
  /** The other stream of a transfer, else null. */
  peerStreamId: string | null;
}

export function viewOf(e: EventDTO, streamId: string): EventView {
  if (e.kind === 'transfer') {
    const incoming = e.toStreamId === streamId && e.streamId !== streamId;
    return {
      event: e,
      categoryId: incoming ? (e.toCategoryId ?? e.categoryId) : e.categoryId,
      sign: incoming ? 1 : -1,
      peerStreamId: incoming ? e.streamId : e.toStreamId,
    };
  }
  // A loan is the drawdown of its principal: money out, whatever `direction` says.
  const sign = e.kind === 'loan' ? -1 : e.direction === 'credit' ? 1 : -1;
  return { event: e, categoryId: e.categoryId, sign, peerStreamId: null };
}

export function frequencyOf(e: Pick<EventDTO, 'frequency'>): Frequency {
  return { rule: e.frequency.rule, interval: e.frequency.interval, days: e.frequency.days };
}

export function endOf(e: Pick<EventDTO, 'end'>): EndRule {
  const end = e.end;
  switch (end.mode) {
    case 'never':
      return { mode: 'never' };
    case 'until':
      return { mode: 'until', until: parseDay(end.until) };
    case 'count':
      return { mode: 'count', count: end.count };
  }
}

function dirSign(d: Direction): 1 | -1 {
  return d === 'credit' ? 1 : -1;
}

/**
 * An offset stream's computed series as the loan walk reads it. Compute it
 * through at least the loan stream's `to` (days past its end count as no
 * offset).
 */
export function offsetSeriesOf(s: BalanceSeries, thresholdCents: number): OffsetSeries {
  return { startDay: s.startDay, endDay: s.endDay, closes: s.closes, thresholdCents };
}

/**
 * Engine input for `p.streamId` from its events (and transfers into it).
 * `categories` are this stream's categories (hidden ones mute their events).
 *
 * The first active loan event by rank whose `loan` terms parse and are valid
 * for its start date becomes the input's loan, with `offset` (the series of
 * its offset stream, if linked) applied to reducing-balance loans; any other
 * loan event is a plain once-off debit.
 */
export function engineInputFor(
  p: StreamPerspective,
  events: readonly EventDTO[],
  categories: readonly Pick<CategoryDTO, 'id' | 'hidden'>[],
  offset: OffsetSeries | null = null,
): { input: EngineInput; views: EventView[] } {
  const hidden = new Set(categories.filter((c) => c.hidden).map((c) => c.id));
  const views: EventView[] = [];
  const out: EngineEvent[] = [];
  for (const e of events) {
    if (e.streamId !== p.streamId && e.toStreamId !== p.streamId) continue;
    const v = viewOf(e, p.streamId);
    const exceptions = new Map<Day, EngineException>();
    for (const x of e.exceptions) {
      let signed: number | null = null;
      if (!x.skip && x.amountCents !== null) {
        const sign = e.kind === 'transfer' || e.kind === 'loan' ? v.sign : dirSign(x.direction ?? e.direction);
        signed = sign * x.amountCents;
      }
      exceptions.set(parseDay(x.date), { skip: x.skip, signedCents: signed });
    }
    const isLoan = e.kind === 'loan';
    views.push(v);
    out.push({
      id: e.id,
      kind: e.kind,
      sign: v.sign,
      amountCents: e.amountCents,
      start: parseDay(e.startDate),
      // The drawdown happens once.
      freq: isLoan ? ONCE : frequencyOf(e),
      end: isLoan ? { mode: 'never' } : endOf(e),
      active: e.enabled && !hidden.has(v.categoryId),
      rank: e.position,
      exceptions,
    });
  }
  // Stable rank: position, then creation, then id.
  const idx = out.map((_, i) => i);
  idx.sort((a, b) => {
    const ea = views[a]!.event;
    const eb = views[b]!.event;
    return (
      ea.position - eb.position ||
      (ea.createdAt < eb.createdAt ? -1 : ea.createdAt > eb.createdAt ? 1 : 0) ||
      (ea.id < eb.id ? -1 : ea.id > eb.id ? 1 : 0)
    );
  });
  idx.forEach((i, r) => {
    out[i]!.rank = r;
  });
  return { input: { seedDay: parseDay(p.seedDate), seedCents: p.seedCents, events: out, loan: loanOf(out, views, p.streamId, offset) }, views };
}

/** The stream's active loan: the lowest-ranked active loan event with valid terms. */
function loanOf(events: readonly EngineEvent[], views: readonly EventView[], streamId: string, offset: OffsetSeries | null): EngineLoan | null {
  let best: EngineLoan | null = null;
  let bestRank = Infinity;
  events.forEach((e, i) => {
    const dto = views[i]!.event;
    if (e.kind !== 'loan' || !e.active || e.rank >= bestRank || dto.streamId !== streamId) return;
    // `loan` may be missing on rows from before the column existed.
    const text: string | null | undefined = dto.loan;
    if (text === null || text === undefined) return;
    const parsed = parseLoanTerms(text);
    if (!parsed.ok || validateLoanTerms(parsed.terms, e.start) !== null) return;
    const terms = withLoanDefaults(parsed.terms, e.start);
    best = {
      eventIndex: i,
      terms,
      start: e.start,
      principalCents: e.amountCents,
      offset: terms.interestType === 'flat' ? null : offset,
    };
    bestRank = e.rank;
  });
  return best;
}
