import AtemClient
import CryptoKit
import Foundation
import XCTest
@testable import AstationRemote

func pairingTestBinding(channel: Curve25519.Signing.PrivateKey, account: String, genesis: String,
    host: String, generation: UInt64) throws -> [String: Any] {
    let key = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
    let hash = Data(try stride(from: 0, to: genesis.utf8.count, by: 2).map { offset in
        let start = genesis.index(genesis.startIndex, offsetBy: offset)
        return try XCTUnwrap(UInt8(genesis[start..<genesis.index(start, offsetBy: 2)], radix: 16))
    })
    let input = encodeFields(fields: [Data("atem-host-enc-key-v1".utf8), Data(account.utf8), hash, Data(host.utf8),
        withUnsafeBytes(of: generation.bigEndian) { Data($0) }, key])
    return ["host_id": host, "host_trust_gen": generation,
        "enc_key": ["alg": "x25519", "pub": RemoteRecoveryKit.base64URL(key)],
        "enc_sig": RemoteRecoveryKit.base64URL(try channel.signature(for: input))]
}

final class RemotePairingSafetyTests: XCTestCase {
    private func repeated(_ byte: UInt8) -> Data { Data(repeating: byte, count: 32) }
    private func hex(_ bytes: Data) -> String { bytes.map { String(format: "%02x", $0) }.joined() }

