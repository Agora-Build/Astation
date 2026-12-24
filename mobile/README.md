# Astation Mobile

Flutter presentation for iOS/iPadOS and Android phones, tablets and folding or
dual-screen windows. The approved design is in
[`designs/mobile-app.md`](../designs/mobile-app.md) and
[`designs/mobile-ui`](../designs/mobile-ui/mobile-ui.md).

## Current state

The foundation includes the approved welcome, Chats / Agents / Account, approval
stack and exact-rule confirmation, formatted replies, per-agent drafts,
conversation switching, approved-profile selection, activity/receipt UI and
responsive panes using actual window/display features. The mobile card has a
phone icon. No terminal is exposed on mobile.

**Account → Devices and Security** holds everything about devices, encryption
and recovery on one page with four tabs: **Devices**, **Encryption**,
**Recovery** and **This Phone**. Paired hosts stay on Account. When a device
asks to be a manager, Account shows "1 needs you" beside the row and the
request shows at the top of **Devices**. The Station checks sit at the bottom
of **This Phone** until Projects replaces them.

Both native projects load the same verified Atem SDK revision used by the Mac.
iOS links `native-remote` (including its existing R9 adapter); Android links the
published Kotlin/UniFFI wrapper and JNI libraries. Native browser-opening and
development environment persistence are implemented. Native method/event
channels are reserved for validated presentation data and typed intents.
Tokens, private keys and protected checkpoints must never cross into Dart.

