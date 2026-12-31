import AstationRemote
import AtemClient
import CryptoKit
import Security
import XCTest
@testable import Menubar

final class TestAtemStorage: AtemIdentityStorage {
    var data: Data?
    var failRead = false
    var failWrite = false
    var writes = 0
    var reads = 0

    func read() throws -> Data? {
        reads += 1
        if failRead { throw AtemIdentityError.keychain(errSecInteractionNotAllowed) }
        return data
    }

    func write(_ data: Data, creating: Bool) throws {
        if failWrite { throw AtemIdentityError.keychain(errSecNotAvailable) }
        if creating && self.data != nil { throw AtemIdentityError.keychain(errSecDuplicateItem) }
        if !creating && self.data == nil { throw AtemIdentityError.keychain(errSecItemNotFound) }
        self.data = data
        writes += 1
    }
}

final class TestAtemCryptography: AtemIdentityCryptography {
    let signing: P256.Signing.PrivateKey
    let encryption: Curve25519.KeyAgreement.PrivateKey
    var failSign = false
    var creates = 0
    var signingCalls = 0
    var noninteractiveSigningCalls = 0
    var refuseNoninteractive = false
    var afterNoninteractiveSign: (() -> Void)?

    init(signing: P256.Signing.PrivateKey = P256.Signing.PrivateKey(),
         encryption: Curve25519.KeyAgreement.PrivateKey = Curve25519.KeyAgreement.PrivateKey()) {
        self.signing = signing
        self.encryption = encryption
    }

    func create() throws -> AtemIdentityMaterial {
        creates += 1
        return AtemIdentityMaterial(
            signingKey: signing.rawRepresentation, sealingKey: Data([1]), sealingPublicKey: Data([2]),
            sealedEncryptionKey: Data([3]), encryptionPublicKey: encryption.publicKey.rawRepresentation,
            recoverySecret: Data(repeating: 0x12, count: 32)
        )
    }

    func signingPublicKey(_ material: AtemIdentityMaterial) throws -> Data {
        try P256.Signing.PrivateKey(rawRepresentation: material.signingKey).publicKey.x963Representation
    }

    func signingPublicKeyWithoutInteraction(_ material: AtemIdentityMaterial) throws -> Data {
        if refuseNoninteractive { throw AtemIdentityError.keychain(errSecInteractionNotAllowed) }
        return try signingPublicKey(material)
    }

    func signWithoutInteraction(_ message: Data, material: AtemIdentityMaterial) throws -> Data {
        noninteractiveSigningCalls += 1
        if refuseNoninteractive { throw AtemIdentityError.keychain(errSecInteractionNotAllowed) }
        let signature = try AtemE2ECrypto.normalizedP256Signature(
            P256.Signing.PrivateKey(rawRepresentation: material.signingKey).signature(for: message).rawRepresentation)
        afterNoninteractiveSign?()
        return signature
    }

    func validate(_ material: AtemIdentityMaterial) throws {
        _ = try signingPublicKey(material)
        guard material.encryptionPublicKey.count == 32 else { throw AtemIdentityError.invalidStoredIdentity }
    }

    func sign(_ message: Data, material: AtemIdentityMaterial) throws -> Data {
        signingCalls += 1
        if failSign { throw AtemIdentityError.keychain(errSecAuthFailed) }
        return try AtemE2ECrypto.normalizedP256Signature(P256.Signing.PrivateKey(rawRepresentation: material.signingKey).signature(for: message).rawRepresentation)
    }

    func managerSharedSecret(peer: Data, material: AtemIdentityMaterial) throws -> Data {
        let publicKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peer)
        return try encryption.sharedSecretFromKeyAgreement(with: publicKey).withUnsafeBytes { Data($0) }
    }

    func openCustody(enc: Data, ct: Data, info: Data, aad: Data, material: AtemIdentityMaterial) throws -> Data {
        do {
            var recipient = try HPKE.Recipient(privateKey: encryption, ciphersuite: .Curve25519_SHA256_ChachaPoly,
                info: info, encapsulatedKey: enc)
            return try recipient.open(ct, authenticating: aad)
        } catch { throw ProviderError.OpenFailed }
    }
}

func atemStatementFields(_ signed: AtemSignedWire) -> [Data] {
    var bytes = Array(signed.statement)
    var fields: [Data] = []
    while bytes.count >= 4 {
        let length = bytes.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        bytes.removeFirst(4)
        guard length <= bytes.count else { return [] }
        fields.append(Data(bytes.prefix(length)))
        bytes.removeFirst(length)
    }
    return bytes.isEmpty ? fields : []
}

