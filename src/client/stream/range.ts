/**
 * The period the activity and plan lists show (the timeline shades it).
 *
 * A period is a unit (a day, week, month, quarter, financial year or year)
 * placed on a day, stepped back and forward with arrows; or All time; or
 * dates the person picks. The unit and picked dates persist on the device;
 * where the unit sits resets to today on each visit, so a monthly list opens
 * on this month.
 */
import {
  addMonthsRolled,
  civilFromDays,
  type Day,
  daysFromCivil,
  daysInMonth,
  financialQuarterOf,
  financialYearEnd,
  financialYearOf,
  financialYearStart,
  formatDay,
  formatShortDate,
  isIsoDate,
  mondayOf,
  monthShort,
  monthStart,
  parseDay,
  todayLocal,
  weekdayShort,
  isoWeekday,
  MIN_DAY,
  MAX_DAY,
} from '../../shared/dates.ts';
import { isNullableString, isString, usePref } from '../lib/prefs.ts';
import { createStore, useStore } from '../lib/store.ts';

export const PERIOD_UNITS = ['day', 'week', 'month', 'quarter', 'financialYear', 'year'] as const;
export type PeriodUnit = (typeof PERIOD_UNITS)[number];
export type PeriodKind = PeriodUnit | 'allTime' | 'custom';

export const PERIOD_LABEL: Record<PeriodKind, string> = {
  day: 'Daily',
  week: 'Weekly',
  month: 'Monthly',
  quarter: 'Quarterly',
  financialYear: 'Financial year',
  year: 'Yearly',
  allTime: 'All time',
  custom: 'Custom dates',
};

/** Menu order (Custom is chosen by picking dates). */
export const PERIOD_MENU: readonly PeriodKind[] = ['day', 'week', 'month', 'quarter', 'financialYear', 'year', 'allTime'];

export interface Period {
  kind: PeriodKind;
  /** Inclusive; null only for All time (the stream's whole life). */
  from: Day | null;
  to: Day | null;
}

export function isUnit(kind: PeriodKind): kind is PeriodUnit {
  return (PERIOD_UNITS as readonly string[]).includes(kind);
}

function lastDayOfMonth(day: Day): Day {
  const { y, m } = civilFromDays(day);
  return daysFromCivil(y, m, daysInMonth(y, m));
}

/** The `unit` that contains `day`. */
export function periodContaining(unit: PeriodUnit, day: Day): { from: Day; to: Day } {
  switch (unit) {
    case 'day':
      return { from: day, to: day };
    case 'week': {
      const from = mondayOf(day);
      return { from, to: from + 6 };
    }
    case 'month': {
      const from = monthStart(day);
      return { from, to: lastDayOfMonth(from) };
    }
    case 'quarter': {
      const { y, m } = civilFromDays(day);
      const from = daysFromCivil(y, m - ((m - 1) % 3), 1);
      return { from, to: addMonthsRolled(from, 3) - 1 };
    }
    case 'financialYear': {
      const fy = financialYearOf(day);
      return { from: financialYearStart(fy), to: financialYearEnd(fy) };
    }
    case 'year': {
      const { y } = civilFromDays(day);
      return { from: daysFromCivil(y, 1, 1), to: daysFromCivil(y, 12, 31) };
    }
  }
}

/** The `unit` `n` steps from the one containing `day` (n may be negative). */
export function stepPeriod(unit: PeriodUnit, day: Day, n: number): { from: Day; to: Day } {
  const cur = periodContaining(unit, day);
  let target: Day;
  switch (unit) {
    case 'day':
      target = cur.from + n;
      break;
    case 'week':
      target = cur.from + 7 * n;
      break;
    case 'month':
      target = addMonthsRolled(cur.from, n);
      break;
    case 'quarter':
      target = addMonthsRolled(cur.from, 3 * n);
      break;
    case 'financialYear':
    case 'year':
      target = addMonthsRolled(cur.from, 12 * n);
      break;
  }
  return periodContaining(unit, Math.min(MAX_DAY, Math.max(MIN_DAY, target)));
}

/** "FY27" */
export function fyLabel(fy: number): string {
  return `FY${String(fy % 100).padStart(2, '0')}`;
}

/**
 * A short name for the period, and a longer one with its dates.
 * Examples: "Today" / "Sat 12 Dec 2026"; "7 – 13 Dec" / "7 – 13 Dec 2026";
 * "Dec 2026"; "Q2 FY27" / "Oct – Dec 2026"; "FY27" / "1 Jul 2026 – 30 Jun 2027".
 */
