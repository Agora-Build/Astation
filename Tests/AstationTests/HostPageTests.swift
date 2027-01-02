import AstationRemote
import XCTest
@testable import Menubar

@MainActor
final class HostPageTests: XCTestCase {
    private func session(_ phase: AtemSessionClient.Phase, message: String = "", snapshot: Bool = false,
        canReconnect: Bool = false, confirmation: Bool = false) -> AtemSessionClient.ConnectionStatus {
        AtemSessionClient.ConnectionStatus(phase: phase, message: message, hasRegistrySnapshot: snapshot,
            canReconnect: canReconnect, unsupportedVersion: false, confirmationIncomplete: confirmation)
    }

    private func notice(_ status: RemoteHostStatus?, session: AtemSessionClient.ConnectionStatus? = nil, opened: Bool = true,
        station: Bool = false, stationNotice: String? = nil, blocked: RemoteAccessBlockReason? = nil) -> HostPageNotice? {
        HostPage.notice(status: status, session: session, opened: opened, station: station, stationNotice: stationNotice,
            blocked: blocked)
    }

    func testAnOpenPageBringsItsHostBack() {
        func next(_ id: String, _ status: RemoteHostStatus?, isOpen: Bool = true, _ session: AtemSessionClient.ConnectionStatus?) -> HostPage.Reconnect? {
            HostPage.reconnect(clientID: id, status: status, isOpen: isOpen, session: session)
        }
        let failed = session(.failed, canReconnect: true)
        XCTAssertEqual(next("station-truck", .disconnected, failed), .tryAgain)
        XCTAssertNil(next("relay-truck", .disconnected, failed), "its link comes back by itself, and trying again resets every host's")
        XCTAssertNil(next("station-truck", .offline, failed), "it waits until Station reaches the host")
        XCTAssertNil(next("station-truck", .available, session(.failed, canReconnect: true, confirmation: true)), "the owner said no")
        XCTAssertNil(next("station-truck", .connected, session(.ready)))
        XCTAssertNil(next("station-truck", .connecting, session(.connecting)))
        XCTAssertEqual(next("station-truck", .available, isOpen: false, nil), .open("truck"), "the device list changed")
        XCTAssertNil(next("station-truck", .offline, isOpen: false, nil))
    }

    func testAnAvailableHostOffersConnectAndAnOfflineOneNoButton() throws {
        let available = try XCTUnwrap(notice(.available, opened: false, station: true))
        XCTAssertEqual(available.title, "Online, and not open on this Mac")
        XCTAssertEqual(available.text, "Connect to see its agents.")
        XCTAssertEqual(available.action?.rawValue, "Connect")

        let offline = try XCTUnwrap(notice(.offline, opened: false, station: true, stationNotice: "An old refusal."))
        XCTAssertEqual(offline.title, "Station can’t reach this host")
        XCTAssertEqual(offline.text, "Check that the host is on and connected. Messages wait for it at Relayed.")
        XCTAssertNil(offline.action)

        let unknown = try XCTUnwrap(notice(nil, opened: false, station: true))
        XCTAssertEqual(unknown, HostPageNotice(title: "", text: ""), "a spinner until Station first answers")
    }

    func testADisconnectedHostGivesTheReasonAndTryAgain() throws {
        let failed = try XCTUnwrap(notice(.disconnected, session: session(.failed, message: "The channel closed.", canReconnect: true)))
        XCTAssertEqual(failed.title, "The connection failed")
        XCTAssertEqual(failed.text, "The channel closed. The host is online, so messages between hosts still reach it.")
        XCTAssertEqual(failed.action?.rawValue, "Try Again")
        XCTAssertNil(notice(.disconnected, session: session(.failed, message: "The journal didn't load."))?.action,
            "no button when trying again can't help")

        let refused = try XCTUnwrap(notice(.available, opened: false, station: true, stationNotice: "This Mac isn't on the list."))
        XCTAssertEqual(refused, HostPageNotice(symbol: "exclamationmark.triangle", title: "The connection failed",
            text: "This Mac isn't on the list.", action: .tryAgain))

        let away = try XCTUnwrap(notice(.offline, session: session(.failed, message: "The channel closed.", canReconnect: true),
            station: true))
        XCTAssertEqual(away.title, "Station can’t reach this host")
        XCTAssertEqual(away.text, "The channel closed. Check that the host is on and connected. Messages wait for it at Relayed.")
        XCTAssertNil(away.action)
    }