final class AtemE2EIdentityTests: XCTestCase {
    func testMembershipKeyProviderNeverCreatesAMissingIdentityDuringPublicKeyValidation() throws {
        let storage = TestAtemStorage(), crypto = TestAtemCryptography()
        let identity = AtemE2EIdentity(storage: storage, crypto: crypto)
        let provider = AstationMembershipKeyProvider(identity: identity, keyID: "manager", publicKey: Data())
        XCTAssertThrowsError(try provider.publicKey(keyId: "manager"))
        XCTAssertNil(storage.data)
        XCTAssertEqual(storage.writes, 0)
        XCTAssertEqual(crypto.creates, 0)
    }

    private func rethrowStorageError(_ error: Error) throws -> Never {
        if let identityError = error as? AtemIdentityError,
           case .keychain(errSecMissingEntitlement) = identityError,
           ProcessInfo.processInfo.environment["ASTATION_REQUIRE_KEYCHAIN_TESTS"] != "1" {
            throw XCTSkip("Requires a provisioned host: bash scripts/verify-local-signing.sh PERSONAL_TEAM_ID")
        }
        throw error
    }

    private let account = "acct-1"
    private let deviceId = "dev-1"
    private let device = Curve25519.KeyAgreement.PrivateKey()
    private let key = AccountDataKey(kid: "0123abcd", key: Data(repeating: 0x99, count: 32))
    private var reveal: AtemVerifyReveal {
        AtemVerifyReveal(
            devicePub: device.publicKey.rawRepresentation,
            deviceSignPub: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation,
            unlockAuthPub: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation,
            nonce: Data(repeating: 4, count: 32)
        )
    }

    private func identity(_ storage: TestAtemStorage, _ crypto: TestAtemCryptography) -> AtemE2EIdentity {
        AtemE2EIdentity(storage: storage, crypto: crypto)
    }

    private func prepare(_ identity: AtemE2EIdentity) throws -> AtemVerifyKeys {
        let keys = try identity.verificationKeys(nonce: Data(repeating: 8, count: 32))
        try identity.markRecoverySaved(signingPublicKey: keys.signPub)
        return keys
    }

    func testIdentityReloadKeepsKeysRecoveryAndPins() throws {
        let storage = TestAtemStorage(), crypto = TestAtemCryptography()
        let first = identity(storage, crypto)
        let keys = try prepare(first)
        let ceremony = reveal
        let response = try first.completeVerification(
            account: account, deviceId: deviceId, reveal: ceremony,
            transcript: Data(repeating: 9, count: 32), expectedSigningKey: keys.signPub, keys: nil
        )
        let second = identity(storage, crypto)
        XCTAssertEqual(try second.verificationKeys(nonce: keys.nonce), keys)
        XCTAssertTrue(try second.recoveryIsSaved())
        XCTAssertTrue(try second.isVerified(account: account, deviceId: deviceId))
        XCTAssertEqual(crypto.creates, 1)
        XCTAssertTrue(AtemE2ECrypto.verifyP256Signature(response.deviceVerified.signature,
            message: response.deviceVerified.statement, publicKey: keys.signPub))
        XCTAssertEqual(atemStatementFields(response.deviceVerified)[7], Data(repeating: 9, count: 32))
    }

    func testDenyAndRevokeDropsTheHostsVerification() throws {
        let storage = TestAtemStorage(), crypto = TestAtemCryptography()
        let id = identity(storage, crypto)
        let keys = try prepare(id)
        _ = try id.completeVerification(account: account, deviceId: deviceId, reveal: reveal,
            transcript: Data(repeating: 9, count: 32), expectedSigningKey: keys.signPub, keys: nil)
        let before = storage.data
        try id.revokeDevice(account: "other", deviceId: deviceId)
        XCTAssertEqual(storage.data, before, "another account's revocation leaves the pin")
        try id.revokeDevice(account: account, deviceId: deviceId)
        XCTAssertFalse(try id.isVerified(account: account, deviceId: deviceId))
        XCTAssertFalse(try identity(storage, crypto).isVerified(account: account, deviceId: deviceId))
        let after = storage.data
        try id.revokeDevice(account: account, deviceId: deviceId)
        XCTAssertEqual(storage.data, after)
    }

