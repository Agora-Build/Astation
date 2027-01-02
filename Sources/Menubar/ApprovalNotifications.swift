import AppKit
import Combine
import Security
import SwiftUI
import UserNotifications

/// OS delivery and registration only. Opening a hint hands off to authenticated
/// host catch-up; this delegate has no operation that can acquire or approve.
final class ApprovalNotifications: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    let inbox: ApprovalInbox
    @Published private(set) var inAppEnabled: Bool
    @Published private(set) var pushEnabled: Bool
    @Published private(set) var pushStatus: String
    private let defaults: UserDefaults
    private let pushPlatform: ApprovalPushPlatform?
    private let register: (ApprovalPushRegistration) -> Void
    private let unregister: (ApprovalPushPlatform) -> Void
    private let open: (ApprovalPushHint) -> Void
    private let verifyPush: @MainActor ([AnyHashable: Any], Bool) -> ApprovalPushHint?
    /// A push that isn't an approval: an unlock request, or one of this Mac's tasks.
    private let otherPush: @MainActor ([AnyHashable: Any]) -> Void
    private var reconciliation: ApprovalPushReconciliation
    private lazy var center = UNUserNotificationCenter.current()
    private let enabledKey = "agentApprovalNotificationsEnabled"
    private let inAppKey = "agentApprovalInAppNotificationsEnabled"
    private let platformKey = "agentApprovalNotificationsPlatform"
    private let resolutionsKey = "agentApprovalNotificationResolutions"
    private var permissionAttempt = UUID()
    private var windowController: NSWindowController?
    private var banner: NSPanel?
    private var bannerKey: String?
    private var alerted: [String] = []
    private var signInBanner: NSPanel?
    private var taskBanner: NSPanel?
    /// The paused task the banner shows.
    private var shownTask: ActivityEntry?
    /// Paused tasks the owner was told about, each by its row and status number.
    private var toldTasks: Set<String> = []
    private var scheduleBanner: NSPanel?
    private var shownSchedule: ScheduleNotice?
    private var controlBanner: NSPanel?
    private var controlBannerGeneration = UUID()
    private var controlBannerOrigin: String?
    private var controlActivityWindow: ControlActivityWindowController?
    /// Opens the manager window; a manager request notice can do nothing else.
    var openManagerRequests: (() -> Void)?
    /// Opens the browser to sign in.
    var signIn: () -> Void = {}
    /// Opens a paused task on its agent's page.
    var openTask: ((ActivityEntry) -> Void)?
    /// Opens a schedule's page.
    var openSchedule: @MainActor (ScheduleNotice) -> Void = { _ in }
    /// The owner looked at it, or sent it away.
    var dismissSchedule: @MainActor (ScheduleNotice) -> Void = { _ in }
    /// Opens an agent's chat at the card with its question or plan.
    var openChat: (ApprovalInboxEntry) -> Void = { _ in }
    /// Agents' requests for a credential or a connection, listed with the approvals.
    var agentRequests: AgentRequests? {
        didSet { requestsChange = agentRequests?.objectWillChange.sink { [weak self] in self?.objectWillChange.send() } }
    }
    private var requestsChange: AnyCancellable?
    /// Every paired host, for the names of the ones that ask.
    var pairedHosts: () -> [GroupHost] = { [] }
    /// Opens the Settings page that answers a request.
    var openRequests: (AgentRequests.Page) -> Void = { _ in }
    /// Every approval and request that waits for the owner.
    @MainActor var pendingCount: Int { inbox.pendingCount + (agentRequests?.waiting.count ?? 0) }
    var supportsPush: Bool { pushPlatform != nil }

    init(inbox: ApprovalInbox = ApprovalInbox(), defaults: UserDefaults = .standard,
         platform: ApprovalPushPlatform? = ApprovalNotifications.platform,
         register: @escaping (ApprovalPushRegistration) -> Void,
         unregister: @escaping (ApprovalPushPlatform) -> Void, open: @escaping (ApprovalPushHint) -> Void,
         verifyPush: @escaping @MainActor ([AnyHashable: Any], Bool) -> ApprovalPushHint? = { _, _ in nil },
         otherPush: @escaping @MainActor ([AnyHashable: Any]) -> Void = { _ in }) {
        self.inbox = inbox
        self.defaults = defaults
        pushPlatform = platform
        inAppEnabled = defaults.object(forKey: inAppKey) as? Bool ?? true
        pushEnabled = defaults.bool(forKey: enabledKey) && platform != nil
        pushStatus = platform == nil
            ? "Offline push is unavailable: this build has no APNs entitlement. A paid Apple Developer team and a push-enabled profile are required. In-app alerts work independently."
            : "Offline push requires macOS notification permission, relay APNs configuration and authenticated Atem push delivery."
        self.register = register
        self.unregister = unregister
        self.open = open
        self.verifyPush = verifyPush
        self.otherPush = otherPush
        reconciliation = ApprovalPushReconciliation(saved: defaults.data(forKey: "agentApprovalNotificationResolutions"))
        super.init()
        inbox.onNew = { [weak self] entry in self?.showInAppAlert(entry) }
        for name in [Notification.Name.accountLoginChanged, .serverInfoChanged, .relayIdentityKeyChanged] {
            NotificationCenter.default.addObserver(self, selector: #selector(clearAccountBanners), name: name, object: nil)
        }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(clearAccountBanners),
            name: NSWorkspace.willSleepNotification, object: nil)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    @objc private func clearAccountBanners() {
        clearControlBanner()
        clearTaskBanner()
    }

    private func clearTaskBanner() {
        shownTask = nil
        taskBanner?.orderOut(nil)
        taskBanner?.contentView = nil
    }

    private func clearControlBanner() {
        controlBannerGeneration = UUID()
        controlBannerOrigin = nil
        controlBanner?.orderOut(nil)
    }

    static var platform: ApprovalPushPlatform? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let values = information as? [String: Any],
              let entitlements = values[kSecCodeInfoEntitlementsDict as String] as? [String: Any],
              let environment = (entitlements["com.apple.developer.aps-environment"] ?? entitlements["aps-environment"]) as? String else { return nil }
        return ApprovalPushPlatform(entitlement: environment)
    }

    func start() {
        center.delegate = self
        if pushEnabled {
            let attempt = permissionAttempt
            center.getNotificationSettings { [weak self] settings in
                DispatchQueue.main.async {
                    guard let self, self.permissionAttempt == attempt, self.pushEnabled else { return }
                    if settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional {
                        NSApp.registerForRemoteNotifications()
                    } else {
                        self.setPushEnabled(false)
                        self.pushStatus = "Offline push is disabled in macOS. Allow Astation in System Settings > Notifications. In-app alerts remain available."
                    }
                }
            }
        } else if let raw = defaults.string(forKey: platformKey), let platform = ApprovalPushPlatform(rawValue: raw) {
            unregister(platform)
        }
    }

    func showPreferences() {
        if windowController == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: ApprovalNotificationsView(notifications: self, inbox: inbox)))
            window.title = "Approval Notifications"
            window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
            window.setContentSize(NSSize(width: 620, height: 640))
            window.minSize = NSSize(width: 560, height: 520)
            window.center()
            windowController = NSWindowController(window: window)
        }
        windowController?.showWindow(nil)
        windowController?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func setInAppEnabled(_ enabled: Bool) {
        inAppEnabled = enabled
        defaults.set(enabled, forKey: inAppKey)
        if !enabled { banner?.orderOut(nil); clearAccountBanners(); clearSignInBanner() }
    }

    func setPushEnabled(_ enabled: Bool) {
        guard !enabled || supportsPush else { return }
        permissionAttempt = UUID()
        if !enabled {
            pushEnabled = false
            defaults.set(false, forKey: enabledKey)
            if let platform = pushPlatform { unregister(platform) }
            NSApp.unregisterForRemoteNotifications()
            if supportsPush { pushStatus = "Offline push is off. In-app alerts use their own setting." }
        } else {
            center.delegate = self
            let attempt = permissionAttempt
            center.requestAuthorization(options: [.alert, .sound]) { [weak self] granted, _ in
                DispatchQueue.main.async {
                    guard let self, self.permissionAttempt == attempt else { return }
                    self.pushEnabled = granted
                    self.defaults.set(granted, forKey: self.enabledKey)
                    if granted {
                        self.defaults.set(self.pushPlatform?.rawValue, forKey: self.platformKey)
                        self.pushStatus = "Registering for offline push. Relay APNs configuration and authenticated Atem push delivery are also required."
                        NSApp.registerForRemoteNotifications()
                    } else {
                        self.pushStatus = "Offline push is disabled in macOS. Allow Astation in System Settings > Notifications. In-app alerts remain available."
                    }
                }
            }
        }
    }

    func registered(deviceToken: Data) {
        guard pushEnabled, let platform = pushPlatform,
              let registration = ApprovalPushRegistration(deviceToken: deviceToken, platform: platform) else { return }
        defaults.set(platform.rawValue, forKey: platformKey)
        register(registration)
        pushStatus = "Push address sent to the relay. Delivery requires configured APNs credentials and authenticated Atem push support."
    }

    func registrationFailed() {
        pushStatus = "APNs registration failed. Check push provisioning and the network. In-app alerts remain available."
        Log.warn("[Approvals] APNs registration failed; check the app's provisioning and network connection")
    }

    func sessionChanged(sourceID: String, client: AtemSessionClient, host: String) {
        inbox.sync(sourceID: sourceID, client: client, host: host)
        if let entry = inbox.entries.first(where: {
            $0.sourceID == sourceID && $0.target.atem_device_id + "\u{0}" + $0.request.approval_id == bannerKey
        }), !entry.available || entry.resolution != nil { banner?.orderOut(nil) }
        guard let context = client.context else { return }
        for id in client.closedApprovals.keys where !reconciliation.resolutions.contains(where: {
            $0.host == context.device && $0.approval == id
        }) {
            if let hint = ApprovalPushHint(userInfo: ["kind": "resolved", "approval_id": id, "atem_device_id": context.device]) {
                receivedVerified(hint)
            }
        }
    }

    /// The sign-in ended by itself, or there is one again. The alert stays until the owner acts: after an update they may
    /// not be at the Mac.
    @MainActor func signInEnded(_ ended: Bool) {
        clearSignInBanner()
        guard ended, inAppEnabled else { return }
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.identifier = NSUserInterfaceItemIdentifier("signInBanner")
        panel.level = .floating; panel.isOpaque = false; panel.backgroundColor = .clear
        panel.hasShadow = true; panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let content = NSHostingView(rootView: SignInBannerView(signIn: { [weak self] in
            self?.clearSignInBanner()
            self?.signIn()
        }, dismiss: { [weak self] in self?.clearSignInBanner() }))
        panel.contentView = content
        if let frame = NSScreen.main?.visibleFrame {
            let height = content.fittingSize.height
            panel.setFrame(NSRect(x: frame.maxX - 384, y: frame.maxY - 16 - height, width: 368, height: height), display: true)
        }
        signInBanner = panel
        panel.orderFrontRegardless()
    }

    private func clearSignInBanner() {
        signInBanner?.orderOut(nil)
        signInBanner = nil
    }

    /// `tasks` wait for the owner's decision, newest first. Each is told once, and its banner goes once it is decided.
    /// A schedule's run has a notice of its own.
    @MainActor func pausedTasksChanged(_ paused: [ActivityEntry], name: (String) -> String) {
        let tasks = paused.filter { $0.schedule == nil }
        if let shownTask, !tasks.contains(shownTask) { clearTaskBanner() }
        guard inAppEnabled else { return }
        let new = tasks.filter { toldTasks.insert("\($0.row) \($0.n)").inserted }
        guard let task = new.first else { return }
        shownTask = task
        let panel = taskBanner ?? NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.identifier = NSUserInterfaceItemIdentifier("pausedTaskBanner")
        panel.level = .floating; panel.isOpaque = false; panel.backgroundColor = .clear
        panel.hasShadow = true; panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(rootView: PausedTaskBannerView(route: task.route(name: name),
            reason: task.shownReason(name: name), count: tasks.count, review: { [weak self] in
                self?.clearTaskBanner()
                self?.openTask?(task)
            }, dismiss: { [weak self] in self?.clearTaskBanner() }))
        if let frame = NSScreen.main?.visibleFrame {
            panel.setFrame(NSRect(x: frame.maxX - 384, y: frame.maxY - 176, width: 368, height: 160), display: true)
        }
        taskBanner = panel
        panel.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            if self?.shownTask == task { self?.clearTaskBanner() }
        }
    }

    /// What the owner wasn't told yet about schedules. The first stays until they act, here or on another device.
    @MainActor func scheduleNoticesChanged(_ notices: [ScheduleNotice], host name: (String) -> String) {
        guard notices.first != shownSchedule else { return }
        scheduleBanner?.orderOut(nil)
        (scheduleBanner, shownSchedule) = (nil, nil)
        guard inAppEnabled, let notice = notices.first else { return }
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.identifier = NSUserInterfaceItemIdentifier("scheduleBanner")
        panel.level = .floating; panel.isOpaque = false; panel.backgroundColor = .clear
        panel.hasShadow = true; panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let content = NSHostingView(rootView: ScheduleBannerView(title: notice.title, text: notice.text(host: name(notice.host)), review: { [weak self] in
            self?.dismissSchedule(notice)
            self?.openSchedule(notice)
        }, dismiss: { [weak self] in self?.dismissSchedule(notice) }))
        panel.contentView = content
        if let frame = NSScreen.main?.visibleFrame {
            let height = content.fittingSize.height
            panel.setFrame(NSRect(x: frame.maxX - 384, y: frame.maxY - 16 - height, width: 368, height: height), display: true)
        }
        (scheduleBanner, shownSchedule) = (panel, notice)
        panel.orderFrontRegardless()
    }

    @MainActor func controlReviewsChanged(_ notice: AstationHubManager.ControlReviewNotice, hub: AstationHubManager) {
        guard notice.current() else { return }
        if notice.count == 0 {
            if controlBannerOrigin == notice.stationOrigin { clearControlBanner() }
            return
        }
        guard inAppEnabled, notice.shouldNotify else { return }
        let generation = UUID()
        controlBannerGeneration = generation
        controlBannerOrigin = notice.stationOrigin
        let panel = controlBanner ?? NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        panel.level = .floating; panel.isOpaque = false; panel.backgroundColor = .clear
        panel.hasShadow = true; panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(rootView: ControlReviewBannerView(count: notice.count, review: { [weak self, weak hub] in
            guard let self, let hub, notice.current() else { return }
            clearControlBanner()
            controlActivityWindow?.close()
            controlActivityWindow = ControlActivityWindowController(hub: hub, stationOrigin: notice.stationOrigin)
            controlActivityWindow?.showWindow(nil)
            NSApp.activate(ignoringOtherApps: true)
        }, dismiss: { [weak self] in self?.clearControlBanner() }))
        if let frame = NSScreen.main?.visibleFrame {
            panel.setFrame(NSRect(x: frame.maxX - 424, y: frame.maxY - 440, width: 408, height: 172), display: true)
        }
        controlBanner = panel
        panel.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            if self?.controlBannerGeneration == generation { self?.clearControlBanner() }
        }
    }

    func received(userInfo: [String: Any]) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard let hint = self.verifyPush(userInfo, false) else { self.otherPush(userInfo); return }
            self.receivedVerified(hint)
        }
    }

    private func receivedVerified(_ hint: ApprovalPushHint) {
        let remove = reconciliation.receive(hint, now: Date())
        defaults.set(reconciliation.saved, forKey: resolutionsKey)
        if remove {
            if bannerKey == Self.key(hint) { banner?.orderOut(nil) }
            if hint.scope == nil {
                center.removeDeliveredNotifications(withIdentifiers: [hint.approvalID])
                center.removePendingNotificationRequests(withIdentifiers: [hint.approvalID])
            }
            // The OS may assign its own identifier to an APNs delivery.
            center.getDeliveredNotifications { [weak self] notifications in
                DispatchQueue.main.async {
                    guard let self else { return }
                    let identifiers = notifications.filter {
                        self.verifyPush($0.request.content.userInfo, true)?.cacheKey == hint.cacheKey
                    }.map { $0.request.identifier }
                    self.center.removeDeliveredNotifications(withIdentifiers: identifiers)
                }
            }
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        DispatchQueue.main.async { [weak self] in
            if ManagerRequestNotification.isManagerRequest(response.notification.request.content.userInfo) {
                if response.actionIdentifier == UNNotificationDefaultActionIdentifier { self?.openManagerRequests?() }
                completionHandler()
                return
            }
            if response.actionIdentifier == UNNotificationDefaultActionIdentifier, let self {
                let info = response.notification.request.content.userInfo
                if let hint = self.verifyPush(info, true) {
                    self.inbox.notificationHint = hint
                    self.open(hint)
                    if let entry = self.inbox.entries.first(where: { $0.target.atem_device_id == hint.atemDeviceID && $0.request.approval_id == hint.approvalID }),
                       entry.request.isAsk, entry.available, entry.resolution == nil { self.openChat(entry) } else { self.showPreferences() }
                } else { self.otherPush(info) }
            }
            completionHandler()
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        DispatchQueue.main.async { [weak self] in
            if ManagerRequestNotification.isManagerRequest(notification.request.content.userInfo) {
                completionHandler([.banner, .list, .sound]); return
            }
            guard let self, self.inAppEnabled, self.pushEnabled else {
                completionHandler([]); return
            }
            guard let hint = self.verifyPush(notification.request.content.userInfo, false) else {
                self.otherPush(notification.request.content.userInfo)
                completionHandler([]); return
            }
            let remove = self.reconciliation.receive(hint, now: Date())
            self.defaults.set(self.reconciliation.saved, forKey: self.resolutionsKey)
            let key = Self.key(hint)
            let duplicate = self.alerted.contains(key)
            if !remove && !duplicate { self.rememberAlert(key) }
            completionHandler(remove || duplicate ? [] : [.banner, .sound])
        }
    }

    private static func key(_ hint: ApprovalPushHint) -> String { hint.cacheKey }

    private func rememberAlert(_ key: String) {
        alerted.append(key)
        if alerted.count > 1024 { alerted.removeFirst(alerted.count - 1024) }
    }

    private func showInAppAlert(_ entry: ApprovalInboxEntry) {
        guard inAppEnabled, let hint = ApprovalPushHint(userInfo: ["kind": "approval", "approval_id": entry.request.approval_id,
            "atem_device_id": entry.target.atem_device_id, "session_id": entry.target.session_id]) else { return }
        let key = Self.key(hint)
        guard !alerted.contains(key), !reconciliation.receive(hint, now: Date()) else { return }
        rememberAlert(key)
        let panel = banner ?? NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(rootView: ApprovalBannerView(entry: entry, review: { [weak self] in
            self?.banner?.orderOut(nil)
            if entry.request.isAsk { self?.openChat(entry) } else { self?.showPreferences() }
        }, dismiss: { [weak self] in self?.banner?.orderOut(nil) }))
        if let frame = NSScreen.main?.visibleFrame {
            panel.setFrame(NSRect(x: frame.maxX - 384, y: frame.maxY - 176, width: 368, height: 160), display: true)
        }
        banner = panel
        bannerKey = key
        panel.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            if self?.bannerKey == key { self?.banner?.orderOut(nil) }
        }
    }
}

