import AtemClient
import SwiftUI
import XCTest
@testable import AstationRemote
@testable import Menubar

/// A made-up host with schedules. It answers each request a moment later.
@MainActor
final class ScheduleHost {
    nonisolated static let id = "phone-host", session = "ses-aaaaaaaaaaaa", process = "22222222-2222-4222-8222-222222222222"

    private(set) var items: RemoteHostItems!
    private(set) var sent: [RemoteAgentOperation] = []
    private(set) var rows: [[String: Any]] = []
    var runs: [[String: Any]] = []
    /// The whole texts. A row has the first 256 bytes.
    private var texts: [String: String] = [:]
    var refusal: String?
    /// Nothing is answered until it is false again.
    var isSilent = false
    private var made = 0

    init(_ rows: [[String: Any]] = []) {
        self.rows = rows
        connect()
    }

    /// Again, as after a new connection.
    func connect() {
        items = RemoteHostItems(host: RemoteWorkHost(account: "acct-test-1", device: Self.id, trust: 1), makeID: { [unowned self] in
            made += 1
            return String(format: "11111111-0000-4000-8000-%012d", made)
        }) { [unowned self] operation in
            sent.append(operation)
            let request = String(format: "00000000-0000-4000-8000-%012d", sent.count), items = items
            Task { @MainActor in
                while self.isSilent { try? await Task.sleep(for: .milliseconds(5)) }
                _ = items?.receive(self.answer(operation, request))
            }
            return request
        }
    }

    /// The contract's example, with what a test changes. NSNull leaves a field out.
    nonisolated static func row(_ id: String = made(1), _ fields: [String: Any] = [:]) -> [String: Any] {
        let row = ["schedule_id": id, "rev": 1, "sender": "member:dev-phone", "agent": ["provider": "claude", "cwd_label": "Vox",
            "session": ["session_id": session, "process_gen": process]],
         "text": "Run the tests.", "every_ms": 4 * 3_600_000, "length_ms": 30 * 86_400_000, "run_ms": 3_600_000,
         "starts_at": ms(2027, 1, 1, 9), "ends_at": ms(2027, 1, 31, 9), "state": "active", "asks_renewal": false, "may_renew": false,
         "next_at": ms(2027, 1, 7, 13), "done": 34, "failed": 1, "missed": 2, "failures": 0]
            .merging(fields) { _, new in new }.merging(fields["asks_renewal"] as? Bool == true ? ["may_renew": true] : [:]) { _, new in new }
            .filter { !($0.value is NSNull) }
        XCTAssertNoThrow(try scheduleRead(scheduleJson: json(row)), "\(fields)")
        return row
    }

    nonisolated static var ended: [String: Any] { ["at": ms(2027, 1, 20, 9), "by": "time"] }

    nonisolated static func made(_ n: Int) -> String { String(format: "9f3e4d5c-6b7a-4f8e-ad9c-%012d", n) }

    nonisolated static func run(_ n: Int = 1, _ fields: [String: Any] = [:]) -> [String: Any] {
        ["task_id": String(format: "7d1c2b3a-4f5e-4d6c-8b7a-%012d", n), "due_at": ms(2027, 1, 7, 9), "status": "completed",
            "at": ms(2027, 1, 7, 9, 3), "answer": "All 412 tests passed."].merging(fields) { _, new in new }.filter { !($0.value is NSNull) }
    }

    nonisolated static func info(_ id: String = made(1), _ fields: [String: Any] = [:]) -> ScheduleInfo {
        try! scheduleRead(scheduleJson: json(row(id, fields)))
    }

    nonisolated static func ms(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) -> Int {
        Int(calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!.timeIntervalSince1970) * 1000
    }

