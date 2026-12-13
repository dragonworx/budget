/**
 * Brand lockups and the landing intro: once per page load, as the boot
 * loader fades, the coin drops into the budgie's slot and the logo glides
 * into its place in the header (or shrinks away where there is no header).
 */
import { type CSSProperties, type Ref, useEffect, useLayoutEffect, useRef } from 'react';
import { createStore, useStore } from '../lib/store.ts';

const ICON = '/brand/budgie-icon-rounded.svg';
const ICON_NO_COIN = '/brand/budgie-icon-rounded-nocoin.svg';
const COIN = '/brand/budgie-coin.svg';
const WORDMARK_WHITE = '/brand/budgie-wordmark-white.svg';
const WORDMARK_NAVY = '/brand/budgie-wordmark-navy.svg';
const TAGLINE = '/brand/budgie-tagline-white.svg';

/** Coin geometry inside the 528-unit icon. */
const COIN_LEFT = 198 / 528;
const COIN_TOP = 35 / 528;
const COIN_SIZE = 132 / 528;
const SLOT_Y = 164 / 528;

// ---------------------------------------------------------------------------
// Intro state

type Phase = 'off' | 'armed' | 'playing';
const phase = createStore<Phase>('off');
let played = false;
let safety: ReturnType<typeof setTimeout> | null = null;

/** Covers the app until the intro plays (call at startup). */
export function armIntro(): void {
  if (played || phase.get() !== 'off') return;
  phase.set('armed');
  safety = setTimeout(finishIntro, 25_000);
}

export function playIntro(): void {
  if (phase.get() !== 'armed') return;
  played = true;
  phase.set('playing');
}

export function finishIntro(): void {
  if (safety) clearTimeout(safety);
  safety = null;
  played = true;
  phase.set('off');
}

// ---------------------------------------------------------------------------
// Anchors: where the logo lands (the header icon).

const anchors: HTMLElement[] = [];

function anchorRect(): DOMRect | null {
  for (let i = anchors.length - 1; i >= 0; i--) {
    const r = anchors[i]!.getBoundingClientRect();
    if (r.width > 0 && r.height > 0) return r;
  }
  return null;
}

/** The header lockup: icon + wordmark, `height` px tall. */
export function NavLockup({ height = 32 }: { height?: number }) {
  const u = height / 282;
  const iconRef = useRef<HTMLImageElement>(null);
  const p = useStore(phase);
  useLayoutEffect(() => {
    const el = iconRef.current;
    if (!el) return;
    anchors.push(el);
    return () => {
      const i = anchors.indexOf(el);
      if (i >= 0) anchors.splice(i, 1);
    };
  }, []);
  const wm: CSSProperties = { left: 327.54 * u, top: 33.53 * u, width: 740.4 * u, height: 217.9 * u };
  return (
    <span className="lockup-nav" style={{ width: 1068 * u, height }} role="img" aria-label="Budgie">
      <img ref={iconRef} src={ICON} alt="" width={height} height={height} style={{ left: 0, top: 0, opacity: p === 'off' ? 1 : 0 }} />
      <img className="wm-white" src={WORDMARK_WHITE} alt="" style={wm} />
      <img className="wm-navy" src={WORDMARK_NAVY} alt="" style={wm} />
    </span>
  );
}

/** Icon, wordmark and tagline, stacked (sign-in). */
export function StackedLockup({ width = 240 }: { width?: number }) {
  return (
    <div className="lockup-stacked" style={{ width }} role="img" aria-label="Budgie: tweet your budget right">
      <img src={ICON} alt="" width={width * 0.707} height={width * 0.707} />
      <div style={{ height: width * 0.06 }} />
      <img className="wm-white" src={WORDMARK_WHITE} alt="" width={width * 0.96} height={width * 0.96 * (194.9 / 662.2)} />
      <img className="wm-navy" src={WORDMARK_NAVY} alt="" width={width * 0.96} height={width * 0.96 * (194.9 / 662.2)} />
      <div style={{ height: width * 0.035 }} />
      <div
        style={{
          width: width * 0.914,
          height: width * 0.914 * (44.4 / 602.9),
          background: 'var(--text-muted)',
          mask: `url(${TAGLINE}) center / contain no-repeat`,
          WebkitMask: `url(${TAGLINE}) center / contain no-repeat`,
        }}
      />
    </div>
  );
}

// ---------------------------------------------------------------------------
// Easing (cubic Bézier, as CSS defines it)

function cubic(x1: number, y1: number, x2: number, y2: number): (t: number) => number {
  const sample = (a1: number, a2: number, t: number) => ((1 - 3 * a2 + 3 * a1) * t + (3 * a2 - 6 * a1)) * t * t + 3 * a1 * t;
  return (x: number) => {
    if (x <= 0) return 0;
    if (x >= 1) return 1;
    let lo = 0;
    let hi = 1;
    let t = x;
    for (let i = 0; i < 24; i++) {
      const v = sample(x1, x2, t);
      if (Math.abs(v - x) < 1e-5) break;
      if (v < x) lo = t;
      else hi = t;
      t = (lo + hi) / 2;
    }
    return sample(y1, y2, t);
  };
}

const easeInOutCubic = cubic(0.645, 0.045, 0.355, 1);
const easeOutBack = cubic(0.175, 0.885, 0.32, 1.275);
const easeOut = cubic(0, 0, 0.58, 1);
const coinCurve = cubic(0.5, 0, 0.3, 1);

