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
of **This Phone**.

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

Enrolled managers can open **Account → Integrations** to review
the integrations they own on the selected Station. Expand a row to see the
requested permissions, expiry and integration ID. The phone's one sign-in covers
both the Station and Agora.Build's Portal, so nothing asks to sign in again.

For an approved integration, the same row shows the operations, Atem hosts,
sessions, groups and expiration from the signed device list. These details
appear when the phone verifies a current grant matching the integration's key.

For an integration awaiting approval, tap **Review access**, choose its Atem
hosts, and optionally restrict it to session IDs or group IDs. View and
prompt access can also include annotated mark tasks. **Review proposed access**
shows the operations, hosts, restrictions, expiration and signing-key fingerprint
from the Station's draft. Both phones check the proposed entry against the
current signed device list and Portal policy.

On either phone, tap **Approve on this phone** and confirm with Face ID,
Touch ID or your device credential. The phone saves the signed grant, publishes
it to the selected Station, verifies its inclusion in the device list, and sends
the service key fingerprint to Portal. If a reply is lost, reopen **Integrations** and choose
**Continue saved approval** to finish the same grant.

For an independent SDK holder on the test Station (`ASTATION_ENROLLMENT_TEST_STATION`,
its exact HTTPS origin, set when launching the iPhone dev app or building the
Android debug app), create an integration that requests only `agent.view`. Tap **Review SDK key**, paste the
holder's R9 public signing key, and choose the hosts and any session or group
restrictions. Compare the displayed SHA-256 fingerprint with the holder's copy
before approving. The holder keeps the private key and answers its own verifier
challenges.

When Portal extends an integration, tap **Renew access** to compare the old and
new expiration. The hosts, sessions, groups and operations come from the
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

For a grant that lets an integration start agents, send messages or notify,
the phone connects to the hosts you chose and checks that every host and every
other device on the account, and the Station, can read the change. It then asks
you to confirm, or names the device that hasn't answered. Ordinary view and prompt
grants use the standard device confirmation. Approval of a delegated grant on
physical phones still needs verification.

A phone can set up its account as the first manager. On a physical
iPhone, build with `flutter build ios --profile`, install the provisioned
`build/ios/iphoneos/Runner.app`, and open Astation from its Home Screen.
The Profile build compiles Dart ahead of time for a standalone launch.
Sign in, tap **Set up access**, and
choose **Start with this phone**. Station verifies the phone's room
key and returns its data account. Confirm the signed device list, then approve
the encrypted backup of its account data key. The phone reads the backup from
Station and opens it with the Recovery Kit before showing the kit to save.
Choose **Save to Files** on iPhone or **Save to file** on Android to export
the complete kit as a text file. Keep a copy you can reach if the phone is
lost, then tap **I saved the kit** to finish setup. Canceling the file picker
returns to the kit. Once setup is saved, tap **Pair host** to connect the
first host. You can also open pairing later from Chats or Agents.
Later, use **Account → Devices and Security → Recovery** and tap **Show** beside **Recovery Kit**, on the phone that
created the list or restored it from that kit. Confirm with the phone's device authentication.
The app checks the current signed device list and the encrypted backup before
showing the kit again. If another manager has added an account data key, the
phone checks that the backup still contains each key it retained. A new trusted
device receives the full current set.

On a manager phone, **Account → Devices and Security → Encryption** shows where the account data key stands: on,
rotating to a new key (with how many hosts are on it), rotation due, waiting
for every account key, or why a rotation stopped. On the **Recovery** tab, tap **Show** beside **Encryption recovery key** and confirm
with your device credential to see the current `AEK1` key or save it to a file.
The Mac can import this key to recover encrypted Atem data. After the key
changes, Account shows **Save new key** beside Devices and Security until you show it again. The
separate **Recovery Kit** recovers the signed device list.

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
signed, a retry submits the saved entry. If the Station refuses the list because
the account already has one or this one ended, the saved entry is dropped and
setup starts over. The list's first account data key is on from the start.
An account has one device list, so this works only for its first device. To add a
phone later, sign in to the same Agora.Build account, select the same Station, tap
**Set up access** and choose **Scan a setup code**. Scan the QR on a trusted manager,
request the displayed access, and compare the safety codes. If the app closes, reopen setup to check
the saved request. After approval, open **Agents** to choose a paired host.
If the setup code closes while the phone is waiting, choose **Clear request and
return to setup** on iPhone or **Cancel setup** on Android. If the manager
already approved this phone, it is listed under **Devices and Security → Devices**.
If a fresh invitation receives a device ID already used on the list, the
manager can close that invitation immediately. A fresh invitation to the
same ID cannot deliver keys missed after an earlier approval expired.

