# Atem Credentials

**Settings › Credentials** keeps named API keys, passwords, PEM text and JSON
values for your Atem hosts, end-to-end encrypted. The Mac encrypts each value
and signs every change. The Station keeps only ciphertext, signed statements and
HMAC'd names. Every paired host sees the names and descriptions; a value goes
only to the hosts of its scope.

The page needs three things, and says which one is missing:

- You are signed in to your Agora.Build account for the selected Station.
- The account has a device list on this Mac (pair a host or set up recovery).
- This Mac is a current manager of that list with a P-256 (Secure Enclave) key.

The scope keys live only in this Mac's protected Keychain (a provisioned build,
this device only, never synced), not in the Recovery Kit. A manager sends them
by itself to another manager that lacks them while both run; until then that one
says it is waiting for them. If no manager holds them any more, saving is
refused.

## Scopes

Each credential is in one scope, and an agent gets the closest one: Git repo,
group, host, then Global.

| Scope | Which hosts get it |
| --- | --- |
| Git repo | The hosts of every group that has the repo |
| Group | The group's hosts |
| Host | That host |
| Global | Every paired host |

No hosts are ticked per credential. A host that joins or leaves a group gains
or loses its credentials with the same Touch ID, and a scope that loses a host
gets a new key. Groups, their hosts and their repos are set in the **Agents**
window. See [scopes](../designs/groups/README.md#21-scopes-git-repo-group-host-global).

## Add and change

1. Click **Add Credential…** and enter a name such as `OPENAI_API_KEY`. Names use
   letters, digits, `.`, `_` or `-`, start with a letter or digit and are at most
   64 characters.
2. Enter the value. It is kept exactly as typed, line breaks included, up to
   64 KiB. `ANTHROPIC_BASE_URL` must be an `https://` URL with a DNS host name;
   `ANTHROPIC_API_KEY` and `ANTHROPIC_AUTH_TOKEN` must be visible ASCII, and a
   scope holds only one of the two. For Codex, save `OPENAI_API_KEY` and, for a
   gateway, `OPENAI_BASE_URL`, which includes `/v1`, such as
   `https://openrouter.ai/api/v1`. Codex never receives the key; Atem's local key
   proxy adds it.
3. Add a description that tells agents what to use it for, and a service if
   several keys are for the same one.
4. Pick the scope and click **Save with Touch ID**.

A credential's ⋯ menu has **Change Scope…**, **Copy To…**, **Change Value…**,
**Make Default** for its service and **Delete Credential…**. Each asks for Touch
ID or your Mac login password. Cancelling changes nothing. The saved value is
never shown. The version increases with every save and is never reused, and each
row says which host last fetched it.

If the Station changed while you were approving, Astation reads it again and
asks you to approve the rebuilt change. If the Station answers with credentials
older than ones this Mac already saw, nothing is trusted or changed.

Agora Console's projects are shared in **Settings › Connections**, and are listed
above the named values.

## MCP servers

**Settings › Connections** also has your MCP servers: a web address, or a command
that its host runs. **Add MCP Server…** takes them typed in, or from the JSON that
a server's own instructions print. A server's keys are saved with it and shown
only as dots; **Settings › Credentials** lists them under the named values, where
**Change Value…** replaces one. Agents use a server through Atem and don't see its
keys. A server you untick stays saved, and agents you start afterwards don't get
it. Ticking asks nothing; every other change needs Touch ID.

## Agent tools

**Settings › Agent Tools** is what agents know from their start: the tools on
their hosts, and the rules for how they work together. A tool is a program that a
host has already; Atem tells an agent about it only where it is installed.
Knowing a tool isn't permission to use it. Ticks, places and removals save at
once; new or changed words need Touch ID.

## Memory and vaults

A group's page, in the Mac's **Agents** window and in **Agents** on a
phone, also has **Memory** and **Vault** tabs. Memory is short facts that agents
are told; a vault is shared notes that they read and add to. Both use the scopes
above, and each row says who saved or last wrote it and when.

You can add a fact or an empty vault, and use **Change Scope…**, **Copy To…** and
delete from a row's ⋯ menu. These save at once, without Touch ID. A vault's
entries are written by agents and `atem vault`, and aren't shown here.

**Delete Group** asks what to do with what is in the group: move its memory,
skills and vaults to Global, or delete them. Its credentials are deleted either
way. If something can't be moved, the group stays and nothing is lost.

Memory, skills and vaults are encrypted under the account key ([below](#account-key)).

## On a host

Agents read a value with `atem cred get` while the host is unlocked. To pair a
host on another machine:

1. On the Mac, run a current, provisioned Astation build and sign in.
2. On the other machine, run `atem pair`.
3. Approve pairing in Astation and compare the complete safety codes. Type `y`
   in Atem; on the Mac click **Pair with Touch ID**, or **Use Mac Password...**.
   Either side can finish first. Save and confirm the Recovery Kit if asked.
4. Check `atem status`: the device must be verified. **Connected** alone doesn't
   say so.

A host is Locked or Unlocked, shown on its page in the Agents window. Its ⋯ menu
has **Lock Host…** or **Unlock Host…**, and **Unlock Automatically**. On the
host, `atem cred unlock` asks your managers and waits up to five minutes, and
`atem cred lock` wipes the keys. See
[device verification](atem-device-verification.md).

## Account key

Settings > Devices and Security > Encryption shows the account key's status.
The first key comes with the account's first backup and is On at once. After
a device or host is removed, Astation rotates the key without asking; each
host moves to the new key in the background while it is connected, and
Settings counts the hosts on it. **Change Key…** starts the same rotation and
asks you to approve the backup. Before a new key counts, Astation seals what no
host did. Memories, skill versions and vaults that don't open, or whose repo
nobody can name, keep the change from finishing: Settings shows how many there
are and **Delete Unreadable Items…**, which deletes them after you confirm. See
[account encryption on the Mac](../designs/e2e-encryption.md).

The relay is transport/storage, not the authority for device identity or
encryption state. With encryption on, shared memory, skills and vault content
are encrypted before reaching it, while routing identifiers, timestamps and
ciphertext sizes remain visible. Migration cannot prove erasure of old
plaintext backups. Encryption stays on once an account has it; it does not
alter Atem credentials. Atem's local `knowledge.db` remains plaintext with
mode 0600.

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

See the
[Atem user guide](https://github.com/Agora-Build/Atem/blob/main/docs/credentials.md)
for its pairing, upgrade and migration workflow.
