import { describe, expect, test } from 'bun:test';
import { formatDay, parseDay } from '../../src/shared/dates.ts';
import {
  countFiresThrough,
  describeFrequency,
  type EndRule,
  finalFire,
  fireDays,
  firesOn,
  type Frequency,
  normalizeFrequency,
} from '../../src/shared/recurrence.ts';

const NEVER: EndRule = { mode: 'never' };

function freq(rule: Frequency['rule'], interval = 1, days: number[] = []): Frequency {
  const r = normalizeFrequency(rule, interval, days);
  if (!r.ok) throw new Error(r.error);
  return r.value;
}

function fires(f: Frequency, start: string, from: string, to: string, end: EndRule = NEVER): string[] {
  return fireDays(f, parseDay(start), { from: parseDay(from), to: parseDay(to), end }).map(formatDay);
}

describe('frequency validation', () => {
  test('canonicalises and rejects bad input', () => {
    expect(freq('weekly', 1, [3, 1, 3]).days).toEqual([1, 3]);
    expect(normalizeFrequency('daily', 1, [1]).ok).toBe(false);
    expect(normalizeFrequency('weekly', 1, [8]).ok).toBe(false);
    expect(normalizeFrequency('monthly', 1, [32]).ok).toBe(false);
    expect(normalizeFrequency('monthly', 0, []).ok).toBe(false);
    expect(normalizeFrequency('once', 2, []).ok).toBe(false);
  });
});

describe('fire dates', () => {
  test('once ignores the window outside its day', () => {
    expect(fires(freq('once'), '2026-03-05', '2026-01-01', '2026-12-31')).toEqual(['2026-03-05']);
    expect(fires(freq('once'), '2026-03-05', '2026-03-06', '2026-12-31')).toEqual([]);
  });

  test('every N days, jumping into a later window', () => {
    expect(fires(freq('daily', 3), '2026-01-01', '2026-01-05', '2026-01-12')).toEqual([
      '2026-01-07', '2026-01-10',
    ]);
  });

  test('weekly without days keeps the start weekday', () => {
    expect(fires(freq('weekly', 2), '2026-01-01', '2026-01-01', '2026-02-01')).toEqual([
      '2026-01-01', '2026-01-15', '2026-01-29',
    ]);
  });

  test('weekly days are counted from the start week, never before the start', () => {
    // Start Wed 7 Jan 2026; every 2 weeks on Mon and Thu.
    expect(fires(freq('weekly', 2, [1, 4]), '2026-01-07', '2026-01-01', '2026-02-05')).toEqual([
      '2026-01-08', '2026-01-19', '2026-01-22', '2026-02-02', '2026-02-05',
    ]);
  });

  test('monthly rolls short months from the start day', () => {
    expect(fires(freq('monthly'), '2024-01-31', '2024-01-01', '2024-05-31')).toEqual([
      '2024-01-31', '2024-02-29', '2024-03-31', '2024-04-30', '2024-05-31',
    ]);
  });

  test('monthly days roll to the month end and collapse duplicates', () => {
    expect(fires(freq('monthly', 1, [15, 30, 31]), '2025-02-01', '2025-02-01', '2025-03-31')).toEqual([
      '2025-02-15', '2025-02-28', '2025-03-15', '2025-03-30', '2025-03-31',
    ]);
  });

  test('every N months with days skips dead months', () => {
    expect(fires(freq('monthly', 3, [1]), '2025-01-10', '2025-01-01', '2025-12-31')).toEqual([
      '2025-04-01', '2025-07-01', '2025-10-01',
    ]);
  });

  test('yearly from 29 Feb lands on 28 Feb in common years', () => {
    expect(fires(freq('yearly'), '2024-02-29', '2024-01-01', '2028-12-31')).toEqual([
      '2024-02-29', '2025-02-28', '2026-02-28', '2027-02-28', '2028-02-29',
    ]);
  });

  test('until is inclusive; count counts from the start, before the window', () => {
    expect(fires(freq('weekly'), '2026-01-01', '2026-01-01', '2026-12-31', { mode: 'until', until: parseDay('2026-01-15') })).toEqual([
      '2026-01-01', '2026-01-08', '2026-01-15',
    ]);
    expect(fires(freq('weekly'), '2026-01-01', '2026-01-10', '2026-12-31', { mode: 'count', count: 3 })).toEqual([
      '2026-01-15',
    ]);
  });

  test('window jumping gives the same answer as walking from the start', () => {
    const cases: [Frequency, string][] = [
      [freq('daily', 7), '2001-03-04'],
      [freq('weekly', 3, [2, 6]), '2001-03-04'],
      [freq('monthly', 5, [1, 29, 31]), '2001-01-31'],
      [freq('yearly', 2), '2000-02-29'],
      [freq('weekly', 1), '2001-03-04'],
    ];
    for (const [f, start] of cases) {
      const all = fires(f, start, start, '2040-12-31');
      const tail = fires(f, start, '2030-06-15', '2040-12-31');
      expect(tail).toEqual(all.filter((d) => d >= '2030-06-15'));
    }
  });

  test('helpers', () => {
    const f = freq('monthly');
    const start = parseDay('2026-01-31');
    expect(firesOn(f, start, NEVER, parseDay('2026-02-28'))).toBe(true);
    expect(firesOn(f, start, NEVER, parseDay('2026-02-27'))).toBe(false);
    expect(countFiresThrough(f, start, NEVER, parseDay('2026-12-31'))).toBe(12);
    expect(formatDay(finalFire(f, start, { mode: 'count', count: 3 })!)).toBe('2026-03-31');
    expect(finalFire(f, start, NEVER)).toBeNull();
  });
});

describe('phrases', () => {
  test('describe', () => {
    const start = parseDay('2026-10-08');
    expect(describeFrequency(freq('once'), start)).toBe('Once on 8 Oct 2026');
    expect(describeFrequency(freq('weekly', 2), start)).toBe('Every fortnight on Thu');
    expect(describeFrequency(freq('monthly'), parseDay('2026-01-31'))).toBe('Every month on the 31st (or the last day)');
    expect(describeFrequency(freq('daily', 3), start)).toBe('Every 3 days');
    expect(describeFrequency(freq('weekly', 1, [1, 3]), start)).toBe('Every week on Mon, Wed');
    expect(describeFrequency(freq('weekly', 1, [1, 2, 3, 4, 5]), start)).toBe('Every weekday');
    expect(describeFrequency(freq('weekly', 2, [5, 4, 3, 2, 1]), start)).toBe('Every fortnight on weekdays');
    expect(describeFrequency(freq('weekly', 1, [1, 2, 3, 4, 5, 6, 7]), start)).toBe('Every day');
    expect(describeFrequency(freq('weekly', 1, [6, 7]), start)).toBe('Every week on Sat, Sun');
    expect(describeFrequency(freq('monthly', 1, [1, 15]), start)).toBe('Every month on the 1st and 15th');
    expect(describeFrequency(freq('monthly', 3, [31]), start)).toBe('Every 3 months on the 31st (or the last day)');
    expect(describeFrequency(freq('yearly'), start)).toBe('Every year on 8 Oct');
  });
});
