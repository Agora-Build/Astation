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
        XCTAssertEqual(AgentAuthText.modeLabel("env", provider: "claude"), "API key")
        XCTAssertEqual(AgentAuthText.modeLabel("none", provider: "claude"), "Host setup")
        XCTAssertEqual(AgentAuthText.modeLine("oauth", provider: "codex"), "Your ChatGPT account, signed in on the host")
        XCTAssertEqual(AgentAuthText.modeLine("env", provider: "claude"), "The API key set for this profile on the host")
    }
}
