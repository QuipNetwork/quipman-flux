#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# Builds the OSRM bundle and uploads it to this project's generic package registry, where the
# app's deploy/flux/install.sh downloads it. Refuses unless the build matches the checksum that
# install.sh pins, so what is uploaded is what the app checks. Uses glab's login.
#
# usage: osrm-bundle/upload.sh EXPECTED_SHA256
set -euo pipefail

expected=${1:?usage: upload.sh EXPECTED_SHA256}
version=v26.10.0
project=quip.network%2Fquipman-flux
name=osrm-$version.tar.zst
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT

bash "$here/build.sh" "$out" >/dev/null
actual=$(sha256sum "$out/$name" | cut -d' ' -f1)
if [ "$actual" != "$expected" ]; then
  echo "upload.sh: the build is $actual, not $expected; nothing uploaded" >&2
  exit 1
fi
glab api --method PUT --input "$out/$name" "projects/$project/packages/generic/osrm/$version/$name" >/dev/null
url=https://gitlab.com/api/v4/projects/$project/packages/generic/osrm/$version/$name
echo "uploaded; anonymous download gives sha256 $(curl -fsSL "$url" | sha256sum | cut -d' ' -f1)"
