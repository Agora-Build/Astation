import AtemClient
import CryptoKit
import Foundation
import XCTest
@testable import AstationRemote

/// The Station's host-lock calls in memory, with the core's own check of a stored statement.
final class HostLockMemoryStation: RemoteHostLockStation, @unchecked Sendable {
    var log: MembershipLog
    var locks: [String: RemoteCredentialSigned] = [:]
    var copies: Set<String> = []
    /// Runs before the next store is weighed: another manager's change, or an outage.
    var beforeStore: (() throws -> Void)?
    var readError: Error?
    /// The answers to the next reports; none is a 204.
    var reportErrors: [Error] = []
    private(set) var stores = 0
    private(set) var events: [String] = []
    private(set) var reports: [(host: String, device: String, challenge: String, signature: Data)] = []
    let challenge = RemoteRecoveryKit.base64URL(Data(repeating: 7, count: 32))

    init(log: MembershipLog) { self.log = log }

    func held(_ host: String) -> HostLock? { locks[host].flatMap { try? hostLockParse(statement: $0.statement) } }

    func hostLock(genesis: String, host: String) async throws -> RemoteCredentialSigned? {
        if let readError { throw readError }
        return locks[host]
    }

    func storeHostLock(_ lock: RemoteCredentialSigned, genesis: String, host: String) async throws -> RemoteHostLockStore {
        // Counted once it's stored or refused: tests wait for it, then read the lock.
        defer { stores += 1 }
        if let run = beforeStore { beforeStore = nil; try run() }
        do {
            let checked = try verifyHostLock(log: log, statement: lock.statement, signature: lock.signature,
                heldCounter: held(host)?.counter ?? 0)
            guard checked.hostId == host else { throw RemoteCustodyStationError.refused(400, "invalid_lock") }
            locks[host] = lock
            if !checked.locked { copies.remove(host) }
            events.append("lock \(checked.counter)")
            return .stored(checked.counter)
        } catch AtemError.Credential("counter_refused", _) { return .conflict(locks[host]) }
        catch AtemError.Credential { throw RemoteCustodyStationError.refused(403, "lock_refused") }
    }

    func hostLink(genesis: String, host: String) async throws -> RemoteHostLink {
        RemoteHostLink(copies: copies.contains(host), lock: locks[host])
    }

    func hostUnlocked(genesis: String, host: String, device: String, challenge: String, signature: Data) async throws {
        reports.append((host, device, challenge, signature))
        if !reportErrors.isEmpty { throw reportErrors.removeFirst() }
        events.append("report")
    }

    func challenge(genesis: String, device: String) async throws -> String { challenge }
    func copy(genesis: String, host: String, device: String, challenge: String, signature: Data) async throws -> String? { nil }
    func unlockHints(genesis: String, device: String) async throws -> [String] { [] }
    func taskHints(genesis: String, device: String) async throws -> [String] { [] }
    func messageHints(genesis: String, device: String) async throws -> [String] { [] }
    func keyHints(genesis: String, device: String) async throws -> [String] { [] }

    func note(_ event: String) { events.append(event) }
}

/// The lock statements over the contract's device list: mgr-1 signs, mgr-old is a manager since removed, dev-1 the host.
@MainActor
final class RemoteHostLocksTests: XCTestCase {
    private var log: MembershipLog!
    private var clock: HostClock!
    private var genesis = ""
    private var station: HostLockMemoryStation!
    private var custodian: RemoteCustodian!
    private var saved: Data?
    private var persistError: Error?
    private var time: UInt64 = 1_800_000_050_000
    private var signed: [(request: SignRequest, confirmed: Bool)] = []
    private var sent: [(host: String, lock: RemoteCredentialSigned)] = []
    private var creds: [String: RemoteHostCred] = [:]
    private var unlocking = false
    private var refreshes = 0
    private nonisolated(unsafe) var pauses: [TimeInterval] = []

    override func setUp() async throws {
        (log, genesis, clock) = try CredVectors.list()
        station = HostLockMemoryStation(log: log)
        custodian = try makeCustodian()
    }

