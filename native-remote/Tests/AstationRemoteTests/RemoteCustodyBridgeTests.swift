import AtemClient
import CryptoKit
import Foundation
import XCTest
@testable import AstationRemote

/// Custody copies built as a host builds them (the bindings carry no host builder): HPKE to the custodian's
/// `enc_key` under the core's seal `info`, then Ed25519 by the host's key over `enc(["atem-custody-v1", jcs(body)])`.
enum CustodyCopyMaker {
    static func copy(account: String, genesis: String, host: String, generation: UInt64 = 1, hostSecret: Data,
        unlockAuthPub: Data, custodian: String, encKid: String, sealTo: Data, epoch: UInt64 = 1, kid: String,
        storageKey: Data, createdAt: UInt64, head: LogHead) throws -> String {
        let rotation = CustodyRotation(accountId: account, genesisHash: genesis, hostId: host, hostTrustGen: generation,
            unlockAuthPub: unlockAuthPub, epoch: epoch, storageKid: kid, prevStorageKid: nil, createdAt: createdAt,
            signedAtHead: head)
        var sender = try HPKE.Sender(recipientKey: Curve25519.KeyAgreement.PublicKey(rawRepresentation: sealTo), ciphersuite: .Curve25519_SHA256_ChachaPoly,
            info: try custodySealInfo(rotation: rotation, custodian: CustodyCustodianRef(deviceId: custodian, encKid: encKid)))
        let ct = try sender.seal(storageKey, authenticating: Data())
        let enc = sender.encapsulatedKey
        let body: [String: Any] = ["type": "atem-custody", "v": 1, "account_id": account, "genesis_hash": genesis,
            "host_id": host, "host_trust_gen": generation, "unlock_auth_pub": RemoteRecoveryKit.base64URL(unlockAuthPub),
            "custodian": ["device_id": custodian, "enc_kid": encKid], "epoch": epoch, "storage_kid": kid,
            "key_check": try custodyKeyCheck(rotation: rotation, storageKey: storageKey), "created_at": createdAt,
            "signed_at_head": ["seq": head.seq, "hash": head.hash], "sealed_hash": custodySealedHash(enc: enc, ct: ct)]
        let jcs = try canonicalJson(json: CustodyVectors.json(body))
        let sig = try Curve25519.Signing.PrivateKey(rawRepresentation: hostSecret)
            .signature(for: encodeFields(fields: [Data("atem-custody-v1".utf8), Data(jcs.utf8)]))
        let b64 = RemoteRecoveryKit.base64URL
        return try canonicalJson(json: #"{"body":\#(jcs),"sig":"\#(b64(sig))","enc":"\#(b64(enc))","ct":"\#(b64(ct))"}"#)
    }

    /// `atem-unlock-request-v1`, its own signing input, signed by the host's unlock-auth key.
    static func request(account: String, host: String, kid: String, time: UInt64, unlockAuth: Data) throws -> (Data, Data) {
        var seconds = time.bigEndian
        let statement = encodeFields(fields: [Data("atem-unlock-request-v1".utf8), Data(account.utf8), Data(host.utf8),
            Data("boot-1".utf8), Data(), Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation,
            Data(repeating: 0xbb, count: 32), Data(bytes: &seconds, count: 8), Data(kid.utf8)])
        return (statement, try Curve25519.Signing.PrivateKey(rawRepresentation: unlockAuth).signature(for: statement))
    }
}

/// A custodian's key store whose HPKE open fails (`unavailable`) a number of times first.
final class FlakyCustodyKeys: AppKeyProvider, @unchecked Sendable {
    let inner: AppKeyProvider
    var failures: Int
    private(set) var opens = 0

