# Budgie

*Tweet your budget right.* Plan each money stream's balance over time: an account,
a card or a savings goal, with its recurring income, bills, transfers between
streams, and balance syncs, shown as a timeline and a chart. Streams can be shared
with other people, and everything works offline and syncs when you're back online.

## How it fits together

```
 Browser (React)                     Server (Docker)
 ───────────────────────────         ─────────────────────────────────────────────
 SQLite on the device (OPFS)  ◀──▶  Bun app :8000 ──▶ Postgres 17 (source of truth)
  · reads are local and instant      · Google sign-in, sessions            ▲
  · writes queue offline,            · /api/sync/upload: validates each    │ logical
    upload when online                 device transaction, all or nothing  │ replication
                                     · /powersync/*: same-origin proxy ─▶ PowerSync Service
                                     · sharing, admin, backup/restore        (streams changes
                                     · serves the web client                  to devices)
```

- **Postgres** holds the data and enforces its rules: constraints, triggers and
  deferred checks keep balances, transfers and categories consistent whoever writes.
- **PowerSync** keeps a copy of each person's streams in their browser. The app
  only reads that local copy, so the timeline never waits for the network.
- **The Bun server** is the only thing exposed: it signs people in, checks every
  change a device uploads, and forwards sync traffic to PowerSync.

Why Postgres and not SQLite on the server: the PowerSync Service replicates from
Postgres, MongoDB, MySQL or SQL Server; SQLite is supported only on the client.
See [the PowerSync docs](https://docs.powersync.com/intro/powersync-overview).

## Run it locally

You need [Bun](https://bun.sh) 1.3.9 or later and Docker (Docker Desktop on a Mac).

```bash
bun install
bun run infra:up        # Postgres + PowerSync in Docker; applies migrations
bun run dev             # http://127.0.0.1:8000, with hot reload
```

Open http://127.0.0.1:8000 and choose **Continue as the developer**: in development
you can sign in without Google. To try the app with lots of data:

```bash
bun run db:seed-demo                      # ~25 years of history in a "Demo history" stream
bun run db:seed-demo --years 35 --email someone@example.com
```

No `.env` is needed: the defaults match `infra:up`. To change something, copy
[.env.example](.env.example) to `.env` (Bun loads it automatically).

## Scripts

| Command | What it does |
| --- | --- |
| `bun run dev` | Server and client with hot reload on 127.0.0.1:8000 |
| `bun run infra:up` / `infra:down` | Start (and migrate) or stop Postgres and PowerSync; data is kept |
| `bun run infra:reset` | Delete all local data and start fresh |
| `bun run infra:logs` / `infra:status` | Follow their logs / show what's running |
| `bun run db:migrate` | Apply pending migrations |
| `bun run db:seed-demo` | Add a stream with years of made-up history |
| `bun test` | All tests (server tests use the `budgie_test` database from `infra:up`) |
| `bun run typecheck` | TypeScript, no output |
| `bun run check` | Typecheck, then tests |
| `bun run build` | Build the client into `dist/client` for production |
| `bun run start` | Serve the built client in production mode (needs production settings) |

## Production

One app image and one PowerSync image, deployed with Docker Compose behind Caddy.
Pushing to `main` checks, builds and deploys: see [docs/deploy.md](docs/deploy.md).
Production refuses to start without Google sign-in, a session secret, an `https`
public origin and an administrator, and the developer sign-in cannot be turned on.

## Where things are

```
src/
  client/          React app
    app/           shell, session, sync status, theme
    pages/         home, stream, settings (incl. backup), admin, sign-in, invites
    stream/        timeline, chart, editors, categories, sharing
    sync/          local database schema, writes, upload queue
    ui/            buttons, menus, sheets, toasts, form fields
  server/          Bun server
    db/            connection pool, migrations (0001_init.sql is the whole schema)
    powersync/     JWT keys for devices, proxy to the PowerSync Service
    sync/          validation and application of uploaded changes
    services/      sharing and invites, admin, backup and restore
  shared/          used by both: balance engine, recurrence, money, dates, types
infra/             development Docker services; PowerSync config and sync rules
deploy/vps/        production compose file, settings template, Caddy snippet
scripts/           build, infra, migrate, demo data
tests/             server (against Postgres) and shared logic
public/            logo, icons, fonts
```

What's next: [docs/ROADMAP.md](docs/ROADMAP.md).
