#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# The local rehearsal of the Flux app: the four components (api on Orbit, web, db, bak) under
# Flux's container names (flux<component>_<app>), plus a file server for the OSRM bundle and an
# S3 store standing in for Storj. Mount directories are mode 777, as FluxOS makes them.
#
# usage: stack.sh up | down | wipe | recreate COMPONENT
#   REHEARSAL_DIR holds tq.git, vol/ and files/. S3_MODE=minio (default) runs a local MinIO;
#   S3_MODE=storj reads the keys from $REHEARSAL_DIR/storj.env (mode 600, never committed).
#   DB_ENV / API_ENV add "KEY=value ..." settings, e.g. DB_ENV=ALLOW_EMPTY_RESTORE=1.
# The S3 settings are selected with grep and split into words on purpose: none holds a space.
# shellcheck disable=SC2046
set -euo pipefail

dir=${REHEARSAL_DIR:?set REHEARSAL_DIR}
app=quipman
net=tq-rehearsal
orbit=runonflux/orbit@sha256:2ea843454df02659de7b30d962ae5b316c85cda61e3f3fa6609b69697a1a162b
minio=minio/minio:RELEASE.2025-04-22T22-12-26Z
db_image=${DB_IMAGE:-quipman-flux/db:rehearsal}
bak_image=${BAK_IMAGE:-quipman-flux/bak:rehearsal}
web_image=${WEB_IMAGE:-quipman-flux/web:rehearsal}
db_password=rehearsal-only-password
db_url="postgresql://quipman:$db_password@fluxdb_$app:5432/quipman"

s3_env=()
case "${S3_MODE:-minio}" in
  minio)
    key=rehearsal:rehearsal-secret
    s3_env=(QUIPMAN_S3_PROVIDER=Minio "QUIPMAN_S3_ENDPOINT=http://tq-minio:9000"
      "QUIPMAN_DB_S3=$key" "QUIPMAN_RESULTS_S3=$key" "QUIPMAN_ROADS_S3=$key"
      QUIPMAN_BACKUP_PASSPHRASE=rehearsal-passphrase)
    ;;
  storj)
    mapfile -t s3_env < <(grep -E '^[A-Z_0-9]+=' "$dir/storj.env")
    ;;
esac

envargs() { for kv in "$@"; do printf -- '--env\0%s\0' "$kv"; done; }
run() { # name image env... -- docker args...
  local name=$1 image=$2
  shift 2
  local -a env=() docker=()
  while [ "$1" != -- ]; do env+=("$1"); shift; done
  shift
  docker=("$@")
  local -a args=()
  mapfile -d '' args < <(envargs "${env[@]}")
  docker run -d --name "$name" --network "$net" "${args[@]}" "${docker[@]}" "$image" >/dev/null
}

start() {
  case $1 in
    api)
      # shellcheck disable=SC2086 # API_ENV is a list
      run "fluxapi_$app" "$orbit" \
        GIT_REPO_URL=file:///repo/tq.git GIT_BRANCH=production \
        GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory "GIT_CONFIG_VALUE_0=*" \
        APP_PORT=8080 PROJECT_TYPE=python POLLING_INTERVAL=60 DISABLE_BUILD_STATUS=true \
        "INSTALL_COMMAND=bash deploy/flux/install.sh" "RUN_COMMAND=exec bash deploy/flux/start.sh" \
        "QUIPMAN_DATABASE_URL=$db_url" "QUIPMAN_USER_AGENT=travelling-quipman-rehearsal/0.1" \
        "QUIPMAN_PRODUCTION=${QUIPMAN_PRODUCTION:-false}" \
        "QUIPMAN_OSRM_BUNDLE_URL=http://fluxfiles_$app:8000/osrm-v26.10.0.tar.zst" \
        $(printf '%s\n' "${s3_env[@]}" | grep -E '^QUIPMAN_(S3_|RESULTS_S3|ROADS_S3|BACKUP_PASSPHRASE)') \
        ${API_ENV:-} -- \
        --memory=6g --memory-swap=6g --cpus=4 \
        -v "$dir/tq.git:/repo/tq.git:ro" \
        -v "$dir/vol/app:/app" -v "$dir/vol/data:/quipman-data" -v "$dir/vol/page:/quipman-page"
      ;;
    web)
      # The page asks for a login: rehearsal / rehearsal-only-password.
      run "fluxweb_$app" "$web_image" "API_URL=http://fluxapi_$app:8080" \
        "QUIPMAN_WEB_LOGIN=rehearsal:$(openssl passwd -6 -salt rehearsal rehearsal-only-password)" -- \
        --memory=256m -p 127.0.0.1:18080:8080 -v "$dir/vol/page:/quipman-page"
      ;;
    db)
      # shellcheck disable=SC2086 # DB_ENV is a list
      run "fluxdb_$app" "$db_image" POSTGRES_USER=quipman POSTGRES_DB=quipman \
        "POSTGRES_PASSWORD=$db_password" \
        $(printf '%s\n' "${s3_env[@]}" | grep -E '^QUIPMAN_(S3_|DB_S3|BACKUP_PASSPHRASE)') \
        ${DB_ENV:-} -- --memory=2g --cpus=1 -v "$dir/vol/db:/var/lib/postgresql"
      ;;
    bak)
      # shellcheck disable=SC2086 # BAK_ENV is a list
      run "fluxbak_$app" "$bak_image" "QUIPMAN_DATABASE_URL=$db_url" \
        $(printf '%s\n' "${s3_env[@]}" | grep -E '^QUIPMAN_(S3_|DB_S3|RESULTS_S3|BACKUP_PASSPHRASE|HEARTBEAT_URL)') \
        ${BAK_ENV:-} -- --memory=512m -v "$dir/vol/data:/apidata"
      ;;
  esac
}

