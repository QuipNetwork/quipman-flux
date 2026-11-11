#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Starts nginx once the API's first release has written the page, then reloads it whenever a
# release changes /quipman-page/VERSION. A config that does not load is not applied.
set -eu

page=/quipman-page
until [ -s "$page/VERSION" ]; do
  echo "quipman-web: waiting for the API's first release to write $page"
  sleep 5
done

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
exec /docker-entrypoint.sh nginx -g 'daemon off;'
