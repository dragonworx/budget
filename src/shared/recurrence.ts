/**
 * Recurrence rules: when a transaction fires.
 *
 * - once: the start date only.
 * - daily: every N days from the start.
 * - weekly: every N weeks. Without days: the start's weekday each live week
 *   (start + 7·k·N). With days (ISO weekdays 1 = Mon … 7 = Sun): those weekdays
 *   in each live week, never before the start. Live weeks are counted from the
 *   Monday-based week that contains the start date.
 * - monthly: every N months counted from the start month. Without days: the
 *   start's day of month (rolled to the month's last day when short, always
 *   measured from the start's own day: 31 Jan → 29 Feb → 31 Mar). With days
 *   (1–31): those days each live month, a day past the month's end rolling to
 *   its last day (two days rolling onto the same date fire once), never before
 *   the start.
 * - yearly: every N years on the start's anniversary (29 Feb → 28 Feb).
 *
 * End rules: never, until a date (inclusive), or after a count of firings
 * counted from the start (a skipped occurrence still counts as one).
 */
import {
  type Day,
  addMonthsRolled,
  civilFromDays,
  daysFromCivil,
  daysInMonth,
  formatShortDate,
  fromMonthIndex,
  isoWeekday,
  joinAnd,
  monthIndex,
  monthShort,
  mondayOf,
  ordinal,
  weekdayShort,
} from './dates.ts';

export const FREQ_RULES = ['once', 'daily', 'weekly', 'monthly', 'yearly'] as const;
export type FreqRule = (typeof FREQ_RULES)[number];

export const MAX_INTERVAL = 999;
export const MAX_COUNT = 10_000;
/** Safety bound on generated firings per series per computation. */
export const FIRE_CAP = 200_000;

export interface Frequency {
  readonly rule: FreqRule;
  /** Every N units (1 for once). */
  readonly interval: number;
  /** Weekdays 1..7 (weekly) or month days 1..31 (monthly); sorted, unique; else empty. */
  readonly days: readonly number[];
}

export type EndRule =
  | { readonly mode: 'never' }
  | { readonly mode: 'until'; readonly until: Day }
  | { readonly mode: 'count'; readonly count: number };

export const ONCE: Frequency = Object.freeze({ rule: 'once', interval: 1, days: Object.freeze([]) as readonly number[] });

export function ruleTakesDays(rule: FreqRule): boolean {
  return rule === 'weekly' || rule === 'monthly';
}

/**
 * Validates and canonicalises a frequency. Returns an error message instead
 * of throwing so callers can surface it next to the field.
 */
export function normalizeFrequency(
  rule: FreqRule,
  interval: number,
  days: readonly number[],
): { ok: true; value: Frequency } | { ok: false; error: string } {
  if (!Number.isInteger(interval) || interval < 1 || interval > MAX_INTERVAL) {
    return { ok: false, error: `Repeat every 1–${MAX_INTERVAL}` };
  }
  if (rule === 'once' && interval !== 1) return { ok: false, error: 'A one-off has no interval' };
  const sorted = [...new Set(days)].sort((a, b) => a - b);
  if (!ruleTakesDays(rule) && sorted.length > 0) {
    return { ok: false, error: 'Days can only be picked for weekly and monthly repeats' };
  }
  if (rule === 'weekly' && sorted.some((d) => !Number.isInteger(d) || d < 1 || d > 7)) {
    return { ok: false, error: 'Weekdays must be Mon–Sun' };
  }
  if (rule === 'monthly' && sorted.some((d) => !Number.isInteger(d) || d < 1 || d > 31)) {
    return { ok: false, error: 'Days of the month must be 1–31' };
  }
  return { ok: true, value: { rule, interval: rule === 'once' ? 1 : interval, days: sorted } };
}

export interface FireWindow {
  /** First day of interest (inclusive). */
  from: Day;
  /** Last day of interest (inclusive). */
  to: Day;
  end: EndRule;
  cap?: number;
}

/**
 * Calls `emit` for every firing of `f` (started on `start`) inside
 * [from, to], in ascending order, honouring the end rule. Firings before the
 * window still count towards a count-based end.
 */
export function forEachFire(f: Frequency, start: Day, w: FireWindow, emit: (day: Day) => void): void {
  const hardEnd = w.end.mode === 'until' ? Math.min(w.to, w.end.until) : w.to;
  const maxCount = w.end.mode === 'count' ? w.end.count : Number.POSITIVE_INFINITY;
  const cap = w.cap ?? FIRE_CAP;
  if (hardEnd < w.from || maxCount < 1 || start > hardEnd) return;
  const from = w.from;
  let n = 0;
  // Returns false when generation must stop.
  const take = (d: Day): boolean => {
    if (d > hardEnd || n >= maxCount || n >= cap) return false;
    n++;
    if (d >= from) emit(d);
    return true;
  };
  const N = f.interval;
  switch (f.rule) {
    case 'once':
      take(start);
      return;
    case 'daily': {
      // Without a count we can jump straight to the window.
      let k = maxCount === Number.POSITIVE_INFINITY && from > start ? Math.ceil((from - start) / N) : 0;
      for (; ; k++) if (!take(start + k * N)) return;
    }
    case 'weekly': {
      if (f.days.length === 0) {
        const step = 7 * N;
        let k = maxCount === Number.POSITIVE_INFINITY && from > start ? Math.ceil((from - start) / step) : 0;
        for (; ; k++) if (!take(start + k * step)) return;
      }
      const monday = mondayOf(start);
      let k = 0;
      if (maxCount === Number.POSITIVE_INFINITY && from > start) {
        k = Math.max(0, Math.floor((from - monday) / (7 * N)) - 1);
      }
      for (; ; k++) {
        const ws = monday + 7 * k * N;
        if (ws > hardEnd) return;
        for (const wd of f.days) {
          const d = ws + wd - 1;
          if (d < start) continue;
          if (!take(d)) return;
        }
      }
    }
    case 'monthly':
    case 'yearly': {
      const months = f.rule === 'yearly' ? 12 * N : N;
      const s = civilFromDays(start);
      const startMi = monthIndex(s.y, s.m);
      let k = 0;
      if (maxCount === Number.POSITIVE_INFINITY && from > start) {
        const f0 = civilFromDays(from);
        k = Math.max(0, Math.floor((monthIndex(f0.y, f0.m) - startMi) / months) - 1);
      }
      if (f.rule === 'yearly' || f.days.length === 0) {
        for (; ; k++) if (!take(addMonthsRolled(start, k * months))) return;
      }
      for (; ; k++) {
        const { y, m } = fromMonthIndex(startMi + k * months);
        const first = daysFromCivil(y, m, 1);
        if (first > hardEnd) return;
        const dim = daysInMonth(y, m);
        let last = 0;
        for (const md of f.days) {
          const dd = md > dim ? dim : md;
          if (dd === last) continue;
          last = dd;
          const d = first + dd - 1;
          if (d < start) continue;
          if (!take(d)) return;
        }
      }
    }
  }
}