export function describePeriod(p: Period, today: Day = todayLocal()): { short: string; long: string } {
  if (p.from === null || p.to === null) return { short: 'All time', long: 'Everything, from the start of the stream' };
  const a = civilFromDays(p.from);
  const b = civilFromDays(p.to);
  const thisYear = civilFromDays(today).y;
  const dates = rangeText(p.from, p.to);
  switch (p.kind) {
    case 'day': {
      const long = `${weekdayShort(isoWeekday(p.from))} ${formatShortDate(p.from)}`;
      if (p.from === today) return { short: 'Today', long };
      if (p.from === today - 1) return { short: 'Yesterday', long };
      if (p.from === today + 1) return { short: 'Tomorrow', long };
      return { short: `${weekdayShort(isoWeekday(p.from))} ${a.d} ${monthShort(a.m)}${a.y === thisYear ? '' : ` ${a.y}`}`, long };
    }
    case 'week':
      return { short: a.y === thisYear && b.y === thisYear ? dates.replace(` ${thisYear}`, '') : dates, long: dates };
    case 'month':
      return { short: `${monthShort(a.m)} ${a.y}`, long: dates };
    case 'quarter': {
      const fy = financialYearOf(p.from);
      return { short: `Q${financialQuarterOf(p.from)} ${fyLabel(fy)}`, long: `${monthShort(a.m)} – ${monthShort(b.m)} ${b.y}` };
    }
    case 'financialYear':
      return { short: fyLabel(financialYearOf(p.from)), long: dates };
    case 'year':
      return { short: String(a.y), long: dates };
    case 'allTime':
    case 'custom':
      return { short: p.from === p.to ? formatShortDate(p.from) : dates, long: dates };
  }
}

/** "7 – 13 Dec 2026", "28 Dec 2026 – 3 Jan 2027" */
function rangeText(from: Day, to: Day): string {
  if (from === to) return formatShortDate(from);
  const a = civilFromDays(from);
  const b = civilFromDays(to);
  if (a.y !== b.y) return `${formatShortDate(from)} – ${formatShortDate(to)}`;
  if (a.m !== b.m) return `${a.d} ${monthShort(a.m)} – ${formatShortDate(to)}`;
  return `${a.d} – ${formatShortDate(to)}`;
}

/** Stored values from earlier versions, as units. */
const LEGACY: Record<string, PeriodKind> = {
  daily: 'day',
  thisWeek: 'week',
  lastWeek: 'week',
  thisMonth: 'month',
  lastMonth: 'month',
  lastThreeMonths: 'quarter',
  nextThreeMonths: 'quarter',
  thisFinancialYear: 'financialYear',
};

export function kindFromStored(raw: string): PeriodKind {
  if (raw === 'allTime' || raw === 'custom' || isUnit(raw as PeriodKind)) return raw as PeriodKind;
  return LEGACY[raw] ?? 'month';
}

/** Where the unit sits this visit (null: today). Shared by every stream. */
const anchorStore = createStore<Day | null>(null);

export interface PeriodControl {
  period: Period;
  /** Show this kind of period, around the day shown now (or today). */
  setKind(kind: PeriodUnit | 'allTime'): void;
  /** Show the unit containing `day`. */
  goTo(day: Day): void;
  /** One unit back (−1) or forward (+1). */
  step(n: number): void;
  setCustom(from: Day, to: Day): void;
  /** The current period contains today (or there is no unit to move). */
  isCurrent: boolean;
}

export function usePeriod(today: Day = todayLocal()): PeriodControl {
  const [stored, setStored] = usePref<string>('timeline.dateRangePreset', 'month', isString);
  const [customFrom, setFrom] = usePref<string | null>('timeline.dateRangeCustomFrom', null, isNullableString);
  const [customTo, setTo] = usePref<string | null>('timeline.dateRangeCustomTo', null, isNullableString);
  const anchor = useStore(anchorStore) ?? today;
  let kind = kindFromStored(stored);
  let period: Period;
  if (kind === 'allTime') period = { kind, from: null, to: null };
  else if (kind === 'custom') {
    if (customFrom && customTo && isIsoDate(customFrom) && isIsoDate(customTo)) {
      const a = parseDay(customFrom);
      const b = parseDay(customTo);
      period = { kind, from: Math.min(a, b), to: Math.max(a, b) };
    } else {
      kind = 'month';
      period = { kind, ...periodContaining('month', anchor) };
    }
  } else period = { kind, ...periodContaining(kind, anchor) };

  const unit = isUnit(kind) ? kind : null;
  return {
    period,
    isCurrent: unit === null || (period.from !== null && period.to !== null && today >= period.from && today <= period.to),
    setKind(k) {
      // Keep showing the same stretch of time: a month picked while a past week shows is that
      // week's month. From the current period, All time or a period with today in it: today's.
      const past = period.from !== null && period.to !== null && !(today >= period.from && today <= period.to);
      anchorStore.set(past ? period.from : null);
      setStored(k);
    },
    goTo(day) {
      anchorStore.set(day === today ? null : day);
    },
    step(n) {
      if (!unit || period.from === null) return;
      const next = stepPeriod(unit, period.from, n);
      anchorStore.set(today >= next.from && today <= next.to ? null : next.from);
    },
    setCustom(from, to) {
      setFrom(formatDay(Math.min(from, to)));
      setTo(formatDay(Math.max(from, to)));
      setStored('custom');
    },
  };
}

/** A period resolved to concrete days for a stream (All time: seed → a year ahead). */
export function concretePeriod(p: Period, seed: Day, lastKnown: Day, today: Day = todayLocal()): { from: Day; to: Day } {
  if (p.from !== null && p.to !== null) return { from: p.from, to: p.to };
  return { from: seed, to: Math.max(today + 365, lastKnown) };
}