    private func makeCustodian() throws -> RemoteCustodian {
        try RemoteCustodian(account: CredVectors.account, genesis: genesis, device: "mgr-1", encKeyID: "enc",
            provider: VectorKeyProvider(device: "mgr-1", auth: CredVectors.managerSecret, enc: CredVectors.managerSecret),
            checkpoint: saved, persist: { [unowned self] in
                if let persistError { throw persistError }
                saved = $0
            }, wall: { [unowned self] in time })
    }

    private func subject() -> RemoteHostLocks {
        RemoteHostLocks(custodian: custodian, environment: .init(log: { [unowned self] in log },
            refreshLog: { [unowned self] in refreshes += 1; return log }, station: station, genesis: genesis, keyID: "mgr-1-key",
            sign: { [unowned self] request, confirmed in
                signed.append((request, confirmed))
                return try CredVectors.sign(request.input)
            }, signReport: { try CredVectors.sign($0) },
            send: { [unowned self] in sent.append(($0, $1)) }, cred: { [unowned self] in creds[$0] },
            unlocking: { [unowned self] _ in unlocking },
            pause: { [unowned self] in pauses.append($0) }))
    }

    private func statement(_ counter: UInt64 = 1, locked: Bool = false, auto: Bool = true, signer: String = "mgr-1",
        host: String = "dev-1") throws -> RemoteCredentialSigned {
        func u64(_ value: UInt64) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
        let bytes = encodeFields(fields: [Data("atem-host-lock-v1".utf8), Data(CredVectors.account.utf8), Data(signer.utf8),
            Data(host.utf8), u64(counter), Data([locked ? 1 : 0]), Data([auto ? 1 : 0]), u64(1_800_000_040_000)])
        let secret = signer == "mgr-old" ? CredVectors.removedManagerSecret : CredVectors.managerSecret
        return RemoteCredentialSigned(statement: bytes, signature: try CredVectors.sign(bytes, secret: secret))
    }

