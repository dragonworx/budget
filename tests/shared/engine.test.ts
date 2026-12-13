import { describe, expect, test } from 'bun:test';
import { parseDay } from '../../src/shared/dates.ts';
import {
  balanceOn,
  computeSeries,
  engineInputFor,
  flowBetween,
  insights,
  OCC_OVERRIDDEN,
  OCC_SKIPPED,
  OCC_SUPERSEDED,
  OCC_SYNC,
} from '../../src/shared/engine.ts';
import type { EventDTO } from '../../src/shared/types.ts';

let seq = 0;
function ev(p: Partial<EventDTO> & Pick<EventDTO, 'startDate'>): EventDTO {
  seq++;
  return {
    id: p.id ?? `e${seq}`,
    streamId: p.streamId ?? 'S',
    kind: p.kind ?? 'standard',
    categoryId: p.categoryId ?? 'c1',
    label: null,
    direction: p.direction ?? 'debit',
    amountCents: p.amountCents ?? 1000,
    startDate: p.startDate,
    frequency: p.frequency ?? { rule: 'once', interval: 1, days: [] },
    end: p.end ?? { mode: 'never' },
    enabled: p.enabled ?? true,
    toStreamId: p.toStreamId ?? null,
    toCategoryId: p.toCategoryId ?? null,
    position: p.position ?? seq,
    loan: p.loan ?? null,
    offsetStreamId: p.offsetStreamId ?? null,
    createdAt: p.createdAt ?? `2026-01-01T00:00:${String(seq % 60).padStart(2, '0')}Z`,
    updatedAt: '2026-01-01T00:00:00Z',
    createdBy: null,
    updatedBy: null,
    exceptions: p.exceptions ?? [],
  };
}

function series(events: EventDTO[], to: string, seed = { date: '2026-01-01', cents: 100_00 }, cats = [{ id: 'c1', hidden: false }]) {
  const { input } = engineInputFor({ streamId: 'S', seedDate: seed.date, seedCents: seed.cents }, events, cats);
  return computeSeries(input, parseDay(to));
}

