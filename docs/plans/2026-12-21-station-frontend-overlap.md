# Station frontend overlap (issue #109)

Status: prepared on 2026-12-21, not applied. Nothing on Volumetric, in Coolify
or in Cloudflare has changed. This plan moves `station-dev.agora.build` from
the frontend's fixed host port to the existing Coolify proxy (Traefik), so
Coolify can replace the frontend with health-gated overlap instead of a gap.

## What happens today

Observed read-only on 2026-12-21. The dev Station runs on Volumetric (Genie
runs an unrelated local compose stack on port 8080).

| Fact | Evidence |
| --- | --- |
| One frontend container, `c0wwgk4c0owk0w4gsww4k0ss-<timestamp>`, image `station-webapp:main`, publishes `0.0.0.0:3010->80`, network `coolify` only. | `docker ps`, `docker inspect` (ports, networks) |
| Coolify 4.7.13 runs its health check `GET http://localhost:80/health` every 5 s, 10 retries. `/health` is proxied to the relays. | `docker inspect --format '{{json .Config.Healthcheck}}'` |
| The cloudflared connector (container `cloudflared`, default `bridge` network, remotely managed tunnel `d7e78923-8981-4fda-9f12-7aa9e36a739a`) sends `station-dev.agora.build` to `http://172.17.0.1:3010` since configuration version 61 (2026-12-08). Versions 56–60 used `http://10.0.0.1:3010`, which is the LAN router. | cloudflared's `Updated to new configuration` log lines, filtered to this hostname; `ip route` |
| Traefik v3.6.6 (`coolify-proxy`) publishes 80/443 on all addresses, sits on `coolify` as `10.0.1.2`, watches Docker (only `traefik.enable=true`) and the file directory `/traefik/dynamic/` (host `/data/coolify/proxy/dynamic/`), and has an HTTP-01 `letsencrypt` resolver. | `docker inspect` (args, ports, networks, mounts) |
| The frontend's Traefik labels define routers `http-0-c0wwgk4c0owk0w4gsww4k0ss` (entrypoint `http`, middleware `redirect-to-https`) and `https-0-…` (`tls.certresolver=letsencrypt`), each with a service on port 80. The labels use the older `gzip` middleware, so Coolify applies stored custom labels rather than generating them. | `docker inspect --format '{{json .Config.Labels}}'` |
| The HTTPS router has no valid certificate: HTTP-01 challenges for this name reach nginx through the tunnel, not Traefik. | issue #109 comment of 2026-11-21 (self-signed) and the resolver configuration |
| Relays have no host port and use fixed container names (`<uuid>`), so they are not rolling-updated either; two replicas keep the cluster up. Not part of this change. | `docker ps`, `docker inspect` |

Coolify 4.7.13 (`ApplicationDeploymentJob::rolling_update`) only rolls an
application when it has no port mappings, no consistent container name, is not
a preview and has no fixed IP. Otherwise it logs `Application has ports mapped
to the host system, rolling update is not supported.`, stops the old container
and then starts the new one. Only one container can bind host port 3010, and
the tunnel points at that port, so every replacement leaves no listener for
about 30 s. #109's observers recorded 10–16 failed rounds of 502s and 5–8
failed identity upgrades per replacement.

When rolling, Coolify starts the new container, waits for its Docker health
check, waits the drain time (default 5 s) unless the proxy labels changed, and
stops the old container with the stop grace period (default 30 s).

## Target route

```
Cloudflare edge (TLS) ─ tunnel ─ cloudflared (bridge network)
  └─ http://172.17.0.1:80 ─ Traefik entrypoint http
       router station-dev-tunnel@file (no redirect, retry)
         └─ service http-0-c0wwgk4c0owk0w4gsww4k0ss@docker
              = every healthy frontend container on the coolify network
                └─ nginx ─ station-relay-server:3000 (both relays)
```

Decisions:

- **Plain HTTP to Traefik.** The hop stays on the host, like today's hop to
  port 3010. A verified origin certificate would need a Cloudflare Origin CA
  certificate in Traefik plus a CA pool in the tunnel, or a DNS-01 resolver with
  a Cloudflare API token in the proxy. Neither secures anything this hop
  exposes. Use `172.17.0.1`, the address cloudflared already uses, so cloudflared
  itself stays unchanged.
- **A file-provider router, not new container labels.** It needs no frontend
  redeploy, so it can be tested while port 3010 still serves. It keeps the
  frontend's Traefik labels unchanged; with changed labels, Coolify skips the
  drain and Traefik drops a route that two containers define differently. It
  can also carry a retry middleware, and rollback is deleting one file.
