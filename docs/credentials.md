# Atem Credentials

Open Astation Settings and select **Credentials**. This editor keeps named API
keys, passwords, PEM text and JSON values for your Atem hosts, end-to-end
encrypted. The Mac encrypts each value and signs every change; the Station keeps
only ciphertext, signed statements and HMAC'd names; and only the hosts you grant
a scope can open its values, with `atem cred get`.

The panel needs three things, and says which one is missing:

- You are signed in to your Agora.Build account for the selected Station.
- The account has a device list on this Mac (pair a host or set up recovery).
- This Mac is a current manager of that list with a P-256 (Secure Enclave) key.

The scope keys live only in this Mac's protected Keychain (a provisioned build,
this device only, never synced), not in the Recovery Kit. If they are lost, or
another manager wrote the account's credentials, the panel offers to take over:
new keys at counters far above the old ones. Hosts can fetch again once granted,
but earlier values cannot be read and must be entered again.

## Add and update

1. Click **Add Credential** and enter a name such as `OPENAI_API_KEY`. Names use
   letters, digits, `.`, `_` or `-`, start with a letter or digit and are at most
   64 characters.
2. Leave **Use project scope** unchecked for Global. For a project credential,
   check it and choose a project from the editable list, or enter the Git remote or normalized key, such as
   `github.com/owner/repo`. HTTPS, SSH and `git@host:owner/repo.git` forms
   normalize to the same scope. A `local:` project has no scope.
3. Paste the value. **Show multiline value** opens a text editor for PEM, JSON
   or multiline values. Values retain their exact whitespace and may contain
   up to 64 KiB of UTF-8 text. `ANTHROPIC_BASE_URL` must be an `https://` URL
   with a DNS host name; `ANTHROPIC_API_KEY` and `ANTHROPIC_AUTH_TOKEN` must be
   visible ASCII, and a scope holds only one of the two.
4. Click **Save Securely**. Touch ID or your Mac login password approves the
   change; the prompt names it and the hosts that receive grants. The value is
   encrypted on this Mac before anything leaves it.

To replace a value, select its row and click **Update**. The saved value is not
displayed in the editor; enter a replacement. The version increases with every
save and is never reused, even after a delete. **Last Fetched By** shows the
newest host fetch from the Station's fetch log.

## Host access

Selecting a credential shows its scope's hosts. Each current host of the account
is listed with its state:

- **Granted**: it can fetch this scope's values.
- **Not yet granted**: it is ticked, but holds no grant yet. Click **Grant Missing**.
- **Not granted**: it is not ticked for this scope.
- **Needs verification**: the Station holds no certificate this Mac can check for
  it. Run `atem pair verify` on that host; Astation uploads the new certificate.
  Hosts verified before this version have no stored certificate and need this once.

Tick or untick hosts and click **Save Access**. Adding a host sends its grant.
Removing one gives the scope a new key, encrypts its values again under it, and
grants the remaining hosts in the same change; the removed host gets nothing new.
A new Global scope is granted to every current host; a new project scope to the
hosts that reported that project only; when none did, no host is ticked until you
tick one.

## Project suggestions from Atem

The project list combines repositories reported by verified Atem devices with
scopes already used by saved credentials. You can always type another Git remote
to add a credential for a project that is not listed; no connected Atem is needed.

### Pair and report from another machine

1. On the Mac, run a current, provisioned Astation build, sign in, and confirm
   its account/relay connection is available.
2. On the Linux machine or other Mac, run `atem pair`. Use `atem pair --save`
   if shared sign-in credentials should remain usable after Astation disconnects;
   without saving, they have a five-minute grace period after disconnection.
3. Approve pairing in Astation and compare the complete safety codes. Type `y`
   in Atem; on the Mac click **Codes Match**, then use Touch ID in that window
   or click **Use Mac Password...** for macOS authentication.
   Either side can finish first. Save and confirm the complete recovery kit
   if requested, and finish any key-escrow/unlock approval.
4. Check `atem status`: the device must be verified, and its key agent
   must be unlocked before reporting projects. **Connected** or **Paired with
   Astation** alone does not establish either state.
5. In the Git repository on the Atem machine, run:

   ```sh
   atem cred unlock
   atem cred projects
   ```

Unlock approval happens on the home Astation Mac, even when Atem runs on Linux.
Keep the command open while approving on the Mac; the wait is bounded to five
minutes. Saving shared sign-in does not unlock device keys indefinitely.
Open Settings > Credentials on the Mac, click **Add Credential**, enable
**Use project scope**, and select the repository. Use **Refresh** if needed.

### Client and key-agent versions

Use the updated Atem build with an unlocked key agent. Atem reports its current
Git repository and the projects it has remembered for this account when it
connects. Astation also requests an update when opening Credentials, opening an
editor or clicking Refresh. New suggestions do not replace the project or value
you are editing. A repo with no usable Git remote is not a project scope.

