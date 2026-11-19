# SPDX-License-Identifier: AGPL-3.0-or-later
# The web component of the Travelling Quipman Flux app: the nginx base of the app's own frontend
# image, serving the page and config that each API release writes to /quipman-page, behind one
# login, with its log shipped to observe. Our own tag never moves, so FluxOS's 6-hourly image
# check never redeploys the app for it.
FROM nginxinc/nginx-unprivileged:1.30.6-alpine@sha256:f5116ed4606f3eb015dd4a8e28cb9b351476dc0ad4bc6e9f93b19cec130cdf03

USER root
# nginx 1.30.7 carries the 2026-11-18 security fixes, and no unprivileged 1.30.7 image exists yet.
# Upgrade from nginx.org, whose signing key this base already trusts. The modules move with nginx
# because each is built for one nginx version. The base's non-root nginx.conf is kept.
RUN apk add --no-cache --repository https://nginx.org/packages/alpine/v3.24/main \
      nginx=1.30.7-r1 \
      nginx-module-geoip=1.30.7-r1 \
      nginx-module-image-filter=1.30.7-r1 \
      nginx-module-njs=1.30.7.1.0.2-r1 \
      nginx-module-xslt=1.30.7-r1 \
 && [ "$(nginx -v 2>&1)" = "nginx version: nginx/1.30.7" ] \
 && grep -q '^pid  */tmp/nginx.pid;' /etc/nginx/nginx.conf \
 && rm -f /etc/nginx/nginx.conf.apk-new /etc/nginx/conf.d/default.conf.apk-new
RUN rm -rf /usr/share/nginx/html && ln -s /quipman-page/html /usr/share/nginx/html

# The log collector: the official otelcol-k8s distribution (filelog in, OTLP out), one static
# binary. The checksum is the release's own .sha256.
ARG OTELCOL_VERSION=0.164.0
ARG OTELCOL_SHA256=315c86be0ee945c1da31eb4bb6f4baf47fafbfbda816aefba5da63126b107bd9
RUN wget -q -O /tmp/otelcol.tar.gz \
      "https://github.com/open-telemetry/opentelemetry-collector-releases/releases/download/v${OTELCOL_VERSION}/otelcol-k8s_${OTELCOL_VERSION}_linux_amd64.tar.gz" \
 && echo "${OTELCOL_SHA256}  /tmp/otelcol.tar.gz" | sha256sum -c -s \
 && tar -xzf /tmp/otelcol.tar.gz -C /usr/local/bin otelcol-k8s \
 && rm /tmp/otelcol.tar.gz \
 && /usr/local/bin/otelcol-k8s --version | grep -q " ${OTELCOL_VERSION}\$"

# The base logs every request with the full address and X-Forwarded-For; 00-quipman.conf logs the
# network only.
RUN sed -i '/^ *access_log  *\/var\/log\/nginx\/access\.log  *main;$/d' /etc/nginx/nginx.conf \
 && ! grep -q 'access_log' /etc/nginx/nginx.conf \
 && install -d -m 0755 /usr/local/lib/quipman-web
COPY --chmod=0644 00-quipman.conf /etc/nginx/conf.d/00-quipman.conf
COPY --chmod=0644 spool.awk otelcol.yaml /usr/local/lib/quipman-web/
COPY --chmod=0755 entrypoint.sh /usr/local/bin/quipman-web
USER 101

ENV NGINX_ENVSUBST_TEMPLATE_DIR=/quipman-page/conf \
    NGINX_ENTRYPOINT_LOCAL_RESOLVERS=1
ENTRYPOINT ["/usr/local/bin/quipman-web"]
