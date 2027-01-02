import AstationRemote
import AtemClient
import Combine
import SwiftUI

/// The times chosen in the form.
struct SchedulePlan: Equatable {
    enum First: Hashable { case asPlanned, now, picked }

    // Not in one declaration: Swift 6.4 then gives both lists the first one's closure.
    static let intervals = [1, 4, 12, 24, 168].map { $0 * ScheduleText.hour }
    static let lengths = [7, 30, 90].map { $0 * ScheduleText.day }

    /// Nil is "Other": a whole number of hours or days.
    var interval: UInt64? = 4 * ScheduleText.hour
    var otherInterval = "", otherUnit = ScheduleText.hour
    /// Nil is "Other": a whole number of days.
    var length: UInt64? = 30 * ScheduleText.day
    var otherLength = ""
    var first = First.now
    var picked: Date
    var run: UInt64

    /// A new one.
    init(hours: Int, now: Date = Date(), calendar: Calendar = .current) {
        run = UInt64(hours) * ScheduleText.hour
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: now) ?? now
        picked = calendar.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow) ?? tomorrow
    }

    /// With another one's times.
    init(_ schedule: ScheduleInfo, isChange: Bool, now: Date = Date(), calendar: Calendar = .current) {
        self.init(hours: 1, now: now, calendar: calendar)
        run = schedule.runMs
        if Self.intervals.contains(schedule.everyMs) { interval = schedule.everyMs } else {
            interval = nil
            otherUnit = schedule.everyMs % ScheduleText.day == 0 ? ScheduleText.day : ScheduleText.hour
            otherInterval = String(schedule.everyMs / otherUnit)
        }
        if Self.lengths.contains(schedule.lengthMs) { length = schedule.lengthMs } else {
            (length, otherLength) = (nil, String(schedule.lengthMs / ScheduleText.day))
        }
        if isChange { first = .asPlanned }
    }

    private static func whole(_ text: String, _ unit: UInt64) -> UInt64? {
        UInt64(text.trimmingCharacters(in: .whitespaces)).flatMap { $0 > 100_000 ? nil : $0 * unit }
    }

    var every: UInt64? { interval ?? Self.whole(otherInterval, otherUnit) }
    var lasts: UInt64? { length ?? Self.whole(otherLength, ScheduleText.day) }

    /// Why it can't start so.
    func problem(now: Date = Date()) -> String? {
        let limits = scheduleLimits()
        guard let every, (limits.everyMinMs...limits.everyMaxMs).contains(every) else {
            return "It can run every \(ScheduleText.span(limits.everyMinMs)) to \(ScheduleText.span(limits.everyMaxMs))."
        }
        guard let lasts, (limits.lengthMinMs...limits.lengthMaxMs).contains(lasts) else {
            return "It can last \(ScheduleText.span(limits.lengthMinMs)) to \(ScheduleText.span(limits.lengthMaxMs))."
        }
        guard every < lasts else { return "It has to run at least twice." }
        // Up to a minute ago counts as now.
        guard first != .picked || (now.addingTimeInterval(-60)...Self.latest(now)).contains(picked) else {
            return "The first run can be up to \(ScheduleText.span(limits.startAheadMaxMs)) from now."
        }
        return nil
    }

    static func latest(_ now: Date) -> Date { now.addingTimeInterval(TimeInterval(scheduleLimits().startAheadMaxMs) / 1000) }

    /// "180 runs over 30 days. You’re asked about renewing 3 days before the end."
    var summary: String? {
        guard let every, let lasts, every < lasts, every > 0 else { return nil }
        let asks = lasts >= 14 * ScheduleText.day ? "3 days before the end" : lasts >= 3 * ScheduleText.day ? "1 day before the end" : "at the last run"
        return "\(ScheduleText.count(ScheduleText.runs(every: every, length: lasts), "run")) over \(ScheduleText.span(lasts)). You’re asked about renewing \(asks)."
    }

    /// What the request carries. Nil: the times of `schedule` stay. As planned, a schedule with other times starts at its next run.
    func timing(of schedule: ScheduleInfo?, now: Date = Date()) -> ScheduleTiming? {
        guard let every, let lasts else { return nil }
        if first == .asPlanned, let schedule, every == schedule.everyMs, lasts == schedule.lengthMs { return nil }
        let start: Date? = switch first {
        case .asPlanned: schedule?.nextAt.map(ScheduleText.date)
        case .now: nil
        case .picked: picked
        }
        return ScheduleTiming(everyMs: every, lengthMs: lasts, firstAt: start.flatMap { $0 > now ? UInt64($0.timeIntervalSince1970 * 1000) : nil })
    }
}

