# Remote terminal control

Control the original Claude Code or Codex process running on an authenticated
Atem, and see its responses in Astation. Opening a view preserves the existing
conversation and unfinished input.

## Start a session

Remote Terminal requires an Atem host with r9, a pinned device list, and
shared-terminal support. Run `atem --version` and `atem status` on the host to
check the runtime's protocol and device list. If a verified host has no pinned
list, run `atem pair verify` on that host. Compare the safety codes, confirm on
the host, and approve on the paired Mac. If the session does not reconnect,
select the host in the **Agents** window and click **Try Again**.

Launch the agent on the serving machine with the same Atem binary.

```sh
atem agent launch claude
atem agent launch codex
```

Agent options can follow the provider, for example
`atem agent launch codex --profile oss`. Pair/authenticate Atem with Astation
as usual, then run `atem pair verify` if it is not already verified. Local agent
launch does not require pairing; remote viewing and control do. Each agent's
page addresses its own original session.

## Open and control

1. Open **Agents** from the menu bar and select the online host. A connected host's row
   shows how many agents it runs, or that something there needs you: an approval,
   a paused task, or the host itself asking to be unlocked. **Pair Host…**, under
   the list, adds a host.
2. Click its agent. The agent's page opens in the same window, with **Chat**,
   **Tasks** and **Screen**. The back button returns to the host's agents.
3. Choose **Screen**. It shows the agent's current screen without taking
   control. Opening another agent releases control of the previous one.
   **View** retries or reloads the terminal when needed.
4. Click **Take Control** to type, paste, send Enter/Escape/Ctrl-C or operate
   the original CLI's approval prompts.
5. **Release** restores local input ownership. Going back or closing the
   window detaches the viewer and leaves the agent running. **Stop Agent…**,
   at the top of the page, requires confirmation and ends that original
   process; it needs control first.

**Chat** shows the agent's messages, tools and approvals as Atem records them,
and sends a prompt from the field at the bottom. If another controller holds
the session, Send asks before taking over. **Tasks** lists the
agent's tasks as its host does, each with its status and the decisions that
apply: **Try Again** for a failed one, **Resume** or **Mark Done** for one that
needs a decision, and **Cancel** until it is done. The field at the bottom gives
the agent a task, and the menu beside it how long it has for that: 1, 4 or 24
hours. The terminal keeps running behind the other two.

Before a task is sent, the Station's AI reads it and asks when something is
missing: what should be done, or what should come back. It can offer ready texts
to choose, and **Send Anyway** sends yours as it is. A greeting or a question can
go to the chat with **Send in Chat**. Without an answer in 10 seconds the task
goes unchecked. **Check tasks before sending** in Settings, Account, switches
this off.

A task that waits for your decision also shows on its host's page, with
**Review**, and in its group's Activity. In-app alerts tell you once about
each; the alert's **Review** opens the agent at Tasks.

When the agent asks to use a tool, the request appears in its Chat, above the
message field, with **Allow Once**, **Always Allow for This Agent** (when the
agent offers a rule) and **Deny**. Answering needs no control of the terminal.
Approval Notifications still lists every request, with the saved rules and a
reason for a denial.

A question of Claude or Codex shows there with its choices. Choose one, or several where
the question allows it, or write your own words under **Something else…**; one
**Send** answers all the questions of a card, and **Don't Answer** turns them
down. A plan shows with **Go Ahead** and **Change It…**, which sends Claude what
to change. Codex also asks some things without waiting for the answer: messages
and commands go on beside such a card. What you chose stays while the card is open, on this Mac only and
never on disk. Approval Notifications and alerts show the question or the plan's
first line, and **Open Chat** goes to the card.

Control expires after 15 seconds without renewal; Astation renews every five
seconds. Local input on the host takes priority and revokes remote control.
The Astation view then becomes read-only. Reconnecting always opens a fresh view
and requires another deliberate Take Control. A replacement process generation
requires choosing View again.

Command-C copies the terminal selection and Command-A selects the visible
screen. Command-V, the standard Edit menu and the terminal's right-click menu
paste once into the focused input, preserving multiline text and the CLI's
bracketed-paste mode. Ordinary paste does not submit. In Chat, the message
field's normal clipboard actions edit that field.