const HOLD = 300;
const SINK_END = 1100;
const GLIDE_START = 1150;
const TOTAL = 1950;

function bigSize(): number {
  return Math.min(240, Math.max(120, Math.min(window.innerWidth, window.innerHeight) * 0.42));
}

export function LandingIntro() {
  const p = useStore(phase);
  if (p === 'off') return null;
  if (p === 'armed') return <div className="intro" aria-hidden="true"><div className="backdrop" /></div>;
  const reduced = window.matchMedia('(prefers-reduced-motion: reduce)').matches;
  return reduced ? <StaticIntro /> : <AnimatedIntro />;
}

function Slogan({ s, top, style, ref }: { s: number; top: number; style?: CSSProperties; ref?: Ref<HTMLDivElement> }) {
  return (
    <div className="slogan" ref={ref} style={{ top, fontSize: Math.min(20, Math.max(14, s * 0.085)), ...style }}>
      Tweet your <b>budget</b> right
    </div>
  );
}

function StaticIntro() {
  useEffect(() => {
    const t = setTimeout(finishIntro, 600);
    return () => clearTimeout(t);
  }, []);
  const s = bigSize();
  const left = (window.innerWidth - s) / 2;
  const top = (window.innerHeight - s) / 2;
  return (
    <div className="intro" onClick={finishIntro} aria-hidden="true">
      <div className="backdrop" />
      <img src={ICON} alt="" style={{ position: 'absolute', left, top, width: s, height: s }} />
      <Slogan s={s} top={top + s + s * 0.1} />
    </div>
  );
}

function AnimatedIntro() {
  const root = useRef<HTMLDivElement>(null);
  const backdrop = useRef<HTMLDivElement>(null);
  const box = useRef<HTMLDivElement>(null);
  const coin = useRef<HTMLImageElement>(null);
  const coinBack = useRef<HTMLImageElement>(null);
  const slogan = useRef<HTMLDivElement>(null);
  const s = bigSize();

  useLayoutEffect(() => {
    let raf = 0;
    const t0 = performance.now();
    const seg = (ms: number, a: number, b: number) => Math.min(1, Math.max(0, (ms - a) / (b - a)));
    const frame = (now: number) => {
      const ms = now - t0;
      const vw = window.innerWidth;
      const vh = window.innerHeight;
      const cx = vw / 2;
      const cy = vh / 2;
      const g = easeInOutCubic(seg(ms, GLIDE_START, TOTAL));
      const anchor = anchorRect();
      const pop = 0.9 + 0.1 * easeOutBack(seg(ms, 0, 300));
      const startW = s * pop;
      const sx = cx - startW / 2;
      const sy = cy - startW / 2;
      const tw = anchor ? anchor.width : s * 0.6;
      const tx = anchor ? anchor.left : cx - tw / 2;
      const ty = anchor ? anchor.top : cy - tw / 2;
      const w = startW + (tw - startW) * g;
      const x = sx + (tx - sx) * g;
      const y = sy + (ty - sy) * g;
      if (box.current) {
        box.current.style.transform = `translate(${x}px, ${y}px) scale(${w / s})`;
        box.current.style.opacity = String(anchor ? 1 : 1 - g);
      }
      const d = seg(ms, HOLD, SINK_END);
      const above = -0.55;
      const inside = SLOT_Y + 0.01;
      const coinTop = above + (inside - above) * coinCurve(d);
      if (coin.current) {
        coin.current.style.top = `${s + s * coinTop}px`;
        coin.current.style.opacity = d < 1 ? String(seg(ms, HOLD, HOLD + 120)) : '0';
      }
      if (coinBack.current) coinBack.current.style.opacity = String(anchor ? Math.min(1, Math.max(0, (g - 0.5) / 0.5)) : 0);
      if (backdrop.current) backdrop.current.style.opacity = String(1 - easeOut(seg(ms, GLIDE_START, 1700)));
      if (slogan.current) {
        const o = easeOut(seg(ms, 150, 550)) * (1 - seg(ms, GLIDE_START, GLIDE_START + 300));
        slogan.current.style.opacity = String(o);
        slogan.current.style.top = `${cy + s / 2 + s * 0.1}px`;
      }
      if (root.current) root.current.style.pointerEvents = ms < GLIDE_START ? 'auto' : 'none';
      if (ms >= TOTAL) {
        finishIntro();
        return;
      }
      raf = requestAnimationFrame(frame);
    };
    raf = requestAnimationFrame(frame);
    return () => cancelAnimationFrame(raf);
  }, [s]);

  return (
    <div className="intro" ref={root} onClick={finishIntro} aria-hidden="true">
      <div className="backdrop" ref={backdrop} />
      <div className="icon-box" ref={box} style={{ width: s, height: s }}>
        <img className="base" src={ICON_NO_COIN} alt="" />
        <div className="coin-clip" style={{ left: 0, top: -s, width: s, height: s + s * SLOT_Y }}>
          <img ref={coin} className="coin" src={COIN} alt="" style={{ left: s * COIN_LEFT, width: s * COIN_SIZE, height: s * COIN_SIZE, opacity: 0 }} />
        </div>
        <img
          ref={coinBack}
          className="coin"
          src={COIN}
          alt=""
          style={{ left: s * COIN_LEFT, top: s * COIN_TOP, width: s * COIN_SIZE, height: s * COIN_SIZE, opacity: 0 }}
        />
      </div>
      <Slogan s={s} top={0} style={{ opacity: 0 }} ref={slogan} />
    </div>
  );
}
