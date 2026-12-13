/**
 * Calendar math on integer day numbers.
 *
 * A `Day` is the number of whole days since 1970-01-01 in the proleptic
 * Gregorian calendar. Day numbers have no time of day and no time zone, so
 * they are immune to DST shifts and are cheap to compare, hash and step.
 * Every date in the app (seed dates, event dates, the timeline's x axis) is a
 * Day internally and an ISO `YYYY-MM-DD` string on the wire and in storage.
 */

/** Days since 1970-01-01 (may be negative). */
export type Day = number;

export interface Civil {
  readonly y: number;
  /** 1..12 */
  readonly m: number;
  /** 1..31 */
  readonly d: number;
}

/** Earliest and latest dates the app accepts anywhere. */
export const MIN_YEAR = 1900;
export const MAX_YEAR = 2199;
export const MIN_DAY: Day = daysFromCivil(MIN_YEAR, 1, 1);
export const MAX_DAY: Day = daysFromCivil(MAX_YEAR, 12, 31);

/** Howard Hinnant's days_from_civil: exact for every Gregorian date. */
export function daysFromCivil(y: number, m: number, d: number): Day {
  const yy = m <= 2 ? y - 1 : y;
  const era = Math.floor(yy / 400);
  const yoe = yy - era * 400;
  const mp = (m + 9) % 12;
  const doy = Math.floor((153 * mp + 2) / 5) + d - 1;
  const doe = yoe * 365 + Math.floor(yoe / 4) - Math.floor(yoe / 100) + doy;
  return era * 146097 + doe - 719468;
}

/** Inverse of {@link daysFromCivil}. */
export function civilFromDays(z: Day): Civil {
  const zz = z + 719468;
  const era = Math.floor(zz / 146097);
  const doe = zz - era * 146097;
  const yoe = Math.floor((doe - Math.floor(doe / 1460) + Math.floor(doe / 36524) - Math.floor(doe / 146096)) / 365);
  const doy = doe - (365 * yoe + Math.floor(yoe / 4) - Math.floor(yoe / 100));
  const mp = Math.floor((5 * doy + 2) / 153);
  const d = doy - Math.floor((153 * mp + 2) / 5) + 1;
  const m = mp < 10 ? mp + 3 : mp - 9;
  const y = yoe + era * 400 + (m <= 2 ? 1 : 0);
  return { y, m, d };
}

export function isLeapYear(y: number): boolean {
  return (y % 4 === 0 && y % 100 !== 0) || y % 400 === 0;
}

const MONTH_DAYS = [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31] as const;

export function daysInMonth(y: number, m: number): number {
  if (m === 2) return isLeapYear(y) ? 29 : 28;
  return MONTH_DAYS[m - 1] ?? 30;
}

const ISO_RE = /^(\d{4})-(\d{2})-(\d{2})$/;

/** True when `s` is a real calendar date `YYYY-MM-DD` within the app's range. */
export function isIsoDate(s: unknown): s is string {
  if (typeof s !== 'string') return false;
  const m = ISO_RE.exec(s);
  if (!m) return false;
  const y = Number(m[1]);
  const mo = Number(m[2]);
  const d = Number(m[3]);
  if (y < MIN_YEAR || y > MAX_YEAR || mo < 1 || mo > 12 || d < 1) return false;
  return d <= daysInMonth(y, mo);
}

/** Parses `YYYY-MM-DD`; throws a RangeError for anything else. */
export function parseDay(s: string): Day {
  if (!isIsoDate(s)) throw new RangeError(`Invalid date: ${s}`);
  return daysFromCivil(Number(s.slice(0, 4)), Number(s.slice(5, 7)), Number(s.slice(8, 10)));
}

function pad2(n: number): string {
  return n < 10 ? `0${n}` : String(n);
}

export function formatDay(day: Day): string {
  const { y, m, d } = civilFromDays(day);
  return `${String(y).padStart(4, '0')}-${pad2(m)}-${pad2(d)}`;
}

/** ISO weekday: 1 = Monday … 7 = Sunday. (1970-01-01 was a Thursday.) */
export function isoWeekday(day: Day): number {
  return (((day + 3) % 7) + 7) % 7 + 1;
}

/** The Monday on or before `day`. */
export function mondayOf(day: Day): Day {
  return day - (isoWeekday(day) - 1);
}

/** First day of the month containing `day`. */
export function monthStart(day: Day): Day {
  const { y, m } = civilFromDays(day);
  return daysFromCivil(y, m, 1);
}

