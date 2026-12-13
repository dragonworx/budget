import { describe, expect, test } from 'bun:test';
import {
  addMonthsRolled,
  civilFromDays,
  daysFromCivil,
  financialQuarterOf,
  financialYearOf,
  formatDay,
  isIsoDate,
  isoWeekday,
  mondayOf,
  ordinal,
  parseDay,
} from '../../src/shared/dates.ts';

describe('day numbers', () => {
  test('epoch and known dates', () => {
    expect(daysFromCivil(1970, 1, 1)).toBe(0);
    expect(daysFromCivil(2000, 3, 1)).toBe(11017);
    expect(formatDay(parseDay('2026-12-13'))).toBe('2026-12-13');
  });

  test('round-trips every day across four centuries', () => {
    for (let z = daysFromCivil(1900, 1, 1); z <= daysFromCivil(2200, 1, 1); z += 1) {
      const { y, m, d } = civilFromDays(z);
      expect(daysFromCivil(y, m, d)).toBe(z);
    }
  });

  test('validates ISO dates strictly', () => {
    expect(isIsoDate('2024-02-29')).toBe(true);
    expect(isIsoDate('2023-02-29')).toBe(false);
    expect(isIsoDate('2023-13-01')).toBe(false);
    expect(isIsoDate('2023-1-01')).toBe(false);
    expect(isIsoDate('1899-12-31')).toBe(false);
    expect(isIsoDate(20230101)).toBe(false);
    expect(() => parseDay('nope')).toThrow(RangeError);
  });

  test('ISO weekdays', () => {
    expect(isoWeekday(parseDay('1970-01-01'))).toBe(4); // Thursday
    expect(isoWeekday(parseDay('2026-12-13'))).toBe(7); // Sunday
    expect(formatDay(mondayOf(parseDay('2026-12-13')))).toBe('2026-12-07');
    expect(formatDay(mondayOf(parseDay('1969-12-31')))).toBe('1969-12-29');
  });

  test('month rolling measured from the original day', () => {
    const jan31 = parseDay('2024-01-31');
    expect(formatDay(addMonthsRolled(jan31, 1))).toBe('2024-02-29');
    expect(formatDay(addMonthsRolled(jan31, 2))).toBe('2024-03-31');
    expect(formatDay(addMonthsRolled(jan31, 13))).toBe('2025-02-28');
    expect(formatDay(addMonthsRolled(parseDay('2024-02-29'), 12))).toBe('2025-02-28');
    expect(formatDay(addMonthsRolled(jan31, -2))).toBe('2023-11-30');
  });

  test('Australian financial year and quarters', () => {
    expect(financialYearOf(parseDay('2025-06-30'))).toBe(2025);
    expect(financialYearOf(parseDay('2025-07-01'))).toBe(2026);
    expect(financialQuarterOf(parseDay('2025-07-01'))).toBe(1);
    expect(financialQuarterOf(parseDay('2025-10-01'))).toBe(2);
    expect(financialQuarterOf(parseDay('2026-01-15'))).toBe(3);
    expect(financialQuarterOf(parseDay('2026-06-30'))).toBe(4);
  });

  test('ordinals', () => {
    expect([1, 2, 3, 4, 11, 12, 13, 21, 22, 23, 31].map(ordinal)).toEqual([
      '1st', '2nd', '3rd', '4th', '11th', '12th', '13th', '21st', '22nd', '23rd', '31st',
    ]);
  });
});