    nonisolated static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        (calendar.timeZone, calendar.locale) = (.gmt, Locale(identifier: "en_US"))
        return calendar
    }

    private nonisolated static func json(_ value: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: value), as: UTF8.self)
    }

    /// The host changes one, and tells it.
    func change(_ id: String = made(1), _ fields: [String: Any], tells: Bool = true) {
        var fields = fields
        if let text = fields["text"] as? String { (texts[id], fields["text"]) = (text, String(decoding: text.utf8.prefix(256), as: UTF8.self)) }
        let now = Self.row(id, (rows.first { $0["schedule_id"] as? String == id } ?? [:]).merging(fields) { _, new in new })
        if let index = rows.firstIndex(where: { $0["schedule_id"] as? String == id }) { rows[index] = now } else { rows.append(now) }
        guard tells else { return }
        _ = items.receive(.family(family: "session", op: "schedule_changed", json: Self.json(["type": "session", "data": ["v": 1,
            "op": "schedule_changed", "id": "33333333-3333-4333-8333-333333333333", "schedule": now] as [String: Any]])))
    }

    func forget(_ id: String) { rows.removeAll { $0["schedule_id"] as? String == id } }

    private func answer(_ operation: RemoteAgentOperation, _ request: String) -> ClientEvent {
        func refused(_ code: String) -> ClientEvent { .error(code: code, re: request, detail: nil, json: "{}") }
        if let refusal { return refused(refusal) }
        let result: [String: Any]
        switch operation {
        case .scheduleList: result = ["kind": "schedules", "schedules": rows]
        case .scheduleGet(let id):
            guard let row = rows.first(where: { $0["schedule_id"] as? String == id }) else { return refused("forbidden") }
            result = ["kind": "schedule", "schedule": row, "text": texts[id] ?? row["text"]!, "runs": runs]
        case let .schedulePut(id, _, rev, text, run, timing, session):
            if rev > 0, rows.first(where: { $0["schedule_id"] as? String == id })?["rev"] as? Int != Int(rev) { return refused("stale_target") }
            var fields: [String: Any] = ["rev": Int(rev) + 1, "text": text, "run_ms": run]
            if let timing {
                let start = timing.firstAt.map(Int.init) ?? Int(Date().timeIntervalSince1970) * 1000
                fields.merge(["every_ms": timing.everyMs, "length_ms": timing.lengthMs, "starts_at": start, "ends_at": start + Int(timing.lengthMs),
                    "next_at": start + Int(timing.everyMs)]) { _, new in new }
            }
            if session != nil { fields.merge(["done": 0, "failed": 0, "missed": 0]) { _, new in new } }
            change(id, fields)
            result = ["kind": "schedule", "schedule": rows.first { $0["schedule_id"] as? String == id }!]
        case let .scheduleAct(id, _, rev, act):
            guard let row = rows.first(where: { $0["schedule_id"] as? String == id }) else { return refused("forbidden") }
            guard row["rev"] as? Int == Int(rev) else { return refused("stale_target") }
            let fields: [String: Any] = switch act {
            case .pause: ["state": "paused", "reason": "by owner", "next_at": NSNull()]
            case .resume: ["state": "active", "reason": NSNull(), "next_at": row["ends_at"] as! Int - 3_600_000]
            case .renew: ["asks_renewal": false, "may_renew": false, "ends_at": row["ends_at"] as! Int + (row["length_ms"] as! Int)]
            case .letEnd: ["asks_renewal": false]
            case .end: ["state": "ended", "ended": ScheduleHost.ended, "next_at": NSNull(), "asks_renewal": false, "may_renew": false]
            }
            change(id, fields.merging(["rev": Int(rev) + 1]) { _, new in new })
            result = ["kind": "schedule", "schedule": rows.first { $0["schedule_id"] as? String == id }!]
        default: return refused("invalid_request")
        }
        return .family(family: "session", op: "host_work_result", json: Self.json(["type": "session", "data": ["v": 1, "op": "host_work_result",
            "id": "33333333-3333-4333-8333-333333333333", "re": request, "host": ["account_id": "acct-test-1", "atem_device_id": Self.id,
            "host_trust_gen": 1] as [String: Any], "channel_id": "channel", "attachment_gen": "44444444-4444-4444-8444-444444444444",
            "result": result] as [String: Any]]))
    }
}

