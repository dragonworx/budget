/**
 * Add or edit a transaction: expense, income, transfer (either way) or a
 * balance sync. Built for quick entry on a phone: the amount is focused,
 * the last-used category is preselected, and the schedule reads back in
 * plain words as it is set.
 */
import { useEffect, useMemo, useState } from 'react';
import { civilFromDays, formatDay, formatRelativeDay, isIsoDate, isoWeekday, parseDay, todayLocal, WEEKDAY_SHORT } from '../../shared/dates.ts';
import { endOf, frequencyOf } from '../../shared/engine.ts';
import { syncCategoryId } from '../../shared/ids.ts';
import { centsToInput, MAX_BALANCE_CENTS, parseMoney } from '../../shared/money.ts';
import { leastUsedColor } from '../../shared/palette.ts';
import { describeEnd, describeFrequency, type FreqRule, MAX_COUNT, MAX_INTERVAL, nextFireOnOrAfter } from '../../shared/recurrence.ts';
import { roleAtLeast, type CategoryDTO, type EventDTO, type StreamDTO } from '../../shared/types.ts';
import { useSession } from '../app/hooks.ts';
import { useCategories, type MyStream } from '../data/hooks.ts';
import { useAction } from '../lib/action.ts';
import { getPref, isString, setPref } from '../lib/prefs.ts';
import { createCategory, deleteEvent, type EventDraft, saveEvent, splitEvent } from '../sync/writes.ts';
import { Button } from '../ui/Button.tsx';
import { confirm } from '../ui/confirm.tsx';
import { DateInput, Field, MoneyInput, Segmented, Switch, TextInput } from '../ui/fields.tsx';
import { Icon } from '../ui/Icon.tsx';
import { Callout } from '../ui/misc.tsx';
import { Sheet } from '../ui/Sheet.tsx';
import { leafChoices } from './categories.ts';
import { type LoanForm, LoanFields, loanFormOf, loanTermsFrom, offsetToSave } from './LoanFields.tsx';

export type EditorType = 'expense' | 'income' | 'transfer' | 'sync' | 'loan';

/** A new transaction's starting values (e.g. repayments set up from a loan's summary). */
export interface EditorPreset {
  amountCents?: number;
  flow?: 'in' | 'out';
  rule?: FreqRule;
  interval?: number;
  note?: string;
}

export type EditorMode =
  | { kind: 'new'; date?: string; type?: EditorType; preset?: EditorPreset }
  | { kind: 'edit'; event: EventDTO }
  /** "This and following" from `date`. */
  | { kind: 'split'; event: EventDTO; date: string };

interface Props {
  stream: StreamDTO;
  categories: CategoryDTO[];
  myStreams: MyStream[];
  mode: EditorMode;
  /** The stream's loan, if it has one: a stream holds one loan. */
  loanEventId: string | null;
  onClose: () => void;
}

const lastCategoryKey = (uid: string, sid: string) => `lastCategory.${uid}.${sid}`;

function typeOf(e: EventDTO): EditorType {
  if (e.kind === 'sync') return 'sync';
  if (e.kind === 'loan') return 'loan';
  if (e.kind === 'transfer') return 'transfer';
  return e.direction === 'credit' ? 'income' : 'expense';
}

const FIELD_OF: Record<string, string> = {
  amount_cents: 'amount',
  category_id: 'category',
  to_category_id: 'otherCategory',
  to_stream_id: 'otherStream',
  start_date: 'date',
  freq_rule: 'repeat',
  freq_interval: 'interval',
  freq_days: 'days',
  end_mode: 'end',
  end_date: 'endDate',
  end_count: 'endCount',
  label: 'note',
  direction: 'type',
  loan: 'loan',
  offset_stream_id: 'offset',
};

