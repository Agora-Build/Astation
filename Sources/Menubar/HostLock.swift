import AstationRemote
import Foundation

/// A session a host is unlocked for, or one that asks to be.
struct HostLockSession: Equatable, Identifiable {
    let id: String
    /// Its agent and workspace: "Claude Code in Astation".
    let name: String
    /// Its project's name, when it has one.
    var project: String?
}

/// A host's lock, as its `cred` report states it.
struct HostLockState: Equatable {
    enum State: String {
        case locked, unlocked
        /// Locked, except for the sessions in `sessions`.
        case session
    }

    enum Cause: String {
        case start, command, manager, removed, grant
        case sessionEnd = "session_end"
    }

    var state: State
    /// When the state began, on the host's clock.
    var since: Date
    var cause: Cause
    /// The manager device whose lock statement or grant caused it.
    var by: String?
    var sessions: [HostLockSession] = []
    /// The counter of the newest lock statement the host applied, or 0.
    var counter: UInt64 = 0
}

/// What `atem-host-lock-v1` carries: the lock by hand and the automatic-unlock switch, in one statement per host.
struct HostLockStatement: Equatable {
    var counter: UInt64
    var locked: Bool
    var auto: Bool
    var time: Date
}

/// An unlock a host has open that waits for the owner.
struct HostUnlockRequest: Equatable, Identifiable {
    /// The request's `ask.by`.
    enum By: Equatable {
        /// The host, by itself after it started, with why Astation didn't answer by itself.
        case auto(Change)
        /// `atem cred unlock` in a terminal, or Unlock Host on another device.
        case person
        /// A session that needs a credential.
        case session(HostLockSession)
    }

    /// The condition of an automatic unlock that failed.
    enum Change: String {
        /// The host's link comes from another network than at its last unlock.
        case network
        /// Another link claims to be this host.
        case copy
        /// Its machine proof is missing or doesn't verify.
        case machine
        /// The key copy is older than 7 days, so a stale-key confirmation is due.
        case oldKey
        /// A condition that couldn't be checked.
        case unchecked

        /// The sheet's "What changed".
        var text: String {
            switch self {
            case .network: return "A different network"
            case .copy: return "Another machine says it is this host"
            case .machine: return "A different machine"
            case .oldKey: return "Its key copy is more than 7 days old"
            case .unchecked: return "Astation couldn’t check"
            }
        }

        /// What the bar says of it.
        var sentence: String {
            let lead: String
            switch self {
            case .network: lead = "It restarted on a different network"
            case .copy: lead = "Another machine says it is this host"
            case .machine: lead = "It restarted on a different machine"
            case .oldKey: lead = "Its key copy is more than 7 days old"
            case .unchecked: lead = "It restarted and what changed couldn’t be checked"
            }
            return lead + ", so Astation didn’t unlock it by itself."
        }
    }

    let id: String
    let by: By
    /// The asker's reason, when it gave one.
    var why: String?

    /// The sheet's "Asked by".
    var askedBy: String {
        switch by {
        case .auto: return "Atem on this host, after a restart"
        case .person: return "Someone in a terminal on this host"
        case .session(let session): return session.name + (session.project.map { ", project \($0)" } ?? "")
        }
    }

    /// What the bar says of it.
    var asks: String {
        switch by {
        case .auto(let change): return change.sentence
        case .person, .session: return askedBy + " asks."
        }
    }
}

/// What a host's page reads of its lock.
struct HostLock: Equatable {
    /// nil until the host has reported one to this Mac.
    var state: HostLockState?
    /// The newest lock statement Station holds. nil when the host has none.
    var statement: HostLockStatement?
    /// The unlock that waits for the owner.
    var request: HostUnlockRequest?
    /// Station says another link claims to be this host.
    var copied = false

    /// nil while nothing says. A host that asks to be unlocked is locked.
    var isLocked: Bool? {
        if let state { return state.state != .unlocked }
        return request == nil ? nil : true
    }

    /// Automatic unlock is on until a statement switches it off.
    var automatic: Bool { statement?.auto ?? true }
}

