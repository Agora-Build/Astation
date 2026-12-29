import AtemClient
import CryptoKit
import XCTest
@testable import AstationRemote

/// A phone as a key custodian of K rotation v2, with Atem's key vectors (keys-v1.json and the `key_needed` part of
/// r9-vectors-push-hint.json) and the vectors' dev-mac keys as this phone's.
@MainActor
final class RemoteKeyControllerTests: XCTestCase {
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

    private var v: KeyVectors!
    private var root: [String: Any] { v.root }
    private var push: [String: Any] = [:]
    private var account: String { v.account }
    private var genesis: String { v.genesis }
    private var head = 11
    private var wall: UInt64 = 1_793_264_500_000
    private var provider: VectorKeyProvider!
    private var hintProvider: VectorKeyProvider!
    private var signatures = 0
    private var book: RemoteKeyBook?
    private var station: FakeStation!
    private var sent: [(host: String, id: String, operation: RemoteAgentOperation)] = []
    private var ready = ["host-a"]
    private var reached: [String] = []
    private var held: [String: Data] = [:]
    /// Each pass over what no host sealed: its kid and the retired ones, and the signatures and stored states before it.
    /// Nil: this phone supplies no such step.
    private var reseals: [(kid: String, retired: Set<String>, signed: Int, stored: Int)]?
    private var resealFails = false
    /// How many rows nobody can seal.
    private var unreadable = 0
    /// The account's rows, for passes with the real store.
    private var memory: RemoteRowsStore?
    private let kid1 = "b982533d", kid2 = "7a3c9e10", kid3 = "5d1f0c24"

    override func setUp() async throws {
        v = try KeyVectors()
        push = try KeyVectors.load("r9-vectors-push-hint")
        provider = try v.provider("dev-mac")
        let secret = try XCTUnwrap((push["recipient_secrets"] as? [String: Any])?["dev-mac"] as? String)
        hintProvider = VectorKeyProvider(device: "dev-mac", auth: P256.Signing.PrivateKey().rawRepresentation,
            enc: CustodyVectors.hex(secret))
        held = try v.keys
        station = FakeStation()
    }

    private static func hex(_ text: String) -> Data { CustodyVectors.hex(text) }
    private static func json(_ value: Any) throws -> String { try CustodyVectors.json(value) }

    private var clock: HostClock { HostClock(wallMs: wall, monoMs: 1000, bootId: "phone-key-tests") }

    private func log(_ seq: Int? = nil) throws -> MembershipLog { try v.log(head: seq ?? head) }

    private var hostPub: Data { get throws { try v.hostPub } }

    private func report(_ name: String) throws -> KeyMigrationReport {
        let row = try XCTUnwrap(((root["migration_reports"] as? [String: Any])?["reports"] as? [[String: Any]])?
            .first { $0["name"] as? String == name })
        return KeyMigrationReport(kid: try XCTUnwrap(row["kid"] as? String), stateHash: try XCTUnwrap(row["state_hash"] as? String),
            remaining: try XCTUnwrap(row["remaining"] as? UInt64), keyProof: try XCTUnwrap(row["key_proof"] as? String))
    }

    private func signer() -> RemoteKeySigner {
        RemoteKeySigner(deviceID: "dev-mac") { [unowned self] request in
            signatures += 1
            return try provider.sign(request: request)
        }
    }

    private func reseal(_ log: MembershipLog, _ kid: String, _ retired: Set<String>, _ count: Int) async throws -> Int {
        reseals?.append((kid, retired, signatures, station.stored.count))
        if resealFails { throw RemoteGroupReposError.unavailable }
        if let memory { return try await memory.sealAgain(listed: keyListedKids(log: log), retired: retired, deleting: count) }
        if unreadable <= count { unreadable = 0 }
        return unreadable
    }

