/**
 * Validation shared by the server (authoritative) and the client (the same
 * messages appear next to form fields before anything is written).
 *
 * Row schemas validate the writable columns of synced rows. They accept the
 * device representation (0/1 flags, JSON text days) as well as plain values,
 * and output plain values: booleans, number arrays, trimmed text. Issue paths
 * are column names.
 */
import { z } from 'zod';
import { isIsoDate, parseDay } from './dates.ts';
import { isUuid } from './ids.ts';
import { parseLoanTerms, validateLoanTerms } from './loan.ts';
import { MAX_AMOUNT_CENTS, MAX_BALANCE_CENTS } from './money.ts';
import { normalizeHex } from './palette.ts';
import { FREQ_RULES, MAX_COUNT, MAX_INTERVAL } from './recurrence.ts';
import { parseDays } from './rows.ts';
import { squish } from './text.ts';

export const idSchema = z.string().refine(isUuid, 'Invalid id');
export const isoDate = z.string().refine(isIsoDate, 'Enter a valid date (1900–2199)');

export const colorSchema = z.string().transform((s, ctx) => {
  const hex = normalizeHex(s);
  if (!hex) {
    ctx.addIssue({ code: 'custom', message: 'Pick a colour' });
    return z.NEVER;
  }
  return hex;
});

/** 0/1 (SQLite) or a boolean, as a boolean. */
export const flagSchema = z
  .union([z.boolean(), z.literal(0), z.literal(1)], { error: 'Expected yes or no' })
  .transform((v) => v === true || v === 1);

export const amountCentsSchema = z
  .number({ error: 'Enter an amount' })
  .int('Amounts are whole cents')
  .min(1, 'Enter an amount above zero')
  .max(MAX_AMOUNT_CENTS, 'That amount is too large');

export const balanceCentsSchema = z
  .number({ error: 'Enter an amount' })
  .int('Amounts are whole cents')
  .min(-MAX_BALANCE_CENTS, 'That amount is too large')
  .max(MAX_BALANCE_CENTS, 'That amount is too large');

const positionSchema = z.number({ error: 'Invalid position' }).int().min(-1_000_000).max(1_000_000);

const CONTROL_RE = /[\u0000-\u001f\u007f]/;

function nameSchema(what: string, max: number) {
  return z
    .string({ error: `Give the ${what} a name` })
    .transform(squish)
    .pipe(
      z
        .string()
        .min(1, `Give the ${what} a name`)
        .max(max, `Keep the name to ${max} characters or fewer`)
        .refine((s) => !CONTROL_RE.test(s), 'Remove the control characters from the name'),
    );
}

export const STREAM_NAME_MAX = 60;
export const CATEGORY_NAME_MAX = 40;
export const LABEL_MAX = 60;

export const streamNameSchema = nameSchema('stream', STREAM_NAME_MAX);
export const categoryNameSchema = nameSchema('category', CATEGORY_NAME_MAX);

export const labelSchema = z
  .string()
  .nullable()
  .transform((s) => (s === null ? '' : squish(s)))
  .pipe(
    z
      .string()
      .max(LABEL_MAX, `Keep the note to ${LABEL_MAX} characters or fewer`)
      .refine((s) => !CONTROL_RE.test(s), 'Remove the control characters from the note')
      .transform((s) => (s === '' ? null : s)),
  );

// ---------------------------------------------------------------------------
// Synced rows

export const streamRowSchema = z.object({
  owner_id: idSchema,
  name: streamNameSchema,
  color: colorSchema,
  seed_date: isoDate,
  seed_cents: balanceCentsSchema,
  alert_cents: balanceCentsSchema,
});
export type StreamValues = z.output<typeof streamRowSchema>;

export const memberRowSchema = z.object({
  position: positionSchema,
});

export const categoryRowSchema = z.object({
  stream_id: idSchema,
  parent_id: z.string().max(80).nullable(),
  name: categoryNameSchema,
  color: colorSchema,
  hidden: flagSchema,
  position: positionSchema,
});
export type CategoryValues = z.output<typeof categoryRowSchema>;

const daysSchema = z.union([z.string(), z.array(z.number())], { error: 'Invalid repeat days' }).transform((v, ctx) => {
  if (typeof v === 'string') {
    let parsed: unknown;
    try {
      parsed = JSON.parse(v);
    } catch {
      parsed = null;
    }
    if (!Array.isArray(parsed)) {
      ctx.addIssue({ code: 'custom', message: 'Invalid repeat days' });
      return z.NEVER;
    }
  }
  return [...new Set(parseDays(v))].sort((a, b) => a - b);
});

