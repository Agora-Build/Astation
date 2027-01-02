import AtemClient
import Foundation

/// A host channel's messages and tasks (Atem's messages-and-tasks contract): pages of its activity list (section
/// 12), the changes it sends after one, a new task, a message, and a person's decisions on an item (sections 9 and
/// 10). An agent's requests for access and their answers go the same way (its credentials contract), and so do the
/// host's schedules (section 16).
///
/// All but the new task are the shared core's typed requests. The connection hands over only a result that answers
/// its request and closes the channel on any other, so a result is matched here by its `re`.
@MainActor
public final class RemoteHostItems {
    public typealias Answer<Value> = (Result<Value, RemoteHostReadError>) -> Void

    /// An entry `readAll` read, or an `activity_changed`: one that changed or was added, sent once an
    /// `activity_list` was answered here.
    public var onChanged: ((ActivityEntry) -> Void)?
    /// `readAll` reached the end of the list.
    public var onReadAll: (() -> Void)?
    /// A schedule as it is now, sent for each change once a `schedule_list` was answered here.
    public var onSchedule: ((ScheduleInfo) -> Void)?

    private enum Reader {
        case page(group: String?, Answer<ActivityPage>)
        case item(id: String, Answer<ItemInfo>)
        case requests(Answer<[CredRequest]>)
        case answered(request: String, Answer<CredAnswerOutcome>)
        case schedules(Answer<[ScheduleInfo]>)
        case schedule(id: String, Answer<(ScheduleInfo, ScheduleDetail?)>)

        func fail(_ error: RemoteHostReadError) {
            switch self {
            case .page(_, let answer): answer(.failure(error))
            case .item(_, let answer): answer(.failure(error))
            case .requests(let answer): answer(.failure(error))
            case .answered(_, let answer): answer(.failure(error))
            case .schedules(let answer): answer(.failure(error))
            case .schedule(_, let answer): answer(.failure(error))
            }
        }
    }

    /// Atem's limit on a task's text, in bytes.
    static let longestTask = 17 * 1024
    /// And on a message's.
    static let longestMessage = 16 * 1024
    /// Atem refuses a task that ends more than 24 h ahead by its host's clock, which may be a little behind this one.
    private static let longestDeadline: UInt64 = 86_340_000
    private static let patience: UInt64 = 15_000
    private struct NewTask {
        let id: String, wire: String, entry: ActivityEntry, expires: UInt64
    }
    /// The new tasks a host didn't answer, by where they went and their words. It may have one all the same, and it
    /// answers the same task again with its status: another task with the same words would run twice. They outlive the
    /// channel, which is often why there was no answer.
    private static var unanswered: [[String]: NewTask] = [:]
    private struct ScheduleChange: Hashable { let host: [String], request: ScheduleRequest }
    /// The same for schedules: a change the host didn't answer goes again under the same IDs, and counts once.
    private static var unansweredSchedules: [ScheduleChange: (schedule: String, request: String)] = [:]
    private var pending: [String: (sent: UInt64, reader: Reader)] = [:]
    private var isReadingAll = false
    /// The `seq` the list of every group was read up to.
    private var cursor: UInt64 = 0
    /// The channel's latest answered list was that one's last page, so the host sends every change since. After a
    /// group's page it sends only that group's.
    private var following = false
    private let host: RemoteWorkHost
    private let clock: () -> UInt64
    private let makeID: () -> String
    private let perform: (RemoteAgentOperation) throws -> String

    /// `perform` sends on the host's ready channel and returns the request's `id`, as `RemoteAgentChannel.perform`.
    public init(host: RemoteWorkHost,
                clock: @escaping () -> UInt64 = { UInt64(Date().timeIntervalSince1970 * 1000) },
                makeID: @escaping () -> String = { UUID().uuidString.lowercased() },
                perform: @escaping (RemoteAgentOperation) throws -> String) {
        self.host = host; self.clock = clock; self.makeID = makeID; self.perform = perform
    }

    /// `activity_list {group_id?, after}`: the entries after `after`, the `seq` of the last one read and 0 at
    /// first. A cursor beyond the host's last `seq` is refused `stale_target`.
    public func list(group: String?, after: UInt64, completion: @escaping Answer<ActivityPage>) {
        send(.activityList(group: group, after: after), .page(group: group, completion))
    }

    public func list(group: String?, after: UInt64) async throws -> ActivityPage {
        try await answer { list(group: group, after: after, completion: $0) }
    }

    /// Reads on in the list of every group, from where this channel last read it.
    public func readAll() {
        // A read on its way goes on to the end.
        guard !isReadingAll else { return }
        isReadingAll = true
        list(group: nil, after: cursor) { [weak self] answer in
            guard let self else { return }
            isReadingAll = false
            guard case .success(let page) = answer else { return }
            for entry in page.entries { onChanged?(entry) }
            if page.more { readAll() } else { onReadAll?() }
        }
    }