    init(_ inner: AppKeyProvider, failures: Int) { self.inner = inner; self.failures = failures }
    func publicKey(keyId: String) throws -> PublicKeyData { try inner.publicKey(keyId: keyId) }
    func sign(request: SignRequest) throws -> Data { try inner.sign(request: request) }
    func x25519(keyId: String, peer: Data) throws -> Data { try inner.x25519(keyId: keyId, peer: peer) }
    func hpkeOpen(keyId: String, enc: Data, ct: Data, info: Data, aad: Data) throws -> Data {
        opens += 1
        if failures > 0 { failures -= 1; throw ProviderError.Failed(reason: "the key store is locked") }
        return try inner.hpkeOpen(keyId: keyId, enc: enc, ct: ct, info: info, aad: aad)
    }
}

/// A manager's X25519 `enc_key` as its key store.
final class EncKeys: AppKeyProvider, @unchecked Sendable {
    let enc: Curve25519.KeyAgreement.PrivateKey
    init(_ enc: Curve25519.KeyAgreement.PrivateKey) { self.enc = enc }
    func publicKey(keyId: String) throws -> PublicKeyData { PublicKeyData(alg: .x25519, raw: enc.publicKey.rawRepresentation) }
    func sign(request: SignRequest) throws -> Data { throw ProviderError.UnknownKey }
    func x25519(keyId: String, peer: Data) throws -> Data { throw ProviderError.UnknownKey }
    func hpkeOpen(keyId: String, enc encapsulated: Data, ct: Data, info: Data, aad: Data) throws -> Data {
        do {
            var recipient = try HPKE.Recipient(privateKey: enc, ciphersuite: .Curve25519_SHA256_ChachaPoly, info: info,
                encapsulatedKey: encapsulated)
            return try recipient.open(ct, authenticating: aad)
        } catch { throw ProviderError.OpenFailed }
    }
}

/// The bridge (e2e-encryption.md "The bridge while locked"): the core's bridge vectors on the receiving side, the
/// handing side's checks, and a manager handoff carrying twenty hosts' copies.
@MainActor
final class RemoteCustodyBridgeTests: XCTestCase {
    private var vectors: CustodyVectors!
    private let now: UInt64 = 1_793_264_500_000
    private let hostBKey = CustodyVectors.hex(String(repeating: "b1", count: 32))

    override func setUpWithError() throws { vectors = try CustodyVectors() }

    private func custodian(_ device: String, provider: AppKeyProvider? = nil, wall: UInt64? = nil,
        saved: ((Data) -> Void)? = nil) throws -> RemoteCustodian {
        let wall = wall ?? now
        return try RemoteCustodian(account: vectors.account, genesis: vectors.genesis, device: device, encKeyID: "enc",
            provider: provider ?? vectors.provider(device), persist: { saved?($0) }, wall: { wall })
    }

    private func input(_ device: String, _ field: String) throws -> Data {
        CustodyVectors.hex(try XCTUnwrap(try vectors.key(device)[field] as? String))
    }

    /// host-b's epoch-1 copy, sealed at head 12, for `custodian` under `encKid`, sealed to `sealTo`'s `enc_key`.
    private func hostBCopy(custodian: String, encKid: String, sealTo: String) throws -> String {
        let head = try vectors.log(head: 12).head()
        return try CustodyCopyMaker.copy(account: vectors.account, genesis: vectors.genesis, host: "host-b",
            hostSecret: input("host-b", "host_secret"), unlockAuthPub: input("host_b_unlock_auth", "pub"),
            custodian: custodian, encKid: encKid, sealTo: input(sealTo, "enc_pub"), kid: "e5f6a7b8",
            storageKey: hostBKey, createdAt: 1_793_264_300_000, head: head)
    }

    private func encKid(_ device: String) throws -> String { try XCTUnwrap(try vectors.key(device)["enc_kid"] as? String) }

    // MARK: The receiving side

    /// Every bridge vector through `receive`: the outcome and the floor it leaves.
    func testTheCoresBridgeVectorsThroughTheReceiver() throws {
        for row in try vectors.list("bridges") {
            let name = try XCTUnwrap(row["name"] as? String)
            let expect = try XCTUnwrap(row["expect"] as? [String: Any])
            let bridge = RemoteCustodyBridge(custody: try vectors.object(try XCTUnwrap(row["object"] as? String)),
                storageKey: CustodyVectors.hex(try XCTUnwrap(row["storage_key"] as? String)))
            let receiver = try custodian(try XCTUnwrap(row["receiver"] as? String))
            let receipt = try receiver.receive([bridge], from: try XCTUnwrap(row["handing"] as? String),
                log: vectors.log(head: try XCTUnwrap(row["head"] as? Int)))
            let refused = receipt.refused
            XCTAssertEqual(receipt.alarms, [], name)
            if expect["outcome"] as? String == "accepted" {
                XCTAssertEqual(refused, [], name)
                let after = try XCTUnwrap(expect["floor_after"] as? [String: Any])
                let floor = try XCTUnwrap(receiver.snapshot.hosts["host-b"]?.floor, name)
                XCTAssertEqual(floor.hostTrustGen, after["host_trust_gen"] as? UInt64, name)
                XCTAssertEqual(floor.epoch, after["epoch"] as? UInt64, name)
                XCTAssertEqual(floor.bodyHash, after["body_hash"] as? String, name)
                XCTAssertEqual(receiver.bridged(host: "host-b")?.storageKey, hostBKey, name)
            } else {
                XCTAssertEqual(refused, [.init(host: "host-b", code: try XCTUnwrap(expect["outcome"] as? String))], name)
                XCTAssertNil(receiver.snapshot.hosts["host-b"], "\(name): nothing refused is kept")
            }
        }
    }

