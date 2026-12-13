-- Budgie schema, version 1.
--
-- Postgres is the source of truth. The PowerSync Service replicates the synced tables
-- (publication `powersync`, see infra/powersync/sync-config.yaml) into each device's SQLite
-- database; devices upload their changes through the app's write endpoint, which applies
-- them here. Every integrity rule that matters lives in this schema, so no write path
-- (uploads, REST, restore) can bypass it.
--
-- Conventions
--   ids        text. Random UUIDs, or derived ids for rows with a natural key:
--                stream member  <stream_id>:<user_id>
--                Sync category  <stream_id>:sync
--                exception      <event_id>:<YYYY-MM-DD>
--   money      bigint cents. Amounts up to $100M, balances up to ±$1B.
--   dates      date (calendar days, no time zone).
--   actor      transaction-local setting budgie.user_id, read by the stamping triggers.

-- ── Helpers ──────────────────────────────────────────────────────────────────

CREATE FUNCTION budgie_is_uuid(v text) RETURNS boolean
  LANGUAGE sql IMMUTABLE PARALLEL SAFE
  AS $$ SELECT v ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' $$;

CREATE FUNCTION budgie_actor() RETURNS text
  LANGUAGE sql STABLE
  AS $$ SELECT NULLIF(current_setting('budgie.user_id', true), '') $$;

CREATE FUNCTION budgie_flag(flag text) RETURNS boolean
  LANGUAGE sql STABLE
  AS $$ SELECT COALESCE(current_setting('budgie.' || flag, true), '') = 'on' $$;

-- Weekly days are ISO weekdays 1..7, monthly days are 1..31; other rules take none.
CREATE FUNCTION budgie_valid_days(rule text, days jsonb) RETURNS boolean
  LANGUAGE sql IMMUTABLE
  AS $$
    SELECT CASE
      WHEN jsonb_typeof(days) IS DISTINCT FROM 'array' THEN false
      WHEN jsonb_array_length(days) > 31 THEN false
      WHEN rule = 'weekly' THEN NOT EXISTS (
        SELECT 1 FROM jsonb_array_elements(days) AS d(v)
         WHERE jsonb_typeof(d.v) <> 'number' OR d.v::text !~ '^[1-7]$')
      WHEN rule = 'monthly' THEN NOT EXISTS (
        SELECT 1 FROM jsonb_array_elements(days) AS d(v)
         WHERE jsonb_typeof(d.v) <> 'number' OR d.v::text !~ '^([1-9]|[12][0-9]|3[01])$')
      ELSE jsonb_array_length(days) = 0
    END
  $$;

-- created_* / updated_* are always set here, never trusted from clients.
CREATE FUNCTION budgie_stamp() RETURNS trigger
  LANGUAGE plpgsql
  AS $$
BEGIN
  IF budgie_flag('restoring') THEN
    RETURN NEW;
  END IF;
  IF TG_OP = 'INSERT' THEN
    NEW.created_at := now();
    NEW.created_by := budgie_actor();
  ELSE
    NEW.created_at := OLD.created_at;
    NEW.created_by := OLD.created_by;
  END IF;
  NEW.updated_at := now();
  NEW.updated_by := budgie_actor();
  RETURN NEW;
END
$$;

-- ── Accounts ─────────────────────────────────────────────────────────────────

CREATE TABLE users (
  id            text PRIMARY KEY CHECK (budgie_is_uuid(id)),
  google_sub    text UNIQUE CHECK (char_length(google_sub) <= 255),
  email         text NOT NULL CHECK (email = lower(email) AND email ~ '^[^@\s]+@[^@\s]+$' AND char_length(email) <= 254),
  name          text CHECK (char_length(name) <= 200),
  picture_url   text CHECK (char_length(picture_url) <= 2000),
  is_admin      boolean NOT NULL DEFAULT false,
  disabled      boolean NOT NULL DEFAULT false,
  created_at    timestamptz NOT NULL DEFAULT now(),
  last_login_at timestamptz
);
CREATE UNIQUE INDEX users_email_key ON users (email);

CREATE TABLE sessions (
  token_hash   text PRIMARY KEY CHECK (token_hash ~ '^[0-9a-f]{64}$'),
  user_id      text NOT NULL REFERENCES users (id) ON DELETE CASCADE,
  is_dev       boolean NOT NULL DEFAULT false,
  user_agent   text CHECK (char_length(user_agent) <= 400),
  created_at   timestamptz NOT NULL DEFAULT now(),
  last_seen_at timestamptz NOT NULL DEFAULT now(),
  expires_at   timestamptz NOT NULL
);
CREATE INDEX sessions_user_idx ON sessions (user_id);
CREATE INDEX sessions_expiry_idx ON sessions (expires_at);