/// "Repeat this task", or a change of a schedule.
@MainActor
final class ScheduleForm: ObservableObject {
    enum Kind { case new, again, change }

    let kind: Kind
    let host: String
    /// Holds the text, and checks it. For a new one it is the Tasks tab's.
    let box: TaskBox
    @Published var plan: SchedulePlan
    /// The one to change as it was read last, or the ended one to start again.
    @Published private(set) var schedule: ScheduleInfo?
    /// That one's whole text, once it is read.
    @Published private(set) var whole: String?
    /// Why it couldn't be read.
    @Published private(set) var failure: String?
    private let store: HostSchedules
    /// The open agent's.
    private let session: () -> ScheduleSession?
    /// A text went to the host.
    var sent: (String) -> Void = { _ in }
    /// Saves what is typed for a schedule that is there. "" for its own text.
    var keep: (String) -> Void = { _ in }

    init(_ kind: Kind, _ schedule: ScheduleInfo? = nil, host: String, box: TaskBox, store: HostSchedules, session: @escaping () -> ScheduleSession?) {
        (self.kind, self.schedule, self.host, self.box, self.store, self.session) = (kind, schedule, host, box, store, session)
        plan = schedule.map { SchedulePlan($0, isChange: kind == .change) } ?? SchedulePlan(hours: box.hours)
    }

    var title: String { kind == .change ? "Change this schedule" : "Repeat this task" }
    var button: String { kind == .change ? "Save" : "Start Schedule" }

    /// One with a run of another length, set elsewhere, keeps it.
    var runs: [UInt64] {
        let usual = TaskBox.deadlines.map { UInt64($0) * ScheduleText.hour }
        return usual + (schedule.map { usual.contains($0.runMs) ? [] : [$0.runMs] } ?? [])
    }

    /// The text can be typed.
    var hasText: Bool { kind == .new || whole != nil }

    var problem: String? {
        if let problem = plan.problem() { return problem }
        guard !box.text.allSatisfy(\.isWhitespace), !scheduleTextOk(text: box.text) else { return nil }
        return box.text.utf8.count > scheduleLimits().textBytes ? ActivityFailure.tooLarge.errorDescription : "A task can’t have this text."
    }

    var canStart: Bool { box.canSend && hasText && problem == nil && (kind == .change || session() != nil) }

    func textChanged(_ text: String) { keep(text == whole ? "" : text) }

    /// Its whole text, for a change or to start it again. What was typed for it before stays.
    func read() async {
        guard !hasText, let id = schedule?.scheduleId else { return }
        failure = nil
        do {
            try await store.read(id, host)
            readAgain()
        } catch is CancellationError {} catch { failure = error.localizedDescription }
    }

    /// Takes what the store read. What was typed or chosen here stays.
    private func readAgain() {
        guard let schedule, let now = store.schedule(schedule.scheduleId, host), let text = store.details[schedule.scheduleId]?.text else { return }
        if plan == SchedulePlan(schedule, isChange: kind == .change) { plan = SchedulePlan(now, isChange: kind == .change) }
        let isOwn = box.text.isEmpty || box.text == whole
        (self.schedule, whole) = (now, text)
        if isOwn { box.text = text }
    }

