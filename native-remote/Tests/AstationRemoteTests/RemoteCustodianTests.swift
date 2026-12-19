import AtemClient
import CryptoKit
import Foundation
import XCTest
@testable import AstationRemote

/// The core's custody vectors (custody-v1.json) through the custodian reader, the request checks,
/// the release log, the grant and the unlock flow, with the vectors' own device keys.
final class CustodyVectors {
    let root: [String: Any]
    let account: String
    let genesis: String

    init() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "custody-v1", withExtension: "json", subdirectory: "Fixtures"))
        root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let inputs = try XCTUnwrap(root["inputs"] as? [String: Any])
        account = try XCTUnwrap(inputs["account_id"] as? String)
        genesis = try XCTUnwrap(inputs["genesis_hash"] as? String)
    }

    static func json(_ value: Any) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes]), as: UTF8.self)
    }

    static func hex(_ text: String) -> Data {
        var data = Data()
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            data.append(UInt8(text[index..<next], radix: 16)!)
            index = next
        }
        return data
    }

    func list(_ name: String) throws -> [[String: Any]] { try XCTUnwrap(root[name] as? [[String: Any]]) }
    func named(_ list: String, _ name: String) throws -> [String: Any] {
        try XCTUnwrap(try self.list(list).first { $0["name"] as? String == name }, "\(list) \(name)")
    }
    func object(_ name: String) throws -> String { try Self.json(try XCTUnwrap(named("objects", name)["object"])) }
    func key(_ device: String) throws -> [String: Any] {
        let inputs = try XCTUnwrap(root["inputs"] as? [String: Any])
        return try XCTUnwrap((inputs["keys"] as? [String: Any])?[device] as? [String: Any])
    }

    func log(head: Int, now: UInt64 = 1_793_264_500_000) throws -> MembershipLog {
        let chain = try list("chain").prefix(head).map { try Self.json(XCTUnwrap($0["entry"])) }
        return try MembershipLog.verify(accountId: account, genesisHash: genesis, entries: Array(chain),
            now: HostClock(wallMs: now, monoMs: 1000, bootId: "custody-vectors"))
    }

    func request(_ name: String) throws -> (statement: Data, signature: Data, hash: String) {
        let row = try named("requests", name)
        return (Self.hex(try XCTUnwrap(row["statement"] as? String)), Self.hex(try XCTUnwrap(row["signature"] as? String)),
            try XCTUnwrap(row["request_hash"] as? String))
    }

    func provider(_ device: String) throws -> VectorKeyProvider {
        let keys = try key(device)
        return VectorKeyProvider(device: device, auth: Self.hex(try XCTUnwrap(keys["auth_secret"] as? String)),
            enc: Self.hex(try XCTUnwrap(keys["enc_secret"] as? String)))
    }
}

/// A software stand-in for the Secure Enclave: the vectors' P-256 `auth_key` and X25519 `enc_key`.
final class VectorKeyProvider: AppKeyProvider, @unchecked Sendable {
    let device: String
    let auth: P256.Signing.PrivateKey
    let enc: Curve25519.KeyAgreement.PrivateKey
    var signed: [SignRequest] = []
    var openFails = false

    init(device: String, auth: Data, enc: Data) {
        self.device = device
        self.auth = try! P256.Signing.PrivateKey(rawRepresentation: auth)
        self.enc = try! Curve25519.KeyAgreement.PrivateKey(rawRepresentation: enc)
    }

    func publicKey(keyId: String) throws -> PublicKeyData {
        keyId == "enc" ? PublicKeyData(alg: .x25519, raw: enc.publicKey.rawRepresentation)
            : PublicKeyData(alg: .p256, raw: auth.publicKey.x963Representation)
    }

    func sign(request: SignRequest) throws -> Data {
        guard request.keyId == device else { throw ProviderError.UnknownKey }
        signed.append(request)
        return try auth.signature(for: request.input).rawRepresentation
    }

    func x25519(keyId: String, peer: Data) throws -> Data { throw ProviderError.UnknownKey }

    func hpkeOpen(keyId: String, enc encapsulated: Data, ct: Data, info: Data, aad: Data) throws -> Data {
        guard keyId == "enc" else { throw ProviderError.UnknownKey }
        if openFails { throw ProviderError.Failed(reason: "the key store is locked") }
        do {
            var recipient = try HPKE.Recipient(privateKey: enc, ciphersuite: .Curve25519_SHA256_ChachaPoly,
                info: info, encapsulatedKey: encapsulated)
            return try recipient.open(ct, authenticating: aad)
        } catch { throw ProviderError.OpenFailed }
    }
}