A phone that isn't a manager shows **This phone isn't a manager** at the top of
Account, with **Ask to be a manager**. It shows the groups in **Agents** to
read, and can start an agent in one. After a device or host is removed, a
group's repos can't be read there until the phone is a manager.

On a managing iPhone or Android phone, open **Account → Devices and Security** and tap **Add a device**. Choose view
or view and control, show the setup QR to the other device, compare the two
safety codes, then confirm with your device credential. If the QR
expires while an approval is pending, the manager can check the device list
and retry the exact signed approval. The QR expires for key delivery at its
original deadline.

To change an enrolled native device's access, open **Account → Devices and Security**,
tap the device, choose **View only** or **Can control agents** and tap **Save
access**. Confirm the change on the managing phone. Refresh Account on the other
device to read its new permissions. The line under a device's name says whether it
was online, or when it was last seen, when this phone last connected to Station.

Choosing **Manager** offers that device manager access. Confirm on the managing phone,
then on the other device open **Account → Devices and Security**,
tap **Accept manager access** and accept within five minutes. Keep the offer screen open
until it says **Manager added**. Until the offer ends, the device's row says it's
waiting to be accepted and this phone makes no other device-list change;
**Withdraw offer** ends it. Saving another choice for a manager
removes manager access after you confirm.

A phone that becomes a manager takes the account keys by itself: on the manager
access screen right after it asked or accepted, and otherwise when Astation is
opened and every ten seconds while it is in front. Until the keys arrive,
**Devices and Security** says the phone is waiting for them. Another manager
sends them by itself: when it approves, when Astation is opened on it, and
after each change to the device list. The first time, outside that screen, the
phone asks for Face ID, a fingerprint or the passcode by itself, once each time
the app is opened.
To revoke the device's access entirely, tap the device, choose **Remove device**,
then **Remove with Face ID** or **Remove with fingerprint**, and confirm on the managing phone. Each Atem enforces removal when it
receives the updated signed list.

To remove a paired Atem, open the menu beside it under **Account → Paired
hosts**, choose **Remove host** and confirm on the phone. The host leaves every
group, its own credentials, memory and vaults are deleted, and the account
key changes. To use it again, pair it again.

When another device saves a change, an enrolled phone confirms by itself that
its app can read it, from anywhere in Astation while the app is in front.

On a replacement iPhone or Android, sign in to the account that saved the list.
Tap **Set up access**, choose **Use your Recovery Kit** and enter the complete kit.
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

Setting up the first phone also records your Agora.Build account at Station as
the owner of your hosts, under the same Face ID or fingerprint that backs up the
key. Hosts can't message each other without it. If Station doesn't answer, setup
still finishes and the phone sends the signed request again by itself. If the
request expires first, **Account** shows **Finish setup**, which asks once more.

On a new phone-managed list, tap **Pair host** in Chats or Agents. If
setup is still pending, **Agents → Continue setup** reopens it. If the host uses
a different Station, run the `atem config set astation_relay_url` command
shown on the phone. It includes the selected Station's exact URL, including
any custom port. Run `atem pair` on the host and enter its pairing code on
the phone. Compare the separate safety code on both devices and confirm on
each, then finish confirmation in Atem; on iPhone, tap **Done**. Agents reads
paired hosts from the verified device list.
Choose the paired host and tap **New agent** to select a launch profile and
workspace. Later, run `atem cred unlock` on the host and approve its request on the
phone.

