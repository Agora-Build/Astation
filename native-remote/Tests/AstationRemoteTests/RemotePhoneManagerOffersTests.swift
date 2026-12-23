import AtemClient
import CryptoKit
import Foundation
import XCTest
@testable import AstationRemote

private final class OfferJournalBackend: RecoveryCheckpointBackend {
    var data: Data?
    func read() throws -> Data? { data }
    func write(_ data: Data, creating: Bool) throws { self.data = data }
}

/// Station's manager-offer routes for one list, as manager_offers.rs keeps them: the first valid answer wins, an
/// expired or stale undecided offer is refused, and a reply can be lost after Station acted.
private final class MadeOfferStation: @unchecked Sendable {
    let lock = NSLock()
    var offers: [String: (offer: String, decision: String?)] = [:]
    var puts = 0
    var posts: [[String: Any]] = []
    var expired = false
    var changed = false
    var loseNextPut = false
    var dropNextPut = false
    var requestOpen = false

    func record(_ id: String) -> Data? {
        offers[id].map { Data("{\"offer\":\($0.offer),\"decision\":\($0.decision ?? "null")}".utf8) }
    }

    func decide(_ id: String, _ decision: RemoteManagerOffer.Decision) throws {
        let json = try RemoteEnrollmentCoding.json(decision)
        lock.withLock { offers[id]?.decision = json }
    }

    func handle(_ request: URLRequest, genesis: String) throws -> (Int, Data) {
        func refuse(_ status: Int, _ code: String) -> (Int, Data) { (status, Data("{\"error\":{\"code\":\"\(code)\"}}".utf8)) }
        return try lock.withLock {
            let parts = try XCTUnwrap(request.url).pathComponents
            XCTAssertEqual(Array(parts[1...6]), ["api", "remote", "v1", "logs", genesis, "manager-offers"])
            let id = parts[7]
            switch request.httpMethod {
            case "PUT":
                puts += 1
                if requestOpen { return refuse(409, "manager_request_open") }
                if dropNextPut { dropNextPut = false; return (503, Data()) }
                let body = try RemoteRecoveryHTTPTests.requestBody(request)
                let text = String(decoding: try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]), as: UTF8.self)
                if offers[id] == nil { offers[id] = (text, nil) }
                if loseNextPut { loseNextPut = false; return (503, Data()) }
            case "POST":
                guard let stored = offers[id] else { return refuse(404, "manager_offer_not_found") }
                let body = try RemoteRecoveryHTTPTests.requestBody(request)
                posts.append(body)
                let text = String(decoding: try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]), as: UTF8.self)
                if let winner = stored.decision {
                    if try canonicalJson(json: winner) != canonicalJson(json: text) { return refuse(409, "manager_offer_changed") }
                } else if expired { return refuse(410, "manager_offer_expired") }
                else if changed { return refuse(409, "manager_offer_changed") }
                else { offers[id]?.decision = text }
            default:
                guard let stored = offers[id] else { return refuse(404, "manager_offer_not_found") }
                if stored.decision == nil, expired { return refuse(410, "manager_offer_expired") }
                if stored.decision == nil, changed { return refuse(409, "manager_offer_changed") }
            }
            return (200, try XCTUnwrap(record(id)))
        }
    }
}

/// A manager phone (this device's software identity) and manager-a on one list, with a tablet to offer manager access to.
@MainActor
final class RemotePhoneManagerOffersTests: XCTestCase {
    private let device = DeviceIdentityFixture()
    private var identity: RemoteAppleDeviceIdentity!
    private var list: HandoffFixture!
    private let tabletAuth = P256.Signing.PrivateKey()
    private let tabletEnc = Curve25519.KeyAgreement.PrivateKey()
    private let station = MadeOfferStation()
    private var http: RemoteRecoveryHTTP!
    private var origin = ""
    private var backend = OfferJournalBackend()
    private var clock: HostClock!
    private var appended: [String] = []
    private var confirmations = 0
    private var allow = true

    override func setUp() async throws {
        identity = try device.load(account: "account-a")
        list = try HandoffFixture(member: identity.publicIdentity)
        clock = list.now
        try list.append(["action": "add", "member": ["device_id": "tablet", "kind": "native", "roles": ["view"],
            "auth_key": ["alg": "p256", "pub": RemoteRecoveryKit.base64URL(tabletAuth.publicKey.x963Representation)],
            "enc_key": ["alg": "x25519", "pub": RemoteRecoveryKit.base64URL(tabletEnc.publicKey.rawRepresentation)]]])
        let host = "made-offers-" + UUID().uuidString.lowercased() + ".example"
        origin = "https://" + host
        let genesis = list.log.genesisHash()
        RecoveryHTTPStub.install(host: host) { [station] in try station.handle($0, genesis: genesis) }
        addTeardownBlock { RecoveryHTTPStub.remove(host: host) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecoveryHTTPStub.self]
        http = try RemoteRecoveryHTTP(relayURL: origin, configuration: config, accessToken: { "manager-token" })
    }

