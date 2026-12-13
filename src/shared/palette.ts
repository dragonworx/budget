/**
 * Colours that carry meaning across the app.
 */

/** Budgie brand palette (from the brand SVGs). */
export const BRAND = {
  navy: '#0A2C5E',
  green: '#55B74F',
  sky: '#7EC9FE',
  yellow: '#FFDA2C',
  gold: '#EFAE1A',
} as const;

/**
 * Category / stream palette: 12 hues that read on both the dark and the light
 * theme (white text on a solid fill passes AA large-text contrast on each).
 */
export const LANE_COLORS = [
  { name: 'Blue', hex: '#3D6FD8' },
  { name: 'Purple', hex: '#9250C8' },
  { name: 'Amber', hex: '#B36A12' },
  { name: 'Sea', hex: '#2B8AA8' },
  { name: 'Magenta', hex: '#B8488E' },
  { name: 'Olive', hex: '#5B7A2A' },
  { name: 'Indigo', hex: '#6A62D6' },
  { name: 'Copper', hex: '#A0602C' },
  { name: 'Pine', hex: '#3C8A6E' },
  { name: 'Plum', hex: '#8E5A9E' },
  { name: 'Steel', hex: '#4A78A8' },
  { name: 'Ochre', hex: '#9C7A1E' },
] as const;

export const LANE_HEX: readonly string[] = LANE_COLORS.map((c) => c.hex);

/** Neutral teal for balance syncs (neither income nor spend). */
export const SYNC_COLOR = '#5AA9A3';

export function isHexColor(s: string): boolean {
  return /^#[0-9A-F]{6}$/.test(s);
}

/** Normalises "#abc123" / "abc123" to "#ABC123", or null. */
export function normalizeHex(raw: string): string | null {
  const m = /^#?([0-9a-fA-F]{6})$/.exec(raw.trim());
  return m ? `#${m[1]!.toUpperCase()}` : null;
}

/** The palette colour used least among `used` (ties: palette order). */
export function leastUsedColor(used: readonly string[]): string {
  const counts = new Map<string, number>(LANE_HEX.map((h) => [h, 0]));
  for (const u of used) if (counts.has(u)) counts.set(u, counts.get(u)! + 1);
  let best = LANE_HEX[0]!;
  let bestN = Number.POSITIVE_INFINITY;
  for (const h of LANE_HEX) {
    const n = counts.get(h)!;
    if (n < bestN) {
      best = h;
      bestN = n;
    }
  }
  return best;
}

/** Relative luminance (WCAG) of "#RRGGBB". */
export function luminance(hex: string): number {
  const v = [1, 3, 5].map((i) => {
    const c = parseInt(hex.slice(i, i + 2), 16) / 255;
    return c <= 0.03928 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4;
  });
  return 0.2126 * v[0]! + 0.7152 * v[1]! + 0.0722 * v[2]!;
}
