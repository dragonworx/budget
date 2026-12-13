// Loans in the balance engine (spec 002 "Daily walk", spec 004 offsets),
// driven through engineInputFor + computeSeries with real event DTOs.
// Ported from the old server tests loan_walk_test.dart (goldens and engine
// behaviour), loan_offset_test.dart (O1–O10, T1–T4) and the loan cases of
// sync_engine_test.dart. Same numbers, except the sync cases: the old loan
// walk pinned a sync's CLOSE after the day's interest, while this engine pins
// the OPENING balance at the start of the sync's day (the rule every other
// stream already follows), so those expectations are recomputed below.
import { describe, expect, test } from 'bun:test';
import { type Day, daysFromCivil, formatDay, parseDay } from '../../src/shared/dates.ts';
import {
  type BalanceSeries,
  balanceOn,
  computeSeries,
  engineInputFor,
  flowBetween,
  OCC_FLAT,
  OCC_INTEREST,
  OCC_PAYOUT,
  OCC_SYNC,
  type OffsetSeries,
  offsetSeriesOf,
} from '../../src/shared/engine.ts';
import { offsetUsable } from '../../src/shared/loan.ts';
import type { EventDTO } from '../../src/shared/types.ts';

const d = (y: number, m: number, day: number): Day => daysFromCivil(y, m, day);

/** "−1009.03" → −100903, exactly. */
function cents(s: string): number {
  const m = /^(-?)(\d+)(?:\.(\d{1,2}))?$/.exec(s);
  if (!m) throw new Error(`bad amount ${s}`);
  const v = Number(m[2]) * 100 + Number((m[3] ?? '').padEnd(2, '0'));
  return m[1] ? -v : v;
}

function fmt(c: number): string {
  const a = Math.abs(c);
  return `${c < 0 ? '-' : ''}${Math.floor(a / 100)}.${String(a % 100).padStart(2, '0')}`;
}

let seq = 0;
function ev(p: Partial<EventDTO> & Pick<EventDTO, 'startDate'>): EventDTO {
  seq++;
  return {
    id: p.id ?? `e${seq}`,
    streamId: p.streamId ?? 'L',
    kind: p.kind ?? 'standard',
    categoryId: p.categoryId ?? 'c1',
    label: null,
    direction: p.direction ?? 'debit',
    amountCents: p.amountCents ?? 1000,
    startDate: p.startDate,
    frequency: p.frequency ?? { rule: 'once', interval: 1, days: [] },
    end: p.end ?? { mode: 'never' },
    enabled: p.enabled ?? true,
    toStreamId: p.toStreamId ?? null,
    toCategoryId: p.toCategoryId ?? null,
    loan: p.loan ?? null,
    offsetStreamId: p.offsetStreamId ?? null,
    position: p.position ?? seq,
    createdAt: p.createdAt ?? '2021-01-01T00:00:00Z',
    updatedAt: '2021-01-01T00:00:00Z',
    createdBy: null,
    updatedBy: null,
    exceptions: p.exceptions ?? [],
  };
}

interface TermsOpts {
  termMonths?: number;
  interest?: 'reducing' | 'flat';
  freq?: 'weekly' | 'fortnightly' | 'monthly';
  schedule?: 'monthly' | 'onRepaymentDates';
  chargeDay?: 'anniversary' | 'monthEnd' | number;
  dayCount?: '365' | 'actual';
  more?: [string, string][];
  first?: string;
}

/** loan_walk_test.dart `terms`: simple mode unless there are rate changes. */
function terms(start: string, rate: string, o: TermsOpts = {}): Record<string, unknown> {
  const interest = o.interest ?? 'reducing';
  const more = o.more ?? [];
  return {
    v: 1,
    mode: more.length === 0 ? 'simple' : 'advanced',
    interestType: interest,
    termMonths: o.termMonths ?? 360,
    repaymentFrequency: o.freq ?? 'monthly',
    ...(o.first !== undefined ? { firstRepaymentDate: o.first } : {}),
    ...(o.schedule !== undefined ? { chargeSchedule: o.schedule } : {}),
    ...(o.chargeDay !== undefined ? { chargeDay: o.chargeDay } : {}),
    ...(interest !== 'flat' ? { dayCount: o.dayCount ?? '365' } : {}),
    ratePeriods: [{ from: start, ratePct: rate }, ...more.map(([from, r]) => ({ from, ratePct: r, type: 'variable' }))],
  };
}

function loanEvent(start: string, amount: string, t: Record<string, unknown>, o: { enabled?: boolean; hidden?: boolean; id?: string } = {}): EventDTO {
  return ev({
    id: o.id ?? 'loan',
    kind: 'loan',
    direction: 'debit',
    amountCents: cents(amount),
    startDate: start,
    enabled: o.enabled ?? true,
    categoryId: o.hidden ? 'hid' : 'c1',
    loan: JSON.stringify(t),
    position: 0,
    createdAt: '2020-01-01T00:00:00Z',
  });
}

