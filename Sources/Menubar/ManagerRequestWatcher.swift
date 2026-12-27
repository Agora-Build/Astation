import AppKit
import AstationRemote
import SwiftUI
import UserNotifications

/// An open manager request a desktop shows a notice for: the verified request's name and device ID.
struct ManagerRequestNotice: Equatable {
    let id: String
    let name: String
    let device: String
}

enum ManagerRequestPoll: Equatable {
    /// This Mac isn't a current manager of its committed list.
    case notManager
    /// A foreground operation holds the list. The next poll tries again.
    case busy
    /// `listed` are the open requests that verified, `open` the same requests by name; `due` those whose desktop
    /// notice is due.
    case inbox(due: [ManagerRequestNotice], listed: Set<String>, open: [ManagerRequestNotice] = [])

    init(_ inbox: RemoteManagerInbox) {
        let notice = { (review: RemoteManagerAccessReview) in
            ManagerRequestNotice(id: review.id, name: review.name, device: review.target)
        }
        self = .inbox(due: inbox.due(desktop: true).map(notice), listed: Set(inbox.requests.map(\.id)),
                      open: inbox.requests.map(notice))
    }
}

@MainActor
protocol ManagerRequestSource: AnyObject {
    /// False when this Mac isn't a manager, and nothing was sent.
    func reportManagerPresence(active: Bool, current: () -> Bool) async throws -> Bool
    func managerRequestPoll(current: () -> Bool) async throws -> ManagerRequestPoll
    /// Hands the account keys to each other manager not handed to yet at this Mac's list, unless an operation is
    /// running or waiting. Nothing to send is not a failure.
    func sendManagerKeys(current: () -> Bool) async throws
}

@MainActor
protocol ManagerRequestNotifying: AnyObject {
    func show(_ notice: ManagerRequestNotice)
    func remove(_ ids: [String])
    func removeAll()
}

/// The desktop side of manager request routing (designs/protocol/mobile-device-enrollment.md, "Routing manager
/// request notices"). While this Mac is a signed-in manager and its user session is unlocked and awake, it reports
/// presence and polls the inbox every 10 s, shows each due request once and closes the notice once the request
/// leaves the inbox. A notice only opens the reviewer: nothing here can decide a request. After each inbox read it
/// also hands the account keys to a manager that lacks them (`sendManagerKeys`).
@MainActor
final class ManagerRequestWatcher {
    struct Context {
        /// Account, Station and sign-in generation. Any change closes every notice.
        let scope: String
        let source: ManagerRequestSource
        let current: () -> Bool
    }

    enum Pause: Hashable { case locked, asleep, resigned }

    /// Presence and the inbox run as separate loops with their own backoff, so a slow or failing inbox read never
    /// lets presence lapse and a refused presence report never holds up notices. Retries come 20 s, 40 s, then
    /// every 80 s.
    private struct Backoff {
        let name: String
        private var failures = 0

        init(_ name: String) { self.name = name }

        /// The wait before the next try.
        mutating func succeeded() -> Duration {
            if failures > 0 { Log.info("[Manager] \(name) resumed") }
            failures = 0
            return ManagerRequestWatcher.interval
        }

        mutating func failed(_ error: Error) -> Duration {
            if failures == 0 { Log.warn("[Manager] \(name) failing; retrying quietly: \(error.localizedDescription)") }
            failures += 1
            return ManagerRequestWatcher.interval * (1 << min(failures, 3))
        }

        mutating func reset() { failures = 0 }
    }

    nonisolated static let interval: Duration = .seconds(10)
    /// How long a round waits for the previous `active: false` before it reports `active: true`.
    static let awayLimit: Duration = .seconds(3)

    private let context: () -> Context?
    private let notifier: ManagerRequestNotifying
    private let sleep: (Duration) async throws -> Void
    private(set) var pauses: Set<Pause>
    private var started = false
    /// The presence and inbox loops, started and stopped together.
    private var loops: [Task<Void, Never>] = []
    private var generation = 0
    private var scope: String?
    private var notified: Set<String> = []
    /// Where an `active: true` report may have reached, so `active: false` can end it at once.
    private var present: Context?
    private(set) var away: Task<Void, Never>?
    private var presenceBackoff = Backoff("Manager presence reports")
    private var inboxBackoff = Backoff("Manager request checks")
    private var keysBackoff = Backoff("Manager key handoffs")
    /// Inbox rounds a failed key round still waits.
    private var keysWait = 0
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    /// The open requests, for the line Devices and Security shows; empty once this Mac can't review them.
    var openRequestsChanged: (([ManagerRequestNotice]) -> Void)?
    private var open: [ManagerRequestNotice] = []

