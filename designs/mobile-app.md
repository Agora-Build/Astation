# Astation mobile

The owner approved the [mobile UI](mobile-ui/mobile-ui.md) on 2026-11-03.
The shared Flutter app supports phones, tablets, resizable windows, foldables
and dual-screen layouts on iOS and Android. The Mac app uses native Swift.
The dev builds in [PR #326](https://github.com/Agora-Build/Astation/pull/326)
let either phone create a signed device list as its first manager, pair an
Atem, select a workspace and launch into chat through the selected Station.
The installed app starts with `NativeGateway`. Widget tests and the design
preview share sample data from `mobile/test/support/preview_gateway.dart`.

Dev sign-in, rotated refresh and authenticated Station HTTP admission passed
on both platforms. In separate first-manager tests, the iPhone simulator and
Android emulator each created a device list, paired a Linux Atem, launched an
agent in a selected workspace and received its reply with the Mac manager
offline. Both used a disposable issuer, a Station relay backed by PostgreSQL
and a scripted agent. Android also reopened the chat after an app restart.
The same journey on physical phones with dev Auth and Station is still open.
[iPhone run](https://github.com/Agora-Build/Astation/issues/73#issuecomment-7510160882) · [Android run](https://github.com/Agora-Build/Astation/issues/73#issuecomment-7510664927)

## Technology decision

Use **Flutter** for the application, with **Swift and Kotlin platform adapters**
around Atem's existing Rust/UniFFI client. Pin the initial toolchain to Flutter
3.47.9, revision `c197ca5199e9ee5661e865596c9c07294dfab51c`. Commit the Dart
dependency lockfile. Consume immutable Atem packages with source and checksum
verification; do not build or modify Atem checkouts from this project.

| Option | Fit for Astation | Decision |
| --- | --- | --- |
| Flutter + native adapters | One adaptive interface, shared rich message rendering, strong layout testing; Swift/Kotlin can consume the existing SDK and native security APIs. | Chosen. |
| Separate SwiftUI and Jetpack Compose apps | Excellent platform integration and direct SDK consumption; duplicates the workspace, activity, approvals and layout implementation. | Good alternative, greater ongoing UI work. |
| Kotlin Multiplatform / Compose Multiplatform | Can share Kotlin logic and UI, but the existing cross-platform protocol core is already Rust; adds another shared runtime without removing native security adapters. | No clear benefit here. |
| React Native | Can share UI, but still needs the same native SDK adapters; no existing React Native client or TypeScript SDK integration to reuse. | No advantage over Flutter for this repository. |
| PWA / browser wrapper | Convenient companion, but does not replace the agreed native device trust and enrollment model. | Not the standalone mobile client. |

Flutter owns navigation, adaptive layout, presentation state and rendering. It
does not implement membership verification, cryptography, lease admission,
request digests or protocol version fallback. Native code owns authentication,
protected persistence, SDK objects and transport effects. Typed platform messages
carry presentation models and intents; private keys and bearer/refresh tokens
never cross into Dart. Agent content necessarily reaches the UI after authorized
decryption; it is not sent to an additional cloud service.

```mermaid
flowchart TB
    UI["Flutter: workspace, activity, approvals, settings"]
    Bridge["Typed platform bridge: models and intents"]
    Apple["iOS Swift adapter: AstationRemote + AtemClient"]
    Android["Android Kotlin adapter: AtemClient UniFFI"]
    AppleKeys["Keychain / Secure Enclave / LocalAuthentication"]
    AndroidKeys["Android Keystore / BiometricPrompt"]
    Station["Selected Station: opaque R9 transport and private storage"]
    Auth["Agora.Build / Auth: account login and token issuance"]
    Atem["Atem host: agents, permissions, leases and receipts"]
    Push["APNs / FCM: sealed notification hints"]
    UI <--> Bridge
    Bridge <--> Apple
    Bridge <--> Android
    Apple <--> AppleKeys
    Android <--> AndroidKeys
    Apple <--> Auth
    Android <--> Auth
    Apple <-->|"WSS + atem-ch1"| Station
    Android <-->|"WSS + atem-ch1"| Station
    Station <--> Atem
    Station --> Push
    Push --> Apple
    Push --> Android
```

The Mac may be offline. Each enrolled phone/tablet has its own member identity,
device keys, independent Station connection and scoped R9 attachment. Account
login alone does not enroll a controller or authorize agent operations. Use the
existing membership/enrollment contract and authoritative catch-up after push.
The integration/service HTTP APIs are a separate path, not a mobile shortcut
around native membership or a reason to enable the gated host-work HTTP rollout.

## Devices and layout

- Compact windows: a single workspace with bottom navigation and a separate
  activity view after selecting an agent.
- Expanded windows: persistent host/agent list beside the selected agent's
  activity, with navigation that fits the current window.
- Separating vertical hinges: host list on one usable display and activity on
  the other. Controls and text do not cross the reported obstruction.
- Separating horizontal folds: place independent panes above/below the fold
  when both areas can be used. Otherwise keep the active pane in a usable area.
- Adapt to window metrics and OS-reported display features on either platform.
  Never infer a hinge from a device name, assume a future device's physical
  dimensions, or treat every Android device as a foldable. If an OS exposes
  only a resized window, use ordinary responsive layout.
- Preserve selection and draft state on rotation, resizing and fold changes.
  Safe areas, keyboard insets, accessibility text sizes and external input are
  part of layout validation, not separate phone/tablet applications.

No physical iPhone, iPad, Android or folding-hardware acceptance is implied by
synthetic viewport tests. Hinge information depends on what the device OS and
Flutter expose; add a native metrics adapter if hardware testing identifies a gap.

## From a first phone to a running agent

1. Select the built-in or registered custom Station and sign in to Agora.Build
   in the system browser. Auth issues a token for that Station.
2. Tap **Set up access** and choose **Start with this phone**. Confirm the device list's first entry and
   encrypted backup on the phone. The app reads the backup back from Station
   and opens it with the Recovery Kit. Save the kit and confirm **I saved the
   kit**. An account's later phones choose **Scan a setup code**, or **Use your
   Recovery Kit** when every other device is lost. [Enrollment and recovery](protocol/mobile-device-enrollment.md)
3. Open **Agents → Pair host**. On the host, select the same Station and
   run `atem pair`. Enter its pairing code on the phone, compare the separate
   safety code, and confirm on both devices. Keep the phone app open until
   Atem confirms that it has handed the phone its storage key.
4. Select the paired host and open **New agent**. Choose an approved profile
   and either a ready saved workspace or a folder beneath a configured host
   root. The phone sends the profile revision and workspace over its encrypted
   host connection. It keeps the launch request ID across reconnects and checks
   the receipt for the exact session and process before opening chat.
5. Type a prompt and tap **Send**. If another controller holds the session,
   confirm the takeover. Read the reply in the conversation. After a disconnect,
   reopen the chat to read history and check outstanding requests by ID.

The list's first account data key is on from the start. After a manager removes
a device or a host, or takes manager access away, the key changes silently, and
a manager phone answers hosts that need the current key while Astation is in
front. Account shows the key's status. [Key needs and rotation](protocol/mobile-device-enrollment.md#key-needs-and-rotation-on-phones)

The physical acceptance run repeats these steps independently on iPhone and
Android, each with its own fresh list and host profile. Keep the Mac manager
offline throughout and verify a reply in each newly launched conversation.

## Reuse existing services and modules

The owner's direction is to reuse Auth, Portal and Station APIs and the released
Atem modules. There is no new mobile backend or parallel permission system.
The Flutter method/event channels are local platform interfaces, not HTTP APIs.

| Responsibility | Existing implementation to consume |
| --- | --- |
| Account creation, GitHub/account sign-in, consent | Agora.Build / Auth in the system browser. Mobile does not reproduce those forms. |
| Native OAuth | Issuer discovery, its advertised authorization/token/JWKS endpoints, authorization code with PKCE S256, `openid profile offline_access astation.remote`, and the exact selected Station as `resource`. Refresh stays native. |
| Apple token validation and refresh | `AstationRemote/AccountOIDC.swift` and `AccountTokenProvider`; the existing desktop loopback rule must remain intact when exact mobile callbacks are added. |
| Account trust and cryptography | Published Atem Rust core through Apple SwiftPM or Android Kotlin/UniFFI. No R9, membership-chain, digest or crypto reimplementation in Dart. |
| Membership log and recovery storage | Station `/api/remote/v1/logs/{genesis}/entries`, `/backups/{version}` and `/probes/{host}` with the existing authorization/verification contract. Login alone supplies no trusted genesis or account key. |
| Independent connection | Station WSS `/api/remote/v1/channels?genesis=...&host=...`; iOS reuses `RemoteRelayClient` / `RemoteAgentChannel`. The Mac can be offline. |
| Agent registry, chat, approvals, profiles and durable receipts | Existing typed R9 SDK operations over the encrypted channel. Do not invent an unimplemented Station REST host-list endpoint or route native membership through integration service keys. |
| Portal integration APIs | Retain the existing third-party/service path. Native Astation uses its own enrolled member identity. |

Both native platforms consume the published Stage 2 workspace SDK from Atem
revision `931f3cc431ebae196dcead90c1f58249e591c083`.
`Config/atem-client-apple.json` pins the iOS device/simulator/macOS XCFramework;
`Config/atem-client-android.json` pins the matching Kotlin source and ARM64,
ARMv7 and x86-64 native libraries. The Android installer verifies source, payload
hashes, architecture and 16 KiB load alignment before installing an immutable
cache. `mobile/ios` links the existing `AstationRemote` Swift package; it is not
a copy of the Mac's protocol implementation. Minimum targets are iOS 17 and
Android API 24. Flutter is the shared presentation layer.

Portal/Auth registration is tracked in
[Portal #30](https://github.com/Agora-Build/Portal/issues/30). The confirmed public
client IDs are `astation-ios` / `astation-android`, with exact redirects
`build.agora.astation.ios:/oauth/callback` /
`build.agora.astation.android:/oauth/callback`. Both are live and verified on
dev; production client registration has not been verified here. No app secret
is embedded.

### Reusing the manager protocol on Linux or Windows

Manager authority comes from the active native member's keys and roles in the
SDK-verified device list. A desktop client can use the same Station manager
room, signed log, recovery storage and encrypted R9 host channel as a phone.
The workspace operations are host features. Paths are relative to a configured
root on the **Atem host**, even when the manager runs a different OS.
[Workspace wire contract](https://github.com/Agora-Build/Atem/blob/931f3cc431ebae196dcead90c1f58249e591c083/designs/agent-workspaces.md)

Each new platform needs its own registered OAuth client and callback, native
browser sign-in, protected keys and checkpoints, an owner-confirmation prompt
and SDK bindings for its target. Station validates the issuer, Station
audience and scope for native clients. Its token admission test also covers
an additional native client ID. [Station test](../relay-server/src/account_identity.rs)

## Presentation and lifecycle

Preserve Markdown paragraphs, headings, emphasis, lists, links, code and tables.
Do not render executable HTML or automatically fetch remote images. A link tap
shows its destination before explicit navigation; links never trigger agent
commands. Tool and approval parts are typed native-validated models, not markup
that can manufacture approval buttons. Reuse the bounded ordered stream and
history behavior in `designs/protocol/remote-agent-api.md`.

Foreground transport starts with WebSocket, using whole-message updates. A later
Agora Signaling adapter must preserve the same SDK and encrypted channel. Mobile
suspension closes/suspends the channel and releases control. Resume
reauthenticates, catches up and queries receipts. Offline wake-up still needs
membership-bound destination registration and physical APNs/FCM delivery.
After a push, fetch the current approval before showing actions. On iOS the
planned notification service extension opens sealed previews using a limited
shared Keychain group. [Offline push contract](https://github.com/Agora-Build/Atem/issues/111)

Production uses `https://agora.build` and built-in `https://station.agora.build`.
Development uses `https://dev.agora.build` and `https://station-dev.agora.build`,
with an explicit environment selector. Portal editing is development-only.
A custom Station remains separate and uses the existing enrollment path.
Endpoints are origins, validated as HTTPS without embedded credentials, query
strings or fragments; changing environment cannot carry an old token, member
attachment, grant or pending operation into a new security context.

## Delivery and remaining owners

| Step | Deliverable | Acceptance |
| --- | --- | --- |
| 1. Foundation | Flutter iOS/Android projects, native bridge, adaptive workspace, safe activity renderer, environment settings. | Static analysis, unit/widget layout tests, Android APK and iOS simulator build. |
| 2. Native identity | Mobile OAuth registration, token refresh, protected keys/checkpoints, manager enrollment and recovery. | Real device biometric/lock/removal tests; independent connection with Mac off. |
| 3. Agent workflow | Registry and chat, send/takeover, approval rules, receipt recovery, profile and workspace selection. | Pair each physical phone's host, launch into a workspace, send a prompt and receive a reply with the Mac offline. Check revocation and reconnect separately. |
| 4. Offline | APNs/FCM registration, sealed previews, tap/catch-up and seen detection. | Actual provider delivery, resolution, expiry, late tap and revoked-device tests. |
| 5. Device polish | Hardware fold transitions, iPad multitasking, keyboard, accessibility and distribution. | Physical platform/device matrix, including foldables on either OS where available. |

Astation owns the mobile apps and platform adapters. Atem owns the host and SDK
and must publish any needed immutable package update rather than asking Astation
to rebuild its checkout. Portal/Auth owns mobile OAuth client registration and
issuer contracts. APNs/FCM provisioning is required for real push, not for the
adaptive UI foundation. No change to the Mac's device identity or running agents
is part of this work.

References inspected for the decision:

- https://docs.flutter.dev/ui/adaptive-responsive
- https://docs.flutter.dev/platform-integration/platform-channels
- https://docs.flutter.dev/release/archive
- Atem `crates/atem-client-ffi/README.md` at the pinned source revision.
- `native-remote/Package.swift` and `designs/protocol/remote-agent-api.md`.
