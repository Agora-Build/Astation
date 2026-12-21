import XCTest
@testable import AstationRemote

@MainActor
final class RemoteStationRouteBindingTests: XCTestCase {
    func testPhoneStagesItsSelectedStationAndOnlyAcceptsTheCurrentLinksReceipt() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "phone-station-route-v1", withExtension: "json", subdirectory: "Fixtures"))
        let vector = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let token = try XCTUnwrap(vector["test_session_token"] as? String)
        let request = try JSONSerialization.data(withJSONObject: XCTUnwrap(vector["request"]))
        let ack = try JSONSerialization.data(withJSONObject: XCTUnwrap(vector["accepted"]))
        let home = NativePairingContext(accountGeneration: UUID(), account: "account-test",
            station: "https://custom.example:8443", astationID: "astation-test")
        let peer = NativePairingSession.Peer(device: "atem-test", session: "session-test", connection: UUID().uuidString)
        let pin = RemoteStationRoute.Anchor(account: home.account, genesis: String(repeating: "12", count: 32), host: peer.device, trust: 15)
        func context() throws -> RemoteStationRoute.Context {
            try XCTUnwrap(RemotePhoneHomeLink.stationRouteContext(home: home, peer: peer, link: UUID(), anchor: pin))
        }
        var current = try context()
        var offers: [Data] = []
        var revisions: [UInt64] = []
        let controller = RemoteStationRouteController(codec: .shared, current: { $0 == current }, token: { _ in token },
            send: { bytes, _ in offers.append(bytes) }, accepted: { _, value in revisions.append(value.revision) })
        controller.receive(request, context: current)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: XCTUnwrap(offers.first)) as? NSDictionary, vector["offer"] as? NSDictionary)
        controller.receive(ack, context: current)
        XCTAssertEqual(revisions, [8])
        controller.invalidate()
        controller.receive(request, context: current)
        let old = current
        current = try context()
        controller.receive(ack, context: old)
        controller.receive(ack, context: current)
        XCTAssertEqual(revisions, [8])
        let other = RemoteStationRoute.Anchor(account: "other-account", genesis: pin.genesis, host: peer.device, trust: 15)
        XCTAssertNil(RemotePhoneHomeLink.stationRouteContext(home: home, peer: peer, link: UUID(), anchor: other))
    }

    func testProductionCodecCompletesTheIndependentVectorOnlyOnce() throws {
        let f = try BindingRouteFixture()
        f.controller.receive(f.request, context: f.context)
        let offer = try XCTUnwrap(f.sent.last)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: offer) as? NSDictionary, f.vector["offer"] as? NSDictionary)
        XCTAssertTrue(f.results.isEmpty)
        f.controller.receive(f.accepted, context: f.context)
        f.controller.receive(f.accepted, context: f.context)
        XCTAssertEqual(f.results, [.init(revision: 8)])
    }

    func testWrongSessionAndTamperedAckCannotFinishButTheValidAckCan() throws {
        let f = try BindingRouteFixture()
        f.controller.receive(f.request, context: f.context)
        let body = try XCTUnwrap((f.vector["accepted"] as? [String: Any])?["data"] as? [String: Any])
        let proof = try XCTUnwrap((body["accepted"] as? [String: Any])?["proof"] as? String)
        let altered = String(decoding: f.accepted, as: UTF8.self)
            .replacingOccurrences(of: proof, with: String(repeating: "A", count: 43))
        XCTAssertNotEqual(Data(altered.utf8), f.accepted)
        f.controller.receive(Data(altered.utf8), context: f.context)
        XCTAssertTrue(f.results.isEmpty)
        f.token = "different-test-session"
        f.controller.receive(f.accepted, context: f.context)
        XCTAssertTrue(f.results.isEmpty)
        f.token = f.vector["test_session_token"] as! String
        f.controller.receive(f.accepted, context: f.context)
        XCTAssertEqual(f.results.count, 1)
    }

    func testDifferentCurrentOriginCannotAcceptAnOldOriginAcknowledgment() throws {
        let f = try BindingRouteFixture(station: "https://other.example:8443")
        f.controller.receive(f.request, context: f.context)
        let raw = try XCTUnwrap(f.sent.last)
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
        let payload = try XCTUnwrap(envelope["data"] as? [String: Any])
        XCTAssertEqual((payload["offer"] as? [String: Any])?["relay_url"] as? String, "https://other.example:8443")
        f.controller.receive(f.accepted, context: f.context)
        XCTAssertTrue(f.results.isEmpty)
    }

    func testFreshOfferAndDeadlineFenceTheRealSignedAcknowledgment() throws {
        let f = try BindingRouteFixture()
        f.controller.receive(f.request, context: f.context)
        let fresh = String(decoding: f.request, as: UTF8.self)
            .replacingOccurrences(of: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee", with: "bbbbbbbb-bbbb-4ccc-8ddd-eeeeeeeeeeee")
        f.controller.receive(Data(fresh.utf8), context: f.context)
        f.controller.receive(f.accepted, context: f.context)
        XCTAssertTrue(f.results.isEmpty)

        let expired = try BindingRouteFixture()
        expired.controller.receive(expired.request, context: expired.context)
        expired.clock += 30
        expired.controller.receive(expired.accepted, context: expired.context)
        XCTAssertTrue(expired.results.isEmpty)
    }
}

@MainActor
private final class BindingRouteFixture {
    let vector: [String: Any]
    let request: Data
    let accepted: Data
    let context: RemoteStationRoute.Context
    var token: String
    var clock: TimeInterval = 100
    var sent: [Data] = []
    var results: [RemoteStationRoute.Acceptance] = []
    lazy var controller = RemoteStationRouteController(codec: .shared,
        current: { [unowned self] in $0 == context }, token: { [unowned self] _ in token },
        send: { [unowned self] bytes, _ in sent.append(bytes) },
        accepted: { [unowned self] _, value in results.append(value) }, now: { [unowned self] in clock })

    // until the #303 pin: the vendored station-route-v1 vector's offer still carries relay_only: true
    init(vector name: String = "phone-station-route-v1", station: String? = nil) throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"))
        vector = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        request = try JSONSerialization.data(withJSONObject: XCTUnwrap(vector["request"]), options: [.sortedKeys])
        accepted = try JSONSerialization.data(withJSONObject: XCTUnwrap(vector["accepted"]), options: [.sortedKeys])
        token = try XCTUnwrap(vector["test_session_token"] as? String)
        let offer = try XCTUnwrap(((vector["offer"] as? [String: Any])?["data"] as? [String: Any])?["offer"] as? [String: Any])
        let host = try XCTUnwrap(((offer["request"] as? [String: Any])?["context"]) as? [String: Any])
        context = RemoteStationRoute.Context(client: "test-client", connection: "test-connection", transport: "test-transport",
            accountGeneration: UUID(), account: "account-test", astation: "astation-test", atem: "atem-test", session: "session-test",
            station: try station ?? XCTUnwrap(offer["relay_url"] as? String), direct: false,
            anchor: .init(account: "account-test", genesis: String(repeating: "12", count: 32),
                host: try XCTUnwrap(host["host_device_id"] as? String), trust: 15))
    }
}
