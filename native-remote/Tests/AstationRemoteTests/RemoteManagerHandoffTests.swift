import AtemClient
import CryptoKit
import Foundation
import XCTest
@testable import AstationRemote

final class HandoffManagerKeys: AppKeyProvider, @unchecked Sendable {
    let key = P256.Signing.PrivateKey()
    var raw: Data { key.publicKey.x963Representation }
    func publicKey(keyId: String) throws -> PublicKeyData { PublicKeyData(alg: .p256, raw: raw) }
    func sign(request: SignRequest) throws -> Data { try signRaw(request.input) }
    func signRaw(_ input: Data) throws -> Data { try RemoteP256Signature.normalize(key.signature(for: input).rawRepresentation) }
    func x25519(keyId: String, peer: Data) throws -> Data { throw RemoteRecoveryError.busy }
    func hpkeOpen(keyId: String, enc: Data, ct: Data, info: Data, aad: Data) throws -> Data { throw RemoteRecoveryError.busy }
}

@MainActor
final class HandoffFixture {
    let manager = HandoffManagerKeys()
    let managerEnc = Curve25519.KeyAgreement.PrivateKey()
    let now = HostClock(wallMs: 1_793_100_000_000, monoMs: 10, bootId: "handoff-test")
    let phoneAuth = P256.Signing.PrivateKey()
    let phoneEnc = Curve25519.KeyAgreement.PrivateKey()
    let accountKey = AccountKey(kid: "0123abcd", k: Data(repeating: 0x55, count: 32))
    let kit: RemoteRecoveryKit
    let log: MembershipLog
    var identity: RemoteDevicePublicIdentity {
        RemoteDevicePublicIdentity(deviceID: "phone-ios", authKey: PublicKeyData(alg: .p256, raw: phoneAuth.publicKey.x963Representation),
            encryptionKey: PublicKeyData(alg: .x25519, raw: phoneEnc.publicKey.rawRepresentation))
    }

    init(phoneRoles: [String] = ["control", "manage", "view"], member: RemoteDevicePublicIdentity? = nil) throws {
        let bootstrap = try RemoteRecoveryBootstrap(accountID: "account-a", managerID: "manager-a", keyID: "key-a",
            authKey: manager.publicKey(keyId: "key-a"),
            encryptionKey: PublicKeyData(alg: .x25519, raw: managerEnc.publicKey.rawRepresentation),
            recoverySecret: Data(repeating: 7, count: 32), relayURL: "https://station.agora.build", signedAt: now.wallMs,
            persist: { _ in })
        _ = try bootstrap.sign(provider: manager, now: now)
        try bootstrap.relayStored(now: now)
        kit = try bootstrap.kit(now: now)
        log = try bootstrap.committedLog(now: now)
        let phone = member ?? identity
        try append(["action": "add", "member": ["device_id": phone.deviceID, "kind": "native", "roles": phoneRoles,
            "auth_key": ["alg": "p256", "pub": RemoteRecoveryKit.base64URL(phone.authKey.raw)],
            "enc_key": ["alg": "x25519", "pub": RemoteRecoveryKit.base64URL(phone.encryptionKey.raw)]]])
    }