    /// R1: a copy for the handing manager but not sealed to its `enc_key` is `not_for_this_key`, after both
    /// managers' `not_a_custodian`; on the handing side its own read refuses it, so it is never sent.
    func testACopyNotSealedToTheHandingManagersKeyIsNotForThisKey() async throws {
        let log = try vectors.log(head: 13)
        let honest = RemoteCustodyBridge(custody: try hostBCopy(custodian: "dev-phone", encKid: encKid("dev-phone"),
            sealTo: "dev-phone"), storageKey: hostBKey)
        XCTAssertEqual(try custodian("dev-newmac").receive([honest], from: "dev-phone", log: log).refused, [], "the builder's copy reads")

        let foreign = try hostBCopy(custodian: "dev-phone", encKid: encKid("dev-mac"), sealTo: "dev-mac")
        let bridge = RemoteCustodyBridge(custody: foreign, storageKey: hostBKey)
        XCTAssertEqual(try custodian("dev-newmac").receive([bridge], from: "dev-phone", log: log).refused,
            [.init(host: "host-b", code: "not_for_this_key")])
        XCTAssertEqual(try custodian("dev-desk").receive([bridge], from: "dev-phone", log: log).refused,
            [.init(host: "host-b", code: "not_a_custodian")], "the receiver's standing comes first")

        let handing = try custodian("dev-phone")
        let handover = try await handing.handover(log: log, fetch: { $0 == "host-b" ? foreign : nil }, notify: { _ in })
        let bridging = try handover.bridges(to: "dev-newmac", log: log)
        XCTAssertEqual(bridging.bridges, [])
        XCTAssertEqual(bridging.leftOut, [.init(host: "host-b", code: "not_for_this_key")])
    }

    /// A promoted custodian with no copy of its own answers from the bridge, and the host accepts its grant by
    /// its standing. A copy of its own at the same order reads `conflict` and still answers from the bridged
    /// key; a newer one replaces the bridge.
    func testAPromotedCustodianAnswersFromTheBridgeUntilACopyOfItsOwn() async throws {
        let log = try vectors.log(head: 13)
        let provider = try vectors.provider("dev-newmac")
        var saves = 0
        let receiver = try custodian("dev-newmac", provider: provider, saved: { _ in saves += 1 })
        let bridge = RemoteCustodyBridge(custody: try vectors.object("hostb-e1-dev-mac"), storageKey: hostBKey)
        XCTAssertEqual(try receiver.receive([bridge], from: "dev-mac", log: log).refused, [])
        let afterFirst = saves
        XCTAssertEqual(try receiver.receive([bridge], from: "dev-mac", log: log).refused, [])
        XCTAssertEqual(saves, afterFirst, "taking the same bridge again changes nothing")

        var sent: [UnlockAnswerBody] = []
        var prompts: [(RemoteUnlockCustodian.Prompt, (RemoteUnlockCustodian.Decision) -> Void)] = []
        let flow = RemoteUnlockCustodian(custodian: receiver, environment: .init(
            log: { log }, refreshLog: { log }, fetchCopy: { _, _ in nil }, keyID: "dev-newmac",
            sign: { request, confirmed, log in
                try signUnlockGrant(provider: provider, request: request, confirmed: confirmed, log: log, clock: receiver)
            },
            present: { prompt, decide in prompts.append((prompt, decide)); return {} },
            send: { _, _, body in sent.append(body) }, revoke: { _, _ in }, notify: { _ in }, after: { _, _ in }))
        let (statement, signature) = try CustodyCopyMaker.request(account: vectors.account, host: "host-b", kid: "e5f6a7b8",
            time: now / 1000, unlockAuth: input("host_b_unlock_auth", "seed"))
        flow.request(unlockID: "3f2a9c4e-8b1d-4e6f-9a7b-2c5d8e1f4a6b", statement: statement, signature: signature, via: .link("c"))
        for _ in 0..<200 where prompts.isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(prompts.first?.0.hostID, "host-b")
        prompts.first?.1(.approve([.fresh]))
        guard case .grant(let wire)? = sent.first else { return XCTFail("a grant from the bridged copy: \(sent)") }
        let checked = try unlockCheckGrant(log: log, grant: wire, request: statement, accountId: vectors.account, deviceId: "host-b")
        XCTAssertEqual(checked.storageKid(), "e5f6a7b8")

        // The receiver's own copy at the bridged order: another body, so `conflict`, answered from the bridge.
        let own = try hostBCopy(custodian: "dev-newmac", encKid: encKid("dev-newmac"), sealTo: "dev-newmac")
        guard case .fallback(let held?, let code, false) = try receiver.read(own, log: log) else { return XCTFail("conflict") }
        XCTAssertEqual(code, "conflict")
        XCTAssertEqual(held.storageKey, hostBKey)
        XCTAssertNotNil(receiver.bridged(host: "host-b"))

        // A copy of its own at a higher order replaces the bridge.
        let head = try vectors.log(head: 13).head()
        let next = try CustodyCopyMaker.copy(account: vectors.account, genesis: vectors.genesis, host: "host-b",
            hostSecret: input("host-b", "host_secret"), unlockAuthPub: input("host_b_unlock_auth", "pub"),
            custodian: "dev-newmac", encKid: encKid("dev-newmac"), sealTo: input("dev-newmac", "enc_pub"), epoch: 2,
            kid: "f6a7b8c9", storageKey: Data(repeating: 0xb2, count: 32), createdAt: 1_793_264_400_000, head: head)
        guard case .held(let newer, _) = try receiver.read(next, log: log) else { return XCTFail("its own copy") }
        XCTAssertEqual(newer.storageKey, Data(repeating: 0xb2, count: 32))
        XCTAssertNil(receiver.bridged(host: "host-b"))
        XCTAssertEqual(try receiver.receive([bridge], from: "dev-mac", log: log).refused, [.init(host: "host-b", code: "stale")])
    }

