-- Title-case newly created category names (user-typed, import, and the
-- events_category_sync path that maps a legacy event name to a category).
-- Existing category rows are left unchanged.

CREATE OR REPLACE FUNCTION title_case_category_word(word TEXT)
RETURNS TEXT
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
  i INT;
  ch TEXT;
  cap BOOLEAN := TRUE;
  out TEXT := '';
BEGIN
  IF word IS NULL OR word = '' THEN
    RETURN word;
  END IF;
  -- A word that already has an uppercase letter is left untouched.
  FOR i IN 1..char_length(word) LOOP
    ch := substr(word, i, 1);
    IF ch <> lower(ch) THEN
      RETURN word;
    END IF;
  END LOOP;
  FOR i IN 1..char_length(word) LOOP
    ch := substr(word, i, 1);
    IF cap AND ch <> upper(ch) THEN
      out := out || upper(ch);
      cap := FALSE;
    ELSE
      out := out || ch;
      cap := (ch = '-' OR ch = '/');
    END IF;
  END LOOP;
  RETURN out;
END;
$$;

CREATE OR REPLACE FUNCTION normalize_category_name(raw TEXT)
RETURNS TEXT
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
  s TEXT;
  word TEXT;
  out TEXT := '';
  first BOOLEAN := TRUE;
BEGIN
  IF raw IS NULL THEN
    RETURN '';
  END IF;
  s := btrim(regexp_replace(raw, '\s+', ' ', 'g'));
  IF s = '' THEN
    RETURN s;
  END IF;
  FOREACH word IN ARRAY string_to_array(s, ' ') LOOP
    IF NOT first THEN
      out := out || ' ';
    END IF;
    first := FALSE;
    out := out || title_case_category_word(word);
  END LOOP;
  RETURN out;
END;
$$;

-- An event's category belongs to its stream; a write that only sets name
-- (legacy clients, import, transfer mirroring) maps to the stream's
-- category of that name, creating it when missing. New names are
-- Title Cased; a case-insensitive match still reuses an existing row.
CREATE OR REPLACE FUNCTION events_category_sync() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
  nm TEXT;
  cid UUID;
  cname TEXT;
  cstream UUID;
  n INTEGER;
BEGIN
  IF NEW.category_id IS NOT NULL AND (TG_OP = 'INSERT'
      OR NEW.category_id IS DISTINCT FROM OLD.category_id
      OR NEW.stream_id IS DISTINCT FROM OLD.stream_id) THEN
    SELECT stream_id, name INTO cstream, cname
      FROM categories WHERE id = NEW.category_id;
    IF cstream IS NULL OR cstream <> NEW.stream_id THEN
      RAISE EXCEPTION 'category % is not in stream %', NEW.category_id, NEW.stream_id
        USING ERRCODE = '23503';
    END IF;
    NEW.name := cname;
    RETURN NEW;
  END IF;
  IF TG_OP = 'INSERT' OR NEW.category_id IS NULL
      OR NEW.name IS DISTINCT FROM OLD.name THEN
    nm := COALESCE(NULLIF(normalize_category_name(NEW.name), ''), 'Untitled');
    SELECT id, name INTO cid, cname FROM categories
      WHERE stream_id = NEW.stream_id AND lower(name) = lower(nm);
    IF cid IS NULL THEN
      SELECT count(*) INTO n FROM categories WHERE stream_id = NEW.stream_id;
      INSERT INTO categories (stream_id, name, color)
        VALUES (NEW.stream_id, nm,
                COALESCE(upper(NEW.color), budget_lane_color(n)))
        RETURNING id, name INTO cid, cname;
    END IF;
    NEW.category_id := cid;
    NEW.name := cname;
  END IF;
  RETURN NEW;
END;
$$;
