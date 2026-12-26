import AtemClient
import CryptoKit
import Foundation
import XCTest
@testable import AstationRemote

enum VerifierReportTestSupport {
    static let wall: UInt64 = 1_792_400_000_000

    static func signed(_ body: Any, sign: (Data) throws -> Data) throws -> String {
        let info = try signedObjectInfo(json: String(decoding: JSONSerialization.data(withJSONObject: [
            "body": body, "sig": RemoteRecoveryKit.base64URL(Data(repeating: 0, count: 64))]), as: UTF8.self))
        return String(decoding: try JSONSerialization.data(withJSONObject: ["body": body,
            "sig": RemoteRecoveryKit.base64URL(sign(info.signingInput))]), as: UTF8.self)
    }

    static func log(account: String, member: String, auth: PublicKeyData, encryption: PublicKeyData,
                    sign: (Data) throws -> Data) throws -> MembershipLog {
        let publicKey: [String: Any] = ["alg": auth.alg == .p256 ? "p256" : "ed25519",
            "pub": RemoteRecoveryKit.base64URL(auth.raw)]
        let body: [String: Any] = ["type": "atem-membership-entry", "v": 1, "account_id": account,
            "seq": 1, "prev_hash": String(repeating: "0", count: 64), "action": "genesis", "signer": member,
            "signed_at": wall, "member": ["device_id": member, "kind": "native", "roles": ["control", "manage", "view"],
                "auth_key": publicKey, "enc_key": ["alg": "x25519", "pub": RemoteRecoveryKit.base64URL(encryption.raw)]],
            "recovery_key": ["alg": "ed25519", "pub": RemoteRecoveryKit.base64URL(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)]]
        let genesis = try signed(body, sign: sign)
        return try MembershipLog.verify(accountId: account, genesisHash: signedObjectInfo(json: genesis).entryHash!,
            entries: [genesis], now: HostClock(wallMs: wall, monoMs: 100, bootId: "member-report-tests"))
    }
}

/// The Station's part of the device check, answered from what a test hands it.
final class DeviceCheckStation: RemoteDeviceCheck.Station, @unchecked Sendable {
    /// Each challenge minted, in order.
    @MainActor private(set) var minted: [String] = []
    @MainActor private(set) var collections = 0
    @MainActor private(set) var verifierReads = 0
    /// The reports the Station holds for a challenge at one collection.
    @MainActor var reports: (String) throws -> [String] = { _ in [] }
    @MainActor var verifiers: () throws -> RemoteStationVerifierSnapshot = { throw RemoteRecoveryTransportError.unavailable }
    @MainActor var refusesChallenges = false

    @MainActor private func mint(_ challenge: String) throws {
        if refusesChallenges { throw RemoteRecoveryTransportError.unavailable }
        minted.append(challenge)
    }
    @MainActor private func collect(_ challenge: String) throws -> [String] {
        collections += 1
        return try reports(challenge)
    }
    @MainActor private func read() throws -> RemoteStationVerifierSnapshot {
        verifierReads += 1
        return try verifiers()
    }

    func submitVerifierChallenge(genesisHash: String, challengeJSON: String, expected: LogHead) async throws -> RemoteVerifierReportMailbox {
        try await mint(challengeJSON)
        return RemoteVerifierReportMailbox(challengeJSON: challengeJSON, reports: [])
    }
    func verifierReports(genesisHash: String, challengeJSON: String, expected: LogHead) async throws -> RemoteVerifierReportMailbox {
        RemoteVerifierReportMailbox(challengeJSON: challengeJSON, reports: try await collect(challengeJSON))
    }
    func verifierChallenges(genesisHash: String, signer: String, slot: String, expected: LogHead) async throws -> [String] {
        throw RemoteRecoveryTransportError.unavailable
    }
    func publishVerifierReport(genesisHash: String, challengeJSON: String, expected: LogHead, reportJSON: String) async throws -> RemoteVerifierReportMailbox {
        throw RemoteRecoveryTransportError.unavailable
    }
    func stationVerifiers(genesisHash: String) async throws -> RemoteStationVerifierSnapshot { try await read() }
}