    // MARK: The handing side

    /// The handing manager reads its own copy and checks it for each receiver; a copy refused is left out.
    func testTheHandingSideChecksEachCopyForItsReceiver() async throws {
        let log = try vectors.log(head: 13)
        let handing = try custodian("dev-mac")
        let copy = try vectors.object("hostb-e1-dev-mac")
        var notices: [RemoteUnlockCustodian.Notice] = []
        let handover = try await handing.handover(log: log, fetch: { $0 == "host-b" ? copy : nil }, notify: { notices.append($0) })
        let bridging = try handover.bridges(to: "dev-newmac", log: log)
        XCTAssertEqual(bridging.bridges, [RemoteCustodyBridge(custody: copy, storageKey: hostBKey)])
        XCTAssertEqual(bridging.leftOut, [])
        XCTAssertEqual(try handover.bridges(to: "dev-desk", log: log).leftOut, [.init(host: "host-b", code: "not_a_custodian")])
        XCTAssertTrue(notices.isEmpty)

        // Before dev-newmac's promotion it isn't a custodian, so nothing is sent to it.
        let before = try vectors.log(head: 12)
        let early = try await handing.handover(log: before, fetch: { $0 == "host-b" ? copy : nil }, notify: { _ in })
        XCTAssertEqual(try early.bridges(to: "dev-newmac", log: before),
            RemoteCustodyBridging(bridges: [], leftOut: [.init(host: "host-b", code: "not_a_custodian")]))

        // A copy larger than an honest host writes isn't handed on. The size is the bridge's as the sealed part
        // encodes it: newlines the core reads as whitespace take two bytes each there.
        let padded = "{" + String(repeating: "\n", count: 600) + copy.dropFirst()
        XCTAssertLessThan(padded.utf8.count, RemoteCustodyBridge.maximumEncodedBytes)
        XCTAssertGreaterThan(try RemoteCustodyBridge(custody: padded, storageKey: hostBKey).encodedBytes(),
            RemoteCustodyBridge.maximumEncodedBytes)
        let large = try await custodian("dev-mac").handover(log: log, fetch: { _ in padded }, notify: { _ in })
        XCTAssertEqual(try large.bridges(to: "dev-newmac", log: log).leftOut, [.init(host: "host-b", code: "too_large")])
    }

