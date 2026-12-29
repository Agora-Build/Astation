# Groups, messages and tasks: a simpler design

Agreed with the owner, 2026-12-23. Atem's answers of 2026-12-24 (Agora-Build/Atem #320) are folded in. The host's side is in
[atem-connections.md](atem-connections.md) (credentials) and [atem-commands.md](atem-commands.md) (every
command in v0.20.0). Station's calls for the host lock and the network check of an automatic unlock are in
[host-lock-station.md](host-lock-station.md). The UI mocks these documents mention aren't in the repository.

## Why

Host-to-host messages and delegated tasks are both built, and a message now gets from Truck to Genie
and back. No agent has finished one yet, because Claude isn't signed in on the two test receivers.
Getting this far took many steps that make sense only to us:

- **Confirm Messaging Key** once per host. Each confirmation is its own signed change with its own
  Touch ID.
- **Review Member Processes** for every device, typing in each phone's 22-character process ID.
- **Check Live Processes**, then retrying the first signature, which often fails.
- Phones have to sit on **Device compatibility** and be reopened after every device-list change.
- Editing `runtime.toml` routes on each host, and starting an agent in a folder under a workspace root.
- Reading delivery as `accepted · to other hosts only`, `blocked · waiting for an earlier task on
  this session`, or `outcome_unknown`.

This design keeps end-to-end encryption and the signed device list. It changes what the user sees
and does:

- One **Group** holds hosts and repos.
- One sheet and one Touch ID turn messaging on.
- One status line covers both messages and tasks.

## 1. Statuses

Messages and tasks share one lifecycle. A task continues past the point where a message ends.

| # | Status | Meaning | Who reports it |
|---|---|---|---|
| 1 | **Sent** | The sender's Atem recorded it (the task is set). It has an ID and can be cancelled. | Sender's Atem |
| 2 | **Relayed** | Station holds the encrypted envelope in the target host's mailbox. | Station |
| 3 | **Delivered** | The target host fetched and decrypted it, and checked the sender and group. | Target Atem |
| 4 | **Consumed** | An agent on the target host took it into a turn. A message ends here. | Target Atem |
| 5 | **Working** | Task only: the agent's turn is running. | Target Atem |
| 6 | **Paused** | Task only: stopped before finishing. It needs input or approval, was interrupted, or its agent exited or **failed** and the outcome isn't known. | Target Atem |
| 7 | **Completed** | Task only: the agent's turn ended, with its answer. | Target Atem |
| — | **Cancelled** | Either kind: cancelled by the sender, expired, or its sender left the group or was removed. | Whoever saw it last |

How it works:

- **Waiting isn't a status.** A message stuck at a step keeps that step and shows one reason line,
  such as `Delivered · agent not ready` or `Relayed · Genie is offline`.
- **The status only moves forward**, except that a task can go back and forth between Working and
  Paused. An older receipt never moves it back. Cancelled and Completed are final.
- **There's no separate Failed status** (decided by the owner, 2026-12-23). A failed task shows as
  `Paused · failed` with the reason. **Try Again** continues it and **Cancel** ends it, so Completed
  always means it worked.
- **A task is Completed when the agent's turn ends** (decided by the owner with Atem, 2026-12-24). Its answer is
  the agent's reply if it sent one, otherwise the last thing it wrote. Today only the sender can complete a task,
  with `atem message complete`. Paused is only for real problems: the turn was interrupted, the agent waits for
  input, or the agent exited or its outcome is unknown.
- **On a host, `atem message` covers both** (the owner, 2026-12-23), and `atem task` goes away. `atem message send --task` asks for a
  result, and `resume` and `done` settle a paused task ([atem-commands.md](atem-commands.md)).
- **Cancel** is allowed until Consumed for a message, and until Completed for a task. Cancelling a
  Working task interrupts the turn.

**Today's states mapped onto these:**

| Atem/Station today | New status |
|---|---|
| runtime `accepted` (local outbox) | Sent |
| `to other hosts only`, stored in the Station mailbox | Relayed |
| `host … accepted by the host` | Delivered |
| `blocked: agent busy`, `readiness is unknown`, `terminal has unsent input`, `waiting for an earlier task on this session` | Delivered, with a reason |
| `submitted` | Consumed |
| a turn is running | Working |
| agent waiting for input, interrupted | Paused |
| `awaiting_result`: the turn ended with no reply | Completed, with the last thing the agent wrote as its answer |
| `outcome_unknown` | Paused · needs a decision (Resume, Mark Done or Cancel) |
| `completed` | Completed |
| `failed` | Paused · failed (Try Again or Cancel) |
| `cancelled`, `expired` | Cancelled · by sender / expired |
| `skipped: no encryption key` | Can't happen: only hosts with messaging on can be picked |

## 2. Groups

A **group** is a named set of resources on the account:

- **Atem hosts:** any number of paired hosts.
- **Git repos:** any number, as canonical remotes (`github.com/Agora-Build/Astation`).
- **Messaging:** on or off. When it's on, the group's hosts can send each other messages and tasks.
- **Credentials, memory and vaults** that belong to the group (section 2.1).

**Where it lives.** A group is one signed entry in the account device list (section 7). Every manager
(Mac, iPhone, Android) reads it from there. A phone that isn't a manager reads it too, and changes nothing
(section 3.1). Station stores it but can't change it.

**Addressing.** Senders address a group, a host in it, a repo, or one agent:

- `--to truck-genie`
- `--to truck-genie/Genie`
- `--to truck-genie/Genie/Astation`
- `--to truck-genie/Genie/Astation/ses-…`

| Part | What it is |
|---|---|
| Group | The group's address: 1 to 32 letters, digits and hyphens. Astation makes it from the name, and it's unique on the account, ignoring case. `astation` is reserved for messages to Astation |
| Host | The host's ID, or any start of it that only one host has (`Genie`) |
| Repo | The repo's short name, or its full name when two share one |
| Agent | A session ID, for one agent |

A part that matches several things is an error that lists the choices.

The sender's own host is never a target unless it's named. Each host matches a repo to its local
checkout inside its allowed folders, so `runtime.toml` routes go away (section 6).

