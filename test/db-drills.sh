#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# Control arms for the db image: every way a restore can fail must refuse to serve an empty
# database, keep refusing across restarts, and recover by itself once the bucket is readable.
# Each case runs a scratch db container with Flux's restart policy on its own empty volume.
#
# usage: db-drills.sh   (on the rehearsal network; S3 settings from the environment:
#   DRILL_S3_ENV = a file of QUIPMAN_* lines with a key that can read db/, and
#   DRILL_STOP_S3 / DRILL_START_S3 = commands that take the store away and back, for the outage case,
#   DRILL_EMPTY_BUCKET = a bucket or bucket/path the key can read that holds no dump)
set -uo pipefail

image=${DB_IMAGE:-quipman-flux/db:rehearsal}
net=${NET:-tq-rehearsal}
work=$(mktemp -d)
pass=0
fail=0
mapfile -t s3 < <(grep -E '^QUIPMAN_' "${DRILL_S3_ENV:?}")

cleanup() {
  docker rm -f tq-drill-db >/dev/null 2>&1
  docker run --rm -v "$work:/w" alpine:3.22 rm -rf /w/vol >/dev/null 2>&1
  rm -rf "$work"
}
trap cleanup EXIT

start_db() { # extra env...
  local -a args=()
  local kv
  for kv in "$@"; do args+=(--env "$kv"); done
  docker rm -f tq-drill-db >/dev/null 2>&1
  mkdir -p "$work/vol"
  docker run -d --name tq-drill-db --network "$net" --restart always --memory=1g \
    --env POSTGRES_USER=quipman --env POSTGRES_DB=quipman --env POSTGRES_PASSWORD=drill \
    --env QUIPMAN_RESTORE_RETRY_BASE_S=2 "${args[@]}" -v "$work/vol:/var/lib/postgresql" "$image" >/dev/null
}
wipe() { docker rm -f tq-drill-db >/dev/null 2>&1; docker run --rm -v "$work:/w" alpine:3.22 rm -rf /w/vol; }
logs_have() { docker logs tq-drill-db 2>&1 | grep -qF -- "$1"; }
wait_for() { # seconds text
  for _ in $(seq "$1"); do logs_have "$2" && return 0; sleep 1; done
  return 1
}
serving() { docker exec tq-drill-db pg_isready -q -h 127.0.0.1 -U quipman -d quipman 2>/dev/null; }
links() { docker exec tq-drill-db psql -tA -h 127.0.0.1 -U quipman -d quipman -c 'select count(*) from links' 2>/dev/null; }
result() { # name ok?
  if [ "$2" = 0 ]; then echo "ok: $1"; pass=$((pass + 1)); else echo "FAIL: $1"; fail=$((fail + 1)); docker logs tq-drill-db 2>&1 | grep -E '^\[|FATAL' | tail -8 | sed 's/^/    /'; fi
}

refuses() { # name text-in-logs env...
  local name=$1 text=$2 rc=0
  shift 2
  wipe
  start_db "$@"
  wait_for 90 "$text" || rc=1
  wait_for 30 "attempt 3" || rc=1
  serving && rc=1
  result "$name: refuses, keeps refusing over restarts, never serves" "$rc"
}

# 1-3: the bucket cannot be read, or holds nothing
refuses "no key" "QUIPMAN_DB_S3 and QUIPMAN_BACKUP_PASSPHRASE must both be set" QUIPMAN_BACKUP_PASSPHRASE=x
refuses "wrong key" "could not list db/" "${s3[@]}" QUIPMAN_DB_S3=wrong:key
refuses "no dump" "db/ holds no dump" "${s3[@]}" "QUIPMAN_S3_BUCKET=${DRILL_EMPTY_BUCKET:-quipman-drill-empty}"

# 4: the escape hatch, on the volume the "no dump" case left
rc=0
docker rm -f tq-drill-db >/dev/null 2>&1
start_db "${s3[@]}" "QUIPMAN_S3_BUCKET=${DRILL_EMPTY_BUCKET:-quipman-drill-empty}" ALLOW_EMPTY_RESTORE=1
wait_for 90 "starting with an empty database" || rc=1
for _ in $(seq 60); do serving && break; sleep 1; done
serving || rc=1
[ -z "$(links)" ] || rc=1
result "escape hatch: starts empty after a refusal" "$rc"

# 5: the store is away when the restore starts and comes back
if [ -n "${DRILL_STOP_S3:-}" ]; then
  rc=0
  wipe
  eval "$DRILL_STOP_S3"
  start_db "${s3[@]}"
  # rclone's own retries may carry one attempt through the outage, so this checks the outcome only.
  for _ in $(seq 45); do serving && rc=1; sleep 1; done
  eval "$DRILL_START_S3"
  for _ in $(seq 180); do serving && break; sleep 1; done
  serving || rc=1
  [ "$(links)" -ge 1 ] 2>/dev/null || rc=1
  logs_have "restored quipman-" || rc=1
  result "outage: refuses while the store is away, restores once it is back ($(links) links)" "$rc"
fi

# 6: a good dump
rc=0
wipe
start_db "${s3[@]}"
for _ in $(seq 180); do serving && break; sleep 1; done
[ "$(links)" -ge 1 ] 2>/dev/null || rc=1
logs_have "migrations, " || rc=1
result "good dump: restored, $(links) links" "$rc"

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
