import AtemClient
import CryptoKit
import Foundation
import XCTest
@testable import AstationRemote

/// Atem's K rotation v2 vectors (keys-v1.json, and r9-vectors-push-hint.json's `key_needed` part).
final class KeyVectors {
    typealias Custodian = RemoteKeyCustodian
    let root: [String: Any]
    let account: String
    let genesis: String
    let now: UInt64
    private let chain: [String]
    let kid1 = "b982533d", kid2 = "7a3c9e10", kid3 = "5d1f0c24"

    init() throws {
        root = try Self.load("keys-v1")
        let inputs = try XCTUnwrap(root["inputs"] as? [String: Any])
        account = try XCTUnwrap(inputs["account_id"] as? String)
        genesis = try XCTUnwrap(inputs["genesis_hash"] as? String)
        now = try XCTUnwrap(inputs["judge_now"] as? UInt64)
        chain = try XCTUnwrap(root["chain"] as? [[String: Any]]).map { try CustodyVectors.json(XCTUnwrap($0["entry"])) }
    }

    static func load(_ name: String) throws -> [String: Any] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    var clock: HostClock { HostClock(wallMs: now, monoMs: 1000, bootId: "key-vectors") }

    func log(head: Int) throws -> MembershipLog {
        try MembershipLog.verify(accountId: account, genesisHash: genesis, entries: Array(chain.prefix(head)), now: clock)
    }

    /// The list at 11 frozen by a sibling of K11.
    func frozen() throws -> MembershipLog {
        let log = try log(head: 11)
        let sibling = try XCTUnwrap((root["frozen"] as? [String: Any])?["sibling"] as? [String: Any])
        _ = try log.extend(entries: [CustodyVectors.json(XCTUnwrap(sibling["entry"]))], now: clock)
        XCTAssertNotNil(log.frozen())
        return log
    }

    func log(at head: Any?) throws -> MembershipLog {
        if let seq = head as? Int { return try log(head: seq) }
        XCTAssertEqual(head as? String, "frozen-11")
        return try frozen()
    }

    func list(_ name: String) throws -> [[String: Any]] { try XCTUnwrap(root[name] as? [[String: Any]], name) }
    func ops(_ name: String) throws -> [[String: Any]] {
        try XCTUnwrap((root["key_ops"] as? [String: Any])?[name] as? [[String: Any]], name)
    }
    func record(_ name: String) throws -> [String: Any] {
        try XCTUnwrap(try (list("statements") + list("grants")).first { $0["name"] as? String == name }, name)
    }
    func hex(_ name: String, _ field: String) throws -> Data { CustodyVectors.hex(try XCTUnwrap(record(name)[field] as? String)) }

    func state(_ name: String) throws -> KeySignedState {
        KeySignedState(statement: try hex(name, "statement_hex"), signature: try hex(name, "signature_hex"))
    }
    func known(_ name: String) throws -> Custodian.KnownState { try Custodian.KnownState(state(name)) }
    func grant(_ name: String) throws -> KeyGrantWire {
        KeyGrantWire(statement: try hex(name, "statement_hex"), signature: try hex(name, "signature_hex"),
            encappedKey: try hex(name, "encapped_key_hex"), ciphertext: try hex(name, "ciphertext_hex"))
    }

    func k(_ kid: String) throws -> Data {
        let k = try XCTUnwrap((root["inputs"] as? [String: Any])?["k"] as? [String: Any])
        return CustodyVectors.hex(try XCTUnwrap((k[kid] as? [String: Any])?["secret"] as? String))
    }
    var keys: [String: Data] { get throws { [kid1: try k(kid1), kid2: try k(kid2), kid3: try k(kid3)] } }

    private var hostInput: [String: Any] { get throws { try XCTUnwrap((root["inputs"] as? [String: Any])?["host"] as? [String: Any]) } }
    var hostPub: Data { get throws { CustodyVectors.hex(try XCTUnwrap(hostInput["device_pub"] as? String)) } }
    var hostSecret: Data { get throws { CustodyVectors.hex(try XCTUnwrap(hostInput["device_secret"] as? String)) } }

    func provider(_ device: String) throws -> VectorKeyProvider {
        let keys = try XCTUnwrap(((root["inputs"] as? [String: Any])?["keys"] as? [String: Any])?[device] as? [String: Any])
        return VectorKeyProvider(device: device, auth: CustodyVectors.hex(try XCTUnwrap(keys["auth_secret"] as? String)),
            enc: CustodyVectors.hex(try XCTUnwrap(keys["enc_secret"] as? String)))
    }

    func info(_ name: String) throws -> KeyInfoMessage {
        try keyInfoRead(messageJson: XCTUnwrap(try ops("key_info").first { $0["name"] as? String == name }?["text"] as? String))
    }

    /// The seal opened with host-a's device key under `info`.
    func open(_ grant: KeyGrantWire, info: Data) throws -> Data {
        let key = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: hostSecret)
        var recipient = try HPKE.Recipient(privateKey: key, ciphersuite: .Curve25519_SHA256_ChachaPoly, info: info,
            encapsulatedKey: grant.encappedKey)
        return try recipient.open(grant.ciphertext)
    }
}

func atemCode(_ error: Error) -> String {
    switch error as? AtemError {
    case let .Keys(code, _)?: return code
    case let .Push(code, _)?: return code
    case let .Invalid(code, _)?: return code
    default: return "\(error)"
    }
}

@MainActor
final class RemoteKeyCustodianTests: XCTestCase {
    typealias Custodian = RemoteKeyCustodian
    private var v: KeyVectors!
    private var signatures = 0

    override func setUpWithError() throws { v = try KeyVectors() }

    private func signer(_ device: String) throws -> RemoteKeySigner {
        let provider = try v.provider(device)
        return RemoteKeySigner(deviceID: device) { [unowned self] request in
            signatures += 1
            return try provider.sign(request: request)
        }
    }

    private func custodian(_ device: String = "dev-mac", keys: [String]? = nil, states: [String] = [],
                           retired: Set<String> = [], committed: String? = nil, leaveRowsFor: String? = nil) throws -> Custodian {
        let all = try v.keys
        return Custodian(device: device, keys: keys.map { names in all.filter { names.contains($0.key) } } ?? all,
            states: try states.map(v.known), retired: retired, committed: committed, leaveRowsFor: leaveRowsFor)
    }

    private func head(_ seq: Int, device: String = "dev-mac") throws -> Custodian.Head {
        Custodian.Head(log: try v.log(head: seq), device: device, hosts: ["host-a", "host-b"],
            signers: ["dev-laptop", "dev-phone", "dev-desk"])
    }