final class RemoteCustodianTests: XCTestCase {
    private var vectors: CustodyVectors!

    override func setUpWithError() throws { vectors = try CustodyVectors() }

    private func custodian(_ device: String = "dev-mac", wall: UInt64, checkpoint: Data? = nil,
        saved: ((Data) -> Void)? = nil) throws -> RemoteCustodian {
        try RemoteCustodian(account: vectors.account, genesis: vectors.genesis, device: device, encKeyID: "enc",
            provider: vectors.provider(device), checkpoint: checkpoint, persist: { saved?($0) }, wall: { wall })
    }

    private func floor(_ value: Any?) throws -> RemoteCustodyState.Floor? {
        guard let object = value as? [String: Any] else { return nil }
        return .init(CustodyFloor(hostTrustGen: try XCTUnwrap(object["host_trust_gen"] as? UInt64),
            epoch: try XCTUnwrap(object["epoch"] as? UInt64), bodyHash: try XCTUnwrap(object["body_hash"] as? String)))
    }

    /// Every read vector: the outcome, the key, and the floor left behind.
    func testEveryReadVectorThroughTheReader() throws {
        for row in try vectors.list("reads") {
            let name = try XCTUnwrap(row["name"] as? String)
            let reader = try XCTUnwrap(row["reader"] as? String)
            let expect = try XCTUnwrap(row["expect"] as? [String: Any])
            let objectJSON = try vectors.object(try XCTUnwrap(row["object"] as? String))
            let host = try? custodyParse(objectJson: objectJSON).body.rotation.hostId
            var checkpoint: Data?
            if let start = try floor(row["floor"]), let host {
                var state = RemoteCustodyState(account: vectors.account, genesis: vectors.genesis, device: reader)
                state.hosts[host] = .init(floor: start, copy: nil)
                checkpoint = try JSONEncoder().encode(state)
            }
            let subject = try custodian(reader, wall: try XCTUnwrap(row["custodian_now"] as? UInt64), checkpoint: checkpoint)
            let outcome = try subject.read(objectJSON, log: vectors.log(head: try XCTUnwrap(row["head"] as? Int)))
            let code = expect["outcome"] as? String
            switch outcome {
            case .held(let held, _):
                XCTAssertEqual(code, "accepted", name)
                XCTAssertEqual(held.storageKey, CustodyVectors.hex(try XCTUnwrap(expect["storage_key"] as? String)), name)
            case .fallback(_, let got, _): XCTAssertEqual(got, code, name)
            case .listBehind: XCTAssertEqual(code, "list_behind", name)
            case .refused(let got): XCTAssertEqual(got, code, name)
            }
            if let expected = try floor(expect["floor_after"]), let host {
                XCTAssertEqual(subject.snapshot.hosts[host]?.floor, expected, name)
            }
        }
    }

    func testStaleReadAnswersFromTheFloorsCopyAndAFaultIsReported() throws {
        var saved: Data?
        let first = try custodian(wall: 1_793_264_500_000, saved: { saved = $0 })
        guard case .held = try first.read(vectors.object("e2-dev-mac"), log: vectors.log(head: 7)) else { return XCTFail() }
        let reloaded = try custodian(wall: 1_793_264_500_000, checkpoint: saved)
        guard case .fallback(let held?, "stale", false) = try reloaded.read(vectors.object("e1-dev-mac"), log: vectors.log(head: 7)) else {
            return XCTFail("a lower copy falls back to the floor's")
        }
        XCTAssertEqual(held.body.rotation.epoch, 2)
        XCTAssertEqual(held.storageKey, Data(repeating: 0xf2, count: 32))
        let fault = try custodian(wall: 1_793_264_500_000)
        guard case .fallback(nil, "key_check_mismatch", true) = try fault.read(vectors.object("key-check-other"), log: vectors.log(head: 6)) else {
            return XCTFail("a signed copy that doesn't open is the host's fault")
        }
    }

    func testAKeyStoreFailureDecidesNothing() throws {
        let provider = try vectors.provider("dev-mac")
        provider.openFails = true
        let subject = try RemoteCustodian(account: vectors.account, genesis: vectors.genesis, device: "dev-mac",
            encKeyID: "enc", provider: provider, persist: { _ in }, wall: { 1_793_264_500_000 })
        XCTAssertThrowsError(try subject.read(vectors.object("e1-dev-mac"), log: vectors.log(head: 6))) {
            XCTAssertEqual($0 as? RemoteCustodianError, .keyStoreUnavailable)
        }
        XCTAssertTrue(subject.snapshot.hosts.isEmpty)
    }

