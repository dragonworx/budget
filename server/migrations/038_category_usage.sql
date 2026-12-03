-- Track how often a user assigns a category to a transaction, per stream.
-- Incremented on create (and on edit when the category changes). Seeded
-- from existing events (created_by, else the stream owner) so the pills
-- row has a useful order on first deploy. The reserved Sync category
-- and sync events are left out.

CREATE TABLE IF NOT EXISTS category_usage (
  user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  stream_id uuid NOT NULL REFERENCES streams(id) ON DELETE CASCADE,
  category_id uuid NOT NULL REFERENCES categories(id) ON DELETE CASCADE,
  use_count integer NOT NULL DEFAULT 0
    CHECK (use_count >= 0),
  last_used_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (user_id, stream_id, category_id)
);

CREATE INDEX IF NOT EXISTS category_usage_user_stream_rank_idx
  ON category_usage (user_id, stream_id, use_count DESC, last_used_at DESC);

INSERT INTO category_usage (user_id, stream_id, category_id, use_count, last_used_at)
SELECT u.id,
       e.stream_id,
       e.category_id,
       count(*)::integer,
       max(e.updated_at)
  FROM events e
  JOIN streams s ON s.id = e.stream_id
  JOIN categories c ON c.id = e.category_id
  JOIN users u ON u.id = COALESCE(e.created_by, s.owner_id)
 WHERE e.kind IS DISTINCT FROM 'sync'
   AND lower(btrim(c.name)) <> 'sync'
 GROUP BY u.id, e.stream_id, e.category_id
ON CONFLICT (user_id, stream_id, category_id) DO NOTHING;
