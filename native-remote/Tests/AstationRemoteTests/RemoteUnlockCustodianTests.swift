import AtemClient
import CryptoKit
import Foundation
import XCTest
@testable import AstationRemote

/// A person's, over any path, where the test isn't about who asks.
extension RemoteUnlockCustodian {
    func request(unlockID: String, statement: Data, signature: Data, via path: Path) {
        request(unlockID: unlockID, statement: statement, signature: signature, ask: UnlockAsk(by: .person, machine: nil), via: path)
    }
}

/// The unlock flow: one prompt per `unlock_id`, several at once, answered on every path it arrived on.
@MainActor
final class RemoteUnlockCustodianTests: XCTestCase {
    private var vectors: CustodyVectors!
    private var provider: VectorKeyProvider!
    private var custodian: RemoteCustodian!
    private var log: MembershipLog!
    private var prompts: [(prompt: RemoteUnlockCustodian.Prompt, decide: (RemoteUnlockCustodian.Decision) -> Void)] = []
    private var cancelled: [String] = []
    private var sent: [(path: RemoteUnlockCustodian.Path, id: String, body: UnlockAnswerBody)] = []
    private var revoked: [(String, UInt64)] = []
    private var notices: [RemoteUnlockCustodian.Notice] = []
    private var timers: [(TimeInterval, () -> Void)] = []
    private var fetches = 0
    private var copy: String?
    private var signError: Error?
    private var refreshes = 0
    private var refreshError: Error?
    private var refreshed: MembershipLog?
    private var station: HostLockMemoryStation?
    private var locks: RemoteHostLocks?

    private let first = "3f2a9c4e-8b1d-4e6f-9a7b-2c5d8e1f4a6b"
    private let second = "0b6d1c2e-4f5a-4b7c-8d9e-1a2b3c4d5e6f"
    private let third = "7c8d9e0f-1a2b-4c3d-9e4f-5a6b7c8d9e0f"

    override func setUp() async throws {
        vectors = try CustodyVectors()
        provider = try vectors.provider("dev-mac")
        custodian = try RemoteCustodian(account: vectors.account, genesis: vectors.genesis, device: "dev-mac",
            encKeyID: "enc", provider: provider, persist: { _ in }, wall: { 1_793_264_160_000 })
        log = try vectors.log(head: 7, now: 1_793_264_160_000)
        copy = try vectors.object("e2-dev-mac")
    }

    private func subject() -> RemoteUnlockCustodian {
        RemoteUnlockCustodian(custodian: custodian, environment: .init(
            log: { [unowned self] in log },
            refreshLog: { [unowned self] in
                refreshes += 1
                if let error = refreshError { refreshError = nil; throw error }
                if let refreshed { log = refreshed }
                return log
            },
            fetchCopy: { [unowned self] host, _ in fetches += 1; return host == "host-a" ? copy : nil },
            keyID: "dev-mac",
            sign: { [unowned self] request, confirmed, log in
                if let signError { throw signError }
                return try signUnlockGrant(provider: provider, request: request, confirmed: confirmed, log: log, clock: custodian)
            },
            present: { [unowned self] prompt, decide in
                prompts.append((prompt, decide))
                return { [unowned self] in cancelled.append(prompt.unlockID) }
            },
            send: { [unowned self] path, id, body in sent.append((path, id, body)) },
            revoke: { [unowned self] host, generation in revoked.append((host, generation)) },
            notify: { [unowned self] in notices.append($0) },
            after: { [unowned self] delay, work in timers.append((delay, work)) }, locks: locks))
    }

    /// The flow with host-a's lock statements at a Station, dev-mac's to sign.
    private func lockingSubject(_ lock: (locked: Bool, auto: Bool)? = nil) throws -> (RemoteUnlockCustodian, HostLockMemoryStation) {
        let station = HostLockMemoryStation(log: log)
        locks = RemoteHostLocks(custodian: custodian, environment: .init(log: { [unowned self] in log },
            refreshLog: { [unowned self] in log }, station: station, genesis: vectors.genesis, keyID: "dev-mac",
            sign: { [unowned self] request, _ in try provider.auth.signature(for: request.input).rawRepresentation },
            signReport: { [unowned self] in try provider.auth.signature(for: $0).rawRepresentation },
            send: { host, _ in station.note("host_lock \(host)") }, cred: { _ in nil }, unlocking: { _ in false }))
        if let lock { station.locks["host-a"] = try statement(1, locked: lock.locked, auto: lock.auto) }
        self.station = station
        return (subject(), station)
    }

    private func statement(_ counter: UInt64, locked: Bool, auto: Bool) throws -> RemoteCredentialSigned {
        func u64(_ value: UInt64) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
        let bytes = encodeFields(fields: [Data("atem-host-lock-v1".utf8), Data(vectors.account.utf8), Data("dev-mac".utf8), Data("host-a".utf8),
            u64(counter), Data([locked ? 1 : 0]), Data([auto ? 1 : 0]), u64(1_793_264_100_000)])
        return RemoteCredentialSigned(statement: bytes,
            signature: try RemoteP256Signature.normalize(provider.auth.signature(for: bytes).rawRepresentation))
    }

