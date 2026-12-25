# Delegated Station implementation (#79)

What the Station's delegated store does today: its control feeds, the ownership
of a device list, reporting to Portal, and recovery fencing. The shared core is
the pin in `relay-server/Cargo.toml`. The Mac's delegated controls (a signed stop
of an integration, and Control Activity) stay off in production: the app gives
them no authorization until the joint checks in #79 pass.

## Implemented

- One durable own feed per Station/account/genesis, including an empty feed.
  Membership, record append, signing high-water and shared ACK ledger use the
  same recovery-root transaction and lock. Failed commits expose no record or
  ACK evidence; a reused record ID with a different body is refused.
- Strict `heads`, correlated `control_sync`, `membership_fetch`, and whole-ACK
  validation on current proved host associations. Periodic heads every 30 s,
  durable-change wakeups and replica nudges re-read authority from storage.
  Bounded responses use the shared builders, 64-item/262144-byte limits and
  30-second handler deadlines.
- Queued control responses carry their original host association, checked
  again under the membership lock at the socket write. Trust generation is
  captured at admission, including when a generation changes without a key
  change. Obsolete control frames are discarded during close flushing too; they cannot
  prevent an independently authorized #80 verification completion from flushing.
- Durable shared-ledger report outbox with stable IDs/bodies, per-host effect
  evidence, retry pacing, explicit refusal and report-client stop/resume.
  Committed reporting may settle during a membership freeze; new authority and
  host ACKs stay blocked.
- Protected service-key reconciliation from authenticated Portal state:
  cover, hold, release, revoke and a later explicit interrupt. Expiry emits
  nothing. Covered hosts come from verified grant history, so narrowing a scope
  cannot remove a previously covered host from revocation accounting. A native
  revoke cannot be undone by a later active Portal snapshot. A separate own-key
  revoke is still issued for Portal reporting. Keys remain until signed R9
  membership removal, rather than being deleted on Portal revocation alone.
- Durable deployment-generation recovery fence, initial-history check and
  operator status/fence commands. A restore's externally increased generation
  blocks stale replicas, feed/ACK operations, signing and queued socket frames.
  Reporting holds the fence through actual HTTP delivery and commits ledger
  settlement together with its global delivery marker. This implements fencing,
  not complete snapshot reconstruction or reopening after a restore.

## Exact Portal recovery source

The Station has an explicit report-credential consumer for
`GET /api/v1/stations/changes?checkpoint=1`. It requires the checkpoint key,
an empty changes list and one bounded, duplicate-free response. A legacy
cursor-zero reply, partial/page-shaped snapshot or invalid response is refused.
The configured report binding travels with the stored source. Built-in
`station.agora.build` and `station-dev.agora.build` snapshots require account
completeness and bindings; custom snapshots must contain neither, even as null.
An incomplete account view never means an absent account is enabled. A legacy
null revocation time stays unknown.

The collector retains this exact source with the policy's existing durable
compare-and-swap revision. Equal feed cursors do not suppress binding changes:
the binding content/version and a fresh local revision are retained together.
Lower/conflicting binding versions and disappearing known bindings/integrations
are refused, retaining the prior source for recovery. A later ordinary feed
response or denial invalidates the source's current-revision marker without
erasing its retained evidence. Delayed replica writes cannot overwrite either.
Collecting this source never replaces live integrations/cursor, refreshes their
authorization age, or clears an execution denial.