- **Retry is required.** Traefik 3.6 removes a container from its load
  balancer only on Docker `die` or an unhealthy status. nginx's graceful stop
  closes its listener immediately but keeps running until held WebSockets end
  or the 30 s grace runs out. During that time Traefik still sends about half
  of new connections to the closed port. Traefik's retry middleware only
  retries when nothing was written to the backend (connection refused), so it
  is safe for POSTs, and the next attempt goes to the new container.
- **The health check must not reach the relays.** Traefik does not route to a
  container that is starting or unhealthy. With `/health`, a relay outage
  longer than retries × interval would remove the frontend, so static pages
  would fail too. The frontend now checks its own build marker,
  `/.well-known/astation-webapp-build.json`.

The Traefik dynamic configuration (`station-dev-tunnel.yaml`):

```yaml
http:
  routers:
    station-dev-tunnel:
      entryPoints:
        - http
      rule: Host(`station-dev.agora.build`)
      # Above Coolify's redirecting router, whose priority is its rule length (50).
      priority: 1000
      service: http-0-c0wwgk4c0owk0w4gsww4k0ss@docker
      middlewares:
        - station-dev-retry
  middlewares:
    station-dev-retry:
      retry:
        attempts: 4
        initialInterval: 50ms
```

## Repository changes (this branch)

- `webapp/Dockerfile`: `HEALTHCHECK` on the build marker. CI checks that the
  image becomes healthy with no reachable relay. Coolify's enabled check
  replaces the image's, so Coolify's path changes too (step 1).
- `.github/scripts/observe-station.mjs`: the rollout observer. Each round
  requests `/health` (200, `status: ok`), the build marker (200, source tree),
  an unauthenticated hosted-API route (401) and a fresh identity upgrade (101,
  valid accept). Optional held links answer pings. The relay ends an identity
  link that has not proved a key after 10 s, so held links renew then; any
  other close counts as a drop, and the reconnect time is recorded. `--via`
  sends requests to another transport with the public Host header. Writing
  `-- <command>` wraps a deployment. It writes JSONL samples and a summary,
  including a run-length list of frontend sources, so an overlap's alternation
  shows. It is self-contained, so it can be copied to Volumetric.
- `deploy-station.yml`: the webapp deployment runs inside the observer, and
  the samples are uploaded as the `frontend-rollout-<attempt>` artifact. The
  observer only reports until the repository variable `STATION_FRONTEND_OVERLAP`
  is `true`; after that, any failed sample fails the run. The final check also
  requires the frontend marker to match the commit's `webapp/` tree.

Merging changes the `webapp/` tree, so it triggers one more replacement in the
old style. Its gap is expected, and the observer records it.

## Who does what

| Step | Who | Access |
| --- | --- | --- |
| 1. Health check path, drain time, settings check | Coolify admin | Coolify UI on `smt.agora.build`, or an API token with `write`; the deploy secret only has `deploy` and `read` |
| 2. Review and merge this branch | Owner | GitHub write; the workflow deploys |
| 3. Add the Traefik dynamic configuration | Coolify admin | Coolify UI, Servers → Volumetric → Proxy → Dynamic Configurations, or root on Volumetric for `/data/coolify/proxy/dynamic/` |
| 3. Observe from cloudflared's network | Anyone with `ssh Volumetric` and Docker on it | Runs a temporary `node:22-alpine` container |
| 4. Canary route and DNS record | Cloudflare admin | Zero Trust tunnel edit on the account; DNS edit on `agora.build` |
| 5. Switch the public route, and its rollback | Cloudflare admin | Zero Trust tunnel edit |
| 6. Clear Port mappings and Deploy | Coolify admin | Coolify UI |
| 7. Source-changing deploy | Owner | GitHub write, or a manual workflow run |
| 7. Image-tag rollback | Coolify admin | Coolify UI |
| 7. `STATION_FRONTEND_OVERLAP=true`; remove the canary | Owner; Cloudflare admin | GitHub repository variables; Zero Trust and DNS |
| 3–7. Public checks and observers | Anyone | Node 22 on this Mac; public HTTPS only |

## Cutover

Run every observer from this repository's root unless noted. Keep its exit
status and summary as evidence.

```bash
APP=c0wwgk4c0owk0w4gsww4k0ss
ORIGIN=https://station-dev.agora.build
frontend() { ssh Volumetric "docker ps --filter label=coolify.applicationUuid=$APP --format '{{.Names}}\t{{.Ports}}\t{{.Status}}'"; }
traefik_labels() { ssh Volumetric "docker inspect --format '{{json .Config.Labels}}' \$(docker ps -q --filter label=coolify.applicationUuid=$APP)" | jq -S 'with_entries(select(.key | startswith("traefik.")))'; }
```

**Step 1 — Coolify settings with no deploy.** In the application
`station-dev-webapp`:

- Healthcheck: keep it enabled; set Path to
  `/.well-known/astation-webapp-build.json`, Port 80. Coolify must keep its
  check enabled. If it is disabled, Coolify skips the health wait and stops the
  old container while Traefik still treats the new one as starting.