    func testOneReadAnswersManyQuestionsAndAChangeCountsAtOnce() throws {
        let storage = TestAtemStorage(), crypto = TestAtemCryptography()
        let id = AtemE2EIdentity(storage: storage, crypto: crypto, remembers: 3_600)
        let keys = try prepare(id)
        XCTAssertFalse(try id.isVerified(account: account, deviceId: deviceId))
        _ = try id.completeVerification(account: account, deviceId: deviceId, reveal: reveal,
            transcript: Data(repeating: 9, count: 32), expectedSigningKey: keys.signPub, keys: nil)
        XCTAssertTrue(try id.isVerified(account: account, deviceId: deviceId), "a host paired just now")
        let before = storage.reads
        for _ in 0..<100 {
            XCTAssertTrue(try id.isVerified(account: account, deviceId: deviceId))
            XCTAssertFalse(try id.isVerified(account: "other", deviceId: deviceId))
        }
        XCTAssertEqual(storage.reads, before)
        try id.revokeDevice(account: account, deviceId: deviceId)
        XCTAssertFalse(try id.isVerified(account: account, deviceId: deviceId), "a host removed just now")
    }

    func testAKeychainThatCannotBeReadIsAskedAgain() throws {
        let storage = TestAtemStorage()
        let id = AtemE2EIdentity(storage: storage, crypto: TestAtemCryptography(), remembers: 3_600)
        _ = try prepare(id)
        storage.failRead = true
        XCTAssertThrowsError(try id.isVerified(account: account, deviceId: deviceId))
        storage.failRead = false
        XCTAssertFalse(try id.isVerified(account: account, deviceId: deviceId))
    }

    func testAPinWithoutAListEntryIsKeptForAListedHostOnlyAndAMismatchedEntryIsRefused() throws {
        let storage = TestAtemStorage(), crypto = TestAtemCryptography()
        let id = identity(storage, crypto)
        let keys = try prepare(id)
        let listed = HostInfo(hostId: deviceId, hostTrustGen: 1,
            hostKey: PublicKeyData(alg: .ed25519, raw: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation), machine: nil)
        XCTAssertThrowsError(try id.completeVerification(account: account, deviceId: deviceId, reveal: reveal,
            transcript: Data(repeating: 9, count: 32), expectedSigningKey: keys.signPub, keys: nil, listed: listed),
            "the reveal's channel key isn't the listed one")
        XCTAssertFalse(try id.isVerified(account: account, deviceId: deviceId))
        _ = try id.completeVerification(account: account, deviceId: deviceId, reveal: reveal,
            transcript: Data(repeating: 9, count: 32), expectedSigningKey: keys.signPub, keys: nil)
        XCTAssertEqual(try id.hostPins(account: account).keys.sorted(), [deviceId])
        XCTAssertEqual(try id.hostPins(account: "other"), [:])
        XCTAssertFalse(try id.revokeDevice(account: account, deviceId: deviceId, keeping: listed), "its host is listed")
        XCTAssertTrue(try id.isVerified(account: account, deviceId: deviceId))
        XCTAssertTrue(try id.revokeDevice(account: account, deviceId: deviceId, keeping: nil))
        XCTAssertFalse(try id.isVerified(account: account, deviceId: deviceId))
        XCTAssertFalse(try id.revokeDevice(account: account, deviceId: deviceId))
    }