private struct ControlReviewBannerView: View {
    let count: Int
    let review: () -> Void
    let dismiss: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Saved stops awaiting confirmation", systemImage: "exclamationmark.shield.fill").font(.headline)
                Spacer()
                Button(action: dismiss) { Image(systemName: "xmark") }.buttonStyle(.plain).help("Dismiss alert")
            }
            Text("\(count) saved stop\(count == 1 ? "" : "s") still need\(count == 1 ? "s" : "") a signature or host confirmation.")
            HStack { Spacer(); Button("Review Control Activity", action: review).buttonStyle(.borderedProminent) }
        }.padding(16).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
    }
}

struct SignInBannerView: View {
    let signIn: () -> Void
    let dismiss: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "person.crop.circle.badge.exclamationmark").foregroundStyle(.orange)
                Text(SignedOutCard.title).font(.headline)
                Spacer()
                Button(action: dismiss) { Image(systemName: "xmark") }.buttonStyle(.plain).help("Dismiss alert")
            }
            Text("Sign in to see your hosts and agents. Until then they can’t ask you for anything on this Mac.")
                .fixedSize(horizontal: false, vertical: true)
            HStack { Spacer(); Button("Sign In", action: signIn).buttonStyle(.borderedProminent) }
        }.padding(16).frame(width: 368, alignment: .topLeading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
    }
}