    private func info(_ head: Custodian.Head, host: String = "host-a", seq: UInt64? = nil, hash: String? = nil,
                      current: String?? = .none, held: [String], state: (String, KeyModeKind)? = nil,
                      need: KeyNeedKind? = nil, migration: KeyMigrationReport? = nil, locked: Bool = false) throws -> KeyInfoMessage {
        let kid = current ?? head.currentKid
        return KeyInfoMessage(id: "aaaaaaaa-0000-4000-8000-0000000000f1", re: "aaaaaaaa-0000-4000-8000-0000000000f2",
            deviceId: host, devicePub: try v.hostPub, head: LogHead(seq: seq ?? head.seq, hash: hash ?? head.hash),
            currentKid: kid, locked: locked, held: held, lacking: kid.flatMap { held.contains($0) ? nil : $0 },
            state: state.map { KeyCountingState(kid: $0.0, mode: $0.1) }, need: need, pending: 0, migration: migration)
    }

    private var report: KeyMigrationReport { get throws { try XCTUnwrap(v.info("on_needed").migration) } }

    // MARK: The order and the statements

    func testTheOrderAndTheCustodiansAtEveryHead() throws {
        for row in try v.list("heads") {
            let seq = try XCTUnwrap(row["seq"] as? Int)
            let head = Custodian.Head(log: try v.log(head: seq), device: "dev-mac", hosts: ["host-a", "host-b"],
                signers: ["dev-phone", "dev-laptop", "dev-desk", "dev-ipad", "dev-newmac", "svc-discord", "host-a", "recovery"])
            XCTAssertEqual(head.currentKid, row["current_kid"] as? String, "head \(seq)")
            XCTAssertEqual(head.listed, try XCTUnwrap(row["listed"] as? [String]), "head \(seq)")
            XCTAssertEqual(head.custodians, Set(try XCTUnwrap(row["custodians"] as? [String])), "head \(seq)")
            XCTAssertEqual(head.hosts, seq == 15 ? ["host-a", "host-b"] : ["host-a"], "head \(seq)")
            XCTAssertFalse(head.frozen)
        }
        XCTAssertTrue(Custodian.Head(log: try v.frozen(), device: "dev-mac", hosts: ["host-a"]).frozen)
    }

    func testStatesReplayTheBuildersBytesAndSignWithTheDevicesKey() throws {
        let cases: [(String, Int, String, KeyModeKind, String)] = [
            ("S1", 8, "dev-mac", .enabling, v.kid1), ("S2", 8, "dev-mac", .on, v.kid1),
            ("S4", 11, "dev-mac", .enabling, v.kid2), ("S5", 11, "dev-mac", .on, v.kid2),
            ("S6", 11, "dev-laptop", .enabling, v.kid2), ("S21", 17, "dev-mac", .enabling, v.kid3),
            ("S22", 17, "dev-mac", .on, v.kid3),
        ]
        for (name, seq, device, mode, kid) in cases {
            let log = try v.log(head: seq)
            let vector = try v.state(name)
            let request = try keyStateRequest(log: log, signer: device, mode: mode, kid: kid)
            XCTAssertEqual(request.statementBytes(), vector.statement, name)
            let signing = request.signingRequest(keyId: device)
            XCTAssertEqual(signing.purpose, .keyState, name)
            XCTAssertEqual(signing.label, "atem-account-state-v2", name)
            XCTAssertEqual(signing.input, vector.statement, name)
            XCTAssertNoThrow(try RemoteKeySigner.validate(signing, keyID: device, signer: device), name)
            // The vectors' RFC 6979 signature finishes to the vectors' wire.
            guard case .state(let replayed) = try request.finish(signature: vector.signature) else { return XCTFail(name) }
            XCTAssertEqual(replayed, vector, name)
            let wire = try XCTUnwrap((try v.record(name))["wire"])
            XCTAssertEqual(try canonicalJson(json: keyStateToJson(state: replayed)), try canonicalJson(json: CustodyVectors.json(wire)), name)
            // This device's own signature through the signer.
            guard case .state(let own) = try signer(device).sign(request) else { return XCTFail(name) }
            XCTAssertEqual(own.statement, vector.statement, name)
            XCTAssertEqual(try keyCheckState(log: log, statement: own.statement, signature: own.signature).signer, device, name)
            let known = try Custodian.KnownState(own)
            XCTAssertEqual(known.stateHash, try XCTUnwrap(v.record(name)["state_hash"] as? String), name)
            XCTAssertEqual([known.mode, known.kid, known.signer, known.account] as [AnyHashable], [mode, kid, device, v.account], name)
        }
        // A high S is normalized to the low one.
        let s9 = try v.state("S9")
        let request = try keyStateRequest(log: v.log(head: 11), signer: "dev-mac", mode: .on, kid: v.kid2)
        XCTAssertEqual(try request.finish(signature: s9.signature), .state(state: try v.state("S5")))
        XCTAssertThrowsError(try Custodian.KnownState(v.state("S11"))) { XCTAssertEqual(atemCode($0), "malformed") }
        XCTAssertThrowsError(try Custodian.KnownState(v.state("S19"))) { XCTAssertEqual(atemCode($0), "malformed") }
    }

    func testGrantsSealTheHeldKeyToTheHostsDeviceKeyUnderV2Info() throws {
        let host = KeyHost(deviceId: "host-a", devicePub: try v.hostPub)
        for (name, seq, device, kid) in [("G1", 8, "dev-mac", v.kid1), ("G2", 11, "dev-mac", v.kid2),
                                         ("G3", 11, "dev-laptop", v.kid2), ("G16", 17, "dev-mac", v.kid3)] {
            let info = try keyGrantInfo(account: v.account, deviceId: "host-a", devicePub: host.devicePub, kid: kid)
            XCTAssertEqual(info, try v.hex(name, "info_hex"), name)
            let vector = try v.grant(name)
            XCTAssertEqual(try v.open(vector, info: info), try v.k(kid), "\(name): the vectors' seal")
            XCTAssertEqual(try keyGrantFromJson(json: CustodyVectors.json(XCTUnwrap(v.record(name)["wire"]))), vector, name)

            let request = try keyGrantRequest(log: v.log(head: seq), signer: device, host: host, kid: kid, key: v.k(kid))
            let signing = request.signingRequest(keyId: device)
            XCTAssertEqual([signing.purpose == .keyGrant, signing.freshConfirmation, signing.label == "atem-grant-v2"], [true, false, true], name)
            guard case .grant(let grant) = try signer(device).sign(request) else { return XCTFail(name) }
            let fields = try keyGrantParse(statement: grant.statement)
            let expected = try keyGrantParse(statement: vector.statement)
            XCTAssertEqual([fields.account, fields.signer, fields.deviceId, fields.kid],
                [expected.account, expected.signer, expected.deviceId, expected.kid], name)
            XCTAssertEqual(fields.devicePub, expected.devicePub, name)
            XCTAssertEqual(fields.sealedHash, hashFields(fields: [grant.encappedKey, grant.ciphertext]), name)
            XCTAssertNotEqual(grant.encappedKey, vector.encappedKey, "\(name): a fresh ephemeral")
            XCTAssertEqual(try v.open(grant, info: info), try v.k(kid), name)
        }
    }

