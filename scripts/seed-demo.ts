/**
 * Adds a demo stream with decades of made-up history to one account: a realistic amount of
 * data for trying the app, and for checking that the timeline stays fast.
 *
 * Usage: bun run db:seed-demo [--email someone@example.com] [--years 25] [--seed 42]
 *
 * The stream belongs to the given account (default: the development account) and is called
 * "Demo history" ("Demo history 2", … when the name is taken). Nothing else is changed. The
 * whole stream is written in one transaction, through the schema's checks and triggers, so
 * it either appears complete or not at all. Refuses to run in production.
 */
import { parseArgs } from 'node:util';
import { loadConfig } from '../src/server/config.ts';
import { openDb, withActor, type Tx } from '../src/server/db/pg.ts';
import { civilFromDays, type Day, daysFromCivil, formatDay, isoWeekday, todayLocal } from '../src/shared/dates.ts';
import { balanceOn, computeSeries, engineInputFor } from '../src/shared/engine.ts';
import { exceptionId, newId, syncCategoryId } from '../src/shared/ids.ts';
import { LANE_HEX, leastUsedColor } from '../src/shared/palette.ts';
import { type EndRule, fireDays, type FreqRule, type Frequency } from '../src/shared/recurrence.ts';
import type { Direction, EventDTO, EventKind } from '../src/shared/types.ts';

// ── Arguments ────────────────────────────────────────────────────────────────

const { values: args } = parseArgs({
  options: {
    email: { type: 'string' },
    years: { type: 'string', default: '25' },
    seed: { type: 'string', default: '42' },
  },
  strict: true,
});

const years = Number(args.years);
const seed = Number(args.seed);
if (!Number.isInteger(years) || years < 1 || years > 60) fail('--years must be a whole number from 1 to 60');
if (!Number.isInteger(seed)) fail('--seed must be a whole number');

function fail(message: string): never {
  console.error(message);
  process.exit(1);
}

// ── Deterministic randomness ────────────────────────────────────────────────

/** mulberry32: small, fast, and the same sequence for the same seed. */
function rng(s: number): () => number {
  let a = s >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}
const random = rng(seed);
const between = (lo: number, hi: number): number => lo + random() * (hi - lo);
const int = (lo: number, hi: number): number => Math.floor(between(lo, hi + 1));
/** Whole dollars, as cents. */
const dollars = (v: number): number => Math.max(1, Math.round(v)) * 100;

// ── Shape of what is written ────────────────────────────────────────────────

interface CategoryInsert {
  id: string;
  stream_id: string;
  parent_id: string | null;
  name: string;
  color: string;
  position: number;
}

interface EventInsert {
  id: string;
  stream_id: string;
  kind: EventKind;
  category_id: string;
  label: string | null;
  direction: Direction;
  amount_cents: number;
  start_date: string;
  freq_rule: FreqRule;
  freq_interval: number;
  freq_days: number[];
  end_mode: 'never' | 'until';
  end_date: string | null;
  end_count: null;
  enabled: boolean;
  position: number;
}

interface ExceptionInsert {
  id: string;
  event_id: string;
  date: string;
  skip: boolean;
  amount_cents: number | null;
  direction: Direction | null;
}

// ── Build the history ───────────────────────────────────────────────────────

const today = todayLocal();
const firstYear = civilFromDays(today).y - years;
const seedDay = daysFromCivil(firstYear, 7, 1);
const streamId = newId();
const growth = (rate: number, y: number): number => (1 + rate) ** (y - firstYear);

const TREE: readonly (readonly [string, readonly string[]])[] = [
  ['Income', ['Salary', 'Bonus']],
  ['Home', ['Rent', 'Utilities', 'Internet', 'Repairs']],
  ['Food', ['Groceries', 'Dining out', 'Coffee']],
  ['Transport', ['Fuel', 'Car service', 'Registration', 'Car']],
  ['Health', ['Insurance', 'Pharmacy', 'Doctor']],
  ['Lifestyle', ['Movies', 'Hobbies', 'Gifts', 'Travel']],
  ['Bills', ['Phone', 'Streaming']],
];

const categories: CategoryInsert[] = [];
const leaf = new Map<string, string>();
TREE.forEach(([group, leaves], gi) => {
  const groupId = newId();
  const color = LANE_HEX[gi % LANE_HEX.length]!;
  categories.push({ id: groupId, stream_id: streamId, parent_id: null, name: group, color, position: gi });
  leaves.forEach((name, li) => {
    const id = newId();
    leaf.set(name, id);
    categories.push({ id, stream_id: streamId, parent_id: groupId, name, color: LANE_HEX[(gi + li * 5) % LANE_HEX.length]!, position: li });
  });
});
function cat(name: string): string {
  const id = leaf.get(name);
  if (!id) throw new Error(`No category called ${name}`);
  return id;
}

