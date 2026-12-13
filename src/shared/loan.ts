/**
 * Loans: terms, validation and the bank-style interest maths (a port of the
 * old `budget_loan` Dart package, spec 002 / 004).
 *
 * Money is integer cents and dates are {@link Day} numbers. Rates stay the
 * decimal strings people typed ("6.40"); the maths turns them into exact
 * integers with {@link rateUnits} (percent × 10⁴). Products that can pass
 * 2⁵³ are done in BigInt, so every figure is exact:
 *
 * - Daily accrual is kept in units of 10⁻¹⁰ dollars (10⁻⁸ cents). One day's
 *   accrual is round_half_up(base¢ × rateUnits × 100 / yearDays) units, which
 *   is the Dart's round_half_up(base$ × pct / 100 / yearDays, 10 dp).
 * - A charge is the accrual rounded half up to the cent; the rest is dropped
 *   (the accrual restarts at 0).
 * - The annuity factor 1 − (1 + r)⁻ⁿ is computed in double exactly like the
 *   Dart (`Math.pow`), turned into an exact decimal from its shortest string,
 *   and the rest is exact rational arithmetic rounded up to the cent.
 *
 * The `loan` JSON is the stored form of {@link LoanTerms} (schema v1). The
 * old formula keys (`termYearsExpr`, `termMonthsExpr`, `chargeDayExpr`,
 * `ratePctExpr`) are not supported and are rejected as unknown keys.
 */
import { type Day, addMonthsRolled, civilFromDays, daysInMonth, formatDay, formatShortDate, isIsoDate, isLeapYear, parseDay } from './dates.ts';

// ---------------------------------------------------------------------------
// Terms

export const LOAN_MODES = ['simple', 'advanced'] as const;
export type LoanMode = (typeof LOAN_MODES)[number];
export const INTEREST_TYPES = ['reducing', 'flat'] as const;
export type InterestType = (typeof INTEREST_TYPES)[number];
export const REPAYMENT_FREQUENCIES = ['weekly', 'fortnightly', 'monthly'] as const;
export type RepaymentFrequency = (typeof REPAYMENT_FREQUENCIES)[number];
export const CHARGE_SCHEDULES = ['monthly', 'onRepaymentDates'] as const;
export type ChargeSchedule = (typeof CHARGE_SCHEDULES)[number];
/** The day of the month a `monthly` schedule charges on: the start's day, the month's last day (end of day), or day 1–31 (rolled to the month end). */
export type ChargeDay = 'anniversary' | 'monthEnd' | number;
export const DAY_COUNTS = ['365', 'actual'] as const;
export type DayCount = (typeof DAY_COUNTS)[number];
export const RATE_TYPES = ['fixed', 'variable'] as const;
export type RateType = (typeof RATE_TYPES)[number];

export interface RatePeriod {
  /** Inclusive start, YYYY-MM-DD. */
  from: string;
  /** Annual percent as typed: up to 3 integer digits and 4 decimals, 0–100. */
  ratePct: string;
  type: RateType;
  interestOnly: boolean;
  offsetApplies: boolean;
}

/** The `loan` JSON of a loan event (schema v1), defaults filled. */
export interface LoanTerms {
  v: 1;
  mode: LoanMode;
  interestType: InterestType;
  termMonths: number;
  repaymentFrequency: RepaymentFrequency;
  /** Null until {@link withLoanDefaults} fills it (start + one period). */
  firstRepaymentDate: string | null;
  chargeSchedule: ChargeSchedule;
  /** Null with the `onRepaymentDates` schedule. */
  chargeDay: ChargeDay | null;
  dayCount: DayCount;
  ratePeriods: RatePeriod[];
}

/** A problem with loan terms: `path` names the field ('termMonths', 'ratePeriods.1.from'; '' for the whole object). */
export interface LoanIssue {
  path: string;
  message: string;
}

export type LoanParseResult = { ok: true; terms: LoanTerms } | { ok: false; issue: LoanIssue };

/** Largest accepted `loan` JSON (compact UTF-8), in bytes. */
export const MAX_LOAN_JSON_BYTES = 16 * 1024;
/** Most rate periods a loan may have. */
export const MAX_RATE_PERIODS = 120;
export const MAX_TERM_MONTHS = 600;

/** Repayments per year (the annual-split convention). */
export function repaymentsPerYear(f: RepaymentFrequency): number {
  return f === 'weekly' ? 52 : f === 'fortnightly' ? 26 : 12;
}