    func testTheBuildersRefuseBeforeAnySignatureAsAHostWould() throws {
        let at11 = try v.log(head: 11)
        let host = KeyHost(deviceId: "host-a", devicePub: try v.hostPub)
        for (signer, mode, kid, code) in [("dev-mac", KeyModeKind.on, v.kid1, "not_current_kid"), ("dev-mac", .on, "00000000", "kid_not_listed"),
                                          ("dev-phone", .on, v.kid2, "signer_not_manager"), ("dev-desk", .on, v.kid2, "signer_not_p256"),
                                          ("dev-nobody", .on, v.kid2, "signer_unknown")] {
            XCTAssertThrowsError(try keyStateRequest(log: at11, signer: signer, mode: mode, kid: kid)) { XCTAssertEqual(atemCode($0), code) }
        }
        XCTAssertThrowsError(try keyGrantRequest(log: at11, signer: "dev-mac", host: KeyHost(deviceId: "host-b", devicePub: host.devicePub),
            kid: v.kid2, key: v.k(v.kid2))) { XCTAssertEqual(atemCode($0), "mismatch") }
        XCTAssertThrowsError(try keyStateRequest(log: v.frozen(), signer: "dev-mac", mode: .on, kid: v.kid2)) {
            XCTAssertEqual(atemCode($0), "signer_not_manager")
        }

        // The custodian's put: a demoted manager signs nothing, and a host no longer listed gets no grant.
        let phone = try custodian("dev-phone", states: ["S4"])
        XCTAssertThrowsError(try phone.put(.put(state: .sign(.on, kid: v.kid2), grants: []), info: v.info("on_needed"),
            log: at11, signer: signer("dev-phone"))) { XCTAssertEqual(atemCode($0), "signer_not_manager") }
        var removed = try v.info("lacking")
        removed.deviceId = "host-b"
        XCTAssertThrowsError(try custodian().put(.put(state: nil, grants: [v.kid2]), info: removed, log: at11,
            signer: signer("dev-mac"))) { XCTAssertEqual(atemCode($0), "mismatch") }
        // Nothing under a retired kid, `enabling` only for the kid this device committed.
        XCTAssertThrowsError(try custodian(retired: [v.kid1]).put(.put(state: nil, grants: [v.kid1]), info: v.info("lacking"),
            log: at11, signer: signer("dev-mac")))
        XCTAssertThrowsError(try custodian().put(.put(state: .sign(.enabling, kid: v.kid2), grants: []), info: v.info("state_needed"),
            log: at11, signer: signer("dev-mac")))
        // `on` on a two-kid list only after that host's report checks.
        XCTAssertThrowsError(try custodian(states: ["S4"]).put(.put(state: .sign(.on, kid: v.kid2), grants: []),
            info: v.info("state_needed"), log: at11, signer: signer("dev-mac")))
        XCTAssertThrowsError(try custodian(states: ["S4", "S5"]).put(.put(state: .send(try v.known("S5")), grants: []),
            info: v.info("state_needed"), log: at11, signer: signer("dev-mac")))
        XCTAssertThrowsError(try custodian().put(.put(state: .sign(.on, kid: v.kid2), grants: []), info: v.info("on_needed"),
            log: at11, signer: signer("dev-mac")), "no enabling known for the report")
        XCTAssertEqual(signatures, 0)
    }

    func testEveryStateIsJudgedAtEveryHeadAsTheVectorsSay() throws {
        var logs: [String: MembershipLog] = [:]
        var judged = 0
        for row in try v.list("judgements") where row["kind"] as? String == "state" {
            let key = "\(row["head"] ?? "")"
            let log = try logs[key] ?? v.log(at: row["head"])
            logs[key] = log
            let item = try XCTUnwrap(row["item"] as? String)
            let state = try v.state(item)
            var code: String?
            do { _ = try Custodian.KnownState.verified(statement: state.statement, signature: state.signature, log: log) }
            catch { code = atemCode(error) }
            XCTAssertEqual(code, row["code"] as? String, "\(item) at \(key)")
            judged += 1
        }
        XCTAssertEqual(judged, 264)
    }

    // MARK: The ops

    func testTheKeyOpsReadOrRefuseAsTheVectorsSay() throws {
        for row in try v.ops("key_info") {
            let valid = (try? keyInfoRead(messageJson: XCTUnwrap(row["text"] as? String))) != nil
            XCTAssertEqual(valid, row["valid"] as? Bool, "key_info \(row["name"] ?? "")")
        }
        for row in try v.ops("key_put_result") {
            let valid = (try? keyPutResultRead(messageJson: XCTUnwrap(row["text"] as? String))) != nil
            XCTAssertEqual(valid, row["valid"] as? Bool, "key_put_result \(row["name"] ?? "")")
        }
        let id = "aaaaaaaa-0000-4000-8000-0000000000f1"
        let get = try XCTUnwrap(v.ops("key_get").first?["text"] as? String)
        XCTAssertEqual(try canonicalJson(json: keyGetMessage(id: id)), try canonicalJson(json: get))
        let both = try XCTUnwrap(v.ops("key_put").first { $0["name"] as? String == "state_and_grants" }?["text"] as? String)
        XCTAssertEqual(try canonicalJson(json: keyPutMessage(id: id, state: v.state("S4"), grants: [v.grant("G2"), v.grant("G1")])),
            try canonicalJson(json: both))
        XCTAssertThrowsError(try keyPutMessage(id: id, state: nil, grants: [])) { XCTAssertEqual(atemCode($0), "malformed") }
        XCTAssertThrowsError(try keyPutMessage(id: id, state: nil, grants: Array(repeating: v.grant("G1"), count: 9))) {
            XCTAssertEqual(atemCode($0), "malformed")
        }
        XCTAssertTrue(keysAllowed(features: ["host.unlock", "host.keys"]))
        XCTAssertFalse(keysAllowed(features: ["host.unlock"]))

        // A result answers its put: the request's id, a state exactly when it had one, a result per grant.
        let answers = try XCTUnwrap((v.root["key_ops"] as? [String: Any])?["answers"] as? [[String: Any]])
        XCTAssertEqual(answers.count, 4)
        for row in answers {
            let result = try keyPutResultRead(messageJson: XCTUnwrap(row["result"] as? String))
            XCTAssertEqual(Custodian.answers(result, id: id, state: true, grants: 2), row["answers"] as? Bool)
        }
        let errors = try v.ops("errors")
        XCTAssertEqual(errors.map { Custodian.Refusal(code: $0["code"] as? String ?? "") }, [.notCustodian, .unsupported, .busy, .busy])
        XCTAssertEqual(Custodian.Refusal(code: "invalid_request"), .other("invalid_request"))

        // The replies arrive as `session` family events.
        let infoText = try XCTUnwrap(v.ops("key_info").first { $0["name"] as? String == "lacking" }?["text"] as? String)
        XCTAssertEqual(try Custodian.Reply.read(.family(family: "session", op: "key_info", json: infoText)), .info(try v.info("lacking")))
        let resultText = try XCTUnwrap(v.ops("key_put_result").first?["text"] as? String)
        XCTAssertEqual(try Custodian.Reply.read(.family(family: "session", op: "key_put_result", json: resultText)),
            .result(try keyPutResultRead(messageJson: resultText)))
        XCTAssertNil(try Custodian.Reply.read(.family(family: "session", op: "unlock_result", json: "{}")))
        XCTAssertNil(try Custodian.Reply.read(.family(family: "terminal", op: "key_info", json: infoText)))
        XCTAssertThrowsError(try Custodian.Reply.read(.family(family: "session", op: "key_info", json: "{}")))
    }

