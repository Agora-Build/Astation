# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

Astation is a macOS menubar app that manages Atem hosts for an Agora.Build account. It pairs and verifies hosts, signs the account device list as a manager, keeps custody of host credentials, and carries agent sessions and chat over encrypted r9 channels. `relay-server/` is the Station that apps and hosts connect through; `mobile/` holds the iPhone and Android manager apps.

## Build Commands

The local development runner resolves paths relative to the repository:

```bash
./scripts/run-dev.sh                           # Incremental Swift build, then launch; build C++ if missing
./scripts/run-dev.sh --force-build             # Clean/rebuild both C++ and Swift, then launch
./scripts/run-dev.sh --build-only              # Incremental C++ and Swift builds without launching
./scripts/run-dev.sh --force-build --build-only # Clean/rebuild both without launching
```

CMake is required when building the core (`brew install cmake`, or set `CMAKE`
to its executable path). The script preserves cached SDK settings; optional
`AGORA_SDK_DIR` and `AGORA_SKIP_DOWNLOAD` environment variables override them.
Forced builds retain downloaded dependencies and SDKs. Use `--force-build` after
changing C++ code. Run `ctest --test-dir build --output-on-failure` and `swift test`
from the repository root after building.

Manual build commands:

```bash
# 1. Build C++ core library
mkdir -p build && cd build
cmake .. -DBUILD_TESTING=ON
make -j$(sysctl -n hw.ncpu)
ctest --output-on-failure    # Run core tests
cd ..

# 2. Build Swift app
python3 scripts/check-atem-client-apple.py --install # Verify/install the pinned prebuilt r9 client
swift build                  # Debug build
swift build -c release       # Release build
swift run astation           # Run app

# 3. Build Rust relay server (optional)
cargo build --manifest-path relay-server/Cargo.toml
```

## Architecture

### Source Structure

```
Sources/
  CStationCore/                    # C shim for Swift-to-C++ bridge
    include/module.modulemap       # Module map for Swift interop
    shim.c                         # C wrapper functions
  Menubar/
    main.swift                     # App entry point (NSApplication)
    AstationApp.swift              # App lifecycle, wires handlers
    AstationHubManager.swift       # Business logic, Atem connections and sessions
    AstationMessage.swift          # Codable message types (encode/decode)
    AstationWebSocketServer.swift  # NIO-based WebSocket server
    AuthGrantController.swift      # Auth request approval flow
    AstationAccountAuth.swift      # Agora.Build sign-in (OIDC, Keychain session)
    RTCManager.swift               # Agora RTC audio management
    HotkeyManager.swift            # Global hotkeys (Ctrl+V, Ctrl+Shift+V)
    StatusBarController.swift      # macOS menubar UI
core/
  src/astation_core.cpp            # C++ session management
  src/astation_rtc.cpp             # RTC audio processing hooks
  include/astation_core.h          # Public C header
  include/astation_rtc.h           # RTC C header
  tests/session_manager_test.cpp   # Core unit tests
relay-server/
  src/main.rs                      # Rust relay and HTTP API server
  src/routes.rs                    # Auth routes
  src/session_store.rs             # In-memory session storage
third_party/
  agora/                           # Vendored Agora SDKs (gitignored)
```

### Key Components

**Android Device Sharing** (`AndroidDeviceManager.swift`, `AndroidSharingServer.swift`,
`AndroidDevicesView.swift`): Tools > Device Sharing opens it in its own window.
The manager discovers the local ADB executable, polls devices, handles wireless
pairing, and owns sharing configuration. The NIO proxy forwards a selected local
IPv4 address/configurable port (default 5038) to `127.0.0.1:5037`. Remote development
machines use `adb -H <mac-ip> -P <sharing-port>` or `ADB_SERVER_SOCKET`; `adb connect`
is used only for the Mac-to-phone wireless connection. Access applies to the whole
local ADB server. The listener uses network/VPN access controls, independently of
Atem pairing. Sharing stops on address loss or app quit and starts off after
relaunch. Keep UI/docs network-neutral and refer to "this Mac" and "your development
machine". See `docs/android-device-sharing.md` for validation limits.