enum DeviceCheckTestSupport {
    static let projectChange = VerifierRequirement(action: "project_set", minimumVersion: verifierInventory().version)

    /// An answer one version behind this build's.
    static var older: VerifierInventory {
        VerifierInventory(version: verifierInventory().version - 1, actions: verifierInventory().actions)
    }

    /// `member`'s signed report for `challenge`, as its app answers. `change` edits the body before it is signed.
    static func report(_ challenge: String, member: String, log: MembershipLog, origin: String, wall: UInt64,
        sign: (Data) throws -> Data, change: ((inout [String: Any]) -> Void)? = nil) throws -> String {
        let request = try VerifierReportRequest(log: log, challengeJson: challenge, signer: "member:" + member,
            slot: RemoteDeviceCheck.slot, origin: origin, keyId: member, nowMs: wall)
        let report = try request.finish(signature: sign(request.signRequest().input))
        guard let change else { return report }
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(report.utf8)) as? [String: Any])
        var body = try XCTUnwrap(object["body"] as? [String: Any])
        change(&body)
        return try VerifierReportTestSupport.signed(body, sign: sign)
    }

    /// The Station's verifiers reply for `log`: one server per entry, `nil` for a server with no answer.
    static func verifiers(_ servers: [VerifierInventory?] = [verifierInventory()], log: MembershipLog, origin: String,
        startedAt: UInt64, lease: UInt64 = 30_000, head: LogHead? = nil) throws -> RemoteStationVerifierSnapshot {
        let reply = verifiersReply(servers, log: log, origin: origin, lease: lease, head: head)
        return try RemoteStationVerifierSnapshot.decode(JSONSerialization.data(withJSONObject: reply), origin: origin,
            genesis: log.genesisHash(), startedAt: startedAt)
    }

    static func verifiersReply(_ servers: [VerifierInventory?], log: MembershipLog, origin: String, lease: UInt64 = 30_000,
        head: LogHead? = nil) -> [String: Any] {
        let head = head ?? log.head()
        let rows: [[String: Any]] = servers.enumerated().map { index, answer in
            guard let answer else { return ["id": "server-\(index)"] }
            return ["id": "server-\(index)", "connection_generation": 1, "authorization_ms_left": lease,
                "verifier": ["version": answer.version, "actions": answer.actions]]
        }
        return ["origin": origin, "roster_generation": 1, "account_id": log.accountId(),
            "genesis_hash": log.genesisHash(), "head": ["seq": head.seq, "hash": head.hash], "replicas": rows]
    }

    static func welcome(_ host: String, in log: MembershipLog, trust: UInt64 = 1, verifier: VerifierInventory? = verifierInventory(),
        revision: UInt64 = 9, account: String? = nil) -> WelcomeInfo {
        WelcomeInfo(principal: "member:manager", clientKind: "native", permissions: ["control", "manage", "view"],
            revision: revision, features: [], accountId: account ?? log.accountId(), atemDeviceId: host, hostTrustGen: trust,
            attachmentGen: "attachment", controllerSession: "controller", runtimeGen: "runtime", authorizationMsLeft: 100_000,
            serverTime: 0, head: log.head(), pendingRecovery: [], channelId: "channel", scopeJson: nil,
            verifier: verifier, displayName: nil, cred: nil, json: "")
    }
}

/// This app is `manager`. The account also has the member device `tablet` and the hosts `host` and `peer`.
@MainActor
private final class DeviceCheckFixture {
    let key = Curve25519.Signing.PrivateKey()
    let tablet: Curve25519.Signing.PrivateKey
    let origin = "https://station.example"
    let log: MembershipLog
    let station = DeviceCheckStation()
    var stored: Data?
    var wall = VerifierReportTestSupport.wall
    var clock: UInt64 = 100
    var waits = 0
    /// Runs when the check waits, before its next collection.
    var onWait: ((Int) -> Void)?
    var reached: [Set<String>] = []
    /// The hosts that answer when the check reaches them, with what their welcome says.
    var online: [String: VerifierInventory?] = [:]
    let need = DeviceCheckTestSupport.projectChange
    private(set) lazy var check = makeCheck()

