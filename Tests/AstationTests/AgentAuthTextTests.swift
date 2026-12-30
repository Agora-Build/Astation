import AstationRemote
import XCTest
@testable import Menubar

final class AgentAuthTextTests: XCTestCase {
    func testModelsReadAsPeopleNameThem() {
        XCTAssertEqual(AgentAuthText.modelLabel("claude-opus-5-5"), "Opus 5.5")
        XCTAssertEqual(AgentAuthText.modelLabel("claude-sonnet-5-5-20261101"), "Sonnet 5.5")
        XCTAssertEqual(AgentAuthText.modelLabel("claude-sonnet-4-20250514"), "Sonnet 4")
        XCTAssertEqual(AgentAuthText.modelLabel("claude-3-5-haiku-20241022"), "Haiku 3.5")
        XCTAssertEqual(AgentAuthText.modelLabel("claude-fable-5-2"), "Fable 5.2")
        XCTAssertEqual(AgentAuthText.modelLabel("opus"), "Opus (latest)")
        XCTAssertEqual(AgentAuthText.modelLabel("opus[1m]"), "Opus (latest) · 1M context")
        XCTAssertEqual(AgentAuthText.modelLabel("claude-opus-5-5[1m]"), "Opus 5.5 · 1M context")
        for name in ["gpt-5.5-codex", "opusplan", "claude-unknown-5-5", ""] {
            XCTAssertEqual(AgentAuthText.modelLabel(name), name)
        }
    }

    func testModesNameWhatTheyUse() {
        XCTAssertEqual(AgentAuthText.modeLabel("env", provider: "claude"), "API key on the host")
        XCTAssertEqual(AgentAuthText.modeLabel("none", provider: "claude"), "Host setup")
        XCTAssertEqual(AgentAuthText.modeLine("oauth", provider: "codex"), "Your ChatGPT account, signed in on the host.")
        XCTAssertEqual(AgentAuthText.modeLabel("oauth", provider: "codex"), "ChatGPT sign-in")
        XCTAssertEqual(AgentAuthText.modeLine("none", provider: "claude"), "Claude Code as it’s already set up on the host.")
        XCTAssertEqual(AgentAuthText.modeLine("env", provider: "claude"), "The key already set on this host.")
    }

    func testCredentialsModeAndItsRefusals() {
        XCTAssertEqual(AgentAuthText.modeLabel("credentials", provider: "claude"), "Atem Credentials")
        XCTAssertTrue(AgentAuthText.refusal("no_key", mode: "credentials").hasPrefix("Atem Credentials has no usable Anthropic key"))
        XCTAssertTrue(AgentAuthText.refusal("no_key", mode: "env").hasPrefix("This host has no Claude key set."))
        let texts = Set(["cred_locked", "cred_no_grant", "cred_integrity", "cred_unavailable"].map { AgentAuthText.refusal($0) })
        XCTAssertEqual(texts.count, 4)
        XCTAssertFalse(texts.contains("The host refused this launch."))
        XCTAssertEqual(AgentAuthText.launchRefusal("busy"), "Launch refused: busy")
        XCTAssertEqual(AgentAuthText.launchRefusal("forbidden"), "Launch refused: forbidden")
        XCTAssertEqual(AgentAuthText.launchRefusal("several_groups"), "Several groups hold this folder’s repo. Choose the one to use.")
        XCTAssertEqual(AgentAuthText.launchRefusal("other_group"),
            "This folder’s repo isn’t in that group. Choose another group or folder.")
    }

    func testCredentialsTextsNameTheProvidersKey() {
        XCTAssertEqual(AgentAuthText.modeLine("credentials", provider: "claude"),
            "Uses ANTHROPIC_API_KEY. The agent never sees the key.")
        XCTAssertEqual(AgentAuthText.modeLine("credentials", provider: "codex"),
            "Uses OPENAI_API_KEY. The agent never sees the key.")
        XCTAssertEqual(AgentAuthText.keyLine(("ANTHROPIC_API_KEY", "truck-genie"), provider: "claude"),
            "Uses ANTHROPIC_API_KEY from truck-genie. The agent never sees the key.")
        XCTAssertEqual(AgentAuthText.keyLine(nil, provider: "claude"),
            "Atem Credentials has no usable Anthropic key for this workspace. Add one in Credentials, or choose another sign-in.")
        XCTAssertEqual(AgentAuthText.refusal("no_key", mode: "credentials", provider: "codex"),
            "Atem Credentials has no usable OpenAI key for this workspace. Add one in Credentials, or choose another sign-in.")
        XCTAssertEqual(AgentAuthText.refusal("cred_no_grant", mode: "credentials", provider: "codex"),
            "This host doesn't have the account's OpenAI key yet. Open Credentials to see if a change still has to finish, then launch again.")
        XCTAssertEqual(AgentAuthText.refusal("cred_no_grant", mode: "credentials", provider: "claude"),
            "This host doesn't have the account's Anthropic key yet. Open Credentials to see if a change still has to finish, then launch again.")
    }

    func testSettingsArgsHasItsOwnTextInEveryMode() {
        let texts = Set(["none", "env", "oauth", "credentials"].map { AgentAuthText.refusal("settings_args", mode: $0) })
        XCTAssertEqual(texts, ["This host's CLAUDE_CLI_ARGS passes --settings, which Atem reserves for chat and approvals. Remove --settings there, then launch again."])
    }

    func testCodexRefusalsNameItsOwnKeyAndSetup() {
        for code in ["no_key", "cred_no_grant"] {
            let text = AgentAuthText.refusal(code, mode: "none", provider: "codex")
            XCTAssertTrue(text.contains("a credential this agent needs") || text.contains("needs a credential"), text)
            XCTAssertFalse(text.contains("OpenAI"), "The host's own setup may use any key")
        }
        XCTAssertEqual(AgentAuthText.refusal("no_key", mode: "env", provider: "codex"),
            "This host has no OpenAI key set. Add one to the profile's env file, or use ChatGPT sign-in.")
        XCTAssertEqual(AgentAuthText.refusal("settings_key", mode: "credentials", provider: "codex"),
            "This host's Codex setup routes it elsewhere: an admin config in /etc/codex sets a provider or base URL, or the .env in CODEX_HOME sets a proxy. Choose Host setup, or remove that setting.")
        XCTAssertEqual(AgentAuthText.refusal("settings_key", mode: "credentials", provider: "claude"),
            "This host's Claude settings choose a key or another platform. Choose Host setup, or remove that setting.")
    }

    func testCodexArgsHasItsOwnText() {
        XCTAssertEqual(AgentAuthText.refusal("codex_args", mode: "credentials"), "This host's CODEX_CLI_ARGS passes an option that would take Codex past Atem Credentials, such as -c, --profile or a subcommand. Remove it there, or choose another sign-in.")
    }
}