const TOP_KEYS: ReadonlySet<string> = new Set([
  'v',
  'mode',
  'interestType',
  'termMonths',
  'repaymentFrequency',
  'firstRepaymentDate',
  'chargeSchedule',
  'chargeDay',
  'dayCount',
  'ratePeriods',
]);
const PERIOD_KEYS: ReadonlySet<string> = new Set(['from', 'ratePct', 'type', 'interestOnly', 'offsetApplies']);
const RATE_RE = /^\d{1,3}(\.\d{1,4})?$/;
/** Guard against parsing absurdly long strings before the size rule applies. */
const MAX_RAW_STRING = 1024 * 1024;

const MSG = {
  notObject: 'The loan details must be an object',
  notJson: 'The loan details are not valid JSON',
  tooBig: 'The loan details are too large (16 KB at most)',
  unknown: (k: string) => `"${k}" is not a loan setting`,
  version: 'Unsupported loan format version',
  mode: 'Choose simple or advanced',
  interestType: 'Choose reducing or flat interest',
  term: `Enter a term of 1 to ${MAX_TERM_MONTHS} months`,
  frequency: 'Choose weekly, fortnightly or monthly repayments',
  date: 'Enter a valid date (YYYY-MM-DD)',
  schedule: 'Choose monthly charging or charging on repayment dates',
  flatSchedule: 'A flat-rate loan charges interest on repayment dates',
  chargeDayNotAllowed: 'A charge day applies only to monthly charging',
  chargeDay: 'Choose the anniversary, the month end or a day from 1 to 31',
  dayCount: 'Choose a 365-day or an actual day count',
  flatDayCount: 'A flat-rate loan uses a 365-day count',
  noPeriods: 'Add a rate',
  tooManyPeriods: `A loan can have at most ${MAX_RATE_PERIODS} rates`,
  flatOneRate: 'A flat-rate loan has one fixed rate',
  simpleOneRate: 'Simple mode has one rate',
  periodNotObject: 'Each rate must be an object',
  rate: 'Enter a rate from 0 to 100 with up to 4 decimal places',
  rateType: 'Choose fixed or variable',
  bool: 'Must be true or false',
  flatInterestOnly: 'A flat-rate loan cannot be interest-only',
  simpleInterestOnly: 'Interest-only needs advanced mode',
  flatOffset: 'A flat-rate loan cannot use an offset',
  ascending: 'Must be after the previous rate change',
  firstFrom: (start: Day) => `The first rate must start on the loan start date (${formatShortDate(start)})`,
  beforeEnd: (end: Day) => `Must be before the term end ${formatShortDate(end)}`,
  firstRepayment: (latest: Day) => `The first repayment must be after the start and no later than ${formatShortDate(latest)}`,
  flatNoRepayments: 'The first repayment must be on or before the term end',
} as const;

class IssueError extends Error {
  constructor(readonly issue: LoanIssue) {
    super(issue.message);
  }
}

function fail(path: string, message: string): never {
  throw new IssueError({ path, message });
}

function isRecord(v: unknown): v is Record<string, unknown> {
  return typeof v === 'object' && v !== null && !Array.isArray(v);
}

function isOneOf<T extends string>(v: unknown, values: readonly T[]): v is T {
  return typeof v === 'string' && (values as readonly string[]).includes(v);
}

function absent(v: unknown): v is null | undefined {
  return v === null || v === undefined;
}

function utf8Length(s: string): number {
  return new TextEncoder().encode(s).length;
}

function pick<T extends string>(m: Record<string, unknown>, key: string, values: readonly T[], path: string, message: string): T | null {
  const v = m[key];
  if (absent(v)) return null;
  if (isOneOf(v, values)) return v;
  return fail(path, message);
}

function pickBool(m: Record<string, unknown>, key: string, path: string): boolean | null {
  const v = m[key];
  if (absent(v)) return null;
  if (typeof v === 'boolean') return v;
  return fail(path, MSG.bool);
}

function pickDate(v: unknown, path: string): string {
  if (isIsoDate(v)) return v;
  return fail(path, MSG.date);
}