const events: EventInsert[] = [];
const exceptions: ExceptionInsert[] = [];

function addEvent(
  category: string,
  direction: Direction,
  cents: number,
  start: Day,
  freq: Frequency = { rule: 'once', interval: 1, days: [] },
  until: Day | null = null,
  label: string | null = null,
): EventInsert {
  const e: EventInsert = {
    id: newId(),
    stream_id: streamId,
    kind: 'standard',
    category_id: cat(category),
    label,
    direction,
    amount_cents: cents,
    start_date: formatDay(start),
    freq_rule: freq.rule,
    freq_interval: freq.interval,
    freq_days: [...freq.days],
    end_mode: until === null ? 'never' : 'until',
    end_date: until === null ? null : formatDay(until),
    end_count: null,
    enabled: true,
    position: 0,
  };
  events.push(e);
  return e;
}

/**
 * A recurring transaction whose amount changes every `every` years: one transaction per
 * era, each ending the day before the next starts (what "change from this date on" makes).
 * `eraStart(y)` gives the first day of the era starting in year y.
 */
function addEras(
  category: string,
  direction: Direction,
  freq: Frequency,
  every: number,
  eraStart: (y: number) => Day,
  amount: (y: number) => number,
  label: string | null = null,
): EventInsert[] {
  const out: EventInsert[] = [];
  const lastYear = civilFromDays(today).y;
  for (let y = firstYear; y <= lastYear; y += every) {
    const start = Math.max(eraStart(y), seedDay);
    const nextY = y + every;
    const until = nextY <= lastYear ? Math.max(start, eraStart(nextY) - 1) : null;
    out.push(addEvent(category, direction, amount(y), start, freq, until, label));
  }
  return out;
}

function occurrences(e: EventInsert, to: Day): Day[] {
  const start = daysOf(e.start_date);
  const end: EndRule = e.end_date === null ? { mode: 'never' } : { mode: 'until', until: daysOf(e.end_date) };
  return fireDays({ rule: e.freq_rule, interval: e.freq_interval, days: e.freq_days }, start, { from: start, to, end });
}

function daysOf(iso: string): Day {
  const [y, m, d] = iso.split('-').map(Number) as [number, number, number];
  return daysFromCivil(y, m, d);
}

function except(e: EventInsert, day: Day, change: { skip: true } | { cents: number }): void {
  const date = formatDay(day);
  exceptions.push({
    id: exceptionId(e.id, date),
    event_id: e.id,
    date,
    skip: 'skip' in change,
    amount_cents: 'cents' in change ? change.cents : null,
    direction: null,
  });
}

const july1 = (y: number): Day => daysFromCivil(y, 7, 1);
const jan1 = (y: number): Day => daysFromCivil(y, 1, 1);

// Pay: every second Thursday, a rise each July.
let firstPayday = seedDay;
while (isoWeekday(firstPayday) !== 4) firstPayday++;
const payday = (y: number): Day => firstPayday + Math.ceil(Math.max(0, july1(y) - firstPayday) / 14) * 14;
addEras('Salary', 'credit', { rule: 'weekly', interval: 2, days: [4] }, 1, payday, (y) => dollars(1650 * growth(0.035, y)), 'Pay');

// A bonus each September, a different amount every year.
const bonus = addEvent('Bonus', 'credit', dollars(2000), daysFromCivil(firstYear + 1, 9, 15), { rule: 'yearly', interval: 1, days: [] });
for (const d of occurrences(bonus, today)) except(bonus, d, { cents: dollars(between(500, 6000) * growth(0.03, civilFromDays(d).y)) });

addEras('Rent', 'debit', { rule: 'monthly', interval: 1, days: [1] }, 2, july1, (y) => dollars(1100 * growth(0.04, y)));
addEras('Utilities', 'debit', { rule: 'monthly', interval: 3, days: [15] }, 5, (y) => daysFromCivil(y, 8, 15), (y) => dollars(280 * growth(0.03, y)));
addEras('Internet', 'debit', { rule: 'monthly', interval: 1, days: [20] }, 6, jan1, (y) => dollars(60 + (y - firstYear) * 1.5));
addEras('Phone', 'debit', { rule: 'monthly', interval: 1, days: [8] }, 12, jan1, (y) => dollars(45 + (y - firstYear)));
addEras('Insurance', 'debit', { rule: 'monthly', interval: 1, days: [3] }, 3, july1, (y) => dollars(80 * growth(0.05, y)), 'Health cover');
addEras('Registration', 'debit', { rule: 'yearly', interval: 1, days: [] }, 5, (y) => daysFromCivil(y, 8, 10), (y) => dollars(650 * growth(0.03, y)));
addEvent('Insurance', 'debit', dollars(900), daysFromCivil(firstYear + 1, 3, 20), { rule: 'yearly', interval: 1, days: [] }, null, 'Car insurance');
addEvent('Car service', 'debit', dollars(320), daysFromCivil(firstYear, 11, 5), { rule: 'monthly', interval: 6, days: [5] });
addEras('Fuel', 'debit', { rule: 'weekly', interval: 2, days: [7] }, 3, (y) => {
  let d = july1(y);
  while (isoWeekday(d) !== 7) d++;
  return d;
}, (y) => dollars(55 * growth(0.03, y)));

