/**
 * Production build of the web client: bundles src/client/index.html into dist/client, with
 * every script, stylesheet and file it references under /assets/ with a content hash (the
 * server caches those for a year). Also records the hashes of index.html's inline scripts,
 * so the server's Content-Security-Policy allows exactly those scripts.
 *
 *   bun run build
 */
import { createHash } from 'node:crypto';
import { readdir, rm } from 'node:fs/promises';
import { basename, join, relative, resolve } from 'node:path';

const root = resolve(import.meta.dir, '..');
const outdir = join(root, 'dist', 'client');
const assets = join(outdir, 'assets');
const started = performance.now();

function fail(message: string): never {
  console.error(`Build failed: ${message}`);
  process.exit(1);
}

await rm(outdir, { recursive: true, force: true });

// Everything is built into assets/ and index.html moved up afterwards: Bun writes chunk
// imports as publicPath + file name, so the files must sit directly under publicPath.
const result = await Bun.build({
  entrypoints: [join(root, 'src/client/index.html')],
  outdir: assets,
  target: 'browser',
  minify: true,
  sourcemap: 'linked',
  splitting: true,
  // Absolute URLs: index.html is also served for nested routes such as /s/<id>.
  publicPath: '/assets/',
  naming: { entry: '[name].[ext]', chunk: '[name]-[hash].[ext]', asset: '[name]-[hash].[ext]' },
  define: { 'process.env.NODE_ENV': JSON.stringify('production') },
});

if (!result.success) {
  for (const log of result.logs) console.error(log);
  fail('see the messages above');
}
for (const log of result.logs) console.warn(log);

// Bun 1.3 with code splitting can point index.html's module script at a different chunk than
// the entry (they share a name): point it at the one entry-point script.
const entries = result.outputs.filter((o) => o.kind === 'entry-point' && o.path.endsWith('.js'));
if (entries.length !== 1 || !entries[0]) fail(`expected one entry-point script, found ${entries.length}`);
let html = await Bun.file(join(assets, 'index.html')).text();
const moduleScripts = html.match(/<script\b[^>]*\btype="module"[^>]*>/g) ?? [];
if (moduleScripts.length !== 1) fail(`expected one module script in index.html, found ${moduleScripts.length}`);
html = html.replace(/(<script\b[^>]*\btype="module"[^>]*\bsrc=")[^"]*(")/, `$1/assets/${basename(entries[0].path)}$2`);
await Bun.write(join(outdir, 'index.html'), html);
await rm(join(assets, 'index.html'));

// Every /assets/ URL in index.html and every absolute import between chunks must name a built file.
const built = new Set((await readdir(assets)).map((f) => `/assets/${f}`));
const missing = new Set<string>();
for (const [, url = ''] of html.matchAll(/(?:src|href)="(\/assets\/[^"?#]+)"/g)) if (!built.has(url)) missing.add(`index.html → ${url}`);
for (const file of built) {
  if (!file.endsWith('.js')) continue;
  const code = await Bun.file(join(outdir, file)).text();
  for (const [, url = ''] of code.matchAll(/(?:\bfrom\s*|\bimport\s*\(\s*|\bimport\s*)["'](\/[^"']+)["']/g)) {
    if (!built.has(url)) missing.add(`${file} → ${url}`);
  }
}
if (missing.size) fail(`references to files that were not built:\n  ${[...missing].join('\n  ')}`);

// The inline scripts (theme before first paint, the boot progress card) are allowed by hash.
if (/<[a-z][^>]*\son[a-z]+\s*=/i.test(html.replace(/<script\b[\s\S]*?<\/script>/gi, ''))) {
  fail('index.html has an inline event handler (onclick=…), which the Content-Security-Policy blocks. Use addEventListener.');
}
const scriptHashes = [...html.matchAll(/<script\b([^>]*)>([\s\S]*?)<\/script>/gi)]
  .filter(([, attrs = '']) => !/\bsrc\s*=/i.test(attrs))
  .map(([, , body = '']) => `'sha256-${createHash('sha256').update(body, 'utf8').digest('base64')}'`);
await Bun.write(join(outdir, 'csp.json'), JSON.stringify({ scriptHashes }, null, 2));

let bytes = 0;
for (const o of result.outputs) {
  if (o.kind === 'sourcemap') continue;
  bytes += o.size;
  console.log(`  ${relative(outdir, o.path).replace(/^assets\/index\.html$/, 'index.html').padEnd(48)} ${(o.size / 1024).toFixed(1).padStart(8)} KB`);
}
console.log(`  ${scriptHashes.length} inline scripts allowed by hash (csp.json)`);
console.log(`Built the client into ${relative(root, outdir)}/ (${(bytes / 1024).toFixed(0)} KB without source maps) in ${Math.round(performance.now() - started)} ms`);
