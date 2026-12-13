/**
 * The balance timeline: a canvas step chart of the daily closing balance,
 * with each transaction as a band hanging under the line (syncs first, then
 * the rest in list order) and financial-year and quarter rows under the plot.
 *
 * The view is two ranges, days across and money up the side. Only Fit sets
 * the money range from the data: panning, zooming and new data keep it, so
 * the chart never jumps while you move around it.
 *
 * Interaction: drag (or swipe) in any direction to pan; wheel or two-finger
 * scroll pans too (sideways scrolls time). Ctrl / pinch zooms time, Alt or
 * ⌘ with the wheel zooms money; a two-finger pinch zooms along the axis the
 * fingers are spread on. Double-click zooms in. Tap a band to open that
 * transaction, or anywhere else for the day's balance and transactions.
 *
 * Performance: drawing touches only the visible days. When a pixel column
 * covers several days, the line goes through each column's open, min, max
 * and close, and the bands follow the column's lowest point, so a frame of a
 * decades-long series costs a few milliseconds at any zoom.
 */
import { type ReactNode, useCallback, useEffect, useImperativeHandle, useLayoutEffect, useMemo, useRef, useState } from 'react';
import {
  civilFromDays,
  type Day,
  daysFromCivil,
  financialQuarterOf,
  financialYearOf,
  financialYearStart,
  formatDayLabel,
  isoWeekday,
  MAX_DAY,
  MIN_DAY,
  monthShort,
} from '../../shared/dates.ts';
import { type BalanceSeries, MAX_SERIES_DAYS } from '../../shared/engine.ts';
import { formatMoney, formatMoneyAxis } from '../../shared/money.ts';
import { luminance } from '../../shared/palette.ts';
import { Icon } from '../ui/Icon.tsx';
import { fyLabel } from './range.ts';

export interface TimelineHandle {
  /** Shows [from, to] across the width, with the balance over it filling the height. */
  fit(from: Day, to: Day): void;
  /** Centres `day`, keeping the zoom and the money range. */
  goTo(day: Day): void;
  /** Pans (time only) to bring [from, to] into view, when none of it is. */
  reveal(from: Day, to: Day): void;
}

/** One transaction's band: active from its first to its last occurrence. */
export interface TimelineLane {
  /** The engine's event index (occurrences carry it). */
  event: number;
  from: Day;
  /** Inclusive; Infinity when it never ends. */
  to: number;
  color: string;
  name: string;
  /** Short amount drawn on the band ("−$2,000"). */
  amount: string;
  tone: 'credit' | 'debit' | 'sync' | 'neutral';
  /** Stacking order under the line: lower first. */
  order: number;
}

export interface TimelineProps {
  series: BalanceSeries;
  lanes: readonly TimelineLane[];
  seedDay: Day;
  today: Day;
  alertCents: number;
  color: string;
  /** A loan stream: owing (a negative balance) is normal, so it isn't drawn as a warning. */
  debt?: boolean;
  /** Loans: the day the balance reaches zero. */
  payoffDay?: Day | null;
  /** The selected period (shaded). */
  band: { from: Day; to: Day } | null;
  /** What Fit shows. */
  home: { from: Day; to: Day };
  /** Asks for the series to be computed through `day`. */
  onNeedThrough: (day: Day) => void;
  /** A day was clicked / tapped (not on a band). */
  onPickDay?: (day: Day) => void;
  /** A transaction's band was clicked / tapped on `day`. */
  onPickLane?: (event: number, day: Day) => void;
  /** Tooltip body for a day. */
  renderTip: (day: Day) => ReactNode;
  label: string;
  ref?: React.Ref<TimelineHandle>;
}

interface View {
  d0: number;
  d1: number;
  /** Money at the bottom and the top of the plot (cents). */
  y0: number;
  y1: number;
}

interface Palette {
  text: string;
  faint: string;
  border: string;
  surface: string;
  accent: string;
  warning: string;
  debit: string;
  credit: string;
  sync: string;
  bg: string;
  fyA: string;
  fyB: string;
  q: [string, string, string, string];
  bandBg: string;
  bandText: string;
  bandLabel: string;
  fyLine: string;
}

/** A stretch of the plot where the line is level and the same bands hang under it. */
interface Plateau {
  x0: number;
  x1: number;
  /** Top of the first band. */
  top: number;
  /** Lane indexes, nearest the line first. */
  active: readonly number[];
}

const MIN_SPAN = 7;
const MAX_SPAN = 365 * 150;
const MIN_Y_SPAN = 100; // $1
const MAX_Y_SPAN = 1e15;
const LANE_GAP = 3;
const FONT = '500 11px "Inter Variable", Inter, system-ui, sans-serif';
const FONT_BOLD = '650 11px "Inter Variable", Inter, system-ui, sans-serif';

/** Days across for showing [from, to]: a little room either side, a week at least, centred. */
function daysFor(from: Day, to: Day): { d0: number; d1: number } {
  const len = to + 1 - from;
  const span = Math.max(MIN_SPAN, len * 1.08);
  const mid = (from + to + 1) / 2;
  return { d0: mid - span / 2, d1: mid + span / 2 };
}

function initialView(home: { from: Day; to: Day }): View {
  return { ...daysFor(home.from, home.to), y0: 0, y1: 0 };
}

function readPalette(): Palette {
  const cs = getComputedStyle(document.documentElement);
  const v = (n: string, f = '#888888') => cs.getPropertyValue(n).trim() || f;
  return {
    text: v('--text'),
    faint: v('--text-faint'),
    border: v('--border'),
    surface: v('--surface'),
    accent: v('--accent'),
    warning: v('--warning'),
    debit: v('--debit'),
    credit: v('--credit'),
    sync: v('--sync'),
    bg: v('--bg'),
    fyA: v('--fy-a'),
    fyB: v('--fy-b'),
    q: [v('--q1'), v('--q2'), v('--q3'), v('--q4')],
    bandBg: v('--band-bg'),
    bandText: v('--band-text'),
    bandLabel: v('--band-label'),
    fyLine: v('--fy-line'),
  };
}

function alpha(color: string, a: number): string {
  const m = /^#?([0-9a-f]{6})$/i.exec(color.trim());
  if (!m) return color;
  const n = parseInt(m[1]!, 16);
  return `rgba(${(n >> 16) & 255}, ${(n >> 8) & 255}, ${n & 255}, ${a})`;
}

/** A "nice" step (1, 2, 2.5, 5 × 10^k) near `raw`. */
function niceStep(raw: number): number {
  const p = 10 ** Math.floor(Math.log10(raw));
  const f = raw / p;
  return (f <= 1 ? 1 : f <= 2 ? 2 : f <= 2.5 ? 2.5 : f <= 5 ? 5 : 10) * p;
}

type TickUnit = 'day' | 'week' | 'month' | 'quarter' | 'year' | 'year2' | 'year5' | 'year10' | 'year25';
const UNIT_DAYS: Record<TickUnit, number> = {
  day: 1,
  week: 7,
  month: 30.44,
  quarter: 91.3,
  year: 365.25,
  year2: 730.5,
  year5: 1826,
  year10: 3652,
  year25: 9131,
};

function ticks(d0: number, d1: number, ppd: number): { unit: TickUnit; days: Day[] } {
  const minPx = 70;
  const unit = (Object.keys(UNIT_DAYS) as TickUnit[]).find((u) => UNIT_DAYS[u] * ppd >= minPx) ?? 'year25';
  const days: Day[] = [];
  const a = Math.floor(d0);
  const b = Math.ceil(d1);
  if (unit === 'day') for (let d = a; d <= b; d++) days.push(d);
  else if (unit === 'week') {
    // Mondays (1970-01-05 was a Monday).
    for (let d = a + ((((4 - a) % 7) + 7) % 7); d <= b; d += 7) days.push(d);
  } else {
    const step = unit === 'month' ? 1 : unit === 'quarter' ? 3 : unit === 'year' ? 12 : unit === 'year2' ? 24 : unit === 'year5' ? 60 : unit === 'year10' ? 120 : 300;
    const s = civilFromDays(a);
    let mi = s.y * 12 + (s.m - 1);
    mi = Math.floor(mi / step) * step;
    for (;;) {
      const day = daysFromCivil(Math.floor(mi / 12), (mi % 12) + 1, 1);
      if (day > b) break;
      if (day >= a) days.push(day);
      mi += step;
    }
  }
  return { unit, days };
}

/**
 * A tick's label. The first one drawn also carries the month (and the year, when it isn't
 * this year), so a zoomed-in view always says where it is.
 */
function tickLabel(day: Day, unit: TickUnit, first: boolean, thisYear: number): string {
  const { y, m, d } = civilFromDays(day);
  const year = y !== thisYear || (m === 1 && d === 1) ? ` ${y}` : '';
  switch (unit) {
    case 'day':
    case 'week':
      if (first || (m === 1 && d === 1)) return `${d} ${monthShort(m)}${year}`;
      return d === 1 || unit === 'week' ? `${d} ${monthShort(m)}` : String(d);
    case 'month':
    case 'quarter':
      if (m === 1) return String(y);
      return first && y !== thisYear ? `${monthShort(m)} ${y}` : monthShort(m);
    default:
      return String(y);
  }
}