const streamingFrom = Math.max(firstYear, 2012);
if (streamingFrom <= civilFromDays(today).y) {
  addEvent('Streaming', 'debit', 1099, daysFromCivil(streamingFrom, 3, 12), { rule: 'monthly', interval: 1, days: [12] }, null, 'Video');
}

// Groceries every Saturday; about one week in five costs noticeably more or less.
for (const e of addEras('Groceries', 'debit', { rule: 'weekly', interval: 1, days: [6] }, 5, july1, (y) => dollars(120 * growth(0.03, y)))) {
  for (const d of occurrences(e, today)) {
    if (random() < 0.2) except(e, d, { cents: Math.round(e.amount_cents * between(0.65, 1.35)) });
  }
}

// Coffee on weekdays, skipped over two weeks of holidays a year.
for (const e of addEras('Coffee', 'debit', { rule: 'weekly', interval: 1, days: [1, 2, 3, 4, 5] }, 5, july1, (y) => Math.round(380 * growth(0.02, y)))) {
  const days = occurrences(e, today);
  const holiday = new Set<number>();
  for (const d of days) {
    const c = civilFromDays(d);
    if ((c.m === 12 && c.d >= 24) || (c.m === 1 && c.d <= 6)) holiday.add(d);
  }
  for (const d of days) if (holiday.has(d)) except(e, d, { skip: true });
}

// Everything else happens now and then.
const ONE_OFFS: readonly { category: string; perYear: [number, number]; amount: [number, number]; label?: string }[] = [
  { category: 'Dining out', perYear: [40, 60], amount: [25, 160] },
  { category: 'Gifts', perYear: [8, 14], amount: [30, 250] },
  { category: 'Travel', perYear: [1, 3], amount: [600, 4000] },
  { category: 'Repairs', perYear: [2, 6], amount: [80, 900] },
  { category: 'Pharmacy', perYear: [8, 16], amount: [12, 70] },
  { category: 'Doctor', perYear: [4, 10], amount: [40, 120] },
  { category: 'Movies', perYear: [12, 30], amount: [18, 50] },
  { category: 'Hobbies', perYear: [15, 30], amount: [20, 180] },
];
for (let y = firstYear; y <= civilFromDays(today).y; y++) {
  const from = Math.max(jan1(y), seedDay);
  const to = Math.min(daysFromCivil(y, 12, 31), today);
  if (to < from) continue;
  const share = (to - from + 1) / 365;
  for (const o of ONE_OFFS) {
    const n = Math.round(int(o.perYear[0], o.perYear[1]) * share);
    for (let i = 0; i < n; i++) {
      addEvent(o.category, 'debit', dollars(between(o.amount[0], o.amount[1]) * growth(0.03, y)), int(from, to), undefined, null, o.label ?? null);
    }
  }
}
for (const [offset, cost] of [
  [5, 12000],
  [13, 18000],
  [21, 24000],
] as const) {
  const day = daysFromCivil(firstYear + offset, 4, 10);
  if (day <= today) addEvent('Car', 'debit', dollars(cost), day, undefined, null, 'New car');
}

// A few plans for the year ahead.
const nextYear = civilFromDays(today).y + 1;
addEvent('Travel', 'debit', dollars(4500), daysFromCivil(nextYear, 6, 14), undefined, null, 'Japan trip');
addEvent('Hobbies', 'debit', dollars(2400), daysFromCivil(nextYear, 3, 2), undefined, null, 'New laptop');
addEvent('Gifts', 'debit', dollars(900), daysFromCivil(nextYear, 12, 18), undefined, null, 'Christmas');

// ── Balance syncs ───────────────────────────────────────────────────────────
// Each quarter the balance is set to what the bank said: the calculated balance plus a
// little drift that accumulates (a random walk), as forgotten purchases would.

