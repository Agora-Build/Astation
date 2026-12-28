# Device Authentication v2

Status: implemented for identity-relay WebSocket clients.

The matching Atem implementation is in the Atem repository. Astation and Atem must be released together.

## Connection

Every Atem connects to Astation's identity room on the public WSS relay, also
from the same Mac. The first connection needs interactive pairing with a code.

## Protocol

Astation answers every new connection with:

```json
{
  "type": "statusUpdate",
  "data": {
    "status": "auth_required",
    "data": {
      "astation_id": "astation-...",
      "challenge": "64 lowercase hex characters",
      "transport": "relay",
      "protocol": "2"
    }
  }
}
```

The proof is lowercase hex HMAC-SHA256 over this exact UTF-8 string:

```text
astation-auth-v2\n<challenge>\n<astation_id>\n<atem_id>\n<session_id>
```

The HMAC key is the device session token and `session_id` is the saved session
UUID.

Astation compares proofs in constant time, binds legacy sessions to the first
`atem_id` that proves possession, and rejects reuse with a different device ID.
The relay path does not register `hello` as an authenticated client; `hello`
only causes Astation to issue a targeted challenge. The relay envelope
`atem_id` must exactly match the device ID in the authentication payload, and
an authenticated relay client cannot restart authentication with another
`hello` message.
The relay assigns every Atem WebSocket a random `connection_id`, announces
connect and disconnect events to Astation, and includes both IDs in every
envelope. Astation binds the challenge and authenticated state to that exact
connection generation. It echoes the `connection_id` on targeted responses;
the relay drops messages from stale sockets and responses for replaced sockets.
Authentication state and pairing UI are confined to the main queue.

Authentication input is bounded before proof or UI processing: `atem_id` is at
most 255 UTF-8 bytes, session and request IDs are at most 128 bytes, pairing
codes are at most 32 bytes, and HMAC proofs are exactly 64 hexadecimal bytes.
Empty values and control characters are rejected.
Relay challenges expire after two minutes and no more than 64 may be pending at
once.
Before loading existing device sessions, Astation verifies that `sessions.json`
is a current-user regular file, refuses symbolic links, and applies mode `0600`.

## Local state

Astation stores files under `~/Library/Application Support/Astation/`:

| File | Mode | Purpose |
|------|------|---------|
| `sessions.json` | `0600` | Device IDs, session tokens, and activity times |
| `identity.txt` | `0600` | Stable Astation routing identity |

The directory and `~/Library/Logs/Astation/` use mode `0700`. Astation log files
use `0600`. Network logging recursively redacts tokens, session IDs, proofs,
pairing codes, and common credential fields.

Atem stores paired device sessions in `~/.config/atem/sessions.json` with mode
`0600` under a `0700` directory.

## Operations

`atem pair` shows a code. The owner enters it in Astation, which shows an
approval dialog for the matching device. Later connections use the saved session
proof.

## Automated coverage

`DeviceAuthenticationTests` covers the cross-language HMAC test vectors, bounded
authentication input and private file modes. `RemoteTerminalHubTests` drives the
hub's relay authentication.

The relay test suite starts the real Axum WebSocket router on an ephemeral
loopback port. Its replacement-generation test connects Astation and two Atem
sockets with the same device ID, then verifies that the original socket closes,
stale targeted responses are dropped, the replacement routes messages in both
directions, and its disconnect event carries the active `connection_id`.

Run:

```bash
swift test --filter 'DeviceAuthenticationTests|RemoteTerminalHubTests'
cd relay-server && cargo test
```

The Atem repository adds the matching HMAC vector.

## Remaining production blockers

- Authenticate the Astation owner connection before the relay creates or takes
  over an identity room.
- Require the authenticated device session on Voice, LLM, Vault, and RTC owner
  APIs rather than accepting a bare session identifier.
- Add device naming, session rotation, revocation, and connection history UI.