    /// True once the host has it.
    func start(anyway: Bool = false) async -> Bool {
        guard canStart, let every = plan.every else { return false }
        var isStale = false
        let isDone = await box.start(every: Int(every / ScheduleText.hour), isChecked: anyway || kind == .change && box.text == whole) { [self] words in
            do { try await store.send(request(words), to: host) } catch let failure as ScheduleFailure {
                isStale = failure.isStale
                throw failure
            }
            sent(words)
        }
        if isStale { readAgain() }
        return isDone
    }

    func sendOnce() async -> Bool { await box.sendOnce(hours: max(1, Int(plan.run / ScheduleText.hour))) }

    private func request(_ words: String) throws -> ScheduleRequest {
        let timing = plan.timing(of: kind == .change ? schedule : nil)
        if kind == .change, let schedule { return .change(schedule.scheduleId, rev: schedule.rev, text: words, run: plan.run, timing: timing) }
        guard let session = session(), let timing else { throw ActivityFailure.notSent }
        return .add(session, text: words, run: plan.run, timing: timing)
    }
}

/// What stands at the right of an agent's tasks or of a host's page: the form, a schedule's page, or the schedules that wait
/// for an agent.
@MainActor
final class SchedulePanel: ObservableObject {
    enum Page {
        case form(ScheduleForm), schedule(String), waiting
    }

    /// The last one shows, and closing it leads back to the one before.
    @Published private(set) var pages: [Page] = []
    private(set) var host = ""
    let store: HostSchedules
    /// Something else may stand where it opens.
    var willOpen: () -> Void = {}
    /// Nil while no agent is open.
    var makeForm: (ScheduleForm.Kind, ScheduleInfo?, _ host: String) -> ScheduleForm?
    private var storeChange: AnyCancellable?

    init(store: HostSchedules, makeForm: @escaping (ScheduleForm.Kind, ScheduleInfo?, _ host: String) -> ScheduleForm?) {
        (self.store, self.makeForm) = (store, makeForm)
        // What shows the panel or its schedules follows both.
        storeChange = store.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
    }

    var isShown: Bool { !pages.isEmpty }

    var form: ScheduleForm? { if case .form(let form)? = pages.last { form } else { nil } }

    func show(_ id: String, _ host: String) {
        store.opened(id)
        if case .schedule(id)? = pages.last { return }
        // From the list of those that wait, one comes back to it.
        open(.schedule(id), host, over: { if case .waiting = $0 { true } else { false } })
    }

    func showWaiting(_ host: String) { open(.waiting, host) }

    func repeatTask(_ host: String) {
        if form?.kind != .new, let form = makeForm(.new, nil, host) { open(.form(form), host) }
    }

    func change(_ schedule: ScheduleInfo, _ host: String) { edit(.change, schedule, host) }
    func startAgain(_ schedule: ScheduleInfo, _ host: String) { edit(.again, schedule, host) }

    private func edit(_ kind: ScheduleForm.Kind, _ schedule: ScheduleInfo, _ host: String) {
        guard let form = makeForm(kind, schedule, host) else { return }
        open(.form(form), host, over: {
            switch $0 {
            case .waiting: true
            case .schedule(let id): id == schedule.scheduleId
            case .form: false
            }
        })
    }

    private func open(_ page: Page, _ host: String, over stays: (Page) -> Bool = { _ in false }) {
        willOpen()
        form?.box.leaveForm()
        pages = (host == self.host ? pages.prefix(while: stays) : []) + [page]
        self.host = host
    }

    /// "Delete". Its page goes too.
    func hide(_ schedule: ScheduleInfo, _ host: String) {
        store.hide(schedule, host)
        if case .schedule(schedule.scheduleId)? = pages.last { close() }
    }

    /// Back to the page before, or away.
    func close() {
        form?.box.leaveForm()
        pages = pages.dropLast()
    }

    func closeAll() {
        guard isShown else { return }
        form?.box.leaveForm()
        pages = []
    }

    /// What was typed for a change is dropped. The text of a new one stays in the tasks' field.
    func cancel() {
        form?.keep("")
        close()
    }

    /// The host has what the form asked for.
    func finished(_ form: ScheduleForm) {
        guard self.form === form else { return }
        if form.kind == .change { close() } else { closeAll() }
    }
}