function parseOrThrow(raw: unknown): LoanTerms {
  let value: unknown = raw;
  if (typeof raw === 'string') {
    if (raw.length > MAX_RAW_STRING) fail('', MSG.tooBig);
    try {
      value = JSON.parse(raw) as unknown;
    } catch {
      fail('', MSG.notJson);
    }
  }
  if (!isRecord(value)) fail('', MSG.notObject);
  let encoded: string;
  try {
    encoded = JSON.stringify(value);
  } catch {
    fail('', MSG.notObject);
  }
  if (utf8Length(encoded) > MAX_LOAN_JSON_BYTES) fail('', MSG.tooBig);
  const m = value;
  for (const k of Object.keys(m)) if (!TOP_KEYS.has(k)) fail(k, MSG.unknown(k));
  if (m.v !== 1) fail('v', MSG.version);
  const mode = pick(m, 'mode', LOAN_MODES, 'mode', MSG.mode) ?? fail('mode', MSG.mode);
  const interestType = pick(m, 'interestType', INTEREST_TYPES, 'interestType', MSG.interestType) ?? 'reducing';
  const flat = interestType === 'flat';
  const term = m.termMonths;
  if (typeof term !== 'number' || !Number.isInteger(term) || term < 1 || term > MAX_TERM_MONTHS) fail('termMonths', MSG.term);
  const freq =
    pick(m, 'repaymentFrequency', REPAYMENT_FREQUENCIES, 'repaymentFrequency', MSG.frequency) ?? fail('repaymentFrequency', MSG.frequency);
  const first = absent(m.firstRepaymentDate) ? null : pickDate(m.firstRepaymentDate, 'firstRepaymentDate');
  const schedule = pick(m, 'chargeSchedule', CHARGE_SCHEDULES, 'chargeSchedule', MSG.schedule) ?? (flat ? 'onRepaymentDates' : 'monthly');
  if (flat && schedule !== 'onRepaymentDates') fail('chargeSchedule', MSG.flatSchedule);
  const rawDay = m.chargeDay;
  let chargeDay: ChargeDay | null = null;
  if (schedule === 'onRepaymentDates') {
    if (!absent(rawDay)) fail('chargeDay', MSG.chargeDayNotAllowed);
  } else if (absent(rawDay) || rawDay === 'anniversary') {
    chargeDay = 'anniversary';
  } else if (rawDay === 'monthEnd') {
    chargeDay = 'monthEnd';
  } else if (typeof rawDay === 'number' && Number.isInteger(rawDay) && rawDay >= 1 && rawDay <= 31) {
    chargeDay = rawDay;
  } else {
    fail('chargeDay', MSG.chargeDay);
  }
  const dayCount = pick(m, 'dayCount', DAY_COUNTS, 'dayCount', MSG.dayCount) ?? '365';
  if (flat && dayCount !== '365') fail('dayCount', MSG.flatDayCount);
  const rawPeriods = m.ratePeriods;
  if (!Array.isArray(rawPeriods) || rawPeriods.length === 0) fail('ratePeriods', MSG.noPeriods);
  const list: readonly unknown[] = rawPeriods;
  if (list.length > MAX_RATE_PERIODS) fail('ratePeriods', MSG.tooManyPeriods);
  if ((mode === 'simple' || flat) && list.length !== 1) fail('ratePeriods', flat ? MSG.flatOneRate : MSG.simpleOneRate);
  const periods: RatePeriod[] = [];
  for (let i = 0; i < list.length; i++) {
    const at = `ratePeriods.${i}`;
    const p = list[i];
    if (!isRecord(p)) fail(at, MSG.periodNotObject);
    for (const k of Object.keys(p)) if (!PERIOD_KEYS.has(k)) fail(`${at}.${k}`, MSG.unknown(k));
    const from = pickDate(p.from, `${at}.from`);
    const rate = p.ratePct;
    if (typeof rate !== 'string' || !RATE_RE.test(rate) || rateUnits(rate) > 100 * RATE_SCALE) fail(`${at}.ratePct`, MSG.rate);
    const type = pick(p, 'type', RATE_TYPES, `${at}.type`, MSG.rateType) ?? 'fixed';
    if (flat && type !== 'fixed') fail(`${at}.type`, MSG.flatOneRate);
    const interestOnly = pickBool(p, 'interestOnly', `${at}.interestOnly`) ?? false;
    if (interestOnly && (flat || mode === 'simple')) fail(`${at}.interestOnly`, flat ? MSG.flatInterestOnly : MSG.simpleInterestOnly);
    const offsetApplies = pickBool(p, 'offsetApplies', `${at}.offsetApplies`) ?? !flat;
    if (flat && offsetApplies) fail(`${at}.offsetApplies`, MSG.flatOffset);
    // ISO dates of one format compare as strings.
    const prev = periods[periods.length - 1];
    if (prev !== undefined && from <= prev.from) fail(`${at}.from`, MSG.ascending);
    periods.push({ from, ratePct: rate, type, interestOnly, offsetApplies });
  }
  return {
    v: 1,
    mode,
    interestType,
    termMonths: term,
    repaymentFrequency: freq,
    firstRepaymentDate: first,
    chargeSchedule: schedule,
    chargeDay,
    dayCount,
    ratePeriods: periods,
  };
}

/**
 * Parses the `loan` JSON (an object, or its JSON text) and checks its shape
 * and every rule that needs no start date (see {@link validateLoanTerms} for
 * the rest). Defaults are filled; unknown keys, wrong types and JSON over
 * {@link MAX_LOAN_JSON_BYTES} are rejected. Never throws.
 */
