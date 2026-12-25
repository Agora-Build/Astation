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

    func seal(keys: [AccountKey], target: String = "phone-ios",
        custody: [RemoteCustodyBridge] = [], credentials: RemoteCredentialKeySet? = nil, signer: String = "manager-a",
        signerKeys: HandoffManagerKeys? = nil) throws -> RemoteManagerHandoff {
        try RemoteManagerHandoff.seal(log: log, signer: signer, target: target, keys: keys,
            custody: custody, credentials: credentials, sign: (signerKeys ?? manager).signRaw)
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
    func testAccountWithoutBackupHandsOffNoKeysAndIsReady() throws {
        let f = try HandoffFixture()
        let handoff = try f.seal(keys: [])
        XCTAssertEqual(try RemoteManagerHandoff(json: handoff.json()), handoff)
        XCTAssertEqual(handoff.signer, "manager-a")
        XCTAssertEqual(handoff.seq, f.log.head().seq)
        let authority = try f.open(handoff)
        XCTAssertEqual(authority.readiness(in: f.log, identity: f.identity), .ready(keys: []))
    }

    /// Readiness rests only on holding every key of the newest `k_backup`: no account state travels in a handoff.
    @MainActor
    func testHoldingEveryNewestBackupKeyIsReadyAndNoStateIsSealed() throws {
        let f = try HandoffFixture()
        try f.backUp(f.accountKey)
        let handoff = try f.seal(keys: [f.accountKey])
        var plaintext = Data()
        _ = try handoff.open(log: f.log, identity: f.identity) { enc, ciphertext, info, aad in
            var recipient = try HPKE.Recipient(privateKey: f.phoneEnc, ciphersuite: .Curve25519_SHA256_ChachaPoly,
                info: info, encapsulatedKey: enc)
            plaintext = try recipient.open(ciphertext, authenticating: aad)
            return plaintext
        }
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: plaintext) as? [String: Any])
        XCTAssertEqual(Set(fields.keys), ["keys", "custody"])
        XCTAssertEqual(try f.open(handoff).readiness(in: f.log, identity: f.identity), .ready(keys: [f.accountKey]))
    }

    @MainActor
    func testRotatedBackupDemotedTargetOrAnotherIdentityIsStale() throws {
        let f = try HandoffFixture()
        try f.backUp(f.accountKey)
        let authority = try f.open(f.seal(keys: [f.accountKey]))
        let other = RemoteDevicePublicIdentity(deviceID: "phone-ios", authKey: f.identity.authKey,
            encryptionKey: PublicKeyData(alg: .x25519, raw: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation))
        XCTAssertEqual(authority.readiness(in: f.log, identity: other), .stale)

        let next = HandoffFixture.key(0x66)
        try f.backUp(next, f.accountKey, version: 2)
        XCTAssertEqual(authority.readiness(in: f.log, identity: f.identity), .stale)
        XCTAssertEqual(authority.readiness(in: f.log, identity: f.identity, held: [next]), .ready(keys: [next, f.accountKey]),
            "a key this phone holds itself, as after its own rotation, completes the handed ones")
        // Keys without the newest kid are stale even when freshly sealed.
        XCTAssertEqual(try f.open(f.seal(keys: [f.accountKey])).readiness(in: f.log, identity: f.identity), .stale)

        let current = try f.open(f.seal(keys: [next, f.accountKey]))
        XCTAssertEqual(current.readiness(in: f.log, identity: f.identity), .ready(keys: [next, f.accountKey]))
        try f.append(["action": "set_roles", "device_id": "phone-ios", "roles": ["control", "view"]])
        XCTAssertEqual(current.readiness(in: f.log, identity: f.identity), .stale)
    }

    /// A Mac promotes this phone and is lost: the phone, now the only manager, removes it. The keys it opened stay
    /// usable, across a relaunch.
    @MainActor
    func testARemovedSignerLeavesTheOpenedKeysUsable() throws {
        let f = try HandoffFixture()
        try f.backUp(f.accountKey)
        let opened = try f.open(f.seal(keys: [f.accountKey]))
        let relaunched = try PropertyListDecoder().decode(RemoteManagerAuthority.self, from: PropertyListEncoder().encode(opened))
        XCTAssertEqual(relaunched, opened)
        try f.append(["action": "remove", "device_id": "manager-a"], signer: "phone-ios", keys: f.phoneKeys)
        XCTAssertEqual(f.log.member(deviceId: "manager-a")?.status, .removed)
        XCTAssertThrowsError(try opened.handoff.verify(in: f.log), "opening it again would need a current signer")
        for authority in [opened, relaunched] {
            XCTAssertEqual(authority.readiness(in: f.log, identity: f.identity), .ready(keys: [f.accountKey]))
        }
    }

    /// Past the signer, the keys stand for the list's kids by their hashes alone.
    @MainActor
    func testAMislabelledKeyOrABackupKidTheKeysDontCoverIsStale() throws {
        let f = try HandoffFixture()
        try f.backUp(f.accountKey)
        let opened = try f.open(f.seal(keys: [f.accountKey]))
        let mislabeled = try f.open(f.seal(keys: [AccountKey(kid: f.accountKey.kid, k: Data(repeating: 0x77, count: 32))]))
        XCTAssertEqual(mislabeled.readiness(in: f.log, identity: f.identity), .stale)
        try f.append(["action": "remove", "device_id": "manager-a"], signer: "phone-ios", keys: f.phoneKeys)
        XCTAssertEqual(opened.readiness(in: f.log, identity: f.identity), .ready(keys: [f.accountKey]))
        try f.backUp(HandoffFixture.key(0x66), f.accountKey, version: 2, signer: "phone-ios", signerKeys: f.phoneKeys)
        XCTAssertEqual(opened.readiness(in: f.log, identity: f.identity), .stale)
    }

    @MainActor
    func testThisPhoneRemovedOrDemotedIsStaleWhateverItHolds() throws {
        for change: [String: Any] in [["action": "set_roles", "device_id": "phone-ios", "roles": ["control", "view"]],
                                      ["action": "remove", "device_id": "phone-ios"]] {
            let f = try HandoffFixture()
            try f.backUp(f.accountKey)
            let opened = try f.open(f.seal(keys: [f.accountKey]))
            try f.append(change)
            XCTAssertEqual(opened.readiness(in: f.log, identity: f.identity), .stale, "\(change)")
            XCTAssertEqual(opened.readiness(in: f.log, identity: f.identity, held: [f.accountKey]), .stale, "\(change)")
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

    // MARK: Credential keys

    /// The signer's credential keys travel in the sealed part and stay with the opened handoff.
    @MainActor
    func testACredentialKeySetTravelsInTheSealedPartAndIsKept() throws {
        let f = try HandoffFixture()
        try f.backUp(f.accountKey)
        func key(_ kid: String, _ byte: UInt8) -> RemoteCredentialKey { RemoteCredentialKey(kid: kid, key: Data(repeating: byte, count: 32)) }
        let set = RemoteCredentialKeySet(index: key("0a0b0c0d", 1), scopes: [RemoteCredentialScopeRecord(.global, key: key("1a1b1c1d", 2)),
            RemoteCredentialScopeRecord(.host("dev-1"), key: key("2a2b2c2d", 3))], usedKids: ["0a0b0c0d", "1a1b1c1d", "2a2b2c2d", "3a3b3c3d"])
        let handoff = try f.seal(keys: [f.accountKey], credentials: set)
        XCTAssertEqual(try RemoteManagerHandoff(json: handoff.json()), handoff)
        var plaintext = Data()
        let authority = try handoff.open(log: f.log, identity: f.identity) { enc, ciphertext, info, aad in
            var recipient = try HPKE.Recipient(privateKey: f.phoneEnc, ciphersuite: .Curve25519_SHA256_ChachaPoly,
                info: info, encapsulatedKey: enc)
            plaintext = try recipient.open(ciphertext, authenticating: aad)
            return plaintext
        }
        XCTAssertEqual(authority.credentials, set)
        XCTAssertEqual(authority.readiness(in: f.log, identity: f.identity), .ready(keys: [f.accountKey]))

        // The sealed part as every app reads it: keys in base64url, no id for Global.
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: plaintext) as? [String: Any])
        XCTAssertEqual(Set(fields.keys), ["keys", "custody", "credentials"])
        func text(_ byte: UInt8) -> String { RemoteRecoveryKit.base64URL(Data(repeating: byte, count: 32)) }
        XCTAssertEqual(fields["credentials"] as? NSDictionary, [
            "index": ["kid": "0a0b0c0d", "key": text(1)],
            "scopes": [["kind": "global", "kid": "1a1b1c1d", "key": text(2)],
                       ["kind": "host", "id": "dev-1", "kid": "2a2b2c2d", "key": text(3)]],
            "used_kids": ["0a0b0c0d", "1a1b1c1d", "2a2b2c2d", "3a3b3c3d"]] as NSDictionary)
        let relaunched = try PropertyListDecoder().decode(RemoteManagerAuthority.self, from: PropertyListEncoder().encode(authority))
        XCTAssertEqual(relaunched, authority)

        // A handoff without them, and one saved before handoffs carried any.
        let plain = try f.open(f.seal(keys: [f.accountKey]))
        XCTAssertNil(plain.credentials)
        struct Earlier: Encodable {
            let handoff: RemoteManagerHandoff
            let keys: [RemoteDeviceEnrollmentHandoff.Key]
            let custody: [RemoteCustodyBridge]
        }
        let earlier = try PropertyListDecoder().decode(RemoteManagerAuthority.self,
            from: PropertyListEncoder().encode(Earlier(handoff: plain.handoff, keys: plain.keys, custody: plain.custody)))
        XCTAssertEqual(earlier, plain)
    }

    /// What a manager that keeps no handoff (the Mac) reads of one: its credential keys, after `open`'s checks.
    @MainActor
    func testOnlyTheDeviceAHandoffIsSealedToReadsItsCredentialKeys() throws {
        let f = try HandoffFixture()
        try f.backUp(f.accountKey)
        let set = RemoteCredentialKeySet(index: RemoteCredentialKey(kid: "0a0b0c0d", key: Data(repeating: 1, count: 32)),
            scopes: [RemoteCredentialScopeRecord(.global, key: RemoteCredentialKey(kid: "1a1b1c1d", key: Data(repeating: 2, count: 32)))],
            usedKids: ["0a0b0c0d", "1a1b1c1d"])
        var opens = 0
        func read(_ handoff: RemoteManagerHandoff, device: String = "phone-ios", auth: Data? = nil,
            key: Curve25519.KeyAgreement.PrivateKey? = nil) throws -> RemoteCredentialKeySet? {
            try handoff.credentials(log: f.log, device: device,
                authKey: PublicKeyData(alg: .p256, raw: auth ?? f.phoneAuth.publicKey.x963Representation),
                encryptionKey: PublicKeyData(alg: .x25519, raw: (key ?? f.phoneEnc).publicKey.rawRepresentation)) { enc, ciphertext, info, aad in
                opens += 1
                var recipient = try HPKE.Recipient(privateKey: key ?? f.phoneEnc, ciphersuite: .Curve25519_SHA256_ChachaPoly,
                    info: info, encapsulatedKey: enc)
                return try recipient.open(ciphertext, authenticating: aad)
            }
        }
        let handoff = try f.seal(keys: [f.accountKey], credentials: set)
        XCTAssertEqual(try read(handoff), set)
        XCTAssertNil(try read(f.seal(keys: [f.accountKey])), "a handoff from a manager that holds none")
        XCTAssertEqual(opens, 2)

        // Another device, keys the list doesn't name for it, or a signature that isn't its signer's: never opened.
        XCTAssertThrowsError(try read(handoff, device: "manager-a"))
        XCTAssertThrowsError(try read(handoff, auth: P256.Signing.PrivateKey().publicKey.x963Representation))
        XCTAssertThrowsError(try read(handoff, key: Curve25519.KeyAgreement.PrivateKey()))
        let signature = RemoteEnrollmentCoding.text(try f.phoneKeys.signRaw(Data("another".utf8)))
        XCTAssertThrowsError(try read(f.changed(handoff) { $0["sig"] = signature }))
        XCTAssertEqual(opens, 2)
    }

    @MainActor
    func testACredentialKeySetOfMoreThan1024ScopesOrAnotherShapeIsRefused() throws {
        let f = try HandoffFixture()
        let most = RemoteCredentialKeySet.sample(repos: 1_023), tooMany = RemoteCredentialKeySet.sample(repos: 1_024)
        XCTAssertEqual(most.scopes.count, 1_024)
        XCTAssertNoThrow(try f.seal(keys: [], credentials: most))
        XCTAssertThrowsError(try f.seal(keys: [], credentials: tooMany)) {
            XCTAssertEqual($0 as? RemoteDeviceEnrollmentError, .invalidMessage)
        }
        let index = RemoteCredentialKey(kid: "0a0b0c0d", key: Data(repeating: 1, count: 32))
        let global = RemoteCredentialScopeRecord(.global, key: RemoteCredentialKey(kid: "1a1b1c1d", key: Data(repeating: 2, count: 32)))
        XCTAssertNoThrow(try f.seal(keys: [], credentials: RemoteCredentialKeySet(index: index, scopes: [global], usedKids: [])))
        for (why, bad) in [
            ("a scope twice", RemoteCredentialKeySet(index: index, scopes: [global, global], usedKids: [])),
            ("a key of 31 bytes", RemoteCredentialKeySet(index: RemoteCredentialKey(kid: "0a0b0c0d", key: Data(repeating: 1, count: 31)),
                scopes: [global], usedKids: [])),
            ("a kid that isn't 8 hex digits", RemoteCredentialKeySet(index: index, scopes: [global], usedKids: ["0a0b0c"])),
            ("a host scope with no id", RemoteCredentialKeySet(index: index, scopes: [RemoteCredentialScopeRecord(
                CredScope(kind: .host, id: nil), key: global.key)], usedKids: []))
        ] {
            XCTAssertThrowsError(try f.seal(keys: [], credentials: bad), why)
        }

        // The target refuses what a signer shouldn't have sealed.
        let handoff = try f.seal(keys: [])
        func opened(_ credentials: RemoteCredentialKeySet?) throws -> RemoteManagerAuthority {
            let payload = RemoteManagerHandoff.Payload(keys: [], custody: [], credentials: credentials)
            return try handoff.open(log: f.log, identity: f.identity) { _, _, _, _ in Data(try RemoteEnrollmentCoding.json(payload).utf8) }
        }
        XCTAssertEqual(try opened(most).credentials, most)
        XCTAssertThrowsError(try opened(tooMany)) { XCTAssertEqual($0 as? RemoteDeviceEnrollmentError, .invalidMessage) }
    }

    // MARK: A phone restored from the Recovery Kit

    /// Its Kit opened the current keys: that alone makes it ready, with no other manager's copy, even after it removes
    /// the lost manager.
    @MainActor
    func testAKitRestoredPhoneIsReadyFromTheKitsKeysAlone() throws {
        let f = try HandoffFixture()
        try f.backUp(f.accountKey)
        let kit = RemoteKitManagerAuthority(keys: [f.accountKey])
        XCTAssertEqual(kit.readiness(in: f.log, identity: f.identity), .ready(keys: [f.accountKey]))
        let relaunched = try PropertyListDecoder().decode(RemoteKitManagerAuthority.self, from: PropertyListEncoder().encode(kit))
        XCTAssertEqual(relaunched, kit)
        try f.append(["action": "remove", "device_id": "manager-a"], signer: "phone-ios", keys: f.phoneKeys)
        XCTAssertEqual(kit.readiness(in: f.log, identity: f.identity), .ready(keys: [f.accountKey]))
        let fresh = try HandoffFixture()
        XCTAssertEqual(RemoteKitManagerAuthority(keys: []).readiness(in: fresh.log, identity: fresh.identity), .ready(keys: []))
    }

    @MainActor
    func testKitKeysWithoutEveryCurrentKidOrForAnotherIdentityAreStale() throws {
        let f = try HandoffFixture()
        try f.backUp(f.accountKey)
        let kit = RemoteKitManagerAuthority(keys: [f.accountKey])
        let other = RemoteDevicePublicIdentity(deviceID: "phone-ios", authKey: f.identity.authKey,
            encryptionKey: PublicKeyData(alg: .x25519, raw: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation))
        XCTAssertEqual(kit.readiness(in: f.log, identity: other), .stale)
        let mislabelled = RemoteKitManagerAuthority(keys: [AccountKey(kid: f.accountKey.kid, k: Data(repeating: 1, count: 32))])
        XCTAssertEqual(mislabelled.readiness(in: f.log, identity: f.identity), .stale)
        let next = HandoffFixture.key(0x66)
        try f.backUp(next, f.accountKey, version: 2)
        XCTAssertEqual(kit.readiness(in: f.log, identity: f.identity), .stale)
        XCTAssertEqual(kit.readiness(in: f.log, identity: f.identity, held: [next]), .ready(keys: [next, f.accountKey]))
    }

    @MainActor
    func testReadyFromAnySource() throws {
        let f = try HandoffFixture()
        let ready = RemoteManagerReadiness.ready(keys: [f.accountKey])
        XCTAssertNil(RemoteManagerReadiness.best([nil, nil]))
        XCTAssertEqual(RemoteManagerReadiness.best([.stale, nil]), .stale)
        XCTAssertEqual(RemoteManagerReadiness.best([.stale, ready]), ready)
        XCTAssertEqual(RemoteManagerReadiness.best([nil, ready]), ready)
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