const seedCents = dollars(2500);
const exceptionsByEvent = new Map<string, ExceptionInsert[]>();
for (const x of exceptions) {
  const list = exceptionsByEvent.get(x.event_id);
  if (list) list.push(x);
  else exceptionsByEvent.set(x.event_id, [x]);
}
const asDto = (e: EventInsert): EventDTO => ({
  id: e.id,
  streamId: e.stream_id,
  kind: e.kind,
  categoryId: e.category_id,
  label: e.label,
  direction: e.direction,
  amountCents: e.amount_cents,
  startDate: e.start_date,
  frequency: { rule: e.freq_rule, interval: e.freq_interval, days: e.freq_days },
  end: e.end_date === null ? { mode: 'never' } : { mode: 'until', until: e.end_date },
  enabled: e.enabled,
  toStreamId: null,
  toCategoryId: null,
  position: e.position,
  loan: null,
  offsetStreamId: null,
  createdAt: '',
  updatedAt: '',
  createdBy: null,
  updatedBy: null,
  exceptions: (exceptionsByEvent.get(e.id) ?? []).map((x) => ({
    id: x.id,
    date: x.date,
    skip: x.skip,
    amountCents: x.amount_cents,
    direction: x.direction,
  })),
});
const { input } = engineInputFor({ streamId, seedDate: formatDay(seedDay), seedCents }, events.map(asDto), []);
const series = computeSeries(input, today);
let drift = 0;
let syncCount = 0;
for (let y = firstYear + 1; y <= civilFromDays(today).y; y++) {
  for (const m of [1, 4, 7, 10]) {
    const day = daysFromCivil(y, m, 1);
    if (day > today) continue;
    const calculated = balanceOn(series, day - 1);
    if (calculated === null) continue;
    drift += Math.round(between(-150, 150)) * 100;
    events.push({
      id: newId(),
      stream_id: streamId,
      kind: 'sync',
      category_id: syncCategoryId(streamId),
      label: null,
      direction: 'credit',
      amount_cents: calculated + drift,
      start_date: formatDay(day),
      freq_rule: 'once',
      freq_interval: 1,
      freq_days: [],
      end_mode: 'never',
      end_date: null,
      end_count: null,
      enabled: true,
      position: 0,
    });
    syncCount++;
  }
}

// ── Write ───────────────────────────────────────────────────────────────────

const BATCH = 1000;
async function insertAll<T>(tx: Tx, table: string, columns: readonly string[], rows: readonly T[]): Promise<void> {
  const cols = columns.join(', ');
  for (let i = 0; i < rows.length; i += BATCH) {
    const batch = JSON.stringify(rows.slice(i, i + BATCH));
    await tx.unsafe(`INSERT INTO ${table} (${cols}) SELECT ${cols} FROM jsonb_populate_recordset(NULL::${table}, $1::text::jsonb)`, [batch]);
  }
}

const config = loadConfig();
if (config.env === 'production') fail('Refusing to add demo data to a production database.');
const email = (args.email ?? config.devUserEmail).trim().toLowerCase();
const db = openDb(config.databaseUrl, { max: 1 });
try {
  const [user] = await db<{ id: string }[]>`SELECT id FROM users WHERE email = ${email}`;
  if (!user) fail(`No account for ${email}. Sign in once first (the development sign-in creates it).`);
  const owned = await db<{ name: string; color: string }[]>`SELECT name, color FROM streams WHERE owner_id = ${user.id}`;
  const taken = new Set(owned.map((s) => s.name.toLowerCase()));
  let name = 'Demo history';
  for (let n = 2; taken.has(name.toLowerCase()); n++) name = `Demo history ${n}`;

  const started = performance.now();
  await withActor(db, user.id, async (tx) => {
    await tx`INSERT INTO streams (id, owner_id, name, color, seed_date, seed_cents, alert_cents)
             VALUES (${streamId}, ${user.id}, ${name}, ${leastUsedColor(owned.map((s) => s.color))}, ${formatDay(seedDay)}, ${seedCents}, ${100_000})`;
    await insertAll(tx, 'categories', ['id', 'stream_id', 'parent_id', 'name', 'color', 'position'], categories);
    await insertAll(
      tx,
      'events',
      ['id', 'stream_id', 'kind', 'category_id', 'label', 'direction', 'amount_cents', 'start_date', 'freq_rule', 'freq_interval', 'freq_days', 'end_mode', 'end_date', 'end_count', 'enabled', 'position'],
      events,
    );
    await insertAll(tx, 'event_exceptions', ['id', 'event_id', 'date', 'skip', 'amount_cents', 'direction'], exceptions);
    return null;
  });
  const recurring = events.filter((e) => e.freq_rule !== 'once').length;
  console.log(
    `Added “${name}” for ${email}: ${formatDay(seedDay)} onwards, ${events.length.toLocaleString('en-AU')} transactions ` +
      `(${recurring} recurring, ${syncCount} balance syncs), ${exceptions.length.toLocaleString('en-AU')} occurrence changes, ` +
      `${categories.length} categories, in ${Math.round(performance.now() - started)} ms.`,
  );
} catch (e) {
  console.error('Could not add the demo stream:', e instanceof Error ? e.message : e);
  process.exitCode = 1;
} finally {
  await db.close();
}
