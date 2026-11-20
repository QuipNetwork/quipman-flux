#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# Checks the app's deploy/flux/logs.sh inside the Orbit image: the pinned collector installs from its
# tarball, ships app.log to a local OTLP sink as quipman-api, and keeps every line exactly once across
# Orbit's own logrotate (with the window in which supervisord still writes the renamed file), a second
# start and a killed collector.
#
#   test/api-logs-orbit.sh <web image, for its collector as the sink> <travelling-quipman checkout> <otelcol-k8s tarball>
# shellcheck disable=SC2016 # commands for the container are written unexpanded on purpose
set -euo pipefail

image=$1 repo=$(cd "$2" && pwd) tarball=$(cd "$(dirname "$3")" && pwd)/$(basename "$3")
orbit=runonflux/orbit@sha256:2ea843454df02659de7b30d962ae5b316c85cda61e3f3fa6609b69697a1a162b
run=qmapi$$
work=$(mktemp -d)
passed=0 failed=0
pass() { passed=$((passed + 1)); echo "  ok   $1"; }
fail() { failed=$((failed + 1)); echo "  FAIL $1" >&2; }
check() { local name=$1; shift; if "$@"; then pass "$name"; else fail "$name"; fi; }
cleanup() {
  docker rm -f "$run-orbit" "$run-sink" >/dev/null 2>&1 || true
  docker network rm "$run" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

docker network create "$run" >/dev/null
mkdir -p "$work/sink"
chmod 0777 "$work/sink"
cat >"$work/sink.yaml" <<'EOF'
receivers:
  otlp:
    protocols:
      http:
        endpoint: 0.0.0.0:4318
exporters:
  file:
    path: /out/logs.jsonl
    append: true
    flush_interval: 1s
service:
  pipelines:
    logs: {receivers: [otlp], exporters: [file]}
  telemetry: {metrics: {level: none}}
EOF
chmod 0644 "$work/sink.yaml"
docker run -d --name "$run-sink" --network "$run" --network-alias sink \
  -v "$work/sink.yaml:/sink.yaml:ro" -v "$work/sink:/out" \
  --entrypoint /usr/local/bin/otelcol-k8s "$image" --config=/sink.yaml >/dev/null

# --init reaps the killed processes, as supervisord does in Orbit.
docker run -d --init --name "$run-orbit" --network "$run" --entrypoint sleep \
  -v "$repo:/repo:ro" -v "$tarball:/dl/otelcol.tar.gz:ro" "$orbit" infinity >/dev/null
docker exec -u 0 "$run-orbit" sh -c 'mkdir -p /app/logs /quipman-data /app/tools && chown -R appuser:appuser /app/logs /quipman-data /app/tools'
env=(-e ONEUPTIME_TELEMETRY_KEY=test-key -e QUIPMAN_OTLP_ENDPOINT=http://sink:4318
  -e QUIPMAN_OTELCOL_URL=file:///dl/otelcol.tar.gz -e QUIPMAN_LOGS_RETRY_SECONDS=2)
in_orbit() { docker exec "$run-orbit" bash -c "$1"; }
write() { in_orbit "for i in \$(seq $2 $3); do echo \"api line $1-\$i-\"; done >>$4"; }

sink_records() {
  python3 -I - "$work/sink/logs.jsonl" <<'EOF'
import json, sys
try:
    lines = open(sys.argv[1]).read().splitlines()
except FileNotFoundError:
    lines = []
for line in lines:
    for rl in json.loads(line).get("resourceLogs", []):
        attrs = {a["key"]: a["value"].get("stringValue") for a in rl.get("resource", {}).get("attributes", [])}
        for sl in rl.get("scopeLogs", []):
            for r in sl.get("logRecords", []):
                print(attrs.get("service.name", "-"), r.get("body", {}).get("stringValue", ""), sep="\t")
EOF
}
# every <marker> <first> <last>: waits up to 120 s until each of those lines is at the sink exactly once.
every() {
  local missing dup
  for _ in $(seq 120); do
    missing=0 dup=0
    local got
    got=$(sink_records | grep -o "^quipman-api	api line $1-[0-9]*-" | sed 's/^quipman-api	api line //' | sort | uniq -c)
    for i in $(seq "$2" "$3"); do
      n=$(awk -v k="$1-$i-" '$2 == k {print $1}' <<<"$got")
      [ -n "$n" ] || { missing=$((missing + 1)); continue; }
      [ "$n" = 1 ] || dup=$((dup + 1))
    done
    [ "$missing" = 0 ] && break
    sleep 1
  done
  if [ "$missing" != 0 ] || [ "$dup" != 0 ]; then
    echo "    ($1: $missing missing, $dup more than once)" >&2
    return 1
  fi
}
collectors() { in_orbit 'pgrep -c -x otelcol-k8s || true'; }

echo "== start"
docker exec -d "${env[@]}" "$run-orbit" bash -c 'bash /repo/deploy/flux/logs.sh >>/app/logs/app.log 2>&1'
write a 1 50 /app/logs/app.log
check "the pinned collector is installed in the tools directory" sh -c "for _ in \$(seq 60); do docker exec '$run-orbit' test -x /app/tools/otelcol-0.164.0/otelcol-k8s && exit 0; sleep 1; done; exit 1"
check "the first 50 lines arrive once, as quipman-api" every a 1 50
start_line_shipped() { sink_records | grep -q "^quipman-api	logs.sh: shipping /app/logs/app.log to observe as quipman-api"; }
check "the start line itself is shipped" start_line_shipped

echo "== Orbit's logrotate, and supervisord writing the renamed file until the API restarts"
in_orbit 'logrotate -f /etc/logrotate-fluxorbit.conf --state /tmp/logrotate.state 2>&1 | grep -v -i "supervisorctl\|error: .*supervisor" || true'
check "app.log was rotated" in_orbit 'test -s /app/logs/app.log.1'
write b 1 10 /app/logs/app.log.1
write b 11 40 /app/logs/app.log
check "lines around the first rotation arrive once" every b 1 40
in_orbit 'logrotate -f /etc/logrotate-fluxorbit.conf --state /tmp/logrotate.state >/dev/null 2>&1 || true'
check "the older file is compressed" in_orbit 'ls /app/logs/app.log.2.gz'
write c 1 30 /app/logs/app.log
check "lines after the second rotation arrive once" every c 1 30

echo "== a second start, a killed collector"
docker exec "${env[@]}" "$run-orbit" bash /repo/deploy/flux/logs.sh >/dev/null 2>&1
check "a second start leaves one collector" [ "$(collectors)" = 1 ]
in_orbit 'kill $(pgrep -x otelcol-k8s)'
write d 1 20 /app/logs/app.log
check "lines written while it was down arrive once" every d 1 20
check "one collector again" [ "$(collectors)" = 1 ]
check "nothing earlier was sent twice" every a 1 50

echo "== the API it started with is gone, so its output pipe closes"
# A throwaway container: stop this logs.sh and its collector, then start one whose stdout reader exits.
in_orbit 'kill $(pgrep -f "^bash /repo/deploy/flux/logs.sh") $(pgrep -x otelcol-k8s) 2>/dev/null; sleep 1'
docker exec -d "${env[@]}" "$run-orbit" bash -c 'bash /repo/deploy/flux/logs.sh | head -n 1 >/tmp/first-line'
sleep 8
check "it is still running" sh -c "[ -n \"\$(docker exec '$run-orbit' pgrep -f '^bash /repo/deploy/flux/logs.sh')\" ]"
check "with one collector" [ "$(collectors)" = 1 ]
write e 1 20 /app/logs/app.log
check "and lines still arrive once" every e 1 20

echo "== without a key"
check "it exits at once" timeout 10 docker exec -e QUIPMAN_LOGS_RETRY_SECONDS=2 "$run-orbit" bash /repo/deploy/flux/logs.sh
check "the collector's complaints stay out of app.log" sh -c "! docker exec '$run-orbit' grep -E 'warn|error' /app/logs/app.log"

echo "passed $passed, failed $failed"
[ "$failed" = 0 ]
