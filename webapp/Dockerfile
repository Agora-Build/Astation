FROM nginx:1.28-alpine

ENV STATION_RELAY_UPSTREAM=station-relay-server:3000

# nginx official entrypoint renders templates from /etc/nginx/templates/*.template
COPY nginx.conf /etc/nginx/templates/default.conf.template
COPY . /usr/share/nginx/html

ARG ASTATION_WEBAPP_SOURCE_TREE=
RUN if [ -n "$ASTATION_WEBAPP_SOURCE_TREE" ]; then \
      echo "$ASTATION_WEBAPP_SOURCE_TREE" | grep -Eq '^[0-9a-f]{40}$' || exit 1; \
    fi; \
    mkdir -p /usr/share/nginx/html/.well-known; \
    printf '{"version":1,"source_tree":"%s"}\n' "$ASTATION_WEBAPP_SOURCE_TREE" \
      > /usr/share/nginx/html/.well-known/astation-webapp-build.json

# Frontend-only readiness. /health reaches the relays, and the ingress drops an
# unhealthy container, so a relay outage would also take down static pages.
# Coolify's check replaces this one when enabled; give it the same path.
HEALTHCHECK --interval=5s --timeout=3s --start-period=5s --retries=3 \
    CMD wget -q -O /dev/null http://127.0.0.1/.well-known/astation-webapp-build.json || exit 1

EXPOSE 80