    /// `work_enqueue {task}`: a task for one running session, sent from this `device`. The host's answer means it
    /// has the task, and gives its status. The same words to the same session after no answer are the same task, until
    /// it expires.
    public func enqueue(session: String, process: String, prompt: String, deadline: UInt64, device: String,
                        completion: @escaping Answer<ActivityEntry>) {
        guard prompt.utf8.count <= Self.longestTask else { completion(.failure(.tooLarge)); return }
        let now = clock()
        Self.unanswered = Self.unanswered.filter { $0.value.expires > now }
        let key = [host.account_id, host.atem_device_id, String(host.host_trust_gen), session, process, prompt]
        guard let task = Self.unanswered.removeValue(forKey: key)
            ?? newTask(session: session, process: process, prompt: prompt, expires: now + min(deadline, Self.longestDeadline),
                device: device, now: now) else { completion(.failure(.unavailable)); return }
        send(.message(task.wire), id: task.id, .item(id: task.entry.id) { answer in
            switch answer {
            case .success, .failure(.refused): break
            case .failure: Self.unanswered[key] = task
            }
            completion(answer.map { item in
                var entry = task.entry
                (entry.status, entry.reason, entry.n) = (item.status, item.reason, item.n)
                return entry
            })
        })
    }

    private func newTask(session: String, process: String, prompt: String, expires: UInt64, device: String, now: UInt64) -> NewTask? {
        let id = makeID(), task = makeID()
        let target: [String: Any] = ["account_id": host.account_id, "atem_device_id": host.atem_device_id,
            "host_trust_gen": host.host_trust_gen]
        let data: [String: Any] = ["v": 1, "op": "work_enqueue", "id": id, "host": target,
            "task": ["task_id": task, "workflow_id": makeID(),
                "target": target.merging(["session_id": session, "process_gen": process]) { _, new in new },
                "expires_at": expires, "prompt": prompt, "context": [String]()] as [String: Any]]
        guard let bytes = try? JSONSerialization.data(withJSONObject: ["type": "session", "data": data]) else { return nil }
        let wire = String(decoding: bytes, as: UTF8.self)
        guard hostWorkRequestValid(messageJson: wire) else { return nil }
        let entry = ActivityEntry(seq: 0, id: task, kind: .task, groupId: nil, scheduleId: nil,
            from: ActivityFrom(sender: "member:" + device, session: nil),
            to: .host(hostId: host.atem_device_id, sessions: [session]), status: .sent, reason: nil, n: 0,
            createdAt: now, changedAt: now)
        return NewTask(id: id, wire: wire, entry: entry, expires: expires)
    }

    /// `work_resume {task_id, request_id}`: one more attempt at a task Paused with its turn over.
    public func resume(taskID: String, requestID: String, completion: @escaping Answer<ItemInfo>) {
        send(.workResume(task: taskID, request: requestID), .item(id: taskID, completion))
    }

    /// `work_done {task_id, request_id}`: a task Paused with its turn over is Completed as it stands.
    public func done(taskID: String, requestID: String, completion: @escaping Answer<ItemInfo>) {
        send(.workDone(task: taskID, request: requestID), .item(id: taskID, completion))
    }

    /// `work_cancel {task_id}`, with a task's ID or a message's.
    public func cancel(id: String, completion: @escaping Answer<ItemInfo>) {
        send(.workCancel(item: id), .item(id: id, completion))
    }

    /// The owner's Cancel, Resume (Try Again) or Mark Done on an item, by the request's name in the Flutter bridge.
    public func decide(_ request: String, id: String, completion: @escaping Answer<ItemInfo>) {
        switch request {
        case "cancel": cancel(id: id, completion: completion)
        case "resume": resume(taskID: id, requestID: makeID(), completion: completion)
        case "done": done(taskID: id, requestID: makeID(), completion: completion)
        default: completion(.failure(.unavailable))
        }
    }

    public func decide(_ request: String, id: String) async throws -> ItemInfo {
        try await answer { decide(request, id: id, completion: $0) }
    }

    /// `work_query {task_id}`: a task's status.
    public func query(taskID: String, completion: @escaping Answer<ItemInfo>) {
        send(.workQuery(task: taskID), .item(id: taskID, completion))
    }

    /// `message_query {message_id}`: a message with its words.
    public func message(id: String, completion: @escaping Answer<ItemInfo>) {
        send(.messageQuery(id: id), .item(id: id, completion))
    }