/// What this Mac knows of its hosts' schedules, and what it tells its owner about them.
@MainActor
final class HostSchedulesTests: XCTestCase {
    private let suite = "host-schedules-\(UUID())"
    private var account: String? = "owner"
    private lazy var defaults = UserDefaults(suiteName: suite)!

    override func tearDown() async throws { defaults.removePersistentDomain(forName: suite) }

    private func store(_ host: ScheduleHost, isAway: @escaping () -> Bool = { false }) -> HostSchedules {
        HostSchedules(defaults: defaults, account: { self.account }, items: { $0 == ScheduleHost.id && !isAway() ? host.items : nil })
    }

    private func welcome(_ store: HostSchedules, _ host: ScheduleHost) async {
        host.items.onSchedule = { store.take($0, from: ScheduleHost.id) }
        await store.welcomed(ScheduleHost.id, host.items)
    }

    private func refusal(_ work: () async throws -> Void) async -> String? {
        do { try await work(); return nil } catch { return error.localizedDescription }
    }

    func testEachAgentHasItsOwnWithTheAskingOnesFirst() async {
        let other: [String: Any] = ["provider": "codex", "cwd_label": "Atem", "session": ["session_id": "ses-bbbbbbbbbbbb", "process_gen": ScheduleHost.process]]
        let none: [String: Any] = ["provider": "claude", "cwd_label": "Vox"]
        let id = ScheduleHost.made
        let host = ScheduleHost([ScheduleHost.row(id(1)), ScheduleHost.row(id(2), ["agent": other]),
            ScheduleHost.row(id(3), ["asks_renewal": true]), ScheduleHost.row(id(4), ["agent": none]),
            ScheduleHost.row(id(5), ["state": "paused", "reason": "sender removed", "next_at": NSNull()]),
            ScheduleHost.row(id(6), ["agent": none, "state": "ended", "ended": ScheduleHost.ended, "next_at": NSNull()])])
        let store = store(host)
        XCTAssertFalse(store.offers(ScheduleHost.id))
        await welcome(store, host)
        XCTAssertTrue(store.offers(ScheduleHost.id))
        XCTAssertEqual(host.sent, [.scheduleList], "once")
        func own(_ session: String) -> [String] { store.all(ScheduleHost.id, session: session).map(\.scheduleId) }
        XCTAssertEqual(own(ScheduleHost.session), [id(3), id(5), id(1)])
        XCTAssertEqual(own("ses-bbbbbbbbbbbb"), [id(2)])
        XCTAssertEqual(store.waiting(ScheduleHost.id).map(\.scheduleId), [id(4)], "an ended one waits for nothing")

        // Each change counts, and one that isn't listed any more is gone.
        host.change(id(3), ["asks_renewal": false])
        XCTAssertEqual(own(ScheduleHost.session), [id(5), id(1), id(3)])
        host.forget(id(1))
        host.connect()
        await welcome(store, host)
        XCTAssertEqual(own(ScheduleHost.session), [id(5), id(3)])

        // A host without them, or another account.
        await store.welcomed(ScheduleHost.id, nil)
        XCTAssertEqual([store.all(ScheduleHost.id).count, store.offers(ScheduleHost.id) ? 1 : 0], [0, 0])
        host.connect()
        await welcome(store, host)
        store.clear()
        XCTAssertEqual([store.all(ScheduleHost.id).count, store.offers(ScheduleHost.id) ? 1 : 0, store.notices.count], [0, 0, 0])
    }

    func testWhatComesForAnotherAccountIsDropped() async {
        let host = ScheduleHost([ScheduleHost.row()]), store = store(host)
        host.isSilent = true
        let reading = Task { await self.welcome(store, host) }
        while host.sent.isEmpty { await Task.yield() }
        store.clear()
        host.isSilent = false
        await reading.value
        XCTAssertEqual(store.all(ScheduleHost.id), [])
    }

