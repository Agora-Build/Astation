# Manager offers: a manager selects the device

[Astation #327](https://github.com/Agora-Build/Astation/issues/327) adds a manager to
an account in two ways. In the first, the device asks with a six-digit code
([requests](protocol/mobile-device-enrollment.md#request-manager-access-from-an-enrolled-device)).
In the second, described here, a current manager chooses one device on the same
account, and that device accepts on-device. Both end the same way: the manager
publishes `set_roles`, then the sealed handoff
([activation](protocol/mobile-device-enrollment.md#activating-a-promoted-manager)).

## Who offers, and to which device

Any current native manager can make an offer. On the Mac, open **Settings →
Devices and Security → Devices** and choose **Make Manager…** in the device's
menu. The window asks about that device, by name. Any active native member of the
signed list that doesn't hold `manage` can be offered. On a manager iPhone or Android phone, open
**Account → Devices and Security**, tap the device, choose **Manager** and tap **Save access**. That never grants `manage` directly. Saving another choice
for a manager removes `manage` after the owner confirms. A same-account device that isn't
on the list yet has no keys to bind. It first completes device verification
through **Add Phone or Tablet…** or **Add a device** (QR scan and safety
code), and then a manager offers to it.

## What an offer binds

`PUT /api/remote/v1/logs/{genesis}/manager-offers/{id}` stores `{body, sig}`:

```text
{station, account, genesis, head, id, manager, target, name, created, expires}
```

The body names the exact Station origin, the list's account and genesis, and the
reviewed head hash. The head fixes the target's keys and roles as the manager saw
them, because device IDs are never reused. It also holds 32 random bytes as `id`,
the offering manager and the target device IDs, and the manager's display name.
`created` and `expires` are Unix milliseconds, at most five minutes apart. The
manager's `auth_key` signs `enc(["astation-manager-offer-v1", JCS(body)])`. The
SHA-256 of that input, in lowercase hex, is the offer digest. Station refuses an
offer whose signer isn't a current native manager, whose target isn't an
active native non-manager, or whose head isn't current (`409
manager_offer_changed`). It keeps one open offer per device and at most 32
per list.

## How the target accepts

The target reads `GET manager-offers` while its Manager Access screen is open.
While the app is in front, a phone that doesn't manage also reads it whenever it
refreshes its device list (on opening the app, coming back to it, and pulling to
refresh). When an offer to it verifies, **Devices and Security → Devices** reads
"A manager offered this phone manager access." above **Accept manager access**. There is no push notice.
It refreshes its list and checks each offer against it: same Station, account,
genesis and head, a current manager signer, and its own device ID. It shows only
an offer that verifies: "{name} offers to make this phone a manager of your
account." **Accept** needs a fresh Face ID, fingerprint or device passcode. The device
signs `{offer: digest, signer: self, answer: {action: accept}}` with its enrolled key
over `enc(["astation-manager-offer-decision-v1", JCS(body)])`. **Decline** signs
`decline` without a prompt. A current manager withdraws with `cancel`. Station
records the first valid answer and refuses any other (`409`). Only the named
device's key can accept or decline. An agent's **Always allow** has no answer
here.

## Who signs the role, and when

The offering manager signs the `set_roles` entry when it makes the offer, under the
same owner confirmation. It keeps the entry in its protected checkpoint and never
sends it until it has verified the target's signed acceptance. The other choice was
to sign after acceptance. This one was picked because:

- One Touch ID covers the whole decision. The owner accepts on the phone, and the Mac
  finishes on its own, with no second prompt and no trip back.
- The entry chains to the offer's head, so the authority dies with the offer. A list
  change closes both, and no client can publish the role at a head the target never
  saw.
- Consent still comes before authority. Station never sees the entry, and the Mac
  publishes it only after the acceptance verifies.
- Flow (a)'s publication path does the rest: the same saved append, lost-reply retry
  and handoff.

The cost is that the offering manager holds a signed publication while the offer is
open, so it makes no other list change for those five minutes. Any such change would
end the offer anyway. **Withdraw Offer** ends it at once.

After a verified acceptance the manager saves `accepted` and appends the saved entry,
then seals the handoff as in flow (a). The target then takes the account keys by itself.

A manager phone works the same way. One Face ID, fingerprint or passcode with the
reason "Offer manager access to {device}." signs both the offer and the entry. Its
offer screen checks every three seconds while it is in front. Reopening the offer
from the device's row after a restart finishes an accepted offer without asking again.
While the offer is open, the phone's other device-list changes are refused and
**Devices** disables those controls.

After **Accept**, the target checks every three seconds while it is in front, on
iPhone and Android, until its role arrives or the offer ends. It then opens the
handoff.

## Expiry, cancellation and lost replies

- **Expiry.** Station's clock decides (`410 manager_offer_expired`). Neither retries nor
  answers extend it. Station keeps the receipt for five minutes after the deadline.
- **Lost replies.** Each side saves its signed object before sending it.
  `GET manager-offers/{id}` returns `{offer, decision}`, and an exact retry gets the
  same receipt.
- **The offering manager.** It saves `accepted` before the first append, so a lost
  append reply sends the same entry again. An offer that closed unaccepted is
  discarded; its entry was never sent. One whose append lost its place to another
  list change is discarded too, and the manager asks for a new offer. An offer
  Station never stored is sent again while it can still be answered.
- **Withdraw.** If a withdrawal loses to an acceptance, the acceptance stands and the
  manager finishes the promotion.

## Races with requests

Station refuses an offer to a device that has an open request (`409
manager_request_open`) and a request from a device with an open offer (`409
manager_offer_open`). Both checks run under the list's transaction lock, in
memory and in PostgreSQL. Any role published for either flow moves the head and
closes whatever else is open.

## Not built yet

- Push notices for an offer. The target sees one only while the app is in front.
- A manager phone finishes its accepted offer only from the offer screen.
  **Review Manager Requests** doesn't do it, as the Mac's manager window does.
- Physical runs on Truck with Wraith and an Android phone.
