# Astation

macOS menubar app that manages [Atem](https://github.com/Agora-Build/Atem) hosts and their AI agents for an Agora.Build account. It pairs and verifies hosts, keeps custody of their credentials, and carries agent sessions and chat end to end encrypted, so you can talk to your coding agents from anywhere. The iPhone and Android apps in `mobile/` manage the same account.

## Install

Download the `.pkg` installer from [Releases](https://github.com/Agora-Build/Astation/releases), or build from source.

Credentials and E2EE verification require a provisioned build. Public releases
need Developer ID signing, an authorized distribution profile and notarization.
See [release readiness and setup](docs/releases.md); personal-team local signing
is available for local verification.

An agent's approval requests show in its Chat in the Agents window and in
Approval Notifications; both read them from the authenticated r9 session.
For offline push delivery and provider setup, see
[notification provisioning and current limits](docs/push-notifications.md).

### Build from source

Prerequisites: macOS 14+, Xcode 26.2+ (Swift 6.2+), CMake 3.19+, and current stable Rust/Cargo.

```bash
git clone git@github.com:Agora-Build/Astation.git
cd Astation

# 1. Build the C++ core library (CMake auto-downloads Agora SDK from SPM distribution)
mkdir -p build && cd build
cmake .. -DBUILD_TESTING=ON
make -j$(sysctl -n hw.ncpu)
cd ..

# 2. Verify/install the pinned prebuilt Atem client (requires gh sign-in)
python3 scripts/check-atem-client-apple.py --install

# 3. Build the Swift app (SPM auto-downloads Agora frameworks)
swift build -c release

# Binary at .build/release/astation
```

**What happens during build:**
- CMake detects missing Agora SDK and downloads 7 xcframeworks from `https://download.agora.io/swiftpm/AgoraRtcEngine_macOS/4.7.0/`
- CMake and Swift Package Manager use the same Agora SDK version (4.7.0).
- CMake builds the checksum-pinned Atem token library with locked Rust dependencies.
- No manual SDK downloads needed!

**Troubleshooting:**
- If CMake fails with "SDK not found": Run `cmake ..` again to retry download
- If SPM fails: Try `swift package resolve --force-resolution`
- After deleting build products, prepare the pinned Atem client again before `swift build`.

**Offline / pre-downloaded SDK**
- Skip auto-download and use a local SDK root:
  `cmake -S . -B build -DAGORA_SKIP_DOWNLOAD=ON -DAGORA_SDK_DIR=/path/to/sdk`
- Expected layout:
  `/path/to/sdk/rtc_mac/<Framework>.xcframework/...`

**Linux/Windows builds:**
- C++ core only (no Swift app on these platforms)
- CMake does NOT auto-download on Linux/Windows
- Download SDK manually:
  - Linux: https://docs.agora.io/en/sdks?platform=linux → extract to `third_party/agora/rtc_linux/`
  - Windows: https://docs.agora.io/en/sdks?platform=windows → extract to `third_party/agora/rtc_win/`

## How It Works

Astation runs as a macOS menubar app with direct and relay WebSocket transports. Multiple Atem instances can use loopback, LAN, and relay connections concurrently, and the hub routes work to the focused (or first available) authenticated Atem.

### Agents

Open **Tools > Agents** from the menubar popout to view connected Atems,
their agents, and the active routing target. A host's page shows its status and
who paired it, connects to it, and can revoke it from your account. The Agents entry shows the
online Atem count; the popout does not repeat the client list or a separate
"Status: ... clients connected" row.

| Atem location | Transport | First connection | Offline behavior |
|---------------|-----------|------------------|------------------|
| Same Mac | `ws://127.0.0.1:8080/ws` | Transparent same-user proof | Works with all radios disabled |
| Another LAN machine | `ws://<astation-ip>:8080/ws` | User-approved pairing | Works without internet or relay |
| Remote network | Public `wss://` relay | User-approved pairing | Requires internet and relay |

Loopback is identified from the socket peer address, not from a client-supplied header. LAN and relay clients receive a random challenge and must prove possession of their saved session token with HMAC-SHA256 before Astation registers the client or sends credentials.

Direct LAN transport is currently plaintext WebSocket. The authentication protocol prevents session-ID-only impersonation, but LAN deployment is not production-ready until WSS certificate pinning is implemented. See [`docs/specs/2026-07-21-device-authentication-v2.md`](docs/specs/2026-07-21-device-authentication-v2.md).

### Token Tools

In **Show Projects**, select a project and click **Generate Token...**, or use
**Tools > Token Tools...**. Generate RTC/RTM tokens with configurable identity,
permissions and expiry; RTC can also include RTM login. **Inspect** decodes an
existing token, and **Verify with Project** separately checks its signature and
App ID. Custom App IDs and certificates can be used without saving them.

Token Tools and Astation's existing token flows share Atem's reusable token
library, bundled locally; no Atem process or relay is required. See the
[Token Tools guide](docs/token-tools.md) for behavior, privacy and the pinned build.

### Android Device Sharing

Build an Android app on your **development machine** and use a phone connected to
the **Mac running Astation**. The development machine must be able to reach the
Mac's selected IPv4 address and sharing port. Tailscale, NetBird, ZeroTier, other
VPNs, and reachable local networks can provide that connection; Astation has no
VPN-provider dependency. IPv6-only connections are not supported yet.

The phone connects to the Mac by USB or Android wireless debugging.

1. Install Android SDK Platform-Tools on both computers. Use matching
   Platform-Tools across different machines.
2. On the Mac, open Astation's **Tools > Device Sharing**. Astation finds ADB
   in common SDK/Homebrew locations, or open **Advanced** and use **Choose…** beside adb.
3. Connect and authorize the phone. For USB, enable USB debugging and accept the
   authorization prompt on the unlocked phone.
4. Choose the network your development machine can reach. The sharing port is
   **5038** unless you change it under **Advanced** (**1024 to 65535**); your
   edited port is saved.
5. Allow only trusted development machines to reach that port through your VPN or
   firewall rules, then click **Start Sharing**. The commands for your development
   machine appear, each with **Copy**.

For example, with the Mac at `100.80.1.2` and a chosen sharing port of `6107`, run
these commands on your development machine:

```bash
export ADB_SERVER_SOCKET=tcp:100.80.1.2:6107
adb devices -l
adb -s <device-serial> install -r ./app-debug.apk
adb -s <device-serial> shell am start -n <package>/<activity>
adb -s <device-serial> logcat

# Return this terminal to its default local ADB server.
unset ADB_SERVER_SOCKET
```

For a single command, use `adb -H 100.80.1.2 -P 6107 devices -l`. Do not use
`adb connect` with Astation's sharing address: it is a remote **ADB server**,
not a phone's device-side endpoint.

Astation binds only the selected IPv4 address and forwards to the Mac's local ADB server
at `127.0.0.1:5037`. Sharing exposes **all devices and emulators** on that server,
including server-level ADB commands. This TCP endpoint does not use Atem pairing
or provide its own client authentication or encryption. Use a trusted network or
a VPN that provides encryption and peer access control. The network list names each
assigned address (Wi-Fi, Ethernet, or VPN for a tunnel); it does not identify VPN
providers or configure their rules.

**Stop Sharing** and app quit close remote connections while leaving local ADB
running. Sharing starts off after each app launch. If the selected interface
address disappears, sharing stops without falling back to another interface.
An occupied sharing port produces an error; choose a different port and update
the development machine's command and relevant network rules. If local ADB is unavailable, use **Retry** after
resolving the error. Protocol version conflicts are reported instead of silently
restarting an existing ADB server.

**Wireless:** choose **Connect Wireless Phone**. On Android 11+, open Wireless
debugging and choose **Pair device with pairing code**. Enter that pairing
IPv4/port and code, then separately enter the debugging IPv4/port from the main
Wireless debugging screen. These ports may differ. For an already-paired phone,
untick **This Mac hasn’t paired with the phone yet**. The Mac must be able to reach the phone over
Wi-Fi; the development machine continues using the Mac's sharing address and
does not need a direct route to the phone. The device serial can change when switching
from USB to wireless, so select the new serial from `adb devices -l`.

Command-line APK installation, shell, file transfers, and logcat use this remote
server arrangement directly. For **scrcpy without SSH**, the **Screen mirroring
port** is set up from the start: shared port **27183** to port **27183** on this
Mac. Change either under **Advanced** before you start sharing. Start sharing, then
choose **Copy scrcpy Command** beside an authorized phone.
Run the copied command on the development machine, where scrcpy must be installed.
Both the ADB sharing port and the shared scrcpy port must be reachable.

For example, with ADB sharing on `100.80.1.2:6107` and shared port `31000` going to
port `27183` on this Mac, the command is:

```bash
ADB_SERVER_SOCKET='tcp:100.80.1.2:6107' scrcpy --serial 'DEVICE_SERIAL' \
  --force-adb-forward --port=27183 \
  --tunnel-host=100.80.1.2 --tunnel-port=31000
```

The ports are saved but stay closed until **Start Sharing**. Both start together;
a conflict rolls back the start. **Stop Sharing**, app quit, or
loss of the selected network address closes all shared listeners and streams.
One screen mirroring port carries one scrcpy session at a time. Full Android Studio
Run/Debug support still requires validation: `adb reverse` destinations are still on the Mac and may need
additional tunnels to reach the development machine. Real phone/network validation
is separate from the automated local TCP tests.

See the [Android sharing guide](docs/android-device-sharing.md)
for architecture, lifecycle behavior, and remaining hardware checks.

### Keyboard Shortcuts

Open **Settings > Keyboard Shortcuts** to bind keys for push-to-talk dictation and
RTC screen sharing. Click a binding, press a combination, and release the key to save.
Use Control, Option, or Command with a key, or a function key (F1-F20). Press
Escape or click **Cancel Recording** to cancel. Shortcuts pause during recording
and resume when you finish, switch tabs, close settings, or switch windows.

Bindings apply immediately and persist across launches. **Clear** removes a
binding; **Restore Defaults** restores **Ctrl+V** for dictation and **Ctrl+Shift+V**
for RTC screen sharing. Hold the dictation shortcut to speak and release it to
finish; the screen-sharing shortcut toggles the primary display in a joined RTC
channel, not the camera. Screen-sharing controls and the current binding appear
under **RTC Media** in the menu.

Astation rejects duplicate bindings, conflicts with its menu commands, enabled
macOS keyboard shortcuts, and combinations already registered by another app.
An unsuccessful change keeps your previous bindings. **Check Conflicts** rechecks
saved bindings and retries unavailable shortcuts after you free them elsewhere.
Other apps' local menu shortcuts and shortcuts intercepted by keyboard-remapping
tools cannot all be detected.

### WebSocket Protocol

| Message | Direction | Purpose |
|---------|-----------|---------|
| `statusUpdate` | Astation <-> Atem | Authentication challenge, proof, and connection status |
| `heartbeat` / `pong` | Atem <-> Astation | Keep-alive |
| `video_toggle` | Astation -> Atem | Video state |
| `atem_instance_list` | Astation -> Atem | Broadcast connected peers |
| `auth_request` / `auth_response` | Atem <-> Astation | Legacy browser/deep-link grant flow |

### Device Authentication

1. Astation sends `auth_required` with its identity, connection scope, protocol version, and a fresh challenge.
2. Same-Mac Atems prove access to the `0600` bootstrap secret without an interactive prompt.
3. Paired LAN and relay Atems send `session_id`, `atem_id`, and an HMAC proof. The session token itself is never sent during reconnect.
4. An unknown device displays an eight-digit code and waits for explicit approval in Astation.
5. Astation processes application messages and sends account credentials only after authentication succeeds.

### Remote Agent Control

Open **Tools > Agents**, select a connected Atem and click an agent. Its page
has **Chat**, **Tasks** and **Terminal**. Chat shows the agent's messages and
sends it a prompt. Tasks shows the tasks the agent has or had, with the
decision a paused one waits for. Terminal
shows the original Claude/Codex terminal, including live output, colors and
prompts. It starts in viewing mode; **Take Control** enables typing, control
keys, multiline paste and resizing. **Release** returns local ownership. Going
back or closing the window keeps the agent running; **Stop Agent…** asks before
ending its process.

Remote Terminal requires an r9-capable Atem host with a pinned device list
and shared-terminal support. Launch the original CLI with
`atem agent launch claude` or `atem agent launch codex`, pair and verify once,
then select its exact session. A shared lease governs typing, resize, voice,
prompt submission, interrupt and stop. Reconnect returns to viewing mode,
queries durable receipts and never resends uncertain input.

See [remote terminal control](docs/remote-terminal.md) for setup, ownership,
clipboard, limitations and validation.

The `/agent/` web page offers an offline chat preview. For live access, open
the agent in Astation. Remote sessions use an authenticated r9 channel.
If an older verified host has no pinned device list, run `atem pair verify`
on the host, confirm the matching safety code on both devices, then retry.

### Local Audio Recording

Open **Settings > Audio & Recording** to select a microphone, selected
applications, or all system audio. A microphone can accompany either output
mode. Application capture records all associated audio, including browser tabs.
System mode excludes Astation's own playback.
System and application capture require macOS 14.2 or later; microphone capture
works on macOS 14.

Use **Start Preview** to check each source's real waveform, RMS/peak levels, and
clipping indicator before recording. Preview is visual only and creates no files.
Closing the page stops preview, but an active recording continues with a red
menu-bar indicator. **Pause** keeps preview live while excluding paused audio
from the recording.

Recordings are local, separate original Float PCM tracks in CAF or WAV. Choose
the output folder and 15/30/60 minute file splitting. Each session includes a
`session.json` manifest describing native formats, timing gaps, dropped frames,
and completion or failure. Use **Show Recording** to open the session folder.
No Agora account, RTC channel, SoX, or virtual audio device is needed.

Start/stop and pause/resume shortcuts can be bound in **Keyboard Shortcuts**;
they start unbound and use the same conflict checks as voice/video shortcuts.
Filters, AI noise removal, a virtual microphone, and an OBS filter are later
milestones; originals are currently saved without Astation processing.

See [audio recording validation](docs/audio-recording.md) for native capture
checks and the [implementation plan](docs/plans/2026-10-03-audio-recording.md).

### Live Transcription

**Settings > Live Transcription** is a standalone page with three downloadable
on-device models: Parakeet EOU (low-latency English, about 224 MB), Whisper large-v3
Turbo (faster multilingual, 1.64 GB), and full Whisper large-v3 (accuracy-oriented,
3.09 GB). Switch models in settings; these labels describe tradeoffs, not
guaranteed benchmark rankings.
Choose mic/system sources in Live Transcription and configure selected apps in
**Audio & Recording**. Mic can run alongside system audio or apps;
all-system and selected-app capture are alternative modes. Download the model
once, then transcribe offline with separate labeled captions per source.
Each source uses additional processing and memory. Original tracks are unchanged.

Record without captions, transcribe without saving audio, or run both together.
Their Start/Stop controls are independent: stopping one leaves the other running.

Floating captions support multiple lines and a rolling **20-second** history.
Drag the window anywhere, including an external monitor; updates keep its position
without stealing keyboard focus. Turn floating captions on or off in settings.
Caption text expires; the source control stays available until Hide. Its compact
button cycles **Off / Mic / System / All / Apps**. Deliberate scrolling selects a
mode and applies it automatically after one second; clicking advances immediately.
This is the transcription source selector; Live Transcription settings hold the
engine, model, languages, and saving options without duplicate source checkboxes.
Empty Apps selection opens an app picker; saved selections show app icons on the
compact control. The floating Polish switch appears only during dictation.
During Push-to-Talk and Hands-Free dictation, a microphone icon and **Dictation**
status pill replace the source control; it returns when dictation releases audio.
Microphone captions show speech without a source prefix in every mode.
Scrolling through captions holds your reading position for 15 seconds after the
last scroll, then follows the latest text while transcription or dictation runs.
System and Apps do not open the microphone for transcription; Apps uses the saved
application selection. After Hide, enable **Floating captions** at the top of
Live Transcription settings, or use **Show Floating Captions** in the Astation
menu. Bind **Toggle Floating Captions** in **Keyboard Shortcuts** for global
show/hide control (unbound by default).
Copy or save the session transcript as TXT or JSON. Optional auto-save keeps
finalized TXT and live JSONL history in `~/Documents/Astation/Transcripts`,
independently of audio recording.

For other languages or live translation, choose **Agora cloud** and explicitly
approve sending the selected sources to Agora. This uses the signed-in project
with Real-Time STT enabled; each source starts a separate potentially billed
cloud session. **Custom - OpenAI-compatible HTTP** supports your own full
`/v1/audio/transcriptions` endpoint, model name, optional Keychain API key, and
5/10/15-second speech upload windows. Remote modes require explicit audio-upload
consent. See the
[transcription guide](docs/live-transcription.md) for privacy, model mirrors,
publishing, and validation details.

### Voice Dictation

The menubar group starts with **Voice Dictation Settings**, followed by the
floating-caption control and dictation actions.

**Settings > Voice Dictation** configures local-microphone push-to-talk and Hands-Free
dictation, independently of RTC. It uses the installed local ASR profile selected
in Live Transcription. Both dictation modes take priority over every transcription
source. Transcription pauses while dictation listens/finishes recognition, then
resumes the remembered source without clearing history or replaying paused audio.
Changing the source during dictation updates the pending selection; Off prevents
resumption. Original recordings and RTC continue.

The **Polish** dial in settings and floating captions optionally adds an ASR-to-LLM
editing step. Choose Apple on-device, local Qwen through Ollama/llama.cpp, OpenAI
cloud, or a custom OpenAI-compatible endpoint. Polishing defaults off; remote text
uploads require endpoint-specific consent and API keys stay in Keychain. Local
Qwen requires a separately installed runtime/model; there is no silent cloud fallback.

Choose independent outputs: typing into the original active text field (default on,
Accessibility permission required; no Return/key/clipboard injection) and sending
to the active connected Atem (default off), and saving to files (default off).
Choose any combination, including file-only operation. Dictation TXT/JSONL files
default to `~/Documents/Astation/Dictation`, independently of transcription saving.
Turn all three off for captions only. Results always remain in floating
captions. If an output becomes unavailable, the other still works; polishing failure
keeps raw text local without typing or sending it. See the
[dictation guide](docs/live-transcription.md#voice-dictation-and-optional-llm-polishing).

RTC and local recording/dictation share native microphone capture by device but
use separate branches. RTC join/leave and mute gate publishing, not local capture;
Agora audio processing is enabled on RTC's custom track, while original recordings
stay unprocessed. Release RTC Microphone explicitly to relinquish its capture lease.

## Architecture

See the [architecture and feature guides](docs/README.md) for Android sharing,
Agora.Build sign-in, Vault storage, and the device-authentication protocol.

```
Sources/
  CStationCore/           # C shim for Swift-to-C++ bridge
  Menubar/
    main.swift             # App entry point
    AstationApp.swift      # App lifecycle, wiring handlers
    AstationHubManager.swift   # Business logic, Atem connections and sessions
    AstationMessage.swift      # Codable message types (encode/decode)
    AstationWebSocketServer.swift  # NIO WebSocket server
    AuthGrantController.swift  # Auth request approval flow
    AstationAccountAuth.swift  # Agora.Build sign-in (OIDC, Keychain session)
    RTCManager.swift           # Agora RTC audio management
    HotkeyManager.swift        # Configurable global voice/video shortcuts
    StatusBarController.swift  # macOS menubar UI
core/
  src/astation_core.cpp    # C++ core (session management)
  src/astation_rtc.cpp     # RTC audio processing
  include/                 # C headers
relay-server/
  src/main.rs              # Rust relay and HTTP API server
  src/vault_routes.rs      # Vault API handlers
  src/vault_store.rs       # Postgres/in-memory Vault storage
  migrations/              # Postgres schema migrations
```

### Dependencies

- **Swift Package Manager**: WebSocketKit, SwiftNIO, AgoraRtcEngine_macOS (auto-downloaded)
- **C++ Core**: CMake, Agora RTC SDK (auto-downloaded from SPM distribution on macOS)
- **Rust Server**: Axum, Tokio

## Configuration

Settings > Credentials manages named API keys and passwords for Atem hosts,
end-to-end encrypted on the Station: this Mac encrypts and signs each change, and
the hosts granted a Global or Git-project scope fetch its values with
`atem cred get`. Saves, updates, copies, deletion and host access need Touch ID or
the Mac password. The project picker combines encrypted suggestions from verified,
unlocked Atem devices with existing scopes; another Git remote can always be
entered manually. See the [credentials guide](docs/credentials.md) for setup,
host access and what each missing step means.

Atem can run on another machine. Pair with `atem pair`, compare the safety code
on both machines, then click **Pair with Touch ID** on the Mac,
or choose **Use Mac Password...** to authenticate in macOS's system dialog.
Check `atem status` for verification; a connected session alone does not
establish device trust. `atem cred unlock` requests key access
from this Mac, and `atem cred projects` sends Git-project suggestions. Use a
provisioned Astation build for protected storage; the ad hoc development app
does not provide the required Keychain access. See
[personal-team local signing](docs/atem-device-verification.md#personal-team-local-signing).

Settings > Devices and Security has four tabs:

- **Devices** lists the Macs, phones and tablets on your account, each with its
  role and when it was last seen. **Add Phone or Tablet…** adds one. A device's
  ⋯ menu holds what you can do to it: **Make Manager…**, **Change Access…**,
  **Merge…**, **Remove Device…** and, on this Mac's row, **Rename This Mac…**.
  **Change Access…** sets a device to View only or Can control agents, and asks
  for Touch ID. Choosing either for a manager takes its manager access away,
  and the account key changes by itself. A device that asks to be a manager
  shows a line at the top with **Review…**. While Astation runs, a manager Mac
  sends the account keys by itself to another manager that lacks them.
- **Encryption** shows the account key's status. The first key is On from the
  account's first backup. After a device or host is removed, Astation changes
  the key in the background and each connected host moves to it. This does not
  change Atem credentials. See [account key](docs/credentials.md#account-key).
- **Recovery** has the Recovery Kit, the encryption recovery key and both
  restores.
- **This Mac** has **Rename…**, which sets the name your phones and other Macs
  show for it (an empty name goes back to the computer's own), the Station
  check, and a repair button only when a repair is needed.

Sign in through Astation's menu or Settings. The app opens a browser for
Agora.Build sign-in and keeps the session in the Keychain. See
[Agora.Build login](docs/agora-build-login.md) for the account and server settings.

For relay deployment, Vault storage, and API configuration, see the
[relay-server README](relay-server/README.md).

## Development

Use the local development script to build and run the menubar app:

```bash
# Rebuild all C++ and Swift build products, then launch.
./scripts/run-dev.sh --force-build

# Incrementally build Swift and launch; build the C++ core if missing.
./scripts/run-dev.sh

# Incrementally build both components without launching.
./scripts/run-dev.sh --build-only

# Rebuild everything without launching.
./scripts/run-dev.sh --force-build --build-only
```

Swift source changes are picked up on every run. Use `--force-build` after changing
C++ code to rebuild both components. Forced builds use CMake's `--clean-first`
and `swift package clean`, while retaining downloaded dependencies and Agora SDKs.
The script resolves the repo root from its own location: from another directory,
invoke it using its absolute path. Install CMake with `brew install cmake`, or set
`CMAKE=/path/to/cmake`. Existing CMake SDK settings are preserved; optional
`AGORA_SDK_DIR` and `AGORA_SKIP_DOWNLOAD` environment variables override them.
Quit any existing Astation instance before launching the development build.
The script creates a signed `.build/Astation Dev.app` and launches it through
LaunchServices so macOS attributes microphone/screen/audio permissions to Astation. Quit
from Astation's menu to stop it; Ctrl+C only stops the launcher.
A failed build stops the script without launching an older executable.

```bash
# Run these from the repo root after building both components.
ctest --test-dir build --output-on-failure
swift test --package-path native-remote
swift test
```

## Related Projects

- [Atem](https://github.com/Agora-Build/Atem) -- A terminal that connects people, Agora platform, and AI agents
- [Chisel](https://github.com/Agora-Build/chisel) -- Dev panel for visual annotation and UI editing by anyone, including AI agents
- [Vox](https://github.com/Agora-Build/Vox) -- AI latency evaluation platform

## License

MIT
