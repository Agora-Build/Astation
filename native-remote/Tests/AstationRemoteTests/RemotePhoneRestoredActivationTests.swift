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

/// The Station this restored phone reads: its list, backup and handoff. Activation reads no account states.
private final class RestoredStation: @unchecked Sendable {
    var page = Data()
    var envelope = ""
    var handoff: String?
    var handoffStatus: Int?
    var backupFailing = false

    func answer(_ request: URLRequest) throws -> (Int, Data) {
        let parts = request.url!.pathComponents
        let last = parts.last!, kind = parts.dropLast().last!
        switch (request.httpMethod ?? "GET", kind, last) {
        case (_, _, "entries"): return (200, page)
        case ("GET", "backups", _): return backupFailing ? (500, Data()) : (200, Data(envelope.utf8))
        case ("GET", "manager-handoffs", _):
            if let handoffStatus { return (handoffStatus, Data()) }
            guard let handoff else { return (404, Data(#"{"error":{"code":"manager_handoff_not_found"}}"#.utf8)) }
            return (200, Data(handoff.utf8))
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
    /// The Kit opens the current keys, which alone make the restored phone ready; a handoff that verifies is still
    /// taken, after its signer is confirmed.
    @MainActor
    func testARestoredPhoneIsReadyFromItsKitAndTakesAVerifiedHandoff() async throws {
        let f = try RestoredPhoneFixture()
        defer { f.close() }
        f.station.handoff = try f.list.seal(keys: [f.key], target: f.phoneID).json()
        let phone = f.phone()
        XCTAssertTrue(try phone.isRestoredManager())
        var confirmed: [String] = []
        let activation = try await phone.activateManager(current: { true }) { confirmed.append($0); return true }
        XCTAssertEqual(activation, .ready)
        XCTAssertEqual(confirmed, ["manager-a"])
        XCTAssertEqual(try phone.managerActivation(in: f.list.log), .ready)
        XCTAssertTrue(try phone.canPairHost())
    }

    @MainActor
    func testARestoredPhoneIsReadyFromItsKitWhenTheHandoffCannotBeRead() async throws {
        let f = try RestoredPhoneFixture()
        defer { f.close() }
        f.station.handoffStatus = 500
        var confirmed: [String] = []
        let activation = try await f.phone().activateManager(current: { true }) { confirmed.append($0); return true }
        XCTAssertEqual(activation, .ready)
        XCTAssertTrue(confirmed.isEmpty, "no handoff was opened")
    }

    /// A handoff that parses but carries another handoff's signature: it reads, then fails verification.
    @MainActor
    private func unverified(_ f: RestoredPhoneFixture) throws -> String {
        let wire = { try JSONSerialization.jsonObject(with: Data(f.list.seal(keys: [f.key],
            target: f.phoneID).json().utf8)) as? [String: Any] }
        var handoff = try XCTUnwrap(wire())
        handoff["sig"] = try XCTUnwrap(wire())["sig"]
        let text = String(decoding: try JSONSerialization.data(withJSONObject: handoff), as: UTF8.self)
        XCTAssertNoThrow(try RemoteManagerHandoff(json: text))
        return text
    }

    /// The handoff doesn't verify, but the Kit's keys make the restored phone ready, so that failure is dropped and no
    /// signer is asked about.
    @MainActor
    func testARestoredPhoneIsReadyFromItsKitWhenTheHandoffDoesNotVerify() async throws {
        let f = try RestoredPhoneFixture()
        defer { f.close() }
        f.station.handoff = try unverified(f)
        var confirmed: [String] = []
        let activation = try await f.phone().activateManager(current: { true }) { confirmed.append($0); return true }
        XCTAssertEqual(activation, .ready)
        XCTAssertTrue(confirmed.isEmpty, "an unverified handoff's signer is never shown")
    }

    /// With nothing ready, the handoff's verification failure is the one shown, ahead of the Kit's.
    @MainActor
    func testWithNothingReadyAHandoffThatDoesNotVerifyIsShown() async throws {
        let f = try RestoredPhoneFixture()
        defer { f.close() }
        f.station.backupFailing = true
        f.station.handoff = try unverified(f)
        do {
            _ = try await f.phone().activateManager(current: { true }) { _ in true }
            XCTFail("Nothing made the phone ready")
        } catch {
            XCTAssertEqual(error as? RemoteDeviceEnrollmentError, .invalidProof)
        }
    }

    /// When nothing is ready, the handoff's read failure is the one shown, ahead of the Kit's.
    @MainActor
    func testWithNothingReadyTheHandoffsReadFailureIsShownFirst() async throws {
        let f = try RestoredPhoneFixture()
        defer { f.close() }
        f.station.backupFailing = true
        // Unlike the backup's unavailable Station, the handoff's read is refused.
        f.station.handoffStatus = 401
        do {
            _ = try await f.phone().activateManager(current: { true }) { _ in true }
            XCTFail("Nothing made the phone ready")
        } catch {
            guard case .authenticationRequired? = error as? RemoteRecoveryTransportError else { return XCTFail("\(error)") }
        }
    }

    /// With no handoff and no readable backup, nothing makes the phone ready, so it says the Station couldn't be read
    /// rather than waiting for a handoff.
    @MainActor
    func testARestoredPhoneWithNothingReadySaysTheBackupCouldNotBeRead() async throws {
        let f = try RestoredPhoneFixture()
        defer { f.close() }
        f.station.backupFailing = true
        do {
            _ = try await f.phone().activateManager(current: { true }) { _ in true }
            XCTFail("Nothing made the phone ready")
        } catch {
            guard case .unavailable? = error as? RemoteRecoveryTransportError else { return XCTFail("\(error)") }
        }
    }
}
