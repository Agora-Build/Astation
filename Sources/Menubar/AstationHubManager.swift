import CStationCore
import AppKit
import Combine
import Foundation
import Network
import AtemClient
import AstationRemote
import CryptoKit

@MainActor
struct ReminderCache<Book> {
    private var cached: (scope: String, book: Book)?

    mutating func book(for scope: String, isUncertain: (Book) -> Bool, open: () throws -> Book) throws -> Book {
        if let cached, cached.scope == scope, !isUncertain(cached.book) { return cached.book }
        // Release the old store's file lock before reading the durable checkpoint.
        cached = nil
        let book = try open()
        cached = (scope, book)
        return book
    }
}

// Hub Manager - Contains all business logic for Agora projects, tokens, etc.
class AstationHubManager: ObservableObject {
    @Published var connectedClients: [ConnectedClient] = [] {
        didSet {
            refreshDirectMigrationContexts()
            refreshSessionConnections()
            terminalConnectionsDidChange?()
        }
    }
    @Published var projects: [AgoraProject] = []
    @Published var selectedProject: AgoraProject?
    @Published var isClaudeRunning = false
    @Published var startTime = Date()
    @Published var voiceActive = false
    @Published var videoActive = false

    /// Agents reported by each Atem, keyed by clientId.
    @Published var agentsByClientId: [String: [AtemAgentInfo]] = [:]
    @Published private(set) var sessionStatusByClientId: [String: AtemSessionClient.ConnectionStatus] = [:]
    @Published private(set) var hostWorkRevision: UInt64 = 0
    @MainActor private var hostWorkClients: [String: RemoteHostWork] = [:]
    @MainActor private var hostWorkAccounts: [String: String] = [:]
    private let hostWorkJournal = AtemHostWorkJournal()
    @Published private(set) var credentialProjectSuggestions: [String] = []
    private var credentialProjectReports: [String: AtemReportedProjects] = [:]
    /// User-pinned active client ID. Overrides focus-based routing when set.
    @Published var pinnedClientId: String?
    @Published private(set) var remoteInputStatusMessage: String?
    @Published private(set) var relayOnlyPolicyStatus = "No transport policy has been requested on this Mac."
    @Published private(set) var pairingState = NativePairingState.idle
    @MainActor private var pairingSession: NativePairingSession?

    private var hubStartTime = Date()
    let sessionStore: SsoSessionStore
    let tokenProvider: SsoTokenProvider
    private(set) var accountAuth: AstationAccountAuth
    private let makeStationAccountAuth: (AccountServiceSettings, String) throws -> AstationAccountAuth
    @MainActor private var stationAuthorizations: [String: AstationAccountAuth] = [:]
    private let accountDefaults: UserDefaults
    private(set) var portalSettings: AccountServiceSettings?
    private(set) var portalAuth: AstationAccountAuth?
    @MainActor private var integrationAuth: AstationAccountAuth?
    let portalAPI: PortalAPIClient
    @Published private(set) var signedInAccount: String?
    /// The account's display name from its last verified sign-in, when Auth provides one.
    @Published private(set) var signedInName: String?
    @Published private(set) var accountSignInRequired = true
    @Published private(set) var stationAccountSignInRequired = true
    @Published private(set) var accountSignInInProgress = false
    var needsAccountSignIn: Bool { signedInAccount == nil || accountSignInRequired || stationAccountSignInRequired }
    @Published private(set) var agoraConnection: PortalAgoraConnection?
    private var projectLoadTask: Task<Void, Never>?
    @Published private var accountGeneration = UUID() {
        didSet { verifierReportTasks.values.forEach { $0.cancel() } }
    }
    var integrationAccountGeneration: UUID { accountGeneration }
    var integrationAccountChanges: AnyPublisher<Void, Never> {
        $accountGeneration.combineLatest($signedInAccount, $accountSignInRequired)
            .map { _ in () }.eraseToAnyPublisher()
    }
    private struct StationRegistrationContext: Equatable {
        let socket: String
        let account: UUID
        let origin: String
    }
    private struct StationRegistrationRefusal: LocalizedError {
        let reason: String?

        var errorDescription: String? {
            let summary = "The selected Station declined this Mac's account registration."
            let detail = reason?.split(whereSeparator: \.isWhitespace).joined(separator: " ") ?? ""
            if detail.isEmpty { return summary + " Review this Mac's registration in Settings > Security." }
            return summary + " " + String(detail.prefix(512))
        }
    }
    private var stationRegistration: StationRegistrationContext?
    private var stationRegistrationPending: StationRegistrationContext?
    private var stationRegistrationGeneration = UUID()
    private var stationRegistrationWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var configuredStationOrigin: String
    private var stationRouteAccountDuringTransition: String?

    private static func stationAccountAuth(settings: AccountServiceSettings, origin: String) throws -> AstationAccountAuth {
        let configuration = try AccountOIDCConfiguration(issuer: settings.issuer, clientID: settings.clientID,
            resource: origin, requiredScope: "astation.remote")
        let context = SHA256.hash(data: Data([settings.issuer, settings.clientID, origin].joined(separator: "|").utf8))
            .map { String(format: "%02x", $0) }.joined()
        return AstationAccountAuth(configuration: configuration,
            storage: AccountKeychainStorage(service: "build.agora.astation.station-account-v1." + context))
    }

    @MainActor func configureIntegrationRelayAuth() throws {
        guard PortalIntegrationRecord.validOrigin(stationRelayUrl) else {
            throw AccountLoginError.configuration
        }
        try configureStationAccountAuth()
    }

    @MainActor private func configureStationAccountAuth() throws {
        let origin = stationRelayUrl
        guard let settings = portalSettings else { throw AccountLoginError.configuration }
        let configuration = try AccountOIDCConfiguration(issuer: settings.issuer, clientID: settings.clientID,
            resource: origin, requiredScope: "astation.remote")
        if accountAuth.configuration == configuration, accountAuth.sharesGrant(with: portalAuth) { return }
        let reconnect = identityRelayActive
        pauseIdentityRelay()
        accountGeneration = UUID(); accountRecovery = nil
        accountAuth = try stationAuthorization(origin: origin)
        stationAccountSignInRequired = true
        if reconnect { startIdentityRelay() }
    }

    /// Reuse one refresh owner per origin, including when a retained Station
    /// becomes selected again. A token is never reused for a different origin.
    @MainActor private func stationAuthorization(origin: String) throws -> AstationAccountAuth {
        guard let settings = portalSettings, PortalIntegrationRecord.validOrigin(origin) else {
            throw AccountLoginError.configuration
        }
        let expected = try AccountOIDCConfiguration(issuer: settings.issuer, clientID: settings.clientID,
            resource: origin, requiredScope: "astation.remote")
        if let current = accountAuth.configuration, current.issuer == settings.issuer,
           current.clientID == settings.clientID, accountAuth.sharesGrant(with: portalAuth) {
            stationAuthorizations[current.resource] = accountAuth
        }
        if let existing = stationAuthorizations[origin], existing.configuration == expected { return existing }
        guard stationAuthorizations.count < 64 || stationAuthorizations[origin] != nil else {
            throw AccountLoginError.configuration
        }
        let created = try AstationAccountAuth(station: makeStationAccountAuth(settings, origin), sharingGrantWith: portalAuth)
        stationAuthorizations[origin] = created
        return created
    }

    @MainActor func prepareAccountSecurityAccess(registrationTimeout: TimeInterval = 15, allowSignIn: Bool = true,
                                                 willSignIn: () -> Void = {}) async throws {
        try Task.checkCancellation()
        try configureStationAccountAuth()
        let epoch = accountGeneration, origin = stationRelayUrl, auth = accountAuth
        guard let portal = portalAuth else { throw AccountLoginError.configuration }
        let primary = try await portal.current()
        let station = try await auth.current()
        try Task.checkCancellation()
        guard epoch == accountGeneration, origin == stationRelayUrl else { throw AccountLoginError.changed }
        // A saved Station session can identify the account to recover, but cannot
        // substitute for a fresh Portal login or authorize a different owner.
        guard let owner = signedInAccount ?? primary?.session.subject ?? station?.session.subject else {
            throw AccountLoginError.signInRequired
        }
        guard [signedInAccount, primary?.session.subject]
            .compactMap({ $0 }).allSatisfy({ $0 == owner }) else { throw AccountLoginError.changed }
        var repairedPortal = false
        defer {
            if repairedPortal, epoch == accountGeneration, origin == stationRelayUrl, signedInAccount == owner {
                loadProjects()
            }
        }
        if signedInAccount == nil || accountSignInRequired || primary == nil || primary?.refreshPending == true {
            projectLoadTask?.cancel()
            accountSignInRequired = true
            NotificationCenter.default.post(name: .accountLoginChanged, object: nil)
            do { _ = try await portal.accessToken() }
            catch AccountLoginError.signInRequired {
                guard epoch == accountGeneration, origin == stationRelayUrl else { throw AccountLoginError.changed }
                guard allowSignIn else { throw AccountLoginError.signInRequired }
                var needsBoth = station?.session.subject != owner || station?.refreshPending == true
                if !needsBoth {
                    do { _ = try await auth.accessToken(relayURL: origin) }
                    catch AccountLoginError.signInRequired { needsBoth = true }
                }
                guard epoch == accountGeneration, origin == stationRelayUrl else { throw AccountLoginError.changed }
                if needsBoth {
                    guard !accountSignInInProgress else { throw AccountLoginError.busy }
                    accountSignInInProgress = true
                    defer { accountSignInInProgress = false }
                    willSignIn()
                    let grants = try await requestAccountGrants(portal: portal, station: auth, mode: .consent)
                    guard grants.portal.subject == owner else { throw AccountLoginError.changed }
                    try await installAccountGrants(grants, portal: portal, station: auth) {
                        try Task.checkCancellation()
                        guard epoch == self.accountGeneration, origin == self.stationRelayUrl else { throw AccountLoginError.changed }
                    }
                } else {
                    try await reauthorizeAccount(portal, owner: owner, allowSignIn: true, willSignIn: willSignIn)
                }
            }
            try Task.checkCancellation()
            let recovered = try await portal.current()
            guard epoch == accountGeneration, origin == stationRelayUrl,
                  signedInAccount == nil || signedInAccount == owner,
                  recovered?.session.subject == owner else { throw AccountLoginError.changed }
            signedInAccount = owner
            signedInName = recovered?.session.profile?.name
            accountSignInRequired = false
            repairedPortal = true
            NotificationCenter.default.post(name: .accountLoginChanged, object: nil)
        }
        do {
            let currentStation = try await auth.current()
            guard epoch == accountGeneration, origin == stationRelayUrl else { throw AccountLoginError.changed }
            if let currentStation, currentStation.session.subject != owner {
                invalidateStationRegistration()
                throw AccountLoginError.signInRequired
            }
            _ = try await auth.accessToken(relayURL: origin)
        }
        catch AccountLoginError.signInRequired {
            guard epoch == accountGeneration, origin == stationRelayUrl else { throw AccountLoginError.changed }
            stationAccountSignInRequired = true
            NotificationCenter.default.post(name: .accountLoginChanged, object: nil)
            try await reauthorizeAccount(auth, owner: owner, allowSignIn: allowSignIn, willSignIn: willSignIn)
        }
        try Task.checkCancellation()
        let authorized = try await auth.current()
        guard epoch == accountGeneration, origin == stationRelayUrl, signedInAccount == owner,
              authorized?.session.subject == owner else { throw AccountLoginError.changed }
        stationAccountSignInRequired = false
        NotificationCenter.default.post(name: .accountLoginChanged, object: nil)
        let context = StationRegistrationContext(socket: identityRelaySocketGeneration, account: epoch, origin: origin)
        if identityRelayVerified, stationRegistration == context { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
                stationRegistrationWaiters[id] = continuation
                startIdentityRelay()
                registerRelayAccountIfPossible()
                DispatchQueue.main.asyncAfter(deadline: .now() + registrationTimeout) { [weak self] in
                    guard let self, let waiter = self.stationRegistrationWaiters.removeValue(forKey: id) else { return }
                    waiter.resume(throwing: RemoteRecoveryTransportError.registrationRequired)
                    self.pauseIdentityRelay()
                    self.startIdentityRelay()
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.stationRegistrationWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
            }
        }
        try Task.checkCancellation()
        guard epoch == accountGeneration, origin == stationRelayUrl, signedInAccount == owner else { throw AccountLoginError.changed }
    }

    @MainActor private func reauthorizeAccount(_ auth: AstationAccountAuth, owner: String, allowSignIn: Bool,
                                               willSignIn: () -> Void) async throws {
        try Task.checkCancellation()
        guard allowSignIn else { throw AccountLoginError.signInRequired }
        guard !accountSignInInProgress else { throw AccountLoginError.busy }
        accountSignInInProgress = true
        defer { accountSignInInProgress = false }
        let epoch = accountGeneration, origin = stationRelayUrl
        willSignIn()
        try await auth.signIn()
        try Task.checkCancellation()
        let recovered = try await auth.current()
        guard epoch == accountGeneration, origin == stationRelayUrl else { throw AccountLoginError.changed }
        guard recovered?.session.subject == owner else {
            try await auth.clearSession()
            throw AccountLoginError.changed
        }
    }

    @MainActor func prepareVerificationAccount(account: String) async throws {
        guard e2eDataAccount == account else { throw AtemIdentityError.identityChanged }
        let epoch = accountGeneration
        try await prepareAccountSecurityAccess()
        guard epoch == accountGeneration, e2eDataAccount == account else { throw AtemIdentityError.identityChanged }
    }
    private var portalProjects: [String: PortalAPIClient.Project] = [:]
    private var projectCache: PortalProjectCache?
    @Published private(set) var projectCacheUpdatedAt: Date?
    @Published private(set) var usingSavedProjects = false

    private static func makePortalAuth(settings: AccountServiceSettings?) -> AstationAccountAuth? {
        guard let settings, let config = try? settings.oidcConfiguration else { return nil }
        // Include the destination as well as the issuer/audience in credential storage isolation.
        return AstationAccountAuth(configuration: config,
            storage: AccountKeychainStorage(service: "build.agora.astation.portal-account-v1." + settings.storageContext))
    }
    let rtcManager = RTCManager()
    let authGrantController = AuthGrantController()
    let deviceSessionStore: SessionStore
    let timeSync = TimeSync()
    lazy var sessionLinkManager = SessionLinkManager(hubManager: self)
    lazy var voiceCodingManager = VoiceCodingManager(hubManager: self)
    @Published var projectLoadError: String?

    /// Opaque handle to the C core engine (VAD + signaling pipeline).
    private var coreHandle: OpaquePointer?

    /// Used by tests to inject a mock relay URL without touching UserDefaults.
    var _testRelayUrlOverride: String? = nil

    /// Guards against concurrent identity relay reconnect attempts.
    private var identityRelayActive = false
    /// Backoff is reset only after the relay verifies this Astation's key.
    private var identityRelayReconnectPolicy = IdentityRelayReconnectPolicy()
    /// Invalidates delayed retries left behind by an older socket generation.
    private var identityRelayReconnectGeneration = 0
    /// NWPathMonitor for the identity relay — fires when network becomes available,
    /// enabling immediate reconnect without polling. Created once and reused.
    private var identityRelayPathMonitor: NWPathMonitor?
    private var identityRelayAuthentication = IdentityRelayAuthenticationState()
    /// The current identity relay socket. Relay control frames are only
    /// accepted from, and binding messages only sent on, this socket. Main thread.
    private var identityRelayTask: IdentityRelaySocket?
    private var identityRelaySocketGeneration = UUID().uuidString
    private let makeIdentityRelayTask: (URL) -> IdentityRelaySocket
    private let makePairingRelayTask: (URL) -> IdentityRelaySocket
    private let makeStationProxyTask: (URLRequest) -> IdentityRelaySocket
    private let enableLocalStationProxy: Bool
    @MainActor private var localStationProxies: [String: (context: AtemTransportPolicyContext, proxy: StationLocalProxy)] = [:]
    private let workspaceNotifications: NotificationCenter
    private let screenNotifications: NotificationCenter
    /// The committed device list's genesis: nil without one, and throws while it can't be read.
    private let readRelaySessionGenesis: (@MainActor () throws -> String?)?
    /// The relay socket whose verification skipped `relaySessions` because the device list couldn't be read.
    private var relaySessionsResyncSkipped: String?
    private var accountReadAfterUnlock = false
    /// Reads that fail just after unlock retry: the Keychain can lag the unlock notice, or a read can be in flight.
    private var accountReadRetries = 0
    private var unlocksSeen = 0
    private var systemIsSleeping = false
    private var resumeRelayAfterSleep = false
    /// Installed once; relay sends resolve identityRelayTask when they execute.
    private var identityRelaySendHandlerInstalled = false
    /// True once the relay answered `relayAuthResult` registered|verified on
    /// `identityRelayTask`. Binding messages are only sent while verified. Main thread.
    private(set) var identityRelayVerified = false
    /// Relay identity key, preloaded off the main thread (Keychain / Secure Enclave).
    /// The challenge handler only signs with the cached key. Main thread.
    private let relayIdentityKeyManager: RelayIdentityKeyManager
    private let relayIdentityRepairDefaults: UserDefaults
    private var relayIdentityRepairReconnectRequested = false
    private var relayIdentityKeyRejected = false
    private var relayIdentityKeyRepairRecord: RelayIdentityKeyRepairRecord?
    @Published private(set) var relayIdentityKeyRepairPending = false
    /// A challenge that arrived while the key was still loading; answered when the
    /// load finishes (the relay allows 10 s). Main thread.
    private var pendingRelayChallenge: (challenge: String, task: IdentityRelaySocket)?
    /// Hourly expiry sweep so expired pairing sessions are unbound on the relay.
    private var sessionExpiryTimer: Timer?
    /// Relay identity problem shown in the menu (nil when fine).
    @Published var relayIdentityStatusMessage: String?
    @Published private(set) var relayAccountDevices: [RelayAccountDevice] = [] {
        didSet { refreshDirectMigrationContexts() }
    }
    @Published private(set) var relayMergeRequests: [RelayMergeRequest] = []
    @Published private(set) var relayAccountStatusMessage: String?
    @Published private(set) var relayEncryptionState: RelayEncryptionState? {
        didSet {
            refreshDirectMigrationContexts()
            if relayEncryptionState != nil, stationRouteAccountDuringTransition != nil {
                stationRouteAccountDuringTransition = nil
                MainActor.assumeIsolated { for bridge in retainedRouteRelays.values { bridge.wakeHosts() } }
            }
        }
    }
    @Published var relayEncryptionStatusMessage: String?
    private var encryptionMigrationRetryDelay: TimeInterval = 1
    private var encryptionMigrationRetryScheduled = false
    private let loadMigrationKey: (String, String?) throws -> AccountDataKey?
    private let dispatchMigration: (@escaping () -> Void) -> Void
    private struct MigrationContext {
        let account: String
        let route: AtemVerificationRoute
    }
    private let migrationContextLock = NSLock()
    private var directMigrationContexts: [String: MigrationContext] = [:]
    private var directSessionContexts: [String: AtemSessionContext] = [:]
    let atemE2EIdentity: AtemE2EIdentity
    @MainActor private var accountRecovery: AstationRecoveryCoordinator? {
        didSet { updateVerifierPolling() }
    }
    private var verifierReportTimer: Timer?
    private var verifierReportTasks: [String: Task<Void, Never>] = [:]
    private var verifierWakeGeneration = UUID()
    @MainActor private var approvalPushHints: RemotePushHints?
    @MainActor private var approvalPushScope: String?
    @MainActor private var outcomeReminders = ReminderCache<RemoteOutcomeReminders>()
    var hostOutcomesDidChange: (@MainActor (String, RemoteHostWork) -> Void)?
    @MainActor private var controlReminders = ReminderCache<RemoteControlReminders>()
    private var controlReviewTimer: Timer?
    struct ControlReviewNotice {
        let stationOrigin: String
        let count: Int
        let shouldNotify: Bool
        let current: () -> Bool
    }
    var controlReviewsDidChange: (@MainActor (ControlReviewNotice) -> Void)?
    var controlReviewNotificationsEnabled: (@MainActor () -> Bool)?

    @MainActor private func updateVerifierPolling() {
        verifierReportTasks.values.forEach { $0.cancel() }
        verifierReportTimer?.invalidate()
        verifierReportTimer = nil
        guard accountRecovery?.localVerifierOrigins.isEmpty == false else { return }
        let tick: @MainActor @Sendable () -> Void = { [weak self] in self?.pollLocalVerifier() }
        verifierReportTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { _ in
            MainActor.assumeIsolated { tick() }
        }
        pollLocalVerifier()
    }

    @MainActor func verifierContext(for coordinator: AstationRecoveryCoordinator) throws -> @MainActor @Sendable () -> Bool {
        guard !systemIsSleeping, !needsAccountSignIn, let owner = signedInAccount,
              accountRecovery === coordinator, coordinator.accountID == e2eDataAccount,
              coordinator.relayURL == stationRelayUrl else { throw AccountLoginError.changed }
        let epoch = accountGeneration, origin = stationRelayUrl, wake = verifierWakeGeneration
        return { [weak self, weak coordinator] in
            guard let self, let coordinator else { return false }
            return self.accountRecovery === coordinator && self.accountGeneration == epoch &&
                self.e2eDataAccount == coordinator.accountID && self.stationRelayUrl == origin &&
                self.signedInAccount == owner && !self.needsAccountSignIn && !self.systemIsSleeping &&
                self.verifierWakeGeneration == wake
        }
    }

    @MainActor func hostsWithLiveVerifierReports(in gate: RemoteVerifierSigningGate) -> Set<String> {
        Set(verifierHostChannels(gate, requirement: nil).keys)
    }

    @MainActor func messagingLink(for hostID: String, head: LogHead) -> AstationR9Connection? {
        let links = Array(r9Connections.values) + Array(policyR9Connections.values)
        let matching = links.filter { $0.context.account == e2eDataAccount && $0.context.device == hostID && $0.membershipHead == head }
        return matching.first { $0.reportsMessagingStatus } ?? matching.first { $0.advertisesHostMessaging == true }
            ?? matching.first { $0.advertisesHostMessaging == false }
    }

    @MainActor func messagingSessionContext(for hostID: String, account: String) -> AtemSessionContext? {
        guard account == e2eDataAccount else { return nil }
        // Filter before choosing between LAN and relay. A visible but blocked LAN
        // connection must not hide this host's authenticated relay connection.
        let routes = connectedClients.filter { client in
            client.clientType == "Atem" && client.atemId == hostID && terminalConnection(for: client.id) != nil
        }
        guard let client = AtemClientListModel.onlineClients(routes).first else { return nil }
        return sessionContext(for: client.id, atemId: hostID)
    }

    @MainActor func verifierHostChannels(_ gate: RemoteVerifierSigningGate,
                                         requirement: VerifierRequirement?) -> [String: Set<UUID>] {
        let links = Array(r9Connections.values) + Array(policyR9Connections.values)
        let current = links.filter { $0.isCurrent && $0.context.account == e2eDataAccount }
        return Dictionary(grouping: current, by: { $0.context.device }).compactMapValues { channels in
            guard channels.allSatisfy({ $0.hasLiveVerifierReport(in: gate, requirement: requirement) }) else { return nil }
            return Set(channels.map(\.generation))
        }
    }

    @MainActor func verifierTransport(current: @escaping @MainActor @Sendable () -> Bool) throws -> RemoteRecoveryHTTP {
        try verifierTransport(for: stationRelayUrl, current: current)
    }

    @MainActor func verifierTransport(for origin: String, current: @escaping @MainActor @Sendable () -> Bool) throws -> RemoteRecoveryHTTP {
        guard current(), let owner = signedInAccount else { throw AccountLoginError.changed }
        let auth = try origin == stationRelayUrl ? accountAuth : stationAuthorization(origin: origin)
        return try RemoteRecoveryHTTP(relayURL: origin, accessToken: {
            guard await current(), try await auth.current()?.session.subject == owner else { throw AccountLoginError.changed }
            let token = try await auth.accessToken(relayURL: origin)
            guard try await auth.current()?.session.subject == owner, await current() else { throw AccountLoginError.changed }
            return token
        })
    }

    @MainActor func hostMembershipCollector(for coordinator: AstationRecoveryCoordinator,
        current: @escaping () -> Bool) throws -> AstationRecoveryCoordinator.CollectMembershipCheck {
        let context = try verifierContext(for: coordinator)
        let active: @MainActor @Sendable () -> Bool = { context() && current() && !Task.isCancelled }
        let portal = try controlPortal()
        return { [weak self] request, log in
            guard let self, active() else { throw AccountLoginError.changed }
            return try await coordinator.hostMembershipVerifier(request: request, log: log, portal: portal,
                current: active, channels: self.verifierHostChannels(_:requirement:),
                transport: self.verifierTransport(for:current:))
        }
    }

    @MainActor private func pollLocalVerifier() {
        guard let coordinator = accountRecovery,
              let current = try? verifierContext(for: coordinator) else { return }
        for origin in coordinator.localVerifierOrigins where verifierReportTasks[origin] == nil {
            verifierReportTasks[origin] = Task { [weak self] in
                defer { self?.verifierReportTasks[origin] = nil }
                // A slow Station must not hold up another slot's short-lived challenge.
                try? await coordinator.answerVerifierChallenges(at: origin, current: current) { active in
                    guard let self else { throw AccountLoginError.changed }
                    return try self.verifierTransport(for: origin, current: active)
                }
            }
        }
    }

    @MainActor private func refreshBackgroundControlReviews() {
        guard !systemIsSleeping, let owner = signedInAccount, !accountSignInRequired else { return }
        do {
            let coordinator = try recoveryCoordinator()
            guard coordinator.delegatedControlsAvailable else { return }
            let epoch = accountGeneration, origin = stationRelayUrl, account = e2eDataAccount
            let current: () -> Bool = { [weak self, weak coordinator] in
                guard let self, let coordinator else { return false }
                return self.accountRecovery === coordinator && self.accountGeneration == epoch &&
                    self.stationRelayUrl == origin && self.e2eDataAccount == account &&
                    self.signedInAccount == owner && !self.accountSignInRequired &&
                    !self.systemIsSleeping
            }
            coordinator.resumeControlActivity(generation: epoch, current: current) { [weak self] sourceOrigin, log, activity in
                guard let self, current(), log.accountId() == account else { return }
                let count = RemoteControlReminders.reviewIDs(activity).count
                do {
                    let scope = account + ":" + log.genesisHash()
                    let reminders = try self.controlReminders.book(for: scope, isUncertain: { $0.storageUncertain }) {
                        let store = try RemoteRecoveryStore(controlReminderAccountID: account,
                            genesisHash: log.genesisHash(), deviceID: AstationIdentity.shared.id)
                        return try RemoteControlReminders(accountID: account,
                            genesisHash: log.genesisHash(), deviceID: AstationIdentity.shared.id,
                            checkpoint: store.read(), persist: { try store.write($0) })
                    }
                    let notify: Bool
                    if self.controlReviewNotificationsEnabled?() == true {
                        notify = try reminders.offer(stationOrigin: sourceOrigin, activity: activity,
                            now: UInt64(max(0, Date().timeIntervalSince1970 * 1000)))
                    } else { notify = false }
                    self.controlReviewsDidChange?(ControlReviewNotice(stationOrigin: sourceOrigin, count: count,
                        shouldNotify: notify, current: current))
                } catch {
                    Log.warn("[Delegated] Protected control reminders are unavailable; Control Activity remains available")
                }
            }
        } catch {
            // Background monitoring must not launch login or owner confirmation.
        }
    }