export function EventEditor({ stream, categories, myStreams, mode, loanEventId, onClose }: Props) {
  const { me, db } = useSession();
  const existing = mode.kind === 'new' ? null : mode.event;
  const preset = mode.kind === 'new' ? mode.preset : undefined;
  const today = todayLocal();
  const incoming = existing?.kind === 'transfer' && existing.toStreamId === stream.id && existing.streamId !== stream.id;

  const [type, setType] = useState<EditorType>(existing ? typeOf(existing) : mode.kind === 'new' ? (mode.type ?? 'expense') : 'expense');
  const [amount, setAmount] = useState(existing ? centsToInput(existing.amountCents) : preset?.amountCents ? centsToInput(preset.amountCents) : '');
  const [date, setDate] = useState(mode.kind === 'split' ? mode.date : existing ? existing.startDate : (mode.kind === 'new' && mode.date) || formatDay(today));
  const [note, setNote] = useState(existing?.label ?? preset?.note ?? '');
  const [enabled, setEnabled] = useState(existing?.enabled ?? true);
  const [rule, setRule] = useState<FreqRule>(existing?.frequency.rule ?? preset?.rule ?? 'once');
  const [interval, setInterval] = useState(String(existing?.frequency.interval ?? preset?.interval ?? 1));
  const [loanForm, setLoanForm] = useState<LoanForm>(() => loanFormOf(existing?.kind === 'loan' ? existing : null));
  const isOwner = myStreams.find((s) => s.id === stream.id)?.role === 'owner';
  // The Loan tab: for a stream without a loan, or its own loan.
  const loanAllowed = mode.kind !== 'split' && (loanEventId === null || existing?.id === loanEventId);
  const [days, setDays] = useState<number[]>(existing?.frequency.days ?? []);
  const [endMode, setEndMode] = useState<EventDTO['end']['mode']>(existing?.end.mode ?? 'never');
  const [endDate, setEndDate] = useState(existing?.end.mode === 'until' ? existing.end.until : '');
  const [endCount, setEndCount] = useState(existing?.end.mode === 'count' ? String(existing.end.count) : '12');

  // Category on this stream's side.
  const ownCategory = existing ? (incoming ? (existing.toCategoryId ?? '') : existing.categoryId) : '';
  const [categoryId, setCategoryId] = useState<string>(() => {
    if (ownCategory) return ownCategory;
    const last = getPref(lastCategoryKey(me.user.id, stream.id), '', isString);
    return last && categories.some((c) => c.id === last) ? last : '';
  });
  // Transfers: the other stream, which way the money goes, and its category there.
  const [flow, setFlow] = useState<'out' | 'in'>(incoming ? 'in' : (preset?.flow ?? 'out'));
  const [otherStream, setOtherStream] = useState<string>(existing?.kind === 'transfer' ? (incoming ? existing.streamId : (existing.toStreamId ?? '')) : '');
  const [otherCategory, setOtherCategory] = useState<string>(
    existing?.kind === 'transfer' ? (incoming ? existing.categoryId : (existing.toCategoryId ?? '')) : '',
  );
  const [localErrors, setLocalErrors] = useState<Record<string, string>>({});

  const otherCats = useCategories(type === 'transfer' && otherStream ? otherStream : null);
  const leaves = useMemo(() => leafChoices(categories, true).filter((c) => !c.cat.hidden || c.cat.id === categoryId), [categories, categoryId]);
  const otherLeaves = useMemo(() => leafChoices(otherCats), [otherCats]);
  // With a single category to choose from, choose it.
  const visibleLeaves = leaves.filter((c) => !c.cat.hidden);
  const onlyLeaf = visibleLeaves.length === 1 ? visibleLeaves[0]!.cat.id : '';
  useEffect(() => {
    if (!categoryId && onlyLeaf) setCategoryId(onlyLeaf);
  }, [categoryId, onlyLeaf]);
  const onlyOtherLeaf = otherLeaves.length === 1 ? otherLeaves[0]!.cat.id : '';
  useEffect(() => {
    if (!otherCategory && onlyOtherLeaf) setOtherCategory(onlyOtherLeaf);
  }, [otherCategory, onlyOtherLeaf]);
  const destinations = myStreams.filter((s) => s.id !== stream.id && roleAtLeast(s.role, 'editor'));

  const save = useAction(async () => {
    const errs: Record<string, string> = {};
    const isSync = type === 'sync';
    const money = parseMoney(amount, isSync ? { allowNegative: true, max: MAX_BALANCE_CENTS } : {});
    if (!money.ok) errs.amount = money.error;
    else if (!isSync && money.cents === 0) errs.amount = 'Enter an amount above zero';
    if (!isIsoDate(date)) errs.date = 'Pick a date';
    if (!isSync && !categoryId) errs.category = 'Pick a category';
    const isLoan = type === 'loan';
    const loanTerms = isLoan ? loanTermsFrom(loanForm, date) : null;
    if (loanTerms && !loanTerms.ok) Object.assign(errs, loanTerms.errors);
    if (type === 'transfer') {
      if (!otherStream) errs.otherStream = 'Pick the other stream';
      else if (!otherCategory) errs.otherCategory = 'Pick a category there';
    }
    const n = Number(interval);
    const repeats = rule !== 'once' && !isLoan && !isSync;
    if (repeats && (!Number.isInteger(n) || n < 1 || n > MAX_INTERVAL)) errs.interval = `Every 1–${MAX_INTERVAL}`;
    if (repeats && endMode === 'until' && !isIsoDate(endDate)) errs.endDate = 'Pick the last date';
    const count = Number(endCount);
    if (repeats && endMode === 'count' && (!Number.isInteger(count) || count < 1 || count > MAX_COUNT)) errs.endCount = `1–${MAX_COUNT} times`;
    setLocalErrors(errs);
    if (Object.keys(errs).length > 0 || !money.ok || (loanTerms !== null && !loanTerms.ok)) return false;

    const once = !repeats;
    const draft: EventDraft = {
      streamId: type === 'transfer' && flow === 'in' ? otherStream : stream.id,
      kind: isSync ? 'sync' : isLoan ? 'loan' : type === 'transfer' ? 'transfer' : 'standard',
      categoryId: isSync ? syncCategoryId(stream.id) : type === 'transfer' && flow === 'in' ? otherCategory : categoryId,
      label: note.trim() === '' ? null : note,
      direction: type === 'expense' || type === 'transfer' || isLoan ? 'debit' : 'credit',
      amountCents: money.cents,
      startDate: date,
      frequency: once ? { rule: 'once', interval: 1, days: [] } : { rule, interval: n, days: rule === 'weekly' || rule === 'monthly' ? days : [] },
      end: once || endMode === 'never' ? { mode: 'never' } : endMode === 'until' ? { mode: 'until', until: endDate } : { mode: 'count', count },
      enabled,
      toStreamId: type === 'transfer' ? (flow === 'in' ? stream.id : otherStream) : null,
      toCategoryId: type === 'transfer' ? (flow === 'in' ? categoryId : otherCategory) : null,
      position: existing?.position ?? 0,
      loan: loanTerms?.ok ? JSON.stringify(loanTerms.terms) : null,
      // Only the owner links an offset account; anyone else keeps the one it has.
      offsetStreamId: isLoan ? (isOwner ? offsetToSave(loanForm) : (existing?.offsetStreamId ?? null)) : null,
    };
    if (mode.kind === 'split') await splitEvent(db, me.user, mode.event, mode.date, draft);
    else await saveEvent(db, me.user, existing?.id ?? null, draft);
    if (!isSync && categoryId) setPref(lastCategoryKey(me.user.id, stream.id), categoryId);
    return true;
  });

  const remove = useAction(async () => {
    if (!existing) return false;
    const repeating = existing.frequency.rule !== 'once';
    const ok = await confirm({
      title: repeating ? 'Delete this repeating transaction?' : 'Delete this transaction?',
      message: repeating
        ? 'Every occurrence is removed, past and future. To remove only some, open an occurrence in the activity list instead.'
        : existing.kind === 'transfer'
          ? 'It is removed from both streams.'
          : 'This can’t be undone.',
      confirmLabel: 'Delete',
      danger: true,
    });
    if (!ok) return false;
    await deleteEvent(db, existing.id);
    return true;
  });

  const errors: Record<string, string> = { ...localErrors };
  for (const [col, msg] of Object.entries(save.fields)) {
    const f = FIELD_OF[col] ?? col;
    if (!(f in errors)) errors[f] = msg;
  }

  // Preview of the schedule.
  const preview = useMemo(() => {
    if (type === 'sync' || type === 'loan' || !isIsoDate(date)) return null;
    const n = Number(interval);
    if (rule !== 'once' && (!Number.isInteger(n) || n < 1)) return null;
    const freq = frequencyOf({ frequency: { rule, interval: rule === 'once' ? 1 : n, days: rule === 'weekly' || rule === 'monthly' ? days : [] } });
    const end =
      rule === 'once' || endMode === 'never'
        ? endOf({ end: { mode: 'never' } })
        : endMode === 'until' && isIsoDate(endDate)
          ? endOf({ end: { mode: 'until', until: endDate } })
          : endMode === 'count' && Number(endCount) >= 1
            ? endOf({ end: { mode: 'count', count: Number(endCount) } })
            : endOf({ end: { mode: 'never' } });
    const start = parseDay(date);
    const next = nextFireOnOrAfter(freq, start, end, today, 3660);
    const text = [describeFrequency(freq, start), describeEnd(end)].filter(Boolean).join(', ');
    return { text, next };
  }, [type, date, rule, interval, days, endMode, endDate, endCount, today]);

  const title =
    mode.kind === 'split'
      ? 'Change from this date on'
      : existing
        ? type === 'sync'
          ? 'Edit balance sync'
          : type === 'loan' && existing.kind === 'loan'
            ? 'Edit loan'
            : 'Edit transaction'
        : type === 'loan'
          ? 'New loan'
          : 'New transaction';
  const principal = useMemo(() => {
    const m = parseMoney(amount);
    return m.ok && m.cents > 0 ? m.cents : null;
  }, [amount]);
  const busy = save.busy || remove.busy;

  const weekdayOfStart = isIsoDate(date) ? isoWeekday(parseDay(date)) : 1;
  const monthDayOfStart = isIsoDate(date) ? civilFromDays(parseDay(date)).d : 1;

  return (
    <Sheet
      open
      onClose={onClose}
      title={title}
      dismissible={!busy}
      footer={
        <>
          {existing && mode.kind === 'edit' && (
            <Button variant="danger-soft" icon="trash" onClick={() => void remove.run().then((ok) => ok && onClose())} disabled={busy} aria-label="Delete">
              <span className="hide-mobile">Delete</span>
            </Button>
          )}
          <span className="spacer hide-mobile" />
          <Button onClick={onClose} disabled={busy} className="hide-mobile">
            Cancel
          </Button>
          <Button variant="primary" busy={save.busy} disabled={busy} onClick={() => void save.run().then((ok) => ok && onClose())}>
            {existing ? 'Save' : 'Add'}
          </Button>
        </>
      }
    >
      <form
        className="stack loose"
        onSubmit={(e) => {
          e.preventDefault();
          void save.run().then((ok) => ok && onClose());
        }}
      >
        <Segmented<EditorType>
          label="Type"
          className={loanAllowed ? 'kinds five' : 'kinds'}
          value={type}
          onChange={(t) => {
            setType(t);
            setLocalErrors({});
          }}
          options={[
            { value: 'expense', label: 'Expense', icon: 'expense', kind: 'debit' },
            { value: 'income', label: 'Income', icon: 'income', kind: 'credit' },
            { value: 'transfer', label: 'Transfer', icon: 'transfer', kind: 'transfer' },
            { value: 'sync', label: 'Balance', icon: 'sync', kind: 'sync' },
            ...(loanAllowed ? [{ value: 'loan' as const, label: 'Loan', icon: 'loan' as const, kind: 'loan' }] : []),
          ]}
        />

        <Field label={type === 'sync' ? 'Balance at the start of the day' : type === 'loan' ? 'Amount borrowed' : 'Amount'} error={errors.amount}>
          {({ id, describedBy, invalid }) => (
            <MoneyInput
              id={id}
              big
              value={amount}
              onChange={setAmount}
              invalid={invalid}
              aria-describedby={describedBy}
              allowNegative={type === 'sync'}
              data-autofocus={!existing || undefined}
            />
          )}
        </Field>

        {type === 'transfer' && (
          <>
            <Segmented<'out' | 'in'>
              label="Direction"
              value={flow}
              onChange={setFlow}
              options={[
                { value: 'out', label: `Out of ${stream.name}`, icon: 'expense' },
                { value: 'in', label: `Into ${stream.name}`, icon: 'income' },
              ]}
            />
            <Field
              label={flow === 'out' ? 'To stream' : 'From stream'}
              error={errors.otherStream}
              hint={destinations.length === 0 ? 'You need another stream you can edit first.' : undefined}
            >
              {({ id, invalid, describedBy }) => (
                <select
                  id={id}
                  className="select"
                  value={otherStream}
                  disabled={destinations.length === 0}
                  aria-invalid={invalid || undefined}
                  aria-describedby={describedBy}
                  onChange={(e) => {
                    setOtherStream(e.target.value);
                    setOtherCategory('');
                  }}
                >
                  <option value="">{destinations.length === 0 ? 'No other streams' : 'Choose a stream…'}</option>
                  {destinations.map((s) => (
                    <option key={s.id} value={s.id}>
                      {s.name}
                    </option>
                  ))}
                </select>
              )}
            </Field>
          </>
        )}

        {type !== 'sync' && (
          <CategoryPicker
            label={type === 'transfer' ? `Category in ${stream.name}` : 'Category'}
            choices={leaves}
            value={categoryId}
            onChange={setCategoryId}
            error={errors.category}
            streamId={stream.id}
            allCategories={categories}
          />
        )}

        {type === 'transfer' && otherStream && (
          <CategoryPicker
            label={`Category in ${destinations.find((s) => s.id === otherStream)?.name ?? 'the other stream'}`}
            choices={otherLeaves}
            value={otherCategory}
            onChange={setOtherCategory}
            error={errors.otherCategory}
            streamId={otherStream}
            allCategories={otherCats}
          />
        )}

        <div className="grid-2 collapse">
          <Field label={type === 'sync' ? 'Date' : type === 'loan' ? 'Starts (the day it is drawn)' : rule === 'once' ? 'Date' : 'Starts'} error={errors.date}>
            {({ id, invalid }) => <DateInput id={id} value={date} onChange={setDate} invalid={invalid} required />}
          </Field>
          <Field label="Note" hint="Optional" error={errors.note}>
            {({ id, invalid, describedBy }) => (
              <TextInput id={id} value={note} onChange={setNote} invalid={invalid} aria-describedby={describedBy} maxLength={60} placeholder="e.g. Rent" />
            )}
          </Field>
        </div>

        {type === 'loan' && (
          <LoanFields
            form={loanForm}
            onChange={setLoanForm}
            start={date}
            principalCents={principal}
            streamId={stream.id}
            isOwner={isOwner}
            myStreams={myStreams}
            errors={errors}
          />
        )}

        {type !== 'sync' && type !== 'loan' && (
          <div className="stack">
            <div className="field-label">Repeat</div>
            <Segmented<FreqRule>
              label="Repeat"
              value={rule}
              onChange={(r) => {
                setRule(r);
                setDays([]);
              }}
              options={[
                { value: 'once', label: 'Once' },
                { value: 'daily', label: 'Daily' },
                { value: 'weekly', label: 'Weekly' },
                { value: 'monthly', label: 'Monthly' },
                { value: 'yearly', label: 'Yearly' },
              ]}
            />
            {rule !== 'once' && (
              <>
                <Field label="Every" error={errors.interval}>
                  {({ id, invalid }) => (
                    <div className="row">
                      <input
                        id={id}
                        className="input num"
                        style={{ width: 90 }}
                        inputMode="numeric"
                        value={interval}
                        aria-invalid={invalid || undefined}
                        onChange={(e) => setInterval(e.target.value.replace(/\D/g, '').slice(0, 3))}
                      />
                      <span className="muted">
                        {rule === 'daily' ? 'day(s)' : rule === 'weekly' ? 'week(s)' : rule === 'monthly' ? 'month(s)' : 'year(s)'}
                      </span>
                    </div>
                  )}
                </Field>
                {rule === 'weekly' && (
                  <Field label="On" hint={days.length === 0 ? `${WEEKDAY_SHORT[weekdayOfStart - 1]}, the start date's weekday` : undefined} error={errors.days}>
                    {() => (
                      <div className="day-picker" role="group" aria-label="Weekdays">
                        {WEEKDAY_SHORT.map((d, i) => (
                          <button
                            key={d}
                            type="button"
                            aria-pressed={days.includes(i + 1) || (days.length === 0 && weekdayOfStart === i + 1)}
                            onClick={() => setDays(toggle(days.length === 0 ? [weekdayOfStart] : days, i + 1))}
                          >
                            {d}
                          </button>
                        ))}
                      </div>
                    )}
                  </Field>
                )}
                {rule === 'monthly' && (
                  <Field label="On day" hint={days.length === 0 ? `The ${monthDayOfStart}${suffix(monthDayOfStart)}, the start date's day` : days.some((d) => d >= 29) ? 'Shorter months use their last day' : undefined} error={errors.days}>
                    {() => (
                      <div className="day-picker month" role="group" aria-label="Days of the month">
                        {Array.from({ length: 31 }, (_, i) => i + 1).map((d) => (
                          <button
                            key={d}
                            type="button"
                            aria-pressed={days.includes(d) || (days.length === 0 && monthDayOfStart === d)}
                            onClick={() => setDays(toggle(days.length === 0 ? [monthDayOfStart] : days, d))}
                          >
                            {d}
                          </button>
                        ))}
                      </div>
                    )}
                  </Field>
                )}
                <div className="field-label">Ends</div>
                <Segmented<EventDTO['end']['mode']>
                  label="Ends"
                  value={endMode}
                  onChange={setEndMode}
                  options={[
                    { value: 'never', label: 'Never' },
                    { value: 'until', label: 'On a date' },
                    { value: 'count', label: 'After' },
                  ]}
                />
                {endMode === 'until' && (
                  <Field label="Last date" error={errors.endDate}>
                    {({ id, invalid }) => <DateInput id={id} value={endDate} onChange={setEndDate} invalid={invalid} min={date} />}
                  </Field>
                )}
                {endMode === 'count' && (
                  <Field label="Number of times" error={errors.endCount}>
                    {({ id, invalid }) => (
                      <input
                        id={id}
                        className="input num"
                        style={{ width: 120 }}
                        inputMode="numeric"
                        value={endCount}
                        aria-invalid={invalid || undefined}
                        onChange={(e) => setEndCount(e.target.value.replace(/\D/g, '').slice(0, 5))}
                      />
                    )}
                  </Field>
                )}
              </>
            )}
            {preview && (
              <div className="preview-line">
                <Icon name="repeat" size="sm" />
                <span>
                  {preview.text}
                  {preview.next !== null && rule !== 'once' && <> · next {formatRelativeDay(preview.next, today)}</>}
                </span>
              </div>
            )}
          </div>
        )}

        {existing && mode.kind === 'edit' && type !== 'sync' && (
          <Switch checked={enabled} onChange={setEnabled} label="Counts towards the balance" hint="Turn off to pause it without deleting it." />
        )}

        {(save.error || remove.error) && <Callout tone="danger">{save.error ?? remove.error}</Callout>}
        <button type="submit" hidden />
      </form>
    </Sheet>
  );
}

