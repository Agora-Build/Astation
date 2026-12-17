import Foundation
import XCTest
@testable import AstationRemote

@MainActor
final class RemotePhoneRelayBindTests: XCTestCase {
    private let genesis = String(repeating: "0f", count: 32)

    func testBindNamesTheSessionsHostAndDeviceList() throws {
        let text = try RemotePhoneHostAuthority.relayBindMessage(sessionID: "session-1", host: "Genie-dc1649f", genesis: genesis)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: String])
        XCTAssertEqual(fields, ["type": "relayBind", "session_id": "session-1", "host": "Genie-dc1649f", "genesis": genesis])
    }

    func testBindRefusesWhatTheStationRefuses() {
        for (host, genesis) in [("精灵", genesis), ("a b", genesis), ("", genesis),
                                ("Genie", genesis.uppercased()), ("Genie", "0f")] {
            XCTAssertThrowsError(try RemotePhoneHostAuthority.relayBindMessage(sessionID: "s", host: host, genesis: genesis),
                "\(host) \(genesis)")
        }
    }
}