    private func settle(until done: () -> Bool) async throws {
        for _ in 0..<200 where !done() { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(done(), "the flow didn't settle")
    }

    private func request(_ name: String) throws -> (Data, Data) {
        let row = try vectors.request(name)
        return (row.statement, row.signature)
    }

    private var retries: [(TimeInterval, () -> Void)] { timers.filter { $0.0 < 60 } }

    private static func id(_ index: Int) -> String { "00000000-0000-4000-8000-" + String(format: "%012x", index) }

    private func denial(_ body: UnlockAnswerBody?) -> UnlockDenied? {
        if case .denied(let denied)? = body { return denied }
        return nil
    }

    func testSeveralUnlocksPromptAtOnceAndAnAutomaticRefusalDoesntWaitForThem() async throws {
        let flow = subject()
        let (statement, signature) = try request("for-epoch-2")
        let (other, otherSignature) = try request("other-host")
        flow.request(unlockID: first, statement: statement, signature: signature, via: .link("conn-1"))
        flow.request(unlockID: second, statement: statement, signature: signature, via: .channel("ch-2"))
        flow.request(unlockID: third, statement: other, signature: otherSignature, via: .link("conn-3"))
        try await settle { prompts.count == 2 && sent.count == 1 }
        XCTAssertEqual(Set(prompts.map(\.prompt.unlockID)), [first, second])
        XCTAssertEqual(prompts[0].prompt.hostID, "host-a")
        XCTAssertEqual(prompts[0].prompt.confirmations, [.fresh])
        XCTAssertNil(prompts[0].prompt.staleKey)
        XCTAssertEqual(sent[0].id, third)
        XCTAssertEqual(denial(sent[0].body)?.code, .noCustody)
        XCTAssertTrue(flow.isPrompting(first) && flow.isPrompting(second))

        let byID = Dictionary(uniqueKeysWithValues: prompts.map { ($0.prompt.unlockID, $0.decide) })
        byID[second]!(.deny)
        byID[first]!(.approve([.fresh]))
        XCTAssertEqual(sent.count, 3)
        XCTAssertEqual(sent[1].id, second)
        XCTAssertEqual(sent[1].path, .channel("ch-2"))
        XCTAssertEqual(denial(sent[1].body)?.code, .ownerDenied)
        XCTAssertNil(denial(sent[1].body)?.revoked)
        XCTAssertEqual(sent[2].id, first)
        XCTAssertEqual(sent[2].path, .link("conn-1"))
        guard case .grant(let wire) = sent[2].body else { return XCTFail("a grant") }
        let checked = try unlockCheckGrant(log: log, grant: wire, request: statement, accountId: vectors.account, deviceId: "host-a")
        XCTAssertEqual(checked.storageKid(), "5c6d7e8f")
        XCTAssertEqual(custodian.lastRelease(host: "host-a"), 1_793_264_160_000, "the release is logged")
        XCTAssertEqual(provider.signed.count, 1)
        XCTAssertTrue(revoked.isEmpty)
        XCTAssertTrue(cancelled.isEmpty, "a decided prompt closes itself")
    }

    func testDenyAndRevokeAnswersRevokedAndRemovesTheHost() async throws {
        let flow = subject()
        let (statement, signature) = try request("for-epoch-2")
        flow.request(unlockID: first, statement: statement, signature: signature, via: .link("conn-1"))
        try await settle { prompts.count == 1 }
        prompts[0].decide(.denyAndRevoke)
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(denial(sent[0].body)?.code, .ownerDenied)
        XCTAssertEqual(denial(sent[0].body)?.revoked, true)
        XCTAssertEqual(revoked.map(\.0), ["host-a"])
        XCTAssertEqual(revoked.map(\.1), [1])
        XCTAssertTrue(provider.signed.isEmpty)
        prompts[0].decide(.approve([.fresh]))
        XCTAssertEqual(sent.count, 1, "one decision resolves the prompt")
    }

    func testASecondPathJoinsThePromptAndAResendGetsTheSameAnswer() async throws {
        let flow = subject()
        let (statement, signature) = try request("for-epoch-2")
        flow.request(unlockID: first, statement: statement, signature: signature, via: .link("conn-1"))
        try await settle { prompts.count == 1 }
        flow.request(unlockID: first, statement: statement, signature: signature, via: .channel("ch-1"))
        let (other, otherSignature) = try request("for-epoch-1")
        flow.request(unlockID: first, statement: other, signature: otherSignature, via: .channel("ch-9"))
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(prompts.count, 1)
        XCTAssertEqual(fetches, 1)
        prompts[0].decide(.deny)
        XCTAssertEqual(Set(sent.map(\.path)), [.link("conn-1"), .channel("ch-1")])
        flow.request(unlockID: first, statement: statement, signature: signature, via: .link("conn-2"))
        XCTAssertEqual(sent.count, 3)
        XCTAssertEqual(sent[2].path, .link("conn-2"))
        XCTAssertEqual(sent[2].body, sent[0].body)
        XCTAssertEqual(prompts.count, 1)
    }

    func testTheOwnerCancellingAnswersNothing() async throws {
        let flow = subject()
        signError = AtemError.Custody(code: "cancelled", detail: "Touch ID was cancelled", denied: nil)
        let (statement, signature) = try request("for-epoch-2")
        flow.request(unlockID: first, statement: statement, signature: signature, via: .link("conn-1"))
        try await settle { prompts.count == 1 }
        prompts[0].decide(.approve([.fresh]))
        XCTAssertTrue(sent.isEmpty)
        XCTAssertTrue(notices.isEmpty)
        XCTAssertNil(custodian.lastRelease(host: "host-a"))
        XCTAssertFalse(flow.isPrompting(first))
    }

    func testAResolvedHintAnEndedResultALostPathOrTheWindowClosesThePrompt() async throws {
        let flow = subject()
        let (statement, signature) = try request("for-epoch-2")
        let ids = [first, second, third, "9a8b7c6d-5e4f-4a3b-8c2d-1e0f9a8b7c6d"]
        for (index, id) in ids.enumerated() {
            flow.request(unlockID: id, statement: statement, signature: signature, via: .link("conn-\(index)"))
        }
        try await settle { prompts.count == 4 }
        flow.resolved(unlockID: first)
        flow.result(unlockID: second, outcome: .ended, host: "host-b")
        XCTAssertEqual(cancelled, [first], "another host's channel can't end it")
        flow.result(unlockID: second, outcome: .ended, host: "host-a")
        flow.pathLost(.link("conn-2"))
        timers.filter { $0.0 == RemoteUnlockCustodian.window }[3].1()
        XCTAssertEqual(cancelled.sorted(), ids.sorted())
        XCTAssertTrue(flow.openUnlocks.isEmpty)
        for prompt in prompts { prompt.decide(.approve([.fresh])) }
        XCTAssertTrue(sent.isEmpty)
        XCTAssertTrue(provider.signed.isEmpty)
    }

    func testARefusedGrantIsReportedAndBadIDsAreIgnored() async throws {
        let flow = subject()
        let (statement, signature) = try request("for-epoch-2")
        flow.request(unlockID: "not-a-uuid", statement: statement, signature: signature, via: .link("conn-1"))
        flow.request(unlockID: first.uppercased(), statement: statement, signature: signature, via: .link("conn-1"))
        flow.request(unlockID: first, statement: statement, signature: signature, via: .link("conn-1"))
        try await settle { prompts.count == 1 }
        prompts[0].decide(.approve([.fresh]))
        flow.result(unlockID: first, outcome: .refused, host: "host-b")
        XCTAssertTrue(notices.isEmpty, "only the unlock's own host reports it")
        flow.result(unlockID: first, outcome: .refused, host: "host-a")
        XCTAssertEqual(notices, [.grantRefused(host: "host-a")])
    }

    func testAStaleCopyPromptsTwiceAndAMissingCopyRefuses() async throws {
        custodian = try RemoteCustodian(account: vectors.account, genesis: vectors.genesis, device: "dev-mac",
            encKeyID: "enc", provider: provider, persist: { _ in }, wall: { 1_794_128_100_000 })
        log = try vectors.log(head: 7, now: 1_794_128_100_000)
        let flow = subject()
        let (statement, signature) = try request("ten-days")
        flow.request(unlockID: first, statement: statement, signature: signature, via: .link("conn-1"))
        try await settle { prompts.count == 1 }
        XCTAssertEqual(prompts[0].prompt.confirmations, [.fresh, .staleKey])
        XCTAssertEqual(prompts[0].prompt.staleKey?.days, 10)
        prompts[0].decide(.approve([.fresh, .staleKey]))
        guard case .grant = sent.first?.body else { return XCTFail("the grant after both confirmations") }
        XCTAssertTrue(try XCTUnwrap(provider.signed.first?.bodyJson).contains(#""stale_key":{"#))

        copy = nil
        flow.request(unlockID: second, statement: statement, signature: signature, via: .link("conn-1"))
        try await settle { sent.count == 2 }
        XCTAssertEqual(denial(sent[1].body)?.code, .noCustody)
    }

    func testAFailedCheckRunsAgainAndALastingFailureIsShownOnce() async throws {
        provider.openFails = true
        let flow = subject()
        let (statement, signature) = try request("for-epoch-2")
        flow.request(unlockID: first, statement: statement, signature: signature, via: .channel("host-a"))
        try await settle { retries.count == 1 }
        XCTAssertTrue(sent.isEmpty && prompts.isEmpty && notices.isEmpty, "a locked key store decides nothing")
        flow.request(unlockID: first, statement: statement, signature: signature, via: .channel("host-a"))
        try await settle { retries.count == 2 }
        XCTAssertEqual(fetches, 2, "the host's next request checks again at once")
        retries[0].1()
        try await settle { retries.count == 3 }
        retries[1].1()
        try await settle { retries.count == 4 }
        XCTAssertEqual(retries.map(\.0), [2, 4, 8, 16])
        guard notices.count == 1, case .checkFailing(let host, _) = notices[0] else { return XCTFail("\(notices)") }
        XCTAssertEqual(host, "host-a")
        XCTAssertTrue(sent.isEmpty)
        provider.openFails = false
        retries[2].1()
        try await settle { prompts.count == 1 }
        prompts[0].decide(.approve([.fresh]))
        guard case .grant = sent.first?.body else { return XCTFail("the grant once the key store reads") }
        XCTAssertEqual(notices.count, 1)
        retries[3].1()
        XCTAssertEqual(fetches, 5, "an answered unlock isn't checked again")
    }

    func testABusyListRefreshIsTriedAgain() async throws {
        log = try vectors.log(head: 6, now: 1_793_264_160_000)
        refreshed = try vectors.log(head: 7, now: 1_793_264_160_000)
        refreshError = RemoteRecoveryError.busy
        let flow = subject()
        let (statement, signature) = try request("for-epoch-2")
        flow.request(unlockID: first, statement: statement, signature: signature, via: .link("conn-1"))
        try await settle { retries.count == 1 }
        XCTAssertTrue(sent.isEmpty, "a busy refresh doesn't answer no_custody")
        retries[0].1()
        try await settle { prompts.count == 1 }
        XCTAssertEqual(refreshes, 2)
        XCTAssertTrue(notices.isEmpty)
    }

    func testAResendOnANewPathAfterTheOldOneClosedPromptsAgain() async throws {
        let flow = subject()
        let (statement, signature) = try request("for-epoch-2")
        flow.request(unlockID: first, statement: statement, signature: signature, via: .link("conn-1"))
        try await settle { prompts.count == 1 }
        flow.pathLost(.link("conn-1"))
        XCTAssertEqual(cancelled, [first])
        XCTAssertFalse(flow.knows(first))
        flow.request(unlockID: first, statement: statement, signature: signature, via: .link("conn-2"))
        try await settle { prompts.count == 2 }
        prompts[0].decide(.approve([.fresh]))
        XCTAssertTrue(sent.isEmpty, "the closed prompt decides nothing")
        prompts[1].decide(.deny)
        XCTAssertEqual(sent.map(\.path), [.link("conn-2")])
        timers.filter { $0.0 == RemoteUnlockCustodian.window }[0].1()
        XCTAssertTrue(flow.knows(first), "the first request's window doesn't end the second")
    }

    func testALockByHandIsClearedUnderTheSameConfirmationBeforeTheGrant() async throws {
        let (flow, station) = try lockingSubject((locked: true, auto: false))
        let (statement, signature) = try request("for-epoch-2")
        flow.request(unlockID: first, statement: statement, signature: signature, via: .channel("host-a"))
        try await settle { prompts.count == 1 }
        XCTAssertTrue(station.events.isEmpty, "nothing is cleared before the owner approves")
        var asked = 0
        try await flow.approve(first) { asked += 1; return [.fresh] }
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(station.events, ["lock 2", "host_lock host-a"])
        XCTAssertEqual(station.held("host-a").map { [$0.locked, $0.auto] }, [false, false])
        guard sent.count == 1, case .grant = sent[0].body else { return XCTFail("the grant after the clearing statement") }
        XCTAssertTrue(station.reports.isEmpty, "the host hasn't taken it yet")
        flow.result(unlockID: first, outcome: .accepted, host: "host-a")
        flow.result(unlockID: first, outcome: .accepted, host: "host-a")
        try await settle { station.reports.count == 1 }
        XCTAssertEqual(station.reports[0].device, "dev-mac")
        XCTAssertTrue(notices.isEmpty)
    }

    func testAClearingStatementThatDoesntGoStopsTheGrant() async throws {
        let (flow, station) = try lockingSubject((locked: true, auto: true))
        let (statement, signature) = try request("for-epoch-2")
        flow.request(unlockID: first, statement: statement, signature: signature, via: .channel("host-a"))
        try await settle { prompts.count == 1 }
        station.beforeStore = { throw RemoteCustodyStationError.unavailable }
        do { try await flow.approve(first) { [.fresh] }; XCTFail("a grant with the lock still stored") }
        catch { XCTAssertEqual(error as? RemoteCustodyStationError, .unavailable) }
        XCTAssertTrue(sent.isEmpty && provider.signed.isEmpty)
        XCTAssertTrue(flow.isPrompting(first), "the owner can approve it again")
        XCTAssertTrue(cancelled.isEmpty)

        // Another manager turns the switch off while the clearing statement is on its way: it isn't signed again over that.
        let changed = try self.statement(2, locked: true, auto: false)
        station.beforeStore = { station.locks["host-a"] = changed }
        do { try await flow.approve(first) { [.fresh] }; XCTFail("signed over other flags") }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .confirmationRequired) }
        do { try await flow.approve(first) { throw CancellationError() }; XCTFail("a grant without the owner") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(station.held("host-a")?.counter, 2)
        XCTAssertTrue(sent.isEmpty && provider.signed.isEmpty)

        try await flow.approve(first) { [.fresh] }
        XCTAssertEqual(station.held("host-a").map { [$0.locked, $0.auto] }, [false, false])
        guard sent.count == 1, case .grant = sent[0].body else { return XCTFail("the grant") }
        do { try await flow.approve(first) { [.fresh] }; XCTFail("answered already") }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .confirmationRequired) }
    }

