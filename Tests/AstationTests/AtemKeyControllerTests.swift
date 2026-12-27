import AstationRemote
import AtemClient
import CryptoKit
import XCTest
@testable import Menubar

/// The Mac as a key custodian of K rotation v2, with Atem's key vectors (native-remote's keys-v1.json and the
/// `key_needed` part of r9-vectors-push-hint.json) and the vectors' dev-mac keys behind the Mac's identity.
@MainActor
final class AtemKeyControllerTests: XCTestCase {
    final class FakeStation: RemoteKeyStation, @unchecked Sendable {
        var stored: [KeySignedState] = []
        /// Other managers' states by signer.
        var others: [String: KeySignedState] = [:]
        var outcome: RemoteKeyStateStore = .stored
        var fails = false
        var reads: [String] = []
        /// A signer whose states can't be read.
        var unread: String?
        @MainActor func keyStates(genesis: String, signer: String) async throws -> [KeySignedState] {
            reads.append(signer)
            if signer == unread { throw RemoteCustodyStationError.unavailable }
            if signer == "dev-mac" { return stored.suffix(1) }
            return others[signer].map { [$0] } ?? []
        }
        @MainActor func storeKeyState(_ state: KeySignedState, genesis: String, signer: String) async throws -> RemoteKeyStateStore {
            if fails { throw RemoteCustodyStationError.unavailable }
            if outcome == .stored { stored.append(state) }
            return outcome
        }
    }

    private var root: [String: Any] = [:]
    private var push: [String: Any] = [:]
    private var account = ""
    private var genesis = ""
    private var chain: [String] = []
    private var head = 11
    private var wall: UInt64 = 1_793_264_500_000
    private var identity: AtemE2EIdentity!
    private var crypto: TestAtemCryptography!
    private var book: AtemKeyBook?
    private var station: FakeStation!
    private var sent: [(host: String, id: String, operation: RemoteAgentOperation)] = []
    private var ready = ["host-a"]
    private var held: [String: Data] = [:]
    private var failWrites = false
    /// Each pass over what no host sealed: its kid and the retired ones, and the signatures and stored states before it.
    private var reseals: [(kid: String, retired: Set<String>, signed: Int, stored: Int)] = []
    private var resealFails = false
    /// How many rows nobody can seal.
    private var unreadable = 0
    private let kid1 = "b982533d", kid2 = "7a3c9e10", kid3 = "5d1f0c24"

