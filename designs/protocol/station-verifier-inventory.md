# Station verifiers

Before Astation signs a device-list change that an older app, host or Station
could misread, it checks that every one of them can read it
([Projects, section 5.2](../projects/README.md#52-astation-checks-your-devices-by-itself-agreed)).
A host answers in each welcome and another member device in a signed report. A
Station answers for its own replicas and carries the signed reports. A bearer
allows carriage only: it proves no membership, process, freshness or
compatibility, and no report here signs or authorizes anything.

All of it needs `STATION_DELEGATED_HOST_WORK=true` and an initialized recovery
generation.

## Replica roster and reports

A Station configures all its replica slots explicitly. Redis presence, a
healthy response and a live-socket count can't show which unavailable replica
still needs checking, so the roster is independent of them and never shrinks
when a lease expires. For two replicas:

```text
RELAY_REPLICAS_EXPECTED=2
STATION_VERIFIER_CONFIGURATION={"generation":1,"replica":"station-1","replicas":["station-1","station-2"]}
```

Each process has its own `replica` value. Every process uses the same sorted
complete `replicas` array and positive roster generation. The number of slots
must match `RELAY_REPLICAS_EXPECTED`. IDs contain 1-128 ASCII letters, digits,
periods, underscores, colons or hyphens; at most 64 slots are allowed. JSON is
strict, including duplicate-key and unknown-field rejection. The operator must
list every process that serves the origin: nothing discovers one left out.

Each process records the shared core's own `VerifierInventory::ours()`, a new
random session, an increasing slot connection generation and its recovery
generation in one transaction. The previous highest inventory survives process
replacement; lower versions, narrower actions or changed same-version rules
invalidate evidence rather than replacing that high-water mark.

Reports expire after 30 seconds and renew every 10 seconds. Renewal checks the
same roster, process, connection generation and recovery generation, plus both
the database lease and a process-local monotonic deadline. An expired session
can't be revived, and clock rollback outside the allowed lease interval
produces no evidence. Reports restored from an earlier recovery generation do
not become live after a completed recovery reopens the fence.

A process checks its current roster and slot at recovery operations, signing,
reporting and socket write boundaries. Shared row locks remain held through
those operations, so replacing the slot waits for admitted work. A failed
renewal triggers the relay drain supervisor. Orderly shutdown withdraws the
report after draining; after a failed withdrawal the report runs out.

### Replacing a process

Drain and stop the old process for a slot before starting its replacement.
A concurrent process cannot acquire the same live slot. If withdrawal failed,
wait for the 30-second lease to expire. A start-before-stop blue/green
deployment with the same slot is refused.

Changing the slot set requires a higher roster generation on all processes.
Keep the inventory high-water rows of removed slots; there is no pruning or
reset command.

## Reading the replicas

`GET /api/remote/v1/logs/{genesis}/verifiers` uses the per-origin account access
token and returns `Cache-Control: no-store`. It reads account ownership, the
verified membership and all configured report slots in a single repeatable-read
transaction, protected by the recovery/replica fence. The account, genesis and
membership head are correlation context, never a substitute for the client's
anchored log.

```json
{
  "origin": "https://station-dev.agora.build",
  "roster_generation": 1,
  "account_id": "account",
  "genesis_hash": "<64 lowercase hex characters>",
  "head": {"seq": 4, "hash": "<64 lowercase hex characters>"},
  "replicas": [
    {
      "id": "station-1",
      "connection_generation": 2,
      "verifier": {"version": 3, "actions": ["<shared action set>"]},
      "authorization_ms_left": 29700
    },
    {"id": "station-2", "connection_generation": 1},
    {"id": "station-3"}
  ]
}
```

The rows show the three shapes: live, previously connected but unconfirmed, and
never connected. An unconfirmed slot has no `verifier` field. An unknown or
other-account root has the same metadata-free 404. Missing reporting
configuration, a stale process or a recovery fence returns 503.

Requests have a 10-second server deadline and SQL statements a five-second
bound. An app counts the shortest lease from the start of its request.

## Carrying member reports

These endpoints use the same account bearer and recovery-root ownership:

| Method | Suffix under `/api/remote/v1/logs/{genesis}` | Body |
| --- | --- | --- |
| POST | `/verifier-reports` | `{challenge, expected}` |
| GET | `/verifier-reports/{nonce}` | none |
| POST | `/verifier-reports/{nonce}` | `{report}` |
| DELETE | `/verifier-reports/{nonce}` | none |
| POST | `/verifier-requests` | `{signer, slot, expected}` |

`challenge` is the unchanged shared-library challenge object; `expected` is the
consumer's independently anchored device-list head. `{nonce}` is its canonical
32-byte base64url nonce. The mailbox reply is exactly
`{challenge, expected, reports:[<signed report objects>]}`. Inbox replies are
exactly `{challenges:[<challenge objects>]}` for the requested signer/slot/head.
Closing returns `{closed:true}`. Roots owned by another account return the same
metadata-free 404 as an unknown root. Every response is `no-store`.

Station uses the shared challenge reader and report verifier, checks the exact
configured origin, active signer, unexpired challenge and current expected head,
and rejects frozen membership. It verifies each report before retaining it. The
client verifies again against its own pinned membership.

The mailbox retains up to four distinct authenticated processes per challenge.
Each process's report body is immutable. Retrying the same signed body, including
a different valid signature over it, returns the retained report without
extending expiry. Distinct processes are returned together, so the app that
asked sees that a device answered from two copies. A changed body for the same
process is refused. Excess reports or pending challenges return 429.

All root updates use the transactional recovery store, account lock and
configured recovery/replica fences. A failed or uncertain write acknowledges
no new report. The operation has a ten-second deadline and five-second SQL
statement bound. Request bodies are limited to 16,640 bytes; shared challenges
to 4,096 bytes and reports to 16 KiB. At most 128 challenge slots exist per
account root, including expiry/closure tombstones retained for a further 30
seconds. At most sixteen unexpired challenges target one signer/slot. Creating
a nonce again cannot change its challenge, head or expiry or reopen it.

## Station-managed service keys

`POST /agora-build/v1/logs/{genesis}/verifiers/services` uses the native
`astation.remote` bearer for this exact Station. The body contains exactly
`member_ids` (1-64 sorted, distinct IDs) and `expected` (the independently
anchored device-list head). The request is limited to 16 KiB and the operation
to ten seconds. Responses are account-private and `no-store`.

The reply has the replica fields above plus `services`, in the exact requested
ID order. Each row is `{id}` when unconfirmed, or `{id, auth_key}` for a
Station-managed P-256 key. In one repeatable-read transaction, Station holds the
recovery/fleet fences and membership row, checks its exact
issuer/origin/owner/provisioning/genesis binding, opens only the existing sealed
key, checks its approved fingerprint, and compares any existing active service
member's key. A removed/native member, foreign or unmanaged ID supplies no
service evidence. Missing or corrupt keys never trigger generation, replacement,
signing or provisioning. A pending enrollment may report its already durable
provisioning key before the membership append.

## Reports from an integration's own key

An owner integration with only `agent.view` can hold its own R9 key instead of
one the Station manages. The owner enters the holder's OAuth public JWK in
Portal and adds the separate R9 public signing key (`alg` and `pub`) in
Integrations with **Review SDK Verifier Key…** on Mac or **Review SDK key** on a
phone, after comparing the SHA-256 fingerprint with the holder's copy. The
service then answers challenges addressed to it itself. Astation's device check
doesn't ask services.

It posts `{"slot":"sdk","expected":{"seq":...,"hash":"..."}}` to
`/agora-build/v1/logs/{genesis}/verifier-requests`. The bearer is its
five-minute Agora.Build integration access token with `agent.view` and this
Station as its sole audience. Station derives the service member from
`client_id`. The caller supplies the slot and its own pinned head.

Station compares the token owner and `r9_svc` fingerprint with its authenticated
Portal feed, the owner of the recovery root and the service in signed membership.
The last completed feed read must have started less than 60 seconds ago. A
built-in Station also checks the account and device-list binding. Another report
credential that has already observed a newer cursor prevents delivery until the
local feed catches up.

A successful response is `{"challenges":[...]}`. Station commits the time of the
first fetch before sending it. Retrying the fetch preserves the original
receipt and expiry. Pause, revocation, owner disablement or service-key
replacement invalidates the affected challenges. Resuming requires a fresh
nonce. Rotating the integration's OAuth client key preserves the R9 service
grant. Foreign roots, owners and fingerprints return the same 404. Responses
carry `Cache-Control: no-store`.

After a successful fetch, the integration posts `{"report":<signed SDK report>}`
to `/agora-build/v1/logs/{genesis}/verifier-reports/{nonce}`. Station checks the
token, original grant, signed membership and SDK proof again. A successful
commit returns `{"accepted":true}`. A valid retry from the same signed process
gets the same receipt within the original deadline, including when its log has
advanced or its signature bytes differ. Station retains the first report and
its original head. A native manager reading or retrying the challenge must still
have access to its original Portal grant.

If two SDK processes answered the same fetched challenge, Station retains both
signed reports for the manager. The second answer and subsequent retries return
HTTP 409 with `verifier_process_conflict`. The integration receives no other
process's report.
