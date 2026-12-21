import AtemClient
import CryptoKit
import Foundation
import XCTest
@testable import AstationRemote

private final class OfferCheckpoint: RecoveryCheckpointBackend {
    var data: Data?
    func read() throws -> Data? { data }
    func write(_ data: Data, creating: Bool) throws { self.data = data }
}

/// Station's manager-offer routes for one list: the first valid answer wins, and a reply can be lost after it acted.
private final class OfferStation: @unchecked Sendable {
    let lock = NSLock()
    var offers: [String: (offer: String, decision: String?)] = [:]
    var now: UInt64 = 0
    var posts = 0
    var losePostReply = false

    func add(_ offer: RemoteManagerOffer) throws {
        let json = try RemoteEnrollmentCoding.json(offer)
        lock.withLock { offers[offer.id] = (json, nil) }
    }

    func record(_ id: String) -> Data? {
        offers[id].map { Data("{\"offer\":\($0.offer),\"decision\":\($0.decision ?? "null")}".utf8) }
    }

    func handle(_ request: URLRequest, genesis: String) throws -> (Int, Data) {
        try lock.withLock {
            let parts = try XCTUnwrap(request.url).pathComponents
            XCTAssertEqual(Array(parts[1...6]), ["api", "remote", "v1", "logs", genesis, "manager-offers"])
            if parts.count == 7 {
                let rows = try offers.values.filter { $0.decision == nil }
                    .map { try JSONSerialization.jsonObject(with: Data($0.offer.utf8)) }
                return (200, try JSONSerialization.data(withJSONObject: ["now": now, "offers": rows] as [String: Any]))
            }
            let id = parts[7]
            guard let stored = offers[id] else {
                return (404, Data("{\"error\":{\"code\":\"manager_offer_not_found\"}}".utf8))
            }
            if request.httpMethod == "POST" {
                posts += 1
                let text = String(decoding: try JSONSerialization.data(withJSONObject: RemoteRecoveryHTTPTests.requestBody(request)),
                    as: UTF8.self)
                if let winner = stored.decision, try canonicalJson(json: winner) != canonicalJson(json: text) {
                    return (409, Data("{\"error\":{\"code\":\"manager_offer_changed\"}}".utf8))
                }
                offers[id]?.decision = stored.decision ?? text
                if losePostReply { losePostReply = false; return (503, Data()) }
            }
            return (200, try XCTUnwrap(record(id)))
        }
    }
}

@MainActor
final class RemoteManagerOfferTests: XCTestCase {
    private let device = DeviceIdentityFixture()
    private var identity: RemoteAppleDeviceIdentity!
    private var list: HandoffFixture!
    private let station = OfferStation()
    private var http: RemoteRecoveryHTTP!
    private var origin = ""
    private var store: RemoteRecoveryStore!
    private var confirmations = 0
    private var allow = true

    override func setUp() async throws {
        identity = try device.load(account: "account-a")
        list = try HandoffFixture(phoneRoles: ["view"], member: identity.publicIdentity)
        station.now = list.now.wallMs
        let host = "offers-" + UUID().uuidString.lowercased() + ".example"
        origin = "https://" + host
        let genesis = list.log.genesisHash()
        RecoveryHTTPStub.install(host: host) { [station] in try station.handle($0, genesis: genesis) }
        addTeardownBlock { RecoveryHTTPStub.remove(host: host) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecoveryHTTPStub.self]
        http = try RemoteRecoveryHTTP(relayURL: origin, configuration: config, accessToken: { "phone-token" })
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        store = try RemoteRecoveryStore(name: "manager-offer", directory: directory, backend: OfferCheckpoint())
    }

    private var phone: String { identity.publicIdentity.deviceID }

    /// manager-a's signed offer to `target`.
    private func offer(to target: String? = nil, station: String? = nil, head: String? = nil, created: UInt64? = nil,
        lifetime: UInt64 = 300_000, signer: HandoffManagerKeys? = nil, manager: String = "manager-a") throws -> RemoteManagerOffer {
        let log = list.log, start = created ?? list.now.wallMs - 1_000
        let body = RemoteManagerOffer.Body(station: station ?? origin, account: log.accountId(), genesis: log.genesisHash(),
            head: head ?? log.head().hash, id: RemoteEnrollmentCoding.text(RemoteEnrollmentCoding.random()), manager: manager,
            target: target ?? phone, name: "Truck", created: start, expires: start + lifetime)
        let sig = try (signer ?? list.manager).signRaw(RemoteManagerOffer.signingInput(body))
        return RemoteManagerOffer(body: body, sig: RemoteEnrollmentCoding.text(sig))
    }

    private func update(_ action: RemoteManagerOfferAction) async throws -> RemoteManagerOfferState {
        try await RemoteManagerOfferAnswer.update(action, station: origin, identity: identity, log: list.log, transport: http,
            store: store, now: { self.list.now.wallMs }, check: {}, confirm: { name in
                XCTAssertEqual(name, "Truck")
                self.confirmations += 1
                return self.allow
            })
    }

    private func expect(_ action: RemoteManagerOfferAction, _ state: RemoteManagerOfferState, line: UInt = #line) async throws {
        let result = try await update(action)
        XCTAssertEqual(result, state, line: line)
    }