-- Who may sign in besides admins: exact addresses or whole domains (@example.com).
CREATE TABLE allowed_emails (
  pattern    text PRIMARY KEY CHECK (pattern = lower(pattern) AND pattern ~ '^([^@\s]+@[^@\s]+\.[^@\s]+|@[^@\s]+\.[^@\s]+)$'),
  added_by   text REFERENCES users (id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

-- Signing keys for the JWTs that devices present to the PowerSync Service.
CREATE TABLE server_keys (
  kid         text PRIMARY KEY,
  alg         text NOT NULL,
  private_jwk jsonb NOT NULL,
  public_jwk  jsonb NOT NULL,
  created_at  timestamptz NOT NULL DEFAULT now(),
  retired_at  timestamptz
);

-- One row. data_epoch increases when an administrator restores a full backup, so devices can
-- discard offline changes that were made against the data the restore replaced.
CREATE TABLE app_state (
  id          text PRIMARY KEY CHECK (id = 'global'),
  data_epoch  integer NOT NULL DEFAULT 1 CHECK (data_epoch >= 1),
  restored_at timestamptz
);
INSERT INTO app_state (id) VALUES ('global');

-- ── Streams and members ──────────────────────────────────────────────────────

CREATE TABLE streams (
  id          text PRIMARY KEY CHECK (budgie_is_uuid(id)),
  owner_id    text NOT NULL REFERENCES users (id) ON DELETE CASCADE,
  name        text NOT NULL CHECK (char_length(name) BETWEEN 1 AND 60 AND name = btrim(name) AND name !~ '[[:cntrl:]]'),
  color       text NOT NULL CHECK (color ~ '^#[0-9A-F]{6}$'),
  seed_date   date NOT NULL CHECK (seed_date BETWEEN DATE '1900-01-01' AND DATE '2199-12-31'),
  seed_cents  bigint NOT NULL CHECK (seed_cents BETWEEN -100000000000 AND 100000000000),
  alert_cents bigint NOT NULL DEFAULT 0 CHECK (alert_cents BETWEEN -100000000000 AND 100000000000),
  created_at  timestamptz NOT NULL DEFAULT now(),
  updated_at  timestamptz NOT NULL DEFAULT now(),
  created_by  text,
  updated_by  text
);
CREATE UNIQUE INDEX streams_owner_name_key ON streams (owner_id, lower(name));

-- Everyone who can open a stream, the owner included. `position` is that person's own order
-- of streams on their home screen. member_* copy the person's profile for display.
CREATE TABLE stream_members (
  id             text PRIMARY KEY,
  stream_id      text NOT NULL REFERENCES streams (id) ON DELETE CASCADE,
  user_id        text NOT NULL REFERENCES users (id) ON DELETE CASCADE,
  role           text NOT NULL CHECK (role IN ('owner', 'editor', 'viewer')),
  position       integer NOT NULL DEFAULT 0 CHECK (position BETWEEN -1000000 AND 1000000),
  member_email   text NOT NULL DEFAULT '',
  member_name    text,
  member_picture text,
  created_at     timestamptz NOT NULL DEFAULT now(),
  updated_at     timestamptz NOT NULL DEFAULT now(),
  created_by     text,
  updated_by     text,
  CONSTRAINT stream_members_id_shape CHECK (id = stream_id || ':' || user_id),
  CONSTRAINT stream_members_pair_key UNIQUE (stream_id, user_id)
);
CREATE INDEX stream_members_user_idx ON stream_members (user_id);
CREATE UNIQUE INDEX stream_members_one_owner ON stream_members (stream_id) WHERE role = 'owner';

CREATE TABLE invites (
  id          text PRIMARY KEY CHECK (budgie_is_uuid(id)),
  stream_id   text NOT NULL REFERENCES streams (id) ON DELETE CASCADE,
  email       text NOT NULL CHECK (email = lower(email) AND email ~ '^[^@\s]+@[^@\s]+$'),
  role        text NOT NULL CHECK (role IN ('editor', 'viewer')),
  token_hash  text NOT NULL UNIQUE CHECK (token_hash ~ '^[0-9a-f]{64}$'),
  status      text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'accepted', 'revoked')),
  created_by  text REFERENCES users (id) ON DELETE SET NULL,
  created_at  timestamptz NOT NULL DEFAULT now(),
  expires_at  timestamptz NOT NULL,
  accepted_by text REFERENCES users (id) ON DELETE SET NULL,
  accepted_at timestamptz,
  revoked_at  timestamptz
);
CREATE INDEX invites_stream_idx ON invites (stream_id);
CREATE INDEX invites_pending_email_idx ON invites (email) WHERE status = 'pending';