/// How a host's lock is read and changed. Unlocking, and turning Unlock Automatically on, are confirmed with one
/// Touch ID that shows `reason`, and one the owner doesn't confirm throws `CancellationError`. The rest need none: a
/// manager signs `locked` set, or `auto` clear, with no confirmation.
struct HostLockStore {
    /// The host's own report, its newest lock statement and the unlock that waits for the owner.
    var read: (_ host: String) async throws -> HostLock
    /// Lock Host. An offline host locks when it is back.
    var lock: (_ host: String) async throws -> Void
    /// For the whole host until it is locked, or for `session` alone: the one that asks.
    var unlock: (_ host: String, _ session: String?, _ reason: String) async throws -> Void
    /// The request ends, and the host stays locked.
    var deny: (_ host: String, _ request: HostUnlockRequest) async throws -> Void
    /// End Now: the host stops serving the sessions it was unlocked for.
    var endSessions: (_ host: String) async throws -> Void
    /// Unlock Automatically. Turning it off asks Touch ID only over a statement of a manager since removed.
    var setAutomatic: (_ host: String, _ on: Bool, _ reason: String) async throws -> Void
}

/// How the lock's times read: "at 21:12" today, else "on Dec 21".
struct HostLockTimes {
    var now = Date()
    var calendar = Calendar.current
    var locale = Locale.current

    func when(_ date: Date) -> String {
        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        return calendar.isDate(date, inSameDayAs: now) ? "at " + date.formatted(style.hour().minute())
            : "on " + date.formatted(style.month(.abbreviated).day())
    }
}

/// "Locked" or "Unlocked", beside a host's connection status.
struct HostLockBadge: Equatable {
    let word: String
    let locked: Bool
    /// What hovering it says.
    let help: String
}

/// The bar above a locked host's agents.
struct HostLockBar: Equatable {
    enum Action: String {
        case review = "Review Request…", endNow = "End Now", unlock = "Unlock…"
    }

    let title: String
    let text: String
    let hint: String
    /// The last is the default button.
    let actions: [Action]
}

/// The sheet a host's menu or bar asks for.
enum HostLockSheet: Equatable, Identifiable {
    case lock(ProjectHost)
    case request(ProjectHost)

    var id: String {
        switch self {
        case .lock(let host): return "lock \(host.id)"
        case .request(let host): return "request \(host.id)"
        }
    }
}

enum HostLockPage {
    static let lockButton = "Lock Host"
    static let lockText = "Its keys are cleared from memory. Agents there can’t use credentials, and memory doesn’t sync, "
        + "until you unlock it here, on a phone, or with atem cred unlock. Astation won’t unlock it by itself."
    static let didDeny = "Denied. It stays locked"

    /// None for an offline host, or while nothing says whether it is locked.
    static func badge(_ lock: HostLock?, host: ProjectHost, times: HostLockTimes = HostLockTimes()) -> HostLockBadge? {
        guard host.status != .offline, let lock, let locked = lock.isLocked else { return nil }
        guard !locked, let state = lock.state else {
            return HostLockBadge(word: "Locked", locked: true, help: "Agents here can’t use credentials")
        }
        return HostLockBadge(word: "Unlocked", locked: false,
            help: "Agents here can use their credentials. Unlocked \(times.when(state.since))")
    }

    /// The host list's line: "Connected · Locked".
    static func status(_ lock: HostLock?, host: ProjectHost) -> String {
        [host.status?.label, badge(lock, host: host)?.word].compactMap { $0 }.joined(separator: " · ")
    }

    /// nil while the host isn't locked. `denied`: the owner denied its last request here.
    static func bar(_ lock: HostLock?, host: ProjectHost, denied: Bool = false) -> HostLockBar? {
        guard let lock, lock.isLocked == true else { return nil }
        let served = lock.state?.state == .session ? ProjectPage.names(lock.state?.sessions.map(\.name) ?? []) : nil
        let hint = (served == nil ? "Agents" : "Other agents") + " there can’t use credentials, and memory doesn’t sync."
        if let request = lock.request {
            return HostLockBar(title: "Unlock \(host.name)?", text: request.asks, hint: hint, actions: [.review])
        }
        if let served {
            return HostLockBar(title: "\(host.name) is locked, except for \(served)", text: "That ends when the agent stops.",
                hint: hint, actions: [.endNow, .unlock])
        }
        let stays = "it stays locked until you unlock it."
        let why: String
        switch (denied, lock.state?.cause) {
        case (true, _): why = "You denied the request, so " + stays
        case _ where lock.copied: why = HostUnlockRequest.Change.copy.text + ", so " + stays
        case (_, .manager?): why = "You locked it, so " + stays
        case (_, .command?): why = "It was locked with atem cred lock, so " + stays
        default: why = "It stays locked until you unlock it."
        }
        return HostLockBar(title: "\(host.name) is locked", text: why, hint: hint, actions: [.unlock])
    }