The Station integration worker polls the exact checkpoint after catching up
with the ordinary feed for its configured delegated or recovery-review origin.
All replicas share one checkpoint attempt per minute, including on restart or
an unsigned nudge. Each attempt reads the checkpoint even if the feed cursor
stayed fixed. A full ordinary page is processed before another checkpoint
attempt. Legacy Station deployments continue their ordinary feed polling.
On the built-in Station, an exact checkpoint also seeds account availability
for delegated service signing. The ordinary feed applies account disables,
enables, incomplete markers and baselines from that cursor in the same
transaction as the integration policy. A backlog, reset, malformed account
change or unavailable baseline blocks new covers for active services and
blocks releases. Holds and terminal stops can still be signed. The normal
policy freshness check also applies. Custom Stations use their own policy.
When a built-in Station has observed a binding for the service's R9 account and
genesis, an unbound, released or transferred binding prevents a fresh release.
Both the live signer and the recovery review check the owner. Never-bound lists
retain the existing root-owner and account-availability checks. Binding changes
can take effect at the same feed cursor.
The checkpoint's polling interval sets no ownership freshness guarantee.
Before signing a release, the built-in Station checks how far every reporting
credential has read for this issuer, Portal and Station. The signing replica
must catch up to that cursor. An observed account disable or incomplete baseline
requires a strictly later, complete account view before release. Station retains
these cursor bounds when a credential is retired. Recovery checks the same
bounds when reviewing a proposed release.
The active built-in Station applies an authenticated D27 admin release only
when its D27 checkpoint names the same bound owner, R9 account, genesis,
binding ID and version. A higher observation or conflicting binding at that
version on another reporting credential blocks application. One PostgreSQL
transaction retains the release ID, advances the binding to `released`, and
queues the exact `binding_changed` report. Replicas share that row across
report credential rotation and restart. Delivery follows route closure.
For a bound list, live service signing also requires a completed ordinary
feed read that began less than 60 seconds ago. Station saves its start time
with the applied feed page. A full page, cursor reset or denial removes that
evidence. A failed HTTP request cannot extend it. The active built-in
Station targets a read every 20 seconds and polls on a nudge. Slow signing
or reporting runs in a separate worker. Route dispatch and closure must
check their own evidence before the same bound can apply to live sockets.
Binding-to-room ownership enforcement,
account lifecycle closures, history/clock completeness and locked plan-source
comparison remain required. No provider, signing, publication or reopening is
enabled by a successful collection. D27 pending releases/admin actions are not
inferred. The normal hosted policy polling path remains in use.

## Requesting a native ownership challenge

On the built-in Station, a signed-in Mac manager requests a challenge immediately
before the owner confirmation. The request goes to
`POST /agora-build/v1/logs/{genesis}/binding/challenge` with its Station-audience
`astation.remote` bearer. It supplies the chosen action, R9 account, locally
verified membership head, signer and expected ownership record:

```json
{"action":"bind","account_id":"acct-example","head":{"seq":1,"hash":"<64 lowercase hex>"},"signer":"member:mac","expected_binding":{"state":"never_bound"}}
```

The issuer, subject and authentication time come from the validated login.
A transfer uses the new owner's login and names the old owner in the expected
record. An unbind uses the current owner's login. Station checks the Portal
binding, account availability and current manager before committing the SDK
challenge to PostgreSQL. Replicas can return the same outstanding challenge
after a lost response. The lease ends within 30 seconds and by token expiry.
The request and response use the delegated gate.

When an independent owner's consent is outstanding, the manager's first
signed `POST /agora-build/v1/logs/{genesis}/binding/commit` returns HTTP 202
with `{"awaiting_consent":true}` after Station stores the proof. The other
owner uses their own Station-audience native login to call
`GET /agora-build/v1/binding/consent-request`. The private response has one
field, `request`, containing the next eligible SDK challenge or `null`.
Station rechecks current room ownership, the manager signature and the
request deadline on discovery. Each owner sees only the challenge they can
consent to. The manager retries the saved proof during the original login
and deadline. After expiry, the receipt endpoint distinguishes a committed
ownership change from an expired request.

For a transfer, the current owner sends the reviewed challenge as the body of
`POST /agora-build/v1/logs/{genesis}/binding/transfer-consent` using their
own Station-audience native login. Station compares the full challenge with
the saved request, checks both accounts and the current ownership and
membership, and records consent on that nonce in shared PostgreSQL. It
returns `{"consented":true}` after commit. The earlier of the current owner's
token expiry and the challenge expiry ends that consent. A retry during that
period preserves the original deadline. A different recipient or binding
version requires a new review.

For the first binding of a list, the manager reviews `bind` with
`expected_binding.state` set to `never_bound`. Station keeps a private
digest of the rooms and their resolved owners on that nonce. Each foreign
room owner submits the same challenge to the existing consent endpoint from
their own native login. Consent covers that owner's rooms in the review and
expires with the earlier of their token and the challenge. The response
contains only `{"consented":true}`.

At commit, Station locks the root and reads the room lookup again, including
retained offline rooms and the issuer-mapped account on a proved host's
recovery root. When the root and a registration name different owners, each
foreign owner must consent. A change of room or owner requires a fresh challenge.
Every resolved owner must still be enabled, and every required consent must
still be valid. Conflicting ownership or an unmapped registration prevents the
binding. The transition, nonce consumption, route retirement and Portal report
share one transaction. The exact manager proof retrieves its original receipt
after a lost response.

