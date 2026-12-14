# Device sync (PowerSync)

Each signed-in browser keeps a local SQLite copy of the data its user may see, kept current by a
self-hosted [PowerSync Service](https://docs.powersync.com/). This is the foundation for fast local
reads and offline viewing. Today it is **download-only**: the app still reads and writes through
the REST API as before, and nothing reads the local copy yet. The tooltip on the live dot shows its
state ("This device: up to date", "syncing…", "last synced 3 min ago").

```
browser (Flutter web)                      server
  DeviceSync ── GET /api/powersync/token ──> api: signs an RS256 token (sub = user id, 15 min)
     │                                        │  keys in Postgres (powersync_keys), public at
     │                                        │  /api/powersync/jwks
     └─ POST /powersync/sync/stream ───────> api: same-origin proxy (streams, no buffering)
          (Authorization: Token …)                └──> PowerSync Service :8080
                                                         ├─ checks the token against the JWKS
                                                         ├─ logical replication from Postgres
                                                         │   (publication `powersync`, role powersync_role)
                                                         └─ buckets in database powersync_storage
```

## What each person downloads

`powersync/sync-config.yaml` (Sync Streams, edition 3) decides:

| Stream | Rows |
|---|---|
| `owned_streams` | Streams I own, with their categories, events, skipped and overridden occurrences, scenarios and **every member's share row** |
| `shared_streams` | Streams shared with me, with the same children, but no other members' share rows |
| `my_data` | My own share rows, my variables, my saved timeline views |

Revoking a share removes the stream's rows from that person's device on their next sync.
The live end-to-end test (below) checks these rules.

## Code map

| Where | What |
|---|---|
| `server/migrations/040_powersync.sql` | `powersync_keys` table and the `powersync` publication (9 tables) |
| `server/lib/powersync/keys.dart` | Key creation (one per cluster, advisory lock), JWKS, token signing |
| `server/lib/powersync/api.dart` | `GET /api/powersync/token` (signed in), `GET /api/powersync/jwks` (public) |
| `server/lib/powersync/proxy.dart` | `/powersync/{sync/stream, sync/checkpoint-request, write-checkpoint2.json}` → service |
| `server/lib/powersync/provision.dart` | Run by `migrate`: `powersync_role` (replication, SELECT on published tables only), `powersync_storage_user` and its database |
| `powersync/` | Service config, sync config, production image |
| `client/lib/sync/` | Schema (mirrors the published columns), token source, `DeviceSync` lifecycle |
| `client/lib/state/sync_providers.dart` | Starts sync on sign-in, stops and **clears the local copy** on sign-out |
| `client/web/sqlite3.wasm`, `powersync_db.worker.js` | SQLite for the browser (from `dart run powersync:setup_web`) |

Device sync runs on the web build only. The API turns it on when `POWERSYNC_SERVICE_URL` is set;
otherwise the token route answers `{"enabled": false}` and devices stay off.

## Development

`make dev` does everything: Postgres starts with `wal_level=logical`, `migrate` creates the roles
and storage database, then the PowerSync Service starts on `127.0.0.1:8090` before the API. The
defaults live in `docker-compose.yml` and the Makefile; set `POWERSYNC_*` in `.env` only to change
them (see `.env.example`).

- Without sync: `make dev POWERSYNC=0`.
- Service logs: `make powersync-logs`.
- The service fetches the API's keys at `http://host.docker.internal:$API_PORT/api/powersync/jwks`.
  Docker Desktop (macOS, Windows) reaches an API bound to `127.0.0.1`. On Linux, bind the API to
  `0.0.0.0` (`API_HOST`) or point `POWERSYNC_JWKS_URI` somewhere the container can reach.
- The `:8000` dev proxy (`dev-proxy.js`) forwards `/powersync/*` to the API as well.

### Changing what syncs

A column added to a published table syncs automatically: add it to
`client/lib/sync/sync_schema.dart` too. For a new table:

1. A migration: `ALTER PUBLICATION powersync ADD TABLE new_table;`. The next `migrate` grants
   `powersync_role` SELECT on it.
2. Queries for it in `powersync/sync-config.yaml`. Name the table, never alias it: an alias
   renames the table the rows sync into (`FROM events e` would arrive as table `e`). The
   service logs a warning when that happens.
3. A `Table` in `client/lib/sync/sync_schema.dart` with the same columns (`id` is implicit;
   tables without one get it from their primary key in the sync config).

The service re-replicates when the sync config changes (restart it in development;
production gets the new image on deploy).

## Testing

```bash
# Unit and DB tests (proxy, config, keys, provisioning, routes):
cd server && TEST_DATABASE_URL=postgres://budget:budget@127.0.0.1:5432/budget_test dart test test/powersync_test.dart
cd client && flutter test test/sync

# Live end to end, against a running stack (make dev). Creates users *@pse2e.example in
# the API's database and deletes them afterwards; TEST_DATABASE_URL must be that database
# and SESSION_SECRET must match the API's (the dev default is used when unset).
cd server && TEST_DATABASE_URL=postgres://budget:budget@127.0.0.1:5432/budget \
  POWERSYNC_E2E_API=http://127.0.0.1:8080 dart test test/powersync_test.dart -n live
```

The live test creates a stream, an event, a skip, an override and a variable as one person, shares
the stream with two others, revokes one, and checks what each downloads through
`/powersync/sync/stream`. It also checks that missing and forged tokens are refused.

## Production (opt-in)

Deploys leave device sync **off**. Migration 040 still runs: it creates the key table and the
publication, which costs nothing until a replication slot reads it. To turn sync on, on the VPS
(`/opt/apps/budget`):

1. **Logical replication** (restarts Postgres for a few seconds; step 3 restarts the API too):

   ```bash
   docker compose exec db psql -U budget -d budget \
     -c "ALTER SYSTEM SET wal_level = 'logical'" \
     -c "ALTER SYSTEM SET max_slot_wal_keep_size = '2GB'"
   docker compose restart db
   docker compose exec db psql -U budget -d budget -c 'SHOW wal_level'   # logical
   ```

   `max_slot_wal_keep_size` caps the WAL kept for a stopped service, so it can never fill the disk.
   If the service falls that far behind, it replicates again from scratch.

2. **Settings**: add to `/opt/apps/budget/.env`:

   ```bash
   COMPOSE_PROFILES=powersync
   POWERSYNC_SERVICE_URL=http://powersync:8080
   POWERSYNC_SOURCE_PASSWORD=$(openssl rand -hex 24)    # paste the values, not the commands
   POWERSYNC_STORAGE_PASSWORD=$(openssl rand -hex 24)
   ```

3. **Start**: `docker compose pull && docker compose up -d`, or re-run the Deploy workflow.
   `migrate` creates the roles and the `powersync_storage` database. The `powersync` container
   starts (about 120 MB of memory when idle in testing), and the API replicas restart with
   sync on.

4. **Check**:
   - `docker compose logs powersync | grep -i activated` shows the replication stream started.
   - `curl -s https://<site>/api/powersync/jwks` lists one key.
   - In the app, the live dot's tooltip shows "This device: up to date".

Caddy (`deploy/Caddyfile`) already routes `/powersync/*` to the API and streams it unbuffered.
`sqlite3.wasm` and the worker are revalidated on each load, because their names don't change
between versions.

### Turning it off again

Remove the four lines from `.env`, then:

```bash
docker compose --profile powersync rm -sf powersync
docker compose up -d                       # API replicas restart with sync off
docker compose exec db psql -U budget -d budget -c \
  "SELECT pg_drop_replication_slot(slot_name) FROM pg_replication_slots WHERE slot_name LIKE 'powersync%'"
```

Dropping the slot releases the WAL it holds. Open tabs stop syncing at their next token request
and keep their local copy until their user signs out, which clears it.

### Rotating the signing key

```bash
docker compose exec db psql -U budget -d budget -c \
  "UPDATE powersync_keys SET retired_at = now() WHERE retired_at IS NULL"
docker compose restart api   # every replica: the first one up creates the new key
```

A retired key stays published for 2 days, so tokens it signed (15 minutes at most) keep working.
The service refetches the JWKS when a token names a key it doesn't know. A device's first
request with the new key may get a 401, and the SDK then retries with a fresh token.

## Next steps

- Read from the local copy (timeline, lists) for instant screens and offline viewing.
- Writes through an upload queue that replays into the existing API routes, so the
  authorization checks stay on the server.
- Native builds (iOS, Android, desktop) once the app ships there; the code is platform-neutral,
  only `deviceSyncEnabledProvider` limits it to the web.