    func testAnApprovalWaitsForTheLockThisAppIsSetting() async throws {
        let (flow, station) = try lockingSubject((locked: false, auto: true))
        let (statement, signature) = try request("for-epoch-2")
        flow.request(unlockID: first, statement: statement, signature: signature, via: .channel("host-a"))
        try await settle { prompts.count == 1 }
        station.copies = ["host-a"]
        station.storing = 0.15
        let locking = Task { await self.locks!.secondCopies(["host-a"]) }
        try await settle { station.linkReads == 1 }
        try await flow.approve(first) { [.fresh] }
        let locked = await locking.value
        XCTAssertEqual(locked, ["host-a"])
        XCTAssertEqual(station.held("host-a").map { [$0.locked, $0.auto] }, [false, true], "the lock came first, and is cleared")
        guard sent.count == 1, case .grant = sent[0].body else { return XCTFail("the grant") }
    }

    func testALockSetWhileTheOwnerConfirmsIsClearedToo() async throws {
        let (flow, station) = try lockingSubject()
        let (statement, signature) = try request("for-epoch-2")
        flow.request(unlockID: first, statement: statement, signature: signature, via: .link("conn-1"))
        try await settle { prompts.count == 1 }
        let lock = try self.statement(1, locked: true, auto: false)
        var asked = 0
        try await flow.approve(first) { asked += 1; station.locks["host-a"] = lock; return [.fresh] }
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(station.events, ["lock 2", "host_lock host-a"])
        XCTAssertEqual(station.held("host-a").map { [$0.locked, $0.auto] }, [false, false])
        guard sent.count == 1, case .grant = sent[0].body else { return XCTFail("the grant") }
    }

