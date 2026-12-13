/**
 * The loan part of the transaction editor: how interest works, the rate, the term and the
 * repayments, with an advanced mode for rate changes, interest-only periods and how the
 * bank charges interest. The figures it previews come from the same maths the timeline uses.
 */
import { useQuery } from '@powersync/react';
import { useMemo } from 'react';
import { addMonthsRolled, formatDay, formatShortDate, isIsoDate, parseDay } from '../../shared/dates.ts';
import {
  type ChargeSchedule,
  type DayCount,
  firstRepayment,
  flatPlan,
  type InterestType,
  type LoanIssue,
  type LoanMode,
  type LoanTerms,
  loanTermEnd,
  MAX_RATE_PERIODS,
  MAX_TERM_MONTHS,
  minimums,
  parseLoanTerms,
  type RateType,
  type RepaymentFrequency,
  validateLoanTerms,
} from '../../shared/loan.ts';
import { formatMoney } from '../../shared/money.ts';
import type { EventDTO } from '../../shared/types.ts';
import type { MyStream } from '../data/hooks.ts';
import { Button } from '../ui/Button.tsx';
import { DateInput, Field, Segmented, Select, Switch } from '../ui/fields.tsx';
import { Icon } from '../ui/Icon.tsx';
import { FREQUENCY_LABEL } from './loanInfo.ts';

export interface PeriodForm {
  key: string;
  from: string;
  rate: string;
  type: RateType;
  interestOnly: boolean;
  offsetApplies: boolean;
}

export interface LoanForm {
  interestType: InterestType;
  mode: LoanMode;
  /** Simple mode and flat loans: the one rate. */
  rate: string;
  termYears: string;
  termMonths: string;
  frequency: RepaymentFrequency;
  /** '' = one repayment period after the start. */
  firstRepayment: string;
  chargeSchedule: ChargeSchedule;
  chargeDay: 'anniversary' | 'monthEnd' | 'day';
  chargeDayNumber: string;
  dayCount: DayCount;
  /** Advanced mode: the rates in force, the first from the start date. */
  periods: PeriodForm[];
  offsetStreamId: string;
}

let periodSeq = 0;
const periodKey = () => `p${++periodSeq}`;

export function loanFormOf(e: EventDTO | null): LoanForm {
  const parsed = e?.loan ? parseLoanTerms(e.loan) : null;
  const t = parsed?.ok ? parsed.terms : null;
  if (!t) {
    return {
      interestType: 'reducing',
      mode: 'simple',
      rate: '',
      termYears: '30',
      termMonths: '0',
      frequency: 'monthly',
      firstRepayment: '',
      chargeSchedule: 'monthly',
      chargeDay: 'anniversary',
      chargeDayNumber: '1',
      dayCount: '365',
      periods: [],
      offsetStreamId: e?.offsetStreamId ?? '',
    };
  }
  return {
    interestType: t.interestType,
    mode: t.mode,
    rate: t.ratePeriods[0]?.ratePct ?? '',
    termYears: String(Math.floor(t.termMonths / 12)),
    termMonths: String(t.termMonths % 12),
    frequency: t.repaymentFrequency,
    firstRepayment: t.firstRepaymentDate ?? '',
    chargeSchedule: t.chargeSchedule,
    chargeDay: t.chargeDay === null || t.chargeDay === 'anniversary' ? 'anniversary' : t.chargeDay === 'monthEnd' ? 'monthEnd' : 'day',
    chargeDayNumber: typeof t.chargeDay === 'number' ? String(t.chargeDay) : '1',
    dayCount: t.dayCount,
    periods: t.ratePeriods.map((p) => ({ key: periodKey(), from: p.from, rate: p.ratePct, type: p.type, interestOnly: p.interestOnly, offsetApplies: p.offsetApplies })),
    offsetStreamId: e?.offsetStreamId ?? '',
  };
}

/** The rate as typed, tidied: "5.89%" → "5.89", ".5" → "0.5". */
function cleanRate(raw: string): string {
  const s = raw.trim().replace(/%$/, '').trim();
  return s.startsWith('.') ? `0${s}` : s;
}

const RATE_RE = /^\d{1,3}(\.\d{1,4})?$/;
const RATE_HELP = 'Enter a yearly rate from 0 to 100, e.g. 5.89';