The native bridges implement public-client browser login using the confirmed
[Portal #30 contract](https://github.com/Agora-Build/Portal/issues/30#issuecomment-6715527724).
iOS reuses `AccountOIDCClient` and `AccountTokenProvider` from `native-remote`
with `ASWebAuthenticationSession` and device-only Keychain storage. Android uses
AppAuth's system browser, verifies ES256 tokens against same-issuer JWKS, and
encrypts refresh credentials with an AndroidKeyStore AES-GCM key. Both use
PKCE S256, state/nonce and exact registered callbacks, serialize refresh rotation,
persist a pending marker before consuming a refresh token, and fence late replies
after sign-out/environment changes. Access tokens remain in native memory.

To manage another account's hosts, open **Account → Switch account**. From the
sign-in screen, tap **Use another account**. Choose the account in the browser,
then check the last five characters of its ID on the phone's Account screen.
Each account keeps its own device list and saved chats. Cancelling in Auth’s
chooser before switching keeps the current account. If Auth has already signed
out the previous account, sign in again to continue.

In a dev build, enrolled managers can open **Account → Integrations** to review
the integrations they own on the selected Station. Expand a row to see the
requested permissions, expiry and integration ID. A Station-only sign-in shows
**Continue to Agora.Build** to request Portal access for that account and the
selected Station in one browser consent.

For an approved integration, the same row shows the operations, Atem hosts,
sessions, projects and expiration from the signed device list. These details
appear when the phone verifies a current grant matching the integration's key.

For an integration awaiting approval, tap **Review access**, choose its Atem
hosts, and optionally restrict it to session IDs or project hashes. View and
prompt access can also include annotated mark tasks. **Review proposed access**
shows the operations, hosts, restrictions, expiration and signing-key fingerprint
from the Station's draft. Both phones check the proposed entry against the
current signed device list and Portal policy.

On either phone, tap **Approve on this phone** and confirm with Face ID,
Touch ID or your device credential. The phone saves the signed grant, publishes
it to the selected Station, verifies its inclusion in the device list, and sends
the service key fingerprint to Portal. If a reply is lost, reopen **Integrations** and choose
**Continue saved approval** to finish the same grant.

For an independent SDK holder on the configured test Station, create an
integration that requests only `agent.view`. Tap **Review SDK key**, paste the
holder's R9 public signing key, and choose the hosts and any session or project
restrictions. Compare the displayed SHA-256 fingerprint with the holder's copy
before approving. The holder keeps the private key and answers its own verifier
challenges.

When Portal extends an integration, tap **Renew access** to compare the old and
new expiration. The hosts, sessions, projects and operations come from the
existing signed grant. To narrow access, tap **Restrict sessions** and enter
the session IDs to keep. Review the change and confirm it on the phone. If
the Station reply is lost, **Finish signed change** resumes the original
signature. Both changes take effect on the account's signed device list.

After Portal marks an integration as revoking or revoked, open it under
**Account → Integrations**. Tap **Remove revoked access** and confirm on the
phone. Astation matches the service key to the signed device list before
removal. If the reply is lost, refresh Integrations. When the signed list
confirms removal, the integration shows **Access removed from this device
list**. Keep the integration expanded while it says **revoking**. Astation
checks Portal automatically and shows **revoked** when Station cleanup
finishes. **Revoked · waiting for host confirmation** means a host still owes
confirmation. If the checks stop, refresh Integrations. If the signed removal
itself is still pending, tap **Remove revoked access** to retry the saved
signature.

If a Station was removed while its hosts were offline, **Account → Integrations**
shows the integration name and the removed Station under **Awaiting host
confirmation**. Refresh Integrations to check whether Portal still lists it.

For a delegated grant, set `ASTATION_ENROLLMENT_TEST_STATION` to the exact
HTTPS Station origin when launching the iPhone dev app or building the Android
debug app. Review the listed hosts, servers, service keys and device processes
before confirming. Each previously reviewed Station must be reachable and
authorized on the phone. Ordinary view and prompt grants use the standard
device confirmation. Live grouped consent and approval on physical phones still
need verification.

**Dev builds** expose first-manager setup on Android and iOS. On a physical
iPhone, build with `flutter build ios --profile`, install the provisioned
`build/ios/iphoneos/Runner.app`, and open Astation from its Home Screen.
The Profile build compiles Dart ahead of time for a standalone launch.
Select the development environment, sign in, open **Set up access**, and
choose to create a device list on the phone. Station verifies the phone's room
key and returns its data account. Confirm the signed device list, then approve
the encrypted backup of its account data key. The phone reads the backup from
Station and opens it with the Recovery Kit before showing the kit to save.
Choose **Save to Files** on iPhone or **Save to file** on Android to export
the complete kit as a text file. Keep a copy you can reach if the phone is
lost, then tap **I saved the kit** to finish setup. Canceling the file picker
returns to the kit. Once setup is saved, tap **Pair an Atem** to connect the
first host. You can also open pairing later from Chats or Agents.
Later, use **Account → Devices and Security → Recovery → Show Recovery Kit** on the phone that created the list
or restored it from that kit. Confirm with the phone's device authentication.
The app checks the current signed device list and the encrypted backup before
showing the kit again. If another manager has added an account data key, the
phone checks that the backup still contains each key it retained. A new trusted
device receives the full current set.

On a manager phone, **Account → Devices and Security → Encryption** shows where the account data key stands: on,
rotating to a new key (with how many hosts are on it), rotation due, waiting
for every account key, or why a rotation stopped. On the **Recovery** tab, tap **Show encryption recovery key** and confirm
with your device credential to see the current `AEK1` key or save it to a file.
The Mac can import this key to recover encrypted Atem data. After the key
changes, Account shows **Save new key** beside Devices and Security until you show it again. The
separate **Show Recovery Kit** action recovers the signed device list.

The key changes on its own, with no prompt, after a manager removes a device or
a host, or takes manager access away. A manager phone does this right after the
removal, and any manager that finds a change due finishes it. To change it
yourself, tap **Change** beside **Change the key** on the Encryption tab and
confirm with your device credential; the button shows while no change is in
progress. While Astation is
open, a manager phone also answers a host that asks for the current key, with
no notification.
If setup is interrupted at the first device confirmation, **Continue setup**
reopens the same proposed device list and asks for confirmation again. Once
signed, a retry submits the saved entry. The list's first account data key is
on from the start.
Creating a new list gives it its own hosts. To join an existing list on iOS
or Android, sign in to its Agora.Build account, select the same Station, and
open **Set up access**. Scan the QR on a trusted manager, request the displayed
access, and compare the safety codes. If the app closes, reopen setup to check
the saved request. After approval, open **Agents** to choose a paired host.
If the invitation closes while the phone is waiting, choose **Clear request and
return to setup** on iPhone or **Cancel setup** on Android. If the manager
already approved this phone, it is listed under **Devices and Security → Devices**.
If a fresh invitation receives a device ID already used on the list, the
manager can close that invitation immediately. A fresh invitation to the
same ID cannot deliver keys missed after an earlier approval expired.

On a managing iPhone or Android phone, open **Account → Devices and Security** and tap **Add a device**. Choose view
or view and control, show the setup QR to the other device, compare the two
safety codes, then confirm with your device credential. If the QR
expires while an approval is pending, the manager can check the device list
and retry the exact signed approval. The QR expires for key delivery at its
original deadline.

To change an enrolled native device's access, open **Account → Devices and Security** and tap
the device. Match its ID to the one under **This Phone** on the other device. Turn
**Control agents** on to let it send prompts and answer agent approvals, or off
to return it to viewing agents. Confirm the change on the managing phone.
Refresh Account on the other device to read its new permissions.

Turning **Manage devices and account access** on offers that device manager
access. Confirm on the managing phone, then on the other device open **Account → Devices and Security**,
tap **Accept manager access** and accept within five minutes. Keep the offer screen open
until it says **Manager added**. Until the offer ends, the device's row says it's
waiting to be accepted and this phone makes no other device-list change;
**Withdraw offer** ends it. Turning the switch off
removes manager access after you confirm.

A phone that becomes a manager takes the account keys by itself: on the manager
access screen right after it asked or accepted, and otherwise when Astation is
opened and every ten seconds while it is in front. Until the keys arrive,
**Devices and Security** says the phone is waiting for them. Another manager
sends them when it approves, and again when its **Review Manager Requests**
opens. The first time, outside that screen, the phone asks for Face ID, a
fingerprint or the passcode by itself, once each time the app is opened.
To revoke the device's access entirely, tap the device, choose **Remove device**
and confirm on the managing phone. Each Atem enforces removal when it
receives the updated signed list.

To remove a paired Atem, open the menu beside it under **Account → Paired
hosts**, choose **Remove host** and confirm on the phone. The signed removal
ends that host's current membership in every messaging project. Pairing it
again requires a fresh verification and new project grants.

During a manager's verifier check, open **Account → Devices and Security → This Phone → Device compatibility** on
the enrolled phone. Its displayed device ID, slot `phone` and SDK process ID
identify the row to review on the managing device. Keep the screen open to
answer the manager's requests through the selected Station. The count advances
when the phone verifies Station's receipt for its signed report. Locking the
phone or leaving the app pauses the check; it reopens on return with the same
process ID. A failed open or poll shows its reason and retries every few
seconds. Closing the screen ends the check. Reopen it after the device list or
account changes.

On a managing phone, open **Account → Devices and Security → This Phone**. Under **Station**, tap
**Review Station servers**.
Check the server names and any removals, then approve the list with your
device credential. The phone checks the selected Station and the signed
device list again before saving. An offline server stays in the review.

In the same list, open **Review device processes** to record which
processes use a device or service key. Choose the member and enter the slot
and process ID for each copy, including offline copies. The manager fills
in its own phone process. Review any removed rows, then tap **Approve list**
and confirm with your device credential. Each process still needs to answer
a live compatibility check before a change that requires its support.

After approving the Station servers and the member's processes, tap **Check
live** beside that member. Each reviewed slot shows **Answered** or **No
reply** for this check. The managing phone can answer for its own process.
If a different process answers for a slot, open the member to review the
reported IDs, confirm the correct roster, and run a fresh check. Closing
the page cancels a pending check.

In the same list, **Check paired hosts** opens a temporary
authenticated channel to each Atem on your signed device list. After device
confirmation, the phone shows the verifier version and supported actions
each host reported. Hosts without a current report remain in the list.

On a managing iPhone or Android, open **Account → Devices and Security → This Phone → Host sending access**.
Each host shows its signed project memberships and whether it has a messaging peer.
Tap **Check messaging setting** to ask that host whether messaging is on, off, or paused.
Older hosts can advertise messaging without reporting their setting.

Choose **Revoke** on a host to cancel queued work from it. You can also request an
interruption of its running work. **Readmit** allows future messages under
the host's project grants. The list includes removed hosts with a retained
sending status. Review the change and confirm with your device credential.
If the connection drops after confirmation, reopen **Host sending access**.
Under **Previously confirmed change**, tap **Finish**. The phone checks the
device list and retries the original signed entry if Station still needs it.
This also works for a confirmed messaging key.

To replace an enrolled host's messaging key, tap **Rotate messaging key**.
Choose **Allow messages in transit** to let Atem accept mail for the current
key for up to 24 hours. Choose **Retire the current key immediately** if that
key is compromised. Review the host and both key IDs on the phone. If an older
key still has a delivery window, the confirmation names the key whose window
will close. After a lost connection, reopening the action asks the host for
the same pending key. A signed change can be completed with **Finish**.

This action requires fresh compatibility reports from the paired hosts,
reviewed device processes, Station replicas, and any services whose keys a
Station holds. Each previously reviewed Station needs its own authorized
connection. On either phone, open **Account → Devices and Security → This Phone → Review Station servers** and
tap the other Station's address to sign in for its compatibility checks. Use
the same Agora.Build account. The app keeps its selected Station. The phone
protects the additional grant with iOS Keychain or Android Keystore and
clears it on sign-out. A service
whose grant has expired can also require proof of
custody from the Portal.

To let agents on two machines exchange messages, first enable host sending on
each Atem and choose **Confirm messaging key** for each host in **Host sending
access**. Then open **Account → Devices and Security → This Phone → Messaging projects → Create project**.
Name the project, choose the hosts, and confirm the listed permissions. Both
hosts must be online with messaging enabled when you approve. Open an existing
project to remove hosts or permissions, or select **Remove project** to end its
grant. If the connection drops after confirmation, reopen **Messaging projects**
and tap **Retry** to finish the saved change. Physical phone verification is pending.

On a replacement iPhone or Android, sign in to the account that saved the list.
Open **Set up access → Restore from Recovery Kit** and enter the complete kit.
Keep an Atem host from that list online so it can confirm the current signed
head. Approve adding the phone to the original list with your device credentials.
On an existing phone manager, open **Chats** or **Account** and refresh the
device list. Under **Device recovery request**, compare the device ID with the
one on the replacement and review the requested roles. Choose **Approve** or
**Decline** and confirm with the device credential. If the connection drops,
retry the same decision. On the replacement, use **Continue setup** to check
for approval or the SDK's 24-hour recovery decision. After activation, open **Agents** to reach hosts on
that list. The phone opens the current keys with the kit by itself, and then a
recovered phone can pair hosts as any manager does.

If a manager requests consent to bind or transfer a device list, its current
room or account owner can sign in and open **Account → Station → Review
ownership request**. Check the proposed owner, device list and Station, then
confirm on the phone. Station reports when it has recorded consent.

On a new phone-managed list, tap **Pair an Atem** in Chats or Agents. If
setup is still pending, **Agents → Continue setup** reopens it. If the host uses
a different Station, run the `atem config set astation_relay_url` command
shown on the phone. It includes the selected Station's exact URL, including
any custom port. Run `atem pair` on the host and enter its pairing code on
the phone. Compare the separate safety code on both devices and confirm on
each, then finish confirmation in Atem; on iPhone, tap **Done**. Agents reads
paired hosts from the verified device list.
Choose the paired host and tap **New agent** to select a launch profile and
workspace. Later, run `atem cred unlock` on the host and approve its request on the
phone. Reopening the app reconnects the home manager to its Station.

While the app is open, the phone is an unlock custodian for its account's
hosts. It checks the Station for unlock requests every 5 seconds, backing off
to once a minute while the Station fails; there is no push yet, so a phone in
the background doesn't answer. A host linked to the phone sends its request on
that link. For any other host, the phone opens its own channel to fetch the
request after one confirmation that covers its unlock channels for five
minutes; declining leaves the unlock to the other custodians. Requests appear
at the top of **Chats**, one at a time, with the host, request time, when the
key was made, this phone's last release and the boot ID. **Approve** asks for
Face ID, the passcode or the Android device credential for that exact grant;
a copy older than 7 days then needs **Release Old Key**. **Deny** refuses.
**Deny and Revoke** also removes the host from the account after its own
confirmation, and a removal that doesn't finish offers **Retry** and **Cancel
Removal**. Leaving the app closes open requests unanswered.
While the app is open, a verified host can ask it for the selected Station,
including a custom Station. The phone checks its saved pairing and signed
device list, sends the endpoint on that connection, and verifies the host's
receipt.

On an enrolled iPhone or Android home manager, open **Agents → View agents**, confirm the connection,
and choose a running agent to read its chat. The chat opens at the latest reply
and follows new output. Scroll up to read earlier messages in place, or tap
**Load earlier messages** when the host retains more history. Scroll to the
bottom to follow replies again. Reading leaves the current controller
in place. With control access on either phone, type a prompt and tap **Send**. If another
controller holds the session, the phone asks before taking over. To hand control
to another device while keeping the chat open, tap **Conversation details → Release control**.
To control a running agent before sending a message, open **Conversation details → Request control**.
Atem grants the request when the controller is free. If another device holds it,
you can keep reading or ask that device to release control. If the link
drops while a chat is open, tap **Reconnect to chat**. After verifying the same
host and agent process, the app reopens its history and keeps your unsent draft.
Leaving the app closes the host connection. Coming back reconnects the host
chosen in Agents, else the last one connected, else the newest chat's, passing
over any host Station doesn't reach. After restarting the app or switching hosts,
open **Chats → Latest chats** and tap a conversation to reconnect. A saved chat
whose host isn't open shows the host's status (Available, Disconnected, Offline);
an Offline host's chat can't reconnect until the host is back. A long press opens
the conversation switcher.
Each phone keeps up to 32 opened conversations in protected storage for the
enrolled device and Station. The list uses the last activity reported by each
host. Reopening a chat verifies the same host, session and process and reads its
messages again. A removed host or replaced agent drops out of the saved list.
The phone checks outstanding requests
using their saved IDs. Open **Conversation details → Activity & request
status** to see recent receipts from this phone.

When an agent is working or waiting and this phone holds control, tap
**Interrupt response** beside **Send**. The chat stays open. Activity shows
the host's receipt, including whether it observed the interruption.
To end the agent process, open **Conversation details → Stop agent**, check the
agent and host, and confirm. The phone must already hold control of that
process. A delayed answer is checked using the original stop request ID.

With a host connected, open **Chats → Needs your approval → Review request**.
On hosts that advertise `approval.seen`, this tap tells Atem which request
you saw. Tapping the request in chat or opening its rule or denial dialog
also counts. The request stays pending until answered, closed or expired.
Choose **Allow once**, **Deny**, or an exact **Always allow** rule offered by the
agent. Open the agent's details to revoke a session rule. Decisions require
control permission and leave the current chat controller in place. If the
connection drops after a decision, the phone checks its saved receipt on reconnect.

Open **Agents → New agent** to see the profiles that Atem approves for this
phone. Refresh the list after changing the host configuration. On a host and
phone SDK that support `host.workspaces`, choose a profile and a ready recorded workspace, or tap **Browse folders**
to choose an existing directory on the host. Open a root, choose a subfolder
and tap **Use this folder**, then **Create agent**. Ready workspaces appear
in order of last use. For a longer list, tap **Choose saved workspace** and
search by folder or root. If Atem lists only the first 256 subfolders, enter
the exact name in **Open a subfolder by name**. The phone asks Atem to open
that directory before offering **Use this folder**. When browsing identifies a saved workspace, the
phone launches it by its host-issued ID even if it fell outside the recent list.
The phone waits when Atem needs to read a folder's project on first use. Each
retry keeps the selected profile, workspace, launch ID and original expiry.
Keep the sheet open to enter chat when Atem confirms the launch. If the receipt arrives before the
agent appears, the phone refreshes the host's agent list and waits for the
same session and process. If the host reconnects or the signed device list changes before launch,
choose the profile and workspace again. If Atem refuses a launch because it is
busy, the selection is forbidden, or the request is invalid, tap **Choose
profile and workspace again** to refresh both lists. A new request starts
when you tap **Create agent**. A pending launch is checked by its original
request ID. Closing the sheet leaves the agent accessible from
**Agents** once it starts. Both native clients correlate listings and folder
replies with the original request on the authenticated host connection.
The iPhone simulator and Android emulator each launched by folder and by saved
workspace ID in the [Stage 1 workspace test](https://github.com/Agora-Build/Atem/issues/120#issuecomment-7495418970).
With the published SDK, each also created its own first-manager list, paired a
Linux Atem through a PostgreSQL-backed Station, launched a scripted agent in
`sample-project` and received its reply in chat. These runs used disposable
accounts. The physical Mac-off test needs a phone that can reach both dev Auth
for sign-in and its selected Station for pairing and chat.
[iPhone run](https://github.com/Agora-Build/Astation/issues/73#issuecomment-7510160882) · [Android run](https://github.com/Agora-Build/Astation/issues/73#issuecomment-7510664927)

On iPhone or Android, reconnect to the same host and open **Agents → New agent → Check
pending launch** to recover a saved launch. The phone checks its original
request ID. Once the host confirms the session and running process, the sheet
opens its chat. Each phone protects its launch journal with device storage and
scopes it to the signed-in account, device list, Station and host pairing.

On the iPhone, tap **Open tasks** on the device-enrollment screen, choose the
verified host, and tap **Send a task** to select a running agent. Android has no
task screen. Hosts advertising
`host.routes` supply the approved routes for that session and process. Enter a
message and send it. To check delivery after a disconnect, reconnect to the
same host and choose the original ID in **Recent tasks**. You can also enter
the original task ID to read its status and saved reply.

If an agent stops before reporting a task's result, open the iPhone's task
screen, choose the host, and open **Unknown outcomes**. Select a task to see its
session, sender and the reason Atem needs a decision. On a designated dev
host, check what happened and choose **Mark failed** with an explanation or
**Mark done** with the published memory or vault result snapshot. Confirm once.
If the receipt is missing, reconnect to the same host and check the list again.
As on the Mac, resolution uses the built-in dev Station and the exact
`ASTATION_OUTCOME_TEST_HOST`, set in the iPhone dev app's launch environment. A control connection to
another host advertising `host.alerts` can still read its outcomes.

**Account → Devices and Security → This Phone** shows the name this phone gives Station and new
device-list entries; the Mac's host list reads "Paired on" with it. Tap the
pencil to rename the phone; an empty name restores the phone's own. The
phone's own name is the one set in Android's settings, else its model. iOS
answers an app's request for the real name ("Hai's Wraith") only with Apple's
`com.apple.developer.device-information.user-assigned-device-name`
entitlement, which a release build needs. Without it the iPhone shows its model,
such as "iPhone 16 Pro". A rename registers with Station again at once;
existing signed entries keep the name they were signed with.

## Toolchain and dependencies

- Flutter **3.47.9**, framework revision
  `c197ca5199e9ee5661e865596c9c07294dfab51c`; Dart 3.13.7.
- iOS **17+**, Xcode with an iOS SDK. Simulator execution needs an installed
  runtime; compiling a simulator app does not imply device/runtime testing.
- Android API **24+**, JDK **21**, the Android SDK and NDK requested by Flutter.
- Atem SDK **`2f132528d07a79679e0b0c4c91463a31aebedc7d`** on both platforms.
- Android native X25519/HPKE: Google Tink **1.24.0**, isolated behind the native
  key adapter and checked against the same published vector used on Apple.
- Commit `pubspec.lock`. Local IBM Plex font assets use OFL 1.1; their license
  and source hashes are in `assets/fonts`. The Vox mark is the existing official
  Vox favicon, not a replacement logo.

From the repository root, install the required immutable packages:

```sh
python3 scripts/check-atem-client-apple.py --install
python3 scripts/check-atem-client-android.py --install
```

The scripts consume GitHub build artifacts; they never edit or build an Atem
checkout. Android additionally verifies all three ABIs and 16 KiB page alignment.
They refuse an already-installed package that differs from the verified source.

## Verify and build

With Flutter on `PATH`, from `mobile/`:

```sh
flutter pub get --enforce-lockfile
dart format --output=none --set-exit-if-changed lib test tool integration_test
flutter analyze
flutter test
flutter build apk --debug
flutter build ios --simulator --debug --no-codesign
cd android && ./gradlew :app:testDebugUnitTest :app:lintDebug
```

On Truck, Flutter is at `/Users/brent/Dev/flutter/bin/flutter`. Use JDK 21
for the Android build. The debug APK is
`build/app/outputs/flutter-apk/app-debug.apk`; the simulator app is
`build/ios/iphonesimulator/Runner.app`. The iPhone Profile build uses Apple
Development signing and a provisioning profile covering the test device.
Public distribution and physical home-manager acceptance are pending.

Builds and tests verified locally on 2026-11-03:

- Android debug APK with the actual published SDK/JNA libraries.
- iOS simulator app linking the existing Swift R9 package and supplied library.
- 35 Dart unit/widget tests: account/process isolation, exact rule matching,
  takeover fencing, double-submit prevention, sign-out during a pending send,
  drafts, role/background gates, rich Markdown without remote image fetches,
  and phone/tablet/vertical/horizontal hinge layouts at normal/large text sizes.
- Seven Python SDK artifact/integrity checks.

The mobile workflow runs analysis/tests and both platform builds on pull requests
that affect these modules. PR #72's analysis, iOS, relay and web checks passed.
macOS and Android CI attempts stopped on upstream GitHub artifact HTTP 504s;
equivalent local builds/tests passed. The exact merge-time evidence and limitation
are recorded in [PR #72](https://github.com/Agora-Build/Astation/pull/72#issuecomment-6719718158).

## Review the interface

```sh
flutter run -t tool/preview/main_preview.dart
flutter test tool/capture_previews_test.dart
```

The preview and Flutter tests share the in-memory gateway in
`test/support/preview_gateway.dart`. Preview sign-in enters **sample data only**,
with a persistent banner. It
does not send a prompt, launch an agent, enroll a device or open real approvals.
`lib/main.dart` imports only `NativeGateway`. Captured PNGs go to the ignored
repository `.build/mobile-preview/` directory. The HTML prototype remains useful
for design review through `atem serv files` and is separate from this runtime.

## Open a screen at launch

Development builds can open a screen at launch, so you can take a screenshot
without tapping. These are iOS Debug and Profile builds
(`ASTATION_DEV_PHONE_MANAGER`) and debuggable Android builds. Release builds
ignore the request. After sign-in, it only navigates to where the same taps
would go. It never starts setup, sends a request or answers an approval, and
never opens over another screen or sheet. An unknown target is ignored.

| Target | Opens |
| --- | --- |
| `chats`, `agents`, `account` | That tab |
| `trusted-devices` | **Account → Devices and Security**, on **Devices** |
| `paired-hosts` | **Account → Paired hosts**, expanded |
| `device-compatibility` | **Account → Devices and Security → This Phone**, scrolled to **Device compatibility**. Tap it to open the screen, which answers verifier requests while open |
| `manager-setup` | The **Device access** setup sheet on a phone not yet set up. On an enrolled phone, **Account → Devices and Security** scrolled to **Ask to be a manager**, or to the card that says the phone is waiting for the account keys |
| `custody` | **Chats**, scrolled to the unlock requests |

On Android the device list loads after sign-in, so a section waits for it, for
up to 20 seconds. If the section is still missing once the list has loaded, the
request is dropped. Picking a tab, signing out or switching account also drops
it. Android ignores the extra when the activity is recreated or reopened from
Recents.

On an iPhone:

```sh
xcrun devicectl device process launch --terminate-existing --device <id> \
  build.agora.astation.ios -- --astation-open account
xcrun devicectl device capture screenshot --device <id> --destination <file.png>
```

On Android, `-S` stops the running app first:

```sh
adb shell am start -S -n build.agora.astation.android/build.agora.astation_mobile.MainActivity \
  --es astation_open account
adb exec-out screencap -p > <file.png>
```

## Existing service contract

Reuse Auth's discovery/PKCE/token/refresh APIs and Portal's existing browser
account/consent flow. Use the exact selected Station as OAuth resource.
After native membership verification, use Station's existing R9 log/recovery
storage and `/api/remote/v1/channels` WebSocket, with SDK operations for registry,
chat, approvals, host profiles and receipts. Native member connections do not
borrow an integration service token or depend on the Mac being awake.

Every snapshot has bridge version `1`, a native security `context`, and a revision
that increases for the lifetime of the bridge, including environment changes.
Account/environment/identity changes retire the prior context and clear drafts
and selections. Host/process replacements use full typed targets. Native code
must revalidate the context, target, foreground state, membership, permission and
pending approval immediately before effects; Dart checks are presentation guards.
Durable request IDs, receipt recovery and lease lifecycle belong to the native
SDK adapter. The UI must never replay an uncertain command or launch.

## Dev mobile login acceptance

Auth's two public clients are live on dev. Their exact callbacks are:

| Client | Callback |
| --- | --- |
| `astation-ios` | `build.agora.astation.ios:/oauth/callback` |
| `astation-android` | `build.agora.astation.android:/oauth/callback` |

Use **Choose Station** before sign-in or **Account → Station → Change Station**
after sign-in. For a custom Station, enter its exact HTTPS origin from Portal,
including its registered port. Changing Station closes the active connections
and requires a fresh sign-in. Each environment remembers its own Station.

Dev uses issuer `https://auth.dev.agora.build`, the selected Station as its
resource (built-in `https://station-dev.agora.build`), and scopes
`openid profile offline_access astation.remote`. The Mac callback stays loopback.
Development builds select dev by default; release builds select production.
Production mobile client registration has not been verified by this work.

With an unlocked phone or booted simulator/emulator, run separately for each:

```sh
flutter test integration_test/dev_login_test.dart -d <device-id>
```

Complete the actual account login and app confirmation in the system browser.
The native test validates the callback, exchanges the code, forces one serialized
refresh, requires a new refresh token with unchanged `auth_time`, and sends the
access token to Station's authenticated membership-log endpoint. A missing log
returns the expected `404 recovery_record_not_found` after the account gate.
Only redacted result flags are printed. The test does not create a membership
log, enroll the phone, or claim that an R9 channel/agent operation succeeded.
The full member channel check remains a separate gate after native enrollment.

The `verifyLogin` method exists only in development builds and returns no tokens.
It intentionally consumes one refresh token; a lost refresh reply requires a
new sign-in rather than reusing a token Auth may already have rotated.

Android also has an account-free device regression test for the browser callback:

```sh
cd android
./gradlew -Ptarget=lib/main.dart :app:connectedDebugAndroidTest
```

It sends a synthetic callback with Chrome's `NEW_TASK | CLEAR_TOP` flags through
the real redirect activity and checks that AppAuth reuses its pending activity.
Keep the main activity's default task affinity: an empty affinity sends the
callback into another task and loses the pending login. After changing affinity,
close the old app task before testing; an existing task retains its old affinity.
The Gradle project keeps test APKs installed after connected tests so cleanup
does not erase a developer's saved sign-in. The tests remove only their own
synthetic identity records and keys. Flutter's separate live-login harness has
its own application lifecycle; use a disposable device for that acceptance run.

### Delegated protocol device checks

The same connected-test job runs `MobileDelegatedProtocolTest` against the
published Android JNI library. It covers all 27 Station call goldens, 124 invalid
messages, both 256 KiB boundary messages, the 12 stale-reply correlation groups,
and the six ACK scenarios (deadline, durable restart/replicas, per-effect,
Portal refusals, reasons and manager re-signing). Fixture inputs are the exact
packaged bytes, verified against the SDK artifact and the Station's committed
copies by `scripts/check-atem-client-android.py --install`. They are included
only in the instrumentation APK, under `delegated/`.

To run just these checks on a disposable unlocked emulator:

```sh
cd android
./gradlew -Ptarget=lib/main.dart \
  -Pandroid.testInstrumentationRunnerArguments.class=build.agora.astation_mobile.MobileDelegatedProtocolTest \
  :app:connectedDebugAndroidTest
```

The tests need no account or private keys. They execute the actual shared
readers, builders, correlation helper and ACK ledger, including serialization
and restoration at the commit boundary. They do not establish live Portal
database effects, authenticated transport, complete verifier inventory or the
VII.A/VII.B joint checks, and they do not enable delegated signing/execution.