    private var phone: String { identity.publicIdentity.deviceID }

    /// A fresh instance over the same saved journal, as after an app restart.
    private func offers() throws -> RemotePhoneManagerOffers {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let store = try RemoteRecoveryStore(name: "made-offers", directory: directory, backend: backend)
        return RemotePhoneManagerOffers(identity: identity, transport: http, now: { [unowned self] in clock },
            read: store.read, write: store.write, append: { [unowned self] _, request in
                appended.append(request.entryJson)
                XCTAssertEqual(list.log.head(), request.expected)
                XCTAssertEqual(try list.log.extend(entries: [request.entryJson], now: clock).appended, 1)
                return .stored
            })
    }

    private func make(_ offers: RemotePhoneManagerOffers, to target: String = "tablet") async throws -> RemotePhoneManagerOfferStatus {
        try await offers.offer(to: target, name: "Brent's iPhone", membership: { self.list.log.snapshot() }, canSign: { _ in },
            check: {}, confirm: {
                self.confirmations += 1
                return self.allow
            })
    }

    private func settle(_ offers: RemotePhoneManagerOffers, withdraw: Bool = false) async throws -> RemotePhoneManagerOfferStatus {
        try await offers.settle(withdraw: withdraw, membership: { self.list.log.snapshot() }, check: {})
    }

    private func expect(_ offers: RemotePhoneManagerOffers, withdraw: Bool = false, _ status: RemotePhoneManagerOfferStatus,
        _ message: String = "", line: UInt = #line) async throws {
        let result = try await settle(offers, withdraw: withdraw)
        XCTAssertEqual(result, status, message, line: line)
    }

    /// The tablet's own signed answer to the saved offer.
    private func answer(_ offers: RemotePhoneManagerOffers, _ outcome: RemoteManagerOffer.Outcome) throws {
        let offer = try XCTUnwrap(offers.saved()).offer
        let body = try offer.answer(outcome)
        let sig = try RemoteP256Signature.normalize(tabletAuth.signature(for: RemoteManagerOffer.decisionInput(body)).rawRepresentation)
        try station.decide(offer.id, .init(body: body, sig: RemoteEnrollmentCoding.text(sig)))
    }

    private var tabletRoles: [String] { list.log.member(deviceId: "tablet")?.roles.sorted() ?? [] }

