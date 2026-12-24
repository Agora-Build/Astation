import AstationRemote
import AtemClient
import CryptoKit
import XCTest
@testable import Menubar

/// The Mac as a custodian, with the core's custody vectors (native-remote's custody-v1.json) and the
/// vectors' dev-mac keys behind the Mac's identity.
@MainActor
final class AtemCustodyControllerTests: XCTestCase {
    private var root: [String: Any] = [:]
    private var account = ""
    private var genesis = ""
    private var identity: AtemE2EIdentity!
    private var keys: AstationCustodyKeyProvider!
    private var head = 7
    private var wall: UInt64 = 1_793_264_160_000
    private var stored: Data?
    private var linkSent: [(AstationMessage, AtemVerificationRoute)] = []
    private var channelSent: [(String, RemoteAgentOperation)] = []
    private var prompts: [(prompt: RemoteUnlockCustodian.Prompt, decide: (RemoteUnlockCustodian.Decision) -> Void)] = []
    private var dismissed: [String] = []
    private var revoked: [(String, UInt64)] = []
    private var station: FakeStation!
    private var flaky: FlakyKeys?
    private var notices: [RemoteUnlockCustodian.Notice] = []
    private var storeFails = false
    private var messages: [RemoteAstationMessage] = []
    /// Custody starts: each one offers a saved host removal again.
    private var starts = 0

    private let first = "3f2a9c4e-8b1d-4e6f-9a7b-2c5d8e1f4a6b"
    private let second = "0b6d1c2e-4f5a-4b7c-8d9e-1a2b3c4d5e6f"
    private let route = AtemVerificationRoute(clientId: "client-1", connectionId: "conn-1", deviceId: "host-a", deviceName: "Host A")

    final class FakeStation: RemoteCustodyStation, @unchecked Sendable {
        var copies: [String: String] = [:]
        var hints: [String] = []
        var reads: [(host: String, challenge: String, signature: Data)] = []
        var hintsError: Error?
        var copyError: Error?
        func challenge(genesis: String, device: String) async throws -> String {
            String(repeating: "CQ", count: 21) + "CQ"
        }
        func copy(genesis: String, host: String, device: String, challenge: String, signature: Data) async throws -> String? {
            reads.append((host, challenge, signature))
            if let copyError { throw copyError }
            return copies[host]
        }
        var taskHintTexts: [String] = []
        func taskHints(genesis: String, device: String) async throws -> [String] { taskHintTexts }
        var messageHintTexts: [String] = []
        func messageHints(genesis: String, device: String) async throws -> [String] { messageHintTexts }
        var keyHintTexts: [String] = []
        func keyHints(genesis: String, device: String) async throws -> [String] { keyHintTexts }
        func unlockHints(genesis: String, device: String) async throws -> [String] {
            if let hintsError { throw hintsError }
            return hints
        }
    }

    /// The Mac's keys, with a key store that can refuse to open.
    final class FlakyKeys: AstationCustodyKeys, @unchecked Sendable {
        let keys: AstationCustodyKeyProvider
        var openFails = false
        init(_ keys: AstationCustodyKeyProvider) { self.keys = keys }
        var keyID: String { keys.keyID }
        var approval: RemoteUnlockGrantApproval { keys.approval }
        func signRead(_ input: Data) throws -> Data { try keys.signRead(input) }
        func publicKey(keyId: String) throws -> PublicKeyData { try keys.publicKey(keyId: keyId) }
        func sign(request: SignRequest) throws -> Data { try keys.sign(request: request) }
        func x25519(keyId: String, peer: Data) throws -> Data { try keys.x25519(keyId: keyId, peer: peer) }
        func hpkeOpen(keyId: String, enc: Data, ct: Data, info: Data, aad: Data) throws -> Data {
            if openFails { throw ProviderError.Failed(reason: "the key store is locked") }
            return try keys.hpkeOpen(keyId: keyId, enc: enc, ct: ct, info: info, aad: aad)
        }
    }