-- ── Categories ───────────────────────────────────────────────────────────────

-- Two levels at most. Transactions sit on leaves only. Every stream has one system
-- category, "Sync", which holds its balance syncs and cannot be renamed or removed.
CREATE TABLE categories (
  id         text PRIMARY KEY,
  stream_id  text NOT NULL REFERENCES streams (id) ON DELETE CASCADE,
  parent_id  text,
  name       text NOT NULL CHECK (char_length(name) BETWEEN 1 AND 60 AND name = btrim(name) AND name !~ '[[:cntrl:]]'),
  color      text NOT NULL CHECK (color ~ '^#[0-9A-F]{6}$'),
  hidden     boolean NOT NULL DEFAULT false,
  position   integer NOT NULL DEFAULT 0 CHECK (position BETWEEN -1000000 AND 1000000),
  system     boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  created_by text,
  updated_by text,
  CONSTRAINT categories_id_stream_key UNIQUE (id, stream_id),
  CONSTRAINT categories_parent_fk FOREIGN KEY (parent_id, stream_id)
    REFERENCES categories (id, stream_id) ON DELETE CASCADE DEFERRABLE INITIALLY DEFERRED,
  CONSTRAINT categories_not_own_parent CHECK (parent_id IS NULL OR parent_id <> id),
  CONSTRAINT categories_system_shape CHECK (
    (system AND id = stream_id || ':sync' AND parent_id IS NULL AND name = 'Sync' AND NOT hidden)
    OR (NOT system AND budgie_is_uuid(id))
  )
);
CREATE UNIQUE INDEX categories_sibling_name_key ON categories (stream_id, COALESCE(parent_id, ''), lower(name));
CREATE INDEX categories_parent_idx ON categories (parent_id) WHERE parent_id IS NOT NULL;

-- ── Transactions (events) ────────────────────────────────────────────────────

-- standard  money in (credit) or out (debit) of one stream
-- transfer  money leaving stream_id into to_stream_id: one row, two streams; direction is 'debit'
-- sync      pins the stream's balance to amount_cents at the START of its day; one per stream per day
CREATE TABLE events (
  id             text PRIMARY KEY CHECK (budgie_is_uuid(id)),
  stream_id      text NOT NULL REFERENCES streams (id) ON DELETE CASCADE,
  kind           text NOT NULL CHECK (kind IN ('standard', 'transfer', 'sync')),
  category_id    text NOT NULL,
  label          text CHECK (label IS NULL OR (char_length(label) BETWEEN 1 AND 80 AND label = btrim(label) AND label !~ '[[:cntrl:]]')),
  direction      text NOT NULL CHECK (direction IN ('credit', 'debit')),
  amount_cents   bigint NOT NULL,
  start_date     date NOT NULL CHECK (start_date BETWEEN DATE '1900-01-01' AND DATE '2199-12-31'),
  freq_rule      text NOT NULL CHECK (freq_rule IN ('once', 'daily', 'weekly', 'monthly', 'yearly')),
  freq_interval  integer NOT NULL DEFAULT 1 CHECK (freq_interval BETWEEN 1 AND 999),
  freq_days      jsonb NOT NULL DEFAULT '[]'::jsonb,
  end_mode       text NOT NULL DEFAULT 'never' CHECK (end_mode IN ('never', 'until', 'count')),
  end_date       date,
  end_count      integer,
  enabled        boolean NOT NULL DEFAULT true,
  to_stream_id   text REFERENCES streams (id),
  to_category_id text,
  position       double precision NOT NULL DEFAULT 0 CHECK (position BETWEEN -1e12 AND 1e12),
  created_at     timestamptz NOT NULL DEFAULT now(),
  updated_at     timestamptz NOT NULL DEFAULT now(),
  created_by     text,
  updated_by     text,
  CONSTRAINT events_category_fk FOREIGN KEY (category_id, stream_id)
    REFERENCES categories (id, stream_id) DEFERRABLE INITIALLY DEFERRED,
  CONSTRAINT events_to_category_fk FOREIGN KEY (to_category_id, to_stream_id)
    REFERENCES categories (id, stream_id) DEFERRABLE INITIALLY DEFERRED,
  CONSTRAINT events_days_valid CHECK (budgie_valid_days(freq_rule, freq_days)),
  CONSTRAINT events_end_shape CHECK (
    (end_mode = 'never' AND end_date IS NULL AND end_count IS NULL)
    OR (end_mode = 'until' AND end_date IS NOT NULL AND end_count IS NULL
        AND end_date >= start_date AND end_date <= DATE '2199-12-31')
    OR (end_mode = 'count' AND end_count BETWEEN 1 AND 10000 AND end_date IS NULL)
  ),
  CONSTRAINT events_once_shape CHECK (
    freq_rule <> 'once' OR (freq_interval = 1 AND end_mode = 'never')
  ),
  CONSTRAINT events_amount_range CHECK (
    (kind = 'sync' AND amount_cents BETWEEN -100000000000 AND 100000000000)
    OR (kind <> 'sync' AND amount_cents BETWEEN 1 AND 10000000000)
  ),
  CONSTRAINT events_kind_shape CHECK (
    (kind = 'standard' AND to_stream_id IS NULL AND to_category_id IS NULL
       AND category_id <> stream_id || ':sync')
    OR (kind = 'transfer' AND to_stream_id IS NOT NULL AND to_category_id IS NOT NULL
       AND to_stream_id <> stream_id AND direction = 'debit'
       AND category_id <> stream_id || ':sync' AND to_category_id <> to_stream_id || ':sync')
    OR (kind = 'sync' AND to_stream_id IS NULL AND to_category_id IS NULL
       AND category_id = stream_id || ':sync' AND freq_rule = 'once' AND direction = 'credit')
  )
);
CREATE INDEX events_stream_idx ON events (stream_id);
CREATE INDEX events_to_stream_idx ON events (to_stream_id) WHERE to_stream_id IS NOT NULL;
CREATE INDEX events_category_idx ON events (category_id);
CREATE INDEX events_to_category_idx ON events (to_category_id) WHERE to_category_id IS NOT NULL;
CREATE UNIQUE INDEX events_one_sync_per_day ON events (stream_id, start_date) WHERE kind = 'sync';

