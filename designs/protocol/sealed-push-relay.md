# Durable sealed approval delivery

The r9 signing, identity, encryption and scheduling rules are pinned by Atem
PR #80 at `c685abab92535b167f5f2658c814f0f72541d9a1`, section R9.9.
The relay consumes `atem-client::push`; it does not implement another verifier
or accept the removed plaintext push messages.

## Ingress and persistence

Capture the current host socket's room, host ID and connection generation
before dispatch. They constrain routing; the signed hint or seen and the
stored membership chain establish identity. A claimed host ID, account login
or room alone cannot authorize a notification.

Serialize ingress with membership changes using the existing recovery-root
transaction lock. Verify the host's signature against the current signed
membership, including host trust generation, and require the carrier's host
and room to match the signed host record. Persist accepted events, refused
dispositions and resolution tombstones before returning `push_ack`. Storage
failure produces no acknowledgment. A message already accepted for durable
processing does not depend on its originating socket remaining connected.

All matching uses the full r9 approval identity, with recipient/state for
hints and device for seen. Replay uses the original receipt time; reconnect,
restart and replica failover never reset signed creation/expiry or the skew
check. Identical retries return the saved disposition. Changed signed bytes
for the same identity are refused, retaining the original event. A resolution
dominates delayed opens. Pending seen records remain bounded and survive
restart, and a seen never changes an approval or a lease.

An `unlock_requested`, `key_needed` or `cred_requested` hint names an episode:
the account, genesis, host, trust generation and the request's ID, with the
recipient on an open one. A resolved hint ends its episode, and a resend of an
open one after it is `ignored_after_resolved`. An unlock's and a key need's
hints share one `expires_at`; each `cred_requested` hint has its own window,
because the request lasts 24 hours and a hint 15 minutes.

## Delivery boundary

Provider payloads carry the original signed envelope and generic notification
text. An open hint can go only to its signed recipient. The APNs collapse ID
and FCM notification tag use the approval ID for approvals, the request's ID for
unlocks and credential requests, and the `hint_id` for tasks and messages. What
is asked stays encrypted. Both adapters enforce the complete provider payload budget and the delivery guard.
On a tap, Astation reads current state from the authenticated host channel.

Stage claims and outcomes must be durable and generation-fenced. Recheck the
current host, recipient control role, encryption key, unresolved/unseen state,
token generation and the 15-second delivery guard immediately before each
provider attempt. External provider delivery is at least once: an ambiguous
send may be retried with the same stage/collapse identity, never a new deadline.

The existing `relayPushRegister` proves a separate relay-identity key, not
the r9 membership authentication key. Its token records must not be promoted
to r9 destinations by matching a device ID. A supported membership-key proof
for token registration is required before enabling provider dispatch. This
is a technical integration gap, tracked with Atem on #81; it does not prevent
building durable signed ingestion, sealed payload adapters or isolated tests.

PostgreSQL retains up to 256 pending seens across an owning account's device
lists. The oldest arrival is evicted from its signed event history in the same
transaction as the new arrival. A retry preserves its original position while
the seen is pending. A matching open or resolution frees the slot. During
migration, Station orders existing seens by their recorded receipt time and
breaks ties by root hash and event position. Subsequent arrivals use database
order across replicas.

## Validation

Use real host/member keys and an isolated local Postgres schema. Exercise
host disconnection immediately after delivery, duplicate ingress on two
replicas, storage rollback before ACK, restart, resolution-before-open,
forged/wrong-generation hints and seen, recipient removal, token rotation,
and immutable scheduling boundaries. Controlled provider tests inspect actual
requests and verify that tool/summary never appear outside ciphertext.
Real APNs/FCM credentials, notification extensions, live owner authentication
and production account enrollment remain distinct validation requirements.
