import CryptoKit
import XCTest
@testable import Menubar

@MainActor
final class AgentInputRoutingTests: XCTestCase {
    func testVerifiedInputUsesScopedControllerInsteadOfLegacyWireMessage() async throws {
        let f = try await ScopedInputFixture()
        var captured: [(RemoteTerminalConnection, String?, String, String)] = []
        f.hub.remoteAgentInputHandler = { route, agentId, kind, value in
            captured.append((route, agentId, kind, value))
            return true
        }
        f.hub.sendAgentText("inspect logs", agentId: "agent-9", clientId: f.second)
        f.hub.sendAgentKey("ctrl-c", agentId: "agent-9", clientId: f.second)
        XCTAssertEqual(captured.map { $0.0.clientId }, [f.second, f.second])
        XCTAssertEqual(captured.map { $0.1 }, ["agent-9", "agent-9"])
        XCTAssertEqual(captured.map { $0.2 }, ["text", "key"])
        XCTAssertEqual(captured.map { $0.3 }, ["inspect logs", "ctrl-c"])
        XCTAssertTrue(f.sent.isEmpty, "Input without a lease must never be sent")
        XCTAssertNil(f.hub.remoteInputStatusMessage)
    }

    func testPinnedTargetUsesTheSameVerifiedScopedRoute() async throws {
        let f = try await ScopedInputFixture()
        f.hub.pinnedClientId = f.second
        var target: RemoteTerminalConnection?
        f.hub.remoteAgentInputHandler = { route, _, _, _ in target = route; return true }
        f.hub.sendAgentText("route me")
        XCTAssertEqual(target?.clientId, f.second)
    }

    func testVerifiedHostWithoutHeldControllerFailsWithActionableHint() async throws {
        let f = try await ScopedInputFixture()
        f.hub.remoteAgentInputHandler = { _, _, _, _ in false }
        f.hub.sendAgentText("do not send", clientId: f.first)
        XCTAssertTrue(f.sent.isEmpty)
        XCTAssertTrue(f.hub.remoteInputStatusMessage?.contains("Take Control") == true)
    }

    func testUnverifiedHostNeverInvokesControllerAndDoesNotSend() async throws {
        let f = try await ScopedInputFixture(verified: false)
        var invoked = false
        f.hub.remoteAgentInputHandler = { _, _, _, _ in invoked = true; return true }
        f.hub.sendAgentText("do not send", clientId: f.first)
        f.hub.sendAgentKey("ctrl-c", clientId: f.first)
        XCTAssertFalse(invoked)
        XCTAssertTrue(f.sent.isEmpty)
        XCTAssertTrue(f.hub.remoteInputStatusMessage?.contains("atem pair verify") == true)
    }

    func testRevokedPairingCannotReuseScopedController() async throws {
        let f = try await ScopedInputFixture()
        var invoked = false
        f.hub.remoteAgentInputHandler = { _, _, _, _ in invoked = true; return true }
        let sessionId = try XCTUnwrap(f.hub.client(withId: f.first)?.authenticationSessionId)
        f.hub.deviceSessionStore.delete(sessionId: sessionId)
        f.hub.sendAgentText("do not send", clientId: f.first)
        XCTAssertFalse(invoked)
        XCTAssertTrue(f.sent.isEmpty)
    }

    func testOfflineExplicitTargetDoesNotFallbackToAnotherHost() async throws {
        let f = try await ScopedInputFixture()
        var invoked = false
        f.hub.remoteAgentInputHandler = { _, _, _, _ in invoked = true; return true }
        f.hub.sendAgentText("do not send", agentId: "agent", clientId: "offline")
        f.hub.sendAgentKey("enter", agentId: "agent", clientId: "offline")
        XCTAssertFalse(invoked)
        XCTAssertTrue(f.sent.isEmpty)
    }
}

/// Two paired hosts, authenticated on the Mac's relay socket.
@MainActor
private final class ScopedInputFixture {
    private let terminal: TerminalHubFixture
    private let before: Int
    let first: String, second: String
    var hub: AstationHubManager { terminal.hub }
    var sent: ArraySlice<[String: Any]> { terminal.socket.sent.dropFirst(before) }

    init(verified: Bool = true) async throws {
        terminal = try TerminalHubFixture(verified: verified)
        try await terminal.start(); try await terminal.authenticate()
        first = terminal.clientId
        try terminal.selectHost("second-host", verified: verified)
        try await terminal.authenticate()
        second = terminal.clientId
        XCTAssertEqual(terminal.hub.connectedClients.map(\.id), [first, second])
        before = terminal.socket.sent.count
    }
}
