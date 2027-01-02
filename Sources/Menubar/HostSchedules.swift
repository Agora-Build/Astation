import AstationRemote
import AtemClient
import Foundation

/// What the owner is told about a schedule while its page isn't open.
struct ScheduleNotice: Equatable, Identifiable {
    enum Kind: String { case renew, failed, orphaned }

    let kind: Kind
    let schedule: String
    let host: String
    /// Without the host's name, which may not be known yet.
    private let words: String
    private let end: String

    init(_ kind: Kind, _ schedule: ScheduleInfo, host: String, text: ScheduleText = ScheduleText()) {
        (self.kind, self.schedule, self.host, words) = (kind, schedule.scheduleId, host, ScheduleText.quote(schedule.text))
        let ends = text.ends(schedule)
        end = ends.prefix(1).lowercased() + ends.dropFirst()
    }

    var id: String { schedule + " " + kind.rawValue }

    var title: String {
        switch kind {
        case .renew: return "Renew this schedule?"
        case .failed: return "A scheduled task failed"
        case .orphaned: return "Keep this schedule?"
        }
    }

    func text(host name: String) -> String {
        switch kind {
        case .renew: return "\(words) on \(name) \(end)."
        case .failed: return "\(words) on \(name)."
        case .orphaned: return "\(words) on \(name) is paused. The device that made it was removed."
        }
    }
}

/// Why a request about a schedule didn't go through.
struct ScheduleFailure: LocalizedError, Equatable {
    let errorDescription: String?
    /// The schedule isn't as this Mac knew it, and was read again.
    let isStale: Bool

    init(_ error: RemoteHostReadError, isNew: Bool = false) {
        isStale = !isNew && [.refused("stale_target"), .refused("invalid_request")].contains(error)
        // The other refusals speak of a schedule that is there.
        let isOther = isNew && error != .refused("busy")
        errorDescription = (isOther ? RemoteHostItems.failure(error) : RemoteHostItems.scheduleFailure(error)).message
    }
}

/// The schedules of each host, by the host's ID: as its channel gave them last, also while it is away.
@MainActor
final class HostSchedules: ObservableObject {
    /// What this Mac remembers of a schedule while its host lists it.
    private struct Kept: Codable, Equatable {
        let host: String
        /// The end the owner was asked about.
        var asked: UInt64?
        var failed = false
        var orphaned = false
        /// "Delete" on an ended one. There is no request for it.
        var isHidden = false
    }

    private var hosts: [String: RemoteSchedules] = [:]
    /// The hosts that had schedules when this Mac was last welcome there.
    private var offering: Set<String> = []
    /// The whole text and the last runs of those a page read.
    private(set) var details: [String: ScheduleDetail] = [:]
    /// Those with a decision on its way.
    private(set) var acting: Set<String> = []
    /// Why the last decision on one didn't go through.
    private(set) var failures: [String: String] = [:]
    /// What the owner was not told yet, or hasn't looked at. Each is told once, and goes once it is answered anywhere.
    @Published private(set) var notices: [ScheduleNotice] = []
    /// A host's ready channel, for the requests; nil while this Mac has none.
    var items: (_ host: String) -> RemoteHostItems?
    private let defaults: UserDefaults
    private let account: () -> String?
    private var kept: (account: String?, schedules: [String: Kept])?
    private var epoch = UUID()

    init(defaults: UserDefaults, account: @escaping () -> String?, items: @escaping (_ host: String) -> RemoteHostItems?) {
        (self.defaults, self.account, self.items) = (defaults, account, items)
    }

    // MARK: Reading

    /// In the host's order, without the deleted ones.
    func all(_ host: String) -> [ScheduleInfo] {
        let kept = keptSchedules
        return (hosts[host]?.rows ?? []).filter { $0.state != .ended || kept[$0.scheduleId]?.isHidden != true }
    }

    /// An agent's, those with a question first.
    func all(_ host: String, session: String) -> [ScheduleInfo] {
        let own = all(host).filter { $0.agent.session?.sessionId == session }
        return own.filter(\.stage.isQuestion) + own.filter { !$0.stage.isQuestion }
    }

    /// Those whose agent isn't there.
    func waiting(_ host: String) -> [ScheduleInfo] { all(host).filter { $0.state != .ended && $0.agent.session == nil } }

    func schedule(_ id: String, _ host: String) -> ScheduleInfo? { hosts[host]?.rows.first { $0.scheduleId == id } }

    func offers(_ host: String) -> Bool { offering.contains(host) }

    /// A host welcomed this Mac. Without `items` it has no schedules for this Mac.
    func welcomed(_ host: String, _ items: RemoteHostItems?) async {
        objectWillChange.send()
        guard let items else {
            offering.remove(host)
            hosts[host] = nil
            notices.removeAll { $0.host == host }
            return
        }
        offering.insert(host)
        let epoch = epoch
        guard let all = try? await items.schedules(), epoch == self.epoch else { return }
        objectWillChange.send()
        hosts[host, default: RemoteSchedules()].read(all)
        let ids = Set(all.map(\.scheduleId))
        keep { $0 = $0.filter { $1.host != host || ids.contains($0) } }
        notices.removeAll { $0.host == host && !ids.contains($0.schedule) }
        all.forEach { tell($0, host) }
    }