function termMonthsOf(f: LoanForm): number | null {
  const y = f.termYears.trim() === '' ? 0 : Number(f.termYears);
  const m = f.termMonths.trim() === '' ? 0 : Number(f.termMonths);
  if (!Number.isInteger(y) || !Number.isInteger(m) || y < 0 || m < 0 || m > 11) return null;
  const total = y * 12 + m;
  return total >= 1 && total <= MAX_TERM_MONTHS ? total : null;
}

/** Where an issue with the terms shows in the form. */
function fieldOf(issue: LoanIssue, f: LoanForm): string {
  const p = issue.path;
  if (p === 'termMonths') return 'term';
  if (p === 'firstRepaymentDate') return 'firstRepayment';
  if (p === 'chargeDay' || p === 'chargeSchedule') return 'chargeDay';
  if (p === 'dayCount') return 'dayCount';
  const m = /^ratePeriods\.(\d+)\.(\w+)$/.exec(p);
  if (m) {
    const i = Number(m[1]);
    if (f.mode === 'simple' || f.interestType === 'flat') return 'rate';
    return m[2] === 'ratePct' ? `period.${i}.rate` : `period.${i}.from`;
  }
  if (p === 'ratePeriods') return f.mode === 'simple' || f.interestType === 'flat' ? 'rate' : 'periods';
  return 'loan';
}

/**
 * The terms the form describes for a loan drawn on `start`, or the problems to show next to
 * its fields (keyed as the form's fields).
 */
export function loanTermsFrom(f: LoanForm, start: string): { ok: true; terms: LoanTerms } | { ok: false; errors: Record<string, string> } {
  const errors: Record<string, string> = {};
  const months = termMonthsOf(f);
  if (months === null) errors.term = `A term of 1 month to ${MAX_TERM_MONTHS / 12} years`;
  const flat = f.interestType === 'flat';
  const advanced = !flat && f.mode === 'advanced';
  if (!advanced && !RATE_RE.test(cleanRate(f.rate))) errors.rate = RATE_HELP;
  if (advanced) {
    if (f.periods.length === 0) errors.periods = 'Add a rate';
    f.periods.forEach((p, i) => {
      if (!RATE_RE.test(cleanRate(p.rate))) errors[`period.${i}.rate`] = RATE_HELP;
      if (i > 0 && !isIsoDate(p.from)) errors[`period.${i}.from`] = 'Pick the date it starts';
    });
  }
  if (f.firstRepayment !== '' && !isIsoDate(f.firstRepayment)) errors.firstRepayment = 'Pick a date, or leave it empty';
  const dayNumber = Number(f.chargeDayNumber);
  if (advanced && f.chargeSchedule === 'monthly' && f.chargeDay === 'day' && (!Number.isInteger(dayNumber) || dayNumber < 1 || dayNumber > 31)) {
    errors.chargeDay = 'A day from 1 to 31';
  }
  if (!isIsoDate(start)) errors.loan = 'Pick the date the loan starts';
  if (Object.keys(errors).length > 0 || months === null) return { ok: false, errors };

  const terms: LoanTerms = {
    v: 1,
    mode: advanced ? 'advanced' : 'simple',
    interestType: f.interestType,
    termMonths: months,
    repaymentFrequency: f.frequency,
    firstRepaymentDate: f.firstRepayment === '' ? null : f.firstRepayment,
    chargeSchedule: flat ? 'onRepaymentDates' : advanced ? f.chargeSchedule : 'monthly',
    chargeDay: flat || (advanced && f.chargeSchedule === 'onRepaymentDates') ? null : advanced ? (f.chargeDay === 'day' ? dayNumber : f.chargeDay) : 'anniversary',
    dayCount: flat ? '365' : advanced ? f.dayCount : '365',
    ratePeriods: advanced
      ? f.periods.map((p, i) => ({
          from: i === 0 ? start : p.from,
          ratePct: cleanRate(p.rate),
          type: p.type,
          interestOnly: p.interestOnly,
          offsetApplies: p.offsetApplies,
        }))
      : [{ from: start, ratePct: cleanRate(f.rate), type: flat ? 'fixed' : 'variable', interestOnly: false, offsetApplies: !flat }],
  };
  const issue = validateLoanTerms(terms, parseDay(start));
  if (issue) return { ok: false, errors: { [fieldOf(issue, f)]: issue.message } };
  return { ok: true, terms };
}

