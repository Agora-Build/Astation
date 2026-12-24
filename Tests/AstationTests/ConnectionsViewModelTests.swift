import AstationRemote
import XCTest
@testable import Menubar

final class ConnectionsViewModelTests: XCTestCase {
    func testProcessIndicatorDoesNotDependOnAgentActivity() throws {
        for state in ["running", "exited", "interrupted", "recovery_required", "closed", "removed"] {
            for (activity, label) in [("ready", "Ready"), ("working", "Working"), ("waiting", "Waiting"), ("unknown", "Unknown")] {
                let descriptor: [String: Any] = [
                    "session_id": "ses-aaaaaaaaaaaa", "process_gen": "22222222-2222-4222-8222-222222222222",
                    "provider": "codex", "cwd_label": "Atem", "state": state,
                    "activity": activity, "activity_since": 1, "controller": NSNull(),
                    "capabilities": ["terminal-v1"], "created_at": 1
                ]
                let session = try JSONDecoder().decode(AtemSessionDescriptor.self, from: JSONSerialization.data(withJSONObject: descriptor))
                let agent = AtemAgentInfo(session: session)
                XCTAssertEqual(agent.isRunning, state == "running", "\(state)/\(activity)")
                XCTAssertEqual(agent.activityLabel, state == "running" ? label : "Stopped")
                XCTAssertEqual(agent.kind, "Codex")
                XCTAssertEqual(agent.name, "Atem")
            }
        }
    }

    func testOnlineClientsCollapseSameDeviceAndPreferDirectConnection() {
        let connectedAt = Date()
        let relay = ConnectedClient(
            id: "relay-atem-office",
            clientType: "Atem",
            connectedAt: connectedAt.addingTimeInterval(10),
            hostname: "office-mac",
            atemId: "atem-office"
        )
        let direct = ConnectedClient(
            id: "direct-socket",
            clientType: "Atem",
            connectedAt: connectedAt,
            hostname: "office-mac",
            atemId: "atem-office"
        )

        let result = AtemClientListModel.onlineClients([relay, direct])

        XCTAssertEqual(result.map(\.id), ["direct-socket"])
    }

    func testOnlineClientsPreferPinnedConnectionForSameDevice() {
        let direct = ConnectedClient(
            id: "direct-socket",
            clientType: "Atem",
            connectedAt: Date(),
            atemId: "atem-office"
        )
        let relay = ConnectedClient(
            id: "relay-atem-office",
            clientType: "Atem",
            connectedAt: Date(),
            atemId: "atem-office"
        )

        let result = AtemClientListModel.onlineClients(
            [direct, relay],
            preferredClientId: relay.id
        )

        XCTAssertEqual(result.map(\.id), ["relay-atem-office"])
    }

    func testOnlineClientsKeepLegacyConnectionsDistinct() {
        let first = ConnectedClient(
            id: "legacy-1",
            clientType: "Atem",
            connectedAt: Date(),
            hostname: "shared-hostname"
        )
        let second = ConnectedClient(
            id: "legacy-2",
            clientType: "Atem",
            connectedAt: Date(),
            hostname: "shared-hostname"
        )

        let result = AtemClientListModel.onlineClients([second, first])

        XCTAssertEqual(result.map(\.id), ["legacy-1", "legacy-2"])
    }