    func append(_ action: [String: Any]) throws {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: action, options: [.sortedKeys]), as: UTF8.self)
        let publisher = EntryPublisher()
        try publisher.prepare(log: log, bodyJson: log.draftEntry(signer: "manager-a", signedAt: now.wallMs, actionJson: json))
        _ = try publisher.sign(provider: manager, keyId: "key-a", cosignKit: nil)
        _ = try publisher.replyStored(log: log, now: now)
    }

    func backUp(_ key: AccountKey, version: UInt64 = 1) throws {
        let envelope = try sealKBackup(accountId: kit.accountID, genesisHash: kit.genesisHash, blobVersion: version,
            recoveryKey: kit.handle.recoveryKey(), keys: [key])
        let backup = try parseKBackup(envelopeJson: envelope)
        try append(["action": "k_backup", "k_backup": ["blob_version": backup.blobVersion, "kids": [key.kid],
            "recovery_key": ["alg": "ed25519", "pub": RemoteRecoveryKit.base64URL(kit.handle.recoveryKey().raw)],
            "backup_hash": backup.backupHash]])
    }

    func state(mode: String, kid: String, account: String = "account-a", signer: P256.Signing.PrivateKey? = nil) throws -> AtemSignedWire {
        let statement = try RemotePairingStatements.accountState(account: account, mode: mode, kid: kid, epoch: 4)
        let raw = try (signer ?? manager.key).signature(for: statement).rawRepresentation
        return AtemSignedWire(statement: statement, signature: try RemoteP256Signature.normalize(raw))
    }

    func seal(keys: [AccountKey], state: AtemSignedWire? = nil, target: String = "phone-ios",
        custody: [RemoteCustodyBridge] = []) throws -> RemoteManagerHandoff {
        try RemoteManagerHandoff.seal(log: log, signer: "manager-a", target: target, keys: keys, state: state,
            custody: custody, sign: manager.signRaw)
    }

    func open(_ handoff: RemoteManagerHandoff, identity: RemoteDevicePublicIdentity? = nil,
        key: Curve25519.KeyAgreement.PrivateKey? = nil) throws -> RemoteManagerAuthority {
        try handoff.open(log: log, identity: identity ?? self.identity) { enc, ciphertext, info, aad in
            var recipient = try HPKE.Recipient(privateKey: key ?? phoneEnc, ciphersuite: .Curve25519_SHA256_ChachaPoly,
                info: info, encapsulatedKey: enc)
            return try recipient.open(ciphertext, authenticating: aad)
        }
    }

    func changed(_ handoff: RemoteManagerHandoff, _ change: (inout [String: Any]) -> Void) throws -> RemoteManagerHandoff {
        var value = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(handoff.json().utf8)) as? [String: Any])
        change(&value)
        return try RemoteManagerHandoff(json: String(decoding: JSONSerialization.data(withJSONObject: value), as: UTF8.self))
    }
}

private final class MemoryCheckpoint: RecoveryCheckpointBackend {
    var data: Data?
    func read() throws -> Data? { data }
    func write(_ data: Data, creating: Bool) throws { self.data = data }
}

final class RemoteManagerHandoffTests: XCTestCase {
    @MainActor
    func testAccountWithoutBackupHandsOffNoKeysAndIsReadyOff() throws {
        let f = try HandoffFixture()
        let handoff = try f.seal(keys: [])
        XCTAssertEqual(try RemoteManagerHandoff(json: handoff.json()), handoff)
        XCTAssertEqual(handoff.signer, "manager-a")
        XCTAssertEqual(handoff.seq, f.log.head().seq)
        let authority = try f.open(handoff)
        XCTAssertEqual(authority.readiness(in: f.log, identity: f.identity), .ready(mode: .off, key: nil))
    }

    @MainActor
    func testSignedEnablingOrOnStateForTheNewestBackupKidIsReady() throws {
        let f = try HandoffFixture()
        try f.backUp(f.accountKey)
        for mode in [RemoteAccountEncryptionMode.enabling, .on] {
            let handoff = try f.seal(keys: [f.accountKey], state: f.state(mode: mode.rawValue, kid: f.accountKey.kid))
            XCTAssertEqual(try f.open(handoff).readiness(in: f.log, identity: f.identity), .ready(mode: mode, key: f.accountKey))
        }
    }

    @MainActor
    func testAnythingButACurrentManagersEnablingOrOnStateWaitsForEncryption() throws {
        let f = try HandoffFixture()
        try f.backUp(f.accountKey)
        let states: [AtemSignedWire?] = [
            nil,
            try f.state(mode: "off", kid: f.accountKey.kid),
            try f.state(mode: "on", kid: "89abcdef"),
            try f.state(mode: "on", kid: f.accountKey.kid, account: "account-b"),
            try f.state(mode: "on", kid: f.accountKey.kid, signer: P256.Signing.PrivateKey()),
            try f.state(mode: "on", kid: f.accountKey.kid, signer: f.phoneAuth)
        ]
        for state in states {
            let handoff = try f.seal(keys: [f.accountKey], state: state)
            XCTAssertEqual(try f.open(handoff).readiness(in: f.log, identity: f.identity), .waitingForEncryption)
        }
    }