    /// A copy that can't be fetched is left out and the rest go on; after a failure that is the Station's,
    /// nothing more is fetched. Another host's copy served in a host's slot is left out, not read.
    func testAFailedFetchLeavesOnlyItsCopiesOut() async throws {
        let (f, copies, keys) = try manyHosts(6)
        let manager = try manager(f)
        var fetched: [String] = []
        let handover = try await manager.handover(log: f.log, fetch: { host in
            fetched.append(host)
            switch host {
            case "host-02": return copies["host-04"]
            case "host-03": throw RemoteCustodyStationError.refused(500, "internal")
            case "host-05": throw RemoteCustodyStationError.unavailable
            default: return copies[host]
            }
        }, notify: { _ in })
        XCTAssertEqual(fetched, ["host-01", "host-02", "host-03", "host-04", "host-05"])
        let bridging = try handover.bridges(to: "phone-ios", log: f.log)
        XCTAssertEqual(bridging.bridges.map { try? $0.host() }, ["host-01", "host-04"])
        XCTAssertEqual(bridging.bridges.map { try? $0.key() }, [keys["host-01"], keys["host-04"]])
        XCTAssertEqual(bridging.leftOut, [.init(host: "host-02", code: "not_this_host"),
            .init(host: "host-03", code: "fetch_failed"), .init(host: "host-05", code: "station_unavailable"),
            .init(host: "host-06", code: "station_unavailable")])
    }

    /// R2: a key store that fails is `unavailable`: read again, and if it still fails the handoff waits.
    func testAKeyStoreFailureIsReadAgainThenTheHandoffWaits() async throws {
        let log = try vectors.log(head: 13)
        let copy = try vectors.object("hostb-e1-dev-mac")
        let once = FlakyCustodyKeys(try vectors.provider("dev-mac"), failures: 1)
        let handover = try await custodian("dev-mac", provider: once).handover(log: log,
            fetch: { $0 == "host-b" ? copy : nil }, notify: { _ in })
        XCTAssertEqual(once.opens, 2)
        XCTAssertEqual(try handover.bridges(to: "dev-newmac", log: log).bridges.count, 1)

        let locked = FlakyCustodyKeys(try vectors.provider("dev-mac"), failures: .max)
        do {
            _ = try await custodian("dev-mac", provider: locked).handover(log: log, fetch: { $0 == "host-b" ? copy : nil },
                notify: { _ in })
            XCTFail("a key store that keeps failing decides nothing")
        } catch { XCTAssertEqual(error as? RemoteCustodianError, .keyStoreUnavailable) }
        XCTAssertEqual(locked.opens, 2)
    }

    // MARK: A handoff carrying twenty hosts

    /// Twenty hosts' copies go in one handoff within the app's and the Station's limits (v1's 9,000 bytes held
    /// about eight); a forged copy is left out and reported, and the new manager takes the rest as its floors.
    func testATwentyHostHandoffCarriesEveryReadableCopy() async throws {
        // host-07's copy is signed by another key: the read refuses it.
        let (f, copies, keys) = try manyHosts(21, forged: ["host-07"])
        let manager = try manager(f)
        let handover = try await manager.handover(log: f.log, fetch: { copies[$0] }, notify: { _ in })
        let bridging = try handover.bridges(to: "phone-ios", log: f.log)
        XCTAssertEqual(bridging.bridges.count, 20)
        XCTAssertEqual(bridging.leftOut, [.init(host: "host-07", code: "bad_signature")])

        let handoff = try f.seal(keys: [], custody: bridging.bridges)
        let json = try handoff.json()
        let sealed = try XCTUnwrap(RemoteRecoveryKit.decodeBase64URL(handoff.ciphertext,
            count: handoff.ciphertext.utf8.count * 3 / 4))
        XCTAssertGreaterThan(sealed.count, 12_000, "beyond v1's caps")
        XCTAssertLessThanOrEqual(sealed.count, RemoteManagerHandoff.maximumPayloadBytes + 16)
        XCTAssertLessThanOrEqual(json.utf8.count, RemoteManagerHandoff.maximumBytes)
        let received = try RemoteManagerHandoff(json: json)
        let authority = try f.open(received)
        XCTAssertEqual(authority.custody, bridging.bridges)

        let phone = try RemoteCustodian(account: "account-a", genesis: f.log.genesisHash(), device: "phone-ios",
            encKeyID: "enc", provider: EncKeys(Curve25519.KeyAgreement.PrivateKey()), persist: { _ in },
            wall: { f.now.wallMs + 1_000 })
        XCTAssertEqual(try phone.receive(authority.custody, from: received.signer, log: f.log).refused, [])
        for host in copies.keys where host != "host-07" {
            XCTAssertEqual(phone.bridged(host: host)?.storageKey, keys[host], host)
        }
        XCTAssertNil(phone.bridged(host: "host-07"))
    }