**Paste & Go** explicitly pastes the clipboard into the agent's
terminal and sends Enter. It
requires control and sends text, bracketed-paste framing and the final Enter
in one guarded write. Empty, oversized, stale or disabled pastes send nothing,
including no stray Enter. The toolbar has no separate Copy or Paste buttons.
Ctrl-C continues to mean interrupt. The maximum single input is 16 KiB,
including bracketed-paste framing and, for Paste & Go, the final Enter.

Only the active controller resizes the remote PTY. A viewing window preserves
the host dimensions and scrolls/clips a screen larger than its viewport.

### Scrolling and tmux

Scrolling a terminal application's own UI requires Take Control and the
application's terminal mouse support. With tmux's default bindings, hold Ctrl
and press B, release both, then press `[` to enter copy mode. This sequence is
forwarded as Control-B followed by a literal bracket; it is not three separate
key presses. Astation does not automatically insert tmux shortcuts when scrolling.

The shared terminal is the original agent PTY, not Atem's outer frontend or
the tmux pane containing Atem. If tmux wraps Atem, input to the shared agent
bypasses that outer tmux, so its copy-mode shortcut cannot access the pane's
history. A tmux instance inside the shared PTY can receive the shortcut.
Access to outer tmux or Atem frontend history needs host support; forwarding
more key sequences cannot expose that history in the current stream.

## Status and recovery

Chat's message field sends a scoped submission to the open agent's session. Voice text,
the scoped interrupt shortcut and Stop Agent use the same authority and durable
receipt lifecycle. The receipt label distinguishes accepted, executing,
completed, rejected and outcome unknown. Disconnect never replays a prompt;
reconnect queries its original request ID. Inspect the agent before manually
trying again when the outcome is unknown. Closing the window releases control
while Astation continues receipt recovery.

A message goes out also when the agent can't take it yet: the host keeps up to
20 for an agent and gives them later, in order. Every device's chat shows them
as **Waits on** the host, with why: an Atem task, text typed in the terminal, an
approval, a question or a menu. **Cancel** puts the text back in the message box
of the device where you press it. **Send Anyway** shows when the host can set the
typed text aside, and sends all that wait; Astation then says which key brings
the text back if it isn't back by itself. The agent's `/` commands never wait. A
message the host couldn't give comes back to the box with the host's reason.

**Written to terminal** confirms a PTY write; it does not mean the agent has
accepted a prompt or finished a response. Watch its live output for those states.
If an acknowledgment is lost or times out, the outcome is unknown. Astation
does not retry typing. Open a fresh View, inspect the screen, then decide whether
to take control and submit something again.

The host's agents update by themselves; **Refresh Agents**, in a host row's
context menu, requests the shared session-v1 registry again. The window
reuses one client, so opening it never sends a second hello. A missing response can mean an old
Atem build or a connection problem. No shared terminals means the host must
launch an agent through Atem. Unsupported versions/width profiles, malformed
frames and restore failures disable input and show an actionable status.
Removing the pairing disables terminal access.

### Session welcome failures