const credit = (id: string, amount: string, start: string) => ev({ id, direction: 'credit', amountCents: cents(amount), startDate: start });
const debit = (id: string, amount: string, start: string) => ev({ id, direction: 'debit', amountCents: cents(amount), startDate: start });
const monthly = (amount: string, first: string, count: number, id = 'repay') =>
  ev({ id, direction: 'credit', amountCents: cents(amount), startDate: first, frequency: { rule: 'monthly', interval: 1, days: [] }, end: { mode: 'count', count } });
const fortnightly = (amount: string, first: string, count: number) =>
  ev({ id: 'repay', direction: 'credit', amountCents: cents(amount), startDate: first, frequency: { rule: 'weekly', interval: 2, days: [] }, end: { mode: 'count', count } });
const sync = (id: string, balance: string, day: string) => ev({ id, kind: 'sync', direction: 'credit', amountCents: cents(balance), startDate: day });

const CATS = [
  { id: 'c1', hidden: false },
  { id: 'hid', hidden: true },
];

/** The loan stream 'L' (seeded at the first loan event's start, at 0 unless given) through `until`. */
function walk(events: EventDTO[], until: string, o: { seed?: string; seedCents?: number; offset?: OffsetSeries | null } = {}) {
  const seed = o.seed ?? events.find((e) => e.kind === 'loan')!.startDate;
  const { input, views } = engineInputFor({ streamId: 'L', seedDate: seed, seedCents: o.seedCents ?? 0 }, events, CATS, o.offset ?? null);
  const series = computeSeries(input, parseDay(until));
  return { series, ids: views.map((v) => v.event.id), input };
}

interface Charge {
  day: Day;
  amount: number;
  payout: boolean;
  flat: boolean;
}

function charges(s: BalanceSeries): Charge[] {
  const out: Charge[] = [];
  for (let k = 0; k < s.occ.count; k++) {
    const f = s.occ.flags[k]!;
    if (f & OCC_INTEREST) out.push({ day: s.occ.day[k]!, amount: -s.occ.cents[k]!, payout: (f & OCC_PAYOUT) !== 0, flat: (f & OCC_FLAT) !== 0 });
  }
  return out;
}

const amounts = (s: BalanceSeries, n = 3) => charges(s).slice(0, n).map((c) => fmt(c.amount));
const shown = (s: BalanceSeries) => charges(s).map((c) => `${formatDay(c.day)} ${fmt(c.amount)}`);
const total = (s: BalanceSeries) => charges(s).reduce((a, c) => a + c.amount, 0);
const closeOn = (s: BalanceSeries, day: string) => balanceOn(s, parseDay(day));

/** The ids of a day's occurrences in order, derived ones as 'interest'. */
function dayOrder(r: { series: BalanceSeries; ids: string[] }, day: string): string[] {
  const s = r.series;
  const i = parseDay(day) - s.startDay;
  const out: string[] = [];
  for (let k = s.dayIndex[i]!; k < s.dayIndex[i + 1]!; k++) out.push(s.occ.flags[k]! & OCC_INTEREST ? 'interest' : r.ids[s.occ.event[k]!]!);
  return out;
}

// ---------------------------------------------------------------------------