private struct ScheduleBannerView: View {
    let title: String
    let text: String
    let review: () -> Void
    let dismiss: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "repeat.circle.fill").foregroundStyle(.orange)
                Text(title).font(.headline)
                Spacer()
                Button(action: dismiss) { Image(systemName: "xmark") }.buttonStyle(.plain).help("Dismiss alert")
            }
            Text(text).fixedSize(horizontal: false, vertical: true)
            HStack { Spacer(); Button("Review", action: review).buttonStyle(.borderedProminent) }
        }.padding(16).frame(width: 368, alignment: .topLeading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            .contentShape(Rectangle())
            .onTapGesture(perform: review)
    }
}

private struct PausedTaskBannerView: View {
    /// "Truck → Genie"
    let route: String
    let reason: String?
    /// The tasks that wait for a decision, this one among them.
    let count: Int
    let review: () -> Void
    let dismiss: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "pause.circle.fill").foregroundStyle(.orange)
                Text("Task paused").font(.headline)
                Spacer()
                Button(action: dismiss) { Image(systemName: "xmark") }.buttonStyle(.plain).help("Dismiss alert")
            }
            Text(route).font(.subheadline).lineLimit(1).truncationMode(.middle)
            if let reason { Text(reason).lineLimit(2) }
            HStack {
                if count > 1 { Text("\(count) tasks need your decision").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Button("Review", action: review).buttonStyle(.borderedProminent)
            }
        }.padding(16).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
    }
}

struct ApprovalBannerView: View {
    let entry: ApprovalInboxEntry
    let review: () -> Void
    let dismiss: () -> Void
    var body: some View {
        let isAsk = entry.request.isAsk
        let words = ToolWords(entry.request.tool, entry.request.summary)
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: isAsk ? AskText.symbol(isPlan: entry.request.plan != nil) : "bell.badge.fill").foregroundStyle(.tint)
                Text(isAsk ? entry.heading : "Approval requested").font(.headline)
                Spacer()
                Button(action: dismiss) { Image(systemName: "xmark") }.buttonStyle(.plain).help("Dismiss alert")
            }
            Text("\(entry.provider.capitalized) on \(entry.host)").font(.subheadline)
            Text(isAsk ? entry.title : words.detail.isEmpty ? words.name
                : words.name == entry.request.tool ? words.detail : words.name + "\n" + words.detail).lineLimit(2)
            HStack { Spacer(); Button(isAsk ? "Open Chat" : "Review request", action: review).buttonStyle(.borderedProminent) }
        }.padding(16).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
    }
}