## Native client HTTP carriage

All endpoints are under `/api/remote/v1/logs/{genesis}/control`, require the
existing account access token, return `Cache-Control: no-store`, and check the
account's ownership of the root. Login permits storage access, never signing
or host authority. All are unavailable while the delegated runtime gate is off.

| Method/path | Request | Response |
| --- | --- | --- |
| GET base | none | Shared `heads` envelope for this Station |
| POST `/sync` | Exact shared `control_sync` envelope | Correlated shared result or metadata-free refusal |
| POST `/reservations` | `{principal, manager, expected:{seq,hash}}` | `{issued_at}`; monotonically reserved before signing |
| POST `/records` | `{record:<signed object>, expected:{seq,hash}}` | `{record_id, appended}` after durable publication |

Requests are strict JSON: duplicate/unknown fields are refused. Reservations
check the exact current head, known principal and active manager. Publication
also requires the shared verifier to accept a current native manager's
signature; only `revoke` and `interrupt_running` are allowed. Covered hosts are
derived inside the transaction. These endpoints accept no host ACKs. After a
membership change a caller must refresh and revalidate; it cannot replay an old
confirmation under a new head. An unchanged retry at the same head is idempotent.

`RemoteRecoveryHTTP` consumes these endpoints using its existing account-token,
HTTPS, redirect refusal and bounded-response path. Shared readers validate own
heads and exact sync correlation, and an anchored local log verifies a manager
record before publication. The adapter accepts only a matching record ID and a
Boolean receipt. It does not sign a record or treat a receipt as host application.

## Native stop delivery

The Mac integration screen now has gated Revoke and later Interrupt workflows.
Revoke's interruption checkbox starts off. A review shows the integration,
principal, Station, action, interruption choice and exact record ID before a
separate fresh owner authentication. The ordinary membership key provider still
refuses control signatures; the authorized stop path uses the same protected
identity with a one-use `RemoteConfirmedSigner` for the SDK's exact request.
Managers cannot use this path to sign service cover, hold or release.

`RemoteControlPublication` stores the draft before confirmation and the exact
signature before either delivery leg. Its protected checkpoint is bound to the
account, genesis and Station and retains the Portal issuer/owner and explicit
interruption choice. A changed membership head invalidates an unsigned review.
A retry revalidates a signed record against the current independently anchored
membership; a removed manager needs a new review/signature. Its already confirmed
Portal revoke intent remains available. Checkpoints also verify retained
signatures with the public key pinned at preparation.

Station storage and Portal mirroring settle independently. A failed or lost
reply, app restart, or write that committed before throwing never creates a new
record or signature. An uncertain protected write stops the instance until a
reload. The account coordinator schedules retries at startup/resumption and
every 30 seconds, independent of the Settings window; account, Station and
coordinator generation changes retire its work. It uses the same cached native
integration authorization as the approval screen, without opening a sign-in
prompt in the background. These receipts never imply host application.

The production constructor supplies no delegated signing authorization, so
these controls and retries remain off. This is separate from the
[device check](station-verifier-inventory.md) for device-list changes.

### Control activity and signer alerts

The Control Activity window, opened from a control reminder, lists this Mac's
retained service stops for its Station, including unsigned reviews and
already-stored records. Each row identifies its exact record ID, principal and
signer. The protected journal survives restart; a storage receipt never removes
the record from this view. The shared verifier identifies a signed stop whose
manager lost authority and displays a fresh-manager-review warning. No report,
retry or alert signs a replacement or reuses an owner confirmation.

The account-authenticated `POST /api/remote/v1/logs/:genesis/control/status`
accepts exactly `record_ids` and `expected` (the independently verified device
list head). IDs are 1-64 distinct canonical UUID v4 strings. A mismatched head is
refused, cross-account access returns no record information, and both delegated
gates and the recovery-generation fence apply. The response contains exactly
`head` and the ordered `records` array of `{record_id, state}`. Native rejects
missing, extra, reordered, duplicated or unknown fields/IDs/states, changed
heads and responses over 256 KiB.

`unknown` means no matching native revoke/interruption is stored in that feed.
`awaiting_application` comes from the shared ledger's outstanding-record set;
`effects_reported` means it reports no outstanding effect for that stored native
stop on its covered hosts. A cursor, refused or pending effect never substitutes
for application evidence. An original or re-signed copy counts according to the
shared ledger. This is the selected Station's report, not independent evidence
that a process stopped or that another Station received the stop. It grants no
authority. Portal mirroring remains independent.

