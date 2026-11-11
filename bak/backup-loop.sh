#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# Every BACKUP_INTERVAL_S (default an hour): a pg_dump of the app's database and a copy of the
# API's new results, both through rclone crypt to Storj, then a heartbeat. Only a cycle where
# both worked prunes old dumps or sends the heartbeat, so a failing backup stops the heartbeat and
# never thins out good dumps. Results are copied, never synced: nothing in results/ is deleted.
#
# The next cycle is due one interval after the newest stored dump, so a restart neither dumps at
# once nor skips an hour. A failed cycle is retried after RETRY_S.
#
# Environment: QUIPMAN_DATABASE_URL, QUIPMAN_DB_S3 and QUIPMAN_RESULTS_S3 (access:secret),
# QUIPMAN_BACKUP_PASSPHRASE, QUIPMAN_HEARTBEAT_URL (optional), RESULTS_DIR (default
# /apidata/results). usage: quipman-backup [--once]
set -uo pipefail

interval=${BACKUP_INTERVAL_S:-3600}
retry=${RETRY_S:-300}
keep_hourly=${KEEP_HOURLY:-48}
keep_daily=${KEEP_DAILY:-14}
results_dir=${RESULTS_DIR:-/apidata/results}
dump_pattern='^quipman-[0-9]{8}T[0-9]{6}Z\.dump$'

log() { echo "[backup] $(date -u +%H:%M:%SZ) $*"; }

# shellcheck source=lib/rclone-env.sh
. /usr/local/lib/quipman-rclone-env.sh
quipman_crypt_remote db db QUIPMAN_DB_S3 || exit 1
quipman_crypt_remote results results QUIPMAN_RESULTS_S3 || exit 1
: "${QUIPMAN_DATABASE_URL:?QUIPMAN_DATABASE_URL is not set}"

stored_dumps() { rclone lsf --files-only db: 2>/dev/null | grep -E "$dump_pattern" | sort; }

# quipman-20261111T020000Z.dump -> seconds since the epoch
stamp_epoch() {
  local s=${1#quipman-}
  date -u -d "${s:0:4}-${s:4:2}-${s:6:2}T${s:9:2}:${s:11:2}:${s:13:2}Z" +%s
}

dump() {
  local name size
  name=quipman-$(date -u +%Y%m%dT%H%M%SZ).dump
  size=$(psql "$QUIPMAN_DATABASE_URL" -tA -c 'select pg_size_pretty(pg_database_size(current_database()))' 2>&1) || {
    log "the database is not reachable: $size"
    return 1
  }
  if pg_dump -Fc "$QUIPMAN_DATABASE_URL" | rclone rcat "db:$name.partial" \
    && rclone moveto "db:$name.partial" "db:$name"; then
    log "stored $name ($(rclone lsl "db:$name" | awk '{print $1}') bytes; database $size)"
  else
    log "the dump failed; removing db:$name.partial"
    rclone deletefile "db:$name.partial" 2>/dev/null || true
    return 1
  fi
}

copy_results() {
  if [ ! -d "$results_dir" ]; then
    log "$results_dir does not exist yet: no results to copy"
    return 0
  fi
  # Dot files are the API's half-written results and the restore marker.
  rclone copy --exclude '.*' "$results_dir" results: || return 1
  log "results copied ($(find "$results_dir" -type f ! -name '.*' | wc -l) files here)"
}

# Keeps the newest $keep_hourly dumps and the newest of each of the last $keep_daily days.
prune() {
  local -a dumps
  local name day keep kept_days=" " days=0 i=0 deleted=0
  mapfile -t dumps < <(stored_dumps | sort -r)
  for name in "${dumps[@]}"; do
    day=${name:8:8}
    keep=0
    [ "$i" -lt "$keep_hourly" ] && keep=1
    if [[ "$kept_days" != *" $day "* ]] && [ "$days" -lt "$keep_daily" ]; then
      keep=1
    fi
    if [ "$keep" = 1 ]; then
      if [[ "$kept_days" != *" $day "* ]]; then
        kept_days="$kept_days$day "
        days=$((days + 1))
      fi
    elif rclone deletefile "db:$name"; then
      deleted=$((deleted + 1))
    fi
    i=$((i + 1))
  done
  [ "$deleted" = 0 ] || log "pruned $deleted old dumps"
}

heartbeat() {
  [ -n "${QUIPMAN_HEARTBEAT_URL:-}" ] || return 0
  curl -fsS --max-time 15 -o /dev/null "$QUIPMAN_HEARTBEAT_URL" || log "the heartbeat did not go through"
}

cycle() {
  dump || return 1
  copy_results || { log "copying results failed"; return 1; }
  prune
  heartbeat
  df -h "$(dirname "$results_dir")" 2>/dev/null | awk 'NR==2 {print "[backup] api data volume: " $3 " used of " $2 " (" $5 ")"}'
}

if [ "${1:-}" = --once ]; then
  cycle
  exit $?
fi

while true; do
  newest=$(stored_dumps | tail -n 1)
  wait_s=0
  if [ -n "$newest" ]; then
    wait_s=$(($(stamp_epoch "$newest") + interval - $(date -u +%s)))
  fi
  if [ "$wait_s" -gt 0 ]; then
    log "next backup in ${wait_s}s (newest dump $newest)"
    sleep "$wait_s"
  fi
  if ! cycle; then
    log "backup failed; trying again in ${retry}s"
    sleep "$retry"
  fi
done
