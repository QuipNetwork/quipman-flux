#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# Builds the OSRM bundle that the API installs on Flux Orbit.
#
# Orbit's image is Ubuntu 22.04 (glibc 2.35). The OSRM tools in the image the
# app is developed with are Debian 13 builds that need glibc 2.38, so they are
# shipped here unchanged together with Debian's own loader and the four
# libraries they link (boost, tbb and lua are built in). Each tool is started
# through that loader, so the binaries are exactly the ones in the source image.
#
# The output is byte-for-byte reproducible from the pinned image digest.
#
# usage: build.sh OUT_DIR
set -euo pipefail

source_image=ghcr.io/project-osrm/osrm-backend:v26.10.0-debian@sha256:55dbfd47d984c2cacd64e32901b4321c86b5ec761438e69aa053dc78698a786f
version=v26.10.0
tools=(osrm-extract osrm-partition osrm-customize osrm-routed)
libs=(ld-linux-x86-64.so.2 libc.so.6 libm.so.6 libstdc++.so.6 libgcc_s.so.1)

out=${1:?usage: build.sh OUT_DIR}
mkdir -p "$out"
out=$(cd "$out" && pwd)
work=$(mktemp -d)
cid=""
cleanup() {
  if [ -n "$cid" ]; then docker rm "$cid" >/dev/null 2>&1 || true; fi
  rm -rf "$work"
}
trap cleanup EXIT

name=osrm-$version
dir=$work/$name
mkdir -p "$dir/bin" "$dir/libexec" "$dir/lib" "$dir/profiles" "$dir/licenses"

cid=$(docker create --platform linux/amd64 "$source_image")
for tool in "${tools[@]}"; do
  docker cp "$cid:/usr/local/bin/$tool" "$dir/libexec/" >/dev/null
done
for lib in "${libs[@]}"; do
  docker cp -L "$cid:/usr/lib/x86_64-linux-gnu/$lib" "$dir/lib/" >/dev/null
done
docker cp "$cid:/opt/." "$dir/profiles/" >/dev/null
for pkg in libc6 libstdc++6 libgcc-s1; do
  docker cp -L "$cid:/usr/share/doc/$pkg/copyright" "$dir/licenses/$pkg.copyright" >/dev/null
done
# The Debian package versions, so the matching sources can be found on snapshot.debian.org.
docker run --rm --network none --entrypoint dpkg-query "$source_image" \
  -W -f '${Package} ${Version}\n' libc6 libstdc++6 libgcc-s1 >"$dir/licenses/debian-packages.txt"
curl -fsSL "https://raw.githubusercontent.com/Project-OSRM/osrm-backend/$version/LICENSE.TXT" -o "$dir/licenses/osrm.LICENSE.TXT"

cat >"$dir/bin/.wrapper" <<'EOF'
#!/bin/sh
# Starts the OSRM tool of the same name with the glibc it was built against, from this bundle.
here=$(dirname "$(readlink -f "$0")")
exec "$here/../lib/ld-linux-x86-64.so.2" --library-path "$here/../lib" --argv0 "$0" "$here/../libexec/$(basename "$0")" "$@"
EOF
for tool in "${tools[@]}"; do
  install -m 0755 "$dir/bin/.wrapper" "$dir/bin/$tool"
done
rm "$dir/bin/.wrapper"
echo "$source_image" >"$dir/SOURCE"

# Owners, times and order are fixed, so the same image gives the same archive.
tar --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner --mode=u+rwX,go+rX,go-w \
  -C "$work" -cf - "$name" | zstd -q -19 -T1 -o "$out/$name.tar.zst" -f
(cd "$out" && sha256sum "$name.tar.zst" | tee "$name.tar.zst.sha256")