Native queries signed local records in batches of 64, using the same anchored
head for every batch, and rechecks the head and account/Station generation after
the last response. Responses are not cached across window refreshes or restart;
errors retain local records without displaying old application claims. Closing
the window or changing account/Station retires the read and clears the view.
Normal constructors keep server polling gated off. Account-wide discovery across
Stations and multi-Station aggregation remain open.

The native coordinator can run this discovery without an
Activity window. An authenticated account starts one bounded page
and status refresh, then the existing account lifecycle timer retries every
30 seconds. The same account writer serializes imports with foreground changes;
busy or uncertain storage postpones the scan. The cursor advances only after a
successful correlated page and current status refresh. Completed scans restart
at zero so later manager removals are detected. A source error retains the
cursor and journal; it never emits an empty/resolved alert set. Account, Station,
sleep, generation, membership and manager checks retire stale
replies. The background path never signs, confirms, or requests login.

Verified retained stops can trigger an in-app reminder for a fresh manager
review, and another reminder after a day while unresolved. The protected reminder
book is scoped to account/genesis/device and separately keyed by Station. It
commits only record IDs and notification times before presentation, with no task,
principal, tool, signer or response content. A failed or uncertain write produces
no notification until protected reload. Disabling in-app notifications does not
consume a reminder. A signed valid replacement suppresses the original's request
for another signature; an unsigned or removed-manager replacement does not.
Selected-Station application evidence cannot suppress another destination's
review obligation. The banner opens Control Activity for a new verified review;
it carries no approval or signing action. Context changes clear the banner.

This is bounded discovery and local notification for the selected Station, not
complete multi-Station/account-wide discovery or a new APNs payload.

### Retrying retained stops

The account lifecycle retry also visits protected control journals belonging to
previously selected Stations. Each tick selects one pending journal in rotating
origin order and retries at most eight signed records, rotating past the previous
batch even when its records remain unavailable. An offline journal cannot
prevent another journal's next turn. Unsigned reviews remain saved for explicit
owner confirmation and never enter this delivery path.

Delivery uses the original bytes and only the destinations retained by the
confirmed review. Changing selection cannot redirect a service stop to another
Station. An exact-origin transport uses the
existing silent account authorization; its origin must match before reading
membership or sending a record. Each destination refreshes the independently
anchored membership and verifies the retained signature against current manager
authority. A removed manager leaves a review obligation, never permission to
sign again in the background. Missing credentials, a failed request, a retired
account context or uncertain protected storage cannot settle a delivery.

The Portal mirror remains an independent leg, including while the original
Station is unavailable. Saved final Portal refusals and individual Station
receipts remain durable across retries. A receipt is storage evidence only;
host application remains separately reported. Integration windows accept a
delivery update only for their own integration and Station origin.

### Monitoring retained Stations

Background monitoring also rotates through the origins retained in the account's
protected control journals. It discovers no new URL from presence, a
notification or a server's claim. The union is bounded to 64 origins; exhausting
the bound requires review and never silently discards a retained destination.

One origin gets one bounded feed page and status refresh per lifecycle tick.
Each origin keeps its own cursor and protected journal. Even identical feed IDs
on two origins cannot share a cursor. An unavailable primary does not prevent
the next origin's turn. Completed scans restart from zero, while failed scans
retain their prior cursor and journal and produce no empty/resolved notice.
Missing directory entries or unavailable credentials cannot erase saved stops.

Each source refreshes the independently anchored log through its own transport,
checks current manager authority and rechecks that the destination remains
authorized after awaits and before importing records or displaying status.
Per-origin existing login sessions refresh silently, with one in-process refresh
owner for each origin. Portal/another Station's token is never substituted.
The selected Station's WebSocket or registration need not be live to read a
retained Station over its separately authorized HTTP transport.
Background monitoring opens no browser, signs nothing and asks for no owner
confirmation. Sign-out clears the cached Station authorizations too.

A reminder identifies its source Station. Clicking it opens that origin's
Activity instead of the currently selected origin's journal. A zero-count scan
for another origin cannot dismiss the current banner. Reviewing a secondary
Station is read-only until the owner selects that Station; monitoring never
changes the selected relay or routes a signature through another origin.

### Fresh manager review of retained stops

