# Unlock custody: the Station's routes for custodians

The Station side of unlock custody (Atem #234, e2e-encryption.md "Unlock
custody (#234)", "The Station"). A custodian is a native manager in effect
with a P-256 `auth_key` at the Station's head (`atem_client::custody::custodian`).
Every route is under `/api/remote/v1`, needs `Authorization: Bearer <account
login>` and answers only the login that owns the list. `{genesis_hash}` is 64
lowercase hex. Errors are `{"error":{"code":"<code>"}}`. The copy routes
need the Station's delegated store (Postgres); without it they answer 503.

## Reading a custody copy

### 1. Fetch a challenge

`POST /logs/{genesis_hash}/custody/challenges`, body exactly
`{"device_id":"<the custodian's device id>"}`.

`200 {"challenge":"<b64u, 32 random bytes>","expires_at":<unix ms>}`.

- A challenge is valid for 60 s, for this list and this `device_id` only, and
  for one read: the read that presents it consumes it, whatever its outcome.
- At most 8 unexpired challenges per device: the 9th is `429
  custody_challenge_limit`.
- A `device_id` that isn't a custodian at the Station's head: `403
  custody_read_refused`.

### 2. Read the slot

`GET /logs/{genesis_hash}/hosts/{host_id}/custody/{device_id}` with headers

- `Astation-Custody-Challenge: <the challenge, as fetched>`
- `Astation-Custody-Signature: <b64u of the raw 64-byte P-256 signature r||s, low S>`

The signature is by the custodian's membership `auth_key` (the key it signs
membership entries and grants with; routine, no owner confirmation) over

```
enc(["astation-custody-read-v1", jcs({"challenge", "device_id", "genesis_hash", "host_id"})])
```

`enc` is each field as a 4-byte big-endian length then its bytes
(`atem_client::encoding::enc`); `jcs` is RFC 8785. The four values are the
challenge text, the path's `device_id`, the path's `genesis_hash` (hex) and
the path's `host_id`. This is the manager-request signature's shape
(`RemoteManagerAccessRequest.input(label, body)` with
`RemoteP256Signature.normalize`). A high-S signature is refused.

`200`: the body is the slot's custody object, the exact bytes the host's
`custody_put` stored, `Content-Type: application/json`. Read it with the
core's `read_copy` / `check_copy`.

| Status | `code` | When |
| --- | --- | --- |
| 400 | `invalid_custody_request` | Malformed path, header or body |
| 401 | `account_login_required` | No login, or not a valid one |
| 403 | `insufficient_scope` | The login lacks the scope |
| 403 | `custody_read_refused` | The challenge is unknown, used, expired or another device's; the device isn't a custodian at the head; the signature doesn't verify |
| 404 | `recovery_record_not_found` | No such list for this login |
| 404 | `custody_not_found` | The slot holds no copy the Station keeps |
| 429 | `custody_challenge_limit` | 8 unexpired challenges for the device |
| 503 | `custody_unavailable` | No delegated store, or storage unavailable; retry |

A device reads only its own slot: the path's `device_id` names the key the
signature is checked with. Each failure consumes the challenge; fetch a new
one to retry.

## Unlock requests

A locked host sends the Station one signed `unlock_requested` push hint per
custodian (`push_hint` on its route; the Station verifies it with the core,
`UnlockHint::verify` as the relay, and acknowledges it with
`Identity::to_ack`). A custodian receives each hint addressed to it, and the
unlock's resolved hint, as the hint's exact signed JSON text: the same text a
provider payload's `r9_hint` carries.

### In-app delivery

`GET /logs/{genesis_hash}/custody/unlocks/{device_id}`

`200 {"hints":["<signed hint JSON text>", ...]}`: every accepted open hint
addressed to `device_id` and every accepted resolved hint of the list, until
the hint's `expires_at` + 300 s, oldest `created_at` first. Verify each with
`UnlockHint::verify(object, list, now, Verifier::Client)`, keep them in a
`HintBook` (`offer_unlock`), and open an open hint with `UnlockHint::open` to
get the request's hash for `unlock_get`. A resolved hint closes every prompt of
its `unlock_id`. Errors: 400 `invalid_custody_request`, 401
`account_login_required`, 403 `insufficient_scope`, 404
`recovery_record_not_found`, 503 `custody_unlocks_unavailable`.

Poll it while the app runs (a few seconds apart) and on wake.

`GET /logs/{genesis_hash}/task-hints/{device_id}`

The same reply for a task sender's `task_status` hints (Atem offline-tasks.md
§4.4): the latest accepted hint of each of `device_id`'s tasks (by host, trust
generation and `hint_id`), until its `expires_at` + 300 s, oldest `created_at`
first. Any active `control` member reads it on the same poll, custodian or
not. Verify each with `verify_push_hint` as the client, check the recipient
and `enc_kid` are this device's, open it to `{task_id, status, reason?}`, and
keep a task's latest in a `HintBook`. The status is a nudge: `work_query`
stays the authority. Errors as above, with 503 `task_hints_unavailable`.

