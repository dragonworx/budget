/**
 * One stream: its balance over time (the timeline, as large as the screen
 * allows) and its activity and plan. Desktop docks the lists beside the
 * timeline (resizable); phones split the screen, timeline above the lists,
 * each scrolling on its own, with an add button in reach.
 */
import { type CSSProperties, memo, type Ref, startTransition, useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { Link } from 'wouter';
import { type Day, formatDay, parseDay } from '../../shared/dates.ts';
import { computeSeries, type EventView, endOf, engineInputFor, frequencyOf, OCC_SYNC } from '../../shared/engine.ts';
import { loanTermEnd } from '../../shared/loan.ts';
import { finalFire } from '../../shared/recurrence.ts';
import { formatMoney } from '../../shared/money.ts';
import { SYNC_COLOR } from '../../shared/palette.ts';
import { nextFireOnOrAfter } from '../../shared/recurrence.ts';
import { type PeerDTO, roleAtLeast, type StreamDTO } from '../../shared/types.ts';
import { AppHeader } from '../app/Shell.tsx';
import { useSession } from '../app/hooks.ts';
import { type ComputedStream, type StreamEngine, useMyStreams, useOffset, useSeries, useStreamData, useStreamEngine } from '../data/hooks.ts';
import { useMediaQuery, useToday } from '../lib/hooks.ts';
import { isNumber, oneOf, usePref } from '../lib/prefs.ts';
import { Button, IconButton } from '../ui/Button.tsx';
import { DateInput, Field } from '../ui/fields.tsx';
import { Icon } from '../ui/Icon.tsx';
import { Menu, MenuItem, MenuSeparator } from '../ui/Menu.tsx';
import { Callout, Empty } from '../ui/misc.tsx';
import { Sheet } from '../ui/Sheet.tsx';
import { CategoriesManager } from '../stream/CategoriesManager.tsx';
import { type CategoryInfo, categoryIndex } from '../stream/categories.ts';
import { type EditorMode, EventEditor } from '../stream/EventEditor.tsx';
import { Ledger, type LedgerHandle, PlanList } from '../stream/Lists.tsx';
import { loanEventOf, loanFigures, loanTermsOf, loanTitle } from '../stream/loanInfo.ts';
import { LoanSheet, repaymentsOf } from '../stream/LoanSheet.tsx';
import { dayDetail, eventName, lastScheduledDay, ledgerRows, occurrenceNear, type OccRow, planGroups } from '../stream/model.ts';
import { OccurrenceSheet } from '../stream/OccurrenceSheet.tsx';
import { concretePeriod, describePeriod, isUnit, PERIOD_LABEL, PERIOD_MENU, type PeriodControl, usePeriod } from '../stream/range.ts';
import { ShareDialog } from '../stream/ShareDialog.tsx';
import { StreamForm } from '../stream/StreamForm.tsx';
import { Timeline, type TimelineHandle, type TimelineLane } from '../stream/Timeline.tsx';

type Tab = 'activity' | 'plan';
const isTab = oneOf(['activity', 'plan'] as const);
type Overlay =
  | { kind: 'editor'; mode: EditorMode }
  | { kind: 'occurrence'; row: OccRow }
  | { kind: 'settings' }
  | { kind: 'categories' }
  | { kind: 'share' }
  | { kind: 'custom-range' }
  | { kind: 'loan' }
  | null;

export function StreamPage({ id }: { id: string }) {
  const { me } = useSession();
  const today = useToday();
  const desktop = useMediaQuery('(min-width: 1000px)');
  const { data, loading } = useStreamData(id, me.user.id);
  const { streams: myStreams } = useMyStreams(me.user.id);
  const periodCtl = usePeriod(today);
  const { period } = periodCtl;
  const [tab, setTab] = usePref<Tab>('stream.tab', 'activity', isTab);
  const [dockW, setDockW] = usePref<number>('timeline.dockedListWidth', 440, isNumber);
  const [overlay, setOverlay] = useState<Overlay>(null);
  const [search, setSearch] = useState('');
  const [searchOpen, setSearchOpen] = useState(false);
  const [scroller, setScroller] = useState<HTMLDivElement | null>(null);
  const timeline = useRef<TimelineHandle>(null);
  const ledger = useRef<LedgerHandle>(null);

  const seed = data ? parseDay(data.stream.seedDate) : today;
  // A loan: its stream's balance is what is owed, and the series runs to the end of its term.
  const loan = useMemo(() => (data ? loanEventOf(data.events, data.stream.id) : null), [data]);
  const loanTerms = useMemo(() => (loan ? loanTermsOf(loan) : null), [loan]);
  const loanEnd = loan && loanTerms ? loanTermEnd(loanTerms, parseDay(loan.startDate)) : null;
  const offsetInfo = useOffset(data);
  const lastKnown = useMemo(() => (data ? lastScheduledDay(data.events) : today), [data, today]);
  const concrete = useMemo(() => concretePeriod(period, seed, lastKnown, today), [period, seed, lastKnown, today]);
  // The series through the period (and two years ahead): the chart extends its own copy as it
  // zooms out, so the lists don't recompute while it does.
  const pageThrough = Math.max(today + 730, concrete.to + 31, (loanEnd ?? 0) + 1);
  const engine = useStreamEngine(data, offsetInfo.offset);
  const computed = useSeries(engine, pageThrough);
  const cats = useMemo(() => categoryIndex(data?.categories ?? []), [data?.categories]);
  const peers = data?.peers ?? new Map<string, PeerDTO>();
  const role = data?.role ?? 'viewer';
  const canEdit = roleAtLeast(role, 'editor');

  const needle = search.trim().toLowerCase();
  const match = useCallback(
    (v: EventView) => {
      if (!needle) return true;
      const name = eventName(v, cats, peers).toLowerCase();
      const cat = cats.get(v.categoryId)?.path.toLowerCase() ?? '';
      return name.includes(needle) || cat.includes(needle) || (v.event.label ?? '').toLowerCase().includes(needle);
    },
    [needle, cats, peers],
  );
  const rows = useMemo(() => (computed ? ledgerRows(computed, concrete.from, concrete.to, needle ? match : null) : []), [computed, concrete, match, needle]);
  const views = engine?.views;
  // Plan: the transactions that happen in the period (all of them for All time), paused ones included.
  const bounded = period.from !== null;
  const planViews = useMemo(() => {
    if (!views) return [];
    return views.filter((v) => {
      if (needle && !match(v)) return false;
      if (!bounded) return true;
      const start = parseDay(v.event.startDate);
      if (v.event.kind === 'sync') return start >= concrete.from && start <= concrete.to;
      return nextFireOnOrAfter(frequencyOf(v.event), start, endOf(v.event), concrete.from, concrete.to - concrete.from) !== null;
    });
  }, [views, needle, match, bounded, concrete]);
  const groups = useMemo(() => planGroups(planViews, cats, data?.categories ?? []), [planViews, cats, data?.categories]);
  const occCount = useMemo(() => rows.reduce((n, r) => n + (r.type === 'occ' ? 1 : 0), 0), [rows]);

  // Fit the timeline to the period once all of the stream's data has first arrived (the stream
  // row can land before its transactions), and again when an empty stream gets its first
  // transaction, as a scale fitted to a flat line says nothing. After that the view is the user's.
  const fitted = useRef<'no' | 'empty' | 'yes'>('no');
  const hasEvents = (data?.events.length ?? 0) > 0;
  useEffect(() => {
    if (loading || !data || !computed || fitted.current === 'yes') return;
    if (fitted.current === 'empty' && !hasEvents) return;
    fitted.current = hasEvents ? 'yes' : 'empty';
    timeline.current?.fit(concrete.from, concrete.to);
  }, [loading, data, computed, concrete, hasEvents]);
  // Another kind of period (Monthly, custom dates…) fits the timeline to it; stepping to the
  // next or previous one keeps the timeline's zoom, and brings the period into view if it is out.
  const periodKey = `${concrete.from}:${concrete.to}`;
  const lastPeriod = useRef({ key: periodKey, kind: period.kind });
  useEffect(() => {
    const was = lastPeriod.current;
    if (was.key === periodKey && was.kind === period.kind) return;
    lastPeriod.current = { key: periodKey, kind: period.kind };
    if (was.kind !== period.kind || period.kind === 'custom') timeline.current?.fit(concrete.from, concrete.to);
    else timeline.current?.reveal(concrete.from, concrete.to);
  }, [periodKey, period.kind, concrete]);

  // Open the activity list at today (or the start of the period), and at a day picked on the
  // timeline once its period's rows are in.
  const pendingDay = useRef<Day | null>(null);
  const scrolledFor = useRef('');
  useEffect(() => {
    if (rows.length === 0 || tab !== 'activity' || !scroller) return;
    if (pendingDay.current !== null) {
      const day = pendingDay.current;
      pendingDay.current = null;
      requestAnimationFrame(() => ledger.current?.scrollToDay(day));
      scrolledFor.current = periodKey;
      return;
    }
    if (scrolledFor.current === periodKey) return;
    scrolledFor.current = periodKey;
    const target = today >= concrete.from && today <= concrete.to ? today : concrete.from;
    requestAnimationFrame(() => ledger.current?.scrollToDay(target));
  }, [rows, tab, periodKey, scroller, today, concrete]);

  const pickDay = useCallback(
    (day: Day) => {
      setTab('activity');
      if (day >= concrete.from && day <= concrete.to) {
        pendingDay.current = null;
        requestAnimationFrame(() => ledger.current?.scrollToDay(day));
      } else if (isUnit(period.kind)) {
        pendingDay.current = day;
        periodCtl.goTo(day);
      }
    },
    [concrete, period.kind, periodCtl, setTab],
  );

  const openOccurrence = useCallback((row: OccRow) => setOverlay({ kind: 'occurrence', row }), []);

  const goToday = () => {
    if (!periodCtl.isCurrent) {
      pendingDay.current = today;
      periodCtl.goTo(today);
    } else {
      setTab('activity');
      requestAnimationFrame(() => ledger.current?.scrollToDay(today));
    }
    timeline.current?.goTo(today);
  };

  if (!data) {
    return (
      <>
        <AppHeader back="/" title={loading ? '' : 'Stream'} />
        <div className="page narrow">
          {loading ? (
            <div className="stack">
              <div className="skeleton" style={{ height: 300 }} />
              <div className="skeleton" style={{ height: 200 }} />
            </div>
          ) : (
            <Empty icon="alert" title="This stream isn't available" action={<Link href="/" className="btn primary">Back to streams</Link>}>
              It may have been deleted, or you no longer have access to it.
            </Empty>
          )}
        </div>
      </>
    );
  }

  const stream = data.stream;
  const addDate = period.kind === 'day' && period.from !== null ? period.from : today;
  const otherStreams = myStreams.filter((s) => s.id !== stream.id);
  const openAdd = () => setOverlay({ kind: 'editor', mode: { kind: 'new', date: formatDay(addDate) } });

  const header = (
    <AppHeader
      back="/"
      title={
        <>
          <span className="swatch" style={{ background: stream.color }} />
          <span className="ellipsis">{stream.name}</span>
          {role !== 'owner' && <span className="badge hide-mobile">{role === 'editor' ? 'Shared · can edit' : 'Shared · view only'}</span>}
        </>
      }
    >
      {canEdit && desktop && (
        <Button variant="primary" icon="plus" onClick={openAdd}>
          Add
        </Button>
      )}
      <IconButton icon="users" label="Share" onClick={() => setOverlay({ kind: 'share' })} />
      <Menu label="Stream" trigger={(p) => <IconButton {...p} icon="more" label="Stream menu" />}>
        <MenuItem icon="tag" onSelect={() => setOverlay({ kind: 'categories' })}>
          Categories
        </MenuItem>
        {loan && (
          <MenuItem icon="loan" onSelect={() => setOverlay({ kind: 'loan' })}>
            Loan summary
          </MenuItem>
        )}
        {canEdit && (
          <MenuItem icon="sync" onSelect={() => setOverlay({ kind: 'editor', mode: { kind: 'new', date: formatDay(today), type: 'sync' } })}>
            Set today's balance
          </MenuItem>
        )}
        <MenuSeparator />
        <MenuItem icon="settings" onSelect={() => setOverlay({ kind: 'settings' })}>
          Stream settings
        </MenuItem>
      </Menu>
    </AppHeader>
  );

  const emptyList = (
    <Empty
      icon={needle ? 'search' : 'list'}
      title={needle ? 'Nothing matches' : data.events.length === 0 ? 'No transactions yet' : 'Nothing in this period'}
      action={
        !needle && canEdit && data.events.length === 0 ? (
          <Button variant="primary" icon="plus" onClick={openAdd}>
            Add a transaction
          </Button>
        ) : undefined
      }
    >
      {needle
        ? 'Try another word.'
        : data.events.length === 0
          ? 'Add your income, bills and spending, once or repeating, and see where the balance is heading.'
          : 'Step to another period, or pick a longer one.'}
    </Empty>
  );

  const showSearch = searchOpen || search !== '';
  const dock = (
    <section className="dock" aria-label="Transactions">
      <div className="tabs" role="tablist">
        <button type="button" role="tab" aria-selected={tab === 'activity'} onClick={() => setTab('activity')}>
          Activity <span className="count">{occCount}</span>
        </button>
        <button type="button" role="tab" aria-selected={tab === 'plan'} onClick={() => setTab('plan')}>
          Plan <span className="count">{planViews.length}</span>
        </button>
        <span className="spacer" />
        <IconButton
          icon="search"
          label={showSearch ? 'Close search' : 'Search'}
          size="sm"
          className={showSearch ? 'active' : undefined}
          aria-pressed={showSearch}
          onClick={() => {
            if (showSearch) {
              setSearch('');
              setSearchOpen(false);
            } else setSearchOpen(true);
          }}
        />
      </div>
      <PeriodBar ctl={periodCtl} today={today} onToday={goToday} onCustom={() => setOverlay({ kind: 'custom-range' })} />
      {showSearch && (
        <div className="list-tools">
          <div className="search">
            <Icon name="search" />
            <input
              className="input"
              type="search"
              name="search"
              autoComplete="off"
              enterKeyHint="search"
              placeholder="Search this period"
              value={search}
              autoFocus={searchOpen && search === ''}
              onChange={(e) => setSearch(e.target.value)}
              onKeyDown={(e) => {
                if (e.key === 'Escape') {
                  setSearch('');
                  setSearchOpen(false);
                }
              }}
              aria-label="Search transactions"
            />
          </div>
        </div>
      )}
      <div className="ledger" ref={setScroller}>
        {computed?.error && <Callout tone="danger">{computed.error}</Callout>}
        {tab === 'activity' ? (
          <Ledger
            ref={ledger}
            rows={rows}
            cats={cats}
            peers={peers}
            today={today}
            alertCents={stream.alertCents}
            syncColor={SYNC_COLOR}
            scroller={scroller}
            onOpen={(row) => setOverlay({ kind: 'occurrence', row })}
            empty={emptyList}
          />
        ) : (
          <PlanList
            groups={groups}
            cats={cats}
            peers={peers}
            today={today}
            onOpen={(v) => canEdit && setOverlay({ kind: 'editor', mode: { kind: 'edit', event: v.event } })}
            empty={emptyList}
          />
        )}
      </div>
    </section>
  );

  return (
    <>
      {header}
      <div className="stream-page" style={{ ['--dock-w' as string]: `${Math.min(720, Math.max(320, dockW))}px` } as CSSProperties}>
        <div className="main-col">
          {engine && computed && (
            <StreamChart
              timelineRef={timeline}
              engine={engine}
              computed={computed}
              pageThrough={pageThrough}
              stream={stream}
              seed={seed}
              today={today}
              band={period.from === null ? null : concrete}
              home={concrete}
              cats={cats}
              peers={peers}
              debt={loan !== null}
              loanEnd={loanEnd}
              onPickDay={pickDay}
              onPickOccurrence={openOccurrence}
            />
          )}
        </div>
        {desktop && <DockResizer width={dockW} onChange={setDockW} />}
        {dock}
      </div>

      {canEdit && !desktop && (
        <button type="button" className="fab" onClick={openAdd} aria-label="Add a transaction">
          <Icon name="plus" />
          Add
        </button>
      )}

      {overlay?.kind === 'editor' && (
        <EventEditor
          stream={stream}
          categories={data.categories}
          myStreams={myStreams}
          mode={overlay.mode}
          loanEventId={loan?.id ?? null}
          onClose={() => setOverlay(null)}
        />
      )}
      {overlay?.kind === 'occurrence' && (
        <OccurrenceSheet
          row={overlay.row}
          balance={computed && overlay.row.day <= computed.series.endDay ? computed.series.closes[overlay.row.day - computed.series.startDay] ?? null : null}
          role={role}
          cats={cats}
          peers={peers}
          today={today}
          onEdit={(mode) => setOverlay({ kind: 'editor', mode })}
          onLoanSummary={loan ? () => setOverlay({ kind: 'loan' }) : undefined}
          onClose={() => setOverlay(null)}
        />
      )}
      {overlay?.kind === 'loan' && loan && engine && computed && (
        <LoanOverlay
          loan={loan}
          data={data}
          engine={engine}
          computed={computed}
          offsetName={offsetInfo.linked ? (offsetInfo.visible ? (myStreams.find((s) => s.id === loan.offsetStreamId)?.name ?? 'Offset account') : null) : undefined}
          hasOffset={offsetInfo.offset !== null}
          canEdit={canEdit}
          today={today}
          onEdit={(mode) => setOverlay({ kind: 'editor', mode })}
          onClose={() => setOverlay(null)}
        />
      )}
      {overlay?.kind === 'settings' && (
        <StreamForm stream={stream} role={role} usedColors={otherStreams.map((s) => s.color)} onClose={() => setOverlay(null)} />
      )}
      {overlay?.kind === 'categories' && <CategoriesManager categories={data.categories} role={role} onClose={() => setOverlay(null)} />}
      {overlay?.kind === 'share' && <ShareDialog stream={stream} members={data.members} isOwner={role === 'owner'} onClose={() => setOverlay(null)} />}
      {overlay?.kind === 'custom-range' && (
        <CustomRange
          initial={concrete}
          onClose={() => setOverlay(null)}
          onPick={(from, to) => {
            periodCtl.setCustom(from, to);
            setOverlay(null);
          }}
        />
      )}
    </>
  );
}

/** The lists' period: its kind, and arrows to step it. */
function PeriodBar({ ctl, today, onToday, onCustom }: { ctl: PeriodControl; today: Day; onToday: () => void; onCustom: () => void }) {
  const { period } = ctl;
  const unit = isUnit(period.kind);
  const text = describePeriod(period, today);
  return (
    <div className="period-bar">
      <Menu
        label="Period"
        placement="bottom-start"
        trigger={(p) => (
          <button type="button" className="range-btn" {...p} aria-label={`Period: ${PERIOD_LABEL[period.kind]}`}>
            <Icon name="calendar" size="sm" />
            <span>{PERIOD_LABEL[period.kind]}</span>
            <Icon name="chevronDown" size="sm" />
          </button>
        )}
      >
        {PERIOD_MENU.map((k) => (
          <MenuItem key={k} checked={period.kind === k} onSelect={() => k !== 'custom' && ctl.setKind(k)}>
            {PERIOD_LABEL[k]}
          </MenuItem>
        ))}
        <MenuSeparator />
        <MenuItem icon="calendar" checked={period.kind === 'custom'} onSelect={onCustom}>
          Pick dates…
        </MenuItem>
      </Menu>
      {unit && <IconButton icon="chevronLeft" label="Previous period" size="sm" onClick={() => ctl.step(-1)} />}
      <span className="period-name" title={text.long}>
        {text.short}
      </span>
      {unit && <IconButton icon="chevronRight" label="Next period" size="sm" onClick={() => ctl.step(1)} />}
      <span className="spacer" />
      <Button size="sm" variant="ghost" icon="today" onClick={onToday}>
        Today
      </Button>
    </div>
  );
}

interface StreamChartProps {
  timelineRef: Ref<TimelineHandle>;
  engine: StreamEngine;
  /** The page's series: reused while it reaches as far as the chart needs. */
  computed: ComputedStream;
  pageThrough: Day;
  stream: StreamDTO;
  seed: Day;
  today: Day;
  band: { from: Day; to: Day } | null;
  home: { from: Day; to: Day };
  cats: Map<string, CategoryInfo>;
  peers: Map<string, PeerDTO>;
  /** The stream holds a loan: its balance is what is owed. */
  debt: boolean;
  /** The loan's term end. */
  loanEnd: Day | null;
  onPickDay: (day: Day) => void;
  onPickOccurrence: (row: OccRow) => void;
}

/**
 * The timeline. It keeps its own series, extended as the view zooms out past it, so that only
 * the chart re-renders when it grows.
 */
const StreamChart = memo(function StreamChart(p: StreamChartProps) {
  const [through, setThrough] = useState<Day>(Number.NEGATIVE_INFINITY);
  const chart = useSeries(p.engine, Math.max(through, p.pageThrough), p.computed);
  const onNeedThrough = useCallback((day: Day) => startTransition(() => setThrough((t) => Math.max(t, day))), []);
  const payoffDay = chart?.series.loan?.payoffDay ?? null;
  const lanes = useMemo(
    () => lanesOf(p.engine, p.cats, p.peers, p.seed, p.today, payoffDay ?? p.loanEnd),
    [p.engine, p.cats, p.peers, p.seed, p.today, payoffDay, p.loanEnd],
  );
  const pickLane = useCallback(
    (event: number, day: Day) => {
      if (!chart) return;
      const row = occurrenceNear(chart, event, day);
      if (row) p.onPickOccurrence(row);
    },
    [chart, p.onPickOccurrence],
  );
  if (!chart) return null;
  const { stream, cats, peers, seed } = p;

  const tip = (day: Day) => {
    const d = dayDetail(chart, day, cats, peers, SYNC_COLOR);
    return (
      <>
        <div className="tip-bal num" style={{ color: d.balance !== null && d.balance < 0 ? 'var(--debit)' : undefined }}>
          {d.balance === null ? (day < seed ? 'Before the start' : '—') : formatMoney(d.balance)}
        </div>
        {d.items.slice(0, 6).map((it, i) => (
          <div className="tip-row" key={i}>
            <span className="tip-name">
              <i style={{ background: it.color }} />
              <span className="ellipsis">{it.name}</span>
            </span>
            <span className="num" style={{ color: it.flags & OCC_SYNC ? 'var(--sync)' : it.cents > 0 ? 'var(--credit)' : it.cents < 0 ? 'var(--debit)' : undefined }}>
              {it.flags & OCC_SYNC && it.cents === 0 ? 'No change' : formatMoney(it.cents, { signed: true, trimCents: true })}
            </span>
          </div>
        ))}
        {d.items.length > 6 && <div className="tip-row">+{d.items.length - 6} more</div>}
      </>
    );
  };

  return (
    <Timeline
      ref={p.timelineRef}
      series={chart.series}
      lanes={lanes}
      seedDay={seed}
      today={p.today}
      alertCents={stream.alertCents}
      color={stream.color}
      debt={p.debt}
      payoffDay={payoffDay}
      band={p.band}
      home={p.home}
      onNeedThrough={onNeedThrough}
      onPickDay={p.onPickDay}
      onPickLane={pickLane}
      renderTip={tip}
      label={`Balance of ${stream.name} over time`}
    />
  );
});

/**
 * One band per transaction that counts towards the balance, from its first occurrence to its
 * last (never-ending ones run on). Syncs come first, nearest the line; the rest follow the
 * list order.
 */
function lanesOf(
  engine: StreamEngine,
  cats: Map<string, CategoryInfo>,
  peers: Map<string, PeerDTO>,
  seed: Day,
  today: Day,
  /** The loan's band runs to its payoff (or the end of its term). */
  loanTo: Day | null,
): TimelineLane[] {
  const out: TimelineLane[] = [];
  const loanIndex = engine.input.loan?.eventIndex ?? -1;
  engine.input.events.forEach((ev, i) => {
    if (!ev.active) return;
    const v = engine.views[i]!;
    const sync = ev.kind === 'sync';
    const isLoan = i === loanIndex;
    const once = sync || ev.freq.rule === 'once';
    const from = once ? ev.start : (nextFireOnOrAfter(ev.freq, ev.start, ev.end, ev.start, 3660) ?? ev.start);
    const to = isLoan
      ? Math.max(ev.start, loanTo ?? Number.POSITIVE_INFINITY)
      : once
        ? ev.start
        : ev.end.mode === 'never'
          ? Number.POSITIVE_INFINITY
          : (finalFire(ev.freq, ev.start, ev.end) ?? ev.start);
    if (to < seed) return;
    const cents = ev.sign * ev.amountCents;
    out.push({
      event: i,
      from: Math.max(from, seed),
      to,
      color: sync ? SYNC_COLOR : (cats.get(v.categoryId)?.cat.color ?? '#7F8A9A'),
      name: isLoan ? (v.event.label ? `${v.event.label} · ${loanTitle(v.event, today).replace(/^Loan /, '')}` : loanTitle(v.event, today)) : eventName(v, cats, peers),
      amount: sync ? `= ${formatMoney(ev.amountCents, { trimCents: true })}` : formatMoney(cents, { signed: true, trimCents: true }),
      tone: sync ? 'sync' : cents > 0 ? 'credit' : 'debit',
      order: sync ? ev.rank - 1e9 : ev.rank,
    });
  });
  return out;
}

function DockResizer({ width, onChange }: { width: number; onChange: (w: number) => void }) {
  const [active, setActive] = useState(false);
  const start = useRef<{ x: number; w: number } | null>(null);
  return (
    <div
      className={['dock-resizer', active && 'active'].filter(Boolean).join(' ')}
      role="separator"
      aria-orientation="vertical"
      aria-label="Resize the list"
      tabIndex={0}
      onPointerDown={(e) => {
        start.current = { x: e.clientX, w: width };
        setActive(true);
        e.currentTarget.setPointerCapture(e.pointerId);
      }}
      onPointerMove={(e) => {
        if (!start.current) return;
        onChange(Math.round(Math.min(720, Math.max(320, start.current.w - (e.clientX - start.current.x)))));
      }}
      onPointerUp={() => {
        start.current = null;
        setActive(false);
      }}
      onPointerCancel={() => {
        start.current = null;
        setActive(false);
      }}
      onKeyDown={(e) => {
        if (e.key === 'ArrowLeft') onChange(Math.min(720, width + 24));
        else if (e.key === 'ArrowRight') onChange(Math.max(320, width - 24));
      }}
    />
  );
}

function CustomRange({ initial, onPick, onClose }: { initial: { from: Day; to: Day }; onPick: (from: Day, to: Day) => void; onClose: () => void }) {
  const [from, setFrom] = useState(formatDay(initial.from));
  const [to, setTo] = useState(formatDay(initial.to));
  const valid = /^\d{4}-\d{2}-\d{2}$/.test(from) && /^\d{4}-\d{2}-\d{2}$/.test(to);
  return (
    <Sheet
      open
      onClose={onClose}
      title="Pick dates"
      width={440}
      footer={
        <>
          <Button onClick={onClose}>Cancel</Button>
          <Button variant="primary" disabled={!valid} onClick={() => onPick(parseDay(from), parseDay(to))}>
            Show
          </Button>
        </>
      }
    >
      <div className="grid-2">
        <Field label="From">{({ id }) => <DateInput id={id} value={from} onChange={setFrom} />}</Field>
        <Field label="To">{({ id }) => <DateInput id={id} value={to} onChange={setTo} />}</Field>
      </div>
    </Sheet>
  );
}

/** The loan summary, with the interest an offset account saves worked out when it opens. */
function LoanOverlay({
  loan,
  data,
  engine,
  computed,
  offsetName,
  hasOffset,
  canEdit,
  today,
  onEdit,
  onClose,
}: {
  loan: NonNullable<ReturnType<typeof loanEventOf>>;
  data: NonNullable<ReturnType<typeof useStreamData>['data']>;
  engine: StreamEngine;
  computed: ComputedStream;
  /** undefined: no offset account; null: one that isn't shared with this person. */
  offsetName: string | null | undefined;
  hasOffset: boolean;
  canEdit: boolean;
  today: Day;
  onEdit: (mode: EditorMode) => void;
  onClose: () => void;
}) {
  const index = engine.views.findIndex((v) => v.event.id === loan.id);
  const figures = useMemo(() => (index < 0 ? null : loanFigures(computed.series, loan, index, today)), [computed, loan, index, today]);
  // The same walk without the offset account: what the offset saves.
  const withoutOffset = useMemo(() => {
    if (!hasOffset || index < 0) return null;
    try {
      const { input } = engineInputFor({ streamId: data.stream.id, seedDate: data.stream.seedDate, seedCents: data.stream.seedCents }, data.events, data.categories, null);
      const plain = computeSeries(input, computed.to);
      return loanFigures(plain, loan, index, today)?.totalInterestCents ?? null;
    } catch {
      return null;
    }
  }, [hasOffset, index, data, computed.to, loan, today]);
  if (!figures) {
    return (
      <Sheet open onClose={onClose} title="Loan" width={480}>
        <Callout tone="danger">This loan’s terms can’t be read. Edit the loan to fix them.</Callout>
      </Sheet>
    );
  }
  return (
    <LoanSheet
      loan={loan}
      figures={figures}
      repayments={repaymentsOf(data.events, data.stream.id)}
      offset={offsetName === undefined ? null : { name: offsetName }}
      interestWithoutOffsetCents={withoutOffset}
      canEdit={canEdit}
      today={today}
      onEdit={onEdit}
      onClose={onClose}
    />
  );
}
