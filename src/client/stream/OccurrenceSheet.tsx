/**
 * One occurrence of a transaction: what it is and what it does to the
 * balance, with the changes that make sense for it (this one, from here on,
 * or the whole series).
 */
import { useState } from 'react';
import { civilFromDays, type Day, formatDay, formatDayLabel, parseDay } from '../../shared/dates.ts';
import { endOf, frequencyOf, OCC_SYNC } from '../../shared/engine.ts';
import { centsToInput, formatMoney, parseMoney } from '../../shared/money.ts';
import { describeEnd, describeFrequency } from '../../shared/recurrence.ts';
import type { Direction, PeerDTO, Role } from '../../shared/types.ts';
import { roleAtLeast } from '../../shared/types.ts';
import { useSession } from '../app/hooks.ts';
import { useAction } from '../lib/action.ts';
import { notify, reportError } from '../lib/notices.ts';
import { clearOccurrence, deleteEvent, deleteFollowing, restoreEvent, setOccurrence, snapshotEvent } from '../sync/writes.ts';
import { Button } from '../ui/Button.tsx';
import { confirm } from '../ui/confirm.tsx';
import { Field, MoneyInput, Segmented } from '../ui/fields.tsx';
import { Callout } from '../ui/misc.tsx';
import { Sheet } from '../ui/Sheet.tsx';
import type { CategoryInfo } from './categories.ts';
import type { EditorMode } from './EventEditor.tsx';
import { loanDescription, loanTitle } from './loanInfo.ts';
import { isInterest, isOverridden, isSkipped, type OccRow, occurrenceName } from './model.ts';