export function parseLoanTerms(raw: unknown): LoanParseResult {
  try {
    return { ok: true, terms: parseOrThrow(raw) };
  } catch (e) {
    if (e instanceof IssueError) return { ok: false, issue: e.issue };
    throw e;
  }
}

/**
 * Every rule for a loan drawn on `start`: the shape rules of
 * {@link parseLoanTerms} (so a form can call this alone), then the rules
 * that need the start date. Null when the terms are valid.
 */
export function validateLoanTerms(terms: LoanTerms, start: Day): LoanIssue | null {
  const parsed = parseLoanTerms(terms);
  if (!parsed.ok) return parsed.issue;
  const t = parsed.terms;
  const end = loanTermEnd(t, start);
  if (parseDay(t.ratePeriods[0]!.from) !== start) return { path: 'ratePeriods.0.from', message: MSG.firstFrom(start) };
  for (let i = 0; i < t.ratePeriods.length; i++) {
    if (parseDay(t.ratePeriods[i]!.from) >= end) return { path: `ratePeriods.${i}.from`, message: MSG.beforeEnd(end) };
  }
  const first = firstRepayment(t, start);
  const latest = stepPeriod(t.repaymentFrequency, start, 1);
  if (first <= start || first > latest || first > end) {
    return { path: 'firstRepaymentDate', message: MSG.firstRepayment(latest > end ? end : latest) };
  }
  if (t.interestType === 'flat' && repaymentDates(t, start, end).length === 0) {
    return { path: 'firstRepaymentDate', message: MSG.flatNoRepayments };
  }
  return null;
}

/** These terms with the first repayment date filled from `start`. */
export function withLoanDefaults(terms: LoanTerms, start: Day): LoanTerms {
  return { ...terms, firstRepaymentDate: formatDay(firstRepayment(terms, start)) };
}

/** `addMonthsRolled(start, termMonths)`. */
export function loanTermEnd(terms: Pick<LoanTerms, 'termMonths'>, start: Day): Day {
  return addMonthsRolled(start, terms.termMonths);
}

function stepPeriod(f: RepaymentFrequency, anchor: Day, k: number): Day {
  switch (f) {
    case 'weekly':
      return anchor + 7 * k;
    case 'fortnightly':
      return anchor + 14 * k;
    case 'monthly':
      return addMonthsRolled(anchor, k);
  }
}

/** The stored first repayment date, else start + one repayment period. */
export function firstRepayment(terms: Pick<LoanTerms, 'firstRepaymentDate' | 'repaymentFrequency'>, start: Day): Day {
  return terms.firstRepaymentDate !== null ? parseDay(terms.firstRepaymentDate) : stepPeriod(terms.repaymentFrequency, start, 1);
}

/** The k-th (k ≥ 0) repayment-schedule date R_k (monthly dates roll from the first's own day). */
export function repaymentDate(terms: Pick<LoanTerms, 'firstRepaymentDate' | 'repaymentFrequency'>, start: Day, k: number): Day {
  return stepPeriod(terms.repaymentFrequency, firstRepayment(terms, start), k);
}

/** Repayment-schedule dates from the first repayment through `until` (inclusive). */
export function repaymentDates(terms: Pick<LoanTerms, 'firstRepaymentDate' | 'repaymentFrequency'>, start: Day, until: Day): Day[] {
  const first = firstRepayment(terms, start);
  const out: Day[] = [];
  for (let k = 0; ; k++) {
    const d = stepPeriod(terms.repaymentFrequency, first, k);
    if (d > until) return out;
    out.push(d);
  }
}

/** Whether `d` is a repayment-schedule date (any k ≥ 0, unbounded). */
export function isRepaymentDate(terms: Pick<LoanTerms, 'firstRepaymentDate' | 'repaymentFrequency'>, start: Day, d: Day): boolean {
  return onSchedule(terms.repaymentFrequency, firstRepayment(terms, start), d);
}

function onSchedule(f: RepaymentFrequency, first: Day, d: Day): boolean {
  if (d < first) return false;
  if (f !== 'monthly') return (d - first) % (f === 'weekly' ? 7 : 14) === 0;
  const fd = civilFromDays(first).d;
  const c = civilFromDays(d);
  return c.d === Math.min(fd, daysInMonth(c.y, c.m));
}

/** The rate period in force on `d` (the last with from ≤ d); the first before the loan starts. */
export function periodOn(terms: Pick<LoanTerms, 'ratePeriods'>, d: Day): RatePeriod {
  const periods = terms.ratePeriods;
  let p = periods[0];
  if (p === undefined) throw new RangeError('A loan needs at least one rate period');
  for (const r of periods) {
    if (parseDay(r.from) > d) break;
    p = r;
  }
  return p;
}

