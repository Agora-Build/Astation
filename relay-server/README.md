# Station Relay Server

Secure relay and session management server for Astation ecosystem.

**Services:** WebSocket Relay (Atem ↔ Astation), RTC Sessions (web screen sharing)
**Security:** Rate limiting, input validation, CORS
**Status:** ✅ Production Ready | Test suite passing

`GET /health` returns `200` when the relay and its configured Vault store are ready,
and identifies the active store as `memory` or `postgres`. It also reports
`redis` (`disabled`, `ok`, `unavailable`) and `replicas` (live relay replicas),
and returns `503` while Redis is unreachable (`{"status":"unhealthy","redis":"unavailable"}`)
or the relay is draining (`{"status":"draining"}`).
Every response includes `version` (the Cargo package version) and
`build_commit` (the full Git commit embedded at compile time, or `unknown`
for builds without metadata). The deployment and release workflows set
the Docker build argument `ASTATION_BUILD_COMMIT`; for a local Cargo build,
set that environment variable when compiling. Changing a running container's
environment does not change its reported commit.

The relay runs as one instance with everything in memory, or, with
`REDIS_URL`, as several replicas sharing rooms, sessions and rate limits
through Redis/Valkey (design: [`docs/specs/2026-09-30-relay-multi-replica.md`](../docs/specs/2026-09-30-relay-multi-replica.md)).
`GET /metrics` serves per-replica Prometheus text (sockets by role, rooms,
bus publish/receive, Redis latency histogram and errors, slow-client closes,
rate-limit refusals). It is outside rate limiting, **unauthenticated**, and
**not** proxied by the webapp nginx (which answers 404): it relies on network
isolation, so scrape each relay container directly on the internal network.
The standalone `docker-compose.yml` publishes port 3000 on the host, which
exposes `/metrics` too: firewall that port or bind it to localhost
(`"127.0.0.1:3000:3000"`). `relay_rate_limited_total{kind="http"}` counts
refusals by the shared limiter only; the per-replica governor's `429`s
are not counted.

On SIGTERM a relay drains: `/health` and new `/ws` upgrades get `503`, every
WebSocket is closed with `1012` (reconnect), its room entries are withdrawn,
and in-flight HTTP gets at most 5 s more. A second SIGTERM exits at once (143;
SIGINT 130).

Each WebSocket's send queue holds at most 1,000 frames or 4 MB
(`MAX_QUEUED_FRAMES`, `MAX_QUEUED_BYTES` in `src/cluster/local.rs`); a frame
that doesn't fit is dropped, and a client whose queue stays full for 10 s is
closed with `1013`.

With Redis, a frame for a socket on another replica travels over Valkey
pub/sub. A message over 8 MiB serialized (`BUS_MAX_FRAME_BYTES` in
`src/cluster/bus.rs`) is not published: it is dropped with a warning and
counted in `relay_bus_oversize_dropped_total`, since Valkey would disconnect
the receiving replica's subscriber (`client-output-buffer-limit pubsub`, hard
32 MB by default). Frames between sockets on one replica are unaffected.

Each replica accepts at most 200 concurrent `/ws` connections per client IP
(`RELAY_WS_MAX_PER_IP`); the next upgrade gets `429` "Too many WebSocket
connections from this address" until one closes. The count is per replica, so
behind N replicas one IP can hold up to about N × the limit. The client IP is
`CF-Connecting-IP`, then the first `X-Forwarded-For` entry, then `X-Real-IP`,
then the peer address. Cloudflare sets `CF-Connecting-IP` itself, so in
production it can't be forged; a relay reachable without Cloudflare in front
trusts client-sent `X-Forwarded-For`/`X-Real-IP` and its per-IP limit can be
dodged. A room holds at most 2 pending (not yet verified) Astation sockets
from one client IP (the same address as above) and 32 in all
(`MAX_PENDING_ASTATIONS_PER_IP`, `MAX_PENDING_ASTATIONS_PER_ROOM` in
`src/relay.rs`); one more is closed with `1013`.

---

## Quick Start

### Development
```bash
# Local
export CORS_ORIGIN=* RUST_LOG=debug
cargo run

# Docker
docker compose -f docker-compose.dev.yml up
```

### Production
```bash
# 1. Configure
cp .env.example .env
# Edit: CORS_ORIGIN=https://station.agora.build
#       PUBLIC_BASE_URL=https://station.agora.build

# 2. Deploy
docker compose up -d
```

### Production (Coolify on Volumetric)