    private func fields() throws -> [String: Any] {
        let channel = try Curve25519.Signing.PrivateKey(rawRepresentation: repeated(0xaa))
        return ["device_pub": try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: repeated(0x11)).publicKey.rawRepresentation.base64EncodedString(),
         "device_sign_pub": try Curve25519.Signing.PrivateKey(rawRepresentation: repeated(0x22)).publicKey.rawRepresentation.base64EncodedString(),
         "unlock_auth_pub": try Curve25519.Signing.PrivateKey(rawRepresentation: repeated(0x33)).publicKey.rawRepresentation.base64EncodedString(),
         "host_channel_pub": RemoteRecoveryKit.base64URL(channel.publicKey.rawRepresentation),
         "host_enc_key": try pairingTestBinding(channel: channel, account: "acct-test", genesis: keys().genesisHash,
            host: "host-a", generation: 3),
         "nonce": repeated(0x44).base64EncodedString()]
    }

    private func message(_ fields: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["type": "verifyReveal", "data": fields])
    }

    private func keys(genesis: String? = nil) throws -> RemotePairingKeys {
        try RemotePairingKeys(
            signingPublicKey: P256.Signing.PrivateKey(rawRepresentation: repeated(0x55)).publicKey.x963Representation,
            encryptionPublicKey: Curve25519.KeyAgreement.PrivateKey(rawRepresentation: repeated(0x66)).publicKey.rawRepresentation,
            recoverySigningPublicKey: Curve25519.Signing.PrivateKey(rawRepresentation: repeated(0x77)).publicKey.rawRepresentation,
            genesisHash: genesis ?? String(repeating: "bb", count: 32), nonce: repeated(0x88), accountID: "acct-test")
    }

    func testV2MatchesTheReviewedAtemCeremonyKnownAnswers() throws {
        // Atem PR #89 at 7f2ad11, src/memory/kat_tests.rs; independently checked with CryptoKit.
        let reveal = try RemotePairingReveal(originalJSON: message(fields()))
        XCTAssertEqual(try hex(reveal.commitment()), "44c67e878ff3ab25acc7f0b84ad08b3e0ca107aba9fe3ce98d351c48f31661c4")
        XCTAssertEqual(try reveal.safetyCode(keys: keys()), "UVCK-F5EV-JFQ7")
        XCTAssertEqual(try hex(reveal.transcript(keys: keys())), "8e38877976a0c0ca63cfbb24ffa209178b2eb2f290de41544279d38305fe8007")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: keys().wireJSON()) as? [String: Any])
        let data = try XCTUnwrap(object["data"] as? [String: Any])
        XCTAssertEqual(data["genesis_hash"] as? String, String(repeating: "bb", count: 32))
        XCTAssertEqual(data["account_id"] as? String, "acct-test")
        XCTAssertEqual(data["sign_pub"] as? String, try keys().signingPublicKey.base64EncodedString())
    }

    func testAMachineProofIsReadInItsExactFormAndStaysOutOfTheCode() throws {
        let plain = try RemotePairingReveal(originalJSON: message(fields()))
        XCTAssertNil(plain.machine)
        XCTAssertTrue(plain.machineMatches(["host_id": "host-a"]))
        let key = ["alg": "p256", "pub": RemoteRecoveryKit.base64URL(try keys().signingPublicKey)]
        let print = String(repeating: "ab", count: 32)
        let proofs: [[String: Any]] = [["kind": "secure_enclave", "key": key], ["kind": "tpm2", "key": key],
            ["kind": "fingerprint", "value": print]]
        for proof in proofs {
            var changed = try fields()
            changed["machine"] = proof
            let reveal = try RemotePairingReveal(originalJSON: message(changed))
            XCTAssertEqual(reveal.machine?.kind, proof["kind"] as? String)
            XCTAssertEqual(try reveal.commitment(), try plain.commitment())
            XCTAssertEqual(try reveal.safetyCode(keys: keys()), try plain.safetyCode(keys: keys()))
            for host in proofs {
                XCTAssertEqual(reveal.machineMatches(["machine": host]), host["kind"] as? String == proof["kind"] as? String)
            }
            XCTAssertFalse(reveal.machineMatches(["host_id": "host-a"]), "a proof the host gave can't be left out")
            XCTAssertFalse(plain.machineMatches(["machine": proof]), "nor one added that it didn't give")
        }
        let malformed: [Any] = ["fingerprint", NSNull(), ["kind": "fingerprint"], ["kind": "fingerprint", "value": print.uppercased()],
            ["kind": "fingerprint", "value": print, "key": key], ["kind": "fingerprint", "value": print, "note": ""],
            ["kind": "tpm2", "value": print], ["kind": "tpm2", "key": ["alg": "ed25519", "pub": key["pub"]!]],
            ["kind": "tpm2", "key": key.merging(["note": ""]) { value, _ in value }],
            ["kind": "tpm2", "key": ["alg": "p256", "pub": "AAAA"]], ["kind": "serial", "value": print]]
        for proof in malformed {
            var changed = try fields()
            changed["machine"] = proof
            XCTAssertThrowsError(try RemotePairingReveal(originalJSON: message(changed)), "\(proof)")
        }
    }

    func testMessagingKeyGetReadsOnlyTheCorrelatedCurrentKey() throws {
        let reveal = try RemotePairingReveal(originalJSON: message(fields()))
        let id = UUID().uuidString.lowercased()
        var reply = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(reveal.hostEncryptionKey)) as? [String: Any])
        reply.merge(["v": 1, "op": "host_enc_key", "re": id, "id": UUID().uuidString.lowercased()]) { _, value in value }
        func read(_ request: String) throws -> RemotePairingHostKey {
            let bytes = try JSONSerialization.data(withJSONObject: ["type": "session", "data": reply])
            return try RemotePairingHostKey(sessionReply: String(decoding: bytes, as: UTF8.self), requestID: request)
        }
        XCTAssertEqual(try read(id), reveal.hostEncryptionKey)
        XCTAssertThrowsError(try read(UUID().uuidString.lowercased()))
        reply["state"] = "pending"
        reply["request_id"] = UUID().uuidString.lowercased()
        XCTAssertThrowsError(try read(id))
    }

    func testHostKeyAndGenesisChangesAlterTheCodeAndHostKeyAltersTheCommitment() throws {
        let original = try RemotePairingReveal(originalJSON: message(fields()))
        var changed = try fields()
        changed["host_channel_pub"] = RemoteRecoveryKit.base64URL(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)
        let other = try RemotePairingReveal(originalJSON: message(changed))
        XCTAssertNotEqual(try original.commitment(), try other.commitment())
        XCTAssertNotEqual(try original.safetyCode(keys: keys()), try other.safetyCode(keys: keys()))
        XCTAssertNotEqual(try original.safetyCode(keys: keys()), try original.safetyCode(keys: keys(genesis: String(repeating: "bc", count: 32))))
    }

    func testHostBindingMustMatchTheCapturedCeremonyBeforeApproval() throws {
        let fields = try fields(), keys = try keys()
        let reveal = try RemotePairingReveal(originalJSON: message(fields))
        let commit = try RemotePairingCommit(context: .init(accountID: keys.accountID, hostID: "host-a", linkGeneration: UUID()),
            hostTrustGeneration: 3, commitment: reveal.commitment())
        try reveal.verifyHostKey(commit: commit, keys: keys)
        XCTAssertThrowsError(try reveal.verifyHostKey(commit: commit, keys: self.keys(genesis: String(repeating: "cc", count: 32))))
        let otherAccount = try RemotePairingKeys(signingPublicKey: keys.signingPublicKey, encryptionPublicKey: keys.encryptionPublicKey,
            recoverySigningPublicKey: keys.recoverySigningPublicKey, genesisHash: keys.genesisHash, nonce: keys.nonce, accountID: "other")
        XCTAssertThrowsError(try reveal.verifyHostKey(commit: commit, keys: otherAccount))
        let original = try XCTUnwrap(fields["host_enc_key"] as? [String: Any])
        for (field, value) in [("host_id", "other" as Any), ("host_trust_gen", 4),
                               ("enc_sig", RemoteRecoveryKit.base64URL(Data(repeating: 0, count: 64))),
                               ("enc_key", ["alg": "x25519", "pub": RemoteRecoveryKit.base64URL(Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation)])] {
            var edited = fields, binding = original
            binding[field] = value
            edited["host_enc_key"] = binding
            let changed = try RemotePairingReveal(originalJSON: message(edited))
            XCTAssertEqual(try changed.safetyCode(keys: keys), try reveal.safetyCode(keys: keys))
            XCTAssertThrowsError(try changed.verifyHostKey(commit: commit, keys: keys))
        }
        var extra = original
        extra["unknown"] = true
        var bad = fields
        bad["host_enc_key"] = extra
        XCTAssertThrowsError(try RemotePairingReveal(originalJSON: message(bad)))
        let json = String(decoding: try message(fields), as: UTF8.self)
        for token in ["3.0", "3e0", "true"] {
            let bad = json.replacingOccurrences(of: "\"host_trust_gen\":3", with: "\"host_trust_gen\":" + token)
            XCTAssertNotEqual(bad, json)
            XCTAssertThrowsError(try RemotePairingReveal(originalJSON: Data(bad.utf8)))
        }
    }

    func testMissingChannelKeyDuplicatesBadEncodingAndUnusableKeysAreRefused() throws {
        let original = try fields()
        for name in original.keys {
            var bad = original
            bad.removeValue(forKey: name)
            XCTAssertThrowsError(try RemotePairingReveal(originalJSON: message(bad)))
            bad = original
            bad[name] = "bad"
            XCTAssertThrowsError(try RemotePairingReveal(originalJSON: message(bad)))
        }
        var bad = original
        bad["host_channel_pub"] = Data(repeating: 0, count: 32).base64EncodedString()
        XCTAssertThrowsError(try RemotePairingReveal(originalJSON: message(bad)))
        bad = original
        bad["device_pub"] = Data(repeating: 0, count: 32).base64EncodedString()
        XCTAssertThrowsError(try RemotePairingReveal(originalJSON: message(bad)))
        let json = String(decoding: try message(original), as: UTF8.self)
        let duplicate = json.replacingOccurrences(of: "\"nonce\":", with: "\"nonce\":\"duplicate\",\"nonce\":")
        XCTAssertThrowsError(try RemotePairingReveal(originalJSON: Data(duplicate.utf8)))
        XCTAssertThrowsError(try keys(genesis: String(repeating: "BB", count: 32)))
    }
}