    func testACancelledConfirmationLeavesConnect() throws {
        let cancelled = try XCTUnwrap(notice(.available,
            session: session(.failed, message: "Confirmation wasn't completed.", canReconnect: true, confirmation: true)))
        XCTAssertEqual(cancelled.title, "Online, and not open on this Mac")
        XCTAssertEqual(cancelled.action, .connect)
    }

    func testConnectingShowsNoButtonAndAnOpenSessionShowsTheAgents() throws {
        for phase in [AtemSessionClient.Phase.connecting, .reconnecting, .ready] {
            let opening = try XCTUnwrap(notice(phase == .ready ? .connected : .connecting, session: session(phase)))
            XCTAssertEqual(opening, HostPageNotice(title: "Connecting…", text: "Opening a secure session."))
        }
        XCTAssertNil(notice(.connected, session: session(.ready, snapshot: true)))
    }

    func testABlockedHostSaysWhyBeforeAnySessionState() throws {
        let unverified = try XCTUnwrap(notice(.available, session: session(.failed, canReconnect: true), blocked: .verificationRequired))
        XCTAssertEqual(unverified.title, "Verify this Atem")
        XCTAssertEqual(unverified.text, RemoteAccessBlockReason.verificationRequired.localizedDescription)
        XCTAssertNil(unverified.action)
    }

    func testTheRevokeQuestionSaysWhatItDoes() {
        XCTAssertEqual(HostRevoke.title("Genie"), "Revoke Genie from your account?")
        for part in ["lost, sold", "leaves every group", "credentials, memory and vaults are deleted", "account key is replaced", "locks at once", "pair it again"] {
            XCTAssertTrue(HostRevoke.text.contains(part), part)
        }
    }

    func testTheRevokeQuestionNamesTheAgoraProjectsTheHostCouldUse() {
        let change = "If someone you don’t trust may have used this host while it was unlocked, also change the certificate in Agora Console."
        XCTAssertEqual(HostRevoke.text(connections: ["Agora:Astation dev", "Agora:Playground"]),
            HostRevoke.text + "\n\nIt could use Agora: Astation dev and Agora: Playground. " + change)
        XCTAssertEqual(HostRevoke.text(connections: []), HostRevoke.text, "it held no certificate")
        XCTAssertEqual(HostRevoke.text(connections: nil),
            HostRevoke.text + "\n\nAstation couldn’t check which Agora projects and MCP servers it could use. "
                + change.dropLast() + " and the keys of its MCP servers.")
        XCTAssertEqual(HostRevoke.text(connections: ["Agora:Astation dev", "MCP:GitHub"]),
            HostRevoke.text + "\n\nIt could use Agora: Astation dev and MCP server GitHub. " + change.dropLast() + " and the keys of its MCP servers.")
        XCTAssertEqual(HostRevoke.text(connections: ["MCP:GitHub"]), HostRevoke.text + "\n\nIt could use MCP server GitHub. "
            + "If someone you don’t trust may have used this host while it was unlocked, also change the keys of its MCP servers.")
    }

    @MainActor
    func testTheRevokeQuestionWaitsOnlySoLongForTheAgoraProjects() async throws {
        let inTime = await HostRevoke.connections(within: .seconds(30)) { ["Agora:Astation dev"] }
        XCTAssertEqual(inTime, ["Agora:Astation dev"])

        var late: CheckedContinuation<[String]?, Never>?
        var cancelled: Bool?
        let none = await HostRevoke.connections(within: .milliseconds(20)) {
            let answer = await withCheckedContinuation { late = $0 }
            cancelled = Task.isCancelled
            return answer
        }
        XCTAssertNil(none)
        XCTAssertNil(cancelled, "it still waits")
        try XCTUnwrap(late).resume(returning: ["Agora:Astation dev"])
        while cancelled == nil { await Task.yield() }
        XCTAssertEqual(cancelled, true, "a read cut short gives up the account lock before the removal needs it")
    }
}
