// The loan maths (src/shared/loan.ts), ported from the old Dart budget_loan
// package tests: goldens G1–G7 and F1–F3 (spec 002, golden_test.dart), the
// terms rules (terms_test.dart) and the offset maths and threshold goldens
// T1–T4 (spec 004, offset_test.dart). Expected numbers are the Dart ones;
// messages were reworded for people, so failures assert on the path.
import { describe, expect, test } from 'bun:test';
import { type Day, daysFromCivil, formatDay } from '../../src/shared/dates.ts';
import {
  amortisedMonthly,
  equivalentReducingRate,
  firstRepayment,
  flatPlan,
  interestOnlyMonthly,
  isRepaymentDate,
  LoanAccrual,
  type LoanTerms,
  loanTermEnd,
  minimums,
  monthsRemaining,
  offsetThresholdUsed,
  offsetUsable,
  parseLoanTerms,
  periodOn,
  perFrequency,
  rateUnits,
  repaymentDates,
  validateLoanTerms,
  withLoanDefaults,
} from '../../src/shared/loan.ts';

const d = (y: number, m: number, day: number): Day => daysFromCivil(y, m, day);

/** "−1009.03" → −100903, exactly. */
function cents(s: string): number {
  const m = /^(-?)(\d+)(?:\.(\d{1,2}))?$/.exec(s);
  if (!m) throw new Error(`bad amount ${s}`);
  const v = Number(m[2]) * 100 + Number((m[3] ?? '').padEnd(2, '0'));
  return m[1] ? -v : v;
}

/** 310 → "3.10" */
function fmt(c: number): string {
  const a = Math.abs(c);
  return `${c < 0 ? '-' : ''}${Math.floor(a / 100)}.${String(a % 100).padStart(2, '0')}`;
}

function parsed(json: unknown): LoanTerms {
  const r = parseLoanTerms(json);
  if (!r.ok) throw new Error(`${r.issue.path}: ${r.issue.message}`);
  return r.terms;
}

interface TermsOpts {
  termMonths?: number;
  mode?: 'simple' | 'advanced';
  interest?: 'reducing' | 'flat';
  freq?: 'weekly' | 'fortnightly' | 'monthly';
  schedule?: 'monthly' | 'onRepaymentDates';
  chargeDay?: 'anniversary' | 'monthEnd' | number;
  dayCount?: '365' | 'actual';
  more?: [Day, string][];
  first?: Day;
}

/** sim.dart `terms`: parsed and validated for `start`. */
function terms(start: Day, rate: string, o: TermsOpts = {}): LoanTerms {
  const interest = o.interest ?? 'reducing';
  const t = parsed({
    v: 1,
    mode: o.mode ?? 'advanced',
    interestType: interest,
    termMonths: o.termMonths ?? 360,
    repaymentFrequency: o.freq ?? 'monthly',
    ...(o.first !== undefined ? { firstRepaymentDate: formatDay(o.first) } : {}),
    ...(o.schedule !== undefined ? { chargeSchedule: o.schedule } : {}),
    ...(o.chargeDay !== undefined ? { chargeDay: o.chargeDay } : {}),
    ...(interest !== 'flat' ? { dayCount: o.dayCount ?? '365' } : {}),
    ratePeriods: [
      { from: formatDay(start), ratePct: rate, ...(interest === 'flat' ? { offsetApplies: false } : {}) },
      ...(o.more ?? []).map(([f, r]) => ({ from: formatDay(f), ratePct: r, type: 'variable' })),
    ],
  });
  const issue = validateLoanTerms(t, start);
  if (issue) throw new Error(`${issue.path}: ${issue.message}`);
  return t;
}

interface Charge {
  date: Day;
  amount: number;
  payout: boolean;
}
const show = (c: Charge) => `${formatDay(c.date)} ${fmt(c.amount)}${c.payout ? ' payout' : ''}`;

interface SimResult {
  balance: number;
  charges: Charge[];
  payoff: Day | null;
  owedAtBoundary: Map<Day, number>;
  closes: Map<Day, number>;
  total: number;
}

/** sim.dart: a minimal single-loan walk over LoanAccrual (the oracle's sim2). */
function simulate(
  t: LoanTerms,
  start: Day,
  principal: number,
  payments: ReadonlyMap<Day, number>,
  until: Day,
  usable?: (day: Day) => number | null,
): SimResult {
  const acc = new LoanAccrual(t, start, principal);
  let bal = 0;
  const charges: Charge[] = [];
  const boundaries = new Set(t.ratePeriods.slice(1).map((p) => d(+p.from.slice(0, 4), +p.from.slice(5, 7), +p.from.slice(8, 10))));
  const owedAt = new Map<Day, number>();
  const closes = new Map<Day, number>();
  let payoff: Day | null = null;
  for (let day = start; day <= until; day++) {
    const c1 = acc.chargeAtStartOfDay(day);
    if (c1 !== null) {
      bal -= c1;
      charges.push({ date: day, amount: c1, payout: false });
    }
    if (day === start) bal -= principal;
    const p = payments.get(day);
    if (p !== undefined) bal += p;
    const owed = bal < 0 ? -bal : 0;
    acc.accrue(day, owed, usable ? usable(day) : null);
    const c2 = acc.chargeAtEndOfDay(day);
    if (c2 !== null) {
      bal -= c2;
      charges.push({ date: day, amount: c2, payout: false });
    }
    const c3 = acc.payout(day, owed);
    if (c3 !== null) {
      bal -= c3;
      charges.push({ date: day, amount: c3, payout: true });
    }
    if (day > start) {
      if (bal >= 0) payoff ??= day;
      else payoff = null;
    }
    closes.set(day, bal);
    if (boundaries.has(day + 1)) owedAt.set(day + 1, (bal < 0 ? -bal : 0) + acc.accruedCents());
  }
  return { balance: bal, charges, payoff, owedAtBoundary: owedAt, closes, total: charges.reduce((a, c) => a + c.amount, 0) };
}