Opening Astation asks for Face ID, the passcode or the Android device credential
once, for all of the phone's hosts, and connects them by itself. That counts
while Astation is in front and for 15 minutes after it left, also when the phone
was locked meanwhile. The connections stay up for the first half minute away, as
long as iOS lets an app run, and during a real-time discussion. After that they
close, and a return connects again without asking. A phone that ended the app
meanwhile asks again. Signing out ends the confirmation. Changes of credentials
and unlock approvals ask every time.

While the app is open, the phone is an unlock custodian for its account's
hosts. It checks the Station for unlock requests every 5 seconds, backing off
to once a minute while the Station fails; there is no push yet, so a phone in
the background doesn't answer. A host linked to the phone sends its request on
that link. For any other host, the phone opens its own channel to fetch the
request, with nobody asked. That channel carries only the request and its
answer, and closes once the unlock ends or a person has to approve it. A host that
restarted is unlocked by itself when nothing changed. A host that waits for you
has a card under **Locked hosts** at the top of **Chats**. **Review** shows what
changed; approving asks for Face ID, the passcode or the Android device
credential for that exact grant, and a copy older than 7 days then needs
**Release Old Key**. **Deny** keeps the host locked, and may ask for the same
confirmation to reach the host. Leaving the app closes open
requests unanswered. A host's removal that didn't finish shows there too, with
**Retry** and **Cancel Removal**.

On a manager, **Account → Paired hosts** shows **Locked** or **Unlocked** after
each host's status, as the host last reported it, and the host's menu has **Lock
host**, **Unlock host**, **End now**, **Unlock automatically** and **Remove
host**. Locking a host, ending an unlock and turning automatic unlock off ask for
no device check; the others do. **Unlock host** answers a request that is open:
without one it says "Atem doesn’t support this yet." The app locks a host the
Station sees a second copy of, and keeps a lock made with `atem cred lock`, only
while it is in front.

While the app is open, a verified host can ask it for the selected Station,
including a custom Station. The phone checks its saved pairing and signed
device list, sends the endpoint on that connection, and verifies the host's
receipt.

On an enrolled iPhone or Android home manager, open **Agents → View agents**, confirm the connection,
and choose a running agent to read its chat. The chat opens at the latest reply
and follows new output. Scroll up to read older messages; they load by themselves
and what you are reading stays in place. **Retry** shows only when loading fails.
Scroll to the bottom to follow replies again. A thin line shows when one of
Claude Code's background commands or agents finished. A command run with `!` in
its terminal shows as in a terminal, with its output. Tap a web address to open it
in the browser. Reading leaves the current controller in place. With control access on either phone, type a prompt and tap **Send**. If another
controller holds the session, the phone asks before taking over. To hand control
to another device while keeping the chat open, tap **Conversation details → Release control**.
To control a running agent before sending a message, open **Conversation details → Request control**.
Atem grants the request when the controller is free. If another device holds it,
you can keep reading or ask that device to release control. If the link
drops while a chat is open, its messages stay, and the phone reconnects as soon
as Station reaches the host. If that fails twice, tap **Reconnect to chat**. After
verifying the same host and agent process, the app reopens its history and keeps
your unsent draft.
The phone keeps up to five hosts connected at once, and one Face ID, fingerprint
or passcode covers all of them. Opening a sixth closes the one used longest ago,
never the one whose chat is open. Leaving the app closes the connections. Opening
it again reconnects every host Station reaches, up to five: the one chosen in
Agents, then the last ones connected, the newest chats' and the rest. To reopen a
chat on any other host, tap it in **Chats → Latest chats**. A saved chat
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