-- Per-occurrence changes: skip one occurrence, or replace its amount (and, for standard
-- transactions, its direction). stream_id / to_stream_id copy the event's, for syncing.
CREATE TABLE event_exceptions (
  id           text PRIMARY KEY,
  event_id     text NOT NULL REFERENCES events (id) ON DELETE CASCADE,
  date         date NOT NULL,
  skip         boolean NOT NULL DEFAULT false,
  amount_cents bigint,
  direction    text CHECK (direction IN ('credit', 'debit')),
  stream_id    text NOT NULL DEFAULT '',
  to_stream_id text,
  created_at   timestamptz NOT NULL DEFAULT now(),
  updated_at   timestamptz NOT NULL DEFAULT now(),
  created_by   text,
  updated_by   text,
  CONSTRAINT event_exceptions_shape CHECK (
    (skip AND amount_cents IS NULL AND direction IS NULL)
    OR (NOT skip AND amount_cents BETWEEN 1 AND 10000000000)
  ),
  CONSTRAINT event_exceptions_event_date_key UNIQUE (event_id, date)
);
CREATE INDEX event_exceptions_stream_idx ON event_exceptions (stream_id);
CREATE INDEX event_exceptions_to_stream_idx ON event_exceptions (to_stream_id) WHERE to_stream_id IS NOT NULL;

-- The streams at the other end of a stream's transfers, with the name and colour to show for
-- them: members of a stream may not have access to the stream a transfer comes from. Derived
-- by triggers from events and streams; never written by clients.
CREATE TABLE stream_peers (
  id        text PRIMARY KEY,
  stream_id text NOT NULL REFERENCES streams (id) ON DELETE CASCADE,
  peer_id   text NOT NULL REFERENCES streams (id) ON DELETE CASCADE,
  name      text NOT NULL,
  color     text NOT NULL,
  CONSTRAINT stream_peers_id_shape CHECK (id = stream_id || ':' || peer_id AND stream_id <> peer_id)
);
CREATE INDEX stream_peers_stream_idx ON stream_peers (stream_id);
CREATE INDEX stream_peers_peer_idx ON stream_peers (peer_id);

-- ── Bookkeeping (server only, never synced) ──────────────────────────────────

CREATE TABLE audit_log (
  id        bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  at        timestamptz NOT NULL DEFAULT now(),
  user_id   text,
  stream_id text,
  entity    text NOT NULL,
  action    text NOT NULL,
  entity_id text,
  detail    jsonb
);
CREATE INDEX audit_log_stream_idx ON audit_log (stream_id, at DESC);
CREATE INDEX audit_log_at_idx ON audit_log (at);

-- Uploaded changes the server refused or could not apply, kept for diagnosis and recovery.
CREATE TABLE rejected_writes (
  id       bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  at       timestamptz NOT NULL DEFAULT now(),
  user_id  text,
  code     text NOT NULL,
  message  text NOT NULL,
  op_index integer,
  payload  jsonb NOT NULL
);
CREATE INDEX rejected_writes_at_idx ON rejected_writes (at);

-- ── Triggers: stamping ───────────────────────────────────────────────────────