    func testAnUnlockThatEndsWhileTheOwnerConfirmsIsntGranted() async throws {
        let (flow, station) = try lockingSubject((locked: true, auto: true))
        let (statement, signature) = try request("for-epoch-2")
        flow.request(unlockID: first, statement: statement, signature: signature, via: .channel("host-a"))
        try await settle { prompts.count == 1 }
        do { try await flow.approve(first) { flow.resolved(unlockID: self.first); return [.fresh] }; XCTFail("granted a closed unlock") }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .confirmationRequired) }
        XCTAssertEqual(cancelled, [first])
        XCTAssertTrue(sent.isEmpty && station.events.isEmpty)
    }

    func testAGrantOverTheStationLinkIsReportedOnceTheHostSaysItIsOpen() async throws {
        let (flow, station) = try lockingSubject()
        let (statement, signature) = try request("for-epoch-2")
        flow.request(unlockID: first, statement: statement, signature: signature, via: .link("conn-1"))
        try await settle { prompts.count == 1 }
        func cred(_ by: String) -> CredState {
            CredState(state: .unlocked, since: 1, cause: .grant, by: by, lock: 0, defaults: [], tools: nil)
        }
        locks?.reported(cred("dev-mac"), host: "host-a")
        // An app that confirms in its own prompt decides as before, and the lock is still looked at.
        prompts[0].decide(.approve([.fresh]))
        try await settle { sent.count == 1 }
        XCTAssertTrue(station.events.isEmpty, "no lock to clear")
        locks?.reported(cred("dev-phone"), host: "host-a")
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertTrue(station.reports.isEmpty, "another manager's grant isn't this one's to report")
        locks?.reported(cred("dev-mac"), host: "host-a")
        try await settle { station.reports.count == 1 }
        locks?.reported(cred("dev-mac"), host: "host-a")
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(station.reports.count, 1)
    }

    func testARefusedGrantIsntReported() async throws {
        let (flow, station) = try lockingSubject()
        let (statement, signature) = try request("for-epoch-2")
        flow.request(unlockID: first, statement: statement, signature: signature, via: .channel("host-a"))
        try await settle { prompts.count == 1 }
        try await flow.approve(first) { [.fresh] }
        flow.result(unlockID: first, outcome: .refused, host: "host-a")
        flow.result(unlockID: first, outcome: .accepted, host: "host-a")
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertTrue(station.reports.isEmpty)
        XCTAssertEqual(notices, [.grantRefused(host: "host-a")])
    }

    func testOnePathCantCrowdOutTheOthersAndJunkIsntKept() async throws {
        let flow = subject()
        let (statement, signature) = try request("for-epoch-2")
        let limit = RemoteUnlockCustodian.maximumOpenPerPath
        for index in 0...limit {
            flow.request(unlockID: Self.id(index), statement: statement, signature: signature, via: .link("conn-1"))
        }
        try await settle { prompts.count == limit }
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(prompts.count, limit)
        XCTAssertFalse(flow.knows(Self.id(limit)))
        flow.request(unlockID: first, statement: statement, signature: signature, via: .link("conn-2"))
        try await settle { prompts.count == limit + 1 }
        prompts[0].decide(.deny)
        flow.request(unlockID: Self.id(limit), statement: statement, signature: signature, via: .link("conn-1"))
        try await settle { prompts.count == limit + 2 }

        flow.request(unlockID: second, statement: Data("junk".utf8), signature: Data(repeating: 1, count: 64), via: .link("conn-3"))
        try await settle { sent.contains { $0.id == second } }
        XCTAssertEqual(denial(sent.last?.body)?.code, .badRequest)
        XCTAssertFalse(flow.knows(second), "a request that doesn't parse isn't kept")
        XCTAssertTrue(notices.isEmpty)
    }
}

