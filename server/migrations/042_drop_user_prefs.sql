-- The date range is kept only in each browser again (041 kept a per-user
-- copy on the server). Nothing reads or writes this table any more.
DROP TABLE IF EXISTS user_prefs;