describe('goldens', () => {
  test('G1 monthEnd 365 and G1b actual leap year', () => {
    const r = walk([loanEvent('2027-01-01', '1000', terms('2027-01-01', '3.65', { chargeDay: 'monthEnd' }))], '2027-03-31').series;
    expect(amounts(r)).toEqual(['3.10', '2.81', '3.12']);
    expect(charges(r).map((c) => formatDay(c.day))).toEqual(['2027-01-31', '2027-02-28', '2027-03-31']);
    expect(closeOn(r, '2027-03-31')).toBe(cents('-1009.03'));
    const r2 = walk(
      [loanEvent('2028-01-01', '1000', terms('2028-01-01', '3.66', { chargeDay: 'monthEnd', dayCount: 'actual' }))],
      '2028-03-31',
    ).series;
    expect(amounts(r2)).toEqual(['3.10', '2.91', '3.12']);
    expect(closeOn(r2, '2028-03-31')).toBe(cents('-1009.13'));
  });

  test('G2 personal loan, anniversary, 12 repayments', () => {
    const r = walk([loanEvent('2027-01-15', '10000', terms('2027-01-15', '12', { termMonths: 12 })), monthly('888.49', '2027-02-15', 12)], '2028-06-30').series;
    expect(amounts(r)).toEqual(['101.92', '84.81', '85.71']);
    const last = charges(r).at(-1)!;
    expect(fmt(last.amount)).toBe('8.93');
    expect(formatDay(last.day)).toBe('2028-01-15');
    expect(total(r)).toBe(cents('658.91'));
    expect(closeOn(r, '2028-01-15')).toBe(cents('2.97'));
    expect(r.loan!.payoffDay).toBe(d(2028, 1, 15));
    expect(closeOn(r, '2027-02-15')).toBe(cents('-9213.43'));
    expect(r.loan!.interestCents).toBe(cents('658.91'));
    expect(r.loan!.minimums.map((m) => m.amountCents)).toEqual([cents('888.49')]);
  });

  test('G3 mortgage: monthly 365 / actual, fortnightly', () => {
    const end = '2057-01-15';
    const r = walk([loanEvent('2027-01-15', '500000', terms('2027-01-15', '6')), monthly('2997.76', '2027-02-15', 360)], end).series;
    expect(charges(r)[0]!.amount).toBe(cents('2547.95'));
    expect(closeOn(r, end)).toBe(cents('-1030.45'));
    expect(total(r)).toBe(cents('580224.05'));
    expect(r.loan!.payoffDay).toBeNull();
    const ra = walk([loanEvent('2027-01-15', '500000', terms('2027-01-15', '6', { dayCount: 'actual' })), monthly('2997.76', '2027-02-15', 360)], end).series;
    expect(closeOn(ra, end)).toBe(cents('358.83'));
    expect(total(ra)).toBe(cents('578834.77'));
    // Fortnightly 1,383.59 from 2027-01-29 through 2057-01-15.
    const rf = walk([loanEvent('2027-01-15', '500000', terms('2027-01-15', '6', { freq: 'fortnightly' })), fortnightly('1383.59', '2027-01-29', 783)], end).series;
    expect(rf.loan!.payoffDay).toBe(d(2056, 9, 15));
    expect(total(rf)).toBe(cents('569896.50'));
    expect(amounts(rf, 2)).toEqual(['2543.40', '2295.79']);
  });

  test('G4 rate change: B at the boundary and the new minimum', () => {
    const t = terms('2027-03-01', '5.50', { more: [['2029-03-01', '6.50']] });
    const r = walk([loanEvent('2027-03-01', '300000', t), monthly('1703.37', '2027-04-01', 23)], '2029-03-01').series;
    expect(closeOn(r, '2029-02-28')).toBe(cents('-292213.69'));
    expect(charges(r).at(-1)!.amount).toBe(cents('1232.90'));
    expect(r.loan!.owedAtBoundary.get(d(2029, 3, 1))).toBe(cents('293446.59'));
    const mins = r.loan!.minimums;
    expect(mins[0]!.amountCents).toBe(cents('1703.37'));
    expect(mins[1]!.amountCents).toBe(cents('1898.65'));
    expect(mins[1]!.reason).toBe('rateChange');
    expect(mins[1]!.from).toBe(d(2029, 3, 1));
  });

  test('G5 on repayment dates, fortnightly; G7 charge day 1', () => {
    const r = walk(
      [loanEvent('2027-01-01', '1000', terms('2027-01-01', '3.65', { freq: 'fortnightly', schedule: 'onRepaymentDates' }))],
      '2027-02-12',
    ).series;
    expect(amounts(r)).toEqual(['1.40', '1.40', '1.40']);
    expect(closeOn(r, '2027-02-12')).toBe(cents('-1004.20'));
    const r7 = walk([loanEvent('2027-01-15', '1000', terms('2027-01-15', '3.65', { chargeDay: 1 }))], '2027-03-01').series;
    expect(amounts(r7, 2)).toEqual(['1.70', '2.80']);
    expect(closeOn(r7, '2027-03-01')).toBe(cents('-1004.50'));
  });

  test('G6 fortnightly charged on repayment dates', () => {
    const r = walk(
      [
        loanEvent('2027-01-15', '500000', terms('2027-01-15', '6', { freq: 'fortnightly', schedule: 'onRepaymentDates' })),
        fortnightly('1383.59', '2027-01-29', 782),
      ],
      '2057-01-15',
    ).series;
    expect(amounts(r)).toEqual(['1150.68', '1150.15', '1149.61']);
    expect(r.loan!.payoffDay).toBe(d(2056, 10, 13));
    expect(total(r)).toBe(cents('572459.28'));
  });

  test('F1 flat monthly, F3 early payoff without rebate', () => {
    const t = terms('2027-01-15', '10', { termMonths: 24, interest: 'flat' });
    const r = walk([loanEvent('2027-01-15', '10000', t), monthly('500', '2027-02-15', 24)], '2029-06-01').series;
    const cs = charges(r);
    expect(cs).toHaveLength(24);
    expect(cs[0]!.amount).toBe(cents('83.33'));
    expect(cs[0]!.flat).toBe(true);
    expect(cs.at(-1)!.amount).toBe(cents('83.41'));
    expect(closeOn(r, '2029-01-15')).toBe(0);
    expect(r.loan!.payoffDay).toBe(d(2029, 1, 15));
    expect(total(r)).toBe(cents('2000'));
    expect(r.loan!.flat!.repaymentCents).toBe(cents('500'));

    const r3 = walk(
      [loanEvent('2027-01-15', '10000', t), monthly('500', '2027-02-15', 12), credit('clear', '4999.96', '2028-02-01'), credit('rest', '1000.04', '2028-02-02')],
      '2029-06-01',
    ).series;
    expect(closeOn(r3, '2028-01-31')).toBe(cents('-4999.96'));
    const p = charges(r3).find((c) => c.payout)!;
    expect(formatDay(p.day)).toBe('2028-02-01');
    expect(p.amount).toBe(cents('1000.04'));
    expect(p.flat).toBe(true);
    expect(closeOn(r3, '2028-02-01')).toBe(cents('-1000.04'));
    expect(r3.loan!.payoffDay).toBe(d(2028, 2, 2));
    expect(total(r3)).toBe(cents('2000'));
  });
});