    /// The sealed part's limits: one bridge per host, at most the list's 64, each a copy of an honest size.
    func testTheHandoffRefusesABridgeOfAnotherShape() throws {
        let f = try HandoffFixture()
        let copy = try vectors.object("hostb-e1-dev-mac")
        let bridge = RemoteCustodyBridge(custody: copy, storageKey: hostBKey)
        let handoff = try f.seal(keys: [], custody: [bridge])
        XCTAssertEqual(try f.open(handoff).custody, [bridge])
        XCTAssertThrowsError(try f.changed(handoff) { value in
            var context = value["context"] as! [String: Any]
            context["version"] = 1
            value["context"] = context
        }, "v2 only")
        let sixtyFive = try (1...65).map { try honestBridge(host: String(format: "host-%02d", $0), f: f) }
        XCTAssertNoThrow(try f.seal(keys: [], custody: Array(sixtyFive.prefix(64))))
        for custody in [
            [bridge, bridge],
            [RemoteCustodyBridge(custody: copy, storageKey: Data(count: 16))],
            [RemoteCustodyBridge(custody: "{}", storageKey: hostBKey)],
            [RemoteCustodyBridge(custody: copy + String(repeating: " ", count: 2_048), storageKey: hostBKey)],
            sixtyFive
        ] {
            XCTAssertThrowsError(try f.seal(keys: [], custody: custody))
        }
    }

    /// 64 bridges at the encoded limit (their copies' quotes escaped), and 32 keys with 128-byte kids.
    private func largest(_ f: HandoffFixture) throws -> (bridges: [RemoteCustodyBridge], keys: [AccountKey]) {
        let bridges = try (1...64).map { index -> RemoteCustodyBridge in
            let honest = try honestBridge(host: String(format: "h%02d-", index) + String(repeating: "x", count: 124), f: f)
            let room = RemoteCustodyBridge.maximumEncodedBytes - (try honest.encodedBytes())
            XCTAssertGreaterThan(room, 300, "an honest copy with 128-byte ids is well under the limit")
            let padded = RemoteCustodyBridge(custody: "{" + String(repeating: " ", count: room) + honest.custody.dropFirst(),
                storageKey: try honest.key())
            XCTAssertEqual(try padded.encodedBytes(), RemoteCustodyBridge.maximumEncodedBytes)
            return padded
        }
        return (bridges, (1...32).map { AccountKey(kid: String(format: "%02d", $0) + String(repeating: "k", count: 126),
            k: Data(repeating: UInt8($0), count: 32)) })
    }

    /// The largest sealed part without credential keys, built through the encoders. It seals, travels and opens.
    func testTheLargestSealedPartFits() throws {
        let f = try HandoffFixture()
        let (bridges, keys) = try largest(f)
        XCTAssertEqual(try RemoteManagerHandoff.fit(bridges, keys: keys), .init(bridges: bridges, leftOut: []))

        let handoff = try f.seal(keys: keys, custody: bridges)
        let sealed = try XCTUnwrap(RemoteRecoveryKit.decodeBase64URL(handoff.ciphertext,
            count: handoff.ciphertext.utf8.count * 3 / 4))
        XCTAssertGreaterThan(sealed.count, 130_000)
        XCTAssertLessThanOrEqual(sealed.count, RemoteManagerHandoff.maximumPayloadBytes + 16)
        let json = try handoff.json()
        XCTAssertLessThanOrEqual(json.utf8.count, RemoteManagerHandoff.maximumBytes)
        let authority = try f.open(RemoteManagerHandoff(json: json))
        XCTAssertEqual(authority.custody, bridges)
        XCTAssertEqual(authority.keys.count, 32)

        // What would take the sealed part past its limit, or past 64 hosts, is left out rather than failing the seal.
        // The sealed part less 61 bridges and their commas: room for exactly three.
        let small = try RemoteManagerHandoff.fit(bridges, keys: keys,
            maximum: sealed.count - 16 - 61 * (RemoteCustodyBridge.maximumEncodedBytes + 1))
        XCTAssertEqual(small.bridges, Array(bridges.prefix(3)))
        XCTAssertEqual(small.leftOut.count, 61)
        XCTAssertEqual(Set(small.leftOut.map(\.code)), ["too_large"])
        XCTAssertNoThrow(try f.seal(keys: keys, custody: small.bridges))
        let extra = try honestBridge(host: "host-65", f: f)
        let many = try RemoteManagerHandoff.fit(bridges + [extra, bridges[0]], keys: keys)
        XCTAssertEqual(many.bridges, bridges)
        XCTAssertEqual(many.leftOut, [.init(host: "host-65", code: "too_many"),
            .init(host: try bridges[0].host(), code: "duplicate")])
    }