export const eventRowSchema = z
  .object({
    stream_id: idSchema,
    kind: z.enum(['standard', 'transfer', 'sync', 'loan']),
    category_id: z.string({ error: 'Pick a category' }).min(1, 'Pick a category').max(80),
    label: labelSchema,
    direction: z.enum(['credit', 'debit']),
    amount_cents: z.number({ error: 'Enter an amount' }).int('Amounts are whole cents'),
    start_date: isoDate,
    freq_rule: z.enum(FREQ_RULES),
    freq_interval: z.number().int(`Repeat every 1–${MAX_INTERVAL}`),
    freq_days: daysSchema,
    end_mode: z.enum(['never', 'until', 'count']),
    end_date: isoDate.nullable(),
    end_count: z.number().int('Enter a whole number of times').nullable(),
    enabled: flagSchema,
    to_stream_id: idSchema.nullable(),
    to_category_id: z.string().max(80).nullable(),
    position: z.number().finite().min(-1e12).max(1e12),
    /** Loans: the terms (LoanTerms JSON text, or the object). */
    loan: z
      .union([z.string(), z.record(z.string(), z.unknown())])
      .nullable()
      .default(null)
      .transform((x) => (x === null || typeof x === 'string' ? x : JSON.stringify(x))),
    offset_stream_id: idSchema.nullable().default(null),
  })
  .superRefine((e, ctx) => {
    const issue = (path: string, message: string) => ctx.addIssue({ code: 'custom', path: [path], message });
    // Amount
    const amount = (e.kind === 'sync' ? balanceCentsSchema : amountCentsSchema).safeParse(e.amount_cents);
    if (!amount.success) issue('amount_cents', amount.error.issues[0]?.message ?? 'Invalid amount');
    // Kind
    const syncCategory = `${e.stream_id}:sync`;
    if (e.kind === 'sync') {
      if (e.category_id !== syncCategory) issue('category_id', 'A balance sync belongs to the Sync category');
      if (e.freq_rule !== 'once') issue('freq_rule', 'A balance sync happens once');
      if (e.direction !== 'credit') issue('direction', 'A balance sync sets the balance; it has no direction');
    } else if (e.category_id === syncCategory) {
      issue('category_id', 'The Sync category holds balance syncs only');
    } else if (!isUuid(e.category_id)) {
      issue('category_id', 'Pick a category');
    }
    if (e.kind === 'loan') {
      if (e.direction !== 'debit') issue('direction', 'A loan is money owed: it is recorded as a debit');
      if (e.freq_rule !== 'once') issue('freq_rule', 'A loan is drawn once');
      if (e.loan === null) issue('loan', 'Enter the loan’s terms');
      else {
        const parsed = parseLoanTerms(e.loan);
        const problem = parsed.ok ? (isIsoDate(e.start_date) ? validateLoanTerms(parsed.terms, parseDay(e.start_date)) : null) : parsed.issue;
        if (problem) issue('loan', problem.message);
        else if (parsed.ok && e.offset_stream_id !== null && parsed.terms.interestType === 'flat') {
          issue('offset_stream_id', 'A flat-rate loan has no offset account');
        }
      }
      if (e.offset_stream_id !== null && e.offset_stream_id === e.stream_id) issue('offset_stream_id', 'A loan’s offset account is another stream');
    } else {
      if (e.loan !== null) issue('loan', 'Only loans have loan terms');
      if (e.offset_stream_id !== null) issue('offset_stream_id', 'Only loans have an offset account');
    }
    if (e.kind === 'transfer') {
      if (!e.to_stream_id) issue('to_stream_id', 'Pick the stream the money goes to');
      else if (e.to_stream_id === e.stream_id) issue('to_stream_id', 'A transfer goes to a different stream');
      if (!e.to_category_id || !isUuid(e.to_category_id)) issue('to_category_id', 'Pick a category in the receiving stream');
      if (e.direction !== 'debit') issue('direction', 'A transfer is recorded from the sending stream');
    } else if (e.to_stream_id !== null || e.to_category_id !== null) {
      issue('to_stream_id', 'Only transfers go to another stream');
    }
    // Repeat
    if (e.freq_interval < 1 || e.freq_interval > MAX_INTERVAL) issue('freq_interval', `Repeat every 1–${MAX_INTERVAL}`);
    if (e.freq_rule === 'once') {
      if (e.freq_interval !== 1) issue('freq_interval', 'A one-off has no interval');
      if (e.end_mode !== 'never') issue('end_mode', 'A one-off has no end');
    }
    if (e.freq_days.length > 31) issue('freq_days', 'Too many repeat days');
    if (e.freq_rule === 'weekly' && e.freq_days.some((d) => d < 1 || d > 7)) issue('freq_days', 'Weekdays must be Mon–Sun');
    if (e.freq_rule === 'monthly' && e.freq_days.some((d) => d < 1 || d > 31)) issue('freq_days', 'Days of the month must be 1–31');
    if (e.freq_rule !== 'weekly' && e.freq_rule !== 'monthly' && e.freq_days.length > 0) {
      issue('freq_days', 'Days can only be picked for weekly and monthly repeats');
    }
    // End
    if (e.end_mode === 'until') {
      if (e.end_date === null) issue('end_date', 'Pick the last date');
      else if (e.end_date < e.start_date) issue('end_date', 'The end date must be on or after the start date');
      if (e.end_count !== null) issue('end_count', 'Pick either an end date or a number of times');
    } else if (e.end_mode === 'count') {
      if (e.end_count === null || e.end_count < 1) issue('end_count', 'At least once');
      else if (e.end_count > MAX_COUNT) issue('end_count', `At most ${MAX_COUNT} times`);
      if (e.end_date !== null) issue('end_date', 'Pick either an end date or a number of times');
    } else if (e.end_date !== null || e.end_count !== null) {
      issue('end_mode', 'A repeat that never ends has no end date or count');
    }
  });