    override func setUp() async throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("native-remote/Tests/AstationRemoteTests/Fixtures/custody-v1.json")
        root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let inputs = try XCTUnwrap(root["inputs"] as? [String: Any])
        account = try XCTUnwrap(inputs["account_id"] as? String)
        genesis = try XCTUnwrap(inputs["genesis_hash"] as? String)
        let mac = try XCTUnwrap((inputs["keys"] as? [String: Any])?["dev-mac"] as? [String: Any])
        let crypto = TestAtemCryptography(
            signing: try P256.Signing.PrivateKey(rawRepresentation: Self.hex(try XCTUnwrap(mac["auth_secret"] as? String))),
            encryption: try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Self.hex(try XCTUnwrap(mac["enc_secret"] as? String))))
        identity = AtemE2EIdentity(storage: TestAtemStorage(), crypto: crypto)
        _ = try identity.remotePublicKeys()
        keys = try AstationCustodyKeyProvider(identity: identity, keyID: "dev-mac")
        station = FakeStation()
        station.copies["host-a"] = try object("e2-dev-mac")
    }

    private static func hex(_ text: String) -> Data {
        var data = Data(), index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            data.append(UInt8(text[index..<next], radix: 16)!)
            index = next
        }
        return data
    }

    private static func json(_ value: Any) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes]), as: UTF8.self)
    }

    private func object(_ name: String) throws -> String {
        let row = try XCTUnwrap((root["objects"] as? [[String: Any]])?.first { $0["name"] as? String == name })
        return try Self.json(try XCTUnwrap(row["object"]))
    }

    private func request(_ name: String) throws -> (statement: Data, signature: Data) {
        let row = try XCTUnwrap((root["requests"] as? [[String: Any]])?.first { $0["name"] as? String == name })
        return (Self.hex(try XCTUnwrap(row["statement"] as? String)), Self.hex(try XCTUnwrap(row["signature"] as? String)))
    }

    private func log() throws -> MembershipLog {
        let chain = try XCTUnwrap(root["chain"] as? [[String: Any]]).prefix(head).map { try Self.json(XCTUnwrap($0["entry"])) }
        return try MembershipLog.verify(accountId: account, genesisHash: genesis, entries: Array(chain),
            now: HostClock(wallMs: wall, monoMs: 1000, bootId: "custody-mac-tests"))
    }

    private func controller(scoped: @escaping () -> Bool = { true }) -> AtemCustodyController {
        let scopeValue = AtemCustodyController.Scope(account: account, genesis: genesis, device: "dev-mac", station: "https://station.invalid")
        return AtemCustodyController(environment: .init(
            scope: { scoped() ? scopeValue : nil },
            log: { [unowned self] in try log() },
            refreshLog: { [unowned self] in try log() },
            station: { [unowned self] _ in station },
            keys: { [unowned self] _ in if let flaky { return flaky }; return keys },
            store: { [unowned self] _ in ({ self.stored }, {
                if self.storeFails { throw RemoteRecoveryError.storageUncertain }
                self.stored = $0
            }) },
            sendLink: { [unowned self] message, route in linkSent.append((message, route)) },
            sendChannel: { [unowned self] host, operation in channelSent.append((host, operation)); return true },
            present: { [unowned self] prompt, decide in
                prompts.append((prompt, decide))
                return { [unowned self] in dismissed.append(prompt.unlockID) }
            },
            revoke: { [unowned self] host, generation in revoked.append((host, generation)) },
            notify: { [unowned self] notice in notices.append(notice) },
            started: { [unowned self] in starts += 1 },
            messageHinted: { [unowned self] in messages.append($0) },
            after: { _, _ in },
            wall: { [unowned self] in wall }))
    }

    private func settle(until done: () -> Bool) async throws {
        for _ in 0..<200 where !done() { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(done(), "the unlock didn't settle")
    }

    private func linkData(_ message: AstationMessage) throws -> [String: Any] {
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(message)) as? [String: Any]
        return try XCTUnwrap(object?["data"] as? [String: Any])
    }

    func testTheMacKeysOpenItsCopyAndSignOnlyWhatTheOwnerApproved() throws {
        let custodian = try RemoteCustodian(account: account, genesis: genesis, device: "dev-mac",
            encKeyID: AstationCustodyKeyProvider.encKeyID, provider: keys, persist: { _ in }, wall: { [unowned self] in wall })
        guard case .held(let held, _) = try custodian.read(object("e2-dev-mac"), log: log()) else { return XCTFail("the copy opens") }
        XCTAssertEqual(held.storageKey, Data(repeating: 0xf2, count: 32))
        head = 6
        let fresh = try RemoteCustodian(account: account, genesis: genesis, device: "dev-mac",
            encKeyID: AstationCustodyKeyProvider.encKeyID, provider: keys, persist: { _ in }, wall: { [unowned self] in wall })
        guard case .fallback(nil, "key_check_mismatch", true) = try fresh.read(object("key-check-other"), log: log()) else {
            return XCTFail("a seal that doesn't open is the host's fault, not the key store's")
        }
        head = 7

        let input = try RemoteCustodyRead.input(challenge: "c", device: "dev-mac", genesis: genesis, host: "host-a")
        XCTAssertNoThrow(try keys.signRead(input))
        XCTAssertThrowsError(try keys.signRead(Data("atem-membership-entry-v1".utf8)), "only custody reads are routine")

        let (statement, signature) = try request("for-epoch-2")
        guard case .prompt(let checked) = try custodian.check(statement: statement, signature: signature, held: held, log: log()) else {
            return XCTFail("the request prompts")
        }
        let grant = try UnlockGrantRequest(log: log(), checked: checked, storageKey: held.storageKey, nowMs: wall, keyId: "dev-mac")
        XCTAssertThrowsError(try signUnlockGrant(provider: keys, request: grant, confirmed: [.fresh], log: log(), clock: custodian),
            "no approval, no signature")
        try keys.approval.approve(grant.signRequest())
        let wire = try signUnlockGrant(provider: keys, request: grant, confirmed: [.fresh], log: log(), clock: custodian)
        XCTAssertNoThrow(try unlockCheckGrant(log: log(), grant: wire, request: statement, accountId: account, deviceId: "host-a"))
        XCTAssertThrowsError(try signUnlockGrant(provider: keys, request: grant, confirmed: [.fresh], log: log(), clock: custodian),
            "an approval is spent once")
        var unbodied = grant.signRequest()
        unbodied.bodyJson = nil
        XCTAssertThrowsError(try keys.approval.approve(unbodied), "a grant without body_json is never approved")
    }

    func testLinkUnlocksPromptTogetherAndEveryAnswerEchoesItsUnlockID() async throws {
        let custody = controller()
        let (statement, signature) = try request("for-epoch-2")
        custody.linkRequest(AtemCustodyUnlockRequest(request: statement, signature: signature, unlockID: first), route: route)
        custody.linkRequest(AtemCustodyUnlockRequest(request: statement, signature: signature, unlockID: second), route: route)
        try await settle { prompts.count == 2 }
        XCTAssertEqual(station.reads.count, 2)
        XCTAssertEqual(prompts.map(\.prompt.hostID), ["host-a", "host-a"])

        let byID = Dictionary(uniqueKeysWithValues: prompts.map { ($0.prompt.unlockID, $0.decide) })
        byID[second]!(.deny)
        byID[first]!(.approve([.fresh]))
        XCTAssertEqual(linkSent.count, 2)
        XCTAssertEqual(linkSent.map(\.1), [route, route])

        let denied = try linkData(linkSent[0].0)
        XCTAssertEqual(denied["unlock_id"] as? String, second)
        XCTAssertEqual(denied["code"] as? String, "owner_denied")
        XCTAssertNil(denied["revoked"])
        guard case .custodyUnlockGrant(let grant) = linkSent[1].0 else { return XCTFail("a grant") }
        XCTAssertEqual(grant.unlockID, first)
        XCTAssertNoThrow(try unlockCheckGrant(log: log(), grant: grant.wire, request: statement, accountId: account, deviceId: "host-a"))
        let data = try linkData(linkSent[1].0)
        XCTAssertEqual(Set(data.keys), ["grant", "encapped_key", "ciphertext", "unlock_id"])
    }

    func testDenyAndRevokeSaysRevokedAndRemovesTheHost() async throws {
        let custody = controller()
        let (statement, signature) = try request("for-epoch-2")
        custody.linkRequest(AtemCustodyUnlockRequest(request: statement, signature: signature, unlockID: first), route: route)
        try await settle { prompts.count == 1 }
        prompts[0].decide(.denyAndRevoke)
        let data = try linkData(try XCTUnwrap(linkSent.first?.0))
        XCTAssertEqual(data["revoked"] as? Bool, true)
        XCTAssertEqual(data["code"] as? String, "owner_denied")
        XCTAssertEqual(data["unlock_id"] as? String, first)
        XCTAssertEqual(revoked.map(\.0), ["host-a"])
        XCTAssertEqual(revoked.map(\.1), [1])
    }

    func testAHintFetchesTheRequestOnTheChannelAndTheAnswerGoesBackThere() async throws {
        let custody = controller()
        let hints = try XCTUnwrap(root["unlock_hints"] as? [[String: Any]]).map { try Self.json(XCTUnwrap($0["object"])) }
        station.hints = [hints[0], hints[1]]
        await custody.poll()
        XCTAssertEqual(channelSent.count, 1, "only this Mac's hint")
        guard case ("host-a", .unlockGet(let unlockID, _)) = try XCTUnwrap(channelSent.first) else { return XCTFail("unlock_get") }
        XCTAssertEqual(unlockID, first)
        await custody.poll()
        XCTAssertEqual(channelSent.count, 1, "a repeat hint is fetched once")

        let (statement, signature) = try request("for-epoch-2")
        let pending = try Self.json(["type": "session", "data": ["v": 1, "op": "unlock_pending",
            "id": "5d1e2f3a-4b5c-4d6e-8f70-8192a3b4c5d6", "re": "6e2f3a4b-5c6d-4e7f-9a81-92a3b4c5d6e7", "unlock_id": first,
            "request": statement.base64EncodedString(), "signature": signature.base64EncodedString()]])
        XCTAssertTrue(custody.channelEvent(host: "host-a", op: "unlock_pending", json: pending))
        try await settle { prompts.count == 1 }
        custody.channelReady(host: "host-a")
        XCTAssertEqual(channelSent.count, 2, "a new channel fetches the hinted unlock again")
        prompts[0].decide(.deny)
        guard case ("host-a", .unlockAnswer(first, .denied(let denied))) = try XCTUnwrap(channelSent.last) else {
            return XCTFail("unlock_answer on the channel")
        }
        XCTAssertEqual(denied.code, .ownerDenied)

        station.hints = [hints[2]]
        await custody.poll()
        XCTAssertFalse(custody.channelEvent(host: "host-a", op: "host_enc_key", json: "{}"))
    }

    func testAnUnlockResultCountsOnlyOnItsOwnHostsChannel() async throws {
        let custody = controller()
        let hints = try XCTUnwrap(root["unlock_hints"] as? [[String: Any]]).map { try Self.json(XCTUnwrap($0["object"])) }
        station.hints = [hints[0]]
        await custody.poll()
        let (statement, signature) = try request("for-epoch-2")
        let pending = try Self.json(["type": "session", "data": ["v": 1, "op": "unlock_pending",
            "id": "5d1e2f3a-4b5c-4d6e-8f70-8192a3b4c5d6", "re": "6e2f3a4b-5c6d-4e7f-9a81-92a3b4c5d6e7", "unlock_id": first,
            "request": statement.base64EncodedString(), "signature": signature.base64EncodedString()]])
        XCTAssertTrue(custody.channelEvent(host: "host-a", op: "unlock_pending", json: pending))
        try await settle { prompts.count == 1 }
        let ended = try Self.json(["type": "session", "data": ["v": 1, "op": "unlock_result",
            "id": "7f3a4b5c-6d7e-4f80-8b92-a3b4c5d6e7f8", "re": "6e2f3a4b-5c6d-4e7f-9a81-92a3b4c5d6e7", "unlock_id": first,
            "outcome": "ended"]])
        XCTAssertTrue(custody.channelEvent(host: "host-b", op: "unlock_result", json: ended))
        XCTAssertTrue(dismissed.isEmpty, "another host's channel can't end it")
        XCTAssertTrue(custody.channelEvent(host: "host-a", op: "unlock_result", json: ended))
        XCTAssertEqual(dismissed, [first])
    }

    func testAHintThatDoesntOpenIsTriedOnEachCopyAndALastingFailureIsShownOnce() async throws {
        let flaky = FlakyKeys(keys)
        flaky.openFails = true
        self.flaky = flaky
        let custody = controller()
        let hints = try XCTUnwrap(root["unlock_hints"] as? [[String: Any]]).map { try Self.json(XCTUnwrap($0["object"])) }
        station.hints = [hints[0]]
        for _ in 0..<4 { await custody.poll() }
        XCTAssertTrue(channelSent.isEmpty)
        XCTAssertEqual(notices.count, 1, "shown once a failure lasts, not on every poll")
        guard case .checkFailing("host-a", _)? = notices.first else { return XCTFail("the owner sees the check failing") }

        flaky.openFails = false
        await custody.poll()
        guard case ("host-a", .unlockGet(first, _))? = channelSent.first else { return XCTFail("the next copy opens") }
        await custody.poll()
        XCTAssertEqual(channelSent.count, 1, "and is fetched once")
    }

    func testOnlyANewOpenHintForThisMacIsAccepted() throws {
        let custody = controller()
        let hints = try XCTUnwrap(root["unlock_hints"] as? [[String: Any]]).map { try Self.json(XCTUnwrap($0["object"])) }
        XCTAssertTrue(custody.receiveHint(hints[0]))
        XCTAssertEqual(Array(custody.hintedUnlocks["host-a"].keys), [first])
        XCTAssertFalse(custody.receiveHint(hints[0]), "a repeat")
        XCTAssertFalse(custody.receiveHint(hints[1]), "another device's")
        XCTAssertFalse(custody.receiveHint("{}"))
        XCTAssertFalse(custody.receiveHint(hints[2]), "resolved")
        XCTAssertTrue(custody.hintedUnlocks.hosts.isEmpty, "a resolved hint stops waiting")
    }

    func testThePollReadsThisMacsMessageHintsOnce() async throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("native-remote/Tests/AstationRemoteTests/Fixtures/r9-vectors-push-hint.json")
        let push = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        station.messageHintTexts = try XCTUnwrap(push["astation_message"] as? [Any]).map { try Self.json($0) }
        let facts = try XCTUnwrap((push["astation_message_details"] as? [[String: Any]])?.first?["facts"] as? [String: String])
        let custody = controller()
        await custody.poll()
        XCTAssertEqual(messages.count, 1, "dev-mac's; dev-phone's and a second hint of the same message are left")
        let message = try XCTUnwrap(messages.first)
        XCTAssertEqual(message.host, RemoteWorkHost(account: account, device: "host-a", trust: 1))
        XCTAssertEqual(message.messageID, facts["message_id"])
        XCTAssertEqual(message.fromSession, "ses-aaaaaaaaaaaa")
        XCTAssertEqual(message.text, facts["text"])
        XCTAssertEqual(message.createdAt, 1_793_264_004_000)
        await custody.poll()
        XCTAssertEqual(messages.count, 1, "a repeat")
        XCTAssertFalse(custody.receiveMessageHint("{}"))
    }

    func testExpiredHintsStopWaitingOnTheNextPollOrHintWithoutAChannel() async throws {
        let custody = controller()
        let hints = try XCTUnwrap(root["unlock_hints"] as? [[String: Any]]).map { try Self.json(XCTUnwrap($0["object"])) }
        station.hints = [hints[0]]
        await custody.poll()
        XCTAssertEqual(Array(custody.hintedUnlocks.hosts.keys), ["host-a"])
        station.hints = []
        wall = 1_793_264_450_000
        await custody.poll()
        XCTAssertTrue(custody.hintedUnlocks.hosts.isEmpty, "host-a never got a channel; its hint expired")

        let other = controller()
        wall = 1_793_264_160_000
        XCTAssertTrue(other.receiveHint(hints[0]))
        wall = 1_793_264_450_000
        XCTAssertFalse(other.receiveHint("{}"))
        XCTAssertTrue(other.hintedUnlocks.hosts.isEmpty, "any hint prunes, even one that doesn't verify")
        other.channelReady(host: "host-a")
        XCTAssertEqual(channelSent.count, 2, "nothing expired is fetched")
    }

    func testEachHostKeepsTheEightHintsExpiringLast() {
        var book = AtemCustodyController.HintedUnlocks()
        let plain = UnlockPlain(requestHash: "hash")
        for index in 0..<10 {
            book.add(host: "host-a", unlockID: "a\(index)", hinted: plain, expires: 1_000 + UInt64(index), now: 0)
        }
        book.add(host: "host-b", unlockID: "b0", hinted: plain, expires: 1_000, now: 0)
        XCTAssertEqual(book["host-a"].count, RemoteUnlockCustodian.maximumOpenPerPath)
        XCTAssertEqual(Set(book["host-a"].keys), Set((2..<10).map { "a\($0)" }), "the soonest to expire make room")
        XCTAssertEqual(Array(book["host-b"].keys), ["b0"], "one host can't crowd out another")
        book.add(host: "host-a", unlockID: "a9", hinted: plain, expires: 1_009, now: 0)
        XCTAssertEqual(book["host-a"].count, 8, "a repeat takes no room")

        book.prune(now: 1_005)
        XCTAssertEqual(Set(book["host-a"].keys), ["a6", "a7", "a8", "a9"])
        XCTAssertNil(book.hosts["host-b"])
        book.add(host: "host-a", unlockID: "stale", hinted: plain, expires: 1_005, now: 1_005)
        XCTAssertNil(book["host-a"]["stale"], "an expired hint never waits")
        for unlockID in ["a6", "a7", "a8", "a9"] { book.remove(host: "host-a", unlockID: unlockID) }
        XCTAssertTrue(book.hosts.isEmpty)
    }

    func testHintPollingBacksOffWhileTheStationFailsAndStartsOverOnSuccess() async throws {
        let custody = controller()
        station.hintsError = RemoteRecoveryTransportError.unavailable
        var delays: [TimeInterval] = []
        for _ in 0..<6 { delays.append(await custody.poll()) }
        XCTAssertEqual(delays, [10, 20, 40, 60, 60, 60])
        station.hintsError = nil
        let recovered = await custody.poll()
        XCTAssertEqual(recovered, AtemCustodyController.pollInterval)
        station.hintsError = RemoteRecoveryTransportError.unavailable
        let again = await custody.poll()
        XCTAssertEqual(again, 10, "a new streak starts over")
    }

    func testALostLinkOrAChangedScopeClosesItsPrompts() async throws {
        var scoped = true
        let custody = controller(scoped: { scoped })
        let (statement, signature) = try request("for-epoch-2")
        custody.linkRequest(AtemCustodyUnlockRequest(request: statement, signature: signature, unlockID: first), route: route)
        custody.linkRequest(AtemCustodyUnlockRequest(request: statement, signature: signature, unlockID: second),
            route: AtemVerificationRoute(clientId: "client-2", connectionId: "conn-2", deviceId: "host-a", deviceName: "Host A"))
        try await settle { prompts.count == 2 }
        custody.linkLost(clientId: "client-1")
        XCTAssertEqual(dismissed, [first])
        scoped = false
        custody.receiveHint("{}")
        XCTAssertEqual(Set(dismissed), [first, second])
        for prompt in prompts { prompt.decide(.approve([.fresh])) }
        XCTAssertTrue(linkSent.isEmpty)
    }

    /// A custodian whose write failed decides nothing more. The host's resend reads it again from its store and
    /// prompts; the removal offered when custody started is neither dropped nor offered again.
    func testAFailedCustodyWriteIsReadAgainFromTheStore() async throws {
        var scoped = true
        let custody = controller(scoped: { scoped })
        let (statement, signature) = try request("for-epoch-2")
        storeFails = true
        custody.linkRequest(AtemCustodyUnlockRequest(request: statement, signature: signature, unlockID: first), route: route)
        try await settle { station.reads.count == 1 }
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertTrue(prompts.isEmpty, "a failed write decides nothing")
        XCTAssertTrue(linkSent.isEmpty)
        XCTAssertNil(stored)
        XCTAssertEqual(starts, 1)

        storeFails = false
        custody.linkRequest(AtemCustodyUnlockRequest(request: statement, signature: signature, unlockID: first), route: route)
        try await settle { prompts.count == 1 }
        let shown = try XCTUnwrap(prompts.first)
        XCTAssertEqual(station.reads.count, 2)
        XCTAssertEqual(shown.prompt.unlockID, first)
        XCTAssertNotNil(stored, "the rebuilt custodian writes")
        XCTAssertEqual(starts, 1, "the pending removal's offer stays as it is")
        shown.decide(.approve([.fresh]))
        guard case .custodyUnlockGrant(let grant)? = linkSent.first?.0 else { return XCTFail("a grant") }
        XCTAssertNoThrow(try unlockCheckGrant(log: log(), grant: grant.wire, request: statement, accountId: account, deviceId: "host-a"))

        scoped = false
        custody.receiveHint("{}")
        scoped = true
        custody.receiveHint("{}")
        XCTAssertEqual(starts, 2, "a new scope offers it again")
    }

    /// A manager handoff's bridge: the Mac reads its own copy of each current host from the Station with a signed
    /// read, and the core's bridge check decides what each new manager gets.
    func testAHandoffCarriesTheMacsCopiesForANewManager() async throws {
        head = 13
        wall = 1_793_264_500_000
        station.copies = ["host-b": try object("hostb-e1-dev-mac")]
        let read = try await controller().handover(log: log())
        let handover = try XCTUnwrap(read)
        XCTAssertEqual(station.reads.map(\.host), ["host-b"], "only the hosts current at the head")
        let bridging = try handover.bridges(to: "dev-newmac", log: log())
        XCTAssertEqual(bridging.bridges.map(\.custody), [try object("hostb-e1-dev-mac")])
        XCTAssertEqual(bridging.leftOut, [])
        XCTAssertEqual(try handover.bridges(to: "dev-desk", log: log()).leftOut, [.init(host: "host-b", code: "not_a_custodian")])

        // A locked key store decides nothing: the handoff waits.
        flaky = FlakyKeys(keys)
        flaky?.openFails = true
        do {
            _ = try await controller().handover(log: log())
            XCTFail("the key store is locked")
        } catch { XCTAssertEqual(error as? RemoteCustodianError, .keyStoreUnavailable) }
        flaky = nil

        // Without a custody session there are no copies to hand, and the handoff goes without them.
        station.reads = []
        let unscoped = try await controller(scoped: { false }).handover(log: log())
        XCTAssertNil(unscoped)
        XCTAssertTrue(station.reads.isEmpty)

        // The Station's custody store is down (503): the copy is left out and the handoff goes ahead.
        station.copyError = RemoteCustodyStationError.unavailable
        let down = try await controller().handover(log: log())
        XCTAssertEqual(try XCTUnwrap(down).bridges(to: "dev-newmac", log: log()),
            .init(bridges: [], leftOut: [.init(host: "host-b", code: "station_unavailable")]))
        station.copyError = nil

        // At 10 host-a is removed and host-b not yet paired: nothing to read or hand on.
        head = 10
        station.reads = []
        let none = try await controller().handover(log: log())
        XCTAssertEqual(try XCTUnwrap(none).bridges(to: "dev-mac", log: log()), .none)
        XCTAssertTrue(station.reads.isEmpty)
    }

    /// The watcher's key round reads quietly: a copy that doesn't open is logged there, and shown when the owner
    /// opened the manager window.
    func testAQuietHandoverLogsACopyThatDoesntOpenInsteadOfShowingIt() async throws {
        head = 6
        station.copies = ["host-a": try object("key-check-other")]
        _ = try await controller().handover(log: log())
        guard notices.count == 1, case .hostCopyUnreadable("host-a", "key_check_mismatch")? = notices.first else {
            return XCTFail("\(notices)")
        }
        notices = []
        let quiet = try await controller().handover(log: log(), quiet: true)
        XCTAssertNotNil(quiet)
        XCTAssertEqual(station.reads.map(\.host), ["host-a", "host-a"])
        XCTAssertTrue(notices.isEmpty, "\(notices)")
    }

    func testTheLinkMessagesMatchAtemsShapes() throws {
        let id = "6f1c2b0e-4d1a-4c2b-9f3e-2a1b0c9d8e7f"
        guard case .custodyUnlockRequest(let custody) = try JSONDecoder().decode(AstationMessage.self, from: Data(
            #"{"type":"unlockRequest","data":{"request":"AQI=","signature":"AwQ=","unlock_id":"\#(id)"}}"#.utf8)) else {
            return XCTFail("a request with unlock_id")
        }
        XCTAssertEqual(custody, AtemCustodyUnlockRequest(request: Data([1, 2]), signature: Data([3, 4]), unlockID: id))
        guard case .custodyUnlockRequest(let unreadable) = try JSONDecoder().decode(AstationMessage.self, from: Data(
            #"{"type":"unlockRequest","data":{"request":"r","signature":"g","unlock_id":"\#(id)"}}"#.utf8)) else {
            return XCTFail("an unreadable custody request still reaches the custodian")
        }
        XCTAssertEqual(unreadable, AtemCustodyUnlockRequest(request: Data(), signature: Data(), unlockID: id))
        XCTAssertThrowsError(try JSONDecoder().decode(AstationMessage.self, from: Data(
            #"{"type":"unlockRequest","data":{"request":"AQI=","signature":"AwQ="}}"#.utf8)), "a request without unlock_id")
        XCTAssertThrowsError(try JSONDecoder().decode(AstationMessage.self, from: Data(
            #"{"type":"storageKeyRotate","data":{}}"#.utf8)), "storage-key escrow is gone")

        let denied = AstationMessage.custodyUnlockDenied(.init(UnlockDenied(code: .storageKidNotCurrent, reason: "not current",
            revoked: nil, held: UnlockHeldKid(storageKid: "4e5f6a7b", epoch: 3)), unlockID: id))
        let atem = #"{"reason":"not current","code":"storage_kid_not_current","held":{"epoch":3,"storage_kid":"4e5f6a7b"},"unlock_id":"\#(id)"}"#
        XCTAssertEqual(try linkData(denied) as NSDictionary,
            try JSONSerialization.jsonObject(with: Data(atem.utf8)) as? NSDictionary)
        guard case .custodyUnlockDenied(let decoded) = try JSONDecoder().decode(AstationMessage.self, from: JSONEncoder().encode(denied)),
              case .custodyUnlockDenied(let original) = denied else { return XCTFail("round trip") }
        XCTAssertEqual(decoded, original)
    }
}