    func testEachHostShowsOnceWithItsRouteAndBestStatusFirst() {
        let connected = [
            ConnectedClient(id: "socket-1", clientType: "Atem", connectedAt: Date(), atemId: "atem-online"),
            ConnectedClient(id: "relay-atem-relay", clientType: "Atem", connectedAt: Date(), atemId: "atem-relay"),
        ]
        let statuses: [String: RemoteHostStatus] = ["socket-1": .available, "relay-atem-relay": .connected,
            "station-alpha-listed": .offline, "station-zeta-listed": .disconnected]
        let rows = AtemClientListModel.hostRows(online: connected, listed: ["zeta-listed", "atem-online", "alpha-listed"],
            displayName: { $0 == "alpha-listed" ? "Studio" : nil },
            pairedOn: { $0 == "atem-online" ? "Paired on Truck" : "Paired on another device" },
            status: { statuses[$0] ?? .offline })

        XCTAssertEqual(rows.map(\.atemId), ["atem-relay", "zeta-listed", "atem-online", "alpha-listed"])
        XCTAssertEqual(rows.map(\.id), ["relay-atem-relay", "station-zeta-listed", "socket-1", "station-alpha-listed"],
            "A listed host this Mac is linked to shows once, through its own link")
        XCTAssertEqual(rows.map(\.detail), ["Connected", "Disconnected · Paired on another device",
            "Available · Paired on Truck", "Offline · Paired on another device"], "a host off the list has no pairing label")
        XCTAssertEqual(rows.map(\.route), [.relay, .station, .thisMac, .station])
        XCTAssertEqual(rows.last?.label, HostDisplayName.label(name: "Studio", atemID: "alpha-listed"))
        XCTAssertEqual(AtemClientListModel.summary(rows), "1 Connected · 1 Disconnected · 1 Available · 1 Offline")
        XCTAssertEqual(AtemClientListModel.summary([]), "no hosts")
    }

    func testAConnectedHostCountsItsAgentsAndPutsWhatNeedsTheOwnerFirst() {
        let statuses: [String: RemoteHostStatus] = ["station-busy": .connected, "station-asks": .connected,
            "station-idle": .connected, "station-away": .available]
        let counts: [String: (running: Int, waiting: Int)] = ["station-busy": (2, 0), "station-asks": (3, 1),
            "station-idle": (0, 0), "station-away": (4, 2)]
        let rows = AtemClientListModel.hostRows(online: [], listed: ["busy", "asks", "idle", "away"],
            agents: { counts[$0] ?? (0, 0) }, status: { statuses[$0] })
        let count = Dictionary(uniqueKeysWithValues: rows.map { ($0.atemId, $0.count) })
        XCTAssertEqual(count["busy"], "2 agents")
        XCTAssertEqual(count["asks"], "1 needs you")
        XCTAssertEqual(count["idle"], .some(nil), "no agents, no count")
        XCTAssertEqual(count["away"], .some(nil), "a host with no open session says nothing about its agents")
        var row = AtemClientListModel.HostRow(atemId: "a", clientID: "a", label: "A", status: .connected)
        row.agents = 1
        XCTAssertEqual(row.count, "1 agent")
        row.waiting = 2
        XCTAssertEqual(row.count, "2 need you")
    }

    func testAHostNotOnTheListIsShownOnlyWhileLinked() {
        let rows = AtemClientListModel.hostRows(online: [], listed: [], status: { _ in .available })
        XCTAssertTrue(rows.isEmpty, "Old pairings off the device list aren't shown")
    }

    func testAStationHostShowsNoStatusUntilStationAnswersAndSortsWithTheOfflineOnes() {
        let statuses: [String: RemoteHostStatus] = ["station-a": .offline, "station-c": .available]
        let rows = AtemClientListModel.hostRows(online: [], listed: ["c", "b", "a"],
            pairedOn: { _ in "Paired on another device" }, status: { statuses[$0] })
        XCTAssertEqual(rows.map(\.atemId), ["c", "a", "b"])
        XCTAssertEqual(rows.map(\.detail), ["Available · Paired on another device", "Offline · Paired on another device",
            "Paired on another device"])
        XCTAssertEqual(AtemClientListModel.summary(rows), "1 Available · 1 Offline", "an unknown status isn't counted")
    }

    func testSummaryCountsConnectingWithItsLabel() {
        let rows = AtemClientListModel.hostRows(online: [], listed: ["a", "b"], status: { _ in .connecting })
        XCTAssertEqual(AtemClientListModel.summary(rows), "2 Connecting…")
    }
}