**Atem credentials** (`CredentialPages.swift`, `CredentialStores.swift`, `AtemCredentialService.swift`, native-remote
`RemoteCredential*.swift`): `RemoteCredentialCustodian` is a manager's client for Atem's end-to-end
credentials (Atem `designs/credentials.md`): four scopes (global, host, project, repo), named values and
connections, and the list of names. It keeps the keystore (keys, floors, used key ids, a
signed-but-unconfirmed commit's exact bytes), builds every commit and grant with the shared core
(`CredCommit`), and commits to the Station's `/api/remote/v1/logs/:genesis/cred` routes. The core says
which confirmation a commit asks: a routine one is signed with no prompt, a fresh one after one Touch ID.
Settings › Credentials (`AccountCredentialsView`: named values by scope, under the connections' rows) and
Settings › Connections (`AccountConnectionsPage`: Agora Console) read and save through the stores in
`CredentialStores.swift`; `CredentialPages` gives both their stores and what was saved for Agora Console.
They are given no Projects and no agents' requests yet. The Mac keeps the keystore
in the data-protection Keychain (`build.agora.astation.atem-credentials-v2`, account
`<data account>/<genesis>`), signs with its Secure Enclave key, and keeps each host's verification
certificate (`build.agora.astation.atem-host-ceremonies-v1`) for the Station. The
relay's Postgres suite replays `relay-server/src/credentials/fixtures/astation-writes-v1.json`; regenerate
it with `ASTATION_WRITE_CRED_FIXTURE=1 swift test --package-path native-remote --filter RemoteCredentialRelayFixtureTests`.

**AstationHubManager** (`AstationHubManager.swift`): Central business logic:
- `connectedClients: [ConnectedClient]` - tracked Atem connections
- `broadcastHandler` - sends to all clients
- `sendHandler` - sends to specific client by ID
- `handleMessage(_:from:)` - dispatches incoming messages

**AstationMessage** (`AstationMessage.swift`): Codable enum with manual encode/decode:
- Uses `type`/`data`/`timestamp` top-level keys
- Each case has its own nested CodingKeys enum (e.g., `TokenRequestKeys`)
- Pattern: add case to enum + `MessageType` + encode switch + decode switch + CodingKeys

Message types:
- `projectListRequest/Response` - project management
- `tokenRequest/Response` - Agora token generation
- `authRequest/Response` - authentication grant flow
- `videoToggle` - media state
- `heartbeat/pong` - keep-alive
- `statusUpdate` - connection status
- `atem_instance_list` - peer broadcast
- `credentialProjectListRequest/Response` - Git-project suggestions from a host
- `verify*`, `deviceVerified` - host verification
- `custodyUnlockRequest/Grant/Denied` - credential custody
- `session`, `terminal`, `agentChat` - agent traffic, only inside an r9 channel

Retired commands (mark tasks, voice, Claude launch, user commands, `agentInput`, the agent list) are still
decoded so the hub can refuse them with `unsupported_version` instead of dropping the link.

**AstationWebSocketServer** (`AstationWebSocketServer.swift`):
- NIO-based WebSocket server with HTTP upgrade handler
- `sendMessageToClient(_:clientId:)` - targeted send
- `broadcastMessage(_:)` - send to all
- Listens on configurable host/port (default: 0.0.0.0:8080)

### Dependencies

- **Swift Package Manager**: WebSocketKit (Vapor), SwiftNIO
- **C++ Core**: CMake build, links against Agora RTC SDK
- **Rust Server**: Axum, Tokio, Serde (auth web fallback)
- **Agora SDKs**: RTC + RTM macOS frameworks (vendored in `third_party/`, gitignored)

## Offline / pre-downloaded SDK

- Skip auto-download and use a local SDK root:
  `cmake -S . -B build -DAGORA_SKIP_DOWNLOAD=ON -DAGORA_SDK_DIR=/path/to/sdk`

## CI

A push to any branch runs CI, and Mobile when mobile paths change. A push to a
branch that already has an open PR is skipped, because the PR's run covers it.
The Claude and Codex review workflows run only after a PR's CI succeeds, so
open a PR when a change is ready for review. A push to main deploys the Station.
Branch pushes and PRs skip the macOS build when only `relay-server/` (or mobile
and webapp) changed, and skip the relay suites when nothing under `relay-server/`
changed. Shared fixtures (`designs/protocol/fixtures/`, `native-remote/`, the
credential fixtures) and `ci.yml` run both. Main and dispatched runs run everything.

## Release Process

Follow [the macOS release runbook](docs/releases.md) before creating a tag.
Public distribution requires Developer ID Application/Installer identities,
an authorized distribution profile for Keychain access, and notarization.
The paid personal account is not available as of 2026-10-11, so release
publication is blocked. Keep the existing provisioned Local.app for testing.

`.github/workflows/release.yml` checks signing prerequisites, builds the C++
core and Swift app, signs and notarizes the app and installer, and checks
protected Keychain access and Gatekeeper. A manual rehearsal uploads artifacts
without publishing; a verified `vX.Y.Z` tag publishes the release and any
changed Docker images. See the runbook for secrets, validation and commands.

## Adding a New Message Type

1. Add case to `AstationMessage` enum
2. Add raw value to `MessageType` enum
3. Add encoding in `encode(to:)` switch
4. Add decoding in `init(from:)` switch
5. Add private CodingKeys enum for the nested data
6. Handle in `AstationHubManager.handleMessage(_:from:)`