    private func controller(kids: [String]? = nil) -> RemoteKeyController {
        let scope = RemoteKeyController.Scope(account: account, genesis: genesis, device: "dev-mac", station: "https://station.invalid")
        var count = 0
        var environment = RemoteKeyController.Environment(
            scope: { scope },
            log: { [unowned self] in try log() },
            keys: { [unowned self] _ in kids.map { names in held.filter { names.contains($0.key) } } ?? held },
            readBook: { [unowned self] _ in book },
            writeBook: { [unowned self] _, value in book = value },
            signer: { [unowned self] _ in signer() },
            station: { [unowned self] _ in station },
            hintKeys: { [unowned self] _ in hintProvider },
            encKeyID: "enc",
            send: { [unowned self] host, operation in
                guard ready.contains(host) else { return nil }
                count += 1
                let id = String(format: "aaaaaaaa-0000-4000-8000-%012d", count)
                sent.append((host, id, operation))
                return id
            },
            ready: { [unowned self] in ready },
            reach: { [unowned self] host in reached.append(host) },
            wall: { [unowned self] in wall })
        if reseals != nil {
            environment.reseal = { [unowned self] _, log, kid, retired, count in try await reseal(log, kid, retired, count) }
        }
        return RemoteKeyController(environment: environment)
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

    /// This phone's committed `enabling` for kid2 at head 11, already at the Station.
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
        let signs = signatures

        var tampered = try report("R1")
        tampered.keyProof = String(repeating: "0", count: 64)
        keys.channelReply(host: "host-a", .info(try info(re: get, held: [kid1, kid2],
            state: KeyCountingState(kid: kid2, mode: .enabling), need: .on, migration: tampered)))
        XCTAssertEqual(signatures, signs, "a report that doesn't verify gets no on")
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
        wall += RemoteKeyController.unreadableDelay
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
        XCTAssertEqual(book?.hostsOn.keys.sorted(), ["host-a"])
        XCTAssertEqual(keys.status(log: try log(), hosts: ["host-a"], due: false), .on(kid: kid2))
    }

    private func migrated(_ keys: RemoteKeyController, _ name: String, held: [String]? = nil) throws {
        keys.channelReply(host: "host-a", .info(try info(re: XCTUnwrap(lastGet), held: held ?? [kid2],
            state: KeyCountingState(kid: kid2, mode: .enabling), migration: try report(name))))
    }

    func testRowsNobodyCanSealHoldOnBackUntilTheOwnerDeletesThem() async throws {
        reseals = []
        unreadable = 2
        try await committedEnabling()
        let keys = controller()
        keys.channelReady(host: "host-a")
        let signs = signatures
        try migrated(keys, "R1", held: [])
        try await settle { lastIsPut }
        XCTAssertNil(try lastPut().state, "the grant goes alone")
        XCTAssertEqual(signatures, signs + 1)
        XCTAssertEqual(station.stored.count, 1, "no on for the Station")
        XCTAssertEqual(keys.status(log: try log(), hosts: ["host-a"], due: false),
            .rotating(kid: kid2, hostsOn: 0, hosts: 1, unreadable: 2))
        keys.channelReply(host: "host-a", .result(result(re: try lastPut().id, state: nil, grants: [.applied])))
        wall += RemoteKeyController.retryDelay
        keys.poll(hints: [])
        try migrated(keys, "R1")
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(reseals!.count, 1, "the account isn't read again this soon")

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
        XCTAssertEqual(reseals!.count, 2, "the question was about another key")
        try await keys.deleteUnreadable(kid: kid2, count: 3)

        // Every ready host is asked again. What its own older report left is sealed by now.
        try migrated(keys, "R3")
        try await settle { lastIsPut }
        XCTAssertEqual(try lastPut().state?.mode, .on)
        XCTAssertEqual(reseals!.count, 3, "nothing is read again once nothing is left")
        keys.channelReply(host: "host-a", .result(result(re: try lastPut().id, state: .applied, grants: [])))
        XCTAssertEqual(keys.status(log: try log(), hosts: ["host-a"], due: false), .on(kid: kid2))
    }