/** What the loan means in repayments, for the preview under the form. */
function previewOf(f: LoanForm, start: string, principalCents: number | null): string[] {
  if (!principalCents || !isIsoDate(start)) return [];
  const r = loanTermsFrom(f, start);
  if (!r.ok) return [];
  const t = r.terms;
  const s = parseDay(start);
  const end = loanTermEnd(t, s);
  const every = FREQUENCY_LABEL[t.repaymentFrequency];
  const lines: string[] = [];
  try {
    if (t.interestType === 'flat') {
      const plan = flatPlan(t, principalCents, s);
      lines.push(`${plan.n} ${every} repayments of ${formatMoney(plan.repaymentCents)} (the last ${formatMoney(plan.finalRepaymentCents)})`);
      lines.push(`${formatMoney(plan.totalInterestCents)} interest in all`);
    } else {
      const first = minimums(t, s, principalCents, new Map())[0];
      if (first) lines.push(`Minimum repayment about ${formatMoney(first.amountCents)} ${every}${t.ratePeriods[0]?.interestOnly ? ' (interest only)' : ''}`);
    }
  } catch {
    return [];
  }
  lines.push(`First repayment ${formatShortDate(firstRepayment(t, s))} · ends ${formatShortDate(end)}`);
  return lines;
}

export function LoanFields({
  form,
  onChange,
  start,
  principalCents,
  streamId,
  isOwner,
  myStreams,
  errors,
}: {
  form: LoanForm;
  onChange: (f: LoanForm) => void;
  /** The start date as typed. */
  start: string;
  principalCents: number | null;
  streamId: string;
  /** Only the stream's owner links an offset account (one of their own streams). */
  isOwner: boolean;
  myStreams: MyStream[];
  errors: Record<string, string>;
}) {
  const set = (patch: Partial<LoanForm>) => onChange({ ...form, ...patch });
  const flat = form.interestType === 'flat';
  const advanced = !flat && form.mode === 'advanced';

  // Offset accounts: the owner's other streams that hold no loan.
  const loanStreams = useQuery<{ stream_id: string }>("SELECT DISTINCT stream_id FROM events WHERE kind = 'loan'");
  const offsetChoices = useMemo(() => {
    const withLoan = new Set(loanStreams.data.map((r) => r.stream_id));
    return myStreams.filter((s) => s.role === 'owner' && s.id !== streamId && !withLoan.has(s.id));
  }, [loanStreams.data, myStreams, streamId]);
  const linked = form.offsetStreamId ? myStreams.find((s) => s.id === form.offsetStreamId) : undefined;

  const defaultFirst = useMemo(() => {
    if (!isIsoDate(start)) return null;
    const s = parseDay(start);
    return form.frequency === 'monthly' ? addMonthsRolled(s, 1) : s + (form.frequency === 'weekly' ? 7 : 14);
  }, [start, form.frequency]);

  const preview = useMemo(() => previewOf(form, start, principalCents), [form, start, principalCents]);

  const toAdvanced = (on: boolean) => {
    if (on && form.periods.length === 0) {
      set({
        mode: 'advanced',
        periods: [{ key: periodKey(), from: start, rate: form.rate, type: 'variable', interestOnly: false, offsetApplies: true }],
      });
    } else if (!on) {
      set({ mode: 'simple', rate: form.periods[0]?.rate ?? form.rate });
    } else set({ mode: 'advanced' });
  };
  const setPeriod = (i: number, patch: Partial<PeriodForm>) => set({ periods: form.periods.map((p, j) => (j === i ? { ...p, ...patch } : p)) });
  const addPeriod = () => {
    const last = form.periods[form.periods.length - 1];
    const from = last && isIsoDate(last.from) ? formatDay(addMonthsRolled(parseDay(last.from), 12)) : start;
    set({
      periods: [...form.periods, { key: periodKey(), from, rate: last?.rate ?? form.rate, type: 'variable', interestOnly: false, offsetApplies: last?.offsetApplies ?? true }],
    });
  };

  return (
    <div className="stack loose loan-fields">
      <Segmented<InterestType>
        label="Interest"
        value={form.interestType}
        onChange={(t) => set({ interestType: t, offsetStreamId: t === 'flat' ? '' : form.offsetStreamId })}
        options={[
          { value: 'reducing', label: 'Reducing balance', title: 'Interest on what is still owed, like a mortgage' },
          { value: 'flat', label: 'Flat rate', title: 'Interest on the amount borrowed, fixed up front, like many car loans' },
        ]}
      />

      <div className="grid-2 collapse">
        {!advanced && (
          <Field label="Interest rate" hint={flat ? 'Yearly, on the amount borrowed' : 'Yearly'} error={errors.rate}>
            {({ id, invalid, describedBy }) => <RateInput id={id} value={form.rate} onChange={(v) => set({ rate: v })} invalid={invalid} describedBy={describedBy} />}
          </Field>
        )}
        <Field label="Term" error={errors.term}>
          {({ id, invalid }) => (
            <div className="row">
              <input
                id={id}
                className="input num"
                style={{ width: 72 }}
                inputMode="numeric"
                value={form.termYears}
                aria-label="Years"
                aria-invalid={invalid || undefined}
                onChange={(e) => set({ termYears: e.target.value.replace(/\D/g, '').slice(0, 2) })}
              />
              <span className="muted">years</span>
              <input
                className="input num"
                style={{ width: 60 }}
                inputMode="numeric"
                value={form.termMonths}
                aria-label="Months"
                aria-invalid={invalid || undefined}
                onChange={(e) => set({ termMonths: e.target.value.replace(/\D/g, '').slice(0, 2) })}
              />
              <span className="muted">months</span>
            </div>
          )}
        </Field>
      </div>

      <div className="stack">
        <div className="field-label">Repayments</div>
        <Segmented<RepaymentFrequency>
          label="Repayments"
          value={form.frequency}
          onChange={(fq) => set({ frequency: fq })}
          options={[
            { value: 'weekly', label: 'Weekly' },
            { value: 'fortnightly', label: 'Fortnightly' },
            { value: 'monthly', label: 'Monthly' },
          ]}
        />
        <Field
          label="First repayment"
          hint={form.firstRepayment === '' && defaultFirst !== null ? `${formatShortDate(defaultFirst)}, one ${form.frequency === 'monthly' ? 'month' : form.frequency === 'weekly' ? 'week' : 'fortnight'} after the start` : undefined}
          error={errors.firstRepayment}
        >
          {({ id, invalid }) => (
            <div className="row">
              <DateInput id={id} value={form.firstRepayment} onChange={(v) => set({ firstRepayment: v })} invalid={invalid} min={start} />
              {form.firstRepayment !== '' && (
                <Button variant="ghost" size="sm" onClick={() => set({ firstRepayment: '' })}>
                  Default
                </Button>
              )}
            </div>
          )}
        </Field>
      </div>

      {!flat && (
        <Field
          label="Offset account"
          hint={
            !isOwner
              ? 'Only the stream’s owner can change this.'
              : 'Money in this stream (above its alert threshold) reduces the balance interest is charged on.'
          }
          error={errors.offset}
        >
          {({ id, describedBy }) => (
            <select
              id={id}
              className="select"
              value={form.offsetStreamId}
              disabled={!isOwner}
              aria-describedby={describedBy}
              onChange={(e) => set({ offsetStreamId: e.target.value })}
            >
              <option value="">None</option>
              {form.offsetStreamId && !offsetChoices.some((s) => s.id === form.offsetStreamId) && (
                <option value={form.offsetStreamId}>{linked?.name ?? 'A stream not shared with you'}</option>
              )}
              {offsetChoices.map((s) => (
                <option key={s.id} value={s.id}>
                  {s.name}
                </option>
              ))}
            </select>
          )}
        </Field>
      )}

      {!flat && (
        <Switch
          checked={advanced}
          onChange={toAdvanced}
          label="Advanced"
          hint="Rate changes, fixed and interest-only periods, and how the bank charges interest."
        />
      )}

      {advanced && (
        <div className="stack loan-advanced">
          <div className="field-label">Rates</div>
          {errors.periods && <div className="field-error">{errors.periods}</div>}
          <div className="rate-periods">
            {form.periods.map((p, i) => (
              <div className="rate-period" key={p.key}>
                <Field label={i === 0 ? 'From the start' : 'From'} error={errors[`period.${i}.from`]}>
                  {({ id, invalid }) =>
                    i === 0 ? (
                      <div id={id} className="input static">
                        {isIsoDate(start) ? formatShortDate(parseDay(start)) : '—'}
                      </div>
                    ) : (
                      <DateInput id={id} value={p.from} onChange={(v) => setPeriod(i, { from: v })} invalid={invalid} min={start} />
                    )
                  }
                </Field>
                <Field label="Rate" error={errors[`period.${i}.rate`]}>
                  {({ id, invalid, describedBy }) => <RateInput id={id} value={p.rate} onChange={(v) => setPeriod(i, { rate: v })} invalid={invalid} describedBy={describedBy} />}
                </Field>
                <Field label="Type">
                  {({ id }) => (
                    <Select<RateType>
                      id={id}
                      value={p.type}
                      onChange={(v) => setPeriod(i, { type: v })}
                      options={[
                        { value: 'variable', label: 'Variable' },
                        { value: 'fixed', label: 'Fixed' },
                      ]}
                    />
                  )}
                </Field>
                <div className="rate-flags">
                  <label className="check">
                    <input type="checkbox" checked={p.interestOnly} onChange={(e) => setPeriod(i, { interestOnly: e.target.checked })} />
                    Interest only
                  </label>
                  <label className="check">
                    <input type="checkbox" checked={p.offsetApplies} onChange={(e) => setPeriod(i, { offsetApplies: e.target.checked })} />
                    Offset applies
                  </label>
                  {i > 0 && (
                    <button type="button" className="icon-btn sm" aria-label="Remove this rate" title="Remove this rate" onClick={() => set({ periods: form.periods.filter((_, j) => j !== i) })}>
                      <Icon name="trash" size="sm" />
                    </button>
                  )}
                </div>
              </div>
            ))}
          </div>
          {form.periods.length < MAX_RATE_PERIODS && (
            <Button variant="ghost" icon="plus" onClick={addPeriod}>
              Add a rate change
            </Button>
          )}

          <div className="field-label">Interest is charged</div>
          <Segmented<ChargeSchedule>
            label="Interest is charged"
            value={form.chargeSchedule}
            onChange={(c) => set({ chargeSchedule: c })}
            options={[
              { value: 'monthly', label: 'Monthly' },
              { value: 'onRepaymentDates', label: 'On repayment dates' },
            ]}
          />
          {form.chargeSchedule === 'monthly' && (
            <Field label="On" error={errors.chargeDay}>
              {({ id, invalid }) => (
                <div className="row">
                  <Select<LoanForm['chargeDay']>
                    id={id}
                    value={form.chargeDay}
                    invalid={invalid}
                    onChange={(v) => set({ chargeDay: v })}
                    options={[
                      { value: 'anniversary', label: 'The start date’s day' },
                      { value: 'monthEnd', label: 'The last day of the month' },
                      { value: 'day', label: 'A day of the month…' },
                    ]}
                  />
                  {form.chargeDay === 'day' && (
                    <input
                      className="input num"
                      style={{ width: 64 }}
                      inputMode="numeric"
                      aria-label="Day of the month"
                      value={form.chargeDayNumber}
                      onChange={(e) => set({ chargeDayNumber: e.target.value.replace(/\D/g, '').slice(0, 2) })}
                    />
                  )}
                </div>
              )}
            </Field>
          )}
          <div className="field-label">Daily interest</div>
          <Segmented<DayCount>
            label="Daily interest"
            value={form.dayCount}
            onChange={(d) => set({ dayCount: d })}
            options={[
              { value: '365', label: 'Rate ÷ 365', title: 'Every year counts as 365 days' },
              { value: 'actual', label: 'Rate ÷ days in the year', title: 'Leap years count 366 days' },
            ]}
          />
        </div>
      )}

      {errors.loan && <div className="field-error">{errors.loan}</div>}

      {preview.length > 0 && (
        <div className="loan-preview">
          <Icon name="loan" size="sm" />
          <div>
            {preview.map((l) => (
              <div key={l}>{l}</div>
            ))}
            <div className="faint">{flat ? 'Flat interest is fixed when the loan starts.' : 'Interest accrues daily on what is still owed.'}</div>
          </div>
        </div>
      )}
    </div>
  );
}

function RateInput({ id, value, onChange, invalid, describedBy }: { id: string; value: string; onChange: (v: string) => void; invalid: boolean; describedBy: string | undefined }) {
  return (
    <div className="input-affix">
      <input
        id={id}
        className="input num"
        inputMode="decimal"
        placeholder="5.89"
        value={value}
        aria-invalid={invalid || undefined}
        aria-describedby={describedBy}
        onChange={(e) => onChange(e.target.value.replace(/[^\d.%]/g, '').slice(0, 9))}
      />
      <span className="affix">%</span>
    </div>
  );
}

/** For the editor: the loan's offset account to save (reducing loans only). */
export function offsetToSave(f: LoanForm): string | null {
  return f.interestType === 'reducing' && f.offsetStreamId !== '' ? f.offsetStreamId : null;
}
