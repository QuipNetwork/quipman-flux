# SPDX-License-Identifier: AGPL-3.0-or-later
# shellcheck shell=bash
#
# rclone remotes for the quipman-backups bucket, set up from the environment, so no config file
# or key reaches a command line. Sourced by the db and bak images.
#
# quipman_crypt_remote NAME PREFIX KEY_VARIABLE
#   defines NAME: as an rclone crypt remote over <bucket>/PREFIX, reached with the Storj S3 key
#   in KEY_VARIABLE ("access_key:secret_key") and encrypted with QUIPMAN_BACKUP_PASSPHRASE.
#   The bucket, endpoint and provider can be changed for tests.

quipman_crypt_remote() {
  local name=$1 prefix=$2 key_var=$3 key upper obscured
  # Explicit checks, not ${var:?}: that exits the shell and skips the caller's failure handling.
  key=${!key_var:-}
  if [ -z "$key" ] || [ -z "${QUIPMAN_BACKUP_PASSPHRASE:-}" ]; then
    echo "$key_var and QUIPMAN_BACKUP_PASSPHRASE must both be set" >&2
    return 1
  fi
  case "$key" in
    *:*) ;;
    *) echo "$key_var must be access_key:secret_key" >&2; return 1 ;;
  esac
  upper=$(printf %s "$name" | tr '[:lower:]' '[:upper:]')
  export "RCLONE_CONFIG_${upper}S3_TYPE=s3" \
    "RCLONE_CONFIG_${upper}S3_PROVIDER=${QUIPMAN_S3_PROVIDER:-Storj}" \
    "RCLONE_CONFIG_${upper}S3_ENDPOINT=${QUIPMAN_S3_ENDPOINT:-https://gateway.storjshare.io}" \
    "RCLONE_CONFIG_${upper}S3_ACCESS_KEY_ID=${key%%:*}" \
    "RCLONE_CONFIG_${upper}S3_SECRET_ACCESS_KEY=${key#*:}" \
    "RCLONE_CONFIG_${upper}S3_NO_CHECK_BUCKET=true" \
    "RCLONE_CONFIG_${upper}S3_CHUNK_SIZE=64M" \
    "RCLONE_CONFIG_${upper}_TYPE=crypt" \
    "RCLONE_CONFIG_${upper}_REMOTE=${name}s3:${QUIPMAN_S3_BUCKET:-quipman-backups}/$prefix"
  # crypt reads its password obscured; obscuring through stdin keeps it off the command line.
  obscured=$(printf %s "$QUIPMAN_BACKUP_PASSPHRASE" | rclone obscure -) || return 1
  export "RCLONE_CONFIG_${upper}_PASSWORD=$obscured"
}
