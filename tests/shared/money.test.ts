import { describe, expect, test } from 'bun:test';
import { formatMoney, formatMoneyAxis, MINUS, parseMoney } from '../../src/shared/money.ts';

describe('formatMoney', () => {
  test('groups, signs and trims', () => {
    expect(formatMoney(123456)).toBe('$1,234.56');
    expect(formatMoney(-500)).toBe(`${MINUS}$5.00`);
    expect(formatMoney(500, { signed: true })).toBe('+$5.00');
    expect(formatMoney(120000, { trimCents: true })).toBe('$1,200');
    expect(formatMoney(120050, { trimCents: true })).toBe('$1,200.50');
  });
});

describe('formatMoneyAxis', () => {
  const labels = (from: number, step: number, n: number) => {
    const values = Array.from({ length: n }, (_, i) => from + i * step);
    const max = Math.max(...values.map(Math.abs));
    return values.map((v) => formatMoneyAxis(v, step, max));
  };

  test('compact when the step allows it', () => {
    expect(labels(1_000_000, 200_000, 4)).toEqual(['$10k', '$12k', '$14k', '$16k']);
    expect(labels(1_200_000, 50_000, 3)).toEqual(['$12k', '$12.5k', '$13k']);
    expect(labels(1_200_000, 25_000, 3)).toEqual(['$12k', '$12.25k', '$12.5k']);
    expect(labels(250_000_000, 25_000_000, 3)).toEqual(['$2.5M', '$2.75M', '$3M']);
    expect(labels(-100_000, 100_000, 3)).toEqual([`${MINUS}$1k`, '$0', '$1k']);
  });

  test('in full when compact would need more than two decimals', () => {
    expect(labels(272_400_000, 50_000, 3)).toEqual(['$2,724,000', '$2,724,500', '$2,725,000']);
    expect(labels(1_234_000, 500, 2)).toEqual(['$12,340', '$12,345']);
  });

  test('small amounts', () => {
    expect(labels(0, 5_000, 3)).toEqual(['$0', '$50', '$100']);
    expect(labels(100, 50, 3)).toEqual(['$1.00', '$1.50', '$2.00']);
  });

  test('neighbouring labels always differ', () => {
    const cases: [number, number][] = [
      [11_100_000, 100],
      [11_100_000, 2_500],
      [272_000_000, 200],
      [99_900_000, 25_000],
      [-500_000, 250],
    ];
    for (const [from, step] of cases) {
      const l = labels(from, step, 8);
      for (let i = 1; i < l.length; i++) expect(l[i]).not.toBe(l[i - 1]);
    }
  });
});

describe('parseMoney', () => {
  test('reads common input', () => {
    expect(parseMoney('1,234.5')).toEqual({ ok: true, cents: 123450 });
    expect(parseMoney('12')).toEqual({ ok: true, cents: 1200 });
  });
});
