# Agent browser preview

For a live agent on your Mac, open **Tools > Agents**, choose the host and agent,
then select **Open Terminal**. The native client authenticates the host with
its pinned device list and carries agent traffic over r9. If an older host
needs its first pin, follow the [Remote Terminal setup](remote-terminal.md#start-a-session).

Opening an old companion link displays those native instructions and a link
to the interactive preview. The browser discards the URL fragment. At
`/agent/?preview=1`, you can type a sample prompt and see a locally generated
reply. The preview uses static assets and its content security policy blocks
network connections from the page.

## Verification

```sh
swift test --filter 'AgentChatWireTests|RemoteTerminalHubTests|DirectConnectionTests'
node --test webapp/tests/agent-chat.test.mjs webapp/tests/agent-markdown.test.mjs
# Against the local webapp test container
CHROME_BIN=google-chrome WEBAPP_TEST_ORIGIN=http://localhost:8080 node --test webapp/tests/hosting.test.mjs
```

The browser test opens both an old link and the preview. The shared synthetic
transcript fixture covers the inner chat format. Native transport tests cover
refusal of clear agent traffic and acceptance only through the r9 channel.
