#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# Prints the web component's QUIPMAN_WEB_LOGIN value, `user:<SHA-512 crypt hash>`, for a password read
# without echo. The password goes to the vault and to its user; the printed line is staged with
# `flux-arm stage` as the web component's QUIPMAN_WEB_LOGIN.
#
# The hash is a fast one, because nginx checks it on every request in its single worker; a generated
# password of 20 characters or more is what makes it safe.
#
# usage: scripts/web-login-line.sh [user]    (default: konrad)
set -euo pipefail

user=${1:-konrad}
if ! [[ $user =~ ^[A-Za-z0-9._-]+$ ]]; then
  echo "web-login-line: the user name may hold letters, digits, '.', '_' and '-' only" >&2
  exit 1
fi
read -r -s -p "Password for $user: " password
echo >&2
if [ ${#password} -lt 20 ]; then
  echo "web-login-line: use a generated password of at least 20 characters" >&2
  exit 1
fi
printf '%s:%s\n' "$user" "$(printf '%s\n' "$password" | openssl passwd -6 -stdin)"
