import AtemClient
import Foundation

/// What a device asks of a host's schedules (Atem's messages-and-tasks contract, section 16.5).
public enum ScheduleRequest: Hashable, Sendable {
    /// A new one, for a running session.
    case add(ScheduleSession, text: String, run: UInt64, timing: ScheduleTiming)
    /// `rev` is the one last read. Without `timing` the times stay; with it the schedule starts anew.
    case change(String, rev: UInt64, text: String, run: UInt64, timing: ScheduleTiming?)
    case act(String, rev: UInt64, ScheduleAct)
}

/// A host's schedules as this device read them, in the order they were made.
public struct RemoteSchedules: Equatable {
    public private(set) var rows: [ScheduleInfo] = []

    public init() {}

    /// The host's answer to `schedule_list`: one it no longer names is gone.
    public mutating func read(_ all: [ScheduleInfo]) { rows = all }

    /// The state the host gives now, whatever its `rev`.
    public mutating func take(_ schedule: ScheduleInfo) {
        if let index = rows.firstIndex(where: { $0.scheduleId == schedule.scheduleId }) { rows[index] = schedule } else { rows.append(schedule) }
    }

    /// The host was asked for this one and doesn't know it.
    public mutating func drop(_ id: String) { rows.removeAll { $0.scheduleId == id } }
}

extension RemoteHostItems {
    /// Why a request about a schedule didn't go through, for the owner. After `stale_target` and `invalid_request` the
    /// schedule is read again, and after `forbidden` it is gone.
    public nonisolated static func scheduleFailure(_ error: RemoteHostReadError) -> (code: String, message: String) {
        switch error {
        case .refused("stale_target"): return ("stale_target", "This schedule has changed. Look at it again.")
        case .refused("invalid_request"): return ("invalid_request", "The host can’t do that now. Look at the schedule again.")
        case .refused("forbidden"): return ("forbidden", "This schedule is gone.")
        case .refused("busy"): return ("busy", "This host has \(scheduleLimits().schedules) schedules. End one first.")
        default: return failure(error)
        }
    }
}

extension ScheduleRunReason {
    /// Its name on the wire.
    public var name: String {
        switch self {
        case .noAgentRunning: return "no_agent_running"
        case .agentNotReady: return "agent_not_ready"
        case .agentWorking: return "agent_working"
        case .hostNotReady: return "host_not_ready"
        case .runNotOver: return "run_not_over"
        case .byOwner: return "by_owner"
        }
    }
}

// MARK: For the Flutter bridge. Times are in milliseconds.

extension ScheduleRun {
    public var presentation: [String: Any] {
        var row: [String: Any] = ["id": taskId, "dueAt": dueAt, "status": itemStatusInfo(status: status).name, "at": at]
        row["reason"] = reason?.text
        row["answer"] = answer
        return row
    }
}

extension ScheduleInfo {
    public var presentation: [String: Any] {
        var row: [String: Any] = ["id": scheduleId, "rev": rev, "sender": sender, "provider": agent.provider, "cwd": agent.cwdLabel,
            "text": text, "every": everyMs, "length": lengthMs, "run": runMs, "startsAt": startsAt, "endsAt": endsAt,
            "asksRenewal": asksRenewal, "mayRenew": mayRenew, "done": done, "failed": failed, "missed": missed, "failures": failures]
        switch state {
        case .active: row["state"] = "active"
        case .paused(.byOwner): row["state"] = "paused"
        case .paused(.senderRemoved): (row["state"], row["reason"]) = ("paused", "sender_removed")
        case .ended(let at, let by):
            (row["state"], row["endedAt"]) = ("ended", at)
            if case .member(let device) = by { row["endedBy"] = device }
        }
        row["session"] = agent.session?.sessionId
        row["nextAt"] = nextAt
        row["last"] = last?.presentation
        func due(_ run: ScheduleDueRun) -> [String: Any] { ["dueAt": run.dueAt, "reason": run.reason.name] }
        row["waits"] = waits.map(due)
        row["lastMissed"] = lastMissed.map(due)
        return row
    }
}

extension ScheduleDetail {
    public var presentation: [String: Any] { ["text": text, "runs": runs.map(\.presentation)] }
}
