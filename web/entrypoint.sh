#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Starts nginx once the API's first release has written the page, then reloads it whenever a
# release changes /quipman-page/VERSION. A config that does not load is not applied.
#
# Refuses to start without a login (QUIPMAN_WEB_LOGIN, `user:<SHA-512 crypt hash>`). nginx's
# output goes to the container log as before, and through a spool to the log collector, which
# ships it to observe when ONEUPTIME_TELEMETRY_KEY is set. Logging never holds up nginx.
set -eu

page=/quipman-page
logs=${QUIPMAN_LOG_DIR:-/tmp/quipman-logs}
export QUIPMAN_LOG_DIR="$logs"
export QUIPMAN_OTLP_ENDPOINT="${QUIPMAN_OTLP_ENDPOINT:-https://observe.quip.network/telemetry/otlp}"

# The login. Neither secret is passed on to nginx or to anything the reload loop runs.
login=${QUIPMAN_WEB_LOGIN:-}
key=${ONEUPTIME_TELEMETRY_KEY:-}
unset QUIPMAN_WEB_LOGIN ONEUPTIME_TELEMETRY_KEY
# shellcheck disable=SC2016 # the $ signs are the hash format's own
if [ "$(printf '%s' "$login" | wc -l)" != 0 ] ||
  ! printf '%s' "$login" | grep -Eqx '[A-Za-z0-9._-]+:\$6\$(rounds=[0-9]+\$)?[./A-Za-z0-9]{1,16}\$[./A-Za-z0-9]{86}'; then
  echo "quipman-web: QUIPMAN_WEB_LOGIN must be one line, user:<SHA-512 crypt hash> (scripts/web-login-line.sh); not serving without a login" >&2
  exit 1
fi
(umask 077 && printf '%s\n' "$login" >/etc/nginx/quipman-login)
unset login

until [ -s "$page/VERSION" ]; do
  echo "quipman-web: waiting for the API's first release to write $page"
  sleep 5
done

# nginx writes to the pipe; spool.awk copies each line to the container log and to the spool.
mkdir -p "$logs"
pipe=$logs/nginx.pipe
rm -f "$pipe"
mkfifo -m 600 "$pipe"
exec 3>&1
(
  while :; do
    awk -v spool="$logs/web.log" -v max="${QUIPMAN_LOG_SPOOL_BYTES:-20000000}" \
      -f /usr/local/lib/quipman-web/spool.awk <"$pipe" >&3 2>&3 || true
    sleep 1
  done
) &

if [ -n "$key" ]; then
  # Its own messages go to the container log only, never into the spool it reads.
  (
    while :; do
      ONEUPTIME_TELEMETRY_KEY=$key GOMEMLIMIT=96MiB \
        /usr/local/bin/otelcol-k8s --config=/usr/local/lib/quipman-web/otelcol.yaml >&3 2>&3 || true
      echo "quipman-web: the log collector stopped; starting it again in 10 s" >&3
      sleep 10
    done
  ) &
else
  echo "quipman-web: ONEUPTIME_TELEMETRY_KEY is not set, so the log stays in the container log only"
fi
unset key

watch() {
  # The stock entrypoint exports this only to its own scripts.
  # shellcheck source=/dev/null
  . /docker-entrypoint.d/15-local-resolvers.envsh
  seen=$(cat "$page/VERSION")
  while sleep 5; do
    now=$(cat "$page/VERSION" 2>/dev/null) || continue
    [ "$now" = "$seen" ] && continue
    cp /etc/nginx/conf.d/default.conf /tmp/default.conf.good
    NGINX_ENTRYPOINT_QUIET_LOGS=1 /docker-entrypoint.d/20-envsubst-on-templates.sh
    if nginx -t -q 2>/tmp/nginx-t.log; then
      nginx -s reload
      echo "quipman-web: reloaded for $now"
    else
      cp /tmp/default.conf.good /etc/nginx/conf.d/default.conf
      echo "quipman-web: the config from $now does not load, keeping the previous one:" >&2
      cat /tmp/nginx-t.log >&2
    fi
    seen=$now
  done
}

watch &
exec /docker-entrypoint.sh nginx -g 'daemon off;' >"$pipe" 2>&1 3>&-