    @MainActor func takeOutcomeReminder(clientID: String, work: RemoteHostWork) -> Bool {
        guard hostWorkClients[clientID] === work, work.canReviewOutcomes, work.alertsLoaded,
              !work.loadingAlerts, let context = sessionContext(for: clientID),
              let welcome = nativeSessionClients[clientID]?.welcome,
              welcome.account_id == context.account, welcome.atem_device_id == context.device,
              let trust = welcome.host_trust_gen else { return false }
        do {
            let log = try recoveryCoordinator().channelMembership(hostID: context.device)
            guard log.accountId() == context.account, log.host(hostId: context.device)?.hostTrustGen == trust,
                  let member = log.member(deviceId: AstationIdentity.shared.id), member.kind == "native",
                  member.status == .active, member.roles.contains("control") else { return false }
            let scope = log.accountId() + ":" + log.genesisHash()
            let reminders = try outcomeReminders.book(for: scope, isUncertain: { $0.storageUncertain }) {
                let store = try RemoteRecoveryStore(outcomeAccountID: log.accountId(), genesisHash: log.genesisHash(),
                    deviceID: AstationIdentity.shared.id)
                return try RemoteOutcomeReminders(accountID: log.accountId(), genesisHash: log.genesisHash(),
                    deviceID: AstationIdentity.shared.id, checkpoint: store.read(), persist: { try store.write($0) })
            }
            return try reminders.offer(host: RemoteWorkHost(account: context.account, device: context.device, trust: trust),
                alerts: work.alerts, now: UInt64(max(0, Date().timeIntervalSince1970 * 1000)))
        } catch {
            Log.warn("[Outcomes] Protected reminder state is unavailable; authenticated outcome review remains available")
            return false
        }
    }

    @MainActor func verifyApprovalPush(_ userInfo: [AnyHashable: Any], tapped: Bool) -> ApprovalPushHint? {
        do {
            guard let (json, log, hints, now) = try pushVerificationContext(userInfo) else { return nil }
            if tapped {
                guard case .approval(let target) = try hints.target(hintJSON: json, log: log, now: now) else { return nil }
                let hint = try verifyPushHint(hintJson: json, log: log, nowMs: now, verifier: .client)
                if case .resolved = hint.state() { return ApprovalPushHint(verified: target, resolved: true) }
                return ApprovalPushHint(verified: target, resolved: false)
            }
            guard case .approval = try hints.target(hintJSON: json, log: log, now: now),
                  let notice = try hints.receive(hintJSON: json, log: log, now: now),
                  case .approval(let approval) = notice.target else { return nil }
            if case .resolved = notice.state { return ApprovalPushHint(verified: approval, resolved: true) }
            return ApprovalPushHint(verified: approval, resolved: false)
        } catch {
            Log.warn("[Approvals] Sealed notification could not be verified; reconnect for current host state")
            return nil
        }
    }

    @MainActor private func pushVerificationContext(_ userInfo: [AnyHashable: Any]) throws -> (String, MembershipLog, RemotePushHints, UInt64)? {
        guard let json = userInfo["r9_hint"] as? String, json.utf8.count <= 16_384 else { return nil }
        let parsed = try signedObjectInfo(json: json)
        guard parsed.bodyType == "atem-push-hint",
              let body = try JSONSerialization.jsonObject(with: Data(parsed.bodyJcs.utf8)) as? [String: Any],
              body["kind"] as? String != "unlock_requested",
              body["account_id"] as? String == e2eDataAccount, let host = body["host_id"] as? String else { return nil }
        let log = try recoveryCoordinator().channelMembership(hostID: host)
        let scope = log.accountId() + ":" + log.genesisHash()
        if approvalPushScope != scope {
            approvalPushHints = nil; approvalPushScope = nil
            let store = try RemoteRecoveryStore(pushAccountID: log.accountId(), genesisHash: log.genesisHash(), deviceID: AstationIdentity.shared.id)
            approvalPushHints = try RemotePushHints(accountID: log.accountId(), genesisHash: log.genesisHash(),
                deviceID: AstationIdentity.shared.id, checkpoint: store.read(), persist: { try store.write($0) })
            approvalPushScope = scope
        }
        guard let hints = approvalPushHints else { return nil }
        return (json, log, hints, UInt64(max(0, Date().timeIntervalSince1970 * 1000)))
    }

    @MainActor func isCurrentOutcomeNotification(_ notification: OutcomePushHint) -> Bool {
        notification.accountGeneration == accountGeneration && notification.station == stationRelayUrl &&
            notification.alert.accountId == e2eDataAccount
    }

    @MainActor func outcomeConnection(for notification: OutcomePushHint) -> RemoteTerminalConnection? {
        guard isCurrentOutcomeNotification(notification) else { return nil }
        for client in connectedClients {
            guard canReviewHostOutcomes(for: client.id), let session = nativeSessionClients[client.id],
                  let welcome = session.welcome, welcome.account_id == notification.alert.accountId,
                  welcome.atem_device_id == notification.alert.hostId,
                  welcome.host_trust_gen == notification.alert.hostTrustGen,
                  let link = r9Connections[client.id], link.context == session.context,
                  link.matchesOutcomeNotification(notification) else { continue }
            return link.context.route
        }
        return nil
    }

    /// A verified hint can open the review while its authenticated host is offline.
    @MainActor func handleOutcomePush(_ userInfo: [AnyHashable: Any], tapped: Bool) -> OutcomePushHint? {
        do {
            guard let (json, log, hints, now) = try pushVerificationContext(userInfo),
                  let notification = try OutcomePushHint(hintJSON: json, log: log, hints: hints, now: now,
                    tapped: tapped, memberID: AstationIdentity.shared.id, station: stationRelayUrl,
                    accountGeneration: accountGeneration) else { return nil }
            startIdentityRelay()
            if !tapped, let route = outcomeConnection(for: notification) {
                hostWorkClient(for: route.clientId)?.refreshAlerts()
            }
            return notification
        } catch {
            Log.warn("[Outcomes] Sealed hint could not be verified; reconnect for current host state")
            return nil
        }
    }

    /// A pushed `unlock_requested` hint (`r9_hint`). The custodian verifies it against the list, and only
    /// a hint it accepts for this account starts the relay.
    @MainActor func handleUnlockPush(_ userInfo: [AnyHashable: Any]) -> Bool {
        guard let json = userInfo["r9_hint"] as? String, json.utf8.count <= 16_384,
              let parsed = try? signedObjectInfo(json: json), parsed.bodyType == "atem-push-hint",
              let body = try? JSONSerialization.jsonObject(with: Data(parsed.bodyJcs.utf8)) as? [String: Any],
              body["kind"] as? String == "unlock_requested" else { return false }
        guard body["account_id"] as? String == e2eDataAccount, atemCustody.receiveHint(json) else { return true }
        startIdentityRelay()
        return true
    }

    @MainActor private func custodyScope() -> AtemCustodyController.Scope? {
        guard signedInAccount != nil, !accountSignInRequired, !systemIsSleeping, !e2eDataAccount.isEmpty,
              let coordinator = try? recoveryCoordinator(), let genesis = coordinator.committedGenesis else { return nil }
        return .init(account: e2eDataAccount, genesis: genesis, device: AstationIdentity.shared.id, station: stationRelayUrl)
    }

    @MainActor private func custodyEnvironment() -> AtemCustodyController.Environment {
        AtemCustodyController.Environment(
            scope: { [weak self] in self?.custodyScope() },
            log: { [weak self] in
                guard let self else { throw RemoteChannelError.staleLink }
                return try self.recoveryCoordinator().custodyMembership()
            },
            refreshLog: { [weak self] in
                guard let self else { throw RemoteChannelError.staleLink }
                return try await self.recoveryCoordinator().refreshCustodyMembership()
            },
            station: { [accountAuth] scope in
                try RemoteCustodyHTTP(relayURL: scope.station, accessToken: { try await accountAuth.accessToken(relayURL: scope.station) })
            },
            keys: { [atemE2EIdentity] scope in try AstationCustodyKeyProvider(identity: atemE2EIdentity, keyID: scope.device) },
            store: { scope in
                let store = try RemoteRecoveryStore(custodyAccountID: scope.account, genesisHash: scope.genesis, deviceID: scope.device)
                return (store.read, store.write)
            },
            sendLink: { [weak self] message, route in
                guard let self, self.verificationRoute(clientId: route.clientId,
                    relayConnectionId: self.identityRelayAuthentication.connectionId(for: route.clientId)) == route else { return }
                self.sendMessage(message, to: route.clientId, expectedRelayConnectionId: route.clientId.hasPrefix("relay-") ? route.connectionId : nil)
            },
            sendChannel: { [weak self] host, operation in
                guard let self else { return false }
                return self.r9Connections.values.contains {
                    $0.context.device == host && $0.context.account == self.e2eDataAccount && $0.sendUnlock(operation)
                }
            },
            present: { [weak self] prompt, decide in
                AtemVerificationUI.custodyUnlock(prompt, hostName: self?.custodyHostName(prompt.hostID) ?? prompt.hostID,
                    completion: decide)
            },
            revoke: { [weak self] host, generation in self?.removeHostAfterDenial(host, generation: generation) },
            notify: { [weak self] notice in self?.custodyNotice(notice) },
            started: { [weak self] in self?.offerPendingHostRemoval() })
    }

    @MainActor private func custodyNoticeName(_ host: String) -> String { host.isEmpty ? "A Host" : custodyHostName(host) }

    @MainActor private func custodyHostName(_ host: String) -> String {
        guard let client = connectedClients.first(where: { $0.atemId == host }) else { return host }
        return DeviceAuthentication.deviceLabel(client.hostname) + " (" + host + ")"
    }