// ---------------------------------------------------------------------------
// Exact arithmetic helpers

/** rateUnits per 1 % (rates have at most 4 decimals). */
const RATE_SCALE = 10_000;
const B_RATE_SCALE = 10_000n;

/** "6.40" → 64000: the percent × 10⁴, exact from the string. Throws a RangeError for anything but 0–999 with ≤ 4 decimals. */
export function rateUnits(ratePct: string): number {
  if (!RATE_RE.test(ratePct)) throw new RangeError(`Invalid rate: ${ratePct}`);
  const dot = ratePct.indexOf('.');
  const int = dot < 0 ? ratePct : ratePct.slice(0, dot);
  const frac = dot < 0 ? '' : ratePct.slice(dot + 1);
  return Number(int) * RATE_SCALE + Number(frac.padEnd(4, '0'));
}

function big(n: number): bigint {
  if (!Number.isInteger(n)) throw new RangeError(`Not a whole number of cents: ${n}`);
  return BigInt(n);
}

const POW10: bigint[] = [];
function pow10(k: number): bigint {
  let v = POW10[k];
  if (v === undefined) {
    v = 10n ** BigInt(k);
    POW10[k] = v;
  }
  return v;
}

/** ⌊a / b⌋ for b > 0. */
function floorDiv(a: bigint, b: bigint): bigint {
  const q = a / b;
  return a % b !== 0n && a < 0n ? q - 1n : q;
}

/** ⌈a / b⌉ for b > 0. */
function ceilDiv(a: bigint, b: bigint): bigint {
  const q = a / b;
  return a % b !== 0n && a > 0n ? q + 1n : q;
}

/** a / b rounded half away from zero, for b > 0. */
function roundHalfUp(a: bigint, b: bigint): bigint {
  return a >= 0n ? (2n * a + b) / (2n * b) : -((-2n * a + b) / (2n * b));
}

/**
 * The exact decimal value of a double's shortest round-trip string (what
 * Dart's `Decimal.parse(x.toString())` gives): `coef × 10^exp`. Handles the
 * exponent forms JS uses ("8.3e-8", "1e+21").
 */
function shortestDecimal(x: number): { coef: bigint; exp: number } {
  const m = /^(-?)(\d+)(?:\.(\d+))?(?:e([+-]?\d+))?$/.exec(String(x));
  if (!m) throw new RangeError(`Not a finite number: ${x}`);
  const frac = m[3] ?? '';
  const coef = BigInt(`${m[2]!}${frac}`);
  return { coef: m[1] ? -coef : coef, exp: Number(m[4] ?? '0') - frac.length };
}

// ---------------------------------------------------------------------------
// Repayment maths

/**
 * Monthly annuity M = ceil_cents(B·r / (1 − (1 + r)⁻ⁿ)), r = ratePct / 1200
 * (the power in double, the rest exact); a 0 % rate gives ceil_cents(B / n).
 * `months` below 1 counts as 1; nothing owed gives 0.
 */
export function amortisedMonthly(balanceCents: number, ratePct: string, months: number): number {
  const n = Math.max(1, Math.trunc(months));
  if (balanceCents <= 0) return 0;
  const units = rateUnits(ratePct);
  const b = big(balanceCents);
  if (units === 0) return Number(ceilDiv(b, BigInt(n)));
  const r = Number(ratePct) / 1200;
  const factor = 1 - Math.pow(1 + r, -n);
  const { coef, exp } = shortestDecimal(factor);
  // Unreachable for rates > 0 (factor > 0), kept so a bad double cannot divide by zero.
  if (coef <= 0n) return Number(ceilDiv(b, BigInt(n)));
  // M¢ = B¢ × pct / (1200 × factor), pct = units / 10⁴, factor = coef × 10^exp.
  let num = b * BigInt(units);
  let den = 1200n * B_RATE_SCALE * coef;
  if (exp >= 0) den *= pow10(exp);
  else num *= pow10(-exp);
  return Number(ceilDiv(num, den));
}

/** Interest-only monthly figure ceil_cents(B × ratePct / 1200); nothing owed gives 0. */
export function interestOnlyMonthly(balanceCents: number, ratePct: string): number {
  if (balanceCents <= 0) return 0;
  return Number(ceilDiv(big(balanceCents) * BigInt(rateUnits(ratePct)), 1200n * B_RATE_SCALE));
}

