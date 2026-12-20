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
    /// `listed` are the open requests that verified; `due` those whose desktop notice is due.
    case inbox(due: [ManagerRequestNotice], listed: Set<String>)

    init(_ inbox: RemoteManagerInbox) {
        self = .inbox(due: inbox.due(desktop: true).map { ManagerRequestNotice(id: $0.id, name: $0.name, device: $0.target) },
                      listed: Set(inbox.requests.map(\.id)))
    }
}

@MainActor
protocol ManagerRequestSource: AnyObject {
    /// False when this Mac isn't a manager, and nothing was sent.
    func reportManagerPresence(active: Bool, current: () -> Bool) async throws -> Bool
    func managerRequestPoll(current: () -> Bool) async throws -> ManagerRequestPoll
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
/// leaves the inbox. A notice only opens the reviewer: nothing here can decide a request.
@MainActor
final class ManagerRequestWatcher {
    struct Context {
        /// Account, Station and sign-in generation. Any change closes every notice.
        let scope: String
        let source: ManagerRequestSource
        let current: () -> Bool
    }

    enum Pause: Hashable { case locked, asleep, resigned }

    static let interval: Duration = .seconds(10)
    static let longestBackoff: Duration = .seconds(80)

    private let context: () -> Context?
    private let notifier: ManagerRequestNotifying
    private let sleep: (Duration) async throws -> Void
    private(set) var pauses: Set<Pause>
    private var started = false
    private var loop: Task<Void, Never>?
    private var generation = 0
    private var scope: String?
    private var notified: Set<String> = []
    /// Where an `active: true` report may have reached, so `active: false` can end it at once.
    private var present: Context?
    private(set) var away: Task<Void, Never>?
    private var failures = 0
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []

    var isPresent: Bool { present != nil }

    init(context: @escaping () -> Context?, notifier: ManagerRequestNotifying, pauses: Set<Pause> = [],
         sleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.context = context
        self.notifier = notifier
        self.pauses = pauses
        self.sleep = sleep
    }

    deinit {
        loop?.cancel()
        for (center, observer) in observers { center.removeObserver(observer) }
    }

    /// The session's state at launch, before any lock or switch notification arrives.
    static var sessionPauses: Set<Pause> {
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
        stopLoop()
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
        } else if loop == nil {
            // Stopped by `finish` for a sign-out that didn't complete.
            restart()
        }
    }

    /// Before quit or before sign-out clears the session: ends presence while it can still be signed and sent.
    /// Polling resumes with the next account change.
    func finish(within limit: Duration) async {
        stopLoop()
        guard let task = endPresence() else { return }
        let sleep = self.sleep
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await task.value }
            group.addTask { try? await sleep(limit) }
            await group.next()
            task.cancel()
            group.cancelAll()
        }
    }

    /// One round: presence, then the inbox. Answers the wait before the next round.
    func poll() async -> Duration {
        guard pauses.isEmpty else { return Self.interval }
        guard let context = context() else {
            enter(scope: nil)
            return Self.interval
        }
        enter(scope: context.scope)
        let round = generation
        let current = { [weak self] in
            guard let self else { return false }
            return self.pauses.isEmpty && self.generation == round && self.scope == context.scope && context.current()
        }
        var failure: Error?
        // Set before sending, so a lock while the report is in flight still ends it.
        present = context
        do {
            guard try await context.source.reportManagerPresence(active: true, current: current) else {
                if present?.scope == context.scope { present = nil }
                closeAll()
                return Self.interval
            }
        } catch { failure = error }
        do {
            switch try await context.source.managerRequestPoll(current: current) {
            case .busy: break
            case .notManager: if current() { closeAll() }
            case .inbox(let due, let listed): if current() { update(due: due, listed: listed) }
            }
        } catch { failure = failure ?? error }
        guard let failure else {
            if failures > 0 { Log.info("[Manager] Manager request checks resumed") }
            failures = 0
            return Self.interval
        }
        // A lock, sign-out or account change stopped this round; it isn't a Station failure.
        guard current() else { return Self.interval }
        if failures == 0 { Log.warn("[Manager] Couldn't check manager requests; retrying quietly: \(failure.localizedDescription)") }
        failures += 1
        return min(Self.interval * (1 << min(failures, 3)), Self.longestBackoff)
    }

    private func restart() {
        stopLoop()
        guard started, pauses.isEmpty else { return }
        let sleep = self.sleep
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let delay = await self?.poll() else { return }
                do { try await sleep(delay) } catch { return }
            }
        }
    }

    private func stopLoop() {
        generation += 1
        loop?.cancel()
        loop = nil
    }

    @discardableResult
    private func endPresence() -> Task<Void, Never>? {
        guard let reported = present else { return nil }
        present = nil
        let task = Task {
            do { _ = try await reported.source.reportManagerPresence(active: false, current: reported.current) }
            catch { Log.debug("[Manager] Manager presence not ended: \(error.localizedDescription)") }
        }
        away = task
        return task
    }

    private func enter(scope next: String?) {
        guard next != scope else { return }
        if let reported = present, reported.scope != next { endPresence() }
        closeAll()
        scope = next
        failures = 0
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

    private func closeAll() {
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

/// Local notifications, or without permission to alert a floating banner. Both only open Review Manager Requests.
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