    /// Beside all of that, 1,024 credential scope keys with 256-byte ids: it still seals, travels and opens within
    /// the limits. When the room is short the custody copies give way, never the credential keys.
    func testTheLargestSealedPartWithCredentialKeysFits() throws {
        XCTAssertEqual(RemoteManagerHandoff.maximumPayloadBytes, 524_288)
        XCTAssertEqual(RemoteManagerHandoff.maximumBytes, 720_896)
        let f = try HandoffFixture()
        let (bridges, keys) = try largest(f)
        let credentials = RemoteCredentialKeySet.sample(repos: 1_023, idBytes: 256)
        XCTAssertEqual(credentials.scopes.count, RemoteCredentialKeySet.maximumScopes)
        XCTAssertEqual(try RemoteManagerHandoff.fit(bridges, keys: keys, credentials: credentials), .init(bridges: bridges, leftOut: []))

        let handoff = try f.seal(keys: keys, custody: bridges, credentials: credentials)
        let sealed = try XCTUnwrap(RemoteRecoveryKit.decodeBase64URL(handoff.ciphertext,
            count: handoff.ciphertext.utf8.count * 3 / 4))
        XCTAssertGreaterThan(sealed.count, 500_000)
        XCTAssertLessThanOrEqual(sealed.count, RemoteManagerHandoff.maximumPayloadBytes + 16)
        let json = try handoff.json()
        XCTAssertLessThanOrEqual(json.utf8.count, RemoteManagerHandoff.maximumBytes)
        let authority = try f.open(RemoteManagerHandoff(json: json))
        XCTAssertEqual(authority.credentials, credentials)
        XCTAssertEqual(authority.custody, bridges)
        XCTAssertEqual(authority.keys.count, 32)

        // Room for the keys, the credential keys and three bridges: the other 61 are left out.
        let small = try RemoteManagerHandoff.fit(bridges, keys: keys, credentials: credentials,
            maximum: sealed.count - 16 - 61 * (RemoteCustodyBridge.maximumEncodedBytes + 1))
        XCTAssertEqual(small.bridges, Array(bridges.prefix(3)))
        XCTAssertEqual(Set(small.leftOut.map(\.code)), ["too_large"])
        XCTAssertEqual(try f.open(f.seal(keys: keys, custody: small.bridges, credentials: credentials)).credentials, credentials)
        // The room the handoff had before credential keys holds them with no bridge at all.
        let none = try RemoteManagerHandoff.fit(bridges, keys: keys, credentials: credentials, maximum: 163_840)
        XCTAssertEqual(none.bridges, [])
        XCTAssertEqual(none.leftOut.count, 64)

        // Past the sealed part's limit nothing is sealed, and a wire object past its limit isn't read.
        let kids = (0..<6_000).map { String(format: "%08x", 0x1000_0000 + $0) }
        let over = RemoteCredentialKeySet.sample(repos: 1_023, idBytes: 256, used: kids)
        XCTAssertThrowsError(try f.seal(keys: keys, custody: bridges, credentials: over)) {
            XCTAssertEqual($0 as? RemoteDeviceEnrollmentError, .invalidMessage)
        }
        XCTAssertThrowsError(try RemoteManagerHandoff(json: json
            + String(repeating: " ", count: RemoteManagerHandoff.maximumBytes + 1 - json.utf8.count)))
    }

    // MARK: Release alarms

