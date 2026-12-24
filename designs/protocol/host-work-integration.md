# Native and Station host-work integration

Status: local implementation ready for draft review; no host-work rollout or new live grants.
This adds to the existing approved dev hosted API. Its separate `host-work-api`
Cargo feature is off in normal/default and existing `hosted-agent-api` builds.
Keep it off until the contract, verifier rollout and live acceptance below pass.

## Shared SDK

Native Apple and Station Rust consume immutable Atem source
`2b0c384e7213e5d4637cdba1f0a78ccbc53a2083`. The Apple archive is production
UniFFI, with no software-key/test/host exports. `Config/atem-client-apple.json`
pins the GitHub artifact, archive SHA-256, every payload hash and clean source
metadata. Both packaged station-route and host-work vectors are checked before
installation; Rust runs the host-work request vectors through the real SDK.
No Atem checkout is edited or built.

Atem PR #114 merged as `42866ac10e9f7ae62d068cebe6be3412503146b8`.
Its final head `2f86fe510163aaeaf8dbf5b566143fbc260811c2` differs from the
consumed SDK pin only in an unrelated daemon test; shared crates and contracts
are unchanged. Authoritative contracts at the consumed pin:

- `designs/protocol/atem-host-work-v1.md`
- `designs/protocol/atem-messages-v1.md`
- `designs/protocol/atem-task-attachments-v1.md`
- `docs/agent-coordination-handoff.md`

## Native behavior

The Agents window offers **New Agent** for a verified, connected Atem. The sheet asks
the admitted host for locally approved profile IDs, revisions, labels and
providers. It sends no command, directory, arguments or credential values.
Native control and local host consent remain authoritative. Hosts without
`host.launch` give an explanation rather than an older-protocol fallback.

Before launch, Astation persists the immutable request ID, host/trust identity,
profile revision and expiry to a restricted, fsynced local journal. A socket
failure or restart queries that same ID. It never turns an uncertain launch into
a new launch. A response timeout requires a fresh attachment before more
queries, preserving the SDK's bounded exchange registry. A failed journal write
disables new launches. Started, failed and outcome-unknown are distinct states.

**Attach** uses the existing terminal path only after the session registry
contains the returned session and process generation. Process creation alone
does not establish chat readiness. Message/task tracking is query-based because
the current extension has no unsolicited progress subscriptions. A stored
notice, a finished agent turn (`awaiting_result`) and explicit task completion
are separate labels. Tracking IDs can be supplied by the caller; this increment
does not create a durable native message composer/outbox.

Remote Terminal offers **Activity** immediately after **Release**. It reads the
selected session's shared ordered chat subscription without acquiring a lease:
messages, tools, approval cards, the matching launch, and this Astation's request
outcomes. **Load Earlier Activity** uses the existing bounded history protocol.
Native can display the retained 500-message/8 MiB timeline; API snapshots retain
their existing 50-message/900 KB budget. Retention loss, holes and local limits
are shown explicitly. Connection, account, trust or process replacement fences
old content. The page's bottom section contains the manual **Receipt Lookup**
for authorized message/task IDs on the selected host. It is absent from
**New Agent**. Looking up a receipt never launches an agent or submits work.

Native integration approval has an explicit **Allow annotated mark tasks**
choice, off by default and reset when changing requests. It requires existing
`agent.view` and `agent.prompt` consent. The native review checks the exact
additional signed `message` and `notify` operations; Station cannot insert them
into an ordinary approval. Station also refuses this opt-in unless its separate
host-work build gate is enabled. Existing grants are unchanged.

## Station HTTP adapters

All routes are under
`/api/agent/v1/integrations/:id/hosts/:host`. Their normal authentication remains
Auth-issued integration JWTs bound to issuer, Station audience, owner,
integration, approved service-key fingerprint, expiry and current Portal policy.
The three new scopes are confirmed by Auth #14 and Portal #25 and deployed to
dev (Auth `ad12f8a`, Portal `26e97ed`). All Station builds retain the exact
scopes in the Portal feed so a pending request can share a page with another
integration's revocation. Provisioning or using a grant containing any of
these scopes requires the `host-work-api` build.