export type EventRowIn = z.input<typeof eventRowSchema>;
export type EventRowValues = z.output<typeof eventRowSchema>;

export const exceptionRowSchema = z
  .object({
    event_id: idSchema,
    date: isoDate,
    skip: flagSchema,
    amount_cents: z.number().int('Amounts are whole cents').nullable(),
    direction: z.enum(['credit', 'debit']).nullable(),
  })
  .superRefine((x, ctx) => {
    if (x.skip) {
      if (x.amount_cents !== null || x.direction !== null) {
        ctx.addIssue({ code: 'custom', path: ['skip'], message: 'A skipped occurrence has no amount' });
      }
      return;
    }
    const r = amountCentsSchema.safeParse(x.amount_cents);
    if (!r.success) ctx.addIssue({ code: 'custom', path: ['amount_cents'], message: r.error.issues[0]?.message ?? 'Invalid amount' });
  });
export type ExceptionValues = z.output<typeof exceptionRowSchema>;

// ---------------------------------------------------------------------------
// Uploads (structure only; rows are validated per table)

export const uploadRequestSchema = z.object({
  epoch: z.number().int().min(0),
  txId: z.number().int().nullable().default(null),
  ops: z
    .array(
      z.object({
        op: z.enum(['PUT', 'PATCH', 'DELETE']),
        table: z.string().min(1).max(64),
        id: z.string().min(1).max(200),
        data: z.record(z.string(), z.unknown()).nullable().optional(),
      }),
    )
    .min(1)
    .max(5000),
});

// ---------------------------------------------------------------------------
// Sharing, administration, accounts

export const emailSchema = z
  .string()
  .trim()
  .toLowerCase()
  .max(254)
  .regex(/^[^\s@]+@[^\s@]+\.[^\s@]+$/, 'Enter a valid email address');

export const inviteSchema = z.object({
  email: emailSchema,
  role: z.enum(['viewer', 'editor']),
});

export const shareRoleSchema = z.object({ role: z.enum(['viewer', 'editor']) });

export const adminUserPatchSchema = z
  .object({
    isAdmin: z.boolean().optional(),
    disabled: z.boolean().optional(),
  })
  .refine((p) => p.isAdmin !== undefined || p.disabled !== undefined, 'Nothing to change');

export const allowPatternSchema = z.object({
  pattern: z
    .string()
    .trim()
    .toLowerCase()
    .max(254)
    .regex(/^([^\s@]+@[^\s@]+\.[^\s@]+|@[^\s@]+\.[^\s@]+)$/, 'Enter an email address or @domain.com'),
});

export const googleCredentialSchema = z.object({ credential: z.string().min(20).max(8192) });

export const deleteCategorySchema = z.object({
  /** Move the category's transactions here first; null deletes them with it. */
  moveTo: z.string().min(1).max(80).nullable().default(null),
});