When Claude or Codex asks you something, or Claude shows a plan, the list has
its first line and **Open Chat**, and the card is at the end of the chat. Tap a
choice, or **Something else…** for your own words, then **Send** once every
question has an answer, or **Don’t Answer**. For a plan, choose **Go Ahead**, or
**Change It…** and write what should be different. What you chose and typed
stays in the phone's memory while the card is open. Afterwards the chat shows
the answer on every device, also one given in the terminal where the host tells
it.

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
The phone waits when Atem needs to read a folder's repo on first use. Each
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

An agent's chat has a **Tasks** page on both phones. A phone with control access
sends a task there, with a deadline of 1, 4 or 24 hours. A phone that manages
the account shows all of the agent's tasks, whoever sent them; one that only has
control shows those it sent since the app started. Each task shows its status:
**Stop** cancels one that hasn't finished, and a finished one can be sent again
or deleted, which only hides it on this phone. The agent's answer is in its chat.
Phones save no task text: a task's words are shown when this phone sent it since
the app started, or when the chat has them.

Before a task goes from the box, the Station's AI reads it
(`task_check.dart`). If its goal or its result is missing, or if it belongs in
the chat, a card above the box asks, with texts ready to use, and **Send Anyway**
sends it as it is. Leaving the Tasks page before the answer sends nothing. Without
an answer in 10 seconds the task goes unchecked, and a line by the box says so.
**Account → Check tasks before sending** switches it off on this phone. **Send
again** isn't checked.

A task that needs a decision is paused. It offers **Try again** when it failed,
else **Resume** or **Mark done**, and **Cancel**, on the agent's **Tasks** page
and, on a phone that manages the account, in its group's **Activity** in
**Agents**. That page connects to the group's hosts itself, and asks for your
confirmation once.

**Account → Devices and Security → This Phone** shows the name this phone gives Station and new
device-list entries; the Mac's host list reads "Paired on" with it. Tap the
pencil to rename the phone; an empty name restores the phone's own. The
phone's own name is the one set in Android's settings, else its model. iOS
answers an app's request for the real name ("Hai's Wraith") only with Apple's
`com.apple.developer.device-information.user-assigned-device-name`
entitlement, which a release build needs. Without it the iPhone shows its model,
such as "iPhone 16 Pro". A rename registers with Station again at once;
existing signed entries keep the name they were signed with.

## Where one reads in a chat

New messages don't move whoever reads further up: `chat_place.dart` keeps what
they had, also beyond the chat's 500 messages or when only the newest page is
back after a reconnect, and says over the chat's end how many are new. The Mac's
twin is `Sources/Menubar/ChatPlace.swift`.

## Voice input