function addMonths(s: Day, k: number): Day {
  const dt = new Date(Date.UTC(1970, 0, 1 + s));
  const t = dt.getUTCFullYear() * 12 + dt.getUTCMonth() + k;
  const y = Math.floor(t / 12);
  const m = (t % 12) + 1;
  const dim = new Date(Date.UTC(y, m, 0)).getUTCDate();
  return d(y, m, Math.min(dt.getUTCDate(), dim));
}

/** sim.dart `sched`: repayments every period from start (exclusive). */
function sched(start: Day, freq: 'weekly' | 'fortnightly' | 'monthly', amount: number, o: { n?: number; until?: Day }): Map<Day, number> {
  const out = new Map<Day, number>();
  for (let i = 1; ; i++) {
    const day = freq === 'monthly' ? addMonths(start, i) : freq === 'fortnightly' ? start + 14 * i : start + 7 * i;
    if (o.n !== undefined && i > o.n) break;
    if (o.until !== undefined && day > o.until) break;
    out.set(day, amount);
  }
  return out;
}

const amounts = (r: SimResult, take?: number) => r.charges.slice(0, take ?? r.charges.length).map((c) => fmt(c.amount));

// ---------------------------------------------------------------------------

describe('goldens (spec 002)', () => {
  test('G1 monthEnd, 365, hand-checkable', () => {
    const s = d(2027, 1, 1);
    const r = simulate(terms(s, '3.65', { chargeDay: 'monthEnd' }), s, cents('1000'), new Map(), d(2027, 3, 31));
    expect(r.charges.map(show)).toEqual(['2027-01-31 3.10', '2027-02-28 2.81', '2027-03-31 3.12']);
    expect(r.balance).toBe(cents('-1009.03'));
  });

  test('G1b actual day count, leap year', () => {
    const s = d(2028, 1, 1);
    const r = simulate(terms(s, '3.66', { chargeDay: 'monthEnd', dayCount: 'actual' }), s, cents('1000'), new Map(), d(2028, 3, 31));
    expect(amounts(r)).toEqual(['3.10', '2.91', '3.12']);
    expect(r.charges.map((c) => formatDay(c.date))).toEqual(['2028-01-31', '2028-02-29', '2028-03-31']);
    expect(r.balance).toBe(cents('-1009.13'));
  });

  test('G2 personal loan, simple, anniversary', () => {
    const s = d(2027, 1, 15);
    const t = terms(s, '12', { termMonths: 12, mode: 'simple' });
    const m = minimums(t, s, cents('10000'), new Map());
    expect(m).toHaveLength(1);
    expect(m[0]!.amountCents).toBe(cents('888.49'));
    expect(m[0]!.reason).toBe('start');
    const r = simulate(t, s, cents('10000'), sched(s, 'monthly', cents('888.49'), { n: 12 }), d(2028, 3, 1));
    expect(amounts(r, 3)).toEqual(['101.92', '84.81', '85.71']);
    expect(r.closes.get(d(2027, 2, 15))).toBe(cents('-9213.43'));
    expect(show(r.charges.at(-1)!)).toBe('2028-01-15 8.93');
    expect(r.balance).toBe(cents('2.97'));
    expect(r.total).toBe(cents('658.91'));
    expect(r.payoff).toBe(d(2028, 1, 15));
  });

  describe('G3 mortgage', () => {
    const s = d(2027, 1, 15);
    const te = d(2057, 1, 15);
    test('minimums per frequency', () => {
      const m = amortisedMonthly(cents('500000'), '6.00', 360);
      expect(m).toBe(cents('2997.76'));
      expect(perFrequency(m, 'fortnightly')).toBe(cents('1383.59'));
      expect(perFrequency(m, 'weekly')).toBe(cents('691.80'));
      expect(loanTermEnd(terms(s, '6.00'), s)).toBe(te);
    });
    test('monthly 365: residual and total', () => {
      const r = simulate(terms(s, '6.00'), s, cents('500000'), sched(s, 'monthly', cents('2997.76'), { n: 360 }), te);
      expect(amounts(r, 1)).toEqual(['2547.95']);
      expect(r.balance).toBe(cents('-1030.45'));
      expect(r.total).toBe(cents('580224.05'));
      expect(Math.abs(r.balance)).toBeLessThan(cents('2997.76'));
    });
    test('monthly actual: overpaid', () => {
      const r = simulate(terms(s, '6.00', { dayCount: 'actual' }), s, cents('500000'), sched(s, 'monthly', cents('2997.76'), { n: 360 }), te);
      expect(r.balance).toBe(cents('358.83'));
      expect(r.total).toBe(cents('578834.77'));
    });
    test('fortnightly repayments, monthly anniversary charges', () => {
      const r = simulate(terms(s, '6.00'), s, cents('500000'), sched(s, 'fortnightly', cents('1383.59'), { until: te }), te);
      expect(r.payoff).toBe(d(2056, 9, 15));
      expect(r.total).toBe(cents('569896.50'));
      expect(amounts(r, 2)).toEqual(['2543.40', '2295.79']);
    });
  });

  test('G4 rate change recompute', () => {
    const s = d(2027, 3, 1);
    const t = terms(s, '5.50', { more: [[d(2029, 3, 1), '6.50']] });
    expect(minimums(t, s, cents('300000'), new Map())[0]!.amountCents).toBe(cents('1703.37'));
    const r = simulate(t, s, cents('300000'), sched(s, 'monthly', cents('1703.37'), { until: d(2029, 2, 1) }), d(2029, 3, 1));
    expect(r.closes.get(d(2029, 2, 28))).toBe(cents('-292213.69'));
    expect(show(r.charges.at(-1)!)).toBe('2029-03-01 1232.90');
    expect(r.owedAtBoundary.get(d(2029, 3, 1))).toBe(cents('293446.59'));
    expect(monthsRemaining(d(2029, 3, 1), loanTermEnd(t, s))).toBe(336);
    const m = minimums(t, s, cents('300000'), r.owedAtBoundary);
    expect(m.map((x) => ({ from: formatDay(x.from), frequency: x.frequency, amount: fmt(x.amountCents), reason: x.reason }))).toEqual([
      { from: '2027-03-01', frequency: 'monthly', amount: '1703.37', reason: 'start' },
      { from: '2029-03-01', frequency: 'monthly', amount: '1898.65', reason: 'rateChange' },
    ]);
  });

  test('G5 on repayment dates, fortnightly', () => {
    const s = d(2027, 1, 1);
    const t = terms(s, '3.65', { freq: 'fortnightly', schedule: 'onRepaymentDates' });
    expect(t.chargeDay).toBeNull();
    const r = simulate(t, s, cents('1000'), new Map(), d(2027, 2, 12));
    expect(r.charges.map(show)).toEqual(['2027-01-15 1.40', '2027-01-29 1.40', '2027-02-12 1.40']);
    expect(r.balance).toBe(cents('-1004.20'));
  });

  describe('G6 fortnightly, charged on repayment dates', () => {
    const s = d(2027, 1, 15);
    const te = d(2057, 1, 15);
    test('782 payments, totals, payoff', () => {
      const pf = sched(s, 'fortnightly', cents('1383.59'), { until: te });
      expect(pf.size).toBe(782);
      const keys = [...pf.keys()];
      expect(keys[0]).toBe(d(2027, 1, 29));
      expect(keys.at(-1)).toBe(d(2057, 1, 5));
      const t = terms(s, '6.00', { freq: 'fortnightly', schedule: 'onRepaymentDates' });
      expect(firstRepayment(t, s)).toBe(d(2027, 1, 29));
      const r = simulate(t, s, cents('500000'), pf, te);
      expect(amounts(r, 3)).toEqual(['1150.68', '1150.15', '1149.61']);
      expect(r.total).toBe(cents('572459.28'));
      expect(r.payoff).toBe(d(2056, 10, 13));
    });
    test('monthly frequency + onRepaymentDates == anniversary (G3)', () => {
      const r = simulate(
        terms(s, '6.00', { schedule: 'onRepaymentDates' }),
        s,
        cents('500000'),
        sched(s, 'monthly', cents('2997.76'), { n: 360 }),
        te,
      );
      expect(r.total).toBe(cents('580224.05'));
    });
  });

  test('G7 charge day 1', () => {
    const s = d(2027, 1, 15);
    const r = simulate(terms(s, '3.65', { chargeDay: 1 }), s, cents('1000'), new Map(), d(2027, 3, 1));
    expect(r.charges.map(show)).toEqual(['2027-02-01 1.70', '2027-03-01 2.80']);
    expect(r.balance).toBe(cents('-1004.50'));
  });

  test('G7 unit: chargeDay 31 charges on 30 Apr, 28 Feb, 29 Feb 2028', () => {
    const s = d(2027, 1, 10);
    const r = simulate(terms(s, '3.65', { chargeDay: 31 }), s, cents('1000'), new Map(), d(2028, 4, 30));
    const dates = r.charges.map((c) => formatDay(c.date));
    expect(dates).toEqual(expect.arrayContaining(['2027-02-28', '2027-04-30', '2028-02-29']));
    expect(dates[0]).toBe('2027-01-31');
    expect(dates).toHaveLength(16);
  });

  describe('flat', () => {
    const s = d(2027, 1, 15);
    test('F1 monthly plan, run and equivalent rate', () => {
      const t = terms(s, '10', { termMonths: 24, mode: 'simple', interest: 'flat' });
      const p = flatPlan(t, cents('10000'), s);
      expect(p.totalInterestCents).toBe(cents('2000.00'));
      expect(p.n).toBe(24);
      expect(p.dates[0]).toBe(d(2027, 2, 15));
      expect(new Set(p.instalments.slice(0, 23))).toEqual(new Set([cents('83.33')]));
      expect(p.instalments.at(-1)).toBe(cents('83.41'));
      expect(p.repaymentCents).toBe(cents('500.00'));
      expect(p.finalRepaymentCents).toBe(cents('500.00'));
      const r = simulate(t, s, cents('10000'), sched(s, 'monthly', cents('500'), { n: 24 }), d(2029, 6, 1));
      expect(r.total).toBe(cents('2000.00'));
      expect(r.balance).toBe(0);
      expect(r.payoff).toBe(d(2029, 1, 15));
      expect(equivalentReducingRate(cents('10000'), cents('500'), 24, 'monthly')).toBe('18.16');
      expect(minimums(t, s, cents('10000'), new Map())).toEqual([
        { from: s, frequency: 'monthly', amountCents: 500_00, reason: 'start', monthlyCents: null, finalRepaymentCents: 500_00 },
      ]);
    });
    test('F2 fortnightly', () => {
      const t = terms(s, '10', { termMonths: 24, mode: 'simple', interest: 'flat', freq: 'fortnightly' });
      const p = flatPlan(t, cents('10000'), s);
      expect(p.n).toBe(52);
      expect(p.dates.at(-1)).toBe(d(2029, 1, 12));
      expect(p.instalments[0]).toBe(cents('38.46'));
      expect(p.instalments.at(-1)).toBe(cents('38.54'));
      expect(p.repaymentCents).toBe(cents('230.77'));
      expect(p.finalRepaymentCents).toBe(cents('230.73'));
      const pay = sched(s, 'fortnightly', p.repaymentCents, { n: 52 });
      pay.set([...pay.keys()].at(-1)!, p.finalRepaymentCents);
      const r = simulate(t, s, cents('10000'), pay, d(2029, 6, 1));
      expect(r.total).toBe(cents('2000.00'));
      expect(r.balance).toBe(0);
      expect(r.payoff).toBe(d(2029, 1, 12));
    });
    test('F3 early payoff, no rebate', () => {
      const t = terms(s, '10', { termMonths: 24, mode: 'simple', interest: 'flat' });
      const pay = sched(s, 'monthly', cents('500'), { n: 12 });
      pay.set(d(2028, 2, 1), cents('4999.96'));
      pay.set(d(2028, 2, 2), cents('1000.04'));
      const r = simulate(t, s, cents('10000'), pay, d(2029, 6, 1));
      expect(r.closes.get(d(2028, 1, 31))).toBe(cents('-4999.96'));
      const payout = r.charges.find((c) => c.payout)!;
      expect(show(payout)).toBe('2028-02-01 1000.04 payout');
      expect(r.closes.get(d(2028, 2, 1))).toBe(cents('-1000.04'));
      expect(r.payoff).toBe(d(2028, 2, 2));
      expect(r.total).toBe(cents('2000.00'));
    });
    test('missed and extra repayments do not change flat interest', () => {
      const t = terms(s, '10', { termMonths: 24, mode: 'simple', interest: 'flat' });
      const pay = sched(s, 'monthly', cents('500'), { n: 24 });
      pay.delete(d(2027, 3, 15));
      pay.set(d(2027, 4, 1), cents('300'));
      const r = simulate(t, s, cents('10000'), pay, d(2027, 6, 1));
      expect(amounts(r)).toEqual(['83.33', '83.33', '83.33', '83.33']);
    });
  });
});