    func testADecisionNamesWhatWasRead() async throws {
        let host = ScheduleHost([ScheduleHost.row()]), store = store(host), id = ScheduleHost.made(1)
        await welcome(store, host)
        let old = try XCTUnwrap(store.schedule(id, ScheduleHost.id))
        host.isSilent = true
        let pausing = Task { await store.act(.pause, on: old, ScheduleHost.id) }
        while host.sent.count < 2 { await Task.yield() }
        XCTAssertEqual(store.acting, [id])
        await store.act(.end, on: old, ScheduleHost.id)
        XCTAssertEqual(host.sent.count, 2, "one at a time")
        host.isSilent = false
        await pausing.value
        XCTAssertEqual(store.acting, [])
        XCTAssertEqual(store.schedule(id, ScheduleHost.id)?.stage, .paused)
        XCTAssertNil(store.failures[id])

        // Another device was quicker. It is read again, and the owner looks at it.
        await store.act(.end, on: old, ScheduleHost.id)
        XCTAssertEqual(store.failures[id], "This schedule has changed. Look at it again.")
        XCTAssertEqual(host.sent.last, .scheduleGet(id: id))
        XCTAssertEqual(store.schedule(id, ScheduleHost.id)?.rev, 2)
        await store.act(.resume, on: try XCTUnwrap(store.schedule(id, ScheduleHost.id)), ScheduleHost.id)
        XCTAssertNil(store.failures[id])
        XCTAssertEqual(store.schedule(id, ScheduleHost.id)?.stage, .active)

        // One the host doesn't have any more.
        host.forget(id)
        await store.act(.pause, on: try XCTUnwrap(store.schedule(id, ScheduleHost.id)), ScheduleHost.id)
        XCTAssertNil(store.schedule(id, ScheduleHost.id))
    }

    func testARefusedNewOneSaysWhy() async {
        let host = ScheduleHost(), store = store(host)
        await welcome(store, host)
        let new = ScheduleRequest.add(ScheduleSession(sessionId: ScheduleHost.session, processGen: ScheduleHost.process), text: "Run the tests.",
            run: 3_600_000, timing: ScheduleTiming(everyMs: 86_400_000, lengthMs: 30 * 86_400_000, firstAt: nil))
        for (code, words) in [("busy", "This host has 20 schedules. End one first."), ("forbidden", RemoteHostItems.failure(.refused("forbidden")).message),
            ("stale_target", RemoteHostItems.failure(.refused("stale_target")).message)] {
            host.refusal = code
            let said = await refusal { try await store.send(new, to: ScheduleHost.id) }
            XCTAssertEqual(said, words, code)
        }
        XCTAssertEqual(host.sent.count, 4, "nothing of it can be read again")
        let isAway = await refusal { try await store.send(new, to: "another-host") }
        XCTAssertEqual(isAway, ActivityFailure.notSent.localizedDescription)
    }

    func testADeletedOneStaysAway() async {
        let ended: [String: Any] = ["state": "ended", "ended": ScheduleHost.ended, "next_at": NSNull()], id = ScheduleHost.made(1)
        let host = ScheduleHost([ScheduleHost.row(id, ended)])
        var store = store(host)
        await welcome(store, host)
        store.hide(store.all(ScheduleHost.id)[0], ScheduleHost.id)
        XCTAssertEqual(store.all(ScheduleHost.id), [])
        store = self.store(host)
        host.connect()
        await welcome(store, host)
        XCTAssertEqual(store.all(ScheduleHost.id), [], "also after Astation starts again")
        account = "another"
        store.clear()
        host.connect()
        await welcome(store, host)
        XCTAssertEqual(store.all(ScheduleHost.id).count, 1, "it was deleted for the other account")

        // Forgotten once the host has forgotten it.
        account = "owner"
        XCTAssertNotEqual(defaults.data(forKey: "AstationSchedules.owner").map { String(decoding: $0, as: UTF8.self) }, "{}")
        store.clear()
        host.forget(id)
        host.connect()
        await welcome(store, host)
        XCTAssertEqual(defaults.data(forKey: "AstationSchedules.owner").map { String(decoding: $0, as: UTF8.self) }, "{}")
    }

