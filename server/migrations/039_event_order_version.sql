-- event_order is maintained as a side-effect of transaction
-- create/delete/reorder/move/split/trim. Those writes must not bump
-- streams.version, or a later stream-settings PATCH that still holds
-- the pre-transaction version is rejected as a false "version conflict"
-- ("Changed by someone else"). Reorder is already last-write-wins
-- (PATCH .../reorder-events is not versioned). Settings fields
-- (name, colour, seed, threshold, formulas, currency_scale) still bump
-- version as before.
-- Subtracting a missing key is a no-op, so other tables that share
-- this function are unchanged.

CREATE OR REPLACE FUNCTION budget_bump_version() RETURNS trigger AS $$
BEGIN
  IF (to_jsonb(NEW) - 'version' - 'updated_at' - 'updated_by' - 'created_by' - 'event_order')
     IS DISTINCT FROM
     (to_jsonb(OLD) - 'version' - 'updated_at' - 'updated_by' - 'created_by' - 'event_order') THEN
    NEW.version := OLD.version + 1;
    NEW.updated_at := now();
  END IF;
  RETURN NEW;
END $$ LANGUAGE plpgsql;