/** Most bands active on any one day (stable while panning, so band thickness is too). */
function maxConcurrent(lanes: readonly TimelineLane[]): number {
  const edges: [number, number][] = [];
  for (const l of lanes) {
    edges.push([l.from, 1]);
    if (Number.isFinite(l.to)) edges.push([l.to + 1, -1]);
  }
  edges.sort((a, b) => a[0] - b[0] || a[1] - b[1]);
  let n = 0;
  let max = 0;
  for (const [, delta] of edges) {
    n += delta;
    if (n > max) max = n;
  }
  return max;
}

interface Geometry {
  w: number;
  h: number;
  phone: boolean;
  rowH: number;
  dateH: number;
  plotBottom: number;
  /** Band thickness and whether names fit in it. */
  laneH: number;
  laneText: boolean;
  /** Pixels the bands can take under the line at most. */
  stackPx: number;
  chipW: number;
}

function geometry(w: number, h: number, maxActive: number): Geometry {
  const phone = w < 600;
  const rowH = phone ? 16 : 18;
  const dateH = 22;
  const plotBottom = Math.max(40, h - 2 * rowH - dateH);
  const plotH = plotBottom;
  let laneH = 0;
  let laneText = false;
  if (maxActive > 0) {
    const cap = phone ? 14 : 16;
    const share = plotH * (phone ? 0.22 : 0.25);
    const textShare = plotH * (phone ? 0.3 : 0.32);
    laneH = Math.min(cap, Math.max(3, share / maxActive));
    if (laneH < 11.5 && maxActive * 11.5 <= textShare) laneH = 11.5;
    laneText = laneH >= 11.5;
  }
  return {
    w,
    h,
    phone,
    rowH,
    dateH,
    plotBottom,
    laneH,
    laneText,
    stackPx: maxActive > 0 ? LANE_GAP + maxActive * laneH : 0,
    chipW: phone ? 30 : 36,
  };
}

/** Money range that shows `lo`..`hi` with room above, and the bands' room below. */
function fitMoney(lo: number, hi: number, g: Geometry): { y0: number; y1: number } {
  let spread = hi - lo;
  if (spread < 100) {
    const pad = Math.max(Math.abs(hi) * 0.1, 10000);
    lo -= pad / 2;
    hi += pad / 2;
    spread = hi - lo;
  }
  // Headroom for the zoom buttons in the top corner; the bands' room below.
  const topPx = 46;
  const bottomPx = g.stackPx + 10;
  const usable = Math.max(40, g.plotBottom - topPx - bottomPx);
  const cpp = spread / usable;
  return { y0: lo - bottomPx * cpp, y1: hi + topPx * cpp };
}

/** Width the zoom buttons take in the top right corner (just Fit on touch screens). */
let coarseQuery: MediaQueryList | null = null;
function zoomButtonsW(): number {
  coarseQuery ??= matchMedia('(pointer: coarse)');
  return coarseQuery.matches ? 48 : 120;
}

/** Measured text widths, per font. */
const widthCache = new Map<string, number>();
function textWidth(ctx: CanvasRenderingContext2D, text: string): number {
  const key = `${ctx.font}|${text}`;
  let w = widthCache.get(key);
  if (w === undefined) {
    if (widthCache.size > 4000) widthCache.clear();
    w = ctx.measureText(text).width;
    widthCache.set(key, w);
  }
  return w;
}

/** `text`, shortened with an ellipsis to fit `max` pixels ('' when nothing fits). */
function fitText(ctx: CanvasRenderingContext2D, text: string, max: number): string {
  if (textWidth(ctx, text) <= max) return text;
  // Widths rounded down to 6 px steps, so labels don't flicker as a band slides.
  const target = Math.floor(max / 6) * 6;
  let lo = 0;
  let hi = text.length;
  while (lo < hi) {
    const mid = (lo + hi + 1) >> 1;
    if (textWidth(ctx, `${text.slice(0, mid).trimEnd()}…`) <= target) lo = mid;
    else hi = mid - 1;
  }
  return lo < 2 ? '' : `${text.slice(0, lo).trimEnd()}…`;
}

