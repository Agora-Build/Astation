import AtemClient
import CryptoKit
import Foundation
import XCTest
@testable import AstationRemote

/// The enrollment's and restore's private checkpoints, in their synthesized Codable shapes: an active replacement
/// whose restore published the account key.
private enum PhoneCheckpoint: Encodable {
    case replacement(Replacement)
    struct Replacement: Encodable {
        let kitText: String
        let member: String
        let operation: Data?
        let membership: String?
        let active: Bool
    }
}

private struct RestoreCheckpoint: Encodable {
    struct StoredKey: Encodable { let kid: String; let bytes: Data }
    var version = 1
    let accountID: String
    let genesisHash: String
    let kitTag: Data
    let keys: [StoredKey]
    let entries: [String]
    let prepared: String?
    let published: Bool
    let stopped: String?
    let membership: String?
}

private struct MemoryBackend: RecoveryCheckpointBackend {
    let path: URL
    func read() throws -> Data? { try? Data(contentsOf: path) }
    func write(_ data: Data, creating: Bool) throws { try data.write(to: path, options: .atomic) }
}

/// The Station this restored phone reads: its list, backup, handoff and the managers' account-state copies.
private final class RestoredStation: @unchecked Sendable {
    var page = Data()
    var envelope = ""
    var handoff: String?
    var handoffStatus: Int?
    var failing: Set<String> = []
    var reads: [String] = []
    var stored: [String: Data] = [:]