The client distinguishes an invalid welcome field, a host trust rollback and
failure to persist the local session journal. A rollback message names the
received and previously accepted generations. For example, receiving 3 after
accepting 5 refuses the session before any list, receipt query or control request.
Reconnect cannot repair a lower host counter; the host's durable trust state
must advance correctly. The [Genie investigation](https://github.com/Agora-Build/Atem/issues/91)
tracks this case. The saved client trust/runtime floors and old receipt metadata
are retained, and a strictly newer trust generation starts a new runtime fence.

Local logs identify `welcome.host_trust_gen_rollback` with the two counters,
`welcome.journal_storage`, or the failed welcome field name. They never include
account/device values, host-error text, prompt content or other session payloads.

**Host statuses.** The Mac, iPhone and Android show each host with one of five:

- **Connected**: this app has the host's encrypted session open.
- **Connecting…**: this app is opening it, including the Touch ID or Face ID step.
- **Disconnected**: the host is reachable, but this app's attempt failed or its
  session ended with an error. On the Mac, the host's page gives the reason and
  **Try Again**.
- **Available**: the host is connected to Station, or directly to this Mac, and
  isn't open in this app. A cancelled Touch ID or Face ID returns here. On the
  Mac, the host's page offers **Connect**.
- **Offline**: the host isn't connected to Station or to this Mac. Its page has
  no button; **Connect** returns when Station reaches the host again.

Station's presence answer (`GET /api/remote/v1/hosts/presence?genesis=…`) tells
Available from Offline. Apps ask every 15 seconds while a host list is on screen.
The phones also ask while a saved chat whose host isn't open is on screen, and
while their reconnect on return waits to choose a host. An answer counts for 60
seconds. Until Station first answers, a host that no session decides shows no
status.

**Agent statuses.** Each agent on a Connected host shows what Atem reports it
doing, with the same words on all three apps:

- **Ready**: its turn is done and it waits for your next message (Atem's `ready`).
- **Working**: it is in a turn.
- **Waiting**: it needs you, usually an approval.
- **Unknown**: Atem has no reliable report; the agent may still be running.
- **Stopped**: its process isn't running.

The phones also show **Reconnecting** while their link to the host is down. A
host's status and an agent's status are separate: an agent's status shows only
once its host is Connected. On the phones, a saved chat whose host isn't open
shows the host's status instead, and none while it's unknown.

On the Mac, each listed host also reads "Paired on" and the name Station's device
list gives the Astation that last paired it (the signer of its newest `add_host`).
This Mac falls back to its own name, and is marked "(this Mac)". A device Station doesn't list reads
"another device".

**Host page.** Selecting a host in the **Agents** window shows its page: the host's
name, its status and "Paired on", the folders its agents start in, its groups,
**New Agent…**, tasks that wait for your decision, its agents, and a ⋯ menu with
**Copy Host ID**, the host's lock and **Revoke Host from Account…**.

**Revoke Host from Account…** removes the host from your account on all your
devices (the device list's `remove_host`) and replaces the account key, also
while the host is offline. Run `atem pair` on the host to use it again. Astation
asks first, then for Touch ID or the Mac password. Only a manager can revoke. If
the removal doesn't finish, or Touch ID is cancelled, Astation says why and
offers **Retry**, **Cancel Removal** or **Later**, as it does after Deny and
Revoke.

This Mac's name is the computer's own until you choose another: in Settings >
Devices and Security > This Mac, click **Rename…**. Your phones and other Macs then show
the new name. It takes up to 64 characters and no Touch ID; an empty name goes
back to the computer's own.

When Astation alone reconnects, it requests a fresh endpoint proof from the
relay's restored connections. Atem must handle that challenge on its existing
socket and discard previous remote streams and control leases before resuming.
Older Atem builds that ignore late authentication challenges can leave a running
Atem without an authenticated connection. That companion fix is coordinated with the Atem owner
through shared project memory. On 2026-10-14 at 17:17 PDT, the running Genie host
answered a fresh challenge and authenticated after Astation restarted. The new runtime owns independent workers, which survive its restart; preserve
active conversations while arranging host updates with the Atem owner.

## Rendering and privacy

The first protocol shares canonical visible-screen ANSI updates, preserving
colors, cursor and supported terminal modes. It provides no remote scrollback
or complete conversation history. The zero-scrollback renderer avoids presenting
incidental repaint scrolls as a transcript. The capabilities the host advertises
for each session determine whether Astation enables Chat's message field. The
historical `/agent/` browser page provides an offline chat preview.

xterm 6.0.0, addon-fit 0.11.0 and Atem's matching Unicode-width provider are
bundled locally. The viewer loads no CDN, permits no external navigation and
passes agent output as bytes rather than HTML. Copy/paste require user actions;
agent terminal output cannot request the native clipboard. Terminal input/output
is redacted from network debug logs and is not saved by this feature.

Terminal input and output travel inside the authenticated, end-to-end
encrypted r9 channel. The signed device list
identifies the host and authorizes the client. See the
[r9 client protocol](../designs/protocol/r9-client.md).

## Verification

```sh
python3 scripts/setup-terminal-assets.py --verify
swift test --filter 'AtemSession|RemoteTerminal|AgentInputRouting|AgentChatWire'
```

Tests cover the serde-compatible wire format, real WebKit rendering and
bracketed paste, renderer credit and queue bounds, connection/process/stream
isolation, control revocation, unknown write outcomes, reconnects and pairing
revocation races. The full resource check also verifies that packaged apps
contain the viewer assets. Live provider tests must use independently owned
test sessions, preserving the user's active conversation.

WebKit regressions cover single-dispatch Command-V and native Edit/context-menu
paste, bracketed Paste & Go, and rejection without a stray Enter. They do not
replace the physical Cmd+V check against Claude's live input.

See [lifecycle and security invariants](../designs/remote-terminal.md).