    /// With the account's own rows: a host left some, and nobody can name the repo of one.
    func testTheRowsAreUnderTheNewKeyBeforeTheOnIsSigned() async throws {
        reseals = []
        let signer = P256.Signing.PrivateKey(), host = "key-rows.station.invalid"
        let rows = RowsStation(device: "dev-mac", genesis: genesis, key: PublicKeyData(alg: .p256, raw: signer.publicKey.x963Representation))
        RecoveryHTTPStub.install(host: host, handler: rows.take)
        defer { RecoveryHTTPStub.remove(host: host) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecoveryHTTPStub.self]
        memory = RemoteRowsStore(try RemoteRowsHTTP(relayURL: "https://" + host, configuration: config, device: "dev-mac",
            genesis: genesis, time: { 1_793_264_500_000 }, sign: { try signer.signature(for: $0).rawRepresentation },
            accessToken: { "synthetic-test-token" }), keys: held.map { AccountKey(kid: $0.key, k: $0.value) }, kid: kid2,
            repos: { [] }, name: { _ in nil }, log: { _ in })
        let old = AccountKey(kid: kid1, k: try XCTUnwrap(held[kid1])), new = AccountKey(kid: kid2, k: try XCTUnwrap(held[kid2]))
        let lost = try rowScopeRepo(kid: kid1, accountKey: old.k, repoKey: "github.com/agora-build/lost")
        try rows.fact("For another host", in: rowScopeHost(atemId: "host-b"), key: old)
        try rows.fact("Lost", in: lost, key: old)
        try rows.vault("Notes", in: rowScopeGlobal(), entries: ["one", "two"], key: old)

        try await committedEnabling()
        let keys = controller()
        keys.channelReady(host: "host-a")
        try migrated(keys, "R3")
        try await settle { book?.unreadable == 1 }
        XCTAssertEqual(rows.facts.map { ($0["content"] as! String).split(separator: ".")[1] }, [Substring(kid2), Substring(kid1)])
        XCTAssertEqual(station.stored.count, 1)

        try await keys.deleteUnreadable(kid: kid2, count: 1)
        XCTAssertEqual(try rows.opened([new]).map(\.text), ["For another host"])
        XCTAssertEqual(try rows.texts(rows.vaults[0]["vault_id"] as! String, key: new), ["one", "two"])
        try migrated(keys, "R3")
        try await settle { lastIsPut }
        XCTAssertEqual(try lastPut().state?.mode, .on)
    }

    func testNoPassRunsWithAnotherManagersStatesUnread() async throws {
        reseals = []
        try await committedEnabling()
        station.unread = "dev-laptop"
        let keys = controller()
        keys.channelReady(host: "host-a")
        try migrated(keys, "R1")
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(reseals!.count, 0, "it may have retired a key this device would hand in")
        XCTAssertEqual(station.stored.count, 1)

        station.unread = nil
        wall += RemoteKeyController.retryDelay
        keys.poll(hints: [])
        try migrated(keys, "R1")
        try await settle { lastIsPut }
        XCTAssertEqual(reseals!.map(\.retired), [[]])
    }

    func testARetiredKidIsNamedToEveryPassThoughTheListStillHasIt() async throws {
        reseals = []
        var kept = RemoteKeyBook(genesis: genesis)
        kept.verifiedOn(kid2, listed: [kid2, kid1])
        kept.committed = kid3
        // This device's own `on`, signed when the Station couldn't take it yet.
        let on = try v.known("S22")
        head = 17
        kept.keep(on, listed: keyListedKids(log: try log()))
        book = kept
        let keys = controller()
        keys.poll(hints: [])
        try await settle { station.stored.count == 1 }
        XCTAssertEqual(reseals!.map(\.kid), [kid3])
        XCTAssertEqual(reseals!.map(\.retired), [[kid1]], "kid1, which the newest k_backup still lists")
        XCTAssertEqual(reseals!.first?.stored, 0, "before the Station gets the on")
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
        wall += RemoteKeyController.retryDelay
        keys.poll(hints: [])
        XCTAssertNotNil(lastGet, "a busy host is asked again")
        keys.channelReply(host: "host-a", .info(try info(re: XCTUnwrap(lastGet), held: [kid1])))
        XCTAssertEqual(try lastPut().grants.map(\.kid), [kid2], "a new exchange puts again")
    }