    init(tablet: Curve25519.Signing.PrivateKey = .init()) throws {
        self.tablet = tablet
        let key = key
        log = try VerifierReportTestSupport.log(account: "account", member: "manager",
            auth: PublicKeyData(alg: .ed25519, raw: key.publicKey.rawRepresentation),
            encryption: PublicKeyData(alg: .x25519, raw: Data(repeating: 7, count: 32)), sign: { try key.signature(for: $0) })
        try append(["action": "add", "member": ["device_id": "tablet", "kind": "native", "roles": ["view"],
            "auth_key": ["alg": "ed25519", "pub": RemoteRecoveryKit.base64URL(tablet.publicKey.rawRepresentation)],
            "enc_key": ["alg": "x25519", "pub": RemoteRecoveryKit.base64URL(Data(repeating: 8, count: 32))]]])
        for host in ["host", "peer"] { try addHost(host) }
        station.verifiers = { [unowned self] in try DeviceCheckTestSupport.verifiers(log: log, origin: origin, startedAt: clock) }
    }

    func makeCheck() -> RemoteDeviceCheck {
        RemoteDeviceCheck(account: log.accountId(), genesis: log.genesisHash(), read: { [unowned self] in stored },
            write: { [unowned self] in stored = $0 }, wall: { [unowned self] in wall }, clock: { [unowned self] in clock },
            wait: { [unowned self] _ in
                waits += 1
                wall += 5_000
                clock += 5_000
                onWait?(waits)
            })
    }

    func append(_ action: [String: Any]) throws {
        let body = try log.draftEntry(signer: "manager", signedAt: wall,
            actionJson: String(decoding: JSONSerialization.data(withJSONObject: action), as: UTF8.self))
        let entry = try VerifierReportTestSupport.signed(JSONSerialization.jsonObject(with: Data(body.utf8)), sign: { try key.signature(for: $0) })
        XCTAssertEqual(try log.extend(entries: [entry], now: HostClock(wallMs: wall, monoMs: 100, bootId: "member-report-tests")).appended, 1)
    }

    func addHost(_ host: String, trust: UInt64 = 1) throws {
        try append(["action": "add_host", "host": ["host_id": host, "host_trust_gen": trust,
            "host_key": ["alg": "ed25519", "pub": RemoteRecoveryKit.base64URL(key.publicKey.rawRepresentation)]]])
    }

    func welcome(_ host: String, trust: UInt64 = 1, verifier: VerifierInventory? = verifierInventory(),
        revision: UInt64 = 9, account: String? = nil) {
        check.remember(DeviceCheckTestSupport.welcome(host, in: log, trust: trust, verifier: verifier, revision: revision,
            account: account), in: log)
    }

    /// The tablet's report for `challenge`, from the app copy `process` when given.
    func report(_ challenge: String, verifier: VerifierInventory? = nil, process: UInt8? = nil, log other: MembershipLog? = nil) throws -> String {
        try DeviceCheckTestSupport.report(challenge, member: "tablet", log: other ?? log, origin: origin, wall: wall,
            sign: { try self.tablet.signature(for: $0) }, change: verifier == nil && process == nil ? nil : { body in
                if let verifier { body["verifier"] = ["version": verifier.version, "actions": verifier.actions] }
                if let process { body["process"] = RemoteRecoveryKit.base64URL(Data(repeating: process, count: 16)) }
            })
    }

    func blockers() throws -> [RemoteDeviceCheck.Blocker] { try check.blockers(need, in: log, device: "manager") }

    func pass(earlier: RemoteDeviceCheck.Pass? = nil, live: Set<String> = []) async throws -> RemoteDeviceCheck.Pass {
        try await check.pass(need, in: log, device: "manager", earlier: earlier, live: live, station: station, origin: origin,
            reach: { [self] hosts in
                reached.append(hosts)
                for host in hosts.sorted() { if let answer = online[host] { welcome(host, verifier: answer) } }
            }, current: {})
    }

    func refused(file: StaticString = #filePath, line: UInt = #line) async -> RemoteDeviceCheck.Blocker? {
        do {
            _ = try await pass()
            XCTFail("the check passed", file: file, line: line)
            return nil
        } catch { return error as? RemoteDeviceCheck.Blocker }
    }
}