| Method / suffix | Body | Token scope |
| --- | --- | --- |
| GET `profiles` | none | `agent.launch` |
| POST `launches` | host, request_id, profile_id, profile_revision, expires_at | `agent.launch` |
| POST `launches/:request_id` | host | `agent.launch` |
| POST `messages` | host, immutable message envelope | `agent.message` |
| POST `messages/:message_id` | host | `agent.message` |
| POST `tasks/:task_id` | host | `agent.notify` + `agent.message` + `agent.prompt` |
| POST `tasks/:task_id/reply` | host | `agent.notify` + `agent.message` + `agent.prompt` |
| POST `tasks/:task_id/interrupt` | host | task query scopes plus `agent.interrupt` |
| POST `tasks/:task_id/resolve` | host, resolution | `agent.notify` + `agent.message` + `agent.prompt` |
| POST `sessions/:session/marks` | exact target, PNG bytes and typed mark | existing `agent.prompt`; lookup uses `agent.view` |

`agent.view` is required on every integration. `agent.notify` requires both
`agent.message` and `agent.prompt`; launch and message remain independent.
New scopes require a new integration and fresh native consent. Auth issues
five-minute tokens using a fresh private-key JWT assertion, without a refresh
token. Audience/resource is the exact Station origin; owner, client ID and
`r9_svc` retain their existing bindings. The policy feed carries exact stored
scopes. Existing integrations gain no authority.

`host` is the exact account/device/trust-generation triple. It must match the
authenticated channel welcome and route. Requests reject unknown fields.
Remote shell commands, paths, args and environment are never accepted.
Profile IDs/revisions come from approved host configuration. Session-scoped
service grants cannot create a new session.

Executable message recipients additionally require token `agent.notify` and
`agent.prompt`. Every additional scope is rechecked against current policy,
including after channel establishment and before returning a result. Atem
independently enforces signed `message`/`notify`/`prompt`, local route consent,
scope and principal control generation. Sender must equal the authenticated
`service:<id>`; forwarding claims for another principal are refused.

Responses contain `{host, result}` from the SDK-verified, correlated
`host_work_result`. Each HTTP call has a fresh exchange ID; the caller retains
the original launch/message/recipient IDs for retries and queries. Station does
not silently replay a mutation after transport loss. Callers recover with the
query routes. Scope, host, channel, attachment and original identity checks
prevent results from being routed to another request or principal.

This first generic message adapter accepts inline text only. It refuses typed
marks and context snapshots rather than treating a digest as proof of committed
publication or access. PNG marks use their separate authenticated publisher,
now included behind the same disabled host-work gate. Its HTTP response owns
the live encrypted channel through verified attachment upload, durable message
acceptance and task progress. See `station-online-marks.md` for the request,
limits, uncertainty rules and Chisel sender fixture.
Atomic memory/vault write-and-notify and durable cross-host delivery remain
separate work. Task queries return an explicit result already recorded by an
authorized coordinator; these adapters do not publish context or call
`work_complete` on the coordinator's behalf.

To read what the agent said, the original integration queries `tasks/:task_id/reply`.
On hosts advertising `host.reply`, this sends the SDK's read-only `reply_query`.
The result is `{"kind":"reply","reply":null}` until a reply exists. For a
non-null reply the SDK verifies its deterministic result ID against the requested
task before Station returns the host's text, context and publication state.
Reading a reply leaves the task's completion state alone.

On a host advertising `host.delegated`, the original sender can interrupt its
task's current turn. The response carries the task status at acceptance. If
the turn has ended, the host can return the status with detail `not running`.
To settle an `outcome_unknown` task, send the SDK resolution with either
`{"kind":"failed","detail":"Agent exited"}` or `{"kind":"done","result":...}`
containing the reviewed memory or vault snapshot. The host checks the sender
and task state. Station verifies the returned task ID and resolution through
the SDK. If the response is lost, query the original task before acting again.