- Advanced: Container naming must stay generated (not "Consistent name");
  set Rolling update drain time to `10`; keep Stop grace period at the default
  of 30.
- General: Custom Docker options must not contain `--ip`. Leave Port
  mappings at `3010:80` for now.

Save the settings but don't deploy. The next deployment applies them.

**Step 2 — merge and deploy (repo).** Merging deploys the frontend through the
workflow, still in the old style. Afterwards:

```bash
frontend                                   # one container, 0.0.0.0:3010->80/tcp, healthy
ssh Volumetric "docker inspect --format '{{json .Config.Healthcheck.Test}}' \$(docker ps -q --filter label=coolify.applicationUuid=$APP)"   # path is the build marker
traefik_labels > traefik-labels-before.json
```

**Step 3 — Traefik route, tested from cloudflared's network.** Add
`station-dev-tunnel.yaml` (content above) under Dynamic Configurations.
Traefik loads it within a second. Then:

```bash
ssh Volumetric "curl -sS -o /dev/null -w '%{http_code}\n' -H 'Host: station-dev.agora.build' http://127.0.0.1/health"   # 200; 30x means the redirecting router still wins
scp .github/scripts/observe-station.mjs Volumetric:/tmp/observe-station.mjs
for via in http://172.17.0.1:3010 http://172.17.0.1:80; do
  ssh Volumetric "docker run --rm --network bridge -v /tmp/observe-station.mjs:/observe-station.mjs:ro node:22-alpine \
    node /observe-station.mjs --origin $ORIGIN --via $via --interval 2 --duration 300 --held 2"
done
```

Pass: both runs exit 0 with zero failures and zero held drops. The run through
port 80 must match the baseline through port 3010.

**Step 4 — canary hostname over real HTTPS.** In Zero Trust → Networks →
Tunnels → this tunnel → Published application routes, add subdomain
`station-dev-ingress`, domain `agora.build`, service HTTP `172.17.0.1:80`.
Under HTTP Settings, set HTTP Host Header to `station-dev.agora.build`. This
one-label name is covered by the `*.agora.build` edge certificate. Then:

```bash
git fetch origin
STATION_URL=https://station-dev-ingress.agora.build STATION_REQUIRE_REDIS=1 STATION_MIN_REPLICAS=2 \
  STATION_EXPECTED_COMMIT="$(git rev-parse origin/main)" STATION_EXPECTED_WEBAPP_TREE="$(git rev-parse origin/main:webapp)" \
  node .github/scripts/verify-station.mjs
node .github/scripts/observe-station.mjs --origin https://station-dev-ingress.agora.build --interval 2 --duration 900 --held 2 --out canary.jsonl
```

Pass: the verifier passes, which covers root, health, assets, MIME and CSP
headers, the frontend tree, and `/ws` and `//ws` upgrades. The observer exits
0 with zero drops and a renewal roughly every 10 s per held link.

Anonymous identity links last about 10 s, so they do not exercise long-lived
connections. Traefik's 60 s request read timeout does not apply to upgraded
connections, because Go's HTTP server clears connection deadlines when Traefik
hijacks one (`net/http` `hijackLocked`). Confirm this with real clients after
step 5.

**Step 5 — switch the public route.** Snapshot the tunnel configuration
first. The dashboard shows the current value `http://172.17.0.1:3010`. Through
the API (token with Cloudflare Tunnel edit):

```bash
api=https://api.cloudflare.com/client/v4/accounts/<account-id>/cfd_tunnel/d7e78923-8981-4fda-9f12-7aa9e36a739a/configurations
curl -fsS -H "Authorization: Bearer $CF_TUNNEL_TOKEN" "$api" > tunnel-before.json
jq -e '.result.config.ingress[] | select(.hostname == "station-dev.agora.build") | .service == "http://172.17.0.1:3010"' tunnel-before.json
jq '{config: (.result.config | .ingress |= map(if .hostname == "station-dev.agora.build" then .service = "http://172.17.0.1:80" else . end))}' \
  tunnel-before.json > tunnel-switch.json
jq '{config: .result.config}' tunnel-before.json > tunnel-rollback.json
```

`tunnel-before.json` lists other projects' routes. Keep it in the protected
operator directory, not in Git. Start an observer that runs across the switch:

```bash
node .github/scripts/observe-station.mjs --origin "$ORIGIN" --interval 2 --duration 1200 --held 2 --out switch.jsonl
```

After two minutes, apply the switch: either edit the route's service to
`172.17.0.1:80` in the dashboard, or run
`curl -fsS -X PUT -H "Authorization: Bearer $CF_TUNNEL_TOKEN" -H 'Content-Type: application/json' --data @tunnel-switch.json "$api" | jq '.success, .result.version'`.

