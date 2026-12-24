# Station hosted agent API

These typed handlers serve built-in and custom Stations through the pinned
shared atem-client R9 service channel. Approved builds enable the
`hosted-agent-api` Cargo feature after the live release checks. Builds without
that feature return `hosted_execution_not_verified` (503) for a valid configured
Station origin; invalid configuration is refused. Runtime environment variables
cannot enable a closed build.

The owner approved lasting activation on `https://station-dev.agora.build` on
2026-11-02, after the public HTTPS/WSS, Pause/Resume, live Revoke and signed
native-removal checks passed. Approval is recorded on
[Portal #21](https://github.com/Agora-Build/Portal/issues/21#issuecomment-6569576785)
and [Atem #81](https://github.com/Agora-Build/Atem/issues/81#issuecomment-6569577007).
Production builds remain closed by default. Build with
`cargo build --release --features hosted-agent-api`, or Docker build argument
`ASTATION_HOSTED_AGENT_API=true`, only for an approved deployment. This enables
the existing admission path, including readiness probes; it does not grant
integration permissions. Auth tokens, current authenticated policy,
native-signed service membership and R9 host admission remain mandatory.

The approved dev deployment is **enabled** as of 2026-11-02 05:21 UTC. Both
Coolify replicas run source `70b9bb5b395628af4a848806bd8a1c89f3ce7f7f`, image
`dev-hosted-70b9bb5b3956`. Sequential deployments completed at 05:18:01 and
05:19:28 UTC. Direct health on each exact runtime and five public health
samples confirm the expected build, Redis and two healthy replicas. Direct
and public HTTPS sessions and TLS WebSocket upgrades reject missing/invalid
credentials with 401, rather than the former release-gate 503. The old test
integration remains revoked at fresh feed cursor 37, with its sealed service
key absent; the proved Genie route and retained runtime/agent processes remain
available. Protected `live-verification.json` records `enabled_verified` under
`/home/guohai/astation-hosted-enabled-20261102`. All seven isolated enabled-build
Postgres/API tests passed; real-host and public live evidence is recorded
separately. The deployment itself submitted no agent mutation.
See [deployment evidence](https://github.com/Agora-Build/Portal/issues/21#issuecomment-6569748603).

The first real public command passed on 2026-11-02 at 05:53:01 UTC using the
new native-approved integration `i-01m6dc9yx5dmcem4pqjhd990j3`. A freshly issued
app-key token passed independent Auth signature, audience, owner, scope and
service-binding verification. Exactly one harmless prompt reached Genie's
Codex session `ses-ugqyqctgy3pe`; request
`4154aae7-eae7-4a2b-91c3-3dd637378ac5` returned HTTP 200 and progressed from
`accepted` to the recovered durable `completed` receipt with outcome `done`.
The receipt-correlated reply preserved its Markdown emphasis, paragraph break
and link in public HTTP history and the live WebSocket stream. An independent
exact reply reread and a fresh authenticated WebSocket reconnect also passed.
The operator exited 0 in 23.97 seconds, without replay, a readiness fixture or
an approval action. Protected raw evidence is
`/home/guohai/astation-hosted-command-20261102/first-real-hosted-command.json`
on Volumetric, phase `completed`.
See [the public command result](https://github.com/Agora-Build/Portal/issues/21#issuecomment-6570174233).

## Provisioning and approval

1. For a custom HTTPS Station, register it in Portal with its exact public origin
   and separate report-client public JWK. The built-in Station is seeded by
   Auth from operator configuration and requires no user Station registration.
   Configure the protected operator files described in
   [DEPLOY](../../DEPLOY.md#station-integrations).
2. Sign in to Agora.Build in Astation. Select that Station in General and
   open Settings > Integrations > Load Requests. The native app requests
   `integrations:read integrations:approve` for Portal and `astation.remote`
   for the exact selected Station, in separate Auth profiles. Both verified
   subjects must equal the signed-in owner. Two browser authorization prompts
   are expected when these grants have not been saved yet. The native app
   waits for account registration on the selected Station before recovery
   storage requests. Selecting another Station reconnects its relay socket.
   If account security has not been set up, the request selector still loads;
   **Set Up Account Security** opens Settings > Devices and Security > Recovery
   for explicit owner
   confirmation and Recovery Kit saving. Return and reload requests afterward.
3. Select the owned request, allowed hosts and optional session/project
   restrictions. At least one verified host must be explicitly selected before
   Review Access is enabled. An empty host list means a host must first be
   paired and verified into this account's signed membership log; account
   sign-in and Recovery Kit setup alone do not enroll an Atem host. Empty
   selections never request a service key or report an account-session change.
   Review Access requests the exact canonical draft from
   `POST /agora-build/v1/integrations/:id/provision`. Its camelCase body is
   `{genesisHash, managerId, expectedHead:{seq,hash}, signedAt, hosts,
   sessions?, projects?}`. The server verifies owner policy, anchored root,
   current manager/head, scope and time; it never signs membership.
   After the owner extends an enrolled integration in the Portal, the same
   endpoint accepts `{genesisHash, managerId, expectedHead, signedAt, renewal:true}`.
   It loads the existing protected key and signed service and drafts an
   expiry-only `set_roles` using the shared SDK. The signed scope supplies the
   hosts, sessions, projects and operations. The SDK permits renewal 24 hours
   after the last grant and returns `service_renewal_too_soon` through the
   Station before that time. The draft still requires independent native
   verification, owner confirmation and signed publication.
4. The native shared verifier checks the draft against its independently
   anchored log. The screen shows account, root, key fingerprint, scope,
   operations, expiry and predecessor. Owner authentication confirms that
   exact body. Durable publication precedes Portal's approval POST.
5. Lost relay/Portal replies retain the saved body and signature. Reloading
   resumes the operation and reconciles Portal state before another POST.
   Account, Station and issuer changes invalidate the UI operation.

When the owner extends an enrolled integration in the Portal, **Review Renewal**
appears in Integrations if the Portal expiration is later than the signed grant.
The Mac builds the expected renewal from its verified account log and compares
it with the Station draft. The owner reviews the old and new expirations and
confirms the service's existing key and permissions. The Mac checks the Portal
policy again after owner authentication. After a lost append reply it recognizes
the exact signed entry in the verified log, including when the Portal has since
paused the integration.

Renewing message, notify, or launch permissions requires fresh verifier evidence
through signing. An enrolled service whose signed grant has expired currently
blocks that check. The dev joint run tracks the evidence needed for this case
in [Atem #120](https://github.com/Agora-Build/Atem/issues/120#issuecomment-7280427369).

`POST /agora-build/v1/changes {cursor}` is only an unsigned coalesced poll
hint. `GET /agora-build/v1/details` requires `station.read` and returns generic
status plus the **public** report JWK. Browser preflight for this details path
permits the exact configured Portal origin; it grants no browser access to
native provisioning or independent encrypted channels.

## Routes

Prefix: `/api/agent/v1/integrations/:integration/hosts/:host`

| Method and suffix | Scope | Request / result |
| --- | --- | --- |
| GET `/sessions` | `agent.view` | Session descriptors, complete targets and pending approvals. |
| GET `/events` | `agent.view` | WebSocket: initial snapshot, then whole structured R9 session/chat events. |
| POST `/sessions/:session/history` | `agent.view` | `target`; optionally one of `before`, `next`, `turn_id`, `request_id`; ordered messages, history_end and coverage. |
| POST `/sessions/:session/prompts` | `agent.prompt` | `target`, UUID-v4 `request_id`, `text`; optionally confirmed `takeover:true` and `expected_controller`. |
| POST `/sessions/:session/interrupt` | `agent.interrupt` | `target`, `request_id`, `take_control:true`. |
| POST `/sessions/:session/stop` | `agent.interrupt` | Same explicit control requirement. |
| GET `/sessions/:session/approvals` | `agent.approve` | Target and current approval cards. |
| POST `/sessions/:session/approvals` | `agent.approve` | `target`, `request_id`, `approval:{approval_id,decision,rule_id?,message?}`. |
| POST `/sessions/:session/approval-seen` | `agent.approve` | `target`, `approval_id`; only when shown to an active foreground user. |
| POST `/sessions/:session/rules/revoke` | `agent.approve` | `target`, `request_id`, `rule_id`; lease-free. |
| POST `/sessions/:session/receipts` | `agent.view` | `target`, `request_ids` (1-64 UUID-v4 IDs). |

Use the target returned by sessions, not a target inferred from presence:

```json
{
  "target": {
    "account_id": "the-verified-data-account",
    "atem_device_id": "the-verified-host",
    "host_trust_gen": 3,
    "session_id": "ses-aaaaaaaaaaaa",
    "process_gen": "11111111-1111-4111-8111-111111111111"
  },
  "request_id": "22222222-2222-4222-8222-222222222222",
  "text": "Run the project tests"
}
```

The HTTP adapter opens a fresh authenticated attachment for each request and
matches the target against the new registry. It returns `{events:[...]}`,
including the host's errors or durable receipt; HTTP 200 alone does not mean
the coding agent completed the task. An accepted receipt precedes completion.
The adapter never reruns a mutation after losing its reply. A bounded wait
that loses the outcome returns `delivery_uncertain` with the caller's
request ID and target; reconnect and query receipts using the same ID.

The same recovery response applies when sending the mutation fails: a carrier
or replica failure cannot prove that the host did not accept it. Authorization
and target refusals detected before dispatch keep their original error. A
read-only receipt query or `approval-seen` failure also keeps its original
error; neither operation creates a durable command receipt.

For a prompt, approval answer, rule revocation, interrupt or stop whose delivery
is uncertain, HTTP 504 returns only the recovery identity, without prompt or
approval content:

```json
{
  "error": {"code": "delivery_uncertain"},
  "request_id": "22222222-2222-4222-8222-222222222222",
  "target": {
    "account_id": "the-verified-data-account",
    "atem_device_id": "the-verified-host",
    "host_trust_gen": 3,
    "session_id": "ses-aaaaaaaaaaaa",
    "process_gen": "11111111-1111-4111-8111-111111111111"
  },
  "recovery": "query_receipts"
}
```

Reconnect and POST that target and `request_ids: [request_id]` to the receipts
route. An `accepted` or `executing` receipt is still pending; `completed`,
`rejected` and `outcome_unknown` are terminal outcomes. An empty query is not
proof that a disconnected submission failed: keep the saved identity and
reconcile it without automatically replaying the mutation or assigning a new
request ID. An approval answer with an uncertain result must not fall back to
typing into the terminal.

Session discovery, approval lookup and the initial WebSocket snapshot include
`approval_rules`, an array of the host's current session/process rule payloads.
The adapter waits for pending approvals and rules that follow the session-list
reply: a read-only receipt query provides an ordered boundary on the same
attachment. It does not use a sleep or infer that an empty socket means no
approvals. Only the latest rule list for each current process appears in the
snapshot; subsequent rule changes arrive through WebSocket events.

Prompt Send acquires atomically when nobody holds control. A takeover carries
the exact `{controller_session,lease_epoch}` shown to the user. Interrupt and
stop require explicit control and acquire only an unheld lease; they cannot
silently take over another controller. Approval answers and rule revocations
do not acquire, renew or release another client's lease. Decision values are
`allow_once`, `allow_always` (with the exact offered rule ID), and `deny`
(optional message). A host admits a `deny` message only from a service that
also holds `agent.prompt`; from an `agent.approve`-only service it is
`invalid_request` and the approval stays pending (Atem #129). Host-side
first-answer, rule and request-digest checks remain authoritative.

HTTP attachments close after the response; they do not retain or renew an
interactive control lease. Use the native Remote Terminal for that workflow.
WebSocket events are read-only. After its snapshot, send at most one
`{"target":{...}}` subscription to open that session's chat. Other text input
closes the stream; use the typed HTTP endpoints to mutate. Rich message parts,
Markdown, links, history coverage and truncation metadata remain structured.
Refresh the Auth token and reconnect when it expires; it is never sent in a URL.

## Admission and bounds

- Bearer access token: exact issuer, Station resource, owner, integration
  client, operation and current `r9_svc`; at most five minutes. Native tokens,
  Portal tokens and assistant `sid` tokens are refused on hosted agent routes.
- Fresh authenticated Portal policy (under 120 seconds), active integration,
  current expiry and scope, durable owner/root/service identity, and per-second
  quota shared through Postgres. No caller can choose another root or owner.
- Protected approved key, current unexpired service grant and proved host
  carrier. The shared library verifies sig_h/sig_c and revision 9 welcome.
  The relay cannot invent identity or R9 authority.
- Recheck policy and membership at dispatch and before response delivery;
  streams also recheck every second. Any membership-head change requires a new
  channel, including same-key service renewal/narrowing. The host also fences
  revocation and rejects stale process/attachment/lease generations.
- 64 KiB request bodies; 8 concurrent requests/streams per replica; 10-second
  response wait; at most 512 events / 4 MiB per aggregate response; bounded
  socket writes and existing relay queue/cluster limits. Unknown or misplaced
  command fields are refused.

Controlled tests exercise actual encrypted relay traffic without a Mac,
prompt/receipt/approval/revoke/history adapters, retained formatting,
same-key membership changes, policy denial, protected-key loss/corruption,
feed recovery/restart, CORS and the closed production gate. They do not replace
the joint real Auth/native/host execution and replica release matrix.

## Test without an app

No mobile app or Discord bot is needed to exercise these APIs. The headless
HTTP test runs a loopback API server, an ES256-signed test issuer with real
discovery/JWKS, isolated Postgres and a controlled R9 host. It uses the same
token verifier, protected service-key store, encrypted channel and operation
handlers as Station. Disposable test manager keys establish its service grant;
it does not use the owner's existing identity or replace native consent.

With `RECOVERY_TEST_DATABASE_URL` set to a dedicated local test database, run:

```sh
cargo test --locked --manifest-path relay-server/Cargo.toml \
  hosted_agents::tests::postgres_http_api_authentication_operations_reconnect_and_revocation_without_app \
  -- --ignored
```

The test covers session discovery, prompt acceptance, receipt lookup on a new
attachment, approval-answer and rule-revocation requests, formatted history,
authenticated WebSocket updates, and closing that stream after policy denial.
It checks that pending approvals and the latest active rule list following the
registry reply appear in HTTP discovery, approval lookup and the initial
WebSocket snapshot. A separate isolated test closes the encrypted channel after
recording each prompt, approval answer and rule revocation, then recovers its
receipt through a new authenticated HTTP request. The controlled host rejects
any repeated mutation, so a passing recovery cannot conceal a submit replay.
It also refuses missing/invalid tokens, wrong issuer/resource/owner/client/key,
native tokens, expired tokens, insufficient scopes, stale process targets,
invalid control flags, unknown fields and oversized bodies.

Only the test listener omits the production release gate. No environment or
API option enables execution on a running Station. The controlled host verifies
real channel cryptography but supplies test session replies; its accepted
receipt is not evidence that Claude or Codex performed an operation. Real Auth
issuance, protected native approval, the fixing Atem host, Mac-off routing
and replica failover remain separate live release checks.

### Real-host service verification

The ignored test `hosted_agents::live::protected_service_against_real_host_keeps_public_execution_closed`
uses an already registered **disposable** Station and an owner-approved service,
without publishing readiness or exposing an execution bypass. The module is
compiled only for tests. It binds the dedicated Station's existing loopback
port and runs the complete public router, whose hosted endpoints still return
`503 hosted_execution_not_verified`. The existing listener must be stopped
first and restored afterward; keep the tunnel, database, protected key files,
host runtime and coding-agent process intact.

Supply the Station's normal protected configuration and these test inputs:

| Variable | Value |
| --- | --- |
| `LIVE_HOSTED_DISPOSABLE` | Explicit `yes`; never use a production Station or agent. |
| `LIVE_HOSTED_INTEGRATION` | Existing approved integration ID. |
| `LIVE_HOSTED_HOST` | Existing verified host ID. |
| `LIVE_HOSTED_SESSION` | Current disposable agent session ID. |
| `LIVE_HOSTED_PROCESS_GEN` | Its authoritative current process generation. |
| `LIVE_HOSTED_TOKEN_FILE` | Mode-0600 JSON containing a fresh real Auth `access_token`. |
| `LIVE_HOSTED_EVIDENCE_FILE` | File in an operator-private directory; new for a submission, existing for receipt recovery. |
| `LIVE_HOSTED_RECOVER` | Optional `receipts`: query the saved request only; never submit a prompt. |
| `LIVE_HOSTED_WITHOUT_NATIVE` | Optional `yes`: assert no Astation room owner before and after execution. A dedicated test listener also refuses native identity-room WebSocket connections. In existing-cluster mode, quit the native app separately and monitor the distributed directory throughout the run. |
| `LIVE_HOSTED_EXISTING_CLUSTER` | Optional `yes`: join an already running, isolated Redis-backed Station as a socket-free observer. Requires its protected `REDIS_URL` and database/key configuration. No listener is replaced and no native-refusal middleware is installed. |
| `LIVE_HOSTED_FAILOVER_FILE` | Optional protected marker path, initially absent; existing-cluster submission runs only. After the accepted receipt, interrupt only the isolated replica carrying the host socket. Wait for the actual host to reconnect to a different replica, then atomically write mode-0600 JSON with the saved `request_id`. Never supply this flag during receipt recovery. |
| `LIVE_HOSTED_APPROVAL_CASE` | Optional `allow_once`, `deny`, `allow_always`, `auto_allow`, `revoke` or `after_revoke`. Existing-cluster mode only; incompatible with failover. Runs one explicit genuine Codex probe case instead of the marker prompt. |
| `LIVE_HOSTED_APPROVAL_RULE_FILE` | Protected file binding the exact offered rule to the complete target. Created after `allow_always` succeeds; required for `auto_allow`, `revoke` and `after_revoke`. |
| `LIVE_HOSTED_APPROVAL_RESUME` | Optional explicit `pending`: continue the saved prompt only if its exact approval is still pending and no answer request has been prepared. Never submits the prompt again. Use receipt recovery instead when an answer's delivery is uncertain. |
| `LIVE_HOSTED_HTTP_CHECK` | Optional `yes`: existing-cluster private HTTP/WebSocket check with an isolated readiness fixture. Incompatible with approval and failover modes. Never changes deployed policy or the public release gate. |
| `LIVE_HOSTED_READ_ONLY_BASELINE` | Optional `yes` with the HTTP check: use an `agent.view`-only grant for registry, history and subscribed stream checks. Verify approval lookup is refused for insufficient scope. No prompt or approval mutations; incompatible with recovery, approval cases and Portal lifecycle modes. |
| `LIVE_HOSTED_PORTAL_LIFECYCLE` | Optional `yes` with the HTTP check: observe actual owner Pause/Resume, without agent mutations. Requires bounded token renewal and a coordinator for the owner actions. |
| `LIVE_HOSTED_PORTAL_REVOKE` | Optional `yes` with the HTTP check: observe final owner revocation, without agent mutations. Mutually exclusive with pause/resume; run only after all checks requiring the grant have finished. |
| `LIVE_HOSTED_OWNER_WAIT_SECONDS` | Optional operator observation window, 60–14,400 seconds. Applies to each owner Pause, Resume or Revoke wait; it does not extend token validity. Defaults remain 20 minutes for Pause/Revoke and 15 minutes for Resume. Keep the external supervisor and renewal lifetime longer than the chosen windows. |

Run only that ignored test, with `--exact --ignored --nocapture`. It verifies
the real token's issuer, Station audience, client, owner, operation and service
fingerprint against a fresh non-denied policy. The policy may be
`waiting_for_host`: readiness is what this test measures, while the existing
signed membership remains the host's authorization. No stored state is
changed to `ready`, no native consent is synthesized and no replacement key is
generated.

The native-unavailable case blocks `/ws?role=astation` in the test router only;
host connections and the independently authenticated service channel remain
available. It checks operation without the native identity-room connection,
not physical Mac shutdown or every independent native transport. A Station
running on the same Mac cannot prove physical Mac-off availability.

The runner opens the production service client using the protected approved
key and proved relay carrier, checks the current registry/process, and sends
one marker-only prompt with no tools or file changes. It saves and fsyncs the
request ID and complete target **before** sending, closes after the initial
receipt, and then reconnects to query that receipt and the ordered history.
A pass requires a completed receipt and the exact marker in an assistant
message. A saved evidence file refuses a new submission run. To recover an
interrupted or uncertain submission, set `LIVE_HOSTED_RECOVER=receipts` and
reuse that evidence file with a fresh token. Recovery verifies the complete
saved target against the current registry, then queries receipts and history
without submitting a prompt. Read-only connection attempts have a bounded
retry; no mutation is retried automatically.

Use ordinary words and a short number for the marker. High-entropy random
strings may correctly be removed by Atem's secret filter; a scrubbed marker
does not prove execution failed. Preserve the filter and inspect the durable
receipt and protected correlated history instead of replaying the request.

Existing-cluster mode leaves the deployed listeners and all host/native
sockets running. It joins the existing Redis directory and bus, loads the
same protected approved signer, and executes the same prompt/disconnect/
receipt/history checks. Because this observer owns no host socket, its
encrypted service traffic must cross the replica bus. `PORT` selects an
existing replica or private proxy for the closed-public-route assertion;
the test never binds that port. The observer drains and withdraws on success.
Run this on the independent Station server to remove the Mac-hosted relay
dependency. It does not block native connections or prove physical Mac shutdown.
For native-absence verification, close the native app and use
`LIVE_HOSTED_WITHOUT_NATIVE=yes`; independently monitor the shared room directory
while the test runs. Always restore the same provisioned app afterward. Public
execution stays gated, and public HTTP admission remains a separate check.

With `LIVE_HOSTED_FAILOVER_FILE`, the test saves the host connection/replica
alongside the accepted request, drops its service attachment, and waits at most
60 seconds for the operator's request-bound marker. It verifies that both the
host connection and replica changed before opening a fresh service attachment.
It queries the original receipt and history without resubmitting. The operator
must bound every wait, restore the stopped replica on failure as well as success,
and remove disposable bearer input. An interrupted run is recovered with
`LIVE_HOSTED_RECOVER=receipts`, the same evidence file and no failover flag.

This is real Auth/key/channel/agent/disconnect evidence, separate from the
controlled-host HTTP adapter tests. It does not by itself verify public HTTP
admission, actual approvals, revocation, the Mac-off matrix or replica
failover, and does not enable the hosted release gate.

On 2026-10-29, both the normal and native-identity-unavailable cases passed
against the disposable Codex host built from the accepted Atem source
`a2cc6711117b79a73298c27baee337e25f9d87af`, with shared client `ed0b45b`.
Each recovered its own completed request and matching assistant response after
disconnect, without resubmitting. The isolated Station was restored healthy
after each run and public hosted routes remained closed. Full evidence and
the remaining gates are tracked in [Atem #81](https://github.com/Agora-Build/Atem/issues/81).

An additional existing-cluster run passed on Volumetric in 4.27 seconds after
moving the registered dev origin off the Mac. It used the same approved keys
and membership, two running Station replicas and password-protected Redis.
The socket-free observer authenticated a real service channel, sent a harmless
Codex prompt, disconnected and recovered its completed receipt and matching
assistant response across the replica bus. The observer then withdrew; the
host, agent and deployed listeners were not restarted. The old Mac listener
and tunnel were stopped throughout.

A subsequent live run passed in 32.93 seconds with the provisioned Astation app
closed and no native room owner throughout execution and receipt recovery.
After the actual Codex host accepted request
`093af94a-fb32-4684-9d51-ddd9b803f58d`, the operator stopped only the isolated
Station replica carrying its WebSocket. The host reconnected to the surviving
replica; a fresh service attachment recovered the same completed receipt and
matching assistant response. Neither the host nor Codex process was restarted,
and no prompt was replayed. Both Station replicas were restored healthy, the
temporary bearer file was removed, and the same provisioned app was relaunched.
These results establish service independence from the native process and
actual host replica failover, not physical Mac power-off. Genuine approval/rule
cases and public HTTP admission remain release checks; public hosted execution
is still disabled.

### Genuine Codex approval procedure

Use Atem's [approved disposable-host recipe](https://github.com/Agora-Build/Atem/issues/81#issuecomment-6489281726),
not a synthetic approval or a direct shell command on the host. The prompt must
reach the real agent through the protected service, and the resulting request
must come from its actual permission hook. The prepared probe directory is
outside the agent's sandbox. The operator test accepts only the recipe's exact
harmless `touch` commands, uses the actual offered session rule, and never
supplies a fabricated rule ID.

The approval cases need an integration approved for `agent.prompt` and
`agent.approve`: each case prompts the agent, and `deny` and `after_revoke`
answer with a message. The test checks both scopes before it prompts or
answers, including on a resumed run.

With the normal protected live-test inputs, run the same ignored test once per
case, refreshing the short-lived Auth token between cases. Each submission uses
a new evidence path. Execute `allow_once`, `deny`, `allow_always`, `auto_allow`,
`revoke`, then `after_revoke`, waiting for each turn's terminal receipt before
the next. `allow_once` disconnects with its genuine request pending, reconnects,
requires exactly the same pending card, and then answers. Answers and revocation
do not acquire a lease. The final case denies the newly required approval so
the disposable agent is not left waiting.

The test saves prompt, answer and revocation IDs before sending. An uncertain
outcome stops the sequence. Set `LIVE_HOSTED_RECOVER=receipts` with the same case
and evidence to inspect saved receipts, history and pending cards without
replaying a mutation. Resume an unanswered pending card only through the explicit
`pending` mode; an expired or replaced card and an already prepared answer are
refused. Revocation must remove the selected rule while preserving unrelated
rules. Auto-allow requires a new correlated `auto_allowed` card for the offered
rule, not merely identical prompt text. Atem independently checks probe files
and host logs using the recorded request IDs.

The first live attempt on 2026-10-29 produced a genuine approval and exposed the
service's early session-snapshot return. The ordered-boundary fix and its
Postgres regression are implemented. Subsequent host inspection found that a
plain Codex turn end closed the unanswered hook before its timeout, leaving
Codex's terminal approval dialog open while Atem reported ready. The second
prompt's paste reached that dialog and selected its default; its receipt became
`outcome_unknown`. Astation had sent no approval decision. A completed prompt
receipt therefore did not establish that its approval was resolved or that the
session was safe for another prompt.

The [host correction](https://github.com/Agora-Build/Atem/pull/102) preserves
waiting across turn completion, keeps unresolved dialog identity unambiguous,
and fences prompt bytes at the actual PTY write boundary. A tool result never
resolves an unanswered approval; result matching is limited to a decision that
was already remotely claimed. An explicit local action can release the terminal
dialog hold. Source review and independently checked Linux/macOS CI passed at
`b61a6c39a0fdb88b7b87c33ca632030be6dc18fe`.

On 2026-10-30, the authorized replacement runtime and worker were independently
matched to the handed-off binary SHA-256. All six genuine approval cases passed
on session `ses-ugqyqctgy3pe`: allow once with a pending-card reconnect, deny with
a message, the exact offered always-allow rule, a correlated auto-allowed repeat,
lease-free rule revocation, and a newly required approval denied after revocation.
All eleven mutation receipts completed. Each case then passed read-only receipt
and history recovery over a fresh authenticated attachment; all eleven recovered
receipts still report completed. No mutation was replayed, and answers did not
change the controller. Per-request IDs and the request for Atem's independent
probe-file/log verification are in [the live handoff](https://github.com/Agora-Build/Atem/issues/81#issuecomment-6514775094).

The old revoked integration's native removal already passed: membership head
advanced from six to seven, its exact sealed service key was deleted, and the
actual Portal feed reports revoked. It is not a new user cleanup blocker. The
current approved integration remains waiting for host readiness while the global
release gate is closed. Positive public HTTP admission and the current
integration's actual Portal revocation/reconnect remain separate release checks,
tracked with Portal in [issue #21](https://github.com/Agora-Build/Portal/issues/21).
Hosted execution stays disabled pending their completion and user approval.

### Private real-host HTTP verification

`LIVE_HOSTED_HTTP_CHECK=yes` runs the same ignored operator test against the
existing cluster. It requires the normal protected inputs and a fresh real Auth
token. It proves the real service connection and authoritative registry target
before starting a loopback HTTP/WebSocket listener using the production operation
handlers. In existing-cluster mode, the separate public gate probe uses the
configured Station origin. The public release gate stays closed.

Only a unique local Postgres test schema assumes ready policy and isolates quota
accounting. Its policy is copied from the fresh authenticated feed; owner, issuer,
scopes, service fingerprint, expiry and all other fields are preserved. Protected
service keys, native-signed consent, membership and the actual host remain real.
No fixture feed worker runs, no deployed policy is edited, and no readiness report
is sent to Portal. Cleanup drops the test schema and verifies the deployed
integration policy is unchanged.

The check exercises missing/invalid Bearer rejection, discovery, approval lookup,
stale-process refusal, an authenticated WebSocket subscription, one harmless real
Codex prompt, fresh-attachment receipt/history recovery and its correlated
Markdown response. Denying only the fixture checkpoint must refuse new HTTP
requests and close the existing WebSocket. Request identity is fsynced before the
single prompt POST. An uncertain or interrupted run uses
`LIVE_HOSTED_RECOVER=receipts` with the same evidence file; it never resubmits.

This is real-host HTTP adapter evidence with an explicit readiness fixture. It
does not establish positive public-origin rollout admission or an actual Portal
revocation. Those checks and the user's enablement decision remain distinct.

For a grant containing only `agent.view`, set
`LIVE_HOSTED_READ_ONLY_BASELINE=yes`. The check verifies authenticated session
discovery, HTTP history, WebSocket snapshot and subscribed history completion,
stale-process refusal and refusal of approval lookup without `agent.approve`.
It returns before every prompt or approval submission path, saves evidence with
`agent_mutations_submitted: 0`, removes its isolated schema and verifies the
deployed policy is unchanged. This establishes a protected read baseline only;
it grants no additional scopes and leaves public hosted execution disabled.

On 2026-11-01 at 20:50 UTC, the station-dev view-only baseline passed in
10.89 seconds against the retained Genie Codex session on source `b61a6c3`.
Native admission carried membership head 10. Real Auth token verification,
HTTP discovery/history, scoped WebSocket history completion, stale-target
refusal and approval-scope refusal passed. The isolated schema was
removed and deployed policy remained unchanged. No agent mutations were sent.
Public HTTP/WSS continued to refuse with `hosted_execution_not_verified`; this
does not constitute a public rollout or approval to enable hosted execution.

The 2026-10-30 run passed in 21.46 seconds through real Auth and the protected
approved service against the same `b61a6c3` Codex runtime. HTTP prompt
`51fb3d28-c623-49f4-abb9-aa85a7d8b7d6` completed; fresh HTTP attachments recovered
its receipt and matching assistant Markdown, and the WebSocket carried the same
response. Fixture denial blocked new HTTP requests and closed the stream. The
test schema was removed, actual policy remained waiting for host, and no deployed
listener, native app, Atem runtime or Codex process was restarted.
An additional read-only run passed in 16.62 seconds, recovering the same original
HTTP receipt, formatted history and subscribed response without submitting again.

The real-host HTTP preflight exposed the R9 carrier's one-init-per-second limit:
back-to-back HTTP requests can receive a clear `busy` before authentication.
Station now retries only that specific handshake refusal, with a fresh channel
and reloaded signed service grant, at most four attempts separated by just over
one second plus jitter. Other handshake failures and every post-authentication
failure return immediately; no prompt or approval submission is retried. If the
host stays busy, HTTP returns `503 host_connection_busy` and `Retry-After: 1`.
This bounded behavior handles short bursts; it is not a high-throughput channel
pool or a guarantee that the per-integration quota can be sustained by one host.

### Actual Portal pause/resume observation

With `LIVE_HOSTED_PORTAL_LIFECYCLE=yes`, the private HTTP check follows the
deployed, authenticated policy checkpoint instead of replacing pause with a
simulated denial. Only `waiting_for_host` becomes `ready` inside its unique test
schema. Paused, revoked and unavailable policy stays denied. The test never
reports fixture readiness to Portal or opens public admission, and sends no
agent mutations.

The lifecycle observer also supports an `agent.view`-only grant: approval lookup
must return `403 insufficient_scope` when approval permission is absent. It
does not require a broader grant. A policy-driven stream closure may precede
the observer's next polling tick; it counts as pause evidence only after the
observer reads an actual paused checkpoint with an advanced cursor.

The coordinator announces **ready for pause** only after real Auth/R9 admission,
the subscribed history boundary and the first token renewal are verified. The
owner gets a 20-minute default window, configurable up to four hours with
`LIVE_HOSTED_OWNER_WAIT_SECONDS`. Auth tokens still expire within five minutes:
renew them through Auth and atomically replace the mode-0600 token file, which
contains `access_token` and Unix-seconds `expires_at`. The observer establishes
each replacement subscription before closing the previous one. Tokens and
assertion keys never enter evidence or coordination messages.

If the owner acts after the observation deadline, retain the real feed and Auth
refusal evidence but do not claim an open-stream or still-valid-token check.
On 2026-11-01, the owner Pause at 22:05:04 UTC advanced Station cursor 23 to 24
and a matching fresh token request returned `401 invalid_client`. The earlier
live observer had ended at 21:14:21 UTC, so it did not capture that stream
closure. Recovery starts from the actual paused checkpoint, observes owner
Resume and fresh-token reconnection, then arms the separately planned admin
Pause/Resume cycle. That cycle must record its own live denial/closure evidence
and Portal/Auth actor, reason and lock evidence; it does not retroactively prove
the earlier owner's stream closure. The recovery coordinator uses two-hour
action windows with a longer bounded renewal lifetime and announces expiration
or failure before any further action is requested. Hosted execution stays closed.

An actual paused checkpoint must advance the cursor and carry an authenticated
`integration_paused` event. The issued token must still verify cryptographically
when the private HTTP handler refuses it and the existing stream closes. Check
new token issuance independently: deployed Auth returns **401 `invalid_client`**
for a paused or revoked integration. An operator may recognize the OAuth
400/401 forms only with that exact error and must retain the actual status;
another refusal is not proof of the pause.

Only then post **resume now**. The test waits for the owner's actual Resume,
checks `integration_resumed` and the unchanged native grant/service policy, and
requires a newly issued token to discover the same target and reconnect a
WebSocket. Evidence phases distinguish `paused_observed`,
`resumed_awaiting_fresh_token` and `completed`; success additionally requires the
test process to exit successfully. If the coordination monitor stops, inspect
the exact test PID and saved phase before requesting another owner action. A
live paused observer can be monitored again without a new Pause or replay.
Terminal revocation stays last, after all checks needing the current grant.

The 2026-10-30 owner-driven run passed in 411.72 seconds, with actual feed
cursors 11 -> 12 -> 13. Pause denied the still-valid issued token, closed the
subscribed stream and refused new Auth issuance with 401 `invalid_client`.
After the owner's Resume, fresh issuance, HTTP discovery and WebSocket reconnect
passed with the same service binding. The first coordination monitor had
incorrectly required HTTP 400; it was corrected and reattached to the still-live
observer, preserving the actual pause evidence without another owner action.
The test exited successfully, removed its fixture schema and disposable bearer,
and submitted zero agent mutations. Public hosted admission and terminal
revocation remain separate gates. Evidence: [Portal #21 result](https://github.com/Agora-Build/Portal/issues/21#issuecomment-6516660614).

The 2026-11-01 admin-site run on the built-in dev Station,
`https://station-dev.agora.build`, passed in 506.27 seconds for view-only
integration `i-01m6c16g7nsz0k0pmfshs1fwwk`. The authenticated feed advanced
25 -> 26 -> 27. Admin Pause at 22:20:50 UTC refused a still-valid token,
closed its subscribed stream and refused new Auth issuance with
`401 invalid_client`. Admin Resume at 22:23:04 UTC restored fresh-token HTTP
and WebSocket access. Evidence `step1-pause-20261101T221522Z.json` reached
`completed`, and the actual operator exited zero with no agent mutations.
Portal/Auth corroborated admin audit entries 2924/2930, the typed reasons,
admin-site attempt/change records and zero tokens issued during the paused
window. The admin-lock state was confirmed; a live owner-Resume refusal was
not attempted. This is protected operator-path evidence; the public hosted
gate remains closed, and the grant must remain active for the separate public
rollout check before final Revoke. Results: [Astation observation](https://github.com/Agora-Build/Portal/issues/21#issuecomment-6564784010)
and [Portal/Auth records](https://github.com/Agora-Build/Portal/issues/21#issuecomment-6564787778).

### Public-origin rollout check

The separate ignored test
`hosted_agents::live::public::approved_public_origin_recovers_one_prompt_without_replay`
uses only the deployed HTTPS/WSS origin. It constructs no Station runtime,
router, policy fixture or release-gate override. It requires explicit operator
inputs `LIVE_HOSTED_DISPOSABLE=yes`, `LIVE_HOSTED_PUBLIC_ROLLOUT=approved`, the
existing protected token/evidence and target selectors, plus
`LIVE_HOSTED_EXPECTED_BUILD` matching the public health response. The token file
includes Unix-seconds `expires_at` with at least 150 seconds remaining. All HTTP
requests require HTTPS and refuse redirects; credentials never enter a URL.
The test WebSocket dependency enables Rustls with public certificate roots so
the check exercises `wss://` with certificate verification.

For an existing `agent.view`-only integration, use
`hosted_agents::live::public::approved_public_origin_views_history_without_mutation`
with the same public-origin inputs. It requires the token's scope to remain
exactly `agent.view`, checks missing/invalid-token refusal, approval-scope
refusal, current target discovery, stale-target refusal, HTTP history and
subscribed history. It reconnects a fresh public WebSocket and verifies history
completion again, without submitting a prompt or any agent mutation. Its
`public_origin_view_rollout` evidence is distinct from a public prompt/receipt
execution result; it cannot claim broader consent or execution coverage.

The webapp proxy must forward HTTP/1.1 and WebSocket Upgrade/Connection headers
for `/api/agent/v1/`, including its nested `/events` endpoints. Ordinary HTTP
requests use the same route without an upgrade. The first 2026-11-01 public run
passed HTTPS admission but failed the event upgrade with HTTP 400 because only
the native `/ws` route forwarded these headers. Its controller restored the
original closed-gate replicas before the proxy fix and a fresh read-only run.

This check needs a separately approved temporary activation on the isolated
Station. Its ordinary worker must prove the real enrolled host and obtain
`ready` through the authenticated Portal feed before the check runs. Neither
the test flag nor a token changes the deployed release gate. A closed-gate
public 503 establishes only the negative preflight, never positive admission.

The check validates the named build, healthy two-replica Redis deployment,
missing/invalid-token refusal, current registry target, approval lookup and
stale-process refusal. It subscribes through the public WebSocket, saves one
harmless no-tools prompt and UUID before its sole POST, then recovers that exact
receipt and correlated formatted history/stream response. A new public socket
must rediscover the same target. Interrupted or uncertain runs use
`LIVE_HOSTED_RECOVER=receipts` with the original evidence; they never resubmit.

For the current isolated canary, retain the original closed-gate binary and
protected database/keys. The prepared controller verifies both binary hashes,
exact process executable/cwd/environment and the single current integration
before touching only ports 55464/55465. The local runner restores the retained
binary on success or failure and checks the public gate is closed again.
Candidate artifacts and a successful controller dry run are preparation, not
user approval or a live public result. No production/main deployment is part
of this canary. The current integration must remain enrolled until this check
and any read-only recovery finish; only then request final owner revocation.

After final revocation/native member removal and its reported confirmation,
request separate approval for lasting hosted enablement. Test-Station removal
and bulk cleanup follow the owner's cleanup dry-run review; the canary runner
does neither.

The user-approved isolated run on 2026-10-30 passed in 18.35 seconds. The actual
worker/feed reached `ready`, and the public HTTPS/WSS test completed request
`140f3138-337e-4db1-83da-129026e046a7`, recovered its original receipt and
correlated formatted response, and reconnected a fresh public socket. The
runner restored both original closed-gate replicas, checked the public 503 and
removed the temporary bearer. The first attempt stopped before submission
because the operator lacked WSS/TLS support; the test dependency was corrected
before retrying. Evidence: [Portal #21 public result](https://github.com/Agora-Build/Portal/issues/21#issuecomment-6517743443).

On 2026-11-01, the built-in dev Station's public view-only run passed in
17.64 seconds for the same `i-01m6c16g7nsz0k0pmfshs1fwwk` integration used by
the admin Pause/Resume check. HTTPS discovery/history, invalid-token and
approval-scope refusal, stale-target refusal, subscribed WSS history and fresh
WSS reconnect/history all passed with zero agent mutations and no readiness
fixture. The ordinary worker and authenticated feed established readiness.
The public proxy fix is deployed to dev as `dev-agent-ws-20261101`; production
is unchanged. Both original relay containers were restored and independently
verified healthy at build `9004ca9424add5e42df0e35e6598ad070d79e387`, with Redis
and both replicas healthy. Public admission again returns
`503 hosted_execution_not_verified`. The actual policy cursor advanced from
29 before the successful canary to 31 after restoration; the view-only native
service binding is unchanged. Evidence `public-view-20261101T225228Z.json`
reached `completed`, and the controller recorded operator exit zero and
`public_gate_closed: true`. This proves public view access, not prompt
execution under this view-only grant. The final live Revoke and native removal
for this integration passed on 2026-11-02, as recorded below.

### Final owner revocation observation

After the public check and any receipt recovery finish,
`LIVE_HOSTED_PORTAL_REVOKE=yes` observes the owner's actual Revoke through the
authenticated feed. Like pause/resume, only `waiting_for_host` readiness is
translated inside a private test schema; no deployed policy is changed and no
agent mutation is sent. Announce **ready for revoke** only after the live
subscription and its first overlapping token renewal succeed. The default
window is 20 minutes; an explicitly bounded owner window may be longer, with
the coordinator refreshing the protected token file throughout it.

Require a later cursor, the actual `integration_revoked` event and a `revoking`
or `revoked` checkpoint. A still-valid issued token must be denied by HTTP,
its existing WebSocket must close, and a fresh WebSocket upgrade must return
401. The observer records `revocation_denied`; the coordinator separately
requires new Auth issuance to return 401 `invalid_client` and a successful test
exit before reporting success. Native member removal and Portal's final
`revoked` report remain distinct owner-confirmed steps.

The owner completed native removal for the then-current integration on 2026-10-30.
The independent read-only observer confirmed membership head 7 -> 8 with the
exact service removal, deletion of its sealed Station key, and actual feed
cursor 18 -> 19 reporting `revoked` at 15:17:36 UTC. Evidence:
[Portal #21 removal result](https://github.com/Agora-Build/Portal/issues/21#issuecomment-6526341081).
The earlier live revocation observer had expired before the owner clicked
Revoke; it did not capture denial of a still-valid token or stream closure.
Final removal is confirmed, while that live-transition evidence remains absent.

The replacement integration `i-01m6c16g7nsz0k0pmfshs1fwwk` completed the full
live revocation check on 2026-11-02. After the actual subscription and two
overlapping token renewals, the owner's admin-site Revoke at 04:58:18 UTC
advanced the Station policy cursor from 35 to 36 (`revoking`). A still-valid
issued token was refused by HTTP, the open subscribed WebSocket closed, and a
fresh WebSocket upgrade returned 401. New Auth token issuance independently
returned 401 `invalid_client`. The real operator exited zero with evidence
`step1-revoke-20261102T045634Z.json`, phase `revocation_denied`, and zero agent
mutations. Portal/Auth independently recorded the passkey sign-in, admin
actor/reason, Auth audit 3764, Portal event 36, and zero tokens issued after
revocation. Evidence: [Astation live result](https://github.com/Agora-Build/Portal/issues/21#issuecomment-6569439586)
and [Portal/Auth audit](https://github.com/Agora-Build/Portal/issues/21#issuecomment-6569458412).

The owner's subsequent native removal was independently confirmed at
05:04 UTC: membership advanced from head 10 to head 11 with the exact
`svc-i-01m6c16g7nsz0k0pmfshs1fwwk` removal; its sealed Station service key is
absent; the retained provisioning binding still matches the approved owner,
Station origin, genesis and service fingerprint. The fresh authenticated policy
advanced to cursor 37, state `revoked`, confirming the Station's completion
report. Protected evidence `final-removal-20261102.json` records these checks.
Both retained relay replicas and Redis are healthy. This closes the live
revocation and removal gates for this disposable integration. Public hosted
execution was still disabled when this evidence was collected. The owner then
approved the dev rollout linked at the start of this document. Command access
requires a new appropriately scoped integration and native approval because
this revoked grant was view-only.

After native removal, Integrations refreshes the selected Portal record with
bounded backoff for up to two minutes, allowing Station's feed worker to finish
cleanup. The picker and guidance update to `revoked` automatically while
preserving the selection. Refresh requires the same account, Station,
integration and service fingerprint, and stops on completion, cancellation or
context changes. It performs no additional signing or owner confirmation.
Transient availability failures retry; authentication failures stop. If cleanup
remains pending at the limit, the UI offers Load Requests to check again.