// ---------------------------------------------------------------------------

const start = d(2027, 1, 15);

function base(extra: Record<string, unknown> = {}, periods?: Record<string, unknown>[]): Record<string, unknown> {
  return {
    v: 1,
    mode: 'advanced',
    termMonths: 360,
    repaymentFrequency: 'monthly',
    ratePeriods: periods ?? [{ from: '2027-01-15', ratePct: '6.00' }],
    ...extra,
  };
}

/** parse + validate for `start`: the first issue, or null. */
function check(json: unknown): { path: string; message: string } | null {
  const r = parseLoanTerms(json);
  if (!r.ok) return r.issue;
  return validateLoanTerms(r.terms, start);
}

describe('terms: defaults', () => {
  test('reducing defaults are filled on write', () => {
    const t = withLoanDefaults(parsed(base()), start);
    expect(t).toEqual({
      v: 1,
      mode: 'advanced',
      interestType: 'reducing',
      termMonths: 360,
      repaymentFrequency: 'monthly',
      firstRepaymentDate: '2027-02-15',
      chargeSchedule: 'monthly',
      chargeDay: 'anniversary',
      dayCount: '365',
      ratePeriods: [{ from: '2027-01-15', ratePct: '6.00', type: 'fixed', interestOnly: false, offsetApplies: true }],
    });
    // Round trip (through JSON text too) is stable.
    expect(parsed(t)).toEqual(t);
    expect(parsed(JSON.stringify(t))).toEqual(t);
  });

  test('flat fills onRepaymentDates, null chargeDay, offset false', () => {
    const t = withLoanDefaults(parsed(base({ mode: 'simple', interestType: 'flat', termMonths: 24 })), start);
    expect(t.chargeSchedule).toBe('onRepaymentDates');
    expect(t.chargeDay).toBeNull();
    expect(t.ratePeriods[0]!.offsetApplies).toBe(false);
  });

  test('first repayment default per frequency', () => {
    const f = (freq: string) => parsed(base({ repaymentFrequency: freq }));
    expect(firstRepayment(f('weekly'), start)).toBe(d(2027, 1, 22));
    expect(firstRepayment(f('fortnightly'), start)).toBe(d(2027, 1, 29));
    expect(firstRepayment(f('monthly'), d(2027, 1, 31))).toBe(d(2027, 2, 28));
  });
});

