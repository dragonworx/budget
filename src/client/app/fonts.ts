/**
 * Brand fonts: Inter (text) and Manrope (headings), variable weight, Latin and
 * Latin Extended. They are registered with the FontFace API rather than CSS
 * @font-face so the CSS bundler never rewrites their descriptors, and served
 * from public/fonts (see the licences there). Latin Extended only downloads
 * when a page shows one of its characters.
 */

/** Bump when the files in public/fonts change. */
const VERSION = '5.2';

const LATIN =
  'U+0000-00FF, U+0131, U+0152-0153, U+02BB-02BC, U+02C6, U+02DA, U+02DC, U+0304, U+0308, U+0329, U+2000-206F, U+20AC, U+2122, U+2191, U+2193, U+2212, U+2215, U+FEFF, U+FFFD';
const LATIN_EXT =
  'U+0100-02BA, U+02BD-02C5, U+02C7-02CC, U+02CE-02D7, U+02DD-02FF, U+0304, U+0308, U+0329, U+1D00-1DBF, U+1E00-1E9F, U+1EF2-1EFF, U+2020, U+20A0-20AB, U+20AD-20C4, U+2113, U+2C60-2C7F, U+A720-A7FF';

interface Face {
  family: string;
  file: string;
  weight: string;
  unicodeRange: string;
  /** Wait for it before the first frame (the Latin faces every page uses). */
  essential: boolean;
}

const FACES: readonly Face[] = [
  { family: 'Inter Variable', file: 'inter-latin-wght-normal.woff2', weight: '100 900', unicodeRange: LATIN, essential: true },
  { family: 'Inter Variable', file: 'inter-latin-ext-wght-normal.woff2', weight: '100 900', unicodeRange: LATIN_EXT, essential: false },
  { family: 'Manrope Variable', file: 'manrope-latin-wght-normal.woff2', weight: '200 800', unicodeRange: LATIN, essential: true },
  { family: 'Manrope Variable', file: 'manrope-latin-ext-wght-normal.woff2', weight: '200 800', unicodeRange: LATIN_EXT, essential: false },
];

/**
 * Registers the faces and resolves when the essential ones have loaded. Never
 * rejects: if a file fails the system fonts named after them in the CSS stand in.
 */
export async function loadFonts(): Promise<void> {
  if (typeof FontFace === 'undefined' || !document.fonts) return;
  const essential: Promise<unknown>[] = [];
  for (const f of FACES) {
    const face = new FontFace(f.family, `url("/fonts/${f.file}?v=${VERSION}") format("woff2")`, {
      weight: f.weight,
      style: 'normal',
      display: 'swap',
      unicodeRange: f.unicodeRange,
    });
    document.fonts.add(face);
    if (f.essential) essential.push(face.load().catch(() => undefined));
  }
  await Promise.all(essential);
}