CREATE TRIGGER streams_stamp_ins BEFORE INSERT ON streams
  FOR EACH ROW EXECUTE FUNCTION budgie_stamp();
CREATE TRIGGER streams_stamp_upd BEFORE UPDATE ON streams
  FOR EACH ROW WHEN (OLD.* IS DISTINCT FROM NEW.*) EXECUTE FUNCTION budgie_stamp();
CREATE TRIGGER stream_members_stamp_ins BEFORE INSERT ON stream_members
  FOR EACH ROW EXECUTE FUNCTION budgie_stamp();
CREATE TRIGGER stream_members_stamp_upd BEFORE UPDATE ON stream_members
  FOR EACH ROW WHEN (OLD.* IS DISTINCT FROM NEW.*) EXECUTE FUNCTION budgie_stamp();
CREATE TRIGGER categories_stamp_ins BEFORE INSERT ON categories
  FOR EACH ROW EXECUTE FUNCTION budgie_stamp();
CREATE TRIGGER categories_stamp_upd BEFORE UPDATE ON categories
  FOR EACH ROW WHEN (OLD.* IS DISTINCT FROM NEW.*) EXECUTE FUNCTION budgie_stamp();
CREATE TRIGGER events_stamp_ins BEFORE INSERT ON events
  FOR EACH ROW EXECUTE FUNCTION budgie_stamp();
CREATE TRIGGER events_stamp_upd BEFORE UPDATE ON events
  FOR EACH ROW WHEN (OLD.* IS DISTINCT FROM NEW.*) EXECUTE FUNCTION budgie_stamp();
CREATE TRIGGER event_exceptions_stamp_ins BEFORE INSERT ON event_exceptions
  FOR EACH ROW EXECUTE FUNCTION budgie_stamp();
CREATE TRIGGER event_exceptions_stamp_upd BEFORE UPDATE ON event_exceptions
  FOR EACH ROW WHEN (OLD.* IS DISTINCT FROM NEW.*) EXECUTE FUNCTION budgie_stamp();

-- ── Triggers: audit ──────────────────────────────────────────────────────────

CREATE FUNCTION budgie_audit() RETURNS trigger
  LANGUAGE plpgsql
  AS $$
DECLARE
  j jsonb;
  changed text[];
BEGIN
  IF budgie_flag('restoring') THEN
    RETURN NULL;
  END IF;
  IF TG_OP = 'DELETE' THEN
    j := to_jsonb(OLD);
  ELSE
    j := to_jsonb(NEW);
  END IF;
  IF TG_OP = 'UPDATE' THEN
    SELECT array_agg(k ORDER BY k) INTO changed
      FROM jsonb_object_keys(j) AS k
     WHERE k NOT IN ('updated_at', 'updated_by')
       AND (to_jsonb(OLD) -> k) IS DISTINCT FROM (j -> k);
    IF changed IS NULL THEN
      RETURN NULL;
    END IF;
  END IF;
  INSERT INTO audit_log (user_id, stream_id, entity, action, entity_id, detail)
  VALUES (
    budgie_actor(),
    CASE WHEN TG_TABLE_NAME = 'streams' THEN j ->> 'id' ELSE j ->> 'stream_id' END,
    TG_TABLE_NAME,
    lower(TG_OP),
    j ->> 'id',
    CASE WHEN TG_OP = 'UPDATE' THEN jsonb_build_object('changed', to_jsonb(changed)) END
  );
  RETURN NULL;
END
$$;

CREATE TRIGGER streams_audit AFTER INSERT OR UPDATE OR DELETE ON streams
  FOR EACH ROW EXECUTE FUNCTION budgie_audit();
CREATE TRIGGER stream_members_audit AFTER INSERT OR UPDATE OR DELETE ON stream_members
  FOR EACH ROW EXECUTE FUNCTION budgie_audit();
CREATE TRIGGER categories_audit AFTER INSERT OR UPDATE OR DELETE ON categories
  FOR EACH ROW EXECUTE FUNCTION budgie_audit();
CREATE TRIGGER events_audit AFTER INSERT OR UPDATE OR DELETE ON events
  FOR EACH ROW EXECUTE FUNCTION budgie_audit();
CREATE TRIGGER event_exceptions_audit AFTER INSERT OR UPDATE OR DELETE ON event_exceptions
  FOR EACH ROW EXECUTE FUNCTION budgie_audit();

-- ── Triggers: streams ────────────────────────────────────────────────────────

CREATE FUNCTION budgie_stream_guard() RETURNS trigger
  LANGUAGE plpgsql
  AS $$
BEGIN
  IF NEW.owner_id IS DISTINCT FROM OLD.owner_id THEN
    RAISE EXCEPTION 'integrity:owner_immutable:A stream''s owner can''t be changed';
  END IF;
  RETURN NEW;
