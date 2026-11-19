#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# Builds the web, db and bak images and checks what each holds; with PUSH=1 pushes them and prints
# the digests. Images are built here and pushed by hand, amd64 only, as single-platform manifests
# (no provenance or SBOM), so the printed digest is the image's. The tag names the commit, so a
# push needs a clean tree.
#
# usage: scripts/build-images.sh | PUSH=1 scripts/build-images.sh
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
registry=${REGISTRY:-registry.gitlab.com/quip.network/quipman-flux}
commit=$(git rev-parse --short HEAD)
log() { echo "[build-images] $*" >&2; }

if [ -n "${PUSH:-}" ] && [ -n "$(git status --porcelain)" ]; then
  log "FATAL: uncommitted changes; a pushed tag must name the commit it was built from"
  exit 1
fi

build() { # role
  local tag=$registry:$1-$commit context=. file=$1/Dockerfile
  [ "$1" != web ] || context=web
  log "building $tag"
  BUILDX_BUILDER=default docker build -q --platform linux/amd64 --provenance=false --sbom=false \
    -f "$file" -t "$tag" "$context" >/dev/null
  echo "$tag"
}

# The image holds what its role needs; a tag is only a name. The tests run inside the image.
# shellcheck disable=SC2016
check() { # tag role
  local entrypoint user test
  entrypoint=$(docker image inspect "$1" --format '{{json .Config.Entrypoint}}')
  user=$(docker image inspect "$1" --format '{{.Config.User}}')
  case $2 in
    web)
      [ "$entrypoint" = '["/usr/local/bin/quipman-web"]' ] && [ "$user" = 101 ] || return 1
      test='[ "$(readlink /usr/share/nginx/html)" = /quipman-page/html ] && nginx -v && ! grep -q access_log /etc/nginx/nginx.conf && grep -q "^auth_basic " /etc/nginx/conf.d/00-quipman.conf && test -r /usr/local/lib/quipman-web/spool.awk && QUIPMAN_LOG_DIR=/tmp/check QUIPMAN_OTLP_ENDPOINT=http://localhost ONEUPTIME_TELEMETRY_KEY=check otelcol-k8s validate --config=/usr/local/lib/quipman-web/otelcol.yaml'
      ;;
    db)
      [ "$entrypoint" = '["/usr/local/bin/quipman-db-entrypoint"]' ] || return 1
      test='test -x /docker-entrypoint-initdb.d/00-restore-on-empty.sh && test -r /usr/local/lib/quipman-rclone-env.sh && rclone version && pg_restore --version'
      ;;
    bak)
      [ "$entrypoint" = '["/usr/local/bin/quipman-backup"]' ] && [ "$user" = 1000 ] || return 1
      test='test -r /usr/local/lib/quipman-rclone-env.sh && rclone version && pg_dump --version && curl --version'
      ;;
  esac
  docker run --rm --network none --entrypoint sh "$1" -c "$test" >/dev/null
}

tags=()
for role in web db bak; do
  tag=$(build "$role")
  check "$tag" "$role" || { log "FATAL: $tag does not hold what $role needs"; exit 1; }
  if [ -n "${PUSH:-}" ]; then
    log "pushing $tag"
    docker push -q "$tag" >&2
  fi
  tags+=("$tag")
done

for tag in "${tags[@]}"; do
  if [ -n "${PUSH:-}" ]; then
    docker image inspect "$tag" --format '{{range .RepoDigests}}{{println .}}{{end}}' | grep "^$registry@" | head -n 1
  else
    echo "$tag"
  fi
done
[ -n "${PUSH:-}" ] || log "not pushed (set PUSH=1)"