    @MainActor
    func testRotatedBackupDemotedTargetOrAnotherIdentityIsStale() throws {
        let f = try HandoffFixture()
        try f.backUp(f.accountKey)
        let authority = try f.open(f.seal(keys: [f.accountKey], state: f.state(mode: "on", kid: f.accountKey.kid)))
        let other = RemoteDevicePublicIdentity(deviceID: "phone-ios", authKey: f.identity.authKey,
            encryptionKey: PublicKeyData(alg: .x25519, raw: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation))
        XCTAssertEqual(authority.readiness(in: f.log, identity: other), .stale)

        try f.backUp(AccountKey(kid: "89abcdef", k: Data(repeating: 0x66, count: 32)), version: 2)
        XCTAssertEqual(authority.readiness(in: f.log, identity: f.identity), .stale)
        // Keys without the newest kid are stale even when freshly sealed.
        XCTAssertEqual(try f.open(f.seal(keys: [f.accountKey])).readiness(in: f.log, identity: f.identity), .stale)

        let current = try f.open(f.seal(keys: [AccountKey(kid: "89abcdef", k: Data(repeating: 0x66, count: 32)), f.accountKey]))
        XCTAssertEqual(current.readiness(in: f.log, identity: f.identity), .waitingForEncryption)
        try f.append(["action": "set_roles", "device_id": "phone-ios", "roles": ["control", "view"]])
        XCTAssertEqual(current.readiness(in: f.log, identity: f.identity), .stale)
    }

    @MainActor
    func testOnlyACurrentManagerCanSealToAnotherCurrentManager() throws {
        let viewer = try HandoffFixture(phoneRoles: ["control", "view"])
        XCTAssertThrowsError(try viewer.seal(keys: []))
        let f = try HandoffFixture()
        XCTAssertThrowsError(try f.seal(keys: [], target: "manager-a"))
        XCTAssertThrowsError(try f.seal(keys: [], target: "missing"))
        XCTAssertThrowsError(try f.seal(keys: [f.accountKey, f.accountKey]))
        XCTAssertThrowsError(try f.seal(keys: [AccountKey(kid: "0123abcd", k: Data(repeating: 1, count: 16))]))
    }

    @MainActor
    func testTamperedOrMisaddressedHandoffsNeverOpen() throws {
        let f = try HandoffFixture()
        let handoff = try f.seal(keys: [])
        let flipped: (String) -> String = { text in
            var bytes = Array(text)
            bytes[bytes.count / 2] = bytes[bytes.count / 2] == "A" ? "B" : "A"
            return String(bytes)
        }
        for change in [
            { (value: inout [String: Any]) in value["sig"] = flipped(value["sig"] as! String) },
            { (value: inout [String: Any]) in value["ciphertext"] = flipped(value["ciphertext"] as! String) },
            { (value: inout [String: Any]) in
                var context = value["context"] as! [String: Any]
                context["seq"] = (context["seq"] as! Int) - 1
                value["context"] = context
            },
            { (value: inout [String: Any]) in
                var context = value["context"] as! [String: Any]
                context["account"] = "account-b"
                value["context"] = context
            }
        ] {
            guard let tampered = try? f.changed(handoff, change) else { continue }
            XCTAssertThrowsError(try f.open(tampered))
        }
        XCTAssertThrowsError(try f.changed(handoff) { $0["extra"] = true })
        XCTAssertThrowsError(try f.changed(handoff) { value in
            var context = value["context"] as! [String: Any]
            context["target"] = "manager-a"
            context["signer"] = "manager-a"
            value["context"] = context
        })
        let stranger = RemoteDevicePublicIdentity(deviceID: "manager-a", authKey: f.identity.authKey, encryptionKey: f.identity.encryptionKey)
        XCTAssertThrowsError(try f.open(handoff, identity: stranger))
        XCTAssertThrowsError(try f.open(handoff, key: Curve25519.KeyAgreement.PrivateKey()))
        XCTAssertNoThrow(try f.open(handoff))
    }