export function OccurrenceSheet({
  row,
  balance,
  role,
  cats,
  peers,
  today,
  onEdit,
  onLoanSummary,
  onClose,
}: {
  row: OccRow;
  balance: number | null;
  role: Role;
  cats: Map<string, CategoryInfo>;
  peers: Map<string, PeerDTO>;
  today: Day;
  onEdit: (mode: EditorMode) => void;
  /** Opens the stream's loan summary (loan rows). */
  onLoanSummary?: (() => void) | undefined;
  onClose: () => void;
}) {
  const { db, me } = useSession();
  const v = row.view;
  const e = v.event;
  const date = formatDay(row.day);
  const sync = (row.flags & OCC_SYNC) !== 0;
  const interest = isInterest(row.flags);
  const loan = e.kind === 'loan';
  const repeating = e.frequency.rule !== 'once' && !sync && !loan;
  const skipped = isSkipped(row.flags);
  const overridden = isOverridden(row.flags);
  const canEdit = roleAtLeast(role, 'editor');
  const info = cats.get(v.categoryId);
  const [changing, setChanging] = useState(false);
  const exception = e.exceptions.find((x) => x.date === date);
  const [amount, setAmount] = useState(centsToInput(Math.abs(exception?.amountCents ?? e.amountCents)));
  const [direction, setDirection] = useState<Direction>(exception?.direction ?? e.direction);
  const [amountError, setAmountError] = useState<string | null>(null);

  const act = useAction(async (fn: () => Promise<void>) => {
    await fn();
    return true;
  });

  const title = occurrenceName(row, cats, peers);
  const refYear = civilFromDays(today).y;
  const dayLabel = formatDayLabel(row.day, refYear);

  /** Makes the change, closes the sheet and offers to undo it. */
  const run = (fn: () => Promise<void>, done: string) =>
    void act
      .run(async () => {
        const before = await snapshotEvent(db, e.id);
        await fn();
        if (!before) return;
        notify({
          kind: 'success',
          message: done,
          action: { label: 'Undo', run: () => void restoreEvent(db, before).catch((err: unknown) => reportError(err, 'Couldn’t undo that')) },
        });
      })
      .then((ok) => ok && onClose());

  const saveChange = () => {
    const m = parseMoney(amount);
    if (!m.ok) {
      setAmountError(m.error);
      return;
    }
    if (m.cents === 0) {
      setAmountError('Enter an amount above zero');
      return;
    }
    setAmountError(null);
    run(() => setOccurrence(db, e, date, { skip: false, amountCents: m.cents, direction: e.kind === 'standard' ? direction : null }), `Changed ${title} on ${dayLabel}`);
  };

  const deleteScoped = async () => {
    if (!repeating) {
      const ok = await confirm({
        title: sync ? 'Delete this balance sync?' : loan ? 'Delete this loan?' : 'Delete this transaction?',
        message: e.kind === 'transfer' ? 'It is removed from both streams.' : loan ? 'The amount borrowed and all its interest are removed. This can’t be undone.' : 'This can’t be undone.',
        confirmLabel: 'Delete',
        danger: true,
      });
      if (ok) run(() => deleteEvent(db, e.id), `Deleted ${title}`);
      return;
    }
    setDeleting(true);
  };
  const [deleting, setDeleting] = useState(false);

  const signed = row.cents;

  return (
    <Sheet open onClose={onClose} title={title} width={480} dismissible={!act.busy}>
      <div className="stack loose">
        <div className="stack tight">
          <div className={['num', sync ? 'sync' : signed > 0 ? 'credit' : 'debit'].join(' ')} style={{ fontFamily: 'var(--font-display)', fontSize: 30, fontWeight: 800 }}>
            {sync ? formatMoney(e.amountCents) : formatMoney(skipped ? v.sign * e.amountCents : signed, { signed: true })}
          </div>
          <div className="muted">
            {dayLabel}
            {info && !sync && <> · {info.path}</>}
          </div>
          {sync && (
            <div className="muted">
              Balance set at the start of the day. Before it, the forecast was {formatMoney(e.amountCents - row.cents)} (
              {formatMoney(row.cents, { signed: true })}).
            </div>
          )}
          {repeating && (
            <div className="muted">
              {[describeFrequency(frequencyOf(e), parseDay(e.startDate)), describeEnd(endOf(e))].filter(Boolean).join(', ')}
            </div>
          )}
          {interest && <div className="muted">Charged on {e.label ?? loanTitle(e, row.day)}, worked out from the loan’s terms.</div>}
          {loan && !interest && <div className="muted">The amount borrowed: {loanDescription(e, row.day)}.</div>}
          {balance !== null && (
            <div className="muted">
              End of day balance <b className="num" style={{ color: balance < 0 ? 'var(--debit)' : 'var(--text)' }}>{formatMoney(balance)}</b>
            </div>
          )}
          {skipped && <span className="badge">Skipped on this date</span>}
          {overridden && !skipped && <span className="badge accent">Changed for this date (usually {formatMoney(e.amountCents)})</span>}
          {!e.enabled && <span className="badge">Paused</span>}
        </div>

        {!canEdit && !interest && <Callout icon="lock">You can view this stream but not change it.</Callout>}

        {loan && (
          <div className="scope-list">
            {onLoanSummary && (
              <button type="button" onClick={onLoanSummary}>
                Loan summary
                <span>What is owed, repayments and interest</span>
              </button>
            )}
            {canEdit && (
              <button type="button" onClick={() => onEdit({ kind: 'edit', event: e })}>
                Edit the loan
                <span>{interest ? 'Interest is worked out from the rate, the term and the repayments' : 'Amount, rate, term and more'}</span>
              </button>
            )}
          </div>
        )}

        {canEdit && !loan && !deleting && !changing && (
          <div className="scope-list">
            {repeating && (
              <>
                {!skipped && (
                  <button type="button" onClick={() => setChanging(true)}>
                    Change this one
                    <span>A different amount on {dayLabel} only</span>
                  </button>
                )}
                {skipped || overridden ? (
                  <button
                    type="button"
                    onClick={() =>
                      run(
                        () => clearOccurrence(db, e.id, date),
                        skipped ? `${title} is back on ${dayLabel}` : `${title} on ${dayLabel} is back to ${formatMoney(e.amountCents)}`,
                      )
                    }
                  >
                    {skipped ? 'Don’t skip it' : 'Undo the change'}
                    <span>Back to the usual {formatMoney(e.amountCents)}</span>
                  </button>
                ) : (
                  <button type="button" onClick={() => run(() => setOccurrence(db, e, date, { skip: true }), `Skipped ${title} on ${dayLabel}`)}>
                    Skip this one
                    <span>No effect on the balance on this date</span>
                  </button>
                )}
                {row.day > parseDay(e.startDate) && (
                  <button type="button" onClick={() => onEdit({ kind: 'split', event: e, date })}>
                    Change from this date on
                    <span>Earlier occurrences stay as they are</span>
                  </button>
                )}
              </>
            )}
            <button type="button" onClick={() => onEdit({ kind: 'edit', event: e })}>
              {repeating ? 'Edit every occurrence' : 'Edit'}
              <span>{repeating ? 'Amount, category, schedule and more' : 'Amount, category, date and more'}</span>
            </button>
          </div>
        )}

        {changing && (
          <form
            className="stack"
            onSubmit={(ev) => {
              ev.preventDefault();
              saveChange();
            }}
          >
            {e.kind === 'standard' && (
              <Segmented<Direction>
                label="Direction"
                className="kinds"
                value={direction}
                onChange={setDirection}
                options={[
                  { value: 'debit', label: 'Expense', icon: 'expense', kind: 'debit' },
                  { value: 'credit', label: 'Income', icon: 'income', kind: 'credit' },
                ]}
              />
            )}
            <Field label={`Amount on ${dayLabel}`} error={amountError ?? act.fields.amount_cents}>
              {({ id, invalid }) => <MoneyInput id={id} big value={amount} onChange={setAmount} invalid={invalid} autoFocus />}
            </Field>
            <div className="row" style={{ justifyContent: 'flex-end' }}>
              <Button onClick={() => setChanging(false)}>Back</Button>
              <Button variant="primary" type="submit" busy={act.busy}>
                Save for this date
              </Button>
            </div>
          </form>
        )}

        {deleting && (
          <div className="scope-list">
            <button type="button" onClick={() => run(() => setOccurrence(db, e, date, { skip: true }), `Skipped ${title} on ${dayLabel}`)}>
              Only this one
              <span>Skip {dayLabel}</span>
            </button>
            <button type="button" onClick={() => run(() => deleteFollowing(db, me.user, e, date), `Deleted ${title} from ${dayLabel} on`)}>
              This and all later ones
              <span>It stops after the previous occurrence</span>
            </button>
            <button type="button" onClick={() => run(() => deleteEvent(db, e.id), `Deleted every ${title}`)}>
              Every occurrence
              <span>Removes the whole series{e.kind === 'transfer' ? ', from both streams' : ''}</span>
            </button>
            <Button variant="ghost" onClick={() => setDeleting(false)}>
              Back
            </Button>
          </div>
        )}

        {canEdit && !interest && !deleting && !changing && (
          <Button variant="danger-soft" icon="trash" onClick={() => void deleteScoped()}>
            Delete…
          </Button>
        )}

        {act.error && <Callout tone="danger">{act.error}</Callout>}
      </div>
    </Sheet>
  );
}