    override func setUp() async throws {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("native-remote/Tests/AstationRemoteTests/Fixtures")
        root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fixtures.appendingPathComponent("keys-v1.json"))) as? [String: Any])
        push = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf:
            fixtures.appendingPathComponent("r9-vectors-push-hint.json"))) as? [String: Any])
        let inputs = try XCTUnwrap(root["inputs"] as? [String: Any])
        account = try XCTUnwrap(inputs["account_id"] as? String)
        genesis = try XCTUnwrap(inputs["genesis_hash"] as? String)
        chain = try XCTUnwrap(root["chain"] as? [[String: Any]]).map { try Self.json(XCTUnwrap($0["entry"])) }
        let mac = try XCTUnwrap((inputs["keys"] as? [String: Any])?["dev-mac"] as? [String: Any])
        crypto = TestAtemCryptography(
            signing: try P256.Signing.PrivateKey(rawRepresentation: Self.hex(try XCTUnwrap(mac["auth_secret"] as? String))),
            encryption: try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Self.hex(try XCTUnwrap(
                (push["recipient_secrets"] as? [String: Any])?["dev-mac"] as? String))))
        identity = AtemE2EIdentity(storage: TestAtemStorage(), crypto: crypto)
        _ = try identity.remotePublicKeys()
        let k = try XCTUnwrap(inputs["k"] as? [String: Any])
        for kid in [kid1, kid2, kid3] {
            held[kid] = Self.hex(try XCTUnwrap((k[kid] as? [String: Any])?["secret"] as? String))
        }
        station = FakeStation()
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

    private var clock: HostClock { HostClock(wallMs: wall, monoMs: 1000, bootId: "mac-key-tests") }

    private func log(_ seq: Int? = nil) throws -> MembershipLog {
        try MembershipLog.verify(accountId: account, genesisHash: genesis, entries: Array(chain.prefix(seq ?? head)), now: clock)
    }

    private var hostPub: Data {
        get throws { Self.hex(try XCTUnwrap(((root["inputs"] as? [String: Any])?["host"] as? [String: Any])?["device_pub"] as? String)) }
    }

    private func report(_ name: String) throws -> KeyMigrationReport {
        let row = try XCTUnwrap(((root["migration_reports"] as? [String: Any])?["reports"] as? [[String: Any]])?
            .first { $0["name"] as? String == name })
        return KeyMigrationReport(kid: try XCTUnwrap(row["kid"] as? String), stateHash: try XCTUnwrap(row["state_hash"] as? String),
            remaining: try XCTUnwrap(row["remaining"] as? UInt64), keyProof: try XCTUnwrap(row["key_proof"] as? String))
    }

    private func controller(kids: [String]? = nil) -> AtemKeyController {
        let scope = AtemCustodyController.Scope(account: account, genesis: genesis, device: "dev-mac", station: "https://station.invalid")
        var count = 0
        return AtemKeyController(environment: .init(
            scope: { scope },
            log: { [unowned self] in try log() },
            keys: { [unowned self] _ in kids.map { names in held.filter { names.contains($0.key) } } ?? held },
            readBook: { [unowned self] _ in book },
            writeBook: { [unowned self] _, value in
                if failWrites { throw RemoteRecoveryError.storageUncertain }
                book = value
            },
            signer: { [unowned self] scope in try identity.keySigner(deviceID: scope.device) },
            station: { [unowned self] _ in station },
            hintKeys: { [unowned self] scope in try AstationCustodyKeyProvider(identity: identity, keyID: scope.device) },
            send: { [unowned self] host, operation in
                guard ready.contains(host) else { return nil }
                count += 1
                let id = String(format: "aaaaaaaa-0000-4000-8000-%012d", count)
                sent.append((host, id, operation))
                return id
            },
            ready: { [unowned self] in ready },
            reseal: { [unowned self] _, _, kid, retired, count in
                reseals.append((kid, retired, crypto.signingCalls, station.stored.count))
                if resealFails { throw RemoteProjectReposError.unavailable }
                if unreadable <= count { unreadable = 0 }
                return unreadable
            },
            wall: { [unowned self] in wall }))
    }

    private func info(re: String, held: [String], state: KeyCountingState? = nil, need: KeyNeedKind? = nil,
                      migration: KeyMigrationReport? = nil) throws -> KeyInfoMessage {
        let log = try log()
        return KeyInfoMessage(id: "bbbbbbbb-0000-4000-8000-000000000001", re: re, deviceId: "host-a", devicePub: try hostPub,
            head: log.head(), currentKid: keyCurrentKid(log: log), locked: false, held: held,
            lacking: held.contains(keyCurrentKid(log: log) ?? "") ? nil : keyCurrentKid(log: log), state: state, need: need,
            pending: 0, migration: migration)
    }

    private func result(re: String, state: KeyItemOutcome?, grants: [KeyItemOutcome]) -> KeyPutResultInfo {
        KeyPutResultInfo(id: "cccccccc-0000-4000-8000-000000000001", re: re,
            state: state.map { KeyItemResult(outcome: $0, code: $0 == .pending ? "locked" : nil, detail: nil) },
            grants: grants.map { KeyItemResult(outcome: $0, code: nil, detail: nil) })
    }

    private func settle(until done: () -> Bool) async throws {
        for _ in 0..<200 where !done() { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(done(), "the controller didn't settle")
    }

    private var lastGet: String? {
        guard let last = sent.last, case .keyGet = last.operation else { return nil }
        return last.id
    }

    private var lastIsPut: Bool {
        guard let last = sent.last, case .keyPut = last.operation else { return false }
        return true
    }

    private func lastPut() throws -> (id: String, state: KeyStateFields?, grants: [KeyGrantFields]) {
        guard let last = sent.last, case let .keyPut(state, grants) = last.operation else {
            XCTFail("the last operation isn't a key_put")
            throw CancellationError()
        }
        return (last.id, try state.map { try keyStateParse(statement: $0.statement) },
            try grants.map { try keyGrantParse(statement: $0.statement) })
    }

    /// This Mac's committed `enabling` for kid2 at head 11, already at the Station.
    private func committedEnabling() async throws {
        head = 11
        let keys = controller()
        keys.committed(kid: kid2)
        try await settle { station.stored.count == 1 && !sent.isEmpty }
        XCTAssertEqual(try keyStateParse(statement: station.stored[0].statement).mode, .enabling)
        sent = []
    }

    // MARK: Hints, gets and puts

    func testAHintAsksTheHostAndItsKeyInfoGetsTheCurrentGrantAndTheCommittedEnabling() async throws {
        try await committedEnabling()
        let keys = controller()
        let hint = try Self.json(XCTUnwrap((push["key_needed"] as? [Any])?.first))
        wall = try XCTUnwrap(push["verifier_now"] as? UInt64)
        head = 6
        XCTAssertTrue(keys.receiveHint(hint), "dev-mac's open hint for host-a")
        XCTAssertFalse(keys.receiveHint(hint), "a repeat")
        let get = try XCTUnwrap(lastGet)
        XCTAssertEqual(sent.map(\.host), ["host-a"])

        head = 11
        wall = 1_793_264_500_000
        keys.channelReply(host: "host-a", .info(try info(re: get, held: [kid1], need: .grant)))
        let put = try lastPut()
        XCTAssertEqual(put.state?.mode, .enabling)
        XCTAssertEqual(put.state?.kid, kid2)
        XCTAssertEqual(put.grants.map(\.kid), [kid2], "host-a holds kid1")
        XCTAssertEqual(put.grants.first?.devicePub, try hostPub)

        keys.channelReply(host: "host-a", .result(result(re: put.id, state: .applied, grants: [.applied])))
        let again = try XCTUnwrap(lastGet, "key_get again after every result")
        keys.channelReply(host: "host-a", .info(try info(re: again, held: [kid1, kid2],
            state: KeyCountingState(kid: kid2, mode: .enabling))))
        XCTAssertFalse(lastIsPut, "migrating: nothing more yet")
        XCTAssertEqual(station.stored.count, 1, "nothing new for the Station")
    }

    func testOnGoesToAHostOnlyAfterItsReportVerifiesAndAfterTheStationKeepsIt() async throws {
        try await committedEnabling()
        let keys = controller()
        keys.channelReady(host: "host-a")
        var get = try XCTUnwrap(lastGet)
        let signs = crypto.signingCalls

        var tampered = try report("R1")
        tampered.keyProof = String(repeating: "0", count: 64)
        keys.channelReply(host: "host-a", .info(try info(re: get, held: [kid1, kid2],
            state: KeyCountingState(kid: kid2, mode: .enabling), need: .on, migration: tampered)))
        XCTAssertEqual(crypto.signingCalls, signs, "a report that doesn't verify gets no on")
        XCTAssertFalse(lastIsPut)

        keys.channelReady(host: "host-a")
        get = try XCTUnwrap(lastGet)
        station.outcome = .notYet("migration_incomplete")
        keys.channelReply(host: "host-a", .info(try info(re: get, held: [kid1, kid2],
            state: KeyCountingState(kid: kid2, mode: .enabling), need: .on, migration: try report("R1"))))
        try await settle { book?.states.count == 2 }
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertTrue(sent.allSatisfy { if case .keyPut = $0.operation { return false }; return true },
            "the Station refused it for now: no host gets on")
        XCTAssertFalse(book?.on.contains(kid2) ?? true)

        station.outcome = .stored
        wall += AtemKeyController.unreadableDelay
        keys.poll(hints: [])
        get = try XCTUnwrap(lastGet, "asked again after the wait")
        keys.channelReply(host: "host-a", .info(try info(re: get, held: [kid1, kid2],
            state: KeyCountingState(kid: kid2, mode: .enabling), need: .on, migration: try report("R1"))))
        try await settle { lastIsPut }
        XCTAssertEqual(try lastPut().state?.mode, .on)
        XCTAssertEqual(Set(station.stored.map(\.statement)).count, 2, "one on, which the poll may send too")
        XCTAssertEqual(try keyStateParse(statement: station.stored[1].statement).mode, .on, "stored before the put")
        XCTAssertEqual(try lastPut().grants.count, 0)
        XCTAssertTrue(book?.on.contains(kid2) == true)

        keys.channelReply(host: "host-a", .result(result(re: try lastPut().id, state: .applied, grants: [])))
        XCTAssertTrue(book?.retired.contains(kid1) == true, "on kid2 retires kid1 for good")
        XCTAssertEqual(book?.hostsOn(kid: kid2, log: try log()), ["host-a"])
        XCTAssertEqual(keys.status(log: try log(), hosts: ["host-a"], due: false), .on(kid: kid2))
    }

    private func migrated(_ keys: AtemKeyController, _ name: String, held: [String]? = nil) throws {
        keys.channelReply(host: "host-a", .info(try info(re: XCTUnwrap(lastGet), held: held ?? [kid2],
            state: KeyCountingState(kid: kid2, mode: .enabling), migration: try report(name))))
    }

    func testRowsNobodyCanSealHoldOnBackUntilTheOwnerDeletesThem() async throws {
        reseals = []
        unreadable = 2
        try await committedEnabling()
        let keys = controller()
        keys.channelReady(host: "host-a")
        let signs = crypto.signingCalls
        try migrated(keys, "R1", held: [])
        try await settle { lastIsPut }
        XCTAssertNil(try lastPut().state, "the grant goes alone")
        XCTAssertEqual(crypto.signingCalls, signs + 1)
        XCTAssertEqual(station.stored.count, 1, "no on for the Station")
        XCTAssertEqual(keys.status(log: try log(), hosts: ["host-a"], due: false),
            .rotating(kid: kid2, hostsOn: 0, hosts: 1, unreadable: 2))
        keys.channelReply(host: "host-a", .result(result(re: try lastPut().id, state: nil, grants: [.applied])))
        wall += AtemKeyController.retryDelay
        keys.poll(hints: [])
        try migrated(keys, "R1")
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(reseals.count, 1, "the account isn't read again this soon")

        func refused(_ kid: String, _ count: Int) async {
            do {
                try await keys.deleteUnreadable(kid: kid, count: count)
                XCTFail("deleted")
            } catch { XCTAssertEqual(error as? RemoteRowsError, .rowsLeft) }
        }
        // One more came up since the owner read the status: nothing is deleted, and the status says so.
        unreadable = 3
        await refused(kid2, 2)
        XCTAssertEqual(unreadable, 3)
        XCTAssertEqual(keys.status(log: try log(), hosts: ["host-a"], due: false),
            .rotating(kid: kid2, hostsOn: 0, hosts: 1, unreadable: 3))
        await refused(kid1, 3)
        XCTAssertEqual(reseals.count, 2, "the question was about another key")
        try await keys.deleteUnreadable(kid: kid2, count: 3)

        // Every ready host is asked again. What its own older report left is sealed by now.
        try migrated(keys, "R3")
        try await settle { lastIsPut }
        XCTAssertEqual(try lastPut().state?.mode, .on)
        XCTAssertEqual(reseals.count, 3, "nothing is read again once nothing is left")
        keys.channelReply(host: "host-a", .result(result(re: try lastPut().id, state: .applied, grants: [])))
        XCTAssertEqual(keys.status(log: try log(), hosts: ["host-a"], due: false), .on(kid: kid2))
    }

    func testNoPassRunsWithAnotherManagersStatesUnread() async throws {
        reseals = []
        try await committedEnabling()
        station.unread = "dev-laptop"
        let keys = controller()
        keys.channelReady(host: "host-a")
        try migrated(keys, "R1")
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(reseals.count, 0, "it may have retired a key this device would hand in")
        XCTAssertEqual(station.stored.count, 1)

        station.unread = nil
        wall += AtemKeyController.retryDelay
        keys.poll(hints: [])
        try migrated(keys, "R1")
        try await settle { lastIsPut }
        XCTAssertEqual(reseals.map(\.retired), [[]])
    }

    func testARetiredKidIsNamedToEveryPassThoughTheListStillHasIt() async throws {
        reseals = []
        var kept = AtemKeyBook(genesis: genesis)
        kept.verifiedOn(kid2, listed: [kid2, kid1])
        kept.committed = kid3
        // This device's own `on`, signed when the Station couldn't take it yet.
        let on = try RemoteKeyCustodian.KnownState(state("S22"))
        head = 17
        kept.keep(on, listed: keyListedKids(log: try log()))
        book = kept
        let keys = controller()
        keys.poll(hints: [])
        try await settle { station.stored.count == 1 }
        XCTAssertEqual(reseals.map(\.kid), [kid3])
        XCTAssertEqual(reseals.map(\.retired), [[kid1]], "kid1, which the newest k_backup still lists")
        XCTAssertEqual(reseals.first?.stored, 0, "before the Station gets the on")
        XCTAssertEqual(station.stored, [on.wire])
    }

    func testAPendingItemIsNotPutAgainInTheSameExchangeAndABusyHostIsAskedAgainLater() async throws {
        try await committedEnabling()
        let keys = controller()
        keys.channelReady(host: "host-a")
        keys.channelReply(host: "host-a", .info(try info(re: XCTUnwrap(lastGet), held: [kid1])))
        let first = try lastPut()
        XCTAssertEqual(first.grants.map(\.kid), [kid2])
        keys.channelReply(host: "host-a", .result(result(re: first.id, state: .pending, grants: [.pending])))
        keys.channelReply(host: "host-a", .info(try info(re: XCTUnwrap(lastGet), held: [kid1])))
        XCTAssertEqual(sent.filter { if case .keyPut = $0.operation { return true }; return false }.count, 1,
            "what waits on the host waits for its next hint")

        keys.channelReady(host: "host-a")
        let get = try XCTUnwrap(lastGet)
        keys.channelRefused(host: "host-a", re: get, code: "busy")
        let before = sent.count
        keys.poll(hints: [])
        XCTAssertEqual(sent.count, before, "not before the wait")
        wall += AtemKeyController.retryDelay
        keys.poll(hints: [])
        XCTAssertNotNil(lastGet, "a busy host is asked again")
        keys.channelReply(host: "host-a", .info(try info(re: XCTUnwrap(lastGet), held: [kid1])))
        XCTAssertEqual(try lastPut().grants.map(\.kid), [kid2], "a new exchange puts again")
    }

    func testNothingIsSignedBeforeThisMacCommitsTheKBackup() async throws {
        head = 11
        let keys = controller()
        keys.channelReady(host: "host-a")
        let signs = crypto.signingCalls
        keys.channelReply(host: "host-a", .info(try info(re: XCTUnwrap(lastGet), held: [kid1, kid2], need: .state)))
        XCTAssertEqual(crypto.signingCalls, signs, "no enabling for a kid this Mac didn't commit")
        XCTAssertTrue(station.stored.isEmpty)
        XCTAssertNil(book?.committed)

        let gets = sent.count
        keys.committed(kid: kid2)
        try await settle { station.stored.count == 1 && sent.count == gets + 1 }
        XCTAssertEqual(try keyStateParse(statement: station.stored[0].statement).mode, .enabling)
        XCTAssertNotNil(lastGet, "every ready host is asked once the state is stored")
    }

    func testTheFirstKeyGoesStraightToOn() async throws {
        head = 8
        let keys = controller()
        keys.committed(kid: kid1)
        try await settle { station.stored.count == 1 }
        let state = try keyStateParse(statement: station.stored[0].statement)
        XCTAssertEqual(state.mode, .on, "a one-kid k_backup goes straight to on")
        XCTAssertEqual(state.kid, kid1)
        try await settle { lastGet != nil }
        keys.channelReply(host: "host-a", .info(try info(re: XCTUnwrap(lastGet), held: [])))
        let put = try lastPut()
        XCTAssertEqual(put.state?.mode, .on)
        XCTAssertEqual(put.grants.map(\.kid), [kid1])
        XCTAssertEqual(station.stored.count, 1, "the stored on, not a second one")
        XCTAssertEqual(keys.status(log: try log(), hosts: ["host-a"], due: false), .on(kid: kid1))
    }

    /// One that waits for a pass may run before the one that began it.
    func testSealingAgainNeverSpinsOnAPassThatEnded() async throws {
        reseals = []
        unreadable = 2
        try await committedEnabling()
        let keys = controller()
        for _ in 0..<50 {
            let asked = [TaskPriority.background, .high, .low, .high].map { priority in
                Task(priority: priority) { @MainActor in try? await keys.deleteUnreadable(kid: kid2, count: 1) }
            }
            for task in asked { _ = await task.value }
        }
        XCTAssertEqual(reseals.count, 200, "each ran its own pass")
    }

    func testWhatNoHostSealedIsSealedAgainBeforeANewKeysOnIsSigned() async throws {
        reseals = []
        try await committedEnabling()
        XCTAssertEqual(reseals.count, 0, "an enabling waits for nothing")
        let keys = controller()
        keys.channelReady(host: "host-a")
        var get = try XCTUnwrap(lastGet)
        let signs = crypto.signingCalls

        // A row can't be stored: no on.
        resealFails = true
        keys.channelReply(host: "host-a", .info(try info(re: get, held: [kid1, kid2],
            state: KeyCountingState(kid: kid2, mode: .enabling), need: .on, migration: try report("R1"))))
        try await settle { reseals.count == 1 }
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(crypto.signingCalls, signs)
        XCTAssertFalse(lastIsPut)
        XCTAssertEqual(station.stored.count, 1, "no on for the Station")
        let asked = sent.count
        keys.poll(hints: [])
        XCTAssertEqual(sent.count, asked, "not before the wait")

        resealFails = false
        wall += AtemKeyController.retryDelay
        keys.poll(hints: [])
        get = try XCTUnwrap(lastGet, "asked again after the wait")
        keys.channelReply(host: "host-a", .info(try info(re: get, held: [kid1, kid2],
            state: KeyCountingState(kid: kid2, mode: .enabling), need: .on, migration: try report("R1"))))
        try await settle { lastIsPut }
        XCTAssertEqual(try lastPut().state?.mode, .on)
        XCTAssertEqual(reseals.map(\.kid), [kid2, kid2])
        XCTAssertEqual(reseals.last?.signed, signs, "sealed again and stored before the on was signed")
        XCTAssertEqual(reseals.last?.stored, 1)
    }

    func testTheFirstKeysOnWaitsForThatAndTheHostsKeyDoesNot() async throws {
        reseals = []
        resealFails = true
        head = 8
        let keys = controller()
        keys.committed(kid: kid1)
        try await settle { reseals.count == 1 }
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertTrue(station.stored.isEmpty, "no on")

        keys.channelReady(host: "host-a")
        keys.channelReply(host: "host-a", .info(try info(re: XCTUnwrap(lastGet), held: [])))
        try await settle { lastIsPut }
        XCTAssertNil(try lastPut().state)
        XCTAssertEqual(try lastPut().grants.map(\.kid), [kid1], "the grant goes alone")
        XCTAssertTrue(station.stored.isEmpty)

        resealFails = false
        wall += AtemKeyController.retryDelay
        keys.poll(hints: [])
        try await settle { station.stored.count == 1 }
        XCTAssertEqual(try keyStateParse(statement: station.stored[0].statement).mode, .on)
        XCTAssertEqual(reseals.last?.stored, 0)
        let tries = reseals.count
        keys.poll(hints: [])
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(reseals.count, tries, "once per key")
    }

    func testTheStationIsReachedBeforeAnyHostAndAnUnreachableOneIsTriedAgainAtThePoll() async throws {
        head = 11
        station.fails = true
        let keys = controller()
        keys.committed(kid: kid2)
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertTrue(sent.isEmpty, "no host is asked before the Station keeps the enabling")
        station.fails = false
        keys.poll(hints: [])
        try await settle { station.stored.count == 1 && lastGet != nil }
        XCTAssertEqual(book?.states.count, 1, "the same enabling, not a second signature")
    }

    // MARK: Rotation

    private func state(_ name: String) throws -> KeySignedState {
        let row = try XCTUnwrap((root["statements"] as? [[String: Any]])?.first { $0["name"] as? String == name })
        return KeySignedState(statement: Self.hex(try XCTUnwrap(row["statement_hex"] as? String)),
            signature: Self.hex(try XCTUnwrap(row["signature_hex"] as? String)))
    }

    /// dev-laptop, a P-256 manager at head 11: its `on` for kid2.
    private func laptopOn() throws -> KeySignedState {
        let secret = try XCTUnwrap(((root["inputs"] as? [String: Any])?["keys"] as? [String: Any])?["dev-laptop"] as? [String: Any])
        let key = try P256.Signing.PrivateKey(rawRepresentation: Self.hex(try XCTUnwrap(secret["auth_secret"] as? String)))
        let request = try keyStateRequest(log: log(11), signer: "dev-laptop", mode: .on, kid: kid2)
        let input = request.signingRequest(keyId: "dev-laptop").input
        let signature = try AtemE2ECrypto.normalizedP256Signature(key.signature(for: input).rawRepresentation)
        guard case .state(let signed) = try request.finish(signature: signature) else { throw CancellationError() }
        return signed
    }

    func testAHostsOnClaimRetiresNothingDurablyAndAManagersCheckedOnDoes() async throws {
        head = 11
        let keys = controller()
        keys.channelReady(host: "host-a")
        keys.channelReply(host: "host-a", .info(try info(re: XCTUnwrap(lastGet), held: [kid1, kid2],
            state: KeyCountingState(kid: kid2, mode: .on))))
        XCTAssertEqual(book?.retired ?? [], [], "a host's claim alone never retires kid1")
        XCTAssertEqual(book?.on ?? [], [])
        XCTAssertEqual(book?.hostsOn(kid: kid2, log: try log()), ["host-a"], "it counts for the status")

        station.others = ["dev-desk": try state("S7"), "dev-phone": try state("S3")]
        let ignored = await keys.onKids()
        XCTAssertEqual(ignored, [], "an Ed25519 manager's on and a demoted phone's state don't check")
        XCTAssertEqual(book?.retired ?? [], [])

        station.others["dev-laptop"] = try laptopOn()
        let on = await keys.onKids()
        XCTAssertEqual(on, [kid2])
        XCTAssertEqual(book?.retired, [kid1], "a current manager's checked on retires kid1")
        XCTAssertEqual(RemoteKeyRotation.kids(new: "n", listed: [kid2, kid1], on: on), ["n", kid2])
    }

    func testASupersededEnablingReadsTheOnThatBeatItAndIsNotSignedAgain() async throws {
        head = 11
        station.outcome = .superseded
        station.others["dev-laptop"] = try laptopOn()
        let keys = controller()
        keys.committed(kid: kid2)
        try await settle { book?.on.contains(kid2) == true && lastGet != nil }
        XCTAssertEqual(book?.retired, [kid1], "the checked on retires kid1")
        let signs = crypto.signingCalls
        station.outcome = .stored
        keys.poll(hints: [])
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(crypto.signingCalls, signs, "an on for the current kid exists: no enabling is signed again")
        XCTAssertTrue(station.stored.isEmpty)
    }

    func testASessionSendsThisMacsStateAgainWhenTheStationNoLongerKeepsIt() async throws {
        try await committedEnabling()
        let kept = station.stored
        station.stored = []
        let keys = controller()
        keys.poll(hints: [])
        try await settle { station.stored.count == 1 }
        XCTAssertEqual(station.stored, kept, "the same signed state, not a new one")
        XCTAssertTrue(station.reads.contains("dev-mac"))
        keys.poll(hints: [])
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(station.stored.count, 1, "read once a session")
    }

    // MARK: Pairing

    private func pair(at seq: Int, with keys: AtemKeyController) throws -> AtemDeviceVerified {
        head = seq
        let verify = try identity.verificationKeys(nonce: Data(repeating: 8, count: 32))
        try identity.markRecoverySaved(signingPublicKey: verify.signPub)
        let reveal = AtemVerifyReveal(devicePub: try hostPub,
            deviceSignPub: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation,
            unlockAuthPub: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation, nonce: Data(repeating: 4, count: 32))
        return try identity.completeVerification(account: account, deviceId: "host-a", reveal: reveal,
            transcript: Data(repeating: 9, count: 32), expectedSigningKey: verify.signPub,
            keys: keys.pairingKeys(account: account, log: try log()))
    }

    private func opened(_ grant: AtemKeyGrantJSON) throws -> (kid: String, key: Data) {
        let fields = try keyGrantParse(statement: grant.grant.statement)
        XCTAssertEqual([fields.account, fields.signer, fields.deviceId], [account, "dev-mac", "host-a"])
        let secret = Self.hex(try XCTUnwrap(((root["inputs"] as? [String: Any])?["host"] as? [String: Any])?["device_secret"] as? String))
        var recipient = try HPKE.Recipient(privateKey: Curve25519.KeyAgreement.PrivateKey(rawRepresentation: secret),
            ciphersuite: .Curve25519_SHA256_ChachaPoly,
            info: keyGrantInfo(account: account, deviceId: "host-a", devicePub: try hostPub, kid: fields.kid),
            encapsulatedKey: grant.encappedKey)
        return (fields.kid, try recipient.open(grant.ciphertext))
    }

    func testAPairingBeforeTheFirstKBackupCarriesNoKeyItems() throws {
        let verified = try pair(at: 7, with: controller())
        XCTAssertNil(verified.accountState)
        XCTAssertTrue(verified.grants.isEmpty)
        XCTAssertTrue(try identity.isVerified(account: account, deviceId: "host-a"))
    }

    func testAOneKidPairingGrantsItWithTheOnTheStationKeeps() async throws {
        let keys = controller()
        let before = try pair(at: 8, with: keys)
        XCTAssertNil(before.accountState, "no on at the Station yet")
        XCTAssertEqual(try before.grants.map(opened).map(\.kid), [kid1])

        keys.committed(kid: kid1)
        try await settle { station.stored.count == 1 }
        let verified = try pair(at: 8, with: keys)
        let state = try XCTUnwrap(verified.accountState)
        XCTAssertEqual(state.signed, station.stored[0])
        XCTAssertEqual(try keyStateParse(statement: state.statement).mode, .on)
        let opened = try verified.grants.map(opened)
        XCTAssertEqual(opened.map(\.kid), [kid1])
        XCTAssertEqual(opened.first?.key, held[kid1])
        XCTAssertTrue(AtemE2ECrypto.verifyP256Signature(verified.deviceVerified.signature,
            message: verified.deviceVerified.statement, publicKey: crypto.signing.publicKey.x963Representation),
            "the certificate is still atem-device-verified-v1 by this Mac's key")
        XCTAssertEqual(atemStatementFields(verified.deviceVerified).first, Data("atem-device-verified-v1".utf8))

        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(XCTUnwrap(verified.grants.first))) as? NSDictionary)
        let reference = try JSONSerialization.jsonObject(with: Data(keyGrantToJson(grant: XCTUnwrap(verified.grants.first).wire).utf8)) as? NSDictionary
        XCTAssertEqual(wire, reference, "the grant wire is the core's")
        let stateWire = try JSONSerialization.jsonObject(with: JSONEncoder().encode(state)) as? NSDictionary
        XCTAssertEqual(stateWire, try JSONSerialization.jsonObject(with: Data(keyStateToJson(state: state.signed).utf8)) as? NSDictionary)
    }

    func testAPairingDuringARotationGrantsEveryUnretiredKidAndNoState() async throws {
        try await committedEnabling()
        let rotating = try pair(at: 11, with: controller())
        XCTAssertNil(rotating.accountState, "an enabling only goes over the host's channel (R-19)")
        XCTAssertEqual(try rotating.grants.map(opened).map(\.kid), [kid2, kid1])

        book?.retired = [kid1]
        let later = try pair(at: 17, with: controller())
        XCTAssertNil(later.accountState)
        XCTAssertEqual(try later.grants.map(opened).map(\.kid), [kid3, kid2], "a retired kid is never granted again")

        let missing = try pair(at: 17, with: controller(kids: [kid1, kid2]))
        XCTAssertTrue(missing.grants.isEmpty, "nothing without the current kid's key")
    }

    func testRotationIsDueAfterARemovalARemovedHostOrADemotionAfterTheNewestKBackup() throws {
        XCTAssertFalse(RemoteKeyRotation.due(try log(7), now: clock), "a removal before the first k_backup")
        XCTAssertFalse(RemoteKeyRotation.due(try log(8), now: clock))
        XCTAssertTrue(RemoteKeyRotation.due(try log(9), now: clock), "dev-phone demoted")
        XCTAssertTrue(RemoteKeyRotation.due(try log(10), now: clock), "an add after it changes nothing")
        XCTAssertFalse(RemoteKeyRotation.due(try log(11), now: clock), "rotated")
        XCTAssertTrue(RemoteKeyRotation.due(try log(12), now: clock), "dev-laptop removed")
        XCTAssertTrue(RemoteKeyRotation.due(try log(16), now: clock), "host-b removed")
        XCTAssertFalse(RemoteKeyRotation.due(try log(17), now: clock), "another Mac's newer k_backup: this one stops")
    }

    func testTheNextKBackupKeepsKidsUpToTheNewestOnAndAtMostEight() {
        XCTAssertEqual(RemoteKeyRotation.kids(new: "n", listed: [kid2, kid1], on: [kid2]), ["n", kid2])
        XCTAssertEqual(RemoteKeyRotation.kids(new: "n", listed: [kid2, kid1], on: [kid1]), ["n", kid2, kid1])
        XCTAssertEqual(RemoteKeyRotation.kids(new: "n", listed: [kid2, kid1], on: []), ["n", kid2, kid1])
        let many = (0..<12).map { String(format: "%08x", $0) }
        XCTAssertEqual(RemoteKeyRotation.kids(new: "n", listed: many, on: []), ["n"] + many.prefix(7))
        XCTAssertEqual(RemoteKeyRotation.kids(new: "n", listed: many, on: [many[2]]), ["n"] + many.prefix(3))
    }

    func testStatusReadsNoKeyRotatingDueAndFailed() throws {
        XCTAssertEqual(AtemKeyStatus.read(log: try log(7), book: nil, hosts: ["host-a"], due: false), .noKey)
        XCTAssertEqual(AtemKeyStatus.read(log: try log(8), book: nil, hosts: ["host-a"], due: false), .on(kid: kid1))
        var book = AtemKeyBook(genesis: genesis)
        XCTAssertEqual(AtemKeyStatus.read(log: try log(11), book: book, hosts: ["host-a", "host-b"], due: false),
            .rotating(kid: kid2, hostsOn: 0, hosts: 2))
        let generation = try XCTUnwrap(try log(11).host(hostId: "host-a")?.hostTrustGen)
        book.hostOn("host-a", kid: kid2, generation: generation)
        XCTAssertEqual(AtemKeyStatus.read(log: try log(11), book: book, hosts: ["host-a", "host-b"], due: false),
            .rotating(kid: kid2, hostsOn: 1, hosts: 2))
        XCTAssertEqual(AtemKeyStatus.read(log: try log(11), book: book, hosts: ["host-a"], due: false),
            .rotating(kid: kid2, hostsOn: 1, hosts: 1), "a host's claim alone isn't a verified on")
        book.verifiedOn(kid2, listed: [kid2, kid1])
        XCTAssertEqual(AtemKeyStatus.read(log: try log(11), book: book, hosts: ["host-a"], due: false), .on(kid: kid2))
        XCTAssertEqual(AtemKeyStatus.read(log: try log(12), book: book, hosts: ["host-a"], due: true), .rotationDue)
        book.failure = "The Station is unavailable."
        XCTAssertEqual(AtemKeyStatus.read(log: try log(12), book: book, hosts: ["host-a"], due: true),
            .rotationFailed("The Station is unavailable."))
        XCTAssertEqual(AtemKeyStatus.rotating(kid: kid2, hostsOn: 1, hosts: 3).detail(hosts: 3), "Changing to 7a3c9e10. 1 of 3 hosts use it so far.")
        XCTAssertEqual(AtemKeyStatus.rotating(kid: kid2, hostsOn: 1, hosts: 3, unreadable: 13).detail(hosts: 3),
            "Changing to 7a3c9e10. 1 of 3 hosts use it so far. 13 unreadable items can’t move to the new key.")
        XCTAssertEqual(AtemKeyStatus.items(1), "1 unreadable item")
        XCTAssertEqual(AtemKeyStatus.on(kid: kid2).detail(hosts: 2), "Key 7a3c9e10, used by all 2 hosts")
        XCTAssertEqual(AtemKeyStatus.on(kid: kid2).detail(hosts: 1), "Key 7a3c9e10, used by your host")
        XCTAssertEqual(AtemKeyStatus.on(kid: kid2).detail(hosts: 0), "Key 7a3c9e10. No hosts are paired yet.")
        XCTAssertEqual(AtemKeyStatus.rotating(kid: kid2, hostsOn: 0, hosts: 1).detail(hosts: 1), "Changing to 7a3c9e10. 0 of 1 host uses it so far.")
        // Astation makes the next key by itself, unless it waits for something or failed.
        let states: [AtemKeyStatus] = [.on(kid: kid2), .rotating(kid: kid2, hostsOn: 0, hosts: 1), .rotationDue, .rotationWaitsForKeys,
            .rotationFailed("The Station is unavailable."), .noKey]
        XCTAssertEqual(states.map(\.changing), [false, true, true, false, false, false])
        XCTAssertEqual(states.map(\.kid), [kid2, kid2, nil, nil, nil, nil])
    }

    func testOnlyAShownRecoveryKeyForAnOlderKidIsOutOfDate() {
        XCTAssertFalse(AtemKeyStatus.recoveryKeyStale(shown: nil, current: kid2), "never shown, so nothing was saved")
        XCTAssertFalse(AtemKeyStatus.recoveryKeyStale(shown: kid2, current: kid2))
        XCTAssertFalse(AtemKeyStatus.recoveryKeyStale(shown: kid1, current: nil))
        XCTAssertTrue(AtemKeyStatus.recoveryKeyStale(shown: kid1, current: kid2), "a rotation, automatic or not")
    }

    // MARK: Review fixes (#396)

    func testACommitTheKeyRecordCouldntKeepIsReportedSoItIsOfferedAgain() async throws {
        head = 11
        let keys = controller()
        failWrites = true
        XCTAssertFalse(keys.committed(kid: kid2), "the coordinator keeps its marker")
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertTrue(station.stored.isEmpty)
        failWrites = false
        XCTAssertTrue(keys.committed(kid: kid2))
        try await settle { station.stored.count == 1 }
    }

    func testAHostIsCountedOnlyWhileItsLatestKeyInfoSaysOnAtItsTrustGeneration() async throws {
        head = 11
        let keys = controller()
        keys.channelReady(host: "host-a")
        keys.channelReply(host: "host-a", .info(try info(re: XCTUnwrap(lastGet), held: [kid1, kid2],
            state: KeyCountingState(kid: kid2, mode: .on))))
        XCTAssertEqual(book?.hostsOn(kid: kid2, log: try log()), ["host-a"])
        keys.channelReady(host: "host-a")
        keys.channelReply(host: "host-a", .info(try info(re: XCTUnwrap(lastGet), held: [kid1, kid2],
            state: KeyCountingState(kid: kid2, mode: .enabling))))
        XCTAssertEqual(book?.hostsOn(kid: kid2, log: try log()), [], "its latest key_info isn't on")
        XCTAssertEqual(keys.status(log: try log(), hosts: ["host-a"], due: false),
            .rotating(kid: kid2, hostsOn: 0, hosts: 1))

        let generation = try XCTUnwrap(try log().host(hostId: "host-a")?.hostTrustGen)
        book?.hostOn("host-a", kid: kid2, generation: generation + 1)
        XCTAssertEqual(book?.hostsOn(kid: kid2, log: try log()), [], "re-paired: it reports on again first")
        book?.hostOn("host-a", kid: kid2, generation: generation)
        XCTAssertEqual(book?.hostsOn(kid: kid2, log: try log()), ["host-a"])
    }

    func testMissingKeysShowTheRotationWaitingNotFailed() throws {
        head = 12
        let keys = controller()
        keys.rotationStopped(AstationKeyRotationError.keysMissing)
        let waiting = keys.status(log: try log(), hosts: ["host-a"], due: true)
        XCTAssertEqual(waiting, .rotationWaitsForKeys)
        XCTAssertEqual(waiting.detail(hosts: 1), "The key change waits for this Mac to receive every account key.")
        keys.rotationStopped(AstationKeyRotationError.superseded)
        XCTAssertEqual(keys.status(log: try log(), hosts: ["host-a"], due: true),
            .rotationFailed("Another manager changed the key first."))
        keys.rotationStopped(AstationKeyRotationError.keysMissing)
        XCTAssertTrue(keys.committed(kid: kid2))
        XCTAssertEqual(keys.status(log: try log(), hosts: ["host-a"], due: true), .rotationDue, "a commit clears it")
    }

    func testARotationIsTriedAtOnceThenNotAgainForAMinuteAfterOneThatDidntRotate() {
        var pacing = AtemKeyRotationPacing()
        XCTAssertTrue(pacing.mayTry(now: wall))
        pacing.tried(at: wall)
        XCTAssertFalse(pacing.mayTry(now: wall), "a commit right after a failed try waits")
        XCTAssertFalse(pacing.mayTry(now: wall + AtemKeyController.retryDelay - 1))
        XCTAssertTrue(pacing.mayTry(now: wall + AtemKeyController.retryDelay))
        pacing.clear()
        XCTAssertTrue(pacing.mayTry(now: wall), "after a rotation, the next removal rotates at once")
    }

    func testTheListIsReadForTheStatusOncePerHead() throws {
        var computed = 0
        var cache = AtemKeyListCache { log in
            computed += 1
            return (RemoteKeyRotation.due(log, now: self.clock), AtemKeyListCache.hosts(log))
        }
        let fifteen = try log(15)
        XCTAssertEqual(cache.reading(fifteen).hosts, ["host-a", "host-b"])
        XCTAssertEqual(cache.reading(try log(15)).hosts, ["host-a", "host-b"])
        XCTAssertEqual(computed, 1, "the same head isn't read again")
        let removed = cache.reading(try log(16))
        XCTAssertEqual(removed.hosts, ["host-a"], "host-b removed")
        XCTAssertTrue(removed.due)
        XCTAssertEqual(computed, 2)
    }
}