The microphone in a chat's message box writes down speech on the phone, Chinese
and English also in one sentence, where the cursor is or in place of what is
selected, and never sends by itself. After a tap it listens until ✓ or ×, held
down until it is let go. The box itself does so too while the keyboard is
closed. `voice_input.dart`
holds the words, `voice_box.dart` shows them, `phone_speech.dart`
records and recognizes with `record` and `sherpa_onnx`. The first use downloads
three files (241 MB, pinned by revision and SHA-256) from Hugging Face:
[SenseVoice Small](https://github.com/FunAudioLLM/SenseVoice) from FunASR, under
the [FunASR model license](https://github.com/modelscope/FunASR/blob/main/MODEL_LICENSE),
and [Silero VAD](https://github.com/snakers4/silero-vad) (MIT), which finds where
a sentence ends. They stay out of the phone's backups. Sound is never stored or
sent.

## Polish and Translate

The chat's details switch each of them on or off for all chats: Polish is on and
Translate off at first. What is on stands above the box while words are in it,
except for a command, and sends the text in the box to the Station's AI. Translate asks for the language once,
and again when held; it is kept for all chats until the owner signs out. ↶ and ↷
go through the latest five texts, and the owner's own words come first
(`TextSteps` in `rewrite.dart`). They are in memory only, until the message is
sent or the box emptied.

## Real-time discussion

The sound wave in a chat's empty message box starts a talk with the voice AI
about that chat. `native-remote`'s `RemoteTalk` holds its rules for the Mac and
the iPhone, and `MobileTalk*.kt` is its Kotlin twin: both show the same states
to Flutter, checked against the fixtures `talk-*.json`. They arrive on an event
channel of their own because words come often. `discussion.dart` holds the
panel's state and `talk.dart` shows it.

The voice goes through Agora's SDK, pinned in the Xcode project and in
`app/build.gradle.kts`. The engine exists only during a talk, so that voice
input and Read aloud find the sound as they left it. After a minute without a
word or a touch the voice asks whether the user is still there, and 20 seconds
later the talk ends. Android asks for "Nearby devices" when Bluetooth headphones
are connected as a talk starts; without it the voice stays on the phone's speaker.

A talk starts only with Astation in front, and goes on when it is left or the
phone is locked: the iPhone has the `audio` background mode for it, and Android
`MobileTalkService`. The hosts' connections stay up meanwhile, and close about
30 seconds after it ends. One that breaks comes back while nobody has to be
asked, and else when the owner returns. A locked phone can't read its keys, so
it opens no connection, and saves what it sent once it is unlocked.

A talk can go to another chat, by voice or by hand from the row under the
panel's title. Flutter tells the native side which agents there are, with a chat
that can be opened (`tellTalkAgents`), and the native side asks for one on the
channel `talk-asks.v1` (`open`). `Discussion` checks the owner's yes to its repo,
shows the chat under the panel and answers once it has been read, or after 20
seconds that it couldn't be opened. Without a yes nothing opens: the talk asks,
and until then the voice AI hears nothing of that chat but its name. The native
side keeps following the chats a talk has left (`MobileFollowedChats` on Android,
`isDiscussed` in `AtemSessionClient` on the iPhone), also after a lost
connection, so that the answer to a question from before the switch still comes.
Saying goodbye in any language ends the talk.

"Make it small" leaves `TalkPill` on every page of the app, and the talk goes on
while other chats are open. Its dash, or pulling the panel down, hides the talk:
then only the sound wave in the message box shows it. The bar comes back when a
card needs the owner and when the talk ends by itself. Large again, it is over
its own chat. Only one chat is open at a time, so each native side follows the
talk's as it does those it has left. The canvas of the talk's own chat has
`TalkBar` instead, with what the voice AI says.

Holding the sound wave shows the chat's earlier talks and starts nothing. In a
talk, "Load earlier discussion" puts their latest 10 rounds above "Now" and tells
them to the voice AI (`rememberTalk`), and scrolling to the top brings 10 more. A
round is what the user said and all that the voice AI answered. The native side
keeps the newest that fit in 12 KiB and says how many it knows (`remembers`).

On the Mac the talk belongs to the Agents window and stays beside whatever page
is open. It switches to another agent's chat by voice, from the menu under its
title, or with a click on the agent. `TalkChats` opens the pages, and the voice AI
hears of a chat only after the owner's yes for its repo. The voice AI can also
hang up, after its goodbye.

The words of a discussion stay on the Mac it was held on, with the chat's earlier
messages: the latest 50 discussions of each chat (`EarlierTalk`). Holding the sound
wave shows them. "Load earlier discussion" gives the running one the latest 10
rounds, and scrolling up 10 more.

"Add people" makes a room at the Portal and moves the talk there, on the Agora
project set at the Portal, for up to 60 minutes; whoever has the link joins in a
browser. `RemoteRoom` holds
the room's rules and `RemoteRoomHTTP` its requests, for the Mac and the iPhone;
`MobileRoom` and `MobileRoomHTTP` are their twins on Android.
The phone hears only the people and the voice AI the Portal lists, and takes
written words only from that voice AI. While others are there only a tap sends a
card. The voice AI hears one person at a time, the owner at first. The owner
chooses somebody else with a tap on a name, or when a guest asks for it (a
`wish`). Each change goes to the Portal, then to the Station, and the line under
the names changes once the Station says whom it hears. Once a room is made, the
voice AI gets no names of hosts, repos and other chats, and only the owner's
hand switches. A room needs a fresh engine, since it is on another Agora
project. Signing out waits up to three seconds until the Portal knows that it
ended.

"Share Screen" stands beside "Add People" from the start, and offers to add
people while nobody else is there. In a room it shows the others the whole
screen, over the connection of the owner's voice, without the phone's sound and
with at most as many pixels as Full HD. The phone asks the owner each time. On
Android that is the system's question, and `MobileTalkService` has the type
`mediaProjection` only while the screen is shared; Agora's own question and
service are taken out of the manifest. On the iPhone it is iOS's own sheet. iOS
gives the pictures only to an extension, `ios/Screen`, where Agora's handler
passes them on to Astation on the phone; there is no app group. It has its own
bundle ID, `build.agora.astation.ios.Screen`, so signing for a phone needs a
second profile. The sharing ends when somebody is taken out of the room, because
the talk then moves to a new connection and the system's yes is good for one.
The bar says that the screen is shared and can't be hidden until that ends.

## Messages that wait

A message goes out also when the agent can't take it yet: the host keeps up to
20 for an agent and gives them later, in order. Every device's chat shows them
as "Waits on" the host, with why. Cancel asks the host to let one go, and only
its answer puts the text in this phone's box: the agent may have it already. The
files come back with it on the phone that sent them. "Send Anyway" shows when
the host can set the text typed in the terminal aside, and sends all that wait.
What the host couldn't give comes back to the box by itself with the reason, also
from another chat. `ChatFileSender` holds these rules for the iPhone and the Mac,
and `MobileChatFiles.kt` is its Kotlin twin. Commands never wait.

## Earlier messages and links

A quick swipe up or down in the message box goes through the owner's last 10
messages of the chat, and one more swipe opens the list. `/history` opens it
too: of this chat or of all, with a search. `/links` lists the chat's links. Every other command goes to the agent, and two
slashes send it one of its own with these names: `//links` arrives as `/links`.
A command the agent took is a small line in the chat, not a bubble, and has no
files. An open menu of the agent, as after `/config`, would take a command's keys:
the command then waits with "Close Menu and Send", and the menu is closed only
while the host still says it is open, so that nothing stops the agent's work.
`earlier.dart` keeps up to 500 messages and 500 links a chat in one file each,
only on the phone and out of its backups; of more, the least recently used go.
What is typed in each chat's box and not sent is in one more file, `drafts`,
written half a second after the last change and when the app leaves the front, so
it is back after the app was closed or crashed. Chosen files aren't kept there.
The canvas of a chat is kept the same way, in a file of its own, and so are the
chat's latest 50 talks (`earlier_talks.dart`): their lines, no sound and no
pictures. A talk is written while it runs, at most every 10 seconds, and at its
end, under every chat it was about.
Signing out, or in with another account, deletes them all. `earlier_box.dart`
shows the messages and links, and asks the agent's host for older messages as
the list nears its end.

## Canvas

The last entry under the paperclip opens the chat's canvas. It is a list of
things (pen lines, boxes, circles, arrows, words) on a paper that is 1000 wide
on every device. `canvas.dart` holds them, with the steps back and forward,
`canvas_painting.dart` paints them at any size, and `canvas_page.dart` is the
page with its tools. The Mac has the same rules: `test/canvas_cases.json` tests
both. The finished things are one picture (`toImageSync`), so with hundreds of
them only the one under the finger is drawn anew. On its side the phone has the
tools beside the paper. The line of words is the chat's message box itself.

Send makes two files and gives them to the native method `addFile`:
`Canvas.png`, the white paper, 1200 px wide and at most 4000 px high, and
`Canvas.json`, the list with how to draw on it. The owner sees only the picture.
The agent answers with code blocks of the language `canvas`, a change in JSON on
each line. The canvas draws those that came after the message with its files,
once each, and `ChatMessage.words` is the answer without them
(`MobileChatText` on Android). In the chat the newest block is a card
(`canvas_card.dart`) with the canvas as it is now; an older one is a line.
What the owner sees come is shown thing by thing: `ChatCanvas.watchers` say
whether that is so.

In a real-time discussion the voice AI sees the canvas and draws on it too. The
phone's native side holds the rules and asks Flutter over the channel
`talk-asks.v1` for four things: the list (`see`, with a picture only when the
owner drew by hand), to `draw` changes, to `finish`, and the two `files` for the
agent. `_Canvas` in `discussion.dart` answers, whether the canvas is on the
screen or not. A press on the canvas counts as a sign that the owner is there.

"Turn the canvas" asks the phone for the other orientation
(`SystemChrome.setPreferredOrientations`), and gives it back when the page goes.

In a discussion with other people, "Draw Together" lets everybody draw on the
canvas, and "Draw Alone" takes it back. Everybody draws on their own device and
sees each other's changes over Agora's Signaling. One device of the owner, the
one the Portal names, keeps the canvas: it checks, numbers and gives out every
change. The others show its last one with their own open changes on top, and ask
for all of it again when a number is missing for 5 seconds. `canvas_session.dart`
holds this once for both phones, `shared_canvas.dart` who draws on which canvas.
The native side (`SignalingWire` on the iPhone, `MobileSignaling` on Android) only
logs in, sends, receives and encrypts. Who made a thing is who Signaling says sent
it. A guest changes and removes only their own things. `test/canvas_cases.json`
tests that on the Mac too.

## Sessions without an agent

"New Session" under the "+" of Chats starts a session of people who talk, see the
owner's screen and draw, without an agent and without the voice AI. "Join Session…"
goes into somebody else's, also into a discussion with the voice AI. An account
has one open at a time, and that one is offered first. `session.dart` holds the
page's state and `session_page.dart` shows it. The rules are in `RemoteSession`
(the Mac and the iPhone) and `MobileSession` (Android), checked against the
fixture `session-state.json`. "Make it small" leaves `TalkPill`, as in a
discussion, without the dash: nothing else on the screen would bring it back.
The session goes on while Astation is away.

"Open in Astation" on the page of a session opens `astation://stoa/j/<token>`.
`app.dart` gets it as Flutter's route and fills in the form; joining takes a tap.
On Android `MobileLinkActivity` hands it to the Astation that runs. A guest needs
no account. Their requests carry only the guest's token, which stays in memory,
and never the sign-in. The phone remembers the name.

The canvas of a session goes when it ends; "Save as a picture" keeps it. An
owner's phone that lost the connection still has it when it comes back.

## Shell commands (CMD)

A manager turns on Run Commands on a paired host's sheet. The host's agents then
have a CMD tab that runs one shell command at a time in the agent's folder. The
rules, the runs and what is typed are native: `AtemSessionCommands`, shared with
the Mac, on the iPhone, and its twin `MobileSessionCommands` on Android.
`PhoneCommands` and `MobileCommands` tell Flutter on the channel `commands.v1`.
`commands.dart` reads that and `commands_page.dart` shows it. Nothing of it is
saved.

Every command and the switch ask for Face ID or a fingerprint of their own. The
page before that shows the text that is signed, not the one in the box, and the
request is built again right before the question, since a host refuses one that
is older than five minutes. Output is fetched for the cards that were on the
screen. Send to Agent makes a file of an output that is too long for a message.

## Toolchain and dependencies

- Flutter **3.47.9**, framework revision
  `c197ca5199e9ee5661e865596c9c07294dfab51c`; Dart 3.13.7.
- iOS **17+**, Xcode with an iOS SDK. Simulator execution needs an installed
  runtime; compiling a simulator app does not imply device/runtime testing.
- Android API **24+**, JDK **21**, the Android SDK and NDK requested by Flutter.
- Atem SDK **`248e0990527d082119bead133213c55d6bafbbfb`** on both platforms.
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
| `manager-setup` | The **Device access** setup sheet on a phone not yet set up. On an enrolled phone, **Account → Devices and Security** scrolled to **Ask to be a manager**, or to the card that says the phone is waiting for the account keys |
| `custody` | **Chats**, scrolled to **Locked hosts** |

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
