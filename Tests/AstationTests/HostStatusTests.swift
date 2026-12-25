import AtemClient
import AstationRemote
import XCTest
@testable import Menubar

@MainActor
final class HostStatusTests: XCTestCase {
    private func status(_ phase: AtemSessionClient.Phase, confirmation: Bool = false) -> AtemSessionClient.ConnectionStatus {
        AtemSessionClient.ConnectionStatus(phase: phase, message: "", hasRegistrySnapshot: false, canReconnect: false,
            unsupportedVersion: false, confirmationIncomplete: confirmation)
    }

    func testTheSessionDecidesOnceItIsOpenOrOpening() {
        XCTAssertEqual(RemoteHostStatus(session: status(.ready), present: false), .connected)
        XCTAssertEqual(RemoteHostStatus(session: status(.connecting), present: false), .connecting)
        XCTAssertEqual(RemoteHostStatus(session: status(.reconnecting), present: true), .connecting)
    }

    func testPresenceDecidesOtherwise() {
        XCTAssertEqual(RemoteHostStatus(session: nil, present: true), .available)
        XCTAssertEqual(RemoteHostStatus(session: status(.offline), present: true), .available)
        XCTAssertEqual(RemoteHostStatus(session: nil, present: false), .offline)
        XCTAssertEqual(RemoteHostStatus(session: status(.failed), present: false), .offline)
    }

    func testNoStatusUntilStationAnswersUnlessASessionDecides() {
        XCTAssertNil(RemoteHostStatus(session: nil, present: nil))
        XCTAssertNil(RemoteHostStatus(session: status(.failed), present: nil))
        XCTAssertEqual(RemoteHostStatus(session: status(.ready), present: nil), .connected)
        XCTAssertEqual(RemoteHostStatus(session: status(.connecting), present: nil), .connecting)
    }

    func testAFailureMarksAPresentHostDisconnectedUnlessTheOwnerDidNotConfirm() {
        XCTAssertEqual(RemoteHostStatus(session: status(.failed), present: true), .disconnected)
        XCTAssertEqual(RemoteHostStatus(session: status(.failed, confirmation: true), present: true), .available)
    }

    func testLabelsAndOrderAreTheOwnersFive() {
        XCTAssertEqual(RemoteHostStatus.allCases.map(\.label), ["Connected", "Connecting…", "Disconnected", "Available", "Offline"])
        XCTAssertEqual(RemoteHostStatus.allCases.map(\.rank), [0, 1, 2, 3, 4])
        XCTAssertEqual(HostRoute.of(clientID: StationHostSessions.clientID("host-a")), .station)
        XCTAssertEqual(HostRoute.of(clientID: "relay-host-a"), .relay)
        XCTAssertEqual(HostRoute.of(clientID: "socket-1"), .thisMac)
    }

    func testThePairingIsTheNewestAddHostsSigner() throws {
        func entry(_ body: [String: Any]) throws -> String {
            let json = try JSONSerialization.data(withJSONObject: ["body": body, "sig": String(repeating: "A", count: 86)])
            return String(decoding: json, as: UTF8.self)
        }
        func addHost(_ host: String, by signer: String) throws -> String {
            try entry(["type": "atem-membership-entry", "v": 1, "account_id": "account-a", "seq": 2,
                "prev_hash": String(repeating: "0", count: 64), "action": "add_host", "signer": signer, "signed_at": 1,
                "host": ["host_id": host, "host_trust_gen": 1, "host_key": ["alg": "ed25519", "pub": "AA"]]])
        }
        let entries = try [addHost("truck", by: "mac"), addHost("genie", by: "mac"), addHost("genie", by: "phone"),
            entry(["type": "atem-membership-entry", "v": 1, "action": "remove_host", "signer": "mac",
                "host_id": "truck"]), "not json"]
        XCTAssertEqual(HostPairing.signers(entries: entries), ["truck": "mac", "genie": "phone"],
            "a host re-paired on another device counts as paired there")
    }

    func testThePairingIsNamedAsStationNamesThatAstation() {
        func device(_ id: String, _ label: String) -> RelayAccountDevice {
            RelayAccountDevice(astationId: id, label: label, dataAccount: "account-a", registeredAt: 1, lastSeenAt: 1, online: true)
        }
        let devices = [device("mac", "Brents-Working-Truck"), device("phone", "iPhone"), device("odd", "\u{0}")]
        func label(_ signer: String?, macName: String? = "Truck") -> String {
            HostPairing.label(signer: signer, thisMac: "mac", devices: devices, macName: macName)
        }
        XCTAssertEqual(label("phone"), "Paired on \u{2068}iPhone\u{2069}")
        XCTAssertEqual(label("mac"), "Paired on \u{2068}Brents-Working-Truck\u{2069} (this Mac)", "Station's name comes first")
        XCTAssertEqual(HostPairing.label(signer: "mac", thisMac: "mac", devices: [], macName: "Truck"),
            "Paired on \u{2068}Truck\u{2069} (this Mac)", "this Mac's own name when Station has none")
        XCTAssertEqual(HostPairing.label(signer: "mac", thisMac: "mac", devices: [], macName: nil), "Paired on this Mac")
        XCTAssertEqual(label("tablet"), "Paired on another device")
        XCTAssertEqual(label("odd"), "Paired on another device", "a name that isn't readable isn't shown")
        XCTAssertEqual(label(nil), "Paired on another device")
    }

    func testFailureKindsAndTheMismatchText() {
        XCTAssertEqual(AstationR9Connection.failureKind(RemoteOwnerAuthenticationError.denied), .confirmation)
        XCTAssertEqual(AstationR9Connection.failureKind(RemoteRecoveryError.confirmationRequired), .confirmation)
        XCTAssertEqual(AstationR9Connection.failureKind(nil), .error)
        let invalid = AtemError.Invalid(code: "malformed", detail: "migration")
        XCTAssertEqual(AstationR9Connection.failureKind(invalid), .error)
        XCTAssertEqual(AstationR9Connection.connectionFailureMessage(invalid),
            "Atem sent a message this Astation can't read (migration). Update Astation and Atem to matching versions, then retry.")
    }
}
