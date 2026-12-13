/**
 * Applies pending database migrations and exits.
 * Usage: bun run db:migrate            (uses BUDGIE_DATABASE_URL, or the dev default)
 */
import { loadConfig } from '../src/server/config.ts';
import { latestSchemaVersion, migrate, openDb } from '../src/server/db/pg.ts';

const config = loadConfig();
const db = openDb(config.databaseUrl, { max: 1 });
try {
  const applied = await migrate(db, (m) => console.log(m));
  console.log(applied.length ? `Database is at ${latestSchemaVersion()}.` : `Database already at ${latestSchemaVersion()}.`);
} catch (e) {
  console.error('Migration failed:', e instanceof Error ? e.message : e);
  process.exitCode = 1;
} finally {
  await db.close();
}