describe('terms: rejects', () => {
  const p = (from: string, ratePct: unknown, extra: Record<string, unknown> = {}) => ({ from, ratePct, ...extra });
  const cases: [string, unknown, string][] = [
    ['unknown key', base({ foo: 1 }), 'foo'],
    ['unknown period key', base({}, [p('2027-01-15', '6', { x: true })]), 'ratePeriods.0.x'],
    ['v', base({ v: 2 }), 'v'],
    ['mode', base({ mode: 'pro' }), 'mode'],
    ['missing mode', (() => { const b = base(); delete b.mode; return b; })(), 'mode'],
    ['interestType', base({ interestType: 'compound' }), 'interestType'],
    ['termMonths 0', base({ termMonths: 0 }), 'termMonths'],
    ['termMonths 601', base({ termMonths: 601 }), 'termMonths'],
    ['termMonths string', base({ termMonths: '360' }), 'termMonths'],
    ['termMonths fraction', base({ termMonths: 12.5 }), 'termMonths'],
    ['repaymentFrequency', base({ repaymentFrequency: 'daily' }), 'repaymentFrequency'],
    ['firstRepaymentDate format', base({ firstRepaymentDate: '15/02/2027' }), 'firstRepaymentDate'],
    ['firstRepaymentDate not a real date', base({ firstRepaymentDate: '2027-02-30' }), 'firstRepaymentDate'],
    ['firstRepaymentDate on start', base({ firstRepaymentDate: '2027-01-15' }), 'firstRepaymentDate'],
    ['firstRepaymentDate after one period', base({ firstRepaymentDate: '2027-02-16' }), 'firstRepaymentDate'],
    ['firstRepaymentDate after term end', base({ termMonths: 1, repaymentFrequency: 'monthly', firstRepaymentDate: '2027-02-16' }), 'firstRepaymentDate'],
    ['chargeSchedule', base({ chargeSchedule: 'daily' }), 'chargeSchedule'],
    ['chargeDay with onRepaymentDates', base({ chargeSchedule: 'onRepaymentDates', chargeDay: 1 }), 'chargeDay'],
    ['chargeDay 0', base({ chargeDay: 0 }), 'chargeDay'],
    ['chargeDay 32', base({ chargeDay: 32 }), 'chargeDay'],
    ['chargeDay text', base({ chargeDay: 'first' }), 'chargeDay'],
    ['dayCount', base({ dayCount: 360 }), 'dayCount'],
    ['no periods', base({}, []), 'ratePeriods'],
    ['periods not a list', base({ ratePeriods: { from: '2027-01-15', ratePct: '6' } }), 'ratePeriods'],
    ['too many periods', base({}, Array.from({ length: 121 }, (_, i) => p(formatDay(d(2027, 1, 15 + i)), '6'))), 'ratePeriods'],
    ['period not an object', base({}, ['6.00' as unknown as Record<string, unknown>]), 'ratePeriods.0'],
    ['first from not start', base({}, [p('2027-01-16', '6')]), 'ratePeriods.0.from'],
    ['not ascending', base({}, [p('2027-01-15', '6'), p('2027-01-15', '7')]), 'ratePeriods.1.from'],
    ['from at term end', base({}, [p('2027-01-15', '6'), p('2057-01-15', '7')]), 'ratePeriods.1.from'],
    ['rate 5 dp', base({}, [p('2027-01-15', '6.12345')]), 'ratePeriods.0.ratePct'],
    ['rate number', base({}, [p('2027-01-15', 6)]), 'ratePeriods.0.ratePct'],
    ['rate negative', base({}, [p('2027-01-15', '-1')]), 'ratePeriods.0.ratePct'],
    ['rate over 100', base({}, [p('2027-01-15', '100.01')]), 'ratePeriods.0.ratePct'],
    ['rate type', base({}, [p('2027-01-15', '6', { type: 'tracker' })]), 'ratePeriods.0.type'],
    ['interestOnly type', base({}, [p('2027-01-15', '6', { interestOnly: 'yes' })]), 'ratePeriods.0.interestOnly'],
    ['simple two periods', base({ mode: 'simple' }, [p('2027-01-15', '6'), p('2028-01-15', '7')]), 'ratePeriods'],
    ['simple interestOnly', base({ mode: 'simple' }, [p('2027-01-15', '6', { interestOnly: true })]), 'ratePeriods.0.interestOnly'],
    ['flat monthly schedule', base({ interestType: 'flat', chargeSchedule: 'monthly' }), 'chargeSchedule'],
    [
      'flat two periods',
      base({ interestType: 'flat' }, [p('2027-01-15', '6', { offsetApplies: false }), p('2028-01-15', '7', { offsetApplies: false })]),
      'ratePeriods',
    ],
    ['flat interestOnly', base({ interestType: 'flat' }, [p('2027-01-15', '6', { interestOnly: true })]), 'ratePeriods.0.interestOnly'],
    ['flat offsetApplies', base({ interestType: 'flat' }, [p('2027-01-15', '6', { offsetApplies: true })]), 'ratePeriods.0.offsetApplies'],
    ['flat actual', base({ interestType: 'flat', dayCount: 'actual' }), 'dayCount'],
    ['flat variable', base({ interestType: 'flat' }, [p('2027-01-15', '6', { type: 'variable' })]), 'ratePeriods.0.type'],
    ['not an object', { loan: 1 }, 'loan'],
    ['too big', base({ mode: 'x'.repeat(17000) }), ''],
    ['non-map', [1], ''],
    ['null', null, ''],
    ['bad JSON text', '{"v":1,', ''],
    // The old formula keys (spec 010) are not supported.
    ['termYearsExpr', base({ termYearsExpr: '$years' }), 'termYearsExpr'],
    ['ratePctExpr', base({}, [p('2027-01-15', '6.25', { ratePctExpr: '$rate' })]), 'ratePeriods.0.ratePctExpr'],
  ];
  for (const [name, json, path] of cases) {
    test(name, () => {
      const issue = check(json);
      expect(issue).not.toBeNull();
      expect(issue!.path).toBe(path);
      expect(issue!.message.length).toBeGreaterThan(0);
    });
  }

  test('messages read as form hints', () => {
    expect(check(base({ termMonths: 0 }))!.message).toBe('Enter a term of 1 to 600 months');
    expect(check(base({}, [p('2027-01-15', '6.12345')]))!.message).toBe('Enter a rate from 0 to 100 with up to 4 decimal places');
    expect(check(base({}, [p('2027-01-16', '6')]))!.message).toBe('The first rate must start on the loan start date (15 Jan 2027)');
    expect(check(base({}, [p('2027-01-15', '6'), p('2027-01-15', '7')]))!.message).toBe('Must be after the previous rate change');
    expect(check(base({}, [p('2027-01-15', '6'), p('2057-01-15', '7')]))!.message).toBe('Must be before the term end 15 Jan 2057');
    expect(check(base({ firstRepaymentDate: '2027-02-16' }))!.message).toBe(
      'The first repayment must be after the start and no later than 15 Feb 2027',
    );
    expect(check(base({ interestType: 'flat' }, [p('2027-01-15', '6', { type: 'variable' })]))!.message).toBe('A flat-rate loan has one fixed rate');
  });

  test('accepts the edges', () => {
    expect(check(base({ termMonths: 600 }))).toBeNull();
    expect(check(base({}, [p('2027-01-15', '100')]))).toBeNull();
    expect(check(base({}, [p('2027-01-15', '0')]))).toBeNull();
    expect(check(base({}, [p('2027-01-15', '6.1234')]))).toBeNull();
    expect(check(base({ chargeDay: 31 }))).toBeNull();
    expect(check(base({ chargeDay: 'monthEnd' }))).toBeNull();
    expect(check(base({ firstRepaymentDate: '2027-02-15' }))).toBeNull();
    expect(check(JSON.stringify(base()))).toBeNull();
  });

  test('flat N = 0 (first repayment after term end)', () => {
    // A fortnightly loan of one month with its first repayment two weeks in is fine.
    expect(check(base({ interestType: 'flat', termMonths: 1, repaymentFrequency: 'fortnightly', firstRepaymentDate: '2027-01-29' }))).toBeNull();
    // Pushed past the end, the first-repayment rule catches it.
    expect(check(base({ interestType: 'flat', termMonths: 1, repaymentFrequency: 'monthly', firstRepaymentDate: '2027-02-16' }))!.path).toBe(
      'firstRepaymentDate',
    );
  });
});