Each HTTP call needs an online authorized host. On a host advertising
`host.delegated`, work accepted from a covered integration can run after its
sender disconnects or its grant expires, up to the task's original deadline.
Queries stop at expiry. After a pure renewal, the same integration can use a
fresh bearer to read the original task and reply. For session-v1 work, keep the
authenticated `events` WebSocket open while work is queued. Closing all of
that sender's channels blocks unstarted session-v1 work until it reconnects.

## Ownership and gates

| Owner | Remaining acceptance |
| --- | --- |
| Atem | Supply isolated runtime/profile/route setup for native live acceptance; sender patch is integrated in Astation #71 |
| Astation / Station | Gated publisher is implemented; complete actual-host native launch/attach, mark delivery and hosted result-routing acceptance |
| Auth #14 | Contract confirmed and issuance deployed to dev; joint live acceptance remains |
| Portal #25 | Scope consent/validation and exact change feed deployed to dev; joint live acceptance remains |
| Portal Admin | Optional capability/diagnostic visibility; no required protocol change |

Native integration parsing and review accept all eight exact token scopes and
enforce notify prerequisites. Before signing new operations, native approval
checks live authenticated capabilities and host trust generations for every
selected host, both before and after owner authentication. Disconnection or
replacement cancels unsigned consent; saved signatures retain exact retry
behavior. The review also requires upgrading other strict account verifiers.
Native member launch does not depend on service-token scopes.

Atem v0.8.2 (`953afb7`) contains PR #114 and clears the release gate. Running
host upgrades and locally approved launch profiles/routes still require live
verification; a published release does not upgrade the disposable Genie host.

Before enrolling `launch`, `message` or `notify`, upgrade **every participating
strict membership verifier**: Atem hosts, Station replicas, native controllers
and other SDK consumers of the account log. Feature negotiation alone cannot
make an old strict log reader accept new signed operation names. Do not use a
live account grant as a rollout probe.

The marks publisher is requested at
https://github.com/Agora-Build/Atem/pull/114#issuecomment-6592805957.
Coordination continues on Atem #81. Auth/Portal contract requests:
https://github.com/Agora-Build/Auth/issues/14 and
https://github.com/Agora-Build/Portal/issues/25.

Local sender tests use isolated Postgres, real HTTP/JWT validation and signed
encrypted host fixtures. They do not establish live Claude/Codex launch,
actual provider readiness, deployed mark delivery or a completed native release.
No retained Genie agent, approved integration, production flag or running
provisioned app is changed by these tests.

## Local validation

- Native app: 1,167 tests, 20 environment skips, no failures. Includes journal
  restart, private file permissions, stale-view merges, corrupt records and
  fail-closed persistence checks.
- Portable native adapter: 178 tests, one platform skip, no failures. Covers
  launch loss/restart, feature/control gates, pending-exchange bounds, task
  versus turn completion, and exact opt-in mark scope review.
- Relay: 562 unit tests pass in the host-work build. The focused HTTP/R9 suite
  passes all 13 tests, including nine isolated Postgres cases. The marks case
  checks real Chisel middleware, exact PNG chunks, durable acceptance, grant
  opt-in, stale processes, policy denial, disconnect, heartbeats and lost replies.
  The generic host-work real-HTTP case
  verifies JWT scope separation, original launch identity recovery, authenticated
  message senders, per-recipient task result routing, stale hosts and revocation.
- The pinned production Apple library passes 36 consumer checks; artifact,
  source metadata and packaged fixture integrity are verified. Release/artifact
  tooling has 23 passing tests; workflow tooling has 67.

These are local results, not deployed/native-provider acceptance. CI results
and actual-host release evidence are recorded separately on the draft PR.