Older builds may report lowercase project names or lack reporting entirely.
After updating, run `atem cred lock` and `atem cred unlock` with the updated
binary to replace an older unlocked key agent, then run `atem cred projects`
in your repository or use the Atem TUI. The lock command wipes keys and stops
the agent; unlock starts the updated agent and asks this Mac for approval.
An older unlocked agent is never replaced automatically. Reporting does
not prompt for Touch ID or unlock keys automatically. Accepted suggestions can
remain available after a short-lived CLI disconnects, until Astation quits;
saved scopes remain available after relaunch.

Check `atem --version` and `atem cred --help` on the Atem machine. GitHub `main`
can be newer than the latest release; the npm package downloads the binary for
its published version. If a command is missing, install a release containing it
or build current `main` using the [Atem source instructions](https://github.com/Agora-Build/Atem#build-from-source).
Run the source binary explicitly, such as `./target/release/atem`, for every
upgrade command; building alone does not replace a global npm installation.
`atem status` marks an older running agent as **older build**.

Project names are encrypted to the verified Astation even when memory encryption
is off. They are suggestions, not device permissions. See the
[discovery protocol](../designs/credential-project-discovery.md) for trust and
revocation rules.

## Complete an encryption migration

Settings > Security > End-to-End Encryption controls the signed account state.
While **Turning on** or **Turning off** is displayed, use a current, verified
Atem and run `atem cred unlock` on its machine. This reconnects an already
unlocked device to finish a pending migration; `atem sync` alone only talks to
the relay. If interrupted, run the unlock command again.

Zero plaintext or obsolete fields are progress counts, not confirmation that
encryption is On. Atem verifies migrated content before sending a signed
completion. Astation captures the authenticated context, journals accepted
completion and durably commits the final state after checking current device
trust and cryptographic prerequisites. Atem can then disconnect; retries and
duplicate reports are safe. Confirm the final **On** or **Off** state on the Mac.
See the [migration lifecycle](../designs/e2e-encryption.md).

The relay is transport/storage, not the authority for device identity or
encryption state. With encryption on, shared memory, skills and vault content
are encrypted before reaching it, while routing identifiers, timestamps and
ciphertext sizes remain visible. Migration cannot prove erasure of old
plaintext backups. Turning encryption off migrates shared content to plaintext;
it does not alter Atem credentials. Atem's local `knowledge.db`
remains plaintext with mode 0600.

## Copy and delete

Select a row and click **Copy Value**, then approve with Touch ID or your Mac
login password. Astation reads the value from the Station, checks its signed
row, manifest and directory, and opens it with this Mac's scope key. The
clipboard clears after 30 seconds or app termination, provided it still
contains that copy. A later clipboard change is retained.

Select **Delete**, confirm and approve to remove the credential; hosts can no
longer fetch it. Deleting a scope's last credential removes the scope and its
host access too. Cancelling or failing authentication changes nothing.

If the Station changed while you were approving, Astation reads it again and
asks you to approve the rebuilt change. If the Station answers with credentials
older than ones this Mac already saw, nothing is trusted or changed.

## Credentials saved only on this Mac

Earlier versions of Astation kept credentials only in this Mac's Keychain. If any
remain, the panel offers **Move to Station…**: it lists what moves (a name Atem
can't take, such as `my key`, moves as `my_key`) and what can't. One approval
encrypts, signs and commits them together; only then are they removed from this
Mac. When there are none, nothing is shown.

## Boundaries

Astation writes and grants; Atem hosts read with `atem cred get` and verify every
statement themselves (see Atem's
[encryption design](https://github.com/Agora-Build/Atem/blob/main/designs/e2e-encryption.md)).
Atem credentials are separate from Agora account sign-in, from account-data
encryption and from the shared-notes vault. Save secrets here rather than in
memory, skills, instruction files or shared notes.

## Local build and validation

Use full Xcode with your personal account signed in and an Apple Development
certificate for your Personal Team. Keep the same team and bundle identity when
updating an existing installation so it retains access to its Keychain items.
Quit the running Local.app, then in its worktree run:

```sh
PERSONAL_TEAM_ID="YOUR_10_CHARACTER_TEAM_ID"
bash scripts/run-dev.sh --build-only
bash scripts/verify-local-signing.sh "$PERSONAL_TEAM_ID"
open ".build/Astation Local.app"
```

Replace the placeholder with your Personal Team ID. The signing helper uses
only that team and packages `build.agora.astation.local.<lowercase-team-id>`;
it does not select an organization/enterprise team automatically. See
[personal-team signing](atem-device-verification.md#personal-team-local-signing)
for provisioning, profile renewal and signing checks. Automated tests use synthetic
credentials and remove their temporary Keychain item. No real credential is
needed for testing.

See [the lifecycle and storage design](../designs/credentials-ui.md) for
authorization and persistence invariants, and the
[Atem user guide](https://github.com/Agora-Build/Atem/blob/main/docs/credentials.md)
for its pairing, upgrade and migration workflow.