describe('terms: schedule and periods', () => {
  test('rate period lookup at boundaries', () => {
    const t = parsed(base({}, [{ from: '2027-01-15', ratePct: '5.5' }, { from: '2029-01-15', ratePct: '6.4', type: 'variable' }]));
    expect(periodOn(t, d(2027, 1, 15)).ratePct).toBe('5.5');
    expect(periodOn(t, d(2029, 1, 14)).ratePct).toBe('5.5');
    expect(periodOn(t, d(2029, 1, 15)).ratePct).toBe('6.4');
    expect(periodOn(t, d(2040, 1, 1)).type).toBe('variable');
    expect(periodOn(t, d(2020, 1, 1)).ratePct).toBe('5.5');
  });

  test('monthly repayment dates from the 31st roll', () => {
    const s = d(2027, 1, 31);
    const t = parsed(base({}, [{ from: '2027-01-31', ratePct: '6' }]));
    expect(repaymentDates(t, s, d(2027, 5, 31)).map(formatDay)).toEqual(['2027-02-28', '2027-03-28', '2027-04-28', '2027-05-28']);
    // An explicit first on the 28th: R_k roll from it.
    const t2 = parsed(base({ firstRepaymentDate: '2027-02-28' }, [{ from: '2027-01-31', ratePct: '6' }]));
    expect(isRepaymentDate(t2, s, d(2027, 3, 28))).toBe(true);
    expect(isRepaymentDate(t2, s, d(2027, 3, 31))).toBe(false);
  });

  test('fortnightly dates stay ≤ term end', () => {
    const t = parsed(base({ termMonths: 2, repaymentFrequency: 'fortnightly' }));
    expect(repaymentDates(t, start, loanTermEnd(t, start)).map(formatDay)).toEqual(['2027-01-29', '2027-02-12', '2027-02-26', '2027-03-12']);
    expect(isRepaymentDate(t, start, d(2027, 3, 26))).toBe(true);
  });

  test('anniversary from the 31st charges 28 Feb, 30 Apr, 29 Feb 2028', () => {
    const s = d(2027, 1, 31);
    const r = simulate(terms(s, '3.65'), s, cents('1000'), new Map(), d(2028, 3, 1));
    const ds = r.charges.map((c) => formatDay(c.date));
    expect(ds).toEqual(expect.arrayContaining(['2027-02-28', '2027-04-30', '2028-02-29']));
    expect(ds).not.toContain('2027-03-28');
    expect(ds).toContain('2027-03-31');
  });
});

