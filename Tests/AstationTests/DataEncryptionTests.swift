import CryptoKit
import XCTest
@testable import Menubar

final class DataEncryptionTests: XCTestCase {
    func testRecoveryKeyRoundTripAndChecksumFailure() throws {
        let value = AccountDataKey(kid: "630dcd29", key: Data(0..<32))
        let recovery = try DataEncryptionKeyManager.shared.recoveryKey(for: value)
        XCTAssertEqual(SHA256.hash(data: Data(recovery.utf8)).map { String(format: "%02x", $0) }.joined(),
                       "5c99363204c15792e98ef87020e6268dc89005120986ae37416635119e089bb5")
        XCTAssertEqual(try DataEncryptionKeyManager.decodeRecoveryKey(recovery), value)
        XCTAssertThrowsError(try DataEncryptionKeyManager.shared.recoveryKey(for: .init(kid: "00000000", key: value.key)))

        var damaged = recovery
        let index = damaged.index(before: damaged.endIndex)
        damaged.replaceSubrange(index...index, with: damaged[index] == "A" ? "B" : "A")
        XCTAssertThrowsError(try DataEncryptionKeyManager.decodeRecoveryKey(damaged))
    }

    func testWrappedKeyCanBeOpenedWithTheAtemWireAlgorithm() throws {
        let device = Curve25519.KeyAgreement.PrivateKey()
        let account = AccountDataKey(kid: "0123abcd", key: Data(repeating: 7, count: 32))
        let grant = try DataEncryptionKeyManager.shared.wrap(
            account,
            to: device.publicKey.rawRepresentation.base64EncodedString(),
            dataAccount: "account-1"
        )
        let wire = try XCTUnwrap(Data(base64Encoded: grant.wrappedKey))
        XCTAssertGreaterThanOrEqual(wire.count, 32 + 12 + 16)

        let ephemeral = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: wire.prefix(32))
        let secret = try device.sharedSecretFromKeyAgreement(with: ephemeral)
        let aad = Data("astation-data-key-wrap-v1\naccount-1\n0123abcd".utf8)
        let wrappingKey = secret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: Data(),
            sharedInfo: aad,
            outputByteCount: 32
        )
        let box = try ChaChaPoly.SealedBox(combined: wire.dropFirst(32))
        XCTAssertEqual(try ChaChaPoly.open(box, using: wrappingKey, authenticating: aad), account.key)
    }

    func testDeviceFingerprintUses64Bits() throws {
        let publicKey = Data(repeating: 5, count: 32)
        let expected = SHA256.hash(data: publicKey).prefix(8)
            .map { String(format: "%02X", $0) }
            .joined()
        let grouped = stride(from: 0, to: expected.count, by: 4).map { offset in
            let start = expected.index(expected.startIndex, offsetBy: offset)
            let end = expected.index(start, offsetBy: 4)
            return String(expected[start..<end])
        }.joined(separator: "-")

        XCTAssertEqual(
            DataEncryptionKeyManager.fingerprint(publicKeyBase64: publicKey.base64EncodedString()),
            grouped
        )
        XCTAssertEqual(grouped.count, 19)
    }

    func testRelayEncryptionStateParses() throws {
        let state = """
        {"type":"relayEncryptionState","data_account":"group-1","mode":"on",\
        "kid":"0123abcd","enabled_at":10,"updated_at":11,"plaintext_fields":0,\
        "ciphertext_fields":4,"obsolete_fields":0}
        """
        guard case .encryptionState(let parsed) = RelayIdentityProtocol.parseControlFrame(state) else {
            return XCTFail("expected encryption state")
        }
        XCTAssertEqual(parsed.dataAccount, "group-1")
        XCTAssertEqual(parsed.mode, "on")
        XCTAssertEqual(parsed.ciphertextFields, 4)
    }
}
