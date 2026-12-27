# Credentials on the host (Atem)

The design from 2026-12-23. Nothing is built. The commands are in
[atem-commands.md](atem-commands.md). Atem was asked to build it in [Agora-Build/Atem #320](https://github.com/Agora-Build/Atem/issues/320).

**In Astation you manage connections. In Atem each one becomes a credential,** in one list with the named values you add
yourself, such as `NPM_TOKEN` or `FISH_AUDIO_API_KEY`.

**From the owner, 2026-12-23:**

- A connection is a service you sign in to, whose API hands over the key. Any other key is a named value, set by hand in
  Credentials.
- Each connection has its own access scope.
- In Astation you tick connections, or only some of what's in them. Every host sees the service, name and description of everything ticked, never the value. A
  host can't see what isn't ticked.
- Hosts and agents can list every named value the same way. They ask to use one, and Astation
  picks the scope and approves with Touch ID or similar.
- While a host is unlocked, an agent uses what it has access to with no more questions, and `atem cred get` prints a named value. An unlock lasts for
  one session or until locked.
- A connection has no fixed key name such as `OPENAI_API_KEY`. It's known by its service, name and description.
- Several of the same service are fine. One is the default. It can be changed in Astation, on the portal, or on a host with `atem cred default`, for the
  project you're in and with no approval.
- Settings files and env files name a credential on purpose. Atem never fills in one that the file leaves out.
- The description may come from the backend, such as an Agora project's name and description.
- People can add named values in Astation.
- If an agent needs something else, it sends a message to Astation, so a person can try to get it.

The parts below say what else the owner decided. Anything marked proposed isn't decided yet.

## What's wrong today

| Today | Problem |
|---|---|
| `atem login` on every machine | A sign-in per host that Astation can't see or remove. You've decided to remove it |
| `atem project list` saves **every** Agora project in the account on that host, with its certificate | One host can sign tokens for all your Agora projects |
| One "current project" per host | Two repos on the same host can't use different Agora projects |
| A credential is only a name and a value | Atem knows `ANTHROPIC_API_KEY` and `OPENAI_API_KEY` by name, and only for starting Claude Code and Codex. For any other service, agents have to read the key |
| A host sees only the names in its own scopes | An agent can't know that something exists, so it can't ask for it |

## Two kinds

| | A connection | A named value |
|---|---|---|
| For | A service with a sign-in, and an API that hands over the key | Everything else |
| Set up | Sign in on the portal. Nothing to copy | Type the name, value and description in Astation, and the service if it has one |
| Example | Agora Console | `NPM_TOKEN`, `FISH_AUDIO_API_KEY` |
| Several of the same service | Yes, with one default | Yes, with one default, when they have the same service |
| What an agent gets | The result, such as an RTC token. Never the key | A command that Atem runs with the value, or the value itself while the host is unlocked |
| When the key changes | The new one is fetched by itself | You change it in Astation |

**Which services can be a connection.** Checked on 2026-12-23 in public documents only, so ask the service before ruling one out:

| Service | Sign in and get a key? | For now |
|---|---|---|
| **Agora Console** | Yes. The portal does it today | Connection |
| **OpenRouter** | Yes. It has a documented sign-in that returns an API key | Could be next. It's the example in the mocks |
| **LiveKit** | Its own command-line tool does this. No documented way for other apps | Named value |
| **OpenAI** | An API can create keys, but only with an organization owner's admin key, and no sign-in for other apps | Named value |
| **Fish Audio** | None documented. Keys are made by hand in its dashboard | Named value |

- **How Atem uses a named value.** The agent names the command and the credential, and Atem runs it with the value set. The
  agent can also read the value with `atem cred get`, while the host is unlocked.

## How Atem uses a connection's key: Agora

An Agora project has two parts:

| | What it is | Who sees it |
|---|---|---|
| **App ID** | Says which project it is. Not a secret, because every app that joins a call contains it | Agents that may use the project |
| **App certificate** | The secret that signs tokens. Anyone with it can make a token for any channel in the project, until you change it in Agora Console | Atem only. Never an agent |

**Setting it up, once:**

1. You sign in to Agora Console on Agora.Build, which keeps the sign-in.
2. Astation lists your projects: name, App ID and status. **No certificate is fetched yet.**
3. You give Astation dev to truck-genie, with Touch ID. Only then does Astation fetch that one project's certificate.
4. Astation encrypts it for the hosts in truck-genie and saves it on Station, which can't read it.

**Using it, each time:**

1. The agent asks for an RTC token: channel `demo`, user 0, 1 hour.
2. Atem checks that this repo, project or host may use Astation dev.
3. Atem opens the latest certificate it has in memory, signs the token on the host, and clears the certificate. It's never written to disk unencrypted.
4. The agent gets this, and nothing more:

```
project   Astation dev
app_id    0123456789abcdef0123456789abcdef     made up here
channel   demo
user      0
token     007…            works for this channel and user only
ends      in 1 hour       24 hours at most
```

5. The page or script joins the call with the App ID and the token. Agora checks the token and lets it in.
6. When the token ends, the agent asks for a new one.

**The same certificate covers:**

| Need | What Atem does with it |
|---|---|
| An RTC token, to join a call | Signs it for one channel and user |
| An RTM token, for messages | Signs it for one user |
| Both in one | Signs a single token |
| Starting a voice agent | Signs a token and calls Agora with it. Agora accepts it in place of a certificate |

**Decided by the owner, 2026-12-23: Atem signs on the host,** and Astation always tries to have the latest from Agora.Build. So a host keeps
working when Agora.Build is down.

**Keeping it up to date:**

- Astation gets the latest certificate for every project a host can use: when it opens, every hour while it's open, when you press
  Refresh, and when Agora refuses a token.
- A changed one is saved for the same hosts by itself, with no Touch ID, because who can use it hasn't changed.
- If Agora.Build can't be reached, hosts go on with the last one.
- Hosts can't fetch it themselves, because the sign-in never reaches them. After you change a certificate, open Astation on any Mac or phone.

**When something changes:**

- **Your Agora Console sign-in ends.** Tokens keep working. Astation shows "Needs sign-in" with what you saved, and updates and changes stop until you sign in again.
- **A project has no certificate.** Atem gives the App ID and says no token is needed.
- **You take away access.** The host deletes the certificate. Tokens already given out work until they end.
- **You remove a host.** The same, and Atem locks it at once. See below.
- **The host restarts.** Astation unlocks it by itself, or asks you if something changed. See below.

### Changing the certificate after removing a host

A certificate is like a password. Removing a host is like taking someone off a shared account: they get nothing new, but if they wrote the
password down, it still works. Agora checks only that a token was signed with the right certificate. It doesn't know which host signed it.

| The host you removed | Change the certificate? |
|---|---|
| Is still yours, or you only stopped using it | No |
| Was locked or switched off when you lost it, and hasn't been unlocked since. The host's page shows its latest lock change | No. Nobody can unlock it any more |
| Was unlocked when it was lost or broken into. A sleeping computer counts as unlocked | Yes |
| Was used by someone you don't trust | Yes |

**To change it** in Agora Console: add a second certificate, make it primary, open Astation so your hosts get it, then disable and delete the old one.
Making the new one primary isn't enough, because the old one works until it's deleted. Deleting it stops every token made with it, so first
update anything else that signs with it, such as your own servers.

**Agreed by the owner, 2026-12-23.** When you remove a host, it names the Agora projects that host could use, and says when to change the certificate.

### Locked and Unlocked

**From the owner, 2026-12-23:** this is a status of the host, Astation can control it automatically, and the commands stay for doing it by hand.
The details of automatic unlocking and what stops while locked are proposed.

| Status | Means |
|---|---|
| **Unlocked** | The host's keys are open, so its agents can use the credentials they have access to, with no more questions |
| **Locked** | The keys are sealed. Agents still see the names, but can't use any |
| **Locked, except for one session** | You unlocked it for one agent only. Everything else on the host is still locked |

It covers every key on the host, not only Agora's. It shows beside the connection status, such as **Connected · Unlocked**, because the two change
separately. An offline host shows only Offline.

**Astation unlocks by itself, with no Touch ID** (agreed by the owner, 2026-12-23; on by default, decided with Atem on 2026-12-24), when a host comes back after a restart and all of these are true:

- It's still on your account, and nobody locked it by hand.
- It was last unlocked within 7 days.
- It's on the same network as last time, and proves it's the same computer.
- No second copy of it is online.

If one isn't true, for example the network or the machine changed, it stays Locked and Astation shows you an unlock request.

For this, Astation connects to the host without asking you. That connection can only read an unlock request and answer it, and it closes once the
unlock ends or you have to be asked. Your own Approve or Deny goes over a connection that you confirm.

**How a host proves it's the same computer** (decided by the owner with Atem, 2026-12-24). The host registers its proof when it's paired, and
sends it with each unlock request:

| Host | Proof |
|---|---|
| A Mac with a Secure Enclave | A signature by a key that lives in the Secure Enclave and can't be copied. Atem builds this first |
| Linux with a usable TPM 2.0 | The same, with a key in the TPM |
| Anything else | A fingerprint of the machine that Atem computes itself. It catches a moved disk or a restored backup, not a deliberate forgery |

Astation shows which kind a host has, because the third is weaker. A missing or different proof means you're asked.

**What this doesn't stop** (accepted by the owner, 2026-12-24): a copy of the host's disk started on the same network while the real host is off.

**How long an unlock lasts** (the owner, 2026-12-23):

| | Who can use credentials | It ends when |
|---|---|---|
| **This session** | Only the agent that asked, with the commands and helpers it starts | That agent stops, the host restarts, or you end it or lock the host |
| **Until locked** | Every agent on the host, within its access | You lock the host, or Astation does. After a restart, Astation unlocks it again as above |

- **When an agent asks,** you choose, and This session is picked first. From a terminal, the session is that terminal, until it's closed.
- **Unlock Host… in Astation, and unlocking after a restart,** are always until locked, because no one session asked.
- **Memory** syncs again only with Until locked.
- **Atem enforces the session,** as it does for access given to one session. The host's keys are open meanwhile, so it doesn't stop malware there.

**An unlock request** (the owner, 2026-12-23) pops up on the Mac and shows at the top of Chats on the phones. You choose how long and
**Approve** with Touch ID or Face ID, or **Deny**. It says:

| | Example |
|---|---|
| **Host** | Genie |
| **Asked by** | Claude Code in Astation, project truck-genie. Or a person at the terminal, or Atem after a restart |
| **Locked** | By you at 21:50 |
| **What changed** | Nothing. Or, for example, a different network |

- One request at a time for each host. After Deny, it stays locked, and the same agent can't ask again in that session.
- Atem reports who asked, so check it if you didn't expect the request.

**Astation locks by itself** when you remove a host, or when a second copy of it appears.

**By hand:**

| | In Astation, on the Mac or a phone | On the host |
|---|---|---|
| **Lock** | Lock Host… | `atem cred lock` |
| **Unlock** | Unlock Host…, with Touch ID | `atem cred unlock`, which sends an unlock request |

- **A lock by hand stays** until you unlock it or approve a request. A restart doesn't undo it, and neither does an agent running
  `atem cred unlock`: that only sends you the request.
- **Your Astation devices remember a lock by hand,** not only the host (asked for by Atem, 2026-12-24), because a note kept on the host
  copies with its disk. Each device checks it before it unlocks a host by itself.
- **Unlock Automatically** can be turned off for one host, such as a production server. Then every unlock asks you.
- **The latest change is on the host's page:** when and why, from the host's own report, and for a lock whether you or Astation
  did it. An unlock names the device it came from. While the host is offline, the page keeps the last one it reported since
  Astation started. Nobody keeps a history.
- **An offline host** locks when it's back online. Astation shows Locked only after the host confirms.

**While a host is locked:**

| Stops | Goes on |
|---|---|
| Using any credential, and new Agora tokens | Tokens already given out, until they end |
| Agents that use an Astation credential | Agents signed in on the host itself |
| Syncing memory | Messages and tasks between hosts |
| | A command that already has its value |

**What it needs:** Astation running on a Mac, or open on a phone. Otherwise the host stays Locked until one opens. The Mac does this with its own
screen locked too, once someone has signed in to it since it started, so a host that restarts at night doesn't wait until morning. With its screen
locked the Mac's key does only this, and locks a host. Everything else waits until the screen is unlocked. A sleeping Mac unlocks nothing.

**The risk:** a stolen computer that starts up on your own network is unlocked too, until you lock or remove it. On another network it
asks you first.

### Other services

Other services come later, and each says how its key is used. For most, Atem would add the key to each call.

## Who does what

| | Holds | Does |
|---|---|---|
| **The portal** (Agora.Build) | The sign-in for each connection | Lists its projects or accounts, with descriptions. Hands Astation the key. Can change the default or description |
| **Astation** | Your named values | Sets access with one Touch ID, encrypts each key for the hosts that may use it, and answers requests |
| **Station** | Encrypted copies it can't read, names and descriptions included | Delivers them to the hosts with access |
| **Atem** | The keys this host has access to, encrypted | Shows names to agents, signs tokens, adds keys to calls, runs commands with a value, asks you first when needed |

- **It works with your Mac and phones switched off.** Neither Station nor the portal sees what agents ask a service to do.
- **The portal can get a connection's key,** because it holds the sign-in. It never gets a named value.

## What agents see

**One list, the same on every host:** the named values, and the connections you ticked. An agent can list it at any time, and gets a short version when a session starts:

| Service | Name | Description | Here |
|---|---|---|---|
| Agora (default) | Astation dev | Test calls for Astation | Can use |
| Agora | Playground | Demos and experiments | Can use |
| OpenRouter (default) | Team | Models for test runs | No access, ask |
| Fish Audio (default) | FISH_AUDIO_API_KEY | Voices for the demo page | Can use |
| Fish Audio | FISH_AUDIO_DEMO_KEY | Customer demos | Can use |
| | NPM_TOKEN | Publishes the npm packages | No access, ask |

- **What isn't ticked isn't here.** See "Choosing what Atem can see" below.
- **Asking for a service** without a name gets the default. If the default isn't allowed here, Atem says which ones are, and
  never switches by itself.
- **Asking by name** gets that one.
- **One default per service** for the account, whether its keys come from a connection or were added by hand. A project can have its own, and so can
  a project on one host. The closest one wins.
- **Only a ticked one can be the default.**
- **You change it in Astation** with **Make Default…** on the Mac or a phone, when a connection brings many projects (the owner, 2026-12-23). It can apply
  everywhere or only in one project, and it doesn't give access. `credential:Agora` then means the new one, and a running voice agent changes at its next start.
- **You can also choose it on a host** with `atem cred default` (the owner, 2026-12-23). It applies to the project you're in, on that host only.
  Details in example 2.
- **Nothing becomes the default by itself when there are several** (proposed). One project alone is the default. With more, or if the default is deleted in
  Agora Console, Astation asks you to pick one. Until then, asking for the default fails, and Atem lists the ones to choose from.
- **The description** is how an agent picks the right one. Every host can read it, so it's no place for a secret.

Using one:

- **With the commands below.** Agents use the CLI. There's no MCP server in v0.20.0 (the owner, 2026-12-24); it can be added later if agents turn out to need one.
- **From code the agent runs.** For a connection, Atem gives a local address and a temporary token in place of the key, as
  it does for Claude Code and Codex today. For a named value, Atem starts the command with it.
- **Tokens, speech and model calls run by themselves. Changing something outside asks you first,** in the same approval
  card as today, with Always Allow.

### Choosing what Atem can see

**From the owner, 2026-12-23:** Astation can tick a whole connection, or only some of what's in it. Hosts see everything ticked, but not its value. They can't
see the rest.

| In Astation | On every host |
|---|---|
| **Not ticked** | Nothing. No name, and no hint that it exists |
| **Ticked, no access here** | Service, name and description. An agent can ask to use it |
| **Ticked, with access here** | The same, and agents can use it. The key is still never shown |

- **Where:** **Choose What Atem Sees…** on the Connections page, on the Mac or a phone. One sheet lists each connection with its resources, such as Agora Console with your
  Agora projects. One Touch ID saves it all.
- **Ticking a whole connection** ticks everything in it now. A project added later stays hidden until you tick it, however many were ticked before (the owner, 2026-12-25).
- **A new connection starts with nothing ticked** (proposed), so nothing is shared by accident.
- **Unticking takes away access too** (proposed). Astation first says who loses it, hosts delete the key, and tokens already given out work until they end. If it was the default,
  you pick a new one.
- **If an agent names one that isn't ticked,** it's told `No such credential`, the same as for a name that doesn't exist. It can still send a message to Astation.
- **Hidden names never leave Astation,** so they aren't on Station or on any host.
- **Named values aren't part of this.** You add each one for Atem to use, so every host sees its name, as before.

## Examples

The owner chose the names of the new commands on
2026-12-23. The setup is the one in the mocks: Genie, in the project truck-genie, working in the Astation repo.

| What you say | What the agent uses | What happens |
|---|---|---|
| "Join channel demo" | Agora, no name given | Gets the default, Astation dev |
| "Show the layout to the design team" | Agora: Playground, picked by its description | Gets that one |
| "Join channel smoke" in a repo with no project | Agora, no name given | The default isn't allowed there. Atem says Playground is |
| "Play a test voice" | `FISH_AUDIO_API_KEY` | Atem runs the script with it |
| "Compare our audio with a LiveKit room" | `LIVEKIT_URL`, `LIVEKIT_API_KEY` and `LIVEKIT_API_SECRET` | One command gets all three |
| "Notarize the Mac app" | `APPLE_NOTARY_KEY`, saved for this repo | Works in this repo, and nowhere else |
| "Publish the test package" | `NPM_TOKEN`, no access | Asks. You approve for truck-genie, or deny |
| "Publish the relay image" | Nothing fits | Sends a message. You add `DOCKER_HUB_TOKEN`, or reply |
| "Compare answers from two models" | OpenRouter (example), from a script | The script gets a local address and a session token |
| "Use Playground for the rest of this session" | `atem cred default "Agora:Playground"` | Changes the default for that session only |
| "What's our Fish Audio key?" | `FISH_AUDIO_API_KEY` | Prints it, because the host is unlocked and the agent has access |

### 1. Listing

The agent can ask for the list at any time:

```
atem cred list
  service     name                  description                    default  here
  Agora       Astation dev          Test calls for Astation        yes      can use (project truck-genie)
  Agora       Playground            Demos and experiments                   can use (this host)
  Agora       Production                                                    no access
  OpenRouter  Team                  Models for test runs           yes      no access
  Fish Audio  FISH_AUDIO_API_KEY    Voices for the demo page       yes      can use (project truck-genie)
  Fish Audio  FISH_AUDIO_DEMO_KEY   Customer demos                          can use (this host)
              ANTHROPIC_API_KEY     Claude Code in this project             can use (project truck-genie)
              APPLE_NOTARY_KEY      Notarizes the Mac app                   can use (repo Agora-Build/Astation)
              GENIE_PROXY_TOKEN     Outgoing proxy on Genie                 can use (this host)
              NPM_TOKEN             Publishes the npm packages              no access
              OPENAI_API_KEY        Shared key for the team                 can use (every host)
```

### 2. A connected service

```
atem token rtc create --channel demo
  → token for Astation dev, the default. Ends in 1 hour

atem cred default Agora
  Default Agora project for truck-genie, on this host:
    Astation dev   Test calls for Astation      default, from Astation
  > Playground     Demos and experiments
    Production     No access, ask
atem token rtc create --channel layout
  → token for Playground, the default for truck-genie on this host. Ends in 1 hour
```

The agent gets the token and the App ID it needs to join. It never gets the certificate.

**`atem token`, `atem serv rtc` and `atem serv convo` get no new option for choosing the project** (the owner, 2026-12-23). They use the default, as they use the current project today, and
say which one it is. You choose the default with `atem cred default`:

| | What it does |
|---|---|
| `atem cred default Agora` | Shows the list to pick from |
| `atem cred default "Agora:Playground"` | Picks that one. For a named value, use its name |
| `atem cred default Agora --clear` | Goes back to the choice in Astation |

- **It needs no approval from Astation** (the owner, 2026-12-23), because it only chooses between credentials this host already has access to. It works while the
  host is locked too. Picking one with no access sends the usual access request, and that still needs approval.
- **It's for the project you're in, not the whole host** (the owner, 2026-12-23). Run it in a folder of truck-genie, and only truck-genie on this host changes. In a folder
  with no project, it sets the host's own default. The command says which one it's setting.
- **When an agent runs it,** it applies only to that session, so it can't switch the Agora project of another agent (proposed).
- **The closest default wins,** as with credentials:

  | Order | Default for | Set with |
  |---|---|---|
  | 1 | This agent's session | `atem cred default`, run by the agent |
  | 2 | This project, on this host | `atem cred default`, in a folder of the project |
  | 3 | This project, on all its hosts | **Make Default…** in Astation, only in that project |
  | 4 | This host | `atem cred default`, in a folder with no project |
  | 5 | Everywhere | **Make Default…** in Astation, everywhere |
- **For one command only,** `atem cred run "Agora:Playground" -- atem token rtc create --channel layout` leaves the default as it is.
- **Astation shows it** beside the connection, such as "Default in truck-genie, on Genie".
- **`convo.toml` still names its project** in `app_id`, which is required. `credential:Agora` there means this default.

### 3. The default isn't allowed here

```
atem token rtc create --channel smoke
  → not allowed here. The default is Astation dev, for the project truck-genie only.
    Here you can use: Agora:Playground. Or ask for access.
```

Atem doesn't switch by itself, because the wrong Agora project could mean the wrong customers or the wrong bill.

### 4. Named values in a command

```
atem cred run FISH_AUDIO_API_KEY -- python say.py "Testing, one, two."
atem cred run LIVEKIT_URL LIVEKIT_API_KEY LIVEKIT_API_SECRET -- python livekit_room.py --room compare
```

- The names become environment variables for that command only, so most tools work with no change.
- If the command prints a value, Atem replaces it: `[FISH_AUDIO_API_KEY hidden by Atem]`.
- The agent's usual permission prompts still apply. `npm publish` asks you even after `NPM_TOKEN` is approved.

**From an env file** (the owner, 2026-12-23: in v0.20.0). An app that reads many keys can have them in one file, as names:

```
OPENAI_API_KEY=credential:OPENAI_API_KEY
NPM_TOKEN=credential:NPM_TOKEN
PORT=3000
```
```
atem cred run --env-file .env -- npm start
```

- **The file has no keys,** so it can go into Git and works on every host that has access. Atem never writes a value into it.
- **Atem reads only the file you name.** Lines without `credential:` go through as they are.
- **If a name is missing, locked or not allowed,** the app doesn't start, and Atem says which one.
- **A connection's key never goes to a command.** `credential:Agora` gives the App ID, as `atem cred get` does. For a service such as
  OpenRouter, the command gets a local address and a session token (example 7).
- **The app has to be started through Atem.** Started any other way, it gets the text `credential:NPM_TOKEN` instead of the key.

**The same names work in commands and in files:**

| | In a file | In a command |
|---|---|---|
| The default | `credential:Agora` | `atem cred get Agora` |
| One of several | `credential:Agora:Astation dev` | `atem cred get "Agora:Astation dev"` |
| A named value | `credential:FISH_AUDIO_DEMO_KEY` | `atem cred get FISH_AUDIO_DEMO_KEY` |

**What `atem cred get` prints** (the owner, 2026-12-23: no question each time while the host is unlocked):

| For | It prints | While the host is locked |
|---|---|---|
| **An Agora project** | Its App ID. Never the certificate | The same, because an App ID isn't a secret |
| **Another connection** | Nothing. Its key is never shown. It says to run the command through Atem instead | The same |
| **A named value** | The value, with no question | Sends you an unlock request, and prints it after you approve |

- **It needs access.** Without it, the agent sends the usual request, where you choose the scope.
- **So access to a named value includes reading it.** An agent can print it into its chat while the host is unlocked, as it can today. `atem cred run`, above,
  still gives a command the value without showing it, and is the better way for most work.
- **For a token,** `atem token` uses the default Agora project. `atem cred run "Agora:Playground" -- atem token …` uses another one (example 2).

### 5. Asking for access

```
atem cred request NPM_TOKEN --why "Publish the test package"
  → waiting for a person in Astation
  → approved for the project truck-genie      or      → denied
```

### 6. Asking for something new

```
atem message send --to astation "I need a Docker Hub token that can push images, to publish the relay image."
  → DOCKER_HUB_TOKEN was added for the project truck-genie      or      → reply: "Use the GitHub registry"
```

### 7. From code the agent writes

```
atem cred run OpenRouter -- python compare.py
  the script gets  OPENROUTER_BASE_URL=http://127.0.0.1:41873  and a token that ends with the session
```

Atem swaps the token for the real key on the way out, and sends it only to that service.

### 8. The same name in two places

`ANTHROPIC_API_KEY` is saved for truck-genie and for every host. In truck-genie the project's one is used, and everywhere else the
other. The list shows only the one that applies.

### 9. A voice agent's settings

**You pick from a list instead of typing a key** (asked for by the owner, 2026-12-23). Today `atem config convo` asks you to type each key and saves
it in `convo.toml`. It becomes `atem serv convo --setup`, which shows what's on your account for the service you chose:

```
Voice: Fish Audio
Which one?
  > Default (now FISH_AUDIO_API_KEY)   Voices for the demo page
    FISH_AUDIO_DEMO_KEY                Customer demos
    FISH_AUDIO_PROD_KEY                No access, ask
```

- **The list has both kinds:** connections, and named values saved for that service. A named value has an optional **Service** for this (agreed by the
  owner, 2026-12-23).
- **If only one works here,** it's picked for you.
- **If none does,** you can ask for access, or send Astation a message to add one.
- **The test page of `serv convo` has the same list,** to try another one without changing the file.

**The field names in `convo.toml` stay as they are** (the owner, 2026-12-23). Only the value changes: it names a credential, so the file holds no key and can go
into Git:

```toml
[atem]
app_id = "credential:Agora:Astation dev"           # this project

[agent.llm]
api_key = "credential:OpenAI"                      # the default for OpenAI

[agent.tts]
vendor = "fishaudio"

[agent.tts.params]
api_key = "credential:FISH_AUDIO_DEMO_KEY"         # this one
```

- **`credential:` and a service** means its default, so changing the default, in Astation or with `atem cred default`, changes the voice agent at its next start.
- **`credential:` and a name** means that one. A connection is its service and name, such as `credential:OpenRouter:Team`.
- **Each service keeps its own field,** such as `key` for ElevenLabs and `api_key` for Fish Audio. A service that needs an ID and a secret has two.
- **`app_id` is the only new line,** because the host's current project goes away. It's required, so the project is always
  chosen on purpose (the owner, 2026-12-23):

  | `[atem]` has | Agora project used |
  |---|---|
  | `app_id = "credential:Agora"` | **The default,** as set in Astation or with `atem cred default` on this host. If you change the default, the next start uses the new one |
  | `app_id = "credential:Agora:Astation dev"` | Always Astation dev, even when another project is the default |
  | `app_id = "0123456789abcdef0123456789abcdef"` (made up; use the project's real App ID) | Always the project with that App ID, even if you rename it. It isn't the default |

  Without the line, the voice agent doesn't start. Atem says `app_id is missing in [atem]. Choose an Agora project with atem serv convo --setup`, and the wizard
  always writes one. The same rule covers voice and model keys (the owner, 2026-12-23): Atem never fills in a default that the file doesn't name.

  An App ID needs access here like a name does. Astation finds the project by its App ID and gives the host its certificate, so the file never has the certificate.
- **A typed key still works,** for example on a host that isn't paired. The wizard doesn't write one on a paired host.
- **If it isn't allowed on another host,** Atem says so and shows the list again. It never picks another one by itself.
- **Agora gets the key when the voice agent starts,** as today, because Agora calls the voice service for you.

### 10. When it can't work

| The agent is told | Why | What it does |
|---|---|---|
| No access here | Outside the scope | Asks for access |
| Denied | You said no | Carries on without it, and doesn't ask again in that session |
| No such credential | Nothing has that name, or you haven't ticked it in Astation | Sends a message to Astation |
| Locked | The host needs unlocking | Asks you in Astation, for this session or until locked, and goes on after that |
| Not paired | The host isn't on an account | Says to run `atem pair` |

## Asking

| | **Ask for access** | **Ask for something new** |
|---|---|---|
| When | The agent sees the name but has no access | Nothing on the account fits |
| What it sends | The name and a reason | A message in its own words |
| What you can do | Pick the scope and approve with Touch ID, or Deny | Add it with a scope, or Reply |
| Then | The agent is told, and can use it | The agent is told it's there, or gets your reply in its chat |

- **The scope choices:**

| Choice | Who can use it | Until |
|---|---|---|
| **This session** (picked for you) | Only the agent that asked | Its session ends |
| **This Git repo** | Agents working in it | You remove it |
| **This project** | Agents in it, on all its hosts | You remove it |
| **This host** | Every agent on it | You remove it |
| **Every host** | Every agent on your account | You remove it |

- **The agent isn't blocked.** It goes on with other work, and is told when you answer.
- **Asking again is limited:** one open request per name and session, and a denied one isn't sent again in that session.
- **A person at the terminal can ask too,** from the same list on the `atem` screen.
- **Never put a key in a reply.** A reply goes to the agent's chat. The reply box says so and points to Add Credential.

### What "This session" covers

The owner agreed on 2026-12-23 that an approval can end. A session is **one running agent on one host**: the Claude Code or Codex that asked.

| Covered | Not covered |
|---|---|
| Everything that agent does until it stops, in every chat message and task | Another agent, even in the same repo or project |
| Commands and scripts it runs, and helper agents it starts itself | The same project on another host |
| | A new session, or an old conversation opened again later. It asks again |

- **It ends** when the agent stops, the host restarts, or you remove it in Credentials, where it's listed under **For one session**.
- **It doesn't end** when you close the chat in Astation, your Mac sleeps, or Atem updates, because the agent keeps running.
- **If the host is locked,** it waits, and works again after the unlock.
- **Unlocking a host for this session** uses the same meaning of a session.
- **How:** Astation sends the key to that host only, marked for that session. Atem gives it to nothing else, and deletes it when the session ends.

Requests go from the host to Astation encrypted, so Station can't read the names or the reason.

## What people see on the host

- The `atem` screen shows **Credentials**, the one list, in place of List Agora Projects. **Show Certificates** goes away.
- Its first line shows the pairing, not "Not logged in. Run `atem login`".
- `atem token` and `serv rtc` work as they do now, with the default Agora project. `serv convo` uses the one named in `convo.toml`.
- A host that isn't paired can still pass an App ID and certificate as flags or environment variables.

| Command | For |
|---|---|
| `atem cred list` | Every credential, with its description and whether it can be used here. Add a name or service to narrow it |
| `atem cred run NAME… -- COMMAND` | Running a command with one or more of them. `--env-file FILE` reads the names from a file |
| `atem cred default SERVICE` or `NAME` | Choosing the default for this project on this host |
| `atem cred get NAME` | Printing a named value, or an Agora project's App ID |
| `atem cred request NAME --why TEXT` | Asking for access |
| `atem message send --to astation TEXT` | Asking for something new. `astation` always means you, never a host |
| `atem cred unlock`, `atem cred lock` | Unlocking and locking by hand |

| A credential is | When | What to do |
|---|---|---|
| **Can use** | This host has access and the key works | — |
| **No access** | Its access doesn't include this repo, project or host. The name still shows | Ask for access |
| **Locked** | You locked the host, or something changed after a restart. The names still show | Unlock it in Astation, or run `atem cred unlock` |

Atem can't tell when a named value stops working, because only the command sees the error. The agent can report it.

## Safety

- **What "never sees the key" covers.** A connection's key is never shown to an agent, so it stays out of chats, logs and
  code. It doesn't protect against malware running on that host, which could still take it. That's the same as today.
- **A named value is weaker.** An agent with access can read it with `atem cred get` while the host is unlocked, and a command gets the real
  value. Atem hides it if a command prints it, which stops accidents, but not a command written to send it somewhere else. A connection doesn't have that gap.
- **Removing a host** locks it and stops new keys from reaching it. If it was unlocked in the wrong hands, change the keys it had. Astation
  lists them. A token already given out works until it expires.
- **The names and descriptions of named values and ticked connections become visible to every paired host.** Today only hosts in the scope see names. Station still can't
  read them. The portal knows the connections, but not the named values.
- **Atem enforces the repo and project,** because only Atem knows where an agent is working. A host holds keys only for
  its own scopes.
- **Every use is recorded** by Atem: the agent, the service, the action and the time. Astation shows it.

## Compared with other tools

Checked on 2026-12-23 in public documents only. "Not found" means the documents don't mention it.

**NodeWarden isn't the same kind of tool.** It's a Bitwarden server you host yourself on Cloudflare, used with Bitwarden's own apps.
It stores passwords for people, and has nothing for agents, projects or hosts. The closer ones are 1Password, Bitwarden Agent Access (an early
preview) and Infisical Agent Vault.

| | **Ours** | **1Password** | **Bitwarden Agent Access** | **Infisical Agent Vault** |
|---|---|---|---|---|
| **Made for** | Agents on your remote hosts | People and agents on a computer with the 1Password app. Servers use a service account token | An agent elsewhere asking your vault for one login | Agents run by a company's backend |
| **What an agent can list** | Every named value and every connection you ticked, by name and description | Names in an Environment, after you approve it | Not found | Only the services its session may use |
| **Can it ask for more?** | Yes, with a reason, or a message to you | The app asks you when a tool needs it | It asks for each login | Not found. Access is set up in advance |
| **Who approves, and where** | You, on the Mac or a phone | You, on that computer | You, where the vault is open | No person by default |
| **How long it lasts** | One session, or until you remove it | Until 1Password locks. For its command line, 10 minutes idle and 12 hours at most | One request | The length set for the session |
| **What it's given to** | A session, repo, project, host or every host | A terminal window, or an app and an Environment | One login | A session, or a project |
| **Does the agent get the key?** | Connection: never. Named value: the command does, and `atem cred get` prints it while the host is unlocked | Command line: only the command does, but `op read` prints it. Its .env files can be read by the agent | `aac run`: only the command does. `aac connect` prints it | Never. A proxy adds it on the way out |
| **Signs Agora tokens** | Yes | Not found | Not found | Not found |

**What ours adds:** approval from a phone for a host nobody is sitting at, projects that cover several hosts and repos, an agent that knows
what you've shared before it has access, and Agora tokens in place of the certificate.

**What they do better:**

- **Approvals always end.** Ours do only with **This session**.
- **Infisical keeps every key from the agent,** because its proxy adds the key to the call. Our named values reach the command, and an agent with access can read them.
- **1Password is finished and widely used.** Ours isn't built.

**Could we use one of them instead?** Not for this. 1Password's approval needs its app on the computer where the agent runs, and our hosts are
remote. A service account token on the host works, but then nobody is asked, and that token is one more key on the host.

**Worth taking.** The first two are agreed, and the last is a proposal:

| Idea | From | When |
|---|---|---|
| **An approval can end.** Agreed: **This session** is one of the choices when you approve | 1Password, Bitwarden | v0.20.0 |
| **Names in an env file.** `NPM_TOKEN=credential:NPM_TOKEN`, so the file is safe in Git, as `convo.toml` already is here. Agreed: see example 4 | 1Password | v0.20.0 |
| **Tie a named value to one site,** such as `registry.npmjs.org`. The command gets a stand-in, and Atem adds the real value on the way out | Infisical | Later. Atem would have to read the command's encrypted traffic |

Atem enforces **This session**, so it limits agents. It doesn't take the value back from a host that was broken into.

Sources: 1Password [secret references](https://www.1password.dev/cli/secret-references/),
[command-line approval](https://www.1password.dev/cli/app-integration-security), [`op run`](https://www.1password.dev/cli/reference/commands/run),
[MCP server](https://www.1password.dev/environments/mcp-server),
[service accounts](https://www.1password.dev/service-accounts/) and [security for AI](https://www.1password.dev/security-for-ai).
[NodeWarden](https://github.com/shuaiplus/nodewarden). Bitwarden [Agent Access](https://github.com/bitwarden/agent-access) and
[its approval](https://bitwarden.com/blog/shadow-ai-agents-how-to-secure-credential-access-with-agent-access-sdk/). Infisical Agent Vault
[overview](https://infisical.com/docs/documentation/platform/agent-vault/overview),
[how it works](https://infisical.com/docs/documentation/platform/agent-vault/how-it-works.md) and
[sessions](https://infisical.com/docs/documentation/platform/agent-vault/sessions).

## What goes and what stays

**Goes:** `atem login`, `atem logout`, `atem project`, the saved login, the saved Agora projects and certificates, the current project,
Atem's direct calls to Agora Console, and Show Certificates. Updating deletes the saved files. There's no
period with both ways, and older versions can't connect (README section 8).

**Stays:** `atem cred lock`, `atem cred unlock` and `atem cred get`, the token library, `serv`, flags and environment variables, `atem repl`, and Astation making tokens itself in
Token Tools.

**Moves:** the keys in `convo.toml`. The file holds a choice from the list instead (example 9).

## Work

- **Atem:** Locked and Unlocked reported to Astation, locking from Astation, unlocking for one session only, the automatic unlock checks, names and descriptions that every paired host can read, the list and defaults for agents, running a command with a
  named value or an env file of names, picking from the list in `atem serv convo --setup` and on the `serv convo` page, requests and their answers, the Credentials screen, moving the Agora tools over, and removing the
  sign-in.
- **Astation:** unlocking and locking by itself, Lock Host and Unlock Host on the Mac and the phones, the Connections page with what Atem can see, access, defaults and descriptions, a description and an optional service for each named value, and requests on
  the Mac and the phones.
- **Station:** report the network a host is on and whether two copies are online, deliver one credential to several scopes, and relay the requests.
- **Agora.Build:** more than one kind of connection (it has only Agora Console today), changing a default or description there, and a
  description for each Agora project. Today Astation gets only a project's ID, App ID, name and status.

## To decide

- **Which service comes after Agora Console** can wait until you want the next one.