    /// `message_publish {message}`: a person's words to one running session, sent from this `device`.
    public func publish(_ text: String, session: String, process: String, device: String) async throws -> ItemInfo {
        guard text.utf8.count <= Self.longestMessage else { throw RemoteHostReadError.tooLarge }
        let id = makeID(), message = makeID(), now = clock()
        guard let target = try? itemTargetSession(accountId: host.account_id, atemDeviceId: host.atem_device_id,
                  hostTrustGen: host.host_trust_gen, sessionId: session, processGen: process),
              let to = try? JSONSerialization.jsonObject(with: Data(target.utf8)) else { throw RemoteHostReadError.unavailable }
        let data: [String: Any] = ["v": 1, "op": "message_publish", "id": id,
            "host": ["account_id": host.account_id, "atem_device_id": host.atem_device_id,
                "host_trust_gen": host.host_trust_gen] as [String: Any],
            "message": ["message_id": message, "workflow_id": makeID(), "sender": "member:" + device, "created_at": now,
                "expires_at": now + Self.longestDeadline, "target": to, "text": text, "context": [String]()] as [String: Any]]
        let bytes = try JSONSerialization.data(withJSONObject: ["type": "session", "data": data])
        let wire = String(decoding: bytes, as: UTF8.self)
        do { try itemRequestCheck(messageJson: wire) } catch { throw RemoteHostReadError.unavailable }
        return try await answer { send(.message(wire), id: id, .item(id: message, $0)) }
    }

    /// `cred_requests {}`: the agents' requests for access this host holds, the oldest first.
    public func credRequests() async throws -> [CredRequest] {
        try await answer { send(.credRequests, .requests($0)) }
    }

    /// `cred_answer {request_id, answer}`.
    public func answer(request: String, _ value: CredAnswer) async throws -> CredAnswerOutcome {
        try await answer { send(.credAnswer(request: request, answer: value), .answered(request: request, $0)) }
    }

    /// `schedule_list`: the host's schedules, in the order they were made. Nothing else brings them on this channel, so a
    /// host that doesn't answer is asked again.
    public func schedules() async throws -> [ScheduleInfo] {
        while true {
            do { return try await answer { send(.scheduleList, .schedules($0)) } } catch RemoteHostReadError.timedOut {}
        }
    }

    /// `schedule_get`: one with its whole text and its last runs, newest first.
    public func schedule(_ id: String) async throws -> (schedule: ScheduleInfo, detail: ScheduleDetail) {
        let (schedule, detail) = try await answer { send(.scheduleGet(id: id), .schedule(id: id, $0)) }
        guard let detail else { throw RemoteHostReadError.unavailable }
        return (schedule, detail)
    }

    /// `schedule_put` or `schedule_act`. Returns the schedule as it is then.
    public func send(_ request: ScheduleRequest) async throws -> ScheduleInfo {
        let change = ScheduleChange(host: [host.account_id, host.atem_device_id, String(host.host_trust_gen)], request: request)
        let schedule: String
        switch request {
        case .add: schedule = Self.unansweredSchedules[change]?.schedule ?? makeID()
        case .change(let id, _, _, _, _), .act(let id, _, _): schedule = id
        }
        let id = Self.unansweredSchedules[change]?.request ?? makeID()
        let operation: RemoteAgentOperation
        switch request {
        case .add(let session, let text, let run, let timing):
            operation = .schedulePut(id: schedule, request: id, rev: 0, text: text, run: run, timing: timing, session: session)
        case .change(_, let rev, let text, let run, let timing):
            operation = .schedulePut(id: schedule, request: id, rev: rev, text: text, run: run, timing: timing, session: nil)
        case .act(_, let rev, let act): operation = .scheduleAct(id: schedule, request: id, rev: rev, act: act)
        }
        do {
            let (now, _) = try await answer { send(operation, .schedule(id: schedule, $0)) }
            Self.unansweredSchedules[change] = nil
            return now
        } catch {
            if case .refused? = error as? RemoteHostReadError { Self.unansweredSchedules[change] = nil } else {
                Self.unansweredSchedules[change] = (schedule, id)
            }
            throw error
        }
    }

    private func answer<Value>(_ start: (@escaping Answer<Value>) -> Void) async throws -> Value {
        try await withCheckedThrowingContinuation { waiting in start { waiting.resume(with: $0) } }
    }

