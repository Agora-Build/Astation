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
    private var device = "dev-mac"
    /// A list other than the custody vectors'.
    private var chain: [String]?
    private var keys: AstationCustodyKeyProvider!
    private var head = 7
    private var wall: UInt64 = 1_793_264_160_000
    private var stored: Data?
    private var linkSent: [(AstationMessage, AtemVerificationRoute)] = []
    private var channelSent: [(String, RemoteAgentOperation)] = []
    /// The last one's id.
    private var operationID = ""
    private var hasChannel = true
    private var prompts: [(prompt: RemoteUnlockCustodian.Prompt, decide: (RemoteUnlockCustodian.Decision) -> Void)] = []
    private var dismissed: [String] = []
    private var revoked: [(String, UInt64)] = []
    private var station: FakeStation!
    private var flaky: FlakyKeys?
    private var notices: [RemoteUnlockCustodian.Notice] = []
    private var storeFails = false
    /// The channels opened with nobody asked, for an unlock alone, and what the host's end of the last one says.
    private var quiet: [QuietChannel] = []
    private var host: @MainActor (RemoteAgentChannel.Event) -> Void = { _ in }
    private var creds: [String: CredState] = [:]
    private var lockSent: [(String, RemoteCredentialSigned)] = []
    /// Where the page's requests wait, in the tests that use one.
    private var requests: HostUnlockRequests?
    /// Custody starts: each one offers a saved host removal again.
    private var starts = 0
    /// Hosts the page connected to first, and whether that gives a channel.
    private var connected: [String] = []
    private var reaches = true

    private let first = "3f2a9c4e-8b1d-4e6f-9a7b-2c5d8e1f4a6b"
    private let second = "0b6d1c2e-4f5a-4b7c-8d9e-1a2b3c4d5e6f"
    private let route = AtemVerificationRoute(clientId: "client-1", connectionId: "conn-1", deviceId: "host-a", deviceName: "Host A")

    @MainActor
    final class QuietChannel: RemoteUnlockChannel {
        var sent: [RemoteAgentOperation] = []
        var closed = false
        nonisolated init() {}
        func sendUnlock(_ operation: RemoteAgentOperation) -> String? { sent.append(operation); return "op-\(sent.count)" }
        func close() { closed = true }
    }

    final class FakeStation: RemoteHostLockStation, @unchecked Sendable {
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
        var requestHintTexts: [String] = []
        func credRequestHints(genesis: String, device: String) async throws -> [String] { requestHintTexts }
        func unlockHints(genesis: String, device: String) async throws -> [String] {
            if let hintsError { throw hintsError }
            return hints
        }

        var locks: [String: RemoteCredentialSigned] = [:]
        var copied: Set<String> = []
        var storeError: Error?
        private(set) var stores = 0
        private(set) var reports: [(host: String, challenge: String, signature: Data)] = []
        func held(_ host: String) -> AtemClient.HostLock? { locks[host].flatMap { try? hostLockParse(statement: $0.statement) } }
        func hostLock(genesis: String, host: String) async throws -> RemoteCredentialSigned? { locks[host] }
        func storeHostLock(_ lock: RemoteCredentialSigned, genesis: String, host: String) async throws -> RemoteHostLockStore {
            if let storeError { throw storeError }
            let counter = try hostLockParse(statement: lock.statement).counter
            guard counter == (held(host)?.counter ?? 0) + 1 else { return .conflict(locks[host]) }
            stores += 1
            locks[host] = lock
            return .stored(counter)
        }
        func hostLink(genesis: String, host: String) async throws -> RemoteHostLink {
            RemoteHostLink(connected: true, network: .same, copies: copied.contains(host), lock: locks[host])
        }
        func hostUnlocked(genesis: String, host: String, device: String, challenge: String, signature: Data) async throws {
            reports.append((host, challenge, signature))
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
        func signLock(_ request: SignRequest, confirmed: Bool) throws -> Data { try keys.signLock(request, confirmed: confirmed) }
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
        let entries = try chain ?? XCTUnwrap(root["chain"] as? [[String: Any]]).prefix(head).map { try Self.json(XCTUnwrap($0["entry"])) }
        return try MembershipLog.verify(accountId: account, genesisHash: genesis, entries: entries,
            now: HostClock(wallMs: wall, monoMs: 1000, bootId: "custody-mac-tests"))
    }

    private func controller(scoped: @escaping () -> Bool = { true }) -> AtemCustodyController {
        let scopeValue = AtemCustodyController.Scope(account: account, genesis: genesis, device: device, station: "https://station.invalid")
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
            sendChannel: { [unowned self] host, operation in
                guard hasChannel else { return nil }
                channelSent.append((host, operation))
                operationID = UUID().uuidString.lowercased()
                return operationID
            },
            hasChannel: { [unowned self] _ in hasChannel },
            openForUnlock: { [unowned self] host, events in
                XCTAssertEqual(host, "host-a")
                let channel = QuietChannel()
                quiet.append(channel)
                self.host = events
                return channel
            },
            present: { [unowned self] prompt, decide in
                prompts.append((prompt, decide))
                if let requests { return requests.present(prompt, decide) }
                return { [unowned self] in dismissed.append(prompt.unlockID) }
            },
            revoke: { [unowned self] host, generation in revoked.append((host, generation)) },
            notify: { [unowned self] notice in notices.append(notice) },
            cred: { [unowned self] host in creds[host] },
            sendLock: { [unowned self] host, lock in lockSent.append((host, lock)) },
            started: { [unowned self] in starts += 1 },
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
        try await settle { linkSent.count == 2 }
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
            "request": statement.base64EncodedString(), "signature": signature.base64EncodedString(),
            "ask": ["by": "person"]]])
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

    private func ready() -> RemoteAgentChannel.Event {
        .ready(WelcomeInfo(principal: "member:dev-mac", clientKind: "native", permissions: ["control", "manage", "view"], revision: 9,
            features: ["host.unlock"], accountId: account, atemDeviceId: "host-a", hostTrustGen: 1, attachmentGen: "attachment-a",
            controllerSession: "controller-a", runtimeGen: "runtime-a", authorizationMsLeft: 60_000, serverTime: 0,
            head: LogHead(seq: 7, hash: "head"), pendingRecovery: [], channelId: "channel-a", scopeJson: nil, verifier: nil,
            displayName: nil, cred: nil, json: "{}"))
    }

    private func session(_ op: String, _ fields: [String: Any]) throws -> RemoteAgentChannel.Event {
        var data: [String: Any] = ["v": 1, "op": op, "id": "5d1e2f3a-4b5c-4d6e-8f70-8192a3b4c5d6",
            "re": "6e2f3a4b-5c6d-4e7f-9a81-92a3b4c5d6e7", "unlock_id": first]
        data.merge(fields) { $1 }
        return .update(.family(family: "session", op: op, json: try Self.json(["type": "session", "data": data])))
    }

    /// The channel that reads an unlock with nobody asked closes once a person has to approve it: their answer goes over
    /// one of its own.
    func testAnUnlockWithNoChannelIsReadWithNobodyAskedAndAPersonsAnswerConnects() async throws {
        for denies in [false, true] {
            let requests = HostUnlockRequests(), custody = controller()
            self.requests = requests
            var asked: [String] = []
            let page = page(custody, requests) { asked.append($0) }
            (hasChannel, prompts, quiet, connected, channelSent) = (false, [], [], [], [])
            station.hints = [try Self.json(XCTUnwrap((root["unlock_hints"] as? [[String: Any]])?.first?["object"]))]
            await custody.poll()
            try await settle { quiet.count == 1 }
            let reading = quiet[0]
            host(ready())
            guard case .unlockGet(first, _)? = reading.sent.first else { return XCTFail("unlock_get") }
            let (statement, signature) = try request("for-epoch-2")
            host(try session("unlock_pending", ["request": statement.base64EncodedString(), "signature": signature.base64EncodedString(),
                "ask": ["by": "person"]]))
            try await settle { prompts.count == 1 && reading.closed }
            await custody.poll()
            XCTAssertEqual(quiet.count, 1, "a person's needs it no more")

            await page.read("host-a")
            if denies { await page.deny(truck) } else { await page.unlock(truck) }
            XCTAssertNil(page.failure)
            XCTAssertEqual(connected, ["host-a"])
            XCTAssertEqual(asked, denies ? [] : ["unlock Truck"])
            XCTAssertEqual(reading.sent.count, 1)
            switch channelSent.last?.1 {
            case .unlockAnswer(first, .grant)?: XCTAssertFalse(denies)
            case .unlockAnswer(first, .denied)?: XCTAssertTrue(denies)
            default: XCTFail("the owner's answer")
            }
            hasChannel = false
            await custody.poll()
            try await Task.sleep(nanoseconds: 20_000_000)
            XCTAssertEqual(quiet.count, 1, "nor once it has its answer")
        }
    }

    func testAnAnswerThatNeedsNobodyGoesBackOverTheChannelThatReadIt() async throws {
        let custody = controller()
        (hasChannel, station.copies) = (false, [:])
        station.hints = [try Self.json(XCTUnwrap((root["unlock_hints"] as? [[String: Any]])?.first?["object"]))]
        await custody.poll()
        try await settle { quiet.count == 1 }
        host(ready())
        let (statement, signature) = try request("for-epoch-2")
        host(try session("unlock_pending", ["request": statement.base64EncodedString(), "signature": signature.base64EncodedString(),
            "ask": ["by": "auto"]]))
        try await settle { quiet[0].sent.count == 2 }
        guard case .unlockAnswer(first, .denied(let denied))? = quiet[0].sent.last else { return XCTFail("unlock_answer") }
        XCTAssertEqual(denied.code, .noCustody)
        XCTAssertTrue(prompts.isEmpty)
        XCTAssertTrue(channelSent.isEmpty)
        XCTAssertFalse(quiet[0].closed)
        host(try session("unlock_result", ["outcome": "recorded"]))
        XCTAssertTrue(quiet[0].closed)

        let stopped = controller()
        await stopped.poll()
        try await settle { quiet.count == 2 }
        stopped.stopPolling()
        XCTAssertTrue(quiet[1].closed)
    }

    func testAnUnlockResultCountsOnlyOnItsOwnHostsChannel() async throws {
        let custody = controller()
        let hints = try XCTUnwrap(root["unlock_hints"] as? [[String: Any]]).map { try Self.json(XCTUnwrap($0["object"])) }
        station.hints = [hints[0]]
        await custody.poll()
        let (statement, signature) = try request("for-epoch-2")
        let pending = try Self.json(["type": "session", "data": ["v": 1, "op": "unlock_pending",
            "id": "5d1e2f3a-4b5c-4d6e-8f70-8192a3b4c5d6", "re": "6e2f3a4b-5c6d-4e7f-9a81-92a3b4c5d6e7", "unlock_id": first,
            "request": statement.base64EncodedString(), "signature": signature.base64EncodedString(),
            "ask": ["by": "person"]]])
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
        let open = try XCTUnwrap(custody.requests()).open
        XCTAssertEqual(open.count, 1, "dev-mac's; dev-phone's and a second hint of the same message are left")
        let message = try XCTUnwrap(open.first)
        XCTAssertEqual(message.kind, .need)
        XCTAssertEqual([message.host, message.id, message.session, message.why],
            ["host-a", facts["message_id"], "ses-aaaaaaaaaaaa", facts["text"]])
        XCTAssertEqual(message.createdAt, 1_793_264_004_000)
        await custody.poll()
        XCTAssertEqual(custody.requests()?.open.count, 1, "a repeat")
        XCTAssertFalse(custody.receiveMessageHint("{}"))
    }

    func testAnAgentsRequestComesWithItsHintAndEndsWithTheResolvedOne() async throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("native-remote/Tests/AstationRemoteTests/Fixtures/r9-vectors-push-hint.json")
        let push = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let hints = try XCTUnwrap(push["cred_requested"] as? [Any]).map { try Self.json($0) }
        let custody = controller()
        station.requestHintTexts = Array(hints.prefix(3))
        await custody.poll()
        let open = try XCTUnwrap(custody.requests()).open
        XCTAssertEqual(Set(open.map(\.id)), ["3f2a9c4e-8b1d-4e6f-9a7b-2c5d8e1f4a6b", "2d4e6f80-1a2b-4c3d-9e5f-60718293a4b5"])
        XCTAssertEqual(Set(open.map(\.host)), ["host-a"])
        station.requestHintTexts = hints
        await custody.poll()
        XCTAssertEqual(custody.requests()?.open, [])
        XCTAssertNil(controller(scoped: { false }).requests())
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
        try await Task.sleep(nanoseconds: 20_000_000)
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
        try await settle { !linkSent.isEmpty }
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

    // MARK: Host locks

    private func cred(_ state: LockState, _ cause: CredCause, lock: UInt64 = 0, by: String? = nil) -> CredState {
        CredState(state: state, since: 1_793_264_100_000, cause: cause, by: by, lock: lock, defaults: [])
    }

    /// `host-a` asks to be unlocked, and its prompt is up.
    private func ask(_ custody: AtemCustodyController, _ name: String = "for-epoch-2", by: UnlockAskedBy = .person) async throws {
        let (statement, signature) = try request(name)
        custody.linkRequest(AtemCustodyUnlockRequest(request: statement, signature: signature, unlockID: first,
            ask: UnlockAsk(by: by, why: nil, machine: nil)), route: route)
        try await settle { prompts.count == 1 }
    }

    /// The host's answer to `unlock_begin`, on its channel.
    private func answerBegin(_ custody: AtemCustodyController, _ unlockID: String) throws {
        guard case ("host-a", .unlockBegin)? = channelSent.last else { return XCTFail("unlock_begin") }
        let (statement, signature) = try request("for-epoch-2")
        let pending = try Self.json(["type": "session", "data": ["v": 1, "op": "unlock_pending",
            "id": "5d1e2f3a-4b5c-4d6e-8f70-8192a3b4c5d6", "re": operationID, "unlock_id": unlockID,
            "request": statement.base64EncodedString(), "signature": signature.base64EncodedString(), "ask": ["by": "person"]]])
        XCTAssertTrue(custody.channelEvent(host: "host-a", op: "unlock_pending", json: pending))
    }

    func testAGrantWaitsForTheStatementThatClearsALock() async throws {
        let custody = controller()
        try await XCTUnwrap(custody.locks()).lock("host-a")
        XCTAssertEqual(station.held("host-a")?.locked, true)
        try await ask(custody)

        station.storeError = RemoteCustodyStationError.unavailable
        do {
            try await custody.approve(first) { [.fresh] }
            XCTFail("the lock couldn't be cleared")
        } catch { XCTAssertEqual(error as? RemoteCustodyStationError, .unavailable) }
        XCTAssertTrue(linkSent.isEmpty, "so nothing is granted")
        XCTAssertTrue(dismissed.isEmpty, "and the unlock stays open")

        station.storeError = nil
        var confirmations = 0
        try await custody.approve(first) { confirmations += 1; return [.fresh] }
        XCTAssertEqual(confirmations, 1)
        let held = try XCTUnwrap(station.held("host-a"))
        XCTAssertEqual([held.counter, held.locked ? 1 : 0, held.auto ? 1 : 0], [2, 0, 1])
        XCTAssertEqual(lockSent.map(\.0), ["host-a", "host-a"], "the host gets both statements")
        guard case .custodyUnlockGrant? = linkSent.first?.0 else { return XCTFail("a grant") }

        custody.credChanged(host: "host-a", cred(.unlocked, .grant, lock: 2, by: "dev-phone"))
        custody.credChanged(host: "host-a", cred(.unlocked, .grant, lock: 2, by: "dev-mac"))
        try await settle { !station.reports.isEmpty }
        custody.credChanged(host: "host-a", cred(.unlocked, .grant, lock: 2, by: "dev-mac"))
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(station.reports.map(\.host), ["host-a"], "the unlock this Mac gave, once")
        let report = try XCTUnwrap(station.reports.first)
        let input = try RemoteCustodyRead.input(label: hostUnlockedLabel(), challenge: report.challenge, device: "dev-mac",
            genesis: genesis, host: "host-a")
        XCTAssertTrue(try P256.Signing.PublicKey(x963Representation: keys.publicKey(keyId: "dev-mac").raw)
            .isValidSignature(P256.Signing.ECDSASignature(rawRepresentation: report.signature), for: input))
    }

    func testASecondCopyOrAnAtemCredLockLocksTheHostOnce() async throws {
        let custody = controller()
        station.copied = ["host-a"]
        custody.secondCopies(["host-a"], genesis: "another-list")
        custody.secondCopies(["host-a"], genesis: genesis)
        try await settle { station.stores == 1 }
        custody.secondCopies(["host-a"], genesis: genesis)
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(station.stores, 1, "it is locked already")
        XCTAssertEqual(station.held("host-a")?.locked, true)
        XCTAssertEqual(station.held("host-a")?.auto, true)

        station = FakeStation()
        station.copies["host-a"] = try object("e2-dev-mac")
        stored = nil
        let other = controller()
        let report = cred(.locked, .command)
        creds["host-a"] = report
        other.credChanged(host: "host-a", report)
        try await settle { station.stores == 1 }
        XCTAssertEqual(station.held("host-a")?.locked, true)
    }

    func testAnApprovedPairingClearsTheLockItsHostHad() async throws {
        let custody = controller()
        try await XCTUnwrap(custody.locks()).lock("host-a")
        custody.paired(host: "host-a", account: "another-account", genesis: genesis)
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(station.stores, 1)
        custody.paired(host: "host-a", account: account, genesis: genesis)
        try await settle { !station.reports.isEmpty }
        XCTAssertEqual(station.held("host-a")?.locked, false)
        XCTAssertEqual(station.stores, 2)
        XCTAssertNil(controller(scoped: { false }).locks())
    }

    // MARK: The host's page

    private func page(_ custody: AtemCustodyController, _ requests: HostUnlockRequests, asked: @escaping (String) throws -> Void) -> HostLocks {
        HostLocks(store: HostLockStore(custody: custody, requests: requests,
            state: { [unowned self] host in creds[host] },
            session: { id, _ in HostLockSession(id: id, name: "Claude Code in Astation", project: "truck-genie") },
            connect: { [unowned self] host, _, _ in connected.append(host); hasChannel = reaches },
            confirm: { reason, _ in try asked(reason) }, releaseOldKey: { try asked("release \($0) \($1.days)") }))
    }

    private let truck = ProjectHost(id: "host-a", name: "Truck", label: "Truck (host-a)", pairing: "Paired on Truck", status: .connected, hasKey: false)

    func testTheHostsPageLocksAndUnlocksIt() async throws {
        let requests = HostUnlockRequests(), custody = controller()
        self.requests = requests
        var asked: [String] = []
        var declines = false
        let page = page(custody, requests) { reason in
            asked.append(reason)
            if declines { throw CancellationError() }
        }
        creds["host-a"] = cred(.unlocked, .grant, by: "dev-phone")
        await page.read("host-a")
        XCTAssertEqual(page.badge(truck)?.word, "Unlocked")
        XCTAssertTrue(page.automatic(truck))
        await page.setAutomatic(truck, false)
        await page.lock(truck)
        XCTAssertEqual(asked, [], "taking access away asks nothing")
        XCTAssertEqual(page.badge(truck)?.word, "Unlocked", "Locked only once the host says so")
        XCTAssertEqual(page.locks["host-a"]?.statement?.locked, true)
        XCTAssertFalse(page.automatic(truck))

        creds["host-a"] = cred(.locked, .manager, lock: 2, by: "dev-mac")
        await page.read("host-a")
        XCTAssertEqual(page.bar(truck)?.text, "You locked it, so it stays locked until you unlock it.")

        try await ask(custody)
        await page.read("host-a")
        XCTAssertEqual(page.bar(truck)?.text, "Someone in a terminal on this host asks.")
        XCTAssertEqual(page.review(truck)?.lines.map(\.label), ["Asked by", "Locked", "What changed"])
        await page.unlock(truck, for: HostLockSession(id: "ses-abcdefgh2345", name: "Claude Code"))
        XCTAssertEqual(page.failure, "This request has ended.", "no session asks")
        page.failure = nil
        XCTAssertEqual(asked, [])

        declines = true
        await page.unlock(truck)
        XCTAssertEqual(asked, ["unlock Truck"])
        XCTAssertNil(page.failure)
        XCTAssertTrue(linkSent.isEmpty)
        XCTAssertEqual(station.held("host-a")?.locked, true)
        XCTAssertNotNil(page.review(truck), "the request is still open")

        declines = false
        await page.unlock(truck)
        XCTAssertEqual(asked, ["unlock Truck", "unlock Truck"], "one Touch ID clears the lock and grants")
        guard case .custodyUnlockGrant? = linkSent.first?.0 else { return XCTFail("a grant") }
        XCTAssertEqual(station.held("host-a")?.locked, false)
        XCTAssertEqual(station.held("host-a")?.auto, false, "Unlock Automatically stays off")
        XCTAssertNil(page.review(truck))

        await page.setAutomatic(truck, true)
        XCTAssertEqual(asked.last, "unlock Truck by itself after a restart")
        XCTAssertTrue(page.automatic(truck))
    }

    func testAKeyCopyOlderThanSevenDaysHasItsOwnConfirmation() async throws {
        wall = 1_794_128_100_000
        let requests = HostUnlockRequests(), custody = controller()
        self.requests = requests
        var asked: [String] = []
        var declines = true
        let page = page(custody, requests) { reason in
            asked.append(reason)
            if declines, reason.hasPrefix("release") { throw CancellationError() }
        }
        try await ask(custody, "ten-days")
        await page.unlock(truck)
        XCTAssertEqual(asked, ["unlock Truck", "release host-a 10"])
        XCTAssertTrue(linkSent.isEmpty)
        XCTAssertNil(page.failure)
        declines = false
        await page.unlock(truck)
        XCTAssertEqual(asked.count, 4)
        guard case .custodyUnlockGrant? = linkSent.first?.0 else { return XCTFail("a grant after both") }
    }

    func testDenyingOnThePageAnswersTheHost() async throws {
        let requests = HostUnlockRequests(), custody = controller()
        self.requests = requests
        let page = page(custody, requests) { _ in XCTFail("a denial asks nothing") }
        try await ask(custody, by: .auto)
        await page.read("host-a")
        XCTAssertEqual(page.bar(truck)?.text, "It restarted and what changed couldn’t be checked, so Astation didn’t unlock it by itself.",
            "nothing unlocks by itself over the link")
        XCTAssertEqual(page.review(truck)?.lines.map(\.value), ["Atem on this host, after a restart", "Astation couldn’t check"])
        await page.deny(truck)
        XCTAssertEqual(try linkData(try XCTUnwrap(linkSent.first?.0))["code"] as? String, "owner_denied")
        XCTAssertNil(page.review(truck))
    }

    func testUnlockHostConnectsAndAsksTheHostForItsRequest() async throws {
        let requests = HostUnlockRequests(), custody = controller()
        self.requests = requests
        var asked: [String] = []
        let page = page(custody, requests) { asked.append($0) }
        creds["host-a"] = cred(.locked, .manager, by: "dev-mac")
        (hasChannel, reaches) = (false, false)
        await page.unlock(truck)
        XCTAssertEqual(page.failure, "This host didn’t connect. Check that it’s on, then try again.")
        XCTAssertEqual(asked, [])
        page.failure = nil

        reaches = true
        async let unlocked: Void = page.unlock(truck)
        try await settle { !channelSent.isEmpty }
        try answerBegin(custody, first)
        await unlocked
        XCTAssertEqual(connected, ["host-a", "host-a"])
        XCTAssertEqual(asked, ["unlock Truck"])
        XCTAssertNil(page.failure)
        XCTAssertTrue(prompts.isEmpty, "nothing asks the owner to review what they started")
        guard case ("host-a", .unlockAnswer(first, .grant))? = channelSent.last else { return XCTFail("a grant on the channel") }

        async let refused: Void = page.unlock(truck)
        try await settle { if case .unlockBegin? = channelSent.last?.1 { return true } else { return false } }
        XCTAssertFalse(custody.channelRefused(re: UUID().uuidString.lowercased(), code: "busy"))
        XCTAssertTrue(custody.channelRefused(re: operationID, code: "stale_target"))
        await refused
        XCTAssertNil(page.failure, "it is unlocked already")
    }

    func testASessionsRequestUnlocksForItOrForEveryAgent() async throws {
        let requests = HostUnlockRequests(), custody = controller()
        self.requests = requests
        var asked: [String] = []
        let page = page(custody, requests) { asked.append($0) }
        creds["host-a"] = cred(.locked, .start)
        try await ask(custody, by: .session(sessionId: "ses-abcdefgh2345"))
        await page.read("host-a")
        XCTAssertEqual(page.bar(truck)?.text, "Claude Code in Astation, project truck-genie asks.")
        let review = try XCTUnwrap(page.review(truck))
        XCTAssertEqual(review.choices.count, 2)
        XCTAssertFalse(review.offersRevoke)

        async let every: Void = page.unlock(truck, for: review.session(untilLocked: true))
        try await settle { !channelSent.isEmpty }
        try answerBegin(custody, second)
        await every
        guard case ("host-a", .unlockAnswer(second, .grant))? = channelSent.last else { return XCTFail("until locked") }
        XCTAssertTrue(linkSent.isEmpty, "the session's request is the host's to end")
        XCTAssertNotNil(requests.first("host-a"))

        await page.unlock(truck, for: review.session(untilLocked: false))
        guard case .custodyUnlockGrant(let grant)? = linkSent.first?.0 else { return XCTFail("for this session") }
        XCTAssertEqual(grant.unlockID, first)
        XCTAssertNil(requests.first("host-a"))
        XCTAssertEqual(asked.count, 2)
        XCTAssertNil(page.failure)
    }

    /// A host's request after a restart, from credentials-cred-requests-v1.json, with mgr-1's keys behind the Mac's, whose
    /// screen is locked.
    func testARestartedHostIsUnlockedByItself() async throws {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("native-remote/Tests/AstationRemoteTests/Fixtures")
        func file(_ name: String) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fixtures.appendingPathComponent(name + ".json"))) as? [String: Any])
        }
        let list = try file("credentials-device-list-v1"), vectors = try file("credentials-cred-requests-v1")
        account = try XCTUnwrap(list["account_id"] as? String)
        genesis = try XCTUnwrap(list["genesis_hash"] as? String)
        let entries = try XCTUnwrap(list["entries"] as? [Any]) + XCTUnwrap((vectors["inputs"] as? [String: Any])?["entries"] as? [Any])
        chain = try entries.map { try Self.json($0) }
        let auto = try XCTUnwrap(vectors["auto"] as? [String: Any])
        let row = try XCTUnwrap((auto["cases"] as? [[String: Any]])?.first { $0["name"] as? String == "every_condition_holds" })
        wall = try XCTUnwrap(row["now"] as? UInt64)
        let crypto = TestAtemCryptography(signing: try P256.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x55, count: 32)),
            encryption: try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(repeating: 0x61, count: 32)))
        identity = AtemE2EIdentity(storage: TestAtemStorage(), crypto: crypto, screenLocked: { true })
        _ = try identity.remotePublicKeys()
        device = "mgr-1"
        keys = try AstationCustodyKeyProvider(identity: identity, keyID: device)
        station.copies["host-tpm"] = try XCTUnwrap((auto["copies"] as? [String: String])?[XCTUnwrap(row["held"] as? String)])
        let lock = try XCTUnwrap((row["evidence"] as? [String: Any])?["lock"] as? [String: String])
        station.locks["host-tpm"] = RemoteCredentialSigned(statement: Self.hex(lock["statement"]!), signature: Self.hex(lock["signature"]!))

        let custody = controller(), pending = try XCTUnwrap(row["pending"] as? String)
        XCTAssertTrue(custody.channelEvent(host: "host-tpm", op: "unlock_pending", json: pending))
        try await settle { !channelSent.isEmpty || !prompts.isEmpty }
        XCTAssertTrue(prompts.isEmpty, "\(String(describing: prompts.first?.prompt.change))")
        guard case ("host-tpm", .unlockAnswer(let id, .grant))? = channelSent.last else { return XCTFail("a grant") }
        let accepted = try Self.json(["type": "session", "data": ["v": 1, "op": "unlock_result",
            "id": "7f3a4b5c-6d7e-4f80-8b92-a3b4c5d6e7f8", "re": "6e2f3a4b-5c6d-4e7f-9a81-92a3b4c5d6e7", "unlock_id": id,
            "outcome": "accepted"]])
        XCTAssertTrue(custody.channelEvent(host: "host-tpm", op: "unlock_result", json: accepted))
        try await settle { station.reports.map(\.host) == ["host-tpm"] }
    }

    func testUnlocksAreShownInTurnOnceTheirPageHasReadThem() {
        func prompt(_ id: String, _ host: String) -> RemoteUnlockCustodian.Prompt {
            .init(unlockID: id, hostID: host, bootID: "boot", requestTime: 0, copyCreatedAt: 0, lastRelease: nil, staleKey: nil,
                confirmations: [.fresh], ask: UnlockAsk(by: .person, why: nil, machine: nil))
        }
        let requests = HostUnlockRequests()
        var changed: [String] = [], decided: [RemoteUnlockCustodian.Decision] = []
        requests.changed = { changed.append($0) }
        let cancel = requests.present(prompt("u1", "host-a")) { decided.append($0) }
        _ = requests.present(prompt("u2", "host-b")) { decided.append($0) }
        XCTAssertEqual(requests.next { $0 == "host-b" }, "host-b")
        XCTAssertEqual(requests.next { _ in true }, "host-a")
        XCTAssertNil(requests.next { _ in true }, "each comes up once")
        XCTAssertEqual(requests.first("host-a")?.unlockID, "u1")
        cancel()
        XCTAssertNil(requests.first("host-a"))
        XCTAssertEqual(decided, [], "an unlock that ended elsewhere has no decision")
        requests.deny("u2")
        requests.deny("u2")
        XCTAssertEqual(decided, [.deny])
        XCTAssertEqual(changed, ["host-a", "host-b", "host-a", "host-b"])
    }

    func testTheLinkMessagesMatchAtemsShapes() throws {
        let id = "6f1c2b0e-4d1a-4c2b-9f3e-2a1b0c9d8e7f"
        guard case .custodyUnlockRequest(let custody) = try JSONDecoder().decode(AstationMessage.self, from: Data(
            #"{"type":"unlockRequest","data":{"ask":{"by":"session","session_id":"ses-abcdefgh2345"},"request":"AQI=","signature":"AwQ=","unlock_id":"\#(id)"}}"#.utf8)) else {
            return XCTFail("a request with unlock_id")
        }
        XCTAssertEqual(custody, AtemCustodyUnlockRequest(request: Data([1, 2]), signature: Data([3, 4]), unlockID: id,
            ask: UnlockAsk(by: .session(sessionId: "ses-abcdefgh2345"), why: nil, machine: nil)))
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