    /// The sheet's "Locked": how and when. nil unless the whole host is locked.
    static func since(_ state: HostLockState?, times: HostLockTimes) -> String? {
        guard let state, state.state == .locked else { return nil }
        let when = times.when(state.since)
        switch state.cause {
        case .start: return "When it restarted \(when)"
        case .manager: return "By you \(when)"
        case .command: return "With atem cred lock \(when)"
        case .sessionEnd, .removed, .grant: return when.prefix(1).uppercased() + when.dropFirst()
        }
    }

    /// The host page's line for the latest change, as the host reports it. `device` names a manager device. A report
    /// says who unlocked the host, and not whether Astation did it by itself.
    static func change(_ lock: HostLock?, times: HostLockTimes = HostLockTimes(), device: (String) -> String) -> String? {
        guard let state = lock?.state else { return nil }
        let when = times.when(state.since), on = state.by.map { ", on \(device($0))" } ?? ""
        switch (state.state, state.cause) {
        case (.unlocked, _): return "Unlocked \(when)\(on)"
        case (.session, _): return "Unlocked for \(ProjectPage.names(state.sessions.map(\.name))) \(when)\(on)"
        case (_, .start): return "Locked \(when), when it restarted"
        case (_, .command): return "Locked \(when) with atem cred lock"
        case (_, .manager) where lock?.copied == true:
            return "Locked \(when) by Astation, because another machine says it is this host"
        case (_, .manager): return "Locked \(when) by you\(on)"
        case (_, .sessionEnd): return "Locked \(when), when the agent it was unlocked for stopped"
        case (_, .removed), (_, .grant): return "Locked \(when)"
        }
    }

    static func lockTitle(_ host: ProjectHost) -> String { "Lock \(host.name)?" }

    static func lockNote(_ host: ProjectHost) -> String {
        "Agents signed in on the host itself keep running, and so do messages between hosts."
            + (host.status == .offline ? " It’s offline now, so it locks when it’s back." : "")
    }

    /// What Touch ID shows for an unlock.
    static func unlockReason(_ host: ProjectHost, for session: HostLockSession? = nil) -> String {
        "unlock \(host.name)" + (session.map { " for \($0.name)" } ?? "")
    }

    /// What Touch ID shows for Unlock Automatically.
    static func automaticReason(_ host: ProjectHost, _ on: Bool) -> String {
        "\(on ? "unlock" : "stop unlocking") \(host.name) by itself after a restart"
    }

    static func didLock(_ host: ProjectHost) -> String {
        host.status == .offline ? "\(host.name) locks when it’s back online" : "\(host.name) locked"
    }

    static func didUnlock(_ host: ProjectHost, for session: HostLockSession? = nil) -> String {
        "\(host.name) unlocked" + (session.map { " for \($0.name)" } ?? "")
    }

    static func didEnd(_ host: ProjectHost) -> String { "\(host.name) is locked for every agent" }

    static func didSetAutomatic(_ host: ProjectHost, _ on: Bool) -> String {
        on ? "Astation unlocks \(host.name) by itself after a restart" : "\(host.name) asks you after every restart"
    }
}

/// "Unlock Truck?": who asks, why, since when it is locked and what changed.
struct HostUnlockReview: Equatable {
    struct Line: Equatable, Identifiable {
        let label: String
        let value: String
        var id: String { label }
    }

    struct Choice: Equatable, Identifiable {
        /// For every agent until the host is locked, or for the asking session alone.
        let untilLocked: Bool
        let title: String
        let detail: String
        var id: Bool { untilLocked }
    }

    static let label = "For how long?"

    let title: String
    let lines: [Line]
    /// The session that asks. None for the host's own request, or a person's.
    let session: HostLockSession?
    /// Only when a session asks. This session is picked first.
    let choices: [Choice]
    let text: String

    /// Revoke Host from Account… is offered unless a session asks.
    var offersRevoke: Bool { session == nil }

    init(_ request: HostUnlockRequest, state: HostLockState?, host: ProjectHost, times: HostLockTimes = HostLockTimes()) {
        var why = request.why.map { "“\($0)”" }, changed = "Nothing", session: HostLockSession?
        switch request.by {
        case .auto(let change):
            why = "To open its keys again"
            changed = change.text
        case .person: break
        case .session(let asking): session = asking
        }
        title = "Unlock \(host.name)?"
        // A request with no reason has no Why, and Locked needs the host's report.
        let rows: [(String, String?)] = [("Asked by", request.askedBy), ("Why", why),
            ("Locked", HostLockPage.since(state, times: times)), ("What changed", changed)]
        lines = rows.compactMap { label, value in value.map { Line(label: label, value: $0) } }
        self.session = session
        choices = session.map { [
            Choice(untilLocked: false, title: "This session",
                detail: "Only \($0.name), until it stops. \(host.name) stays locked for everything else."),
            Choice(untilLocked: true, title: "Until locked", detail: "Every agent on \(host.name), until you lock it.")
        ] } ?? []
        text = (session == nil ? "Agents there can use their credentials again, until you lock it. " : "")
            + "If you didn’t expect this, deny it."
    }