    /// Each reply counts only on the channel of the host whose `key_get` or `key_put` it answers.
    func testAReplyCountsOnlyOnTheChannelOfTheHostWhoseOperationItAnswers() async throws {
        try await committedEnabling()
        ready = ["host-a", "host-b"]
        let keys = controller()
        keys.channelReady(host: "host-a")
        let getA = try XCTUnwrap(lastGet)
        keys.channelReady(host: "host-b")
        let getB = try XCTUnwrap(lastGet)
        XCTAssertNotEqual(getA, getB)

        let asked = sent.count
        keys.channelReply(host: "host-b", .info(try info(re: getA, held: [kid1])))
        XCTAssertEqual(sent.count, asked, "host-a's key_get answered on host-b's channel is ignored")
        XCTAssertTrue(keys.busy("host-a"))
        XCTAssertTrue(keys.busy("host-b"))

        keys.channelReply(host: "host-a", .info(try info(re: getA, held: [kid1])))
        let put = try lastPut()
        XCTAssertEqual(put.grants.map(\.kid), [kid2])
        let putting = sent.count
        keys.channelReply(host: "host-b", .result(result(re: put.id, state: .applied, grants: [.applied])))
        XCTAssertEqual(sent.count, putting, "host-a's key_put result on host-b's channel is ignored")
        XCTAssertTrue(keys.busy("host-a"), "host-a's put still waits")

        keys.channelReply(host: "host-a", .result(result(re: put.id, state: .applied, grants: [.applied])))
        XCTAssertEqual(sent.last?.host, "host-a", "its own result ends host-a's put: key_get again")
        XCTAssertNotNil(lastGet)
        XCTAssertTrue(keys.busy("host-b"), "host-b still waits for its own key_info")
    }

    func testNothingIsSignedBeforeThisPhoneCommitsTheKBackup() async throws {
        head = 11
        let keys = controller()
        keys.channelReady(host: "host-a")
        let signs = signatures
        keys.channelReply(host: "host-a", .info(try info(re: XCTUnwrap(lastGet), held: [kid1, kid2], need: .state)))
        XCTAssertEqual(signatures, signs, "no enabling for a kid this phone didn't commit")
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
        XCTAssertEqual(reseals!.count, 200, "each ran its own pass")
    }

    func testWhatNoHostSealedIsSealedAgainBeforeANewKeysOnIsSigned() async throws {
        reseals = []
        try await committedEnabling()
        XCTAssertEqual(reseals!.count, 0, "an enabling waits for nothing")
        let keys = controller()
        keys.channelReady(host: "host-a")
        var get = try XCTUnwrap(lastGet)
        let signs = signatures

        // A row can't be stored: no on.
        resealFails = true
        keys.channelReply(host: "host-a", .info(try info(re: get, held: [kid1, kid2],
            state: KeyCountingState(kid: kid2, mode: .enabling), need: .on, migration: try report("R1"))))
        try await settle { reseals!.count == 1 }
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(signatures, signs)
        XCTAssertFalse(lastIsPut)
        XCTAssertEqual(station.stored.count, 1, "no on for the Station")
        let asked = sent.count
        keys.poll(hints: [])
        XCTAssertEqual(sent.count, asked, "not before the wait")

        resealFails = false
        wall += RemoteKeyController.retryDelay
        keys.poll(hints: [])
        get = try XCTUnwrap(lastGet, "asked again after the wait")
        keys.channelReply(host: "host-a", .info(try info(re: get, held: [kid1, kid2],
            state: KeyCountingState(kid: kid2, mode: .enabling), need: .on, migration: try report("R1"))))
        try await settle { lastIsPut }
        XCTAssertEqual(try lastPut().state?.mode, .on)
        XCTAssertEqual(reseals!.map(\.kid), [kid2, kid2])
        XCTAssertEqual(reseals!.last?.signed, signs, "sealed again and stored before the on was signed")
        XCTAssertEqual(reseals!.last?.stored, 1)
    }