**A message never starts an agent** (agreed with Atem, 2026-12-24). With no agent running there, the item
stays Delivered with its reason. Agents are started from Astation or a terminal.

### 2.1 Scopes: Git repo, group, host, global

**Decided by the owner, 2026-12-23:** credentials, memory and vaults all have the same four scopes from the
first version: Git repo, group, host and global. Whoever adds something picks its scope. Agents can add
memory and vaults. Credentials are managed only in Astation.

| Scope | Use it for | Example |
|---|---|---|
| **Git repo** | Things true of one repo, in every group that includes it | "Relay tests need Valkey on :56379" |
| **Group** | Things shared by the group's hosts and repos | The Station deploy token for truck-genie |
| **Host** | Things true of one Atem host | "Node is under ~/.local/bin on Genie" |
| **Global** | Things true everywhere on the account | "Run tests before committing" |

**Choosing a scope.** The same choice is offered in Astation and in Atem:

- **Group** is offered only when the host is in a group. Being in the group is all it takes; there's
  no separate switch, and messaging can be off. Otherwise Atem refuses and says what to do: `This host isn't
  in a group. Add it in Astation › Agents, or use --scope host.`
- **The default** is the group when there is one, and otherwise the host. Global is never the default, so
  nothing reaches every host by accident.

**Who can add what:**

| | A person in Astation | An agent, or a person in a terminal |
|---|---|---|
| **Memory, vaults** | Saved at once | Saved at once, labelled with the host that saved it |
| **Credentials** | Touch ID to add, change, move or delete | Not allowed. They see the names, and can ask (section 2.2) |

**What an agent gets.** An agent works in one repo, in one group, on one host:

- **Credentials:** the closest scope wins. Atem looks for the name in the repo, then the group, then the
  host, then Global, and stops at the first match.
- **Memory and vaults:** the agent sees every scope that applies, each labelled.

**Who can read it.** Nobody ticks hosts per credential any more. Access follows the scope:

| | Git repo | Group | Host | Global |
|---|---|---|---|---|
| **Credentials** | Hosts of any group with that repo | The group's hosts | That host | Every paired host |
| **Memory, vaults** | Every paired host; shown to agents in that repo | The group's hosts | That host | Every paired host |

- **Credentials are separated by encryption.** Each scope has its own key, given only to its hosts, as Git
  repo and Global do today.
- **Memory and vaults are separated by delivery, not by encryption.** They're encrypted with the one
  account key that every host holds. Station can't read them, but other hosts are kept out only because
  Station doesn't send them. The owner accepted this for now; a key per scope can come later.

**When things change**, the same Touch ID covers access:

- **Adding a host to a group** gives it the group's credentials, memory and vaults.
- **Removing a host from a group** gives the group's credentials a new key and lists the ones that host
  could read, so they can be changed at the provider. Atem removes the group's memory and vaults from that
  host. What's in the host's own scope stays with it.
- **Revoking a host** also deletes what's in its own scope.
- **Removing a manager,** or taking Manage away from a device, gives every credential a new key. What that
  manager signed is signed again first, so the credentials stay readable. Only a declined confirmation or a
  Station that can't be reached stops the removal there. Otherwise it goes ahead, and if the credentials can't
  be opened after it, you start over with them (section 3).
- **Deleting a group** deletes its credentials. Astation asks whether its memory and vaults move to
  Global or are deleted too.

**Change Scope and Copy To.** Each item's ⋯ menu has both, and both open the same scope picker. Change Scope
moves the item. Copy To leaves it where it is and makes a separate copy in the scope you pick, which can be any
Git repo, group, host or Global. Changing one later doesn't change the other. For a credential, either one
needs Touch ID.

**Change Value.** A credential's ⋯ menu also has **Change Value…**, which replaces the value where it is, for
example after a key was rotated. It needs Touch ID. A value can have several lines, such as a PEM key or a JSON
key file (the owner, 2026-12-25).

**One repo in two groups.** A session belongs to one group. If the host and repo match only one, Atem
picks it. If they match several, a launch from Astation names the group, and in a terminal Atem asks
for `--group` instead of guessing.

**Naming.** The owner chose some of Atem's command names on 2026-12-23 ([atem-commands.md](atem-commands.md)).
Atem 0.12 said "project" for a Git repo, and this design first used it for what is now a group (section 3.6). Since
2026-12-28 "project" is left for Agora Console projects:

| Atem 0.12 | v0.20.0 |
|---|---|
| `atem cred get NAME` (this Git project, then global) | Same command: repo, group, host, then global. No question while the host is unlocked |
| `atem cred get NAME --project <git remote>` | `--repo <git remote>`; `--group <name>` means a group |
| `atem memory add --scope project` (the Git repo) or `machine` | `--scope repo` or `host`; `--scope group` is new |
| `atem vault new --summary …` (whole account) | Adds the same `--scope` |

`atem project` itself means a third thing today, an Agora Console project. It's removed (the owner, 2026-12-23). The full command
review is in [atem-commands.md](atem-commands.md).

**What exists now isn't converted by the apps** (section 8). You enter credentials again in Astation. Memory and vaults can be
copied once by a separate script: a Git project's memory to repo scope, machine memory to host scope, and vaults to Global.

### 2.2 Connections, named values and requests

**Decided by the owner, 2026-12-23:**

- **One list on the host.** Astation has connections. In Atem each one becomes a credential, beside the named values you add
  yourself. It has no fixed key name such as `OPENAI_API_KEY`, only its service, name and description.
- **Hosts see the names of what you share. Values need access.** Every host can list each named value, and each connection you ticked (section 3.4), by
  service, name and description. It never sees one you didn't tick. To use one, they ask, and Astation picks the scope and
  approves with Touch ID, Face ID or a fingerprint. With access, and while the host is unlocked, there are no more questions. An agent can then also read
  a named value with `atem cred get`, but never a connection's key.
- **An agent can ask for something new.** It sends a message to Astation, so a person can try to get it.
- **A connection is only for a service you sign in to, whose API hands over the key.** Any other key, such as Fish Audio's, is a
  named value set by hand in Credentials.

