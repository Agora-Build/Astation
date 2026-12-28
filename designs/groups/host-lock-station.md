# The host lock and the network check: Station's calls

For v0.20.0. Atem's `designs/credentials.md` ("Unlock") defines the lock statement
`atem-host-lock-v1` and the five conditions of an automatic unlock, and leaves Station's calls for
them to Astation (its "Open for Astation", item 13). These are the calls.

As in [custody-station.md](../custody-station.md): every route is under `/api/remote/v1`, needs
`Authorization: Bearer <account login>` and answers only the login that owns the list.
`{genesis_hash}` is 64 lowercase hex. Errors are `{"error":{"code":"<code>"}}`.

| Call | Who | For |
|---|---|---|
| `PUT /logs/{genesis_hash}/hosts/{host_id}/lock` | A manager's app | Store a lock statement |
| `GET /logs/{genesis_hash}/hosts/{host_id}/lock` | A manager's app | Read the newest one |
| `GET /logs/{genesis_hash}/hosts/{host_id}/link` | A custodian's app | Conditions 2 and 3, in one read |
| `POST /logs/{genesis_hash}/hosts/{host_id}/custody/{device_id}/unlocked` | A custodian's app | Report an unlock the host accepted |
| `GET /api/cred/v1/device` (the host's own route, as it is) | The host | Gains `lock` |
| `GET /hosts/presence` (as it is) | Any app | Gains `copies` |

## 1. The lock statement

Station keeps the newest statement of each host id of a list, as the bytes it was given.

**Store.** `PUT /logs/{genesis_hash}/hosts/{host_id}/lock`, body exactly
`{"statement":"…","signature":"…"}`, a credential statement's form on the wire.

Station checks it at its head of the list. Two checks are its own, and the rest is the core's
`verify_host_lock(list, statement, signature, held_counter)`:

- Station: the statement's `host_id` is the path's, and it is a current host. The core asks neither.
- It is an `atem-host-lock-v1` statement of this list's account.
- The signer is a current manager with a P-256 `auth_key`, and the signature verifies. The core
  refuses any other signer, and every signer while the list is frozen.
- `counter` is one above the stored statement's, or 1 when there is none.

`200 {"counter":<n>}`. The stored bytes sent again are `200` too, so a retry is safe.

| Status | `code` | When |
|---|---|---|
| 400 | `invalid_lock` | Malformed, or another account's or another host's statement |
| 403 | `lock_refused` | The signer isn't a current P-256 manager, the signature doesn't verify, or the list is frozen |
| 404 | `host_not_found` | `host_id` isn't a current host |
| 409 | `lock_conflict` | The counter isn't one above the stored one. The reply also carries `"lock"`, the stored statement, so the app signs the next one |
| 503 | `lock_unavailable` | Storage unavailable. Retry |

Common to every call here: 401 `account_login_required`, 403 `insufficient_scope`,
404 `recovery_record_not_found`.

**Read.** `GET /logs/{genesis_hash}/hosts/{host_id}/lock`

`200 {"lock":{"statement":"…","signature":"…"}}`, or `{"lock":null}` when the host has none. The
apps read it to show a host's automatic-unlock switch.

**To the host.** `GET /api/cred/v1/device` answers the same `lock` member beside `directory` and
`grants`, `null` when there is none.

**A removed host.** Station keeps the statement when the host is removed, and takes no new one
until the host id is a current host again. A host id's counter never goes back, so a host that is
paired again continues from it. A lock left on the host id is cleared at pairing (section 4).

## 2. The network check

**What Station records.** When a custodian reports an unlock (section 3), Station records the
network of the host's link at that moment. The network is the public IPv4 address, or the IPv6 /64,
that the host's Station link comes from. Station stores a keyed hash of it, not the address.

**A second copy.** When a link proves to be a host while an earlier link of that host still
answers Station's ping, Station marks the host. An ordinary reconnect doesn't mark it: the earlier
link is gone or silent. The mark stays until Station stores a lock statement of the host that clears
`locked` after one that set it, which a manager signs only under the owner's confirmation. A
statement with `locked` clear after one with it clear can be routine (turning `auto` off), so it
leaves the mark.

**Read.** `GET /logs/{genesis_hash}/hosts/{host_id}/link`

```json
{"connected":true,"network":"same","copies":false,"lock":{"statement":"…","signature":"…"}}
```

| Member | Meaning |
|---|---|
| `connected` | The host has a link a channel opened now would reach, as in `GET /hosts/presence` |
| `network` | `same`: that link comes from the recorded network. `changed`: from another. `unknown`: no unlock was recorded for this host, it has no link, or Station can't tell the link's address |
| `copies` | `true` while the host is marked |
| `lock` | As the read in section 1, taken in the same step |

A custodian's app makes this read for each automatic unlock request, after it has the request from
the host.

- **Condition 2:** it gives `lock` to the core unchanged.
- **Condition 3** holds only when `connected` is `true`, `network` is `same` and `copies` is `false`.
- An error, or a reply the app can't read, is "can't be checked": the app asks a person.

`404 host_not_found` when `host_id` isn't a current host. `503 link_unavailable` when Station can't
read its relay state.

**`copies` in presence.** `GET /hosts/presence` answers `"copies":[<host id>, …]` beside
`connected`: the marked hosts. An app that sees a host there, or reads `copies` as `true` in the
link read, signs `locked` set for it unless the newest statement already has it, as Atem's document
says, and shows why. The owner's next unlock of that host signs `locked` clear, which ends the mark.

## 3. Reporting an unlock

After the host accepts a grant, by a person or automatic, the custodian that signed it tells
Station.

`POST /logs/{genesis_hash}/hosts/{host_id}/custody/{device_id}/unlocked`, with no body and the
custody read's two headers:

- `Astation-Custody-Challenge`: a fresh challenge from `POST /logs/{genesis_hash}/custody/challenges`
- `Astation-Custody-Signature`: by the custodian's `auth_key` (routine, no confirmation) over

```
enc(["astation-host-unlocked-v1", jcs({"challenge", "device_id", "genesis_hash", "host_id"})])
```

Everything else is the custody read's: the challenge is for this device, lasts 60 s and is spent by
the call that presents it.

`204`: Station recorded the network of the host's link.

| Status | `code` | When |
|---|---|---|
| 400 | `invalid_custody_request` | Malformed path or header |
| 403 | `custody_read_refused` | The challenge is unknown, used, expired or another device's; the device isn't a custodian at the head; the signature doesn't verify |
| 404 | `host_not_found` | `host_id` isn't a current host |
| 409 | `host_not_connected` | The host has no link now, or Station can't tell its address. Nothing is recorded |
| 503 | `link_unavailable` | Storage or relay state unavailable. Retry |

A signed report, and not the account login alone, is what moves the recorded network. Someone with
the login and no manager device can't point the check at another network.

A report that fails changes nothing: the next automatic unlock finds `unknown` or `changed` and
asks a person.

## 4. At pairing

Decided by the owner, 2026-12-24, on Atem's suggestion (Agora-Build/Atem #320). The manager that
approves a pairing does two more things under that approval:

- **It reports the unlock** (section 3) once the host's link is up. The host is unlocked then, on
  the network where the owner just paired it, so its first restart can be unlocked by itself.
  Without the report, `network` would be `unknown` and that restart would always ask a person.
- **It clears a lock left on the host id.** When the stored statement of that host id has `locked`
  set, the manager signs `locked` clear with `auto` unchanged and the next counter, and stores it.
  The pairing is the owner's fresh confirmation, which is what clearing a lock asks for. A mark of
  a second copy ends with it (section 2).

## What Station learns

The lock statements, each host's keyed network hash and the time of its last reported unlock, and
the mark. It can't make a lock statement, and it can't unlock a host. A Station that lies about the
network or the mark can let condition 3 pass. Conditions 1, 2, 4 and 5 don't rest on its word,
except that it can hold back a newer lock statement from a custodian that hasn't seen it.

## Agreed with Atem

Atem's answers of 2026-12-24 (Agora-Build/Atem #320):

1. **The core's check** is `verify_host_lock(list, statement, signature, held_counter)`, as
   published in `atem-client-sdk-6b20a853ff72`. It gives back `account`, `signer`, `host_id`,
   `counter`, `locked`, `auto` and `time`, takes only a current manager as the signer, and checks
   the counter itself. Station compares `host_id` with the path and checks that it is a current
   host.
2. **A statement whose signer was later removed** reads as "can't be checked" to a custodian.
   Automatic unlock asks a person, and that person's approval signs a new statement with the same
   flags and the next counter, under the same confirmation.
3. **A host still applies a lock from such a signer.** A statement with `locked` set or `auto` clear
   takes effect on the host when its signer is a current manager, or was one at an earlier entry of
   the host's committed list. It only takes access away. A statement that gives access back needs
   a current manager. This is the host's rule: nothing changes for Station or the apps.
4. **The label `astation-host-unlocked-v1`** is Astation's. The core reserves the string and never
   signs or reads it, as with `astation-custody-read-v1`.