    func testTheHighWaterClockNeverGoesBackAndIsStoredFirst() throws {
        var wall: UInt64 = 2_000
        var stored: [UInt64] = []
        let subject = try RemoteCustodian(account: vectors.account, genesis: vectors.genesis, device: "dev-mac",
            encKeyID: "enc", provider: vectors.provider("dev-mac"), persist: {
                stored.append(try JSONDecoder().decode(RemoteCustodyState.self, from: $0).highWater)
            }, wall: { wall })
        XCTAssertEqual(try subject.now(), 2_000)
        wall = 1_000
        XCTAssertEqual(subject.nowMs(), 2_000)
        wall = 3_000
        XCTAssertEqual(try subject.now(), 3_000)
        XCTAssertEqual(stored, [2_000, 3_000])
        let failing = try RemoteCustodian(account: vectors.account, genesis: vectors.genesis, device: "dev-mac",
            encKeyID: "enc", provider: vectors.provider("dev-mac"), persist: { _ in throw CocoaError(.fileWriteNoPermission) },
            wall: { 5_000 })
        XCTAssertEqual(failing.nowMs(), (1 << 53) - 1, "a clock that can't be stored releases nothing")
    }

    /// Every request-check vector the app's modes reach, with the stale-key path beyond W.
    func testRequestChecksAndTheStaleKeyDecision() throws {
        for row in try vectors.list("request_checks") where row["mode"] as? String != "auto" {
            let name = try XCTUnwrap(row["name"] as? String)
            let expect = try XCTUnwrap(row["expect"] as? [String: Any])
            let device = try XCTUnwrap(row["custodian"] as? String)
            let wall = try XCTUnwrap(row["custodian_wall"] as? UInt64), high = try XCTUnwrap(row["custodian_high_water"] as? UInt64)
            var state = RemoteCustodyState(account: vectors.account, genesis: vectors.genesis, device: device)
            state.highWater = high
            let subject = try custodian(device, wall: wall, checkpoint: try JSONEncoder().encode(state))
            let heldJSON = try vectors.object(try XCTUnwrap(row["held"] as? String))
            let heldBody = try custodyParse(objectJson: heldJSON).body
            let held = RemoteCustodyHeld(copy: heldJSON, storageKey: Data(repeating: 0xf2, count: 32), body: heldBody)
            let request = try vectors.request(try XCTUnwrap(row["request"] as? String))
            let log = try vectors.log(head: try XCTUnwrap(row["head"] as? Int), now: max(wall, high))
            let outcome = try subject.check(statement: request.statement, signature: request.signature, held: held, log: log)
            switch (outcome, expect["outcome"] as? String) {
            case (.prompt(let checked), "prompt"):
                XCTAssertEqual(checked.confirmations(), [.fresh], name)
            case (.prompt(let checked), "stale_key_prompt"),
                 // Past W the app always takes the stale-key path: the owner is asked twice.
                 (.prompt(let checked), "copy_too_old"):
                XCTAssertEqual(checked.confirmations(), [.fresh, .staleKey], name)
                guard case .staleKeyPrompt(let stale) = checked.verdict() else { return XCTFail(name) }
                if let days = expect["days"] as? UInt64 {
                    XCTAssertEqual(stale.days, days, name)
                    XCTAssertEqual(stale.host, expect["host"] as? String, name)
                    XCTAssertEqual(stale.date, expect["date"] as? String, name)
                }
            case (.deny(let denied), let code?):
                XCTAssertEqual(denied.code, try Self.code(code), name)
                if let held = expect["held"] as? [String: Any] {
                    XCTAssertEqual(denied.held, UnlockHeldKid(storageKid: try XCTUnwrap(held["storage_kid"] as? String),
                        epoch: try XCTUnwrap(held["epoch"] as? UInt64)), name)
                }
            default: XCTFail("\(name): \(outcome) for \(expect)")
            }
        }
    }

    static func code(_ text: String) throws -> UnlockDeniedCode {
        switch text {
        case "not_a_custodian": return .notACustodian
        case "bad_request": return .badRequest
        case "no_custody": return .noCustody
        case "storage_kid_not_current": return .storageKidNotCurrent
        case "time": return .time
        case "copy_too_old": return .copyTooOld
        case "owner_denied": return .ownerDenied
        default: throw RemoteChannelError.invalidInput
        }
    }