    func testEachThingIsToldOnce() async {
        let id = ScheduleHost.made(1), host = ScheduleHost([ScheduleHost.row()])
        var store = store(host)
        await welcome(store, host)
        XCTAssertEqual(store.notices, [])
        func kinds() -> [ScheduleNotice.Kind] { store.notices.map(\.kind) }

        host.change(id, ["failures": 1])
        XCTAssertEqual(kinds(), [.failed])
        store.dismiss(store.notices[0])
        host.change(id, ["failures": 2])
        XCTAssertEqual(kinds(), [], "the same row of failures")
        host.change(id, ["failures": 0])
        host.change(id, ["failures": 1])
        XCTAssertEqual(kinds(), [.failed], "a new one")
        host.change(id, ["failures": 0])
        XCTAssertEqual(kinds(), [], "a run went well meanwhile")

        host.change(id, ["asks_renewal": true])
        host.change(id, ["state": "paused", "reason": "sender removed", "next_at": NSNull()])
        XCTAssertEqual(kinds(), [.renew, .orphaned])
        // Astation starts again, and the host is there again.
        store = self.store(host)
        host.connect()
        await welcome(store, host)
        XCTAssertEqual(kinds(), [])

        // Renewed elsewhere. It asks again before its new end.
        host.change(id, ["asks_renewal": false, "ends_at": ScheduleHost.ms(2027, 3, 2, 9), "state": "active", "reason": NSNull(),
            "next_at": ScheduleHost.ms(2027, 2, 1, 9)])
        host.change(id, ["asks_renewal": true])
        XCTAssertEqual(kinds(), [.renew])
        host.change(id, ["asks_renewal": false])
        XCTAssertEqual(kinds(), [], "answered on another device")
        host.change(id, ["asks_renewal": true])
        XCTAssertEqual(kinds(), [], "the same end")
    }

    func testTheNoticeStaysUntilItIsAnswered() throws {
        _ = NSApplication.shared
        let notifications = ApprovalNotifications(defaults: defaults, platform: nil, register: { _ in }, unregister: { _ in }, open: { _ in })
        var shown: [NSWindow] { NSApplication.shared.windows.filter { $0.identifier?.rawValue == "scheduleBanner" && $0.isVisible } }
        func update(_ notices: [ScheduleNotice]) { notifications.scheduleNoticesChanged(notices) { $0 } }
        let first = ScheduleNotice(.renew, ScheduleHost.info(), host: "genie"), second = ScheduleNotice(.failed, ScheduleHost.info(), host: "genie")
        update([])
        XCTAssertEqual(shown, [])
        update([first])
        let panel = try XCTUnwrap(shown.first)
        XCTAssertEqual(panel.frame.width, 368)
        update([first, second])
        XCTAssertEqual(shown, [panel], "the first one's")
        update([second])
        XCTAssertEqual(shown.count, 1)
        XCTAssertNotEqual(shown, [panel])
        update([])
        XCTAssertEqual(shown, [])
        notifications.setInAppEnabled(false)
        update([first])
        XCTAssertEqual(shown, [], "in-app alerts are off")
    }

