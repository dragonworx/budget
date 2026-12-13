/**
 * Money is stored and computed as integer cents (exact; JS numbers are exact
 * integers up to 2^53, far above any balance the limits below allow).
 */

export type Cents = number;

/** Largest amount of a single transaction: $100,000,000.00. */
export const MAX_AMOUNT_CENTS: Cents = 10_000_000_000;
/** Largest magnitude of a balance-like value (seed, sync, threshold): $1,000,000,000.00. */
export const MAX_BALANCE_CENTS: Cents = 100_000_000_000;

export type MoneyParse = { ok: true; cents: Cents } | { ok: false; error: string };

const MONEY_RE = /^([+-])?\$?(\d{1,3}(?:,\d{3})+|\d+)?(?:\.(\d*))?$/;

/**
 * Parses what a person types: "1234", "1,234.5", "$12", "-40.25", ".5".
 * At most two decimal places; thousands separators must be well formed.
 */
export function parseMoney(raw: string, opts: { allowNegative?: boolean; max?: Cents } = {}): MoneyParse {
  const s = raw.trim().replace(/\s+/g, '').replace(/−/g, '-');
  if (s === '') return { ok: false, error: 'Enter an amount' };
  const m = MONEY_RE.exec(s);
  if (!m || (m[2] === undefined && (m[3] === undefined || m[3] === ''))) {
    return { ok: false, error: 'Enter a number, like 1250 or 1,250.50' };
  }
  const sign = m[1] === '-' ? -1 : 1;
  if (sign < 0 && !opts.allowNegative) return { ok: false, error: 'Enter a positive amount' };
  const whole = (m[2] ?? '0').replace(/,/g, '');
  const frac = m[3] ?? '';
  if (frac.length > 2) return { ok: false, error: 'Use at most 2 decimal places' };
  const cents = Number(whole) * 100 + Number((frac + '00').slice(0, 2));
  const max = opts.max ?? MAX_AMOUNT_CENTS;
  if (!Number.isSafeInteger(cents) || cents > max) {
    return { ok: false, error: `Amount must be at most ${formatMoney(max)}` };
  }
  return { ok: true, cents: sign * cents };
}

const groupFmt = new Intl.NumberFormat('en-AU', { maximumFractionDigits: 0 });

function groupDigits(n: number): string {
  return groupFmt.format(n);
}

export const MINUS = '−';

export interface MoneyFormat {
  /** Show "+" for positive values (deltas). */
  signed?: boolean;
  /** Drop ".00" for whole dollars. */
  trimCents?: boolean;
  /** Use the typographic minus (default) or ASCII "-" (inputs, CSV). */
  ascii?: boolean;
}

/** $1,234.56 · −$12.00 · +$5 */
export function formatMoney(cents: Cents, f: MoneyFormat = {}): string {
  const neg = cents < 0;
  const abs = Math.abs(Math.round(cents));
  const dollars = Math.floor(abs / 100);
  const rem = abs % 100;
  const body = f.trimCents && rem === 0 ? groupDigits(dollars) : `${groupDigits(dollars)}.${rem < 10 ? '0' : ''}${rem}`;
  const sign = neg ? (f.ascii ? '-' : MINUS) : f.signed && abs > 0 ? '+' : '';
  return `${sign}$${body}`;
}

/**
 * A label for an axis whose ticks are `stepCents` apart, up to `maxAbsCents` in size: compact
 * ($12.5k, $1.25M) with as many decimals as the step needs, or in full ($2,724,500) when a
 * compact label would need more than two. Neighbouring ticks never share a label.
 */
export function formatMoneyAxis(cents: Cents, stepCents: Cents, maxAbsCents: Cents): string {
  if (cents === 0) return '$0';
  const top = Math.abs(maxAbsCents) / 100;
  const unit = top >= 1e9 ? 1e9 : top >= 1e6 ? 1e6 : top >= 1e3 ? 1e3 : 1;
  const decimals = decimalPlaces(stepCents / 100 / unit);
  if (unit === 1 || decimals > 2) return formatMoney(cents, { trimCents: stepCents % 100 === 0 });
  const body = trimZero((Math.abs(cents) / 100 / unit).toFixed(decimals));
  const suffix = unit === 1e9 ? 'B' : unit === 1e6 ? 'M' : 'k';
  return `${cents < 0 ? MINUS : ''}$${body}${suffix}`;
}

/** Decimal places needed to write `x` exactly (at most 6). */
function decimalPlaces(x: number): number {
  for (let d = 0; d < 6; d++) {
    const scaled = Math.abs(x) * 10 ** d;
    if (Math.abs(scaled - Math.round(scaled)) < 1e-6) return d;
  }
  return 6;
}

function trimZero(s: string): string {
  return s.includes('.') ? s.replace(/\.?0+$/, '') : s;
}

/** Plain editable text for an input: "1234.50" (no grouping, ASCII minus). */
export function centsToInput(cents: Cents): string {
  const neg = cents < 0;
  const abs = Math.abs(cents);
  const s = `${Math.floor(abs / 100)}.${String(abs % 100).padStart(2, '0')}`;
  return `${neg ? '-' : ''}${s.endsWith('.00') ? s.slice(0, -3) : s}`;
}
