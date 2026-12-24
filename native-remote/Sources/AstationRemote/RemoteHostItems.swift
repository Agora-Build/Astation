import AtemClient
import Foundation

/// A host channel's messages and tasks (Atem's messages-and-tasks contract): pages of its activity list (section
/// 12), the changes it sends after one, and a person's decisions on an item (sections 9 and 10).
///
/// `activity_list`, `work_resume` and `work_done` are the shared core's typed requests. The connection hands over
/// only a result that answers its request and closes the channel on any other, so a result is matched here by
/// its `re`.
@MainActor
public final class RemoteHostItems {
    public typealias Answer<Value> = (Result<Value, RemoteHostRouteError>) -> Void

    /// `activity_changed`: an entry that changed or was added, sent once an `activity_list` was answered here.
    public var onChanged: ((ActivityEntry) -> Void)?

    private enum Reader {
        case page(Answer<ActivityPage>)
        case item(id: String, Answer<ItemInfo>)

        func fail(_ error: RemoteHostRouteError) {
            switch self {
            case .page(let answer): answer(.failure(error))
            case .item(_, let answer): answer(.failure(error))
            }
        }
    }

    private static let patience: UInt64 = 15_000
    private var pending: [String: (sent: UInt64, reader: Reader)] = [:]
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

    /// `activity_list {project_id?, after}`: the entries after `after`, the `seq` of the last one read and 0 at
    /// first. A cursor beyond the host's last `seq` is refused `stale_target`.
    public func list(project: String?, after: UInt64, completion: @escaping Answer<ActivityPage>) {
        send(.activityList(project: project, after: after), .page(completion))
    }

    /// `work_resume {task_id, request_id}`: one more attempt at a task Paused with its turn over.
    public func resume(taskID: String, requestID: String, completion: @escaping Answer<ItemInfo>) {
        send(.workResume(task: taskID, request: requestID), .item(id: taskID, completion))
    }

    /// `work_done {task_id, request_id}`: a task Paused with its turn over is Completed as it stands.
    public func done(taskID: String, requestID: String, completion: @escaping Answer<ItemInfo>) {
        send(.workDone(task: taskID, request: requestID), .item(id: taskID, completion))
    }

    /// `work_cancel {task_id}`, with a task's ID or a message's. The shared core has no typed request for it, so
    /// it goes as a host-work message, which the connection checks before sealing it.
    public func cancel(id: String, completion: @escaping Answer<ItemInfo>) {
        let request = makeID()
        let data: [String: Any] = ["v": 1, "op": "work_cancel", "id": request, "task_id": id,
            "host": ["account_id": host.account_id, "atem_device_id": host.atem_device_id, "host_trust_gen": host.host_trust_gen]]
        guard let bytes = try? JSONSerialization.data(withJSONObject: ["type": "session", "data": data]) else {
            completion(.failure(.unavailable)); return
        }
        send(.message(String(decoding: bytes, as: UTF8.self)), id: request, .item(id: id, completion))
    }

    /// An event of the channel. True when it was the answer to one of these requests, or an `activity_changed`.
    @discardableResult
    public func receive(_ event: ClientEvent) -> Bool {
        switch event {
        case .family("session", "activity_changed", let json):
            if let changed = try? activityChangedRead(messageJson: json) { onChanged?(changed.entry) }
            return true
        case .family("session", "host_work_result", let json):
            guard let message = try? itemResultRead(messageJson: json),
                  let reader = pending.removeValue(forKey: message.re)?.reader else { return false }
            switch (reader, message.result) {
            case (.page(let answer), .activity(let page)): answer(.success(page))
            case (.item(let id, let answer), .item(let item)) where item.id == id: answer(.success(item))
            default: reader.fail(.unavailable)
            }
            return true
        case .error(let code, let re?, _, _):
            guard let reader = pending.removeValue(forKey: re)?.reader else { return false }
            reader.fail(.refused(code))
            return true
        default: return false
        }
    }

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

    private func send(_ operation: RemoteAgentOperation, id: String? = nil, _ reader: Reader) {
        guard let sent = try? perform(operation) else { reader.fail(.unavailable); return }
        pending[id ?? sent] = (clock(), reader)
    }
}

// MARK: Presentation

extension RemoteHostItems {
    /// A read or a decision that didn't go through, for the Flutter bridge. A refusal keeps the host's code:
    /// `stale_target` starts a read again from 0.
    public nonisolated static func failure(_ error: RemoteHostRouteError) -> (code: String, message: String) {
        switch error {
        case .unavailable: return ("request_unavailable", "The request wasn’t sent. Try again.")
        case .disconnected, .timedOut: return ("request_unavailable", "The host didn’t answer. Try again.")
        case .refused(let code): return (code, "Atem refused the request (\(code)).")
        }
    }
}

extension ActivityEntry {
    /// The entry for the Flutter bridge: the status by its wire name and the reason's text, as the host gave them.
    /// `createdAt` is in milliseconds. An item for the people in Astation has no `host`.
    public var presentation: [String: Any] {
        var row: [String: Any] = ["id": id, "from": from.sender, "status": itemStatusInfo(status: status).name, "n": n,
            "createdAt": createdAt]
        switch kind {
        case .message: row["kind"] = "message"
        case .task: row["kind"] = "task"
        }
        if case .host(let host, _) = to { row["host"] = host }
        row["project"] = projectId
        row["reason"] = reason?.text
        return row
    }
}

extension ActivityPage {
    /// The page for the Flutter bridge.
    public var presentation: [String: Any] { ["entries": entries.map(\.presentation), "next": next, "more": more] }
}
