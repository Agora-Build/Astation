# Atem's commands: what exists, and what to change

> **Decided for v0.20.0.** The owner agreed "Decided by the owner", `--repo` and `--group`, and "Tidying" on
> 2026-12-23 (`--group` was `--project` until 2026-12-28). Atem agreed the last four removals (`agent tag`, `runtime start`, `runtime check` and
> `cred projects`) on 2026-12-24.

Counted on 2026-12-23 from `atem --help` (0.12.0) and checked against Atem's main branch.

**Today: 73 commands in 19 groups**, plus plain `atem`, which opens the terminal screen, and 3 hidden commands
Atem runs for itself (`cred-agent`, `worker`, `log-prefix`).

**Why change them.** The number isn't the problem. The
problem is that one word means several things, and some commands exist only for the routes that are going away.

## Decided by the owner, 2026-12-23

- **`atem login` is removed.** `atem logout` goes with it, since there's nothing left to log out of.
- **`atem project` is removed,** with `list`, `use` and `show`, and nothing takes its name. `config clear` goes with it, since all it does is clear the
  current project. Instead:

  | You used | Now |
  |---|---|
  | `project list` | `cred list`, which shows the Agora projects by name and description. `cred get "Agora:<name>"` prints one's App ID |
  | `project use` | `cred default Agora`, which shows a list, or **Make Default…** in Astation |
  | `project show` | `cred list` marks the default |
  | "List Agora Projects" on the `atem` screen | **Credentials** on the same screen |

- **`atem task` merges into `atem message`,** because a task is a message that needs a result:

  | Command | For |
  |---|---|
  | `message send` | Both. `--task` asks for a result |
  | `message list`, `message status ID` | Both, with their status |
  | `message reply ID` | Both. For a task, the reply is its answer, and the task completes when the turn ends. For a message, it's a message back |
  | `message cancel ID` | Both |
  | `message resume ID`, `message done ID` | Only a paused task |

  `task list`, `task resolve` and `message complete` go. Astation keeps Chats and Tasks as separate views.
- **The new actions have names:**

  | Action | Command |
  |---|---|
  | Run a command with credentials | `cred run NPM_TOKEN -- npm publish` |
  | Run a command with an env file | `cred run --env-file .env -- npm start` |
  | Ask for access | `cred request NPM_TOKEN --why "Publish the test package"` |
  | Ask for something new | `message send --to astation "I need a Docker Hub token"` |
  | Choose the default for this group on this host | `cred default Agora` to pick from a list, or `cred default "Agora:Playground"` |
- **`atem token`, `serv rtc` and `serv convo` don't change.** They use the default.
- **`atem repl` stays for now.**

**What `atem login` does today.** It signs this machine in to Agora Console. Pairing, agents, messages, credentials,
memory and vaults don't use it. Only three things call it:

| Uses the login | For |
|---|---|
| `project list` | Fetching the account's App IDs and certificates |
| `project use <APP_ID>` | The same fetch, to pick one |
| "List Agora Projects" on the `atem` screen | The same fetch |

`token` and `serv` don't call it, but they use the App ID and certificate saved by `project use`, unless those are
given as flags or in the environment. So without a login, nothing refreshes that saved list.

**Decided since:** the certificate comes from Astation, encrypted for the hosts you gave access, and Atem signs tokens on the host. See
[atem-connections.md](atem-connections.md). This reverses the 2026-12-20 decision that the Agora tools use the owner's own `atem login`.

## Today

