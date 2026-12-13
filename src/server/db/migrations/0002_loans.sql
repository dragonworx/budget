-- Loans: a stream may hold one loan, a once-off debit of the amount borrowed on its start
-- date whose `loan` terms (LoanTerms v1, see src/shared/loan.ts) make the stream accrue
-- and charge interest. A reducing-balance loan may name one offset account: another of
-- its owner's streams whose balance reduces the amount interest is charged on.

ALTER TABLE events DROP CONSTRAINT events_kind_check;
ALTER TABLE events ADD CONSTRAINT events_kind_check CHECK (kind IN ('standard', 'transfer', 'sync', 'loan'));

ALTER TABLE events ADD COLUMN loan jsonb;
ALTER TABLE events ADD COLUMN offset_stream_id text REFERENCES streams (id) ON DELETE SET NULL;

ALTER TABLE events DROP CONSTRAINT events_kind_shape;
ALTER TABLE events ADD CONSTRAINT events_kind_shape CHECK (
  (kind = 'standard' AND to_stream_id IS NULL AND to_category_id IS NULL
     AND category_id <> stream_id || ':sync')
  OR (kind = 'transfer' AND to_stream_id IS NOT NULL AND to_category_id IS NOT NULL
     AND to_stream_id <> stream_id AND direction = 'debit'
     AND category_id <> stream_id || ':sync' AND to_category_id <> to_stream_id || ':sync')
  OR (kind = 'sync' AND to_stream_id IS NULL AND to_category_id IS NULL
     AND category_id = stream_id || ':sync' AND freq_rule = 'once' AND direction = 'credit')
  OR (kind = 'loan' AND to_stream_id IS NULL AND to_category_id IS NULL
     AND category_id <> stream_id || ':sync' AND freq_rule = 'once' AND direction = 'debit')
);

-- The terms go with loans only: a JSON object of schema version 1, of a sane size (the
-- server checks the rest before writing).
ALTER TABLE events ADD CONSTRAINT events_loan_shape CHECK (
  (kind = 'loan') = (loan IS NOT NULL)
  AND (loan IS NULL OR (jsonb_typeof(loan) = 'object' AND loan ->> 'v' = '1' AND octet_length(loan::text) <= 16384))
);

-- Offset accounts: reducing-balance loans only, and never the loan's own stream.
ALTER TABLE events ADD CONSTRAINT events_offset_shape CHECK (
  offset_stream_id IS NULL
  OR (kind = 'loan' AND offset_stream_id <> stream_id AND coalesce(loan ->> 'interestType', 'reducing') = 'reducing')
);

CREATE UNIQUE INDEX events_one_loan_per_stream ON events (stream_id) WHERE kind = 'loan';
CREATE INDEX events_offset_stream_idx ON events (offset_stream_id) WHERE offset_stream_id IS NOT NULL;

-- An offset account is one of the loan owner's own streams and holds no loan itself; a
-- stream that is some loan's offset account can't take a loan.
CREATE FUNCTION budgie_event_loan_check() RETURNS trigger
  LANGUAGE plpgsql
  AS $$
BEGIN
  IF NEW.offset_stream_id IS NOT NULL THEN
    IF NOT EXISTS (
      SELECT 1 FROM streams o JOIN streams s ON s.owner_id = o.owner_id
       WHERE o.id = NEW.offset_stream_id AND s.id = NEW.stream_id
    ) THEN
      RAISE EXCEPTION 'integrity:offset_owner:An offset account must be another of the loan owner’s own streams';
    END IF;
    IF EXISTS (SELECT 1 FROM events WHERE stream_id = NEW.offset_stream_id AND kind = 'loan' AND id <> NEW.id) THEN
      RAISE EXCEPTION 'integrity:offset_loan:That stream has a loan, so it can’t be an offset account';
    END IF;
  END IF;
  IF NEW.kind = 'loan' AND EXISTS (SELECT 1 FROM events WHERE offset_stream_id = NEW.stream_id AND id <> NEW.id) THEN
    RAISE EXCEPTION 'integrity:loan_on_offset:This stream is the offset account of a loan, so it can’t hold a loan itself';
  END IF;
  RETURN NEW;
END
$$;
CREATE TRIGGER events_loan_check BEFORE INSERT OR UPDATE OF kind, stream_id, offset_stream_id ON events
  FOR EACH ROW
  WHEN (NEW.kind = 'loan' OR NEW.offset_stream_id IS NOT NULL)
  EXECUTE FUNCTION budgie_event_loan_check();

-- A loan's drawdown happens once and is edited through the loan: no occurrence changes.
CREATE OR REPLACE FUNCTION budgie_exception_guard() RETURNS trigger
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
  IF e.kind = 'loan' THEN
    RAISE EXCEPTION 'integrity:exception_loan:A loan is changed through its terms, not per occurrence';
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