    /// Whom an approval unlocks for. nil: the whole host.
    func session(untilLocked: Bool) -> HostLockSession? { untilLocked ? nil : session }
}

/// The hosts' locks, for the Agents window's host pages.
@MainActor
final class HostLocks: ObservableObject {
    @Published private(set) var locks: [String: HostLock] = [:]
    @Published private(set) var busy = false
    @Published var sheet: HostLockSheet?
    /// What the last change did.
    @Published var message: String?
    /// Why the last change didn't go.
    @Published var failure: String?
    /// The hosts whose request the owner denied here, while they stay locked.
    private var denied: Set<String> = []
    /// Each host's lock as it last reported it to this Mac, kept only for its page's line: nothing says what an offline
    /// host's lock is now.
    private var reported: [String: HostLock] = [:]
    private let store: HostLockStore

    init(store: HostLockStore) {
        self.store = store
    }

    func badge(_ host: ProjectHost) -> HostLockBadge? { HostLockPage.badge(locks[host.id], host: host) }

    func status(_ host: ProjectHost) -> String { HostLockPage.status(locks[host.id], host: host) }

    func bar(_ host: ProjectHost) -> HostLockBar? {
        HostLockPage.bar(locks[host.id], host: host, denied: denied.contains(host.id))
    }

    /// The page's line for the latest change. An offline host shows the last one it reported.
    func change(_ host: ProjectHost, times: HostLockTimes = HostLockTimes(), device: (String) -> String) -> String? {
        HostLockPage.change(host.status == .offline ? reported[host.id] : locks[host.id], times: times, device: device)
    }

    /// Another account is signed in.
    func forget() { reported = [:] }

    func review(_ host: ProjectHost) -> HostUnlockReview? {
        locks[host.id].flatMap { lock in lock.request.map { HostUnlockReview($0, state: lock.state, host: host) } }
    }

    /// The menu has Unlock Host… for a locked host, and Lock Host… for any other.
    func isLocked(_ host: ProjectHost) -> Bool { locks[host.id]?.isLocked == true }

    func automatic(_ host: ProjectHost) -> Bool { locks[host.id]?.automatic ?? true }

    /// A lock that can't be read stays as it was.
    func read(_ host: String) async {
        guard let lock = try? await store.read(host) else { return }
        locks[host] = lock
        if lock.state != nil { reported[host] = lock }
        if lock.state?.state != .locked || lock.request != nil { denied.remove(host) }
        // A request answered elsewhere leaves nothing to review.
        if lock.request == nil, case .request(let asking)? = sheet, asking.id == host { sheet = nil }
    }

    func lock(_ host: ProjectHost) async {
        await change(host, HostLockPage.didLock(host)) { try await self.store.lock(host.id) }
    }

    /// For the whole host, or for the session that asks.
    func unlock(_ host: ProjectHost, for session: HostLockSession? = nil) async {
        await change(host, HostLockPage.didUnlock(host, for: session)) {
            try await self.store.unlock(host.id, session?.id, HostLockPage.unlockReason(host, for: session))
        }
    }

    func deny(_ host: ProjectHost) async {
        guard let request = locks[host.id]?.request else { return }
        await change(host, HostLockPage.didDeny) {
            try await self.store.deny(host.id, request)
            self.locks[host.id]?.request = nil
            self.denied.insert(host.id)
        }
    }

    func endSessions(_ host: ProjectHost) async {
        await change(host, HostLockPage.didEnd(host)) { try await self.store.endSessions(host.id) }
    }

    func setAutomatic(_ host: ProjectHost, _ on: Bool) async {
        await change(host, HostLockPage.didSetAutomatic(host, on)) {
            try await self.store.setAutomatic(host.id, on, HostLockPage.automaticReason(host, on))
        }
    }

    /// The host's lock is read again once the change went. One the owner doesn't confirm changes nothing.
    private func change(_ host: ProjectHost, _ done: String, _ work: () async throws -> Void) async {
        busy = true
        defer { busy = false }
        do {
            try await work()
            message = done
            await read(host.id)
        } catch is CancellationError {} catch {
            failure = error.localizedDescription
        }
    }
}