    func testTheMigrationReportsCheckOnlyWithTheirKidsKeyHostAndState() throws {
        let migration = try XCTUnwrap(v.root["migration_reports"] as? [String: Any])
        let reports = try XCTUnwrap(migration["reports"] as? [[String: Any]])
        for row in try XCTUnwrap(migration["checks"] as? [[String: Any]]) {
            let named = try XCTUnwrap(reports.first { $0["name"] as? String == row["report"] as? String })
            // A check's `remaining` stands in for the report's: the proof binds it.
            let report = KeyMigrationReport(kid: try XCTUnwrap(named["kid"] as? String),
                stateHash: try XCTUnwrap(named["state_hash"] as? String), remaining: try XCTUnwrap(row["remaining"] as? UInt64),
                keyProof: try XCTUnwrap(named["key_proof"] as? String))
            let verified = try keyVerifyMigrationReport(key: v.k(XCTUnwrap(row["k_kid"] as? String)), account: XCTUnwrap(row["account"] as? String),
                deviceId: XCTUnwrap(row["device_id"] as? String), kid: XCTUnwrap(row["kid"] as? String),
                stateHash: XCTUnwrap(row["state_hash"] as? String), report: report)
            XCTAssertEqual(verified, row["verified"] as? Bool, "\(row)")
        }
        XCTAssertEqual(try report.stateHash, try v.known("S4").stateHash)
    }

    // MARK: The answer

    func testTheDecisionTable() throws {
        let one = try head(8), two = try head(11), three = try head(17)
        let s2 = try v.known("S2"), s4 = try v.known("S4"), s5 = try v.known("S5"), s6 = try v.known("S6"), s21 = try v.known("S21")
        var tampered = try report
        tampered.keyProof = String(tampered.keyProof.reversed())
        let (k1, k2, k3) = (v.kid1, v.kid2, v.kid3)
        let leftOnOne = KeyMigrationReport(kid: k1, stateHash: try v.known("S1").stateHash, remaining: 5,
            keyProof: String(repeating: "0", count: 64))
        typealias Row = (String, Custodian, Custodian.Head, KeyInfoMessage, Custodian.Answer)
        let rows: [Row] = [
            // One listed kid: `on` at once.
            ("one kid, grant", try custodian(), one, try info(one, held: [], need: .grant), .put(state: .sign(.on, kid: k1), grants: [k1])),
            ("one kid, state", try custodian(), one, try info(one, held: [k1], need: .state), .put(state: .sign(.on, kid: k1), grants: [])),
            ("one kid, own on kept", try custodian(states: ["S1", "S2"]), one, try info(one, held: [k1], need: .state), .put(state: .send(s2), grants: [])),
            ("one kid, key not held", try custodian(keys: []), one, try info(one, held: [], need: .grant), .put(state: .sign(.on, kid: k1), grants: [])),
            ("one kid, on counts", try custodian(), one, try info(one, held: [k1], state: (k1, .on)), .nothing(.satisfied)),
            ("one kid, enabling counts", try custodian(), one, try info(one, held: [k1], state: (k1, .enabling)), .put(state: .sign(.on, kid: k1), grants: [])),
            // Several: `enabling` first, older kids while migrating.
            ("grant with enabling", try custodian(states: ["S4"]), two, try info(two, held: [k1], need: .grant), .put(state: .send(s4), grants: [k2])),
            ("grant, older lacking", try custodian(states: ["S4"]), two, try info(two, held: [], need: .grant), .put(state: .send(s4), grants: [k2, k1])),
            ("grant, no enabling", try custodian(), two, try info(two, held: [k1], need: .grant), .put(state: nil, grants: [k2])),
            ("grant, just committed", try custodian(committed: k2), two, try info(two, held: [k1], need: .grant),
             .put(state: .sign(.enabling, kid: k2), grants: [k2])),
            ("state, no enabling", try custodian(), two, try info(two, held: [k2, k1], need: .state), .nothing(.noEnabling)),
            ("state, another custodian's enabling", try custodian(states: ["S6"]), two, try info(two, held: [k2, k1], need: .state),
             .put(state: .send(s6), grants: [])),
            ("state, own enabling first", try custodian(states: ["S6", "S4"]), two, try info(two, held: [k2, k1], need: .state),
             .put(state: .send(s4), grants: [])),
            ("state, enabling by a removed manager", try custodian(states: ["S6"]), try head(12), try info(try head(12), held: [k2, k1], need: .state),
             .nothing(.noEnabling)),
            ("state, older lacking", try custodian(states: ["S4"]), two, try info(two, held: [k2], need: .state), .put(state: .send(s4), grants: [k1])),
            ("state, older retired", try custodian(states: ["S4"], retired: [k1]), two, try info(two, held: [k2], need: .state),
             .put(state: .send(s4), grants: [])),
            ("state, older not held", try custodian(keys: [k2], states: ["S4"]), two, try info(two, held: [k2], need: .state),
             .put(state: .send(s4), grants: [])),
            ("migrating", try custodian(states: ["S4"]), two, try info(two, held: [k2, k1], state: (k2, .enabling)), .nothing(.migrating)),
            ("migrating, older lacking", try custodian(states: ["S4"]), two, try info(two, held: [k2], state: (k2, .enabling)),
             .put(state: nil, grants: [k1])),
            ("on after the report", try custodian(states: ["S4"]), two,
             try info(two, held: [k2], state: (k2, .enabling), need: .on, migration: try report), .put(state: .sign(.on, kid: k2), grants: [])),
            ("on, own on kept", try custodian(states: ["S4", "S5"]), two,
             try info(two, held: [k2], state: (k2, .enabling), need: .on, migration: try report), .put(state: .send(s5), grants: [])),
            ("on, another custodian's enabling", try custodian(states: ["S6"]), two,
             try info(two, held: [k2], state: (k2, .enabling), need: .on, migration: try report), .nothing(.reportUnknown)),
            ("on, another kid's enabling", try custodian(states: ["S1"]), two,
             try info(two, held: [k2], state: (k2, .enabling), need: .on, migration: try report), .nothing(.reportUnknown)),
            ("on, key not held", try custodian(keys: [k1], states: ["S4"]), two,
             try info(two, held: [k2], state: (k2, .enabling), need: .on, migration: try report), .nothing(.keyNotHeld(k2))),
            ("on, proof refused", try custodian(states: ["S4"]), two,
             try info(two, held: [k2], state: (k2, .enabling), need: .on, migration: tampered), .nothing(.reportRefused)),
            // A report that left rows gets no `on`, even one this device already signed.
            ("rows left", try custodian(states: ["S4"]), two, try v.info("migrating_with_rows_left"), .nothing(.rowsLeft(37))),
            ("rows left, own on kept", try custodian(states: ["S4", "S5"]), two, try v.info("migrating_with_rows_left"),
             .nothing(.rowsLeft(37))),
            ("the most rows left", try custodian(states: ["S4"]), two, try v.info("migrating_with_the_most_rows_left"),
             .nothing(.rowsLeft(9_007_199_254_740_991))),
            ("one kid, rows left", try custodian(), one, try info(one, held: [k1], state: (k1, .enabling), migration: leftOnOne),
             .nothing(.rowsLeft(5))),
            ("on counts", try custodian(states: ["S4", "S5"]), two, try info(two, held: [k2], state: (k2, .on)), .nothing(.satisfied)),
            ("key not held, no enabling", try custodian(keys: [k1]), two, try info(two, held: [k1], need: .grant), .nothing(.keyNotHeld(k2))),
            ("key not held, older lacking", try custodian(keys: [k1], states: ["S4"]), two, try info(two, held: [], need: .grant),
             .put(state: .send(s4), grants: [k1])),
            ("the current kid retired", try custodian(states: ["S4"], retired: [k2]), two, try info(two, held: [], need: .grant),
             .nothing(.retiredKid)),
            // Three: the retired kid stays out.
            ("rotation after on", try custodian(states: ["S21"], retired: [k1]), three, try info(three, held: [], need: .grant),
             .put(state: .send(s21), grants: [k3, k2])),
            ("rotation, the host holds the old kids", try custodian(states: ["S21"], retired: [k1]), three,
             try info(three, held: [k2, k1], need: .grant), .put(state: .send(s21), grants: [k3])),
            // A host behind: answered for this head's current kid; its old `on` counts nothing here.
            ("host behind", try custodian(states: ["S4"]), two,
             try info(two, seq: 8, hash: one.hash, current: k1, held: [k1], state: (k1, .on)), .put(state: .send(s4), grants: [k2])),
            // Gates.
            ("frozen", try custodian(states: ["S4"]), { var h = two; h.frozen = true; return h }(), try info(two, held: [], need: .grant), .nothing(.frozen)),
            ("not a custodian", try custodian("dev-phone", states: ["S4"]), try head(11, device: "dev-phone"), try info(two, held: [], need: .grant),
             .nothing(.notCustodian)),
            ("another host", try custodian(states: ["S4"]), two, try info(two, host: "host-c", held: [], need: .grant), .nothing(.hostNotListed)),
            ("removed host", try custodian(states: ["S4"]), two, try info(two, host: "host-b", held: [], need: .grant), .nothing(.hostNotListed)),
            ("host ahead", try custodian(states: ["S4"]), two, try info(two, seq: 12, held: [], need: .grant), .nothing(.listBehind)),
            ("another hash", try custodian(states: ["S4"]), two, try info(two, hash: one.hash, held: [], need: .grant), .nothing(.headMismatch)),
            ("locked", try custodian(states: ["S4"]), two, try info(two, held: [], locked: true), .nothing(.locked)),
            ("no key yet", try custodian(), try head(7), try info(try head(7), held: []), .nothing(.noKey)),
        ]
        for (name, custodian, head, info, expected) in rows {
            XCTAssertEqual(custodian.answer(info, host: info.deviceId == "host-c" ? "host-a" : info.deviceId, head: head), expected, name)
        }
        XCTAssertEqual(try custodian(states: ["S4"]).answer(try info(two, held: [], need: .grant), host: "host-b", head: two),
            .nothing(.hostNotListed), "the channel's host")
    }