END
$$;
CREATE TRIGGER streams_guard BEFORE UPDATE OF owner_id ON streams
  FOR EACH ROW EXECUTE FUNCTION budgie_stream_guard();

-- A new stream gets its owner's membership and its Sync category.
CREATE FUNCTION budgie_stream_created() RETURNS trigger
  LANGUAGE plpgsql
  AS $$
BEGIN
  IF budgie_flag('restoring') THEN
    RETURN NULL;
  END IF;
  INSERT INTO stream_members (id, stream_id, user_id, role, position)
  VALUES (
    NEW.id || ':' || NEW.owner_id, NEW.id, NEW.owner_id, 'owner',
    COALESCE((SELECT max(position) + 1 FROM stream_members WHERE user_id = NEW.owner_id), 0)
  )
  ON CONFLICT (id) DO NOTHING;
  INSERT INTO categories (id, stream_id, name, color, position, system)
  VALUES (NEW.id || ':sync', NEW.id, 'Sync', '#5AA9A3', -1, true)
  ON CONFLICT (id) DO NOTHING;
  RETURN NULL;
END
$$;
CREATE TRIGGER streams_created AFTER INSERT ON streams
  FOR EACH ROW EXECUTE FUNCTION budgie_stream_created();

-- Deleting a stream keeps the other side of its transfers: they become plain transactions
-- in the surviving stream, so other streams' balances never change behind anyone's back.
CREATE FUNCTION budgie_stream_deleting() RETURNS trigger
  LANGUAGE plpgsql
  AS $$
BEGIN
  IF budgie_flag('restoring') THEN
    RETURN OLD;
  END IF;
  UPDATE events
     SET kind = 'standard', to_stream_id = NULL, to_category_id = NULL
   WHERE to_stream_id = OLD.id;
  UPDATE events
     SET kind = 'standard', stream_id = to_stream_id, category_id = to_category_id,
         direction = 'credit', to_stream_id = NULL, to_category_id = NULL
   WHERE stream_id = OLD.id AND kind = 'transfer';
  RETURN OLD;
END
$$;
CREATE TRIGGER streams_deleting BEFORE DELETE ON streams
  FOR EACH ROW EXECUTE FUNCTION budgie_stream_deleting();

-- ── Triggers: members ────────────────────────────────────────────────────────

CREATE FUNCTION budgie_member_guard() RETURNS trigger
  LANGUAGE plpgsql
  AS $$
DECLARE
  owner text;
  u users%ROWTYPE;
BEGIN
  IF TG_OP = 'UPDATE' AND (NEW.stream_id IS DISTINCT FROM OLD.stream_id OR NEW.user_id IS DISTINCT FROM OLD.user_id) THEN
    RAISE EXCEPTION 'integrity:member_immutable:A membership can''t be moved';
  END IF;
  SELECT owner_id INTO owner FROM streams WHERE id = NEW.stream_id;
  IF FOUND AND ((NEW.role = 'owner') <> (NEW.user_id = owner)) THEN
    RAISE EXCEPTION 'integrity:member_owner:Only the stream''s owner has the owner role';
  END IF;
  SELECT * INTO u FROM users WHERE id = NEW.user_id;
  IF FOUND THEN
    NEW.member_email := u.email;
    NEW.member_name := u.name;
    NEW.member_picture := u.picture_url;
  END IF;
  RETURN NEW;
END
$$;
CREATE TRIGGER stream_members_guard BEFORE INSERT OR UPDATE ON stream_members
  FOR EACH ROW EXECUTE FUNCTION budgie_member_guard();

-- Keep the copied profile in step with the person's account.
CREATE FUNCTION budgie_user_profile_changed() RETURNS trigger
  LANGUAGE plpgsql
  AS $$
BEGIN
  UPDATE stream_members
     SET member_email = NEW.email, member_name = NEW.name, member_picture = NEW.picture_url
   WHERE user_id = NEW.id;
  RETURN NULL;
END
$$;
CREATE TRIGGER users_profile_changed AFTER UPDATE OF email, name, picture_url ON users
  FOR EACH ROW
  WHEN (OLD.email IS DISTINCT FROM NEW.email OR OLD.name IS DISTINCT FROM NEW.name OR OLD.picture_url IS DISTINCT FROM NEW.picture_url)
  EXECUTE FUNCTION budgie_user_profile_changed();

-- ── Triggers: categories ─────────────────────────────────────────────────────

CREATE FUNCTION budgie_category_guard() RETURNS trigger
  LANGUAGE plpgsql
  AS $$
