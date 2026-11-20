#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# Checks the web image's login and log shipping against the app's real page and nginx template, with a
# stub API and a local OTLP sink (the image's own collector, writing what it receives to a file).
#
#   test/web-checks.sh <web image> <travelling-quipman checkout> [git ref ...]
#
# Each ref (default: origin/production origin/main) supplies the page and template a release would write.
set -euo pipefail

image=$1 repo=$2
shift 2
refs=("$@")
[ ${#refs[@]} -gt 0 ] || refs=(origin/production origin/main)
base=nginxinc/nginx-unprivileged:1.30.6-alpine@sha256:f5116ed4606f3eb015dd4a8e28cb9b351476dc0ad4bc6e9f93b19cec130cdf03

run=qmweb$$
work=$(mktemp -d)
passed=0 failed=0
pass() { passed=$((passed + 1)); echo "  ok   $1"; }
fail() { failed=$((failed + 1)); echo "  FAIL $1" >&2; }
check() { local name=$1; shift; if "$@"; then pass "$name"; else fail "$name"; fi; }
cleanup() {
  docker rm -f "$run-web" "$run-web2" "$run-api" "$run-sink" >/dev/null 2>&1 || true
  docker network rm "$run" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

user=konrad password='web-checks-password-not-a-secret'
login_line="$user:$(openssl passwd -6 -salt webchecks "$password")"

docker network create "$run" >/dev/null

# The stub API answers the paths the page and template use and logs every request it gets.
cat >"$work/api.conf" <<'EOF'
server {
    listen 8080;
    access_log /dev/stdout;
    location = /api/health { default_type application/json; return 200 '{"status":"ok"}'; }
    location ~ ^/api/links/[^/]+/preview$ { default_type text/html; return 200 '<meta property="og:title" content="Stub route title">'; }
    location /api/ { default_type application/json; return 200 '{"stub": true}'; }
}
EOF
docker run -d --name "$run-api" --network "$run" --network-alias api \
  -v "$work/api.conf:/etc/nginx/conf.d/default.conf:ro" "$base" >/dev/null

# The sink: an OTLP receiver writing what it gets as JSON lines.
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

# page <ref> <dir>: the page and template as start.sh's write_page puts them.
page() {
  local src=$work/src-$RANDOM
  mkdir -p "$src" "$2/html/fonts" "$2/conf"
  git -C "$repo" archive "$1" frontend | tar -x -C "$src"
  cp "$src/frontend/index.html" "$2/html/"
  [ ! -f "$src/frontend/data.html" ] || cp "$src/frontend/data.html" "$2/html/"
  [ ! -d "$src/frontend/fonts" ] || cp "$src/frontend/fonts/"* "$2/html/fonts/"
  if [ -d "$src/frontend/vendor" ]; then mkdir -p "$2/html/vendor" && cp -R "$src/frontend/vendor/." "$2/html/vendor/"; fi
  cp "$src/frontend/default.conf.template" "$2/conf/"
  echo "test-$(git -C "$repo" rev-parse --short "$1")" >"$2/VERSION"
  chmod -R a+rX "$2"
}

# start <name> <page dir> [docker run args...]: starts web and waits until it answers.
start() {
  local name=$1 dir=$2
  shift 2
  docker run -d --name "$name" --network "$run" -p 127.0.0.1::8080 \
    -e API_URL=http://api:8080 -e QUIPMAN_OTLP_ENDPOINT=http://sink:4318 \
    -v "$dir:/quipman-page" "$@" "$image" >/dev/null
  url=http://$(docker port "$name" 8080/tcp | head -n 1)
  for _ in $(seq 60); do
    [ "$(get /api/health)" = 200 ] && return 0
    sleep 0.5
  done
  docker logs "$name" | tail -n 20 >&2
  return 1
}
code() { curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$@" "$url${path_prefix:-}" 2>/dev/null || true; }
get() { local p=$1; shift; path_prefix=$p code "$@"; }
authed=(-u "$user:$password")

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
no_full_address_at_sink() { ! sink_records | grep -E '203\.0\.113\.7[78]|198\.51\.100\.9|::77|client: ' >/dev/null; }
# A process's environment as it was started: nginx's master and workers must not have either secret.
nginx_env_clean() {
  ! docker exec "$run-web" sh -c 'for p in $(pidof nginx); do tr "\0" "\n" <"/proc/$p/environ"; done' |
    grep -E '^(QUIPMAN_WEB_LOGIN|ONEUPTIME_TELEMETRY_KEY)='
}
collector_has_key() {
  docker exec "$run-web" sh -c 'tr "\0" "\n" <"/proc/$(pidof otelcol-k8s)/environ"' |
    grep -qx 'ONEUPTIME_TELEMETRY_KEY=test-key'
}
# sunk <regex> [count]: waits up to 90 s until the sink holds exactly <count> (default 1) records matching
# <regex>, as "service.name<TAB>body".
sunk() {
  local want=${2:-1} n
  for _ in $(seq 90); do
    n=$(sink_records | grep -E -c -- "$1" || true)
    [ "$n" -ge "$want" ] && { [ "$n" = "$want" ] || echo "    ($1: $n records, wanted $want)" >&2; [ "$n" = "$want" ]; return; }
    sleep 1
  done
  echo "    ($1: $n records after 90 s, wanted $want)" >&2
  return 1
}

for ref in "${refs[@]}"; do
  echo "== $ref ($(git -C "$repo" rev-parse --short "$ref"))"
  dir=$work/page-$RANDOM
  page "$ref" "$dir"
  tag=$(git -C "$repo" rev-parse --short "$ref")
  docker rm -f "$run-web" >/dev/null 2>&1 || true
  start "$run-web" "$dir" -e "QUIPMAN_WEB_LOGIN=$login_line" -e ONEUPTIME_TELEMETRY_KEY=test-key \
    -e QUIPMAN_LOG_SPOOL_BYTES=3000

  # Login
  api_before=$(docker logs "$run-api" 2>/dev/null | grep -c '"POST /api/jobs' || true)
  for p in / /r/AbCd1234 /api/links/AbCd1234 /fonts/x.woff2; do
    check "$p without login is 401" [ "$(get "$p")" = 401 ]
    check "$p with a wrong password is 401" [ "$(get "$p" -u "$user:wrong")" = 401 ]
  done
  check "POST /api/jobs without login is 401" [ "$(get /api/jobs -X POST -d '{}')" = 401 ]
  check "the refused POST never reached the API" \
    [ "$(docker logs "$run-api" 2>/dev/null | grep -c '"POST /api/jobs' || true)" = "$api_before" ]
  check "401 asks for the login" sh -c "curl -s -D - -o /dev/null '$url/' | grep -qi '^www-authenticate: Basic realm=\"Travelling Quipman\"'"
  check "/ with the login is 200" [ "$(get / "${authed[@]}")" = 200 ]
  check "POST /api/jobs with the login reaches the API" [ "$(get /api/jobs "${authed[@]}" -X POST -d '{}')" = 200 ]
  check "/api/health is open" [ "$(get /api/health)" = 200 ]
  check "/_preview is internal" [ "$(get /_preview/AbCd1234 "${authed[@]}")" = 404 ]
  check "a share link with the login carries the preview tags" \
    sh -c "curl -s -u '$user:$password' '$url/r/AbCd1234' | grep -q 'Stub route title'"
  check "nginx holds neither secret in its environment" nginx_env_clean
  check "the collector holds the key" collector_has_key

  # Logs: container log and observe both get the line, with the visitor's network only.
  marker=m$RANDOM
  get "/?check=$marker" "${authed[@]}" -H 'X-Forwarded-For: 198.51.100.9, 203.0.113.77' >/dev/null
  get "/?check=${marker}v6" "${authed[@]}" -H 'X-Forwarded-For: 2001:db8:abcd:12::77' >/dev/null
  get "/missing-$marker.png" "${authed[@]}" -H 'X-Forwarded-For: 203.0.113.78' >/dev/null
  check "the container log has the line" sh -c "docker logs '$run-web' 2>&1 | grep -q '^203\.0\.113\.0 .*check=$marker '"
  check "the line reaches observe as quipman-web" sunk "^quipman-web	203\.0\.113\.0 .*check=$marker " 1
  check "the IPv6 line is cut to /48" sh -c "docker logs '$run-web' 2>&1 | grep -q '^2001:db8:abcd:: .*check=${marker}v6 '"
  check "the IPv6 line reaches observe cut to /48" sunk "^quipman-web	2001:db8:abcd:: .*check=${marker}v6 " 1
  check "the 404 line reaches observe" sunk "missing-$marker\.png" 1
  check "no full address in the container log" sh -c "! docker logs '$run-web' 2>&1 | grep -E '203\.0\.113\.7[78]|198\.51\.100\.9|::77|client: '"
  check "no full address at observe" no_full_address_at_sink

  # Rotation at 3000 bytes keeps every line exactly once.
  rmark=r$RANDOM
  for i in $(seq 40); do get "/?rot=$rmark-$i-" "${authed[@]}" >/dev/null; sleep 0.1; done
  check "the spool rotated" docker exec "$run-web" test -s /tmp/quipman-logs/web.log.1
  for i in 1 20 40; do check "rotated line $i arrives once" sunk "rot=$rmark-$i-" 1; done
  total=$(sink_records | grep -c "rot=$rmark-" || true)
  check "all 40 rotated lines arrived, none twice ($total)" [ "$total" = 40 ]

  # Restarts: the tee and the collector come back; nginx serves throughout.
  docker exec "$run-web" sh -c 'kill $(pidof awk)'
  sleep 2
  get "/?check=${marker}tee" "${authed[@]}" >/dev/null
  check "after the tee is killed, lines still reach observe" sunk "check=${marker}tee" 1
  docker exec "$run-web" sh -c 'kill $(pidof otelcol-k8s)'
  check "nginx serves while the collector is down" [ "$(get / "${authed[@]}")" = 200 ]
  get "/?check=${marker}col" "${authed[@]}" >/dev/null
  check "after the collector is killed, the line arrives once" sunk "check=${marker}col" 1

  # Observe down: nginx serves, the queue holds the lines until it is back.
  docker stop -t 2 "$run-sink" >/dev/null
  check "nginx serves while observe is down" [ "$(get / "${authed[@]}")" = 200 ]
  for i in 1 2 3; do get "/?check=${marker}down$i" "${authed[@]}" >/dev/null; done
  sleep 5
  docker start "$run-sink" >/dev/null
  for i in 1 2 3; do check "queued line $i arrives after observe is back" sunk "check=${marker}down$i" 1; done

  # A release reload keeps the login.
  echo "test-reload-$tag" >"$dir/VERSION"
  for _ in $(seq 20); do docker logs "$run-web" 2>&1 | grep -q "reloaded for test-reload-$tag" && break; sleep 1; done
  check "reloaded for the new VERSION" sh -c "docker logs '$run-web' 2>&1 | grep -q 'reloaded for test-reload-$tag'"
  check "after the reload / without login is 401" [ "$(get /)" = 401 ]
  check "after the reload / with the login is 200" [ "$(get / "${authed[@]}")" = 200 ]
done

echo "== without a telemetry key"
docker rm -f "$run-web" >/dev/null
start "$run-web2" "$dir" -e "QUIPMAN_WEB_LOGIN=$login_line"
check "serves with the login" [ "$(get / "${authed[@]}")" = 200 ]
check "says once that the log stays local" \
  [ "$(docker logs "$run-web2" 2>&1 | grep -c 'ONEUPTIME_TELEMETRY_KEY is not set')" = 1 ]
check "runs no collector" sh -c "! docker exec '$run-web2' pidof otelcol-k8s >/dev/null"
docker rm -f "$run-web2" >/dev/null

echo "== refuses to start without a good login"
for value in '' 'konrad:plain-password' "konrad:$(openssl passwd -1 x)" "$login_line
other:$(openssl passwd -6 x)" "konrad x:$(openssl passwd -6 x)"; do
  args=()
  [ -z "$value" ] || args=(-e "QUIPMAN_WEB_LOGIN=$value")
  docker run -d --name "$run-web2" --network "$run" -v "$dir:/quipman-page" "${args[@]}" "$image" >/dev/null
  status=$(docker wait "$run-web2")
  label=$(printf '%s' "${value:-<unset>}" | head -c 24 | tr '\n' '|')
  check "exits ($status) for [$label]" [ "$status" != 0 ]
  check "says why for [$label]" sh -c "docker logs '$run-web2' 2>&1 | grep -q 'not serving without a login'"
  docker rm -f "$run-web2" >/dev/null
done

echo "== cost of the login at 0.2 CPU"
start "$run-web2" "$dir" -e "QUIPMAN_WEB_LOGIN=$login_line" --cpus 0.2
for kind in authed wrong; do
  args=("${authed[@]}")
  [ $kind = authed ] || args=(-u "$user:wrong")
  t0=$(date +%s%N)
  for _ in $(seq 200); do get /fonts/none "${args[@]}" >/dev/null; done
  ms=$(( ($(date +%s%N) - t0) / 200000000 ))
  echo "  $kind: ${ms} ms per request"
  [ $kind = wrong ] || authed_ms=$ms
done
check "a request with the login costs under 50 ms at 0.2 CPU" [ "$authed_ms" -lt 50 ]

echo "passed $passed, failed $failed"
[ "$failed" = 0 ]