Control Activity can discover other managers' removed-signer stops in the selected
Station's own feed. Each Refresh reads one page through the existing shared
`control_sync` builder, reader and correlation check: at most 64 records, within
the transport's 256 KiB response bound. The independently verified membership
head must match the Station's heads response and remain unchanged after the page.
Continuation requires the same feed and membership head; otherwise discovery
restarts at zero. A refresh after a completed scan also starts at zero, so a later
manager demotion is checked against older records. This is bounded discovery for
one selected Station, not a global notification service.

Only native stops which the shared verifier identifies as `removed_manager` are
eligible. The original signature is independently checked against the historical
member key before retaining the evidence in the protected journal. A forged or
unsupported record is skipped without hiding a later valid stop. An ID/body
conflict, capacity limit or persistence failure stops the page. Importing a stop
neither signs it nor creates Portal revocation authority. No host ACK reason can
request a signature or substitute for this evidence.

The owner selects a stop and reviews a saved copy naming the original and new
record IDs, current manager, selected Station and exact interruption choice.
The draft is durable before confirmation. Its fresh UUID v4 and reserved Station
timestamp preserve the original principal, key, action, reason and integration.
The shared verifier checks current authority and the exact membership head
before and after fresh owner authentication. Denial, a retired account/Station
context or a changed head produces no signature. An unsigned copy can be
cancelled without removing the original stop.

The original signature and its independently approved Portal mirror remain
retained. The fresh copy has no Portal mirror. Once the replacement is signed,
the original's futile Station retry is suppressed without fabricating a storage
receipt or settling its Portal leg. Restart and lost-reply recovery reuse the
exact saved draft or signature. Retrying an already signed copy never requests
another approval or key signature. The selected Station's shared ledger accounts
for the original and replacement effects; storing the copy still does not prove
host application or delivery to other Stations. Normal constructors leave this
signing and discovery flow gated off pending the real joint checks.