export function Timeline(props: TimelineProps) {
  const { lanes, today, onPickDay, renderTip, label, home, ref } = props;
  const host = useRef<HTMLDivElement>(null);
  const canvas = useRef<HTMLCanvasElement>(null);
  const view = useRef<View>(initialView(home));
  /** Days (a range of the view) whose data the money range is fitted to on the next frame. */
  const pendingFit = useRef<{ from: number; to: number } | null>(null);
  const size = useRef({ w: 0, h: 0, dpr: 1 });
  const palette = useRef<Palette | null>(null);
  const raf = useRef(0);
  const anim = useRef(0);
  const [tip, setTip] = useState<{ day: Day; x: number; pinned: boolean } | null>(null);
  const tipRef = useRef(tip);
  tipRef.current = tip;
  const [panning, setPanning] = useState(false);
  const [hoverLane, setHoverLane] = useState<number | null>(null);
  const hoverRef = useRef(hoverLane);
  hoverRef.current = hoverLane;
  /** The balance beyond the money range, for the "more below / above" buttons. */
  const [offscreen, setOffscreen] = useState<{ below: number | null; above: number | null }>({ below: null, above: null });
  const offscreenRef = useRef(offscreen);
  const layout = useRef<{ plateaus: Plateau[]; g: Geometry } | null>(null);

  // Lanes nearest the line first; band thickness from the busiest day.
  const ordered = useMemo(() => {
    const idx = lanes.map((_, i) => i);
    idx.sort((a, b) => lanes[a]!.order - lanes[b]!.order || a - b);
    return idx;
  }, [lanes]);
  const maxActive = useMemo(() => maxConcurrent(lanes), [lanes]);

  // Latest props for the draw function (which runs outside React renders).
  const latest = useRef({ props, ordered, maxActive });
  latest.current = { props, ordered, maxActive };
  const needRef = useRef<number>(Number.NEGATIVE_INFINITY);

  /** Lowest and highest close over [a, b] (and the syncs' pinned balances), or null. */
  const dataRange = useCallback((a: number, b: number): { lo: number; hi: number } | null => {
    const s = latest.current.props.series;
    const first = Math.max(Math.floor(a), s.startDay);
    const last = Math.min(Math.ceil(b), s.endDay);
    if (first > last) return null;
    let lo = Infinity;
    let hi = -Infinity;
    for (let d = first; d <= last; d++) {
      const v = s.closes[d - s.startDay]!;
      if (v < lo) lo = v;
      if (v > hi) hi = v;
    }
    if (first > s.startDay) {
      const v = s.closes[first - 1 - s.startDay]!;
      if (v < lo) lo = v;
      if (v > hi) hi = v;
    }
    for (const x of s.syncs) {
      if (!x.superseded && x.day >= first && x.day <= last) {
        lo = Math.min(lo, x.target);
        hi = Math.max(hi, x.target);
      }
    }
    return { lo, hi };
  }, []);

  /** The money range for the data over [a, b]: zero and the alert line join in when close. */
  const moneyFor = useCallback(
    (a: number, b: number, g: Geometry): { y0: number; y1: number } => {
      const p = latest.current.props;
      const r = dataRange(a, b) ?? { lo: 0, hi: 10000 };
      let { lo, hi } = r;
      const spread0 = Math.max(hi - lo, Math.abs(hi) * 0.1, 10000);
      if (lo > 0 && lo < spread0 * 0.6) lo = 0;
      if (hi < 0 && -hi < spread0 * 0.6) hi = 0;
      if (!p.debt && p.alertCents !== 0 && p.alertCents > lo - spread0 * 0.3 && p.alertCents < hi + spread0 * 0.3) {
        lo = Math.min(lo, p.alertCents);
        hi = Math.max(hi, p.alertCents);
      }
      return fitMoney(lo, hi, g);
    },
    [dataRange],
  );

  const draw = useCallback(() => {
    raf.current = 0;
    const cv = canvas.current;
    if (!cv) return;
    const ctx = cv.getContext('2d');
    if (!ctx) return;
    const { w, h, dpr } = size.current;
    if (w === 0 || h === 0) return;
    const pal = (palette.current ??= readPalette());
    const { props: p, ordered: order, maxActive: busiest } = latest.current;
    const s = p.series;
    const g = geometry(w, h, busiest);
    const v = view.current;
    if (pendingFit.current) {
      const f = pendingFit.current;
      pendingFit.current = null;
      const m = moneyFor(f.from, f.to, g);
      v.y0 = m.y0;
      v.y1 = m.y1;
    }
    const { d0, d1, y0, y1 } = v;
    const ppd = w / (d1 - d0);
    const X = (day: number) => (day - d0) * ppd;
    const bottom = g.plotBottom;
    const ky = bottom / (y1 - y0);
    const Y = (c: number) => bottom - (c - y0) * ky;

    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    ctx.clearRect(0, 0, w, h);
    ctx.font = FONT;
    ctx.textBaseline = 'middle';

    const first = Math.max(Math.floor(d0), s.startDay);
    const last = Math.min(Math.ceil(d1), s.endDay);

    ctx.save();
    ctx.beginPath();
    ctx.rect(0, 0, w, bottom);
    ctx.clip();

    // Weekends, when days are wide enough to see.
    if (ppd >= 10) {
      ctx.fillStyle = alpha(pal.faint, 0.06);
      for (let d = Math.floor(d0); d <= Math.ceil(d1); d++) {
        if (isoWeekday(d) >= 6) ctx.fillRect(X(d), 0, ppd, bottom);
      }
    }

    // Selected period.
    if (p.band) {
      const a = Math.max(0, X(p.band.from));
      const b = Math.min(w, X(p.band.to + 1));
      if (b > a) {
        ctx.fillStyle = alpha(pal.accent, 0.07);
        ctx.fillRect(a, 0, b - a, bottom);
        ctx.fillStyle = alpha(pal.accent, 0.45);
        if (X(p.band.from) >= 0) ctx.fillRect(Math.round(X(p.band.from)), 0, 1, bottom);
        if (X(p.band.to + 1) <= w) ctx.fillRect(Math.round(X(p.band.to + 1)) - 1, 0, 1, bottom);
      }
    }

    // Before the stream starts.
    const xs = X(p.seedDay);
    if (xs > 0) {
      ctx.fillStyle = alpha(pal.faint, 0.07);
      ctx.fillRect(0, 0, Math.min(w, xs), bottom);
    }

    // Horizontal grid.
    const step = niceStep((y1 - y0) / Math.max(2, Math.floor(bottom / 64)));
    const gridFrom = Math.ceil(y0 / step) * step;
    ctx.lineWidth = 1;
    for (let c = gridFrom; c <= y1; c += step) {
      const y = Math.round(Y(c)) + 0.5;
      ctx.strokeStyle = Math.abs(c) < step / 2 ? alpha(pal.faint, 0.55) : alpha(pal.border, 0.8);
      ctx.beginPath();
      ctx.moveTo(0, y);
      ctx.lineTo(w, y);
      ctx.stroke();
    }

    // Vertical ticks.
    const t = ticks(d0, d1, ppd);
    ctx.strokeStyle = alpha(pal.border, 0.5);
    ctx.beginPath();
    for (const d of t.days) {
      const x = Math.round(X(d)) + 0.5;
      ctx.moveTo(x, 0);
      ctx.lineTo(x, bottom);
    }
    ctx.stroke();

    // Financial years start on 1 July.
    const fy0 = financialYearOf(Math.max(MIN_DAY, Math.floor(d0)));
    const fy1 = financialYearOf(Math.min(MAX_DAY, Math.ceil(d1)));
    if (fy1 - fy0 < 160) {
      ctx.strokeStyle = alpha(pal.fyLine, 0.75);
      ctx.lineWidth = 1.4;
      ctx.beginPath();
      for (let fy = fy0 + 1; fy <= fy1; fy++) {
        const x = Math.round(X(financialYearStart(fy))) + 0.5;
        ctx.moveTo(x, 0);
        ctx.lineTo(x, bottom);
      }
      ctx.stroke();
      ctx.lineWidth = 1;
    }

    // The balance line (and its area).
    let line: Path2D | null = null;
    let xEnd = 0;
    let xStart = 0;
    const syncAt = new Map<Day, { target: number; before: number }>();
    for (const x of s.syncs) if (!x.superseded && x.day >= first - 1 && x.day <= last + 1) syncAt.set(x.day, { target: x.target, before: x.calculated });
    if (first <= last) {
      line = new Path2D();
      const prevDay = first - 1;
      let prev = prevDay >= s.startDay ? s.closes[prevDay - s.startDay]! : s.closes[first - s.startDay]!;
      xStart = Math.max(X(first), first === s.startDay ? X(s.startDay) : -1);
      line.moveTo(xStart, Y(prev));
      if (ppd >= 1.5) {
        for (let d = first; d <= last; d++) {
          const c = s.closes[d - s.startDay]!;
          const pinned = syncAt.get(d);
          if (c !== prev || pinned !== undefined) {
            const x = X(d);
            line.lineTo(x, Y(prev));
            // A sync first sets the balance, then the day's other transactions apply.
            if (pinned !== undefined) line.lineTo(x, Y(pinned.target));
            line.lineTo(x, Y(c));
            prev = c;
          }
        }
        xEnd = Math.min(w + 1, X(last + 1));
        line.lineTo(xEnd, Y(prev));
      } else {
        // One column per pixel: open → min → max → close.
        let col = Math.floor(X(first));
        let cMin = prev;
        let cMax = prev;
        let cOpen = prev;
        let cClose = prev;
        const ln = line;
        const flush = () => {
          ln.lineTo(col, Y(cOpen));
          if (cMin !== cOpen || cMax !== cOpen) {
            ln.lineTo(col, Y(cMin));
            ln.lineTo(col, Y(cMax));
          }
          ln.lineTo(col, Y(cClose));
        };
        for (let d = first; d <= last; d++) {
          const c = s.closes[d - s.startDay]!;
          const cx = Math.floor(X(d));
          if (cx !== col) {
            flush();
            col = cx;
            cOpen = cClose;
            cMin = Math.min(cClose, c);
            cMax = Math.max(cClose, c);
          } else {
            if (c < cMin) cMin = c;
            if (c > cMax) cMax = c;
          }
          const pinned = syncAt.get(d);
          if (pinned !== undefined) {
            if (pinned.target < cMin) cMin = pinned.target;
            if (pinned.target > cMax) cMax = pinned.target;
          }
          cClose = c;
        }
        flush();
        xEnd = Math.min(w + 1, X(last + 1));
        line.lineTo(xEnd, Y(cClose));
      }

      const area = new Path2D(line);
      area.lineTo(xEnd, bottom);
      area.lineTo(xStart, bottom);
      area.closePath();
      const xToday = X(p.today + 1);
      const grad = ctx.createLinearGradient(0, 0, 0, bottom);
      grad.addColorStop(0, alpha(p.color, 0.24));
      grad.addColorStop(1, alpha(p.color, 0.02));
      ctx.save();
      ctx.beginPath();
      ctx.rect(0, 0, Math.max(0, Math.min(w, xToday)), bottom);
      ctx.clip();
      ctx.fillStyle = grad;
      ctx.fill(area);
      ctx.restore();
      if (xToday < w) {
        const g2 = ctx.createLinearGradient(0, 0, 0, bottom);
        g2.addColorStop(0, alpha(p.color, 0.11));
        g2.addColorStop(1, alpha(p.color, 0.01));
        ctx.save();
        ctx.beginPath();
        ctx.rect(Math.max(0, xToday), 0, w, bottom);
        ctx.clip();
        ctx.fillStyle = g2;
        ctx.fill(area);
        ctx.restore();
      }
      if (!p.debt) {
        const yz = Y(0);
        if (yz < bottom) {
          ctx.save();
          ctx.beginPath();
          ctx.rect(0, yz, w, bottom - yz);
          ctx.clip();
          ctx.fillStyle = alpha(pal.debit, 0.1);
          ctx.fill(area);
          ctx.restore();
        }
      }
    }

    // Transaction bands, hanging under the line, their names clear of the money labels.
    const plateaus: Plateau[] = [];
    if (first <= last && g.laneH > 0 && p.lanes.length > 0) {
      const biggestY = Math.max(Math.abs(y0), Math.abs(y1));
      let labelW = 0;
      ctx.font = FONT;
      for (let c = gridFrom; c <= y1; c += step) labelW = Math.max(labelW, textWidth(ctx, formatMoneyAxis(c, step, biggestY)));
      const textLeft = labelW > 0 ? labelW + 12 : 4;
      drawLanes(ctx, { p, order, g, pal, X, Y, d0, ppd, first, last, w, plateaus, hover: hoverRef.current, textLeft });
    }
    layout.current = { plateaus, g };

    if (line) {
      // The line on top, with a halo where it crosses the bands.
      ctx.lineJoin = 'round';
      ctx.lineCap = 'round';
      if (g.laneH > 0) {
        ctx.lineWidth = 5;
        ctx.strokeStyle = alpha(pal.surface, 0.85);
        ctx.stroke(line);
      }
      ctx.lineWidth = 2.2;
      ctx.strokeStyle = p.color;
      ctx.stroke(line);
      if (!p.debt) {
        // Below the alert threshold, then below zero.
        const yAlert = Y(p.alertCents);
        if (p.alertCents !== 0 && yAlert < bottom) {
          ctx.save();
          ctx.beginPath();
          ctx.rect(0, yAlert, w, bottom - yAlert);
          ctx.clip();
          ctx.strokeStyle = pal.warning;
          ctx.stroke(line);
          ctx.restore();
        }
        const yz = Y(0);
        if (yz < bottom) {
          ctx.save();
          ctx.beginPath();
          ctx.rect(0, yz, w, bottom - yz);
          ctx.clip();
          ctx.strokeStyle = pal.debit;
          ctx.stroke(line);
          ctx.restore();
        }
      }
    }

    // Alert threshold.
    if (!p.debt && p.alertCents !== 0) {
      const y = Math.round(Y(p.alertCents)) + 0.5;
      if (y > 0 && y < bottom) {
        ctx.setLineDash([6, 5]);
        ctx.strokeStyle = alpha(pal.warning, 0.8);
        ctx.lineWidth = 1;
        ctx.beginPath();
        ctx.moveTo(0, y);
        ctx.lineTo(w, y);
        ctx.stroke();
        ctx.setLineDash([]);
        const text = `Alert below ${formatMoney(p.alertCents, { trimCents: true })}`;
        ctx.font = FONT_BOLD;
        const tw = textWidth(ctx, text);
        ctx.fillStyle = alpha(pal.surface, 0.85);
        ctx.fillRect(w - tw - 14, y - 16, tw + 8, 14);
        ctx.fillStyle = pal.warning;
        ctx.textAlign = 'right';
        ctx.fillText(text, w - 10, y - 9);
        ctx.font = FONT;
      }
    }

    // Syncs: the step to the balance they set, and a ring on it.
    for (const [day, x] of syncAt) {
      if (day < first || day > last) continue;
      const sx = X(day);
      if (sx < -8 || sx > w + 8) continue;
      const ya = Y(x.before);
      const yb = Y(x.target);
      ctx.lineCap = 'round';
      if (Math.abs(ya - yb) > 1) {
        ctx.strokeStyle = alpha(pal.surface, 0.8);
        ctx.lineWidth = 7;
        ctx.beginPath();
        ctx.moveTo(sx, ya);
        ctx.lineTo(sx, yb);
        ctx.stroke();
        ctx.strokeStyle = pal.sync;
        ctx.lineWidth = 4;
        ctx.stroke();
      }
      ctx.fillStyle = pal.surface;
      ctx.beginPath();
      ctx.arc(sx, yb, 6.5, 0, Math.PI * 2);
      ctx.fill();
      ctx.strokeStyle = pal.sync;
      ctx.lineWidth = 2;
      ctx.beginPath();
      ctx.arc(sx, yb, 5, 0, Math.PI * 2);
      ctx.stroke();
    }

    // Dots where the balance steps, spaced so they don't pile up.
    if (ppd >= 1.5 && first <= last) {
      const r = ppd >= 12 ? 4 : 3;
      let lastX = -Infinity;
      let prev = s.closes[Math.max(first - 1, s.startDay) - s.startDay]!;
      for (let d = first; d <= last; d++) {
        const c = s.closes[d - s.startDay]!;
        if (c !== prev && !syncAt.has(d)) {
          const x = X(d);
          if (x - lastX >= 2 * r + 3 && x >= -r && x <= w + r) {
            const y = Y(c);
            ctx.fillStyle = pal.surface;
            ctx.beginPath();
            ctx.arc(x, y, r + 1.6, 0, Math.PI * 2);
            ctx.fill();
            ctx.fillStyle = !p.debt && (c < 0 || (p.alertCents !== 0 && c < p.alertCents)) ? (c < 0 ? pal.debit : pal.warning) : p.color;
            ctx.beginPath();
            ctx.arc(x, y, r, 0, Math.PI * 2);
            ctx.fill();
            lastX = x;
          }
        }
        prev = c;
      }
    }

    // Loan paid off.
    if (p.payoffDay != null) {
      const x = Math.round(X(p.payoffDay)) + 0.5;
      if (x >= 0 && x <= w) {
        ctx.setLineDash([4, 3]);
        ctx.strokeStyle = pal.credit;
        ctx.lineWidth = 1.4;
        ctx.beginPath();
        ctx.moveTo(x, 18);
        ctx.lineTo(x, bottom);
        ctx.stroke();
        ctx.setLineDash([]);
        ctx.font = FONT_BOLD;
        ctx.fillStyle = pal.credit;
        ctx.textAlign = x > w - 70 ? 'right' : 'left';
        ctx.fillText('Paid off', x > w - 70 ? x - 5 : x + 5, 26);
        ctx.font = FONT;
      }
    }

    // Today, with the day's closing balance.
    const xt = X(p.today + 0.5);
    if (xt >= 0 && xt <= w) {
      ctx.strokeStyle = alpha(pal.accent, 0.85);
      ctx.lineWidth = 1.5;
      ctx.beginPath();
      ctx.moveTo(Math.round(xt) + 0.5, 0);
      ctx.lineTo(Math.round(xt) + 0.5, bottom);
      ctx.stroke();
      const bal = p.today >= s.startDay && p.today <= s.endDay ? s.closes[p.today - s.startDay]! : null;
      const text = bal === null ? 'Today' : `Today · ${formatMoney(bal, { trimCents: Math.abs(bal) >= 100000 })}`;
      ctx.font = '700 11px "Inter Variable", Inter, system-ui, sans-serif';
      const tw = textWidth(ctx, text);
      const lx = Math.min(w - tw - 12, Math.max(2, xt - tw / 2 - 6));
      // Under the zoom buttons when it would run into them.
      const ly = lx + tw + 12 > w - zoomButtonsW() ? 46 : 2;
      ctx.fillStyle = pal.accent;
      ctx.beginPath();
      ctx.roundRect(lx, ly, tw + 12, 17, 8.5);
      ctx.fill();
      ctx.fillStyle = pal.bg;
      ctx.textAlign = 'left';
      ctx.fillText(text, lx + 6, ly + 9);
      ctx.font = FONT;
    }

    // Money labels, over everything in the plot.
    ctx.textAlign = 'left';
    const biggest = Math.max(Math.abs(y0), Math.abs(y1));
    for (let c = gridFrom; c <= y1; c += step) {
      const y = Y(c);
      if (y < 26 || y > bottom - 8) continue;
      const text = formatMoneyAxis(c, step, biggest);
      const tw = textWidth(ctx, text);
      ctx.fillStyle = alpha(pal.surface, 0.8);
      ctx.beginPath();
      ctx.roundRect(4, y - 8, tw + 10, 16, 5);
      ctx.fill();
      ctx.fillStyle = c < 0 && !p.debt ? pal.debit : pal.faint;
      ctx.fillText(text, 9, y);
    }

    // Crosshair.
    const tp = tipRef.current;
    if (tp) {
      const x = Math.round(X(tp.day + 0.5)) + 0.5;
      ctx.strokeStyle = alpha(pal.text, 0.45);
      ctx.lineWidth = 1;
      ctx.beginPath();
      ctx.moveTo(x, 0);
      ctx.lineTo(x, bottom);
      ctx.stroke();
      if (tp.day >= s.startDay && tp.day <= s.endDay) {
        const y = Y(s.closes[tp.day - s.startDay]!);
        ctx.fillStyle = p.color;
        ctx.strokeStyle = pal.surface;
        ctx.lineWidth = 2.5;
        ctx.beginPath();
        ctx.arc(x, y, 5, 0, Math.PI * 2);
        ctx.fill();
        ctx.stroke();
      }
    }
    ctx.restore();

    // Rows under the plot: financial years, quarters, dates.
    drawRows(ctx, { g, pal, X, d0, d1, ppd, t, today: p.today });

    // The balance beyond the money range, for the buttons that bring it back.
    const r = dataRange(d0, d1);
    const next = {
      below: r && r.lo < y0 + ((y1 - y0) * 4) / bottom ? r.lo : null,
      above: r && r.hi > y1 ? r.hi : null,
    };
    const was = offscreenRef.current;
    if ((was.below === null) !== (next.below === null) || (was.above === null) !== (next.above === null) || was.below !== next.below || was.above !== next.above) {
      offscreenRef.current = next;
      setOffscreen(next);
    }

    // Ask for more of the series when the view runs past it, with a view's width to spare,
    // so a long zoom out recomputes it a few times instead of at every step.
    if (d1 > s.endDay && s.endDay < Math.min(MAX_DAY, s.startDay + MAX_SERIES_DAYS - 1)) {
      const want = Math.ceil(d1 + Math.max(60, d1 - d0));
      if (want > needRef.current) {
        needRef.current = want;
        setTimeout(() => latest.current.props.onNeedThrough(want), 0);
      }
    }
  }, [dataRange, moneyFor]);

  const schedule = useCallback(() => {
    if (!raf.current) raf.current = requestAnimationFrame(draw);
  }, [draw]);

  /** Clamps and sets the view. */
  const setView = useCallback(
    (next: Partial<View>) => {
      const v = view.current;
      let d0 = next.d0 ?? v.d0;
      let span = (next.d1 ?? v.d1) - d0;
      if (span < MIN_SPAN) {
        d0 += (span - MIN_SPAN) / 2;
        span = MIN_SPAN;
      }
      if (span > MAX_SPAN) {
        d0 += (span - MAX_SPAN) / 2;
        span = MAX_SPAN;
      }
      const minStart = latest.current.props.seedDay - span * 0.75;
      d0 = Math.max(d0, minStart, MIN_DAY);
      d0 = Math.min(d0, MAX_DAY - span);
      let y0 = next.y0 ?? v.y0;
      let ySpan = (next.y1 ?? v.y1) - y0;
      if (ySpan < MIN_Y_SPAN) {
        y0 += (ySpan - MIN_Y_SPAN) / 2;
        ySpan = MIN_Y_SPAN;
      }
      if (ySpan > MAX_Y_SPAN) {
        y0 += (ySpan - MAX_Y_SPAN) / 2;
        ySpan = MAX_Y_SPAN;
      }
      y0 = Math.max(-MAX_Y_SPAN, Math.min(MAX_Y_SPAN - ySpan, y0));
      view.current = { d0, d1: d0 + span, y0, y1: y0 + ySpan };
      schedule();
    },
    [schedule],
  );

  const stopAnim = useCallback(() => {
    cancelAnimationFrame(anim.current);
    anim.current = 0;
  }, []);

  /** Eases the view to `target` (a quarter of a second). */
  const animateTo = useCallback(
    (target: View) => {
      stopAnim();
      const from = { ...view.current };
      if (matchMedia('(prefers-reduced-motion: reduce)').matches) {
        setView(target);
        return;
      }
      const t0 = performance.now();
      const tick = (now: number) => {
        const k = Math.min(1, (now - t0) / 260);
        const e = 1 - (1 - k) ** 3;
        setView({
          d0: from.d0 + (target.d0 - from.d0) * e,
          d1: from.d1 + (target.d1 - from.d1) * e,
          y0: from.y0 + (target.y0 - from.y0) * e,
          y1: from.y1 + (target.y1 - from.y1) * e,
        });
        anim.current = k < 1 ? requestAnimationFrame(tick) : 0;
      };
      anim.current = requestAnimationFrame(tick);
    },
    [setView, stopAnim],
  );

  const currentGeometry = useCallback(() => geometry(size.current.w || 1, size.current.h || 1, latest.current.maxActive), []);

  const fitTo = useCallback(
    (from: Day, to: Day, animate: boolean) => {
      const { d0, d1 } = daysFor(from, to);
      if (size.current.w === 0) {
        view.current = { ...view.current, d0, d1 };
        pendingFit.current = { from: d0, to: d1 };
        schedule();
        return;
      }
      const m = moneyFor(d0, d1, currentGeometry());
      const target = { d0, d1, y0: m.y0, y1: m.y1 };
      if (animate) animateTo(target);
      else setView(target);
    },
    [animateTo, currentGeometry, moneyFor, schedule, setView],
  );

  /** Fits the money range to what's in view now. */
  const fitHeight = useCallback(() => {
    const { d0, d1 } = view.current;
    const m = moneyFor(d0, d1, currentGeometry());
    animateTo({ ...view.current, y0: m.y0, y1: m.y1 });
  }, [animateTo, currentGeometry, moneyFor]);

  const zoomTime = useCallback(
    (factor: number, atX?: number) => {
      const { d0, d1 } = view.current;
      const w = size.current.w || 1;
      const fx = atX === undefined ? 0.5 : Math.min(1, Math.max(0, atX / w));
      const anchor = d0 + (d1 - d0) * fx;
      const span = (d1 - d0) * factor;
      setView({ d0: anchor - span * fx, d1: anchor - span * fx + span });
    },
    [setView],
  );

  const zoomMoney = useCallback(
    (factor: number, atY?: number) => {
      const { y0, y1 } = view.current;
      const bottom = currentGeometry().plotBottom;
      const fy = atY === undefined ? 0.5 : Math.min(1, Math.max(0, (bottom - atY) / bottom));
      const anchor = y0 + (y1 - y0) * fy;
      const span = (y1 - y0) * factor;
      setView({ y0: anchor - span * fy, y1: anchor - span * fy + span });
    },
    [currentGeometry, setView],
  );

  /**
   * The money range for a jump to days [a, b]: the same scale, and the same offset unless the
   * balance there would be wholly out of sight, when it is centred instead.
   */
  const keepInSight = useCallback(
    (a: number, b: number): { y0: number; y1: number } => {
      const { y0, y1 } = view.current;
      const r = dataRange(a, b);
      if (!r || (r.hi >= y0 && r.lo <= y1)) return { y0, y1 };
      const span = y1 - y0;
      const mid = r.hi - r.lo <= span ? (r.lo + r.hi) / 2 : r.hi - span / 2;
      return { y0: mid - span / 2, y1: mid + span / 2 };
    },
    [dataRange],
  );

  useImperativeHandle(
    ref,
    () => ({
      fit(from: Day, to: Day) {
        fitTo(from, to, size.current.w > 0 && view.current.y1 !== view.current.y0);
      },
      goTo(day: Day) {
        const span = view.current.d1 - view.current.d0;
        const d0 = day + 0.5 - span / 2;
        animateTo({ ...view.current, d0, d1: d0 + span, ...keepInSight(d0, d0 + span) });
      },
      reveal(from: Day, to: Day) {
        const v = view.current;
        if (to + 1 > v.d0 && from < v.d1) return; // some of it shows
        const span = v.d1 - v.d0;
        const bandSpan = to + 1 - from;
        const start = bandSpan <= span * 0.9 ? from + bandSpan / 2 - span / 2 : from - span * 0.05;
        animateTo({ ...v, d0: start, d1: start + span, ...keepInSight(start, start + span) });
      },
    }),
    [animateTo, fitTo, keepInSight],
  );

  // Size and pixel ratio.
  useLayoutEffect(() => {
    const el = host.current;
    const cv = canvas.current;
    if (!el || !cv) return;
    const measure = () => {
      const r = el.getBoundingClientRect();
      const dpr = Math.min(3, window.devicePixelRatio || 1);
      const first = size.current.w === 0;
      size.current = { w: r.width, h: r.height, dpr };
      cv.width = Math.round(r.width * dpr);
      cv.height = Math.round(r.height * dpr);
      if (first && view.current.y0 === view.current.y1 && !pendingFit.current) {
        pendingFit.current = { from: view.current.d0, to: view.current.d1 };
      }
      draw();
    };
    measure();
    const ro = new ResizeObserver(measure);
    ro.observe(el);
    return () => ro.disconnect();
  }, [draw]);

  // Theme and font changes.
  useEffect(() => {
    const mo = new MutationObserver(() => {
      palette.current = null;
      widthCache.clear();
      schedule();
    });
    mo.observe(document.documentElement, { attributes: true, attributeFilter: ['data-theme'] });
    void document.fonts?.ready.then(() => {
      widthCache.clear();
      schedule();
    });
    return () => mo.disconnect();
  }, [schedule]);

  // Redraw when the data or markers change.
  useEffect(() => {
    schedule();
  }, [props.series, props.lanes, props.band, props.alertCents, props.color, props.today, props.payoffDay, tip, hoverLane, schedule]);

  useEffect(
    () => () => {
      cancelAnimationFrame(raf.current);
      cancelAnimationFrame(anim.current);
    },
    [],
  );

  // ── Pointer interaction ─────────────────────────────────────────────────
  type Pt = { x: number; y: number };
  const pointers = useRef(new Map<number, Pt>());
  const gesture = useRef<
    | { kind: 'pan'; x0: number; y0: number; v: View; moved: number; touch: boolean }
    | { kind: 'pinch'; v: View; a0: Pt; b0: Pt; zoomX: boolean; zoomY: boolean }
    | null
  >(null);
  const lastTap = useRef<{ t: number; x: number; y: number } | null>(null);

  const rect = () => host.current!.getBoundingClientRect();
  const localX = (clientX: number) => clientX - rect().left;
  const localY = (clientY: number) => clientY - rect().top;
  const dayAtX = (x: number): Day => {
    const { d0, d1 } = view.current;
    return Math.floor(d0 + (x / (size.current.w || 1)) * (d1 - d0));
  };

  /** The band under (x, y), or null. Touch gets a few pixels of slop. */
  const laneAt = (x: number, y: number, touch: boolean): number | null => {
    const l = layout.current;
    if (!l || l.g.laneH <= 0 || y > l.g.plotBottom) return null;
    const ps = l.plateaus;
    let lo = 0;
    let hi = ps.length - 1;
    while (lo <= hi) {
      const mid = (lo + hi) >> 1;
      const pl = ps[mid]!;
      if (x < pl.x0) hi = mid - 1;
      else if (x >= pl.x1) lo = mid + 1;
      else {
        const slop = touch ? 6 : 1;
        const rel = y - pl.top;
        if (rel < -slop || rel > pl.active.length * l.g.laneH + slop) return null;
        const slot = Math.min(pl.active.length - 1, Math.max(0, Math.floor(rel / l.g.laneH)));
        return pl.active[slot] ?? null;
      }
    }
    return null;
  };

  const onPointerDown = (e: React.PointerEvent) => {
    if (e.pointerType === 'mouse' && e.button !== 0) return;
    stopAnim();
    pointers.current.set(e.pointerId, { x: e.clientX, y: e.clientY });
    try {
      (e.currentTarget as HTMLElement).setPointerCapture(e.pointerId);
    } catch {
      // The pointer is already gone (lifted before the event was handled): moves still arrive.
    }
    const pts = [...pointers.current.values()];
    const v = { ...view.current };
    if (pts.length === 2) {
      const [a, b] = pts as [Pt, Pt];
      // The axis the fingers are spread along is the one that zooms: within 30° of
      // horizontal, time; within 30° of vertical, money; in between, both.
      const deg = (Math.atan2(Math.abs(a.y - b.y), Math.abs(a.x - b.x)) * 180) / Math.PI;
      gesture.current = { kind: 'pinch', v, a0: a, b0: b, zoomX: deg < 60, zoomY: deg > 30 };
    } else if (pts.length === 1) {
      gesture.current = { kind: 'pan', x0: e.clientX, y0: e.clientY, v, moved: 0, touch: e.pointerType !== 'mouse' };
    }
  };

  const onPointerMove = (e: React.PointerEvent) => {
    const g = gesture.current;
    if (pointers.current.has(e.pointerId)) pointers.current.set(e.pointerId, { x: e.clientX, y: e.clientY });
    if (!g) {
      if (e.pointerType === 'mouse') {
        const x = localX(e.clientX);
        const lane = laneAt(x, localY(e.clientY), false);
        if (lane !== hoverRef.current) setHoverLane(lane);
        if (!tipRef.current?.pinned) setTip({ day: dayAtX(x), x, pinned: false });
      }
      return;
    }
    const w = size.current.w || 1;
    const bottom = currentGeometry().plotBottom;
    if (g.kind === 'pinch') {
      const pts = [...pointers.current.values()];
      if (pts.length < 2) return;
      const [a, b] = pts as [Pt, Pt];
      const v = g.v;
      const next: Partial<View> = {};
      const r = rect();
      if (g.zoomX) {
        const dist0 = Math.max(24, Math.abs(g.a0.x - g.b0.x));
        const dist = Math.max(24, Math.abs(a.x - b.x));
        const span = (v.d1 - v.d0) * (dist0 / dist);
        const mid0 = ((g.a0.x + g.b0.x) / 2 - r.left) / w;
        const mid = ((a.x + b.x) / 2 - r.left) / w;
        const anchor = v.d0 + (v.d1 - v.d0) * mid0;
        next.d0 = anchor - span * mid;
        next.d1 = next.d0 + span;
      } else {
        const shift = (((a.x + b.x) / 2 - (g.a0.x + g.b0.x) / 2) / w) * (v.d1 - v.d0);
        next.d0 = v.d0 - shift;
        next.d1 = v.d1 - shift;
      }
      if (g.zoomY) {
        const dist0 = Math.max(24, Math.abs(g.a0.y - g.b0.y));
        const dist = Math.max(24, Math.abs(a.y - b.y));
        const span = (v.y1 - v.y0) * (dist0 / dist);
        const mid0 = (bottom - ((g.a0.y + g.b0.y) / 2 - r.top)) / bottom;
        const mid = (bottom - ((a.y + b.y) / 2 - r.top)) / bottom;
        const anchor = v.y0 + (v.y1 - v.y0) * mid0;
        next.y0 = anchor - span * mid;
        next.y1 = next.y0 + span;
      } else {
        const shift = (((a.y + b.y) / 2 - (g.a0.y + g.b0.y) / 2) / bottom) * (v.y1 - v.y0);
        next.y0 = v.y0 + shift;
        next.y1 = v.y1 + shift;
      }
      setView(next);
      return;
    }
    const dx = e.clientX - g.x0;
    const dy = e.clientY - g.y0;
    g.moved = Math.max(g.moved, Math.hypot(dx, dy));
    if (g.moved < (g.touch ? 6 : 4)) return;
    if (!panning) setPanning(true);
    const dDays = (dx / w) * (g.v.d1 - g.v.d0);
    const dCents = (dy / bottom) * (g.v.y1 - g.v.y0);
    setView({ d0: g.v.d0 - dDays, d1: g.v.d1 - dDays, y0: g.v.y0 + dCents, y1: g.v.y1 + dCents });
    if (tipRef.current && !tipRef.current.pinned) setTip(null);
    if (hoverRef.current !== null) setHoverLane(null);
  };

  const onPointerUp = (e: React.PointerEvent) => {
    const g = gesture.current;
    pointers.current.delete(e.pointerId);
    if (pointers.current.size > 0) {
      // Pinch → one finger left: carry on as a pan from here.
      const rest = [...pointers.current.values()][0]!;
      gesture.current = { kind: 'pan', x0: rest.x, y0: rest.y, v: { ...view.current }, moved: 99, touch: true };
      return;
    }
    gesture.current = null;
    setPanning(false);
    if (!g || g.kind !== 'pan' || g.moved >= (g.touch ? 6 : 4) || e.type !== 'pointerup') return;
    const x = localX(e.clientX);
    const y = localY(e.clientY);
    const day = dayAtX(x);
    // Double tap (touch): zoom in, as a double-click does.
    if (g.touch) {
      const prev = lastTap.current;
      const now = performance.now();
      lastTap.current = { t: now, x, y };
      if (prev && now - prev.t < 320 && Math.hypot(prev.x - x, prev.y - y) < 28) {
        lastTap.current = null;
        zoomInAt(x, day);
        return;
      }
    }
    const lane = laneAt(x, y, g.touch);
    const p = latest.current.props;
    if (lane !== null && p.onPickLane) {
      p.onPickLane(p.lanes[lane]!.event, day);
      return;
    }
    setTip({ day, x, pinned: true });
    onPickDay?.(day);
  };

  /** Twice the zoom around `x`, with the day's balance moved to the middle. */
  const zoomInAt = (x: number, day: Day) => {
    const v = view.current;
    const w = size.current.w || 1;
    const fx = x / w;
    const anchor = v.d0 + (v.d1 - v.d0) * fx;
    const span = (v.d1 - v.d0) / 2;
    const s = latest.current.props.series;
    const bal = day >= s.startDay && day <= s.endDay ? s.closes[day - s.startDay]! : null;
    const ySpan = v.y1 - v.y0;
    const yMid = bal === null ? (v.y0 + v.y1) / 2 : bal;
    animateTo({ d0: anchor - span * fx, d1: anchor - span * fx + span, y0: yMid - ySpan / 2, y1: yMid + ySpan / 2 });
  };

  // Wheel: needs a non-passive listener.
  useEffect(() => {
    const el = host.current;
    if (!el) return;
    const onWheel = (e: WheelEvent) => {
      e.preventDefault();
      stopAnim();
      const r = el.getBoundingClientRect();
      const unit = e.deltaMode === 1 ? 16 : e.deltaMode === 2 ? 400 : 1;
      const dx = e.deltaX * unit;
      const dy = e.deltaY * unit;
      const moneyKey = e.altKey || e.metaKey;
      if (e.ctrlKey) {
        // Trackpad pinch (and Ctrl + wheel): zoom time, or money with Alt / ⌘.
        const factor = Math.exp(dy / 120);
        if (moneyKey) zoomMoney(factor, e.clientY - r.top);
        else zoomTime(factor, e.clientX - r.left);
        return;
      }
      if (moneyKey) {
        zoomMoney(Math.exp(dy * 0.0016), e.clientY - r.top);
        return;
      }
      const v = view.current;
      const w = size.current.w || 1;
      const bottom = currentGeometry().plotBottom;
      const sideways = e.shiftKey && dx === 0 ? dy : dx;
      const updown = e.shiftKey && dx === 0 ? 0 : dy;
      const dDays = (sideways / w) * (v.d1 - v.d0);
      const dCents = (updown / bottom) * (v.y1 - v.y0);
      setView({ d0: v.d0 + dDays, d1: v.d1 + dDays, y0: v.y0 - dCents, y1: v.y1 - dCents });
      if (tipRef.current && !tipRef.current.pinned) setTip(null);
    };
    el.addEventListener('wheel', onWheel, { passive: false });
    return () => el.removeEventListener('wheel', onWheel);
  }, [currentGeometry, setView, stopAnim, zoomMoney, zoomTime]);

  const onKeyDown = (e: React.KeyboardEvent) => {
    const v = view.current;
    const span = v.d1 - v.d0;
    const ySpan = v.y1 - v.y0;
    if (e.key === 'ArrowLeft') setView({ d0: v.d0 - span * 0.15, d1: v.d1 - span * 0.15 });
    else if (e.key === 'ArrowRight') setView({ d0: v.d0 + span * 0.15, d1: v.d1 + span * 0.15 });
    else if (e.key === 'ArrowUp') setView({ y0: v.y0 + ySpan * 0.15, y1: v.y1 + ySpan * 0.15 });
    else if (e.key === 'ArrowDown') setView({ y0: v.y0 - ySpan * 0.15, y1: v.y1 - ySpan * 0.15 });
    else if (e.key === '+' || e.key === '=') zoomTime(0.7);
    else if (e.key === '-' || e.key === '_') zoomTime(1 / 0.7);
    else if (e.key === 'f' || e.key === 'F') fitTo(home.from, home.to, true);
    else if (e.key === 'Escape') setTip(null);
    else return;
    e.preventDefault();
  };

  const tipW = 230;
  const tipLeft = tip ? (tip.x + 16 + tipW > (size.current.w || 0) ? Math.max(4, tip.x - tipW - 16) : tip.x + 16) : 0;
  const g = layout.current?.g;
  const rowsH = g ? 2 * g.rowH + g.dateH : 58;

  return (
    <div className="chart-card card">
      <div
        ref={host}
        className={['chart-host', panning && 'panning', hoverLane !== null && 'over-lane'].filter(Boolean).join(' ')}
        tabIndex={0}
        role="img"
        aria-label={`${label}. Drag to move around, scroll or pinch to zoom, and tap a day or a transaction.`}
        onPointerDown={onPointerDown}
        onPointerMove={onPointerMove}
        onPointerUp={onPointerUp}
        onPointerCancel={onPointerUp}
        onPointerLeave={(e) => {
          if (e.pointerType !== 'mouse' || gesture.current) return;
          if (!tipRef.current?.pinned) setTip(null);
          if (hoverRef.current !== null) setHoverLane(null);
        }}
        onDoubleClick={(e) => {
          const x = localX(e.clientX);
          zoomInAt(x, dayAtX(x));
        }}
        onKeyDown={onKeyDown}
      >
        <canvas ref={canvas} />
        {tip && (
          <div className="chart-tip" style={{ left: tipLeft, width: tipW }}>
            <div className="row">
              <div className="tip-day grow">{formatDayLabel(tip.day, civilFromDays(today).y)}</div>
              {tip.pinned && (
                <button
                  type="button"
                  className="icon-btn sm"
                  style={{ pointerEvents: 'auto', width: 24, height: 24, marginRight: -4 }}
                  aria-label="Close"
                  onPointerDown={(e) => e.stopPropagation()}
                  onClick={() => setTip(null)}
                >
                  <Icon name="x" size="sm" />
                </button>
              )}
            </div>
            {renderTip(tip.day)}
          </div>
        )}
        {offscreen.above !== null && (
          <button
            type="button"
            className="chart-offscreen top"
            onPointerDown={(e) => e.stopPropagation()}
            onClick={fitHeight}
            title="Fit the height to what's in view"
          >
            ▲ up to {formatMoney(offscreen.above, { trimCents: true })}
          </button>
        )}
        {offscreen.below !== null && (
          <button
            type="button"
            className="chart-offscreen"
            style={{ bottom: rowsH + 6 }}
            onPointerDown={(e) => e.stopPropagation()}
            onClick={fitHeight}
            title="Fit the height to what's in view"
          >
            ▼ down to {formatMoney(offscreen.below, { trimCents: true })}
          </button>
        )}
        <div className="chart-zoom" onPointerDown={(e) => e.stopPropagation()} onDoubleClick={(e) => e.stopPropagation()}>
          <button type="button" aria-label="Fit the timeline to the period" title="Fit to the period (F)" onClick={() => fitTo(home.from, home.to, true)}>
            <Icon name="fit" size="sm" />
          </button>
          <button type="button" className="zoom-step" aria-label="Zoom out" title="Zoom out (−)" onClick={() => zoomTime(1 / 0.6)}>
            <Icon name="zoomOut" size="sm" />
          </button>
          <button type="button" className="zoom-step" aria-label="Zoom in" title="Zoom in (+)" onClick={() => zoomTime(0.6)}>
            <Icon name="zoomIn" size="sm" />
          </button>
        </div>
      </div>
    </div>
  );
}