    /// A bridge raises the release alarm a read would, once: a floor it sets would otherwise hide the alarm from
    /// the receiver's own copy at that order, which reads `conflict`.
    func testABridgeRaisesTheReleaseAlarm() throws {
        let log = try vectors.log(head: 13)
        let epoch2 = try CustodyCopyMaker.copy(account: vectors.account, genesis: vectors.genesis, host: "host-b",
            hostSecret: input("host-b", "host_secret"), unlockAuthPub: input("host_b_unlock_auth", "pub"),
            custodian: "dev-mac", encKid: encKid("dev-mac"), sealTo: input("dev-mac", "enc_pub"), epoch: 2,
            kid: "f6a7b8c9", storageKey: Data(repeating: 0xb2, count: 32), createdAt: 1_793_264_400_000, head: log.head())
        var state = RemoteCustodyState(account: vectors.account, genesis: vectors.genesis, device: "dev-newmac")
        // dev-newmac released epoch 1's kid more than 10 minutes after epoch 2 was made.
        state.hosts["host-b"] = .init(releases: [.init(UnlockReleased(hostTrustGen: 1, epoch: 1, storageKid: "e5f6a7b8",
            createdAt: 1_793_264_300_000, releasedAt: 1_793_265_000_001))])
        let receiver = try RemoteCustodian(account: vectors.account, genesis: vectors.genesis, device: "dev-newmac",
            encKeyID: "enc", provider: vectors.provider("dev-newmac"), checkpoint: JSONEncoder().encode(state),
            persist: { _ in }, wall: { 1_793_265_100_000 })
        let bridge = RemoteCustodyBridge(custody: epoch2, storageKey: Data(repeating: 0xb2, count: 32))
        let receipt = try receiver.receive([bridge], from: "dev-mac", log: log)
        XCTAssertEqual(receipt.refused, [])
        XCTAssertEqual(receipt.alarms.map(\.released), ["e5f6a7b8"])
        XCTAssertEqual(receipt.alarms.first?.host, "host-b")
        XCTAssertEqual(receiver.bridged(host: "host-b")?.storageKey, Data(repeating: 0xb2, count: 32))
        XCTAssertEqual(try receiver.receive([bridge], from: "dev-mac", log: log), .init(refused: [], alarms: []),
            "raised once")
    }

    // MARK: Helpers

    /// `count` hosts added to a fixture's list, each with a copy sealed to manager-a (`forged` ones signed by
    /// another key) and its storage key.
    private func manyHosts(_ count: Int, forged: Set<String> = []) throws
        -> (HandoffFixture, copies: [String: String], keys: [String: Data]) {
        let f = try HandoffFixture()
        var hostKeys: [String: Curve25519.Signing.PrivateKey] = [:]
        for index in 1...count {
            let host = String(format: "host-%02d", index), key = Curve25519.Signing.PrivateKey()
            hostKeys[host] = key
            try f.append(["action": "add_host", "host": ["host_id": host, "host_trust_gen": 1,
                "host_key": ["alg": "ed25519", "pub": RemoteRecoveryKit.base64URL(key.publicKey.rawRepresentation)]]])
        }
        let managerKid = try XCTUnwrap(custodyCustodians(log: f.log).first { $0.deviceId == "manager-a" }?.encKid)
        var copies: [String: String] = [:], keys: [String: Data] = [:]
        for (host, key) in hostKeys {
            keys[host] = RemoteEnrollmentCoding.random()
            let signer = forged.contains(host) ? Curve25519.Signing.PrivateKey() : key
            copies[host] = try CustodyCopyMaker.copy(account: "account-a", genesis: f.log.genesisHash(), host: host,
                hostSecret: signer.rawRepresentation, unlockAuthPub: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation,
                custodian: "manager-a", encKid: managerKid, sealTo: f.managerEnc.publicKey.rawRepresentation,
                kid: String(format: "%08x", host.hashValue & 0x7fffffff), storageKey: keys[host]!, createdAt: f.now.wallMs,
                head: f.log.head())
        }
        return (f, copies, keys)
    }

    private func manager(_ f: HandoffFixture) throws -> RemoteCustodian {
        try RemoteCustodian(account: "account-a", genesis: f.log.genesisHash(), device: "manager-a", encKeyID: "enc",
            provider: EncKeys(f.managerEnc), persist: { _ in }, wall: { f.now.wallMs + 1_000 })
    }

    /// A copy shaped as an honest host writes it, for `host`, with a 128-byte custodian id.
    private func honestBridge(host: String, f: HandoffFixture) throws -> RemoteCustodyBridge {
        let key = RemoteEnrollmentCoding.random()
        let copy = try CustodyCopyMaker.copy(account: "account-a", genesis: f.log.genesisHash(), host: host,
            hostSecret: Curve25519.Signing.PrivateKey().rawRepresentation,
            unlockAuthPub: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation,
            custodian: "m-" + String(repeating: "c", count: 126), encKid: "0123456789abcdef",
            sealTo: f.managerEnc.publicKey.rawRepresentation, kid: "0a1b2c3d", storageKey: key, createdAt: f.now.wallMs,
            head: f.log.head())
        return RemoteCustodyBridge(custody: copy, storageKey: key)
    }
}
