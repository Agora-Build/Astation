# Atem Device Verification

This work implements Astation's side of E2E build steps 0-1 and 2a from
[Atem PR #38](https://github.com/Agora-Build/Atem/pull/38). The wire contract
and known-answer vectors were taken from `bd77a4b6` and checked unchanged
at `4e61b597`. Step 2a uses the storage-key/unlock contract and fixed
vectors in the merged PR #38 design at `aedbb9d`. Atem also implements
step 2b, keeping account keys in its key agent.

Publication verification on 2026-10-10 compares all 48 named fixtures against
Atem `main` at `b73add8a11eb1bac3946787646f5337ef87055be` (PR #41),
byte for byte. The migration-key proof also matches that client's Rust
known-answer test. Use this client version or newer for live tests, including
its running key agent; an old executable or agent cannot complete migration.

For the current pairing, project-picker and migration steps, use the
[credentials guide](credentials.md). Its Atem commands also work from another
machine; Touch ID or Mac-password approval remains on the home Astation Mac.

## Supported Pairing Lifecycle

`atem pair verify` retries an incomplete verification. A verified host with a
pinned device list gets `Already verified`. On an older verified pairing with
no device-list files, the same command offers to pin a list using the existing
device keys. Run `atem status` on the host first. If it asks you to unlock the
keys, run `atem cred unlock`. Review the session-disconnection notice, then
compare the new safety code and confirm on both the host and the paired Mac.
See [Atem's migration behavior](https://github.com/Agora-Build/Atem/pull/205).

To replace a host's key, the supported flow is `atem unpair`, then `atem pair`.
Unpairing removes the pinned device list and drops the old pairing's link before
the new ceremony. The configured Atem ID stays the same, and the next signed
`add_host` replaces that host's previous key in the new trust generation.

That ceremony uses an owner-present link without a proved route. It does not
exercise replacement of the key on an already route-proved connection. The
defensive completion/close/reconnect fixes in Astation #81 and Atem #167 remain,
but the unreachable re-verification case in Astation #80 is not a live-test
prerequisite for delegated Part I. A future in-place key-rotation feature needs
its own review and live verification before shipping. See
[Atem's lifecycle confirmation](https://github.com/Agora-Build/Atem/issues/120#issuecomment-6899199958).

## Protocol And Trust

The existing authenticated WebSocket carries `verifyCommit`, `verifyKeys`,
`verifyReveal`, `deviceVerified`, and `verifyAbort`. The relay forwards
opaque JSON on the existing device/connection envelope. It stores no new
verification data and decides no cryptographic trust.

Astations bind attempts to the authenticated Atem ID, the connection
generation, the data account, and a fresh 32-byte nonce. Attempts expire
after three minutes. The revealed keys must match the original commitment
before the Mac displays a safety code. Approval requires matching codes
and fresh device-owner authentication. One window displays the safety code and
the embedded system Touch ID control. After comparing both codes, click **Codes Match**, then use
Touch ID in that window. The code remains visible; Codes Match alone cannot
approve the device, and biometrics do not start before confirmation. There is
an explicit **Use Mac Password...** button after Codes Match. It opens macOS's
authentication dialog using a separate context. macOS asks for the Mac login
password when Touch ID is unavailable; if it offers Touch ID first, choose its
Use Password option. Astation never receives or stores that password. The first
verification also requires confirmation that the complete recovery kit was
saved. Denial, abort, expiry, and connection
replacement invalidate pending approvals.

See [the verification UI design](../designs/atem-verification-ui.md) for the
code-comparison gate and biometric lifecycle/security invariants.

Safety-code and recovery dialogs run without blocking the main queue.
A peer abort, disconnect, or timeout dismisses the active dialog and
invalidates any pending Touch ID or password request. A retry can start immediately;
callbacks from an earlier prompt cannot approve the new attempt.

The Atem client must use its authenticated Atem ID in `verifyCommit`,
rather than its instance UUID. It must receive an explicit safety-code
answer from an interactive terminal; redirected stdin or unavailable
input must not be interpreted as a code mismatch. SSO pairing and an
authenticated connection can remain available after E2E verification
fails. Check `atem status` for device trust.

Certificates include the ceremony transcript. The certificate is signed
at epoch E and the accompanying account state at E+1. Device pins and the
epoch counter are saved together only after every signature/grant succeeds.
Signatures use the 65-byte P-256 X9.63 public key and low-S 64-byte r||s.
Grants use CryptoKit's RFC 9180 X25519/SHA-256/ChaCha20-Poly1305 base mode,
the specified length-prefixed `atem-grant-info-v1` context, and empty AAD.

`encryptionMode` carries a signed state from this Mac's local approved
state. Relay reports supply migration statistics; they cannot authorize a
downgrade, overwrite a local mode/key ID, or delete local account keys.
Without locally approved state, this Mac displays Unavailable and disables
encryption changes. Owner-approved verification establishes and persists the
initial signed Off state when no account key exists, or pending Enabling for
a legacy key. Unavailable is a UI value, never a signed protocol mode.
`keyRequest` needs the authenticated device's exact pinned public key.
Legacy fingerprints and unsigned wrapped grants do not authorize access.

## Encryption Migration Completion

The lifecycle and security invariants are specified in
[designs/e2e-encryption.md](../designs/e2e-encryption.md). Astation captures
the authenticated device, connection generation and account, verifies the
device-signed `atem-migration-complete-v1` and its account-key proof, and
persists the accepted report before asynchronous dispatch. Completion uses
that durable journal, so Atem can disconnect immediately after delivery.
Direct socket handlers capture immutable authenticated route/account snapshots
under a short lock and journal on the calling thread, avoiding a synchronous
main-queue hop while main may be waiting for the socket event loop. Their
connection generation is the socket's unique client UUID. Relay handlers run
on main and additionally validate the authenticated relay connection generation.
Final state, epoch and signature commit together before publication;
duplicates reuse the committed result. Startup/reconnect resume accepted
work and retry key-access, signing and persistence failures.

The reporting pin and verification epoch must remain current at commit.
Revocation or re-verification invalidates pending authorization, including
when the same keys are reused; a fresh verified report can finish the still
pending migration. Relay modes and counters cannot authorize final state.
A local key with no approved signed state starts in `enabling`, and final
modes cannot be set through the generic owner-change method.

Updated Atem clients read migrated memory, skill history, vault summaries
and vault entry history back, check field formats and ciphertext
authentication, and sign the completion inside the unlocked key agent.
They use a five-second bounded socket flush before exiting. This is delivery
assurance; it does not require Astation to commit before the client exits.
Unsigned legacy completions fail closed. Update both the client and its
running key agent before live migration verification.

## Unlock Custody

A paired host's storage key reaches this Mac as a custody copy: the host
seals each new key to every custodian on the signed device list and the
Station keeps the copies. This Mac reads its own copy only when a host asks to
unlock. It fetches a 60-second challenge, signs the read routinely with its
account key (`astation-custody-read-v1`, no prompt), and checks the copy with
the shared core (checks 1 to 15). It keeps, per host, the highest copy it has
read (the floor), a release log and a clock that never goes back, in a
protected record per account, list and device. A copy below the floor is
answered from the floor's copy; a signed copy that doesn't open is reported
as the host's fault.

A request arrives in two ways. A host linked to this Mac sends `unlockRequest`
with an `unlock_id`. Any other host is found through the Station's signed
`unlock_requested` hints, which Astation polls every few seconds while it
runs (backing off to once a minute while the Station fails) and checks when a
push arrives. The request is then fetched with
`unlock_get` on that host's encrypted channel. Astation can fetch only from
hosts it has a channel to; a hint for another host waits until one opens.
A host advertises this with `host.unlock`, which also opens the local
Station proxy for it.

Each `unlock_id` gets its own window, and several can be open at once; they
are shown one at a time. The window shows the host, the request time, when
the key was made, the last release by this Mac and the boot ID. Touch ID or
**Use Mac Password...** is the owner's fresh confirmation for this exact
grant (`atem-unlock-grant-v2`, signed only with its `body_json`). A copy older
than 7 days also needs **Release Old Key** after the warning text. The grant
goes out only after the release is logged. **Deny** answers `owner_denied`.
**Deny and Revoke** answers `owner_denied` with `revoked`, then removes the
host from the account (`remove_host`) after its own confirmation; the removal
is the revocation, since other custodians release only to listed hosts. Once
it commits, the host's verification pin on this Mac goes too. A removal that
doesn't finish (declined, another account change in progress, the Station
unreachable) is shown with **Retry**, and a saved draft also with **Cancel
Removal**; it is offered again when Astation next starts custody. Automatic
refusals (no copy, a stale key ID, clock skew, a bad request) are answered
without a window and don't end the unlock. Checks that fail for a passing
reason (the Station, the list or the key store) run again until the request
expires, and are shown once they keep failing. Every answer on the link echoes the
request's `unlock_id`. If a later copy shows that this Mac released an older
key after a newer one was made, Astation warns to reset the host and rotate
its key.

When this Mac hands manager access to another device, the handoff also
carries this Mac's copy of each host and the key it opened (the bridge), so
the new manager can unlock a host that stays locked until then. Each copy is
read from the Station at that moment and checked for the new manager; one
that can't be read or doesn't pass is left out and logged, and is tried again
the next time the manager window opens. If this Mac's key store can't open a
copy, the whole handoff waits and is tried again. The new manager answers
from a bridged copy until the host seals it its own.

## Storage-Key Escrow And Unlock

The authenticated connection also carries `unlockRequest`, `unlockGrant`,
`unlockDenied`, `storageKeyRotate`, `storageKeyAck`, `storageKeyRejected`,
`storageKeyConfirm`, and `storageKeyAbandon`. The relay forwards these
opaque messages in order; it stores no keys or additional protocol state.

Storage keys live in the same protected Keychain record as the device pins.
Formats 1 and 2 load without changing key material and upgrade to version 3
on their next write. Version 3 also stores migration journals and device
verification epochs. Older builds refuse unsupported versions, retaining
the record instead of dropping escrow, replay history or migration state.
Each `(device_id, device_pub)` binding has at most one current and one pending
key, the exact acknowledged rotate statement and signed acknowledgement,
and a permanent set of acknowledged key IDs. A byte-identical retry returns
the stored acknowledgement, including after a restart. A different rotate
cannot replace an acknowledged pending key. A signed confirm, an unlock of
the pending key, or a rotate naming it as the old key promotes it. An unlock
of the current key retains pending. An exact signed abandon drops only the
pending key and preserves its replay history. Reverification with a new
device encryption key starts a separate binding without releasing old keys.

Unlock validates the signature against the pinned unlock-auth Ed25519 key,
the account and authenticated device ID, an empty ticket, a valid lowercase
key ID, the ephemeral X25519 key, and a five-minute arrival-time window before
opening a prompt. One window shows device name, boot ID, request time, last
unlock and Apple's embedded Touch ID control. Touch ID starts when the window
opens; there is no extra Approve click or separate authentication alert.
Alternatively, **Use Mac Password...** opens macOS's authentication dialog.
Approval requires fresh Touch ID or Mac-password authentication, without reuse
of a recent biometric unlock. Deny and
revoke removes the local E2E verification pin; the device must verify again
before receiving further grants. Relay-wide signed device revocation is a
later protocol step.

The same window explains unavailable Touch ID and keeps the password button
available. This supports a closed lid with an external display or a remote Mac
desktop session, subject to macOS's authentication rules. Switching methods
cancels the previous attempt; stale replies cannot approve. A cancelled or
unsuccessful password attempt grants nothing and can be retried explicitly.
See [the unlock UI design](../designs/atem-unlock-ui.md) for embedded
authentication, cancellation and lifecycle invariants.

Password-fallback lifecycle tests use injected authentication contexts and do
not enter a real password. They cover separate policies, retries, stale replies,
cancellation and comparison gating. See [the October 2026 validation record](https://github.com/Agora-Build/Astation/blob/9513fe3/docs/agent-chat.md#verification)
for combined-build results and local environment limits. With an external display and closed lid, or while
viewing the Mac remotely, use **Use Mac Password...** on a real request and
authenticate in Apple's dialog to complete hardware/session acceptance.

`unlockDenied` includes `revoked: true` after Deny and revoke has persisted,
and when Astation no longer has a verification pin for the authenticated
device in this account. Atem records this signal and verifies with fresh
keys at its next `atem pair`, as implemented in
[Atem PR #39](https://github.com/Agora-Build/Atem/pull/39). For a device with
a current verification pin, ordinary denial, malformed requests, invalid
signatures, and unavailable storage keys omit the flag. These errors do
not claim revocation, including through the
reason-text fallback used by older Atem builds. Missing flags decode as
false for compatibility.

Approvals expire after three minutes. Disconnects cancel the prompt;
replaced connections, changed accounts or pins, and stale callbacks cannot
release a key. Only one verification, recovery, or unlock prompt is shown
at a time. Rotation and settlement need the device signing-key signature
and no Touch ID. All replies use the request's captured connection generation.
Persistence succeeds before an acknowledgement or unlock grant is sent.

Unlock seals only the requested storage key with the specified
`atem-unlock-info-v1` request-hash context and signs `atem-unlock-grant-v1`.
Rotation opens `atem-storage-key-info-v1` and signs `atem-storage-ack-v1`.
Both use RFC 9180 X25519/SHA-256/ChaCha20-Poly1305, empty AAD, and low-S
P-256 signatures. No storage-key bytes appear in UI or logs.

## Keys And Recovery

The E2E signing key is separate from the relay authentication key. It uses
the Secure Enclave without a software fallback. A second Secure Enclave
key seals the X25519 private key. The distinct 32-byte recovery secret R
derives the Ed25519 recovery signer using `atem-recovery-sign-v1`; R is
never account key K. Epochs, pins, and identity material persist in a
dedicated Keychain item. Unreadable items are retained rather than reset.

The kit adds `Recovery key:`. Saving uses an owner-only temporary file,
flushes it, and replaces the destination atomically. Existing `AEK1` kits
still export K separately. Restoring an E2E identity, backup escrow, and
the 72-hour recovery signing-key rotation belong to later build steps;
the legacy ID-only restore refuses a kit containing R.

Identity storage uses the Data Protection Keychain with
`WhenUnlockedThisDeviceOnly`. It requires a provisioned app with authorized
Keychain entitlements. Unsigned/ad hoc processes cannot access this storage
(`errSecMissingEntitlement`, -34018); there is no weaker storage fallback.
The separate login Keychain does not enforce this accessibility class.

## Personal-Team Local Signing

An Xcode Personal Team can provision local verification without a paid
membership or access to an organization's account. In Xcode Settings >
Accounts, select your personal team and create an Apple Development
certificate. Its Team ID is distinct from the identifier in parentheses
in the certificate's name.

After building the C++ core, run:

```sh
bash scripts/verify-local-signing.sh PERSONAL_TEAM_ID
```

The command requests a profile only for the specified team and the isolated
bundle ID `build.agora.astation.local.<lowercase-team-id>`. It checks actual
Data Protection Keychain accessibility, packages `.build/Astation Local.app`,
and runs the Swift XCTest suite in a provisioned host. XCTest bundle names
are located through SwiftPM's current build output, supporting both native
SwiftPM and Xcode build systems. The host wraps a copy of Xcode's test
driver; installed Xcode binaries are retained. Tests receive a minimal
environment, and `ASTATION_REQUIRE_KEYCHAIN_TESTS=1` makes missing Keychain
entitlements fail instead of skipping these integration tests.

Personal Team profiles expire after seven days. Rerun the command to renew
the profile and re-sign the app. All build products,
profiles, certificate metadata, and logs stay under ignored `.build/`.
If renewal reports `No Accounts` or cannot load account credentials, sign back
into your personal Apple ID in Xcode Settings > Accounts, then retry the same
command. An account listed in Xcode does not guarantee that its saved sign-in
is usable for provisioning. Keep the same team and bundle identity; renewing
the profile does not require resetting app identities, pairings or Keychain
items, or switching to an organization account.
The command executes only the probe, bundled-resource check, and tests;
it does not start Astation's UI or a relay connection. The local app does
not register the production `astation` SSO callback URL scheme.

After rebuilding, quit an older development app before opening the exact
`.build/Astation Local.app` produced by the command. Copies such as
`Astation Cancellation Fix.app` have the same bundle ID and Keychain group;
opening another copy can bring the already-running old process forward.
An older copy refuses a newer identity format and reports it as unreadable.
Check the process's executable path or the startup `App bundle` and `Atem E2E`
log entries to confirm which build is actually running. An unreadable-identity
message alone does not prove a signing mismatch. Current builds distinguish
an unsupported newer format and tell you to update; all such failures retain
the existing identity and device pins.

Keep the same Personal Team and bundle identity when updating an existing
installation so it retains access to its protected Keychain items. Quit Astation
before running the signing command: the packager refuses to replace a running
bundle. From that worktree, launch the result with:

```sh
open ".build/Astation Local.app"
```

`package-dev-app.sh` also accepts `ASTATION_SIGNING_IDENTITY` and
`ASTATION_PROVISIONING_PROFILE` together, plus `ASTATION_DEV_BUNDLE_ID` and
`ASTATION_DEV_BUNDLE_DIR`. It checks profile expiry, authorized bundle/group,
and certificate fingerprints before applying the entitlements. Without
these options it preserves ad hoc development packaging.

For the two-host messaging test, provision a separate bundle ID and use its
matching profile with `bash scripts/package-dev-app.sh --sandboxed`. Set
`ASTATION_DEV_BUNDLE_DIR` to a separate output bundle. Its sandbox gives the
test manager its own Application Support directory, and its bundle ID selects
its own protected Keychain group. The sandbox entitlements cover connections
to Station, the loopback sign-in listener and the Recovery Kit save panel.
Launch that bundle with `--relay-only-test` so the regular manager can keep
serving local Atem clients on port 8080.

To exercise the Release configuration on the same Mac, run
`swift build -c release --product astation`, then package it with
`--sandboxed --release` and the separate test bundle ID and output directory.
For station-dev, launch the provisioned bundle with the dev endpoints and the
same relay-only flag:

```sh
open --env ASTATION_PORTAL_URL=https://dev.agora.build \
     --env ASTATION_RELAY_URL=https://station-dev.agora.build \
     "$ASTATION_DEV_BUNDLE_DIR" --args --relay-only-test
```

This resolves local verification storage. Production release packaging
still needs an authorized distribution profile, certificate, and
notarization before shipping this flow.

## Validation

Local publication and review checks on 2026-10-10 pass: 638 provisioned Swift tests
with six expected media/model skips and zero failures, including all
28 migration regressions and the protected Keychain/Secure Enclave tests;
the Swift release build; 446 relay tests (109 database/service tests deferred
to CI); three core suites; 59 Node tooling tests; and web codec, proxy and
screen-sharing checks. Shell syntax and patch whitespace checks pass.
The existing Local.app passes signature and bundled-resource checks.
It remains running; the refreshed test host runs the latest source without
replacing that app bundle. Quit the app and rerun the signing helper before
testing the updated packaged build.

The Swift known-answer suite checks every public key, encoding, commitment,
safety code, transcript, statement, sealed-output digest, signature, and
HPKE ciphertext listed in Atem's design, including every step 2a vector.
Randomized signatures are verified and the fixed Rust HPKE outputs are
opened to the specified account and storage keys.

```sh
swift test
swift build -c release
ctest --test-dir build --output-on-failure
cargo test --manifest-path relay-server/Cargo.toml
```

The real Secure Enclave test requires an unlocked Mac; it skips when the
hardware is absent or locked. Unprovisioned `swift test` runners explicitly
skip Data Protection Keychain tests; the local signing command requires
them. The real protected-identity test creates a synthetic identity,
verifies signatures, and reloads recovery material, device pins, account
state, and epochs from the protected Keychain. Its temporary item is removed
afterward. Controller tests cover approval denial,
unsaved recovery, replay, expiry, abort, replacement, account changes,
failed persistence/signing, and exact pinned-key grants. A real relay socket
test verifies forwarding all new frames, ordered abandon/rotate delivery,
and rejection of replies addressed to replaced sockets. Storage-key tests
cover restart/re-ack, explicit and implicit confirmation, retained pending
keys, abandonment, permanent replay history, fresh device bindings, strict
parsing, invalid signatures/time/tickets, and stale approvals. A provisioned
integration test escrows and reloads a real protected key, opens its unlock
grant, and checks replay rejection through the Secure Enclave identity.
Migration tests cover immediate local/relay disconnect, delayed work,
duplicates, restart, persistence/signing/key failures, reconnect, old-report
replay after identical-key re-verification, and revocation around commit.
They also cover direct completion while main waits for the handler, same-time
connection replacement, unavailable state for every relay mode, and durable
signed Off state after fresh owner-approved verification.
Swift and Rust share an independently calculated migration-proof vector.

Before release, complete a real `atem pair` against an isolated account,
confirm both codes, test Touch ID cancellation and success, relaunch the
Mac app to check pins/epochs, and confirm a changed key cannot obtain K.

For live step 2a verification, run `atem pair` and check `atem status`
reports the storage key held by Astation. Then run `atem cred lock` and
`atem cred unlock`, approve Touch ID on the Mac, and confirm storage-key
rotation. Test Deny and a disconnected unlock before approving a fresh
request. Relaunch Astation and repeat unlock to check persistence. Finally
enable account encryption in Astation and run `atem cred unlock` to complete
migration, then `atem sync` to verify that K stays in Atem's key agent.
`atem sync` connects only to the relay; `atem cred unlock` or `atem pair`
connects to Astation and finishes a pending migration, including when the
agent is already unlocked. Automated crypto/controller tests do not exercise
the user's physical Touch ID interaction or production relay pairing.

### Remaining Live Verification

Live approval, denial, revocation, rotation, re-pairing and migration to ON
have already passed with Genie. The user has authorized squash merge after
final review and passing checks. The following live OFF and OFF-then-ON checks
remain unrecorded; run them with the updated app and client:

1. Confirm Astation's relay/account status is connected and `atem status`
   on the other machine reports a verified device and an unlocked key agent.
2. In Astation, turn encryption off. Run `atem cred unlock` on the other
   machine. Astation should reach Off after verified migration, and existing
   memory, skills and vault data should remain readable.
3. Turn encryption on again, save the encryption recovery key, and run
   `atem cred unlock`. Astation should reach On; read existing data and sync
   a disposable record. The plaintext and obsolete-field counts should reach
   zero for the migrated records.
4. During a pending migration on an isolated test account, interrupt Atem,
   retry the command, and relaunch Astation. Work accepted before interruption
   must resume without requiring a persistent client; otherwise sender retry
   must safely finish it. Repeated commands must preserve the committed mode.

Use a disposable account for interruption/revocation tests. This feature
does not establish plaintext backup erasure, implement E2E identity restore,
or provide production distribution signing and notarization.