describe('balance walk', () => {
  test('seed, credits and debits; nothing before the seed', () => {
    const s = series(
      [
        ev({ startDate: '2025-12-31', direction: 'credit', amountCents: 999_00 }),
        ev({ startDate: '2026-01-02', direction: 'credit', amountCents: 50_00 }),
        ev({ startDate: '2026-01-03', amountCents: 20_00 }),
      ],
      '2026-01-04',
    );
    expect(balanceOn(s, parseDay('2025-12-31'))).toBeNull();
    expect(balanceOn(s, parseDay('2026-01-01'))).toBe(100_00);
    expect(balanceOn(s, parseDay('2026-01-02'))).toBe(150_00);
    expect(balanceOn(s, parseDay('2026-01-04'))).toBe(130_00);
    expect(flowBetween(s, parseDay('2026-01-01'), parseDay('2026-01-04'))).toEqual({ inCents: 50_00, outCents: 20_00 });
  });

  test('recurring with skip and override', () => {
    const s = series(
      [
        ev({
          startDate: '2026-01-01',
          amountCents: 10_00,
          frequency: { rule: 'daily', interval: 1, days: [] },
          exceptions: [
            { id: 'x1', date: '2026-01-02', skip: true, amountCents: null, direction: null },
            { id: 'x2', date: '2026-01-03', skip: false, amountCents: 5_00, direction: 'credit' },
          ],
        }),
      ],
      '2026-01-04',
    );
    // 100 − 10 (1st) − 0 (skip) + 5 (override credit) − 10 = 85
    expect(balanceOn(s, parseDay('2026-01-04'))).toBe(85_00);
    const flags = Array.from(s.occ.flags);
    expect(flags[1]! & OCC_SKIPPED).toBeTruthy();
    expect(flags[2]! & OCC_OVERRIDDEN).toBeTruthy();
  });

  test('a sync pins the start of its day; the day still moves after it', () => {
    const s = series(
      [
        ev({ startDate: '2026-01-02', amountCents: 30_00 }),
        ev({ kind: 'sync', direction: 'credit', startDate: '2026-01-02', amountCents: 500_00 }),
        ev({ startDate: '2026-01-03', amountCents: 1_00 }),
      ],
      '2026-01-03',
    );
    expect(balanceOn(s, parseDay('2026-01-01'))).toBe(100_00);
    expect(balanceOn(s, parseDay('2026-01-02'))).toBe(470_00);
    expect(balanceOn(s, parseDay('2026-01-03'))).toBe(469_00);
    expect(s.syncs).toHaveLength(1);
    expect(s.syncs[0]).toMatchObject({ target: 500_00, calculated: 100_00, drift: 400_00, superseded: false });
    // The sync leads its day.
    const first = s.dayIndex[1]!;
    expect(s.occ.flags[first]! & OCC_SYNC).toBeTruthy();
  });

  test('negative syncs and same-day multiple syncs (last ranked wins)', () => {
    const s = series(
      [
        ev({ kind: 'sync', direction: 'credit', startDate: '2026-01-02', amountCents: -50_00, position: 1 }),
        ev({ kind: 'sync', direction: 'credit', startDate: '2026-01-02', amountCents: 70_00, position: 2 }),
      ],
      '2026-01-02',
    );
    expect(balanceOn(s, parseDay('2026-01-02'))).toBe(70_00);
    expect(s.syncs.map((x) => x.superseded)).toEqual([true, false]);
    expect(s.occ.flags[0]! & OCC_SUPERSEDED).toBeTruthy();
  });

  test('a sync on the seed day replaces the seed', () => {
    const s = series([ev({ kind: 'sync', direction: 'credit', startDate: '2026-01-01', amountCents: 7_00 })], '2026-01-01');
    expect(balanceOn(s, parseDay('2026-01-01'))).toBe(7_00);
  });

  test('disabled events and hidden categories contribute nothing', () => {
    const s = series(
      [
        ev({ startDate: '2026-01-02', amountCents: 10_00, enabled: false }),
        ev({ startDate: '2026-01-02', amountCents: 10_00, categoryId: 'hid' }),
      ],
      '2026-01-02',
      undefined,
      [
        { id: 'c1', hidden: false },
        { id: 'hid', hidden: true },
      ],
    );
    expect(balanceOn(s, parseDay('2026-01-02'))).toBe(100_00);
    expect(s.occ.count).toBe(0);
  });

  test('transfers debit the source and credit the destination', () => {
    const t = ev({
      kind: 'transfer',
      streamId: 'S',
      toStreamId: 'T',
      categoryId: 'c1',
      toCategoryId: 'tc',
      startDate: '2026-01-02',
      amountCents: 25_00,
      exceptions: [{ id: 'x3', date: '2026-01-02', skip: false, amountCents: 40_00, direction: null }],
    });
    const src = series([t], '2026-01-02');
    expect(balanceOn(src, parseDay('2026-01-02'))).toBe(60_00);
    const { input } = engineInputFor({ streamId: 'T', seedDate: '2026-01-01', seedCents: 0 }, [t], [{ id: 'tc', hidden: false }]);
    const dst = computeSeries(input, parseDay('2026-01-02'));
    expect(balanceOn(dst, parseDay('2026-01-02'))).toBe(40_00);
  });

  test('count-based ends count firings before the seed', () => {
    const s = series(
      [ev({ startDate: '2025-12-30', amountCents: 1_00, frequency: { rule: 'daily', interval: 1, days: [] }, end: { mode: 'count', count: 4 } })],
      '2026-01-10',
    );
    // Fires 30, 31 Dec (before seed, not counted in balance), 1 and 2 Jan.
    expect(balanceOn(s, parseDay('2026-01-10'))).toBe(98_00);
  });

  test('insights find the lowest point and runway', () => {
    const s = series(
      [
        ev({ startDate: '2026-01-03', amountCents: 150_00 }),
        ev({ startDate: '2026-01-05', direction: 'credit', amountCents: 100_00 }),
      ],
      '2026-01-10',
    );
    const i = insights(s, parseDay('2026-01-01'), parseDay('2026-01-10'), 10_00);
    expect(i.lowest).toEqual({ day: parseDay('2026-01-03'), cents: -50_00 });
    expect(i.alertDay).toBe(parseDay('2026-01-03'));
    expect(i.zeroDay).toBe(parseDay('2026-01-03'));
  });

  test('large series stay fast', () => {
    const events: EventDTO[] = [];
    for (let i = 0; i < 200; i++) {
      events.push(
        ev({
          startDate: '1995-01-01',
          amountCents: 1_00 + i,
          direction: i % 3 === 0 ? 'credit' : 'debit',
          frequency: i % 2 === 0 ? { rule: 'daily', interval: 1, days: [] } : { rule: 'weekly', interval: 1, days: [1, 3, 5] },
        }),
      );
    }
    const t0 = performance.now();
    const s = series(events, '2060-12-31', { date: '1995-01-01', cents: 0 });
    const ms = performance.now() - t0;
    expect(s.occ.count).toBeGreaterThan(1_500_000);
    expect(s.overflow).toBe(false);
    expect(ms).toBeLessThan(2500);
  });
});