final class RemoteCustodyHTTPTests: XCTestCase {
    private let host = "custody.station.invalid"

    private func transport(_ handler: @escaping RecoveryHTTPStub.Handler) throws -> RemoteCustodyHTTP {
        RecoveryHTTPStub.install(host: host, handler: handler)
        addTeardownBlock { [host] in RecoveryHTTPStub.remove(host: host) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecoveryHTTPStub.self]
        return try RemoteCustodyHTTP(relayURL: "wss://\(host)/ws", configuration: config, accessToken: { "synthetic-test-token" })
    }

    private static func body(_ request: URLRequest) throws -> Data {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 1024)
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                data.append(contentsOf: buffer.prefix(count))
            }
        }
        return data
    }

    private static func error(_ code: String) -> Data { Data(#"{"error":{"code":"\#(code)"}}"#.utf8) }

    func testASignedReadAgainstTheContract() async throws {
        let vectors = try CustodyVectors()
        let provider = try vectors.provider("dev-mac")
        let challenge = RemoteRecoveryKit.base64URL(Data(repeating: 7, count: 32))
        let copy = try vectors.object("e2-dev-mac")
        let genesis = vectors.genesis
        let station = try transport { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-test-token")
            switch (request.httpMethod, request.url!.path) {
            case ("POST", "/api/remote/v1/logs/\(genesis)/custody/challenges"):
                XCTAssertEqual(try JSONSerialization.jsonObject(with: Self.body(request)) as? [String: String], ["device_id": "dev-mac"])
                return (200, Data(#"{"challenge":"\#(challenge)","expires_at":1793264220000}"#.utf8))
            case ("GET", "/api/remote/v1/logs/\(genesis)/hosts/host-a/custody/dev-mac"):
                XCTAssertEqual(request.value(forHTTPHeaderField: "Astation-Custody-Challenge"), challenge)
                let signature = try XCTUnwrap(RemoteRecoveryKit.decodeBase64URL(
                    request.value(forHTTPHeaderField: "Astation-Custody-Signature") ?? "", count: 64))
                let jcs = #"{"challenge":"\#(challenge)","device_id":"dev-mac","genesis_hash":"\#(genesis)","host_id":"host-a"}"#
                var input = Data()
                for part in [Data("astation-custody-read-v1".utf8), Data(jcs.utf8)] {
                    withUnsafeBytes(of: UInt32(part.count).bigEndian) { input.append(contentsOf: $0) }
                    input.append(part)
                }
                let key = provider.auth.publicKey
                let parsed = try P256.Signing.ECDSASignature(rawRepresentation: signature)
                XCTAssertTrue(key.isValidSignature(parsed, for: input))
                let s = signature.suffix(32)
                let halfOrder = Data([0x7f, 0xff, 0xff, 0xff, 0x80, 0, 0, 0, 0x7f, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
                    0xde, 0x73, 0x7d, 0x56, 0xd3, 0x8b, 0xcf, 0x42, 0x79, 0xdc, 0xe5, 0x61, 0x7e, 0x31, 0x92, 0xa8])
                XCTAssertTrue(s.lexicographicallyPrecedes(halfOrder) || s == halfOrder, "low S")
                return (200, Data(copy.utf8))
            case ("GET", "/api/remote/v1/logs/\(genesis)/hosts/host-b/custody/dev-mac"):
                return (404, Self.error("custody_not_found"))
            default:
                XCTFail("unexpected \(request.httpMethod ?? "") \(request.url!.path)")
                return (500, Data())
            }
        }
        // A high-S signature from the provider still goes out low-S.
        let sign: (Data) throws -> Data = { input in
            let raw = try provider.auth.signature(for: input).rawRepresentation
            let order = [UInt8]([0xff, 0xff, 0xff, 0xff, 0, 0, 0, 0, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
                0xbc, 0xe6, 0xfa, 0xad, 0xa7, 0x17, 0x9e, 0x84, 0xf3, 0xb9, 0xca, 0xc2, 0xfc, 0x63, 0x25, 0x51])
            var s = [UInt8](raw.suffix(32)), high = [UInt8](repeating: 0, count: 32), borrow = 0
            for index in (0..<32).reversed() {
                let value = Int(order[index]) - Int(s[index]) - borrow
                high[index] = UInt8((value + 256) % 256); borrow = value < 0 ? 1 : 0
            }
            if s.lexicographicallyPrecedes(high) { s = high }
            return raw.prefix(32) + Data(s)
        }
        let read = try await RemoteCustodyRead.copy(station: station, genesis: genesis, host: "host-a", device: "dev-mac", sign: sign)
        XCTAssertEqual(read, copy, "the exact bytes")
        let missing = try await RemoteCustodyRead.copy(station: station, genesis: genesis, host: "host-b", device: "dev-mac", sign: sign)
        XCTAssertNil(missing)
    }

    func testRefusalsAndStrictAnswers() async throws {
        let genesis = String(repeating: "ab", count: 32)
        let challenge = RemoteRecoveryKit.base64URL(Data(repeating: 1, count: 32))
        let signature = Data(repeating: 1, count: 64)
        let cases: [(Int, Data, RemoteCustodyStationError)] = [
            (401, Self.error("unauthorized"), .unauthorized),
            (429, Self.error("custody_challenge_limit"), .rateLimited),
            (503, Self.error("custody_unavailable"), .unavailable),
            (403, Self.error("custody_read_refused"), .refused(403, "custody_read_refused")),
            (404, Self.error("recovery_record_not_found"), .refused(404, "recovery_record_not_found")),
            (200, Data(#"{"challenge":"short","expires_at":1}"#.utf8), .invalidResponse),
            (200, Data(#"{"challenge":"\#(challenge)","expires_at":1,"extra":1}"#.utf8), .invalidResponse),
            (200, Data(#"{"challenge":"\#(challenge)","expires_at":true}"#.utf8), .invalidResponse)
        ]
        for (status, data, expected) in cases {
            let station = try transport { _ in (status, data) }
            do {
                _ = try await station.challenge(genesis: genesis, device: "dev-mac")
                XCTFail("\(expected)")
            } catch { XCTAssertEqual(error as? RemoteCustodyStationError, expected) }
        }
        let tooBig = try transport { _ in (200, Data(repeating: 0x20, count: RemoteCustodyHTTP.maxCopy + 1)) }
        do {
            _ = try await tooBig.copy(genesis: genesis, host: "host-a", device: "dev-mac", challenge: challenge, signature: signature)
            XCTFail("a copy past the cap")
        } catch { XCTAssertEqual(error as? RemoteCustodyStationError, .invalidResponse) }
        let hints = try transport { request in
            XCTAssertEqual(request.url!.path, "/api/remote/v1/logs/\(genesis)/custody/unlocks/dev-mac")
            return (200, Data(#"{"hints":["{\"body\":{}}"]}"#.utf8))
        }
        let got = try await hints.unlockHints(genesis: genesis, device: "dev-mac")
        XCTAssertEqual(got, [#"{"body":{}}"#])
        let messages = try transport { request in
            XCTAssertEqual(request.url!.path, "/api/remote/v1/logs/\(genesis)/message-hints/dev-mac")
            return (200, Data(#"{"hints":["{\"body\":{}}"]}"#.utf8))
        }
        let read = try await messages.messageHints(genesis: genesis, device: "dev-mac")
        XCTAssertEqual(read, [#"{"body":{}}"#])
        let notText = try transport { _ in (200, Data(#"{"hints":[{"body":{}}]}"#.utf8)) }
        do {
            _ = try await notText.unlockHints(genesis: genesis, device: "dev-mac")
            XCTFail("hints are signed JSON text")
        } catch { XCTAssertEqual(error as? RemoteCustodyStationError, .invalidResponse) }
        XCTAssertThrowsError(try RemoteCustodyHTTP(relayURL: "http://station.invalid", accessToken: { "t" }))
    }

    // MARK: The host-lock calls (designs/groups/host-lock-station.md)

    private let genesis = String(repeating: "ab", count: 32)
    private let lock = RemoteCredentialSigned(statement: Data("statement".utf8), signature: Data(repeating: 1, count: 64))
    private var lockJSON: String {
        #"{"statement":"\#(lock.statement.base64EncodedString())","signature":"\#(lock.signature.base64EncodedString())"}"#
    }

    func testReadingAHostsLockAndLink() async throws {
        for (body, expected) in [(#"{"lock":\#(lockJSON)}"#, lock), (#"{"lock":null}"#, nil)] as [(String, RemoteCredentialSigned?)] {
            let station = try transport { [genesis] request in
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertEqual(request.url?.path, "/api/remote/v1/logs/\(genesis)/hosts/host-a/lock")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-test-token")
                return (200, Data(body.utf8))
            }
            let read = try await station.hostLock(genesis: genesis, host: "host-a")
            XCTAssertEqual(read, expected)
        }
        let linked = try transport { [genesis, lockJSON] request in
            XCTAssertEqual(request.url?.path, "/api/remote/v1/logs/\(genesis)/hosts/host-a/link")
            return (200, Data(#"{"connected":true,"network":"same","copies":true,"lock":\#(lockJSON)}"#.utf8))
        }
        let link = try await linked.hostLink(genesis: genesis, host: "host-a")
        XCTAssertEqual(link, RemoteHostLink(connected: true, network: .same, copies: true, lock: lock))
        for body in [#"{"connected":true,"network":"other","copies":false,"lock":null}"#, #"{"connected":1,"network":"same","copies":false,"lock":null}"#,
            "{}", "[]", #"{"lock":1}"#, #"{"lock":{"statement":"YQ=="}}"#, #"{"lock":null,"counter":1}"#,
            #"{"connected":true,"network":"same","copies":1,"lock":null}"#, #"{"connected":true,"copies":false,"lock":null}"#] {
            let station = try transport { _ in (200, Data(body.utf8)) }
            do { _ = try await station.hostLock(genesis: genesis, host: "host-a"); XCTFail(body) }
            catch { XCTAssertEqual(error as? RemoteCustodyStationError, .invalidResponse) }
            do { _ = try await station.hostLink(genesis: genesis, host: "host-a"); XCTFail(body) }
            catch { XCTAssertEqual(error as? RemoteCustodyStationError, .invalidResponse) }
        }
    }

    func testStoringAHostsLock() async throws {
        let replies: [(Int, String, Result<RemoteHostLockStore, RemoteCustodyStationError>)] = [
            (200, #"{"counter":7}"#, .success(.stored(7))),
            (200, #"{"counter":"7"}"#, .failure(.invalidResponse)),
            (409, #"{"error":{"code":"lock_conflict"},"lock":\#(lockJSON)}"#, .success(.conflict(lock))),
            (409, #"{"error":{"code":"lock_conflict"},"lock":null}"#, .success(.conflict(nil))),
            (409, #"{"error":{"code":"lock_conflict"}}"#, .failure(.invalidResponse)),
            (403, #"{"error":{"code":"lock_refused"}}"#, .failure(.refused(403, "lock_refused"))),
            (404, #"{"error":{"code":"host_not_found"}}"#, .failure(.refused(404, "host_not_found"))),
            (503, #"{"error":{"code":"lock_unavailable"}}"#, .failure(.unavailable)),
            (401, #"{"error":{"code":"account_login_required"}}"#, .failure(.unauthorized))
        ]
        for (status, body, expected) in replies {
            let station = try transport { [genesis, lockJSON] request in
                XCTAssertEqual(request.httpMethod, "PUT")
                XCTAssertEqual(request.url?.path, "/api/remote/v1/logs/\(genesis)/hosts/host-a/lock")
                XCTAssertEqual(try JSONSerialization.jsonObject(with: Self.body(request)) as? NSDictionary,
                    try JSONSerialization.jsonObject(with: Data(lockJSON.utf8)) as? NSDictionary)
                return (status, Data(body.utf8))
            }
            do {
                let stored = try await station.storeHostLock(lock, genesis: genesis, host: "host-a")
                XCTAssertEqual(.success(stored), expected, body)
            } catch { XCTAssertEqual(.failure(try XCTUnwrap(error as? RemoteCustodyStationError)), expected, body) }
        }
    }

    func testReportingAnUnlock() async throws {
        let signature = Data(repeating: 3, count: 64), challenge = RemoteRecoveryKit.base64URL(Data(repeating: 7, count: 32))
        let station = try transport { [genesis] request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.path, "/api/remote/v1/logs/\(genesis)/hosts/host-a/custody/dev-mac/unlocked")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Astation-Custody-Challenge"), challenge)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Astation-Custody-Signature"), RemoteRecoveryKit.base64URL(signature))
            XCTAssertTrue(try Self.body(request).isEmpty)
            return (204, Data())
        }
        try await station.hostUnlocked(genesis: genesis, host: "host-a", device: "dev-mac", challenge: challenge, signature: signature)
        let offline = try transport { _ in (409, Self.error("host_not_connected")) }
        do {
            try await offline.hostUnlocked(genesis: genesis, host: "host-a", device: "dev-mac", challenge: challenge, signature: signature)
            XCTFail("a host that isn't connected")
        } catch { XCTAssertEqual(error as? RemoteCustodyStationError, .refused(409, "host_not_connected")) }
    }
}
