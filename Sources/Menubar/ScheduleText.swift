import AstationRemote
import AtemClient
import Foundation

/// How a schedule stands for its owner.
enum ScheduleStage: Equatable {
    case active
    case waits(ScheduleRunReason)
    case paused
    /// The device that made it was removed from the account.
    case orphaned
    /// It asks to be renewed, also while it is paused.
    case asks
    case ended

    /// It wants an answer from the owner.
    var isQuestion: Bool { self == .asks || self == .orphaned }
}

extension ScheduleInfo {
    var stage: ScheduleStage {
        switch state {
        case .ended: return .ended
        case _ where asksRenewal: return .asks
        case .paused(.byOwner): return .paused
        case .paused(.senderRemoved): return .orphaned
        case .active: return waits.map { .waits($0.reason) } ?? .active
        }
    }

    var isEnded: Bool { stage == .ended }

    /// When it ends, or ended.
    var end: UInt64 { if case .ended(let at, _) = state { at } else { endsAt } }

    /// Its text, which a list has only the start of.
    var shownText: String { ScheduleText.shown(text) }
}

/// A schedule's words, numbers and times, the same as on the phones.
struct ScheduleText {
    static let hour: UInt64 = 3_600_000, day = 24 * hour, week = 7 * day

    var now = Date()
    var calendar = Calendar.current

    // MARK: Lengths

    static func count(_ n: UInt64, _ name: String) -> String { "\(n) \(name)\(n == 1 ? "" : "s")" }

    /// "4 hours", "30 days"
    static func span(_ ms: UInt64) -> String {
        if ms % day == 0 { return count(ms / day, "day") }
        return ms % hour == 0 ? count(ms / hour, "hour") : count(max(ms / 60_000, 1), "minute")
    }

    /// "Every 4 hours", "Every day", "Every 2 weeks"
    static func interval(_ ms: UInt64) -> String {
        let span = ms % week == 0 ? count(ms / week, "week") : span(ms)
        return "Every " + (span.hasPrefix("1 ") ? String(span.dropFirst(2)) : span)
    }

    static func repeats(_ schedule: ScheduleInfo) -> String { "\(interval(schedule.everyMs)), \(span(schedule.runMs)) each" }

    static func renew(_ schedule: ScheduleInfo) -> String { "Renew for \(span(schedule.lengthMs))" }

    /// A run is due at the start and after each interval, as long as that is before the end.
    static func runs(every: UInt64, length: UInt64) -> UInt64 { (length + every - 1) / every }

    // MARK: Times

    static func date(_ ms: UInt64) -> Date { Date(timeIntervalSince1970: TimeInterval(ms) / 1000) }

    private var style: Date.FormatStyle { .init(locale: calendar.locale ?? .current, calendar: calendar, timeZone: calendar.timeZone) }

    func time(_ ms: UInt64) -> String { Self.date(ms).formatted(style.hour().minute()) }

    /// "Jan 31"
    func day(_ ms: UInt64) -> String { Self.date(ms).formatted(style.month(.abbreviated).day()) }

    /// "Jan 31, 9:00 AM"
    func moment(_ ms: UInt64) -> String { "\(day(ms)), \(time(ms))" }

