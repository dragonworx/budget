/** Your streams: today's balance, where each is heading, and warnings. */
import { useMemo, useState } from 'react';
import { Link } from 'wouter';
import { civilFromDays, type Day, formatDayLabel } from '../../shared/dates.ts';
import { formatMoney } from '../../shared/money.ts';
import { AppHeader } from '../app/Shell.tsx';
import { useSession } from '../app/hooks.ts';
import { type MyStream, type StreamSummary, useMyStreams, useStreamSummaries } from '../data/hooks.ts';
import { useToday } from '../lib/hooks.ts';
import { oneOf, usePref } from '../lib/prefs.ts';
import { reorderStreams } from '../sync/writes.ts';
import { Button, IconButton } from '../ui/Button.tsx';
import { Segmented } from '../ui/fields.tsx';
import { Icon } from '../ui/Icon.tsx';
import { Empty } from '../ui/misc.tsx';
import { reportError } from '../lib/notices.ts';
import { StreamForm } from '../stream/StreamForm.tsx';

type Layout = 'grid' | 'list';
const isLayout = oneOf(['grid', 'list'] as const);

export function HomePage() {
  const { me, db, firstSyncPending } = useSession();
  const { streams, loading } = useMyStreams(me.user.id);
  const summaries = useStreamSummaries(streams);
  const [layout, setLayout] = usePref<Layout>('streams.homeLayout', 'grid', isLayout);
  const [creating, setCreating] = useState(false);
  const [reordering, setReordering] = useState(false);
  const today = useToday();

  const total = useMemo(() => {
    let sum = 0;
    let any = false;
    for (const s of streams) {
      const v = summaries.get(s.id)?.todayCents;
      if (v !== null && v !== undefined && s.role === 'owner') {
        sum += v;
        any = true;
      }
    }
    return any ? sum : null;
  }, [streams, summaries]);

  const move = (i: number, dir: -1 | 1) => {
    const j = i + dir;
    if (j < 0 || j >= streams.length) return;
    const ids = streams.map((s) => s.id);
    [ids[i], ids[j]] = [ids[j]!, ids[i]!];
    reorderStreams(db, me.user.id, ids).catch((e: unknown) => reportError(e, "Couldn't reorder"));
  };

  const firstName = me.user.name?.split(' ')[0];

  return (
    <>
      <AppHeader />
      <main className="page">
        <div className="page-head">
          <div>
            <h1>{firstName ? `Hi, ${firstName}` : 'Your streams'}</h1>
            {total !== null && streams.length > 1 && (
              <p>
                Your streams together: <b className="num" style={{ color: total < 0 ? 'var(--debit)' : 'var(--text)' }}>{formatMoney(total)}</b> today
              </p>
            )}
          </div>
          {streams.length > 0 && (
            <div className="row">
              {streams.length > 1 && (
                <Button size="sm" variant={reordering ? 'primary' : 'ghost'} icon={reordering ? 'check' : 'grip'} onClick={() => setReordering((r) => !r)}>
                  {reordering ? 'Done' : 'Reorder'}
                </Button>
              )}
              <Segmented<Layout>
                label="Layout"
                value={layout}
                onChange={setLayout}
                options={[
                  { value: 'grid', label: '', icon: 'grid', title: 'Cards' },
                  { value: 'list', label: '', icon: 'list', title: 'List' },
                ]}
              />
              <Button variant="primary" icon="plus" onClick={() => setCreating(true)}>
                New stream
              </Button>
            </div>
          )}
        </div>

        {loading || (firstSyncPending && streams.length === 0) ? (
          <div className="stream-grid" aria-busy="true">
            {[0, 1, 2].map((i) => (
              <div key={i} className="skeleton" style={{ height: 168, borderRadius: 16 }} />
            ))}
          </div>
        ) : streams.length === 0 ? (
          <Empty
            icon="wallet"
            title="Create your first stream"
            action={
              <Button variant="primary" size="lg" icon="plus" onClick={() => setCreating(true)}>
                New stream
              </Button>
            }
          >
            A stream is one pot of money: a bank account, savings, a credit card. Give it today's balance, add what comes in and goes out, and
            Budgie shows where it's heading.
          </Empty>
        ) : (
          <div className={layout === 'grid' ? 'stream-grid' : 'stream-list'}>
            {streams.map((s, i) => (
              <StreamCard
                key={s.id}
                s={s}
                sum={summaries.get(s.id)}
                compact={layout === 'list'}
                today={today}
                reorder={reordering ? { up: i > 0 ? () => move(i, -1) : null, down: i < streams.length - 1 ? () => move(i, 1) : null } : null}
              />
            ))}
          </div>
        )}
      </main>
      {creating && <StreamForm stream={null} role="owner" usedColors={streams.map((s) => s.color)} onClose={() => setCreating(false)} />}
    </>
  );
}

