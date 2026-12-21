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
    /// Its own signer, so this phone can remove the manager that promoted it.
    let phoneKeys = HandoffManagerKeys()
    var phoneAuth: P256.Signing.PrivateKey { phoneKeys.key }
    let phoneEnc = Curve25519.KeyAgreement.PrivateKey()
    let accountKey = HandoffFixture.key(0x55)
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

    /// An account key whose kid is the first 4 bytes of its SHA-256, as every real one is.
    static func key(_ byte: UInt8) -> AccountKey {
        let k = Data(repeating: byte, count: 32)
        return AccountKey(kid: SHA256.hash(data: k).prefix(4).map { String(format: "%02x", $0) }.joined(), k: k)
    }

    func append(_ action: [String: Any], signer: String = "manager-a", keys: HandoffManagerKeys? = nil) throws {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: action, options: [.sortedKeys]), as: UTF8.self)
        let publisher = EntryPublisher()
        try publisher.prepare(log: log, bodyJson: log.draftEntry(signer: signer, signedAt: now.wallMs, actionJson: json))
        _ = try publisher.sign(provider: keys ?? manager, keyId: keys == nil ? "key-a" : signer, cosignKit: nil)
        _ = try publisher.replyStored(log: log, now: now)
    }

    /// Another native manager, added by manager-a.
    func addManager(_ device: String) throws -> HandoffManagerKeys {
        let keys = HandoffManagerKeys()
        try append(["action": "add", "member": ["device_id": device, "kind": "native", "roles": ["control", "manage", "view"],
            "auth_key": ["alg": "p256", "pub": RemoteRecoveryKit.base64URL(keys.raw)],
            "enc_key": ["alg": "x25519",
                        "pub": RemoteRecoveryKit.base64URL(Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation)]]])
        return keys
    }

    /// The sealed envelope, as Station serves it.
    @discardableResult
    func backUp(_ keys: AccountKey..., version: UInt64 = 1, signer: String = "manager-a",
        signerKeys: HandoffManagerKeys? = nil) throws -> String {
        let envelope = try sealKBackup(accountId: kit.accountID, genesisHash: kit.genesisHash, blobVersion: version,
            recoveryKey: kit.handle.recoveryKey(), keys: keys)
        let backup = try parseKBackup(envelopeJson: envelope)
        try append(["action": "k_backup", "k_backup": ["blob_version": backup.blobVersion, "kids": keys.map(\.kid),
            "recovery_key": ["alg": "ed25519", "pub": RemoteRecoveryKit.base64URL(kit.handle.recoveryKey().raw)],
            "backup_hash": backup.backupHash]], signer: signer, keys: signerKeys)
        return envelope
    }

    func state(mode: String, kid: String, account: String = "account-a", signer: P256.Signing.PrivateKey? = nil) throws -> AtemSignedWire {
        let statement = try RemotePairingStatements.accountState(account: account, mode: mode, kid: kid, epoch: 4)
        let raw = try (signer ?? manager.key).signature(for: statement).rawRepresentation
        return AtemSignedWire(statement: statement, signature: try RemoteP256Signature.normalize(raw))
    }

    func seal(keys: [AccountKey], state: AtemSignedWire? = nil, target: String = "phone-ios",
        custody: [RemoteCustodyBridge] = [], signer: String = "manager-a", signerKeys: HandoffManagerKeys? = nil) throws
        -> RemoteManagerHandoff {
        try RemoteManagerHandoff.seal(log: log, signer: signer, target: target, keys: keys, state: state,
            custody: custody, sign: (signerKeys ?? manager).signRaw)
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

        try f.backUp(HandoffFixture.key(0x66), version: 2)
        XCTAssertEqual(authority.readiness(in: f.log, identity: f.identity), .stale)
        // Keys without the newest kid are stale even when freshly sealed.
        XCTAssertEqual(try f.open(f.seal(keys: [f.accountKey])).readiness(in: f.log, identity: f.identity), .stale)

        let current = try f.open(f.seal(keys: [HandoffFixture.key(0x66), f.accountKey]))
        XCTAssertEqual(current.readiness(in: f.log, identity: f.identity), .waitingForEncryption)
        try f.append(["action": "set_roles", "device_id": "phone-ios", "roles": ["control", "view"]])
        XCTAssertEqual(current.readiness(in: f.log, identity: f.identity), .stale)
    }

    /// A Mac promotes this phone and is lost: the phone, now the only manager, removes it. What it opened stays
    /// usable, across a relaunch: the keys, and the mode verified at opening until it signs its own.
    @MainActor
    func testARemovedSignerLeavesTheOpenedKeysAndModeUsable() throws {
        let f = try HandoffFixture()
        try f.backUp(f.accountKey)
        let opened = try f.open(f.seal(keys: [f.accountKey], state: f.state(mode: "on", kid: f.accountKey.kid)))
        XCTAssertEqual(opened.opened, .init(mode: .on, kid: f.accountKey.kid))
        let relaunched = try PropertyListDecoder().decode(RemoteManagerAuthority.self, from: PropertyListEncoder().encode(opened))
        try f.append(["action": "remove", "device_id": "manager-a"], signer: "phone-ios", keys: f.phoneKeys)
        XCTAssertEqual(f.log.member(deviceId: "manager-a")?.status, .removed)
        XCTAssertThrowsError(try opened.handoff.verify(in: f.log), "opening it again would need a current signer")
        for authority in [opened, relaunched] {
            XCTAssertEqual(authority.readiness(in: f.log, identity: f.identity), .ready(mode: .on, key: f.accountKey))
            XCTAssertEqual(authority.readiness(in: f.log, identity: f.identity, own: .enabling),
                .ready(mode: .enabling, key: f.accountKey), "its own signed state comes first")
        }
    }

    @MainActor
    func testADemotedSignerLeavesTheModeVerifiedAtOpeningAndOnlyThat() throws {
        let f = try HandoffFixture()
        try f.backUp(f.accountKey)
        let mac = try f.addManager("mac-b")
        func open(_ state: AtemSignedWire?) throws -> RemoteManagerAuthority {
            try f.open(f.seal(keys: [f.accountKey], state: state, signer: "mac-b", signerKeys: mac))
        }
        let enabling = try open(f.state(mode: "enabling", kid: f.accountKey.kid, signer: mac.key))
        // A state that didn't verify at opening is never used, whoever manages later.
        let foreign = try open(f.state(mode: "on", kid: f.accountKey.kid))
        XCTAssertNil(foreign.opened)
        // While its signer manages, the handed state must still verify as what was opened.
        let edited = RemoteManagerAuthority(handoff: enabling.handoff, keys: enabling.keys, state: enabling.state,
            custody: [], opened: .init(mode: .on, kid: f.accountKey.kid))
        XCTAssertEqual(edited.readiness(in: f.log, identity: f.identity), .waitingForEncryption)

        try f.append(["action": "set_roles", "device_id": "mac-b", "roles": ["view"]])
        XCTAssertEqual(enabling.readiness(in: f.log, identity: f.identity), .ready(mode: .enabling, key: f.accountKey))
        XCTAssertEqual(foreign.readiness(in: f.log, identity: f.identity), .waitingForEncryption)
        XCTAssertEqual(foreign.readiness(in: f.log, identity: f.identity, own: .on), .ready(mode: .on, key: f.accountKey))
    }

    /// Past the signer, the keys stand for the list's kids by their hashes alone.
    @MainActor
    func testABackupKidTheOpenedKeysDontCoverIsStaleWithOrWithoutTheSigner() throws {
        let f = try HandoffFixture()
        try f.backUp(f.accountKey)
        let opened = try f.open(f.seal(keys: [f.accountKey], state: f.state(mode: "on", kid: f.accountKey.kid)))
        let mislabeled = try f.open(f.seal(keys: [AccountKey(kid: f.accountKey.kid, k: Data(repeating: 0x77, count: 32))],
            state: f.state(mode: "on", kid: f.accountKey.kid)))
        XCTAssertEqual(mislabeled.readiness(in: f.log, identity: f.identity, own: .on), .stale)
        try f.append(["action": "remove", "device_id": "manager-a"], signer: "phone-ios", keys: f.phoneKeys)
        XCTAssertEqual(opened.readiness(in: f.log, identity: f.identity), .ready(mode: .on, key: f.accountKey))
        try f.backUp(HandoffFixture.key(0x66), f.accountKey, version: 2, signer: "phone-ios", signerKeys: f.phoneKeys)
        XCTAssertEqual(opened.readiness(in: f.log, identity: f.identity), .stale)
        XCTAssertEqual(opened.readiness(in: f.log, identity: f.identity, own: .on), .stale)
    }

    @MainActor
    func testThisPhoneRemovedOrDemotedIsStaleEvenWithItsOwnState() throws {
        for change: [String: Any] in [["action": "set_roles", "device_id": "phone-ios", "roles": ["control", "view"]],
                                      ["action": "remove", "device_id": "phone-ios"]] {
            let f = try HandoffFixture()
            try f.backUp(f.accountKey)
            let mac = try f.addManager("mac-b")
            let opened = try f.open(f.seal(keys: [f.accountKey], state: f.state(mode: "on", kid: f.accountKey.kid, signer: mac.key),
                signer: "mac-b", signerKeys: mac))
            try f.append(["action": "remove", "device_id": "mac-b"])
            XCTAssertEqual(opened.readiness(in: f.log, identity: f.identity, own: .on), .ready(mode: .on, key: f.accountKey))
            try f.append(change)
            XCTAssertEqual(opened.readiness(in: f.log, identity: f.identity), .stale, "\(change)")
            XCTAssertEqual(opened.readiness(in: f.log, identity: f.identity, own: .on), .stale, "\(change)")
        }
    }

    @MainActor
    func testOnlyACurrentManagerCanSealToAnotherCurrentManager() throws {
        let viewer = try HandoffFixture(phoneRoles: ["control", "view"])
        XCTAssertThrowsError(try viewer.seal(keys: []))
        let f = try HandoffFixture()
        XCTAssertThrowsError(try f.seal(keys: [], target: "manager-a"))
        XCTAssertThrowsError(try f.seal(keys: [], target: "missing"))
        XCTAssertThrowsError(try f.seal(keys: [f.accountKey, f.accountKey]))
        XCTAssertThrowsError(try f.seal(keys: [AccountKey(kid: f.accountKey.kid, k: Data(repeating: 1, count: 16))]))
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

    // MARK: A phone restored from the Recovery Kit

    /// Its Kit opened the current keys. The lost manager's signed state the Station kept counts while that manager
    /// is still a current one, and this phone's own state comes first.
    @MainActor
    func testAKitRestoredPhoneIsReadyFromTheKitsKeysAndACurrentManagersStationCopy() throws {
        let f = try HandoffFixture()
        try f.backUp(f.accountKey)
        for mode in [RemoteAccountEncryptionMode.enabling, .on] {
            let copy = try f.state(mode: mode.rawValue, kid: f.accountKey.kid)
            let chosen = try XCTUnwrap(RemoteKitManagerAuthority.choose(["manager-a": copy], in: f.log, identity: f.identity))
            XCTAssertEqual(chosen.signer, "manager-a")
            XCTAssertEqual(chosen.state, copy)
            let kit = RemoteKitManagerAuthority(keys: [f.accountKey], signer: chosen.signer, state: chosen.state)
            XCTAssertEqual(kit.readiness(in: f.log, identity: f.identity), .ready(mode: mode, key: f.accountKey))
            XCTAssertEqual(kit.readiness(in: f.log, identity: f.identity, own: .on), .ready(mode: .on, key: f.accountKey))
            let relaunched = try PropertyListDecoder().decode(RemoteKitManagerAuthority.self,
                from: PropertyListEncoder().encode(kit))
            XCTAssertEqual(relaunched, kit)
        }
        // With no k_backup the mode is Off and no key is needed.
        let fresh = try HandoffFixture()
        XCTAssertEqual(RemoteKitManagerAuthority(keys: [], signer: nil, state: nil).readiness(in: fresh.log, identity: fresh.identity),
            .ready(mode: .off, key: nil))
    }

    /// Nothing but a current manager's Enabling or On state for the newest kid, signed with its `auth_key`, counts.
    /// Without one the phone waits, even after it removes the manager whose copy it read.
    @MainActor
    func testARemovedOrNonManagerSignerAnotherKidAccountOrOffStateNeverCounts() throws {
        let f = try HandoffFixture()
        try f.backUp(f.accountKey)
        let laptop = HandoffManagerKeys()
        try f.append(["action": "add", "member": ["device_id": "laptop", "kind": "native", "roles": ["control", "view"],
            "auth_key": ["alg": "p256", "pub": RemoteRecoveryKit.base64URL(laptop.raw)],
            "enc_key": ["alg": "x25519",
                        "pub": RemoteRecoveryKit.base64URL(Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation)]]])
        let refused: [(String, AtemSignedWire)] = [
            ("manager-a", try f.state(mode: "off", kid: f.accountKey.kid)),
            ("manager-a", try f.state(mode: "disabling", kid: f.accountKey.kid)),
            ("manager-a", try f.state(mode: "on", kid: "89abcdef")),
            ("manager-a", try f.state(mode: "on", kid: f.accountKey.kid, account: "account-b")),
            ("manager-a", try f.state(mode: "on", kid: f.accountKey.kid, signer: P256.Signing.PrivateKey())),
            ("laptop", try f.state(mode: "on", kid: f.accountKey.kid, signer: laptop.key)),
            ("phone-ios", try f.state(mode: "on", kid: f.accountKey.kid, signer: f.phoneAuth))
        ]
        for (signer, state) in refused {
            XCTAssertNil(RemoteKitManagerAuthority.choose([signer: state], in: f.log, identity: f.identity), signer)
            let kit = RemoteKitManagerAuthority(keys: [f.accountKey], signer: signer, state: state)
            XCTAssertEqual(kit.readiness(in: f.log, identity: f.identity), .waitingForEncryption, signer)
        }
        XCTAssertNil(RemoteKitManagerAuthority.choose([:], in: f.log, identity: f.identity))
        XCTAssertEqual(RemoteKitManagerAuthority(keys: [f.accountKey], signer: nil, state: nil).readiness(in: f.log, identity: f.identity),
            .waitingForEncryption, "no copy: it waits")

        let kept = RemoteKitManagerAuthority(keys: [f.accountKey], signer: "manager-a",
            state: try f.state(mode: "on", kid: f.accountKey.kid))
        try f.append(["action": "remove", "device_id": "manager-a"], signer: "phone-ios", keys: f.phoneKeys)
        XCTAssertEqual(kept.readiness(in: f.log, identity: f.identity), .waitingForEncryption, "a removed signer's copy ends")
        XCTAssertEqual(kept.readiness(in: f.log, identity: f.identity, own: .on), .ready(mode: .on, key: f.accountKey),
            "its own signed state outlives the lost manager")
    }

    @MainActor
    func testKitKeysWithoutEveryCurrentKidOrForAnotherIdentityAreStale() throws {
        let f = try HandoffFixture()
        try f.backUp(f.accountKey)
        let state = try f.state(mode: "on", kid: f.accountKey.kid)
        let kit = RemoteKitManagerAuthority(keys: [f.accountKey], signer: "manager-a", state: state)
        let other = RemoteDevicePublicIdentity(deviceID: "phone-ios", authKey: f.identity.authKey,
            encryptionKey: PublicKeyData(alg: .x25519, raw: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation))
        XCTAssertEqual(kit.readiness(in: f.log, identity: other), .stale)
        let mislabelled = RemoteKitManagerAuthority(keys: [AccountKey(kid: f.accountKey.kid, k: Data(repeating: 1, count: 32))],
            signer: "manager-a", state: state)
        XCTAssertEqual(mislabelled.readiness(in: f.log, identity: f.identity, own: .on), .stale)
        try f.backUp(HandoffFixture.key(0x66), f.accountKey, version: 2)
        XCTAssertEqual(kit.readiness(in: f.log, identity: f.identity, own: .on), .stale)
    }

    /// Two managers' copies: an On state before an Enabling one, whatever their order.
    @MainActor
    func testTheRestoredPhonePrefersAnOnCopyAndReadyFromAnySource() throws {
        let f = try HandoffFixture()
        try f.backUp(f.accountKey)
        let mac = try f.addManager("mac-b")
        let copies = ["manager-a": try f.state(mode: "enabling", kid: f.accountKey.kid),
                      "mac-b": try f.state(mode: "on", kid: f.accountKey.kid, signer: mac.key)]
        XCTAssertEqual(RemoteKitManagerAuthority.choose(copies, in: f.log, identity: f.identity)?.signer, "mac-b")
        XCTAssertEqual(RemoteKitManagerAuthority.choose(copies.filter { $0.key == "manager-a" }, in: f.log,
            identity: f.identity)?.signer, "manager-a")

        let ready = RemoteManagerReadiness.ready(mode: .on, key: f.accountKey)
        XCTAssertNil(RemoteManagerReadiness.best([nil, nil]))
        XCTAssertEqual(RemoteManagerReadiness.best([.stale, nil]), .stale)
        XCTAssertEqual(RemoteManagerReadiness.best([.stale, .waitingForEncryption]), .waitingForEncryption)
        XCTAssertEqual(RemoteManagerReadiness.best([.waitingForEncryption, ready]), ready)
        XCTAssertEqual(RemoteManagerReadiness.best([nil, ready]), ready)
    }

    /// One manager's copy that can't be read doesn't keep another's from counting. With none verified, a failed read
    /// is thrown so the phone can retry; with none failed, it waits for encryption.
    @MainActor
    func testAnUnreadableCopyDoesntHideAnotherAndIsThrownWhenNoneVerifies() async throws {
        let f = try HandoffFixture()
        try f.backUp(f.accountKey)
        let mac = try f.addManager("mac-b")
        let copy = try f.state(mode: "on", kid: f.accountKey.kid, signer: mac.key)
        let offline = URLError(.notConnectedToInternet)
        var reads: [String] = []
        let chosen = try await RemoteKitManagerAuthority.read(in: f.log, identity: f.identity) { signer in
            reads.append(signer)
            if signer == "manager-a" { throw offline }
            return copy
        }
        XCTAssertEqual(chosen?.signer, "mac-b")
        XCTAssertEqual(chosen?.state, copy)
        XCTAssertEqual(Set(reads), ["manager-a", "mac-b"], "every other current manager, never this phone")

        for other in [nil, try f.state(mode: "off", kid: f.accountKey.kid, signer: mac.key)] {
            do {
                _ = try await RemoteKitManagerAuthority.read(in: f.log, identity: f.identity) { signer in
                    if signer == "manager-a" { throw offline }
                    return other
                }
                XCTFail("nothing verified")
            } catch let error as URLError { XCTAssertEqual(error.code, .notConnectedToInternet) }
        }
        let none = try await RemoteKitManagerAuthority.read(in: f.log, identity: f.identity) { _ in nil }
        XCTAssertNil(none)
        do {
            _ = try await RemoteKitManagerAuthority.read(in: f.log, identity: f.identity) { signer in
                if signer == "manager-a" { throw CancellationError() }
                return copy
            }
            XCTFail("cancellation ends the read")
        } catch is CancellationError {}

        let fresh = try HandoffFixture()
        let unkeyed = try await RemoteKitManagerAuthority.read(in: fresh.log, identity: fresh.identity) { _ in
            XCTFail("no k_backup, nothing to read"); return nil
        }
        XCTAssertNil(unkeyed)
    }

    @MainActor
    func testStationKeepsEachManagersOwnSignedState() async throws {
        let f = try HandoffFixture()
        try f.backUp(f.accountKey)
        let state = try f.state(mode: "on", kid: f.accountKey.kid)
        let station = "https://station-account-state.agora.build"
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
                let body = try RemoteRecoveryHTTPTests.requestBody(req)
                XCTAssertEqual(Set(body.keys), ["statement", "signature"])
                stored = try JSONSerialization.data(withJSONObject: body)
                return (200, stored!)
            }
            guard let stored else {
                return (404, try JSONSerialization.data(withJSONObject: ["error": ["code": "account_state_not_found"]]))
            }
            return (200, stored)
        }
        let missing = try await http.managerAccountState(log: f.log, signer: "manager-a")
        XCTAssertNil(missing)
        let published = try await http.publishManagerAccountState(state, signer: "manager-a", log: f.log)
        XCTAssertTrue(published)
        let fetched = try await http.managerAccountState(log: f.log, signer: "manager-a")
        XCTAssertEqual(fetched, state)
        let prefix = "/api/remote/v1/logs/\(f.log.genesisHash())/account-states/"
        XCTAssertEqual(paths, ["GET \(prefix)manager-a", "PUT \(prefix)manager-a", "GET \(prefix)manager-a"])

        RecoveryHTTPStub.install(host: host) { _ in
            (409, try JSONSerialization.data(withJSONObject: ["error": ["code": "account_state_superseded"]]))
        }
        let superseded = try await http.publishManagerAccountState(state, signer: "manager-a", log: f.log)
        XCTAssertFalse(superseded, "Station keeps a later one")
        RecoveryHTTPStub.install(host: host) { _ in
            (409, try JSONSerialization.data(withJSONObject: ["error": ["code": "account_state_changed"]]))
        }
        do {
            try await http.publishManagerAccountState(state, signer: "manager-a", log: f.log)
            XCTFail("not a current manager's state")
        } catch { XCTAssertEqual(error as? RemoteDeviceEnrollmentTransportError, .conflict) }
        RecoveryHTTPStub.install(host: host) { _ in
            (200, try JSONSerialization.data(withJSONObject: ["statement": "AA", "signature": "AA", "extra": 1]))
        }
        do {
            _ = try await http.managerAccountState(log: f.log, signer: "manager-a")
            XCTFail("a malformed copy")
        } catch {}
        do {
            _ = try await http.managerAccountState(log: f.log, signer: "../manager-a")
            XCTFail("an unsafe signer")
        } catch { XCTAssertEqual(error as? RemoteRecoveryError, .requiresReview) }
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
