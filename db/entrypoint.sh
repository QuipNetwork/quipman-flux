#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# Starts postgres only on a data directory whose restore finished, then hands over to the image's
# entrypoint. Runs as root, before postgres.
#
# The restore runs from /docker-entrypoint-initdb.d, which the stock entrypoint skips once
# PG_VERSION exists, and initdb writes PG_VERSION before any init script runs. So a restore that
# failed, crashed or was killed would leave a directory that a plain restart serves as an empty
# or partial database. restore-on-empty.sh therefore writes quipman-restore-ok into the data
# directory as its last step, and a data directory without it is emptied and restored again,
# after a wait that doubles up to 30 minutes. A Storj outage during a host move ends by itself
# once Storj answers, and an empty database is never served.
#
# Escape hatch, from the Flux spec because a refusing container has no shell: ALLOW_EMPTY_RESTORE=1
# makes the next initialisation start empty. Remove it once the app serves.
set -euo pipefail

pgdata=${PGDATA:-/var/lib/postgresql/18/docker}
attempts_file=/var/lib/postgresql/.quipman-restore-attempts

if [ -s "$pgdata/PG_VERSION" ] && [ ! -e "$pgdata/quipman-restore-ok" ]; then
  echo "[entrypoint] the data directory holds an unfinished restore:" >&2
  sed 's/^/[entrypoint]   /' "$pgdata/quipman-restore-failed" >&2 2>/dev/null \
    || echo "[entrypoint]   (no reason recorded: the restore was killed or crashed)" >&2
  date -u +%Y-%m-%dT%H:%M:%SZ >>"$attempts_file"
  attempts=$(grep -c . "$attempts_file")
  if [ "${ALLOW_EMPTY_RESTORE:-0}" = 1 ]; then
    echo "[entrypoint] ALLOW_EMPTY_RESTORE=1: initialising again, empty" >&2
  else
    base=${QUIPMAN_RESTORE_RETRY_BASE_S:-60}
    delay=$((base << (attempts > 5 ? 5 : attempts - 1)))
    [ "$delay" -le $((base * 30)) ] || delay=$((base * 30))
    echo "[entrypoint] restoring again in ${delay}s (attempt $((attempts + 1))). An empty database is never started." >&2
    sleep "$delay"
  fi
  find "$pgdata" -mindepth 1 -delete
elif [ -e "$pgdata/quipman-restore-ok" ]; then
  rm -f "$attempts_file"
fi

exec docker-entrypoint.sh "$@"