    /// An event of the channel. True when it was the answer to one of these requests, or an `activity_changed`.
    @discardableResult
    public func receive(_ event: ClientEvent) -> Bool {
        switch event {
        case .family("session", "activity_changed", let json):
            if let changed = try? activityChangedRead(messageJson: json) {
                if following { cursor = max(cursor, changed.entry.seq) }
                onChanged?(changed.entry)
            }
            return true
        case .family("session", "schedule_changed", let json):
            if let changed = try? scheduleChangedRead(messageJson: json) { onSchedule?(changed.schedule) }
            return true
        case .family("session", "host_work_result", let json):
            let root = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
            guard let re = (root?["data"] as? [String: Any])?["re"] as? String, let reader = pending[re]?.reader else { return false }
            guard let result = try? itemResultRead(messageJson: json).result else { return false }
            pending[re] = nil
            switch (reader, result) {
            case (.page(let group, let answer), .activity(let page)):
                if group == nil { (cursor, following) = (page.next, !page.more) } else { following = false }
                answer(.success(page))
                if group != nil { readAll() }
            case (.item(let id, let answer), .item(let item)) where item.id == id: answer(.success(item))
            case (.schedules(let answer), .schedules(let schedules)): answer(.success(schedules))
            case (.schedule(let id, let answer), .schedule(let schedule, let detail)) where schedule.scheduleId == id:
                answer(.success((schedule, detail)))
            default: reader.fail(.unavailable)
            }
            return true
        case .family("session", "cred_requests_result", let json):
            guard let result = try? credRequestsResultRead(messageJson: json),
                  case .requests(let answer)? = pending[result.re]?.reader else { return false }
            pending[result.re] = nil
            answer(.success(result.requests))
            return true
        case .family("session", "cred_answer_result", let json):
            guard let result = try? credAnswerResultRead(messageJson: json),
                  case .answered(let request, let answer)? = pending[result.re]?.reader else { return false }
            pending[result.re] = nil
            answer(result.requestId == request ? .success(result.outcome) : .failure(.unavailable))
            return true
        case .error(let code, let re?, _, _):
            guard let reader = pending.removeValue(forKey: re)?.reader else { return false }
            reader.fail(.refused(code))
            return true
        default: return false
        }
    }

    /// The host has yet to answer something.
    public var isWaiting: Bool { !pending.isEmpty }

    /// The channel closed: nothing more arrives on it.
    public func disconnected() {
        let readers = pending.values.map(\.reader)
        pending = [:]
        readers.forEach { $0.fail(.disconnected) }
    }

    /// Ends the requests the host hasn't answered in 15 s.
    public func tick() {
        let time = clock()
        for (id, exchange) in pending where time >= exchange.sent && time - exchange.sent >= Self.patience {
            pending[id] = nil
            exchange.reader.fail(.timedOut)
        }
    }

    /// `id` is a host-work message's own; the channel names the typed requests.
    private func send(_ operation: RemoteAgentOperation, id: String? = nil, _ reader: Reader) {
        guard let sent = try? perform(operation) else { reader.fail(.unavailable); return }
        pending[id ?? sent] = (clock(), reader)
    }
}

// MARK: Presentation

extension RemoteHostItems {
    /// A read or a decision that didn't go through, for the Flutter bridge. A refusal keeps the host's code:
    /// `stale_target` starts a read again from 0.
    public nonisolated static func failure(_ error: RemoteHostReadError) -> (code: String, message: String) {
        switch error {
        case .unavailable: return ("request_unavailable", "The request wasn’t sent. Try again.")
        case .disconnected, .timedOut: return ("request_unavailable", "The host didn’t answer. Try again.")
        case .refused(let code): return (code, "Atem refused the request (\(code)).")
        case .tooLarge: return ("too_large", "This task is too large. Shorten it and try again.")
        }
    }
}

extension ItemStatus {
    /// The eight, in the contract's order.
    public static let lifecycle: [ItemStatus] = [.sent, .relayed, .delivered, .consumed, .working, .paused, .completed, .cancelled]

    private var order: Int { Self.lifecycle.firstIndex(of: self) ?? 0 }

    /// Whether this status at `n` replaces `held` at `heldN`, of one item on one host. A reader keeps the highest
    /// `n`. At the same `n` the later status is a host's own record: Sent then Relayed before the target's first
    /// receipt, or a cancel. Nil when both are the same.
    public func replaces(_ held: ItemStatus, n: UInt64, heldN: UInt64) -> Bool? {
        if n != heldN { return itemReplaces(n: n, heldN: heldN) }
        return self == held ? nil : order > held.order
    }
}

extension ActivityEntry {
    /// The entry for the Flutter bridge: the status by its wire name and the reason's text, as the host gave them.
    /// `createdAt` is in milliseconds. An item for the people in Astation has no `host`, and only a schedule's run has a
    /// `schedule`.
    public var presentation: [String: Any] {
        var row: [String: Any] = ["id": id, "from": from.sender, "status": itemStatusInfo(status: status).name, "n": n,
            "createdAt": createdAt]
        switch kind {
        case .message: row["kind"] = "message"
        case .task: row["kind"] = "task"
        }
        if case .host(let host, _) = to { row["host"] = host }
        row["group"] = groupId
        row["reason"] = reason?.text
        row["schedule"] = scheduleId
        return row
    }
}

extension ActivityPage {
    /// The page for the Flutter bridge.
    public var presentation: [String: Any] { ["entries": entries.map(\.presentation), "next": next, "more": more] }
}
