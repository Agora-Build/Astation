# Account Encryption on the Mac

This is the Mac's part of K rotation v2. The shared protocol, statements and
host operations are in Atem's `designs/e2e-encryption.md` ("K rotation v2
(#234)"); the Station's account states are in
[the remote API](../docs/remote-api.md) ("Account states") and
[device enrollment](protocol/mobile-device-enrollment.md) ("Account states the
Station keeps"). There is no v1 path: `encryptionMode`, `keyRequest`,
`keyGrant` and `encryptionMigrationComplete` are gone.

## R9 Pairing Integration

The account's signed membership chain will authorize independent clients;
relay presence or a relay account label cannot enroll a manager or host. The
current implementation stages and remaining gates are recorded in
[the remote API design](protocol/remote-agent-api.md#pairing-integration-progress-2026-10-21).

An incoming verification commit is checked from its original JSON by the shared
client before platform numeric decoding. Its host generation and authenticated
account/device/connection are immutable for that attempt. A reconnect or account
change invalidates deferred work and owner confirmation. The subsequent signed
`add_host` must carry that exact host id/generation and the channel key from the
verified reveal. It is not usable until the verified relay CAS result and local
membership checkpoint commit. Relay acknowledgment alone cannot authorize a
membership entry: the shared verifier still checks the complete chain.

The native publisher checkpoints the body before signing, the signature before
sending, and the committed head with the cleared pending body before exposing
success. Interrupted publication resends the same durable bytes. A failed store
halts publication pending reconciliation; an unresolved conflict durably blocks
another signature. Production protected storage must serialize one publisher
per manager and resume its checkpoint rather than discard it after a crash.
The app now connects the v2 ceremony to protected Keychain storage, an exact
fresh-confirmation Enclave signer, account genesis, Recovery Kit export/import,
K backup/restore and relay CAS. Key rotation/import backs up current and retained
keys before installation.
See [Recovery Kit v2](recovery-kit-v2.md) for lifecycle/security details and
remaining gates. Durable native wait-state bindings, a live provisioned ceremony,
independent routers/push and platform conformance still gate r9 admission.
This grants no new independent access.

## Owner Approval

Device verification and storage-key unlock accept a fresh macOS device-owner
authentication: Touch ID or the current Mac account's login password. The
embedded biometric view keeps its biometric-only context. An explicit **Use Mac
Password...** button invalidates that attempt and creates a separate, nonembedded
`LAContext` using `.deviceOwnerAuthentication`, allowing macOS to present password
entry when the lid is closed, biometrics are unavailable or the user selects the
system password option. Astation never collects, stores or relays the password.

Verification enables either method only after **Pair with Touch ID**. Switching methods
invalidates the previous attempt before presenting the next; late or queued
callbacks cannot approve a successor. Denial, revocation, window close, peer
cancellation and expiry invalidate all active contexts and complete at most once.
Password cancellation/failure grants nothing and leaves the explicit retry/deny
controls available. Existing device pins, signed requests, route generations,
recovery requirements and durable cryptographic checks remain required.

## Keys and States

The current kid is `kids[0]` of the newest `k_backup`. A native P-256 manager
whose custody standing is `custodian` signs `atem-account-state-v2`
(`enabling` or `on`) and `atem-grant-v2` statements; signing is routine, with
no Touch ID. `AtemKeyController` keeps a per-account book: this Mac's own
states, the checked states of other managers, the kids known to be `on` and the
kids they retire, the last committed kid, and the states the Station keeps.

- Retired kids and a known `on` come only from an `on` this Mac signed or from
  another current manager's `on` read from the Station and checked against the
  committed list. A host's `key_info` claim only updates the host count shown in
  Settings; it is never kept.
- Every state this Mac signs goes to the Station
  (`PUT .../account-states/{signer}`) before any host gets it. On start and
  after each list change the Mac reads the Station's copies and sends its own
  only when the Station lacks it. `account_state_superseded` makes it read the
  state that won; `migration_incomplete` and `migration_not_started` mean the
  `on` waits and is tried again; `account_state_changed` means the list is read
  again.
- `on` goes to a host only after that host's migration report verifies, no row is
  left under an older key and the Station stored the `on`, or at once when the
  backup lists one kid.
- What no host sealed again, the app seals itself before it signs the `on` or
  sends it to the Station: every memory, skill and vault row, under the new key,
  opened with the current key and the older ones no `on` has retired. A retired
  key opens nothing, also when the backup still lists it, because a removed
  device may have forged rows under it.
- A row has only its repo's hash. The app names it from the repos of every group
  and those its connected hosts have. A row that doesn't open, or whose repo is
  none of these, holds the `on` back. Settings and the phones show how many there are, and
  **Delete Unreadable Items…** (Mac) or **Delete unreadable items** (phones)
  deletes them after one in-app confirmation; when more are found by then,
  nothing is deleted and the new number shows. Of a deleted row in such a repo
  only the repo's hash is left: once nothing else is, it gets the hash of a name
  no repo has, under the new key.

## Hosts

The custody poll reads `GET .../key-hints/{device}`. On a `key_needed` hint, and
when a host's r9 channel becomes ready, the Mac sends `key_get`; the host
answers `key_info`, the Mac sends `key_put` with the grants and state the host
lacks, and the host answers `key_put_result`. This runs in the background with
no notification. A busy host is asked again on the next poll.

Pairing: after `add_host` commits, `deviceVerified` carries v2 grants for the
listed kids, built on the committed list, and an `account_state` only when it
is `on` and the backup lists one kid. The certificate stays
`atem-device-verified-v1`. Before the first backup there are no grants.

## Rotation

A rotation is due after a `remove`, a `remove_host` or a demotion that follows
the newest `k_backup`. It runs silently and needs every listed key on this Mac;
without one it waits for them. A commit or a poll starts it at once, and an
attempt that didn't rotate waits 60 seconds before the next. The new list is
`[K′]` plus the listed kids up to the newest kid with a known `on`, at most
eight. It commits through the backup flow; if another manager's `k_backup` lands
first this Mac stops. After the commit it signs `enabling`, stores it at the
Station, then sends `key_get` to every ready host. Settings > Devices and
Security > Encryption > **Change Key…** uses the same path and asks the owner to
approve the backup.

Work a crash or a failed write left is finished first, due or not: a key whose
`k_backup` committed but which isn't installed, or a rotation by rule not yet
committed. The committed kid stays in a marker, written with the journal's
removal, until the key book records it. When another manager's newer `k_backup`
lands before such a key is installed, a key that list still names is kept with
this Mac's other listed keys (unannounced, since it isn't current) and any other
is dropped. A rotation whose backup writer failed drops its key and checkpoint,
so the next try starts over. The background never prompts: a key the
owner started (Settings, an import, the first key) waits for the owner unless a
rule asks for a rotation, which then finishes it silently. Only owner-started
steps (setup, pairing, Manager Access) make the first key.

The first key comes with the account's first backup: the list is `[k1]` and
the Mac signs `on` at once. Settings shows the key status: no key yet, On,
rotating with the count of hosts on the new key, rotation due, waiting for
every account key, or a failed rotation that is tried again. A host counts as
on while its latest `key_info` says `on` for the current kid at its trust
generation.

Manager handoffs carry the account keys and custody copies, not a state: the
target reads states from the Station. The relay's encryption replica moves only
with stored states; the Mac reads it (`relayEncryptionGet`) and refreshes on
`relayEncryptionChanged`.

Identity format 4 drops v1's account states, migration journal and
verification epochs. Their fields are ignored on read; nothing is migrated.

## Validation

`AtemKeyControllerTests` cover hint answering, per-host `on` after a verified
report, resends, nothing signed before the backup commits, the first key, the
Station before any host, rotation due and pruning, pairing grants, host claims
that never retire a kid, superseded and lost states, the host count, waiting
for keys, pacing and the per-head list cache. `AstationRecoveryCoordinatorTests`
cover silent and Settings rotation, missing keys, two Macs racing, a committed
key that didn't install, one a later rotation keeps or drops, a failed writer
starting over, the announcement marker across a relaunch and no background
prompt. native-remote's `RemoteKeyStationTests` cover the Station's
account-state calls.