/** A monthly figure as a repayment at `f` by the annual split: monthly unchanged, else ceil_cents(M × 12 / perYear). */
export function perFrequency(monthlyCents: number, f: RepaymentFrequency): number {
  if (f === 'monthly') return monthlyCents;
  return Number(ceilDiv(big(monthlyCents) * 12n, BigInt(repaymentsPerYear(f))));
}

/** Whole months from `from` to `termEnd`, a part month counting as one (the smallest m with addMonthsRolled(from, m) ≥ termEnd); at least 1. */
export function monthsRemaining(from: Day, termEnd: Day): number {
  const f = civilFromDays(from);
  const e = civilFromDays(termEnd);
  let m = Math.max(0, (e.y - f.y) * 12 + (e.m - f.m));
  while (m > 0 && addMonthsRolled(from, m - 1) >= termEnd) m--;
  while (addMonthsRolled(from, m) < termEnd) m++;
  return Math.max(1, m);
}

export type MinimumReason = 'start' | 'rateChange' | 'interestOnlyEnd';

/** One suggested minimum repayment, in force from `from`. */
export interface MinimumRepayment {
  from: Day;
  frequency: RepaymentFrequency;
  amountCents: number;
  /** `interestOnlyEnd`: a rate period after an interest-only one. */
  reason: MinimumReason;
  /** Reducing loans: the monthly figure `amountCents` was split from. */
  monthlyCents: number | null;
  /** Flat loans: the last repayment (P + I − (N − 1)·R). */
  finalRepaymentCents: number | null;
}

/**
 * The minimum for rate period `index` given the balance it starts from:
 * the principal for the first period, else what the walk owed at the end of
 * the day before plus the accrued interest rounded to the cent.
 */
export function minimumForPeriod(terms: LoanTerms, start: Day, index: number, owedCents: number): MinimumRepayment {
  const p = terms.ratePeriods[index];
  if (p === undefined) throw new RangeError(`No rate period ${index}`);
  const end = loanTermEnd(terms, start);
  const from = parseDay(p.from);
  const n = index === 0 ? terms.termMonths : monthsRemaining(from, end);
  const monthly = p.interestOnly ? interestOnlyMonthly(owedCents, p.ratePct) : amortisedMonthly(owedCents, p.ratePct, n);
  const reason: MinimumReason = index === 0 ? 'start' : terms.ratePeriods[index - 1]!.interestOnly && !p.interestOnly ? 'interestOnlyEnd' : 'rateChange';
  return {
    from,
    frequency: terms.repaymentFrequency,
    amountCents: perFrequency(monthly, terms.repaymentFrequency),
    reason,
    monthlyCents: monthly,
    finalRepaymentCents: null,
  };
}

/**
 * The suggested minimums: a flat loan's fixed repayment, or one per rate
 * period of a reducing loan. `owedAtBoundary` maps each later period's start
 * (index ≥ 1) to its starting balance; periods the walk did not reach are
 * left out.
 */
export function minimums(terms: LoanTerms, start: Day, principalCents: number, owedAtBoundary: ReadonlyMap<Day, number>): MinimumRepayment[] {
  if (terms.interestType === 'flat') {
    const plan = flatPlan(terms, principalCents, start);
    return [
      {
        from: start,
        frequency: terms.repaymentFrequency,
        amountCents: plan.repaymentCents,
        reason: 'start',
        monthlyCents: null,
        finalRepaymentCents: plan.finalRepaymentCents,
      },
    ];
  }
  const out = [minimumForPeriod(terms, start, 0, principalCents)];
  for (let i = 1; i < terms.ratePeriods.length; i++) {
    const b = owedAtBoundary.get(parseDay(terms.ratePeriods[i]!.from));
    if (b !== undefined) out.push(minimumForPeriod(terms, start, i, b));
  }
  return out;
}

/** A flat-rate loan's fixed plan. */
export interface FlatPlan {
  /** I = round_half_up(P × rate / 100 × termMonths / 12) to the cent. */
  totalInterestCents: number;
  /** The N repayment-schedule dates through the term end. */
  dates: Day[];
  /** Interest per date: floor_cents(I / N), the last taking the remainder. */
  instalments: number[];
  /** ceil_cents((P + I) / N). */
  repaymentCents: number;
  /** P + I − (N − 1)·R. */
  finalRepaymentCents: number;
  n: number;
}