BEGIN
  IF TG_OP = 'UPDATE' THEN
    IF NEW.stream_id IS DISTINCT FROM OLD.stream_id THEN
      RAISE EXCEPTION 'integrity:category_immutable:A category can''t move to another stream';
    END IF;
    IF OLD.system AND (NEW.name, NEW.parent_id, NEW.hidden, NEW.system) IS DISTINCT FROM (OLD.name, OLD.parent_id, OLD.hidden, OLD.system) THEN
      RAISE EXCEPTION 'integrity:category_system:The Sync category can''t be renamed, nested or hidden';
    END IF;
    IF NEW.system AND NOT OLD.system THEN
      RAISE EXCEPTION 'integrity:category_system:Only the Sync category is a system category';
    END IF;
  ELSIF TG_OP = 'DELETE' THEN
    -- Allowed only as part of deleting the whole stream.
    IF OLD.system AND EXISTS (SELECT 1 FROM streams WHERE id = OLD.stream_id) THEN
      RAISE EXCEPTION 'integrity:category_system:The Sync category can''t be deleted';
    END IF;
    RETURN OLD;
  END IF;
  RETURN NEW;
END
$$;
CREATE TRIGGER categories_guard BEFORE UPDATE OR DELETE ON categories
  FOR EACH ROW EXECUTE FUNCTION budgie_category_guard();

-- Checked at commit, so a transaction may reshape the tree in any order.
CREATE FUNCTION budgie_category_tree_check() RETURNS trigger
  LANGUAGE plpgsql
  AS $$
DECLARE
  c categories%ROWTYPE;
  p categories%ROWTYPE;
BEGIN
  SELECT * INTO c FROM categories WHERE id = NEW.id;
  IF NOT FOUND OR c.parent_id IS NULL THEN
    RETURN NULL;
  END IF;
  SELECT * INTO p FROM categories WHERE id = c.parent_id;
  IF NOT FOUND THEN
    RETURN NULL; -- the foreign key reports this
  END IF;
  IF p.system THEN
    RAISE EXCEPTION 'integrity:category_system:The Sync category can''t have subcategories';
  END IF;
  IF p.parent_id IS NOT NULL OR EXISTS (SELECT 1 FROM categories WHERE parent_id = c.id) THEN
    RAISE EXCEPTION 'integrity:category_depth:Categories can be nested one level deep only';
  END IF;
  IF EXISTS (SELECT 1 FROM events WHERE category_id = p.id OR to_category_id = p.id) THEN
    RAISE EXCEPTION 'integrity:category_not_leaf:“%” has transactions, so it can''t hold subcategories. Move its transactions into a subcategory first.', p.name;
  END IF;
  RETURN NULL;
END
$$;
CREATE CONSTRAINT TRIGGER categories_tree_check
  AFTER INSERT OR UPDATE OF parent_id ON categories
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW EXECUTE FUNCTION budgie_category_tree_check();

-- ── Triggers: events ─────────────────────────────────────────────────────────

-- Transactions sit on leaf categories only (checked at commit).
CREATE FUNCTION budgie_event_leaf_check() RETURNS trigger
  LANGUAGE plpgsql
  AS $$
DECLARE
  e events%ROWTYPE;
  group_name text;
BEGIN
  SELECT * INTO e FROM events WHERE id = NEW.id;
  IF NOT FOUND THEN
    RETURN NULL;
  END IF;
  SELECT name INTO group_name FROM categories c
   WHERE c.id IN (e.category_id, e.to_category_id)
     AND EXISTS (SELECT 1 FROM categories k WHERE k.parent_id = c.id)
   LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'integrity:category_not_leaf:“%” is a group of categories: pick one of its subcategories', group_name;
  END IF;
  RETURN NULL;
END
$$;
CREATE CONSTRAINT TRIGGER events_leaf_check
  AFTER INSERT OR UPDATE OF category_id, to_category_id ON events
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW EXECUTE FUNCTION budgie_event_leaf_check();

-- Exceptions follow their event between streams.
CREATE FUNCTION budgie_event_moved() RETURNS trigger
  LANGUAGE plpgsql
  AS $$
BEGIN
  UPDATE event_exceptions
     SET stream_id = NEW.stream_id, to_stream_id = NEW.to_stream_id
   WHERE event_id = NEW.id;
  RETURN NULL;
END
$$;
CREATE TRIGGER events_moved AFTER UPDATE OF stream_id, to_stream_id ON events
  FOR EACH ROW
  WHEN (OLD.stream_id IS DISTINCT FROM NEW.stream_id OR OLD.to_stream_id IS DISTINCT FROM NEW.to_stream_id)
  EXECUTE FUNCTION budgie_event_moved();