    var isPresent: Bool { present != nil }

    init(context: @escaping () -> Context?, notifier: ManagerRequestNotifying, pauses: Set<Pause> = [],
         sleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.context = context
        self.notifier = notifier
        self.pauses = pauses
        self.sleep = sleep
    }

    deinit {
        for loop in loops { loop.cancel() }
        for (center, observer) in observers { center.removeObserver(observer) }
    }

    /// The session's state now, which at launch no lock or switch notification has told yet.
    nonisolated static var sessionPauses: Set<Pause> {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return [] }
        var pauses: Set<Pause> = []
        if session["CGSSessionScreenIsLocked"] as? Bool == true { pauses.insert(.locked) }
        if session["kCGSSessionOnConsoleKey"] as? Bool == false { pauses.insert(.resigned) }
        return pauses
    }

    func start() {
        guard !started else { return }
        started = true
        // Notices a previous run left in Notification Center.
        notifier.removeAll()
        restart()
    }

    func observeSession() {
        let workspace = NSWorkspace.shared.notificationCenter, screen = DistributedNotificationCenter.default()
        let events: [(NotificationCenter, Notification.Name, @MainActor (ManagerRequestWatcher) -> Void)] = [
            (screen, Notification.Name("com.apple.screenIsLocked"), { $0.pause(.locked) }),
            (screen, Notification.Name("com.apple.screenIsUnlocked"), { $0.resume(.locked) }),
            (workspace, NSWorkspace.willSleepNotification, { $0.pause(.asleep) }),
            (workspace, NSWorkspace.didWakeNotification, { $0.resume(.asleep) }),
            (workspace, NSWorkspace.sessionDidResignActiveNotification, { $0.pause(.resigned) }),
            (workspace, NSWorkspace.sessionDidBecomeActiveNotification, { $0.resume(.resigned) }),
            (.default, .accountLoginChanged, { $0.accountChanged() })
        ]
        for (center, name, handle) in events {
            let observer = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if let self { handle(self) } }
            }
            observers.append((center, observer))
        }
    }

    /// Ends presence at once and stops polling until the session is active again.
    @discardableResult
    func pause(_ reason: Pause) -> Task<Void, Never>? {
        let running = pauses.isEmpty
        pauses.insert(reason)
        guard running else { return nil }
        stopLoops()
        return endPresence()
    }

    func resume(_ reason: Pause) {
        guard pauses.remove(reason) != nil, pauses.isEmpty else { return }
        restart()
    }

    /// `.accountLoginChanged` also fires for token refreshes; only a different account or Station counts.
    func accountChanged() {
        let next = context()?.scope
        if next != scope {
            enter(scope: next)
            restart()
        } else if loops.isEmpty {
            // Stopped by `finish` for a sign-out that didn't complete.
            restart()
        }
    }

    /// Before quit or before sign-out clears the session: ends presence while it can still be signed and sent.
    /// Polling resumes with the next account change.
    func finish(within limit: Duration) async {
        stopLoops()
        guard let task = endPresence() else { return }
        await settle(task, within: limit)
    }

    /// One presence report, unless paused or signed out. Answers the wait before the next.
    func reportPresence() async -> Duration {
        guard let round = enterRound() else { return Self.interval }
        let (context, current) = (round.context, round.current)
        if let ending = away {
            away = nil
            await settle(ending, within: Self.awayLimit)
            guard current() else { return Self.interval }
        }
        // Set before sending, so a lock while the report is in flight still ends it.
        present = context
        do {
            guard try await context.source.reportManagerPresence(active: true, current: current) else {
                if present?.scope == context.scope { present = nil }
                if current() { closeAll() }
                return Self.interval
            }
            return current() ? presenceBackoff.succeeded() : Self.interval
        } catch where current() {
            return presenceBackoff.failed(error)
        } catch { return Self.interval }
    }

    /// One inbox read, unless paused or signed out. Answers the wait before the next.
    func checkInbox() async -> Duration {
        guard let round = enterRound() else { return Self.interval }
        let (context, current) = (round.context, round.current)
        do {
            switch try await context.source.managerRequestPoll(current: current) {
            case .busy: break
            case .notManager: if current() { closeAll() }
            case .inbox(let due, let listed, let open):
                if current() { update(due: due, listed: listed); publish(open) }
                await sendKeys(context, current: current)
            }
            return current() ? inboxBackoff.succeeded() : Self.interval
        } catch where current() {
            return inboxBackoff.failed(error)
        } catch { return Self.interval }
    }

    /// The key round, after an inbox read that found this Mac managing. A failure is retried 20 s, 40 s, then every
    /// 80 s later, counted in inbox rounds, and leaves the inbox's own pace alone.
    private func sendKeys(_ context: Context, current: () -> Bool) async {
        guard current() else { return }
        guard keysWait == 0 else { keysWait -= 1; return }
        do {
            try await context.source.sendManagerKeys(current: current)
            if current() { _ = keysBackoff.succeeded() }
        } catch where current() {
            keysWait = Int(keysBackoff.failed(error) / Self.interval) - 1
        } catch {}
    }

    /// The context for one round and its live check. A lock, sign-out or account change can stop a round
    /// mid-flight. That isn't a Station failure, so a stale round leaves the backoff alone.
    private func enterRound() -> (context: Context, current: () -> Bool)? {
        guard pauses.isEmpty else { return nil }
        guard let context = context() else {
            enter(scope: nil)
            return nil
        }
        enter(scope: context.scope)
        let round = generation
        return (context, { [weak self] in
            guard let self else { return false }
            return self.pauses.isEmpty && self.generation == round && self.scope == context.scope && context.current()
        })
    }

    /// Waits for an `active: false` report, cancelling it after `limit`.
    private func settle(_ task: Task<Void, Never>, within limit: Duration) async {
        let sleep = self.sleep
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await task.value }
            group.addTask { try? await sleep(limit) }
            await group.next()
            task.cancel()
            group.cancelAll()
        }
    }

    /// After a wake, unlock or account change, both loops try at once, and so does the key round.
    private func restart() {
        stopLoops()
        keysWait = 0
        guard started, pauses.isEmpty else { return }
        loops = [repeating(.presence), repeating(.inbox)]
    }

    private enum Loop { case presence, inbox }

    private func repeating(_ loop: Loop) -> Task<Void, Never> {
        let sleep = self.sleep
        return Task { [weak self] in
            while !Task.isCancelled {
                guard let delay = await self?.round(loop) else { return }
                do { try await sleep(delay) } catch { return }
            }
        }
    }

    private func round(_ loop: Loop) async -> Duration {
        switch loop {
        case .presence: return await reportPresence()
        case .inbox: return await checkInbox()
        }
    }

    private func stopLoops() {
        generation += 1
        for loop in loops { loop.cancel() }
        loops = []
    }

    @discardableResult
    private func endPresence(leaving: Bool = false) -> Task<Void, Never>? {
        guard let reported = present else { return nil }
        present = nil
        // After an account change the context's live check already answers for the new account. The old account's
        // report goes through its own coordinator to its own Station, and is wanted until this Mac is back on it.
        let current: () -> Bool = leaving ? { [weak self] in self?.scope != reported.scope } : reported.current
        let task = Task {
            do { _ = try await reported.source.reportManagerPresence(active: false, current: current) }
            catch { Log.debug("[Manager] Manager presence not ended: \(error.localizedDescription)") }
        }
        away = task
        return task
    }

    private func enter(scope next: String?) {
        guard next != scope else { return }
        if let reported = present, reported.scope != next { endPresence(leaving: true) }
        closeAll()
        scope = next
        presenceBackoff.reset()
        inboxBackoff.reset()
        keysBackoff.reset()
        keysWait = 0
    }

    private func update(due: [ManagerRequestNotice], listed: Set<String>) {
        let gone = notified.subtracting(listed)
        if !gone.isEmpty {
            notified.subtract(gone)
            notifier.remove(gone.sorted())
        }
        for notice in due where listed.contains(notice.id) && !notified.contains(notice.id) {
            notified.insert(notice.id)
            notifier.show(notice)
        }
    }

    private func publish(_ requests: [ManagerRequestNotice]) {
        guard requests != open else { return }
        open = requests
        openRequestsChanged?(requests)
    }

    private func closeAll() {
        publish([])
        guard !notified.isEmpty else { return }
        notified = []
        notifier.removeAll()
    }
}