    func testOneConfirmationSignsTheOfferAndRoleWhichIsSentOnlyAfterTheDeviceAccepts() async throws {
        let offers = try offers()
        let made = try await make(offers)
        let saved = try XCTUnwrap(offers.saved())
        XCTAssertEqual(made, .waiting(device: "tablet", expires: saved.offer.expires))
        XCTAssertEqual(confirmations, 1)
        XCTAssertEqual(station.puts, 1)
        XCTAssertEqual(saved.offer.body.manager, phone)
        XCTAssertEqual(saved.offer.body.name, "Brent's iPhone")
        XCTAssertNoThrow(try saved.offer.verify(station: origin, log: list.log, now: clock.wallMs))
        XCTAssertTrue(appended.isEmpty, "the role waits for the device's consent")
        XCTAssertTrue(try offers.blocks(list.log), "no other list change while the offer is open")
        try await expect(offers, made)
        XCTAssertTrue(appended.isEmpty)

        try answer(offers, .accepted)
        try await expect(offers, .added("tablet"))
        XCTAssertEqual(confirmations, 1, "the device's acceptance needs nothing more here")
        XCTAssertEqual(appended.count, 1)
        let entry = try signedObjectInfo(json: XCTUnwrap(appended.first))
        let action = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(entry.bodyJcs.utf8)) as? [String: Any])
        XCTAssertEqual(action["signer"] as? String, phone)
        XCTAssertEqual(action["prev_hash"] as? String, saved.offer.body.head)
        XCTAssertEqual(tabletRoles, ["control", "manage", "view"])
        // Review fix (#384, Codex): kept until the new manager's handoff is answered, so a restart still sends its keys.
        XCTAssertEqual(try offers.saved()?.accepted, true)
        XCTAssertFalse(try offers.blocks(list.log))
        try await expect(offers, .added("tablet"))
        XCTAssertEqual(appended.count, 1, "nothing is sent again")
        try offers.finish("laptop")
        XCTAssertNotNil(try offers.saved(), "another device's handoff doesn't finish it")
        try offers.finish("tablet")
        XCTAssertNil(try offers.saved())
        try await expect(offers, .none)
    }

    func testARefusedConfirmationSignsAndSendsNothing() async throws {
        let offers = try offers()
        allow = false
        do { _ = try await make(offers); XCTFail("not confirmed") }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .confirmationRequired) }
        XCTAssertNil(try offers.saved())
        XCTAssertEqual(station.puts, 0)
    }

    func testOnlyAnEnrolledDeviceThatDoesNotManageCanBeOffered() async throws {
        let offers = try offers()
        for target in ["manager-a", phone, "nobody"] {
            do { _ = try await make(offers, to: target); XCTFail("\(target) can't be offered") }
            catch { XCTAssertEqual(error as? RemoteRecoveryError, .requiresReview) }
        }
        XCTAssertEqual(confirmations, 0)
        XCTAssertEqual(station.puts, 0)
    }

    func testADeclinedOrWithdrawnOfferIsDiscardedUnsent() async throws {
        let offers = try offers()
        _ = try await make(offers)
        try answer(offers, .declined)
        try await expect(offers, .declined("tablet"))
        XCTAssertNil(try offers.saved())

        _ = try await make(offers)
        let offer = try XCTUnwrap(offers.saved()).offer
        let body = try offer.withdrawal(by: "manager-a")
        try station.decide(offer.id, .init(body: body,
            sig: RemoteEnrollmentCoding.text(try list.manager.signRaw(RemoteManagerOffer.decisionInput(body)))))
        try await expect(offers, .withdrawn("tablet"), "another manager withdrew it")
        XCTAssertTrue(appended.isEmpty)
        XCTAssertEqual(tabletRoles, ["view"])
    }

    func testWithdrawingSignsACancelAndAnAcceptanceThatWonFirstStillFinishes() async throws {
        let offers = try offers()
        _ = try await make(offers)
        try await expect(offers, withdraw: true, .withdrawn("tablet"))
        let cancel = try XCTUnwrap(station.posts.last?["body"] as? [String: Any])
        XCTAssertEqual(cancel["signer"] as? String, phone)
        XCTAssertEqual((cancel["answer"] as? [String: Any])?["action"] as? String, "cancel")
        XCTAssertNil(try offers.saved())

        _ = try await make(offers)
        try answer(offers, .accepted)
        // The withdrawal reads the acceptance first and finishes the promotion.
        try await expect(offers, withdraw: true, .added("tablet"))
        XCTAssertEqual(tabletRoles, ["control", "manage", "view"])
    }

    func testStationsDeadlineAndAMovedListEndTheOffer() async throws {
        let offers = try offers()
        _ = try await make(offers)
        station.expired = true
        try await expect(offers, .expired("tablet"))
        XCTAssertNil(try offers.saved())
        station.expired = false

        _ = try await make(offers)
        station.changed = true
        try await expect(offers, .changed("tablet"))
        XCTAssertNil(try offers.saved())
        XCTAssertTrue(appended.isEmpty)
    }

    func testAnAcceptanceWhoseSlotWasTakenIsDiscardedUnsent() async throws {
        let offers = try offers()
        _ = try await make(offers)
        try answer(offers, .accepted)
        // Another manager changed the list after the device accepted.
        try list.append(["action": "set_roles", "device_id": "tablet", "roles": ["control", "view"]])
        try await expect(offers, .changed("tablet"))
        XCTAssertTrue(appended.isEmpty)
        XCTAssertEqual(tabletRoles, ["control", "view"])
        XCTAssertNil(try offers.saved())
    }

    func testALostOfferIsSentAgainAndAnAcceptedOneFinishesAfterARestartWithoutAsking() async throws {
        var offers = try offers()
        station.dropNextPut = true
        do { _ = try await make(offers); XCTFail("the reply was lost") }
        catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .unavailable) }
        XCTAssertTrue(try offers.blocks(list.log), "kept while it can still be answered")
        let saved = try XCTUnwrap(offers.saved())
        try await expect(offers, .waiting(device: "tablet", expires: saved.offer.expires))
        XCTAssertEqual(station.puts, 2, "Station never stored it, so it is sent again unchanged")

        try answer(offers, .accepted)
        offers = try self.offers()
        try await expect(offers, .added("tablet"))
        XCTAssertEqual(confirmations, 1)
        XCTAssertEqual(tabletRoles, ["control", "manage", "view"])
    }

    func testAnOfferBesideTheDevicesOwnRequestIsDiscarded() async throws {
        let offers = try offers()
        station.requestOpen = true
        do { _ = try await make(offers); XCTFail("a request is open") }
        catch { XCTAssertEqual(error as? RemoteManagerOfferError, .requestOpen) }
        XCTAssertNil(try offers.saved())
    }

    func testAnOpenOfferMustEndBeforeAnother() async throws {
        let offers = try offers()
        _ = try await make(offers)
        do { _ = try await make(offers); XCTFail("one offer at a time") }
        catch { XCTAssertEqual(error as? RemoteManagerOfferError, .offerWaiting) }
        XCTAssertEqual(confirmations, 1)
    }
}