    /// The same objects as Station's offer_and_answer_signing_inputs_match_the_shared_vector.
    func testSigningInputsMatchStationsSharedVector() throws {
        let body = RemoteManagerOffer.Body(station: "https://station.test", account: "account-test",
            genesis: String(repeating: "ab", count: 32), head: String(repeating: "cd", count: 32),
            id: RemoteEnrollmentCoding.text(Data(repeating: 7, count: 32)), manager: "desk", target: "tablet", name: "Truck",
            created: 1_700_000_000_000, expires: 1_700_000_300_000)
        let offer = RemoteManagerOffer(body: body, sig: "")
        XCTAssertEqual(try offer.digest, "167ad1f9ef029fcd144a61434c38710dd7ad30f358d92d8be2477574c4e8ee1a")
        let answer = RemoteManagerOffer.Decision.Body(offer: String(repeating: "ef", count: 32), signer: "tablet",
            answer: .init(action: "accept"))
        XCTAssertEqual(Data(SHA256.hash(data: try RemoteManagerOffer.decisionInput(answer))).map { String(format: "%02x", $0) }
            .joined(), "5b2693e54e7ba687a288e2a7e2114609027a0150efb4978029aa55396c60fe88")
    }

    func testThePhoneAcceptsAfterConfirmationAndReadsALostReplyBack() async throws {
        let open = try offer()
        try station.add(open)
        try await expect(.refresh, .open(id: open.id, manager: "manager-a", name: "Truck", expires: open.expires))
        station.losePostReply = true
        do { _ = try await update(.accept(id: open.id)); XCTFail("the reply was lost") }
        catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .unavailable) }
        XCTAssertEqual(confirmations, 1)
        // The saved answer is read back without signing or asking again.
        try await expect(.refresh, .accepted(name: "Truck"))
        try await expect(.refresh, .accepted(name: "Truck"))
        XCTAssertEqual(confirmations, 1)
        XCTAssertEqual(station.posts, 1)
        let record = try RemoteManagerOffer.Record(XCTUnwrap(station.record(open.id)))
        XCTAssertEqual(try open.outcome(of: XCTUnwrap(record.decision), in: list.log), .accepted)
    }

    func testDecliningNeedsNoPromptAndARefusedPromptSignsNothing() async throws {
        let open = try offer()
        try station.add(open)
        allow = false
        do { _ = try await update(.accept(id: open.id)); XCTFail("denied") }
        catch { XCTAssertEqual(error as? RemoteOwnerAuthenticationError, .denied) }
        XCTAssertEqual(station.posts, 0)
        try await expect(.decline(id: open.id), .declined)
        XCTAssertEqual(confirmations, 1)
        try await expect(.refresh, .none)
    }

    func testAWithdrawalThatWonFirstEndsTheOffer() async throws {
        let open = try offer()
        try station.add(open)
        try await expect(.refresh, .open(id: open.id, manager: "manager-a", name: "Truck", expires: open.expires))
        let body = try open.withdrawal(by: "manager-a")
        let withdrawal = RemoteManagerOffer.Decision(body: body,
            sig: RemoteEnrollmentCoding.text(try list.manager.signRaw(RemoteManagerOffer.decisionInput(body))))
        station.lock.withLock { station.offers[open.id]?.decision = try? RemoteEnrollmentCoding.json(withdrawal) }
        try await expect(.accept(id: open.id), .withdrawn)
        XCTAssertEqual(station.posts, 0, "a closed offer isn't answered")
    }

    func testOnlyOffersThatVerifyForThisDeviceAreShown() async throws {
        let stranger = HandoffManagerKeys()
        for bad in [
            try offer(to: "manager-a"),
            try offer(station: "https://elsewhere.example"),
            try offer(head: String(repeating: "cd", count: 32)),
            try offer(signer: stranger),
            try offer(created: list.now.wallMs - 300_000),
            try offer(lifetime: 300_001),
            try offer(manager: phone),
        ] { try station.add(bad) }
        try await expect(.refresh, .none)
        let good = try offer()
        try station.add(good)
        try await expect(.refresh, .open(id: good.id, manager: "manager-a", name: "Truck", expires: good.expires))
    }

    func testTheOfferingManagerDraftsOnlyForAnEnrolledNonManager() throws {
        let log = list.log
        XCTAssertEqual(RemoteManagerOffer.candidates(in: log, manager: "manager-a"), [phone])
        XCTAssertEqual(RemoteManagerOffer.candidates(in: log, manager: phone), [], "only a manager offers")
        let body = try RemoteManagerOffer.draft(station: origin, log: log, manager: "manager-a", target: phone, name: "Truck",
            now: list.now.wallMs)
        XCTAssertEqual(body.expires - body.created, 300_000)
        XCTAssertThrowsError(try RemoteManagerOffer.draft(station: origin, log: log, manager: "manager-a", target: "manager-a",
            name: "Truck", now: list.now.wallMs))
        XCTAssertThrowsError(try RemoteManagerOffer.draft(station: origin, log: log, manager: "manager-a", target: phone,
            name: "Tru\u{200B}ck", now: list.now.wallMs))
        let signed = try RemoteManagerOffer.signed(body, signature: list.manager.signRaw(RemoteManagerOffer.signingInput(body)), log: log)
        XCTAssertNoThrow(try signed.verify(station: origin, log: log, now: list.now.wallMs))
        XCTAssertThrowsError(try RemoteManagerOffer.signed(body, signature: HandoffManagerKeys().signRaw(
            RemoteManagerOffer.signingInput(body)), log: log))
        // Once the device manages, nothing is left to offer, and an open offer no longer verifies.
        try list.append(["action": "set_roles", "device_id": phone, "roles": ["control", "manage", "view"]])
        XCTAssertEqual(RemoteManagerOffer.candidates(in: list.log, manager: "manager-a"), [])
        XCTAssertThrowsError(try signed.verify(station: origin, log: list.log, now: list.now.wallMs))
    }
}