describe('engine behaviour', () => {
  // 3.65 % / 365: one cent a day per $100 owed. Charged at month end.
  const t = () => terms('2027-01-01', '3.65', { chargeDay: 'monthEnd', termMonths: 12 });

  test('only an active loan with valid terms accrues', () => {
    const { series, input } = walk([loanEvent('2027-01-01', '1000', t())], '2027-01-31');
    expect(closeOn(series, '2027-01-31')).toBe(cents('-1003.10'));
    expect(input.loan).not.toBeNull();
    // The drawdown, then one derived interest occurrence of the loan event.
    expect(series.occ.count).toBe(2);
    expect(series.occ.event[1]).toBe(input.loan!.eventIndex);
    expect(series.occ.day[1]).toBe(d(2027, 1, 31));
    expect(series.occ.cents[1]).toBe(-310);
    expect(series.occ.flags[1]).toBe(OCC_INTEREST);
    // Interest counts as money out.
    expect(flowBetween(series, d(2027, 1, 1), d(2027, 1, 31))).toEqual({ inCents: 0, outCents: 1000_00 + 310 });

    for (const off of [loanEvent('2027-01-01', '1000', t(), { enabled: false }), loanEvent('2027-01-01', '1000', t(), { hidden: true })]) {
      const x = walk([off], '2027-02-28');
      expect(closeOn(x.series, '2027-02-28')).toBe(0);
      expect(x.series.occ.count).toBe(0);
      expect(x.series.loan).toBeNull();
    }
    // Terms that do not parse or validate: a plain once-off debit.
    const bad = ev({ ...loanEvent('2027-01-01', '1000', t()), loan: '{"v":2}' });
    const plain = walk([bad], '2027-02-28');
    expect(plain.input.loan).toBeNull();
    expect(closeOn(plain.series, '2027-02-28')).toBe(cents('-1000'));
    expect(plain.series.loan).toBeNull();
    const wrongStart = loanEvent('2027-01-02', '1000', t());
    expect(walk([wrongStart], '2027-02-28').input.loan).toBeNull();
  });

  test('a second loan event is a plain debit', () => {
    const r = walk([loanEvent('2027-01-01', '1000', t()), { ...loanEvent('2027-01-01', '500', t(), { id: 'loan2' }), position: 5 }], '2027-01-31');
    expect(r.input.loan!.eventIndex).toBe(0);
    // Interest on the whole 1,500 owed (one charge, of the first loan).
    expect(shown(r.series)).toEqual(['2027-01-31 4.65']);
    expect(closeOn(r.series, '2027-01-31')).toBe(cents('-1504.65'));
  });

  test('a fee accrues from its day; an extra repayment cuts interest', () => {
    const base = walk([loanEvent('2027-01-01', '1000', t())], '2027-01-31').series;
    expect(amounts(base)).toEqual(['3.10']);
    // $100 fee on 21 Jan: 11 days (21..31) on 1,100 → +0.11.
    expect(amounts(walk([loanEvent('2027-01-01', '1000', t()), debit('fee', '100', '2027-01-21')], '2027-01-31').series)).toEqual(['3.21']);
    expect(amounts(walk([loanEvent('2027-01-01', '1000', t()), credit('extra', '500', '2027-01-21')], '2027-01-31').series)).toEqual(['2.55']);
    // A redraw (debit) raises it like the fee.
    expect(amounts(walk([loanEvent('2027-01-01', '1000', t()), debit('redraw', '100', '2027-01-21')], '2027-01-31').series)).toEqual(['3.21']);
  });

  test('payoff stops interest with a payout; negative again restarts', () => {
    const r = walk(
      [loanEvent('2027-01-01', '1000', t()), credit('payoff', '1000', '2027-01-11'), debit('fee', '100', '2027-02-01')],
      '2027-02-28',
    ).series;
    // 10 days (1..10) on 1,000 = 1.00, charged on payoff day.
    const cs = charges(r);
    expect(cs[0]!.payout).toBe(true);
    expect(formatDay(cs[0]!.day)).toBe('2027-01-11');
    expect(cs[0]!.amount).toBe(cents('1.00'));
    expect(closeOn(r, '2027-01-11')).toBe(cents('-1.00'));
    // Owing 1.00 from 11 Jan to 31 Jan accrues 21 × 0.0001 → 0.00: no
    // charge; then the fee restarts interest: 28 × 101 × 0.0001 = 0.28.
    const feb = cs.filter((c) => c.day >= d(2027, 2, 1));
    expect(feb.map((c) => fmt(c.amount))).toEqual(['0.28']);
    expect(r.loan!.payoffDay).toBeNull();
    const clear = walk([loanEvent('2027-01-01', '1000', t()), credit('payoff', '1001', '2027-01-11')], '2027-03-31').series;
    expect(clear.loan!.payoffDay).toBe(d(2027, 1, 11));
    expect(charges(clear)).toHaveLength(1);
    expect(closeOn(clear, '2027-03-31')).toBe(0);
  });

  test('derived ordering: start-of-day charges before the day, monthEnd after', () => {
    const r = walk([loanEvent('2027-01-15', '10000', terms('2027-01-15', '12', { termMonths: 12 })), monthly('888.49', '2027-02-15', 12)], '2027-02-15');
    expect(dayOrder(r, '2027-02-15')).toEqual(['interest', 'repay']);
    expect(dayOrder(r, '2027-01-15')).toEqual(['loan']);
    const me = walk([loanEvent('2027-01-01', '1000', t()), credit('pay', '10', '2027-01-31')], '2027-01-31');
    expect(dayOrder(me, '2027-01-31')).toEqual(['pay', 'interest']);
  });

  test('a seed before the loan start gives the same balances from the start', () => {
    // (Replaces the old "window starting mid-loan" test: this engine has no window.)
    const events = [loanEvent('2027-01-15', '10000', terms('2027-01-15', '12', { termMonths: 12 })), monthly('888.49', '2027-02-15', 12)];
    const atStart = walk(events, '2027-12-31').series;
    const early = walk(events, '2027-12-31', { seed: '2027-01-01' }).series;
    for (let day = d(2027, 1, 15); day <= d(2027, 12, 31); day++) expect(balanceOn(early, day)).toBe(balanceOn(atStart, day));
    expect(closeOn(early, '2027-01-14')).toBe(0);
    expect(charges(early)).toEqual(charges(atStart));
    expect(early.loan!.payoffDay).toBe(atStart.loan!.payoffDay);
  });

  test('no interest before the loan starts, even when the stream is negative', () => {
    const r = walk([debit('spend', '500', '2027-01-01'), loanEvent('2027-01-15', '1000', terms('2027-01-15', '3.65', { chargeDay: 'monthEnd' }))], '2027-01-31', {
      seed: '2027-01-01',
    }).series;
    // 17 days (15..31) on 1,500.
    expect(shown(r)).toEqual(['2027-01-31 2.55']);
  });

  test('a later seed walks from the seed balance', () => {
    // Seeded mid-loan with what was owed: interest from the seed on.
    const r = walk([loanEvent('2027-01-01', '1000', t())], '2027-02-28', { seed: '2027-02-01', seedCents: cents('-1003.10') }).series;
    // 28 days on 1,003.10 at 0.0001 a day = 2.80868.
    expect(shown(r)).toEqual(['2027-02-28 2.81']);
  });

  test('flat: instalments due before a later seed are not part of a payout', () => {
    const t2 = terms('2027-01-15', '10', { termMonths: 24, interest: 'flat' });
    // Seeded on 2028-01-20 owing 1,000; cleared the same day.
    const r = walk([loanEvent('2027-01-15', '10000', t2), credit('clear', '1000', '2028-01-20')], '2028-03-01', {
      seed: '2028-01-20',
      seedCents: cents('-1000'),
    }).series;
    // 12 instalments remained (11 × 83.33 + 83.41): the payout, no rebate.
    expect(charges(r).map((c) => [formatDay(c.day), fmt(c.amount), c.payout])).toEqual([['2028-01-20', '1000.04', true]]);
  });

  test('an empty range has no loan outcome', () => {
    const { input } = walk([loanEvent('2027-01-01', '1000', t())], '2027-01-31');
    expect(computeSeries(input, input.seedDay - 1).loan).toBeNull();
  });

  test('a long loan walk stays fast', () => {
    const events = [loanEvent('2027-01-15', '500000', terms('2027-01-15', '6', { dayCount: 'actual' })), monthly('2997.76', '2027-02-15', 360)];
    for (let i = 0; i < 20; i++) events.push(ev({ startDate: '2027-01-15', amountCents: 100 + i, frequency: { rule: 'daily', interval: 1, days: [] } }));
    const t0 = performance.now();
    const r = walk(events, '2160-01-01').series;
    const ms = performance.now() - t0;
    expect(r.occ.count).toBeGreaterThan(900_000);
    expect(ms).toBeLessThan(2500);
  });
});