@MainActor
final class RemoteDeviceCheckTests: XCTestCase {
    func testTheOwnerReadsThePlansSentencesWithTheAppsNames() {
        typealias Blocker = RemoteDeviceCheck.Blocker
        let names = ["host-1": "Truck", "phone-1": "Wraith"]
        func text(_ blocker: Blocker) -> String { blocker.named { names[$0] }.localizedDescription }
        XCTAssertEqual(text(.hostSilent("host-1")),
            "Truck hasn’t confirmed it can read this change. Start Atem on it, or remove it from the account.")
        XCTAssertEqual(text(.hostOld("host-1")),
            "Truck needs a newer Atem for this change. Update Atem on it, or remove it from the account.")
        XCTAssertEqual(text(.deviceSilent("phone-1")),
            "Wraith hasn’t confirmed it can read this change. Open Astation on it, or remove it from the account.")
        XCTAssertEqual(text(.deviceOld("phone-1")),
            "Wraith needs a newer Astation for this change. Update Astation on it, or remove it from the account.")
        XCTAssertEqual(text(.twoCopies("phone-1")),
            "Your Wraith answered from two app copies. Open Astation on it and try again, or remove it.")
        XCTAssertEqual(text(.station), "The Station didn’t answer. Try again.")
        XCTAssertEqual(text(.hostSilent("host-2")),
            "host-2 hasn’t confirmed it can read this change. Start Atem on it, or remove it from the account.",
            "a device with no name keeps its id")
        XCTAssertEqual(RemoteDeviceCheck.slot, "app")
        XCTAssertEqual(RemotePhoneVerifierCheck.slot, "app")
    }