**The two kinds:**

| | A connection, such as Agora | A named value, such as `NPM_TOKEN` or `FISH_AUDIO_API_KEY` |
|---|---|---|
| Set up | Sign in on Agora.Build | Type it in Astation |
| Agents in its scope | Use the service through Atem, and never see the key | Run a command that Atem gives the value to, or read it while the host is unlocked |
| Agents outside it | See the name if you ticked it, and can ask. Otherwise they don't know it exists | See the name, and can ask |
| Known by | Service, name and description. One default per service | Name and description, and a service if you choose one. Then it has a default too |
| Where it's listed | Connections, and at the top of Credentials | Credentials, by scope |
| Where it works | As many places as you tick (section 3.4) | One scope. Copy To… makes another |

**Settings files and env files name one, and never hold the key.** For a voice agent you pick from the list of what's saved for that service
(the owner, 2026-12-23; [atem-connections.md](atem-connections.md), example 9).

**Requests** look the same whether the agent asks by name or needs something new:

- **On the Mac,** a banner at the top of Credentials or Connections, a count in the sidebar, and Approval Notifications in
  the menu bar.
- **On the phones,** a card in the approvals deck in Chats, with the same arrows and Show all. Only managers see them.
- **Asking by name:** Review… shows who asks, on which host, and why. You pick this session, this repo, this group, this
  host or every host. This session is picked for you, and ends when that agent stops. Then Approve with Touch ID, or Deny.
- **Something new:** Add Credential…, or Reply…, which goes to the agent's chat.
- **The agent is told the answer** either way, and goes on with other work until then.

## 3. Mac UI

**Groups** are the first section of the list in the Agents window (section 3.2).

- **Group list:** each group shows its name and a summary such as "2 hosts · 1 repo · Messaging on".
  **New Group…** sits at the end of the list, above the hosts.
- **Group page**, with five tabs: Overview, Credentials, Memory, Vault and Activity. Overview holds
  the hosts, messaging and repos.
  - **Atem hosts.** Hosts show as Connected, Connecting…, Available or Disconnected, with the same
    meanings as everywhere else. Offline hosts stay behind a "Show offline hosts" link unless they're
    already in the group. Removed hosts are never shown. A Disconnected host is still online (only
    this Mac's last session with it failed), so messages between hosts reach it. Each row has a checkbox,
    "Paired on <device>" and a ⋯ menu with **Remove from Group** and **Revoke Host from
    Account…**. Clicking a host's name opens its page.
  - **Messaging.** **Enable Messaging…** opens one sheet that lists the ticked hosts, then asks for
    one Touch ID. Once messaging is on, the section says so and offers **Turn Off…**.
  - **Git repositories.** Suggestions come from the workspaces your hosts list and the repos they have used;
    **Add Repository…** takes any remote.
  - **Activity.** Recent messages and tasks between the group's hosts, each with a status bar
    and **Cancel**.
  - **Credentials, Memory, Vault.** Each tab lists everything this group's agents can use, by
    Git repo, Group, Host and Global. Adding something asks for its scope and says which hosts will
    get it. A credential that a closer scope overrides is marked. Only credentials need Touch ID.
- **Settings › Credentials** stays as the list of every credential in every scope. Its **Host access**
  checkboxes go away. When every device that could open the saved ones is gone, Credentials and Connections
  offer **Start Over…**: one confirmation deletes them and gives the hosts new keys. A group's Credentials
  tab only says that they are gone.
- **New Group** opens a sheet with a name, a list of hosts to tick, a list of repos to tick, and
  an "Enable messaging between these hosts" checkbox. **Create with Touch ID** finishes it.
- **Security loses its Host Sending Access section** (decided by the owner, 2026-12-23), with **Manage Host
  Senders** and **Review Control Activity**. It goes in the same release that
  brings Groups.

  | Today | Instead |
  |---|---|
  | Confirm Messaging Key, Create, Edit or Remove Project | The group page and Enable Messaging |
  | Revoke or Readmit a sender | Untick or tick the host in the group, or revoke the host |
  | Interrupt a sender's earlier work | Automatic when the host is removed. **Cancel** in Activity stops one item |
  | Review Station Servers, Review Member Processes, Check Live Processes | Automatic (section 5.2) |
  | Review Control Activity | Stops are retried automatically, as today. If one needs you, the alert that already exists opens it |

- **⋯ on the group page:** Rename Group… and Delete Group….

The phones have the same group page (section 3.6).

### 3.1 Devices and Security: four tabs

Today Security is one long page with seven sections and about twenty buttons. It becomes **Devices and
Security**, with four tabs, and actions move onto the thing they act on.

| Tab | What's in it |
|---|---|
| **Devices** | One list of the account's Macs, phones and tablets, with each one's role and when it was last seen. **Add Phone or Tablet…** |
| **Encryption** | Whether the account key is on, how many hosts use it, and **Change Key…** |
| **Recovery** | The Recovery Kit and the encryption recovery key, whether each is saved, and both ways to restore |
| **This Mac** | Checks that run by themselves. A repair button appears only when something is wrong |

| Today | In the new design |
|---|---|
| Two device lists: Astations on Your Account, and Trusted Phones and Tablets | One list |
| Offer Manager Access… | **Make Manager…** in the device's ⋯ menu |
| — | **Change Access…** in the ⋯ menu, new on the Mac: View only or Can control agents. Today the Mac asks only when adding a device; the phones can already change it later |
| Review Manager Requests… | A line at the top of Devices, only when a device asks. Phones and other Macs are notified, as today |
| Remove… (list) and Remove a Device… | One **Remove Device…** in the ⋯ menu. The device doesn't have to be online |
| Finish Removing… | Astation finishes it by itself. If it can't, that device's row says so |
| — | **Rename This Mac…**, new on the Mac (below) |
| Refresh | Gone. The list updates by itself |
| Leave Rows Behind… | Gone. Encryption offers Delete Unreadable Items…, only when a key change waits for items nobody can open or name |
| Retry Key Access, Repair Device Key…, Recover Relay Trust…, Complete Relay Reset… | In This Mac, only when that repair is needed |
| Host Sending Access | Gone (below) |

**Renaming this Mac** works as it does on the phones:

- It's in this Mac's ⋯ menu, and at the top of the This Mac tab.
- Phones and other Macs show the new name, and so do hosts ("Paired on Truck").
- Up to 64 characters. Leaving it empty goes back to the computer's own name, which is what Astation always
  uses today.
- No Touch ID, because a name grants nothing. Each device renames only itself.

**On the phones** (asked for by the owner, 2026-12-23), everything about devices, encryption and recovery moves
from the Account page into the same Devices and Security, with the tabs Devices, Encryption, Recovery and This
Phone:

| Account page today | In the new design |
|---|---|
| Trusted devices | **Devices**: one list. Tap a device to change its access or remove it |
| Add a trusted device | **Devices**: Add a device |
| Manager offer to … | **Devices**: that device's row says it's waiting to be accepted |
| Manager Access, Manager Request Approved | **Devices**: Ask to Be a Manager, shown only while the phone isn't one |
| Finish Manager Setup | Gone. The phone gets the account keys by itself after the approval, or the next time it's opened. The Face ID it already gave when it asked or accepted covers this step |
| Review Manager Requests | **Devices**: a card at the top, only when a device asks. Account shows "1 needs you" |
| Account data encryption, Leave rows behind | **Encryption**. Delete unreadable items takes the place of Leave rows behind, and shows only when it's needed |
| Show Recovery Kit, Show encryption recovery key | **Recovery** |
| This device | **This Phone** |
| Device compatibility | Gone. The check runs by itself (section 5.2) |
| Paired hosts | Stays in Account |
| Station: Host sending access, Messaging projects, Station servers | Gone, as on the Mac |

If the keys can't arrive, the phone says what it's waiting for, such as "Open Astation on Truck".

**A phone that isn't a manager** (the owner, 2026-12-28) says so in a card at the top of Account, with **Ask to be a
manager**. It shows the groups in Agents to read: each group's name, hosts, repos and whether messaging is on, and New
Agent offers them. It can't change them, and it has no Credentials, Memory, Vaults or Activity. It isn't given an account key
made after it joined, so once a device or host is removed, a group there says its repos need a manager.

### 3.2 Agents

The Connections window is renamed **Agents**, like the phones' tab for the same machines and agents (decided by the
owner, 2026-12-23). The menu's Agents group opens it, and has Pair Host. It shows groups, hosts and agents, with no tabs.