    func testTheFirstKeysOnWaitsForThatAndTheHostsKeyDoesNot() async throws {
        reseals = []
        resealFails = true
        head = 8
        let keys = controller()
        keys.committed(kid: kid1)
        try await settle { reseals!.count == 1 }
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertTrue(station.stored.isEmpty, "no on")

        keys.channelReady(host: "host-a")
        keys.channelReply(host: "host-a", .info(try info(re: XCTUnwrap(lastGet), held: [])))
        try await settle { lastIsPut }
        XCTAssertNil(try lastPut().state)
        XCTAssertEqual(try lastPut().grants.map(\.kid), [kid1], "the grant goes alone")
        XCTAssertTrue(station.stored.isEmpty)

        resealFails = false
        wall += RemoteKeyController.retryDelay
        keys.poll(hints: [])
        try await settle { station.stored.count == 1 }
        XCTAssertEqual(try keyStateParse(statement: station.stored[0].statement).mode, .on)
        XCTAssertEqual(reseals!.last?.stored, 0)
        let tries = reseals!.count
        keys.poll(hints: [])
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(reseals!.count, tries, "once per key")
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
        let signature = try RemoteP256Signature.normalize(key.signature(for: input).rawRepresentation)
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
        XCTAssertEqual(book?.hostsOn.keys.sorted(), ["host-a"], "it counts for the status")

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

    func testAHostWhoseLatestKeyInfoIsntOnStopsCounting() async throws {
        head = 11
        let keys = controller()
        keys.channelReady(host: "host-a")
        keys.channelReply(host: "host-a", .info(try info(re: XCTUnwrap(lastGet), held: [kid1, kid2],
            state: KeyCountingState(kid: kid2, mode: .on))))
        XCTAssertEqual(book?.hostsOn.keys.sorted(), ["host-a"])
        wall += RemoteKeyController.retryDelay
        keys.channelReady(host: "host-a")
        keys.channelReply(host: "host-a", .info(try info(re: XCTUnwrap(lastGet), held: [kid1, kid2],
            state: KeyCountingState(kid: kid2, mode: .enabling))))
        XCTAssertEqual(book?.hostsOn ?? [:], [:], "its latest key_info isn't on for the current kid")
    }

    func testASupersededEnablingReadsTheOnThatBeatItAndIsNotSignedAgain() async throws {
        head = 11
        station.outcome = .superseded
        station.others["dev-laptop"] = try laptopOn()
        let keys = controller()
        keys.committed(kid: kid2)
        try await settle { book?.on.contains(kid2) == true && lastGet != nil }
        XCTAssertEqual(book?.retired, [kid1], "the checked on retires kid1")
        let signs = signatures
        station.outcome = .stored
        keys.poll(hints: [])
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(signatures, signs, "an on for the current kid exists: no enabling is signed again")
        XCTAssertTrue(station.stored.isEmpty)
    }

    func testASessionSendsThisPhonesStateAgainWhenTheStationNoLongerKeepsIt() async throws {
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

    private func opened(_ grant: KeyGrantWire) throws -> (kid: String, key: Data) {
        let fields = try keyGrantParse(statement: grant.statement)
        XCTAssertEqual([fields.account, fields.signer, fields.deviceId], [account, "dev-mac", "host-a"])
        return (fields.kid, try v.open(grant, info: keyGrantInfo(account: account, deviceId: "host-a",
            devicePub: try hostPub, kid: fields.kid)))
    }

    private func pair(at seq: Int, with keys: RemoteKeyController) throws -> (state: KeySignedState?, grants: [KeyGrantWire]) {
        head = seq
        return try keys.pairingItems(log: log(), host: KeyHost(deviceId: "host-a", devicePub: hostPub))
    }

    func testAPairingBeforeTheFirstKBackupCarriesNoKeyItems() throws {
        let items = try pair(at: 7, with: controller())
        XCTAssertNil(items.state)
        XCTAssertTrue(items.grants.isEmpty)
    }

    func testAOneKidPairingGrantsItWithTheOnTheStationKeeps() async throws {
        let keys = controller()
        let before = try pair(at: 8, with: keys)
        XCTAssertNil(before.state, "no on at the Station yet")
        XCTAssertEqual(try before.grants.map(opened).map(\.kid), [kid1])

        keys.committed(kid: kid1)
        try await settle { station.stored.count == 1 }
        let items = try pair(at: 8, with: keys)
        let state = try XCTUnwrap(items.state)
        XCTAssertEqual(state, station.stored[0])
        XCTAssertEqual(try keyStateParse(statement: state.statement).mode, .on)
        let opened = try items.grants.map(opened)
        XCTAssertEqual(opened.map(\.kid), [kid1])
        XCTAssertEqual(opened.first?.key, held[kid1])
    }

    func testAPairingDuringARotationGrantsEveryUnretiredKidAndNoState() async throws {
        try await committedEnabling()
        let rotating = try pair(at: 11, with: controller())
        XCTAssertNil(rotating.state, "an enabling only goes over the host's channel (R-19)")
        XCTAssertEqual(try rotating.grants.map(opened).map(\.kid), [kid2, kid1])

        book?.retired = [kid1]
        let later = try pair(at: 17, with: controller())
        XCTAssertNil(later.state)
        XCTAssertEqual(try later.grants.map(opened).map(\.kid), [kid3, kid2], "a retired kid is never granted again")

        let missing = try pair(at: 17, with: controller(kids: [kid1, kid2]))
        XCTAssertTrue(missing.grants.isEmpty, "nothing without the current kid's key")
    }

    func testAHintedHostWithNoReadyChannelIsReachedAndAnsweredOnceItsChannelIsReady() async throws {
        try await committedEnabling()
        ready = []
        let keys = controller()
        let hint = try Self.json(XCTUnwrap((push["key_needed"] as? [Any])?.first))
        wall = try XCTUnwrap(push["verifier_now"] as? UInt64)
        head = 6
        XCTAssertTrue(keys.receiveHint(hint))
        XCTAssertEqual(reached, ["host-a"], "no channel: open one")
        XCTAssertTrue(sent.isEmpty)
        XCTAssertEqual(keys.needed, ["host-a"])
        ready = ["host-a"]
        keys.channelReady(host: "host-a")
        XCTAssertNotNil(lastGet)
        XCTAssertTrue(keys.busy("host-a"), "the channel stays open for the reply")
        keys.channelClosed(host: "host-a")
        XCTAssertFalse(keys.busy("host-a"))
    }

    func testRotationIsDueAfterARemovalARemovedHostOrADemotionAfterTheNewestKBackup() throws {
        XCTAssertFalse(RemoteKeyRotation.due(try log(7), now: clock), "a removal before the first k_backup")
        XCTAssertFalse(RemoteKeyRotation.due(try log(8), now: clock))
        XCTAssertTrue(RemoteKeyRotation.due(try log(9), now: clock), "dev-phone demoted")
        XCTAssertTrue(RemoteKeyRotation.due(try log(10), now: clock), "an add after it changes nothing")
        XCTAssertFalse(RemoteKeyRotation.due(try log(11), now: clock), "rotated")
        XCTAssertTrue(RemoteKeyRotation.due(try log(12), now: clock), "dev-laptop removed")
        XCTAssertTrue(RemoteKeyRotation.due(try log(16), now: clock), "host-b removed")
        XCTAssertFalse(RemoteKeyRotation.due(try log(17), now: clock), "another manager's newer k_backup: this one stops")
    }

    func testTheNextKBackupKeepsKidsUpToTheNewestOnAndAtMostEight() {
        XCTAssertEqual(RemoteKeyRotation.kids(new: "n", listed: [kid2, kid1], on: [kid2]), ["n", kid2])
        XCTAssertEqual(RemoteKeyRotation.kids(new: "n", listed: [kid2, kid1], on: [kid1]), ["n", kid2, kid1])
        XCTAssertEqual(RemoteKeyRotation.kids(new: "n", listed: [kid2, kid1], on: []), ["n", kid2, kid1])
        let many = (0..<12).map { String(format: "%08x", $0) }
        XCTAssertEqual(RemoteKeyRotation.kids(new: "n", listed: many, on: []), ["n"] + many.prefix(7))
        XCTAssertEqual(RemoteKeyRotation.kids(new: "n", listed: many, on: [many[2]]), ["n"] + many.prefix(3))
    }

    func testTheKidsTheNextKBackupLeavesOutArePrunedTrailingOnes() {
        XCTAssertEqual(RemoteKeyRotation.pruned(listed: [kid2, kid1],
            kids: RemoteKeyRotation.kids(new: "n", listed: [kid2, kid1], on: [kid2])), [kid1])
        XCTAssertEqual(RemoteKeyRotation.pruned(listed: [kid2, kid1], kids: ["n", kid2, kid1]), [])
        let many = (0..<12).map { String(format: "%08x", $0) }
        XCTAssertEqual(RemoteKeyRotation.pruned(listed: many, kids: RemoteKeyRotation.kids(new: "n", listed: many, on: [])),
            Array(many.dropFirst(7)))
    }

    func testStatusReadsNoKeyRotatingDueAndFailed() throws {
        XCTAssertEqual(RemoteKeyStatus.read(log: try log(7), book: nil, hosts: ["host-a"], due: false), .noKey)
        XCTAssertEqual(RemoteKeyStatus.read(log: try log(8), book: nil, hosts: ["host-a"], due: false), .on(kid: kid1))
        var book = RemoteKeyBook(genesis: genesis)
        XCTAssertEqual(RemoteKeyStatus.read(log: try log(11), book: book, hosts: ["host-a", "host-b"], due: false),
            .rotating(kid: kid2, hostsOn: 0, hosts: 2))
        let generation = try XCTUnwrap(log(11).host(hostId: "host-a")?.hostTrustGen)
        book.hostOn("host-a", kid: kid2, generation: generation + 1)
        XCTAssertEqual(RemoteKeyStatus.read(log: try log(11), book: book, hosts: ["host-a", "host-b"], due: false),
            .rotating(kid: kid2, hostsOn: 0, hosts: 2), "counted under another trust generation: paired again since")
        book.hostOn("host-a", kid: kid2, generation: generation)
        XCTAssertEqual(RemoteKeyStatus.read(log: try log(11), book: book, hosts: ["host-a", "host-b"], due: false),
            .rotating(kid: kid2, hostsOn: 1, hosts: 2))
        XCTAssertEqual(RemoteKeyStatus.read(log: try log(11), book: book, hosts: ["host-a"], due: false),
            .rotating(kid: kid2, hostsOn: 1, hosts: 1), "a host's claim alone isn't a verified on")
        book.verifiedOn(kid2, listed: [kid2, kid1])
        XCTAssertEqual(RemoteKeyStatus.read(log: try log(11), book: book, hosts: ["host-a"], due: false), .on(kid: kid2))
        XCTAssertEqual(RemoteKeyStatus.read(log: try log(12), book: book, hosts: ["host-a"], due: true), .rotationDue(kid: kid2))
        book.failure = "The Station is unavailable."
        XCTAssertEqual(RemoteKeyStatus.read(log: try log(12), book: book, hosts: ["host-a"], due: true),
            .rotationFailed(kid: kid2, reason: "The Station is unavailable."))
        book.waitingForKeys = true
        XCTAssertEqual(RemoteKeyStatus.read(log: try log(12), book: book, hosts: ["host-a"], due: true),
            .rotationWaitsForKeys(kid: kid2))
        XCTAssertEqual(RemoteKeyStatus.read(log: try log(11), book: book, hosts: ["host-a"], due: false), .on(kid: kid2),
            "only while due")
        XCTAssertEqual(RemoteKeyStatus.rotationWaitsForKeys(kid: kid2).presentation as NSDictionary,
            ["state": "waitingForKeys", "kid": kid2] as NSDictionary)
        XCTAssertEqual(RemoteKeyStatus.rotating(kid: kid2, hostsOn: 0, hosts: 1, unreadable: 37).presentation as NSDictionary,
            ["state": "rotating", "kid": kid2, "hostsOn": 0, "hosts": 1, "rowsLeft": 37])
        XCTAssertEqual(RemoteKeyStatus.rotating(kid: kid2, hostsOn: 1, hosts: 3).presentation as NSDictionary,
            ["state": "rotating", "kid": kid2, "hostsOn": 1, "hosts": 3] as NSDictionary)
        XCTAssertEqual(RemoteKeyStatus.noKey.presentation as NSDictionary, ["state": "none"] as NSDictionary)
        XCTAssertEqual(RemoteKeyStatus.rotationFailed(kid: kid2, reason: "x").presentation as NSDictionary,
            ["state": "failed", "kid": kid2, "reason": "x"] as NSDictionary)
    }

    func testOnlyAShownRecoveryKeyForAnOlderKidIsOutOfDate() {
        XCTAssertFalse(RemoteKeyRotation.recoveryKeyStale(shown: nil, current: kid2), "never shown, so nothing was saved")
        XCTAssertFalse(RemoteKeyRotation.recoveryKeyStale(shown: kid2, current: kid2))
        XCTAssertFalse(RemoteKeyRotation.recoveryKeyStale(shown: kid1, current: nil))
        XCTAssertTrue(RemoteKeyRotation.recoveryKeyStale(shown: kid1, current: kid2), "a rotation, automatic or not")
    }
}