function toggle(list: number[], v: number): number[] {
  return list.includes(v) ? list.filter((x) => x !== v) : [...list, v].sort((a, b) => a - b);
}

function suffix(n: number): string {
  const t = n % 100;
  if (t >= 11 && t <= 13) return 'th';
  return n % 10 === 1 ? 'st' : n % 10 === 2 ? 'nd' : n % 10 === 3 ? 'rd' : 'th';
}

function CategoryPicker({
  label,
  choices,
  value,
  onChange,
  error,
  streamId,
  allCategories,
}: {
  label: string;
  choices: ReturnType<typeof leafChoices>;
  value: string;
  onChange: (id: string) => void;
  error?: string | undefined;
  streamId: string;
  allCategories: CategoryDTO[];
}) {
  const { db } = useSession();
  const [adding, setAdding] = useState(false);
  const [name, setName] = useState('');
  const add = useAction(async () => {
    const color = leastUsedColor(allCategories.map((c) => c.color));
    const { id } = await createCategory(db, streamId, { name, color, parentId: null, hidden: false });
    onChange(id);
    setAdding(false);
    setName('');
  });
  return (
    <Field label={label} error={error ?? add.fields.name ?? add.error ?? undefined}>
      {() => (
        <div className="stack tight">
          <div className="cat-pills" role="radiogroup" aria-label={label}>
            {choices.map((c) => (
              <button
                key={c.cat.id}
                type="button"
                role="radio"
                aria-checked={c.cat.id === value}
                className="chip"
                style={{ ['--chip-color' as string]: c.cat.color }}
                onClick={() => onChange(c.cat.id)}
              >
                <span className="swatch" />
                {c.parent && <span className="parent">{c.parent.name} ›</span>}
                <span className="ellipsis">{c.cat.name}</span>
              </button>
            ))}
            {!adding && (
              <button type="button" className="chip" onClick={() => setAdding(true)}>
                <Icon name="plus" size="sm" />
                New
              </button>
            )}
          </div>
          {adding && (
            <div className="row">
              <input
                className="input"
                placeholder="Category name"
                value={name}
                autoFocus
                maxLength={40}
                onChange={(e) => setName(e.target.value)}
                onKeyDown={(e) => {
                  if (e.key === 'Enter') {
                    e.preventDefault();
                    void add.run();
                  } else if (e.key === 'Escape') {
                    e.preventDefault();
                    e.stopPropagation();
                    setAdding(false);
                  }
                }}
              />
              <Button variant="primary" busy={add.busy} onClick={() => void add.run()}>
                Create
              </Button>
              <Button variant="ghost" onClick={() => setAdding(false)}>
                Cancel
              </Button>
            </div>
          )}
        </div>
      )}
    </Field>
  );
}