/// The OS notification for a manager request. It has no category, so no action: clicking it only opens the reviewer.
enum ManagerRequestNotification {
    static let kind = "manager_request"
    static let prefix = "manager-request-"

    static func identifier(_ id: String) -> String { prefix + id }

    static func content(for notice: ManagerRequestNotice) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = "Manager access requested"
        content.body = "\(notice.name) (\(notice.device)) asks to manage this account. Review it in Astation."
        content.sound = .default
        content.userInfo = ["kind": kind, "id": notice.id]
        return content
    }

    static func isManagerRequest(_ userInfo: [AnyHashable: Any]) -> Bool { userInfo["kind"] as? String == kind }
}

/// Local notifications, or without permission to alert a floating banner. Both only open the manager window.
@MainActor
final class ManagerRequestNotices: ManagerRequestNotifying {
    private let open: () -> Void
    private lazy var center = UNUserNotificationCenter.current()
    private var live: Set<String> = []
    private var bannered: [ManagerRequestNotice] = []
    private var banner: NSPanel?

    init(open: @escaping () -> Void) { self.open = open }

    func show(_ notice: ManagerRequestNotice) {
        live.insert(notice.id)
        Task { [weak self] in
            guard let self else { return }
            let center = self.center
            let settings = await center.notificationSettings()
            var allowed: Bool
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral: allowed = settings.alertSetting != .disabled
            case .notDetermined: allowed = (try? await center.requestAuthorization(options: [.alert, .sound])) == true
            default: allowed = false
            }
            guard live.contains(notice.id) else { return }
            if allowed {
                let identifier = ManagerRequestNotification.identifier(notice.id)
                do {
                    try await center.add(UNNotificationRequest(identifier: identifier,
                        content: ManagerRequestNotification.content(for: notice), trigger: nil))
                } catch { allowed = false }
                if !live.contains(notice.id) {
                    center.removeDeliveredNotifications(withIdentifiers: [identifier])
                    center.removePendingNotificationRequests(withIdentifiers: [identifier])
                    return
                }
            }
            if !allowed { showBanner(notice) }
        }
    }

    func remove(_ ids: [String]) {
        live.subtract(ids)
        let identifiers = ids.map(ManagerRequestNotification.identifier)
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
        bannered.removeAll { ids.contains($0.id) }
        renderBanner()
    }

    func removeAll() {
        live = []
        bannered = []
        renderBanner()
        Task { [weak self] in
            guard let center = self?.center else { return }
            let delivered = await center.deliveredNotifications().map(\.request.identifier)
            let pending = await center.pendingNotificationRequests().map(\.identifier)
            // A notice shown while these lists were read stays.
            let keep = Set((self?.live ?? []).map(ManagerRequestNotification.identifier))
            let stale = (delivered + pending).filter { $0.hasPrefix(ManagerRequestNotification.prefix) && !keep.contains($0) }
            center.removeDeliveredNotifications(withIdentifiers: stale)
            center.removePendingNotificationRequests(withIdentifiers: stale)
        }
    }

    private func showBanner(_ notice: ManagerRequestNotice) {
        bannered.removeAll { $0.id == notice.id }
        bannered.append(notice)
        renderBanner()
    }

    private func dismissBanner() {
        bannered = []
        renderBanner()
    }

    private func renderBanner() {
        guard let latest = bannered.last else {
            banner?.orderOut(nil)
            banner?.contentView = nil
            return
        }
        let panel = banner ?? NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        panel.identifier = NSUserInterfaceItemIdentifier("managerRequestBanner")
        panel.level = .floating; panel.isOpaque = false; panel.backgroundColor = .clear
        panel.hasShadow = true; panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(rootView: ManagerRequestBannerView(notice: latest, others: bannered.count - 1,
            review: { [weak self] in
                self?.dismissBanner()
                self?.open()
            }, dismiss: { [weak self] in self?.dismissBanner() }))
        if let frame = NSScreen.main?.visibleFrame {
            panel.setFrame(NSRect(x: frame.maxX - 424, y: frame.maxY - 172, width: 408, height: 156), display: true)
        }
        banner = panel
        panel.orderFrontRegardless()
    }
}

private struct ManagerRequestBannerView: View {
    let notice: ManagerRequestNotice
    let others: Int
    let review: () -> Void
    let dismiss: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Manager access requested", systemImage: "person.badge.key.fill").font(.headline)
                Spacer()
                Button(action: dismiss) { Image(systemName: "xmark") }.buttonStyle(.plain).help("Dismiss alert")
            }
            Text("\(notice.name) asks to manage this account.").lineLimit(2)
            Text(notice.device).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
            if others > 0 { Text("\(others) more request\(others == 1 ? "" : "s") waiting").font(.caption) }
            HStack { Spacer(); Button("Review", action: review).buttonStyle(.borderedProminent) }
        }.padding(16).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
    }
}
