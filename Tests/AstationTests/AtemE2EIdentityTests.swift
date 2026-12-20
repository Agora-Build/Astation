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

    func read() throws -> Data? {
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

    func openProjectReport(_ report: AtemSealedWire, info: Data, material: AtemIdentityMaterial) throws -> Data {
        var recipient = try HPKE.Recipient(privateKey: encryption, ciphersuite: .Curve25519_SHA256_ChachaPoly,
            info: info, encapsulatedKey: report.encappedKey)
        return try recipient.open(report.ciphertext, authenticating: Data())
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
            transcript: Data(repeating: 9, count: 32), expectedSigningKey: keys.signPub, key: key
        )
        let second = identity(storage, crypto)
        XCTAssertEqual(try second.verificationKeys(nonce: keys.nonce), keys)
        XCTAssertTrue(try second.recoveryIsSaved())
        XCTAssertTrue(try second.isVerified(account: account, deviceId: deviceId))
        XCTAssertEqual(crypto.creates, 1)
        for signed in [response.deviceVerified, response.accountState, response.grants[0].signed] {
            XCTAssertTrue(AtemE2ECrypto.verifyP256Signature(signed.signature, message: signed.statement, publicKey: keys.signPub))
        }
        XCTAssertEqual(atemStatementFields(response.deviceVerified)[7], Data(repeating: 9, count: 32))
        let certificateEpoch = atemStatementFields(response.deviceVerified)[8].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        let stateEpoch = atemStatementFields(response.accountState)[5].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        XCTAssertEqual(stateEpoch, certificateEpoch + 1)
        let next = try second.signedState(account: account, key: key)
        XCTAssertGreaterThan(atemStatementFields(next)[5].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }, stateEpoch)
    }

    func testGrantedKeyOpensAndBindsAllGrantMetadata() throws {
        let id = identity(TestAtemStorage(), TestAtemCryptography())
        let keys = try prepare(id)
        let result = try id.completeVerification(
            account: account, deviceId: deviceId, reveal: reveal,
            transcript: Data(repeating: 9, count: 32), expectedSigningKey: keys.signPub, key: key
        )
        let grant = try XCTUnwrap(result.grants.first)
        var recipient = try HPKE.Recipient(
            privateKey: device, ciphersuite: .Curve25519_SHA256_ChachaPoly,
            info: AtemStatements.grantInfo(account: account, deviceId: deviceId, devicePub: device.publicKey.rawRepresentation, kid: key.kid),
            encapsulatedKey: grant.encappedKey
        )
        XCTAssertEqual(try recipient.open(grant.ciphertext, authenticating: Data()), key.key)
        XCTAssertEqual(atemStatementFields(grant.signed).last, try AtemE2ECrypto.sealedKeyDigest(AtemHPKESealedKey(encapsulatedKey: grant.encappedKey, ciphertext: grant.ciphertext)))
        XCTAssertNoThrow(try id.keyGrant(account: account, deviceId: deviceId, publicKey: device.publicKey.rawRepresentation, key: key))
        XCTAssertThrowsError(try id.keyGrant(account: account, deviceId: "other", publicKey: device.publicKey.rawRepresentation, key: key))
        XCTAssertThrowsError(try id.keyGrant(account: "other", deviceId: deviceId, publicKey: device.publicKey.rawRepresentation, key: key))
        XCTAssertThrowsError(try id.keyGrant(account: account, deviceId: deviceId, publicKey: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation, key: key))
        XCTAssertThrowsError(try id.keyGrant(account: account, deviceId: deviceId, publicKey: device.publicKey.rawRepresentation, key: AccountDataKey(kid: "aaaaaaaa", key: key.key)))
    }

    func testDenyAndRevokeDropsTheHostsVerificationAndItsKeyGrants() throws {
        let storage = TestAtemStorage(), crypto = TestAtemCryptography()
        let id = identity(storage, crypto)
        let keys = try prepare(id)
        _ = try id.completeVerification(account: account, deviceId: deviceId, reveal: reveal,
            transcript: Data(repeating: 9, count: 32), expectedSigningKey: keys.signPub, key: key)
        let before = storage.data
        try id.revokeDevice(account: "other", deviceId: deviceId)
        XCTAssertEqual(storage.data, before, "another account's revocation leaves the pin")
        try id.revokeDevice(account: account, deviceId: deviceId)
        XCTAssertFalse(try id.isVerified(account: account, deviceId: deviceId))
        XCTAssertThrowsError(try id.keyGrant(account: account, deviceId: deviceId, publicKey: device.publicKey.rawRepresentation, key: key))
        XCTAssertFalse(try identity(storage, crypto).isVerified(account: account, deviceId: deviceId))
        let after = storage.data
        try id.revokeDevice(account: account, deviceId: deviceId)
        XCTAssertEqual(storage.data, after)
    }

    func testAPinWithoutAListEntryIsKeptForAListedHostOnlyAndAMismatchedEntryIsRefused() throws {
        let storage = TestAtemStorage(), crypto = TestAtemCryptography()
        let id = identity(storage, crypto)
        let keys = try prepare(id)
        let listed = HostInfo(hostId: deviceId, hostTrustGen: 1,
            hostKey: PublicKeyData(alg: .ed25519, raw: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation))
        XCTAssertThrowsError(try id.completeVerification(account: account, deviceId: deviceId, reveal: reveal,
            transcript: Data(repeating: 9, count: 32), expectedSigningKey: keys.signPub, key: key, listed: listed),
            "the reveal's channel key isn't the listed one")
        XCTAssertFalse(try id.isVerified(account: account, deviceId: deviceId))
        _ = try id.completeVerification(account: account, deviceId: deviceId, reveal: reveal,
            transcript: Data(repeating: 9, count: 32), expectedSigningKey: keys.signPub, key: key)
        XCTAssertEqual(try id.hostPins(account: account).keys.sorted(), [deviceId])
        XCTAssertEqual(try id.hostPins(account: "other"), [:])
        XCTAssertFalse(try id.revokeDevice(account: account, deviceId: deviceId, keeping: listed), "its host is listed")
        XCTAssertTrue(try id.isVerified(account: account, deviceId: deviceId))
        XCTAssertTrue(try id.revokeDevice(account: account, deviceId: deviceId, keeping: nil))
        XCTAssertFalse(try id.isVerified(account: account, deviceId: deviceId))
        XCTAssertFalse(try id.revokeDevice(account: account, deviceId: deviceId))
    }

    /// A record a build with v1 escrow wrote still holds `storageKeys`: it loads without a write, and the next save
    /// leaves the field out.
    func testARecordWithTheRetiredStorageKeysFieldLoadsAndAFormatOneRecordStillReads() throws {
        let storage = TestAtemStorage(), crypto = TestAtemCryptography()
        let id = identity(storage, crypto)
        let keys = try prepare(id)
        _ = try id.completeVerification(account: account, deviceId: deviceId, reveal: reveal,
            transcript: Data(repeating: 9, count: 32), expectedSigningKey: keys.signPub, key: key)
        let current = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(storage.data)) as? [String: Any])
        XCTAssertEqual(current["version"] as? Int, 3)
        XCTAssertNil(current["storageKeys"])
        var stepOne = current
        stepOne["version"] = 1
        stepOne.removeValue(forKey: "deviceVerificationEpochs")
        stepOne.removeValue(forKey: "migrations")
        var escrowed = current
        escrowed["storageKeys"] = ["retired": ["acked": [], "unreadable": true]]

        storage.data = try JSONSerialization.data(withJSONObject: escrowed)
        let writes = storage.writes
        let loaded = identity(storage, crypto)
        XCTAssertTrue(try loaded.isVerified(account: account, deviceId: deviceId))
        XCTAssertEqual(try loaded.verificationKeys(nonce: keys.nonce), keys)
        XCTAssertEqual(storage.writes, writes, "loading writes nothing")
        _ = try loaded.signedState(account: account, key: key)
        let resaved = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(storage.data)) as? [String: Any])
        XCTAssertNil(resaved["storageKeys"])

        storage.data = try JSONSerialization.data(withJSONObject: stepOne)
        let reloaded = identity(storage, crypto)
        XCTAssertEqual(try reloaded.verificationKeys(nonce: keys.nonce), keys)
        XCTAssertTrue(try reloaded.isVerified(account: account, deviceId: deviceId))
        _ = try reloaded.signedState(account: account, key: key)
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(storage.data)) as? [String: Any])
        XCTAssertEqual(saved["version"] as? Int, 3)
        XCTAssertEqual(crypto.creates, 1)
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

    func testReverificationReplacesAllDeviceKeysDurablyAndGrantsOnlyToTheNewKey() throws {
        let storage = TestAtemStorage(), crypto = TestAtemCryptography()
        let id = identity(storage, crypto)
        let keys = try prepare(id)
        _ = try id.completeVerification(account: account, deviceId: deviceId, reveal: reveal,
            transcript: Data(repeating: 9, count: 32), expectedSigningKey: keys.signPub, key: key)
        let previousState = try XCTUnwrap(id.state(account: account))
        let replacement = Curve25519.KeyAgreement.PrivateKey()
        let replacementReveal = AtemVerifyReveal(devicePub: replacement.publicKey.rawRepresentation,
            deviceSignPub: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation,
            unlockAuthPub: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation,
            nonce: Data(repeating: 5, count: 32))
        let result = try id.completeVerification(account: account, deviceId: deviceId, reveal: replacementReveal,
            transcript: Data(repeating: 10, count: 32), expectedSigningKey: keys.signPub, key: key)

        let reloaded = identity(storage, crypto)
        let pin = try XCTUnwrap(reloaded.credentialProjectPin(account: account, deviceId: deviceId))
        XCTAssertEqual(pin.devicePub, replacementReveal.devicePub)
        XCTAssertEqual(pin.deviceSignPub, replacementReveal.deviceSignPub)
        XCTAssertEqual(pin.unlockAuthPub, replacementReveal.unlockAuthPub)
        XCTAssertGreaterThan(try XCTUnwrap(reloaded.state(account: account)).epoch, previousState.epoch)
        XCTAssertThrowsError(try reloaded.keyGrant(account: account, deviceId: deviceId,
            publicKey: device.publicKey.rawRepresentation, key: key))
        let laterGrant = try reloaded.keyGrant(account: account, deviceId: deviceId,
            publicKey: replacementReveal.devicePub, key: key)
        let verificationGrant = try XCTUnwrap(result.grants.first)
        let info = try AtemStatements.grantInfo(account: account, deviceId: deviceId,
            devicePub: replacementReveal.devicePub, kid: key.kid)
        for grant in [verificationGrant, laterGrant] {
            var recipient = try HPKE.Recipient(privateKey: replacement, ciphersuite: .Curve25519_SHA256_ChachaPoly,
                info: info, encapsulatedKey: grant.encappedKey)
            XCTAssertEqual(try recipient.open(grant.ciphertext, authenticating: Data()), key.key)
            var oldRecipient = try HPKE.Recipient(privateKey: device, ciphersuite: .Curve25519_SHA256_ChachaPoly,
                info: info, encapsulatedKey: grant.encappedKey)
            XCTAssertThrowsError(try oldRecipient.open(grant.ciphertext, authenticating: Data()))
            XCTAssertTrue(AtemE2ECrypto.verifyP256Signature(grant.signed.signature,
                message: grant.signed.statement, publicKey: keys.signPub))
        }
        XCTAssertEqual(crypto.creates, 1)
    }

    func testReverificationFailurePreservesThePreviousDeviceAndAccountState() throws {
        for failSigning in [true, false] {
            let storage = TestAtemStorage(), crypto = TestAtemCryptography()
            let id = identity(storage, crypto)
            let keys = try prepare(id)
            _ = try id.completeVerification(account: account, deviceId: deviceId, reveal: reveal,
                transcript: Data(repeating: 9, count: 32), expectedSigningKey: keys.signPub, key: key)
            let previousPin = try id.credentialProjectPin(account: account, deviceId: deviceId)
            let previousState = try id.state(account: account)
            let before = storage.data
            let replacementReveal = AtemVerifyReveal(devicePub: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation,
                deviceSignPub: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation,
                unlockAuthPub: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation,
                nonce: Data(repeating: 5, count: 32))
            crypto.failSign = failSigning
            storage.failWrite = !failSigning
            XCTAssertThrowsError(try id.completeVerification(account: account, deviceId: deviceId, reveal: replacementReveal,
                transcript: Data(repeating: 10, count: 32), expectedSigningKey: keys.signPub, key: key))
            XCTAssertEqual(storage.data, before)
            let reloaded = identity(storage, crypto)
            XCTAssertEqual(try reloaded.credentialProjectPin(account: account, deviceId: deviceId), previousPin)
            XCTAssertEqual(try reloaded.state(account: account), previousState)
        }
    }

    func testPlainAccountVerificationHasNoGrantAndRequiresSavedRecovery() throws {
        let storage = TestAtemStorage(), crypto = TestAtemCryptography()
        let id = identity(storage, crypto)
        let keys = try id.verificationKeys(nonce: Data(repeating: 8, count: 32))
        XCTAssertThrowsError(try id.completeVerification(account: account, deviceId: deviceId, reveal: reveal, transcript: key.key, expectedSigningKey: keys.signPub, key: nil))
        XCTAssertFalse(try id.isVerified(account: account, deviceId: deviceId))
        try id.markRecoverySaved(signingPublicKey: keys.signPub)
        let result = try id.completeVerification(account: account, deviceId: deviceId, reveal: reveal, transcript: key.key, expectedSigningKey: keys.signPub, key: nil)
        XCTAssertTrue(result.grants.isEmpty)
        XCTAssertEqual(atemStatementFields(result.accountState)[3], Data("off".utf8))
    }

    func testVerificationKeepsBackedUpKeyPrivateWhenAccountEncryptionIsOff() throws {
        let id = identity(TestAtemStorage(), TestAtemCryptography())
        let keys = try prepare(id)
        try id.initializeEncryptionOff(account: account)

        let result = try id.completeVerification(account: account, deviceId: deviceId, reveal: reveal,
            transcript: Data(repeating: 9, count: 32), expectedSigningKey: keys.signPub, key: key)

        XCTAssertTrue(try id.isVerified(account: account, deviceId: deviceId))
        XCTAssertEqual(atemStatementFields(result.accountState)[3], Data("off".utf8))
        XCTAssertEqual(atemStatementFields(result.accountState)[4], Data())
        XCTAssertTrue(result.grants.isEmpty)
    }

    func testFailedSignatureAndPersistenceDoNotPinOrAdvanceTheAccount() throws {
        for failSigning in [true, false] {
            let storage = TestAtemStorage(), crypto = TestAtemCryptography()
            let id = identity(storage, crypto)
            let keys = try prepare(id)
            let before = storage.data
            crypto.failSign = failSigning
            storage.failWrite = !failSigning
            XCTAssertThrowsError(try id.completeVerification(account: account, deviceId: deviceId, reveal: reveal, transcript: key.key, expectedSigningKey: keys.signPub, key: key))
            XCTAssertEqual(storage.data, before)
            XCTAssertFalse(try id.isVerified(account: account, deviceId: deviceId))
            XCTAssertNil(try id.state(account: account))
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

    func testModeChangeRequiresSuccessfulSigningAndKeepsTheOldStateOnFailure() throws {
        let storage = TestAtemStorage(), crypto = TestAtemCryptography()
        let id = identity(storage, crypto)
        try id.setState(account: account, mode: "enabling", kid: key.kid)
        let before = storage.data
        crypto.failSign = true
        XCTAssertThrowsError(try id.setState(account: account, mode: "disabling", kid: key.kid))
        XCTAssertEqual(storage.data, before)
        XCTAssertEqual(try id.state(account: account)?.mode, "enabling")
        let untrusted = RelayEncryptionState(dataAccount: account, mode: "off", kid: nil,
            enabledAt: nil, updatedAt: 0, plaintextFields: 0, ciphertextFields: 0, obsoleteFields: 0)
        let local = try XCTUnwrap(id.state(account: account))
        XCTAssertEqual(untrusted.withEncryptionState(local).mode, "enabling")
        XCTAssertEqual(untrusted.withEncryptionState(local).kid, key.kid)
    }

    func testEpochOverflowAndIdentityChangeFailClosed() throws {
        let storage = TestAtemStorage(), crypto = TestAtemCryptography()
        let id = identity(storage, crypto)
        let keys = try prepare(id)
        XCTAssertThrowsError(try id.completeVerification(account: account, deviceId: deviceId, reveal: reveal, transcript: key.key, expectedSigningKey: Data(), key: key))
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(storage.data)) as? [String: Any])
        json["epoch"] = UInt64.max
        storage.data = try JSONSerialization.data(withJSONObject: json)
        let before = storage.data
        XCTAssertThrowsError(try id.completeVerification(account: account, deviceId: deviceId, reveal: reveal, transcript: key.key, expectedSigningKey: keys.signPub, key: key))
        XCTAssertEqual(storage.data, before)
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
        XCTAssertEqual((attributes as? [String: Any])?[kSecAttrAccessible as String] as? String, kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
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
            reveal: reveal, transcript: Data(repeating: 9, count: 32), expectedSigningKey: keys.signPub, key: key)
        let second = AtemE2EIdentity(storage: storage)
        XCTAssertEqual(try second.verificationKeys(nonce: keys.nonce), keys)
        XCTAssertTrue(try second.recoveryIsSaved())
        XCTAssertTrue(try second.isVerified(account: account, deviceId: deviceId))
        XCTAssertEqual(try second.state(account: account)?.mode, "enabling")
        func storedEpoch() throws -> UInt64 {
            let record = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(storage.read())) as? [String: Any])
            return try XCTUnwrap(record["epoch"] as? NSNumber).uint64Value
        }
        let previousEpoch = try storedEpoch()
        let grant = try second.keyGrant(account: account, deviceId: deviceId,
            publicKey: device.publicKey.rawRepresentation, key: key)
        XCTAssertEqual(try storedEpoch(), previousEpoch + 1)
        for signed in [response.deviceVerified, response.accountState, grant.signed] {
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
            throw XCTSkip("Unlock this Mac to test WhenUnlocked Secure Enclave keys")
        }
        try crypto.validate(material)
        XCTAssertNotEqual(material.signingKey.count, 32)
        XCTAssertGreaterThan(material.sealedEncryptionKey.count, 32)
        XCTAssertEqual(material.recoverySecret.count, 32)
        let signature = try crypto.sign(key.key, material: material)
        XCTAssertTrue(AtemE2ECrypto.verifyP256Signature(signature, message: key.key, publicKey: try crypto.signingPublicKey(material)))
    }

    func testRealProtectedMigrationJournalRecoversAndCommitsOnceAfterIdentityReload() throws {
        guard SecureEnclave.isAvailable else { throw XCTSkip("Secure Enclave unavailable") }
        let account = "atem-migration-test-" + UUID().uuidString
        let storage = AtemIdentityKeychainStorage(astationId: account)
        defer {
            SecItemDelete([kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "build.agora.astation.atem-e2e-v1",
                kSecAttrAccount as String: account, kSecUseDataProtectionKeychain as String: true] as CFDictionary)
        }
        let first = AtemE2EIdentity(storage: storage)
        let keys: AtemVerifyKeys
        do { keys = try first.verificationKeys(nonce: Data(repeating: 8, count: 32)) }
        catch { try rethrowStorageError(error) }
        try first.markRecoverySaved(signingPublicKey: keys.signPub)
        let signing = Curve25519.Signing.PrivateKey()
        _ = try first.completeVerification(account: account, deviceId: deviceId, reveal: AtemVerifyReveal(
            devicePub: device.publicKey.rawRepresentation, deviceSignPub: signing.publicKey.rawRepresentation,
            unlockAuthPub: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation, nonce: Data(repeating: 4, count: 32)),
            transcript: Data(repeating: 9, count: 32), expectedSigningKey: keys.signPub, key: key)
        let epoch = try XCTUnwrap(first.state(account: account)).epoch
        let fields = [Data("atem-migration-complete-v1".utf8), Data(account.utf8), AtemStatements.number(1),
            Data(deviceId.utf8), Data("on".utf8), Data(key.kid.utf8), AtemStatements.number(epoch),
            AtemStatements.number(7), AtemStatements.number(0)]
        let proofKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: key.key),
            salt: Data(), info: Data("atem-migration-proof-v1".utf8), outputByteCount: 32)
        let proof = Data(HMAC<SHA256>.authenticationCode(for: try AtemE2ECrypto.encode(fields), using: proofKey))
        let statement = try AtemE2ECrypto.encode(fields + [proof])
        let report = AtemSignedWire(statement: statement, signature: try signing.signature(for: statement))
        let route = AtemVerificationRoute(clientId: "disconnected-client", connectionId: "original-generation",
            deviceId: deviceId, deviceName: "Migration integration test")
        _ = try first.acceptMigrationCompletion(report, mode: "on", kid: key.kid, account: account, route: route, key: key)
        let second = AtemE2EIdentity(storage: storage)
        XCTAssertEqual(try second.pendingMigrationAccounts(), [account])
        let committed = try XCTUnwrap(second.finishAcceptedMigration(account: account, key: key))
        let third = AtemE2EIdentity(storage: storage)
        XCTAssertEqual(try third.state(account: account)?.mode, "on")
        XCTAssertTrue(AtemE2ECrypto.verifyP256Signature(committed.signedState.signature,
            message: committed.signedState.statement, publicKey: keys.signPub))
        let before = try storage.read()
        let duplicate = try XCTUnwrap(third.acceptMigrationCompletion(report, mode: "on", kid: key.kid,
            account: account, route: route, key: key))
        XCTAssertEqual(duplicate.signedState, committed.signedState)
        XCTAssertEqual(try storage.read(), before)
    }
}