    func answer(_ request: URLRequest) throws -> (Int, Data) {
        let parts = request.url!.pathComponents
        let last = parts.last!, kind = parts.dropLast().last!
        switch (request.httpMethod ?? "GET", kind, last) {
        case (_, _, "entries"): return (200, page)
        case ("GET", "backups", _): return (200, Data(envelope.utf8))
        case ("GET", "manager-handoffs", _):
            if let handoffStatus { return (handoffStatus, Data()) }
            guard let handoff else { return (404, Data(#"{"error":{"code":"manager_handoff_not_found"}}"#.utf8)) }
            return (200, Data(handoff.utf8))
        case ("GET", "account-states", let signer):
            reads.append(signer)
            if failing.contains(signer) { return (500, Data()) }
            guard let state = stored[signer] else { return (404, Data(#"{"error":{"code":"account_state_not_found"}}"#.utf8)) }
            return (200, state)
        case ("PUT", "account-states", let signer):
            let body = try JSONSerialization.data(withJSONObject: RemoteRecoveryHTTPTests.requestBody(request))
            stored[signer] = body
            return (200, body)
        default:
            XCTFail("Unexpected \(request.httpMethod ?? "") \(request.url!.path)")
            return (500, Data())
        }
    }
}

@MainActor
private final class RestoredPhoneFixture {
    let device = DeviceIdentityFixture()
    let identity: RemoteAppleDeviceIdentity
    let list: HandoffFixture
    let station = RestoredStation()
    let origin = "https://station-dev.agora.build"
    let stores: URL
    let host: String
    let http: RemoteRecoveryHTTP
    var checkpoint: Data?
    var key: AccountKey { list.accountKey }
    var phoneID: String { identity.publicIdentity.deviceID }

    init() throws {
        identity = try device.load(account: "account-a")
        list = try HandoffFixture(member: identity.publicIdentity)
        station.envelope = try list.backUp(list.accountKey)
        let log = list.log, key = list.accountKey
        station.page = try JSONSerialization.data(withJSONObject: ["head": ["seq": log.head().seq, "hash": log.head().hash],
            "more": false, "entries": []])
        stores = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: stores, withIntermediateDirectories: true)
        let directory = stores
        RemoteRecoveryStore.testStorage = (directory, { name in
            MemoryBackend(path: directory.appendingPathComponent(
                SHA256.hash(data: Data(name.utf8)).map { String(format: "%02x", $0) }.joined() + ".bin"))
        })
        let restore = RestoreCheckpoint(accountID: list.kit.accountID, genesisHash: list.kit.genesisHash,
            kitTag: list.kit.handle.kitTag(), keys: [.init(kid: key.kid, bytes: key.k)], entries: [], prepared: nil,
            published: true, stopped: nil, membership: nil)
        checkpoint = try PropertyListEncoder().encode(PhoneCheckpoint.replacement(.init(kitText: list.kit.text(),
            member: identity.publicIdentity.deviceID, operation: PropertyListEncoder().encode(restore), membership: log.storedJson(), active: true)))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecoveryHTTPStub.self]
        http = try RemoteRecoveryHTTP(relayURL: origin, configuration: config, accessToken: { "test-account-token" })
        host = try XCTUnwrap(URL(string: origin)?.host)
        let station = station
        RecoveryHTTPStub.install(host: host) { try station.answer($0) }
    }

    func close() {
        RecoveryHTTPStub.remove(host: host)
        RemoteRecoveryStore.testStorage = nil
        try? FileManager.default.removeItem(at: stores)
    }

    func phone() -> RemotePhoneEnrollment {
        RemotePhoneEnrollment(issuer: "https://auth.dev.agora.build", owner: "account-a", station: origin, transport: http,
            identity: identity, read: { [unowned self] in checkpoint }, write: { [unowned self] in checkpoint = $0 },
            now: { [unowned self] in list.now })
    }
}

final class RemotePhoneRestoredActivationTests: XCTestCase {
    /// The Station couldn't serve the other manager's copy, but its handoff makes the restored phone ready: it signs
    /// the handed On as its own and stores that copy.
    @MainActor
    func testARestoredPhoneFinishesFromItsHandoffWhenTheStationCopiesCannotBeRead() async throws {
        let f = try RestoredPhoneFixture()
        defer { f.close() }
        f.station.failing = ["manager-a"]
        f.station.handoff = try f.list.seal(keys: [f.key], state: f.list.state(mode: "on", kid: f.key.kid),
            target: f.phoneID).json()
        let phone = f.phone()
        XCTAssertTrue(try phone.isRestoredManager())
        var confirmed: [String] = []
        let activation = try await phone.activateManager(current: { true }) { confirmed.append($0); return true }
        XCTAssertEqual(activation, .ready)
        XCTAssertEqual(confirmed, ["manager-a"])
        XCTAssertEqual(f.station.reads, ["manager-a", f.phoneID], "the copy failed, then its own was checked before storing")
        let own = try RemoteManagerHandoff.State.parse(String(decoding: XCTUnwrap(f.station.stored[f.phoneID]), as: UTF8.self))
        XCTAssertEqual(own.statement, try RemotePairingStatements.accountState(account: f.list.log.accountId(), mode: "on",
            kid: f.key.kid, epoch: 1))
        XCTAssertTrue(AtemE2ECrypto.verifyP256Signature(own.signature, message: own.statement,
            publicKey: f.identity.publicIdentity.authKey.raw))
    }

    /// The handoff couldn't be read, but the Kit's keys and another manager's On copy make the restored phone ready:
    /// it signs On as its own at once, so it stays ready once that manager is removed.
    @MainActor
    func testARestoredPhoneAdoptsItsKitsModeWhenTheHandoffCannotBeRead() async throws {
        let f = try RestoredPhoneFixture()
        defer { f.close() }
        f.station.stored["manager-a"] = Data(try RemoteEnrollmentCoding.json(
            RemoteManagerHandoff.State(f.list.state(mode: "on", kid: f.key.kid))).utf8)
        f.station.handoffStatus = 500
        var confirmed: [String] = []
        let activation = try await f.phone().activateManager(current: { true }) { confirmed.append($0); return true }
        XCTAssertEqual(activation, .ready)
        XCTAssertTrue(confirmed.isEmpty, "no handoff was opened")
        let own = try RemoteManagerHandoff.State.parse(String(decoding: XCTUnwrap(f.station.stored[f.phoneID]), as: UTF8.self))
        XCTAssertEqual(own.statement, try RemotePairingStatements.accountState(account: f.list.log.accountId(), mode: "on",
            kid: f.key.kid, epoch: 1))
        XCTAssertTrue(AtemE2ECrypto.verifyP256Signature(own.signature, message: own.statement,
            publicKey: f.identity.publicIdentity.authKey.raw))
    }

    /// A handoff that parses but carries another handoff's signature: it reads, then fails verification.
    @MainActor
    private func unverified(_ f: RestoredPhoneFixture) throws -> String {
        let state = try f.list.state(mode: "on", kid: f.key.kid)
        let wire = { try JSONSerialization.jsonObject(with: Data(f.list.seal(keys: [f.key], state: state,
            target: f.phoneID).json().utf8)) as? [String: Any] }
        var handoff = try XCTUnwrap(wire())
        handoff["sig"] = try XCTUnwrap(wire())["sig"]
        let text = String(decoding: try JSONSerialization.data(withJSONObject: handoff), as: UTF8.self)
        XCTAssertNoThrow(try RemoteManagerHandoff(json: text))
        return text
    }

    /// The handoff doesn't verify, but the Kit's keys and another manager's On copy make the restored phone ready, so
    /// that failure is dropped and no signer is asked about.
    @MainActor
    func testARestoredPhoneIsReadyFromItsKitWhenTheHandoffDoesNotVerify() async throws {
        let f = try RestoredPhoneFixture()
        defer { f.close() }
        f.station.stored["manager-a"] = Data(try RemoteEnrollmentCoding.json(
            RemoteManagerHandoff.State(f.list.state(mode: "on", kid: f.key.kid))).utf8)
        f.station.handoff = try unverified(f)
        var confirmed: [String] = []
        let activation = try await f.phone().activateManager(current: { true }) { confirmed.append($0); return true }
        XCTAssertEqual(activation, .ready)
        XCTAssertTrue(confirmed.isEmpty, "an unverified handoff's signer is never shown")
        let own = try RemoteManagerHandoff.State.parse(String(decoding: XCTUnwrap(f.station.stored[f.phoneID]), as: UTF8.self))
        XCTAssertEqual(own.statement, try RemotePairingStatements.accountState(account: f.list.log.accountId(), mode: "on",
            kid: f.key.kid, epoch: 1))
    }

    /// With nothing ready, the handoff's verification failure is the one shown, ahead of the copies'.
    @MainActor
    func testWithNothingReadyAHandoffThatDoesNotVerifyIsShown() async throws {
        let f = try RestoredPhoneFixture()
        defer { f.close() }
        f.station.failing = ["manager-a"]
        f.station.handoff = try unverified(f)
        do {
            _ = try await f.phone().activateManager(current: { true }) { _ in true }
            XCTFail("Nothing made the phone ready")
        } catch {
            XCTAssertEqual(error as? RemoteDeviceEnrollmentError, .invalidProof)
        }
        XCTAssertTrue(f.station.stored.isEmpty)
    }

    /// When nothing is ready, the handoff's read failure is the one shown, ahead of the copies'.
    @MainActor
    func testWithNothingReadyTheHandoffsReadFailureIsShownFirst() async throws {
        let f = try RestoredPhoneFixture()
        defer { f.close() }
        f.station.failing = ["manager-a"]
        // Unlike the copy's unavailable Station, the handoff's read is refused.
        f.station.handoffStatus = 401
        do {
            _ = try await f.phone().activateManager(current: { true }) { _ in true }
            XCTFail("Nothing made the phone ready")
        } catch {
            guard case .authenticationRequired? = error as? RemoteRecoveryTransportError else { return XCTFail("\(error)") }
        }
        XCTAssertTrue(f.station.stored.isEmpty)
    }

    /// With no handoff and no readable copy, nothing makes the phone ready, so it says the Station couldn't be read
    /// rather than waiting for a handoff.
    @MainActor
    func testARestoredPhoneWithNothingReadySaysTheStationCopiesCouldNotBeRead() async throws {
        let f = try RestoredPhoneFixture()
        defer { f.close() }
        f.station.failing = ["manager-a"]
        do {
            _ = try await f.phone().activateManager(current: { true }) { _ in true }
            XCTFail("Nothing made the phone ready")
        } catch {
            guard case .unavailable? = error as? RemoteRecoveryTransportError else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(f.station.reads, ["manager-a"])
        XCTAssertTrue(f.station.stored.isEmpty)
    }
}