describe('syncs on a loan stream (start-of-day rule)', () => {
  // sync_engine_test.dart "loan stream": $1,000 at 3.65 % / 365 (0.10 a day),
  // charged at month end, drawn 2027-01-01, seeded that day at 0.
  const loan = (interest: 'reducing' | 'flat' = 'reducing') =>
    loanEvent('2027-01-01', '1000', terms('2027-01-01', '3.65', interest === 'flat' ? { termMonths: 12, interest } : { termMonths: 12, chargeDay: 'monthEnd' }));
  const chargeOn = (s: BalanceSeries, day: string) => fmt(charges(s).filter((c) => c.day === parseDay(day)).reduce((a, c) => a + c.amount, 0));

  test('accrual: owed before the sync day, the pinned owed from it', () => {
    const base = walk([loan()], '2027-01-31').series;
    const r = walk([loan(), sync('s1', '-500', '2027-01-15')], '2027-01-31').series;
    expect(chargeOn(base, '2027-01-31')).toBe('3.10');
    // Old (close pinned): 15 days on 1,000 + 16 on 500 = 2.30. Now the
    // opening of 15 Jan is pinned: 14 days on 1,000 + 17 on 500 = 2.25.
    expect(chargeOn(r, '2027-01-31')).toBe('2.25');
    expect(r.syncs).toHaveLength(1);
    expect(r.syncs[0]!.calculated).toBe(cents('-1000'));
    expect(closeOn(r, '2027-01-15')).toBe(cents('-500'));
  });

  test('a sync on a charge day: the month-end interest follows it', () => {
    const r = walk([loan(), sync('s1', '-900', '2027-01-31')], '2027-01-31');
    // Old: interest 3.10 posted, then the close pinned to −900 (drift 103.10).
    // Now: the opening is −900 (drift 100 from the 30 Jan close), then the
    // month-end charge: 30 days on 1,000 + 1 on 900 = 3.09.
    expect(chargeOn(r.series, '2027-01-31')).toBe('3.09');
    expect(closeOn(r.series, '2027-01-31')).toBe(cents('-903.09'));
    expect(r.series.syncs[0]).toMatchObject({ calculated: cents('-1000'), drift: cents('100'), superseded: false });
    expect(dayOrder(r, '2027-01-31')).toEqual(['s1', 'interest']);
    const i = d(2027, 1, 31) - r.series.startDay;
    expect(r.series.occ.flags[r.series.dayIndex[i]!]! & OCC_SYNC).toBeTruthy();
  });

  test('a sync to zero; a negative sync re-borrows', () => {
    // Old: a sync to 0 on the month-end charge day paid the loan off. Now the
    // month's interest (30 days, 3.00) is charged after the pinned opening,
    // so 3.00 is owed from 31 Jan (and accrues 0.84 ¢ in February → 0.01).
    const paid = walk([loan(), sync('z', '0', '2027-01-31')], '2027-02-28').series;
    expect(chargeOn(paid, '2027-01-31')).toBe('3.00');
    expect(closeOn(paid, '2027-01-31')).toBe(cents('-3.00'));
    expect(chargeOn(paid, '2027-02-28')).toBe('0.01');
    expect(paid.loan!.payoffDay).toBeNull();
    // Mid-month: nothing is owed from the start of the sync day, so the
    // interest accrued before it (1–9 Feb on 1,003.10 = 0.90279) is the
    // payout that day (old: 1–10 Feb, 1.00, paid out on 11 Feb).
    const mid = walk([loan(), sync('z', '0', '2027-02-10')], '2027-02-12').series;
    const payout = charges(mid).filter((c) => c.payout);
    expect(payout.map((c) => [formatDay(c.day), fmt(c.amount)])).toEqual([['2027-02-10', '0.90']]);
    const again = walk([loan(), sync('z', '0', '2027-01-31'), sync('n', '-300', '2027-03-01')], '2027-03-31').series;
    expect(again.loan!.payoffDay).toBeNull();
    // March accrues on 300 for 1–31 Mar (31 days; old: 2–31 Mar, 0.90).
    expect(chargeOn(again, '2027-03-31')).toBe('0.93');
  });

  test('a flat loan keeps its instalment schedule through a sync', () => {
    const base = walk([loan('flat')], '2027-04-30').series;
    const r = walk([loan('flat'), sync('s', '-800', '2027-02-15')], '2027-04-30').series;
    expect(charges(r)).toEqual(charges(base));
    expect(amounts(r)).toEqual(['3.04', '3.04', '3.04']);
    expect(closeOn(r, '2027-02-15')).toBe(cents('-800'));
  });

  test("an offset stream's sync changes the loan's interest from that day", () => {
    const janInterest = (offsetEvents: EventDTO[]) => {
      const own = engineInputFor({ streamId: 'off', seedDate: '2027-01-01', seedCents: cents('400') }, offsetEvents, CATS).input;
      const offset = offsetSeriesOf(computeSeries(own, d(2027, 1, 31)), 0);
      return shown(walk([loan()], '2027-01-31', { offset }).series).join(',');
    };
    // 600 owed net of a 400 offset: 31 × 0.06 = 1.86.
    expect(janInterest([])).toBe('2027-01-31 1.86');
    // The offset synced to 0 on 16 Jan: 15 × 0.06 + 16 × 0.10 = 2.50.
    expect(janInterest([{ ...sync('os', '0', '2027-01-16'), streamId: 'off' }])).toBe('2027-01-31 2.50');
  });
});

