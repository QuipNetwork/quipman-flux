#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# Restores the newest dump from Storj into the new, empty data directory. The stock entrypoint
# runs it only on an empty data directory and against its temporary server, which listens on the
# socket only, so the API cannot connect before the restore is finished.
#
# Fails CLOSED: only a restore that finishes, or ALLOW_EMPTY_RESTORE=1 on a first deploy, writes
# quipman-restore-ok into the data directory, and entrypoint.sh starts nothing without it. "No
# dump" and "cannot read the bucket" are both refusals, so they never need telling apart.
set -Eeuo pipefail

ok=$PGDATA/quipman-restore-ok
reason=$PGDATA/quipman-restore-failed
log() { echo "[restore] $*"; }
die() {
  log "FATAL: $*"
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >>"$reason" || true
  exit 1
}
trap 'die "unexpected error at line $LINENO"' ERR

if [ "${ALLOW_EMPTY_RESTORE:-0}" = 1 ]; then
  log "ALLOW_EMPTY_RESTORE=1: starting with an empty database, nothing restored"
  echo "empty, by ALLOW_EMPTY_RESTORE" >"$ok"
  exit 0
fi

# shellcheck source=lib/rclone-env.sh
. /usr/local/lib/quipman-rclone-env.sh
quipman_crypt_remote db db QUIPMAN_DB_S3 || die "the Storj key or passphrase for db/ is not set"

if ! listing=$(rclone lsf --files-only db: 2>&1); then
  die "could not list db/ in the bucket: $(printf %s "$listing" | grep -v 'Config file' | tail -n 3)"
fi
latest=$(printf '%s\n' "$listing" | grep -E '^quipman-[0-9]{8}T[0-9]{6}Z\.dump$' | sort | tail -n 1 || true)
[ -n "$latest" ] || die "db/ holds no dump. For a first deploy, set ALLOW_EMPTY_RESTORE=1 once"

log "restoring $latest"
# From template0: the image's PostGIS template already holds the extensions and the tiger schema
# that the dump creates, and pg_restore would stop at them.
psql -v ON_ERROR_STOP=1 -q -U "$POSTGRES_USER" -d postgres \
  -c "drop database \"$POSTGRES_DB\"" \
  -c "create database \"$POSTGRES_DB\" template template0"
rclone cat "db:$latest" | pg_restore --no-owner --exit-on-error -U "$POSTGRES_USER" -d "$POSTGRES_DB"

q() { psql -tA -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "$1" 2>/dev/null || echo "?"; }
migrations=$(q 'select count(*) from schema_migrations')
case "$migrations" in
  '' | '?' | 0) die "the restored database has no migrations recorded" ;;
esac
log "restored $latest: $migrations migrations, $(q 'select count(*) from links') links, $(q 'select count(*) from qpu_usage') QPU usage rows"
echo "$latest" >"$ok"