    /// As the host has it now.
    func take(_ schedule: ScheduleInfo, from host: String) {
        objectWillChange.send()
        hosts[host, default: RemoteSchedules()].take(schedule)
        tell(schedule, host)
    }

    private func drop(_ id: String, _ host: String) {
        objectWillChange.send()
        hosts[host]?.drop(id)
        keep { $0[id] = nil }
        notices.removeAll { $0.schedule == id }
    }

    /// One with its whole text and its last runs.
    @discardableResult
    func read(_ id: String, _ host: String) async throws -> ScheduleDetail {
        guard let items = items(host) else { throw ActivityFailure.notSent }
        let epoch = epoch
        do {
            let (schedule, detail) = try await items.schedule(id)
            guard epoch == self.epoch else { throw CancellationError() }
            details[id] = detail
            take(schedule, from: host)
            return detail
        } catch let error as RemoteHostReadError {
            if error == .refused("forbidden"), epoch == self.epoch { drop(id, host) }
            throw ScheduleFailure(error)
        }
    }

    // MARK: Changing

    func send(_ request: ScheduleRequest, to host: String) async throws {
        guard let items = items(host) else { throw ActivityFailure.notSent }
        let epoch = epoch, id: String?
        switch request {
        case .add: id = nil
        case .change(let schedule, _, _, _, _), .act(let schedule, _, _): id = schedule
        }
        do {
            let now = try await items.send(request)
            if epoch == self.epoch { take(now, from: host) }
        } catch let error as RemoteHostReadError {
            let failure = ScheduleFailure(error, isNew: id == nil)
            if let id, epoch == self.epoch {
                if failure.isStale { _ = try? await read(id, host) } else if error == .refused("forbidden") { drop(id, host) }
            }
            throw failure
        }
    }

    func act(_ act: ScheduleAct, on schedule: ScheduleInfo, _ host: String) async {
        let id = schedule.scheduleId, epoch = epoch
        guard !acting.contains(id) else { return }
        objectWillChange.send()
        acting.insert(id)
        failures[id] = nil
        var failure: String?
        do { try await send(.act(id, rev: schedule.rev, act), to: host) } catch { failure = error.localizedDescription }
        guard epoch == self.epoch else { return }
        objectWillChange.send()
        acting.remove(id)
        failures[id] = failure
    }

    /// "Delete": an ended one isn't shown on this Mac any more.
    func hide(_ schedule: ScheduleInfo, _ host: String) {
        objectWillChange.send()
        keep { $0[schedule.scheduleId, default: Kept(host: host)].isHidden = true }
        notices.removeAll { $0.schedule == schedule.scheduleId }
    }

    /// Signed out, or another account: nothing read so far is this one's.
    func clear() {
        objectWillChange.send()
        epoch = UUID()
        (hosts, offering, details, acting, failures, kept) = ([:], [], [:], [], [:], nil)
        if !notices.isEmpty { notices = [] }
    }

    // MARK: Telling

    private func tell(_ schedule: ScheduleInfo, _ host: String) {
        let id = schedule.scheduleId, isOrphaned = schedule.state == .paused(reason: .senderRemoved)
        var kept = keptSchedules[id] ?? Kept(host: host)
        guard !kept.isHidden else { return }
        var new: [ScheduleNotice.Kind] = []
        if schedule.asksRenewal, kept.asked != schedule.endsAt {
            kept.asked = schedule.endsAt
            new.append(.renew)
        }
        if schedule.failures > 0, !kept.failed { new.append(.failed) }
        if isOrphaned, !kept.orphaned { new.append(.orphaned) }
        (kept.failed, kept.orphaned) = (schedule.failures > 0, isOrphaned)
        keep { $0[id] = kept == Kept(host: host) ? nil : kept }

        func isOver(_ notice: ScheduleNotice) -> Bool {
            switch notice.kind {
            case .renew: return !schedule.asksRenewal
            case .failed: return schedule.failures == 0
            case .orphaned: return !isOrphaned
            }
        }
        let open = notices.filter { $0.schedule != id || !isOver($0) } + new.map { ScheduleNotice($0, schedule, host: host) }
        if open != notices { notices = open }
    }

    /// The owner saw it.
    func dismiss(_ notice: ScheduleNotice) { notices.removeAll { $0.id == notice.id } }

    /// The owner opened its page.
    func opened(_ id: String) { if notices.contains(where: { $0.schedule == id }) { notices.removeAll { $0.schedule == id } } }

    // MARK: On this Mac

    private static func key(_ account: String) -> String { "AstationSchedules." + account }

    private var keptSchedules: [String: Kept] {
        let account = account()
        if let kept, kept.account == account { return kept.schedules }
        let saved = account.flatMap { defaults.data(forKey: Self.key($0)) }.flatMap { try? JSONDecoder().decode([String: Kept].self, from: $0) } ?? [:]
        kept = (account, saved)
        return saved
    }

    private func keep(_ change: (inout [String: Kept]) -> Void) {
        let before = keptSchedules
        var schedules = before
        change(&schedules)
        guard schedules != before else { return }
        kept?.schedules = schedules
        if let account = kept?.account { defaults.set(try? JSONEncoder().encode(schedules), forKey: Self.key(account)) }
    }
}
