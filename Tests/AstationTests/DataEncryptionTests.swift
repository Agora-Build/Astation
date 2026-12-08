import AppKit
import CryptoKit
import XCTest
@testable import Menubar

final class DataEncryptionTests: XCTestCase {
    func testEncryptionRecoveryKeyAndSaveControlsFitInAlertBeforeConfirmation() throws {
        _ = NSApplication.shared
        let key = try DataEncryptionKeyManager.shared.generate()
        let recovery = try DataEncryptionKeyManager.shared.recoveryKey(for: key)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            for action in ["Turn On", "Rotate Key"] {
                let alert = SettingsWindowController.encryptionRecoveryConfirmationAlert(
                    recovery: recovery, actionTitle: action, target: nil
                )
                alert.window.appearance = NSAppearance(named: appearance)
                alert.layout()
                alert.window.makeKeyAndOrderFront(nil)
                defer { alert.window.close() }
                let stack = try XCTUnwrap(alert.accessoryView as? NSStackView)
                XCTAssertGreaterThanOrEqual(stack.frame.width, 430)
                XCTAssertGreaterThan(stack.frame.height, 80)
                let key = try XCTUnwrap(stack.arrangedSubviews.first as? NSTextField)
                XCTAssertEqual(key.stringValue, recovery)
                XCTAssertTrue(key.isSelectable)
                let textSize = try XCTUnwrap(key.cell).cellSize(forBounds: key.bounds)
                XCTAssertLessThanOrEqual(textSize.height, key.bounds.height)
                let actions = try XCTUnwrap(stack.arrangedSubviews[1] as? NSStackView)
                XCTAssertEqual(actions.arrangedSubviews.compactMap { ($0 as? NSButton)?.title }, ["Copy", "Save to File\u{2026}"])
                let saved = try XCTUnwrap(stack.arrangedSubviews[2] as? NSButton)
                XCTAssertEqual(saved.state, .off)
                XCTAssertNotNil(saved.action)
                XCTAssertEqual(alert.buttons[0].title, action)
                XCTAssertFalse(alert.buttons[0].isEnabled)
                let content = try XCTUnwrap(alert.window.contentView)
                for view in stack.arrangedSubviews + actions.arrangedSubviews {
                    let frame = content.convert(view.bounds, from: view)
                    XCTAssertGreaterThan(frame.width, 0)
                    XCTAssertGreaterThan(frame.height, 0)
                    XCTAssertTrue(content.bounds.contains(frame), "Encryption recovery control is clipped: \(type(of: view))")
                }
            }
        }
    }

    func testDisablingEncryptionWaitsForOwnerAuthenticationAndDenialDoesNothing() {
        var completeAuthentication: ((Bool) -> Void)?
        var confirmed = false
        var disabled = false
        EncryptionDisableAction.request(
            authenticate: { completeAuthentication = $0 },
            confirm: { confirmed = true; return true },
            disable: { disabled = true }
        )
        XCTAssertNotNil(completeAuthentication)
        XCTAssertFalse(confirmed)
        XCTAssertFalse(disabled)

        completeAuthentication?(false)
        XCTAssertFalse(confirmed)
        XCTAssertFalse(disabled)
    }

    func testDisablingEncryptionStillRequiresConfirmationAfterAuthentication() {
        var completeAuthentication: ((Bool) -> Void)?
        var confirmed = false
        var disabled = false
        EncryptionDisableAction.request(
            authenticate: { completeAuthentication = $0 },
            confirm: { confirmed = true; return false },
            disable: { disabled = true }
        )
        completeAuthentication?(true)
        XCTAssertTrue(confirmed)
        XCTAssertFalse(disabled)
    }

    func testDisablingEncryptionRunsOnlyAfterAuthenticationAndConfirmation() {
        var completeAuthentication: ((Bool) -> Void)?
        var events: [String] = []
        EncryptionDisableAction.request(
            authenticate: { events.append("authenticate"); completeAuthentication = $0 },
            confirm: { events.append("confirm"); return true },
            disable: { events.append("disable") }
        )
        XCTAssertEqual(events, ["authenticate"])
        completeAuthentication?(true)
        XCTAssertEqual(events, ["authenticate", "confirm", "disable"])
    }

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

    func testEncryptionMessagesRoundTrip() throws {
        let messages: [AstationMessage] = [
            .encryptionMode(accountState: AtemSignedWire(statement: Data([1]), signature: Data([2]))),
            .keyRequest(publicKey: Data(repeating: 1, count: 32).base64EncodedString()),
            .keyGrant(grant: AtemGrantWire(
                signed: AtemSignedWire(statement: Data([1]), signature: Data([2])),
                encappedKey: Data(repeating: 3, count: 32), ciphertext: Data(repeating: 4, count: 48)
            )),
            .encryptionMigrationComplete(mode: "on", kid: "0123abcd"),
        ]

        for message in messages {
            let encoded = try JSONEncoder().encode(message)
            let object = try XCTUnwrap(
                try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
            )
            let decoded = try JSONDecoder().decode(AstationMessage.self, from: encoded)
            XCTAssertEqual(object["type"] as? String, messageType(decoded))
        }
    }

    func testRelayEncryptionControlsEncodeAndParse() throws {
        let set = try XCTUnwrap(
            RelayIdentityProtocol.encryptionSetMessage(mode: "enabling", kid: "0123abcd")
        )
        let object = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(set.utf8)) as? [String: Any]
        )
        XCTAssertEqual(object["type"] as? String, "relayEncryptionSet")
        XCTAssertEqual(object["mode"] as? String, "enabling")
        XCTAssertEqual(object["kid"] as? String, "0123abcd")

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

    private func messageType(_ message: AstationMessage) -> String {
        switch message {
        case .encryptionMode: return "encryptionMode"
        case .keyRequest: return "keyRequest"
        case .keyGrant: return "keyGrant"
        case .encryptionMigrationComplete: return "encryptionMigrationComplete"
        default: return "unexpected"
        }
    }
}