-- Keeps stream_peers in step with the transfers between two streams. The advisory lock
-- serialises concurrent changes to the same pair, so the existence check never misses a
-- transfer another transaction just added or removed.
CREATE FUNCTION budgie_refresh_peers(a text, b text) RETURNS void
  LANGUAGE plpgsql
  AS $$
BEGIN
  IF a IS NULL OR b IS NULL OR a = b THEN
    RETURN;
  END IF;
  PERFORM pg_advisory_xact_lock(727372002, hashtext(least(a, b) || '|' || greatest(a, b)));
  IF EXISTS (
    SELECT 1 FROM events
     WHERE kind = 'transfer'
       AND ((stream_id = a AND to_stream_id = b) OR (stream_id = b AND to_stream_id = a))
  ) THEN
    INSERT INTO stream_peers (id, stream_id, peer_id, name, color)
    SELECT a || ':' || b, a, b, s.name, s.color FROM streams s WHERE s.id = b
    ON CONFLICT (id) DO NOTHING;
    INSERT INTO stream_peers (id, stream_id, peer_id, name, color)
    SELECT b || ':' || a, b, a, s.name, s.color FROM streams s WHERE s.id = a
    ON CONFLICT (id) DO NOTHING;
  ELSE
    DELETE FROM stream_peers WHERE id IN (a || ':' || b, b || ':' || a);
  END IF;
END
$$;

CREATE FUNCTION budgie_event_peers() RETURNS trigger
  LANGUAGE plpgsql
  AS $$
BEGIN
  IF TG_OP IN ('UPDATE', 'DELETE') AND OLD.kind = 'transfer' THEN
    PERFORM budgie_refresh_peers(OLD.stream_id, OLD.to_stream_id);
  END IF;
  IF TG_OP IN ('INSERT', 'UPDATE') AND NEW.kind = 'transfer' THEN
    PERFORM budgie_refresh_peers(NEW.stream_id, NEW.to_stream_id);
  END IF;
  RETURN NULL;
END
$$;
CREATE TRIGGER events_peers AFTER INSERT OR DELETE OR UPDATE OF kind, stream_id, to_stream_id ON events
  FOR EACH ROW EXECUTE FUNCTION budgie_event_peers();

CREATE FUNCTION budgie_stream_relabelled() RETURNS trigger
  LANGUAGE plpgsql
  AS $$
BEGIN
  UPDATE stream_peers SET name = NEW.name, color = NEW.color WHERE peer_id = NEW.id;
  RETURN NULL;
END
$$;
CREATE TRIGGER streams_relabelled AFTER UPDATE OF name, color ON streams
  FOR EACH ROW
  WHEN (OLD.name IS DISTINCT FROM NEW.name OR OLD.color IS DISTINCT FROM NEW.color)
  EXECUTE FUNCTION budgie_stream_relabelled();

-- ── Triggers: exceptions ─────────────────────────────────────────────────────

CREATE FUNCTION budgie_exception_guard() RETURNS trigger
  LANGUAGE plpgsql
  AS $$
DECLARE
  e events%ROWTYPE;
BEGIN
  IF NEW.id <> NEW.event_id || ':' || to_char(NEW.date, 'YYYY-MM-DD') THEN
    RAISE EXCEPTION 'integrity:exception_id:An occurrence change must be identified by its transaction and date';
  END IF;
  SELECT * INTO e FROM events WHERE id = NEW.event_id;
  IF NOT FOUND THEN
    RETURN NEW; -- the foreign key reports this
  END IF;
  IF e.kind = 'sync' THEN
    RAISE EXCEPTION 'integrity:exception_sync:A balance sync has a single occurrence: edit or disable it instead';
  END IF;
  IF e.kind = 'transfer' AND NEW.direction IS NOT NULL THEN
    RAISE EXCEPTION 'integrity:exception_direction:A transfer occurrence can change its amount, not its direction';
  END IF;
  IF NEW.date < e.start_date THEN
    RAISE EXCEPTION 'integrity:exception_date:That date is before the transaction starts';
  END IF;
  NEW.stream_id := e.stream_id;
  NEW.to_stream_id := e.to_stream_id;
  RETURN NEW;
END
$$;
CREATE TRIGGER event_exceptions_guard BEFORE INSERT OR UPDATE ON event_exceptions
  FOR EACH ROW EXECUTE FUNCTION budgie_exception_guard();

-- ── Replication to devices ───────────────────────────────────────────────────

CREATE PUBLICATION powersync FOR TABLE streams, stream_members, categories, events, event_exceptions, stream_peers, app_state;

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'powersync_role') THEN
    GRANT USAGE ON SCHEMA public TO powersync_role;
    GRANT SELECT ON streams, stream_members, categories, events, event_exceptions, stream_peers, app_state TO powersync_role;
  END IF;
END
$$;