/** Firings of `f` in [from, to] as an array. */
export function fireDays(f: Frequency, start: Day, w: FireWindow): Day[] {
  const out: Day[] = [];
  forEachFire(f, start, w, (d) => out.push(d));
  return out;
}

/** Whether `f` (from `start`, with `end`) fires on `day`. */
export function firesOn(f: Frequency, start: Day, end: EndRule, day: Day): boolean {
  let hit = false;
  forEachFire(f, start, { from: day, to: day, end }, () => {
    hit = true;
  });
  return hit;
}

/** The last firing on or before `limit`, or null. Bounded by FIRE_CAP. */
export function lastFireOnOrBefore(f: Frequency, start: Day, end: EndRule, limit: Day): Day | null {
  let last: Day | null = null;
  forEachFire(f, start, { from: start, to: limit, end }, (d) => {
    last = d;
  });
  return last;
}

/** The first firing on or after `day`, within `horizon` days, or null. */
export function nextFireOnOrAfter(f: Frequency, start: Day, end: EndRule, day: Day, horizon = 3660): Day | null {
  let first: Day | null = null;
  forEachFire(f, start, { from: day, to: day + horizon, end, cap: FIRE_CAP }, (d) => {
    if (first === null) first = d;
  });
  return first;
}

/** The final firing of a series that ends (until / count), or null for never. */
export function finalFire(f: Frequency, start: Day, end: EndRule): Day | null {
  if (f.rule === 'once') return start;
  if (end.mode === 'never') return null;
  const limit = end.mode === 'until' ? end.until : start + 366 * 1000;
  return lastFireOnOrBefore(f, start, end, limit);
}

/** Number of firings from the start through `through` (inclusive). */
export function countFiresThrough(f: Frequency, start: Day, end: EndRule, through: Day): number {
  let n = 0;
  forEachFire(f, start, { from: start, to: through, end }, () => {
    n++;
  });
  return n;
}

// ---------------------------------------------------------------------------
// Phrases.

/** "Once", "Every day", "Every 3 days", "Every week", "Every 2 weeks", "Monthly", … */
export function cadencePhrase(f: Frequency): string {
  const n = f.interval;
  switch (f.rule) {
    case 'once':
      return 'Once';
    case 'daily':
      return n === 1 ? 'Every day' : `Every ${n} days`;
    case 'weekly':
      return n === 1 ? 'Every week' : n === 2 ? 'Every fortnight' : `Every ${n} weeks`;
    case 'monthly':
      return n === 1 ? 'Every month' : `Every ${n} months`;
    case 'yearly':
      return n === 1 ? 'Every year' : `Every ${n} years`;
  }
}

/**
 * "Once on 8 Oct 2026", "Every week on Mon, Wed", "Every weekday", "Every month on
 * the 1st and 15th". `compact` (list rows) drops the one-off date.
 */
export function describeFrequency(f: Frequency, start: Day, compact = false): string {
  if (f.rule === 'once') return compact ? 'Once' : `Once on ${formatShortDate(start)}`;
  const base = cadencePhrase(f);
  if (f.rule === 'daily') return base;
  // No days picked: it repeats on the start date's weekday, day of the month or date.
  const s = civilFromDays(start);
  if (f.rule === 'yearly') return `${base} on ${s.d} ${monthShort(s.m)}`;
  if (f.rule === 'weekly') {
    const days = f.days.length > 0 ? [...f.days].sort((a, b) => a - b) : [isoWeekday(start)];
    if (days.length === 7 && f.interval === 1) return 'Every day';
    if (days.join() === '1,2,3,4,5') return f.interval === 1 ? 'Every weekday' : `${base} on weekdays`;
    return `${base} on ${days.map((d) => weekdayShort(d)).join(', ')}`;
  }
  const monthDays = f.days.length > 0 ? f.days : [s.d];
  const short = !compact && monthDays.some((d) => d >= 29);
  return `${base} on the ${joinAnd(monthDays.map(ordinal))}${short ? ' (or the last day)' : ''}`;
}

/** "until 3 Mar 2027", "12 times", "" (never). */
export function describeEnd(end: EndRule): string {
  switch (end.mode) {
    case 'never':
      return '';
    case 'until':
      return `until ${formatShortDate(end.until)}`;
    case 'count':
      return end.count === 1 ? 'once' : `${end.count} times`;
  }
}