    func testReleaseLogVectorsRaiseTheAlarmOnce() throws {
        for row in try vectors.list("release_logs") {
            let name = try XCTUnwrap(row["name"] as? String)
            let expect = try XCTUnwrap(row["expect"] as? [String: Any])
            var state = RemoteCustodyState(account: vectors.account, genesis: vectors.genesis, device: "dev-mac")
            let entries = try XCTUnwrap(row["log"] as? [[String: Any]]).map { entry in
                RemoteCustodyState.Release(UnlockReleased(hostTrustGen: entry["host_trust_gen"] as! UInt64,
                    epoch: entry["epoch"] as! UInt64, storageKid: entry["storage_kid"] as! String,
                    createdAt: entry["created_at"] as! UInt64, releasedAt: entry["released_at"] as! UInt64))
            }
            state.hosts["host-a"] = .init(releases: entries)
            let subject = try custodian(wall: 1_793_264_500_000, checkpoint: try JSONEncoder().encode(state))
            let copy = try vectors.object(try XCTUnwrap(row["read"] as? String))
            guard case .held(_, let alarm) = try subject.read(copy, log: vectors.log(head: 7)) else { return XCTFail(name) }
            XCTAssertEqual(alarm != nil, expect["alarm"] as? Bool, name)
            if let alarm {
                XCTAssertEqual(alarm.released, expect["released"] as? String, name)
                XCTAssertEqual(alarm.text, expect["text"] as? String, name)
                guard case .held(_, nil) = try subject.read(copy, log: vectors.log(head: 7)) else {
                    return XCTFail("\(name): the alarm is raised once")
                }
            }
        }
    }

