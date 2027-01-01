# Account identity integration

The macOS app signs in to the configured Agora.Build Portal and the selected
Station. Account sign-in and account switching use one browser approval for both resources.

**October 2026 baseline.** Development URLs were `https://dev.agora.build` and
`https://auth.dev.agora.build`; discovery and the portal auth configuration are
reachable as of 2026-10-23. The login/project integration and registration
handoff are in [agora-build-login.md](../../docs/agora-build-login.md), reviewed
against Auth PR #8 `edef0b8` and Portal PR #13 `a211c7a`. App APIs use
`/api/v1/...` and the resource is the exact Portal origin, without a trailing
slash. Portal login worked before that audience/API migration; the new grant
needed sign-in again. At that point the separate Station grant/deployment and
live relay recovery ceremony still needed verification. Shared handoff: vault `v-xZDT9aGD`.

<a id="one-confirmation-for-astation-sign-in"></a>
## One confirmation for Astation sign-in

**Owner decision.** Replace the two macOS sign-in confirmations with a single
approval for the Portal and selected Station. This applies to Sign in and
Switch Account for linked and unlinked accounts. The previous two-account
switch on Truck provides the acceptance baseline.
[Interactive confirmation design](account-confirmation.html) ·
[Switch Account acceptance](https://github.com/Agora-Build/Portal/issues/52#issuecomment-7447196213)

### What the person sees

After the person signs in or chooses an account, show its display name and
account ID suffix, the requesting app, and the following access in the main
card. Use the verified origins for this request, including any custom port.

| Resource | Access shown before Continue |
| --- | --- |
| Agora.Build Portal · exact Portal origin | Read the account profile. For linked Agora Console projects, list names and App IDs and retrieve App Certificates to generate tokens on this Mac. |
| Selected Station · exact Station origin | Connect this Mac to the Station and access the account's device list and encrypted recovery data. |
| Continued access | Astation can stay signed in on this Mac. |

**Continue as [name]** approves the displayed resources together. **Cancel**
ends the attempt. Use the same conditional project wording for linked and
unlinked accounts. Linking Agora Console stays a separate action in the
Portal. The confirmation can be rendered from the authorized request without
looking up a person's linking status. Sign-in identifies the account.
Existing device verification, integration approval and agent-control checks
still govern those actions.

The dev example uses `dev.agora.build` and `station-dev.agora.build`.
The release example uses `agora.build` and `station.agora.build`. A custom
Station shows its own registered origin. Changing the selected Station calls
for approval of the new origin. The environment picker in the prototype is a
review control. On the live page Auth displays the requested origins and the
person can continue or cancel.

### Native request and issuer contract

Auth and Astation agreed on one RFC 8707 grant covering both resources. Auth owns
the live confirmation page and code issuance. The Portal and Station each
consume their existing single-audience bearer tokens. [Issuer contract](https://github.com/Agora-Build/Auth/issues/27#issuecomment-7454008562)

1. **Authorize.** The Mac sends one code-flow request to the discovered
   authorization endpoint. It includes the registered native client and
   loopback redirect, state, nonce, an S256 PKCE challenge, and two RFC 8707
   `resource` parameters. Their values are the exact Portal origin and the
   selected Station origin. The requested scopes are
   `openid profile offline_access integrations:read integrations:approve agora:projects agora:certificates stoa:rooms astation.remote`.
   The phones send the same request with their own client and callback.
   Sign in requests `prompt=consent`. Switch Account requests
   `prompt=select_account consent` so the person chooses an identity before
   reviewing access.
2. **Approve.** Auth checks both resources and their scope assignments
   against the client registration, including the selected custom Station
   and its port. It renders the verified origins on one page. On Continue,
   bind the selected subject, both resources and their scopes to the one
   outstanding code, client, redirect, nonce and PKCE challenge. Denying
   either resource cancels the attempt. A prior browser session cannot grant
   the second resource. Console linking is a separate Portal action.
3. **Redeem once for the Portal.** Post the code, client ID, redirect URI,
   PKCE verifier and the Portal `resource` to the token endpoint. Auth returns
   a nonce-bound ID token, a Portal access token and the initial refresh token.
4. **Request the Station token.** Post `grant_type=refresh_token`, the same
   client ID, the initial refresh token and the exact selected Station
   `resource` to the same endpoint. Auth returns a Station access token and
   the next refresh token. Validate the subject, issuer, client, single
   audience, lifetime and API scopes of each signed token. The Portal receives
   `integrations:read integrations:approve agora:projects agora:certificates stoa:rooms`; the Station receives `astation.remote`.
   After both tokens validate, one Keychain write stores the approved resources
   and latest refresh credential. Access tokens are cached in memory by resource.
   Serialize subsequent rotations across both audiences. Persist a pending
   marker before sending the current refresh credential and replace it on success.
   For the initial Station request, Auth checks the selected target before spending
   the refresh token. Only HTTP 400 with `invalid_target` permits one retry.
   A 5xx, timeout or lost connection ends the attempt. On a later Station
   refresh, `invalid_target` preserves the current credential for the Portal.
   Restart or uncertain delivery requires sign-in if that marker is still present.
5. **Cancel or fail.** An ordinary cancellation preserves a valid login.
   If Auth signed out the old identity during Switch Account, return the
   existing post-switch cancellation signal. A cancelled-after-switch or
   indeterminate browser switch clears the previous local identity. A
   missing grant, validation failure or changed Station ends the attempt.
   There is no second browser request, capability probe or legacy fallback.

### Joint dev acceptance

Auth/Portal confirmed the resource and scope contract, disclosure text and
registration requirement for custom Stations. Deploy issuer
support before distributing the replacement Mac app. Verify fresh Sign in and
Switch Account with linked and unlinked users. Count one resource confirmation
after authentication or account selection. Check built-in and registered custom
origins, cancellation before and after switching, refusal of an unregistered
Station, code replay, interleaved resource refreshes and access to each intended API.
The HTML file is a review prototype. Live approval belongs on the Auth origin.

## Separate accounts and service connections

The agora.build portal grant reads the linked Agora account's projects and
fetches certificates on demand. At the user's request, native token generation
uses the shared local Atem library, with previously loaded project credentials
stored in the device-only Keychain for offline use. The cache is isolated by
account and environment and cleared on sign-out; it conveys no relay or device
authority. Upstream Agora tokens remain on the portal.
Relay account/recovery requests use the Station-audience access token from the same
grant and subject. Previously consented legacy service credentials remain
isolated for existing Atem consumers; neither account token substitutes for
those credentials. No direct Agora login remains in the native UI.

Native login uses issuer discovery, a public client, PKCE S256, state and nonce,
and a random-port `http://127.0.0.1:<port>/callback`. It requests the registered
API `resource` and scopes. `offline_access` requires `prompt=consent`.
Configuration comes from the operator's actual client/resource registration;
the example Atem client in Auth's documentation is not an Astation registration.

Discovery must match the configured issuer exactly. Back-channel endpoints
stay on its origin; HTTP is allowed only for explicit loopback development.
Token requests follow no redirects, carry no ambient cookies, and use bounded
responses. The callback accepts GET on the exact path, a single matching state
and a single code; unsolicited requests never finish the pending login.

The app verifies ES256 access and ID tokens against discovered signing keys,
including token type, issuer, audience, lifetime, scope and ID-token nonce.
The stable subject is Auth's permanent `ab` + Crockford ULID identity, never email.
Access tokens stay in memory; refresh credentials and account/configuration
binding are stored in the device-only Keychain. Refreshes are
serialized and share one in-flight operation. A rotated refresh token is saved
before its access token is exposed. An uncertain refresh or failed persistence
requires sign-in; an old refresh token must not be sent again. Sign-out fences
late refresh/login replies and does not remove device keys or recovery state.
Portal 401s share a single refresh and one retry; `reconnect:true` instead
retains the Agora.Build login and asks for Agora Console reconnection.

## Live pairing bootstrap gap (2026-10-28)

The [pairing and service authorization design](pairing-and-service-authorization.md)
records the owner-approved separation, guided native flow, diagram, trust
boundaries, candidate v1 wire and joint tests. The native candidate is
implemented and running. Atem has prepared a corrected trial receiver;
its wire confirmation, committed source pin and real ceremony remain required.

The provisioned native app reaches the selected dev Station. For the
`DP4E-QG58` attempt, the native log records the dev WebSocket URL at
18:22:01.996 UTC; the Station records the native owner joining the host's
existing pairing room at 18:22:02.051 UTC. The host subsequently times out.
Changing the relay URL is not the remedy for this attempt.

The native `connectToRelay` path in that running build called `sendCredentials`, which
requires the legacy Agora service session. With only Agora.Build login, it
logs `No session - skipping credentialSync` and sends no identity handoff.
Read-only inspection of joint Atem source `e7dff6d` confirms its
`runtime/ops.rs::credentials_from` waits for `CredentialSync` before learning
the Astation identity and opening its authenticated identity connection.
Pairing therefore still depends on an obsolete service-token prerequisite.

The joint correction must separate host pairing from optional upstream
service credentials. A token-free, explicitly versioned bootstrap may supply
the native routing identity; it must not grant device membership or supply
trusted account identity. The existing authenticated identity connection,
safety-code comparison, owner authentication and signed membership ceremony
remain required. Access tokens and the shared refresh credential must never be
substituted into legacy `credentialSync`, and empty or fabricated credentials
must not be used to make the old receiver proceed.

Atem owns the receiver and CLI state changes; Astation owns the sender and
visible pairing progress/errors. The native candidate removes automatic
credential sharing, correlates the introduction with the identity link and
waits for the existing durable verification callback. The candidate message
shape and new joint host pin require confirmation on Atem #81 before the
real joint ceremony. Regression
coverage must include Agora.Build-only login with no legacy session, refusal
without the required native account state, expired/missing rooms, disconnect,
account/relay changes during asynchronous work, duplicate attempts, and
absence of account bearer/refresh tokens from pairing traffic.

The first token-free live trial completed the introduction at 20:43:10 UTC.
Its identity authentication was then correctly refused: Atem had omitted
`atem_id` on the code socket, so its assigned route did not match the explicit
host ID on the identity socket. [Atem's corrected trial](https://github.com/Agora-Build/Atem/issues/81#issuecomment-6480336199)
uses the same ID on both. Native's 21 pairing-state tests and two opt-in
deployed-Station route tests pass; those tests do not perform real consent.
The corrected trial reached native enrollment, but the host declined its
half and discarded that attempt's channel key. Retrying with a fresh key at
the same generation is correctly invalid. See the
[pairing retry lifecycle](pairing-and-service-authorization.md#implementation-and-verification-status).
Joint verification and a committed host pin remain open.

## Relay boundary

The relay accepts API access tokens only: ES256, `typ=at+jwt`, the configured
issuer and resource audience, unexpired lifetime and required scope. ID tokens,
opaque userinfo tokens and Agora service tokens cannot pass this check. The
configured issuer supplies discovery; a token cannot select an issuer or key
URL. JWKS are bounded, cached for at most 60 seconds and refreshed with a
bounded cooldown for unknown keys. Expired caches fail closed during outages.

Every `(issuer, subject)` maps to a durable internal login principal. The
migration records existing Agora subjects in the `legacy:agora` namespace
without changing any data-account IDs, device IDs, signed roots, K, ciphertext,
pending recovery operations or merge requests. New OIDC identities cannot
collide with or silently claim those legacy bindings. A registered device's
login principal cannot be changed by ordinary registration; an explicit
verified migration is required. No email matching or automatic account merge.

Integration policy, API tokens and sealed service-key context retain the
external issuer and owner subject. Recovery storage and proved host routes
use the existing internal principal. Provisioning, readiness and hosted
connections resolve that owner through an exact, read-only `(issuer, subject)`
lookup before accessing recovery records or registering channel ownership.
A feed or service request cannot create an identity, fall back to a bare
subject, select another issuer or alias a principal as a subject. Missing
bindings and storage failures deny access without rotating service keys or
moving account data. Regression fixtures deliberately use different external
owners and storage principals.

Login grants visibility to stored signed logs and sealed backups. Membership,
genesis, device keys, host-signed freshness proofs and recovery signatures
remain authoritative for trust and key access. The relay never approves a
device or an encryption transition merely because login succeeded.

Sensitive operations requiring recent authentication must receive a verified
`auth_time` proof. Token `iat` is not such a proof. If Auth does not include
`auth_time` in API tokens, those operations remain unavailable rather than
treating a refresh as fresh owner authentication.

The user confirmed retaining Agora.Build login for the current work. A relay
may be self-hosted or shared while keeping this admission gate, provided its
issuer/resource/scope are explicitly registered. A custom URL alone is not a
trusted token destination. Sharing the service grants no device membership,
decryption key or authority over another user's hosts. No login-free admission
or r9 wire change is introduced here.

## Deployment gate

Register the native Astation public client, loopback redirect, API resource and
scope in Auth's private client configuration. Configure matching app and relay
values, verify issuer discovery from both, and test one sign-in end to end.
Legacy `AGORA_ACCOUNT_*` settings remain unset. No guessed Agora userinfo URL,
identity bypass, re-pair or key reset is part of this integration.

Before production rollout, inventory legacy bindings. Existing bindings are
retained and changes are refused until their explicit migration is approved.
Before claiming #63 resolved live, run the isolated retained r9 verification
operation against the provisioned app and deployed relay. Atem #93 and the
remaining r9 admission gates are separate; this change does not enable them.

## Validation (2026-10-21)

- App: 977 tests, 14 environment-dependent skips, zero failures.
- Native adapters: 87 tests, zero failures. Real P-256 signatures cover token
  validation, signing-key rotation/outages, callback state/nonce, concurrent
  refresh, lost replies, persistence faults and sign-out races.
- Relay: 487 passed, 113 environment-dependent tests ignored in the general
  run. Four account Postgres cases pass separately against disposable schemas,
  including namespace isolation, restart-stable mappings and legacy migration
  preserving grouped data-account IDs and recovery records.
- The signed-token HTTP test covers registration and recovery, wrong-account
  refusal and retrying the exact operation after a signing-key outage.
- All four account boundary tests pass in the provisioned personal-team host,
  including loopback callbacks and Data Protection Keychain read/update/delete
  under a disposable service. The unprovisioned suite skips that Keychain case.
- Two build-metadata tests pass. No live account items or pairing state changed.

The configured dev issuer and portal now answer unauthenticated checks. No
completed user login, deployed Astation client/resource registration or matching
relay configuration has been confirmed. These tests establish the implementation against controlled
issuers, not a completed production login or live r9 verification ceremony.