function Sparkline({ values, color }: { values: number[]; color: string }) {
  if (values.length < 2) return <div className="spark" />;
  const min = Math.min(...values);
  const max = Math.max(...values);
  const span = max - min || 1;
  const w = 200;
  const h = 44;
  const pts = values.map((v, i) => `${((i / (values.length - 1)) * w).toFixed(1)},${(h - 3 - ((v - min) / span) * (h - 6)).toFixed(1)}`);
  const zeroY = min < 0 && max > 0 ? h - 3 - ((0 - min) / span) * (h - 6) : null;
  const id = `sg-${color.slice(1)}`;
  return (
    <svg className="spark" viewBox={`0 0 ${w} ${h}`} preserveAspectRatio="none" aria-hidden="true">
      <defs>
        <linearGradient id={id} x1="0" x2="0" y1="0" y2="1">
          <stop offset="0" stopColor={color} stopOpacity="0.28" />
          <stop offset="1" stopColor={color} stopOpacity="0" />
        </linearGradient>
      </defs>
      <path d={`M0,${h} L${pts.join(' L')} L${w},${h} Z`} fill={`url(#${id})`} />
      <polyline points={pts.join(' ')} fill="none" stroke={color} strokeWidth="2" vectorEffect="non-scaling-stroke" strokeLinejoin="round" />
      {zeroY !== null && <line x1="0" x2={w} y1={zeroY} y2={zeroY} stroke="var(--debit)" strokeDasharray="3 3" strokeWidth="1" vectorEffect="non-scaling-stroke" />}
    </svg>
  );
}

function StreamCard({
  s,
  sum,
  compact,
  today,
  reorder,
}: {
  s: MyStream;
  sum: StreamSummary | undefined;
  compact: boolean;
  today: Day;
  reorder: { up: (() => void) | null; down: (() => void) | null } | null;
}) {
  const balance = sum?.todayCents ?? null;
  const loan = sum?.loan ?? null;
  const refYear = civilFromDays(today).y;
  // A loan stream shows what is owed, not a (negative) balance.
  const shown = loan ? (loan.owedCents ?? 0) : balance === null ? s.seedCents : balance;
  const shownColor = !loan && balance !== null && balance < 0 ? 'var(--debit)' : undefined;
  const zeroDay = sum?.zeroDay ?? null;
  const alertDay = s.alertCents !== 0 ? (sum?.alertDay ?? null) : null;
  const foot = (
    <div className="sc-foot">
      {zeroDay !== null ? (
        <span className="badge danger">
          <Icon name="alert" size="sm" /> Below $0 {zeroDay === today ? 'today' : `on ${formatDayLabel(zeroDay, refYear)}`}
        </span>
      ) : alertDay !== null ? (
        <span className="badge warning">
          <Icon name="alert" size="sm" /> Under {formatMoney(s.alertCents, { trimCents: true })} {alertDay === today ? 'today' : `on ${formatDayLabel(alertDay, refYear)}`}
        </span>
      ) : loan ? (
        <span>{loan.owedCents === 0 ? 'Nothing owed' : 'Loan'}</span>
      ) : sum?.lowest ? (
        <span>
          Lowest in 90 days <b className="num">{formatMoney(sum.lowest.cents, { trimCents: true })}</b>
        </span>
      ) : (
        <span>{sum?.transactions ? `${sum.transactions} transactions` : 'No transactions yet'}</span>
      )}
      {s.role !== 'owner' && <span className="badge">{s.role === 'editor' ? 'Shared' : 'View only'}</span>}
    </div>
  );
  const body = compact ? (
    <>
      <div className="grow">
        <div className="sc-name ellipsis">{s.name}</div>
        {foot}
      </div>
      <div className="sc-balance num" style={{ color: shownColor }}>
        {formatMoney(shown)}
      </div>
    </>
  ) : (
    <>
      <div className="sc-head">
        <div className="sc-name grow ellipsis">{s.name}</div>
        <Icon name="chevronRight" size="sm" className="faint" />
      </div>
      <div>
        <div className="sc-balance num" style={{ color: shownColor }}>
          {formatMoney(shown)}
        </div>
        <div className="muted" style={{ fontSize: 12.5 }}>
          {loan ? 'Owed today' : balance === null ? 'Starting balance' : 'Today'}
        </div>
      </div>
      <Sparkline values={sum?.spark ?? []} color={s.color} />
      {foot}
    </>
  );
  if (reorder) {
    return (
      <div className={['stream-card', compact && 'compact'].filter(Boolean).join(' ')} style={{ ['--stream' as string]: s.color, cursor: 'default' }}>
        <div className="row">
          <div className="sc-name grow ellipsis">{s.name}</div>
          <IconButton icon="chevronLeft" label={`Move ${s.name} earlier`} size="sm" disabled={!reorder.up} onClick={() => reorder.up?.()} style={{ transform: 'rotate(90deg)' }} />
          <IconButton icon="chevronRight" label={`Move ${s.name} later`} size="sm" disabled={!reorder.down} onClick={() => reorder.down?.()} style={{ transform: 'rotate(90deg)' }} />
        </div>
      </div>
    );
  }
  return (
    <Link href={`/s/${s.id}`} className={['stream-card', compact && 'compact'].filter(Boolean).join(' ')} style={{ ['--stream' as string]: s.color }}>
      {body}
    </Link>
  );
}