Portal [#38](https://github.com/Agora-Build/Portal/issues/38) is resolved by
[#39](https://github.com/Agora-Build/Portal/pull/39), `893bf30`, deployed to dev.
A later interrupting native mirror raises an earlier noninterrupting revoke
monotonically. The native transport still refuses a successful receipt that
does not match its exact Station, integration, owner role or interruption choice.

For an interrupting mirror only, authenticated `409 too_late` and
`409 station_removed` are final settlements. The native transport requires the
bounded, strict Portal error object from the same owner/issuer-bound revoke
request. Other status codes, malformed errors and unknown conflicts remain
pending. The protected journal retains the final reason separately from a
confirmed mirror, including across restart and uncertain checkpoint writes.
Neither final reason changes the signed native stop, confirms Station storage
or proves host application. An unfinished Station leg still retries the exact
record/signature; a settled Portal leg never retries. The UI displays the final
reason without claiming the interruption reached the hosts. Real joint
convergence/24-hour-boundary checks remain required before activation.

## Unknown Outcomes

The Mac reads and resolves no unknown outcomes. A task that needs a decision is
a paused task: its agent's page, its host's page and its project's Activity
offer Try Again or Resume, Mark Done and Cancel (`work_resume`, `work_done`,
`work_cancel`), from the entries hosts give in `activity_list` and
`activity_changed`.

The shared SDK's alert scan and resolution remain for the iPhone's Unknown
outcomes page. A scan uses at most 64 rows per page and 256 rows total, ordered
by the host's sequence. Only a complete scan replaces the prior list. The SDK
validates a resolution's entire request, digest and correlated response, and
ties the review to its connection and authority generation. A lost response is
recovered by queries, never an automatic resolution replay.

## Reporting recovery

Before any HTTP delivery, Station durably commits an in-flight marker for the
report-client binding shared by all accounts and replicas. It then locks that
marker through the request and settlement. A 403 persists a Station-wide stop.
If the stop commit fails or the process dies during delivery, the earlier
marker remains and **all further reports stay blocked**, including after restart.
An uncertain response might have been a 403, so an elapsed timeout alone never
authorizes a resend.

After investigating/fixing the report-client configuration, an operator may
resume with both `STATION_DELEGATED_REPORT_RESUME_CLIENT` equal to the configured
client and a fresh UUID `STATION_DELEGATED_REPORT_RESUME_ID`. Each resume ID is
consumed durably once across replicas; leaving it configured or replaying it
after another 403 cannot resume again. Remove it after use. A same-client resume
retains pending report IDs/bodies; a replacement client uses the shared ledger's
explicit drop policy. This is operator recovery, not a native owner action.

The ordinary retry path persists its backoff and clears the marker only after
settlement commits. No redirect is followed. Refused report IDs are retained
for operator diagnostics rather than retried under a new ID.

## Retrying relay host route admission

When a host answers its relay challenge on an owner-present connection and
Station storage is temporarily unavailable, the native channel can continue
pairing and reconciling. Station waits 65 seconds before sending a fresh
challenge on that socket. Atem's agreed window allows 35 seconds for the
previous verdict and another 30 seconds before the next proof. The replacement
has its own nonce and the ordinary proof deadline. Station checks that the host
connection is still current and verifies the new proof before delivering heads.
Replies for older challenges cannot consume the replacement. A suspended host
receives its suspension response, and an ownerless connection must prove its
route within the original deadline.

The host accepts the second challenge after native authentication.
[Atem and Station agreement](https://github.com/Agora-Build/Atem/issues/120#issuecomment-7273981239)

## Station links

A paired host reaches the Station only through the relay. Its local `:8080` or
paired LAN link to Astation carries pairing and ordinary local traffic, never
Station traffic: Astation forwards no host route proofs, control calls, custody
puts or Station channels over it.

## Gates and remaining work

Every Station build includes the delegated store. It runs only with the exact
`STATION_DELEGATED_HOST_WORK=true` runtime setting, a normalized
`PUBLIC_BASE_URL` and externally maintained
`STATION_DELEGATED_RECOVERY_GENERATION`.

Still open:

- Complete restore/reset tooling: a restored database must never reuse a
  `feed_id`. A reset must reissue a complete latest-state snapshot, including
  native records needing a manager. The present storage UUID is restart-stable;
  it is not a completed database-restore procedure. The deployment-generation
  fence and operator status/fence commands now keep uncertain history closed;
  snapshot reconstruction, recovery-wide manager re-sign orchestration and
  reopening remain unfinished.
  Retention/compaction must
  preserve required stops, high-water and at least 30 days of records. The
  implementation requirements and recovery sequence are recorded in
  [delegated-station-restore.md](delegated-station-restore.md).
- The real Station/native/Atem/Portal joint checks listed in #79, before the Mac's
  delegated controls are turned on. Passing fake-host/isolated tests is not
  activation evidence.

### Android delegated conformance

The Android instrumentation job now exercises the pinned JNI SDK's Station
readers/builders and ACK ledger. It runs the published 27 call goldens,
124 invalid calls, both complete-message boundary cases and 12 correlation
groups, plus all six ACK scenarios covering deadlines, crash/restart, replica
serialization, per-effect accounting, Portal refusals, informational reasons
and manager re-signing. The SDK installer compares the packaged vector bytes
against Station's committed copies and installs an immutable test-assets cache;
those assets are not included in the app's production APK.

The runner rejects unknown fixture steps, preserves raw malformed wire strings
and checks exact refusal codes and byte goldens. It reloads only committed ACK
state, checks transition immutability and compares competing replica transitions
before adopting one. Portal-side database assertions remain external; this
runner does not model or claim their success. Full membership-action,
host-envelope and push verification, complete inventory and the real joint
checks remain separate requirements before a signing gate may open.

## Pairing Test Scope

The owner and Atem confirmed that the product has no in-place re-verification
of an already verified, route-proved host. `atem pair verify` returns
`Already verified`; replacing the key uses `atem unpair`, then `atem pair`,
which removes the old pin/link before the owner-present unproved ceremony.
The clarification is recorded in
[Atem #120](https://github.com/Agora-Build/Atem/issues/120#issuecomment-6899199958).

Astation #80 is resolved as unreachable through the supported product flow.
The defensive relay fix (#81) and host fix (Atem #167) remain, with regression
coverage. No live re-verification was run or is required for Part I's joint
checks. This removes only that unsupported scenario from #79's earlier test
list; the other real joint checks and activation gates still apply. A future
lighter host-key rotation path must be reviewed and tested separately.

## Validation

Tests exercise strict shared fixtures through actual Rust and Swift bindings,
real sockets without a Mac, isolated Postgres and Redis, two replicas/restart,
generation changes behind a queued response, ACK commit failure, service-key
binding, lifecycle concurrency and expiry, historical coverage, HTTP retries,
failed stop/marker commits and explicit one-shot resumption. Outcome tests of the
shared SDK cover all four pages, failure/timeout recovery, stale confirmation and
late scan/query races, and explicit receipt confirmation.