// ---------------------------------------------------------------------------
// Spec 004: offsets. Loan $100,000 drawn 2027-01-01, 3.65 % / 365, monthEnd
// (one cent a day per $100 owed); offset stream seeded 2027-01-01 at
// $40,000, threshold 0.

describe('offset goldens', () => {
  const S = '2027-01-01';
  const loanT = (o: { schedule?: 'onRepaymentDates'; freq?: 'fortnightly'; first?: string } = {}) =>
    terms(S, '3.65', { chargeDay: o.schedule === undefined ? 'monthEnd' : undefined, schedule: o.schedule, freq: o.freq, first: o.first });

  interface OffsetOpts {
    seed?: string;
    seedDate?: string;
    threshold?: string;
    events?: EventDTO[];
  }

  /** The offset stream 'off''s series through `to`, as the loan reads it. */
  function offset(to: string, o: OffsetOpts = {}): OffsetSeries {
    const { input } = engineInputFor(
      { streamId: 'off', seedDate: o.seedDate ?? S, seedCents: cents(o.seed ?? '40000') },
      o.events ?? [],
      [{ id: 'oc', hidden: false }],
    );
    return offsetSeriesOf(computeSeries(input, parseDay(to)), cents(o.threshold ?? '0'));
  }

  function run(o: { loanEvents?: EventDTO[]; offset?: OffsetOpts | null; to?: string } = {}): BalanceSeries {
    const to = o.to ?? '2027-01-31';
    const events = o.loanEvents ?? [loanEvent(S, '100000', loanT())];
    return walk(events, to, { offset: o.offset === undefined || o.offset === null ? null : offset(to, o.offset) }).series;
  }

  test('O1 no offset: 310.00', () => {
    expect(shown(run())).toEqual(['2027-01-31 310.00']);
  });

  test('O2 linked: Jan 186.00, Feb 168.52', () => {
    expect(shown(run({ offset: {}, to: '2027-02-28' }))).toEqual(['2027-01-31 186.00', '2027-02-28 168.52']);
  });

  test('O3 threshold 10,000: 217.00', () => {
    expect(shown(run({ offset: { threshold: '10000' } }))).toEqual(['2027-01-31 217.00']);
  });

  test('O4 offset above owed: no interest occurrence', () => {
    const r = run({ offset: { seed: '150000' } });
    expect(shown(r)).toEqual([]);
    expect(closeOn(r, '2027-01-31')).toBe(cents('-100000'));
  });

  test('O5 same-day transfer offset → loan: base stays 60,000', () => {
    const xfer = ev({
      id: 'xfer',
      kind: 'transfer',
      streamId: 'off',
      categoryId: 'oc',
      toStreamId: 'L',
      toCategoryId: 'c1',
      amountCents: cents('2000'),
      startDate: '2027-01-15',
    });
    expect(shown(run({ loanEvents: [loanEvent(S, '100000', loanT()), xfer], offset: { events: [xfer] } }))).toEqual(['2027-01-31 186.00']);
  });

  test('O6 same-day deposit into the offset: 177.50', () => {
    const salary = ev({ id: 'salary', streamId: 'off', categoryId: 'oc', direction: 'credit', amountCents: cents('5000'), startDate: '2027-01-15' });
    expect(shown(run({ offset: { events: [salary] } }))).toEqual(['2027-01-31 177.50']);
  });

  test('O7 negative offset never offsets (threshold 0 and -1,000)', () => {
    expect(shown(run({ offset: { seed: '-500' } }))).toEqual(['2027-01-31 310.00']);
    expect(shown(run({ offset: { seed: '-500', threshold: '-1000' } }))).toEqual(['2027-01-31 310.00']);
  });

  test('T1–T4 threshold goldens through the engine', () => {
    const cases: [string, string, string][] = [
      ['40000', '10000', '217.00'],
      ['40000', '0', '186.00'],
      ['40000', '-1000', '186.00'],
      ['-500', '-1000', '310.00'],
    ];
    for (const [seed, threshold, want] of cases) expect(shown(run({ offset: { seed, threshold } }))).toEqual([`2027-01-31 ${want}`]);
  });

  test('O8 offset seeded 2027-01-11: 226.00', () => {
    expect(shown(run({ offset: { seedDate: '2027-01-11' } }))).toEqual(['2027-01-31 226.00']);
  });

  test('O9 offsetApplies false: same as no offset for that period', () => {
    const periods = (second: boolean) => ({
      v: 1,
      mode: 'advanced',
      interestType: 'reducing',
      termMonths: 360,
      repaymentFrequency: 'monthly',
      chargeDay: 'monthEnd',
      dayCount: '365',
      ratePeriods: [
        { from: '2027-01-01', ratePct: '3.65', type: 'fixed', offsetApplies: false },
        { from: '2027-02-01', ratePct: '3.65', type: 'variable', offsetApplies: second },
      ],
    });
    // Jan: no offset (310.00); Feb: (100,310 − 40,000) × 0.0001 × 28.
    const r = run({ loanEvents: [loanEvent(S, '100000', periods(true))], offset: {}, to: '2027-02-28' });
    expect(shown(r)).toEqual(['2027-01-31 310.00', '2027-02-28 168.87']);
    const none = run({ loanEvents: [loanEvent(S, '100000', periods(false))], offset: {}, to: '2027-02-28' });
    expect(shown(none)).toEqual(shown(run({ to: '2027-02-28' })));
  });

  test('O10 charged on repayment dates: first charge 84.00', () => {
    const r = run({
      loanEvents: [loanEvent(S, '100000', loanT({ schedule: 'onRepaymentDates', freq: 'fortnightly', first: '2027-01-15' }))],
      offset: {},
      to: '2027-01-20',
    });
    expect(shown(r)).toEqual(['2027-01-15 84.00']);
  });

  test('the usable offset: max(0, close − max(0, threshold)); outside its series none', () => {
    const salary = ev({ id: 'salary', streamId: 'off', categoryId: 'oc', direction: 'credit', amountCents: cents('5000'), startDate: '2027-01-15' });
    const o = offset('2027-01-20', { events: [salary] });
    const usable = (day: string) => offsetUsable(o.closes[parseDay(day) - o.startDay]!, o.thresholdCents);
    expect(usable('2027-01-14')).toBe(cents('40000'));
    expect(usable('2027-01-15')).toBe(cents('45000'));
    // Past the offset series' end: no offset (the loan walks on to 31 Jan).
    const short = walk([loanEvent(S, '100000', loanT())], '2027-01-31', { offset: offset('2027-01-20') }).series;
    // 20 days on 60,000 + 11 on 100,000.
    expect(shown(short)).toEqual(['2027-01-31 230.00']);
  });

  test('flat loans ignore offsets', () => {
    const flat = loanEvent(S, '10000', terms(S, '10', { termMonths: 24, interest: 'flat' }));
    const r = walk([flat], '2027-03-01', { offset: offset('2027-03-01') });
    expect(r.input.loan!.offset).toBeNull();
    expect(shown(r.series)).toEqual(shown(walk([flat], '2027-03-01').series));
  });

  test('benefit: G3 mortgage with a constant 50,000 offset', () => {
    const g3 = '2027-01-15';
    // G3's fortnightly inputs (the monthly ones never pay off).
    const events = [loanEvent(g3, '500000', terms(g3, '6', { freq: 'fortnightly' })), fortnightly('1383.59', '2027-01-29', 783)];
    const end = '2060-01-01';
    const without = walk(events, end).series;
    const withOff = walk(events, end, { offset: offset(end, { seed: '50000' }) }).series;
    // G3 unchanged without the link.
    expect(charges(without)[0]!.amount).toBe(cents('2543.40'));
    expect(without.loan!.payoffDay).toBe(d(2056, 9, 15));
    expect(withOff.loan!.interestCents).toBeLessThan(without.loan!.interestCents);
    expect(withOff.loan!.payoffDay!).toBeLessThan(without.loan!.payoffDay!);
  });
});
