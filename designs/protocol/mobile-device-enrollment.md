# Mobile trusted-device enrollment

Account login shipped in Astation PR #72 (`7d9975c`), followed by protected
identities and manager review in PR #74 (`0d9c3fd`). The iOS and Android dev
builds now connect their native setup screens to the selected Station.
An owner can create a device list, join an existing one by invitation or
recover it on a replacement device. Each uses the shared Atem SDK's R9
membership log. [Phone manager implementation](https://github.com/Agora-Build/Astation/pull/326)

## How a phone establishes trust

Sign in to Agora.Build with the selected Station as the token audience. The
account token admits the client to Station's APIs. The source of trust for
the signed device list depends on the choice in **Set up access**.

| Choice | How the phone gets its trusted list and role |
| --- | --- |
| Create a device list | Station verifies the phone's room key and returns the data account. With owner confirmation, the phone signs the first entry as the first manager. It verifies the stored list, uploads an encrypted account-key backup and opens the fetched backup with the new Recovery Kit. The owner saves the kit before setup finishes. Existing lists keep their own hosts and members. |
| Join an existing list | The owner scans the trusted manager's invitation and compares the codes. The manager confirms an add with initial roles `view` or `control, view`. The applicant verifies the signed list and sealed key handoff against the scanned root before saving them. A manager can later change `control` through **Devices and Security**, remove `manage` there, or offer manager access ([manager offers](../manager-offers.md)). |
| Restore from Recovery Kit | The kit identifies the original list and recovery key. The replacement checks the current head with a host from that list and, after owner confirmation, submits its recovery entry. It follows the SDK's manager decision or recovery wait and verifies its membership before enabling access. |

The first manager can then pair a host and use the ordinary encrypted member
channel to launch an agent in a workspace and open its chat. The phone can
serve as home manager while its app is open. [First phone to a running agent](../mobile-app.md#from-a-first-phone-to-a-running-agent)

## Joining an existing list by invitation

```mermaid
sequenceDiagram
    actor Owner
    participant Phone as Native phone adapter
    participant Manager as Trusted Astation manager
    participant Station
    participant Atem
    Manager->>Manager: Save short-lived invitation and native-only secret
    Manager->>Station: Create account-private mailbox (ID and expiry only)
    Owner->>Phone: Directly scan trusted manager QR (root, scope and secret)
    Phone->>Phone: Fresh owner confirmation; save applicant key proof
    Phone->>Station: Applicant public keys, signature and invitation MAC
    Station-->>Manager: Carry applicant request
    Manager->>Manager: Verify proof and durably bind first request
    Manager->>Manager: Save exact signed-log draft and review context
    Manager->>Owner: Show device, fingerprint and permissions
    Owner->>Manager: Confirm with manager device credential
    Manager->>Station: Append signed R9 add at expected head
    Station-->>Manager: Stored entry or conflict
    Manager->>Manager: Verify reply and commit local log
    Manager->>Station: Authenticated encrypted handoff bound to signed add
    Station-->>Phone: Carry sealed handoff
    Phone->>Station: Read signed log using existing account token
    Phone->>Phone: Verify pinned root, own keys, roles and handoff; save durably
    Phone->>Owner: Native owner confirmation for channel access
    Phone->>Station: Independent authenticated WSS channel
    Station->>Atem: Opaque atem-ch1 frames and signed membership suffix
    Atem-->>Phone: Encrypted welcome and actual session registry
```

The direct QR scan is the independent trust input. A Station response or account token must never
supply the phone's first trusted genesis by itself. The ceremony must
authenticate both the applicant keys to the manager and the existing account
root to the phone. Showing only a phone-generated request code covers neither
direction completely. A directly scanned trusted-manager QR can pin the root;
an unverified browser link or relay-selected root cannot substitute for it.

## Implemented primitives

### Protected device identities

Apple uses `RemoteAppleDeviceIdentity` in the existing `AstationRemote` package.
The signing key and wrapping key use Secure Enclave. An X25519 private key is
sealed using a wrapping-key agreement and AES-GCM; the saved record contains
opaque enclave handles and sealed key material. The existing device-only,
when-unlocked protected store commits it before its public identity is exposed.
There is no production software fallback when Secure Enclave is unavailable.

Android uses `MobileDeviceIdentity`. Its P-256 signing key and AES-GCM wrapping
key are non-exportable Android Keystore keys. Tink generates the X25519 key;
only an encrypted record reaches an atomic file under `noBackupFilesDir`.
Keystore lock restrictions apply where supported, and every operation also
checks the device lock state. An exclusive file lock serializes identity owners.
A missing record beside existing key aliases is an incomplete setup, not
permission to generate replacement keys.

Each identity is scoped to the exact issuer and account. Its device ID and keys
survive restart. Changing Stations does not generate a new identity; the same
trusted genesis and signed membership must first be established at the new
Station. Dev and production issuers remain separate. Private keys, bearer and
refresh tokens, shared secrets and checkpoints never cross into Flutter.

Both implementations refuse unreadable, changed or corrupt saved identities.
They retain the data and require a protected reload rather than continuing
with uncertain state. Android uses pinned Tink 1.24.0 for X25519 and RFC 9180
DHKEM(X25519, HKDF-SHA256) / HKDF-SHA256 / ChaCha20-Poly1305. The small HPKE
adapter isolates Tink's context API because `HybridDecrypt` does not support the
arbitrary associated data required by the SDK. The Apple and Android tests use
the same published CFRG/RFC 9180 vector with nonempty info and AAD.

Routine channel signatures use the existing five-minute owner-presence rule,
monotonic time, foreground checks and lifecycle invalidation. They accept only
the SDK's exact channel-signature request; the cached confirmation cannot sign
an enrollment or another membership mutation. The phone coordinators present
the native owner prompt and invalidate channel authorization on backgrounding.

### Manager approval

`RemoteNativeEnrollment` prepares an ordinary R9 `add` body through the SDK and
the existing `RemoteMembershipPublication`. It reuses
`RemoteConfirmedSigner` for fresh, one-use confirmation of the exact body.

The app-local review fingerprint binds the request ID, exact Station origin,
review expiry and complete canonical body, including the account, genesis,
head, applicant ID, both keys and permissions. This fingerprint is not a new
host signature domain or a substitute for the device ceremony. The review's
ten-minute maximum lifetime is local consent context; it does not make a
native member expire after its entry is accepted.

The review is saved before confirmation and the signature before transmission.
An existing device ID cannot be reused, including after removal. Changed
context, head movement, expiry, invalid keys, denied confirmation and uncertain
storage stop signing. A conflicting append requires a new review and fresh
confirmation. A lost reply retries the exact durably saved append; it must not
create a sibling entry. On a phone the owner's next decision sends a saved
entry first while it still fits the list's head, then builds on the new head.
The manager reports completion only after its verified local log contains the
exact accepted entry and matching active native member.

The phone has its own completion boundary: verify the independently pinned
root, exact recipient keys and granted roles, open the authenticated sealed
account-key handoff, and atomically save the protected membership/key state.
Only then can the phone advertise enrolled status or open a member channel.

### Native trust ceremony and sealed handoff

The application ceremony uses SDK canonical JSON, length-prefixed `encodeFields`
and `hashFields`. It does not add an Atem membership action or host wire version.
The same public synthetic fixture is verified by Apple CryptoKit and Android's
Keystore/Tink/SDK implementation.

The trusted manager creates and saves a five-minute invitation before showing
its QR. The format allows at most ten minutes and expires at `now >= expires`.
It pins version, exact issuer, login owner subject, Station origin, data account,
genesis, manager device, signed head `(seq, hash)`, sorted initial roles, created
time, deadline, random 32-byte mailbox ID and random 32-byte secret. The QR is
scanned directly from that manager's native screen. It is never a browser URL.
The secret stays native on both devices; it never enters Flutter, Station,
analytics, diagnostics, memory or a log. Neither login nor a relay-selected
genesis substitutes for this scan.

The native applicant request has exactly:

```text
{body: {version, invitation, device, name, auth, encryption, roles, nonce},
 signature, mac}
```

`invitation` is `hashFields("astation-device-invitation-v1", canonical QR)`.
`auth` is the applicant's 65-byte P-256 public key and `encryption` its 32-byte
X25519 public key, encoded as unpadded base64url. The nonce is 32 random bytes.
The signing proof is over
`encodeFields("astation-device-applicant-proof-v1", canonical body)`. A fresh
native owner prompt is required; cached channel consent cannot sign it. The
normalized raw 64-byte signature and complete canonical body are also covered
by HMAC-SHA256 under the invitation secret, over
`encodeFields("astation-device-request-auth-v1", canonical body, raw signature)`.
Only a verified request is presented to the manager. Its safety code is the
first 12 uppercase hex digits of
`hashFields("astation-device-request-v1", canonical request)`, grouped 4-4-4.
The manager and phone show the same code, device name and roles.

The manager saves the first verified request before review. A retry returns the
same request; different keys or a different request cannot take over the saved
invitation, including after restart. The existing `RemoteNativeEnrollment`
prepares and signs the exact R9 `add` only after fresh manager confirmation.
A moved head requires a new review; a lost append reply retries the same saved
signature. Cancellation stays closed across restart and any uncertain local
write fences further operations.

Only a verified, committed matching `add` permits the key handoff:

```text
{context: {version, invitation, request, seq, head, entry}, enc, ciphertext, mac}
```

`request` is the request hash used by the safety code. `seq/head` identify the
accepted signed head, and `entry` is the exact manager-signed native `add` hash.
The authenticated plaintext is `{keys: [{kid, k}, ...]}`, with 1-32 distinct
32-byte account data keys: the newest `k_backup`'s, in its order. A promoted
Android phone takes them from its manager handoff before its enrolled keys,
so its invitations follow rotations; a promoted iPhone still sends the keys it
enrolled with. It is sealed only to the request's exact X25519 key,
using the existing RFC 9180 suite DHKEM(X25519, HKDF-SHA256) / HKDF-SHA256 /
ChaCha20-Poly1305. HPKE info is
`encodeFields("astation-device-handoff-hpke-v1", invitation, request)`; AAD is the
canonical context. HMAC additionally covers
`encodeFields("astation-device-handoff-auth-v1", canonical context, enc text,
ciphertext text)` under the invitation secret. The manager saves the resulting
ciphertext before publishing and reuses it on retries.

Before decryption, the phone verifies the chain against its scanned root and
head, the accepted entry and head hashes, an active native manager with
`manage`, and its exact active native member, public keys and granted roles.
A mismatched recipient, removed member, uncommitted add or changed account is
refused. The phone atomically saves the account/issuer/Station scope, own public
identity, verified membership checkpoint and account keys in native protected
storage before returning enrolled status. A save failure never reports success.

### Account-private Station mailbox

The existing authenticated Station log API carries the ceremony at:

```text
/api/remote/v1/logs/{genesis}/device-enrollments/{id}
```

| Method | Body | Result |
| --- | --- | --- |
| PUT | `{expires}` | Create immutable slot; exact retry is idempotent |
| GET | None | `{expires, request, response}`; unfilled slots are null |
| POST | `{stage: "request", message}` | Fill applicant slot once |
| POST | `{stage: "response", message}` | Fill sealed-response slot after a request |
| DELETE | None | Cancel and clear message content, keeping closed tombstone |

Each operation requires the existing native account bearer token, issued for
the exact selected Station with `astation.remote`. Foreign owners and unknown
roots receive the same generic 404. The transport refuses a QR for another
Station before fetching a token. Responses are `no-store`. Account login grants
access to carriage, never permission to sign membership or obtain the keys.

There are at most eight slots, including retained tombstones, per existing
account root. Invitations have at most ten minutes remaining at creation.
The carrier retains each slot until ten minutes after its immutable deadline.
Neither cancellation nor retries can extend or reopen it within that retention
window. Each carried message is limited to 16 KiB. Conflicting writes return
409, closed slots 410 and quota exhaustion 429; these remain distinct from an
outage. Native deadlines and saved consumption state apply even if a carrier
later forgets a tombstone. Signed log rules independently forbid device-ID reuse.

Station stores this state inside the existing owner-scoped root transaction,
using the same Postgres advisory lock and durable storage as membership. A
replica race accepts one request; a rolled-back write cannot return success.
Restart preserves the chosen request, encrypted response and cancellation.
The server checks bounded carrier shapes; native clients verify all cryptography
and exact fields. A compromised same-account bearer can poison or cancel the
mailbox and force a fresh invitation (denial of service). It cannot forge the
applicant proof, approved signed membership or authenticated key handoff.

### Mac manager window

Settings -> Devices and Security -> Devices -> **Add Phone or Tablet…** opens the
native Add Phone or Tablet window. It renders the QR entirely in memory, polls the selected
Station every two seconds while active, and displays only a verified applicant's
name, safety code and initial permissions. It requires an explicit code-match
confirmation followed by the existing fresh Touch ID/password gate.

`AstationRecoveryCoordinator` owns the invitation, exact review and signed
publication in its existing protected account checkpoint. A prepared device
review serializes with host, integration and recovery mutations; it cannot
overwrite another pending publication. Reconnecting or reopening the window
restores that same review. A lost append or handoff reply reconciles the stored
entry/ciphertext instead of signing or granting again. Cancellation after a
restart first reloads any signed publication and refuses to discard it while
the append outcome is unresolved. Closing/backgrounding the window hides the
private QR and invalidates pending UI callbacks; it retains the checkpoint.

Manager completion means that its committed, sealed handoff was published. The
window says to finish setup on the phone; it does not claim that a phone saved
the checkpoint or opened an R9 channel. A carrier response without the manager's
own exact durably saved ciphertext cannot make the window report approval.

### Request manager access from an enrolled device

An iPhone, Android phone, or desktop can be the account's only manager. When
another enrolled device asks to become a manager, it displays six decimal
digits, including leading zeroes. The owner enters those digits on a current
manager and explicitly approves that device. The manager reviews the device ID
and keys from the verified list alongside the requester's display name.

The Station inbox is scoped to the same account and signed device list as
enrollment. `GET /api/remote/v1/logs/{genesis}/manager-requests` returns
summaries of open requests. The `recently_expired` flag is true while Station
retains an unanswered request whose code expired on the same account, Station
and current list head. The UI uses this hint to explain an empty inbox.
Under that path, `PUT /{id}` creates a signed
request, `GET /{id}` reads the signed request and winning decision, and
`POST /{id}` records the first valid signed decision. A change to the signed
list head invalidates pending requests. A client that loses a reply can read
the winning receipt. The request expires within five minutes of creation and
the receipt remains readable for five minutes after the original expiry.

The request wire object is `{body, sig}`. Its body contains `station`
(the exact selected origin), `account` (the signed list's account ID),
`genesis`, `head` (the reviewed head hash), `id` (32 random bytes in
unpadded base64url), `target` (the requester's device ID), `name`,
`created`, `expires` (Unix milliseconds), and `commitments`. The
requester's enrolled signing key signs the SDK's length-prefixed
`enc(["astation-manager-request-v1", JCS(body)])`. Its SHA-256 digest, in
lowercase hex, identifies that exact request in a decision.

The requesting device chooses a uniformly random six-digit code. For each
active manager, both devices can compute the same opening from their enrolled
X25519 keys and the entered code. Use HKDF-SHA256 with the nonzero X25519 shared
secret as input, the decoded request ID as salt, 32 output bytes, and this info
(all fields are UTF-8 strings with the SDK's length prefixes).

```text
enc(["astation-manager-code-v1", station, account, genesis, head,
     target, manager_device_id, six_ascii_digits])
```

The requester's signed `commitments` map contains one value per current
manager ID, each the lowercase hex of
`SHA256(enc(["astation-manager-code-opening-v1", opening_bytes]))`. Station
can validate a submitted opening without receiving a code or a device secret.
Managers independently verify the signed request and their commitment against
the current device list before confirming. The target stores its code and exact
request in device-only storage for the lifetime of the operation.

`name` is 1 to 80 UTF-8 bytes with no surrounding whitespace and no Unicode
control (Cc) or format (Cf) characters, which also rules out zero-width joiners;
Station refuses any other. A reviewer lists only requests that verify and skips
any other row, so one bad request can't empty a manager's inbox. It judges
`created` and `expires` by the inbox's `now`.

A decision signs `enc(["astation-manager-decision-v1", JCS(body)])`. Its body
contains `request` (the request digest), `signer` (a device ID), and `answer`.
To approve, a current manager supplies `{"action":"approve","opening":"<base64url>"}`.
Any current manager can deny with `{"action":"deny"}`. The requester can cancel
with `{"action":"cancel"}`. Station serializes decisions against the signed
list. The winning receipt and the ordinary membership update are distinct.
The app must verify that receipt, the signed role publication, and the sealed
handoff before presenting a working home manager.

Every current manager can decide, and adding a manager always requires
explicit consent. Notices reach an active desktop manager first and phones
later ([routing](#routing-manager-request-notices)). The reverse flow starts
when a manager selects a specific device on the same account. The target
accepts on-device and completes verification if needed
([manager offers](../manager-offers.md)). A surviving manager
can revoke a lost device. Losing the last manager requires the Recovery Kit.
Station implements the enrolled requester's inbox and decision receipt. An
enrolled iPhone or Android phone can open **Account → Devices and Security**, tap
**Ask to be a manager**, then **Request Manager Access**, confirm locally, and show the six-digit code. On
reopening the screen, it reconciles
the saved signed request with Station and verifies the winning decision
against the reviewed device list. On a Mac manager, open
**Settings → Devices and Security → Devices** and click **Review…** on the
request's line. On a manager phone, the request is a card at the top of **Chats** and of
**Account → Devices and Security → Devices**. Tap **Review**, enter the requesting device's
code and approve. Confirm with biometrics or the device passcode.
Either device can read the signed decision again after a lost reply. Physical
acceptance is tracked in
[Astation #327](https://github.com/Agora-Build/Astation/issues/327).

### Routing manager request notices

Notices for an open request go to an active desktop manager first, then to
phones. Phones show them only inside the app in this release: while Astation
is open in front, they show an in-app card. Provider push (APNs and FCM) and
phone notifications come later; the push dispatcher stays off. The terms follow
[the approval schedule](approval-push-proof.md#approved-schedule-and-active-user-seen):

- **Active desktop manager.** A desktop manager (the Mac app today, and future
  Linux and Windows clients) whose app is running and signed in to the
  account while its user session is unlocked and awake. It reports presence
  every 10 seconds. Presence lasts 30 seconds after the latest report. A
  report with `active: false` ends it at once, on screen lock, sleep,
  sign-out or quit. Phones never report presence. Presence is a routing hint,
  never authority.
- **Seen.** A manager showed that exact request in its reviewer, in a focused
  foreground window with an active user or in the unlocked foreground phone
  app. A delivered or listed notification, an unfocused window and a
  backgrounded app don't count. Seen is not a decision and never closes a
  request.

Each report is `{body, sig}`, signed by the device's enrolled `auth_key`
(low-S P-256, 64 raw bytes in base64url) over the SDK's length-prefixed
encoding. Paths are under `/api/remote/v1/logs/{genesis}`:

| Report | Path | Body | Signed input |
| --- | --- | --- | --- |
| Presence | `POST manager-presence` | `{station, account, genesis, device, at, active}` | `enc(["astation-manager-presence-v1", JCS(body)])` |
| Seen | `POST manager-requests/{id}/seen` | `{station, account, genesis, request, device, at}` | `enc(["astation-manager-seen-v1", JCS(body)])` |

`request` is the request digest that decisions name, and `at` is the device's
wall clock in Unix milliseconds. Station accepts a report only when:

- `device` is a current native manager of the signed list
- `station`, `account` and `genesis` match the list and the Station origin
- the signature verifies and `at` is within 30 seconds of Station's clock
  (`400 manager_clock_skew` otherwise)
- an active presence report is newer than that device's previous one
  (`409 manager_presence_stale` otherwise), so a replay can't extend it. A
  report with `active: false` is accepted even when its `at` is older, so a
  desktop whose clock stepped back still ends its presence
- a seen names an open request for the current list. A decided request
  answers `409 manager_request_changed` and an expired one
  `410 manager_request_expired`. A repeated seen keeps the first time.

Station keeps presence in `station_manager_presence`, one row per list and
device. A request's record also holds its routing: Station's time when it
accepted the request (`received`), whether an active desktop manager was
present then, when it fell due on phones, and which managers have seen it. The
schedule starts at `received`, never at the requester's `created`. Station
writes both under the list's transaction lock, as it does decisions, so
replicas agree and a restart keeps them. Any change to the signed list closes
open requests, so a seen from a removed or demoted manager never outlives its
authority. Presence from a device that is no longer a manager doesn't count.

The inbox carries the schedule. `GET manager-requests` adds Station's `now`,
and each open request gets `notify: {desktop, mobile}`. Each value is the
Station time, in Unix milliseconds, from which that kind of device shows the
notice. `null` means it doesn't show one:

| Request state | `desktop` | `mobile` |
| --- | --- | --- |
| No active desktop manager when received | `received` | `received` |
| An active desktop manager when received | `received` | `received + 60000` |
| The last desktop's presence ended before 60 s | `received` | the time it ended |
| Seen by any manager before `mobile` | `received` | `null` |
| Decided, cancelled, expired or list changed | not listed | not listed |

Once `mobile` is reached it never moves: a desktop that comes back or a seen
afterwards leaves the phones' notice in place, because they were already told.
Station fixes the time before it applies a presence report or a seen.

Clients compare these times with `now` from the same reply, never with their
own clock. A request seen at 59.999 seconds never reaches a phone that was not
yet notified. At 60 seconds without a seen, it is due. A request leaves the
inbox once it is decided, cancelled or expired, or the list head changes.
Every client then closes its notices for that request, so one decision clears
them everywhere.

- A **desktop manager** reports presence and polls the inbox every 10
  seconds, each on its own schedule and backoff, so a slow inbox read never
  lets presence lapse. It shows an OS notification once for each listed
  request, or an in-app banner without notification permission. Clicking it
  opens the manager window. The window reports seen for the request it
  displays while it is key and the app is active.
- A **phone manager** polls every 10 seconds while the app is in front. While
  `now >= mobile`, it shows an in-app card for the request. Before that, it
  polls again when `mobile` falls due, so the 60-second boundary holds to
  within one poll. Its reviewer reports seen for the request on screen. A
  seen before `mobile` keeps the card off phones; the reviewer still lists
  every open request.

Only an explicit, owner-authenticated decision in a reviewer answers a
request. The approval opening needs the six-digit code. An agent's
**Always allow** rule applies to tool approvals on a host channel, never to a
manager request. Notices for a manager request have no answer actions; they
only open the reviewer.

### Activating a promoted manager

When a decision wins, the approving manager publishes `set_roles` for the
target, adding `control`, `manage` and `view` to its existing roles and
dropping none. One Touch ID or password confirmation covers both the decision
and the role entry when it is signed within 25 seconds of it. Otherwise the
manager asks again. The Mac saves the drafted entry before it submits the
decision. If a reply is lost, reopening the window republishes the same entry
and the handoff.

An approval can still win without its role entry, when both the reply and the
read-back after it are lost or another manager's entry never arrives. A
manager that approves that request again publishes the role first, asking the
owner if the earlier confirmation has lapsed. A denial never publishes the
role. A reviewer reports the device added only once the role is on the list;
when the list has moved since the request, the target requests a new code.

A phone manager follows the same rules. Android saves the approved request
before it submits the decision, or before it finishes an approval that
already won. Its reviewer shows a saved approval's device
by name and ID, and finishes it only if the approval verifies at the current
list head, or discards it. Once the role is on the list, the phone seals the
handoff itself, so an account without a Mac manager can finish a promotion.

The manager then seals the account keys, its custody copies (the bridge,
below) and its credential keys to the target. Station keeps the latest copy
for each target:

- `GET /api/remote/v1/logs/{genesis}/manager-handoffs/{target}` returns it, or
  `404 manager_handoff_not_found`.
- `PUT` on the same path stores it. Station accepts the handoff only when:
  - the signer and target are distinct current native managers
  - `head` is the hash of entry `seq` in the current list
  - the P-256 signature verifies against the signer's `auth_key`
- An exact retry is idempotent. A newer `seq` replaces an older one. An older
  `seq` returns `409 manager_handoff_superseded`.
- Station stops serving a copy once a later entry adds, removes or changes the
  roles of its signer or target, or records a recovery decision. A device that
  is demoted and promoted again needs a new handoff. A target keeps using a
  copy it already opened (below).
- Only `version: 2` is accepted or served. The ciphertext is at most 524,304
  bytes (a 512 KiB plaintext and the tag), and the request body at most
  704 KiB (`413 manager_handoff_too_large`).

The wire object is `{context, enc, ciphertext, sig}`. `context` is
`{version: 2, account, genesis, signer, target, seq, head}`. The signer signs
`enc(["astation-manager-handoff-v2", JCS(context), enc, ciphertext])` with a
low-S P-256 signature. HPKE uses X25519, HKDF-SHA256 and ChaCha20-Poly1305 to
the target's enrolled `enc_key`, with:

- info: `enc(["astation-manager-handoff-hpke-v2", account, genesis, signer, target])`
- AAD: `JCS(context)`

The plaintext is `{keys: [{kid, k}], custody: [{custody, storage_key}],
credentials}`. It holds up to 32 distinct keys, the current key first. No
account state travels in a handoff: under K rotation v2 the target reads the
managers' signed states from the Station. On opening the manager window, the
Mac reseals to every other P-256 manager whose list head changed.

`credentials` are the signer's keys for the account's credentials, left out
when it holds none: `{index: {kid, key}, scopes: [{kind, id, kid, key}],
used_kids: [kid]}`, with up to 1,024 scopes. A key is 32 bytes in unpadded
base64url, a `kid` 8 hex digits, and a `global` scope has no `id`. The target
takes them into its own credential keystore, so every manager can change every
credential.

A manager phone seals the same object with the keys it holds: its own first
key or the keys of its own rotations, its Recovery Kit's, or a promoted phone's
handed-off keys. It sends a handoff only when it holds every kid of the newest
`k_backup`. The phone hands off right after its approval's role entry, under
that approval's confirmation, and after each rotation it commits. It also does
it by itself once after the app starts, after each device-list change it reads
and after its own credential keys changed, with nobody asked. A round that fails
runs again at the next read:

- A manager without a handoff at the Station gets one.
- Another manager's handoff isn't replaced, since a Mac's may carry custody
  copies a phone can't. The one exception is a phone that signed the
  credentials as they are now: only it may hold their newest keys, so it seals
  over another manager's handoff, once for each marker.
- The phone's own handoff is sealed again once its marker changes: the newest
  `k_backup` hash with the credential keys it holds. A rotation is a new
  `k_backup`, so every other manager gets the new key.

A phone includes its custody copies as the Mac does, read once per head for
every target, and only when its custodian is running for that list. Its
marker leaves the copies out, so a phone's own handoff isn't sealed again
just to carry different copies.

`custody` is the bridge ([Atem's design](https://github.com/Agora-Build/Atem/blob/main/designs/e2e-encryption.md),
"The bridge while locked"), so a manager promoted while a host is locked can
still unlock it. Per current host, at most one entry: `custody` is the signer's
own custody object, the exact text the Station served it, and `storage_key`
the 32-byte key it opened, base64url. An entry is at most 2,048 bytes as the
plaintext encodes it, escapes included (an honest one is about 1 KB). One
handoff carries every host: 64 hosts at that limit and 32 keys come to about
140 KB, and 20 typical hosts to about 20 KB. The rest of the plaintext is for
the credential keys: 1,024 scopes with the longest IDs come to about 360 KB.

Per handoff the Mac reads each current host's copy from the Station with a
signed read and checks it with the core's `check_bridge` for the target. A
copy that can't be fetched or read, is served for another host, fails that
check or doesn't fit is left out and logged, never sent; the keys go ahead. After a failure that is the Station's (such as `503
custody_unavailable`) the remaining hosts aren't fetched. Only a key store
that fails twice makes the handoff wait for the next try. A handoff that left
copies out is read again each time the manager window opens and resealed
when it would carry different copies. The target checks each entry again
with `check_bridge` against its own floor, raises any release alarm as a read
would, and keeps the entry, with its key, as that host's floor until the host
seals it a copy of its own. A phone takes the copies after it takes the
account keys and when its custodian starts, then drops them from the saved handoff.
Android keeps each key in its protected home checkpoint, not in its custody
record, while that copy is the floor.

The target (a promoted phone, or one restored from the Recovery Kit) takes
the account keys by itself, with no button: when Astation is opened, and every
ten seconds while it is in front and still waits. It refreshes the list, reads
the handoff and verifies it against the device's own copy of the list. Its
signer must be a current manager. Before it first accepts manager authority,
the device asks for Face ID, a fingerprint or the passcode. The confirmation it
gave on the manager access screen, to ask for or to accept manager access,
covers the keys that arrive while that screen is open. Otherwise the system
prompt appears by itself, once each time the app is opened. It saves the opened
keys in device-only storage. A newer handoff from a current manager replaces
the saved one without asking. While it waits, **Account → Devices and
Security** says so.

A phone restored from the Recovery Kit may be the account's only manager, so
nobody can hand it off. Its Kit already opens the current keys: the same
automatic step opens the `k_backup` with the Kit and saves the keys in
device-only storage. Its key custodian then reads the v2 states Station keeps
for every other current manager, below, and keeps those that check at its own
head. A handoff still works as for a promoted phone.

### Account states the Station keeps

Station keeps each native manager's signed `atem-account-state-v2` (K rotation
v2, [Atem's design](https://github.com/Agora-Build/Atem/blob/main/designs/e2e-encryption.md),
"K rotation v2 (#234)"), so a manager restored from the Recovery Kit can learn
the account's mode once the others are lost. Storing a state is also the only
way the account's encryption replica moves. Station checks each state with the
core's `check_state` at its own head, but a reader is never asked to trust it
and verifies again.

- `PUT /api/remote/v1/logs/{genesis}/account-states/{signer}` stores the
  manager's own state. The body is exactly `{statement, signature}`, both
  standard base64 with padding and each at most 1 KiB decoded. The body is at
  most 4 KiB (`413 account_state_too_large`). Unpadded base64url, the v1 shape,
  is refused.
- Station stores it only when the statement parses, names the path's signer,
  and that signer is a current native P-256 manager whose `auth_key` verifies
  the low-S signature. It must also name this list's account and the newest
  `k_backup`'s first kid, with mode `enabling` or `on`. A refusal is `400
  invalid_account_state` or `409 account_state_changed`, with the core's code
  as `detail`. A malformed body, a bad signature or another account or signer
  is a `400`. `signer_unknown`, `signer_not_p256`, `signer_not_manager`,
  `kid_not_listed` and `not_current_kid` are a `409`: the list moved, so read it
  again.
- Per signer, Station keeps at most one Enabling and one On. The Enabling is
  kept while its kid is the current kid. The On is the signer's newest, kept
  while its kid is still listed, so it stays readable while a rotation is under
  way. Storing an On drops that signer's Enabling. An exact retry answers `200`
  again. An Enabling for a kid the signer, or the account, is already On for
  answers `409 account_state_superseded`.
- `GET` on the same path returns `{"enabling": {statement, signature}, "on":
  {statement, signature}}` with whichever of the two it keeps, or `404
  account_state_not_found`. `PUT` answers the same object. Only the list's
  owner reads or writes.
- Station drops a signer's copies in the same transaction as the list change
  that ends its manager role or makes them stale: a new `k_backup` drops an
  Enabling for an old kid and an On whose kid it no longer lists.

The replica is the encryption state of the list's account (`account_id`), the
one the relay's uploads are checked against. Station moves it in the same
transaction that stores the state, and refuses a state that can't move it:

| Replica | State | Result |
| --- | --- | --- |
| Enabling(k) or On(k) | The same mode and kid | Unchanged |
| Off | Enabling(k) | Enabling(k) |
| Off | On(k) | On(k), only when the newest `k_backup` lists one kid; otherwise `409 migration_not_started` |
| Enabling(k) | Enabling(k′) | Enabling(k′) |
| On(k) | Enabling(k′) | Enabling(k′) |
| Enabling(k) | On(k) | On(k), only when no field is sealed under another kid the newest `k_backup` lists; otherwise `409 migration_incomplete` with `obsolete_fields` (those fields only). With `?leave_obsolete=true`, On(k) regardless |
| On(k) | Enabling(k) | `409 account_state_superseded` |
| Any other | On(k) | `409 migration_not_started` |

A refused state is not stored. Plain fields never block `On`, and binary skill
files count as plain. Neither does a field under a kid the newest `k_backup` no
longer lists: no device keeps that K, so nothing can move it.
`?leave_obsolete=true` is the only query a `PUT` takes (any other is a `400`).
A manager sends it only with an `On` the owner confirmed in the app, to finish
the switch while rows no host could move (their project is unknown to every
host) stay under older kids. Those fields stay on Station, unread, counted in
`obsolete_fields`. Content writes take the same per-account lock, so a
write in flight can't slip past a finishing `On`. After a `PUT` moves the
replica, each verified Astation of the account gets `{"type":
"relayEncryptionChanged", "data_account", "mode", "kid"}`.
`relayEncryptionGet` is answered with `relayEncryptionState`. Off is only the
replica's state before any key. Accounts never leave On, and there is no
Disabling.

A manager signs a state only under K rotation v2's rules, and stores it at the
Station before any host sees it. It signs `enabling` only for the first kid of
a `k_backup` it committed itself. It signs `on` only after it verified a host's
migration report for that kid that left no rows (`remaining` 0), and never for a
host whose report left rows; a host gets that `on` only after the Station
answered `200` to the `PUT`. A one-kid `k_backup` goes to `on` at once: a new
list's first key, and the `on` a pairing hands the new host. A state the
Station doesn't keep yet is sent again at the manager's next custody poll.
Each manager reads the other current managers' states when its custodian
starts, before a rotation and after it becomes ready. It checks each one at its
own head as a host would. Only a checked `on`, its own or a current manager's,
retires the kids listed after it; a host's `key_info` claim never does.

A device can pair a host, hand off and answer key needs once it is an active
native manager under its own auth and encryption keys and holds a key for every
kid of the newest `k_backup`. A kid is the first 4 bytes of its key's SHA-256,
so the keys verify themselves. With no `k_backup` there is nothing to hold. The
keys may come from its own commits, a handoff or its Kit. A saved handoff was
verified when it was opened, so its use no longer depends on the signer
staying a manager: a phone a Mac promoted can remove that Mac once it is lost
and still pair hosts as the only manager. A kid it doesn't hold, or losing its
own manager role, makes it wait until another manager hands off again.

Pairing sends the new host v2 grants of every listed key not yet retired,
built on the committed list after its `add_host`, and `account_state` only as
an `on` for a one-kid `k_backup`. The certificate stays
`atem-device-verified-v1`.

Accounts never leave `on` ([Atem #130](https://github.com/Agora-Build/Atem/issues/130)),
so there is no **Turn Off** and no **Turn on encryption**. `credentialSync` is
retired; hosts use `atem login`. Under
[Atem #234](https://github.com/Agora-Build/Atem/issues/234) custody, an
unlocked host seals a promoted manager its own copy when its custodians
change; a locked host is covered by the bridge until its next unlock.

### Key needs and rotation on phones

A host that lacks a grant, a state or `on` posts a `key_needed` hint at the
Station, sealed to each custodian's `enc_key`. A phone answers only while
Astation is in front, with no notification. Its custody poll reads
`key-hints/{device}` and opens the host's r9 channel only under a routine
channel confirmation that is still live (R9.6); a key need never prompts the
owner. One confirmation covers the phone's agent and unlock channels for five
minutes, so opening a host's agents is enough; lock and background end it. On
the channel it sends `key_get`, then `key_put` with what the host lacks, then
`key_get` again. Signing states and grants is routine, with no Face ID.

A removal, a host's removal or a demotion that a phone publishes rotates the
account key right after it commits, under that action's approval. Any manager
that finds a rotation due finishes it by rule, silently. The next `k_backup`
lists the new key, then the listed kids up to the newest one with a checked
`on`, at most 8. The phone saves the new key before anything is signed and
finishes that same key after an interruption, due or not. Its key book records
the commit before the saved key is cleared, so the `enabling` is never lost. If
another manager's newer `k_backup` lands first, the rotation stops. A key that
list still names committed here first, so the phone keeps it with its other
listed keys; any other is dropped, as is the key of a rotation whose backup
writer failed, so the next try starts over. A phone that lacks a listed key
waits for it: the Account screen says so, and every path tries again after a
minute. A custody poll tries at once, then not again for a minute after an
attempt that didn't rotate.

After a rotation, Account and its Recovery tab say the saved encryption recovery
key is out of date until the owner shows it again and closes it with Done. A key
never shown is never out of date. A Kit opening the
newest `k_backup` must find its current key under its own kid, even when a
rotation left none of the phone's own keys listed.

## Current acceptance and remaining work

- Exercise a fresh first manager on each physical phone against dev with the
  Mac manager offline. Save the Recovery Kit, compare the host and phone safety
  codes, check that Atem acknowledged the storage key, launch an agent in a
  selected workspace and read its reply in that chat. The iPhone simulator and
  Android emulator completed this journey against a PostgreSQL-backed Station
  and a Linux Atem with a scripted agent. Each run used a disposable issuer
  and account. [iPhone run](https://github.com/Agora-Build/Astation/issues/73#issuecomment-7510160882) · [Android run](https://github.com/Agora-Build/Astation/issues/73#issuecomment-7510664927)
- Verify physical interruption and recovery of invitation setup, including
  expiry after the signed add was accepted and before the applicant saved
  the handoff. Cancellation closes the mailbox. Removing an accepted member
  requires its own signed list change.
- Physically exercise manager promotion. A Mac approves an enrolled iPhone.
  The iPhone finishes setup, pairs a new host, launches an agent and reads its
  reply.
- Physically exercise manager request routing: a Mac notice first, phone
  cards at once without an active Mac and at 60 seconds when unseen, and one
  decision closing every notice. Then approve from each phone, with Android
  as requester too, and finish the promotion with the approving phone's
  handoff.
- Existing-host unlock custody for every manager, the manager-selected device
  flow, provider push for manager request notices, and revoking a lost manager.
  [Atem #234](https://github.com/Agora-Build/Atem/issues/234)
  will make custody follow the device list. Atem defers a kit-restored manager
  until `recovery_add` is approved or 24 hours have passed.
- Verify both mobile OAuth registrations after production Auth launches. On
  December 8, 2026, the authoritative nameservers returned `NXDOMAIN` for
  the phones' configured production issuer, `auth.agora.build`. Both dev
  clients have completed sign-in. [Production Auth plan](https://github.com/Agora-Build/Auth/blob/323bea8548a5f6978a03b5b1219a809a8dbd7e90/docs/design.md#L530) · [Dev sign-in evidence](https://github.com/Agora-Build/Portal/issues/30#issuecomment-6719195628)
- Complete membership-bound offline push registration and physical APNs/FCM
  delivery. Foreground agent and approval actions use the enrolled R9 channel.
  [Offline push contract](https://github.com/Agora-Build/Atem/issues/111)

## Evidence from the original invitation implementation

- Both real dev phone account sign-ins, rotated refresh and Station token
  admission: [Portal #30](https://github.com/Agora-Build/Portal/issues/30#issuecomment-6719195628).
- Twelve native enrollment tests cover consent substitution, permissions, key
  validation, device-ID reuse, exact deadline expiry, durable publication,
  restart/lost reply, failed storage, head changes and removal.
- Nine Apple identity tests cover persistence, context substitution, failed
  creation, lock/background/denial, changed storage, X25519 and HPKE binding.
  Their injected software backend is test-only; these do not claim physical
  Secure Enclave or Face ID acceptance.
- Android unit tests verify the shared HPKE vector, altered info/AAD/ciphertext,
  low-order peers, bounds and canonical P-256 encoding. Emulator instrumentation
  exercises actual Keystore persistence/non-exportability, signed SDK channel
  requests, denial/background/expiry, invalidation during a prompt and damaged
  saved records. Owner confirmation in those tests is an injected callback,
  not a claim of physical biometric acceptance.
- Ceremony and native HTTP tests cover the complete signed add and encrypted
  handoff, shared Apple/Android vector, request rebinding across restart,
  altered keys/roles/MACs, uncommitted and removed recipients, save failures,
  exact origin/deadline checks, empty and nested mailboxes and retryable errors.
- A real local Postgres test uses two replicas and a new connection after
  restart; it checks competing applicants, failed-write rollback, owner
  isolation, persisted response and cancellation. The full Station suite passes
  with 566 tests; 143 optional external tests are skipped.
- All 62 Mac recovery/coordinator tests pass, including real QR decoding, exact
  manager confirmation, the shared-writer interlock, head movement during a
  prompt, account changes, and restart after lost append/handoff replies.