    /// Deny and Revoke: the denial already went out; `remove_host` needs its own owner confirmation. Only
    /// once the list no longer holds the host does its pin go here, long after the answer left.
    @MainActor private func removeHostAfterDenial(_ host: String, generation: UInt64) {
        let account = e2eDataAccount, origin = stationRelayUrl, epoch = accountGeneration
        let current = { [weak self] in
            self?.e2eDataAccount == account && self?.stationRelayUrl == origin && self?.accountGeneration == epoch
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let removed = try await self.recoveryCoordinator(account: account).removeHost(host, generation: generation,
                    current: current)
                if removed { try self.atemE2EIdentity.revokeDevice(account: account, deviceId: host) }
                Log.info(removed ? "[Custody] Removed \(host) from the account after Deny and Revoke"
                    : "[Custody] \(host) was paired again since Deny and Revoke; it stays")
                self.remoteTrustDidChange()
            } catch {
                guard current() else { return }
                Log.warn("[Custody] Removing \(host) didn't finish: \(error.localizedDescription)")
                self.offerHostRemoval(host, generation: generation, reason: Self.hostRemovalReason(error))
            }
        }
    }

    /// A removal alert's own scope. The alert is modeless, so by the time a button is chosen the account,
    /// Station or saved draft may have changed: its buttons then do nothing.
    struct HostRemovalOffer {
        let account: String
        let station: String
        let epoch: UUID
        let host: String
        let generation: UInt64
        /// The alert showed this removal's saved draft, so it offers Cancel Removal.
        let saved: Bool

        init(account: String, station: String, epoch: UUID, host: String, generation: UInt64,
             pending: (hostID: String, generation: UInt64)?) {
            self.account = account; self.station = station; self.epoch = epoch
            self.host = host; self.generation = generation
            saved = pending?.hostID == host && pending?.generation == generation
        }

        /// A saved draft must still be pending; an unsaved removal starts over, which the coordinator
        /// refuses while another host's draft waits. `pending` is read only within this scope.
        func allows(account: String, station: String, epoch: UUID,
                    pending: () -> (hostID: String, generation: UInt64)?) -> Bool {
            guard account == self.account, station == self.station, epoch == self.epoch else { return false }
            guard saved else { return true }
            let draft = pending()
            return draft?.hostID == host && draft?.generation == generation
        }
    }

    /// A removal that didn't finish leaves the host on the list, where other custodians still release its
    /// key: the owner retries it, or cancels the draft it saved.
    @MainActor private func offerHostRemoval(_ host: String, generation: UInt64, reason: String) {
        let pending = try? recoveryCoordinator().pendingHostRemoval()
        var reason = reason
        if let pending, pending.hostID != host || pending.generation != generation {
            offerHostRemoval(pending.hostID, generation: pending.generation, reason: "Removing it didn't finish.")
            reason = "Removing \(custodyHostName(pending.hostID)) is still waiting: retry or cancel that first."
        }
        let offer = HostRemovalOffer(account: e2eDataAccount, station: stationRelayUrl, epoch: accountGeneration,
            host: host, generation: generation, pending: pending)
        let buttons = offer.saved ? ["Retry", "Cancel Removal", "Later"] : ["Retry", "Later"]
        AtemVerificationUI.custodyChoice(title: "Removing \(custodyHostName(host)) Didn't Finish",
            text: reason + " Until it's removed from your account, other devices can still unlock it.",
            buttons: buttons) { [weak self] choice in
            guard let self, buttons[choice] != "Later" else { return }
            guard offer.allows(account: self.e2eDataAccount, station: self.stationRelayUrl, epoch: self.accountGeneration,
                               pending: { try? self.recoveryCoordinator().pendingHostRemoval() }) else {
                Log.info("[Custody] The alert for removing \(host) is out of date; nothing changed")
                return
            }
            switch buttons[choice] {
            case "Retry": self.removeHostAfterDenial(host, generation: generation)
            case "Cancel Removal":
                do {
                    if try self.recoveryCoordinator().cancelHostRemoval(host, generation: generation) {
                        Log.info("[Custody] The owner cancelled removing \(host)")
                    }
                } catch {
                    AtemVerificationUI.custodyNotice(title: "Couldn't Cancel the Removal", text: error.localizedDescription)
                }
            default: break
            }
        }
    }

    /// A removal a failure left saved, offered again when the custodian starts.
    @MainActor private func offerPendingHostRemoval() {
        guard let pending = try? recoveryCoordinator().pendingHostRemoval() else { return }
        offerHostRemoval(pending.hostID, generation: pending.generation, reason: "Removing it didn't finish.")
    }

    private static func hostRemovalReason(_ error: Error) -> String {
        switch error as? RemoteRecoveryError {
        case .confirmationRequired?: return "The removal wasn't confirmed."
        case .busy?: return "Another account change is in progress."
        case .requiresReview?: return "Another account change is waiting, or the account's list needs review."
        default: return error.localizedDescription
        }
    }

    @MainActor private func custodyNotice(_ notice: RemoteUnlockCustodian.Notice) {
        switch notice {
        case .releaseAlarm(let alarm):
            Log.warn("[Custody] Release alarm for \(alarm.host)")
            AtemVerificationUI.custodyNotice(title: "Reset \(alarm.host)", text: alarm.text)
        case .hostCopyUnreadable(let host, let code):
            Log.warn("[Custody] \(host)'s copy for this Mac doesn't open (\(code))")
            AtemVerificationUI.custodyNotice(title: "\(host)'s Key Copy Doesn't Open",
                text: "The copy of \(host)'s storage key kept for this Mac doesn't open. Reset \(host) and rotate its key.")
        case .grantRefused(let host):
            Log.warn("[Custody] \(host) refused this Mac's grant")
            AtemVerificationUI.custodyNotice(title: "\(host) Refused the Unlock",
                text: "\(host) couldn't open its storage with the key this Mac released. Its key may have changed; try the unlock again.")
        case .checkFailing(let host, let reason):
            Log.warn("[Custody] Checking \(host)'s unlock keeps failing: \(reason)")
            AtemVerificationUI.custodyNotice(title: "Can't Check \(custodyNoticeName(host))'s Unlock",
                text: reason + " Astation keeps trying until the request expires.")
        case .failed(let host, let reason):
            Log.warn("[Custody] Unlock for \(host) stopped: \(reason)")
            AtemVerificationUI.custodyNotice(title: "\(custodyNoticeName(host))'s Unlock Didn't Complete", text: reason)
        }
    }

    @MainActor func recoveryCoordinator(account: String? = nil, relayURL: String? = nil) throws -> AstationRecoveryCoordinator {
        let account = account ?? e2eDataAccount
        let targetRelay = relayURL ?? stationRelayUrl
        if let coordinator = accountRecovery, coordinator.accountID == account, coordinator.relayURL == targetRelay { return coordinator }
        accountRecovery = nil
        let coordinator = try AstationRecoveryCoordinator(accountID: account, managerID: AstationIdentity.shared.id,
            identity: atemE2EIdentity, relayURL: targetRelay,
            accessToken: { [accountAuth] in try await accountAuth.accessToken(relayURL: targetRelay) },
            allowNewDataKey: { [weak self] in self?.e2eDataAccount == account && self?.relayEncryptionState?.mode == "off" },
            retainedControlTransport: { [weak self] origin in
                guard let self, self.e2eDataAccount == account, let owner = self.signedInAccount,
                      !self.accountSignInRequired else { throw AccountLoginError.changed }
                let authorization = try self.stationAuthorization(origin: origin)
                return try RemoteRecoveryHTTP(relayURL: origin, accessToken: {
                    guard try await authorization.current()?.session.subject == owner else {
                        throw AccountLoginError.signInRequired
                    }
                    return try await authorization.accessToken(relayURL: origin)
                })
            })
        coordinator.onMembershipCommit = { [weak self, weak coordinator] head in
            guard let self, let coordinator, self.accountRecovery === coordinator,
                  self.e2eDataAccount == account, self.stationRelayUrl == targetRelay else { return }
            self.refreshChannelsAfterMembershipCommit(head)
            self.updateVerifierPolling()
            self.resendSkippedRelaySessions()
        }
        coordinator.custodyHandover = { [weak self] log in
            guard let self else { throw RemoteChannelError.staleLink }
            return try await self.atemCustody.handover(log: log)
        }
        coordinator.onLocalVerifierSlotChange = { [weak self, weak coordinator] in
            guard let self, let coordinator, self.accountRecovery === coordinator else { return }
            self.updateVerifierPolling()
        }
        coordinator.onControlCommit = { [weak self, weak coordinator] in
            guard let self, let coordinator, self.accountRecovery === coordinator,
                  self.e2eDataAccount == account, self.stationRelayUrl == targetRelay else { return }
            for link in Array(self.r9Connections.values) + Array(self.policyR9Connections.values)
                where link.context.account == account {
                link.refreshControlRecords()
            }
        }
        accountRecovery = coordinator
        if relaySessionsResyncSkipped != nil, account == e2eDataAccount, targetRelay == stationRelayUrl {
            DispatchQueue.main.async { [weak self] in self?.resendSkippedRelaySessions() }
        }
        if coordinator.delegatedControlsAvailable, let owner = signedInAccount, portalSettings != nil {
            let epoch = integrationAccountGeneration
            let portal = try controlPortal()
            coordinator.resumeControlDelivery(portal: portal, current: { [weak self, weak coordinator] in
                guard let self, let coordinator else { return false }
                return self.accountRecovery === coordinator && self.integrationAccountGeneration == epoch
                    && self.signedInAccount == owner && !self.accountSignInRequired && self.stationRelayUrl == targetRelay
            })
        }
        return coordinator
    }

    @MainActor func controlPortal() throws -> PortalIntegrationHTTP {
        guard let settings = portalSettings, let owner = signedInAccount, !accountSignInRequired else {
            throw AccountLoginError.signInRequired
        }
        let auth = try integrationAuthorization(settings: settings)
        guard let configuration = auth.configuration else { throw AccountLoginError.configuration }
        return try PortalIntegrationHTTP(configuration: configuration, portalOrigin: settings.portalURL,
            ownerAccount: owner, accessToken: {
                guard try await auth.current()?.session.subject == owner else { throw AccountLoginError.changed }
                return try await auth.accessToken()
            })
    }

    @MainActor func integrationAuthorization(settings: AccountServiceSettings) throws -> AstationAccountAuth {
        let config = try AccountOIDCConfiguration(issuer: settings.issuer, clientID: settings.clientID,
            resource: settings.portalURL, requiredScope: "integrations:read", additionalScopes: ["integrations:approve"])
        if let integrationAuth, integrationAuth.configuration == config { return integrationAuth }
        let auth = AstationAccountAuth(configuration: config,
            storage: AccountKeychainStorage(service: "build.agora.astation.integrations-v1." + settings.storageContext))
        integrationAuth = auth
        return auth
    }

    @MainActor private func refreshChannelsAfterMembershipCommit(_ head: LogHead) {
        for (id, link) in Array(r9Connections) where link.membershipHead != head {
            guard link.context.account == e2eDataAccount,
                  sessionContext(for: id) == link.context else { continue }
            Log.info("[R9] Refreshing native channel to \(link.context.device) for committed membership seq \(head.seq)")
            refreshNativeSessionMembership(link.context)
        }
        for (id, link) in Array(policyR9Connections) where link.membershipHead != head {
            guard link.context.account == e2eDataAccount,
                  let context = transportPolicyContext(for: id, includeBinding: false),
                  context.route.deviceId == link.context.device,
                  context.route.connectionId == link.context.route.connectionId,
                  context.pairingSession == link.context.pairingSession,
                  context.transportGeneration == link.context.transportGeneration else { continue }
            policyR9Connections.removeValue(forKey: id)?.disconnect()
            transportPolicy.disconnected(clientID: id)
            openPolicyR9Channel(context)
        }
        updateTransportPolicyPresentation()
    }
    private lazy var atemVerification = AtemVerificationController(
        identity: atemE2EIdentity,
        account: { [weak self] in self?.e2eDataAccount ?? "" },
        key: { account, kid in try DataEncryptionKeyManager.shared.load(dataAccount: account, kid: kid) },
        isCurrent: { [weak self] route in self?.verificationRoute(clientId: route.clientId, relayConnectionId: self?.identityRelayAuthentication.connectionId(for: route.clientId)) == route },
        send: { [weak self] message, route in
            self?.sendMessage(message, to: route.clientId, expectedRelayConnectionId: route.clientId.hasPrefix("relay-") ? route.connectionId : nil)
            if case .deviceVerified = message {
                self?.remoteVerificationDidComplete(on: route)
            } else if case .verifyAbort = message {
                self?.remotePairingVerificationFailed(on: route)
            }
        },
        approve: AtemVerificationUI.approve,
        prepareKeys: { [weak self] account, nonce, completion in
            Task { @MainActor in
                do {
                    guard let self, self.e2eDataAccount == account else { throw AtemIdentityError.identityChanged }
                    try await self.prepareVerificationAccount(account: account)
                    completion(.success(try await self.recoveryCoordinator(account: account).pairingKeys(nonce: nonce)))
                } catch { completion(.failure(error)) }
            }
        },
        prepareHost: { [weak self] commit, reveal, keys, completion in
            Task { @MainActor in
                do {
                    guard let self, self.e2eDataAccount == commit.context.accountID else { throw AtemIdentityError.identityChanged }
                    let coordinator = try self.recoveryCoordinator(account: commit.context.accountID)
                    let approval = try await coordinator.prepareHostApproval(commit: commit, reveal: reveal, keys: keys,
                        collectVerifierReports: await coordinator.stationOffersHostMessaging())
                    var publishing: Task<Void, Never>?
                    completion(.success(AtemPreparedHostMembership(publish: { confirmedAt, current, reply in
                        publishing = Task { @MainActor in
                            do {
                                // A missing verifier context can defer the messaging key while the device still pairs.
                                let collect = approval.includesEncryptionKey ? try? self.hostMembershipCollector(for: coordinator, current: current) : nil
                                reply(.success(try await coordinator.commitHost(approval: approval, confirmedAt: confirmedAt,
                                    collect: collect, current: current)))
                            }
                            catch { reply(.failure(error)) }
                        }
                    }, cancel: {
                        publishing?.cancel()
                        Task { @MainActor in
                            do { try coordinator.cancelUnsignedHost(request: approval.review.addHost) }
                            catch { Log.warn("[Recovery] Membership preparation could not be reconciled: \(error.localizedDescription)") }
                        }
                    }, membership: approval)))
                } catch { completion(.failure(error)) }
            }
        },
        verified: { [weak self] account, genesis, host, certificate in
            MainActor.assumeIsolated {
                self?.atemCredentials.hostVerified(account: account, genesis: genesis, host: host, certificate: certificate)
            }
        }
    )
    /// Atem credentials: the Credentials panel's writes and reads, as this Mac's manager.
    @MainActor lazy var atemCredentials = AtemCredentialService(identity: atemE2EIdentity, managerID: AstationIdentity.shared.id,
        context: { [weak self] in
            guard let self else { throw AtemCredentialServiceError.unavailable("Astation is closing.") }
            guard !self.needsAccountSignIn else { throw AtemCredentialServiceError.signedOut }
            let coordinator = try self.recoveryCoordinator()
            guard let genesis = coordinator.committedGenesis else { throw AtemCredentialServiceError.noDeviceList }
            return (.init(account: coordinator.accountID, genesis: genesis, relayURL: coordinator.relayURL), coordinator)
        },
        accessToken: { [weak self] relay in
            { @MainActor [weak self] in
                guard let self else { throw AccountLoginError.signInRequired }
                return try await self.accountAuth.accessToken(relayURL: relay)
            }
        },
        reportedHosts: { [weak self] project in
            guard let self else { return [] }
            return self.credentialProjectReports.values.filter { report in
                report.account == self.e2eDataAccount && report.projects.contains { $0.lowercased() == project }
            }.map(\.deviceId)
        })
    private lazy var atemStorageKeys = AtemStorageKeyController(
        identity: atemE2EIdentity,
        account: { [weak self] in self?.e2eDataAccount ?? "" },
        isCurrent: { [weak self] route in
            self?.verificationRoute(clientId: route.clientId, relayConnectionId: self?.identityRelayAuthentication.connectionId(for: route.clientId)) == route
        },
        send: { [weak self] message, route in
            self?.sendMessage(message, to: route.clientId, expectedRelayConnectionId: route.clientId.hasPrefix("relay-") ? route.connectionId : nil)
            if case .unlockDenied(_, let revoked) = message, revoked { self?.remoteTrustDidChange() }
        },
        approve: AtemVerificationUI.unlock
    )
    @MainActor private(set) lazy var atemCustody = AtemCustodyController(environment: custodyEnvironment())

    /// Station relay URL. Priority: test override > ASTATION_RELAY_URL env var > UserDefaults > default.
    var stationRelayUrl: String {
        StationRelayURL.normalizedBase(_testRelayUrlOverride ?? SettingsWindowController.currentAstationRelayUrl)
    }

    /// Callback for broadcasting messages to all connected Atem clients.
    /// Set by AstationApp after wiring up the WebSocket server.
    var broadcastHandler: ((AstationMessage) -> Void)?

    /// Callback for sending a message to a specific client by ID.
    /// Set by AstationApp after wiring up the WebSocket server.
    var sendHandler: ((AstationMessage, String) -> Void)?
    var sendDirectChannel: ((Data, String, @escaping (Error?) -> Void) -> Void)?
    var sendDirectStationProxy: ((Data, String, Bool, @escaping (Error?) -> Void) -> Void)?
    var disconnectDirectClient: ((String) -> Void)?
    var terminalMessageHandler: ((RemoteTerminalMessage, RemoteTerminalConnection) -> Void)?
    var sessionMessageHandler: ((AtemSessionMessage, RemoteTerminalConnection) -> Void)?
    var sessionStateDidChange: ((String) -> Void)?
    var approvalSessionDidChange: ((String, AtemSessionClient, String) -> Void)?
    @Published private(set) var approvalPushRegistrationStatus: String?
    private var approvalPushRegistration: ApprovalPushRegistration?
    private var approvalPushUnregistration: ApprovalPushPlatform?
    var terminalConnectionsDidChange: (() -> Void)?
    var remoteAgentInputHandler: ((RemoteTerminalConnection, String?, String, String) -> Bool)?
    var sessionsRemovedHandler: (([String]) -> Void)?
    private var nativeSessionClients: [String: AtemSessionClient] = [:]
    @MainActor private var r9Connections: [String: AstationR9Connection] = [:]
    @MainActor private var policyR9Connections: [String: AstationR9Connection] = [:]
    @MainActor private var r9Signer: AstationChannelSigner?
    private let stationRouteCodec: RemoteStationRoute.Codec?
    private let loadStationRouteAnchor: (@MainActor (String) throws -> RemoteStationRoute.Anchor?)?
    @MainActor private var retainedRouteRelays: [String: StationRouteRelayBridge] = [:]
    @MainActor private lazy var stationRoutes: RemoteStationRouteController? = {
        guard let stationRouteCodec else { return nil }
        return RemoteStationRouteController(codec: stationRouteCodec,
            current: { [weak self] in self?.stationRouteIsCurrent($0) == true },
            token: { [weak self] context in
                guard let self, self.stationRouteIsCurrent(context) else { return nil }
                return self.deviceSessionStore.get(sessionId: context.session)?.token
            }, send: { [weak self] bytes, context in self?.sendStationRoute(bytes, context: context) },
            accepted: { [weak self] context, result in self?.stationRouteAccepted(context, result: result) })
    }()
    private let prepareR9Channel: (@MainActor (AtemSessionContext) throws -> (MembershipLog, AstationChannelSigner))?
    private var sessionTimer: Timer?
    private let sessionJournal: AtemSessionJournal
    private lazy var transportPolicy = AtemTransportPolicyController(journal: sessionJournal,
        current: { [weak self] context in self?.transportPolicyContext(for: context.route.clientId) == context },
        send: { [weak self] operation, context in
            MainActor.assumeIsolated {
                guard let self else { return nil }
                if !context.isRelay, case .hostPolicyRetry(true, _, _) = operation, self.stationRouteCodec != nil {
                    guard let route = self.stationRouteContext(clientID: context.route.clientId, connectionID: context.route.connectionId),
                          self.stationRoutes?.stagedSelection(route) != nil else { return nil }
                }
                return self.hostPolicyChannel(for: context)?.sendPolicy(operation)
            }
        }, reconnect: { [weak self] context in
            guard let self, self.transportPolicyContext(for: context.route.clientId) == context else { return }
            if context.isRelay { self.pauseIdentityRelay(); self.startIdentityRelay() }
            else { MainActor.assumeIsolated { self.requireSelectedRelay(clientID: context.route.clientId) } }
        }, directRestriction: { [weak self] context in
            MainActor.assumeIsolated {
                guard let self,
                      let route = self.stationRouteContext(clientID: context.route.clientId, connectionID: context.route.connectionId),
                      let selection = self.stationRoutes?.stagedSelection(route), selection.directBlocked else { return nil }
                return selection.policyRevision
            }
        })
    private var transportPolicyTimer: Timer?

    init(
        skipProjectLoad: Bool = false,
        deviceSessionStore: SessionStore = SessionStore(),
        sessionStore: SsoSessionStore = SsoSessionStore(),
        relayIdentityKeyManager: RelayIdentityKeyManager = RelayIdentityKeyManager(),
        relayIdentityRepairDefaults: UserDefaults = .standard,
        atemE2EIdentity: AtemE2EIdentity? = nil,
        sessionJournal: AtemSessionJournal = .persistent(),
        loadMigrationKey: @escaping (String, String?) throws -> AccountDataKey? = {
            try DataEncryptionKeyManager.shared.load(dataAccount: $0, kid: $1)
        },
        dispatchMigration: @escaping (@escaping () -> Void) -> Void = { DispatchQueue.main.async(execute: $0) },
        makeIdentityRelayTask: @escaping (URL) -> IdentityRelaySocket = { URLSession.shared.webSocketTask(with: $0) },
        makePairingRelayTask: @escaping (URL) -> IdentityRelaySocket = { URLSession.shared.webSocketTask(with: $0) },
        makeStationProxyTask: @escaping (URLRequest) -> IdentityRelaySocket = { StationLocalProxy.socket(request: $0) },
        enableLocalStationProxy: Bool = ProcessInfo.processInfo.environment["ASTATION_LOCAL_STATION_PROXY"] == "true",
        workspaceNotifications: NotificationCenter = NSWorkspace.shared.notificationCenter,
        screenNotifications: NotificationCenter = DistributedNotificationCenter.default(),
        readRelaySessionGenesis: (@MainActor () throws -> String?)? = nil,
        portalSettings: AccountServiceSettings? = try? AccountServiceSettings.load(),
        portalAuth: AstationAccountAuth? = nil,
        stationAuth: AstationAccountAuth? = nil,
        makeStationAccountAuth: ((AccountServiceSettings, String) throws -> AstationAccountAuth)? = nil,
        portalAPI: PortalAPIClient = PortalAPIClient(),
        projectCache: PortalProjectCache? = nil,
        accountDefaults: UserDefaults = .standard,
        prepareR9Channel: (@MainActor (AtemSessionContext) throws -> (MembershipLog, AstationChannelSigner))? = nil,
        stationRouteCodec: RemoteStationRoute.Codec? = .shared,
        loadStationRouteAnchor: (@MainActor (String) throws -> RemoteStationRoute.Anchor?)? = nil
    ) {
        self.prepareR9Channel = prepareR9Channel
        self.stationRouteCodec = stationRouteCodec
        self.loadStationRouteAnchor = loadStationRouteAnchor
        self.accountDefaults = accountDefaults
        let station = SettingsWindowController.currentAstationRelayUrl
        self.configuredStationOrigin = station
        let makeStationAccountAuth = makeStationAccountAuth ?? { try Self.stationAccountAuth(settings: $0, origin: $1) }
        self.makeStationAccountAuth = makeStationAccountAuth
        self.portalSettings = portalSettings
        let primary = portalAuth ?? Self.makePortalAuth(settings: portalSettings)
        self.portalAuth = primary
        let selected = stationAuth ?? portalSettings.flatMap { try? makeStationAccountAuth($0, station) }
            ?? AstationAccountAuth(defaults: accountDefaults)
        self.accountAuth = AstationAccountAuth(station: selected, sharingGrantWith: primary)
        self.portalAPI = portalAPI
        self.projectCache = projectCache ?? portalSettings.map(PortalProjectCache.init(settings:))
        self.deviceSessionStore = deviceSessionStore
        self.sessionStore = sessionStore
        self.makeIdentityRelayTask = makeIdentityRelayTask
        self.makePairingRelayTask = makePairingRelayTask
        self.makeStationProxyTask = makeStationProxyTask
        self.enableLocalStationProxy = enableLocalStationProxy
        self.workspaceNotifications = workspaceNotifications
        self.screenNotifications = screenNotifications
        self.readRelaySessionGenesis = readRelaySessionGenesis
        self.relayIdentityKeyManager = relayIdentityKeyManager
        self.relayIdentityRepairDefaults = relayIdentityRepairDefaults
        self.atemE2EIdentity = atemE2EIdentity ?? AtemE2EIdentity(storage: AtemIdentityKeychainStorage(astationId: AstationIdentity.shared.id))
        self.sessionJournal = sessionJournal
        self.loadMigrationKey = loadMigrationKey
        self.dispatchMigration = dispatchMigration
        self.tokenProvider = SsoTokenProvider(
            store: sessionStore,
            refresher: SsoNetworkRefresher(),
            ssoUrl: { SsoConfig.currentSsoUrl }
        )
        Log.info("Initializing Astation Hub Manager")
        deviceSessionStore.onSessionGranted = { [weak self] sessionId in
            self?.sendRelayBind(sessionId: sessionId)
        }
        deviceSessionStore.onSessionsRemoved = { [weak self] sessionIds in
            self?.sendRelayUnbind(sessionIds: sessionIds)
            self?.sessionsRemovedHandler?(sessionIds)
            self?.terminalConnectionsDidChange?()
        }
        setupCore()
        setupRTCManager()
        checkSessionStatus()
        if !skipProjectLoad {
            loadProjects()
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleCredentialsChanged),
            name: .credentialsChanged,
            object: nil
        )
        NotificationCenter.default.addObserver(self, selector: #selector(stationServerChanged),
            name: .serverInfoChanged, object: nil)
        workspaceNotifications.addObserver(self, selector: #selector(systemWillSleep),
            name: NSWorkspace.willSleepNotification, object: nil)
        workspaceNotifications.addObserver(self, selector: #selector(systemDidWake),
            name: NSWorkspace.didWakeNotification, object: nil)
        screenNotifications.addObserver(self, selector: #selector(screenDidUnlock),
            name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
        controlReviewTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshBackgroundControlReviews() }
        }
        self.relayIdentityKeyManager.onChange = { [weak self] state in
            self?.finishRelayIdentityKeyLoad(state)
        }
        relayIdentityKeyRepairRecord = RelayIdentityKeyRepairRecord.load(
            astationId: AstationIdentity.shared.id, relayURL: stationRelayUrl,
            defaults: relayIdentityRepairDefaults
        )
        relayIdentityKeyRepairPending = relayIdentityKeyRepairRecord != nil
        if relayIdentityKeyRepairPending {
            relayIdentityStatusMessage = "Device key recovery is paused. Complete the relay reset in Settings > Security, then reconnect."
        }
        dispatchMigration { [weak self] in self?.resumeAcceptedEncryptionMigrations() }
    }

    @objc private func handleCredentialsChanged() {
        reloadSession()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        workspaceNotifications.removeObserver(self)
        screenNotifications.removeObserver(self)
        sessionTimer?.invalidate()
        transportPolicyTimer?.invalidate()
        sessionExpiryTimer?.invalidate()
        controlReviewTimer?.invalidate()
        verifierReportTimer?.invalidate()
        verifierReportTasks.values.forEach { $0.cancel() }
        identityRelayPathMonitor?.cancel()
        identityRelayTask?.cancel(with: .goingAway, reason: nil)
        if let core = coreHandle {
            astation_core_destroy(core)
            coreHandle = nil
        }
    }

    // MARK: - Core Pipeline Setup

    private func setupCore() {
        var config = AStationCoreConfig()
        // Defaults for VAD: 16 kHz, 20 ms frames, 600 ms silence, 30 s inactivity
        config.vad_sample_rate = 16000
        config.vad_frame_duration_ms = 20
        config.vad_silence_duration_ms = 600
        config.inactivity_timeout_ms = 30000

        var callbacks = AStationCoreCallbacks()
        callbacks.on_log = { level, message, _ in
            guard let msg = message.map({ String(cString: $0) }) else { return }
            switch level {
            case ASTATION_LOG_ERROR: Log.error("[Core] \(msg)")
            case ASTATION_LOG_WARN:  Log.warn("[Core] \(msg)")
            case ASTATION_LOG_INFO:  Log.info("[Core] \(msg)")
            default:                 Log.debug("[Core] \(msg)")
            }
        }

        callbacks.on_transcription = { _, text, _, _ in
            guard let text = text.map({ String(cString: $0) }) else { return }
            Log.info("[Core] Transcription: \(text)")
        }

        // No signaling adapter for now — voice commands are routed via WebSocket
        coreHandle = astation_core_create(&config, &callbacks, nil)
        if coreHandle != nil {
            Log.info("Core engine initialized (VAD pipeline ready)")
        } else {
            Log.warn("Core engine creation returned nil — audio pipeline disabled")
        }
    }

    // MARK: - RTC Setup

    private func setupRTCManager() {
        // Wire RTC audio frames into the VAD/ASR pipeline.
        // The Agora RTC SDK delivers mic audio via on_audio_frame; forward to the core.
        rtcManager.onAudioFrame = { [weak self] data, samples, channels, sampleRate in
            guard let self = self, let core = self.coreHandle else { return }
            // Feed PCM16 audio into the VAD pipeline
            astation_core_feed_audio_frame(core, data, samples, UInt32(sampleRate))
            _ = channels // channels is implicit in sample interleaving
            // Notify voice coding manager of speech activity (for hands-free silence detection)
            self.voiceCodingManager.notifySpeechActivity()
        }

        rtcManager.onJoinSuccess = { channel, uid in
            Log.info("RTC joined channel=\(channel) uid=\(uid)")
            NotificationCenter.default.post(
                name: .rtcJoinSuccess,
                object: nil,
                userInfo: ["channel": channel, "uid": uid]
            )
        }

        rtcManager.onLeave = {
            Log.info("RTC left channel")
        }

        rtcManager.onError = { code, message in
            Log.error("RTC error \(code): \(message)")
        }

        rtcManager.onUserJoined = { uid in
            Log.info("Remote user joined: \(uid)")
        }

        rtcManager.onUserLeft = { uid in
            Log.info("Remote user left: \(uid)")
        }
        rtcManager.onTokenRenewalNeeded = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, let channel = self.rtcManager.currentChannel,
                      let appId = self.rtcManager.appId else { return }
                let uid = self.rtcManager.currentUid
                let response = await self.generateRTCToken(channel: channel, uid: Int(uid), projectId: appId)
                guard self.rtcManager.currentChannel == channel, self.rtcManager.currentUid == uid,
                      self.rtcManager.appId == appId else { return }
                self.rtcManager.renewToken(response.token)
            }
        }
    }

    /// Initialize the RTC engine using the App ID from the first available project.
    func initializeRTC(appId: String, geoFence: RTCGeoFence = .noFence) {
        do {
            try rtcManager.initialize(appId: appId, geoFence: geoFence)
            Log.info("RTC engine initialized")
        } catch {
            Log.error("Failed to initialize RTC: \(error)")
        }
    }

    /// Join an RTC channel (generates a real token and joins).
    func joinRTCChannel(
        channel: String,
        uid: Int,
        projectId: String? = nil,
        joinOptions: RTCJoinOptions = .standard
    ) {
        guard uid >= 0, uid <= Int(UInt32.max) else {
            Log.warn(" Invalid UID for RTC join: '\(uid)'")
            return
        }
        let uidNum = UInt32(uid)
        Task {
            let tokenResponse = await generateRTCToken(channel: channel, uid: uid, projectId: projectId)
            rtcManager.joinChannel(
                token: tokenResponse.token,
                channel: channel,
                uid: uidNum,
                joinOptions: joinOptions
            )
        }
    }

    /// Leave the current RTC channel and revoke all share links.
    func leaveRTCChannel() {
        Task { await sessionLinkManager.revokeAll() }
        rtcManager.leaveChannel()
    }
    
    // MARK: - Account Session

    func checkSessionStatus() {
        Log.info("[AstationHub] Account login and linked projects use Agora.Build (Settings > Account)")
    }

    func reloadSession() {
        checkSessionStatus()
        refreshProjects()
    }

    func accountSessionChanged() {
        accountGeneration = UUID()
        stationRouteAccountDuringTransition = nil
        MainActor.assumeIsolated {
            pairingSession?.contextChanged()
            stationRoutes?.invalidate()
            closeRetainedRouteRelays()
        }
        let reconnect = identityRelayActive
        pauseIdentityRelay()
        if reconnect { startIdentityRelay() }
        refreshProjects()
        registerRelayAccountIfPossible()
        NotificationCenter.default.post(name: .accountLoginChanged, object: nil)
    }

    @MainActor func signInAccount() async throws {
        try await authorizeAccount(.consent)
    }

    @MainActor func switchAccount() async throws {
        try await authorizeAccount(.selectAccount)
    }

    @MainActor private func requestAccountGrants(portal: AstationAccountAuth, station: AstationAccountAuth,
                                                 mode: AccountAuthorizationMode) async throws -> AccountSignInGrants {
        guard let settings = portalSettings, settings.portalURL == settings.resource else { throw AccountLoginError.configuration }
        return try await portal.requestAccountGrants(station: station, mode: mode)
    }

    @MainActor private func installAccountGrants(_ grants: AccountSignInGrants, portal: AstationAccountAuth,
                                                 station: AstationAccountAuth, checkContext: () throws -> Void) async throws {
        guard portal.configuration == grants.portal.configuration, station.configuration == grants.station.configuration
        else { throw AccountLoginError.changed }
        try checkContext()
        // Retire any separately authorized Station grant. The Portal item owns the new family.
        try await station.clearSession()
        try checkContext()
        try await portal.install(grants)
    }

    @MainActor private func authorizeAccount(_ mode: AccountAuthorizationMode) async throws {
        guard !accountSignInInProgress else { throw AccountLoginError.busy }
        try configureStationAccountAuth()
        guard let portal = portalAuth else { throw AccountLoginError.configuration }
        let station = accountAuth
        let origin = stationRelayUrl
        var epoch = accountGeneration
        func checkContext() throws {
            guard epoch == accountGeneration, portal === portalAuth,
                  station === accountAuth, origin == stationRelayUrl else { throw AccountLoginError.changed }
            try Task.checkCancellation()
        }

        accountSignInInProgress = true
        defer { accountSignInInProgress = false }
        let previous = try await portal.current()?.session.subject
        try checkContext()
        // A Station change can retire this attempt while Auth is still switching the
        // browser. Only discard the original primary session if it still belongs here.
        func discardPreviousAccount() async throws {
            guard let previous, portal === portalAuth,
                  try await portal.current()?.session.subject == previous, portal === portalAuth else { return }
            try await signOutAccount()
        }
        let grants: AccountSignInGrants
        do {
            grants = try await requestAccountGrants(portal: portal, station: station, mode: mode)
        } catch {
            if error as? AccountLoginError == .cancelledAfterSwitch || error is AccountSwitchError {
                try await discardPreviousAccount()
            }
            throw error
        }
        let primary = grants.portal
        do { try checkContext() } catch {
            if primary.subject != previous { try await discardPreviousAccount() }
            throw error
        }
        if primary.subject != previous {
            epoch = try await clearAccountSessions()
            try checkContext()
        }

        do {
            try await installAccountGrants(grants, portal: portal, station: station, checkContext: checkContext)
            try checkContext()
        } catch {
            if epoch == accountGeneration, error as? AccountLoginError != .cancelled {
                try await signOutAccount()
            }
            throw error
        }
        signedInAccount = primary.subject
        signedInName = primary.profile?.name
        accountSignInRequired = false
        stationAccountSignInRequired = false
        accountSessionChanged()
    }

    @MainActor func signOutAccount() async throws {
        _ = try await clearAccountSessions()
    }

    @MainActor private func clearAccountSessions() async throws -> UUID {
        accountGeneration = UUID()
        stationRouteAccountDuringTransition = nil
        stationRoutes?.invalidate(); closeRetainedRouteRelays()
        pairingSession?.contextChanged()
        let epoch = accountGeneration
        let oldPortal = portalAuth, oldRelay = accountAuth
        var retainedAuthorizations = Array(stationAuthorizations.values)
        if let integrationAuth { retainedAuthorizations.append(integrationAuth) }
        if !retainedAuthorizations.contains(where: { $0 === oldRelay }) { retainedAuthorizations.append(oldRelay) }
        projectLoadTask?.cancel()
        signedInAccount = nil; signedInName = nil; agoraConnection = nil
        accountSignInRequired = true
        stationAccountSignInRequired = true
        projects = []; selectedProject = nil; portalProjects = [:]
        projectCacheUpdatedAt = nil; usingSavedProjects = false
        try await oldPortal?.clearSession()
        try projectCache?.clear()
        guard epoch == accountGeneration else { throw AccountLoginError.changed }
        for authorization in retainedAuthorizations {
            try await authorization.clearSession()
            guard epoch == accountGeneration else { throw AccountLoginError.changed }
        }
        stationAuthorizations = [:]
        integrationAuth = nil
        accountSessionChanged()
        return accountGeneration
    }

    @MainActor func updateAccountServices(_ settings: AccountServiceSettings) async throws {
        guard settings != portalSettings else { return }
        try await signOutAccount()
        accountRecovery = nil
        settings.save(defaults: accountDefaults)
        // Environment overrides remain authoritative; show the effective values in the form.
        portalSettings = try AccountServiceSettings.load(defaults: accountDefaults)
        stationAuthorizations = [:]
        portalAuth = Self.makePortalAuth(settings: portalSettings)
        projectCache = portalSettings.map(PortalProjectCache.init(settings:))
        guard portalSettings != nil else { throw AccountLoginError.configuration }
        accountAuth = try stationAuthorization(origin: stationRelayUrl)
        accountSessionChanged()
    }

    @MainActor @objc private func stationServerChanged() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard configuredStationOrigin != stationRelayUrl else { return }
        stationRouteAccountDuringTransition = stationRouteDataAccount
        accountGeneration = UUID()
        pairingSession?.contextChanged()
        stationRoutes?.invalidate()
        pauseIdentityRelay(retainForRouting: true)
        configuredStationOrigin = stationRelayUrl
        if let auth = try? stationAuthorization(origin: stationRelayUrl) { accountAuth = auth }
        relayAccountDevices = []; relayMergeRequests = []; relayAccountStatusMessage = nil
        relayEncryptionState = nil; relayEncryptionStatusMessage = nil
        relayIdentityKeyRepairRecord = RelayIdentityKeyRepairRecord.load(
            astationId: AstationIdentity.shared.id, relayURL: stationRelayUrl, defaults: relayIdentityRepairDefaults)
        relayIdentityKeyRepairPending = relayIdentityKeyRepairRecord != nil
        relayIdentityRepairReconnectRequested = false
        startIdentityRelay()
        for bridge in retainedRouteRelays.values { bridge.wakeHosts() }
        for client in connectedClients where !client.id.hasPrefix("relay-") {
            if let route = stationRouteContext(clientID: client.id, connectionID: client.id) { stationRoutes?.selectionChanged(route) }
        }
        NotificationCenter.default.post(name: .relayAccountChanged, object: nil)
        NotificationCenter.default.post(name: .relayEncryptionChanged, object: nil)
    }

    // MARK: - Projects Management

    /// Only Portal-scoped credentials can reach the linked Agora account APIs.
    private func loadProjects() {
        projectLoadTask?.cancel()
        let epoch = accountGeneration
        let settings = portalSettings
        let auth = portalAuth
        let unlocks = unlocksSeen
        projectLoadTask = Task { @MainActor in
            do {
                guard let settings, let auth else { throw AccountLoginError.configuration }
                let record: AccountSessionRecord?
                do { record = try await auth.current() }
                catch AccountLoginError.storage {
                    // The Keychain keeps the session readable only while this Mac is unlocked.
                    guard epoch == accountGeneration, !Task.isCancelled else { return }
                    accountReadAfterUnlock = true
                    projectLoadError = AccountLoginError.storage.localizedDescription
                    Log.info("[Account] Agora.Build session unreadable, likely while this Mac is locked; reading it again after unlock")
                    NotificationCenter.default.post(name: .accountLoginChanged, object: nil)
                    // An unlock during this read found none waiting; its retries start now.
                    if unlocksSeen != unlocks { accountReadRetries = 5 }
                    if accountReadRetries > 0 {
                        accountReadRetries -= 1
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.readAccountAfterUnlock() }
                    }
                    return
                }
                guard epoch == accountGeneration, !Task.isCancelled else { return }
                accountReadAfterUnlock = false
                accountReadRetries = 0
                Log.info("[Account] Agora.Build session " + (record == nil ? "absent"
                    : record?.refreshPending == true ? "needs sign-in again: the last token refresh was interrupted" : "loaded"))
                signedInAccount = record?.session.subject
                signedInName = record?.session.profile?.name
                accountSignInRequired = record == nil || record?.refreshPending == true
                if let station = try? await accountAuth.current() {
                    guard epoch == accountGeneration, !Task.isCancelled else { return }
                    stationAccountSignInRequired = station.refreshPending || station.session.subject != record?.session.subject
                } else {
                    guard epoch == accountGeneration, !Task.isCancelled else { return }
                    stationAccountSignInRequired = true
                }
                guard record != nil else { throw AccountLoginError.signInRequired }
                registerRelayAccountIfPossible()
                if projects.isEmpty, let cached = try projectCache?.load(subject: record!.session.subject) {
                    portalProjects = Dictionary(uniqueKeysWithValues: cached.metadata.map { ($0.appId, $0) })
                    projects = cached.projects
                    selectedProject = projects.first
                    projectCacheUpdatedAt = cached.updatedAt
                    usingSavedProjects = true
                    NotificationCenter.default.post(name: .accountLoginChanged, object: nil)
                }
                let connection = try await portalAPI.connection(settings: settings, auth: auth)
                guard epoch == accountGeneration, !Task.isCancelled else { return }
                agoraConnection = connection
                guard connection.ready else { throw PortalAPIError.unavailable }
                guard connection.connected, connection.reconnect != true else { throw PortalAPIError.connectAgora }
                let fetched = try await portalAPI.projects(settings: settings, auth: auth)
                guard epoch == accountGeneration, !Task.isCancelled else { return }
                let previousMetadata = portalProjects
                let previousProjects = Dictionary(uniqueKeysWithValues: projects.map { ($0.id, $0) })
                portalProjects = Dictionary(uniqueKeysWithValues: fetched.map { ($0.appId, $0) })
                projects = fetched.map { remote in
                    let old = previousMetadata[remote.appId]?.projectId == remote.projectId ? previousProjects[remote.appId] : nil
                    return AgoraProject(id: remote.appId, name: remote.name, vendorKey: remote.appId,
                        signKey: old?.signKey ?? "", status: remote.status, created: 0)
                }
                selectedProject = projects.first(where: { $0.id == selectedProject?.id }) ?? projects.first
                projectCacheUpdatedAt = Date(); usingSavedProjects = false
                try saveProjectCache()
                projectLoadError = nil
                if let id = selectedProject?.id {
                    do { _ = try await projectWithCertificate(id: id, refresh: true) }
                    catch { if epoch == accountGeneration { projectLoadError = error.localizedDescription } }
                }
                guard epoch == accountGeneration, !Task.isCancelled else { return }
                NotificationCenter.default.post(name: .accountLoginChanged, object: nil)
            } catch {
                guard epoch == accountGeneration, !Task.isCancelled else { return }
                if error as? AccountLoginError == .signInRequired || error as? PortalAPIError == .signInRequired {
                    accountSignInRequired = true
                }
                if error as? PortalAPIError == .connectAgora {
                    agoraConnection = PortalAgoraConnection(ready: true, connect: true, connected: false, name: agoraConnection?.name)
                }
                if !projects.isEmpty, signedInAccount != nil,
                   Self.isProjectNetworkFailure(error) || error as? AccountLoginError == .signInRequired {
                    usingSavedProjects = true
                    projectLoadError = error as? AccountLoginError == .signInRequired
                        ? "Using saved projects. Sign in again to refresh online access."
                        : "Offline. Using saved projects and local token generation."
                } else {
                    projects = []; selectedProject = nil; portalProjects = [:]
                    projectCacheUpdatedAt = nil; usingSavedProjects = false
                    do { try projectCache?.clear() }
                    catch { Log.warn("[AstationHub] Could not clear the linked-project Keychain cache") }
                    projectLoadError = error.localizedDescription
                }
                NotificationCenter.default.post(name: .accountLoginChanged, object: nil)
            }
        }
    }

    private static func isProjectNetworkFailure(_ error: Error) -> Bool {
        if error as? PortalAPIError == .unavailable || error as? AccountLoginError == .unavailable { return true }
        guard let error = error as? URLError else { return false }
        return [.notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed].contains(error.code)
    }

    private func saveProjectCache() throws {
        guard let subject = signedInAccount, let updatedAt = projectCacheUpdatedAt else { return }
        try projectCache?.save(subject: subject, metadata: Array(portalProjects.values), projects: projects, updatedAt: updatedAt)
    }

    /// Cached credentials sign tokens locally, including offline. Project refresh fetches again.
    @MainActor func projectWithCertificate(id: String, refresh: Bool = false) async throws -> AgoraProject {
        guard let project = projects.first(where: { $0.id == id }) else { throw PortalAPIError.invalidResponse }
        if !refresh, !project.signKey.isEmpty { return project }
        guard let remote = portalProjects[id], let settings = portalSettings, let auth = portalAuth else {
            throw AccountLoginError.signInRequired
        }
        let epoch = accountGeneration
        let result: AgoraProject
        do {
            result = try await portalAPI.certificate(project: remote, settings: settings, auth: auth)
        } catch {
            if epoch == accountGeneration, !Task.isCancelled,
               error as? AccountLoginError == .signInRequired || error as? PortalAPIError == .signInRequired {
                accountSignInRequired = true
                NotificationCenter.default.post(name: .accountLoginChanged, object: nil)
            }
            if epoch == accountGeneration, !Task.isCancelled, !project.signKey.isEmpty, Self.isProjectNetworkFailure(error) {
                usingSavedProjects = true
                projectLoadError = "Offline. Using saved projects and local token generation."
                return project
            }
            throw error
        }
        guard epoch == accountGeneration, !Task.isCancelled,
              portalProjects[id]?.projectId == remote.projectId,
              let index = projects.firstIndex(where: { $0.id == id }) else { throw AccountLoginError.changed }
        projects[index] = result
        if selectedProject?.id == id { selectedProject = result }
        try saveProjectCache()
        return result
    }

    /// Re-fetch projects from the API (e.g. after credentials change).
    func refreshProjects() {
        loadProjects()
    }
    
    func getProjects() -> [AgoraProject] {
        return projects
    }

    /// The project to use for RTC, ConvoAI, and token generation.
    var effectiveProject: AgoraProject? {
        selectedProject ?? projects.first
    }

    func selectProject(id: String) {
        guard let project = projects.first(where: { $0.id == id }) else {
            Log.warn("[AstationHub] selectProject: no project with id \(id)")
            return
        }
        selectedProject = project
        let epoch = accountGeneration
        Task { @MainActor in
            do { _ = try await projectWithCertificate(id: id) }
            catch { if epoch == accountGeneration { projectLoadError = error.localizedDescription } }
        }
        Log.info("[AstationHub] Selected project: \(project.name)")
    }
    
    // MARK: - Token Management
    
    func generateRTCToken(channel: String, uid: String, projectId: String? = nil) async -> TokenResponse {
        guard let uidInt = Int(uid) else {
            Log.warn(" Invalid UID for RTC token generation: '\(uid)'")
            return TokenResponse(token: "", channel: channel, uid: uid, expiresIn: "0")
        }
        return await generateRTCToken(channel: channel, uid: uidInt, projectId: projectId)
    }

    func generateRTCToken(channel: String, uid: Int, projectId: String? = nil) async -> TokenResponse {
        // Find the project to get appId + appCertificate
        let project: AgoraProject?
        if let projectId = projectId {
            project = projects.first(where: { $0.id == projectId || $0.vendorKey == projectId })
        } else {
            project = effectiveProject
        }

        let authorizedProject: AgoraProject?
        if let project {
            authorizedProject = try? await projectWithCertificate(id: project.id)
        } else { authorizedProject = nil }
        guard let project = authorizedProject, !project.signKey.isEmpty else {
            Log.warn(" No project with certificate found — returning empty token")
            return TokenResponse(token: "", channel: channel, uid: String(uid), expiresIn: "0")
        }

        guard uid >= 0, uid <= Int(UInt32.max) else {
            Log.warn(" Invalid UID for RTC token generation: '\(uid)'")
            return TokenResponse(token: "", channel: channel, uid: String(uid), expiresIn: "0")
        }
        let uidNum = UInt32(uid)

        let tokenExpireSeconds: UInt32 = 3600
        let privilegeExpireSeconds: UInt32 = 3600
        let role: Int32 = 1 // publisher

        let token: String
        let tokenPtr = astation_rtc_build_token(
            project.vendorKey,
            project.signKey,
            channel,
            uidNum,
            role,
            tokenExpireSeconds,
            privilegeExpireSeconds
        )
        if let tokenPtr {
            token = String(cString: tokenPtr)
            astation_token_free(tokenPtr)
        } else {
            token = ""
        }

        if token.isEmpty {
            Log.warn(" RTC token generation failed for channel '\(channel)', uid '\(uid)'")
        } else {
            Log.info(" Generated RTC token for channel '\(channel)', uid '\(uid)'")
        }

        return TokenResponse(
            token: token,
            channel: channel,
            uid: String(uid),
            expiresIn: "\(tokenExpireSeconds)s"
        )
    }
    
    // MARK: - ConvoAI Agent Support

    /// Generate an RTC token for the ConvoAI agent (UID 1001) in the given channel.
    func generateTokenForConvoAIAgent(channel: String) async -> String? {
        let response = await generateRTCToken(channel: channel, uid: "1001")
        return response.token.isEmpty ? nil : response.token
    }

    // MARK: - Client Management

    @MainActor func setRelayOnlyPolicy(_ required: Bool) async throws {
        guard let issuer = portalSettings?.issuer, let owner = signedInAccount, !accountSignInRequired,
              PortalIntegrationRecord.validOrigin(stationRelayUrl) else { throw AccountLoginError.signInRequired }
        let epoch = accountGeneration, account = e2eDataAccount, station = stationRelayUrl
        let log = try await recoveryCoordinator().serviceMembership()
        let hosts = try log.entries().compactMap { entry -> String? in
            let body = try JSONSerialization.jsonObject(with: Data(signedObjectInfo(json: entry).bodyJcs.utf8)) as? [String: Any]
            return (body?["host"] as? [String: Any])?["host_id"] as? String
        }
        guard epoch == accountGeneration, account == e2eDataAccount, station == stationRelayUrl,
              portalSettings?.issuer == issuer, signedInAccount == owner, !accountSignInRequired else { throw AccountLoginError.changed }
        let policy = AtemTransportPolicyRecord(account: account, issuer: issuer, station: station,
            relayOnly: required, hosts: Set(hosts).filter { log.host(hostId: $0) != nil }.sorted())
        defer {
            updateTransportPolicyPresentation(); refreshSessionConnections(); refreshDirectMigrationContexts()
            for client in connectedClients {
                let connection = client.id.hasPrefix("relay-")
                    ? identityRelayAuthentication.connectionId(for: client.id) : client.id
                if let connection, let route = stationRouteContext(clientID: client.id, connectionID: connection) {
                    stationRoutes?.selectionChanged(route)
                }
                reconcileTransportPolicy(clientID: client.id)
            }
            for bridge in retainedRouteRelays.values { bridge.wakeHosts() }
        }
        try transportPolicy.set(policy, connections: connectedClients.compactMap { transportPolicyContext(for: $0.id) })
    }

    var relayOnlyPolicyRequired: Bool {
        transportPolicy.blocksDirect(account: e2eDataAccount, issuer: portalSettings?.issuer ?? "")
    }

    var relayOnlyPolicyAppliesToSelectedStation: Bool {
        transportPolicy.applies(account: e2eDataAccount, issuer: portalSettings?.issuer ?? "", station: stationRelayUrl)
    }

    var relayOnlyPolicyReady: Bool {
        transportPolicy.ready(account: e2eDataAccount, issuer: portalSettings?.issuer ?? "", station: stationRelayUrl)
    }

    private func updateTransportPolicyPresentation() {
        let status = transportPolicy.status(account: e2eDataAccount,
            issuer: portalSettings?.issuer ?? "", station: stationRelayUrl)
        if relayOnlyPolicyStatus != status { relayOnlyPolicyStatus = status }
    }

    private func transportPolicyContext(for clientID: String, includeBinding: Bool = true) -> AtemTransportPolicyContext? {
        guard !systemIsSleeping, let issuer = portalSettings?.issuer,
              let client = connectedClients.first(where: { $0.id == clientID && $0.clientType == "Atem" }),
              let sessionID = client.authenticationSessionId,
              let session = deviceSessionStore.get(sessionId: sessionID), session.isValid, session.atemId == client.atemId,
              let route = verificationRoute(clientId: clientID,
                relayConnectionId: identityRelayAuthentication.connectionId(for: clientID)) else { return nil }
        return AtemTransportPolicyContext(route: route, account: e2eDataAccount, issuer: issuer, station: stationRelayUrl,
            pairingSession: sessionID, transportGeneration: clientID.hasPrefix("relay-") ? identityRelaySocketGeneration : clientID,
            verifiedPin: try? atemE2EIdentity.credentialProjectPin(account: e2eDataAccount, deviceId: route.deviceId),
            binding: includeBinding ? MainActor.assumeIsolated {
                (r9Connections[clientID] ?? policyR9Connections[clientID])?.hostPolicyBinding
            } : nil)
    }

    private func reconcileTransportPolicy(clientID: String) {
        guard let context = transportPolicyContext(for: clientID, includeBinding: false) else { return }
        Task { @MainActor [weak self] in self?.openPolicyR9Channel(context) }
        updateTransportPolicyPresentation()
        if transportPolicyTimer == nil {
            transportPolicyTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.transportPolicy.tick()
                self.updateTransportPolicyPresentation()
            }
        }
    }
    
    func addClient(_ client: ConnectedClient, relayConnectionId: String? = nil) {
        DispatchQueue.main.async {
            if let relayConnectionId {
                guard self.identityRelayAuthentication.isAuthenticated(
                    clientId: client.id,
                    connectionId: relayConnectionId
                ) else {
                    Log.warn("[AstationHub] Ignored stale relay client registration")
                    return
                }
            }
            self.connectedClients.append(client)
            Log.info(" Client connected: \(client.id) (\(client.clientType))")

            self.reconcileTransportPolicy(clientID: client.id)

            self.sendEncryptionMode(to: client.id, relayConnectionId: relayConnectionId)

            MainActor.assumeIsolated {
                if let route = self.stationRouteContext(clientID: client.id, connectionID: relayConnectionId ?? client.id) {
                    self.stationRoutes?.selectionChanged(route)
                    if !route.direct { for bridge in self.retainedRouteRelays.values { bridge.remove(host: route.atem) } }
                }
            }

            self.broadcastInstanceList()
            self.requestAgentList(from: client.id)
        }
    }

    /// A link re-authenticating keeps its registration and channels; host verification and storage-key
    /// exchanges started under the earlier proof end, as they do at a disconnect.
    func endProofBoundOperations(clientId: String) {
        DispatchQueue.main.async {
            self.atemVerification.disconnect(clientId: clientId)
            self.atemStorageKeys.disconnect(clientId: clientId)
            MainActor.assumeIsolated { self.atemCustody.linkLost(clientId: clientId) }
        }
    }

    func removeClient(withId clientId: String) {
        DispatchQueue.main.async {
            self.atemVerification.disconnect(clientId: clientId)
            self.atemStorageKeys.disconnect(clientId: clientId)
            MainActor.assumeIsolated { self.atemCustody.linkLost(clientId: clientId) }
            self.transportPolicy.disconnected(clientID: clientId)
            MainActor.assumeIsolated { self.stationRoutes?.disconnected(client: clientId) }
            self.connectedClients.removeAll { $0.id == clientId }
            self.agentsByClientId.removeValue(forKey: clientId)
            self.sessionStatusByClientId.removeValue(forKey: clientId)
            // If the pinned client disconnected, clear the pin
            if self.pinnedClientId == clientId {
                self.pinnedClientId = nil
            }
            Log.info("🔌 Client disconnected and removed: \(clientId.prefix(8))")
            self.broadcastInstanceList()
        }
    }
    
    func getConnectedClientCount() -> Int {
        return connectedClients.count
    }
    
    // MARK: - Claude Code Integration
    
    func launchClaudeCode(withContext context: String? = nil) -> Bool {
        Log.info(" Launching Claude Code...")
        
        let task = Process()
        task.launchPath = "/usr/bin/env"
        task.arguments = ["claude"]
        
        if let context = context {
            task.arguments?.append(contentsOf: ["--prompt", context])
        }
        
        do {
            try task.run()
            DispatchQueue.main.async {
                self.isClaudeRunning = true
            }
            Log.info(" Claude Code launched successfully")
            return true
        } catch {
            Log.error(" Failed to launch Claude Code: \(error)")
            return false
        }
    }
    
    // MARK: - System Status
    
    func getSystemStatus() -> SystemStatus {
        let uptime = Date().timeIntervalSince(hubStartTime)
        
        return SystemStatus(
            connectedClients: getConnectedClientCount(),
            claudeRunning: isClaudeRunning,
            uptimeSeconds: UInt64(uptime),
            projects: projects.count
        )
    }
    
    // MARK: - Message Handling
    
    func handleMessage(
        _ message: AstationMessage,
        from clientId: String,
        relayConnectionId: String? = nil
    ) -> AstationMessage? {
        switch message {
        case .projectListRequest:
            Log.info(" Project list requested by client: \(clientId)")
            return .projectListResponse(projects: getProjects(), timestamp: Date())
            
        case .tokenRequest(let channel, let uid, let projectId):
            Log.info(" Token requested by client: \(clientId) for \(channel)/\(uid)")
            Task {
                let tokenResponse = await generateRTCToken(channel: channel, uid: uid, projectId: projectId)
                let response = AstationMessage.tokenResponse(
                    token: tokenResponse.token, channel: tokenResponse.channel,
                    uid: tokenResponse.uid, expiresIn: tokenResponse.expiresIn, timestamp: Date())
                self.sendMessage(
                    response,
                    to: clientId,
                    expectedRelayConnectionId: relayConnectionId
                )
            }
            return nil
            
        case .userCommand, .commandResponse, .claudeLaunchRequest, .claudeLaunchResponse,
             .agentInput, .voiceCommand, .voiceToggle, .voiceRequest, .voiceResponse, .agentListRequest,
             .markTaskNotify, .markTaskAssignment, .markTaskResult:
            var error = AtemSessionMessage(op: "error")
            error.code = "unsupported_version"
            return .session(error)
            
        case .statusUpdate(let status, let data):
            Log.info(" Status update from \(clientId): \(status)")
            // Capture hostname/tag from the status update to track this Atem instance
            updateClientActivity(
                clientId: clientId,
                hostname: data["hostname"],
                tag: data["tag"],
                relayConnectionId: relayConnectionId
            )
            return nil

        case .authRequest(let sessionId, let hostname, let otp, let timestamp):
            Log.info(" Auth request from \(clientId): session=\(sessionId), host=\(hostname)")
            let request = AuthRequest(sessionId: sessionId, hostname: hostname, otp: otp, timestamp: timestamp)
            DispatchQueue.main.async {
                let session = self.authGrantController.handleAuthRequest(request)
                self.handleAuthResult(session)
            }
            return nil  // Response sent asynchronously via notification

        case .agentListResponse:
            // r6.2's authenticated session registry is the only agent list.
            return nil

        case .session, .terminal, .agentChat:
            // Agent traffic is accepted exclusively through the authenticated r9 channel.
            return nil

        case .credentialProjectListResponse(let report):
            guard let context = captureMigrationContext(clientId: clientId, relayConnectionId: relayConnectionId) else { return nil }
            DispatchQueue.main.async {
                do {
                    let value = try self.atemE2EIdentity.openCredentialProjects(report, account: context.account, deviceId: context.route.deviceId)
                    guard self.e2eDataAccount == value.account else { return }
                    let key = value.account + "\0" + value.deviceId
                    if let old = self.credentialProjectReports[key], old.pin == value.pin, old.time > value.time { return }
                    self.credentialProjectReports[key] = value
                    self.refreshCredentialProjectSuggestions()
                } catch {
                    Log.warn("[AstationHub] Rejected credential project report")
                }
            }
            return nil

        case .keyRequest(let publicKey):
            DispatchQueue.main.async { [weak self] in
                guard let self, let route = self.verificationRoute(clientId: clientId, relayConnectionId: relayConnectionId) else { return }
                self.atemVerification.requestKey(publicKey: publicKey, route: route)
            }
            return nil

        case .verifyCommit(let commit):
            guard let context = captureMigrationContext(clientId: clientId, relayConnectionId: relayConnectionId) else { return nil }
            DispatchQueue.main.async { [weak self] in
                self?.atemVerification.start(commit, route: context.route, account: context.account)
            }
            return nil

        case .invalidVerifyCommit:
            guard captureMigrationContext(clientId: clientId, relayConnectionId: relayConnectionId) != nil else { return nil }
            return .verifyAbort(reason: "Invalid verification generation; upgrade Atem and retry")

        case .verifyReveal(let reveal):
            guard let context = captureMigrationContext(clientId: clientId, relayConnectionId: relayConnectionId) else { return nil }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.e2eDataAccount == context.account else { return }
                self.atemVerification.reveal(reveal, route: context.route)
            }
            return nil

        case .invalidVerifyReveal:
            guard let context = captureMigrationContext(clientId: clientId, relayConnectionId: relayConnectionId) else { return nil }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.e2eDataAccount == context.account else { return }
                self.atemVerification.rejectReveal(route: context.route)
            }
            return nil

        case .verifyAbort:
            guard let context = captureMigrationContext(clientId: clientId, relayConnectionId: relayConnectionId) else { return nil }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.e2eDataAccount == context.account else { return }
                self.atemVerification.cancel(route: context.route)
                self.remotePairingVerificationFailed(on: context.route)
            }
            return nil

        case .unlockRequest(let wire):
            DispatchQueue.main.async { [weak self] in
                guard let self, let route = self.verificationRoute(clientId: clientId, relayConnectionId: relayConnectionId) else { return }
                self.atemStorageKeys.unlock(wire, route: route)
            }
            return nil

        case .custodyUnlockRequest(let request):
            DispatchQueue.main.async { [weak self] in
                guard let self, let route = self.verificationRoute(clientId: clientId, relayConnectionId: relayConnectionId) else { return }
                MainActor.assumeIsolated { self.atemCustody.linkRequest(request, route: route) }
            }
            return nil

        case .storageKeyRotate(let wire):
            DispatchQueue.main.async { [weak self] in
                guard let self, let route = self.verificationRoute(clientId: clientId, relayConnectionId: relayConnectionId) else { return }
                self.atemStorageKeys.rotate(wire, route: route)
            }
            return nil

        case .storageKeyConfirm(let signed):
            DispatchQueue.main.async { [weak self] in
                guard let self, let route = self.verificationRoute(clientId: clientId, relayConnectionId: relayConnectionId) else { return }
                self.atemStorageKeys.settle(signed, abandoning: false, route: route)
            }
            return nil

        case .storageKeyAbandon(let signed):
            DispatchQueue.main.async { [weak self] in
                guard let self, let route = self.verificationRoute(clientId: clientId, relayConnectionId: relayConnectionId) else { return }
                self.atemStorageKeys.settle(signed, abandoning: true, route: route)
            }
            return nil

        case .encryptionMigrationComplete(let mode, let kid, let completion):
            // Freeze and persist authorization before a disconnect/reconnect can remove the route.
            guard let context = captureMigrationContext(clientId: clientId, relayConnectionId: relayConnectionId) else { return nil }
            do {
                let committed = try atemE2EIdentity.acceptMigrationCompletion(completion,
                    mode: mode, kid: kid, account: context.account, route: context.route,
                    key: loadMigrationKey(context.account, kid))
                dispatchMigration { [weak self] in
                    if let committed { self?.publishMigrationCommit(committed) }
                    self?.resumeAcceptedEncryptionMigrations()
                }
            } catch {
                let showError = { [weak self] in
                    self?.relayEncryptionStatusMessage = error.localizedDescription
                    Log.warn("[AstationHub] Rejected encryption migration completion: \(error.localizedDescription)")
                    NotificationCenter.default.post(name: .relayEncryptionChanged, object: nil)
                }
                if Thread.isMainThread { showError() } else { DispatchQueue.main.async(execute: showError) }
            }
            return nil

        default:
            Log.debug(" Unhandled message type from client: \(clientId)")
            return nil
        }
    }
    
    // MARK: - Auth Grant Flow

    func handleAuthResult(_ session: AuthSession) {
        guard let granted = session.granted else {
            Log.info("[AstationHub] Auth session \(session.request.sessionId) still pending")
            return
        }

        if granted {
            Log.info(" Auth granted for \(session.request.hostname), token: \(session.sessionToken?.prefix(8) ?? "nil")...")

            // Notify the relay server so atem login polling receives "granted".
            postGrantToRelayServer(sessionId: session.request.sessionId, otp: session.request.otp)

            let response = AstationMessage.authResponse(
                sessionId: session.request.sessionId,
                success: true,
                token: session.sessionToken,
                timestamp: Date()
            )
            broadcastAuthResponse(response, sessionId: session.request.sessionId)
        } else {
            Log.error(" Auth denied for \(session.request.hostname)")

            // Notify the relay server so atem login polling receives "denied".
            postDenyToRelayServer(sessionId: session.request.sessionId)

            let response = AstationMessage.authResponse(
                sessionId: session.request.sessionId,
                success: false,
                token: nil,
                timestamp: Date()
            )
            broadcastAuthResponse(response, sessionId: session.request.sessionId)
        }
    }

    /// POST /api/sessions/{id}/grant to the relay server so the polling atem login
    /// receives the granted status and session token.
    func postGrantToRelayServer(sessionId: String, otp: String) {
        guard let request = makeGrantRequest(sessionId: sessionId, otp: otp) else {
            return
        }

        NetworkDebugLogger.logRequest(request, label: "RelayGrant")
        URLSession.shared.dataTask(with: request) { data, response, error in
            if let error = error {
                NetworkDebugLogger.logError(error, label: "RelayGrant")
                Log.error("[AstationHub] Grant POST failed: \(error)")
                return
            }
            NetworkDebugLogger.logResponse(response, data: data, label: "RelayGrant")
            if let http = response as? HTTPURLResponse {
                Log.info("[AstationHub] Grant POST status: \(http.statusCode)")
            }
        }.resume()
    }

    /// POST /api/sessions/{id}/deny to the relay server so the polling atem login
    /// receives the denied status.
    func postDenyToRelayServer(sessionId: String) {
        guard let request = makeDenyRequest(sessionId: sessionId) else {
            return
        }

        NetworkDebugLogger.logRequest(request, label: "RelayDeny")
        URLSession.shared.dataTask(with: request) { data, response, error in
            if let error = error {
                NetworkDebugLogger.logError(error, label: "RelayDeny")
                Log.error("[AstationHub] Deny POST failed: \(error)")
                return
            }
            NetworkDebugLogger.logResponse(response, data: data, label: "RelayDeny")
            if let http = response as? HTTPURLResponse {
                Log.info("[AstationHub] Deny POST status: \(http.statusCode)")
            }
        }.resume()
    }

    func makeGrantRequest(sessionId: String, otp: String) -> URLRequest? {
        let urlString = "\(stationRelayUrl)/api/sessions/\(sessionId)/grant"
        guard let url = URL(string: urlString) else {
            Log.error("[AstationHub] Invalid grant URL: \(urlString)")
            return nil
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["otp": otp])
        return request
    }

    func makeDenyRequest(sessionId: String) -> URLRequest? {
        let urlString = "\(stationRelayUrl)/api/sessions/\(sessionId)/deny"
        guard let url = URL(string: urlString) else {
            Log.error("[AstationHub] Invalid deny URL: \(urlString)")
            return nil
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return request
    }

    private func broadcastAuthResponse(_ message: AstationMessage, sessionId: String) {
        // Post a notification so the WebSocket server can deliver the response
        // to the appropriate client(s).
        NotificationCenter.default.post(
            name: .authResponseReady,
            object: nil,
            userInfo: ["message": message, "sessionId": sessionId]
        )
    }

    // MARK: - Voice / Video Toggle (driven by global hotkeys)

    /// Toggle voice (mic mute/unmute) and broadcast state to all connected Atems.
    func toggleVoice() {
        voiceActive.toggle()

        if rtcManager.isInChannel {
            // Unmute mic when voice is active, mute when inactive
            rtcManager.muteMic(!voiceActive)
        }

        Log.info("[AstationHub] Voice toggled: \(voiceActive ? "active" : "muted")")
    }

    /// Toggle video (screen share) and broadcast state to all connected Atems.
    func toggleVideo() {
        Task { @MainActor in
            if rtcManager.isScreenSharing || rtcManager.isScreenShareStarting {
                rtcManager.stopScreenShare()
            } else if rtcManager.isInChannel {
                await rtcManager.startScreenShare(displayId: 0)
            }
            videoActive = rtcManager.isScreenSharing
            broadcastHandler?(.videoToggle(active: videoActive))
            Log.info("[AstationHub] Video toggled: \(videoActive ? "sharing" : "off")")
        }
    }

    // MARK: - Atem Instance Management

    /// Update a connected client's metadata from a status update.
    /// Keeps the name a host's welcome gave, for its list row now and for the row once it is offline.
    func learnHostName(_ name: String?, clientId: String) {
        guard let index = connectedClients.firstIndex(where: { $0.id == clientId }),
              let atemId = connectedClients[index].atemId else { return }
        let name = HostDisplayName.read(name)
        connectedClients[index].displayName = name
        deviceSessionStore.setDisplayName(name, atemId: atemId)
    }

    func updateClientActivity(
        clientId: String,
        hostname: String?,
        tag: String?,
        relayConnectionId: String? = nil
    ) {
        DispatchQueue.main.async {
            guard let index = self.connectedClients.firstIndex(where: { $0.id == clientId }) else { return }

            if let hostname = hostname {
                self.connectedClients[index].hostname = hostname
            }
            if let tag = tag {
                self.connectedClients[index].tag = tag
            }
            self.connectedClients[index].lastActivity = Date()

            // Focus follows most-recent activity
            self.updateFocus(activeClientId: clientId)
            self.requestAgentList(from: clientId)
        }

    }

    /// Mark the most-recently-active client as focused, unfocus others.
    private func updateFocus(activeClientId: String) {
        for i in connectedClients.indices {
            connectedClients[i].isFocused = (connectedClients[i].id == activeClientId)
        }
        broadcastInstanceList()
    }

    /// Build and broadcast the current Atem instance list to all clients.
    func broadcastInstanceList() {
        let instances = connectedClients.map { client in
            AtemInstanceInfo(
                id: client.id,
                hostname: client.hostname,
                tag: client.tag,
                isFocused: client.isFocused
            )
        }
        let message = AstationMessage.atemInstanceList(instances: instances)
        broadcastHandler?(message)
    }

    /// Get the currently focused Atem client, if any.
    func focusedClient() -> ConnectedClient? {
        return connectedClients.first(where: { $0.isFocused })
    }

    /// Pick the target Atem for routing: pinned → focused → first connected.
    /// Returns the client ID, or nil if no Atem is connected.
    func routeToFocusedAtem() -> String? {
        let available = supportedAtemClients
        if let pinned = pinnedClientId,
           available.contains(where: { $0.id == pinned }) {
            return pinned
        }
        return (available.first(where: \.isFocused) ?? available.first)?.id
    }

    // MARK: - Client & Agent Management

    private var stationRouteDataAccount: String { stationRouteAccountDuringTransition ?? e2eDataAccount }

    @MainActor private func stationRouteAnchor(host: String) throws -> RemoteStationRoute.Anchor? {
        if let loadStationRouteAnchor { return try loadStationRouteAnchor(host) }
        return try recoveryCoordinator(account: stationRouteDataAccount).stationRouteAnchor(hostID: host)
    }

    @MainActor private func stationRouteContext(clientID: String, connectionID: String) -> RemoteStationRoute.Context? {
        guard stationRouteCodec != nil, !systemIsSleeping,
              let client = connectedClients.first(where: { $0.id == clientID && $0.clientType == "Atem" }),
              let host = client.atemId, let sessionID = client.authenticationSessionId,
              let session = deviceSessionStore.get(sessionId: sessionID), session.atemId == host,
              let route = verificationRoute(clientId: clientID,
                relayConnectionId: clientID.hasPrefix("relay-") ? connectionID : nil),
              route.connectionId == connectionID else { return nil }
        do {
            return RemoteStationRoute.Context(client: clientID, connection: connectionID,
                transport: clientID.hasPrefix("relay-") ? identityRelaySocketGeneration : clientID,
                accountGeneration: accountGeneration, account: stationRouteDataAccount, astation: AstationIdentity.shared.id,
                atem: host, session: sessionID, station: stationRelayUrl, relayOnly: relayOnlyPolicyRequired,
                direct: !clientID.hasPrefix("relay-"), anchor: try stationRouteAnchor(host: host))
        } catch { return nil }
    }

    @MainActor private func stationRouteContext(bridge: StationRouteRelayBridge, host: String,
                                               connection: String) -> RemoteStationRoute.Context? {
        guard !systemIsSleeping, retainedRouteRelays[bridge.generation] === bridge,
              bridge.account == stationRouteDataAccount, bridge.issuer == portalSettings?.issuer,
              let session = bridge.session(host: host, connection: connection) else { return nil }
        do {
            return RemoteStationRoute.Context(client: "route-\(bridge.generation)-\(host)", connection: connection,
                transport: bridge.generation, accountGeneration: accountGeneration, account: stationRouteDataAccount,
                astation: AstationIdentity.shared.id, atem: host, session: session, station: stationRelayUrl,
                relayOnly: relayOnlyPolicyRequired, direct: false, anchor: try stationRouteAnchor(host: host))
        } catch { return nil }
    }

    @MainActor private func stationRouteIsCurrent(_ context: RemoteStationRoute.Context) -> Bool {
        if let bridge = retainedRouteRelays[context.transport] {
            return stationRouteContext(bridge: bridge, host: context.atem, connection: context.connection) == context
        }
        return stationRouteContext(clientID: context.client, connectionID: context.connection) == context
    }

    @MainActor func receiveStationRoute(_ bytes: Data, clientID: String, connectionID: String) {
        guard let context = stationRouteContext(clientID: clientID, connectionID: connectionID) else { return }
        stationRoutes?.receive(bytes, context: context)
    }

    @MainActor private func sendStationRoute(_ bytes: Data, context: RemoteStationRoute.Context) {
        guard stationRouteIsCurrent(context) else { return }
        if let bridge = retainedRouteRelays[context.transport] {
            bridge.sendPayload(bytes, host: context.atem, connection: context.connection)
        } else if context.direct {
            sendDirectChannel?(bytes, context.client, { _ in })
        } else {
            guard let socket = identityRelayTask,
                  let envelope = try? RemoteRelayEnvelope.wrap(bytes, host: context.atem, connection: context.connection),
                  let text = String(data: envelope, encoding: .utf8) else { return }
            socket.send(.string(text)) { _ in }
        }
    }

    @MainActor private func requireSelectedRelay(clientID: String) {
        guard let context = stationRouteContext(clientID: clientID, connectionID: clientID) else { return }
        stationRoutes?.requireRelay(context)
    }

    @MainActor private func stationRouteAccepted(_ context: RemoteStationRoute.Context,
                                                result: RemoteStationRoute.Acceptance) {
        guard stationRouteIsCurrent(context) else { return }
        Log.info("[StationRoute] Atem saved selected relay at routing revision \(result.revision)")
        guard retainedRouteRelays[context.transport] == nil else { return }
        if context.direct, context.relayOnly {
            guard !result.directBlocked else { return }
            guard relayOnlyPolicyAppliesToSelectedStation,
                  transportPolicyContext(for: context.client, includeBinding: false)?.verifiedPin != nil else {
                stationRoutes?.requireRelay(context); return
            }
        }
        if !context.relayOnly, result.directBlocked, let policy = transportPolicyContext(for: context.client) {
            transportPolicy.receivedChange(context: policy)
        }
        reconcileTransportPolicy(clientID: context.client)
    }

    @MainActor private func retainStationRouteRelay(_ task: IdentityRelaySocket) {
        guard !deviceSessionStore.getAllActive().isEmpty else { task.cancel(with: .goingAway, reason: nil); return }
        if retainedRouteRelays.count >= 4,
           let oldest = retainedRouteRelays.values.min(by: { $0.createdAt < $1.createdAt }) {
            retainedRouteRelays.removeValue(forKey: oldest.generation)?.close()
        }
        let generation = identityRelaySocketGeneration, account = stationRouteDataAccount, issuer = portalSettings?.issuer
        let bridge = StationRouteRelayBridge(generation: generation, account: account, issuer: issuer,
            socket: task, verified: identityRelayVerified, authentication: identityRelayAuthentication,
            clients: connectedClients.filter { $0.id.hasPrefix("relay-") }, store: deviceSessionStore,
            genesis: { [weak self] in self?.relaySessionGenesis() },
            astation: AstationIdentity.shared.id, key: { [weak self] in
                guard case .loaded(let key) = self?.relayIdentityKeyManager.state else { return nil }
                return key
            }, current: { [weak self] in
                guard let self else { return false }
                return self.stationRouteDataAccount == account && self.portalSettings?.issuer == issuer && !self.systemIsSleeping
            }, receive: { [weak self] bytes, host, _, connection in
                guard let self, let bridge = self.retainedRouteRelays[generation],
                      let context = self.stationRouteContext(bridge: bridge, host: host, connection: connection) else { return }
                self.stationRoutes?.receive(bytes, context: context)
            })
        retainedRouteRelays[generation] = bridge
        DispatchQueue.main.asyncAfter(deadline: .now() + 180) { [weak self, weak bridge] in
            guard let self, let bridge, self.retainedRouteRelays[generation] === bridge else { return }
            self.retainedRouteRelays.removeValue(forKey: generation)?.close()
        }
    }

    @MainActor private func closeRetainedRouteRelays() {
        for bridge in retainedRouteRelays.values { bridge.close() }
        retainedRouteRelays.removeAll()
    }

    var supportedAtemClients: [ConnectedClient] {
        let relayOnly = relayOnlyPolicyRequired
        return connectedClients.filter {
            $0.clientType == "Atem" && sessionStatusByClientId[$0.id]?.unsupportedVersion != true
                && (!relayOnly || $0.id.hasPrefix("relay-"))
        }
    }

    private func refreshCredentialProjectSuggestions() {
        let account = e2eDataAccount
        credentialProjectReports = credentialProjectReports.filter { _, report in
            report.account == account && (try? atemE2EIdentity.credentialProjectPin(account: account, deviceId: report.deviceId)) == report.pin
        }
        let reports = credentialProjectReports.values.sorted {
            if $0.time != $1.time { return $0.time > $1.time }
            return $0.deviceId < $1.deviceId
        }
        let projects = CredentialProject.projectLabels(reports.flatMap(\.projects))
        if projects != credentialProjectSuggestions { credentialProjectSuggestions = projects }
    }

    func requestCredentialProjects() {
        dispatchPrecondition(condition: .onQueue(.main))
        refreshCredentialProjectSuggestions()
        for client in connectedClients {
            let connection = identityRelayAuthentication.connectionId(for: client.id)
            guard let route = verificationRoute(clientId: client.id, relayConnectionId: connection),
                  (try? atemE2EIdentity.isVerified(account: e2eDataAccount, deviceId: route.deviceId)) == true else { continue }
            sendMessage(.credentialProjectListRequest, to: route.clientId,
                expectedRelayConnectionId: client.id.hasPrefix("relay-") ? route.connectionId : nil)
        }
    }

    /// Explicitly pin a client as the active routing target.
    func pinClient(id: String) {
        DispatchQueue.main.async { self.pinnedClientId = id }
    }

    /// Clear the pin, reverting to focus-based routing.
    func unpinClient() {
        DispatchQueue.main.async { self.pinnedClientId = nil }
    }


    /// Refresh the one registry shared by Connections and terminal windows.
    func requestAgentList(from clientId: String) {
        sessionClient(for: clientId)?.refresh()
    }

    @MainActor func hostWorkClient(for clientID: String) -> RemoteHostWork? {
        guard let context = sessionContext(for: clientID) else { return nil }
        let owner = context.account + "\u{0}" + context.device
        if hostWorkAccounts[clientID] == owner, let client = hostWorkClients[clientID] { return client }
        hostWorkClients[clientID]?.connected(host: nil, attachment: nil, features: [], control: false)
        let work = RemoteHostWork(load: { [hostWorkJournal] in
            try hostWorkJournal.load(account: context.account, device: context.device)
        }, save: { [hostWorkJournal] in try hostWorkJournal.save($0) }, resolutionAuthority: { [weak self] host in
            guard let self, let current = self.sessionContext(for: clientID),
                  current.account == host.account_id, current.device == host.atem_device_id,
                  AccountServerEnvironment.permitsOutcomeTest(station: self.stationRelayUrl,
                      configuredStation: self.configuredStationOrigin, host: host.atem_device_id) else { return nil }
            return self.accountGeneration
        }, send: { [weak self] json in
            guard let self, let current = self.sessionContext(for: clientID),
                  current.account == context.account, current.device == context.device else { return false }
            return self.r9Connections[clientID]?.sendHostWork(json) ?? false
        })
        work.onChange = { [weak self, weak work] in
            guard let self, let work else { return }
            self.hostWorkRevision &+= 1
            self.hostOutcomesDidChange?(clientID, work)
        }
        work.onStarted = { [weak self] _ in self?.requestAgentList(from: clientID) }
        hostWorkClients[clientID] = work
        hostWorkAccounts[clientID] = owner
        updateHostWork(clientID: clientID)
        return work
    }

    @MainActor func outcomeReviewClient(for clientID: String) -> RemoteHostWork? {
        guard let context = nativeSessionClients[clientID]?.context, context.account == e2eDataAccount,
              hostWorkAccounts[clientID] == context.account + "\u{0}" + context.device else { return nil }
        return hostWorkClients[clientID]
    }

    @MainActor func canReviewHostOutcomes(for clientID: String) -> Bool {
        guard let client = nativeSessionClients[clientID] else { return false }
        return client.hasRegistrySnapshot && client.canReviewApprovals && client.features.contains("host.alerts")
    }

    @MainActor func refreshHostOutcomeAlerts() {
        for (id, work) in hostWorkClients where canReviewHostOutcomes(for: id) {
            work.refreshAlerts()
        }
    }

    @MainActor private func updateHostWork(clientID: String) {
        let session = nativeSessionClients[clientID]
        // A verified control session owns its alert client even with the window closed.
        if canReviewHostOutcomes(for: clientID), outcomeReviewClient(for: clientID) == nil {
            _ = hostWorkClient(for: clientID)
            return
        }
        guard let work = hostWorkClients[clientID] else { return }
        let welcome = session?.hasRegistrySnapshot == true ? session?.welcome : nil
        let host = welcome.flatMap { value in
            value.account_id.flatMap { account in value.atem_device_id.flatMap { device in
                value.host_trust_gen.map { RemoteWorkHost(account: account, device: device, trust: $0) }
            } }
        }
        work.connected(host: host, attachment: welcome?.attachment_gen, features: session?.features ?? [],
            control: session?.canReviewApprovals == true)
    }

    @MainActor func validateServiceHosts(_ review: RemoteServiceReview, log: MembershipLog) throws {
        guard !review.requiredHostFeatures.isEmpty else { return }
        guard log.accountId() == e2eDataAccount, log.frozen() == nil else { throw AccountLoginError.changed }
        for hostID in review.hosts {
            guard let enrolled = log.host(hostId: hostID) else { throw AccountLoginError.changed }
            try Self.requireServiceHost(hostID, account: log.accountId(), trust: enrolled.hostTrustGen,
                features: review.requiredHostFeatures, clients: nativeSessionClients.values)
        }
    }

    @MainActor static func requireServiceHost(_ host: String, account: String, trust: UInt64,
        features: Set<String>, clients: some Sequence<AtemSessionClient>) throws {
        let current = clients.filter { client in
            guard client.canReviewApprovals, let context = client.context, let welcome = client.welcome else { return false }
            return context.account == account && context.device == host
                && welcome.account_id == account && welcome.atem_device_id == host && welcome.host_trust_gen == trust
        }
        guard !current.isEmpty else { throw StationIntegrationError.hostSessionRequired(host) }
        guard current.contains(where: { $0.features.isSuperset(of: features) }) else {
            throw StationIntegrationError.hostUpgradeRequired
        }
    }

    func localControlAPI(key: LocalAPIKey, inbox: ApprovalInbox) -> LocalControlAPI {
        LocalControlAPI(key: key, clients: { [weak self] in
            guard let self else { return [:] }
            return Dictionary(uniqueKeysWithValues: self.connectedClients.compactMap { connected in
                self.sessionClient(for: connected.id).map { (connected.id, $0) }
            })
        }, inbox: inbox, records: { [weak self] in self?.sessionJournal.snapshot.requests ?? [] })
    }

    func sessionClient(for clientId: String, atemId: String? = nil) -> AtemSessionClient? {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let context = sessionContext(for: clientId, atemId: atemId) else { return nil }
        let id = context.route.clientId
        if let client = nativeSessionClients[id] { client.connectionChanged(); return client }
        let client = AtemSessionClient(context: { [weak self] in self?.sessionContext(for: id) },
            send: { [weak self] message, route in self?.sendSessionMessage(message, to: route) ?? false },
            journal: sessionJournal,
            reconnect: { [weak self] context in self?.reconnectSessionTransport(context) ?? false },
            sendChat: { [weak self] message, route in self?.sendSessionChatMessage(message, to: route) ?? false },
            openChannel: { [weak self] context in
                Task { @MainActor in self?.openR9Channel(context) }
            }, closeChannel: { [weak self] context in
                MainActor.assumeIsolated { self?.closeR9Channel(context) }
            })
        client.onDiagnostic = { Log.warn($0) }
        nativeSessionClients[id] = client
        client.onChange = { [weak self, weak client] in
            guard let self, let client else { return }
            self.sessionStatusByClientId[id] = client.connectionStatus
            self.agentsByClientId[id] = client.hasRegistrySnapshot
                ? client.registry.values.sorted { $0.session_id < $1.session_id }.map(AtemAgentInfo.init(session:)) : []
            MainActor.assumeIsolated {
                self.updateHostWork(clientID: id)
                self.refreshLocalStationProxies()
            }
            self.sessionStateDidChange?(id)
            let host = self.connectedClients.first(where: { $0.id == id })?.label ?? "Atem"
            self.approvalSessionDidChange?(id, client, host)
        }
        client.start()
        if sessionTimer == nil {
            sessionTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                guard let self else { return }
                for client in Array(self.nativeSessionClients.values) { client.tick() }
                MainActor.assumeIsolated { for client in Array(self.hostWorkClients.values) { client.tick() } }
            }
        }
        return client
    }

    private func refreshSessionConnections() {
        MainActor.assumeIsolated {
            refreshLocalStationProxies()
            for (id, link) in Array(policyR9Connections) where !link.isCurrent {
                policyR9Connections.removeValue(forKey: id)?.disconnect()
                transportPolicy.disconnected(clientID: id)
            }
        }
        for (id, client) in Array(nativeSessionClients) {
            client.connectionChanged()
            if !connectedClients.contains(where: { $0.id == id }) {
                nativeSessionClients.removeValue(forKey: id)
                MainActor.assumeIsolated {
                    hostWorkClients.removeValue(forKey: id)?.connected(host: nil, attachment: nil, features: [], control: false)
                    hostWorkAccounts.removeValue(forKey: id)
                }
                agentsByClientId.removeValue(forKey: id)
                sessionStatusByClientId.removeValue(forKey: id)
            }
        }
    }

    // MARK: - Voice Command Routing

    /// Send a voice command to the focused Atem instance.
    /// Called by the transcription pipeline when speech-to-text produces text.
    func sendVoiceCommand(text: String, isFinal: Bool) {
        guard isFinal else { return }
        sendScopedAgentInput(clientId: routeToFocusedAtem(), agentId: nil, kind: "text", value: text)
    }

    // MARK: - Remote Agent Control

    func terminalConnection(for clientId: String, atemId: String? = nil) -> RemoteTerminalConnection? {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !systemIsSleeping else { return nil }
        guard clientId.hasPrefix("relay-") || !transportPolicy.blocksDirect(account: e2eDataAccount,
            issuer: portalSettings?.issuer ?? "") else { return nil }
        let sameTransport: (ConnectedClient) -> Bool = {
            $0.id.hasPrefix("relay-") == clientId.hasPrefix("relay-")
        }
        guard let client = connectedClients.first(where: { $0.id == clientId })
                ?? connectedClients.first(where: { atemId != nil && $0.atemId == atemId && sameTransport($0) }),
              client.clientType == "Atem", atemId == nil || client.atemId == atemId,
              let sessionId = client.authenticationSessionId,
              let authenticatedSession = deviceSessionStore.get(sessionId: sessionId),
              authenticatedSession.isValid, authenticatedSession.atemId == client.atemId,
              let deviceId = client.atemId,
              (try? atemE2EIdentity.isVerified(account: e2eDataAccount, deviceId: deviceId)) == true else { return nil }
        if client.id.hasPrefix("relay-") {
            guard identityRelayVerified,
                  let generation = identityRelayAuthentication.connectionId(for: client.id),
                  identityRelayAuthentication.isAuthenticated(clientId: client.id, connectionId: generation) else { return nil }
            return RemoteTerminalConnection(clientId: client.id, connectionId: generation)
        }
        return RemoteTerminalConnection(clientId: client.id, connectionId: client.id)
    }

    func remoteAccessBlockReason(for clientId: String) -> RemoteAccessBlockReason? {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let client = connectedClients.first(where: { $0.id == clientId }), client.clientType == "Atem" else { return .offline }
        guard let sessionId = client.authenticationSessionId,
              let session = deviceSessionStore.get(sessionId: sessionId), session.isValid,
              let deviceId = client.atemId, session.atemId == deviceId else { return .authenticationRequired }
        do {
            guard try atemE2EIdentity.isVerified(account: e2eDataAccount, deviceId: deviceId) else { return .verificationRequired }
        } catch { return .identityUnavailable }
        if !clientId.hasPrefix("relay-"), transportPolicy.blocksDirect(account: e2eDataAccount,
            issuer: portalSettings?.issuer ?? "") { return .selectedRelayRequired }
        return terminalConnection(for: clientId) == nil ? .authenticationRequired : nil
    }

    private func remoteTrustDidChange() {
        refreshDirectMigrationContexts()
        refreshSessionConnections()
        for client in connectedClients where client.clientType == "Atem" {
            reconcileTransportPolicy(clientID: client.id)
            _ = sessionClient(for: client.id)
        }
        agentsByClientId = agentsByClientId.filter { terminalConnection(for: $0.key) != nil }
        objectWillChange.send()
        terminalConnectionsDidChange?()
    }

    func remoteVerificationDidComplete(on route: AtemVerificationRoute) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard verificationRoute(clientId: route.clientId,
                  relayConnectionId: route.clientId.hasPrefix("relay-") ? route.connectionId : nil) == route,
              let context = sessionContext(for: route.clientId), context.device == route.deviceId else { return }
        remoteTrustDidChange()
        requestRelayEncryptionState()
        nativeSessionClients[route.clientId]?.verificationDidComplete(context: context)
        MainActor.assumeIsolated {
            pairingSession?.verificationCompleted(.init(device: route.deviceId,
                session: context.pairingSession, connection: route.connectionId))
        }
    }

    private func remotePairingVerificationFailed(on route: AtemVerificationRoute) {
        guard let session = connectedClients.first(where: { $0.id == route.clientId })?.authenticationSessionId else { return }
        MainActor.assumeIsolated {
            pairingSession?.verificationFailed(.init(device: route.deviceId, session: session, connection: route.connectionId))
        }
    }

    private func remotePairingConnectionClosed(clientId: String, connectionId: String) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard clientId.hasPrefix("relay-") else { return }
        MainActor.assumeIsolated {
            pairingSession?.identityConnectionClosed(device: String(clientId.dropFirst("relay-".count)), connection: connectionId)
        }
    }

    @discardableResult
    func sendTerminalMessage(_ message: RemoteTerminalMessage, to route: RemoteTerminalConnection) -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        guard terminalConnection(for: route.clientId) == route, sendHandler != nil else { return false }
        guard case .bound(_, let binding) = message,
              let client = nativeSessionClients[route.clientId], client.phase == .ready,
              binding.attachment_gen == client.welcome?.attachment_gen,
              binding == client.binding(for: binding.target, mutation: binding.lease_epoch != nil) else { return false }
        return MainActor.assumeIsolated { r9Connections[route.clientId]?.send(.terminal(message)) ?? false }
    }

    func sessionContext(for clientId: String, atemId: String? = nil) -> AtemSessionContext? {
        guard let route = terminalConnection(for: clientId, atemId: atemId),
              let client = connectedClients.first(where: { $0.id == route.clientId }),
              let device = client.atemId, let session = client.authenticationSessionId else { return nil }
        return AtemSessionContext(route: route, account: e2eDataAccount, device: device, pairingSession: session,
            transportGeneration: clientId.hasPrefix("relay-") ? identityRelaySocketGeneration : route.connectionId)
    }

    @discardableResult
    func sendSessionMessage(_ message: AtemSessionMessage, to route: RemoteTerminalConnection) -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        guard sessionContext(for: route.clientId)?.route == route, sendHandler != nil,
              (try? message.validate()) != nil else { return false }
        return MainActor.assumeIsolated { r9Connections[route.clientId]?.send(.session(message)) ?? false }
    }

    private func sendSessionChatMessage(_ message: AgentChatWire, to route: RemoteTerminalConnection) -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        guard sessionContext(for: route.clientId)?.route == route, sendHandler != nil else { return false }
        return MainActor.assumeIsolated { r9Connections[route.clientId]?.send(.agentChat(message)) ?? false }
    }

    @MainActor private func openR9Channel(_ context: AtemSessionContext) {
        guard sessionContext(for: context.route.clientId) == context else { return }
        closeR9Channel(context)
        policyR9Connections.removeValue(forKey: context.route.clientId)?.disconnect()
        transportPolicy.disconnected(clientID: context.route.clientId)
        let generation = UUID()
        do {
            let (log, signer) = try channelPreparation(context)
            let link = AstationR9Connection(context: context,
                current: { [weak self] in
                    self?.sessionContext(for: context.route.clientId) == context
                        && self?.r9Connections[context.route.clientId]?.generation == generation
                },
                write: { [weak self] bytes, completion in
                    guard let self, self.sessionContext(for: context.route.clientId) == context else {
                        completion(RemoteChannelError.staleLink); return
                    }
                    self.writeR9Envelope(bytes, context: context, completion: completion)
                }, welcomed: { [weak self] welcome in
                    self?.nativeSessionClients[context.route.clientId]?.channelWelcomed(welcome, from: context.route)
                    self?.learnHostName(welcome.display_name, clientId: context.route.clientId)
                }, receive: { [weak self] message in
                    self?.receiveR9Application(message, context: context)
                }, failed: { [weak self] message, unsupported in
                    guard let self, self.r9Connections[context.route.clientId]?.generation == generation else { return }
                    self.transportPolicy.disconnected(clientID: context.route.clientId)
                    self.updateTransportPolicyPresentation()
                    self.nativeSessionClients[context.route.clientId]?.channelFailed(message, unsupported: unsupported)
                }, refreshMembership: { [weak self] head in
                    self?.refreshR9Membership(context, requiredHead: head)
                }, authorizationChanged: { [weak self] stage in
                    self?.nativeSessionClients[context.route.clientId]?.channelAuthorizationStarted(
                        context: context, waitingForForeground: stage == .waitingForForeground)
                }, handshakeStarted: { [weak self] in
                    self?.nativeSessionClients[context.route.clientId]?.channelHandshakeStarted(context: context)
                }, policyWelcomed: { [weak self] in
                    self?.hostPolicyWelcomed(clientID: context.route.clientId, generation: generation)
                }, policyEvent: { [weak self] event, confirmed in
                    self?.receiveHostPolicy(event, confirmed: confirmed, clientID: context.route.clientId, generation: generation)
                }, hostWorkEvent: { [weak self] json in
                    self?.hostWorkClients[context.route.clientId]?.receive(json) ?? false
                }, unlockEvent: { [weak self] event in
                    guard let self, context.account == self.e2eDataAccount else { return false }
                    switch event {
                    case .ready: self.atemCustody.channelReady(host: context.device); return true
                    case .message(let op, let json): return self.atemCustody.channelEvent(host: context.device, op: op, json: json)
                    }
                }, signedHostControls: { [weak self] log in
                    guard let self, self.sessionContext(for: context.route.clientId) == context,
                          let coordinator = self.accountRecovery, coordinator.accountID == context.account,
                          coordinator.relayURL == self.stationRelayUrl else { throw RemoteChannelError.staleLink }
                    return try coordinator.signedHostControls(for: log)
                }, generation: generation)
            r9Connections[context.route.clientId] = link
            nativeSessionClients[context.route.clientId]?.channelAuthorizationStarted(context: context)
            try link.start(identity: ClientIdentity(kind: .native, deviceId: AstationIdentity.shared.id,
                keyId: AstationIdentity.shared.id, grantJson: nil), log: log, signer: signer)
        } catch {
            nativeSessionClients[context.route.clientId]?.channelFailed(
                "r9 account membership is unavailable. Complete recovery setup and verify this Atem with an r9 build.")
        }
    }

    @MainActor private func writeR9Envelope(_ bytes: Data, context: AtemSessionContext, completion: @escaping (Error?) -> Void) {
        if context.route.clientId.hasPrefix("relay-") {
            guard let socket = identityRelayTask, identityRelayVerified,
                  identityRelayAuthentication.isAuthenticated(clientId: context.route.clientId, connectionId: context.route.connectionId),
                  let wrapped = try? RemoteRelayEnvelope.wrap(bytes, host: context.device, connection: context.route.connectionId),
                  let text = String(data: wrapped, encoding: .utf8) else { completion(RemoteChannelError.staleLink); return }
            socket.send(.string(text), completionHandler: { completion($0) })
        } else if let send = sendDirectChannel { send(bytes, context.route.clientId, completion) }
        else { completion(RemoteChannelError.staleLink) }
    }

    @MainActor private func channelPreparation(_ context: AtemSessionContext) throws -> (MembershipLog, AstationChannelSigner) {
        if let prepareR9Channel { return try prepareR9Channel(context) }
        let log = try recoveryCoordinator(account: context.account).channelMembership(hostID: context.device)
        if r9Signer == nil { r9Signer = try AstationChannelSigner(identity: atemE2EIdentity, keyID: AstationIdentity.shared.id) }
        return (log, r9Signer!)
    }

    @MainActor private func openPolicyR9Channel(_ policyContext: AtemTransportPolicyContext) {
        let id = policyContext.route.clientId
        guard transportPolicyContext(for: id, includeBinding: false) == policyContext, policyContext.verifiedPin != nil,
              let intent = transportPolicy.policy(account: policyContext.account, issuer: policyContext.issuer),
              intent.station == policyContext.station, !sessionJournal.loadFailed else { return }
        if !policyContext.isRelay, intent.relayOnly, stationRouteCodec != nil {
            guard let route = stationRouteContext(clientID: id, connectionID: policyContext.route.connectionId),
                  stationRoutes?.stagedSelection(route) != nil else { return }
        }
        // Session and policy operations share one attachment. Atem admits only one init per second per host link.
        if let context = sessionContext(for: id), policyContext.matches(context) {
            if let link = hostPolicyChannel(for: policyContext) {
                hostPolicyWelcomed(clientID: id, generation: link.generation)
            } else {
                _ = sessionClient(for: id)
            }
            return
        }
        if let previous = policyR9Connections[id], previous.isCurrent {
            if let ready = transportPolicyContext(for: id) { transportPolicy.authenticated(ready) }
            return
        }
        policyR9Connections.removeValue(forKey: id)?.disconnect()
        transportPolicy.disconnected(clientID: id)
        let context = AtemSessionContext(route: RemoteTerminalConnection(clientId: id, connectionId: policyContext.route.connectionId),
            account: policyContext.account, device: policyContext.route.deviceId, pairingSession: policyContext.pairingSession,
            transportGeneration: policyContext.transportGeneration)
        let generation = UUID()
        do {
            let (log, signer) = try channelPreparation(context)
            let link = AstationR9Connection(context: context,
                current: { [weak self] in self?.transportPolicyContext(for: id, includeBinding: false) == policyContext },
                write: { [weak self] bytes, completion in
                    guard let self, self.transportPolicyContext(for: id, includeBinding: false) == policyContext else {
                        completion(RemoteChannelError.staleLink); return
                    }
                    self.writeR9Envelope(bytes, context: context, completion: completion)
                }, welcomed: { _ in }, receive: { _ in }, failed: { [weak self] message, _ in
                    guard let self, self.policyR9Connections[id]?.generation == generation else { return }
                    self.transportPolicy.disconnected(clientID: id)
                    self.updateTransportPolicyPresentation()
                    Log.warn("[AstationHub] Encrypted host policy channel closed: \(message)")
                    if !policyContext.isRelay && self.transportPolicy.blocksDirect(account: policyContext.account, issuer: policyContext.issuer) {
                        self.requireSelectedRelay(clientID: id)
                    }
                }, refreshMembership: { [weak self] head in
                    Task { @MainActor in
                        guard let self, self.policyR9Connections[id]?.generation == generation else { return }
                        do {
                            try await self.recoveryCoordinator(account: context.account)
                                .refreshChannelMembership(hostID: context.device, requiredHead: head)
                            guard self.policyR9Connections[id]?.generation == generation else { return }
                            self.policyR9Connections.removeValue(forKey: id)?.disconnect()
                            self.openPolicyR9Channel(policyContext)
                        } catch { self.updateTransportPolicyPresentation() }
                    }
                }, policyWelcomed: { [weak self] in
                    self?.hostPolicyWelcomed(clientID: id, generation: generation)
                }, policyEvent: { [weak self] event, confirmed in
                    self?.receiveHostPolicy(event, confirmed: confirmed, clientID: id, generation: generation)
                }, signedHostControls: { [weak self] log in
                    guard let self, self.transportPolicyContext(for: id, includeBinding: false) == policyContext,
                          let coordinator = self.accountRecovery, coordinator.accountID == context.account,
                          coordinator.relayURL == self.stationRelayUrl else { throw RemoteChannelError.staleLink }
                    return try coordinator.signedHostControls(for: log)
                }, generation: generation)
            policyR9Connections[id] = link
            try link.start(identity: ClientIdentity(kind: .native, deviceId: AstationIdentity.shared.id,
                keyId: AstationIdentity.shared.id, grantJson: nil), log: log, signer: signer)
        } catch {
            policyR9Connections.removeValue(forKey: id)?.disconnect()
            // No migration channel opened. Keep the authenticated socket so a
            // reconnecting host cannot churn presence; direct agent access stays blocked.
            Log.warn("[AstationHub] Encrypted host policy needs verified account membership; retaining the authenticated connection")
            requireSelectedRelay(clientID: id)
        }
    }

    @MainActor private func hostPolicyChannel(for context: AtemTransportPolicyContext) -> AstationR9Connection? {
        let link = r9Connections[context.route.clientId] ?? policyR9Connections[context.route.clientId]
        guard let link, link.isCurrent, context.matches(link.context) else { return nil }
        return link
    }

    @MainActor private func hostPolicyWelcomed(clientID: String, generation: UUID) {
        guard let context = transportPolicyContext(for: clientID), context.binding != nil,
              hostPolicyChannel(for: context)?.generation == generation else { return }
        transportPolicy.authenticated(context)
        updateTransportPolicyPresentation()
    }

    @MainActor private func receiveHostPolicy(_ event: ClientEvent, confirmed: Bool, clientID: String, generation: UUID) {
        guard let context = transportPolicyContext(for: clientID),
              hostPolicyChannel(for: context)?.generation == generation else { return }
        switch event {
        case let .hostPolicy(re, request, outcome, value, revision, state, _, _):
            transportPolicy.receive(AtemHostPolicyReply(re: re, requestID: request, outcome: outcome,
                relayOnly: value, revision: revision, state: state, confirmed: confirmed), context: context)
        case .hostPolicyChanged: transportPolicy.receivedChange(context: context)
        case .error(_, let re, _, _): transportPolicy.refused(re: re, context: context)
        default: break
        }
        updateTransportPolicyPresentation()
    }

    @MainActor func refreshNativeSessionMembership(_ context: AtemSessionContext) {
        guard sessionContext(for: context.route.clientId) == context else { return }
        // Capture the committed head before the UI can start another account operation.
        nativeSessionClients[context.route.clientId]?.channelMembershipRefreshed(context: context,
            reopenChannel: { [weak self] context in
                MainActor.assumeIsolated { self?.openR9Channel(context) }
            })
    }

    @MainActor private func refreshR9Membership(_ context: AtemSessionContext, requiredHead: LogHead) {
        guard let previous = r9Connections[context.route.clientId] else { return }
        Task { @MainActor [weak self] in
            guard let self, self.sessionContext(for: context.route.clientId) == context else { return }
            do {
                try await self.recoveryCoordinator(account: context.account)
                    .refreshChannelMembership(hostID: context.device, requiredHead: requiredHead)
                guard self.sessionContext(for: context.route.clientId) == context,
                      self.r9Connections[context.route.clientId] === previous else { return }
                self.refreshNativeSessionMembership(context)
            } catch {
                guard self.sessionContext(for: context.route.clientId) == context,
                      self.r9Connections[context.route.clientId] === previous else { return }
                self.nativeSessionClients[context.route.clientId]?.channelFailed(
                    "The signed membership update could not be verified or saved. Review account verification before reconnecting.")
            }
        }
    }

    @MainActor private func closeR9Channel(_ context: AtemSessionContext) {
        guard let link = r9Connections[context.route.clientId], link.context == context else { return }
        link.disconnect()
        r9Connections.removeValue(forKey: context.route.clientId)
        transportPolicy.disconnected(clientID: context.route.clientId)
        updateTransportPolicyPresentation()
    }

    /// Socket adapters capture their authenticated generation before entering the main actor.
    @MainActor func receiveR9Envelope(_ bytes: Data, clientID: String, connectionID: String) {
        if clientID == connectionID, localStationProxies[clientID]?.proxy.receiveHost(bytes) == true { return }
        if let context = sessionContext(for: clientID), context.route.connectionId == connectionID {
            r9Connections[clientID]?.receive(bytes)
        }
        if let context = transportPolicyContext(for: clientID, includeBinding: false), context.route.connectionId == connectionID {
            policyR9Connections[clientID]?.receive(bytes)
        }
    }

    @MainActor func receiveLocalStationProxy(_ bytes: Data, clientID: String) {
        localStationProxies[clientID]?.proxy.receiveHost(bytes)
    }

    @MainActor private func refreshLocalStationProxies() {
        let registration = StationRegistrationContext(socket: identityRelaySocketGeneration,
            account: accountGeneration, origin: stationRelayUrl)
        let allowed = enableLocalStationProxy && identityRelayVerified && !needsAccountSignIn
            && stationRegistration == registration && !systemIsSleeping
        for (id, entry) in Array(localStationProxies) {
            if !allowed || transportPolicyContext(for: id, includeBinding: false) != entry.context {
                localStationProxies.removeValue(forKey: id)?.proxy.close()
            }
        }
        guard allowed, let owner = signedInAccount else { return }
        for client in connectedClients where !client.id.hasPrefix("relay-") {
            let id = client.id
            guard localStationProxies[id] == nil,
                  let features = nativeSessionClients[id]?.features,
                  features.contains("host.delegated") || features.contains("host.unlock"),
                  let context = transportPolicyContext(for: id, includeBinding: false),
                  context.verifiedPin != nil, !context.isRelay else { continue }
            let account = accountGeneration, station = stationRelayUrl, auth = accountAuth
            let current = { [weak self] in
                guard let self else { return false }
                return self.accountGeneration == account && self.signedInAccount == owner
                    && self.stationRegistration == registration && self.identityRelayVerified
                    && !self.needsAccountSignIn && !self.systemIsSleeping
                    && self.transportPolicyContext(for: id, includeBinding: false) == context
            }
            let proxy = StationLocalProxy(current: current, connect: { [weak self] in
                guard let self, current(), try await auth.current()?.session.subject == owner else {
                    throw RemoteChannelError.staleLink
                }
                let token = try await auth.accessToken(relayURL: station)
                guard current(), let request = StationLocalProxy.request(station: station,
                    room: AstationIdentity.shared.id, host: context.route.deviceId,
                    session: context.pairingSession, generation: id, token: token) else {
                    throw RemoteChannelError.staleLink
                }
                return self.makeStationProxyTask(request)
            }, sign: { [weak self] challenge in
                guard current(), case .loaded(let key) = self?.relayIdentityKeyManager.state,
                      let text = RelayIdentityProtocol.authMessage(astationId: AstationIdentity.shared.id,
                        publicKeyHex: key.publicKeyHex,
                        signatureHex: try key.sign(challenge: challenge, astationId: AstationIdentity.shared.id)) else {
                    throw RemoteChannelError.staleLink
                }
                return text
            }, writeLocal: { [weak self] bytes, retryChallenge, completion in
                guard let self, current(), let send = self.sendDirectStationProxy else {
                    completion(RemoteChannelError.staleLink); return
                }
                send(bytes, id, retryChallenge, completion)
            }, closeLocal: { [weak self] bytes in
                self?.sendDirectChannel?(bytes, id) { _ in }
            })
            localStationProxies[id] = (context, proxy)
            proxy.start()
        }
    }

    @MainActor private func receiveR9Application(_ message: AstationMessage, context: AtemSessionContext) {
        guard sessionContext(for: context.route.clientId) == context else { return }
        switch message {
        case .session(let payload):
            nativeSessionClients[context.route.clientId]?.receive(payload, from: context.route)
            sessionMessageHandler?(payload, context.route)
        case .terminal(let payload): terminalMessageHandler?(payload, context.route)
        case .agentChat(let payload): nativeSessionClients[context.route.clientId]?.receiveChat(payload, from: context.route)
        default: break
        }
    }

    private func captureSessionContext(clientId: String, relayConnectionId: String?) -> AtemSessionContext? {
        if Thread.isMainThread {
            guard let context = sessionContext(for: clientId),
                  relayConnectionId == nil || relayConnectionId == context.route.connectionId else { return nil }
            return context
        }
        guard !clientId.hasPrefix("relay-"), relayConnectionId == nil else { return nil }
        migrationContextLock.lock(); defer { migrationContextLock.unlock() }
        return directSessionContexts[clientId]
    }

    /// Input without the exact process target and current control lease is refused, never sent unscoped.
    @discardableResult
    func sendAgentText(_ text: String, agentId: String? = nil, clientId: String? = nil) -> Bool {
        sendScopedAgentInput(clientId: clientId ?? routeToFocusedAtem(), agentId: agentId, kind: "text", value: text)
    }

    @discardableResult
    func sendAgentKey(_ key: String, agentId: String? = nil, clientId: String? = nil) -> Bool {
        sendScopedAgentInput(clientId: clientId ?? routeToFocusedAtem(), agentId: agentId, kind: "key", value: key)
    }

    @discardableResult
    private func sendScopedAgentInput(clientId: String?, agentId: String?, kind: String, value: String) -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        if let clientId, let route = terminalConnection(for: clientId),
           remoteAgentInputHandler?(route, agentId, kind, value) == true {
            remoteInputStatusMessage = nil
            return true
        }
        remoteInputStatusMessage = clientId.flatMap { remoteAccessBlockReason(for: $0)?.localizedDescription }
            ?? "Open Terminal and choose Take Control for this agent before sending voice or shortcut input."
        if clientId == nil { remoteInputStatusMessage = RemoteAccessBlockReason.offline.localizedDescription }
        Log.info("[AgentInput] Rejected input without a session control lease")
        return false
    }

    // MARK: - Local RTC Dev Commands

    /// Handle local dev console commands for RTC testing.
    /// Supported:
    ///   /rtc status
    ///   /rtc join <channel> <uid> [project name]
    ///   /rtc leave
    ///   /rtc mic on|off|toggle
    ///   /rtc screen on|off [displayId]
    func handleLocalRtcCommand(_ command: String) -> String {
        let parts = command.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard parts.count >= 2 else {
            return "RTC: invalid command. Try: /rtc help"
        }

        let action = parts[1].lowercased()
        switch action {
        case "help":
            return "RTC: /rtc status | /rtc join <channel> <uid> [project] | /rtc leave | /rtc mic on|off|toggle | /rtc screen on|off [displayId]"
        case "status":
            let channel = rtcManager.currentChannel ?? "none"
            return "RTC: inChannel=\(rtcManager.isInChannel) channel=\(channel) uid=\(rtcManager.currentUid) micMuted=\(rtcManager.isMicMuted) screenSharing=\(rtcManager.isScreenSharing)"
        case "join":
            guard parts.count >= 4 else {
                return "RTC: usage /rtc join <channel> <uid> [project]"
            }
            let channel = parts[2]
            guard let uid = Int(parts[3]) else {
                return "RTC: uid must be numeric"
            }
            guard uid >= 0 else {
                return "RTC: uid must be non-negative"
            }
            let projects = getProjects()
            guard !projects.isEmpty else {
                return "RTC: no projects loaded. Add credentials in Settings."
            }
            let projectName = parts.count >= 5 ? parts[4...].joined(separator: " ") : nil
            let project = projectName.flatMap { name in
                projects.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
            } ?? projects[0]
            initializeRTC(appId: project.vendorKey)
            joinRTCChannel(channel: channel, uid: uid, projectId: project.id)
            return "RTC: joining channel=\(channel) uid=\(uid) project=\(project.name)"
        case "leave":
            leaveRTCChannel()
            return "RTC: leaving channel"
        case "mic":
            guard parts.count >= 3 else {
                return "RTC: usage /rtc mic on|off|toggle"
            }
            let mode = parts[2].lowercased()
            switch mode {
            case "on":
                rtcManager.muteMic(false)
                return "RTC: mic unmuted"
            case "off":
                rtcManager.muteMic(true)
                return "RTC: mic muted"
            case "toggle":
                rtcManager.muteMic(!rtcManager.isMicMuted)
                return "RTC: mic \(rtcManager.isMicMuted ? "muted" : "unmuted")"
            default:
                return "RTC: usage /rtc mic on|off|toggle"
            }
        case "screen":
            guard parts.count >= 3 else {
                return "RTC: usage /rtc screen on|off [displayId]"
            }
            let mode = parts[2].lowercased()
            switch mode {
            case "on":
                let displayId = parts.count >= 4 ? Int64(parts[3]) ?? 0 : 0
                Task { @MainActor in
                    await rtcManager.startScreenShare(displayId: displayId)
                }
                return "RTC: starting screen share (displayId=\(displayId))"
            case "off":
                Task { @MainActor in rtcManager.stopScreenShare() }
                return "RTC: screen share stopped"
            default:
                return "RTC: usage /rtc screen on|off [displayId]"
            }
        default:
            return "RTC: unknown command. Try: /rtc help"
        }
    }

    // MARK: - Dev Console Command Dispatch

    func sendCommandToClient(_ command: String, action: String, clientId: String) -> Bool {
        remoteInputStatusMessage = "Remote console commands were removed. Open Terminal, select a session and take control."
        return false
    }

    // MARK: - Relay Pairing

    @MainActor private var nativePairingContext: NativePairingContext? {
        guard let account = signedInAccount, !accountSignInRequired else { return nil }
        return NativePairingContext(accountGeneration: accountGeneration, account: account,
            station: stationRelayUrl, astationID: AstationIdentity.shared.id)
    }

    /// The pairing socket carries only the versioned routing introduction.
    @MainActor
    func connectToRelay(code: String) {
        if pairingSession == nil {
            pairingSession = NativePairingSession(context: { [weak self] in self?.nativePairingContext },
                authorize: { [weak self] in
                    guard let self else { throw AccountLoginError.changed }
                    try await self.prepareAccountSecurityAccess()
                }, makeSocket: makePairingRelayTask, changed: { [weak self] state in
                    self?.pairingState = state
                    Log.info("[Pairing] \(state.message)")
                }, cancelPeer: { [weak self] peer in
                    guard let self,
                          self.identityRelayAuthentication.connectionId(for: "relay-" + peer.device) == peer.connection,
                          self.connectedClients.first(where: { $0.id == "relay-" + peer.device })?.authenticationSessionId == peer.session else { return }
                    self.atemVerification.disconnect(clientId: "relay-" + peer.device)
                })
        }
        pairingSession?.start(code: code)
    }

    @MainActor func cancelRemotePairing() { pairingSession?.cancel() }

    // MARK: - Identity Relay (persistent background relay for TUI auto-reconnect)

    private func reconnectSessionTransport(_ expected: AtemSessionContext) -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !systemIsSleeping, sessionContext(for: expected.route.clientId) == expected else { return false }
        if expected.route.clientId.hasPrefix("relay-") {
            Log.info("[Sessions] Resetting the relay transport for fresh session authentication")
            pauseIdentityRelay()
            startIdentityRelay()
        } else {
            guard let disconnectDirectClient else { return false }
            Log.info("[Sessions] Closing the direct transport for fresh session authentication")
            disconnectDirectClient(expected.route.clientId)
            removeClient(withId: expected.route.clientId)
        }
        return true
    }

    @objc private func systemWillSleep() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !systemIsSleeping else { return }
        systemIsSleeping = true
        verifierWakeGeneration = UUID()
        verifierReportTasks.values.forEach { $0.cancel() }
        MainActor.assumeIsolated { atemCustody.stopPolling() }
        resumeRelayAfterSleep = identityRelayReconnectGeneration > 0
        Log.info("[Sessions] Mac sleeping; closing session transports and releasing local authority")
        refreshSessionConnections()
        pauseIdentityRelay()
        for client in connectedClients where !client.id.hasPrefix("relay-") {
            disconnectDirectClient?(client.id)
            removeClient(withId: client.id)
        }
    }

    /// The Recovery Kit's protected storage reads again once the screen unlocks.
    @objc private func screenDidUnlock() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.resendSkippedRelaySessions()
            // Only an unlock that finds a read waiting grants retries (or one in flight, when it fails).
            self.unlocksSeen += 1
            self.accountReadRetries = self.accountReadAfterUnlock ? 5 : 0
            self.readAccountAfterUnlock()
        }
    }

    private func readAccountAfterUnlock() {
        guard accountReadAfterUnlock else { return }
        accountReadAfterUnlock = false
        loadProjects()
    }

    @objc private func systemDidWake() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard systemIsSleeping else { return }
        systemIsSleeping = false
        MainActor.assumeIsolated { atemCustody.startPolling() }
        if resumeRelayAfterSleep {
            resumeRelayAfterSleep = false
            Log.info("[Sessions] Mac woke; reconnecting the relay before session discovery")
            startIdentityRelay()
        }
    }

    /// Connect to the relay using this Astation's own identity as the room code.
    /// Atem stores the identity after first pairing and uses it for TUI auto-connect.
    func startIdentityRelay() {
        guard !systemIsSleeping, !identityRelayActive else { return }

        // Start NWPathMonitor once — fires when network comes back, enabling
        // immediate reconnect without polling. No battery overhead while offline.
        startIdentityRelayMonitorIfNeeded()
        relayIdentityKeyManager.loadIfNeeded()
        guard !identityRelayActive,
              !relayIdentityKeyRepairPending || relayIdentityRepairReconnectRequested else { return }
        guard case .loaded = relayIdentityKeyManager.state else { return }
        identityRelayActive = true
        identityRelayReconnectGeneration &+= 1

        let identityCode = AstationIdentity.shared.id
        guard let url = StationRelayURL.webSocketURL(base: stationRelayUrl, code: identityCode) else {
            Log.error("[AstationHub] Invalid identity relay URL: \(stationRelayUrl)")
            identityRelayActive = false
            return
        }

        let task = makeIdentityRelayTask(url)
        task.resume()
        identityRelayTask = task
        identityRelaySocketGeneration = UUID().uuidString
        identityRelayVerified = false
        pendingRelayChallenge = nil
        startSessionExpiryTimerIfNeeded()
        installIdentityRelaySendHandlerIfNeeded()

        Log.info("[AstationHub] Identity relay connecting: \(url.absoluteString)")
        readIdentityRelayMessages(task: task)
    }

    private func installIdentityRelaySendHandlerIfNeeded() {
        guard !identityRelaySendHandlerInstalled else { return }
        identityRelaySendHandlerInstalled = true
        let localSend = sendHandler
        sendHandler = { [weak self] message, targetId in
            if targetId.hasPrefix("relay-") {
                guard let message = message.outerSocketMessage else { return }
                let sendToRelay = { [weak self] in
                    let atemId = String(targetId.dropFirst(6)) // strip "relay-" prefix
                    guard let self,
                          let task = self.identityRelayTask,
                          let connectionId = self.identityRelayAuthentication.connectionId(for: targetId) else {
                        Log.warn("[AstationHub] Cannot route to relay client without an active connection")
                        return
                    }
                    guard self.identityRelayAuthentication.isAuthenticated(
                        clientId: targetId,
                        connectionId: connectionId
                    ) || Self.isRelayAuthenticationControl(message) else {
                        Log.warn("[AstationHub] Dropped application message for unauthenticated relay client")
                        return
                    }
                    guard let payloadData = try? JSONEncoder().encode(message),
                          let payloadObj = try? JSONSerialization.jsonObject(with: payloadData),
                          let envelope = try? JSONSerialization.data(withJSONObject: [
                            "atem_id": atemId,
                            "connection_id": connectionId,
                            "payload": payloadObj
                          ]),
                          let envelopeStr = String(data: envelope, encoding: .utf8) else { return }
                    NetworkDebugLogger.logWebSocket(direction: "send", context: "identity-relay:\(atemId)", message: envelopeStr)
                    task.send(.string(envelopeStr)) { _ in }
                }
                if Thread.isMainThread {
                    sendToRelay()
                } else {
                    DispatchQueue.main.async(execute: sendToRelay)
                }
            } else {
                localSend?(message, targetId)
            }
        }
    }

    /// Start the network path monitor if not already running.
    /// The monitor fires `startIdentityRelay()` immediately when the network
    /// becomes available — no polling, no battery drain while offline.
    private func startIdentityRelayMonitorIfNeeded() {
        guard identityRelayPathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        identityRelayPathMonitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self = self else { return }
            if path.status == .satisfied {
                DispatchQueue.main.async {
                    if !self.identityRelayActive {
                        Log.info("[AstationHub] Network available — retrying identity relay immediately")
                        self.startIdentityRelay()
                    }
                }
            }
        }
        // Use a background queue so the monitor doesn't block the main thread
        monitor.start(queue: DispatchQueue.global(qos: .background))
    }

    private func readIdentityRelayMessages(task: IdentityRelaySocket) {
        task.receive { [weak self] result in
            switch result {
            case .success(let message):
                switch message {
                case .string(let text):
                    if let self {
                        Task { @MainActor in
                            if let bridge = self.retainedRouteRelays.values.first(where: { $0.socket === task }) { bridge.handle(text) }
                        }
                    }
                    NetworkDebugLogger.logWebSocket(direction: "recv", context: "identity-relay", message: text)
                    if let frame = RelayIdentityProtocol.parseControlFrame(text) {
                        // Raw relay control frame (relay-auth-1), not an Atem envelope.
                        DispatchQueue.main.async {
                            self?.handleRelayControlFrame(frame, task: task)
                        }
                    } else if let envelope = try? RemoteRelayEnvelope(Data(text.utf8)),
                              RemoteStationRoute.isEnvelope(envelope.payload) {
                        Task { @MainActor in
                            guard let self, self.identityRelayTask === task else { return }
                            self.receiveStationRoute(envelope.payload, clientID: "relay-\(envelope.host)", connectionID: envelope.connection)
                        }
                    } else if let envelope = try? RemoteRelayEnvelope(Data(text.utf8)),
                              RemoteRelayEnvelope.isChannel(envelope.payload) {
                        Task { @MainActor in
                            guard let self, self.identityRelayTask === task, self.identityRelayVerified,
                                  DeviceAuthentication.isValidAtemId(envelope.host),
                                  self.identityRelayAuthentication.isAuthenticated(clientId: "relay-\(envelope.host)",
                                      connectionId: envelope.connection) else { return }
                            self.receiveR9Envelope(envelope.payload, clientID: "relay-\(envelope.host)", connectionID: envelope.connection)
                        }
                    } else if let data = text.data(using: .utf8),
                       let rawPacket = try? AtemSessionJSON.validatePacket(data),
                       let envelope = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let atemId = envelope["atem_id"] as? String,
                       DeviceAuthentication.isValidAtemId(atemId),
                       let connectionId = envelope["connection_id"] as? String,
                       DeviceAuthentication.isValidRelayConnectionId(connectionId) {
                        // The relay binds each envelope to its current Atem WebSocket generation.
                        let relayClientId = "relay-\(atemId)"
                        if let event = envelope["relay_event"] as? String {
                            DispatchQueue.main.async {
                                guard let self, self.identityRelayTask === task else {
                                    Log.debug("[AstationHub] Ignored event from a replaced identity relay socket")
                                    return
                                }
                                self.handleIdentityRelayConnectionEvent(
                                    event,
                                    clientId: relayClientId,
                                    connectionId: connectionId
                                )
                            }
                        } else if let rawPayload = try? rawPacket["payload"]?.canonical(allowOtherNumbers: true),
                                  let payloadData = rawPayload.data(using: .utf8),
                                  let msg = try? AstationMessage.decodePacket(payloadData) {
                            DispatchQueue.main.async {
                                guard let self, self.identityRelayTask === task else {
                                    Log.debug("[AstationHub] Ignored message from a replaced identity relay socket")
                                    return
                                }
                                guard !relayClientId.hasPrefix("relay-browser-") else { return }
                                self.handleIdentityRelayMessage(
                                    msg,
                                    clientId: relayClientId,
                                    connectionId: connectionId
                                )
                            }
                        }
                    }
                default:
                    break
                }
                self?.readIdentityRelayMessages(task: task)

            case .failure(let error):
                let closeCode = Self.usableRelayCloseCode(task.closeCode)
                let closeReason = task.closeReason
                    .flatMap { String(data: $0, encoding: .utf8) }
                    .flatMap { $0.isEmpty ? nil : $0 }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, let entry = self.retainedRouteRelays.first(where: { $0.value.socket === task }) else { return }
                        self.retainedRouteRelays.removeValue(forKey: entry.key)?.close()
                    }
                    self?.handleIdentityRelayDisconnect(
                        task: task,
                        error: error,
                        closeCode: closeCode,
                        closeReason: closeReason
                    )
                }
            }
        }
    }

    private func handleIdentityRelayDisconnect(
        task: IdentityRelaySocket,
        error: Error?,
        closeCode: Int?,
        closeReason: String?
    ) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard identityRelayTask === task else {
            Log.debug("[AstationHub] Ignored disconnect from a replaced identity relay socket")
            return
        }

        invalidateStationRegistration()

        let closeDescription = closeCode.map(String.init) ?? "none"
        let reasonDescription = closeReason.map { " reason=\($0)" } ?? ""
        let errorDescription = error.map { " error=\($0)" } ?? ""
        Log.info(
            "[AstationHub] Identity relay disconnected: " +
                "code=\(closeDescription)\(reasonDescription)\(errorDescription)"
        )

        for client in connectedClients where client.id.hasPrefix("relay-") {
            if let connection = identityRelayAuthentication.connectionId(for: client.id) {
                remotePairingConnectionClosed(clientId: client.id, connectionId: connection)
            }
        }
        connectedClients
            .filter { $0.id.hasPrefix("relay-") }
            .forEach { removeClient(withId: $0.id) }
        identityRelayAuthentication.removeAll()
        terminalConnectionsDidChange?()
        let wasVerified = identityRelayVerified
        identityRelayTask = nil
        identityRelaySocketGeneration = UUID().uuidString
        identityRelayVerified = false
        pendingRelayChallenge = nil
        identityRelayActive = false

        // CFNetwork commonly reports peer close frames as 1005/invalid. An
        // established, verified socket gets the prompt restart path; a socket
        // that failed before verification gets the try-again backoff path.
        let delay = identityRelayReconnectPolicy.delay(
            observedCloseCode: closeCode,
            wasVerified: wasVerified,
            unitJitter: Double.random(in: 0...1)
        )
        identityRelayReconnectGeneration &+= 1
        let generation = identityRelayReconnectGeneration
        Log.info(
            "[AstationHub] Identity relay retry scheduled in \(String(format: "%.1f", delay))s " +
                "after close code \(closeDescription) (wasVerified=\(wasVerified))"
        )

        // NWPathMonitor starts immediately when connectivity returns. This timer
        // covers relay failures that happen while the network path stays online.
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self,
                  self.identityRelayReconnectGeneration == generation,
                  !self.identityRelayActive else { return }
            guard self.identityRelayPathMonitor?.currentPath.status == .satisfied else { return }
            Log.info("[AstationHub] Retrying identity relay")
            self.startIdentityRelay()
        }
    }

    private static func usableRelayCloseCode(
        _ closeCode: URLSessionWebSocketTask.CloseCode
    ) -> Int? {
        switch closeCode {
        case .invalid, .noStatusReceived:
            return nil
        default:
            return Int(closeCode.rawValue)
        }
    }

    // MARK: - Relay identity (proof-of-possession + durable pairing bindings)

    private func handleRelayControlFrame(_ frame: RelayControlFrame, task: IdentityRelaySocket) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard task === identityRelayTask else {
            Log.debug("[RelayIdentity] Ignored control frame from a replaced identity relay socket")
            return
        }
        switch frame {
        case .authChallenge(let challenge):
            answerRelayAuthChallenge(challenge, task: task)
        case .authResult(let status, let message):
            handleRelayAuthResult(status: status, message: message)
        case .ack(let forType, let ok, let message):
            if forType == "relayRegisterAccount", let pending = stationRegistrationPending {
                stationRegistrationPending = nil
                let current = StationRegistrationContext(socket: identityRelaySocketGeneration,
                    account: accountGeneration, origin: stationRelayUrl)
                if pending == current {
                    if ok { stationRegistration = current }
                    finishStationRegistration(ok ? .success(()) : .failure(StationRegistrationRefusal(reason: message)))
                    MainActor.assumeIsolated { refreshLocalStationProxies() }
                }
            }
            if forType == "relayPushRegister" || forType == "relayPushUnregister" {
                approvalPushRegistrationStatus = ok
                    ? (forType == "relayPushRegister" ? "Notification address registered." : "Approval notifications disabled.")
                    : "Notification registration failed. It will retry after reconnecting."
                return
            }
            if ok {
                Log.debug("[RelayIdentity] Relay acknowledged \(forType)")
                if forType.hasPrefix("relayMerge") ||
                    forType == "relayLeaveGroup" ||
                    forType == "relayRemoveAstation" ||
                    forType == "relayRegisterAccount" {
                    relayAccountStatusMessage = "Account change accepted by the relay."
                    NotificationCenter.default.post(name: .relayAccountChanged, object: nil)
                } else if forType == "relayEncryptionSet" {
                    encryptionMigrationRetryDelay = 1
                    relayEncryptionStatusMessage = "Encryption change accepted; waiting for migration status."
                    NotificationCenter.default.post(name: .relayEncryptionChanged, object: nil)
                }
            } else {
                Log.warn("[RelayIdentity] Relay refused \(forType): \(message ?? "no message")")
                if forType.hasPrefix("relayMerge") ||
                    forType == "relayLeaveGroup" ||
                    forType == "relayRemoveAstation" ||
                    forType == "relayRegisterAccount" ||
                    forType == "relayAccountList" {
                    relayAccountStatusMessage = message ?? "The relay refused the account change."
                    NotificationCenter.default.post(name: .relayAccountChanged, object: nil)
                } else if forType == "relayEncryptionSet" || forType == "relayEncryptionGet" {
                    relayEncryptionStatusMessage = message ?? "The relay refused the encryption change."
                    NotificationCenter.default.post(name: .relayEncryptionChanged, object: nil)
                    if forType == "relayEncryptionSet",
                       message?.contains("migration is incomplete") == true {
                        scheduleEncryptionMigrationRetry()
                    }
                }
            }
        case .accountState(let devices, let requests):
            relayAccountDevices = devices
            relayMergeRequests = requests
            relayAccountStatusMessage = nil
            NotificationCenter.default.post(name: .relayAccountChanged, object: nil)
            requestRelayEncryptionState()
        case .mergeApproval(let approval):
            showMergeApproval(approval)
        case .accountChanged(let reason, _):
            relayAccountStatusMessage = Self.accountChangeMessage(reason)
            NotificationCenter.default.post(name: .relayAccountChanged, object: nil)
            requestRelayAccountState()
            requestRelayEncryptionState()
        case .encryptionState(let state):
            let previous = relayEncryptionState
            relayEncryptionState = state
            relayEncryptionStatusMessage = nil
            do {
                if let local = try atemE2EIdentity.state(account: state.dataAccount) {
                    relayEncryptionState = state.withEncryptionState(local)
                    if local.mode != state.mode || local.kid != state.kid {
                        relayEncryptionStatusMessage = "The relay's encryption mode differs from this Mac's approved state. The local state is retained."
                        replicateLocalEncryptionState(account: state.dataAccount, state: local, reported: state)
                        scheduleEncryptionMigrationRetry()
                    }
                } else {
                    relayEncryptionState = state.withUnavailableEncryptionState()
                }
            } catch {
                relayEncryptionState = previous?.dataAccount == state.dataAccount ? previous : state.withUnavailableEncryptionState()
                relayEncryptionStatusMessage = error.localizedDescription
            }
            broadcastEncryptionMode(state)
            resumeAcceptedEncryptionMigrations()
            NotificationCenter.default.post(name: .relayEncryptionChanged, object: nil)
        case .encryptionChanged:
            requestRelayEncryptionState()
        }
    }

    var relayIdentityKeyIsBusy: Bool { relayIdentityKeyManager.isBusy }
    var relayIdentityMenuMessage: String? {
        guard relayIdentityStatusMessage != nil else { return nil }
        if case .failed(let failure) = relayIdentityKeyManager.state { return failure.menuDescription }
        if relayIdentityKeyIsBusy { return "Loading this Mac's relay device key" }
        if relayIdentityKeyRepairPending { return "Complete relay device key recovery in Security settings" }
        return "Relay device key verification needs attention in Security settings"
    }
    var relayIdentityKeyCanRepair: Bool { relayIdentityKeyManager.canRepair }
    var relayIdentityKeyCanResetRelayTrust: Bool {
        guard relayIdentityKeyRejected, !relayIdentityKeyRepairPending, !identityRelayVerified else { return false }
        if case .loaded = relayIdentityKeyManager.state { return true }
        return false
    }
    var relayIdentityKeyCanReconnectAfterRepair: Bool {
        guard relayIdentityKeyRepairPending else { return false }
        if case .loaded = relayIdentityKeyManager.state { return true }
        return false
    }

    func retryRelayIdentityKey() {
        guard !relayIdentityKeyIsBusy else { return }
        pauseIdentityRelay()
        relayIdentityKeyManager.retry()
    }

    func repairRelayIdentityKey(completion: @escaping (RelayIdentityKeyError?) -> Void) {
        guard relayIdentityKeyCanRepair else { completion(.repairNotNeeded); return }
        let recoveryWasAlreadyPending = relayIdentityKeyRepairPending
        let record: RelayIdentityKeyRepairRecord
        switch beginRelayIdentityKeyRecoveryPause() {
        case .success(let saved): record = saved
        case .failure(let failure): completion(failure); return
        }
        relayIdentityKeyManager.repair { [weak self] failure in
            if let self, failure != nil, !recoveryWasAlreadyPending,
               self.relayIdentityKeyRepairRecord == record,
               record.clear(from: self.relayIdentityRepairDefaults) {
                self.relayIdentityKeyRepairRecord = nil
                self.relayIdentityKeyRepairPending = false
                NotificationCenter.default.post(name: .relayIdentityKeyChanged, object: nil)
            }
            completion(failure)
        }
    }

    func prepareRelayIdentityTrustReset() -> RelayIdentityKeyError? {
        guard relayIdentityKeyCanResetRelayTrust else { return .repairNotNeeded }
        switch beginRelayIdentityKeyRecoveryPause() {
        case .failure(let failure): return failure
        case .success:
            relayIdentityStatusMessage = "Relay trust recovery is paused. Complete the relay reset in Settings > Security, then reconnect."
            NotificationCenter.default.post(name: .relayIdentityKeyChanged, object: nil)
            return nil
        }
    }

    private func beginRelayIdentityKeyRecoveryPause() -> Result<RelayIdentityKeyRepairRecord, RelayIdentityKeyError> {
        let record = RelayIdentityKeyRepairRecord(
            astationId: AstationIdentity.shared.id, relayURL: stationRelayUrl
        )
        // Persist the pause before updating the key, including across app crashes.
        guard record.save(to: relayIdentityRepairDefaults) else {
            relayIdentityStatusMessage = RelayIdentityKeyError.repairStateUnavailable.localizedDescription
            NotificationCenter.default.post(name: .relayIdentityKeyChanged, object: nil)
            return .failure(.repairStateUnavailable)
        }
        relayIdentityKeyRepairRecord = record
        relayIdentityKeyRepairPending = true
        relayIdentityRepairReconnectRequested = false
        pauseIdentityRelay()
        return .success(record)
    }

    func reconnectAfterRelayIdentityKeyRepair() {
        guard relayIdentityKeyCanReconnectAfterRepair,
              RelayIdentityKeyRepairRecord.load(
                astationId: AstationIdentity.shared.id, relayURL: stationRelayUrl,
                defaults: relayIdentityRepairDefaults
              ) == relayIdentityKeyRepairRecord else { return }
        relayIdentityRepairReconnectRequested = true
        relayIdentityStatusMessage = "Verifying this Mac's device key after the relay reset..."
        startIdentityRelay()
        NotificationCenter.default.post(name: .relayIdentityKeyChanged, object: nil)
    }

    private func pauseIdentityRelay(retainForRouting: Bool = false) {
        invalidateStationRegistration()
        if !retainForRouting { MainActor.assumeIsolated { closeRetainedRouteRelays() } }
        let task = identityRelayTask
        if retainForRouting, stationRouteCodec != nil, let task {
            MainActor.assumeIsolated { retainStationRouteRelay(task) }
        }
        identityRelayTask = nil
        identityRelaySocketGeneration = UUID().uuidString
        identityRelayVerified = false
        identityRelayActive = false
        pendingRelayChallenge = nil
        identityRelayReconnectGeneration &+= 1
        for client in connectedClients where client.id.hasPrefix("relay-") {
            if let connection = identityRelayAuthentication.connectionId(for: client.id) {
                remotePairingConnectionClosed(clientId: client.id, connectionId: connection)
            }
            removeClient(withId: client.id)
        }
        identityRelayAuthentication.removeAll()
        refreshSessionConnections()
        terminalConnectionsDidChange?()
        if !retainForRouting || stationRouteCodec == nil { task?.cancel(with: .goingAway, reason: nil) }
    }

    private func finishRelayIdentityKeyLoad(_ state: RelayIdentityKeyLoadState) {
        dispatchPrecondition(condition: .onQueue(.main))
        switch state {
        case .loaded:
            relayIdentityKeyRejected = false
            if relayIdentityKeyRepairPending && !relayIdentityRepairReconnectRequested {
                relayIdentityStatusMessage = "Device key recovery is paused. Complete the relay reset in Settings > Security, then reconnect."
                break
            }
            relayIdentityStatusMessage = nil
            if let pending = pendingRelayChallenge {
                pendingRelayChallenge = nil
                if pending.task === identityRelayTask {
                    answerRelayAuthChallenge(pending.challenge, task: pending.task)
                }
            }
            if !identityRelayActive { startIdentityRelay() }
        case .failed(let failure):
            pauseIdentityRelay()
            relayIdentityStatusMessage = failure.localizedDescription
            Log.error("[RelayIdentity] \(failure.localizedDescription)")
        case .loading:
            relayIdentityKeyRejected = false
            relayIdentityStatusMessage = "Loading this Mac's relay device key..."
        case .notLoaded: break
        }
        NotificationCenter.default.post(name: .relayIdentityKeyChanged, object: nil)
    }

    private func answerRelayAuthChallenge(_ challenge: String, task: IdentityRelaySocket) {
        dispatchPrecondition(condition: .onQueue(.main))
        // Keychain access runs off-main; only the cached key answers the challenge.
        let key: RelayIdentityKey
        switch relayIdentityKeyManager.state {
        case .loaded(let loaded):
            key = loaded
        case .loading:
            pendingRelayChallenge = (challenge: challenge, task: task)
            Log.info("[RelayIdentity] Relay challenge received while the key is loading — answering when ready")
            return
        case .notLoaded, .failed:
            Log.warn("[RelayIdentity] No relay identity key available for this connection")
            return
        }
        let astationId = AstationIdentity.shared.id
        let signature: String
        do {
            signature = try key.sign(challenge: challenge, astationId: astationId)
        } catch {
            relayIdentityKeyManager.signingFailed(error)
            return
        }
        guard let text = RelayIdentityProtocol.authMessage(
            astationId: astationId,
            publicKeyHex: key.publicKeyHex,
            signatureHex: signature
        ) else {
            Log.error("[RelayIdentity] Failed to encode relayAuth")
            return
        }
        identityRelayVerified = false
        task.send(.string(text)) { error in
            if let error {
                Log.warn("[RelayIdentity] Failed to send relayAuth: \(error)")
            }
        }
        Log.info("[RelayIdentity] Answered relay identity challenge (secureEnclave=\(key.isHardwareBacked))")
    }

    private func handleRelayAuthResult(status: String, message: String?) {
        dispatchPrecondition(condition: .onQueue(.main))
        switch status {
        case RelayIdentityProtocol.statusRegistered, RelayIdentityProtocol.statusVerified:
            if relayIdentityKeyRepairPending {
                // Verification completes only the recovery operation this socket started.
                guard let record = relayIdentityKeyRepairRecord,
                      RelayIdentityKeyRepairRecord.load(
                        astationId: AstationIdentity.shared.id, relayURL: stationRelayUrl,
                        defaults: relayIdentityRepairDefaults
                      ) == record,
                      record.clear(from: relayIdentityRepairDefaults) else {
                    relayIdentityRepairReconnectRequested = false
                    pauseIdentityRelay()
                    relayIdentityStatusMessage = "Device key recovery changed or could not be completed. Reopen Astation before reconnecting."
                    NotificationCenter.default.post(name: .relayIdentityKeyChanged, object: nil)
                    return
                }
                relayIdentityKeyRepairRecord = nil
                relayIdentityKeyRepairPending = false
                relayIdentityRepairReconnectRequested = false
            }
            relayIdentityKeyRejected = false
            identityRelayVerified = true
            identityRelayReconnectPolicy.reset()
            relayIdentityStatusMessage = nil
            NotificationCenter.default.post(name: .relayIdentityKeyChanged, object: nil)
            Log.info("[RelayIdentity] Relay \(status) this Astation's key")
            sendRelaySessionsResync()
            resumeAcceptedEncryptionMigrations()
            requestRelayAccountState()
            requestRelayEncryptionState()
            registerRelayAccountIfPossible()
            syncApprovalPushRegistration()
        case RelayIdentityProtocol.statusRejected:
            relayIdentityKeyRejected = true
            identityRelayVerified = false
            relayIdentityStatusMessage = RelayIdentityProtocol.rejectedMenuMessage
            if relayIdentityKeyRepairPending {
                relayIdentityRepairReconnectRequested = false
                pauseIdentityRelay()
            }
            NotificationCenter.default.post(name: .relayIdentityKeyChanged, object: nil)
            Log.error("[RelayIdentity] Relay rejected this Astation's key: \(message ?? "no message")")
        default:
            Log.warn("[RelayIdentity] Ignored unknown relayAuthResult status: \(status)")
        }
    }

    /// Full resync: the relay sets this Astation's bindings to exactly these sessions,
    /// with each one's host. A session without a host in the committed device list is left unbound.
    private func sendRelaySessionsResync() {
        relaySessionsResyncSkipped = nil
        let sessions = deviceSessionStore.getAllActive()
        let genesis: String
        do {
            // Without a device list no host can be named, and a resync would unbind every session.
            guard let committed = try committedRelaySessionGenesis() else { return }
            genesis = committed
        } catch {
            // A locked screen keeps the list unreadable: the resync goes once it can be read.
            relaySessionsResyncSkipped = identityRelaySocketGeneration
            Log.info("[RelayIdentity] The device list can't be read yet; relaySessions waits for it")
            return
        }
        var hosts: [String: RelaySessionHost] = [:]
        for session in sessions {
            if let host = relaySessionHost(session, genesis: genesis) { hosts[session.id] = host }
        }
        guard let text = RelayIdentityProtocol.sessionsMessage(hosts: hosts) else { return }
        sendRelayIdentityControl(text, label: "relaySessions(\(hosts.count))")
    }

    /// A resync skipped on this verified socket goes once the device list is readable, at most once.
    private func resendSkippedRelaySessions() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard relaySessionsResyncSkipped == identityRelaySocketGeneration, identityRelayVerified,
              identityRelayTask != nil else { return }
        sendRelaySessionsResync()
    }

    /// The device list the Station checks a session's host against (Atem #236).
    private func relaySessionGenesis() -> String? {
        try? committedRelaySessionGenesis()
    }

    private func committedRelaySessionGenesis() throws -> String? {
        dispatchPrecondition(condition: .onQueue(.main))
        return try MainActor.assumeIsolated {
            if let readRelaySessionGenesis { return try readRelaySessionGenesis() }
            return try recoveryCoordinator().committedGenesis
        }
    }

    private func relaySessionHost(_ session: SessionInfo, genesis: String?) -> RelaySessionHost? {
        guard let genesis else { return nil }
        return RelaySessionHost(host: session.atemId, genesis: genesis)
    }

    func requestRelayAccountState() {
        guard let text = RelayIdentityProtocol.accountListMessage() else { return }
        sendRelayIdentityControl(text, label: "relayAccountList")
    }

    func requestRelayEncryptionState() {
        guard let text = RelayIdentityProtocol.encryptionStateMessage() else { return }
        sendRelayIdentityControl(text, label: "relayEncryptionGet")
    }

    func setRelayEncryption(mode: String, kid: String?) {
        // Final modes are committed only by a validated, journaled device report.
        // Off can only move toward On; an account never leaves On (Atem #130).
        guard mode == "enabling" else {
            relayEncryptionStatusMessage = AtemMigrationError.invalidCompletion.localizedDescription
            return
        }
        guard let text = RelayIdentityProtocol.encryptionSetMessage(mode: mode, kid: kid) else { return }
        do {
            let account = e2eDataAccount
            if try DataEncryptionKeyManager.shared.load(dataAccount: account, kid: kid) == nil {
                throw AtemIdentityError.invalidState
            }
            let signed = try atemE2EIdentity.setState(account: account, mode: mode, kid: kid)
            if let reported = relayEncryptionState, let saved = try atemE2EIdentity.state(account: account) {
                relayEncryptionState = reported.withEncryptionState(saved)
            }
            let message = AstationMessage.encryptionMode(accountState: signed)
            broadcastHandler?(message)
            broadcastToAuthenticatedIdentityRelayClients(message)
        } catch {
            relayEncryptionStatusMessage = error.localizedDescription
            NotificationCenter.default.post(name: .relayEncryptionChanged, object: nil)
            return
        }
        relayEncryptionStatusMessage = "Updating encryption…"
        NotificationCenter.default.post(name: .relayEncryptionChanged, object: nil)
        sendRelayIdentityControl(text, label: "relayEncryptionSet")
    }

    private func scheduleEncryptionMigrationRetry() {
        guard !encryptionMigrationRetryScheduled else { return }
        encryptionMigrationRetryScheduled = true
        let delay = encryptionMigrationRetryDelay
        encryptionMigrationRetryDelay = min(delay * 2, 30)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.encryptionMigrationRetryScheduled = false
            self.resumeAcceptedEncryptionMigrations()
            if self.identityRelayVerified { self.requestRelayEncryptionState() }
        }
    }

    func prepareEncryptionKeyForCurrentAccount(reuseExisting: Bool) throws -> (AccountDataKey, String) {
        let account = relayEncryptionState?.dataAccount ?? currentDataAccount
        let value = if reuseExisting,
                       let existing = try DataEncryptionKeyManager.shared.load(dataAccount: account) {
            existing
        } else {
            try DataEncryptionKeyManager.shared.generate()
        }
        return (value, try DataEncryptionKeyManager.shared.recoveryKey(for: value))
    }

    @MainActor func installEncryptionKey(_ value: AccountDataKey) async throws {
        let account = e2eDataAccount
        try await recoveryCoordinator(account: account).installBackedUpKey(value)
        guard e2eDataAccount == account else { throw AtemIdentityError.identityChanged }
    }

    func encryptionRecoveryKey() throws -> String {
        let account = relayEncryptionState?.dataAccount ?? currentDataAccount
        guard let value = try DataEncryptionKeyManager.shared.load(
            dataAccount: account,
            kid: relayEncryptionState?.kid
        ) else {
            throw DataEncryptionKeyError.invalidKey
        }
        return try DataEncryptionKeyManager.shared.recoveryKey(for: value)
    }

    @MainActor func restoreEncryptionKey(_ text: String) async throws {
        let account = relayEncryptionState?.dataAccount ?? currentDataAccount
        let value = try DataEncryptionKeyManager.decodeRecoveryKey(text)
        if let state = relayEncryptionState, state.kid != nil, state.kid != value.kid {
            throw DataEncryptionKeyError.invalidRecoveryKey
        }
        try await recoveryCoordinator(account: account).installBackedUpKey(value)
        guard e2eDataAccount == account else { throw AtemIdentityError.identityChanged }
        if let state = relayEncryptionState, state.mode == "off" {
            setRelayEncryption(mode: "enabling", kid: value.kid)
        } else if let state = relayEncryptionState {
            broadcastEncryptionMode(state)
        }
    }

    func discardEncryptionKeyForCurrentAccount() throws {
        try DataEncryptionKeyManager.shared.delete(
            dataAccount: relayEncryptionState?.dataAccount ?? currentDataAccount
        )
    }

    private var currentDataAccount: String {
        relayAccountDevices
            .first(where: { $0.astationId == AstationIdentity.shared.id })?
            .dataAccount ?? AstationIdentity.shared.id
    }

    private var e2eDataAccount: String { relayEncryptionState?.dataAccount ?? currentDataAccount }

    private static func directVerificationRoute(_ client: ConnectedClient) -> AtemVerificationRoute? {
        guard let deviceId = client.atemId else { return nil }
        return AtemVerificationRoute(clientId: client.id, connectionId: client.id,
            deviceId: deviceId, deviceName: DeviceAuthentication.deviceLabel(client.hostname))
    }

    private func refreshDirectMigrationContexts() {
        let account = e2eDataAccount
        var contexts: [String: MigrationContext] = [:]
        var sessions: [String: AtemSessionContext] = [:]
        for client in connectedClients where !client.id.hasPrefix("relay-") {
            if let route = Self.directVerificationRoute(client) {
                contexts[client.id] = MigrationContext(account: account, route: route)
            }
            if let context = sessionContext(for: client.id) { sessions[client.id] = context }
        }
        migrationContextLock.lock()
        directMigrationContexts = contexts
        directSessionContexts = sessions
        migrationContextLock.unlock()
    }

    private func captureMigrationContext(clientId: String, relayConnectionId: String?) -> MigrationContext? {
        if Thread.isMainThread {
            guard let route = verificationRoute(clientId: clientId, relayConnectionId: relayConnectionId) else { return nil }
            return MigrationContext(account: e2eDataAccount, route: route)
        }
        // Main may be waiting for this socket's event loop; never synchronously hop back.
        guard !clientId.hasPrefix("relay-"), relayConnectionId == nil else { return nil }
        migrationContextLock.lock(); defer { migrationContextLock.unlock() }
        return directMigrationContexts[clientId]
    }

    private func verificationRoute(clientId: String, relayConnectionId: String?) -> AtemVerificationRoute? {
        guard let client = connectedClients.first(where: { $0.id == clientId }), let deviceId = client.atemId else { return nil }
        guard clientId.hasPrefix("relay-") else { return Self.directVerificationRoute(client) }
        guard identityRelayVerified, let relayConnectionId,
              identityRelayAuthentication.isAuthenticated(clientId: clientId, connectionId: relayConnectionId) else { return nil }
        return AtemVerificationRoute(
            clientId: clientId, connectionId: relayConnectionId,
            deviceId: deviceId, deviceName: DeviceAuthentication.deviceLabel(client.hostname)
        )
    }

    private func broadcastEncryptionMode(_ state: RelayEncryptionState) {
        do {
            guard let local = try atemE2EIdentity.state(account: state.dataAccount) else { return }
            let signed = try atemE2EIdentity.signedState(
                account: state.dataAccount,
                key: DataEncryptionKeyManager.shared.load(dataAccount: state.dataAccount, kid: local.kid)
            )
            let message = AstationMessage.encryptionMode(accountState: signed)
            broadcastHandler?(message)
            broadcastToAuthenticatedIdentityRelayClients(message)
        } catch {
            relayEncryptionStatusMessage = error.localizedDescription
        }
    }

    private func sendEncryptionMode(to clientId: String, relayConnectionId: String?) {
        do {
            guard let local = try atemE2EIdentity.state(account: e2eDataAccount) else { return }
            let signed = try atemE2EIdentity.signedState(
                account: e2eDataAccount,
                key: DataEncryptionKeyManager.shared.load(dataAccount: e2eDataAccount, kid: local.kid)
            )
            sendMessage(.encryptionMode(accountState: signed), to: clientId, expectedRelayConnectionId: relayConnectionId)
        } catch {
            relayEncryptionStatusMessage = error.localizedDescription
        }
    }

    private func resumeAcceptedEncryptionMigrations() {
        dispatchPrecondition(condition: .onQueue(.main))
        do {
            var needsRetry = false
            for account in try atemE2EIdentity.pendingMigrationAccounts() {
                do {
                    let state = try atemE2EIdentity.state(account: account)
                    if let committed = try atemE2EIdentity.finishAcceptedMigration(account: account,
                        key: loadMigrationKey(account, state?.kid)) {
                        publishMigrationCommit(committed)
                    }
                } catch {
                    needsRetry = true
                    relayEncryptionStatusMessage = error.localizedDescription
                    NotificationCenter.default.post(name: .relayEncryptionChanged, object: nil)
                }
            }
            if needsRetry { scheduleEncryptionMigrationRetry() }
        } catch {
            relayEncryptionStatusMessage = error.localizedDescription
            scheduleEncryptionMigrationRetry()
        }
    }

    private func publishMigrationCommit(_ committed: AtemMigrationCommit) {
        guard let current = try? atemE2EIdentity.currentMigrationCommit(account: committed.account),
              current.signedState == committed.signedState,
              committed.account == e2eDataAccount else { return }
        let message = AstationMessage.encryptionMode(accountState: committed.signedState)
        broadcastHandler?(message)
        broadcastToAuthenticatedIdentityRelayClients(message)
        if let reported = relayEncryptionState, reported.dataAccount == committed.account,
           let local = try? atemE2EIdentity.state(account: committed.account) {
            relayEncryptionState = reported.withEncryptionState(local)
        }
        relayEncryptionStatusMessage = nil
        NotificationCenter.default.post(name: .relayEncryptionChanged, object: nil)
        if let text = RelayIdentityProtocol.encryptionSetMessage(mode: committed.target, kid: committed.kid) {
            sendRelayIdentityControl(text, label: "relayEncryptionSet")
        }
    }

    private func replicateLocalEncryptionState(account: String, state: AtemAccountState, reported: RelayEncryptionState) {
        guard account == e2eDataAccount else { return }
        var mode = state.mode
        var kid = state.kid
        // Recover a missed replica transition without regressing the authoritative local state.
        if state.mode == "on", reported.mode == "off" || (reported.mode == "on" && reported.kid != state.kid) {
            mode = "enabling"
        } else if state.mode == "off", reported.mode == "on" {
            mode = "disabling"
            kid = (try? atemE2EIdentity.currentMigrationCommit(account: account))?.kid
        }
        guard let text = RelayIdentityProtocol.encryptionSetMessage(mode: mode, kid: kid) else { return }
        sendRelayIdentityControl(text, label: "relayEncryptionSet")
    }

    func requestRelayMerge(targetAstationId: String, freshAccessToken: String? = nil) {
        guard let text = RelayIdentityProtocol.mergeRequestMessage(
            targetAstationId: targetAstationId,
            freshAccessToken: freshAccessToken
        ) else { return }
        relayAccountStatusMessage = "Requesting merge…"
        NotificationCenter.default.post(name: .relayAccountChanged, object: nil)
        sendRelayIdentityControl(text, label: "relayMergeRequest")
    }

    func cancelRelayMerge(requestId: String) {
        guard let text = RelayIdentityProtocol.mergeCancelMessage(requestId: requestId) else { return }
        sendRelayIdentityControl(text, label: "relayMergeCancel")
    }

    func leaveRelayAccountGroup() {
        guard let text = RelayIdentityProtocol.leaveGroupMessage() else { return }
        sendRelayIdentityControl(text, label: "relayLeaveGroup")
    }

    func removeRelayAstation(astationId: String) {
        guard let text = RelayIdentityProtocol.removeAstationMessage(astationId: astationId) else { return }
        sendRelayIdentityControl(text, label: "relayRemoveAstation")
    }

    func setApprovalPushRegistration(_ registration: ApprovalPushRegistration) {
        dispatchPrecondition(condition: .onQueue(.main))
        approvalPushRegistration = registration
        approvalPushUnregistration = nil
        approvalPushRegistrationStatus = "Waiting for a verified relay connection."
        syncApprovalPushRegistration()
    }

    func unregisterApprovalPush(platform: ApprovalPushPlatform) {
        dispatchPrecondition(condition: .onQueue(.main))
        approvalPushRegistration = nil
        approvalPushUnregistration = platform
        syncApprovalPushRegistration()
    }

    private func syncApprovalPushRegistration() {
        guard identityRelayVerified else { return }
        if let platform = approvalPushUnregistration,
           let text = ApprovalPushRegistration.unregisterMessage(platform: platform) {
            sendRelayIdentityControl(text, label: "relayPushUnregister")
        } else if let text = approvalPushRegistration?.registerMessage {
            sendRelayIdentityControl(text, label: "relayPushRegister")
        }
    }

    private func registerRelayAccountIfPossible() {
        guard identityRelayVerified, let owner = signedInAccount, !accountSignInRequired,
              !accountSignInInProgress else { return }
        let generation = identityRelaySocketGeneration
        let accountEpoch = accountGeneration
        let relayURL = stationRelayUrl
        let context = StationRegistrationContext(socket: generation, account: accountEpoch, origin: relayURL)
        guard stationRegistration != context, stationRegistrationPending == nil else { return }
        stationRegistrationPending = context
        // Reauthorization can supersede a task on the same socket and account.
        let registration = UUID()
        stationRegistrationGeneration = registration
        let auth = accountAuth
        Task { [weak self] in
            guard let self else { return }
            do {
                guard try await auth.current()?.session.subject == owner else { throw AccountLoginError.signInRequired }
                let token = try await auth.accessToken(relayURL: relayURL)
                guard try await auth.current()?.session.subject == owner else { throw AccountLoginError.changed }
                let rawLabel = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
                let label = DeviceAuthentication.deviceLabel(rawLabel)
                guard let text = RelayIdentityProtocol.registerAccountMessage(
                    accessToken: token,
                    label: label
                ) else { throw AccountLoginError.invalidResponse }
                await MainActor.run {
                    guard self.identityRelaySocketGeneration == generation, self.accountGeneration == accountEpoch,
                          self.stationRegistrationGeneration == registration,
                          self.stationRelayUrl == relayURL, self.identityRelayVerified,
                          self.signedInAccount == owner, self.stationRegistrationPending == context else { return }
                    self.stationAccountSignInRequired = false
                    self.sendRelayIdentityControl(text, label: "relayRegisterAccount")
                }
            } catch {
                Log.debug("[RelayAccount] Registration deferred: \(error.localizedDescription)")
                await MainActor.run {
                    guard self.identityRelaySocketGeneration == generation, self.accountGeneration == accountEpoch,
                          self.stationRegistrationGeneration == registration,
                          self.stationRelayUrl == relayURL else { return }
                    self.stationRegistrationPending = nil
                    if error as? AccountLoginError == .signInRequired {
                        self.stationAccountSignInRequired = true
                        NotificationCenter.default.post(name: .accountLoginChanged, object: nil)
                    }
                    self.finishStationRegistration(.failure(error))
                    self.relayAccountStatusMessage = error.localizedDescription
                    NotificationCenter.default.post(name: .relayAccountChanged, object: nil)
                }
            }
        }
    }

    private func finishStationRegistration(_ result: Result<Void, Error>) {
        let waiters = stationRegistrationWaiters
        stationRegistrationWaiters.removeAll()
        for waiter in waiters.values { waiter.resume(with: result) }
    }

    private func invalidateStationRegistration() {
        stationRegistrationGeneration = UUID()
        stationRegistration = nil; stationRegistrationPending = nil
        MainActor.assumeIsolated {
            for entry in localStationProxies.values { entry.proxy.close() }
            localStationProxies.removeAll()
        }
        finishStationRegistration(.failure(AccountLoginError.changed))
    }

    private func showMergeApproval(_ approval: RelayMergeApproval) {
        dispatchPrecondition(condition: .onQueue(.main))
        let alert = NSAlert()
        alert.messageText = "Merge Astation data?"
        alert.informativeText = "\(approval.requesterLabel) wants to merge its memories, skills and vaults with this Mac. Both Astations will then use one shared data account."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Approve Merge")
        alert.addButton(withTitle: "Cancel Request")
        let approved = alert.runModal() == .alertFirstButtonReturn
        let text = approved
            ? RelayIdentityProtocol.mergeApprovalMessage(requestId: approval.requestId)
            : RelayIdentityProtocol.mergeCancelMessage(requestId: approval.requestId)
        if let text {
            sendRelayIdentityControl(text, label: approved ? "relayMergeApprove" : "relayMergeCancel")
        }
    }

    private static func accountChangeMessage(_ reason: String) -> String {
        switch reason {
        case "merge_completed": return "Astation data accounts were merged."
        case "merge_cancelled": return "The pending merge was cancelled."
        case "delayed_merge_pending": return "A delayed merge is pending for 24 hours."
        default: return "The account changed on another Astation."
        }
    }

    /// Bind a granted pairing session on the relay (any grant path: relay, LAN, loopback).
    /// While unverified this is a no-op; the next verification's resync includes it.
    func sendRelayBind(sessionId: String) {
        guard let session = deviceSessionStore.get(sessionId: sessionId),
              let host = relaySessionHost(session, genesis: relaySessionGenesis()),
              let text = RelayIdentityProtocol.bindMessage(sessionId: sessionId, host: host) else { return }
        sendRelayIdentityControl(text, label: "relayBind")
    }

    /// Revoke relay bindings for deleted or expired pairing sessions.
    func sendRelayUnbind(sessionIds: [String]) {
        for sessionId in sessionIds {
            guard let text = RelayIdentityProtocol.unbindMessage(sessionId: sessionId) else { continue }
            sendRelayIdentityControl(text, label: "relayUnbind")
        }
    }

    /// Send an intercepted control message on the verified identity socket.
    /// Payloads carry session IDs, so they are never written to the debug log.
    private func sendRelayIdentityControl(_ text: String, label: String) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard identityRelayVerified, let task = identityRelayTask else {
            Log.debug("[RelayIdentity] Relay identity not verified — \(label) deferred to next resync")
            return
        }
        task.send(.string(text)) { error in
            if let error {
                Log.warn("[RelayIdentity] Failed to send \(label): \(error)")
            }
        }
    }

    private func startSessionExpiryTimerIfNeeded() {
        guard sessionExpiryTimer == nil else { return }
        sessionExpiryTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            self?.deviceSessionStore.cleanupExpired()
        }
    }

    private func handleIdentityRelayConnectionEvent(
        _ event: String,
        clientId: String,
        connectionId: String
    ) {
        dispatchPrecondition(condition: .onQueue(.main))
        // A browser proves a local capability; it is never paired as an Atem device.
        if clientId.hasPrefix("relay-browser-") { return }
        switch event {
        case "connected":
            let previous = identityRelayAuthentication.connectionId(for: clientId)
            if identityRelayAuthentication.connect(clientId: clientId, connectionId: connectionId) {
                if let previous { remotePairingConnectionClosed(clientId: clientId, connectionId: previous) }
                terminalConnectionsDidChange?()
                removeClient(withId: clientId)
            }
            requestIdentityRelayAuthentication(clientId: clientId, connectionId: connectionId)
        case "disconnected":
            if identityRelayAuthentication.disconnect(clientId: clientId, connectionId: connectionId) {
                remotePairingConnectionClosed(clientId: clientId, connectionId: connectionId)
                terminalConnectionsDidChange?()
                removeClient(withId: clientId)
            }
        default:
            Log.warn("[AstationHub] Ignored unknown identity relay event: \(event)")
        }
    }

    private func requestIdentityRelayAuthentication(
        clientId: String,
        connectionId: String,
        hostname: String = "unknown"
    ) {
        guard identityRelayVerified,
              !identityRelayAuthentication.isAuthenticated(clientId: clientId, connectionId: connectionId) else { return }
        // A restored relay socket and a racing hello must use the same proof.
        let challenge: String
        if let pending = identityRelayAuthentication.challenge(clientId: clientId, connectionId: connectionId) {
            challenge = pending
        } else {
            challenge = DeviceAuthentication.makeChallenge()
            guard identityRelayAuthentication.issueChallenge(
                clientId: clientId, connectionId: connectionId, challenge: challenge
            ) else {
                Log.warn("[AstationHub] Relay authentication challenge limit reached")
                return
            }
        }
        sendHandler?(.statusUpdate(status: "auth_required", data: [
            "astation_id": AstationIdentity.shared.id,
            "challenge": challenge,
            "transport": "relay",
            "protocol": DeviceAuthentication.protocolVersion,
            "hostname": hostname
        ]), clientId)
        Log.info("[AstationHub] Relay authentication required for \(hostname)")
    }

    private func handleIdentityRelayMessage(
        _ msg: AstationMessage,
        clientId: String,
        connectionId: String
    ) {
        dispatchPrecondition(condition: .onQueue(.main))
        if identityRelayAuthentication.connect(clientId: clientId, connectionId: connectionId) {
            removeClient(withId: clientId)
        }

        if case .statusUpdate(let status, let data) = msg, status == "hello" {
            guard !identityRelayAuthentication.isAuthenticated(
                clientId: clientId,
                connectionId: connectionId
            ) else {
                sendHandler?(.error(message: "Relay client is already authenticated"), clientId)
                Log.warn("[AstationHub] Ignored repeated hello from authenticated relay client \(clientId)")
                return
            }
            let hostname = DeviceAuthentication.deviceLabel(data["hostname"] ?? "unknown")
            requestIdentityRelayAuthentication(clientId: clientId, connectionId: connectionId, hostname: hostname)
            return
        }

        if !identityRelayAuthentication.isAuthenticated(
            clientId: clientId,
            connectionId: connectionId
        ) {
            handleIdentityRelayAuthentication(
                msg,
                clientId: clientId,
                connectionId: connectionId
            )
            return
        }

        if let response = handleMessage(
            msg,
            from: clientId,
            relayConnectionId: connectionId
        ) {
            sendMessage(response, to: clientId, expectedRelayConnectionId: connectionId)
        }
    }

    func broadcastToAuthenticatedIdentityRelayClients(_ message: AstationMessage) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !message.isPrivateAgentTraffic, let message = message.outerSocketMessage else { return }
        for clientId in identityRelayAuthentication.authenticatedClientIds {
            sendHandler?(message, clientId)
        }
    }

    private func handleIdentityRelayAuthentication(
        _ msg: AstationMessage,
        clientId: String,
        connectionId: String
    ) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard case .statusUpdate(let status, let data) = msg,
              status == "auth",
              let challenge = identityRelayAuthentication.challenge(
                clientId: clientId,
                connectionId: connectionId
              ) else {
            Log.warn("[AstationHub] Dropped unauthenticated relay message from \(clientId)")
            return
        }

        guard let atemId = data["atem_id"],
              DeviceAuthentication.relayClientMatchesAtemId(clientId: clientId, atemId: atemId) else {
            sendHandler?(.error(message: "Relay identity does not match authentication proof"), clientId)
            Log.warn("[AstationHub] Rejected mismatched relay authentication identity for \(clientId)")
            return
        }

        if let sessionId = data["session_id"],
           let proof = data["proof"],
           DeviceAuthentication.isValidSessionId(sessionId),
           let session = deviceSessionStore.authenticate(
                sessionId: sessionId,
                atemId: atemId,
                challenge: challenge,
                proof: proof,
                astationId: AstationIdentity.shared.id
           ) {
            finishIdentityRelayAuthentication(
                clientId: clientId,
                atemId: atemId,
                connectionId: connectionId,
                hostname: session.hostname,
                displayName: session.displayName,
                sessionId: session.id,
                response: .statusUpdate(status: "authenticated", data: [
                    "method": "session_proof",
                    "session_id": sessionId,
                    "protocol": DeviceAuthentication.protocolVersion
                ])
            )
            return
        }

        if data["session_id"] != nil {
            sendHandler?(.error(message: "Session proof invalid - pairing required"), clientId)
            return
        }

        guard let pairingCode = data["pairing_code"], let pairingAttemptID = data["pairing_attempt_id"],
              let rawHostname = data["hostname"],
              DeviceAuthentication.isValidPairingCode(pairingCode) else {
            sendHandler?(.error(message: "Invalid relay authentication credentials"), clientId)
            return
        }

        let hostname = DeviceAuthentication.deviceLabel(rawHostname)
        let displayName = HostDisplayName.read(data["display_name"])
        dispatchPrecondition(condition: .onQueue(.main))
        guard MainActor.assumeIsolated({ pairingSession?.beginAuthentication(code: pairingCode,
            attemptID: pairingAttemptID, device: atemId, connection: connectionId) == true }) else {
            sendHandler?(.error(message: "Start a current token-free pairing attempt in Astation first"), clientId)
            return
        }
        let alert = NSAlert()
        alert.messageText = "Remote Atem Pairing Request"
        alert.informativeText = "Device: \(DeviceAuthentication.deviceTitle(displayName: displayName, atemId: atemId))\nCode: \(pairingCode)\n\nAllow this Atem to connect through the relay?"
        alert.addButton(withTitle: "Allow")
        alert.addButton(withTitle: "Deny")
        alert.alertStyle = .informational

        let response = alert.runModal()
        guard identityRelayAuthentication.connectionId(for: clientId) == connectionId,
              MainActor.assumeIsolated({ pairingSession?.canFinishAuthentication(code: pairingCode,
                attemptID: pairingAttemptID, device: atemId, connection: connectionId) == true }) else {
            Log.warn("[AstationHub] Relay connection changed while pairing approval was pending")
            return
        }
        guard response == .alertFirstButtonReturn else {
            MainActor.assumeIsolated { pairingSession?.reject() }
            identityRelayAuthentication.reject(clientId: clientId, connectionId: connectionId)
            sendHandler?(.auth(info: ["status": "denied", "message": "Pairing denied by user"]), clientId)
            return
        }
        let session = deviceSessionStore.create(hostname: hostname, atemId: atemId, displayName: displayName)
        MainActor.assumeIsolated {
            pairingSession?.authenticated(.init(device: atemId, session: session.id, connection: connectionId),
                code: pairingCode, attemptID: pairingAttemptID)
        }
        finishIdentityRelayAuthentication(
            clientId: clientId,
            atemId: atemId,
            connectionId: connectionId,
            hostname: hostname,
            displayName: displayName,
            sessionId: session.id,
            response: .auth(info: [
                "status": "granted",
                "session_id": session.id,
                "token": session.token,
                "protocol": DeviceAuthentication.protocolVersion
            ])
        )
    }

    private func finishIdentityRelayAuthentication(
        clientId: String,
        atemId: String,
        connectionId: String,
        hostname: String,
        displayName: String?,
        sessionId: String,
        response: AstationMessage
    ) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard identityRelayAuthentication.authenticate(
            clientId: clientId,
            atemId: atemId,
            connectionId: connectionId
        ) else {
            sendHandler?(.error(message: "Relay identity does not match authentication proof"), clientId)
            Log.warn("[AstationHub] Refused stale or mismatched relay authentication for \(clientId)")
            return
        }
        sendHandler?(response, clientId)
        addClient(
            ConnectedClient(
                id: clientId,
                clientType: "Atem",
                connectedAt: Date(),
                hostname: "relay:\(hostname)",
                displayName: displayName,
                atemId: atemId,
                authenticationSessionId: sessionId
            ),
            relayConnectionId: connectionId
        )
        Log.info("[AstationHub] Authenticated relay Atem: \(hostname)")
    }

    private func sendMessage(
        _ message: AstationMessage,
        to clientId: String,
        expectedRelayConnectionId: String?
    ) {
        guard clientId.hasPrefix("relay-"), let expectedRelayConnectionId else {
            sendHandler?(message, clientId)
            return
        }

        let sendIfCurrent = { [weak self] in
            guard let self,
                  self.identityRelayAuthentication.connectionId(for: clientId) == expectedRelayConnectionId else {
                Log.warn("[AstationHub] Dropped response for replaced relay connection")
                return
            }
            self.sendHandler?(message, clientId)
        }
        if Thread.isMainThread {
            sendIfCurrent()
        } else {
            DispatchQueue.main.async(execute: sendIfCurrent)
        }
    }

    private static func isRelayAuthenticationControl(_ message: AstationMessage) -> Bool {
        switch message {
        case .statusUpdate(let status, _):
            return status == "auth_required" ||
                status == "authenticated" ||
                status == "auth" ||
                status == "error"
        default:
            return false
        }
    }
}

