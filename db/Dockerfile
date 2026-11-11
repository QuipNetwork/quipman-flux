# SPDX-License-Identifier: AGPL-3.0-or-later
#
# The db component of the Travelling Quipman Flux app: the app's own PostGIS image, plus a restore
# from Storj when the data directory is empty. A host move gives the app an empty volume, and the
# share links and QPU usage in this database cannot be recreated, so it FAILS CLOSED: when a backup
# should exist but cannot be read, postgres does not start.
#
# Build context is the repository root:  docker build -f db/Dockerfile .
FROM docker.io/postgis/postgis:18-3.6@sha256:4a43e3c3e5d55b9208240fc71db543b79c638766280c625a425bd0a2390989c4

COPY --from=docker.io/rclone/rclone:1.75.2@sha256:2687085f718d3c628f7fdfb77c52a1d344332aed543110bb88088f2c70d43eb5 /usr/local/bin/rclone /usr/local/bin/rclone

# rclone holds the Storj key here, so the bundle it trusts must not hold the forged eMudhra chain
# (QUI-1959, parent QUI-1923). The build fails if it does.
COPY trust-store/assert-fixed-bundle.sh /tmp/assert-fixed-bundle.sh
RUN sh /tmp/assert-fixed-bundle.sh /etc/ssl/certs/ca-certificates.crt && rm /tmp/assert-fixed-bundle.sh

COPY lib/rclone-env.sh /usr/local/lib/quipman-rclone-env.sh
# Every remote comes from the environment; no config file.
ENV RCLONE_CONFIG=/dev/null
# 00- runs before the image's 10_postgis.sh, whose CREATE EXTENSION IF NOT EXISTS then finds the
# restored extensions.
COPY --chmod=0755 db/restore-on-empty.sh /docker-entrypoint-initdb.d/00-restore-on-empty.sh
COPY --chmod=0755 db/entrypoint.sh /usr/local/bin/quipman-db-entrypoint
ENTRYPOINT ["/usr/local/bin/quipman-db-entrypoint"]
# Declaring ENTRYPOINT clears the inherited CMD.
CMD ["postgres"]