    func testNoOnIsSignedOrSentBesideAReportThatLeftRows() throws {
        let log = try v.log(head: 11)
        let left = try v.info("migrating_with_rows_left")
        XCTAssertTrue(try keyVerifyMigrationReport(key: v.k(v.kid2), account: v.account, deviceId: "host-a", kid: v.kid2,
            stateHash: v.known("S4").stateHash, report: XCTUnwrap(left.migration)), "the report checks")
        let subject = try custodian(states: ["S4", "S5"])
        XCTAssertThrowsError(try subject.put(.put(state: .sign(.on, kid: v.kid2), grants: []), info: left, log: log,
            signer: signer("dev-mac")))
        XCTAssertThrowsError(try subject.put(.put(state: .send(try v.known("S5")), grants: []), info: left, log: log,
            signer: signer("dev-mac")))
        XCTAssertEqual(signatures, 0)
        let none = try v.info("on_needed")
        XCTAssertEqual(subject.answer(none, host: "host-a", head: subject.head(log, host: "host-a")),
            .put(state: .send(try v.known("S5")), grants: []), "a later report that left none")
        XCTAssertNotNil(try subject.put(.put(state: .send(try v.known("S5")), grants: []), info: none, log: log,
            signer: signer("dev-mac")))
    }

    func testTheOwnersChoiceLetsAnOnPastAReportThatLeftRows() throws {
        let log = try v.log(head: 11), two = try head(11)
        let left = try v.info("migrating_with_rows_left")
        XCTAssertEqual(try custodian(states: ["S4"], leaveRowsFor: v.kid1).answer(left, host: "host-a", head: two),
            .nothing(.rowsLeft(37)), "a choice for another kid changes nothing")
        let subject = try custodian(states: ["S4"], leaveRowsFor: v.kid2)
        XCTAssertEqual(subject.answer(left, host: "host-a", head: two), .put(state: .sign(.on, kid: v.kid2), grants: []))
        XCTAssertNotNil(try subject.put(.put(state: .sign(.on, kid: v.kid2), grants: []), info: left, log: log,
            signer: signer("dev-mac")))
        XCTAssertEqual(signatures, 1)
        // The report must still check.
        var bad = left
        bad.migration?.keyProof = String(repeating: "0", count: 64)
        XCTAssertEqual(subject.answer(bad, host: "host-a", head: two), .nothing(.reportRefused))
        XCTAssertThrowsError(try subject.put(.put(state: .sign(.on, kid: v.kid2), grants: []), info: bad, log: log,
            signer: signer("dev-mac")))
        XCTAssertEqual(signatures, 1)
    }