- **Host list.** The same five statuses and "Paired on <device>" as today, best status first. A host shows
  how many agents are running, or that one **needs you**: it's waiting for approval, or has a paused task.
  Removed hosts never show, and removing one drops only its row (Astation #416).
- **Locked or Unlocked** shows beside the status (section 3.4). A host that asks to be unlocked shows a banner with **Review Request…**, where you unlock it
  for that session or until locked. The ⋯ menu has **Lock Host…**, **Unlock Host…** and **Unlock Automatically**.
- **Host page.** Its groups (a click opens one), the folder agents start in (read-only here), its agents, and any paused task
  with **Review**. Available and Disconnected hosts show one button, Connect or Try Again. The ⋯ menu has
  **Revoke Host from Account…**, which the Mac lacks today.
- **Agent page.** Chat, Tasks and Terminal on one page. The phones have Chat and Tasks. It replaces the separate Remote
  Terminal window, its prompt field and its Activity sheet. An approval request appears in the chat with
  Allow Once, Always Allow for This Agent and Deny. **Stop Agent…** stays.
- **New Agent.** One sheet: group, workspace, agent, sign-in and model. It says which scope the key comes
  from. There are no profiles to approve first (section 6).
- **Pair Host.** Enter the code from `atem pair`, compare the safety codes, choose a group if you want
  one, then Touch ID.
- **Outcomes goes away.** A task that needs a decision is a paused task, on its agent and in the group's
  Activity tab.

### 3.3 Device Sharing

Sharing Android phones on this Mac moves out of the Agents window (decided by the owner, 2026-12-23). **Device
Sharing…** in the menu's Tools section opens it in its own window.

- One address and one **Start Sharing** button. The commands for the development machine appear once
  sharing is on, each with Copy.
- The phone list shows what to do when a phone isn't authorized.
- Ports and the adb path move to **Advanced**, with working defaults. The scrcpy port is set up from the
  start instead of being added by hand.
- Unchanged: the warning that anyone who can reach the address controls every phone, sharing that stops
  when Astation quits, and no link to Atem pairing.

### 3.4 Connections

**A connection is a service you sign in to on Agora.Build, whose API hands over the key.** Agora Console is the only one
today. A service that can't do that isn't offered here, and its key goes in Credentials. On Agora.Build,
Connections already means an outside account that brings in capabilities, which is why the hosts window gave up the
name (the owner, 2026-12-23: "we want to use connections to bring more capabilities in").

- **It isn't an integration.** An integration is an app that acts on your account, such as Discord.
- **Add Connection…** and **Manage…** open Agora.Build, where you sign in and out. There's no key to type.
- **You tick what Atem can see** (the owner, 2026-12-23): a whole connection, or only some of what's in it, such as two of your Agora projects.
  Every host sees the name and description of everything ticked, and never a value. What isn't ticked stays in Astation, and no host or agent knows it exists.
  **Choose What Atem Sees…** lists every connection in one sheet, saved with one Touch ID.
- **Each connection has its own access scope** (the owner, 2026-12-23: "we have mutiple connections, each connection should
  has a access scope"). **Change Access…** opens one list to tick: every host, groups, hosts and Git repos.
- **There can be several of one service.** One is the default, and agents that ask for the service without a name get it. **Make
  Default…** sets it for the account or for one group, and the portal can change it too. On a host, `atem cred default` sets it for the group you're in,
  on that host only, with no approval from Astation. The closest one wins.
- **Each has a description,** so agents can pick the right one. It comes from the backend when there is one, and
  **Edit Description…** changes it.
- **Agora fills itself in.** Every project in Agora Console shows up in Astation by itself, hidden from Atem until you tick it.
  Ticking the whole connection ticks what is in it then; a project added later waits for its own tick (the owner, 2026-12-25).
- **Agora stays up to date by itself.** Astation always tries to get the latest certificate from Agora.Build, and saves a changed one for the same
  hosts with no Touch ID. Hosts sign tokens with the last one if Agora.Build is down (the owner, 2026-12-23).
- **Locked or Unlocked is a status of each host,** beside its connection status, and Astation controls it automatically (the owner,
  2026-12-23). It unlocks a host after a restart by itself, and asks only if something changed: Astation connects to the host with no
  question, over a connection that can do nothing but answer the unlock (the owner, 2026-12-26). When an agent asks, you unlock
  for that session only or until locked. While it's unlocked, agents use what they have access to with no more questions. `atem cred lock` and `atem cred unlock`
  stay for doing it by hand ([atem-connections.md](atem-connections.md)).
- **More services** can come once they support this. OpenRouter documents it, so it's the example in the mocks. LiveKit, OpenAI and
  Fish Audio don't today ([atem-connections.md](atem-connections.md)).

It's **Settings › Connections** on the Mac and **Account › Connections** on the phones. The host's side is in
[atem-connections.md](atem-connections.md).

### 3.5 The same functions on the Mac and the phones

Asked for by the owner, 2026-12-23: the phones and the Mac do the same things, and the phones keep their three
tabs. **On the phones Account is reorganized**, and Agents gets a row of groups (3.6). Chats and the chat page keep
today's design. Anything else that's new goes under Account. Face ID or a fingerprint stands in for Touch ID. "New" means the app can't do it
today.

| Phone tab | Function | Mac | Phones |
|---|---|---|---|
| **Chats** | Approvals waiting, all in one place | Today, as Approval Notifications in the menu bar | Today, at the top of Chats (below) |
| | Chat, approvals, Always Allow | **New** as a chat page; today a terminal window with a prompt field | Today |
| | Tasks | Today in Host Outcomes; becomes a Tasks tab | Today |
| | Stop Agent | Today | Today |
| **Agents** | Groups: hosts, repos, messaging and activity (with Resume and Mark Done) | **New** | **New**, under the Find field |
| | Pair Host, New Agent, Connect | Today | Today |
| | Revoke a host | **New** | Today, under Account › Paired hosts |
| | Unlock requests from hosts | Today | Today |
| | Locked or Unlocked status, Lock Host, Unlock Automatically | **New** | **New**, under Account › Paired hosts |
| **Account** | Credentials | Today | **New** |
| | Memory and vaults | **New** | **New** |
| | Connections | **New** | **New** |
| | Requests from agents for a credential or connection | **New** | **New**, in the approvals deck in Chats |
| | Integrations | Today | Today |
| | Devices: add, remove, make manager, manager requests | Today | Today |
| | Change a device's access | **New** | Today |
| | Rename this device | **New** | Today |
| | Change the account key | Today | **New** |
| | Recovery Kit, encryption recovery key, restore | Today | Today |
| | Notifications, Station, switch account, sign out | Today | Today |

**Approvals waiting stays as it is on the phones** (asked for by the owner, 2026-12-23: "it is convenient"). It's
the card deck at the top of Chats: swipe or use the arrows ("1 of 3"), **Show all**, and **Review request**, which
opens that chat to Allow once, Always allow or Deny. Requests for a credential or connection join the same deck. The Chats tab shows the count. Unlock requests from hosts and
manager requests keep their places above it, and it says "No approvals waiting" when there are none.

**Only on the Mac,** because they use the Mac itself or its screen: the agent's terminal window, keyboard shortcuts, voice dictation, recording, live
transcription, RTC audio and screen sharing, and Device Sharing. Agora app IDs and token tools stay there
too, as developer tools.

**Windows and Linux:** there's no Astation app for them today. A future one would follow the same table, without
the Mac-only rows.

### 3.6 Groups in Agents

Asked for by the owner on 2026-12-28, in place of Settings › Projects on the Mac and Account › Projects on the phones.

- **What a group is.** Hosts, Git repos, messaging, and shared credentials, memory, vaults and connections. A host can be
  in several groups, and several groups can share a host and keep their agents apart by repo.
- **Phones.** A row of cards in the Agents tab, under the Find field and above the hosts. Find looks for agents, groups
  and hosts. The cards swipe sideways. Each shows the name, "2 hosts · 1 repo" and whether messaging is on. **New group**
  is the last card, for managers. **Hiding:** tapping the GROUPS line folds the cards away and leaves only that line, with
  the number of groups; tapping it again brings them back. The phone remembers it. A tap on a card opens the group's
  page, with the Mac's five tabs. A host in it opens the host's page.
- **Mac.** A Groups section above the hosts in the Agents window (sections 3 and 3.2).
- **Each host names its groups,** on its card and on its page.
- **Phones that aren't managers** see the groups, their hosts and their repos, and can't change them.
- **Words.** The phones say "host", never "machine". "Group" is the word everywhere: on screens, in Atem's commands
  (`--group`, `--scope group`), and in what's signed, stored and sent (section 7). "Project" is left for Agora Console
  projects. Nothing reads the old names, so the device list starts fresh once more (section 8).

## 4. Flows

### 4.1 Enable messaging (one Touch ID)

```
Owner (Mac)        Astation (Mac)                Hosts (Truck, Genie)      Station
  tick hosts,
  Enable Messaging ─▶ for each ticked host without a key:
                     ask the host for its public key over
                     the verified r9 channel ───────────▶ return public key
                     check the other devices in the
                     background; offline ones that
                     confirmed before don't block (5.2)
                     one sheet: "Let Truck and Genie
                     message each other in truck-genie"
  Touch ID ─────────▶ sign ONE device-list change:
                     add the missing host keys + group
                     {hosts, repos, messaging: on} ──────────────────────────▶ store, publish head
                                                    follow the device list ◀─┘
                                                    learn the peers' public keys,
                                                    open the group mailbox
```

Today this takes one signed change per key, plus a group change. Here it is a single batched
change.

### 4.2 Send and track

```
Sender Atem                   Station                      Target Atem              Agent
 record (Sent) ─ encrypt for the target's public key,
                 sign with the sender's host key ─▶ store in mailbox (Relayed)
                                                    receipt ─▶ sender
                                                    ─────────▶ fetch, decrypt,
                                                               check sender+group
                                                               (Delivered) ─ receipt
                                                               inject into agent ──▶ turn starts
                                                               (Consumed) ─ receipt
 task: Working / Paused / Completed receipts follow the same way
```

- Each receipt is small and sealed to the sender's public key, and the host that reached the step
  signs it. Station sees only IDs, host IDs, the group ID, sizes and times.
- **Receipts are numbered, not timed.** The target host numbers its receipts for each item (1, 2, 3…),
  and a reader keeps the highest number. No clocks are compared between hosts. Completed and Cancelled
  are final.
- **Relayed** is Station's answer to the sender when it stored the item. It isn't signed, and the sender
  records it.
- The sender reads the newest status with `atem message status <id>`. Nobody needs a host terminal.
- **Astation's Activity list asks the hosts.** Each host lists its own items, sent and received, with
  the newest status, reason and times, and no content. It pushes changes while a manager is connected.
  A group's Activity connects to the group's online hosts when it opens, with one confirmation.
  Either host of a pair has the whole picture of an item, so one of them online is enough. Station
  keeps no copy.
- Queueing rules:
  - A message never waits behind a stuck task.
  - Only tasks to the same agent run in order. A task that is Paused because it failed or needs a
    decision doesn't hold up the ones after it.
  - An exited session is never a target.

### 4.3 Remove or revoke a host

- **Remove from Group** takes one Touch ID. One signed change drops the host from the group. It
  stays paired and keeps working for everything else. Once the other hosts follow the change, they stop
  accepting its messages and cancel its unfinished ones.
- **Revoke Host from Account…** asks for confirmation, then Touch ID. The host is removed from every
  group and from the account device list, and the account key rotates, as removal does today.
  The Mac gets the same action the phones already have.
- **Removing a manager, or its Manager role, changes every credential key,** under the same Touch ID (the owner, 2026-12-26).
  What it signed counts only while it's a manager, so Astation signs the credentials again just before the change. The
  removal waits for that only when you decline or Station can't be reached.
- **A removed host deletes its keys only on signed proof.** When it reads its own removal in the device
  list, it locks and deletes. If Station only refuses it, it locks and keeps its data. Station keeps
  serving the device list to a host it refuses, so the host can read its removal.
- On every device, the row simply goes away. Lists don't collapse or jump (Astation #416), and
  devices that have the page open refresh it.

## 5. Security without the jargon

### 5.1 What the hidden tools do today

Before Astation signs any device-list change, it makes sure every copy of every account signing key
will understand that change:

- **Review Member Processes:** a person types the app-process ID for each device: Mac, iPhone,
  Android, and the Station servers. This pins exactly which processes may hold each key.
- **Check Live Processes:** asks every pinned process to answer a fresh challenge now. If a
  process doesn't answer, nothing is signed.

The goal is that an outdated app, or a hidden second copy of a key, can't accept a list it doesn't
understand. The goal is right, but asking the user to type process IDs isn't.

### 5.2 Astation checks your devices by itself (agreed)

Nobody types a process ID. When you save a change, Astation asks each device and server whether its app
can read it. Devices that are online answer from anywhere in the app, and the only thing left for you is
Touch ID.

**An offline device doesn't block you** (agreed). Today it does: if one device doesn't answer, nothing is signed.
Instead, Astation remembers that a device's app has confirmed support, and that keeps counting while the
device is offline.

| The device | What happens |
|---|---|
| Online | Answers by itself |
| Offline, but confirmed before | Shown as "Offline · catches up later". The change goes ahead |
| On an older version | Can't connect until it's updated, and doesn't hold up the change (section 8) |
| Never confirmed | Astation names it. Open Astation on it, or remove it from the account. Removing it doesn't need the device |
| Lost or stolen | Remove it from the account. That never waits for any device |

- **When it comes back,** the device reads every change it missed before it can do anything else.
- **An offline host** keeps its place in the group. Messages to it stay at Relayed until it's back, or
  become Cancelled · expired when they run out of time (up to 24 hours today).
- **Station servers** must still answer, because the change is saved there.
- **Only some changes need the check at all:** messaging, groups, and integrations that may launch
  agents or send messages. Pairing a host and removing a host or device don't.
- **One case asks you to look:** two copies of the app answer for the same device. The alert says "Your
  iPhone 16 Pro answered from two app copies. Open Astation on it and try again, or remove it."
- **The manual tools are removed.** What happened goes in Astation's log, for support.

**What the owner accepted:** nobody checks by hand that a device runs exactly one copy. A second copy is
caught only when both answer.

**What remembering changes** (agreed with Atem, 2026-12-24): a device's last confirmed answer keeps
counting while it's offline. One that never answered still blocks. For a device whose app was downgraded
while it was offline, there's one more rule: **a change the app doesn't know stops the device.** A host
serves no remote client and says `update Atem`; an app says Update Astation. Neither carries on with
the old list.

### 5.3 What stays

- Each signed change still needs Touch ID or the Mac password.
- Messages are still encrypted end to end to the target host's private key, and signed by the
  sending host.
- Revoking a host still rotates the account key.
- Station still only relays.

## 6. runtime.toml: nothing to set up

**Decided by the owner, 2026-12-23:** the runtime is always on, and Astation controls messaging. A
host has no messaging setting.

`enabled` is misnamed today. It doesn't start the runtime. It turns on **agent hosting**, which lets
paired devices start agents and send work on this host. With it off, the runtime still runs when
something needs it, then exits after 10 idle minutes.

| Today in `runtime.toml` | What it does | Proposed |
|---|---|---|
| `version = 2` | File format number | Gone |
| `enabled` | Agent hosting on or off | Gone. Always on once the host is paired |
| `[delegated] enabled` | Accept tasks that keep running after the phone leaves | Gone. Always on |
| `[host_senders] enabled` | Accept messages from other hosts | Gone. The group in Astation decides |
| `[collab] send` | Let this host's agents send | Gone. The group in Astation decides |
| `[[routes]]` with `principals`, `labels`, `results` | Who may send to which agents, and whether replies return | Gone. The group says who, and receipts and replies always return |
| `[[profiles]]` | How to start an agent | Built in for Claude Code and Codex. Add one only to change arguments, model or environment |
| `[workspaces] roots` | Folders agents may start in | Kept as `folders`. `atem pair` asks for it once |
| `[[repos]]` and the workspace limits | Repos an agent may get a new worktree of | Kept as optional lines. Nothing else about workspaces changes |
| `idle_days`, `max`, `min_free_gb`, `per_hour`, `per_workflow`, `result_timeout` | Limits | Today's defaults are built in. Set one only to change it |

**Folders are set only on the host** (decided by the owner, 2026-12-23). Astation shows them but can't
change them.

The whole file for Truck or Genie, down from about 35 lines:

```toml
folders = ["~/Dev/Agora.Build"]
```

**What "always on" needs from Atem:**

- **Start at boot.** Atem has no boot startup today, so after a restart the host stays offline until
  something runs `atem`. `atem pair` installs a service for the user and `atem unpair` removes it: a
  systemd user unit that runs without a login on Linux, and a LaunchAgent on macOS, which starts at
  login. The service records the `PATH` agents need.
- **No idle exit** while the host is paired.
- **One mistake doesn't turn the host off.** Today any error in the file turns hosting off. Instead,
  Atem skips the bad line, and `atem status` and Astation show what's wrong.

**How Astation controls messaging:** the group is signed with Touch ID, and hosts already follow the
signed device list. A host accepts a message when the signed group lists both hosts and messaging is
on. Turning it off in Astation, or removing a host, takes effect when each host follows that change.

**What this gives up:**

- **Pairing becomes the consent to run agents.** Today a newly paired host refuses agent launches
  until someone edits its file. With this change, any manager on the account can start agents there as
  that user, so `atem pair` must say so when it asks for the folder.
- **The host no longer has a second check on messaging.** A manager device in the wrong hands could
  add a host to a group. The protections left are Touch ID on every change and revoking that device.
- **`folders` is not a sandbox.** It limits where agents start, not what they can read.

## 7. Data

- **Group entry** (signed, in the device list), in the shape agreed with Atem on 2026-12-24:
  `group_set {id, name, address, hosts, messaging, repos_hash?}` and `group_remove {group_id}`.

  | Field | Rule |
  |---|---|
  | `id` | A UUID that never changes. A `group_set` with a live ID replaces that group, a rename included |
  | `name` | 1 to 64 characters, in any script |
  | `address` | What senders type (section 2). Astation makes it from the name; the list checks the rule and that it's unique |
  | `hosts` | 0 to 64 paired hosts |
  | `messaging` | `true` or `false`. It replaces the list of permissions |
  | `repos_hash` | A salted SHA-256 of the repo list |

- **Repo names stay hidden from Station,** as they are today for memory and vaults. The repo list is a small
  document, `{v, group_id, salt, repos}`, encrypted with the account key: up to 256 repos as Git spells them
  (`github.com/Org/Repo`), sorted, and compared in lowercase. The signed entry holds only its digest, so a host
  can't add a repo to a group by itself. Station serves the document by its digest, so an entry and its list
  can't be out of step. A host that can't fetch or open it treats the group as having no repos, says so in
  `atem status`, and tries again. Station can see the group's name and hosts, as it does today.
- **Blocking and readmitting a sender are gone,** with nothing in their place. Removing a host from a group,
  or turning messaging off, is the stop.
- **Services** (integrations) are scoped by the signed device list alone. A service's groups are group
  IDs, and reach the sessions that belong to those groups.
- **Scope** on every credential, memory fact and vault: `global`, `host` with its ID, `group` with a
  group ID, or `repo` with its canonical remote. It uses the group's ID, so renaming a group changes nothing else.
- **Host key entry** (already exists): `{atem_id, enc_kid, public key}`, added automatically by the
  enable flow.
- **Envelope** (Station mailbox): `{id, kind: message|task, group_id, from_host, to_host, target:
  host|repo|agent, created, expires, ciphertext}`.
- **Receipt** (to the sender): `{id, status, reason?, at, n}`, signed by the reporting host and sealed to
  the sending host. `n` is the target host's counter for that item (section 4.2).
- **Activity** (host to manager): one paged read on each host's channel, `activity_list {group_id?,
  after}`.
- **Memory and vault rows by scope:** Station sends group and host rows only to their hosts, by IDs it
  already sees. A repo's rows go to every host, as today, and a host applies one only where that repo is
  checked out.
- **Atem's local state:** an outbox (each item with its newest status) and an inbox. The
  repo-to-checkout map comes from the repo reports Atem already sends.

## 8. One version, no compatibility

**Decided by the owner, 2026-12-23:** "We won't maintain backward compatibility. Remove the legacy behavior and require a direct
upgrade to the unified version", to keep the architecture clean.

- **It's Atem v0.20.0** (the owner, 2026-12-23), released after everything in this design is built. v0.12.1 won't ship. What was ready
  for it, such as unlocking hosts from Astation and changing the account key, is already merged and ships in v0.20.0. Every host pairs
  again once, not twice.
- **Everything moves together:** Atem, the Mac and phone apps, and Station. No release has both the old and the new way.
- **The Mac app needs Apple's Developer ID signing first,** or people who upgrade Atem have no Astation that works with it. The last
  signed Astation is v0.4.19.
- **An older app or host can't connect.** It says "Update Astation" or "Update Atem", and works again once updated. It never holds up
  the others.
- **No conversion code, no old message shapes, and no switches to turn the old way back on.** Code that only clears or sets aside an
  earlier version's data is removed too, once the owner's own devices run v0.20.0 (the owner, 2026-12-27): no one else uses Atem yet.
- **The device list starts fresh, with a new account key** (the owner, 2026-12-24), so no app has to read the old project and sender
  entries. Every device and host pairs once more, and you save a new Recovery Kit.
- **An account has one device list at the Station** (the owner, 2026-12-26). A second one is refused, so a removed phone that is still
  signed in can't start its own. When every device and the Recovery Kit are lost, the Station's operator ends the list and the owner
  starts over ([DEPLOY.md](../../DEPLOY.md#starting-over-every-device-and-the-recovery-kit-lost)).
- **Station starts with empty memory, skill and vault tables.**
- **A host's first run of v0.20.0 sets its old profile aside whole** and keeps only its identity, so nothing on it needs converting.
- **Credentials are entered again,** as the owner chose on 2026-12-19 for the Mac's saved ones. The same goes after a Recovery Kit
  restore with every manager lost: **Start Over…** (section 3).
- **Memory, skills and vaults can't be typed again,** so a script outside the apps copies them once, and isn't shipped. Atem writes
  it: export with the old build on one host, import with v0.20.0. Nothing old is deleted until you've seen the copy.
- **Old design text goes with what it describes** (the owner, 2026-12-24).
- **Messages and tasks in progress don't carry over.** Finish or cancel them before the upgrade.

**Changing the account key isn't legacy.** Encrypting data again after a host is removed stays, because it's how removal works.

**Deleted in the same release:**

| Where | What goes |
|---|---|
| **Atem** | `atem login`, `atem logout`, `atem project`, saved Agora projects and certificates, and the current project |
| | `runtime.toml` routes, the hosting and messaging switches, and the file version |
| | The old project entry, the rules for blocking and readmitting a sender, and per-project permission lists |
| | Show Certificates, the old names for scopes, and every command [atem-commands.md](atem-commands.md) lists as gone |
| | The old message and task states, and completing a task from the sender |
| **Mac** | Host Sending Access: Manage Host Senders, Confirm Messaging Key and Review Control Activity |
| | Review Member Processes and Check Live Processes |
| | Host access checkboxes on credentials, and Security's old page |
| | Answers to Atem's old token and project requests |
| **Phones** | Device compatibility, Host sending access, Messaging projects, Station servers, and Finish Manager Setup |
| **Station** | Everything only those used, and connections from older versions |

## 9. Work split, once the design is agreed

- **Astation:**
  - Groups in the Agents window.
  - The batched enable change.
  - The automatic device check, answering from anywhere in the app, and remembering that each device
    confirmed (5.2).
  - The Activity list.
  - Phones finish manager setup by themselves, with no Finish Manager Setup button (section 3.1).
  - Rename this Mac, as on the phones. It doesn't depend on Groups.
  - Mac host revoke.
  - Delete everything in section 8, and point Integrations at the automatic check, because they send people
    to Host Sending Access today.
  - Security becomes Devices and Security, in four tabs with one device list (section 3.1).
  - The new Agents window (section 3.2). The rename, and Device Sharing in its own window under Tools, don't
    depend on anything else.
  - The Connections page, choosing what Atem sees, a description for each credential, and requests from agents, on the Mac and the phones (sections 2.2 and 3.4).
  - Locking and unlocking hosts: by itself after a restart, by hand, and for one session when an agent asks (section 3.4).
  - Showing the defaults that hosts set for themselves.
  - Change Scope, Copy To and Change Value.
  - The scopes in Credentials, and new Memory and Vault screens (Astation has neither today).
  - Credential access that follows group membership, under the same Touch ID.
  - Everything marked "New" for the phones in section 3.5: Groups, Credentials, Memory and Vault, and
    changing the account key. Groups are in Agents, the rest is under Account.
  - The phones' Devices and Security page (section 3.1).
  - Change Access… and group Rename and Delete on the Mac.
- **Atem** (by issue request):
  - An offline device that confirmed before no longer blocks a change, and a change a version doesn't know
    stops that device until it's updated (section 5.2).
  - The group entry: an ID, an address, up to 64 hosts, messaging on or off, and repos hidden from Station
    (section 7).
  - Status receipts numbered by the target host, and a task that completes when its turn ends.
  - `activity_list` on each host's channel, for Astation's Activity list.
  - Group, host, repo and agent addressing, with no route config.
  - The one-line `runtime.toml`, with hosting and messaging always built in (section 6).
  - Start at boot, and no idle exit while paired.
  - The group and host scopes for credentials, memory and vaults, and "repo" for what Atem 0.12 called a
    project.
  - One group per session, and asking when a repo is in several.
  - Names every host can see, requests, defaults, env files, and connections for agents ([atem-connections.md](atem-connections.md)).
  - Locked and Unlocked reported to Astation, and unlocking for one session or until locked.
  - The new, merged and removed commands ([atem-commands.md](atem-commands.md)).
  - Services scoped by the signed device list alone, by group IDs.
  - The script that copies memory, skills and vaults once.
  - The rule that the sender's own host is never a target.
  - No queueing of messages behind tasks.
  - Dropping exited sessions.
  - `Delivered · agent not ready` instead of stuck tasks.
  - Paused · failed, and Paused · needs a decision.
- **Station:** the new group entry, each group's encrypted repo list served by its digest, a scope on vaults, sending group and host memory and vaults only to their hosts, delivering one credential to several scopes, relaying agents' requests, and serving the device list to a host it refuses. It keeps no copy of receipts or activity.

**Atem's build order** (from #320): the contracts as short design documents first, then the shared core with
an SDK pin as each part lands, the runtime, messages and tasks, credentials, memory and vault scopes with
the copy script, and last the command renames and docs.

## 10. Open questions

- **Which service to connect after Agora Console** (section 3.4). It can wait.
- **Memory and vaults outside any group.** They're reached through a group's tabs, so on both the Mac and the
  phones there's no page for them when a host is in no group. Proposed: show a host's own ones on its host page.

The request to Atem and its answers are in [Agora-Build/Atem #320](https://github.com/Agora-Build/Atem/issues/320).
