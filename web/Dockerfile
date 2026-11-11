# SPDX-License-Identifier: AGPL-3.0-or-later
# The web component of the Travelling Quipman Flux app: the nginx base of the app's own frontend
# image, serving the page and config that each API release writes to /quipman-page. Our own tag
# never moves, so FluxOS's 6-hourly image check never redeploys the app for it.
FROM nginxinc/nginx-unprivileged:1.30.6-alpine@sha256:f5116ed4606f3eb015dd4a8e28cb9b351476dc0ad4bc6e9f93b19cec130cdf03

USER root
RUN rm -rf /usr/share/nginx/html && ln -s /quipman-page/html /usr/share/nginx/html
COPY --chmod=0755 entrypoint.sh /usr/local/bin/quipman-web
USER 101

ENV NGINX_ENVSUBST_TEMPLATE_DIR=/quipman-page/conf \
    NGINX_ENTRYPOINT_LOCAL_RESOLVERS=1
ENTRYPOINT ["/usr/local/bin/quipman-web"]
