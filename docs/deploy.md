# Deploying Budgie

Budgie runs on one server with Docker Compose, behind the server's Caddy, which
terminates TLS. Pushing to `main` deploys it
([.github/workflows/deploy.yml](../.github/workflows/deploy.yml)).

| Service | What it is |
| --- | --- |
| `postgres` | Postgres 17, the source of truth, with logical replication on |
| `db-setup` | One-shot on every deploy: PowerSync's database roles and storage database |
| `snapshot` | One-shot on every deploy: a `pg_dump` into `./backups` before the app migrates |
| `app` | The Bun server and web client (image `budget-app`). Runs migrations on start. Published on `127.0.0.1:8081` only |
| `powersync` | The PowerSync Service with Budgie's sync rules built in (image `budget-powersync`). Not published: devices reach it through the app at `/powersync` |

The compose file is [deploy/vps/docker-compose.yml](../deploy/vps/docker-compose.yml);
on the server it lives in `/opt/apps/budgie` with its settings in `.env`.

## First-time setup

1. **Google sign-in.** In Google Cloud Console → APIs & Services → Credentials,
   use an OAuth 2.0 client of type *Web application* and add
   `https://budget.fresneldigital.com` to *Authorised JavaScript origins*.
   No redirect URIs are needed. The client ID goes in `GOOGLE_CLIENT_ID`.
2. **Settings on the server.**
   ```bash
   sudo mkdir -p /opt/apps/budgie && cd /opt/apps/budgie
   # copy deploy/vps/.env.example here as .env, then fill it in
   sudo chmod 600 .env
   ```
   Generate each secret and password with `openssl rand -hex 32`, and put your
   own address in `ADMIN_EMAILS`.
3. **Registry access.** The server pulls the images from GitHub's registry. If the
   packages are private, sign in once with a token that can read packages:
   `docker login ghcr.io -u <github user>` (the login the Flutter version used works).
4. **Caddy.** Use [deploy/vps/Caddyfile.snippet](../deploy/vps/Caddyfile.snippet).
   The upstream (`127.0.0.1:8081`) is the same as the Flutter version's, so an
   existing site block keeps working; make sure it has `flush_interval -1`, which
   sync streams need.
5. **GitHub secrets** (Settings → Secrets and variables → Actions): `VPS_HOST`,
   `VPS_USER`, `VPS_SSH_KEY`, optionally `VPS_PORT` (default 22), and `PROD_URL`
   (`https://budget.fresneldigital.com`; without it the post-deploy health check is skipped).

## Switching over from the Flutter version

The new stack (`budgie`, in `/opt/apps/budgie`) shares no containers or volumes
with the old one (`budget`, in `/opt/apps/budget`), and the old data is not
migrated. Both listen on `127.0.0.1:8081`, so stop the old one first; until you
do, the new deploy fails at that step and the old site keeps running.

```bash
cd /opt/apps/budget && docker compose down     # keeps the old data volume (budget_pgdata)
```

Then push to `main`, or run the workflow by hand (Actions → Deploy production → Run workflow).

To go back: `cd /opt/apps/budgie && docker compose down`, then
`cd /opt/apps/budget && docker compose up -d`. Once you no longer need the old
data, `docker volume rm budget_pgdata` removes it for good.

## What a deploy does

1. **check**: typecheck, all tests against a throwaway Postgres, client build.
2. **build**: both images, pushed to `ghcr.io/<owner>/budget-app` and
   `budget-powersync`, tagged `latest` and with the commit SHA. Both come from the
   same commit, so the sync rules always match the schema.
3. **deploy**: copies the compose file to the server, then
   `docker compose pull && docker compose up -d`. Compose starts things in order:
   Postgres → `db-setup` and `snapshot` → the app (migrations) → PowerSync.
4. **health check**: waits until `${PROD_URL}/api/health` reports this commit's
   version with the database and sync service up.

The app restarts in a few seconds. Devices keep working offline meanwhile and
upload their changes when it's back.

## Day to day