    private func cred(_ state: String = "locked", cause: String = "command", since: UInt64 = 10, lock: UInt64 = 0,
        by: String? = nil) -> RemoteHostCred {
        let by = by.map { #","by":"\#($0)""# } ?? ""
        return RemoteHostCred(message:
            #"{"type":"session","data":{"op":"cred_changed","cred":{"state":"\#(state)","since":\#(since),"cause":"\#(cause)"\#(by),"lock":\#(lock),"defaults":[]}}}"#)!
    }

    private func settle(until done: () -> Bool = { false }) async throws {
        for _ in 0..<20 where !done() { try await Task.sleep(nanoseconds: 5_000_000) }
    }

    private func assertThrows(_ expected: RemoteCustodyStationError, _ work: () async throws -> Void) async {
        do { try await work(); XCTFail("\(expected)") } catch { XCTAssertEqual(error as? RemoteCustodyStationError, expected) }
    }

    // MARK: The contract's vectors

    func testStatementsAreTheContractsByteForByte() async throws {
        let vectors = try CredVectors.json("credentials-host-lock-v1")["statements"] as? [[String: Any]] ?? []
        func bytes(_ name: String) throws -> Data {
            CredVectors.hex(try XCTUnwrap(vectors.first { $0["name"] as? String == name }?["statement"] as? String))
        }
        let locks = subject()
        var asked = 0
        try await locks.lock("dev-1")
        XCTAssertEqual(station.locks["dev-1"]?.statement, try bytes("a_first_lock"))
        time += 1
        try await locks.setAutomatic("dev-1", false) { asked += 1 }
        XCTAssertEqual(station.locks["dev-1"]?.statement, try bytes("the_off_switch"))
        XCTAssertEqual(asked, 0, "turning access off asks nothing")
        time += 1
        try await locks.clear("dev-1", shown: locks.statement("dev-1"))
        XCTAssertEqual(station.locks["dev-1"]?.statement, try bytes("a_clearing_one"))
        time += 1
        try await locks.setAutomatic("dev-1", true) { asked += 1 }
        XCTAssertEqual(station.locks["dev-1"]?.statement, try bytes("automatic_unlock_allowed_again"))
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(signed.map(\.confirmed), [false, false, true, true])
        XCTAssertEqual(signed.map(\.request.purpose), [.hostLockRoutine, .hostLockRoutine, .hostLock, .hostLock])
        XCTAssertEqual(sent.map(\.lock.statement.count), Array(repeating: try bytes("a_first_lock").count, count: 4), "each goes to the host")
        XCTAssertEqual(custodian.lockCounter(host: "dev-1"), 4)
        try await locks.setAutomatic("dev-1", true) { asked += 1 }
        XCTAssertEqual(station.stores, 4, "a switch that is already there signs nothing")
    }

    func testEveryCustodianVectorIsReadOrRefused() async throws {
        let rows = try XCTUnwrap(CredVectors.json("credentials-host-lock-v1")["verify_for_custodian"] as? [[String: Any]])
        for row in rows where row["frozen"] as? Bool == false {
            let name = row["name"] as? String ?? ""
            let seen = try XCTUnwrap(UInt64(row["highest_seen"] as? String ?? ""))
            let expect = try XCTUnwrap(row["expect"] as? [String: Any])
            let lock = RemoteCredentialSigned(statement: CredVectors.hex(row["statement"] as! String),
                signature: CredVectors.hex(row["signature"] as! String))
            saved = nil
            custodian = try makeCustodian()
            try custodian.sawLock(seen, host: "dev-1")
            station.locks = ["dev-1": lock]
            let parsed = try? hostLockParse(statement: lock.statement)
            // Signed by a key the list has, of a device that isn't a current manager: read, and nothing in it is trusted.
            let unchecked = expect["class"] as? String == "signer_not_manager" && ["mgr-old", "viewer-1", "svc-1"].contains(parsed?.signer)
            do {
                let read = try await subject().read("dev-1")
                XCTAssertTrue(expect["accepted"] as? Bool == true || unchecked, name)
                XCTAssertEqual(parsed?.hostId, "dev-1", name)
                XCTAssertEqual(read.current, !unchecked, name)
                XCTAssertEqual(custodian.lockCounter(host: "dev-1"), max(seen, read.counter), name)
            } catch {
                XCTAssertEqual(error as? RemoteCustodyStationError, .invalidResponse, name)
                XCTAssertTrue(expect["accepted"] as? Bool != true || parsed?.hostId != "dev-1", name)
                XCTAssertEqual(custodian.lockCounter(host: "dev-1"), seen, name)
            }
        }
    }

    // MARK: Counters

    func testCountersNeverGoBackAndAreSavedFirst() async throws {
        let locks = subject()
        station.locks["dev-1"] = try statement(5, locked: true)
        try await locks.read("dev-1")
        custodian = try makeCustodian()
        XCTAssertEqual(custodian.lockCounter(host: "dev-1"), 5, "kept with the custodian's saved state")
        try custodian.sawLock(3, host: "dev-1")
        XCTAssertEqual(custodian.lockCounter(host: "dev-1"), 5)

        let again = subject()
        station.locks["dev-1"] = try statement(4)
        await assertThrows(.invalidResponse) { try await again.read("dev-1") }
        station.locks["dev-1"] = nil
        await assertThrows(.invalidResponse) { try await again.read("dev-1") }
        await assertThrows(.invalidResponse) { try await again.lock("dev-1") }
        XCTAssertTrue(signed.isEmpty, "nothing is signed over a statement that went back")
        XCTAssertNil(again.statement("dev-1"))

        station.locks["dev-1"] = try statement(6)
        persistError = CocoaError(.fileWriteOutOfSpace)
        do { try await again.lock("dev-1"); XCTFail("acted on a counter that isn't saved") }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .storageUncertain) }
        XCTAssertTrue(signed.isEmpty)
    }

    func testAnotherHostsStatementIsRefused() async throws {
        station.locks["dev-1"] = try statement(host: "dev-2")
        let locks = subject()
        await assertThrows(.invalidResponse) { try await locks.read("dev-1") }
        XCTAssertEqual(custodian.lockCounter(host: "dev-1"), 0)
        XCTAssertEqual(custodian.lockCounter(host: "dev-2"), 0)
    }

    // MARK: Conflicts