interface LaneEnv {
  p: TimelineProps;
  order: readonly number[];
  g: Geometry;
  pal: Palette;
  X: (day: number) => number;
  Y: (cents: number) => number;
  d0: number;
  ppd: number;
  first: Day;
  last: Day;
  w: number;
  plateaus: Plateau[];
  hover: number | null;
  /** Where band names may start: right of the money labels. */
  textLeft: number;
}

/**
 * Draws the bands. The plot is cut into plateaus (where the line is level and the same bands
 * are active; at coarse zoom, two-pixel columns hanging under each column's lowest point).
 * Each band is a ribbon through its plateaus, slanting where its height changes.
 */
function drawLanes(ctx: CanvasRenderingContext2D, env: LaneEnv): void {
  const { p, order, g, pal, X, Y, d0, ppd, first, last, w, plateaus } = env;
  const s = p.series;
  const lanes = p.lanes;
  const h = g.laneH;
  const hh = h >= 6 ? h - 1 : h;

  // Plateaus.
  if (ppd >= 1.5) {
    const boundaries = new Set<number>();
    for (const l of lanes) {
      boundaries.add(l.from);
      if (Number.isFinite(l.to)) boundaries.add(l.to + 1);
    }
    const activeOn = (day: Day) => order.filter((i) => lanes[i]!.from <= day && day <= lanes[i]!.to);
    let active = activeOn(first);
    let d = first;
    while (d <= last) {
      const c = s.closes[d - s.startDay]!;
      let e = d;
      while (e + 1 <= last && s.closes[e + 1 - s.startDay] === c && !boundaries.has(e + 1)) e++;
      if (active.length > 0) plateaus.push({ x0: X(d), x1: X(e + 1), top: Y(c) + LANE_GAP, active });
      d = e + 1;
      if (d <= last && boundaries.has(d)) active = activeOn(d);
    }
  } else {
    const bucket = 2;
    const byFrom = order.slice().sort((a, b) => lanes[a]!.from - lanes[b]!.from);
    const rank = new Int32Array(lanes.length);
    order.forEach((lane, i) => (rank[lane] = i));
    let next = 0;
    let on: number[] = [];
    let active: number[] = [];
    const xFirst = Math.max(0, Math.floor(X(first) / bucket) * bucket);
    const xLast = Math.min(w, X(last + 1));
    for (let col = xFirst; col < xLast; col += bucket) {
      const da = Math.max(first, Math.floor(d0 + col / ppd));
      const db = Math.max(da, Math.min(last, Math.ceil(d0 + (col + bucket) / ppd) - 1));
      let changed = false;
      while (next < byFrom.length && lanes[byFrom[next]!]!.from <= db) {
        on.push(byFrom[next]!);
        next++;
        changed = true;
      }
      const kept = on.filter((i) => lanes[i]!.to >= da);
      if (kept.length !== on.length) {
        on = kept;
        changed = true;
      }
      if (changed) active = on.slice().sort((a, b) => rank[a]! - rank[b]!);
      if (active.length === 0) continue;
      let lo = Infinity;
      for (let d = da; d <= db; d++) {
        const c = s.closes[d - s.startDay]!;
        if (c < lo) lo = c;
      }
      plateaus.push({ x0: col, x1: col + bucket, top: Y(lo) + LANE_GAP, active });
    }
  }

  // Ribbons.
  const paths = new Map<number, Path2D>();
  const texts: { lane: number; xa: number; xb: number; top: number }[] = [];
  interface Run {
    pts: number[];
    plateau: number;
    /** Where the current level began (for the band's text). */
    levelX: number;
    top: number;
  }
  const runs = new Map<number, Run>();
  const close = (lane: number, run: Run) => {
    if (g.laneText) texts.push({ lane, xa: run.levelX, xb: run.pts[run.pts.length - 2]!, top: run.top });
    let path = paths.get(lane);
    if (!path) paths.set(lane, (path = new Path2D()));
    const pts = run.pts;
    path.moveTo(pts[0]!, pts[1]!);
    for (let k = 2; k < pts.length; k += 2) path.lineTo(pts[k]!, pts[k + 1]!);
    for (let k = pts.length - 2; k >= 0; k -= 2) path.lineTo(pts[k]!, pts[k + 1]! + hh);
    path.closePath();
  };
  for (let pi = 0; pi < plateaus.length; pi++) {
    const pl = plateaus[pi]!;
    const prev = pi > 0 ? plateaus[pi - 1]! : null;
    const joined = prev !== null && Math.abs(prev.x1 - pl.x0) < 0.01;
    for (let slot = 0; slot < pl.active.length; slot++) {
      const lane = pl.active[slot]!;
      const top = pl.top + slot * h;
      const run = runs.get(lane);
      if (run && joined && run.plateau === pi - 1) {
        if (Math.abs(run.top - top) < 0.25) {
          run.pts[run.pts.length - 2] = pl.x1;
        } else {
          // A short slant from the old height to the new one.
          const c = Math.min(3, (prev.x1 - prev.x0) / 2, (pl.x1 - pl.x0) / 2);
          run.pts[run.pts.length - 2] = pl.x0 - c;
          if (g.laneText) texts.push({ lane, xa: run.levelX, xb: pl.x0 - c, top: run.top });
          run.pts.push(pl.x0, top, pl.x1, top);
          run.levelX = pl.x0;
          run.top = top;
        }
        run.plateau = pi;
      } else {
        if (run) close(lane, run);
        runs.set(lane, { pts: [pl.x0, top, pl.x1, top], plateau: pi, levelX: pl.x0, top });
      }
    }
    // Bands that ended before this plateau.
    for (const [lane, run] of runs) {
      if (run.plateau !== pi) {
        close(lane, run);
        runs.delete(lane);
      }
    }
  }
  for (const [lane, run] of runs) close(lane, run);

  const hover = env.hover;
  for (const [lane, path] of paths) {
    const l = lanes[lane]!;
    ctx.globalAlpha = hover === null || hover === lane ? 1 : 0.3;
    ctx.fillStyle = l.color;
    ctx.fill(path);
    if (hover === lane) {
      ctx.strokeStyle = alpha(pal.text, 0.7);
      ctx.lineWidth = 1.2;
      ctx.stroke(path);
    }
  }
  ctx.globalAlpha = 1;

  // Names and amounts inside the bands, where they fit.
  if (!g.laneText) return;
  const size = Math.max(8, Math.min(11, h - 4));
  const nameFont = `600 ${size}px "Inter Variable", Inter, system-ui, sans-serif`;
  const amountFont = `800 ${size}px "Inter Variable", Inter, system-ui, sans-serif`;
  const left = env.textLeft;
  for (const t of texts) {
    const xa = Math.max(t.xa, left);
    const xb = Math.min(t.xb, w - 4);
    if (xb - xa < 30) continue;
    const l = lanes[t.lane]!;
    if (hover !== null && hover !== t.lane) continue;
    const dark = luminance(normalizeColor(l.color)) > 0.45;
    const y = t.top + hh / 2 + 0.5;
    let room = xb - xa - 12;
    let amountW = 0;
    if (l.amount) {
      ctx.font = amountFont;
      amountW = textWidth(ctx, l.amount) + 8;
      if (amountW + 26 <= room) {
        const ax = xb - 4 - amountW;
        ctx.fillStyle = dark ? 'rgba(255,255,255,0.72)' : 'rgba(8,12,18,0.42)';
        ctx.beginPath();
        ctx.roundRect(ax, t.top + 1.5, amountW, hh - 3, 3);
        ctx.fill();
        ctx.fillStyle = l.tone === 'credit' ? (dark ? '#126b3a' : '#8ff0b8') : l.tone === 'debit' ? (dark ? '#9e2121' : '#ffc2c2') : dark ? '#16302e' : '#ffffff';
        ctx.textAlign = 'right';
        ctx.fillText(l.amount, xb - 8, y);
        room -= amountW + 4;
      } else amountW = 0;
    }
    if (room < 24) continue;
    ctx.font = nameFont;
    const name = fitText(ctx, l.name, room);
    if (!name) continue;
    ctx.fillStyle = dark ? 'rgba(8,12,18,0.88)' : 'rgba(255,255,255,0.95)';
    ctx.textAlign = 'left';
    ctx.fillText(name, xa + 6, y);
  }
  ctx.font = FONT;
}