    func testAnOnThatCountsRetiresTheOlderKidsForGood() throws {
        let two = try head(11), three = try head(17)
        let subject = try custodian(states: ["S4", "S5"])
        XCTAssertEqual(subject.retiring(try info(two, held: [v.kid2], state: (v.kid2, .on)), head: two), [v.kid1])
        XCTAssertEqual(subject.retiring(try info(two, held: [v.kid2], state: (v.kid2, .enabling)), head: two), [])
        XCTAssertEqual(subject.retiring(try info(three, held: [v.kid3], state: (v.kid3, .on)), head: three), [v.kid2, v.kid1])
        XCTAssertEqual(try custodian(retired: [v.kid1]).retiring(try info(three, held: [v.kid3], state: (v.kid3, .on)), head: three), [v.kid2])
        XCTAssertEqual(subject.retiring(try info(two, host: "host-b", held: [v.kid2], state: (v.kid2, .on)), head: two), [])
        // Even before the record holds it, a host counting `on` gets no older key.
        XCTAssertEqual(subject.answer(try info(two, held: [], state: (v.kid2, .on), need: .grant), host: "host-a", head: two),
            .put(state: nil, grants: [v.kid2]))
        XCTAssertEqual(Custodian.retired(byOn: v.kid1, listed: three.listed), [])
        XCTAssertEqual(Custodian.retired(byOn: "00000000", listed: three.listed), [])
    }

    /// The books' status steps, as a host would report them, answered by dev-mac holding every key.
    func testTheBooksRotationsAnsweredStepByStep() throws {
        let one = try head(8), two = try head(11), three = try head(17)
        var subject = try custodian()
        XCTAssertEqual(subject.answer(try info(one, held: [], need: .grant), host: "host-a", head: one),
            .put(state: .sign(.on, kid: v.kid1), grants: [v.kid1]), "first key")

        subject = try custodian(states: ["S2", "S4"])
        XCTAssertEqual(subject.answer(try info(two, held: [v.kid1], need: .grant), host: "host-a", head: two),
            .put(state: .send(try v.known("S4")), grants: [v.kid2]), "rotation: the grant and enabling")
        XCTAssertEqual(subject.answer(try info(two, held: [v.kid2, v.kid1], need: .state), host: "host-a", head: two),
            .put(state: .send(try v.known("S4")), grants: []), "rotation: enabling")
        XCTAssertEqual(subject.answer(try info(two, held: [v.kid2, v.kid1], state: (v.kid2, .enabling)), host: "host-a", head: two),
            .nothing(.migrating))
        XCTAssertEqual(subject.answer(try info(two, held: [v.kid2, v.kid1], state: (v.kid2, .enabling), need: .on,
            migration: try report), host: "host-a", head: two), .put(state: .sign(.on, kid: v.kid2), grants: []), "rotation: on")
        let on = try info(two, held: [v.kid2, v.kid1], state: (v.kid2, .on))
        XCTAssertEqual(subject.retiring(on, head: two), [v.kid1])
        XCTAssertEqual(subject.answer(on, host: "host-a", head: two), .nothing(.satisfied))

        subject = try custodian(states: ["S5", "S21"], retired: [v.kid1])
        XCTAssertEqual(subject.answer(try info(three, held: [v.kid2, v.kid1], need: .grant), host: "host-a", head: three),
            .put(state: .send(try v.known("S21")), grants: [v.kid3]), "the next rotation")
        XCTAssertEqual(subject.answer(try info(three, held: [v.kid3, v.kid2, v.kid1], state: (v.kid3, .enabling)), host: "host-a", head: three),
            .nothing(.migrating))
        XCTAssertEqual(subject.retiring(try info(three, held: [v.kid3, v.kid2, v.kid1], state: (v.kid3, .on)), head: three), [v.kid2])
    }

    // MARK: The put and its result

    func testThePutSignsAndSealsWhatTheAnswerSays() throws {
        let log = try v.log(head: 11)
        let subject = try custodian(states: ["S4"])
        let lacking = try v.info("lacking")
        let answer = subject.answer(lacking, host: "host-a", head: subject.head(log, host: "host-a"))
        XCTAssertEqual(answer, .put(state: .send(try v.known("S4")), grants: [v.kid2]))
        let put = try XCTUnwrap(try subject.put(answer, info: lacking, log: log, signer: signer("dev-mac")))
        XCTAssertEqual(put.state, try v.state("S4"))
        XCTAssertFalse(put.signed)
        XCTAssertEqual(put.grantKids, [v.kid2])
        XCTAssertEqual(put.items, [.state(.enabling, kid: v.kid2), .grant(kid: v.kid2)])
        let info = try keyGrantInfo(account: v.account, deviceId: "host-a", devicePub: v.hostPub, kid: v.kid2)
        XCTAssertEqual(try v.open(put.grants[0], info: info), try v.k(v.kid2))
        XCTAssertEqual(try keyGrantParse(statement: put.grants[0].statement).signer, "dev-mac")
        XCTAssertNoThrow(try keyPutMessage(id: "aaaaaaaa-0000-4000-8000-0000000000f1", state: put.state, grants: put.grants))
        XCTAssertEqual(signatures, 1)

        let onNeeded = try v.info("on_needed")
        let on = subject.answer(onNeeded, host: "host-a", head: subject.head(log, host: "host-a"))
        XCTAssertEqual(on, .put(state: .sign(.on, kid: v.kid2), grants: []))
        let signed = try XCTUnwrap(try subject.put(on, info: onNeeded, log: log, signer: signer("dev-mac")))
        XCTAssertTrue(signed.signed)
        XCTAssertTrue(signed.grants.isEmpty)
        let known = try XCTUnwrap(signed.known)
        XCTAssertEqual([known.mode, known.kid, known.signer] as [AnyHashable], [KeyModeKind.on, v.kid2, "dev-mac"])
        XCTAssertEqual(known.statement, try v.state("S5").statement)
        XCTAssertNoThrow(try keyCheckState(log: log, statement: known.statement, signature: known.signature))
        XCTAssertNil(try subject.put(.nothing(.satisfied), info: onNeeded, log: log, signer: signer("dev-mac")))
        XCTAssertThrowsError(try subject.put(on, info: onNeeded, log: log, signer: signer("dev-laptop")), "another device's signer")
    }