    func testALockIsSignedAgainOverTheStatementAConflictReturns() async throws {
        let locks = subject()
        station.beforeStore = { [self] in station.locks["dev-1"] = try statement(1, auto: false) }
        try await locks.lock("dev-1")
        XCTAssertEqual(station.held("dev-1").map { [$0.locked, $0.auto] }, [true, false], "auto is the other manager's")
        XCTAssertEqual(station.held("dev-1")?.counter, 2)
        XCTAssertEqual(station.stores, 2)

        station.beforeStore = { [self] in
            station.locks["dev-1"] = try statement(3)
            station.beforeStore = { [self] in station.locks["dev-1"] = try statement(4) }
        }
        await assertThrows(.refused(409, "lock_conflict")) { try await locks.lock("dev-1") }
        XCTAssertEqual(station.stores, 4, "once more, no further")
    }

    func testAConfirmedStatementIsSignedAgainOnlyOverTheFlagsShown() async throws {
        let locks = subject()
        station.locks["dev-1"] = try statement(1, auto: false)
        var asked = 0
        station.beforeStore = { [self] in station.locks["dev-1"] = try statement(2, auto: false) }
        try await locks.setAutomatic("dev-1", true) { asked += 1 }
        XCTAssertEqual(asked, 1, "one confirmation covers the same flags")
        XCTAssertEqual(station.held("dev-1").map { [$0.locked, $0.auto] }, [false, true])

        station.locks["dev-1"] = try statement(4, auto: false)
        station.beforeStore = { [self] in station.locks["dev-1"] = try statement(5, locked: true, auto: false) }
        do {
            try await locks.setAutomatic("dev-1", true) { asked += 1 }
            XCTFail("signed over a lock the owner didn't see")
        } catch { XCTAssertEqual(error as? RemoteRecoveryError, .confirmationRequired) }
        XCTAssertEqual(asked, 2)
        XCTAssertEqual(station.held("dev-1")?.counter, 5)

        do { try await locks.setAutomatic("dev-1", true) { throw CancellationError() }; XCTFail("signed without the owner") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(station.held("dev-1")?.counter, 5)
    }

    // MARK: A signer that isn't a manager any more

    func testARemovedManagersStatement() async throws {
        let locks = subject()
        station.locks["dev-1"] = try statement(1, signer: "mgr-old")
        let read = try await locks.read("dev-1")
        XCTAssertFalse(read.current)
        XCTAssertEqual(refreshes, 1, "its signer could have been a manager this list doesn't have yet")
        try await locks.read("dev-1")
        XCTAssertEqual(refreshes, 1, "at most once a minute")

        try await locks.lock("dev-1")
        XCTAssertEqual(station.held("dev-1").map { [$0.locked, $0.auto] }, [true, false], "the only form that asks nothing")
        XCTAssertEqual(signed.map(\.confirmed), [false])

        station.locks["dev-1"] = try statement(3, auto: false, signer: "mgr-old")
        try await locks.clear("dev-1", shown: locks.read("dev-1"))
        XCTAssertEqual(station.held("dev-1").map { [$0.locked, $0.auto] }, [false, false], "an approval signs the same flags again")
        XCTAssertEqual(signed.last?.confirmed, true)

        station.locks["dev-1"] = try statement(5, signer: "mgr-old")
        var asked = 0
        try await locks.setAutomatic("dev-1", false) { asked += 1 }
        XCTAssertEqual(asked, 1, "the core trusts none of its flags")
    }

    // MARK: Locking by itself

    func testASecondCopyIsLockedOnce() async throws {
        let locks = subject()
        station.copies = ["dev-1"]
        await locks.secondCopies(["dev-1"])
        XCTAssertEqual(station.held("dev-1").map { [$0.locked, $0.auto] }, [true, true])
        XCTAssertEqual(signed.map(\.confirmed), [false])
        XCTAssertTrue(locks.isCopied("dev-1"))
        await locks.secondCopies(["dev-1"])
        XCTAssertEqual(station.stores, 1, "not again while it is locked")

        try await locks.clear("dev-1", shown: locks.statement("dev-1"))
        await locks.secondCopies(["dev-1"])
        XCTAssertEqual(station.stores, 2, "presence from before the unlock doesn't lock it again")
        await locks.secondCopies([])
        XCTAssertFalse(locks.isCopied("dev-1"))

        station.copies = ["dev-1"]
        station.beforeStore = { [self] in station.locks["dev-1"] = try statement(3) }
        await locks.secondCopies(["dev-1"])
        XCTAssertEqual(station.held("dev-1")?.counter, 3, "a conflict waits for the next report")
    }

    func testAnAtemCredLockIsKeptOnce() async throws {
        let locks = subject()
        station.locks["dev-1"] = try statement(4)

        // The host hasn't applied the newest statement: it may be the one that unlocks it.
        creds["dev-1"] = cred(lock: 3)
        locks.reported(creds["dev-1"]!, host: "dev-1")
        try await settle()
        XCTAssertEqual(station.stores, 0)

        creds["dev-1"] = cred(lock: 4)
        unlocking = true
        locks.reported(creds["dev-1"]!, host: "dev-1")
        try await settle()
        XCTAssertEqual(station.stores, 0, "not while it is being unlocked here")

        unlocking = false
        locks.review("dev-1")
        try await settle { station.stores == 1 }
        XCTAssertEqual(station.held("dev-1").map { [$0.locked, $0.auto] }, [true, true])
        XCTAssertEqual(signed.map(\.confirmed), [false])

        // Another device clears it to unlock the host: the same command isn't kept twice.
        station.locks["dev-1"] = try statement(6)
        creds["dev-1"] = cred(lock: 6)
        locks.reported(creds["dev-1"]!, host: "dev-1")
        try await settle()
        XCTAssertEqual(station.stores, 1)

        for other in [cred(cause: "start", lock: 6), cred(cause: "manager", lock: 6, by: "mgr-1"), cred("unlocked", cause: "grant", lock: 6, by: "mgr-1")] {
            creds["dev-1"] = other
            locks.reported(other, host: "dev-1")
        }
        try await settle()
        XCTAssertEqual(station.stores, 1, "only a lock by command")

        creds["dev-1"] = cred(since: 11, lock: 6)
        locks.reported(creds["dev-1"]!, host: "dev-1")
        try await settle { station.stores == 2 }
        XCTAssertEqual(station.held("dev-1")?.counter, 7, "the next command is")
    }

    // MARK: Reports

    func testAPairingClearsALockAndIsReportedOnceTheLinkIsUp() async throws {
        let locks = subject()
        station.locks["dev-1"] = try statement(3, locked: true, auto: false)
        station.reportErrors = Array(repeating: RemoteCustodyStationError.refused(409, "host_not_connected"), count: 2)
        await locks.paired("dev-1")
        XCTAssertEqual(station.held("dev-1").map { [$0.locked, $0.auto] }, [false, false])
        XCTAssertEqual(signed.map(\.confirmed), [true], "the pairing's approval")
        XCTAssertEqual(station.events, ["lock 4", "report"])
        XCTAssertEqual(pauses, [2, 4])
        let input = try RemoteCustodyRead.input(label: "astation-host-unlocked-v1", challenge: station.challenge, device: "mgr-1",
            genesis: genesis, host: "dev-1")
        let key = try P256.Signing.PrivateKey(rawRepresentation: CredVectors.managerSecret).publicKey
        XCTAssertTrue(key.isValidSignature(try .init(rawRepresentation: XCTUnwrap(station.reports.last).signature), for: input))

        await locks.paired("dev-1")
        XCTAssertEqual(station.stores, 1, "nothing to clear")
        XCTAssertEqual(station.reports.count, 4)
        station.reportErrors = Array(repeating: RemoteCustodyStationError.refused(409, "host_not_connected"), count: 9)
        await locks.paired("dev-1")
        XCTAssertEqual(station.reports.count, 4 + RemoteHostLocks.pairingReports, "then it gives up")
        station.reportErrors = [RemoteCustodyStationError.unavailable]
        await locks.paired("dev-1")
        XCTAssertEqual(station.reports.count, 5 + RemoteHostLocks.pairingReports, "only a host that isn't connected yet")

        station.locks["dev-1"] = try statement(5, locked: true)
        station.beforeStore = { throw RemoteCustodyStationError.unavailable }
        await locks.paired("dev-1")
        XCTAssertEqual(station.reports.count, 5 + RemoteHostLocks.pairingReports, "a host left locked isn't reported unlocked")
    }

    // MARK: The host's report

    func testReadingAHostsCred() throws {
        func read(_ cred: String) -> RemoteHostCred? {
            RemoteHostCred(message: #"{"type":"session","data":{"v":1,"op":"cred_changed","id":"x","cred":\#(cred)}}"#)
        }
        // The contract's example, in a welcome and on its own.
        let example = #"{"state":"locked","since":1793264007000,"cause":"manager","by":"dev-phone","lock":3,"defaults":[{"service":"Agora","ref":"Agora:Playground","project_id":"3f0c9a52-7d1e-4b8a-9c46-2e5d8f71a0b3"}]}"#
        let locked = try XCTUnwrap(read(example))
        XCTAssertEqual(RemoteHostCred(message: #"{"account_id":"acct-1","cred":\#(example)}"#), locked)
        XCTAssertEqual(locked.state, .locked)
        XCTAssertEqual(locked.since, 1_793_264_007_000)
        XCTAssertEqual(locked.cause, .manager)
        XCTAssertEqual(locked.by, "dev-phone")
        XCTAssertEqual(locked.lock, 3)
        XCTAssertEqual(locked.defaults, [.init(ref: "Agora:Playground", project: "3f0c9a52-7d1e-4b8a-9c46-2e5d8f71a0b3")])
        XCTAssertEqual(read(#"{"state":"locked","since":1,"cause":"start","lock":0,"defaults":[{"service":"Agora","ref":"Agora:Billing","session_id":"ses-1"},{"service":"Agora","ref":"Agora:Astation dev"}]}"#)?.defaults,
            [.init(ref: "Agora:Astation dev", project: nil)], "the host's own; not the one an agent set for its session")
        let session = try XCTUnwrap(read(#"{"state":"session","since":1,"cause":"grant","by":"mgr-1","sessions":["ses-1"],"lock":0,"defaults":[]}"#))
        XCTAssertEqual(session.sessions, ["ses-1"])
        XCTAssertEqual(read(#"{"state":"locked","since":1,"cause":"session_end","lock":0,"defaults":[]}"#)?.cause, .sessionEnd)

        for unreadable in [
            "null", "{}", #""locked""#,
            #"{"state":"open","since":1,"cause":"grant","by":"mgr-1","lock":0}"#,
            #"{"state":"locked","since":1,"cause":"reboot","lock":0}"#,
            #"{"state":"locked","since":1,"cause":"start"}"#,
            #"{"state":"locked","since":-1,"cause":"start","lock":0}"#,
            #"{"state":"locked","since":true,"cause":"start","lock":0}"#,
            #"{"state":"locked","since":1,"cause":"start","lock":4611686018427387905}"#,
            #"{"state":"locked","since":1,"cause":"start","by":"mgr-1","lock":0}"#,
            #"{"state":"locked","since":1,"cause":"manager","lock":1}"#,
            #"{"state":"locked","since":1,"cause":"manager","by":"a b","lock":1}"#,
            #"{"state":"locked","since":1,"cause":"grant","by":"mgr-1","lock":0}"#,
            #"{"state":"unlocked","since":1,"cause":"start","lock":0}"#,
            #"{"state":"unlocked","since":1,"cause":"grant","by":"mgr-1","sessions":["ses-1"],"lock":0}"#,
            #"{"state":"session","since":1,"cause":"grant","by":"mgr-1","lock":0}"#,
            #"{"state":"session","since":1,"cause":"grant","by":"mgr-1","sessions":[],"lock":0}"#
        ] { XCTAssertNil(read(unreadable), unreadable) }
        XCTAssertNil(RemoteHostCred(message: ""))
        XCTAssertNil(RemoteHostCred(message: #"{"type":"session","data":{"op":"welcome"}}"#), "a host that reports none")
    }

    func testTheMessageToTheHost() throws {
        let lock = try statement()
        let message = try RemoteHostLocks.message(id: "3f2a9c4e-8b1d-4e6f-9a7b-2c5d8e1f4a6b", lock: lock)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(message.utf8)) as? NSDictionary)
        XCTAssertEqual(object, ["type": "session", "data": ["v": 1, "op": "host_lock", "id": "3f2a9c4e-8b1d-4e6f-9a7b-2c5d8e1f4a6b",
            "lock": ["statement": lock.statement.base64EncodedString(), "signature": lock.signature.base64EncodedString()]]])
    }
}