/** Months since 1970-01 (0-based) for a year and 1-based month. */
export function monthIndex(y: number, m: number): number {
  return y * 12 + (m - 1);
}

export function fromMonthIndex(mi: number): { y: number; m: number } {
  const y = Math.floor(mi / 12);
  return { y, m: mi - y * 12 + 1 };
}

/**
 * `day` moved by `months` whole months, keeping its day of the month and
 * rolling to the target month's last day when that month is shorter
 * (31 Jan + 1 month = 28/29 Feb; measured from the original day each time).
 */
export function addMonthsRolled(day: Day, months: number): Day {
  const { y, m, d } = civilFromDays(day);
  const t = fromMonthIndex(monthIndex(y, m) + months);
  return daysFromCivil(t.y, t.m, Math.min(d, daysInMonth(t.y, t.m)));
}

/** Today's date in the device's local time zone. */
export function todayLocal(now: Date = new Date()): Day {
  return daysFromCivil(now.getFullYear(), now.getMonth() + 1, now.getDate());
}

/** A Day as a local-midnight JS Date (for <input type="date"> and Intl). */
export function dayToLocalDate(day: Day): Date {
  const { y, m, d } = civilFromDays(day);
  return new Date(y, m - 1, d);
}

export function clampDay(day: Day): Day {
  return Math.min(MAX_DAY, Math.max(MIN_DAY, day));
}

// ---------------------------------------------------------------------------
// Australian financial year (1 July – 30 June) and its quarters.

/** The financial year a day falls in, named by the year it ends (FY2026 = 1 Jul 2025 – 30 Jun 2026). */
export function financialYearOf(day: Day): number {
  const { y, m } = civilFromDays(day);
  return m >= 7 ? y + 1 : y;
}

export function financialYearStart(fy: number): Day {
  return daysFromCivil(fy - 1, 7, 1);
}

export function financialYearEnd(fy: number): Day {
  return daysFromCivil(fy, 6, 30);
}

/** Financial quarter 1..4 (Q1 = Jul–Sep). */
export function financialQuarterOf(day: Day): number {
  const { m } = civilFromDays(day);
  return Math.floor(((m + 5) % 12) / 3) + 1;
}

// ---------------------------------------------------------------------------
// Formatting (locale-light, deterministic: used by both server and client).

export const MONTH_SHORT = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'] as const;
export const MONTH_LONG = [
  'January', 'February', 'March', 'April', 'May', 'June',
  'July', 'August', 'September', 'October', 'November', 'December',
] as const;
export const WEEKDAY_SHORT = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'] as const;
export const WEEKDAY_LONG = ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday'] as const;

export function monthShort(m: number): string {
  return MONTH_SHORT[m - 1] ?? '';
}

export function weekdayShort(isoDay: number): string {
  return WEEKDAY_SHORT[isoDay - 1] ?? '';
}

/** "8 Oct 2026" */
export function formatShortDate(day: Day): string {
  const { y, m, d } = civilFromDays(day);
  return `${d} ${monthShort(m)} ${y}`;
}

/** "Thu 8 Oct" (year added when it differs from `refYear`). */
export function formatDayLabel(day: Day, refYear?: number): string {
  const { y, m, d } = civilFromDays(day);
  const base = `${weekdayShort(isoWeekday(day))} ${d} ${monthShort(m)}`;
  return refYear === undefined || refYear === y ? base : `${base} ${y}`;
}

/** "today", "tomorrow", or the day as formatDayLabel gives it. */
export function formatRelativeDay(day: Day, today: Day): string {
  if (day === today) return 'today';
  if (day === today + 1) return 'tomorrow';
  return formatDayLabel(day, civilFromDays(today).y);
}

/** 1st 2nd 3rd 4th … 11th 12th 13th … 21st 22nd 23rd … */
export function ordinal(n: number): string {
  const teen = n % 100 >= 11 && n % 100 <= 13;
  if (teen) return `${n}th`;
  switch (n % 10) {
    case 1:
      return `${n}st`;
    case 2:
      return `${n}nd`;
    case 3:
      return `${n}rd`;
    default:
      return `${n}th`;
  }
}

/** "a", "a and b", "a, b and c" */
export function joinAnd(parts: readonly string[]): string {
  if (parts.length <= 1) return parts[0] ?? '';
  return `${parts.slice(0, -1).join(', ')} and ${parts[parts.length - 1]}`;
}