describe('maths', () => {
  test('rate units are exact from the string', () => {
    expect(rateUnits('6.40')).toBe(64000);
    expect(rateUnits('6.4')).toBe(64000);
    expect(rateUnits('0.0001')).toBe(1);
    expect(rateUnits('100')).toBe(1_000_000);
    expect(() => rateUnits('6.12345')).toThrow(RangeError);
  });

  test('rate 0: B/n rounded up', () => {
    expect(amortisedMonthly(cents('1000'), '0', 3)).toBe(cents('333.34'));
  });

  test('nothing owed: no minimum', () => {
    expect(amortisedMonthly(0, '6', 360)).toBe(0);
    expect(interestOnlyMonthly(-5, '6')).toBe(0);
  });

  test('interest-only minimum', () => {
    expect(interestOnlyMonthly(cents('500000'), '6.1')).toBe(cents('2541.67'));
    const t = parsed(base({}, [{ from: '2027-01-15', ratePct: '6', interestOnly: true }, { from: '2032-01-15', ratePct: '6' }]));
    const m = minimums(t, start, cents('500000'), new Map([[d(2032, 1, 15), cents('500000')]]));
    expect(m[0]!.amountCents).toBe(cents('2500.00'));
    expect(m[1]!.reason).toBe('interestOnlyEnd');
    expect(m[1]!.amountCents).toBe(amortisedMonthly(cents('500000'), '6', 300));
  });

  test('frequency conversion rounds up', () => {
    expect(perFrequency(cents('100.00'), 'fortnightly')).toBe(cents('46.16'));
    expect(perFrequency(cents('100.00'), 'weekly')).toBe(cents('23.08'));
    expect(perFrequency(cents('100.00'), 'monthly')).toBe(cents('100.00'));
  });

  test('months remaining rounds a part month up', () => {
    expect(monthsRemaining(d(2029, 3, 1), d(2057, 3, 1))).toBe(336);
    expect(monthsRemaining(d(2029, 3, 2), d(2057, 3, 1))).toBe(336);
    expect(monthsRemaining(d(2029, 2, 28), d(2057, 3, 1))).toBe(337);
    expect(monthsRemaining(d(2057, 2, 28), d(2057, 3, 1))).toBe(1);
  });

  test('a tiny rate (annuity factor in exponent notation) stays exact', () => {
    // r = 0.0001 / 1200; 1 − (1 + r)⁻¹ ≈ 8.3e-8, which JS prints as "8.33333...e-8".
    expect(amortisedMonthly(cents('1000'), '0.0001', 1)).toBe(cents('1000.01'));
    expect(amortisedMonthly(cents('1200'), '0.0001', 12)).toBe(cents('100.01'));
  });

  test('accrual: payout charges the accrued same day, then stops', () => {
    const s = d(2027, 1, 1);
    const r = simulate(terms(s, '3.65'), s, cents('1000'), new Map([[d(2027, 1, 11), cents('1000')]]), d(2027, 3, 1));
    expect(r.charges.map(show)).toEqual(['2027-01-11 1.00 payout']);
    expect(r.payoff).toBeNull(); // −1.00 after the payout
    const r2 = simulate(terms(s, '3.65'), s, cents('1000'), new Map([[d(2027, 1, 11), cents('1001')]]), d(2027, 3, 1));
    expect(r2.payoff).toBe(d(2027, 1, 11));
    expect(r2.balance).toBe(0);
  });

  test('accrue honours offsetUsable when the period applies', () => {
    const s = d(2027, 1, 1);
    const a = new LoanAccrual(terms(s, '3.65', { chargeDay: 'monthEnd' }), s, cents('100000'));
    a.accrue(s, cents('100000'), cents('40000'));
    // $6 exactly, in 10⁻¹⁰ dollars.
    expect(a.accruedUnits()).toBe(6n * 10n ** 10n);
    expect(a.accruedCents()).toBe(600);
  });

  test('one day accrual rounds to the nearest 10⁻¹⁰ dollar', () => {
    const s = d(2027, 1, 1);
    const t = terms(s, '0.0001', { chargeDay: 'monthEnd' });
    // 1 cent at 0.0001 % / 365 = 0.274 units (of 10⁻¹⁰ dollars): 0.
    const a = new LoanAccrual(t, s, 1);
    a.accrue(s, 1, null);
    expect(a.accruedUnits()).toBe(0n);
    // 2 cents: 0.548 units → 1. (An exact half never occurs: 365 and 366
    // cannot divide 2 × base × units × 100 an odd number of times.)
    const b = new LoanAccrual(t, s, 1);
    b.accrue(s, 2, null);
    expect(b.accruedUnits()).toBe(1n);
    // 1 cent at 18.25 %: 0.01 × 0.1825 / 365 = 5e-6 dollars = 50,000 units exactly.
    const c = new LoanAccrual(terms(s, '18.25', { chargeDay: 'monthEnd' }), s, 1);
    c.accrue(s, 1, null);
    expect(c.accruedUnits()).toBe(50_000n);
  });

  test('large balances accrue exactly (BigInt past 2^53)', () => {
    const s = d(2027, 1, 1);
    // $90 trillion at 99.9999 %: base × units × 100 ≈ 9e23.
    const a = new LoanAccrual(terms(s, '99.9999', { chargeDay: 'monthEnd' }), s, 1);
    a.accrue(s, 9_000_000_000_000_000, null);
    expect(a.accruedUnits()).toBe((2n * 9_000_000_000_000_000n * 999_999n * 100n + 365n) / 730n);
  });
});