/** Throws a RangeError when no repayment date falls in the term (validation rules it out). */
export function flatPlan(terms: LoanTerms, principalCents: number, start: Day): FlatPlan {
  const p = big(principalCents);
  const first = terms.ratePeriods[0];
  if (first === undefined) throw new RangeError('A loan needs at least one rate period');
  const total = roundHalfUp(p * BigInt(rateUnits(first.ratePct)) * BigInt(terms.termMonths), 1200n * B_RATE_SCALE);
  const dates = repaymentDates(terms, start, loanTermEnd(terms, start));
  const n = dates.length;
  if (n === 0) throw new RangeError(MSG.flatNoRepayments);
  const bn = BigInt(n);
  const each = floorDiv(total, bn);
  const last = total - each * (bn - 1n);
  const repayment = ceilDiv(p + total, bn);
  const instalments: number[] = new Array<number>(n).fill(Number(each));
  instalments[n - 1] = Number(last);
  return {
    totalInterestCents: Number(total),
    dates,
    instalments,
    repaymentCents: Number(repayment),
    finalRepaymentCents: Number(p + total - repayment * (bn - 1n)),
    n,
  };
}

/**
 * Annual % (2 dp, approximate) at which an annuity of `n` payments of
 * `repaymentCents` at `f` repays `principalCents` (bisection in double, as
 * the Dart did). Returns e.g. "18.16".
 */
export function equivalentReducingRate(principalCents: number, repaymentCents: number, n: number, f: RepaymentFrequency): string {
  const p = principalCents / 100;
  const pay = repaymentCents / 100;
  const perYear = repaymentsPerYear(f);
  let lo = 0;
  let hi = 1;
  for (let i = 0; i < 200; i++) {
    const m = (lo + hi) / 2;
    const r = m / perYear;
    const got = (p * r) / (1 - Math.pow(1 + r, -n));
    if (got < pay) lo = m;
    else hi = m;
  }
  const { coef, exp } = shortestDecimal(lo * 100);
  const hundredths = exp + 2 >= 0 ? coef * pow10(exp + 2) : roundHalfUp(coef, pow10(-(exp + 2)));
  const neg = hundredths < 0n;
  const abs = neg ? -hundredths : hundredths;
  return `${neg ? '-' : ''}${abs / 100n}.${String(abs % 100n).padStart(2, '0')}`;
}

// ---------------------------------------------------------------------------
// Offset accounts (spec 004)

/** The threshold an offset applies: max(0, threshold). A negative threshold (an overdraft buffer) counts as zero. */
export function offsetThresholdUsed(thresholdCents: number): number {
  return thresholdCents > 0 ? thresholdCents : 0;
}

/**
 * The part of an offset stream's closing balance that reduces the loan's
 * interest base: max(0, close − max(0, threshold)). Borrowed money never
 * offsets.
 */
export function offsetUsable(closeCents: number, thresholdCents: number): number {
  const u = closeCents - offsetThresholdUsed(thresholdCents);
  return u > 0 ? u : 0;
}

// ---------------------------------------------------------------------------
// Daily accrual

/** Accrual units (10⁻¹⁰ dollars) per cent. */
const UNITS_PER_CENT = 100_000_000n;
const HALF_CENT = 50_000_000n;

function unitsToCents(units: bigint): number {
  return Number((units + HALF_CENT) / UNITS_PER_CENT); // units ≥ 0
}

/**
 * One loan's interest state for a day-by-day walk (spec 002 "Daily walk").
 * For each day d, ascending from the walk's first day, call:
 * {@link chargeAtStartOfDay}, (apply the day's fixed occurrences),
 * {@link accrue}, {@link chargeAtEndOfDay}, {@link payout}. Each charge is a
 * positive number of cents the walk subtracts from the balance (null: none).
 */
export class LoanAccrual {
  readonly terms: LoanTerms;
  readonly start: Day;
  readonly principalCents: number;
  /** The flat-rate plan (null for a reducing loan). */
  readonly flat: FlatPlan | null;

  private readonly periodFrom: Day[];
  private readonly periodUnits: bigint[];
  private readonly periodOffset: boolean[];
  private periodIdx = 0;
  private readonly onRepaymentDates: boolean;
  private readonly firstRepay: Day;
  private readonly chargeDayN: number | null;
  private readonly monthEnd: boolean;
  private readonly actualDays: boolean;
  private flatNext = 0;
  private accrued = 0n;

  constructor(terms: LoanTerms, start: Day, principalCents: number) {
    if (terms.ratePeriods.length === 0) throw new RangeError('A loan needs at least one rate period');
    this.terms = terms;
    this.start = start;
    this.principalCents = principalCents;
    this.flat = terms.interestType === 'flat' ? flatPlan(terms, principalCents, start) : null;
    this.periodFrom = terms.ratePeriods.map((p) => parseDay(p.from));
    this.periodUnits = terms.ratePeriods.map((p) => BigInt(rateUnits(p.ratePct)));
    this.periodOffset = terms.ratePeriods.map((p) => p.offsetApplies);
    this.onRepaymentDates = terms.chargeSchedule === 'onRepaymentDates';
    this.firstRepay = firstRepayment(terms, start);
    // A monthly schedule without a charge day (hand-built terms) charges on the anniversary, the parsed default.
    const cd = this.onRepaymentDates ? null : (terms.chargeDay ?? 'anniversary');
    this.chargeDayN = cd === 'anniversary' ? civilFromDays(start).d : typeof cd === 'number' ? cd : null;
    this.monthEnd = cd === 'monthEnd';
    this.actualDays = terms.dayCount === 'actual';
  }

