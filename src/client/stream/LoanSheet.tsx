/**
 * A loan at a glance: what is owed, the repayments it needs, the interest it charges and
 * when it is paid off, with warnings that come with a fix (set up repayments, end them at
 * the payoff).
 */
import { type Day, formatDay, formatShortDate, parseDay } from '../../shared/dates.ts';
import { endOf, frequencyOf } from '../../shared/engine.ts';
import { repaymentDate } from '../../shared/loan.ts';
import { formatMoney } from '../../shared/money.ts';
import { finalFire } from '../../shared/recurrence.ts';
import type { EventDTO } from '../../shared/types.ts';
import { useSession } from '../app/hooks.ts';
import { useAction } from '../lib/action.ts';
import { notify } from '../lib/notices.ts';
import { type EventDraft, saveEvent } from '../sync/writes.ts';
import { Button } from '../ui/Button.tsx';
import { confirm } from '../ui/confirm.tsx';
import { Callout } from '../ui/misc.tsx';
import { Sheet } from '../ui/Sheet.tsx';
import type { EditorMode } from './EventEditor.tsx';
import { FREQUENCY_LABEL, type LoanFigures, loanDescription, rateLabel } from './loanInfo.ts';

/** A transaction as the editor would save it. */
function draftOf(e: EventDTO): EventDraft {
  return {
    streamId: e.streamId,
    kind: e.kind,
    categoryId: e.categoryId,
    label: e.label,
    direction: e.direction,
    amountCents: e.amountCents,
    startDate: e.startDate,
    frequency: e.frequency,
    end: e.end,
    enabled: e.enabled,
    toStreamId: e.toStreamId,
    toCategoryId: e.toCategoryId,
    position: e.position,
    loan: e.loan,
    offsetStreamId: e.offsetStreamId,
  };
}

/** The money coming into the loan's stream: repayments. */
export function repaymentsOf(events: readonly EventDTO[], streamId: string): EventDTO[] {
  return events.filter(
    (e) =>
      e.enabled &&
      ((e.kind === 'transfer' && e.toStreamId === streamId && e.streamId !== streamId) || (e.kind === 'standard' && e.streamId === streamId && e.direction === 'credit')),
  );
}

