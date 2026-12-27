import AtemClient
import Foundation
import XCTest
@testable import AstationRemote

/// Automatic unlock (credentials.md) over credentials-cred-requests-v1.json's cases, each as an app sees it: the host's
/// `unlock_pending` on a channel, the Station's answers, and mgr-1's keys. And Unlock Host, over the same request.
@MainActor
final class RemoteAutomaticUnlockTests: XCTestCase {
    private var log: MembershipLog!
    private var genesis = ""
    private var auto: [String: Any] = [:]
    private var provider: VectorKeyProvider!
    private var station: HostLockMemoryStation!
    private var custodian: RemoteCustodian!
    private var locks: RemoteHostLocks!
    private var copy: String?
    private var wall: UInt64 = 1_800_000_060_000
    private var prompts: [(prompt: RemoteUnlockCustodian.Prompt, decide: (RemoteUnlockCustodian.Decision) -> Void)] = []
    private var cancelled: [String] = []
    private var sent: [(path: RemoteUnlockCustodian.Path, id: String, body: UnlockAnswerBody)] = []
    private var timers: [(delay: TimeInterval, work: () -> Void)] = []
    private let host = "host-tpm"

    override func setUp() async throws { try prepare() }

    /// A new custodian that holds nothing yet, and its host with no statement.
    private func prepare() throws {
        let vectors = try CredVectors.json("credentials-cred-requests-v1")
        let list = try CredVectors.list()
        (log, genesis) = (list.log, list.genesis)
        let entries = try XCTUnwrap((vectors["inputs"] as? [String: Any])?["entries"] as? [Any]).map {
            String(decoding: try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
        }
        XCTAssertEqual(Int(try log.extend(entries: entries, now: list.now).appended), entries.count)
        auto = try XCTUnwrap(vectors["auto"] as? [String: Any])
        provider = VectorKeyProvider(device: "mgr-1", auth: CredVectors.managerSecret, enc: CredVectors.managerEncryptionSecret)
        custodian = try RemoteCustodian(account: CredVectors.account, genesis: genesis, device: "mgr-1", encKeyID: "enc",
            provider: provider, persist: { _ in }, wall: { [unowned self] in wall })
        station = HostLockMemoryStation(log: log)
        copy = try held("an_hour_old")
        (prompts, cancelled, sent, timers) = ([], [], [], [])
        locks = RemoteHostLocks(custodian: custodian, environment: .init(log: { [unowned self] in log },
            refreshLog: { [unowned self] in log }, station: station, genesis: genesis, keyID: "mgr-1",
            sign: { [unowned self] request, _ in try provider.auth.signature(for: request.input).rawRepresentation },
            signReport: { [unowned self] in try provider.auth.signature(for: $0).rawRepresentation },
            send: { _, _ in }, cred: { _ in nil }, unlocking: { _ in false }))
    }

    private func held(_ name: String?) throws -> String? {
        try name.map { try XCTUnwrap((auto["copies"] as? [String: String])?[$0]) }
    }

    private func cases() throws -> [[String: Any]] { try XCTUnwrap(auto["cases"] as? [[String: Any]]) }

    private func pending(_ name: String = "every_condition_holds") throws -> UnlockPendingInfo {
        try unlockPendingRead(messageJson: XCTUnwrap(cases().first { $0["name"] as? String == name }?["pending"] as? String))
    }

    private func subject() -> RemoteUnlockCustodian {
        RemoteUnlockCustodian(custodian: custodian, environment: .init(log: { [unowned self] in log },
            refreshLog: { [unowned self] in log }, fetchCopy: { [unowned self] _, _ in copy }, keyID: "mgr-1",
            sign: { [unowned self] request, confirmed, log in
                try signUnlockGrant(provider: provider, request: request, confirmed: confirmed, log: log, clock: custodian)
            },
            present: { [unowned self] prompt, decide in
                prompts.append((prompt, decide))
                return { [unowned self] in cancelled.append(prompt.unlockID) }
            },
            send: { [unowned self] path, id, body in sent.append((path, id, body)) }, revoke: { _, _ in }, notify: { _ in },
            after: { [unowned self] delay, work in timers.append((delay, work)) }, locks: locks))
    }

    private func settle(until done: () -> Bool) async throws {
        for _ in 0..<200 where !done() { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(done(), "the flow didn't settle")
    }

    private var isGranted: Bool { sent.contains { if case .grant = $0.body { return true } else { return false } } }

    func testEveryCaseIsReleasedOrAskedAsTheContractSays() async throws {
        var released = 0, asked = 0, refused = 0
        for row in try cases() where row["custodian"] as? String == "mgr-1" {
            let name = try XCTUnwrap(row["name"] as? String)
            try prepare()
            wall = try XCTUnwrap(row["now"] as? UInt64)
            copy = try held(row["held"] as? String)
            let evidence = try XCTUnwrap(row["evidence"] as? [String: Any]), expect = try XCTUnwrap(row["expect"] as? [String: Any])
            if let lock = evidence["lock"] as? [String: String] {
                station.locks[host] = RemoteCredentialSigned(statement: CredVectors.hex(lock["statement"]!), signature: CredVectors.hex(lock["signature"]!))
            }
            try custodian.sawLock(XCTUnwrap(UInt64(evidence["highest_seen"] as? String ?? "")), host: host)
            station.network = evidence["same_network"] as? Bool == true ? .same : .changed
            station.copies = evidence["only_link"] as? Bool == true ? [] : [host]
            let pending = try unlockPendingRead(messageJson: XCTUnwrap(row["pending"] as? String))
            let flow = subject()
            if evidence["own_channel"] as? Bool == true { flow.pending(pending, host: host) } else {
                flow.request(unlockID: pending.unlockId, statement: pending.request, signature: pending.signature, ask: pending.ask,
                    via: .link("link-1"))
            }
            try await settle { prompts.count + sent.count == 1 }
            if expect["released"] as? Bool == true {
                XCTAssertTrue(isGranted && prompts.isEmpty, name)
                XCTAssertEqual(provider.signed.map(\.purpose), [.unlockGrantRoutine], name)
                XCTAssertEqual(provider.signed.map(\.freshConfirmation), [false], name)
                released += 1
            } else if let condition = expect["condition"] as? Int {
                XCTAssertTrue(sent.isEmpty && provider.signed.isEmpty, name)
                let prompt = try XCTUnwrap(prompts.first?.prompt, name)
                if pending.ask.by == .auto {
                    let change = try XCTUnwrap(prompt.change, name)
                    switch condition {
                    case 3: XCTAssertEqual(change, station.copies.isEmpty ? .network : .copy, name)
                    case 4: XCTAssertEqual(change, .machine, name)
                    case 5: XCTAssertEqual(change, .oldKey, name)
                    default: XCTAssertEqual(change, .unchecked, name)
                    }
                } else { XCTAssertNil(prompt.change, name) }
                asked += 1
            } else {
                guard case .denied(let denied)? = sent.first?.body else { XCTFail(name); continue }
                XCTAssertEqual(RemoteCustodyLink.code(denied.code), expect["refused"] as? String, name)
                refused += 1
            }
        }
        XCTAssertEqual([released, asked, refused], [4, 26, 4])
    }

    func testAnAutomaticUnlockTellsTheStationOnceTheHostTookIt() async throws {
        let flow = subject(), pending = try pending()
        flow.pending(pending, host: host)
        try await settle { isGranted }
        XCTAssertEqual(station.linkReads, 1, "the statement and the network, read for this request")
        XCTAssertTrue(station.reports.isEmpty)
        flow.result(unlockID: pending.unlockId, outcome: .accepted, host: host)
        try await settle { station.reports.count == 1 }
        XCTAssertEqual(station.reports.map(\.host), [host])
        let wire = try XCTUnwrap(sent.first.flatMap { sent -> UnlockGrantWire? in if case .grant(let wire) = sent.body { return wire } else { return nil } })
        XCTAssertNoThrow(try unlockCheckGrant(log: log, grant: wire, request: pending.request, accountId: CredVectors.account, deviceId: host))
    }

    func testAStationThatCantBeReadAsksAPerson() async throws {
        station.readError = RemoteCustodyStationError.unavailable
        let flow = subject()
        flow.pending(try pending(), host: host)
        try await settle { prompts.count == 1 }
        XCTAssertEqual(prompts[0].prompt.change, .unchecked, "never taken for a host with no statement")
        XCTAssertTrue(sent.isEmpty)
        XCTAssertTrue(prompts[0].prompt.ask.by == .auto)
    }

    /// The same request on the Astation link first: its prompt closes once the app's own channel carries it too.
    func testARequestOverTheLinkIsGrantedByItselfOnceItComesOnTheOwnChannel() async throws {
        let flow = subject(), pending = try pending()
        flow.request(unlockID: pending.unlockId, statement: pending.request, signature: pending.signature, ask: pending.ask, via: .link("link-1"))
        try await settle { prompts.count == 1 }
        XCTAssertEqual(station.linkReads, 0)
        flow.pending(pending, host: host)
        try await settle { isGranted }
        XCTAssertEqual(cancelled, [pending.unlockId])
        XCTAssertEqual(Set(sent.map(\.path)), [.link("link-1"), .channel(host)])
    }

    // MARK: Unlock Host

    private func whole(re: String) throws -> UnlockPendingInfo {
        var pending = try pending("asked_by_a_person")
        pending.re = re
        return pending
    }

    func testUnlockHostAsksTheHostAndApprovesItsAnswerWithOneConfirmation() async throws {
        let flow = subject()
        var confirmed: [UnlockAskedBy] = []
        async let done: Void = flow.unlock(host, begin: { "begin-1" }) { prompt in confirmed.append(prompt.ask.by); return prompt.confirmations }
        try await settle { flow.isBeginning("begin-1") }
        flow.pending(try whole(re: "begin-1"), host: host)
        try await done
        XCTAssertEqual(confirmed, [.person])
        XCTAssertTrue(isGranted && prompts.isEmpty, "the owner opened it here: nothing asks them to review it")
        XCTAssertEqual(provider.signed.map(\.purpose), [.unlockGrant])
        XCTAssertFalse(flow.isBeginning("begin-1"))
    }

    func testAnUnlockHostTheOwnerDoesntConfirmCanBeAskedAgain() async throws {
        let flow = subject()
        for (id, isConfirmed) in [("begin-1", false), ("begin-2", true)] {
            async let done: Void = flow.unlock(host, begin: { id }) { prompt in
                guard isConfirmed else { throw CancellationError() }
                return prompt.confirmations
            }
            try await settle { flow.isBeginning(id) }
            // The host answers with the unlock that is open.
            flow.pending(try whole(re: id), host: host)
            do { try await done; XCTAssertTrue(isConfirmed) } catch { XCTAssertTrue(error is CancellationError && !isConfirmed) }
            XCTAssertEqual(isGranted, isConfirmed)
        }
        XCTAssertTrue(prompts.isEmpty)
    }

    func testWhatTheHostAnswersToUnlockHost() async throws {
        let flow = subject()
        func begin(_ id: String, _ answer: () -> Void) async throws {
            async let done: Void = flow.unlock(host, begin: { id }) { $0.confirmations }
            try await settle { flow.isBeginning(id) }
            answer()
            try await done
        }
        XCTAssertFalse(flow.refused("begin-0", code: "busy"), "not one of this app's")
        try await begin("begin-1") { XCTAssertTrue(flow.refused("begin-1", code: "stale_target")) }
        XCTAssertTrue(sent.isEmpty, "it is unlocked already")
        do { try await begin("begin-2") { XCTAssertTrue(flow.refused("begin-2", code: "busy")) }; XCTFail("refused") }
        catch { XCTAssertEqual(error as? RemoteUnlockCustodian.Failure, .refused("busy")) }
        do { try await begin("begin-3") { timers.last?.work() }; XCTFail("no answer") }
        catch { XCTAssertEqual(error as? RemoteChannelError, .deadlineExceeded) }
        copy = nil
        do { try await begin("begin-4") { flow.pending(try! whole(re: "begin-4"), host: host) }; XCTFail("no copy of its key") }
        catch { guard case .denied? = error as? RemoteUnlockCustodian.Failure else { return XCTFail("\(error)") } }
    }

    /// The owner picked Until locked on a session's request: the whole host's unlock is answered, and the session's own
    /// stays open for the host to end.
    func testUntilLockedLeavesTheSessionsRequestToTheHost() async throws {
        let flow = subject()
        var session = try pending("asked_by_a_session")
        session.unlockId = "0b6d1c2e-4f5a-4b7c-8d9e-1a2b3c4d5e6f"
        flow.pending(session, host: host)
        try await settle { prompts.count == 1 }
        XCTAssertNil(prompts[0].prompt.change)
        guard case .session = prompts[0].prompt.ask.by else { return XCTFail("who asks") }
        async let done: Void = flow.unlock(host, begin: { "begin-1" }) { $0.confirmations }
        try await settle { flow.isBeginning("begin-1") }
        flow.pending(try whole(re: "begin-1"), host: host)
        try await done
        XCTAssertEqual(sent.map(\.id), [try whole(re: "").unlockId])
        XCTAssertTrue(flow.isPrompting(session.unlockId))
        flow.result(unlockID: session.unlockId, outcome: .ended, host: host)
        XCTAssertEqual(cancelled, [session.unlockId])
    }
}