`GET /logs/{genesis_hash}/key-hints/{device_id}`

The same reply for a custodian's `key_needed` hints (K rotation v2; Atem
e2e-encryption.md "The `key_needed` push hint", session-v1 R9.9), read as the
unlock hints are: every accepted open hint addressed to `device_id` and every
accepted resolved hint of the list, until its `expires_at` + 300 s, oldest
`created_at` first. The Station accepts them as unlock hints (`KeyHint::verify`
as the relay; a custodian promoted during an episode gets an open with the
episode's `expires_at`, any other window is `invalid_times`; a resolved hint
dominates its episode's opens, a resend of one included). Each episode has its
own `need_id`, so back-to-back episodes of one need are listed side by side
until each is stale. Verify each with `verify_key_hint` as the client, keep
them in a `HintBook` (`offer_key`), open an open hint to `{kid, need}`, and
answer over the host's channel with `key_get` and `key_put`. The hint is
silent: no notification and no provider push, ever. Errors as above, with 503
`key_hints_unavailable`.

`GET /logs/{genesis_hash}/cred-request-hints/{device_id}`

The same reply for a custodian's `cred_requested` hints (Atem credentials.md
"Requests"), read as the unlock hints are: every accepted open hint addressed
to `device_id` and every accepted resolved hint of the list, until its
`expires_at` + 300 s, oldest `created_at` first. The Station accepts them as
unlock hints (`CredRequestHint::verify` as the relay), but each hint has its
own 15-minute window: the request lasts 24 hours. Verify each with
`verify_cred_request_hint` as the client, keep them in a `HintBook`
(`offer_cred_request`) and open an open hint to the request. A hint is a nudge:
`send_cred_requests` on the host's channel lists every open request. Errors as
above, with 503 `cred_request_hints_unavailable`.

`GET /logs/{genesis_hash}/message-hints/{device_id}`

The same reply for the `astation_message` hints of messages a host sends to
`astation` (Atem messages.md §4.3): every accepted hint addressed to
`device_id`, until its `expires_at` + 300 s, oldest `created_at` first. A
message has one hint per `hint_id` and device; nothing follows or replaces it.
Verify each with `verify_astation_message_hint` as the client, check the
recipient and `enc_kid` are this device's, and open it to
`{message_id, from_session?, text}`. The hint is a nudge: the activity list
and `message_query` stay the authority. No provider push is sent for it.
Errors as above, with 503 `message_hints_unavailable`.

### Provider delivery

None in this release: a custodian sees unlock and credential request hints only
by polling the routes above. Provider push (APNs and FCM) comes in a later
release. The Station already builds its payload,
`{"r9_hint":"<signed hint JSON text>"}` collapsed on the request's id, but nothing schedules or sends it.

`key_needed` hints never get a provider push (owner, 2026-12-20: silent). The
Mac answers them in the background and phones while in the foreground, both
from the route above; the Station refuses to prepare one for a provider.
