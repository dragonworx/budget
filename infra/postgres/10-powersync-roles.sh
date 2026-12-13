#!/bin/sh
# Runs once, when the Postgres data directory is first initialised.
# Creates the two roles the PowerSync Service needs, plus its bucket-storage database.
# The app's own migrations grant the replication role read access to the synced tables
# and create the `powersync` publication.
set -eu

: "${POWERSYNC_SOURCE_PASSWORD:?POWERSYNC_SOURCE_PASSWORD is required}"
: "${POWERSYNC_STORAGE_PASSWORD:?POWERSYNC_STORAGE_PASSWORD is required}"

psql -v ON_ERROR_STOP=1 \
  --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" \
  -v source_pw="$POWERSYNC_SOURCE_PASSWORD" \
  -v storage_pw="$POWERSYNC_STORAGE_PASSWORD" <<'EOSQL'
-- Replication (source) role: logical replication plus SELECT on the synced tables only.
CREATE ROLE powersync_role WITH REPLICATION LOGIN PASSWORD :'source_pw';
-- Bucket storage role: owns a separate database that PowerSync manages itself.
CREATE ROLE powersync_storage_user WITH LOGIN PASSWORD :'storage_pw';
CREATE DATABASE powersync_storage OWNER powersync_storage_user;
EOSQL
