-- PowerSync device sync (docs/powersync.md).
--
-- 1. Signing keys for the short-lived tokens devices present to the PowerSync
--    Service. The API creates the first key on start; every replica signs with
--    the one active key, and the service fetches the public halves from
--    GET /api/powersync/jwks. A retired key stays published for two days.
CREATE TABLE IF NOT EXISTS powersync_keys (
  kid TEXT PRIMARY KEY,
  alg TEXT NOT NULL CHECK (alg = 'RS256'),
  private_jwk JSONB NOT NULL,
  public_jwk JSONB NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  retired_at TIMESTAMPTZ
);

-- At most one active (signing) key.
CREATE UNIQUE INDEX IF NOT EXISTS powersync_keys_one_active
  ON powersync_keys ((true)) WHERE retired_at IS NULL;

-- 2. What the PowerSync Service may replicate: the tables
--    powersync/sync-config.yaml reads. Never users, sessions, invites or the
--    audit log. Creating a publication works at any wal_level; replication
--    itself needs wal_level=logical. SET TABLE also repairs a publication left
--    without tables (e.g. after a test dropped and recreated the schema).
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'powersync') THEN
    ALTER PUBLICATION powersync SET TABLE
      streams, stream_shares, categories, events, skipped_occurrences,
      occurrence_overrides, scenarios, variables, stream_views;
  ELSE
    CREATE PUBLICATION powersync FOR TABLE
      streams, stream_shares, categories, events, skipped_occurrences,
      occurrence_overrides, scenarios, variables, stream_views;
  END IF;
END
$$;