// MARK: - Data Models

struct ConnectedClient: Identifiable {
    let id: String
    let clientType: String
    let connectedAt: Date
    var hostname: String = "unknown"
    var displayName: String?
    var atemId: String?
    var authenticationSessionId: String?
    var tag: String = ""
    var lastActivity: Date = Date()
    var isFocused: Bool = false

    /// Name and atem_id as a host is chosen by people.
    var label: String {
        AtemClientListModel.displayName(displayName: displayName, atemId: atemId, fallbackId: id)
    }
}


struct AgoraProject: Codable, Identifiable, Sendable {
    let id: String
    let name: String
    let vendorKey: String   // app_id
    let signKey: String     // app_certificate
    let status: String
    let created: UInt64     // Unix timestamp

    // Computed properties for backward-compatible WebSocket serialization
    var description: String { name }
    var createdAt: Date { Date(timeIntervalSince1970: TimeInterval(created)) }

    enum CodingKeys: String, CodingKey {
        case id, name, vendorKey = "vendor_key", signKey = "sign_key", status, created
        // Also encode the fields Atem expects
        case description, createdAt = "created_at"
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(vendorKey, forKey: .vendorKey)
        try container.encode(signKey, forKey: .signKey)
        try container.encode(status, forKey: .status)
        try container.encode(created, forKey: .created)
        // Include fields Atem expects over WebSocket
        try container.encode(name, forKey: .description)
        try container.encode(formatUnixTimestamp(created), forKey: .createdAt)
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        vendorKey = try container.decodeIfPresent(String.self, forKey: .vendorKey) ?? id
        signKey = try container.decodeIfPresent(String.self, forKey: .signKey) ?? ""
        status = try container.decode(String.self, forKey: .status)
        created = try container.decodeIfPresent(UInt64.self, forKey: .created) ?? 0
    }

    init(id: String, name: String, vendorKey: String, signKey: String, status: String, created: UInt64) {
        self.id = id
        self.name = name
        self.vendorKey = vendorKey
        self.signKey = signKey
        self.status = status
        self.created = created
    }
}

private func formatUnixTimestamp(_ ts: UInt64) -> String {
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd"
    formatter.timeZone = TimeZone(identifier: "UTC")
    return formatter.string(from: Date(timeIntervalSince1970: TimeInterval(ts)))
}

struct TokenResponse {
    let token: String
    let channel: String
    let uid: String
    let expiresIn: String
}

struct SystemStatus {
    let connectedClients: Int
    let claudeRunning: Bool
    let uptimeSeconds: UInt64
    let projects: Int
}

// MARK: - Notification Names

extension Notification.Name {
    static let authResponseReady = Notification.Name("authResponseReady")
    static let voiceCodingResponseReceived = Notification.Name("VoiceCodingResponseReceived")
    static let rtcJoinSuccess = Notification.Name("RtcJoinSuccess")
}