Every push to `main` builds the relay and webapp `:main` images, deploys both
through Coolify, and verifies public HTTPS and the identity WebSocket. See the
[production deployment guide](../DEPLOY.md#station-on-volumetric-coolify) for
application IDs, GitHub secrets, runtime configuration, and Cloudflare routing.

**URLs:**
- Production: `https://station.agora.build`
- Configured Stoa app: `https://station.agora.build/stoa/` (available after this change is deployed)
- Configured Agent app: `https://station.agora.build/agent/` (offline browser preview)
- Legacy staging alias: `https://station-staging.agora.build` (same deployment)
- Dev: `http://localhost:3000`

The webapp serves the offline Agent preview at `/agent/?preview=1`. Live
sessions use Astation's authenticated r9 channel on the selected carrier. See
the [Agent guide](../docs/agent-chat.md) and [Remote Terminal setup](../docs/remote-terminal.md).

---

## API Reference

### Station Integrations

The default `https://station.agora.build` is built in; only custom Stations
need user registration and proof of control. Both use the same native service
approval, protected provisioning and authenticated background feed polling.
The typed hosted agent handlers remain hard-disabled
until the joint live release gate passes. See the
[API contract](../designs/protocol/station-hosted-agent-api.md),
[lifecycle](../designs/protocol/station-integration-lifecycle.md) and
[operator setup](../DEPLOY.md#station-integrations).

### WebSocket Relay (Pairing and Reconnect)
Atem <-> Astation message relay via pairing codes and persistent identity rooms.

- `POST /api/pair {hostname}` → `{code}` - Create pairing room (10min expiry)
- `DELETE /api/pair/:code` → `{closed: true}` - Close a room; `409 {"error":"room is owned by a registered Astation"}` when the code has a registered Astation key
- `WS /ws?role={atem|astation}&code={CODE}` - Connect and relay messages

For identity-room reconnects, the relay is the transport, not the device
authenticator. Astation sends a v2 challenge, verifies the Atem HMAC proof, and
only then returns `authenticated`. The relay does not derive bindings from that
traffic. See [`SECURITY.md`](SECURITY.md) for the security status.

A host the device list doesn't name as current gets `host_route_refused` with
`unknown_host`. When the shared core says the proof is a removed host's, its
link stays open for 60 seconds and answers `membership_fetch` up to and
including the entry that removed the host; every other frame is ignored. The
link is no route: rooms, presence and the host's recorded network know nothing
of it, and a room whose Astation is connected drops it at the refusal. It counts
toward `RELAY_WS_MAX_PER_IP`. Every other refusal is silent while the room's
Astation is connected, because that Astation may be pairing the host.

### Astation relay identity + session bindings
Exact spec: [`docs/knowledge-sync-plan.md`](../docs/knowledge-sync-plan.md),
"Extension: Astation proof-of-possession + durable pairing". All frames are
raw JSON text on the `role=astation` socket; the relay handles them itself and
never forwards them to Atems.

1. Relay → Astation, first frame on every `role=astation` socket:
   `{"type":"relayAuthChallenge","protocol":"relay-auth-1","challenge":"<64 lowercase hex>"}`
2. Astation → relay, within 10 s:
   `{"type":"relayAuth","astation_id":"<room code>","public_key":"<hex>","signature":"<hex>"}`
   - `public_key`: P-256 X9.63 uncompressed, 65 bytes (130 hex chars, `04…`);
     either case, compared lowercase.
   - `signature`: DER ECDSA (SHA-256) over the UTF-8 string
     `station-relay-auth-v1\n<challenge>\n<astation_id>`.
3. Relay → Astation:
   `{"type":"relayAuthResult","status":"registered|verified|rejected","message":"<text>"}`
   - `registered`: no key existed for this code; this key is now it (TOFU).
   - `verified`: the proof matches the registered key.
   - `rejected`: wrong key, bad signature/encoding, `astation_id` ≠ the room
     code, late answer, no answer in 10 s (pending sockets), or the database
     is unavailable while registering a new key. The socket is then closed.
4. Only after `registered`/`verified`, Astation → relay:
   `{"type":"relaySessions","sessions":["<session_id>", …],"hosts":{"<session_id>":{"host":"<atem_device_id>","genesis":"<device list>"}, …}}`
   (full resync; bindings become exactly this set; at most 1000 ids),
   `{"type":"relayBind","session_id":"<id>","host":"<atem_device_id>","genesis":"<device list>"}`,
   `{"type":"relayUnbind","session_id":"<id>"}`.
   Relay → Astation acks (clients only need `ok`):
   - `{"type":"relayAck","for":"relayBind","ok":true}` (same for `relayUnbind`,
     which is idempotent)
   - `{"type":"relayAck","for":"relaySessions","ok":true,"skipped":<n>}` —
     `skipped` counts listed sessions bound to another Astation (left alone)
   - `{"type":"relayAck","for":"<type>","ok":false,"message":"<text>"}` — not
     verified, more than 1000 ids, an invalid `session_id` (empty, over 128
     chars, or anything but visible ASCII), `relayBind` of a session bound to another
     Astation, or an identity-store error. Nothing is changed.

Connection states: every socket is **pending** — no room ownership, no Atem
traffic or `relay_event` notifications — until it registers the room's key
(trust on first use) or proves the registered one, then it replaces the room
owner. The one exception is a short-lived API-created pairing room: its
joiner owns it at once but cannot bind. A socket also goes pending when the room already has a verified owner,
even if this replica's key cache doesn't know the key yet (the room directory
is authoritative); its proof is then checked against the database. Registered keys are cached in memory (loaded at startup, written
through on registration): connects do no database I/O and a cached key
verifies even while the database is down; a different key forces a re-read
(admin reset) before rejection. Bindings live in Postgres (`astation_keys`, `session_bindings`) and are
the only sessions a host's calls accept (memory, skills, vaults, repos documents
and credentials); they expire after 7 days without use.

### RTC Sessions
Web screen sharing with up to 8 participants.

- `POST /api/rtc-sessions {app_id, channel, token, host_uid}` → `{id, url}` - Create session (4hr expiry)
- `GET /api/rtc-sessions/:id` → `{app_id, channel, host_uid}` - Get session info
- `POST /api/rtc-sessions/:id/join {name}` → `{app_id, channel, token, uid}` - Join session (assigns unique UID)

### Vault
See the [Vault storage design](../docs/vault-storage.md) for versioning,
transaction boundaries, and the exact current access predicates.

Durable, append-only, versioned shared context store for collaborating atems.
Backed by Postgres (`DATABASE_URL`). Callers and scopes are described under
[Scopes](#scopes-on-memory-skills-and-vaults-atem-v0200) below.

- `POST /api/vault {summary, scope, host, group, repo}` → `{vault_id}` - Create a vault in a scope
- `GET /api/vault` → `[{vault_id, summary, scope, host, group, repo, entries, last_writer, last_written_at}]` - List the vaults the caller is sent, oldest first. `entries` counts its entries, and the last two are `null` while it has none
- `GET /api/vault/:id [?since=<seq>&history=true]` → `[VaultEntry]` - Read (current view or history)
- `POST /api/vault/:id {text, entry_id?}` → `{entry_no, version, seq}` - Append (no `entry_id`) or override (with `entry_id`)
- `POST /api/vault/:id/summary {text}` → `{}` - Update summary
- `POST /api/vault/:id/scope {scope, host, group, repo}` → `{}` - Move the vault to another scope. It keeps its id, entries and history
- `DELETE /api/vault/:id` → `{}` - Delete the vault with its entries and history. Only a manager's app
- `POST /api/vault/:id/encryption {summary?, repo?, entries}` → `{}` - Seal listed rows again under a new account key. `repo` is the new hash of a vault whose scope is `repo`

A vault of another account is `403`. One the caller isn't sent is `404`, on every call.

### Scopes on memory, skills and vaults (Atem v0.20.0)
Atem's `scopes.md` is the contract. Migration 0066 adds the fields and starts
the memory, skill and vault tables empty.

**Who calls.** A current host or a manager's app, nobody else:

- A host: `Authorization: session <session_id>` and `?id=<atem_id>`. The id
  must be the host the session is bound to, and that host must be current in
  the session's device list.
- A manager's app: `Authorization: Bearer <access token>`,
  `?id=<device id>&genesis=<its device list>` and its device's signature
  (below). The login must own that list, and the list must name the device as
  a manager in effect.
- `401` without a bound session or a login, `400` without `?id=` (or an app's
  `genesis`), `403` otherwise. No row is read or written before this passes.
  The id is recorded as a vault's `created_by` and an entry's `writer_id`.

**Calls from an app** carry its device's signature: every memory, skill and
vault call, reads and writes alike, and `PUT /api/group-repos/:repos_hash`.

- `Astation-Device-Time: <milliseconds since the Unix epoch>`, in decimal digits.
- `Astation-Device-Signature: <signature>`: its 64 bytes in base64url without
  padding, as the custody read's `Astation-Custody-Signature` (P-256: `r || s`,
  low S).

The device signs with the `auth_key` the device list holds for it at the
Station's head, over
`enc(["astation-rows-request-v1", jcs({"body_sha256", "device_id", "genesis_hash", "method", "path", "time"})])`,
with the shared core's `enc` and `jcs`, as the custody read:

| Field | Value |
|---|---|
| `body_sha256` | Lowercase hex of the SHA-256 of the body as sent; of the empty string for a `GET` or a `DELETE` |
| `device_id` | `?id=` |
| `genesis_hash` | `?genesis=` |
| `method` | Upper case: `GET`, `POST`, `PUT` or `DELETE` |
| `path` | The request's path with its query string, exactly as sent: `/api/memory?id=…&genesis=…&since=0` |
| `time` | The header's number |

One answer, `403` `this request isn't signed by a device of this login's device list`,
covers a missing or malformed header, a time more than 120 seconds from the
Station's clock, a list that isn't the login's, a device the list doesn't name
and a signature that doesn't verify. A device that signs and that the list
names without `manage` is `403` as before.

**The scope fields** are on a memory row, a skill row and a vault: `scope`
(`global`, `host`, `group` or `repo`) with `host`, `group` and `repo`, each
`""` unless its scope uses it. A skill is named by the four fields and `name`, in
the `delete`, `purge` and `rewrite` ops and in the history queries. A set that
doesn't fit is `invalid memory`, `invalid skill`, or `400` for a vault.

**What is sent**, judged at the device list's head at each call: `global` and
`repo` rows to every current host, `host` rows to that host, `group` rows to
the hosts of that group, and every row to a manager. A pull leaves the other
rows out before it applies `limit`. A skill or vault the caller isn't sent is
answered as one that doesn't exist.

**Writes** outside what the caller is sent, or into the scope of a host or
group that isn't live: `{"ok": false, "error": "out of scope"}` for a memory
`add` or a skill `push`, and `403 out of scope` for `POST /api/vault` and
`POST /api/vault/:id/scope`. A `delete`, `invalidate`, `purge`, `rewrite` or
vault write naming a row the caller isn't sent changes nothing.

**Each write judges again**, in its own transaction and under the device
list's lock (the one a list change and its erase hold): the caller is still
the current host or manager it was, and a new row's host is still live.
A caller the list stopped naming is `403`
`the device list no longer names this caller` and that write stores nothing;
in a batch, the ops before it were stored while the list still named it. So
is a `PUT /api/group-repos/:repos_hash`. Reads take no lock.

**Erase.** When the Station stores a `remove_host` or a `group_remove`, it
deletes every row in that host's or group's scope, history included, and
leaves no deletion rows.

**Account key change.** A memory `rewrite` op carries the row's new `repo`
hash; a skill `rewrite` names its skill by the scope fields, with `old_repo`
for the stored hash and `repo` for the new one. `repo` hashes count toward the
fields that must be under the new key before `on`. A memory that a live row
already equals under the new key is deleted instead, and its op is `ok`. A skill
version whose number the new key already has stays, the older row is dropped, and
the op is `ok` with the `seq` of the one that stays. A row deleted or purged since
it was read stays deleted and empty, and only its `repo` moves to the new key.
`POST /api/vault/:id/encryption` keeps each entry's `seq`. When the vault's `repo`
is already another hash under the new key, or its scope isn't `repo` any more, the
answer is `409` and nothing changes: read the vault again.

### Group repos documents (Atem v0.20.0)
One sealed copy per data account and SHA-256 digest (migration 0065). The
Station can't read or check the text, and doesn't delete copies yet.

- `PUT /api/group-repos/:repos_hash` (body: the `e1.` text, at most 128 KiB) → `204` - Store the copy, or replace the one stored for that digest. Only a manager's app
- `GET /api/group-repos/:repos_hash` → `200` with the text, or `404` - Any current host or app device of the account

A host calls with `Authorization: session <session_id>` and `?id=<atem_id>`, an
app with `Authorization: Bearer <access token>` and
`?id=<device id>&genesis=<its device list>`. Both are judged against the device
list at the Station's head: `403` when it doesn't name the caller. A `PUT`
also carries the device's signature
([Calls from an app](#scopes-on-memory-skills-and-vaults-atem-v0200)); a `GET`
asks for none.

### Host lock (Atem v0.20.0)
[`host-lock-station.md`](../designs/groups/host-lock-station.md) is the contract
(migration 0067). Under `/api/remote/v1`, with `Authorization: Bearer <access token>`
of the login that owns the list; errors are `{"error":{"code":"<code>"}}`.

- `PUT /logs/:genesis/hosts/:host/lock {statement, signature}` → `{counter}` - Store a host's `atem-host-lock-v1` statement, signed by a current P-256 manager, with a counter one above the stored one (or 1). The stored bytes sent again are `200` too
- `GET /logs/:genesis/hosts/:host/lock` → `{lock}` - The newest statement as it was given, or `null`
- `POST /logs/:genesis/hosts/:host/custody/:device/unlocked` → `204` - A custodian reports an unlock the host accepted. No body; the custody read's two headers, signed under `astation-host-unlocked-v1`. Station records the network of the host's link
- `GET /logs/:genesis/hosts/:host/link` → `{connected, network, copies, lock}` - `network` is `same`, `changed` or `unknown` against the network recorded at the last reported unlock

`400 invalid_lock`, `403 lock_refused`, `404 host_not_found`, `409 lock_conflict`
(the reply carries the stored `lock`) and `503 lock_unavailable`. A removed host
keeps its statement and takes no new one until its id is a current host again.
The host reads the same `lock` member in `GET /api/cred/v1/device`.

The statement is checked by the shared core's `verify_host_lock`, with the
counter Station holds for the host.

The report answers `400 invalid_custody_request`, `403 custody_read_refused`,
`404 host_not_found`, `409 host_not_connected` (no link now, or Station can't
tell its address; nothing is recorded) and `503 link_unavailable`. The link read
answers `404 host_not_found` and `503 link_unavailable`.

A network is the public IPv4 address, or the IPv6 /64, a host's link comes from
(`CF-Connecting-IP`, as the connection limits read it). A private or loopback
address names no network. Station keeps an HMAC-SHA256 of it and never the
address: of each host's link when it proves, and of the link at its last
reported unlock. The key is 32 random bytes in `station_link_key`, made on
first use and read by both replicas.

A second copy: when a link proves to be a host, the replica that holds the
proved link it replaces pings that link once before evicting it. If the pong
comes within 2 s, Station marks the host: `copies` is `true` in the link read,
and `GET /hosts/presence` lists the host in `"copies":[…]` beside `connected`.
An ordinary reconnect leaves the earlier link gone or silent, so it marks
nothing. The mark ends when a statement with `locked` clear is stored after one
that had it set.

### Messages to Astation (Atem v0.20.0)
Atem's `messages.md` (section 4.3) is the contract: a host sends one sealed
`astation_message` push hint per manager device when a message to `astation`
is recorded. Station carries it as it carries a `task_status` hint: `push_hint`
on the host's link, checked by the shared core's `AstationMessageHint` as the
relay, kept in the list's push state (no migration) and acknowledged in
`push_ack` with a task hint's eight fields under `"kind":"astation_message"`.
A message has one hint per `hint_id` and device: the same bytes again are
`idempotent`, any other hint for that pair is a `duplicate` and the first stays.

- `GET /logs/:genesis/message-hints/:device` → `{"hints": ["<signed hint JSON text>", …]}` - The accepted hints addressed to `device`, until each one's `expires_at` + 300 s, oldest `created_at` first

Under `/api/remote/v1`, beside `task-hints` and with its caller rules:
`Authorization: Bearer <access token>` of the login that owns the list.
`400 invalid_custody_request`, `401 account_login_required`,
`403 insufficient_scope`, `404 recovery_record_not_found` and
`503 message_hints_unavailable`. The app checks each text with the shared core
as the client and opens it to `{message_id, from_session?, text}`. As for a
task hint, Station sends no provider push: the app reads the route while it runs.

### One device list per account (Atem v0.20.0)
A list starts with its first entry: `POST /logs/:genesis/entries` with `seq` 1
and the empty head as `expected`. Station stores one list per login and per data
account, and answers any other valid first entry with `409`:

- `device_list_ended` - This list has ended, by migration 0068 or an operator
  ([Starting over](../DEPLOY.md#starting-over-every-device-and-the-recovery-kit-lost))
- `account_has_device_list` - The login or the entry's data account already has another list

The first is answered when both hold. The stored list's own first entry, sent
again, is still `200`. These bodies are `{"error":{"code"}}`; a `409` for an entry
at an older head carries the log page instead.

### Fresh start (Atem v0.20.0)
Migration 0068 ends every earlier device list with all that hung on one or was
sealed under its account key ([the design](../designs/groups/README.md),
section 8). Nothing is converted, and only the ended lists' hashes are kept, in
`ended_device_lists`: every device and host pairs once more. Sign-in
registrations, relay identity keys, push addresses, the Station's own keys and
Portal's policy stay. An app asking for an earlier list gets
`404 recovery_record_not_found`; a host of one gets `host_route_refused` with
`unknown_host` on its relay link and `401` on its session calls.

### AI for chat messages

`POST /api/remote/v1/message-ai` with the account's access token:
`{"action":"reply"|"explain"|"polish"|"translate"|"check","message":"…","language":"en-US"}` →
`{"text":"…"}`, or for `check` what it found. `reply` drafts the owner's answer to an agent's message;
`explain` says in plain words, in `language`, what the message means; `polish`
tidies words spoken into a phone; `translate` puts the message into `language`.
Optional:

| Field | With | What |
|---|---|---|
| `before` | `reply`, `explain` | Up to 5 messages before it, oldest first: `[{"from":"person"\|"agent","text":"…"}]` |
| `words` | `explain` | The selected part to explain |
| `question` | `explain` | The next question about the message |
| `asked` | `reply`, `explain` with `question` | Up to 50 earlier rounds: `[{"question":"…","answer":"…"}]` |
| `every_hours` | `check` | The task repeats this often, 1 to 720 |

`check` reads a task before it is sent: is it a task, and are its goal and its
result clear? It never holds a task back: the app offers the ready texts, and the
owner can send the task as it is.

```json
{"verdict":"result","question":"A report of what is wrong, or a fix?","texts":["Look into the login tests. Tell me which ones fail and why. Change nothing."]}
```

| `verdict` | What |
|---|---|
| `pass` | Nothing is missing |
| `chat` | A greeting or a question, which belongs in the chat |
| `goal` | What to find, change or make is missing |
| `result` | What to hand back is missing |
| `once` | Only with `every_hours`: it makes no sense in every run |

The last three come with a `question` and up to 2 `texts`, whole tasks ready to
send, in the task's language. Without an answer in 10 seconds the app sends the
task unchecked.

The app sends `reply`, `explain`, `polish` and `translate` only when its owner
chooses the action, and `check` when they send a task, unless they switched it
off. That text leaves the encrypted chat: the Station passes it to the AI set
with `STATION_AI_*` and neither stores nor logs it. An account gets 200 answers
and 200 checks a day from each replica.

| Status | Code | When |
|---|---|---|
| 400 | `invalid_message` | Empty text, not a language tag, or a field its action doesn't take |
| 413 | `message_too_long` | Over 100,000 bytes in all |
| 429 | `ai_daily_limit` | The account's day is used up |
| 502 | `ai_no_answer` | The AI refused or stopped early, or its check can't be read |
| 502 | `ai_unavailable` | It couldn't be reached or answered with an error |
| 503 | `ai_not_set_up` | `STATION_AI_*` isn't set |

### Real-time discussion

`GET /api/remote/v1/talk` is a WebSocket with the account's access token. The
app talks with Agora's live voice in an RTC channel; the Station starts and
ends that voice and thinks for it with the AI set with `STATION_AI_*`. With
other people it goes on in a room of the Portal, on the owner's own Agora
project: everybody hears the voice there, and it hears the one of them whom the
owner chooses. The Station never talks to a host: what the voice wants shown,
sent or asked goes to the app as a `call`. `capabilities` has `"talk": true` when
it is set up.

| The app sends | |
|---|---|
| `{"op":"start","about":"…","agent":"Claude","chat":"Portal","language":"en-US","names":["Atem"],"canvas":true}` | First. `about` is what the voice knows, up to 48 KiB, as are `context` and `tell`: which agent, chat and host it is, the chat, and, outside a room, the lines of the chats the user can switch to. `names` are those chats' names, up to 100, for the voice to understand them when it hears the owner. With `canvas` the voice may see the canvas; missing means no |
| `{"op":"start",…,"room":{"app_id","channel","voice","hears","people"}}` | First: the same, in a room from the beginning |
| `{"op":"resume","talk":"…"}` | First, within 30 seconds after losing the socket. A `room` that had no answer yet is sent again |
| `{"op":"room","app_id","channel","voice":{"uid","token"},"hears":1201,"people":[{"uid","name","owner"}]}` | All of it each time. Agora's voice joins `channel` as `voice` and hears the uid `hears`, one of `people`: at most 8, with one `owner`. Every uid is from 1 to 2147483647 and in there only once. Another `hears`, `voice` uid, `channel` or `app_id` ends the voice and starts it anew with everything said so far; other people or names, or a newer token, don't. The first one ends the voice of the talk alone |
| `{"op":"context","about":"…","canvas":true}` | Replaces `about` and `canvas`. Sent before the first `room`, without the user's other chats |
| `{"op":"tell","text":"[Claude answered] …"}` | News for the voice to tell, always with the brackets. In a room, whomever the voice hears |
| `{"op":"result","call":"…","result":{…}}` | Within 15 seconds after its `call`, up to 48 KiB. For `see_canvas` within 2 seconds: `{"canvas":"<its sizes>","things":[…],"picture":"<base64 PNG>"}`, up to 240,000 bytes in all when it has a `picture`. For `draw`: `{"drawn":6,"left_out":1}`. For `switch_chat`: the new chat's `context`, sent with a `context` message before; the AI goes on with it in the same answer |
| `{"op":"stop"}` | |

| The Station sends | |
|---|---|
| `{"op":"started","talk","app_id","channel","uid","token","agent_uid","minutes"}` | The app joins `channel` with these. In a room only `talk` and `minutes`, then `room` |
| `{"op":"room","channel","hears"}` | The uid the voice hears now, `null` when it has left by itself. An `error` `agora_refused` instead: nobody is heard, or the talk alone goes on when this was the first `room`. The same `room` again starts it |
| `{"op":"resumed"}` | |
| `{"op":"call","call","tool","arguments"}` | `show_message {"text","canvas"}`, `send_message {}`, `ask_agent {"question"}`, `see_canvas {}`, `switch_chat {"chat"}`, `hang_up {}`, or `draw {}` once a drawing is finished. With `canvas` the canvas goes with the message. After `hang_up` the app lets the voice finish and sends `stop`. In a room with `asked_by`, the name of the person whose words led to it. With a guest in the list there is no `send_message` and `ask_agent` is a card, too; while a guest is heard there is no `hang_up`. In a room there is no `switch_chat`: the owner goes to another chat by hand, and the app sends its `context` |
| `{"op":"draw","call","changes":[{…}]}` | The next changes to the canvas, while the AI writes them: at most 50 for a `call`, 4 KiB each. Nothing answers it. Its `call` follows, unless the user interrupts |
| `{"op":"ended","reason"}` | `stopped`, `quiet` (5 minutes without a word; the apps ask "Are you still there?" after one minute and stop 20 seconds later), `time_limit` (30 minutes), `replaced` (an account has one talk), `lost` (nothing to resume, or in a room the Station restarted) or `failed` (the voice has left). Then the socket closes |
| `{"op":"error","code"}` | `talk_not_set_up`, `sign_in_required`, `talk_daily_limit` (10 talks a day for an account, or `TALKS_PER_DAY`; one that didn't start doesn't count), `bad_request`, `agora_refused` (also when a `context` or `tell` didn't reach the voice) or `ai_unavailable`. It closes the socket only before `started` |

Agora asks `POST /api/talk/v1/chat/completions` for each answer, in the OpenAI
format, with a token that is good for that one talk and, in a room, only while the
voice hears that one person. The Station neither stores nor logs what is said or
what `about` tells: it goes to Agora and comes back with each request. The canvas
goes only to the AI, which must take pictures: the Station asks the app for it
before each answer while the voice may see it.

In a room, the replica with the app's socket also keeps the newest 48 KiB of what
was said to the voice and what it said, only in memory. With a guest there, the AI
answers only when it is asked something; if not, its answer is empty. An answer that
still runs when the voice goes to somebody else reaches the app no more. Redis has
what ends the voice: its ID, uid, token, app ID and channel, whom it hears and
whether guests are there, until the talk ends.

### Knowledge sync (Atem Memory)
Durable sync store for Atem's shared memories and skills across an astation's
paired atem instances. Backed by Postgres (`DATABASE_URL`, same pool as
Vault). Callers and scopes are described under
[Scopes](#scopes-on-memory-skills-and-vaults-atem-v0200) above. Accounts never
see each other's memories or skills.

- `POST /api/memory/batch {ops: [...]}` → `{"results": [OpResult]}` - Batch add/delete/invalidate memory ops (body limit 2 MB, at most 64 ops)
- `GET /api/memory [?since=<seq>&limit=<n>]` → `{"memories": [MemoryRow]}` - Pull memories (default `since=0`, `limit=200`, capped at 500). There is no `next_since`: the next cursor is the highest `seq` in the page.
- `POST /api/skills/batch {ops: [...]}` → `{"results": [OpResult]}` - Batch push/delete/purge skill ops (body limit 16 MB, at most 16 ops)
- `GET /api/skills [?since=<seq>&limit=<n>]` → `{"skills": [SkillRow]}` - Pull skills (default `since=0`, `limit=200`, capped at 500; no `next_since`)
- `GET /api/skills/versions?scope=&host=&group=&repo=&name=` → `{"versions": [{version, created_at, source_agent, source_machine, file_count, deleted, purged}]}` - One skill's history, newest first, no file contents (unknown skill → empty list)
- `GET /api/skills/version?scope=&host=&group=&repo=&name=&version=<n>` → `{"skill": SkillRow}` - One version with its files. 404 `no such skill version` (unknown, or another account's), 410 `skill version purged`; a delete marker comes back as `deleted: true` with `files: {}`. A bad scope/name → 400 `invalid skill`, no `version` → 400 `missing version`

Memory ops and validity (Atem Memory 1.1, migration 0004):

- `{"op":"add","memory":MemoryRow}` — the row may carry `valid_at` (when the fact became true; must be > 0). The client's `deleted`, `deleted_at`, `invalid_at`, `superseded_by` and `seq` are ignored.
- `{"op":"delete","id"}` — blanks the text and sets `deleted_at` (the first deletion time is kept).
- `{"op":"invalidate","id","invalid_at","superseded_by"?}` — marks a fact outdated without touching its text; `invalid_at` must be > 0. **Final:** once set it never changes. A repeat, or an unknown, deleted or other-account id, is `{ok:true, seq:0}` (no change). A change takes a new `seq`, so every atem pulls it. `superseded_by` is only a hint: it is not checked for existence or account.
- Within one batch, a `delete`/`invalidate` whose `id` or `superseded_by` names an id an earlier `add` was deduplicated onto is rewritten to that `canonical_id`.
- Memory rows carry `deleted` (computed from `deleted_at`, for older atems), `deleted_at`, `valid_at`, `invalid_at` and `superseded_by`. The dedup index covers only rows that are neither deleted nor invalid, so a fact that becomes true again is a new memory.
- `purge` also sets `skill_versions.purged` (migration 0005); that's the `purged` flag in skill history. Versions purged before 0005 report as `deleted`.

Batch requests are authenticated before the body is read (so an
unauthenticated client can't make the relay buffer a large body), then:

| Condition | Response |
|-----------|----------|
| Missing/invalid/unbound session | 401 (body never read) |
| Missing `?id=` | 400 |
| A caller the device list doesn't admit | 403 |
| Body over the byte limit | 413 |
| Over the op cap | 413 `{"error":"too many ops"}` |
| Malformed body or an unknown `op` | 400 for the whole batch (the atem client never sends unknown ops) |
| Backing-store (database) error | 503 `{"error":"temporarily unavailable"}` for the whole batch; processing stops, detail logged via `tracing::error!` |
| Per-op input problem | 200, that op's result is `{ok:false,error:"..."}`; the rest still apply |

A 503 is transient: atem keeps every op queued and retries, which is safe
(add is idempotent by id, delete/invalidate/purge are idempotent, a skill push
that was stored is `version_conflict` when it is sent again). Per-op refusals
are permanent (atem acks them), so they are only ever input problems:

- a credential-shaped value (`knowledge_secrets::find_secrets`/`check_bytes`)
  → `possible credential: ...`; the reserved `atem:memory:` token →
  `reserved token` (memories) / `possible credential: <path>: reserved token`
  (skill files);
- scope fields that don't fit their scope, or a NUL (`\u0000`, which Postgres can't store) in any
  memory string field, an invalidate `id`/`superseded_by`, an `invalid_at`
  or `valid_at` that isn't positive → `invalid memory`; in a skill's
  name/scope fields/source/hash or a file relpath → `invalid skill`;
- a scope the caller isn't sent, or whose host or group isn't live → `out of scope`;
- skill file bytes that aren't canonical standard base64 → `invalid base64`;
- a memory id owned by another account, or held by a row the caller isn't
  sent → `id conflict`. Nothing is stored under it.

Skill files are sent base64-encoded in the request body and decoded
server-side (no `base64` crate — a small hand-rolled RFC 4648 decoder in
`knowledge_routes.rs`). Dedup, tombstones, and purge semantics are
implemented by `KnowledgeStore` (`knowledge_store.rs`).

Production nginx (`webapp/nginx.conf`) raises its 1 MB body cap to 2 MB for
`/api/memory/batch`, and to 16 MB for `/api/skills/batch`,
`/api/vault/:id/encryption` and a list's `/cred/commit` and `/cred/grants`.
The skill-history GETs need no nginx change: they fall under `location /api/`, and the body cap applies to requests only.

Rollback: after migration 0004 the `memories.deleted` column is gone, so a
relay binary built before it can't write memories. Roll back by restoring a
database backup, not by redeploying the old image, and deploy as a
single-instance swap (no old and new relay running against one database).

## Astation Integration

The Astation macOS app uses this relay server for:
1. **Pairing** - `AtemPairingManager.swift` connects WebSocket for Atem pairing
2. **RTC Sessions** - `SessionLinkManager.swift` creates shareable screen sharing links

Atem stores the relay base URL in `astation_relay_url` and the direct
WebSocket URL in `astation_ws`, in `~/.config/atem/config.toml`.

---

## Environment Variables

| Variable | Default | Description |
|----------|---------|-------------|
| `CORS_ORIGIN` | `https://station.agora.build` | Allowed origin for CORS (set to `*` for dev) |
| `PUBLIC_BASE_URL` | _(unset)_ | Public base URL used for generated session links (recommended in production) |
| `PORT` | `3000` | Server port |
| `RUST_LOG` | `info` | Log level (error, warn, info, debug, trace) |
| `REDIS_URL` | _(unset)_ | Redis/Valkey for shared relay state: rooms, RTC sessions, shared rate-limit counters, replica-to-replica delivery. Required to run more than one replica. Unset: in-memory, one replica only. At startup Redis is tried 10 times, 3 s apart (about 27 s if refused, up to about 57 s if it doesn't answer), then the relay exits 1; a malformed URL or wrong password exits 1 at once. The URL (and its password) is never logged. |
| `RELAY_WS_MAX_PER_IP` | `200` | Concurrent `/ws` connections allowed per client IP on each replica; over it the upgrade gets `429`. Raise it for load tests that open many sockets from one machine. Blank means unset (default `200`); any other value that isn't a positive integer exits 1 at startup. |
| `RELAY_REPLICAS_EXPECTED` | `1` | How many relay replicas the deployment runs. Above 1 without `REDIS_URL`, the relay refuses to start (exit 1); a value that isn't a positive integer also exits 1. |
| `DATABASE_URL` | _(unset)_ | Postgres connection string shared by **vault**, **knowledge sync (Atem Memory)**, **relay identity**, and optional Agora account grouping (e.g. `postgres://vault:vault@localhost:5432/vault`), one pool for all. When unset, all fall back to **in-memory** (non-durable: bindings, registered keys, and account groups are lost on restart) and log a warning. Migrations in `migrations/` run automatically at startup. |
| `ACCOUNT_OIDC_ISSUER` | _(unset)_ | Trusted Agora.Build issuer. Configure with audience and scope; discovery and JWKS must match the issuer and remain on its origin. Missing/partial configuration fails closed; there is no legacy userinfo fallback. |
| `ACCOUNT_OIDC_AUDIENCE` | _(unset)_ | Exact registered Station origin (no trailing slash), the sole audience accepted in ES256 `at+jwt` access tokens. Must equal `PUBLIC_BASE_URL` when set and the native app's requested resource. |
| `ACCOUNT_OIDC_REQUIRED_SCOPE` | _(unset)_ | Registered API scope required for account registration and recovery storage. Matching issuer/subject pairs receive durable isolated login principals. |
| `STATION_REGISTRATION_CHALLENGE` | _(unset)_ | Public 1-256 character base64url proof supplied by Portal for a custom Station. `GET /.well-known/agora-build-station` returns the exact plain text with `no-store`. Default relay or unset proof returns 404. This proves origin control, never native membership or activation. |
| `STATION_AI_BASE_URL`, `STATION_AI_KEY`, `STATION_AI_MODEL` | _(unset)_ | The Station's own AI, which Reply with AI, Explain with AI and Polish in the apps use. Set the three together; unset, the apps say AI isn't set up. The Station posts to `<address>/chat/completions` in the OpenAI format and reads a streamed answer. HTTPS, or HTTP on the same machine. |
| `STATION_AI_MODEL_REASONING_EFFORT` | _(unset)_ | Sent as `reasoning_effort` when set. The apps wait 30 seconds. |
| `AGORA_APP_ID`, `AGORA_APP_CERTIFICATE` | _(unset)_ | The Agora project for real-time discussions, with Conversational AI on. Set both together with `STATION_AI_*` and an `https://` `PUBLIC_BASE_URL` that Agora can reach; unset, the apps say it isn't set up. Every replica needs the same values. |
| `TALKS_PER_DAY` | `10` | How many real-time discussions an account can start on one UTC day. Every replica needs the same number. |
| `APNS_KEY_FILE`, `APNS_KEY_ID`, `APNS_TEAM_ID`, `APNS_TOPIC` | _(unset)_ | Configure together for APNs; the key is a read-only mounted PKCS#8 `.p8` file. Topic must match the app's signed bundle id. |
| `FCM_SERVICE_ACCOUNT_FILE` | _(unset)_ | Read-only mounted Firebase service-account JSON for FCM HTTP v1. |

Push-token registrations use the same Postgres pool. Provider configuration
alone does not enable host push ingress: authenticated host identity, signed
control membership, r7 approval catch-up and the durable dispatch outbox remain
gated. See [push provisioning and deployment](../docs/push-notifications.md).

**Auth validation:** signing keys refresh after 60 seconds, with a five-second
shared refresh budget for unknown keys. On Auth outage, known keys may be used
for at most one hour since the last successful JWKS fetch; token expiry still
applies. Successful key removal is authoritative. Native tokens last at most
15 minutes; the integration verifier requires a separate five-minute profile
and a current owner/client/approved-service binding. See
[the admission contract](../designs/protocol/station-auth-validation.md).
`AGORA_ACCOUNT_*` userinfo settings are no longer consumed. Existing legacy
identity rows/data are preserved; no accounts are relabeled or merged.

**Station AI remains closed:** public `station.agora.build` refuses the new
`/api/agent/v1`, `/mcp` and `/v1/chat/completions` surfaces with
`custom_station_required`. A custom origin returns `station_ai_unavailable`
until authenticated provisioning/native approval/runtime work is delivered.
An origin-control proof alone does not enable the module.

**Production:**
```bash
CORS_ORIGIN=https://station.agora.build
PUBLIC_BASE_URL=https://station.agora.build
PORT=3000
RUST_LOG=info
```

**Development:**
```bash
CORS_ORIGIN=*  # Allows all origins (logs warning)
PORT=3000
RUST_LOG=debug
```

---

## Testing

```bash
cargo test --locked  # unit + in-memory integration suites
# All Postgres suites are #[ignore]d; run them together on a disposable local server:
docker run --rm -d --name relay-test-pg -e POSTGRES_PASSWORD=pw -p 127.0.0.1:55433:5432 postgres:16
# Wait for Postgres readiness before running:
export IDENTITY_TEST_DATABASE_URL=postgres://postgres:pw@127.0.0.1:55433/postgres
export KNOWLEDGE_TEST_DATABASE_URL="$IDENTITY_TEST_DATABASE_URL"
export ACCOUNT_TEST_DATABASE_URL="$IDENTITY_TEST_DATABASE_URL"
cargo test --locked postgres -- --ignored --test-threads=4
docker rm -f relay-test-pg
# Redis suites (every Redis unit + two relays in one process) are #[ignore]d
# too; CI runs them against a Valkey service. TEST_REDIS_URL must point at
# localhost (the harness runs FLUSHDB):
#   docker run --rm -d --name relay-test-valkey -p 56379:6379 valkey/valkey:8
#   TEST_REDIS_URL=redis://127.0.0.1:56379/ cargo test redis -- --ignored --test-threads=1
#   docker rm -f relay-test-valkey
```

Each Postgres test creates its own `relay_test_<uuid>` schema and sets that
schema as its only search path, including reconnects. Tests can run concurrently
without truncating or dropping shared tables. The configured user needs permission
to create and drop schemas. All three URL variables must resolve to a local host;
the guard checks SQLx's parsed host, including query-string overrides. Successful
tests drop their own schemas. A failed assertion can leave its isolated schema
for diagnosis; discard the test server afterward. CI runs all Postgres suites
together with four test threads.
Postgres test modules or names include `postgres`, so the CI selector runs
these suites without including unrelated ignored tests.

### Load test

`loadtest/` is a separate crate (its own workspace and `Cargo.lock`), so it
adds nothing to the relay binary, its Docker image or `cargo test`; CI
builds it and runs its unit tests. It speaks the real protocol: each room is an Astation socket
(`role=astation`, id `astation-lt-<run-id>-<n>`) that answers the relay's
`relayAuthChallenge` with a `relayAuth` signed by its own fresh P-256 key,
plus Atem sockets (`role=atem`) on the *other* replicas. Every interval each
Atem sends a frame (enveloped by the relay), the Astation answers it with a
targeted envelope and broadcasts one frame to all its Atems. Rooms are
spread round-robin over the `--url`s and their ticks spread over the
interval.

Default run (the spec's target): `--astations 10000 --atems-per-astation 2`
(30k sockets), ramp 500 sockets/s, then 30 minutes of traffic every 5 s.

**Safety.** Only loopback URLs (`localhost`, `127.0.0.0/8`, `::1`) are
accepted; anything else needs `--i-know-this-is-production`. Never point it at
the production relays without a planned window: it opens tens of thousands
of sockets, and each room registers an Astation key in the identity store.
With Postgres, clean up afterwards. The ids are
`astation-lt-<run-id>-0` … `-<astations - 1>`; the run id is printed on the
first line. With `REDIS_URL` set, use `forget-key`, which also evicts the key
from every replica's cache:

```bash
# in any relay container (it has DATABASE_URL and REDIS_URL set)
for n in $(seq 0 9999); do station-relay-server admin forget-key "astation-lt-<run-id>-$n"; done
```

A raw `DELETE FROM astation_keys WHERE astation_id LIKE 'astation-lt-%';` is
quicker but leaves the keys in the relays' caches until each relay restarts.
`forget-key` doesn't.

**Two local relays + Valkey:**

```bash
# Client host limits (30k sockets from one machine):
ulimit -n 65535
sudo sysctl -w net.ipv4.ip_local_port_range="1024 65535"

docker run --rm -d --name relay-lt-valkey -p 127.0.0.1:56380:6379 valkey/valkey:8
cargo build --release
for port in 3341 3342; do
  REDIS_URL=redis://127.0.0.1:56380/ RELAY_REPLICAS_EXPECTED=2 \
  RELAY_WS_MAX_PER_IP=20000 PORT=$port RUST_LOG=warn \
    ./target/release/station-relay-server > relay-$port.log 2>&1 &
done
# The relays need `ulimit -n` above their share of sockets too (start them
# from the same shell). RELAY_WS_MAX_PER_IP must exceed each replica's share
# of sockets from the load host (default 200 refuses the rest with 429).

cd loadtest && cargo build --release
./target/release/relay-loadtest --url ws://127.0.0.1:3341/ws --url ws://127.0.0.1:3342/ws \
  --astations 50 --atems-per-astation 3 --duration-secs 60 --interval-ms 1000   # smoke
./target/release/relay-loadtest --url ws://127.0.0.1:3341/ws --url ws://127.0.0.1:3342/ws  # full 30k

# Meanwhile, every few minutes: relay memory and sockets.
docker stats --no-stream   # containerized relays, or: ps -o rss= -p <relay pid>
curl -s 127.0.0.1:3341/metrics | grep -E '^relay_(sockets|rooms|slow)'

kill %1 %2; docker rm -f relay-lt-valkey
```

Every 10 s it prints the phase, open sockets, frames received/sent per flow
(`up` Atem → Astation, `bcast` Astation → all Atems, `uni` Astation → one
Atem) and that window's p50/p99; at the end the totals and `PASS` or `FAIL`
(exit 0 or 1).

**Pass criteria** (spec, "Scaling to 10k+"): `PASS`, meaning p99 frame
latency under 100 ms over the whole run, no lost frames in any flow, no
sequence gaps, duplicates or reordering (each receiver checks every sender's
`seq` per flow), and no failed connect, rejected `relayAuth`, incomplete room or socket dropped
before the end; **and** each relay's memory (`docker stats` / RSS) flat over
the 30 minutes after the ramp (the client can't see that). Expect a ~40 ms
bump on a few frames once a minute, right after the relay's 60 s ping of each
socket (seen in local runs); it is far too rare to move the p99.

**Before claiming 10k:** run the full 30k test against production-like relays
(two replicas, Valkey, `RELAY_WS_MAX_PER_IP=20000` for the run) and record
the result (date, commit, hosts, the `total:` line, relay memory at start and
end) in `../DEPLOY.md`'s sizing paragraph. No 10k claim without that record;
rerun it before raising any limit.


---

## Security

**See `SECURITY.md` for comprehensive security analysis.**

**Key Points:**
- ✅ Rate limiting (600/min per IP)
- ✅ Input validation (max lengths enforced)
- ✅ CORS policy (configurable whitelist)
- ✅ Session expiry (auto-cleanup)
- ✅ Production ready with Cloudflare Tunnel

**Production Readiness: 8.5/10**

---

## Deployment

**Production:**
```bash
docker compose up -d
# Use reverse proxy (Nginx/Caddy/Cloudflare) for HTTPS
```

**Scaling:** set `REDIS_URL` on every replica, then run as many replicas as
needed behind the webapp (see `../DEPLOY.md`, "Relay replicas"). Without
`REDIS_URL`, run exactly one.

**Admin:** `station-relay-server admin forget-key <astation_id>` deletes an
Astation's relay key and, with `REDIS_URL`, makes every replica drop it and
disconnect that Astation's verified socket at once (runbook: `../DEPLOY.md`,
"Admin reset"). Exit codes: 0 done, 1 database/Redis error (with `REDIS_URL` set but Redis unreachable, nothing is deleted), 2 bad arguments.

**Monitoring:** Check `docker compose logs -f`

---

## Troubleshooting

- **CORS errors**: Set `CORS_ORIGIN` env var to match your domain
- **429 Rate limit**: Normal - client exceeded 600 requests a minute
- **429 on `/ws` "Too many WebSocket connections from this address"**: that IP already has `RELAY_WS_MAX_PER_IP` (200) sockets open on the replica; raise it for load tests
- **404 Session not found**: Session expired, or the relay restarted in in-memory mode (or Valkey restarted)
- **503 "Relay state unavailable"**: the relay can't reach Redis (`REDIS_URL`); `/health` shows `"redis":"unavailable"`

---

## Support

- Issues: [GitHub Issues](https://github.com/Agora-Build/Astation/issues)
- Security: security@agora.build
- Docs: See SECURITY.md for deployment details