function normalizeColor(c: string): string {
  return /^#[0-9a-f]{6}$/i.test(c) ? c : '#808080';
}

interface RowEnv {
  g: Geometry;
  pal: Palette;
  X: (day: number) => number;
  d0: number;
  d1: number;
  ppd: number;
  t: { unit: TickUnit; days: Day[] };
  today: Day;
}

/** The financial-year and quarter rows, and the dates, under the plot. */
function drawRows(ctx: CanvasRenderingContext2D, env: RowEnv): void {
  const { g, pal, X, d0, d1, ppd, t } = env;
  const { w, rowH, chipW } = g;
  const fyTop = g.plotBottom;
  const qTop = fyTop + rowH;
  const dateTop = qTop + rowH;
  ctx.fillStyle = pal.bandBg;
  ctx.fillRect(0, fyTop, w, 2 * rowH);

  const a = Math.max(MIN_DAY, Math.floor(d0));
  const b = Math.min(MAX_DAY, Math.ceil(d1));
  const segs: { from: Day; to: Day }[] = [];

  // Quarters (financial: Q1 = Jul–Sep).
  ctx.font = FONT_BOLD;
  ctx.textAlign = 'center';
  const qa = civilFromDays(a);
  let mi = qa.y * 12 + (qa.m - 1);
  mi -= mi % 3;
  for (let guard = 0; guard < 2400; guard++) {
    const from = daysFromCivil(Math.floor(mi / 12), (mi % 12) + 1, 1);
    if (from > b) break;
    mi += 3;
    const to = daysFromCivil(Math.floor(mi / 12), (mi % 12) + 1, 1) - 1;
    segs.push({ from, to });
  }
  for (const sg of segs) {
    const x0 = X(sg.from);
    const x1 = X(sg.to + 1);
    if (x1 - x0 < 2) continue;
    const q = financialQuarterOf(sg.from);
    ctx.fillStyle = pal.q[q - 1]!;
    ctx.fillRect(x0, qTop, x1 - x0 - 1, rowH - 1);
    const va = Math.max(x0, chipW);
    const vb = Math.min(x1 - 1, w);
    const width = vb - va;
    const fy = financialYearOf(sg.from);
    const { m, y } = civilFromDays(sg.from);
    const long = `Q${q} ${fyLabel(fy)} · ${monthShort(m)} – ${monthShort(m + 2)} ${y}`;
    const mid = `Q${q} ${fyLabel(fy)}`;
    const short = `Q${q}`;
    const text = textWidth(ctx, long) + 12 <= width ? long : textWidth(ctx, mid) + 12 <= width ? mid : textWidth(ctx, short) + 8 <= width ? short : '';
    if (text) {
      ctx.fillStyle = pal.bandText;
      ctx.fillText(text, (va + vb) / 2, qTop + rowH / 2);
    }
  }

  // Financial years.
  const fyA = financialYearOf(a);
  const fyB = financialYearOf(b);
  const placed: [number, number][] = [];
  const fits = (l: number, r: number) => l >= chipW + 2 && r <= w - 2 && placed.every(([pl, pr]) => r + 6 <= pl || l >= pr + 6);
  if (fyB - fyA < 400) {
    for (let fy = fyA; fy <= fyB; fy++) {
      const from = financialYearStart(fy);
      const to = financialYearStart(fy + 1) - 1;
      const x0 = X(from);
      const x1 = X(to + 1);
      if (x1 - x0 < 2) continue;
      ctx.fillStyle = fy % 2 === 0 ? pal.fyA : pal.fyB;
      ctx.fillRect(x0, fyTop, x1 - x0 - 1, rowH - 1);
    }
    ctx.fillStyle = pal.bandText;
    for (let fy = fyA; fy <= fyB; fy++) {
      const from = financialYearStart(fy);
      const x0 = X(from);
      const x1 = X(financialYearStart(fy + 1));
      const name = fyLabel(fy);
      const nw = textWidth(ctx, name);
      const y = fyTop + rowH / 2;
      if (x0 >= chipW) {
        // At each 1 July: "End FY26 | FY27".
        if (fits(x0 + 4, x0 + 4 + nw) && x0 + 4 + nw <= x1 - 4) {
          ctx.textAlign = 'left';
          ctx.fillText(name, x0 + 4, y);
          placed.push([x0 + 4, x0 + 4 + nw]);
        }
        const end = `End ${fyLabel(fy - 1)}`;
        const ew = textWidth(ctx, end);
        if (fits(x0 - 4 - ew, x0 - 4) && x0 - 4 - ew >= X(financialYearStart(fy - 1)) + 4) {
          ctx.textAlign = 'right';
          ctx.fillText(end, x0 - 4, y);
          placed.push([x0 - 4 - ew, x0 - 4]);
        }
      } else {
        // Its start is off to the left: name it in the middle of what shows.
        const va = chipW;
        const vb = Math.min(x1 - 1, w);
        const cx = (va + vb) / 2;
        if (vb - va >= nw + 12 && fits(cx - nw / 2, cx + nw / 2)) {
          ctx.textAlign = 'center';
          ctx.fillText(name, cx, y);
          placed.push([cx - nw / 2, cx + nw / 2]);
        }
      }
    }
  }

  // Row names.
  ctx.font = '650 9.5px "Inter Variable", Inter, system-ui, sans-serif';
  for (const [top, name] of [
    [fyTop, 'FY'],
    [qTop, 'Qtr'],
  ] as const) {
    ctx.fillStyle = alpha(pal.bandBg, 0.92);
    ctx.fillRect(0, top, chipW, rowH - 1);
    ctx.fillStyle = pal.bandLabel;
    ctx.textAlign = 'right';
    ctx.fillText(name, chipW - 6, top + rowH / 2);
  }

  // Dates.
  ctx.font = FONT;
  ctx.fillStyle = pal.faint;
  ctx.textAlign = 'center';
  const thisYear = civilFromDays(env.today).y;
  let labelled = 0;
  for (const d of t.days) {
    const x = Math.round(X(d)) + 0.5;
    const lbl = tickLabel(d, t.unit, labelled === 0, thisYear);
    const cx = x + (t.unit === 'day' ? ppd / 2 : 0);
    const half = textWidth(ctx, lbl) / 2;
    if (cx - half < 2 || cx + half > w - 2) continue;
    ctx.fillText(lbl, cx, dateTop + g.dateH / 2);
    labelled++;
  }
}

/** "$1,234.56" for the tooltip, or a dash outside the series. */
export function tipBalance(s: BalanceSeries, day: Day): string {
  if (day < s.startDay || day > s.endDay) return '—';
  return formatMoney(s.closes[day - s.startDay]!);
}
