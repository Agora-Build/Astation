# Architecture and Feature Guides

These documents describe current behavior, architectural decisions, and remaining
work. Completed implementation checklists are available in Git history.

| Document | Why it is retained |
| --- | --- |
| [Agent handoff](agent-handoff.md) | Remaining work, encryption publication, SSO direction, and validation/operations follow-ups |
| [macOS releases](releases.md) | Paid personal signing prerequisites, Keychain authorization, notarization, rehearsal, publication and current release blocker |
| [Atem device verification](atem-device-verification.md) | Safety codes, unlock custody, Touch ID unlock, personal-team signing, and cross-machine tests |
| [Credentials on this Mac](credentials.md) | Keychain editor, remote Atem pairing/unlock, project suggestions and capitalization, account key status, and local signing |
| [Credential project discovery](../designs/credential-project-discovery.md) | Editable picker, encrypted Atem project reports, account isolation, and metadata lifecycle |
| [Projects, messages and tasks](../designs/projects/README.md) | The simplified design for v0.20.0: statuses, projects, scopes, Devices and Security, the Agents window, and Atem's [credentials](../designs/projects/atem-connections.md) and [commands](../designs/projects/atem-commands.md) |
| [Account encryption on the Mac](../designs/e2e-encryption.md) | K rotation v2: hint answering, pairing grants, rotation and the Station's account states |
| [Relay identity](astation-relay-identity-handoff.md) | Signing-key contract, durable pairing protocol, reconnect behavior, and recovery runbooks |
| [Android device sharing](android-device-sharing.md) | Connection model, setup, lifecycle, and pending phone/IDE validation |
| [Local audio recording](audio-recording.md) | Capture sources, original tracks, permissions, and practical Mac validation |
| [Live transcription](live-transcription.md) | Local/cloud captions, draggable floating window, model downloads, privacy, and validation |
| [Remote terminal control](remote-terminal.md) | View and control original Atem sessions, ownership, clipboard, and recovery |
| [Agent](agent-chat.md) | Offline browser preview and instructions for opening a live session in Astation |
| [Stoa](stoa.md) | Browser meeting and screen-sharing app, existing links, and future agora.build destination |
| [Screen sharing](screen-sharing.md) | ScreenCaptureKit capture, Agora publication, optional system audio, browser controls, and verification |
| [Unified agora.build identity](specs/2026-10-10-unified-agora-build-identity.md) | Proposed shared accounts for Astation, Atem, and Vox, provider linking, trust boundaries, and migration |
| [Vault storage design](vault-storage.md) | Storage semantics, persistence, caller resolution, and concurrency boundaries |
| [Device Authentication v2](specs/2026-07-21-device-authentication-v2.md) | Wire protocol shared with Atem and unresolved production blockers |
| [Relay device key recovery](relay-device-key-recovery.md) | Keychain access retries, authenticated signing-key repair, and the relay trust reset workflow |

For local builds and user setup, start with the [project README](../README.md).
For relay deployment and API configuration, use the
[relay README](../relay-server/README.md).