| Group | Commands | Count |
|---|---|---|
| Host and account | `status`, `pair`, `pair verify`, `unpair`, `login`, `logout`, `repl` | 7 |
| `runtime` | `start`, `restart`, `check` | 3 |
| `config` | `show`, `set`, `unset`, `clear`, `convo` | 5 |
| `cred` | `get`, `list`, `projects`, `unlock`, `lock` | 5 |
| `agent` | `launch`, `attach`, `list`, `stop`, `tag add`, `tag list`, `tag remove` | 7 |
| `message` | `send`, `status`, `reply`, `complete`, `cancel`, `directory` | 6 |
| `task` | `list`, `resolve done`, `resolve failed` | 3 |
| `memory` | `add`, `list`, `search`, `replace`, `invalidate`, `rm`, `purge`, `apply`, `status` | 9 |
| `vault` | `new`, `list`, `read`, `write`, `set-summary` | 5 |
| `skill` | `add`, `list`, `rm`, `history`, `restore`, `purge` | 6 |
| `sync` | `sync` | 1 |
| `project` | `list`, `use`, `show` | 3 |
| `token` | `rtc create`, `rtc decode`, `rtm create`, `rtm decode` | 4 |
| `serv` | `files`, `convo`, `rtc`, `webhooks`, `attach`, `list`, `info`, `kill`, `killall` | 9 |

## What's wrong

1. **"Project" means three things.** `atem project` is an Agora Console project (an App ID). `--project` in `cred`
   and `memory` is a Git repo. In the signed device list, a project is a set of hosts. The new design calls a set of
   hosts and repos a group, and leaves "project" to Agora Console.
2. **`message` and `task` are two views of the same thing.** The new design gives them one set of statuses and one
   group of commands.
3. **Some commands exist only for routes and labels:** `agent tag` and `runtime check`.
4. **The same action has different forms.** `memory rm ID` but `vault read --vault-id ID`; `kill` and `killall`;
   `status` and `memory status`.

## Needed for the new design

| Today | New | Why |
|---|---|---|
| `cred get --project <remote>`, `memory … --project` | `--repo <remote>`; `--group <name>` means a group | Four scopes |
| `memory add --scope project` (a repo) or `machine` | `--scope repo` or `host`; `--scope group` is new | Four scopes |
| `vault new` | adds `--scope` | Four scopes |
| `agent tag add`, `list`, `remove` | gone | Labels only choose routes. To reach one agent, a session ID can end an address |
| `runtime start`, `runtime check` | gone | It starts at boot, and `status` shows what's wrong. `runtime restart` stays, for upgrades |
| `cred projects` | gone | Hosts report their repos by themselves |

## Tidying

Agreed by the owner on 2026-12-23, in the same release, so commands change only once.

| Today | New |
|---|---|
| `pair verify` | part of `pair` |
| `config convo` | `serv convo --setup` |
| `memory purge`, `skill purge` | `memory rm --purge` and `skill rm --purge`. `rm` exists today in both; `--purge` is a new flag on it |
| `memory apply` | part of `sync` |
| `memory status` | part of `status` |
| `vault set-summary`, `--vault-id` | `vault write ID --summary …`, and the ID without a flag everywhere |
| `serv info ID`, `serv killall` | `serv list ID`, `serv kill --all` |

`message directory` stays. It lists the group's hosts, repos and agents you can send to.

## Result: the commands in v0.20.0

73 commands become **54**: 25 go or merge into another, and 6 are new (in bold).

| Group | Commands | Count |
|---|---|---|
| Host and account | `status`, `pair`, `unpair`, `repl` | 4 |
| `runtime` | `restart` | 1 |
| `config` | `show`, `set`, `unset` | 3 |
| `cred` | `list`, `get`, **`run`**, **`request`**, **`default`**, `unlock`, `lock` | 7 |
| `agent` | `launch`, `attach`, `list`, `stop` | 4 |
| `message` | `send`, **`list`**, `status`, `reply`, `cancel`, **`resume`**, **`done`**, `directory` | 8 |
| `memory` | `add`, `list`, `search`, `replace`, `invalidate`, `rm` | 6 |
| `vault` | `new`, `list`, `read`, `write` | 4 |
| `skill` | `add`, `list`, `rm`, `history`, `restore` | 5 |
| `sync` | `sync` | 1 |
| `token` | `rtc create`, `rtc decode`, `rtm create`, `rtm decode` | 4 |
| `serv` | `files`, `convo`, `rtc`, `webhooks`, `attach`, `list`, `kill` | 7 |

- Help is grouped under four headings: This host, Agents and messages, Shared knowledge, and Agora tools.
- Old names are removed, not kept as aliases. Atem's own instructions to agents change in the same release.
