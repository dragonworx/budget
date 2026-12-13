/**
 * Development services: Postgres and the PowerSync Service in Docker.
 *
 *   bun run infra:up      start (or create) them, migrate, wait until healthy
 *   bun run infra:down    stop them (data is kept)
 *   bun run infra:reset   delete all local data and start fresh
 *   bun run infra:logs    follow their logs
 *   bun run infra:status  show what is running
 *
 * PowerSync starts after the migrations, because it replicates the tables the
 * migrations create.
 */
import { join } from 'node:path';
import { loadConfig } from '../src/server/config.ts';
import { migrate, openDb } from '../src/server/db/pg.ts';

const COMPOSE = ['docker', 'compose', '-f', join(import.meta.dir, '../infra/compose.dev.yml')];

async function sh(args: string[], opts: { quiet?: boolean } = {}): Promise<{ code: number; out: string }> {
  const p = Bun.spawn(args, { stdout: opts.quiet ? 'pipe' : 'inherit', stderr: opts.quiet ? 'pipe' : 'inherit' });
  const out = opts.quiet ? await new Response(p.stdout).text() : '';
  const code = await p.exited;
  return { code, out };
}

async function must(args: string[]): Promise<void> {
  const { code } = await sh(args);
  if (code !== 0) {
    console.error(`\n✕ ${args.join(' ')} failed (exit ${code})`);
    process.exit(code);
  }
}

async function waitFor(what: string, check: () => Promise<boolean>, timeoutMs = 90_000): Promise<void> {
  const t0 = Date.now();
  process.stdout.write(`… waiting for ${what}`);
  while (Date.now() - t0 < timeoutMs) {
    if (await check().catch(() => false)) {
      console.log(` ✓ (${((Date.now() - t0) / 1000).toFixed(1)}s)`);
      return;
    }
    process.stdout.write('.');
    await Bun.sleep(1000);
  }
  console.error(`\n✕ ${what} did not become ready within ${timeoutMs / 1000}s. See \`bun run infra:logs\`.`);
  process.exit(1);
}

async function up(): Promise<void> {
  const docker = await sh(['docker', 'info', '--format', '{{.ServerVersion}}'], { quiet: true });
  if (docker.code !== 0) {
    console.error('✕ Docker is not running. Start Docker Desktop (or the Docker daemon) and try again.');
    process.exit(1);
  }
  await must([...COMPOSE, 'up', '-d', '--wait', 'postgres']);

  // Process env does not see .env when this script is run directly, but Bun loads it for us.
  const dev = loadConfig({ ...process.env, APP_ENV: 'development' });
  const test = loadConfig({ ...process.env, APP_ENV: 'test' });

  const admin = openDb(dev.databaseUrl, { max: 1 });
  await waitFor('Postgres', async () => (await admin`SELECT 1 AS ok`).length === 1);
  const testDb = new URL(test.databaseUrl).pathname.slice(1);
  const [exists] = await admin`SELECT 1 FROM pg_database WHERE datname = ${testDb}`;
  if (!exists) {
    await admin.unsafe(`CREATE DATABASE "${testDb.replace(/"/g, '')}"`);
    console.log(`✓ created test database ${testDb}`);
  }
  const applied = await migrate(admin, (m) => console.log(`✓ ${m}`));
  if (applied.length === 0) console.log('✓ database schema is up to date');
  await admin.close();

  await must([...COMPOSE, 'up', '-d', 'powersync']);
  await waitFor('PowerSync', async () => (await fetch(`${dev.powersyncUrl}/probes/liveness`, { signal: AbortSignal.timeout(2000) })).ok);
  console.log(`\nReady. Postgres: ${dev.databaseUrl.replace(/\/\/[^@]*@/, '//…@')}  PowerSync: ${dev.powersyncUrl}`);
  console.log('Start the app with `bun run dev`.');
}

const command = process.argv[2] ?? 'up';
switch (command) {
  case 'up':
    await up();
    break;
  case 'down':
    await must([...COMPOSE, 'stop']);
    break;
  case 'reset':
    await must([...COMPOSE, 'down', '--volumes', '--remove-orphans']);
    await up();
    break;
  case 'logs':
    await must([...COMPOSE, 'logs', '--follow', '--tail', '100']);
    break;
  case 'status':
    await must([...COMPOSE, 'ps']);
    break;
  default:
    console.error(`Unknown command "${command}". Use up, down, reset, logs or status.`);
    process.exit(1);
}