    /// Calendar days from today: 1 for tomorrow.
    func days(until ms: UInt64) -> Int {
        calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: Self.date(ms))).day ?? 0
    }

    /// "1:00 PM" today, "Jan 3, 1:00 PM" on another day
    func short(_ ms: UInt64) -> String { days(until: ms) == 0 ? time(ms) : moment(ms) }

    /// "Today, 1:00 PM"
    func named(_ ms: UInt64) -> String {
        switch days(until: ms) {
        case 0: return "Today, " + time(ms)
        case 1: return "Tomorrow, " + time(ms)
        case -1: return "Yesterday, " + time(ms)
        default: return moment(ms)
        }
    }

    /// "Ends in 3 days"
    func ends(_ schedule: ScheduleInfo) -> String {
        let days = days(until: schedule.endsAt)
        return days > 1 ? "Ends in \(days) days" : days == 1 ? "Ends tomorrow" : "Ends today"
    }

    /// "Day 7 of 30". A renewed one counts on, to its new end.
    func day(of schedule: ScheduleInfo) -> String {
        let length = max((schedule.endsAt - min(schedule.startsAt, schedule.endsAt) + Self.day - 1) / Self.day, 1)
        let now = UInt64(max(self.now.timeIntervalSince1970, 0) * 1000)
        let gone = now > schedule.startsAt ? (now - schedule.startsAt) / Self.day : 0
        return "Day \(min(gone + 1, length)) of \(length)"
    }

    // MARK: On the card

    func pill(_ schedule: ScheduleInfo) -> String {
        switch schedule.stage {
        case .active, .waits: return Self.interval(schedule.everyMs)
        case .paused, .orphaned: return "Paused"
        case .asks: return ends(schedule)
        case .ended: return "Ended"
        }
    }

    /// "Next at 1:00 PM. Day 7 of 30"
    func when(_ schedule: ScheduleInfo) -> String {
        func at(_ word: String, _ ms: UInt64) -> String { word + (days(until: ms) == 0 ? " at " : " ") + short(ms) }
        switch schedule.stage {
        case .asks, .ended: return moment(schedule.end)
        case .paused, .orphaned: return "Ends " + day(schedule.endsAt)
        case .active where Self.date(schedule.startsAt) > now: return at("Starts", schedule.startsAt)
        case .active: return [schedule.nextAt.map { at("Next", $0) }, day(of: schedule)].compactMap { $0 }.joined(separator: ". ")
        case .waits: return "Waits. " + day(of: schedule)
        }
    }

    /// The line under its text.
    func line(_ schedule: ScheduleInfo) -> String? {
        switch schedule.stage {
        case .waits(let reason): return Self.waits(reason)
        case .orphaned: return Self.orphaned
        case .asks: return Self.soFar(schedule)
        case .active, .paused: return schedule.last.map(last)
        case .ended: return nil
        }
    }

    static let orphaned = "The device that made this schedule was removed. Keep it?"

    /// "9:03 AM: All 412 tests passed."
    func last(_ run: ScheduleRun) -> String {
        let answer = run.answer?.split(whereSeparator: \.isNewline).first { !$0.allSatisfy(\.isWhitespace) }
        return "\(short(run.at)): \(answer.map(String.init) ?? Self.status(run))"
    }

    /// As the Tasks tab says it: "Paused · failed"
    static func status(_ run: ScheduleRun) -> String { run.reason.map { "\(run.status.label) · \($0.text)" } ?? run.status.label }

    static func waits(_ reason: ScheduleRunReason) -> String {
        let why = waiting(reason)
        return "Waits: " + why.prefix(1).lowercased() + why.dropFirst() + "."
    }

    private static func waiting(_ reason: ScheduleRunReason) -> String {
        switch reason {
        case .noAgentRunning: return "No agent is running"
        case .agentNotReady: return "The agent isn’t ready"
        case .agentWorking: return "The agent is working"
        case .hostNotReady: return "The host isn’t ready"
        // Of a missed run only.
        case .runNotOver, .byOwner: return missed(reason)
        }
    }

    static func missed(_ reason: ScheduleRunReason) -> String {
        switch reason {
        case .noAgentRunning: return "No agent was running"
        case .agentNotReady: return "The agent wasn’t ready"
        case .agentWorking: return "The agent was working"
        case .hostNotReady: return "The host wasn’t ready"
        case .runNotOver: return "The earlier run wasn’t over"
        case .byOwner: return "It was paused or changed"
        }
    }

    /// "162 runs so far: 156 done, 2 failed, 4 missed."
    static func soFar(_ schedule: ScheduleInfo) -> String {
        "\(count(schedule.done + schedule.failed + schedule.missed, "run")) so far: \(counts(schedule))."
    }

    static func counts(_ schedule: ScheduleInfo) -> String { "\(schedule.done) done, \(schedule.failed) failed, \(schedule.missed) missed" }

    /// On the host's page.
    static func waitForAgents(_ count: Int) -> String {
        count == 1 ? "1 schedule waits for its agent" : "\(count) schedules wait for their agents"
    }

    // MARK: On its page

    /// "Claude in Vox on Genie"
    static func place(_ schedule: ScheduleInfo, host: String) -> String {
        "\(AgentAuthText.provider(schedule.agent.provider)) \(schedule.agent.cwdLabel.isEmpty ? "" : "in \(schedule.agent.cwdLabel) ")on \(host)"
    }

    /// `device` names the one that ended it: "this Mac", "Brent’s iPhone".
    func rows(_ schedule: ScheduleInfo, device: (String) -> String) -> [(name: String, value: String)] {
        let next: String?
        var end = moment(schedule.end)
        switch schedule.state {
        case .ended(_, let by):
            next = nil
            if case .member(let id) = by { end += ", on \(device(id))" }
        case .paused: next = "None while paused"
        case .active: next = schedule.waits.map { Self.waiting($0.reason) } ?? schedule.nextAt.map(named)
        }
        return [("Next run", next), ("Repeats", Self.repeats(schedule)), (schedule.isEnded ? "Ended" : "Ends", end),
            ("So far", Self.counts(schedule)), ("Last missed", schedule.lastMissed.map { "\(named($0.dueAt)). \(Self.missed($0.reason))" })]
            .compactMap { name, value in value.map { (name, $0) } }
    }

    // MARK: Cut texts

    /// The host cuts a schedule's text and an answer at 256 bytes, before a character that doesn't fit.
    static func shown(_ text: String) -> String { text.utf8.count > 252 ? text + "…" : text }

    /// How a notification names a schedule: “Check that last night’s tests passed…”
    static func quote(_ text: String) -> String {
        let words = shown(text).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        var start = words.firstRange(of: #/[.!?] /#).map { String(words[..<$0.lowerBound]) } ?? words
        if start.count > 60 {
            start = String(start.prefix(60))
            if let space = start.lastIndex(of: " ") { start = String(start[..<space]) }
        }
        return "“\(start)\(start == words || start.hasSuffix("…") ? "" : "…")”"
    }
}