describe('offset maths (spec 004)', () => {
  test('threshold 0: the whole positive balance', () => {
    expect(offsetUsable(cents('40000'), 0)).toBe(cents('40000'));
  });
  test('positive threshold is the zero', () => {
    expect(offsetUsable(cents('40000'), cents('10000'))).toBe(cents('30000'));
  });
  test('negative threshold counts as zero', () => {
    expect(offsetUsable(cents('40000'), cents('-1000'))).toBe(cents('40000'));
    expect(offsetThresholdUsed(cents('-1000'))).toBe(0);
  });
  test('negative balance never offsets', () => {
    expect(offsetUsable(cents('-500'), 0)).toBe(0);
    expect(offsetUsable(cents('-500'), cents('-1000'))).toBe(0);
  });
  test('balance exactly at the threshold: nothing', () => {
    expect(offsetUsable(cents('5000'), cents('5000'))).toBe(0);
    expect(offsetUsable(0, 0)).toBe(0);
  });
  test('below a positive threshold: nothing', () => {
    expect(offsetUsable(cents('4000'), cents('5000'))).toBe(0);
  });

  describe('threshold goldens', () => {
    // Loan $100,000 drawn 2027-01-01 at 3.65 %, day count 365, charged at
    // month end: one cent a day per $100 owed. Offset constant.
    const s = d(2027, 1, 1);
    const jan = (balance: string, threshold: string) => {
      const r = simulate(terms(s, '3.65', { chargeDay: 'monthEnd' }), s, cents('100000'), new Map(), d(2027, 1, 31), () =>
        offsetUsable(cents(balance), cents(threshold)),
      );
      return r.charges.length === 0 ? '0.00' : fmt(r.charges[0]!.amount);
    };
    test('T1 threshold +10,000: base 70,000', () => expect(jan('40000', '10000')).toBe('217.00'));
    test('T2 threshold 0: base 60,000', () => expect(jan('40000', '0')).toBe('186.00'));
    test('T3 threshold -1,000 counts as 0 (not 182.90)', () => expect(jan('40000', '-1000')).toBe('186.00'));
    test('T4 balance -500, threshold -1,000: no offset', () => expect(jan('-500', '-1000')).toBe('310.00'));
    test('offset above what is owed: no interest at all', () => expect(jan('150000', '0')).toBe('0.00'));
    test('offsetApplies false: same as no offset', () => {
      const t = parsed({
        ...terms(s, '3.65', { chargeDay: 'monthEnd' }),
        ratePeriods: [{ from: '2027-01-01', ratePct: '3.65', type: 'fixed', interestOnly: false, offsetApplies: false }],
      });
      const r = simulate(t, s, cents('100000'), new Map(), d(2027, 1, 31), () => cents('40000'));
      expect(fmt(r.charges[0]!.amount)).toBe('310.00');
    });
  });
});