    func testAConnectionOffersThemToADeviceThatControls() async throws {
        let f = try NativeChannelFixture()
        let context = AtemSessionContext(route: RemoteTerminalConnection(clientId: "local-host", connectionId: "connection-a"),
            account: "account-a", device: "host-a", pairingSession: "pairing-a")
        for (features, permissions, offered) in [(["host.schedules"], ["view", "control"], true), ([], ["view", "control"], false), (["host.schedules"], ["view"], false)] {
            var channel: AstationR9Connection!, atWelcome: Bool?
            channel = AstationR9Connection(context: context, current: { true }, write: { _, completion in completion(nil) },
                welcomed: { _ in atWelcome = channel.scheduleItems != nil }, receive: { _ in }, failed: { message, _ in XCTFail(message) },
                refreshMembership: { _ in }, generation: f.generation)
            try channel.start(identity: ClientIdentity(kind: .native, deviceId: "manager-a", keyId: "manager-a", grantJson: nil),
                log: f.log, signer: AstationChannelSigner(identity: f.identity, keyID: "manager-a", active: { true }, confirm: { true }))
            XCTAssertNil(channel.scheduleItems)
            channel.observe(.ready(WelcomeInfo(principal: "member:manager-a", clientKind: "native", permissions: permissions,
                revision: 9, features: features, accountId: "account-a", atemDeviceId: "host-a", hostTrustGen: 3,
                attachmentGen: "attachment", controllerSession: "controller", runtimeGen: "runtime",
                authorizationMsLeft: 1_000, serverTime: 1_792_400_000_000, head: f.log.head(),
                pendingRecovery: [], channelId: "channel", scopeJson: nil, verifier: verifierInventory(), displayName: nil, cred: nil, json: "{}")))
            XCTAssertEqual(atWelcome, offered)
            XCTAssertEqual(channel.scheduleItems?.onSchedule != nil, offered)
            channel.disconnect()
            XCTAssertNil(channel.scheduleItems)
        }
    }

    func testARunIsATaskOfItsSchedule() throws {
        let id = ScheduleHost.made(1)
        XCTAssertEqual(Menubar.ActivityEntry(AtemClient.ActivityEntry(seq: 1, id: "t1", kind: .task, groupId: nil, scheduleId: id,
            from: ActivityFrom(sender: "member:dev-phone", session: nil), to: .host(hostId: "genie", sessions: [ScheduleHost.session]), status: .working,
            reason: nil, n: 3, createdAt: 1, changedAt: 2)).schedule, id)
        // On the schedule's page it keeps a task's buttons.
        for (fields, decides) in [(["status": "paused", "reason": "failed", "answer": NSNull()], true), (["status": "completed"], false)] as [([String: Any], Bool)] {
            let schedule = ScheduleHost.info(id, ["last": ScheduleHost.run(1, fields)])
            let run = try XCTUnwrap(schedule.last), entry = Menubar.ActivityEntry(run, of: schedule, host: "genie")
            XCTAssertEqual([entry.id, entry.host, entry.schedule, entry.sessions.first], [run.taskId, "genie", id, ScheduleHost.session])
            XCTAssertEqual(entry.needsDecision, decides)
        }
    }

    func testWhatANoticeSays() {
        let now = ScheduleText(now: Date(timeIntervalSince1970: TimeInterval(ScheduleHost.ms(2027, 1, 28, 12)) / 1000), calendar: ScheduleHost.calendar)
        let schedule = ScheduleHost.info(ScheduleHost.made(1), ["text": "Check that last night’s tests passed. If one failed, find out why."])
        func says(_ kind: ScheduleNotice.Kind) -> [String] {
            let notice = ScheduleNotice(kind, schedule, host: "genie", text: now)
            return [notice.title, notice.text(host: "Genie")]
        }
        XCTAssertEqual(says(.renew), ["Renew this schedule?", "“Check that last night’s tests passed…” on Genie ends in 3 days."])
        XCTAssertEqual(says(.failed), ["A scheduled task failed", "“Check that last night’s tests passed…” on Genie."])
        XCTAssertEqual(says(.orphaned), ["Keep this schedule?",
            "“Check that last night’s tests passed…” on Genie is paused. The device that made it was removed."])
    }
}