export function LoanSheet({
  loan,
  figures,
  repayments,
  offset,
  interestWithoutOffsetCents,
  canEdit,
  today,
  onEdit,
  onClose,
}: {
  loan: EventDTO;
  figures: LoanFigures;
  repayments: EventDTO[];
  /** The linked offset account: its name, or null when it isn't shared with this person. */
  offset: { name: string | null } | null;
  /** Total interest had there been no offset account (null without one). */
  interestWithoutOffsetCents: number | null;
  canEdit: boolean;
  today: Day;
  onEdit: (mode: EditorMode) => void;
  onClose: () => void;
}) {
  const { db, me } = useSession();
  const f = figures;
  const paidOff = f.payoffDay !== null && f.payoffDay <= today;
  const every = FREQUENCY_LABEL[f.terms.repaymentFrequency];
  const minimum = f.minimums.find((m) => m.from <= Math.max(today, f.start)) ?? f.minimums[0] ?? null;
  const later = f.minimums.filter((m) => m !== minimum && m.from > today);
  const notByTermEnd = f.payoffDay === null || f.payoffDay > f.termEnd;
  // Repayments that go on after the loan is paid off.
  const runOn =
    f.payoffDay === null
      ? []
      : repayments.filter((e) => {
          if (e.frequency.rule === 'once') return false;
          const last = finalFire(frequencyOf(e), parseDay(e.startDate), endOf(e));
          return last === null || last > f.payoffDay!;
        });

  const setUp = () => {
    const first = formatDay(nextRepaymentOn(f, today));
    const freq = f.terms.repaymentFrequency;
    onEdit({
      kind: 'new',
      type: 'transfer',
      date: first,
      preset: {
        flow: 'in',
        amountCents: minimum?.amountCents,
        rule: freq === 'monthly' ? 'monthly' : 'weekly',
        interval: freq === 'fortnightly' ? 2 : 1,
        note: 'Loan repayment',
      },
    });
  };

  const endAtPayoff = useAction(async () => {
    if (f.payoffDay === null) return false;
    const until = formatDay(f.payoffDay);
    const ok = await confirm({
      title: 'End repayments when the loan is paid off?',
      message: `${runOn.length === 1 ? 'The repayment' : `${runOn.length} repayments`} will stop on ${formatShortDate(f.payoffDay)}.`,
      confirmLabel: 'End them',
    });
    if (!ok) return false;
    for (const e of runOn) {
      if (e.startDate > until) continue;
      await saveEvent(db, me.user, e.id, { ...draftOf(e), end: { mode: 'until', until } });
    }
    notify({ kind: 'success', message: `Repayments end on ${formatShortDate(f.payoffDay)}` });
    return true;
  });

  const saved = interestWithoutOffsetCents !== null ? interestWithoutOffsetCents - f.totalInterestCents : null;

  return (
    <Sheet open onClose={onClose} title={loan.label ?? 'Loan'} width={520}>
      <div className="stack loose">
        <div className="stack tight">
          <div className="muted">{paidOff ? 'Paid off' : 'Owed today'}</div>
          <div className="num" style={{ fontFamily: 'var(--font-display)', fontSize: 32, fontWeight: 800 }}>
            {f.owedTodayCents === null ? '—' : formatMoney(f.owedTodayCents)}
          </div>
          <div className="muted">
            {formatMoney(f.principalCents)} borrowed {formatShortDate(f.start)} · {loanDescription(loan, today)}
          </div>
        </div>

        <dl className="loan-stats">
          {minimum && (
            <div>
              <dt>Minimum repayment</dt>
              <dd className="num">
                {formatMoney(minimum.amountCents)} <span className="muted">{every}</span>
                {minimum.finalRepaymentCents !== null && minimum.finalRepaymentCents !== minimum.amountCents && (
                  <span className="muted"> · last {formatMoney(minimum.finalRepaymentCents)}</span>
                )}
              </dd>
            </div>
          )}
          {later.map((m) => (
            <div key={m.from}>
              <dt>
                From {formatShortDate(m.from)} {m.reason === 'interestOnlyEnd' ? '(interest-only ends)' : `(${rateLabel(f.terms, m.from)})`}
              </dt>
              <dd className="num">
                {formatMoney(m.amountCents)} <span className="muted">{every}</span>
              </dd>
            </div>
          ))}
          <div>
            <dt>Next interest</dt>
            <dd className="num">{f.nextCharge ? `${formatMoney(f.nextCharge.cents)} on ${formatShortDate(f.nextCharge.day)}` : '—'}</dd>
          </div>
          <div>
            <dt>Interest this month</dt>
            <dd className="num">{formatMoney(f.interestThisMonthCents)}</dd>
          </div>
          <div>
            <dt>Interest so far</dt>
            <dd className="num">{formatMoney(f.interestToDateCents)}</dd>
          </div>
          <div>
            <dt>Interest over the loan</dt>
            <dd className="num">{formatMoney(f.totalInterestCents)}</dd>
          </div>
          <div>
            <dt>{f.payoffDay !== null && f.payoffDay <= f.termEnd ? 'Paid off' : 'Term ends'}</dt>
            <dd className="num">{formatShortDate(f.payoffDay !== null && f.payoffDay <= f.termEnd ? f.payoffDay : f.termEnd)}</dd>
          </div>
          {offset && (
            <div>
              <dt>Offset account</dt>
              <dd>
                {offset.name ?? 'Not shared with you'}
                {saved !== null && saved > 0 && <span className="muted num"> · saves {formatMoney(saved)}</span>}
              </dd>
            </div>
          )}
        </dl>

        {repayments.length === 0 && !paidOff && (
          <Callout tone="warning" icon="alert">
            No repayments go into this stream yet, so the loan only grows.
            {canEdit && minimum && (
              <div style={{ marginTop: 8 }}>
                <Button size="sm" variant="primary" onClick={setUp}>
                  Set up repayments of {formatMoney(minimum.amountCents)} {every}
                </Button>
              </div>
            )}
          </Callout>
        )}
        {repayments.length > 0 && notByTermEnd && (
          <Callout tone="warning" icon="alert">
            At these repayments it isn’t paid off by the end of the term ({formatShortDate(f.termEnd)})
            {f.owedAtTermEndCents !== null && f.owedAtTermEndCents > 0 ? `: ${formatMoney(f.owedAtTermEndCents)} would still be owed` : ''}.
            {canEdit && minimum && (
              <div style={{ marginTop: 8 }}>
                <Button size="sm" onClick={setUp}>
                  Add a repayment
                </Button>
              </div>
            )}
          </Callout>
        )}
        {runOn.length > 0 && f.payoffDay !== null && (
          <Callout icon="info">
            It’s paid off on {formatShortDate(f.payoffDay)}, but {runOn.length === 1 ? 'a repayment carries' : `${runOn.length} repayments carry`} on after that.
            {canEdit && (
              <div style={{ marginTop: 8 }}>
                <Button size="sm" busy={endAtPayoff.busy} onClick={() => void endAtPayoff.run()}>
                  End repayments at the payoff
                </Button>
              </div>
            )}
          </Callout>
        )}
        {endAtPayoff.error && <Callout tone="danger">{endAtPayoff.error}</Callout>}

        {canEdit && (
          <Button icon="edit" onClick={() => onEdit({ kind: 'edit', event: loan })}>
            Edit the loan
          </Button>
        )}
      </div>
    </Sheet>
  );
}

/** The loan's first scheduled repayment day on or after `today`, so new repayments keep its rhythm. */
function nextRepaymentOn(f: LoanFigures, today: Day): Day {
  for (let k = 0; ; k++) {
    const d = repaymentDate(f.terms, f.start, k);
    if (d >= today || d >= f.termEnd) return Math.max(d, today);
  }
}