describe('flat accrual', () => {
  test('instalments dated before the first walked day are not charged again by a payout', () => {
    // Deviation from the Dart (which kept them pending): a walk that starts
    // mid-loan (a later seed) has their interest in its opening balance.
    const s = d(2027, 1, 15);
    const t = terms(s, '10', { termMonths: 24, mode: 'simple', interest: 'flat' });
    const a = new LoanAccrual(t, s, cents('10000'));
    // Walk from 2028-01-20 (12 instalments already due), owing nothing that day.
    expect(a.chargeAtStartOfDay(d(2028, 1, 20))).toBeNull();
    expect(a.payout(d(2028, 1, 20), 0)).toBe(cents('2000') - 12 * cents('83.33'));
    expect(a.pendingInstalments()).toBe(0);
  });

  test('zero-cent instalments are not charged', () => {
    const s = d(2027, 1, 15);
    // $1 at 1 % over 12 months: 1 cent of interest, 0 a month and 1 in the last.
    const t = terms(s, '1', { termMonths: 12, mode: 'simple', interest: 'flat' });
    expect(flatPlan(t, 100, s).instalments).toEqual([0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1]);
    const r = simulate(t, s, 100, new Map(), d(2028, 2, 1));
    expect(r.charges.map(show)).toEqual(['2028-01-15 0.01']);
  });
});