    func testAResultIsReadItemByItemAndAnAppliedOnRetiresTheOlderKids() throws {
        let log = try v.log(head: 11)
        let two = try head(11)
        let subject = try custodian(states: ["S4", "S5"])
        let info = try self.info(two, held: [], state: (v.kid2, .enabling), need: .on, migration: try report)
        let put = try XCTUnwrap(try subject.put(.put(state: .send(try v.known("S5")), grants: [v.kid2]), info: info, log: log,
            signer: signer("dev-mac")))
        let id = "aaaaaaaa-0000-4000-8000-0000000000f1"
        func result(_ state: String, _ grant: String, re: String = id) throws -> KeyPutResultInfo {
            try keyPutResultRead(messageJson: #"{"type":"session","data":{"v":1,"op":"key_put_result","id":"aaaaaaaa-0000-4000-8000-0000000000f2","re":"\#(re)","state":\#(state),"grants":[\#(grant)]}}"#)
        }
        let outcome = try XCTUnwrap(subject.outcome(try result(#"{"outcome":"applied"}"#, #"{"outcome":"pending","code":"locked"}"#),
            put: put, id: id, head: two))
        XCTAssertEqual(outcome.retire, [v.kid1])
        XCTAssertEqual(outcome.pending.map(\.item), [.grant(kid: v.kid2)])
        XCTAssertEqual(outcome.pending.first?.code, "locked")
        XCTAssertTrue(outcome.refused.isEmpty)
        let refused = try XCTUnwrap(subject.outcome(try result(#"{"outcome":"refused","code":"signer_not_manager"}"#, #"{"outcome":"duplicate"}"#),
            put: put, id: id, head: two))
        XCTAssertEqual(refused.retire, [])
        XCTAssertEqual(refused.refused.map(\.item), [.state(.on, kid: v.kid2)])
        XCTAssertEqual(try XCTUnwrap(subject.outcome(try result(#"{"outcome":"duplicate"}"#, #"{"outcome":"applied"}"#),
            put: put, id: id, head: two)).retire, [v.kid1])
        XCTAssertEqual(try XCTUnwrap(try custodian(retired: [v.kid1]).outcome(try result(#"{"outcome":"applied"}"#, #"{"outcome":"applied"}"#),
            put: put, id: id, head: two)).retire, [])
        XCTAssertNil(subject.outcome(try result(#"{"outcome":"applied"}"#, #"{"outcome":"applied"}"#, re: "aaaaaaaa-0000-4000-8000-0000000000f3"),
            put: put, id: id, head: two))
    }

    func testAnExchangePutsAgainOnlyWhatDidntWaitOnTheHost() throws {
        let s4 = try v.known("S4")
        var exchange = Custodian.Exchange()
        let first = Custodian.Answer.put(state: .send(s4), grants: [v.kid2, v.kid1])
        XCTAssertEqual(exchange.next(first), first)
        let results = [
            Custodian.Outcome.Result(item: .state(.enabling, kid: v.kid2), outcome: .applied, code: nil, detail: nil),
            .init(item: .grant(kid: v.kid2), outcome: .pending, code: "locked", detail: nil),
            .init(item: .grant(kid: v.kid1), outcome: .refused, code: "open_failed", detail: nil),
        ]
        exchange.record(Custodian.Outcome(results: results, retire: []))
        XCTAssertEqual(exchange.next(.put(state: nil, grants: [v.kid2, v.kid1])), .nothing(.waiting))
        XCTAssertEqual(exchange.next(.put(state: .send(s4), grants: [v.kid2])), .put(state: .send(s4), grants: []))
        XCTAssertEqual(exchange.next(.nothing(.migrating)), .nothing(.migrating))
        XCTAssertEqual(exchange.next(.put(state: .sign(.on, kid: v.kid2), grants: [])), .put(state: .sign(.on, kid: v.kid2), grants: []))
        XCTAssertEqual(exchange.next(.put(state: .sign(.on, kid: v.kid2), grants: [])), .put(state: .sign(.on, kid: v.kid2), grants: []))
        XCTAssertEqual(exchange.puts, Custodian.Exchange.maximumPuts)
        XCTAssertEqual(exchange.next(.put(state: .sign(.on, kid: v.kid2), grants: [])), .nothing(.waiting))
    }

    // MARK: The signer

    func testTheSignerTakesOnlyThisDevicesOwnV2Statements() throws {
        let log = try v.log(head: 11)
        let own = try keyStateRequest(log: log, signer: "dev-mac", mode: .enabling, kid: v.kid2).signingRequest(keyId: "dev-mac")
        let fresh = SignRequest(keyId: own.keyId, purpose: .keyState, freshConfirmation: true, label: own.label, input: own.input, bodyJson: nil)
        XCTAssertNoThrow(try RemoteKeySigner.validate(fresh, keyID: "dev-mac", signer: "dev-mac"), "KeyState is routine")
        let laptop = try keyStateRequest(log: log, signer: "dev-laptop", mode: .enabling, kid: v.kid2).signingRequest(keyId: "dev-mac")
        let grant = try keyGrantRequest(log: log, signer: "dev-mac", host: keyInfoHost(info: v.info("lacking")), kid: v.kid2, key: v.k(v.kid2))
            .signingRequest(keyId: "dev-mac")
        XCTAssertNoThrow(try RemoteKeySigner.validate(grant, keyID: "dev-mac", signer: "dev-mac"))
        func with(_ request: SignRequest, purpose: SigningPurpose? = nil, label: String? = nil, input: Data? = nil,
                  body: String? = nil, key: String? = nil) -> SignRequest {
            SignRequest(keyId: key ?? request.keyId, purpose: purpose ?? request.purpose, freshConfirmation: request.freshConfirmation,
                label: label ?? request.label, input: input ?? request.input, bodyJson: body ?? request.bodyJson)
        }
        for (name, bad) in [("channel", with(own, purpose: .channel)), ("unlock", with(own, purpose: .unlockGrant)),
                            ("grant label on a state", with(own, label: "atem-grant-v2")), ("v1 label", with(own, label: "atem-account-state-v1")),
                            ("state purpose on a grant", with(grant, purpose: .keyState, label: "atem-account-state-v2")),
                            ("another device's statement", laptop), ("body", with(own, body: "{}")), ("another key", with(own, key: "dev-phone")),
                            ("not a statement", with(own, input: Data("atem-account-state-v2".utf8))),
                            ("a v1 statement", with(own, input: try v.hex("S11", "statement_hex")))] {
            XCTAssertThrowsError(try RemoteKeySigner.validate(bad, keyID: "dev-mac", signer: "dev-mac"), name)
        }
        let request = try keyStateRequest(log: log, signer: "dev-laptop", mode: .enabling, kid: v.kid2)
        XCTAssertThrowsError(try signer("dev-mac").sign(request))
        XCTAssertEqual(signatures, 0)
        // A key that isn't the signer's in the list: the core's `bad_signature`.
        let wrong = RemoteKeySigner(deviceID: "dev-mac") { try self.v.provider("dev-phone").sign(request: SignRequest(keyId: "dev-phone",
            purpose: $0.purpose, freshConfirmation: $0.freshConfirmation, label: $0.label, input: $0.input, bodyJson: nil)) }
        XCTAssertThrowsError(try wrong.sign(keyStateRequest(log: log, signer: "dev-mac", mode: .enabling, kid: v.kid2))) {
            XCTAssertEqual(atemCode($0), "bad_signature")
        }
    }

    func testTheRelayClientSendsOnlyKeyOpsAndOnlyOnAReadyChannel() throws {
        let client = try RemoteRelayClient(relayURL: XCTUnwrap(URL(string: "https://station.invalid")),
            genesis: String(repeating: "a", count: 64), hostID: "host-a", accessToken: "token") { _ in }
        XCTAssertNil(client.sendKeys(.keyGet))
        XCTAssertNil(client.sendKeys(.keyPut(state: try v.state("S4"), grants: [])))
        XCTAssertNil(client.sendKeys(.list))
    }

    // MARK: Hints

    private func hintVectors() throws -> (push: [String: Any], log: MembershipLog, now: UInt64) {
        let push = try KeyVectors.load("r9-vectors-push-hint")
        let membership = try KeyVectors.load("r9-vectors-membership-log")
        let entries = try XCTUnwrap(membership["log"] as? [[String: Any]]).map { try CustodyVectors.json(XCTUnwrap($0["entry"])) }
        let log = try MembershipLog.verify(accountId: XCTUnwrap(membership["account_id"] as? String),
            genesisHash: XCTUnwrap(membership["genesis_hash"] as? String), entries: entries,
            now: HostClock(wallMs: 1_793_264_001_000, monoMs: 1000, bootId: "key-hints"))
        return (push, log, try XCTUnwrap(push["verifier_now"] as? UInt64))
    }

    private func hints(_ device: String, push: [String: Any]) throws -> RemoteKeyHints {
        let secret = try XCTUnwrap((push["recipient_secrets"] as? [String: Any])?[device] as? String)
        let provider = VectorKeyProvider(device: device, auth: P256.Signing.PrivateKey().rawRepresentation, enc: CustodyVectors.hex(secret))
        return RemoteKeyHints(device: device, encKeyID: "enc", provider: provider)
    }

    func testKeyNeededHintsOpenForTheirRecipientAndResolvedOnesWin() throws {
        let (push, log, now) = try hintVectors()
        let texts = try XCTUnwrap(push["key_needed"] as? [Any]).map { try CustodyVectors.json($0) }
        let details = try XCTUnwrap(push["key_needed_details"] as? [[String: Any]])
        XCTAssertEqual(texts.count, 5)
        func need(_ index: Int) throws -> KeyNeedRef { try verifyKeyHint(hintJson: texts[index], log: log, nowMs: now, verifier: .client).need() }
        func plain(_ index: Int) throws -> (String, KeyNeedKind) {
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(XCTUnwrap(details[index]["plain_jcs"] as? String).utf8)) as? [String: String])
            let need: KeyNeedKind = try XCTUnwrap(["grant": .grant, "state": .state, "on": .on][XCTUnwrap(object["need"])])
            return (try XCTUnwrap(object["kid"]), need)
        }
        let mac = try hints("dev-mac", push: push), phone = try hints("dev-phone", push: push)
        let (kid0, need0) = try plain(0), (kid1, need1) = try plain(1), (kid2, need2) = try plain(2)
        XCTAssertEqual(try mac.receive(texts[0], log: log, now: now), .open(try need(0), kid: kid0, need: need0, expiresAt: 1_793_264_907_000))
        XCTAssertNil(try mac.receive(texts[1], log: log, now: now), "dev-phone's")
        XCTAssertNil(try mac.receive(texts[0], log: log, now: now), "a repeat")
        XCTAssertEqual(try mac.receive(texts[2], log: log, now: now), .open(try need(2), kid: kid2, need: need2, expiresAt: 1_793_264_910_000))
        XCTAssertEqual([kid0, kid2], [v.kid2, v.kid2])
        XCTAssertEqual([need0, need2], [.grant, .on])
        XCTAssertFalse(mac.isResolved(try need(0)))
        XCTAssertEqual(try mac.receive(texts[3], log: log, now: now), .resolved(try need(3), .applied))
        XCTAssertEqual(try mac.receive(texts[4], log: log, now: now), .resolved(try need(4), .ended))
        XCTAssertTrue(mac.isResolved(try need(0)))
        XCTAssertNil(try mac.receive(texts[0], log: log, now: now), "an open after its resolved")

        XCTAssertEqual(try phone.receive(texts[3], log: log, now: now), .resolved(try need(1), .applied), "resolved first")
        XCTAssertNil(try phone.receive(texts[1], log: log, now: now))
        let late = try hints("dev-phone", push: push)
        XCTAssertEqual(try late.receive(texts[1], log: log, now: now), .open(try need(1), kid: kid1, need: need1, expiresAt: 1_793_264_907_000))
        XCTAssertNil(try late.receive(texts[0], log: log, now: now), "dev-mac's")

        // The relay's verdicts as the hints come, through the core's book.
        for row in try XCTUnwrap(push["key_needed_sequences"] as? [[String: Any]]) {
            let book = PushHintBook()
            var verdicts: [String] = []
            for index in try XCTUnwrap(row["hints"] as? [Int]) {
                switch try book.offerKey(hint: verifyKeyHint(hintJson: texts[index], log: log, nowMs: now, verifier: .relay)) {
                case .accepted: verdicts.append("accepted")
                case .idempotent: verdicts.append("idempotent")
                case .ignoredAfterResolved: verdicts.append("ignored_after_resolved")
                }
            }
            XCTAssertEqual(verdicts, row["verdicts"] as? [String], "\(row["name"] ?? "")")
        }
    }

    func testRefusedKeyHintsAreRefusedByTheReader() throws {
        let (push, log, _) = try hintVectors()
        let texts = try XCTUnwrap(push["key_needed"] as? [Any]).map { try CustodyVectors.json($0) }
        let cases = try XCTUnwrap(push["key_needed_invalid"] as? [[String: Any]])
        XCTAssertEqual(cases.count, 31)
        var refused = 0
        for row in cases {
            let name = "\(row["name"] ?? "")"
            let at = try XCTUnwrap(row["now"] as? UInt64)
            let expected = try XCTUnwrap(row["client"] as? String)
            let reader = try hints("dev-phone", push: push)
            for index in try XCTUnwrap(row["book"] as? [Int]) { _ = try reader.receive(texts[index], log: log, now: at) }
            do {
                _ = try reader.receive(CustodyVectors.json(XCTUnwrap(row["hint"])), log: log, now: at)
                XCTAssertEqual(expected, "accepted", name)
            } catch is RemoteKeyHints.OpenFailed {
                // Taken by the book; its seal (bound to the changed fields) is opened on the next copy.
                XCTAssertEqual(expected, "accepted", name)
            } catch {
                XCTAssertEqual(atemCode(error), expected, name)
                refused += 1
            }
        }
        XCTAssertEqual(refused, 25)
        // Another kind's verifier refuses the key hints.
        XCTAssertThrowsError(try verifyUnlockHint(hintJson: texts[0], log: log, nowMs: 1_793_264_005_000, verifier: .client)) {
            XCTAssertEqual(atemCode($0), "malformed")
        }
    }
}