    @MainActor
    func testStationReadsAndPublishesOnlyTheTargetsHandoff() async throws {
        let f = try HandoffFixture()
        let handoff = try f.seal(keys: [])
        let station = "https://station-handoff.agora.build"
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecoveryHTTPStub.self]
        let http = try RemoteRecoveryHTTP(relayURL: station, configuration: config, accessToken: { "test-account-token" })
        let host = try XCTUnwrap(URL(string: station)?.host)
        defer { RecoveryHTTPStub.remove(host: host) }
        var paths: [String] = []
        var stored: Data?
        RecoveryHTTPStub.install(host: host) { req in
            paths.append("\(req.httpMethod ?? "") \(req.url?.path ?? "")")
            if req.httpMethod == "PUT" {
                stored = try JSONSerialization.data(withJSONObject: RemoteRecoveryHTTPTests.requestBody(req))
                return (200, stored!)
            }
            guard let stored else {
                return (404, try JSONSerialization.data(withJSONObject: ["error": ["code": "manager_handoff_not_found"]]))
            }
            return (200, stored)
        }
        let missing = try await http.managerHandoff(log: f.log, target: "phone-ios")
        XCTAssertNil(missing)
        try await http.publishManagerHandoff(handoff, log: f.log)
        let fetched = try await http.managerHandoff(log: f.log, target: "phone-ios")
        XCTAssertEqual(fetched, handoff)
        do {
            _ = try await http.managerHandoff(log: f.log, target: "tablet-ios")
            XCTFail("Another target's handoff")
        } catch {}
        let suffix = "/api/remote/v1/logs/\(f.log.genesisHash())/manager-handoffs/"
        XCTAssertEqual(paths.prefix(3), ["GET \(suffix)phone-ios", "PUT \(suffix)phone-ios", "GET \(suffix)phone-ios"])
        RecoveryHTTPStub.install(host: host) { _ in
            (409, try JSONSerialization.data(withJSONObject: ["error": ["code": "manager_handoff_superseded"]]))
        }
        do {
            try await http.publishManagerHandoff(handoff, log: f.log)
            XCTFail("Superseded")
        } catch { XCTAssertEqual(error as? RemoteDeviceEnrollmentTransportError, .conflict) }
    }

    /// An approval from a manager build that predates promotion never publishes the role. The phone keeps
    /// waiting on Check again, and can replace it with a new request.
    @MainActor
    func testAnApprovalWhoseRoleWasNeverPublishedCanBeReplacedByANewRequest() async throws {
        let device = DeviceIdentityFixture()
        defer { withExtendedLifetime(device) {} }
        let identity = try device.load(account: "account-a")
        let f = try HandoffFixture(phoneRoles: ["view"], member: identity.publicIdentity)
        let station = "https://station-rerequest.agora.build"
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecoveryHTTPStub.self]
        let http = try RemoteRecoveryHTTP(relayURL: station, configuration: config, accessToken: { "test-account-token" })
        let host = try XCTUnwrap(URL(string: station)?.host)
        defer { RecoveryHTTPStub.remove(host: host) }
        var methods: [String] = []
        RecoveryHTTPStub.install(host: host) { req in
            methods.append(req.httpMethod ?? "")
            guard req.httpMethod == "PUT" else {
                return (404, try JSONSerialization.data(withJSONObject: ["error": ["code": "manager_request_not_found"]]))
            }
            let request = try RemoteRecoveryHTTPTests.requestBody(req)
            return (200, try JSONSerialization.data(withJSONObject: ["request": request, "decision": NSNull()]))
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try RemoteRecoveryStore(name: "manager-request", directory: directory, backend: MemoryCheckpoint())
        let head = f.log.head().hash
        try store.write(PropertyListEncoder().encode(RemoteManagerAccessRequest.Journal.resolved(head: head, outcome: .approved)))
        var confirmations = 0
        func update(_ action: RemoteManagerAccessAction) async throws -> RemoteManagerAccessState {
            try await RemoteManagerAccessRequest.update(action, name: "Wraith", station: station, identity: identity,
                log: f.log, transport: http, store: store, now: { f.now.wallMs }, check: {},
                confirm: { confirmations += 1; return true })
        }

        let refreshed = try await update(.refresh)
        XCTAssertEqual(refreshed, .approved)
        XCTAssertEqual(methods, [])
        XCTAssertTrue(try RemoteManagerAccessRequest.isApproved(checkpoint: store.read(), head: head))

        guard case .waiting(_, let code, let expires) = try await update(.request) else { return XCTFail("A new request") }
        XCTAssertEqual(code.count, 6)
        XCTAssertEqual(expires, f.now.wallMs + 300_000)
        XCTAssertEqual(methods, ["GET", "PUT"])
        XCTAssertEqual(confirmations, 1)
        XCTAssertFalse(try RemoteManagerAccessRequest.isApproved(checkpoint: store.read(), head: head))
    }
}