    func testAHostsNewestWelcomeIsItsAnswerWithNoTimeLimit() throws {
        let f = try DeviceCheckFixture()
        XCTAssertEqual(try f.blockers(), [.hostSilent("host"), .hostSilent("peer"), .deviceSilent("tablet")])
        f.welcome("host")
        f.welcome("peer", verifier: DeviceCheckTestSupport.older)
        XCTAssertEqual(try f.blockers(), [.hostOld("peer"), .deviceSilent("tablet")])
        // Only the answer is kept, under the host's trust generation.
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(f.stored)) as? [String: [String: [String: Any]]])
        XCTAssertEqual(Set(try XCTUnwrap(saved["hosts"]?["host"]).keys), ["bound", "version", "actions"])
        XCTAssertEqual(saved["hosts"]?["host"]?["bound"] as? String, "1")

        f.wall += 90 * 86_400_000
        f.clock += 90 * 86_400_000
        XCTAssertEqual(try f.makeCheck().blockers(f.need, in: f.log, device: "manager"), [.hostOld("peer"), .deviceSilent("tablet")],
            "an answer is read back from the store and doesn't age")

        // A newer welcome replaces the answer, also one that lists less or has no verifier.
        f.welcome("peer")
        f.welcome("host", verifier: VerifierInventory(version: f.need.minimumVersion, actions: ["add_host", "genesis"]))
        XCTAssertEqual(try f.blockers(), [.hostOld("host"), .deviceSilent("tablet")])
        f.welcome("host", verifier: nil)
        XCTAssertEqual(try f.blockers(), [.hostSilent("host"), .deviceSilent("tablet")])
        f.welcome("host", verifier: VerifierInventory(version: 0, actions: []))
        XCTAssertEqual(try f.blockers().first, .hostSilent("host"), "an answer that isn't one counts as none")
        f.welcome("host")
        f.welcome("host", revision: 8)
        XCTAssertEqual(try f.blockers().first, .hostSilent("host"), "an r8 welcome says nothing of what its host reads")
    }

    func testAWelcomeCountsOnlyForItsHostOnThisList() throws {
        let f = try DeviceCheckFixture()
        f.welcome("host", account: "another-account")
        f.welcome("host", trust: 2)
        f.welcome("stranger")
        XCTAssertNil(f.stored, "nothing is remembered from another account, pairing or host")

        f.welcome("host")
        f.welcome("peer")
        XCTAssertEqual(try f.blockers(), [.deviceSilent("tablet")])
        // Removed, the host is forgotten at the next welcome; paired again, its old answer no longer counts.
        try f.append(["action": "remove_host", "host_id": "peer"])
        try f.append(["action": "remove_host", "host_id": "host"])
        try f.addHost("host", trust: 2)
        XCTAssertEqual(try f.blockers(), [.hostSilent("host"), .deviceSilent("tablet")])
        f.welcome("host", trust: 2)
        XCTAssertEqual(try f.blockers(), [.deviceSilent("tablet")])
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(f.stored)) as? [String: [String: Any]])
        XCTAssertEqual(saved["hosts"].map { Set($0.keys) }, ["host"])

        // Another list starts with no answers.
        let other = try DeviceCheckFixture()
        other.stored = f.stored
        other.check.remember(DeviceCheckTestSupport.welcome("host", in: f.log, trust: 2), in: f.log)
        XCTAssertEqual(other.stored, f.stored)
    }

    func testARoundAsksOnTheAppSlotAndCollectsAtFiveTenAndFifteenSeconds() async throws {
        let f = try DeviceCheckFixture()
        let twice = try await f.check.ask(["tablet"], in: f.log, station: f.station, origin: f.origin, current: {})
        XCTAssertTrue(twice.isEmpty)
        XCTAssertEqual([f.waits, f.station.collections], [3, 3], "an answer that never comes is waited for 15 s")
        let asked = try parseVerifierReportChallenge(challengeJson: XCTUnwrap(f.station.minted.first))
        XCTAssertEqual(f.station.minted.count, 1)
        XCTAssertEqual([asked.signer, asked.slot, asked.origin], ["member:tablet", "app", f.origin])
        XCTAssertEqual([asked.connection, asked.issuedAt, asked.expiresAt],
            [1, VerifierReportTestSupport.wall, VerifierReportTestSupport.wall + 30_000])
        XCTAssertNil(f.stored)

        // The answer is there at the second collection: the round ends, and only the inventory is kept, under
        // the device's auth key.
        f.waits = 0
        f.station.reports = { [unowned f] challenge in f.waits < 2 ? [] : [try f.report(challenge)] }
        _ = try await f.check.ask(["tablet"], in: f.log, station: f.station, origin: f.origin, current: {})
        XCTAssertEqual([f.waits, f.station.collections], [2, 5])
        f.welcome("host")
        f.welcome("peer")
        XCTAssertEqual(try f.blockers(), [])
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(f.stored)) as? [String: [String: [String: Any]]])
        let answer = try XCTUnwrap(saved["members"]?["tablet"])
        XCTAssertEqual(Set(answer.keys), ["bound", "version", "actions"])
        XCTAssertEqual(answer["bound"] as? String, "ed25519:" + f.tablet.publicKey.rawRepresentation.base64EncodedString())

        // A newer report replaces it, also one that says less.
        f.station.reports = { [unowned f] in [try f.report($0, verifier: DeviceCheckTestSupport.older)] }
        _ = try await f.check.ask(["tablet"], in: f.log, station: f.station, origin: f.origin, current: {})
        XCTAssertEqual(try f.blockers(), [.deviceOld("tablet")])
    }

    func testAnAnswerUnderAnotherAuthKeyDoesNotCount() async throws {
        let f = try DeviceCheckFixture()
        f.station.reports = { [unowned f] in [try f.report($0)] }
        _ = try await f.check.ask(["tablet"], in: f.log, station: f.station, origin: f.origin, current: {})
        XCTAssertEqual(try f.blockers().filter { $0 == .deviceSilent("tablet") }, [])
        // The same device id with another key, as after it was removed and added again.
        let again = try DeviceCheckFixture()
        again.stored = f.stored
        XCTAssertEqual(try again.blockers().last, .deviceSilent("tablet"))
    }

    func testTwoAppCopiesBlockTheAttemptAndNothingIsRemembered() async throws {
        let f = try DeviceCheckFixture()
        f.online = ["host": verifierInventory(), "peer": verifierInventory()]
        f.station.reports = { [unowned f] in [try f.report($0, process: 1), try f.report($0, process: 2)] }
        let refusal = await f.refused()
        XCTAssertEqual(refusal, .twoCopies("tablet"))
        XCTAssertEqual(try f.blockers(), [.deviceSilent("tablet")], "nothing was stored for it")
        XCTAssertEqual(f.station.verifierReads, 0)

        // Also when one of the two is behind on the list.
        let earlier = f.log.snapshot()
        try f.append(["action": "set_roles", "device_id": "tablet", "roles": ["control", "view"]])
        f.station.reports = { [unowned f] in [try f.report($0, process: 1), try f.report($0, process: 2, log: earlier)] }
        let behind = await f.refused()
        XCTAssertEqual(behind, .twoCopies("tablet"))

        // One copy answering alone passes the next attempt.
        f.station.reports = { [unowned f] in [try f.report($0, process: 1), try f.report($0, process: 1)] }
        _ = try await f.pass()
        XCTAssertEqual(try f.blockers(), [])
    }

    func testAReportThatIsLateForgedOrAtAnotherHeadIsDropped() async throws {
        let f = try DeviceCheckFixture()
        let earlier = f.log.snapshot()
        try f.addHost("third")
        let stranger = Curve25519.Signing.PrivateKey()
        f.station.reports = { [unowned f] challenge in
            let good = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(f.report(challenge).utf8)) as? [String: Any])
            return [try VerifierReportTestSupport.signed(good["body"]!, sign: { try stranger.signature(for: $0) }),
                try f.report(challenge, log: earlier), "{}"]
        }
        _ = try await f.check.ask(["tablet"], in: f.log, station: f.station, origin: f.origin, current: {})
        XCTAssertEqual(f.waits, 3)
        XCTAssertNil(f.stored)

        // A good report that is only there once its challenge has ended.
        f.waits = 0
        f.onWait = { [unowned f] _ in f.wall += 30_000 }
        f.station.reports = { [unowned f] challenge in
            [try DeviceCheckTestSupport.report(challenge, member: "tablet", log: f.log, origin: f.origin,
                wall: parseVerifierReportChallenge(challengeJson: challenge).issuedAt, sign: { try f.tablet.signature(for: $0) })]
        }
        _ = try await f.check.ask(["tablet"], in: f.log, station: f.station, origin: f.origin, current: {})
        XCTAssertEqual(f.waits, 3)
        XCTAssertNil(f.stored)

        // The wall clock set back doesn't hold a challenge open: the round ends with its 30 s.
        f.waits = 0
        f.onWait = { [unowned f] _ in
            f.wall = VerifierReportTestSupport.wall
            f.clock += 30_000
        }
        f.wall = VerifierReportTestSupport.wall
        _ = try await f.check.ask(["tablet"], in: f.log, station: f.station, origin: f.origin, current: {})
        XCTAssertEqual(f.waits, 1)
        XCTAssertNil(f.stored)
    }

    func testASaveReachesItsUnconfirmedHostsOnceThenAsksDevicesThenTheStation() async throws {
        let f = try DeviceCheckFixture()
        f.welcome("peer", verifier: DeviceCheckTestSupport.older)
        // Hosts first: nothing is asked of a device or the Station while a host blocks.
        var refusal = await f.refused()
        XCTAssertEqual(refusal, .hostSilent("host"))
        XCTAssertEqual(f.reached, [["host", "peer"]], "the host with no answer and the one whose answer is too old")
        XCTAssertEqual([f.station.minted.count, f.station.verifierReads], [0, 0])

        f.online = ["host": verifierInventory(), "peer": DeviceCheckTestSupport.older]
        refusal = await f.refused()
        XCTAssertEqual(refusal, .hostOld("peer"))
        XCTAssertEqual(f.station.minted.count, 0)

        // The owner updated Atem on it: the next save's welcome passes it, and the devices are asked.
        f.online["peer"] = verifierInventory()
        f.reached = []
        refusal = await f.refused()
        XCTAssertEqual(refusal, .deviceSilent("tablet"))
        XCTAssertEqual(f.reached, [["peer"]])
        XCTAssertEqual([f.station.minted.count, f.waits, f.station.verifierReads], [1, 3, 0])

        f.station.reports = { [unowned f] in [try f.report($0, verifier: DeviceCheckTestSupport.older)] }
        refusal = await f.refused()
        XCTAssertEqual(refusal, .deviceOld("tablet"))

        // Everything remembered confirms: no host is reached, the device that was too old is asked again.
        f.station.reports = { [unowned f] in [try f.report($0)] }
        f.reached = []
        _ = try await f.pass()
        XCTAssertEqual(f.reached, [])
        XCTAssertEqual([f.station.minted.count, f.station.verifierReads], [3, 1])

        // The next save asks only the Station.
        _ = try await f.pass()
        XCTAssertEqual([f.reached.count, f.station.minted.count, f.station.verifierReads], [0, 3, 2])

        // A change that needs a channel to a host reaches it also when its answer confirms, and once.
        let before = try await f.pass(live: ["peer"])
        XCTAssertEqual(f.reached, [["peer"]])
        _ = try await f.pass(earlier: before, live: ["peer"])
        XCTAssertEqual(f.reached, [["peer"]])
    }

    func testEveryServerOfTheStationsOwnReplyMustConfirm() async throws {
        let f = try DeviceCheckFixture()
        f.welcome("host")
        f.welcome("peer")
        f.station.reports = { [unowned f] in [try f.report($0)] }
        _ = try await f.pass()

        func refusal(_ reply: @escaping () throws -> RemoteStationVerifierSnapshot,
            file: StaticString = #filePath, line: UInt = #line) async {
            f.station.verifiers = reply
            let refusal = await f.refused(file: file, line: line)
            XCTAssertEqual(refusal, .station, file: file, line: line)
        }
        let log = f.log, origin = f.origin
        await refusal { throw URLError(.timedOut) }
        await refusal { throw RemoteRecoveryTransportError.unavailable }
        await refusal { try DeviceCheckTestSupport.verifiers([verifierInventory(), nil], log: log, origin: origin, startedAt: 100) }
        await refusal {
            try DeviceCheckTestSupport.verifiers([verifierInventory(), DeviceCheckTestSupport.older], log: log, origin: origin, startedAt: 100)
        }
        await refusal {
            try DeviceCheckTestSupport.verifiers(log: log, origin: origin, startedAt: 100,
                head: LogHead(seq: log.head().seq + 1, hash: String(repeating: "a", count: 64)))
        }
        // A sign-in that ran out stays what it is.
        f.station.verifiers = { throw RemoteRecoveryTransportError.authenticationRequired }
        do {
            _ = try await f.pass()
            XCTFail("the Station refused the sign-in")
        } catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .authenticationRequired) }

        f.station.verifiers = { try DeviceCheckTestSupport.verifiers([verifierInventory(), verifierInventory()], log: log, origin: origin, startedAt: f.clock) }
        _ = try await f.pass()

        // A round the Station doesn't take is the Station not answering.
        let silent = try DeviceCheckFixture()
        silent.welcome("host")
        silent.welcome("peer")
        silent.station.refusesChallenges = true
        let unanswered = await silent.refused()
        XCTAssertEqual(unanswered, .station)
    }

    func testAPassHoldsUntilTheSignatureInsideTheStationsLease() async throws {
        let f = try DeviceCheckFixture()
        f.welcome("host")
        f.welcome("peer")
        f.station.reports = { [unowned f] in [try f.report($0)] }
        f.station.verifiers = { [unowned f] in
            try DeviceCheckTestSupport.verifiers(log: f.log, origin: f.origin, startedAt: f.clock, lease: 20_000)
        }
        f.clock = 1_000
        // The device answers at the first collection, 5 s later, and the Station's lease starts then.
        let before = try await f.pass()
        XCTAssertEqual(f.station.verifierReads, 1)
        XCTAssertNoThrow(try before.require(f.log))

        // After the owner's confirmation, inside the lease: the same pass, nothing asked again.
        f.clock = 25_999
        f.station.reports = { _ in XCTFail("no device is asked a second time"); return [] }
        let after = try await f.pass(earlier: before)
        XCTAssertEqual([f.station.verifierReads, f.station.minted.count, f.reached.count], [1, 1, 0])
        XCTAssertNoThrow(try after.require(f.log))

        // The lease ran out before the signature: the Station is read again, and only the Station.
        f.clock = 26_000
        XCTAssertThrowsError(try after.require(f.log)) { XCTAssertEqual($0 as? RemoteDeviceCheck.Blocker, .station) }
        let renewed = try await f.pass(earlier: after)
        XCTAssertEqual([f.station.verifierReads, f.station.minted.count, f.reached.count], [2, 1, 0])
        XCTAssertNoThrow(try renewed.require(f.log))

        // An answer that changed in between, or another list head, stops the signature.
        f.welcome("peer", verifier: nil)
        XCTAssertThrowsError(try renewed.require(f.log)) { XCTAssertEqual($0 as? RemoteDeviceCheck.Blocker, .hostSilent("peer")) }
        do {
            _ = try await f.pass(earlier: renewed)
            XCTFail("a host stopped confirming")
        } catch { XCTAssertEqual(error as? RemoteDeviceCheck.Blocker, .hostSilent("peer")) }
        XCTAssertEqual(f.reached.count, 0, "no host is reached after the owner was asked")
        f.welcome("peer")
        try f.addHost("third")
        XCTAssertThrowsError(try renewed.require(f.log)) { XCTAssertEqual($0 as? RemoteVerifierGateError, .staleMembership) }
    }

    func testTheBackgroundRoundAsksOnlyDevicesWithNoAnswer() async throws {
        let f = try DeviceCheckFixture()
        f.station.reports = { [unowned f] in [try f.report($0, verifier: DeviceCheckTestSupport.older)] }
        try await f.check.askSilent(in: f.log, device: "manager", station: f.station, origin: f.origin, current: {})
        XCTAssertEqual(f.station.minted.count, 1)
        XCTAssertEqual(try f.blockers().last, .deviceOld("tablet"))
        // It has an answer now, though one too old for a project change: only a save asks it again.
        try await f.check.askSilent(in: f.log, device: "manager", station: f.station, origin: f.origin, current: {})
        XCTAssertEqual(f.station.minted.count, 1)
        // The app itself is never asked.
        f.station.reports = { _ in [] }
        try await f.check.askSilent(in: f.log, device: "tablet", station: f.station, origin: f.origin, current: {})
        XCTAssertEqual(try parseVerifierReportChallenge(challengeJson: XCTUnwrap(f.station.minted.last)).signer, "member:manager")
    }

    func testTheDevicesReadyToReadThisAppsChangesAreCountedWithoutAskingThem() async throws {
        let f = try DeviceCheckFixture()
        func ready() throws -> [Int] {
            let count = try f.check.ready(in: f.log, device: "manager")
            return [count.ready, count.all]
        }
        XCTAssertEqual(try ready(), [1, 2], "this app, and a tablet that never answered")
        f.welcome("host")
        XCTAssertEqual(try ready(), [1, 2], "hosts aren't counted")
        XCTAssertTrue(f.station.minted.isEmpty)
        for (answer, count) in [(DeviceCheckTestSupport.older, 1),
            (VerifierInventory(version: verifierInventory().version, actions: ["genesis"]), 1), (verifierInventory(), 2)] {
            f.station.reports = { [unowned f] in [try f.report($0, verifier: answer)] }
            _ = try await f.check.ask(["tablet"], in: f.log, station: f.station, origin: f.origin, current: {})
            XCTAssertEqual(try ready(), [count, 2])
        }
        try f.append(["action": "remove", "device_id": "tablet"])
        XCTAssertEqual(try ready(), [1, 1])
        XCTAssertThrowsError(try f.check.ready(in: DeviceCheckFixture().log, device: "manager"))
    }

    func testAnAnsweringDeviceIsAnchoredToItsOwnListAndMayMoveAlongIt() throws {
        let f = try DeviceCheckFixture(), other = try DeviceCheckFixture()
        let anchor = try RemoteVerifierReportAnchor(log: f.log)
        XCTAssertNoThrow(try anchor.require(f.log))
        XCTAssertThrowsError(try anchor.require(other.log))
        try f.append(["action": "remove_host", "host_id": "peer"])
        XCTAssertNoThrow(try anchor.require(f.log))
    }
}
