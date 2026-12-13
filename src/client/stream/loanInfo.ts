/**
 * A stream's loan as the page shows it: its terms, the figures of the summary and the
 * warnings, read from the computed series (the walk charges the interest).
 */
import { type Day, civilFromDays, daysFromCivil, daysInMonth, parseDay } from '../../shared/dates.ts';
import { type BalanceSeries, OCC_FLAT, OCC_INTEREST, OCC_PAYOUT } from '../../shared/engine.ts';
import { type LoanTerms, loanTermEnd, type MinimumRepayment, parseLoanTerms, periodOn, type RepaymentFrequency, withLoanDefaults } from '../../shared/loan.ts';
import { formatMoney } from '../../shared/money.ts';
import type { EventDTO } from '../../shared/types.ts';

/** The stream's loan event: the first enabled one (a stream holds one). */
export function loanEventOf(events: readonly EventDTO[], streamId: string): EventDTO | null {
  let found: EventDTO | null = null;
  for (const e of events) {
    if (e.kind !== 'loan' || e.streamId !== streamId) continue;
    if (e.enabled) return e;
    found ??= e;
  }
  return found;
}

/** The loan's terms with the first repayment filled in, or null when they don't parse. */
export function loanTermsOf(e: Pick<EventDTO, 'loan' | 'startDate'>): LoanTerms | null {
  if (e.loan === null) return null;
  const parsed = parseLoanTerms(e.loan);
  return parsed.ok ? withLoanDefaults(parsed.terms, parseDay(e.startDate)) : null;
}

/** "5.89%": the rate in force on `day` (the first rate before the loan starts). */
export function rateLabel(terms: LoanTerms, day: Day): string {
  const p = periodOn(terms, day);
  return `${trimRate(p.ratePct)}%`;
}

export function trimRate(pct: string): string {
  return pct.includes('.') ? pct.replace(/0+$/, '').replace(/\.$/, '') : pct;
}

/** "Loan $600,000 · 5.89%". */
export function loanTitle(e: Pick<EventDTO, 'amountCents' | 'loan' | 'startDate'>, today: Day): string {
  const terms = loanTermsOf(e);
  const amount = formatMoney(e.amountCents, { trimCents: true });
  return terms ? `Loan ${amount} · ${rateLabel(terms, today)}` : `Loan ${amount}`;
}

export const FREQUENCY_LABEL: Record<RepaymentFrequency, string> = { weekly: 'weekly', fortnightly: 'fortnightly', monthly: 'monthly' };
export const FREQUENCY_NOUN: Record<RepaymentFrequency, string> = { weekly: 'week', fortnightly: 'fortnight', monthly: 'month' };

/** "30 years", "2 years 6 months", "18 months". */
export function termLabel(months: number): string {
  const y = Math.floor(months / 12);
  const m = months % 12;
  if (y === 0) return `${m} month${m === 1 ? '' : 's'}`;
  return `${y} year${y === 1 ? '' : 's'}${m ? ` ${m} month${m === 1 ? '' : 's'}` : ''}`;
}

/** "5.89% variable · 30 years · weekly repayments". */
export function loanDescription(e: Pick<EventDTO, 'loan' | 'startDate'>, today: Day): string {
  const terms = loanTermsOf(e);
  if (!terms) return 'The loan’s terms can’t be read';
  const rate = terms.interestType === 'flat' ? `${rateLabel(terms, today)} flat` : rateLabel(terms, today);
  return `${rate} · ${termLabel(terms.termMonths)} · ${FREQUENCY_LABEL[terms.repaymentFrequency]} repayments`;
}

/** A derived occurrence's name: the interest a loan charged. */
export function interestName(flags: number): string {
  if (flags & OCC_FLAT) return flags & OCC_PAYOUT ? 'Flat interest (paid out)' : 'Flat interest';
  return flags & OCC_PAYOUT ? 'Interest (paid out)' : 'Interest charged';
}

export interface LoanFigures {
  terms: LoanTerms;
  start: Day;
  termEnd: Day;
  principalCents: number;
  /** What is owed at the end of today (0 when nothing is). */
  owedTodayCents: number | null;
  /** The next interest the loan charges after today. */
  nextCharge: { day: Day; cents: number } | null;
  interestThisMonthCents: number;
  interestToDateCents: number;
  /** Interest over the whole computed range (through the term end at least). */
  totalInterestCents: number;
  payoffDay: Day | null;
  /** Owed at the end of the term's last day, when that is computed. */
  owedAtTermEndCents: number | null;
  minimums: readonly MinimumRepayment[];
}

function owed(s: BalanceSeries, day: Day): number | null {
  if (day < s.startDay || day > s.endDay) return null;
  return Math.max(0, -s.closes[day - s.startDay]!);
}

/** The loan's figures from the series (computed with the loan event at `eventIndex`). */
export function loanFigures(s: BalanceSeries, e: EventDTO, eventIndex: number, today: Day): LoanFigures | null {
  const terms = loanTermsOf(e);
  if (!terms) return null;
  const start = parseDay(e.startDate);
  const termEnd = loanTermEnd(terms, start);
  const { y, m } = civilFromDays(today);
  const monthFrom = daysFromCivil(y, m, 1);
  const monthTo = daysFromCivil(y, m, daysInMonth(y, m));
  let thisMonth = 0;
  let toDate = 0;
  let total = 0;
  let next: { day: Day; cents: number } | null = null;
  const o = s.occ;
  for (let k = 0; k < o.count; k++) {
    if (!(o.flags[k]! & OCC_INTEREST) || o.event[k] !== eventIndex) continue;
    const d = o.day[k]!;
    const charged = -o.cents[k]!;
    total += charged;
    if (d <= today) toDate += charged;
    if (d >= monthFrom && d <= monthTo) thisMonth += charged;
    if (d > today && next === null) next = { day: d, cents: charged };
  }
  return {
    terms,
    start,
    termEnd,
    principalCents: e.amountCents,
    owedTodayCents: owed(s, today),
    nextCharge: next,
    interestThisMonthCents: thisMonth,
    interestToDateCents: toDate,
    totalInterestCents: total,
    payoffDay: s.loan?.payoffDay ?? null,
    owedAtTermEndCents: owed(s, termEnd),
    minimums: s.loan?.minimums ?? [],
  };
}
