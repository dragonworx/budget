-- Each person's own app preferences, kept on the server so they survive a
-- browser losing its local storage (cleared site data, Safari's storage
-- eviction, a new device). One row per user per preference; the API
-- validates each key's value (server/lib/api/prefs.dart). A preference, not
-- shared data: never audited, broadcast or synced to devices (not in the
-- `powersync` publication). Additive and idempotent.
CREATE TABLE IF NOT EXISTS user_prefs (
  user_id    UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  key        TEXT NOT NULL,
  value      JSONB NOT NULL,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY (user_id, key),
  CONSTRAINT user_prefs_key_ck CHECK (key ~ '^[A-Za-z][A-Za-z0-9]{0,63}$')
);