case "${1:-}" in
  up)
    mkdir -p "$dir"/vol/{app,data,page,db}
    chmod 777 "$dir"/vol/{app,data,page}
    docker network inspect "$net" >/dev/null 2>&1 || docker network create "$net" >/dev/null
    if [ "${S3_MODE:-minio}" = minio ] && ! docker inspect tq-minio >/dev/null 2>&1; then
      mkdir -p "$dir/vol/minio"
      docker run -d --name tq-minio --network "$net" --memory=512m \
        -e MINIO_ROOT_USER=rehearsal -e MINIO_ROOT_PASSWORD=rehearsal-secret \
        -v "$dir/vol/minio:/data" "$minio" server /data >/dev/null
      for _ in $(seq 30); do
        docker run --rm --network "$net" --entrypoint rclone -e RCLONE_CONFIG_M_TYPE=s3 \
          -e RCLONE_CONFIG_M_PROVIDER=Minio -e RCLONE_CONFIG_M_ENDPOINT=http://tq-minio:9000 \
          -e RCLONE_CONFIG_M_ACCESS_KEY_ID=rehearsal -e RCLONE_CONFIG_M_SECRET_ACCESS_KEY=rehearsal-secret \
          "$bak_image" mkdir m:quipman-backups 2>/dev/null && break
        sleep 1
      done
    fi
    docker inspect "fluxfiles_$app" >/dev/null 2>&1 || docker run -d --name "fluxfiles_$app" --network "$net" \
      --memory=256m -v "$dir/files:/files:ro" -w /files --entrypoint /opt/flux-tools/conda/bin/python \
      "$orbit" -m http.server 8000 >/dev/null
    for c in db api web bak; do start "$c"; done
    docker ps --filter "name=_$app" --filter name=tq-minio --format '{{.Names}} {{.Status}}'
    ;;
  recreate)
    docker rm -f "flux${2}_$app" >/dev/null 2>&1 || true
    start "$2"
    ;;
  down)
    docker rm -f "fluxapi_$app" "fluxweb_$app" "fluxdb_$app" "fluxbak_$app" "fluxfiles_$app" tq-minio >/dev/null 2>&1 || true
    docker network rm "$net" >/dev/null 2>&1 || true
    ;;
  wipe)
    # A host move: every Flux volume empty. The S3 store and the bare repository stay.
    docker rm -f "fluxapi_$app" "fluxweb_$app" "fluxdb_$app" "fluxbak_$app" >/dev/null 2>&1 || true
    docker run --rm -v "$dir/vol:/vol" alpine:3.22 sh -c 'rm -rf /vol/app /vol/data /vol/page /vol/db'
    ;;
  *)
    echo "usage: stack.sh up|down|wipe|recreate COMPONENT" >&2
    exit 2
    ;;
esac