Run these in `/opt/apps/budgie`.

| Task | Command |
| --- | --- |
| Status | `docker compose ps` |
| Logs | `docker compose logs -f app powersync` (each container keeps 5 × 10 MB) |
| Health | `curl -s https://budget.fresneldigital.com/api/health` |
| Roll back the app | set `IMAGE_TAG=<commit sha>` in `.env`, then `docker compose up -d` |
| Back to the latest | remove `IMAGE_TAG` from `.env`, then `docker compose pull && docker compose up -d` |

Migrations only go forward: rolling the app back past a migration also needs the
database snapshot from before it (below).

### Backups

- **In the app**: everyone can download their own streams in Settings → Backup.
  Administrators can also back up and restore everything. A restore replaces data
  (it never merges) and first keeps a copy of what it replaces in the `app-data`
  volume (`/app/data/backups` in the container).
- **Database snapshots**: every deploy writes `backups/budgie-<UTC time>.dump`
  (custom `pg_dump` format, readable by root only) and keeps the newest
  `KEEP_SNAPSHOTS` (default 14). Copy them off the server if you want them to
  survive it.

### Restoring a database snapshot

This puts the whole database back as it was at the snapshot, for example after
a bad migration. People who signed in after the snapshot must sign in again.

```bash
cd /opt/apps/budgie
docker compose stop app powersync
docker compose exec -T postgres pg_restore -U budgie -d budgie \
  --clean --if-exists --single-transaction --exit-on-error < backups/budgie-<time>.dump
docker compose exec -T postgres psql -U budgie -d budgie -v ON_ERROR_STOP=1 <<'SQL'
UPDATE app_state SET data_epoch = data_epoch + 1, restored_at = now();
SELECT pg_drop_replication_slot(slot_name) FROM pg_replication_slots WHERE slot_name LIKE 'powersync%';
DROP DATABASE powersync_storage;
SQL
docker compose up -d
```

Bumping `data_epoch` makes devices discard changes they made offline against the
newer data. Dropping the replication slot and PowerSync's storage makes PowerSync
read everything again (`db-setup` recreates the storage database on `up`).

### Changing secrets

| Secret | How |
| --- | --- |
| `SESSION_SECRET` | Edit `.env`, `docker compose up -d`. Everyone is signed out |
| `POWERSYNC_*_PASSWORD` | Edit `.env`, `docker compose up -d`: `db-setup` applies the new passwords, then PowerSync restarts with them |
| `POSTGRES_PASSWORD` | Postgres only reads it when the volume is first created. Change it inside first: `docker compose exec postgres psql -U budgie -c "ALTER ROLE budgie PASSWORD '<new>'"`, then edit `.env` and `docker compose up -d` |

## When something's wrong

- **The app shows "Sync problem"**: `curl -s .../api/health` says whether the
  database and sync service are up; `docker compose logs powersync` says why not.
- **PowerSync can't connect to Postgres**: check `docker compose logs db-setup`,
  and that the `POWERSYNC_*_PASSWORD` values haven't changed since (re-run `docker compose up -d`).
- **`docker compose pull` is denied**: sign in to `ghcr.io` (step 3 above).
- **The deploy fails on port 8081**: something else (probably the Flutter version)
  is still using it.

## Trying the production stack on your own machine

Build the images locally and run the compose file from a scratch folder with
test settings (any `https` origin works; Google sign-in won't, but the rest does):

```bash
docker build -t budget-app:local --build-arg APP_VERSION=2.0.0+local .
docker build -t budget-powersync:local infra/powersync
mkdir -p /tmp/budgie-prod && cp deploy/vps/docker-compose.yml /tmp/budgie-prod/
cd /tmp/budgie-prod   # write a .env with the required settings, plus:
                      #   IMAGE_PREFIX=budget  IMAGE_TAG=local  APP_PORT=8091
docker compose -p budgie-local up -d
curl -s http://127.0.0.1:8091/api/health
docker compose -p budgie-local down -v   # remove it, data included
```