Pass: zero failed samples; at most one drop per held link at the switch, each
reconnecting on its first attempt. Then run `verify-station.mjs` against
`$ORIGIN` as in step 4. Check that long-lived real clients, such as Truck's
Astation and the Atem hosts on station-dev, stay connected through Traefik for
at least 15 minutes without reconnecting. Use Astation's live host messaging
status and the relay logs. Keep port 3010 and soak for at least 24 h, or as
long as the owner wants. Until step 6, any frontend replacement still has a
gap, now seen as Traefik 503 or 404 instead of 502.

**Step 6 — remove the fixed port: the first overlapping replacement.** Gate:
steps 3–5 passed, and the soak showed no route errors. In General, clear Port
mappings, save, then Deploy. Run the observer from this Mac for the whole
deployment, starting 2 minutes before and stopping 2 minutes after:

```bash
node .github/scripts/observe-station.mjs --origin "$ORIGIN" --interval 2 --duration 900 --held 2 --out overlap-1.jsonl
```

Pass, all of:

- The Coolify deployment log contains `Rolling update started.`,
  `New container is healthy.`,
  `Waiting 10 seconds for the proxy to send traffic to the new container.`
  and `Rolling update completed.`. It does not contain `rolling update is not
  supported` or `The proxy labels changed`.
- The observer exits 0: no failed HTTP sample and no failed fresh upgrade.
  Held links drop at most once each and reconnect on the first attempt.
  `sources` may alternate during the drain.
- `frontend` shows one container with `80/tcp` and no host port, healthy.
  `traefik_labels | diff traefik-labels-before.json -` is empty.

**Step 7 — a real source change and a rollback.** Merge a small `webapp/`
change, or dispatch the workflow manually, which always redeploys the
frontend. Run the observer from this Mac as in step 6, in addition to the
workflow's own observer. Then roll back by setting the Docker image Tag to
`sha-<previous main commit>` and choosing Deploy, observed the same way, then
restore `main` and Deploy again. Each pass needs the step 6 criteria and the
marker's final source tree. Then:

- Set the repository variable `STATION_FRONTEND_OVERLAP=true` so a deployment
  with any gap fails.
- Update DEPLOY.md: the frontend has no host port, and the tunnel origin is
  `http://172.17.0.1:80` through `station-dev-tunnel@file`.
- Remove the canary route and its DNS record, then post the evidence on #109.

## Rollback

| After step | Undo | Effect |
| --- | --- | --- |
| 1 | Restore the health check path `/health` and drain time 5 | Applies at the next deploy |
| 3 | Delete `station-dev-tunnel.yaml` | Immediate; public traffic never used it |
| 4 | Delete the canary route and its DNS record | Immediate |
| 5 | Set the route's service back to `http://172.17.0.1:3010` (dashboard), or `PUT --data @tunnel-rollback.json` | Seconds, as the tunnel configuration reaches the connector; port 3010 is still mapped |
| 6, deploy unhealthy | None needed | Coolify logs `New container is not healthy, rolling back to the old container.` and the old container keeps serving |
| 6, route problem afterwards | Set Port mappings back to `3010:80` and Deploy (an old-style replacement with one gap), then apply the step 5 rollback | About 30 s gap, as today |
| 7, bad frontend build | Image Tag `sha-<good commit>`, then Deploy (rolling) | No gap |

## Behavior to expect afterwards

- An established WebSocket on the old container ends when that container stops
  (at most the 30 s stop grace). The client reconnects and lands on the new
  container. The held-link samples measure this.
- station-dev now depends on Traefik. A Coolify proxy restart or upgrade
  interrupts it, along with every other Coolify application on Volumetric.
- Traefik v3 limits reading a whole request, including the body, to 60 s by
  default. Before this change, nginx only bounded the time between reads. A
  16 MB skills batch uploaded at under about 2 Mbit/s would fail at the
  ingress. If that ever happens, raise the http entrypoint's
  `respondingTimeouts.readTimeout` in the proxy configuration.
- The plain-HTTP router answers on port 80 from the LAN and tailnet, as port
  3010 does today.
- Once the tunnel reaches Traefik, Let's Encrypt HTTP-01 challenges for this
  name can succeed, so the unused HTTPS router may get a real certificate.
  This is harmless.
- A POST sent on a pooled keep-alive connection at the exact moment nginx
  closes it is not retried, because Traefik retries only before writing. This
  is rare.
- Changing the frontend's Domains, Force HTTPS or labels, or resetting to
  Coolify-generated labels, changes the Traefik labels. The next deploy then
  skips the drain and has a short gap. Make such changes in a separate,
  observed deploy. If the first-domain service name `http-0-<uuid>` changes,
  update the dynamic configuration first.