    /// The grant built and signed by the custodian is the one the host accepts and opens.
    func testTheGrantBuilderAgainstTheVectors() throws {
        let subject = try custodian(wall: 1_793_264_160_000)
        let log = try vectors.log(head: 7, now: 1_793_264_160_000)
        guard case .held(let held, _) = try subject.read(vectors.object("e2-dev-mac"), log: log) else { return XCTFail() }
        let request = try vectors.request("for-epoch-2")
        guard case .prompt(let checked) = try subject.check(statement: request.statement, signature: request.signature,
            held: held, log: log) else { return XCTFail() }
        let grant = try UnlockGrantRequest(log: log, checked: checked, storageKey: held.storageKey, nowMs: subject.now(), keyId: "dev-mac")
        let signRequest = grant.signRequest()
        XCTAssertEqual(signRequest.purpose, .unlockGrant)
        XCTAssertTrue(signRequest.freshConfirmation)
        XCTAssertEqual(signRequest.label, "atem-unlock-grant-v2")
        let body = try XCTUnwrap(signRequest.bodyJson)
        XCTAssertTrue(body.contains(#""confirmations":["fresh"]"#))
        let provider = try vectors.provider("dev-mac")
        let wire = try signUnlockGrant(provider: provider, request: grant, confirmed: [.fresh], log: log, clock: subject)
        XCTAssertEqual(provider.signed.count, 1)
        let vector = try vectors.named("grants", "by-dev-mac")
        let expected = try unlockGrantParse(statement: CustodyVectors.hex(try XCTUnwrap((vector["details"] as? [String: Any])?["statement"] as? String)))
        let got = try unlockGrantParse(statement: wire.statement)
        XCTAssertEqual([got.account, got.signer, got.deviceId, got.storageKid, got.requestHash],
            [expected.account, expected.signer, expected.deviceId, expected.storageKid, expected.requestHash])
        let checkedGrant = try unlockCheckGrant(log: log, grant: wire, request: request.statement, accountId: vectors.account, deviceId: "host-a")
        let e = try vectors.key("E")
        var recipient = try HPKE.Recipient(privateKey: Curve25519.KeyAgreement.PrivateKey(rawRepresentation:
            CustodyVectors.hex(try XCTUnwrap(e["secret"] as? String))), ciphersuite: .Curve25519_SHA256_ChachaPoly,
            info: checkedGrant.info(), encapsulatedKey: checkedGrant.encappedKey())
        XCTAssertEqual(try checkedGrant.finishOpen(opened: recipient.open(checkedGrant.ciphertext(), authenticating: Data())),
            Data(repeating: 0xf2, count: 32))
        XCTAssertThrowsError(try signUnlockGrant(provider: provider, request: grant, confirmed: [.fresh, .staleKey], log: log, clock: subject))
        XCTAssertEqual(provider.signed.count, 1, "the provider isn't asked for confirmations the verdict didn't ask")
    }

    /// Every `grant_checks` row as the host checks it: an accepted grant opens with E to the storage key; every
    /// other is refused with its code, whether parsing or checking refuses it.
    func testEveryGrantCheckVector() throws {
        let e = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation:
            CustodyVectors.hex(try XCTUnwrap(try vectors.key("E")["secret"] as? String)))
        let rows = try vectors.list("grant_checks")
        XCTAssertEqual(rows.count, 16)
        for row in rows {
            let name = try XCTUnwrap(row["name"] as? String)
            let expect = try XCTUnwrap(row["expect"] as? [String: Any])
            let log = try vectors.log(head: try XCTUnwrap(row["host_head"] as? Int))
            let request = try vectors.request(try XCTUnwrap(row["request"] as? String))
            let wire = try CustodyVectors.json(try XCTUnwrap(vectors.named("grants", try XCTUnwrap(row["grant"] as? String))["wire"]))
            do {
                let checked = try unlockCheckGrant(log: log, grant: unlockGrantFromJson(json: wire), request: request.statement,
                    accountId: vectors.account, deviceId: "host-a")
                XCTAssertEqual(expect["outcome"] as? String, "accepted", name)
                var recipient = try HPKE.Recipient(privateKey: e, ciphersuite: .Curve25519_SHA256_ChachaPoly,
                    info: checked.info(), encapsulatedKey: checked.encappedKey())
                XCTAssertEqual(try checked.finishOpen(opened: recipient.open(checked.ciphertext(), authenticating: Data())),
                    CustodyVectors.hex(try XCTUnwrap(expect["storage_key"] as? String)), name)
            } catch AtemError.Custody(let code, _, _) {
                XCTAssertEqual(code, expect["outcome"] as? String, name)
            } catch {
                XCTFail("\(name): \(error)")
            }
        }
    }

    @MainActor func testUnlockHintsVerifyOpenAndDeduplicate() throws {
        let hints = try vectors.list("unlock_hints").map { try CustodyVectors.json(XCTUnwrap($0["object"])) }
        let log = try vectors.log(head: 7, now: 1_793_264_160_000)
        let book = RemoteUnlockHints(device: "dev-mac", encKeyID: "enc", provider: try vectors.provider("dev-mac"))
        let now: UInt64 = 1_793_264_160_000
        let event = try book.receive(hints[0], log: log, now: now)
        guard case .open(let ref, let hinted, let expires)? = event else { return XCTFail("\(String(describing: event))") }
        XCTAssertEqual(ref.unlockId, "3f2a9c4e-8b1d-4e6f-9a7b-2c5d8e1f4a6b")
        XCTAssertEqual(hinted.requestHash, try vectors.request("for-epoch-2").hash)
        XCTAssertEqual(expires, 1_793_264_450_000)
        XCTAssertNil(try book.receive(hints[0], log: log, now: now))
        XCTAssertNil(try book.receive(hints[1], log: log, now: now), "another custodian's hint")
        XCTAssertEqual(try book.receive(hints[2], log: log, now: now), .resolved(ref))
        XCTAssertTrue(book.isResolved(ref))
    }

    @MainActor func testAHintThatDidntOpenOpensOnItsNextCopy() throws {
        let hints = try vectors.list("unlock_hints").map { try CustodyVectors.json(XCTUnwrap($0["object"])) }
        let log = try vectors.log(head: 7, now: 1_793_264_160_000)
        let provider = try vectors.provider("dev-mac")
        let book = RemoteUnlockHints(device: "dev-mac", encKeyID: "enc", provider: provider)
        let now: UInt64 = 1_793_264_160_000
        provider.openFails = true
        for _ in 0..<2 {
            XCTAssertThrowsError(try book.receive(hints[0], log: log, now: now)) {
                XCTAssertEqual(($0 as? RemoteUnlockHints.OpenFailed)?.unlock.unlockId, "3f2a9c4e-8b1d-4e6f-9a7b-2c5d8e1f4a6b")
            }
        }
        provider.openFails = false
        guard case .open? = try book.receive(hints[0], log: log, now: now) else { return XCTFail("opened on the next copy") }
        XCTAssertNil(try book.receive(hints[0], log: log, now: now))
    }
}
