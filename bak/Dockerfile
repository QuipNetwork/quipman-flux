# SPDX-License-Identifier: AGPL-3.0-or-later
#
# The bak component of the Travelling Quipman Flux app: every hour, a dump of the database and a
# copy of new results, both encrypted, to Storj. The same PostGIS image as db, so the dump is made
# by the pg_dump that matches the server and the restore.
#
# Build context is the repository root:  docker build -f bak/Dockerfile .
FROM docker.io/postgis/postgis:18-3.6@sha256:4a43e3c3e5d55b9208240fc71db543b79c638766280c625a425bd0a2390989c4

COPY --from=docker.io/rclone/rclone:1.75.2@sha256:2687085f718d3c628f7fdfb77c52a1d344332aed543110bb88088f2c70d43eb5 /usr/local/bin/rclone /usr/local/bin/rclone

# curl for the heartbeat. This container holds the Storj keys, so its bundle must not hold the
# forged eMudhra chain (QUI-1959, parent QUI-1923); the build fails if it does.
COPY trust-store/assert-fixed-bundle.sh /tmp/assert-fixed-bundle.sh
RUN apt-get update \
 && apt-get install -y --no-install-recommends curl \
 && rm -rf /var/lib/apt/lists/* \
 && sh /tmp/assert-fixed-bundle.sh /etc/ssl/certs/ca-certificates.crt \
 && rm /tmp/assert-fixed-bundle.sh

# The API writes results 0600 as Orbit's appuser, uid 1000, so this reads them as that uid.
RUN useradd --uid 1000 --no-create-home --home-dir /tmp --shell /usr/sbin/nologin quipman
COPY lib/rclone-env.sh /usr/local/lib/quipman-rclone-env.sh
# Every remote comes from the environment; no config file.
ENV RCLONE_CONFIG=/dev/null
COPY --chmod=0755 bak/backup-loop.sh /usr/local/bin/quipman-backup
ENV HOME=/tmp
USER 1000
# FluxOS restarts every component and has no run-once, so this is a loop. `--once` runs one cycle.
ENTRYPOINT ["/usr/local/bin/quipman-backup"]
CMD []