  /** Interest accrued and not yet charged, in 10⁻¹⁰ dollars. */
  accruedUnits(): bigint {
    return this.accrued;
  }

  /** Interest accrued and not yet charged, rounded half up to the cent. */
  accruedCents(): number {
    return unitsToCents(this.accrued);
  }

  /** Flat loans: instalments not yet charged. */
  pendingInstalments(): number {
    return this.flat === null ? 0 : this.flat.n - this.flatNext;
  }

  private chargeAccrued(): number | null {
    const c = unitsToCents(this.accrued);
    this.accrued = 0n;
    return c > 0 ? c : null;
  }

  /** Drops flat instalments dated before `d`: the walk passed them, or they precede its first day (their interest is in the seed). */
  private skipFlatBefore(d: Day): void {
    const plan = this.flat;
    if (plan === null) return;
    while (this.flatNext < plan.n && plan.dates[this.flatNext]! < d) this.flatNext++;
  }

  private isStartOfDayChargeDate(d: Day): boolean {
    if (d <= this.start) return false;
    if (this.onRepaymentDates) return onSchedule(this.terms.repaymentFrequency, this.firstRepay, d);
    const n = this.chargeDayN;
    if (n === null) return false;
    const c = civilFromDays(d);
    return c.d === Math.min(n, daysInMonth(c.y, c.m));
  }

  /** Step 1: the charge dated `d` covering accrual through d − 1 (reducing), or the flat instalment due on `d`. */
  chargeAtStartOfDay(d: Day): number | null {
    const plan = this.flat;
    if (plan !== null) {
      this.skipFlatBefore(d);
      if (this.flatNext < plan.n && plan.dates[this.flatNext] === d) {
        const amount = plan.instalments[this.flatNext++]!;
        return amount > 0 ? amount : null;
      }
      return null;
    }
    if (!this.isStartOfDayChargeDate(d)) return null;
    return this.chargeAccrued();
  }

  /**
   * Step 3: one day's interest on `owedCents` (≥ 0, after the day's fixed
   * occurrences) less `offsetUsableCents` when the period's `offsetApplies`.
   * No-op for flat loans and before the start.
   */
  accrue(d: Day, owedCents: number, offsetUsableCents: number | null): void {
    if (this.flat !== null || d < this.start) return;
    const from = this.periodFrom;
    if (from[this.periodIdx]! > d) this.periodIdx = 0;
    while (this.periodIdx + 1 < from.length && from[this.periodIdx + 1]! <= d) this.periodIdx++;
    const units = this.periodUnits[this.periodIdx]!;
    let base = owedCents;
    if (offsetUsableCents !== null && this.periodOffset[this.periodIdx]!) base = owedCents - offsetUsableCents;
    if (base <= 0 || units === 0n) return;
    const yearDays = this.actualDays && isLeapYear(civilFromDays(d).y) ? 366n : 365n;
    // round_half_up(base¢ × units × 100 / yearDays) on a positive value.
    this.accrued += (2n * big(base) * units * 100n + yearDays) / (2n * yearDays);
  }

  /** Step 4: the month-end charge (accrual through `d`) for the `monthEnd` charge day. */
  chargeAtEndOfDay(d: Day): number | null {
    if (this.flat !== null || !this.monthEnd) return null;
    const c = civilFromDays(d);
    if (c.d !== daysInMonth(c.y, c.m)) return null;
    return this.chargeAccrued();
  }

  /**
   * Step 5: payout interest when nothing is owed after the day's fixed
   * occurrences (`owedCents` from step 3): reducing, the accrued interest;
   * flat, every remaining instalment (no rebate).
   */
  payout(d: Day, owedCents: number): number | null {
    if (d <= this.start || owedCents > 0) return null;
    const plan = this.flat;
    if (plan !== null) {
      this.skipFlatBefore(d);
      let sum = 0;
      for (let i = this.flatNext; i < plan.n; i++) sum += plan.instalments[i]!;
      this.flatNext = plan.n;
      return sum > 0 ? sum : null;
    }
    if (this.accrued <= 0n) return null;
    return this.chargeAccrued();
  }
}