    func testARecordOfAnEarlierFormatIsRefusedAndKept() throws {
        let storage = TestAtemStorage(), crypto = TestAtemCryptography()
        _ = try prepare(identity(storage, crypto))
        var record = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(storage.data)) as? [String: Any])
        XCTAssertEqual(record["version"] as? Int, AtemE2EIdentity.storedVersion)
        record["version"] = AtemE2EIdentity.storedVersion - 1
        storage.data = try JSONSerialization.data(withJSONObject: record)
        let retained = storage.data, writes = storage.writes
        XCTAssertThrowsError(try identity(storage, crypto).verificationKeys(nonce: Data(repeating: 1, count: 32))) { error in
            guard case .invalidStoredIdentity? = error as? AtemIdentityError else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(storage.data, retained)
        XCTAssertEqual(storage.writes, writes)
    }

    func testNewerIdentityFormatReportsAnUpgradeBeforeReadingItsUnknownSchema() throws {
        let storage = TestAtemStorage(), crypto = TestAtemCryptography()
        // Future versions need not have the material layout this build expects.
        storage.data = Data("{\"version\":\(AtemE2EIdentity.storedVersion + 1),\"future_schema\":{}}".utf8)
        let retained = storage.data
        let identity = AtemE2EIdentity(storage: storage, crypto: crypto)
        XCTAssertThrowsError(try identity.verificationKeys(nonce: Data(repeating: 1, count: 32))) { error in
            guard case .newerStoredIdentity(let version)? = error as? AtemIdentityError else {
                return XCTFail("Expected a format upgrade error, received \(error)")
            }
            XCTAssertEqual(version, AtemE2EIdentity.storedVersion + 1)
            XCTAssertTrue(error.localizedDescription.contains("Update Astation"))
        }
        XCTAssertEqual(storage.data, retained)
        XCTAssertEqual(storage.writes, 0)
        XCTAssertEqual(crypto.creates, 0)
    }

    func testReverificationReplacesAllDeviceKeysDurably() throws {
        let storage = TestAtemStorage(), crypto = TestAtemCryptography()
        let id = identity(storage, crypto)
        let keys = try prepare(id)
        _ = try id.completeVerification(account: account, deviceId: deviceId, reveal: reveal,
            transcript: Data(repeating: 9, count: 32), expectedSigningKey: keys.signPub, keys: nil)
        let replacementReveal = AtemVerifyReveal(devicePub: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation,
            deviceSignPub: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation,
            unlockAuthPub: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation,
            nonce: Data(repeating: 5, count: 32))
        _ = try id.completeVerification(account: account, deviceId: deviceId, reveal: replacementReveal,
            transcript: Data(repeating: 10, count: 32), expectedSigningKey: keys.signPub, keys: nil)

        let reloaded = identity(storage, crypto)
        let pin = try XCTUnwrap(reloaded.hostPins(account: account)[deviceId])
        XCTAssertEqual(pin.devicePub, replacementReveal.devicePub)
        XCTAssertEqual(pin.deviceSignPub, replacementReveal.deviceSignPub)
        XCTAssertEqual(pin.unlockAuthPub, replacementReveal.unlockAuthPub)
        XCTAssertEqual(crypto.creates, 1)
    }

    func testReverificationFailurePreservesThePreviousDevice() throws {
        for failSigning in [true, false] {
            let storage = TestAtemStorage(), crypto = TestAtemCryptography()
            let id = identity(storage, crypto)
            let keys = try prepare(id)
            _ = try id.completeVerification(account: account, deviceId: deviceId, reveal: reveal,
                transcript: Data(repeating: 9, count: 32), expectedSigningKey: keys.signPub, keys: nil)
            let previousPin = try id.hostPins(account: account)[deviceId]
            let before = storage.data
            let replacementReveal = AtemVerifyReveal(devicePub: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation,
                deviceSignPub: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation,
                unlockAuthPub: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation,
                nonce: Data(repeating: 5, count: 32))
            crypto.failSign = failSigning
            storage.failWrite = !failSigning
            XCTAssertThrowsError(try id.completeVerification(account: account, deviceId: deviceId, reveal: replacementReveal,
                transcript: Data(repeating: 10, count: 32), expectedSigningKey: keys.signPub, keys: nil))
            XCTAssertEqual(storage.data, before)
            let reloaded = identity(storage, crypto)
            XCTAssertEqual(try reloaded.hostPins(account: account)[deviceId], previousPin)
        }
    }

    func testVerificationWithoutKeysHasNoItemsAndRequiresSavedRecovery() throws {
        let storage = TestAtemStorage(), crypto = TestAtemCryptography()
        let id = identity(storage, crypto)
        let keys = try id.verificationKeys(nonce: Data(repeating: 8, count: 32))
        XCTAssertThrowsError(try id.completeVerification(account: account, deviceId: deviceId, reveal: reveal, transcript: key.key, expectedSigningKey: keys.signPub, keys: nil))
        XCTAssertFalse(try id.isVerified(account: account, deviceId: deviceId))
        try id.markRecoverySaved(signingPublicKey: keys.signPub)
        let result = try id.completeVerification(account: account, deviceId: deviceId, reveal: reveal, transcript: key.key, expectedSigningKey: keys.signPub, keys: nil)
        XCTAssertTrue(result.grants.isEmpty)
        XCTAssertNil(result.accountState)
    }

    func testFailedSignatureAndPersistenceDoNotPin() throws {
        for failSigning in [true, false] {
            let storage = TestAtemStorage(), crypto = TestAtemCryptography()
            let id = identity(storage, crypto)
            let keys = try prepare(id)
            let before = storage.data
            crypto.failSign = failSigning
            storage.failWrite = !failSigning
            XCTAssertThrowsError(try id.completeVerification(account: account, deviceId: deviceId, reveal: reveal, transcript: key.key, expectedSigningKey: keys.signPub, keys: nil))
            XCTAssertEqual(storage.data, before)
            XCTAssertFalse(try id.isVerified(account: account, deviceId: deviceId))
        }
    }

    func testUnavailableAndCorruptStoredKeysNeverGenerateReplacements() throws {
        let storage = TestAtemStorage(), crypto = TestAtemCryptography()
        let id = identity(storage, crypto)
        _ = try prepare(id)
        let before = storage.data
        storage.failRead = true
        XCTAssertThrowsError(try id.verificationKeys(nonce: key.key))
        XCTAssertEqual(storage.data, before)
        storage.failRead = false
        storage.data = Data("corrupt".utf8)
        XCTAssertThrowsError(try id.verificationKeys(nonce: key.key))
        XCTAssertEqual(storage.data, Data("corrupt".utf8))
        XCTAssertEqual(crypto.creates, 1)
    }

    func testEpochOverflowAndIdentityChangeFailClosed() throws {
        let storage = TestAtemStorage(), crypto = TestAtemCryptography()
        let id = identity(storage, crypto)
        let keys = try prepare(id)
        XCTAssertThrowsError(try id.completeVerification(account: account, deviceId: deviceId, reveal: reveal, transcript: key.key, expectedSigningKey: Data(), keys: nil))
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(storage.data)) as? [String: Any])
        json["epoch"] = UInt64.max
        storage.data = try JSONSerialization.data(withJSONObject: json)
        let before = storage.data
        XCTAssertThrowsError(try id.completeVerification(account: account, deviceId: deviceId, reveal: reveal, transcript: key.key, expectedSigningKey: keys.signPub, keys: nil))
        XCTAssertEqual(storage.data, before)
    }

    /// The vector the Station (relay-server/src/scopes.rs), native-remote and Android assert too.
    func testRowsRequestsAreSignedRoutinelyAndNothingElseIs() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("native-remote/Tests/AstationRemoteTests/Fixtures/rows-request-v1.json")
        let v = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        func text(_ name: String) throws -> String { try XCTUnwrap(v[name] as? String) }
        let time = try XCTUnwrap(v["time"] as? UInt64)
        func input(path: String) throws -> Data {
            try RemoteRowsRequest.input(device: text("device_id"), genesis: text("genesis_hash"), method: text("method"),
                path: path, body: Data(text("body").utf8), time: time)
        }
        let message = try input(path: text("path"))
        XCTAssertEqual(message.map { String(format: "%02x", $0) }.joined(), try text("message"))

        let storage = TestAtemStorage(), crypto = TestAtemCryptography()
        let id = identity(storage, crypto)
        let key = try id.remotePublicKeys().signing
        var signature = Data()
        let headers = try RemoteRowsRequest.headers(device: text("device_id"), genesis: text("genesis_hash"),
            method: text("method"), path: text("path"), body: Data(text("body").utf8), time: time) {
                signature = try id.signRowsRequest($0, expectedPublicKey: key)
                return signature
            }
        let base64URL = signature.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        XCTAssertEqual(headers, ["Astation-Device-Time": "1798761600000", "Astation-Device-Signature": base64URL])
        XCTAssertEqual(signature, try AtemE2ECrypto.normalizedP256Signature(signature), "low S")
        XCTAssertTrue(try P256.Signing.PublicKey(x963Representation: key)
            .isValidSignature(P256.Signing.ECDSASignature(rawRepresentation: signature), for: message))

        let read = try RemoteCustodyRead.input(challenge: "c", device: text("device_id"), genesis: text("genesis_hash"), host: "host-a")
        XCTAssertThrowsError(try id.signRowsRequest(read, expectedPublicKey: key), "another label")
        XCTAssertThrowsError(try id.signCustodyRead(message, expectedPublicKey: key), "a custody read's signer takes no rows request")
        let room = 4096 - message.count
        XCTAssertNoThrow(try id.signRowsRequest(input(path: text("path") + String(repeating: "a", count: room)), expectedPublicKey: key))
        XCTAssertThrowsError(try id.signRowsRequest(input(path: text("path") + String(repeating: "a", count: room + 1)),
            expectedPublicKey: key), "oversized")
        XCTAssertThrowsError(try id.signRowsRequest(message, expectedPublicKey: Data(key.reversed())), "another identity's key")
        XCTAssertEqual(crypto.signingCalls, 2, "a refused input reaches no key")
    }

    /// `hostLock` gives access back, so it needs the owner's confirmation; `hostLockRoutine` never does.
    func testHostLockStatementsAreSignedAsTheCoreAsks() throws {
        let storage = TestAtemStorage(), crypto = TestAtemCryptography()
        let id = identity(storage, crypto)
        let key = try id.remotePublicKeys().signing
        func request(_ purpose: SigningPurpose, fresh: Bool, label: String = "atem-host-lock-v1", body: String? = nil) -> SignRequest {
            SignRequest(keyId: "mac", purpose: purpose, freshConfirmation: fresh, label: label, input: Data("lock".utf8), bodyJson: body)
        }
        func sign(_ request: SignRequest, confirmed: Bool, keyID: String = "mac", key: Data) throws {
            _ = try id.signHostLock(request, keyID: keyID, expectedPublicKey: key, confirmed: confirmed)
        }
        try sign(request(.hostLockRoutine, fresh: false), confirmed: false, key: key)
        try sign(request(.hostLock, fresh: true), confirmed: true, key: key)
        XCTAssertThrowsError(try sign(request(.hostLock, fresh: true), confirmed: false, key: key), "not confirmed")
        XCTAssertThrowsError(try sign(request(.hostLock, fresh: false), confirmed: true, key: key))
        XCTAssertThrowsError(try sign(request(.hostLockRoutine, fresh: true), confirmed: false, key: key))
        XCTAssertThrowsError(try sign(request(.unlockGrant, fresh: true), confirmed: true, key: key), "another purpose")
        XCTAssertThrowsError(try sign(request(.hostLock, fresh: true, label: "atem-unlock-grant-v2"), confirmed: true, key: key))
        XCTAssertThrowsError(try sign(request(.hostLock, fresh: true, body: "{}"), confirmed: true, key: key))
        XCTAssertThrowsError(try sign(request(.hostLock, fresh: true), confirmed: true, keyID: "other", key: key))
        XCTAssertThrowsError(try sign(request(.hostLock, fresh: true), confirmed: true, key: Data(key.reversed())), "another identity's key")
        XCTAssertEqual(crypto.signingCalls, 2, "a refused request reaches no key")

        let report = try RemoteCustodyRead.input(label: hostUnlockedLabel(), challenge: "c", device: "mac", genesis: "g", host: "host-a")
        XCTAssertNoThrow(try id.signCustodyRead(report, expectedPublicKey: key), "an unlock's report asks nobody")
        XCTAssertThrowsError(try id.signCustodyRead(Data("lock".utf8), expectedPublicKey: key))
    }

    /// Each command, and the switch, needs a confirmation of its own.
    func testACommandIsSignedOnlyWhenTheOwnerHasJustConfirmedIt() throws {
        let crypto = TestAtemCryptography(), id = identity(TestAtemStorage(), crypto), key = try id.remotePublicKeys().signing
        func request(_ purpose: SigningPurpose = .command, fresh: Bool = true, key: String = "mac", label: String = "atem-command-v1",
                     body: String? = nil) -> SignRequest {
            SignRequest(keyId: key, purpose: purpose, freshConfirmation: fresh, label: label, input: Data("command".utf8), bodyJson: body)
        }
        XCTAssertEqual(try id.signCommand(request(), keyID: "mac", expectedPublicKey: key, confirmed: true).count, 64)
        XCTAssertThrowsError(try id.signCommand(request(), keyID: "mac", expectedPublicKey: key, confirmed: false))
        XCTAssertThrowsError(try id.signCommand(request(), keyID: "mac", expectedPublicKey: Data(key.reversed()), confirmed: true), "another identity's key")
        for refused in [request(.channel), request(fresh: false), request(key: "other"), request(label: "atem-host-lock-v1"), request(body: "{}")] {
            XCTAssertThrowsError(try id.signCommand(refused, keyID: "mac", expectedPublicKey: key, confirmed: true), "\(refused)")
        }
        XCTAssertEqual(crypto.signingCalls, 1, "a refused request reaches no key")
    }

    /// With the screen locked this Mac's keys serve a host's automatic lock and unlock, and nothing else.
    func testALockedScreenLeavesOnlyAHostsAutomaticLockAndUnlock() throws {
        let crypto = TestAtemCryptography()
        var locked = false
        let id = AtemE2EIdentity(storage: TestAtemStorage(), crypto: crypto, screenLocked: { locked })
        let keys = try prepare(id), key = keys.signPub, approval = RemoteUnlockGrantApproval()
        func request(_ purpose: SigningPurpose, _ label: String, fresh: Bool = false, body: String? = nil) -> SignRequest {
            SignRequest(keyId: "mac", purpose: purpose, freshConfirmation: fresh, label: label, input: Data("input".utf8), bodyJson: body)
        }
        var channel = request(.channel, "atem-ch1-client-sig-v1")
        channel.input = signingInput(label: .channelClient, payload: Data(repeating: 7, count: 32))
        let read = try RemoteCustodyRead.input(challenge: "c", device: "mac", genesis: "g", host: "host-a")
        let report = try RemoteCustodyRead.input(label: hostUnlockedLabel(), challenge: "c", device: "mac", genesis: "g", host: "host-a")
        let rows = try RemoteRowsRequest.input(device: "mac", genesis: String(repeating: "a", count: 64), method: "GET",
            path: "/api/remote/v1/memory", body: Data(), time: 1)
        var sender = try HPKE.Sender(recipientKey: crypto.encryption.publicKey, ciphersuite: .Curve25519_SHA256_ChachaPoly, info: Data())
        let sealed = try sender.seal(Data([1])), enc = sender.encapsulatedKey
        let grant = request(.unlockGrant, "atem-unlock-grant-v2", fresh: true, body: "{}")

        let automatic: [(String, () throws -> Void)] = [
            ("read a host's copy", { _ = try id.signCustodyRead(read, expectedPublicKey: key) }),
            ("report an unlock", { _ = try id.signCustodyRead(report, expectedPublicKey: key) }),
            ("open a host's copy", { _ = try id.openCustody(enc: enc, ct: sealed, info: Data(), aad: Data(), expectedEncryptionKey: keys.encPub) }),
            ("an unlock's channel", { _ = try id.signChannel(channel, keyID: "mac", expectedPublicKey: key, forUnlock: true) }),
            ("an automatic grant", { _ = try id.signUnlockGrant(request(.unlockGrantRoutine, "atem-unlock-grant-v2", body: "{}"),
                approval: approval, expectedPublicKey: key) }),
            ("a lock nobody confirms", { _ = try id.signHostLock(request(.hostLockRoutine, "atem-host-lock-v1"), keyID: "mac",
                expectedPublicKey: key, confirmed: false) })
        ]
        let others: [(String, () throws -> Void)] = [
            ("any other channel", { _ = try id.signChannel(channel, keyID: "mac", expectedPublicKey: key) }),
            ("a grant the owner approved", {
                try approval.approve(grant)
                _ = try id.signUnlockGrant(grant, approval: approval, expectedPublicKey: key)
            }),
            ("a lock statement that gives access back", { _ = try id.signHostLock(request(.hostLock, "atem-host-lock-v1", fresh: true),
                keyID: "mac", expectedPublicKey: key, confirmed: true) }),
            ("a command", { _ = try id.signCommand(request(.command, "atem-command-v1", fresh: true), keyID: "mac", expectedPublicKey: key,
                confirmed: true) }),
            ("a credential", { _ = try id.signCredentialStatement(request(.credentialsRoutine, "atem-cred-row-v1"), keyID: "mac",
                expectedPublicKey: key) }),
            ("a memory row", { _ = try id.signRowsRequest(rows, expectedPublicKey: key) }),
            ("a host's verification", { _ = try id.completeVerification(account: self.account, deviceId: self.deviceId, reveal: self.reveal,
                transcript: self.key.key, expectedSigningKey: key, keys: nil) })
        ]
        for (name, use) in automatic + others { XCTAssertNoThrow(try use(), name) }
        locked = true
        for (name, use) in automatic { XCTAssertNoThrow(try use(), name) }
        let calls = crypto.signingCalls
        for (name, use) in others {
            XCTAssertThrowsError(try use(), name) {
                guard case .keychain(errSecInteractionNotAllowed)? = $0 as? AtemIdentityError else { return XCTFail("\(name): \($0)") }
            }
        }
        XCTAssertEqual(crypto.signingCalls, calls, "a refused use reaches no key")
    }

    func testKeychainAccessibilityAndAddOnlyCreation() throws {
        let account = "atem-e2e-test-" + UUID().uuidString
        let storage = AtemIdentityKeychainStorage(astationId: account)
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "build.agora.astation.atem-e2e-v1", kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true]
        defer { SecItemDelete(query as CFDictionary) }
        do { try storage.write(Data([1]), creating: true) }
        catch { try rethrowStorageError(error) }
        XCTAssertThrowsError(try storage.write(Data([2]), creating: true))
        XCTAssertEqual(try storage.read(), Data([1]))
        var attributesQuery = query
        attributesQuery[kSecReturnAttributes as String] = true
        var attributes: CFTypeRef?
        XCTAssertEqual(SecItemCopyMatching(attributesQuery as CFDictionary, &attributes), errSecSuccess)
        XCTAssertEqual((attributes as? [String: Any])?[kSecAttrAccessible as String] as? String, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        try storage.write(Data([3]), creating: false)
        XCTAssertEqual(try storage.read(), Data([3]))
    }

    func testRealProtectedIdentityReloadsRecoveryPinsAndEpochs() throws {
        guard SecureEnclave.isAvailable else { throw XCTSkip("Secure Enclave unavailable") }
        let astationId = "atem-e2e-test-" + UUID().uuidString
        let storage = AtemIdentityKeychainStorage(astationId: astationId)
        defer {
            SecItemDelete([kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "build.agora.astation.atem-e2e-v1",
                kSecAttrAccount as String: astationId, kSecUseDataProtectionKeychain as String: true] as CFDictionary)
        }
        let first = AtemE2EIdentity(storage: storage)
        let keys: AtemVerifyKeys
        do { keys = try first.verificationKeys(nonce: Data(repeating: 8, count: 32)) }
        catch { try rethrowStorageError(error) }
        try first.markRecoverySaved(signingPublicKey: keys.signPub)
        let response = try first.completeVerification(account: account, deviceId: deviceId,
            reveal: reveal, transcript: Data(repeating: 9, count: 32), expectedSigningKey: keys.signPub, keys: nil)
        let second = AtemE2EIdentity(storage: storage)
        XCTAssertEqual(try second.verificationKeys(nonce: keys.nonce), keys)
        XCTAssertTrue(try second.recoveryIsSaved())
        XCTAssertTrue(try second.isVerified(account: account, deviceId: deviceId))
        func storedEpoch() throws -> UInt64 {
            let record = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(storage.read())) as? [String: Any])
            return try XCTUnwrap(record["epoch"] as? NSNumber).uint64Value
        }
        let previousEpoch = try storedEpoch()
        let replacement = try second.completeVerification(account: account, deviceId: deviceId,
            reveal: reveal, transcript: Data(repeating: 9, count: 32), expectedSigningKey: keys.signPub, keys: nil)
        XCTAssertEqual(try storedEpoch(), previousEpoch + 1)
        for signed in [response.deviceVerified, replacement.deviceVerified] {
            XCTAssertTrue(AtemE2ECrypto.verifyP256Signature(signed.signature,
                message: signed.statement, publicKey: keys.signPub))
        }
    }

    func testRealSecureEnclaveMaterialSealsEncryptionKeyAndSigns() throws {
        guard SecureEnclave.isAvailable else { throw XCTSkip("Secure Enclave unavailable") }
        let crypto = AtemSecureEnclaveCryptography()
        let material: AtemIdentityMaterial
        do {
            material = try crypto.create()
        } catch let error as NSError where error.domain == NSOSStatusErrorDomain && error.code == Int(errSecInteractionNotAllowed) {
            throw XCTSkip("Unlock this Mac to test its Secure Enclave keys")
        }
        try crypto.validate(material)
        XCTAssertNotEqual(material.signingKey.count, 32)
        XCTAssertGreaterThan(material.sealedEncryptionKey.count, 32)
        XCTAssertEqual(material.recoverySecret.count, 32)
        let signature = try crypto.sign(key.key, material: material)
        XCTAssertTrue(AtemE2ECrypto.verifyP256Signature(signature, message: key.key, publicKey: try crypto.signingPublicKey(material)))
    }
}
