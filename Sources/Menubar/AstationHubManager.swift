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
            refreshSessionConnections()
            MainActor.assumeIsolated { closeLinkedStationSessions() }
            terminalConnectionsDidChange?()
        }
    }
    @Published var projects: [AgoraProject] = []
    @Published var selectedProject: AgoraProject?
    @Published var startTime = Date()

    /// Agents reported by each Atem, keyed by clientId.
    @Published var agentsByClientId: [String: [AtemAgentInfo]] = [:]
    @Published private(set) var sessionStatusByClientId: [String: AtemSessionClient.ConnectionStatus] = [:]
    @Published private(set) var hostWorkRevision: UInt64 = 0
    @MainActor private var hostWorkClients: [String: RemoteHostWork] = [:]
    @MainActor private var hostWorkAccounts: [String: String] = [:]
    private let hostWorkJournal = AtemHostWorkJournal()
    /// User-pinned active client ID. Overrides focus-based routing when set.
    @Published var pinnedClientId: String?
    @Published private(set) var remoteInputStatusMessage: String?
    @Published private(set) var pairingState = NativePairingState.idle
    @MainActor private var pairingSession: NativePairingSession?

    private var hubStartTime = Date()
    private(set) var accountAuth: AstationAccountAuth
    private let makeStationAccountAuth: (AccountServiceSettings, String) throws -> AstationAccountAuth
    @MainActor private var stationAuthorizations: [String: AstationAccountAuth] = [:]
    private let accountDefaults: UserDefaults
    private(set) var portalSettings: AccountServiceSettings?
    private(set) var portalAuth: AstationAccountAuth?
    let portalAPI: PortalAPIClient
    @Published private(set) var signedInAccount: String? {
        didSet {
            guard let account = signedInAccount else { return }
            // As the app starts there is none before.
            let isAnother = earlierMessages.account.map { $0 != account } == true
            if earlierMessages.use(account: account) { chatFiles.clear() }
            if isAnother { ChatPictures.removeOriginals() }
        }
    }
    /// The account's display name from its last verified sign-in, when Auth provides one.
    @Published private(set) var signedInName: String?
    @Published private(set) var accountSignInRequired = true
    @Published private(set) var stationAccountSignInRequired = true
    @Published private(set) var accountSignInInProgress = false
    var needsAccountSignIn: Bool { signedInAccount == nil || accountSignInRequired || stationAccountSignInRequired }
    /// The saved sign-in was read and there is none to use, so this Mac has no connection to any host. A sign-in that
    /// can't be read while the Mac is locked, or used without a network, isn't signed out.
    @Published private(set) var isSignedOut = false
    /// It ended by itself: an update needs a new one, or Agora.Build ended it.
    @Published private(set) var signInEnded = false
    /// An account was signed in here, and the owner didn't sign it out.
    private let signedInKey = "astationAccountSignedIn"
    @Published private(set) var agoraConnection: PortalAgoraConnection?
    private var projectLoadTask: Task<Void, Never>?
    @Published private var accountGeneration = UUID() {
        didSet {
            verifierReportTask?.cancel()
            deviceRound?.cancel()
            MainActor.assumeIsolated {
                activity.clear(); schedules.clear(); hostLocks.forget()
                hostCommands.values.forEach { $0.forget() }; hostCommands = [:]
                seenRepos = RemoteSeenRepos(); reposAsked = [:]; RepoLabels.shared.byKey = [:]
            }
        }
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
        /// `deviceNameRevision` when it was sent, so a rename registers again.
        let name: Int
    }
    private struct StationRegistrationRefusal: LocalizedError {
        let reason: String?

        var errorDescription: String? {
            let summary = "The selected Station declined this Mac's account registration."
            let detail = reason?.split(whereSeparator: \.isWhitespace).joined(separator: " ") ?? ""
            if detail.isEmpty { return summary + " Review this Mac's registration in Settings > Devices and Security." }
            return summary + " " + String(detail.prefix(512))
        }
    }
    private var stationRegistration: StationRegistrationContext?
    private var stationRegistrationPending: StationRegistrationContext?
    private var stationRegistrationGeneration = UUID()
    private var deviceNameRevision = 0
    private var stationRegistrationWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var configuredStationOrigin: String
    private var stationRouteAccountDuringTransition: String?

    private static func stationAccountAuth(settings: AccountServiceSettings, origin: String) throws -> AstationAccountAuth {
        let configuration = try AccountOIDCConfiguration(issuer: settings.issuer, clientID: settings.clientID,
            resource: origin, requiredScope: "astation.remote")
        let context = SHA256.hash(data: Data([settings.issuer, settings.clientID, origin].joined(separator: "|").utf8))
            .map { String(format: "%02x", $0) }.joined()
        return AstationAccountAuth(configuration: configuration,
            storage: AccountKeychainStorage(service: "build.agora.astation.station-account-v1." + context, whileLocked: true))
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
                followSignIn()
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
            followSignIn()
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
        let context = StationRegistrationContext(socket: identityRelaySocketGeneration, account: epoch, origin: origin,
            name: deviceNameRevision)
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

    /// The end of an account's setup, under the answer it just got: Station records which Agora.Build account owns the
    /// hosts. The setup stands without it: a signed record is sent again, or Settings › Account offers Finish Setup….
    @MainActor func recordOwnerAfterSetup(_ coordinator: AstationRecoveryCoordinator, under owner: OwnerConfirmation) async {
        guard owner.at != nil, coordinator.ownerRecord == .missing else { return }
        do { try await recordOwner(coordinator, under: owner) } catch {
            Log.warn("[Account] Station hasn't recorded the hosts' owner: \(error.localizedDescription)")
            resendOwnerRecord()
        }
    }

    /// Finish Setup…: what's left of the account's setup, asked for once.
    @MainActor func finishAccountSetup() async throws {
        try await prepareAccountSecurityAccess()
        let account = signedInAccount
        if try await accountAuth.current()?.session.authenticatedAt == nil {
            try await signInAccount()
            guard signedInAccount == account else { throw AccountLoginError.changed }
        }
        let coordinator = try recoveryCoordinator(), owner = OwnerConfirmation()
        _ = try await coordinator.exportedKit(under: owner)
        do { try await recordOwner(coordinator, under: owner) } catch {
            resendOwnerRecord()
            throw error
        }
    }

    /// Sends a signed record Station never answered until it does. Its receipt comes even after the request expired.
    @MainActor func resendOwnerRecord() {
        guard !needsAccountSignIn, let coordinator = try? recoveryCoordinator(), coordinator.ownerRecord == .waiting else { return }
        ownerRecordTask?.cancel()
        ownerRecordTask = Task { @MainActor [weak self] in
            while !Task.isCancelled, let self, self.accountRecovery === coordinator, !self.needsAccountSignIn,
                  coordinator.ownerRecord == .waiting {
                do { try await self.recordOwner(coordinator, under: nil) } catch {
                    Log.info("[Account] Station hasn't recorded the hosts' owner yet: \(error.localizedDescription)")
                    // Only the account that signed it can send it; the next sign-in starts this again.
                    if error as? AccountLoginError == .changed { return }
                }
                guard coordinator.ownerRecord == .waiting else { return }
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    @MainActor private func recordOwner(_ coordinator: AstationRecoveryCoordinator, under owner: OwnerConfirmation?) async throws {
        let origin = stationRelayUrl, epoch = accountGeneration, account = signedInAccount, auth = accountAuth
        let current = { [weak self] in
            self?.accountGeneration == epoch && self?.stationRelayUrl == origin && self?.accountRecovery === coordinator
        }
        let before = coordinator.ownerRecord
        defer {
            if coordinator.ownerRecord != before { NotificationCenter.default.post(name: .accountLoginChanged, object: nil) }
        }
        _ = try await auth.accessToken(relayURL: origin)
        guard let session = try await auth.current()?.session, current(), session.subject == account else {
            throw AccountLoginError.changed
        }
        try await coordinator.recordOwner(session: session, under: owner, current: current)
        if coordinator.ownerRecord == .recorded { Log.info("[Account] Station recorded the hosts' owner") }
    }

    private var ownerRecordTask: Task<Void, Never>?
    private var portalProjects: [String: PortalAPIClient.Project] = [:]
    private var projectCache: PortalProjectCache?
    @Published private(set) var projectCacheUpdatedAt: Date?
    @Published private(set) var usingSavedProjects = false

    private static func makePortalAuth(settings: AccountServiceSettings?) -> AstationAccountAuth? {
        guard let settings, let config = try? settings.oidcConfiguration else { return nil }
        // Include the destination as well as the issuer/audience in credential storage isolation.
        return AstationAccountAuth(configuration: config,
            storage: AccountKeychainStorage(service: "build.agora.astation.portal-account-v1." + settings.storageContext,
                whileLocked: true))
    }
    let rtcManager = RTCManager()
    let deviceSessionStore: SessionStore
    lazy var sessionLinkManager = SessionLinkManager(hubManager: self)
    @Published var projectLoadError: String?

    /// Opaque handle to the C core engine (VAD + signaling pipeline).
    private var coreHandle: OpaquePointer?

    /// Used by tests to inject a mock relay URL without touching UserDefaults.
    var _testRelayUrlOverride: String? = nil
    @MainActor func _testInstallRecovery(_ coordinator: AstationRecoveryCoordinator) { accountRecovery = coordinator }

    /// Guards against concurrent identity relay reconnect attempts.
    private var identityRelayActive = false
    /// Set once the app started it. Signing in starts it again.
    private var identityRelayWanted = false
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
    @Published private(set) var relayAccountDevices: [RelayAccountDevice] = []
    /// Devices asking to be managers, as the request watcher last read them.
    @Published var managerRequests: [ManagerRequestNotice] = []
    @Published private(set) var relayAccountStatusMessage: String?
    @Published private(set) var relayEncryptionState: RelayEncryptionState? {
        didSet {
            if relayEncryptionState != nil, stationRouteAccountDuringTransition != nil {
                stationRouteAccountDuringTransition = nil
                MainActor.assumeIsolated { for bridge in retainedRouteRelays.values { bridge.wakeHosts() } }
            }
        }
    }
    @Published var relayEncryptionStatusMessage: String?
    private struct MigrationContext {
        let account: String
        let route: AtemVerificationRoute
    }
    let atemE2EIdentity: AtemE2EIdentity
    @MainActor private var accountRecovery: AstationRecoveryCoordinator? {
        didSet {
            updateVerifierPolling()
            refreshListedHosts()
            // Settings' key status reads through it; posted later, since a render may ask for the coordinator.
            if accountRecovery !== oldValue {
                DispatchQueue.main.async { NotificationCenter.default.post(name: .accountKeyChanged, object: nil) }
            }
        }
    }

    private var verifierReportTimer: Timer?
    private var verifierReportTask: Task<Void, Never>?
    /// The device check's background round. One is due at start, on becoming active and after each list change.
    private var deviceRound: Task<Void, Never>?
    private var deviceRoundDue = false
    private var verifierWakeGeneration = UUID()
    @MainActor private var approvalPushHints: RemotePushHints?
    @MainActor private var approvalPushScope: String?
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
    /// Ended before the session goes, so that the Portal still hears of it.
    weak var discussion: ChatTalk?
    weak var session: OpenSession?
    /// Awaited before sign-out or an account switch clears the session, while presence can still be ended.
    var accountWillClear: (@MainActor () async -> Void)?
    /// Runs once Agora.Build has given the projects: after start, and after each refresh.
    var projectsDidLoad: (@MainActor () -> Void)?

    /// What the manager request watcher polls: nothing while signed out or before account security is set up.
    @MainActor func managerRequestContext() -> ManagerRequestWatcher.Context? {
        guard !needsAccountSignIn, let owner = signedInAccount, portalSettings != nil,
              let coordinator = try? recoveryCoordinator(), coordinator.committedGenesis != nil else { return nil }
        let epoch = accountGeneration, origin = stationRelayUrl, account = e2eDataAccount
        return .init(scope: [owner, account, origin, epoch.uuidString].joined(separator: "\n"), source: coordinator,
            current: { [weak self, weak coordinator] in
                guard let self, let coordinator else { return false }
                return self.accountRecovery === coordinator && self.accountGeneration == epoch &&
                    self.e2eDataAccount == account && self.stationRelayUrl == origin &&
                    self.signedInAccount == owner && !self.needsAccountSignIn
            })
    }

    @MainActor private func updateVerifierPolling() {
        verifierReportTask?.cancel()
        deviceRound?.cancel()
        deviceRoundDue = true
        verifierReportTimer?.invalidate()
        verifierReportTimer = nil
        guard accountRecovery?.answersDeviceChecks == true else { return }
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

    /// This host's verified link at `head` that can answer a messaging key request.
    @MainActor func messagingLink(for hostID: String, head: LogHead) -> AstationR9Connection? {
        r9Connections.values.first {
            $0.context.account == e2eDataAccount && $0.context.device == hostID && $0.membershipHead == head &&
                $0.advertisesHostMessaging == true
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

    /// What the Station's AI writes about a chat's message.
    @MainActor func askAI(_ ask: RemoteAIAsk) async throws -> String { try await stationAI().askAI(ask) }

    /// `everyHours`: between the runs of a schedule.
    @MainActor func checkTask(_ task: String, everyHours: Int? = nil) async throws -> RemoteTaskCheck {
        try await stationAI().checkTask(task, language: ChatHelp.language, everyHours: everyHours)
    }

    /// Whether the Station has the voice AI for a real-time discussion.
    @MainActor func offersTalk() async throws -> Bool { try await stationAI().offersTalk() }

    @MainActor func talkLink() throws -> RemoteTalkLink { RemoteTalkSocket(station: try stationAI()) }

    /// The Portal's rooms, for a discussion with other people.
    @MainActor func talkRooms() throws -> RemoteRoomHTTP {
        guard !needsAccountSignIn, let settings = portalSettings, let auth = portalAuth else { throw AccountLoginError.signInRequired }
        return try RemoteRoomHTTP(origin: settings.portalURL, http: portalAPI.http) { try await auth.accessToken() }
    }

    /// For a guest, who needs no account.
    @MainActor func sessionPortal() throws -> RemoteRoomHTTP {
        guard let settings = portalSettings else { throw AccountLoginError.configuration }
        return try RemoteRoomHTTP(guestAt: settings.portalURL, http: portalAPI.http)
    }

    @MainActor private func stationAI() throws -> RemoteRecoveryHTTP {
        guard !needsAccountSignIn, let owner = signedInAccount else { throw AccountLoginError.signInRequired }
        let epoch = accountGeneration, origin = stationRelayUrl
        return try verifierTransport { [weak self] in
            self?.accountGeneration == epoch && self?.signedInAccount == owner && self?.stationRelayUrl == origin
        }
    }

    @MainActor var talkRepos: TalkRepos? { signedInAccount.map { TalkRepos(defaults: accountDefaults, account: $0) } }

    /// Runs `body` with `reach`, which opens r9 channels through Station to the given hosts of a signed list
    /// that this Mac holds no channel to and waits for their welcomes. They close when `body` returns.
    /// `confirm` asks the owner in place of the channel signer's own prompt.
    @MainActor func withListedHostChannels<T>(for coordinator: AstationRecoveryCoordinator, current: @escaping () -> Bool,
        confirm: (() async -> Bool)? = nil, _ body: (_ reach: @escaping AstationRecoveryCoordinator.ReachHosts) async throws -> T
    ) async throws -> T {
        stationHostChannels.retain()
        defer { stationHostChannels.release() }
        return try await body { [weak self] hosts, log in
            guard let self else { throw AccountLoginError.changed }
            let live = try self.verifierContext(for: coordinator)
            let account = self.e2eDataAccount
            let linked = Set(self.r9Connections.values.filter { $0.isCurrent && $0.context.account == account }
                .map(\.context.device))
            try await self.stationHostChannels.open(hosts, in: log, account: account, linked: linked,
                deviceCheck: coordinator.deviceCheck(for: log), confirm: confirm, live: live, current: current)
        }
    }

    /// The device check's sentence with the host's or device's name, and any other error as it is.
    @MainActor func named(_ error: Error) -> Error {
        guard let blocker = error as? RemoteDeviceCheck.Blocker else { return error }
        return blocker.named { name(of: $0) }
    }

    /// A host's or a device's name, else its ID.
    @MainActor func name(of id: String) -> String {
        HostDisplayName.read(supportedAtemClients.first { $0.atemId == id }?.displayName ?? stationHostName(id))
            ?? accountDeviceName(id)
    }

    @MainActor private func pollLocalVerifier() {
        guard let coordinator = accountRecovery,
              let current = try? verifierContext(for: coordinator) else { return }
        if verifierReportTask == nil {
            verifierReportTask = Task { [weak self] in
                defer { self?.verifierReportTask = nil }
                try? await coordinator.answerDeviceChecks(current: current) { active in
                    guard let self else { throw AccountLoginError.changed }
                    return try self.verifierTransport(current: active)
                }
            }
        }
        if deviceRoundDue, deviceRound == nil {
            deviceRoundDue = false
            deviceRound = Task { [weak self] in
                defer { self?.deviceRound = nil }
                try? await coordinator.askSilentDevices(current: current)
            }
        }
    }

    @objc private func appDidBecomeActive() { deviceRoundDue = true }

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
              body["kind"] as? String != "unlock_requested", body["kind"] as? String != "task_status",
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
                self.sendMessage(message, to: route.clientId, expectedRelayConnectionId: route.connectionId)
            },
            sendChannel: { [weak self] host, operation in
                self?.r9Connections(to: host).lazy.compactMap { $0.sendUnlock(operation) }.first
            },
            hasChannel: { [weak self] host in self?.r9Connections(to: host).contains(where: \.takesUnlocks) == true },
            openForUnlock: { [weak self] host, events in
                guard let self else { throw RemoteChannelError.staleLink }
                return try await self.openForUnlock(host, events)
            },
            present: { [weak self] prompt, decide in self?.hostUnlockRequests.present(prompt, decide) ?? {} },
            revoke: { [weak self] host, generation in self?.removeHostFromAccount(host, generation: generation) },
            notify: { [weak self] notice in self?.custodyNotice(notice) },
            cred: { [weak self] host in self?.hostCred(host) },
            sendLock: { [weak self] host, lock in self?.r9Connections(to: host).forEach { $0.sendHostLock(lock) } },
            lockChanged: { [weak self] host in self?.hostLockChanged(host) },
            requests: requestsEnvironment(),
            started: { [weak self] in
                self?.offerPendingHostRemoval()
                self?.atemKeys.resync()
                self?.accountRecovery?.announceCommittedKey()
            },
            taskHinted: { [weak self] hint in self?.taskHinted(hint) },
            keyHints: { [weak self] hints in
                // Key work signs, so it waits for an unlocked screen. Station lists the same hints at the next poll.
                guard let self, !self.atemE2EIdentity.screenLocked() else { return }
                self.atemKeys.poll(hints: hints)
                self.accountRecovery?.announceCommittedKey()
                self.rotateKeyIfDue()
            })
    }

    /// This Mac's own channel to `host` for an unlock that waits there and nothing else, with the owner not asked: with
    /// the screen locked too, but not while another user's session is in front.
    @MainActor private func openForUnlock(_ host: String, _ events: @escaping (RemoteAgentChannel.Event) -> Void) async throws
        -> RemoteUnlockChannel {
        let coordinator = try recoveryCoordinator(), current = try verifierContext(for: coordinator)
        let signer = try AstationChannelSigner.forUnlocks(identity: atemE2EIdentity, keyID: AstationIdentity.shared.id,
            active: { !ManagerRequestWatcher.sessionPauses.contains(.resigned) })
        return try await verifierTransport(current: current).openForUnlock(host: host, device: AstationIdentity.shared.id,
            signer: signer, log: { try await coordinator.refreshCustodyMembership() }, isCurrent: current, observe: events)
    }

    /// Agents' requests: over this Mac's channels, with the account's credentials and Agora Console's projects.
    @MainActor private func requestsEnvironment() -> RemoteAgentRequests.Environment {
        RemoteAgentRequests.Environment(
            items: { [weak self] host in self?.requestItems(host) },
            agents: { [weak self] host in self?.sessionAgents(host) },
            store: { [weak self] in
                guard let self else { throw RemoteChannelError.staleLink }
                return RemoteCredentialStore(try self.atemCredentials.custodian())
            },
            connections: { [weak self] in
                [RemoteAccountConnection(.agora(projects: self?.projects ?? [], account: nil, saved: nil))]
            },
            key: { [weak self] id in
                guard let self else { throw RemoteChannelError.staleLink }
                let project = try await self.projectWithCertificate(id: id)
                return RemoteAgoraKey(appID: project.vendorKey, certificate: project.signKey)
            },
            changed: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    await self.agentRequests.read()
                    // One that ended leaves the list; what a new approval adds is read with its answer.
                    if !self.sessionAccesses.list.isEmpty { await self.sessionAccesses.read() }
                }
            })
    }

    @MainActor private func requestItems(_ host: String) -> RemoteHostItems? {
        r9Connections(to: host).lazy.compactMap(\.requestItems).first
    }

    /// A host's agents by session, while a channel to it has listed them.
    @MainActor private func sessionAgents(_ host: String) -> [String: RemoteAgentRequests.Agent]? {
        guard let client = r9Connections(to: host).lazy.compactMap({ self.nativeSessionClients[$0.context.route.clientId] })
            .first(where: \.hasRegistrySnapshot) else { return nil }
        return client.registry.compactMapValues {
            RemoteAgentRequests.Agent(provider: $0.provider, process: $0.process_gen, group: $0.group_id, state: $0.state)
        }
    }

    /// Agents' requests for Settings › Connections and Credentials, and what agents have for one session.
    @MainActor private(set) lazy var agentRequests = AgentRequests(store: AgentRequestStore(
        requests: { [weak self] in self?.atemCustody.requests() }, agents: { [weak self] in self?.sessionAgents($0) },
        channel: { [weak self] host, owner in
            guard let self else { throw RemoteChannelError.staleLink }
            try await self.connect(host, reason: "connect to \(self.lockHost(host).name)", owner: owner)
            guard let items = self.requestItems(host) else { throw HostLockError.unreachable }
            return items
        }), sessions: sessionAccesses)
    @MainActor private(set) lazy var sessionAccesses = SessionAccesses(store: SessionAccessStore(
        store: { [weak self] in
            guard let self else { throw RemoteChannelError.staleLink }
            return RemoteCredentialStore(try self.atemCredentials.custodian())
        }, agents: { [weak self] in self?.sessionAgents($0) }))

    /// The channel to `host` for what the owner just asked for, opened as its page in Agents opens it when there is
    /// none. `owner`'s answer covers connecting too.
    @MainActor private func connect(_ host: String, reason: String, owner: OwnerConfirmation) async throws {
        guard requestItems(host) == nil else { return }
        guard lockHost(host).status != .offline else { throw HostLockError.unreachable }
        openStationHost(host)
        let id = clientID(host: host), account = e2eDataAccount, origin = stationRelayUrl, epoch = accountGeneration
        guard let client = sessionClient(for: id) else { throw stationHostNotices[host].map(HostLockError.init) ?? .unreachable }
        client.refresh()
        try await stationHostChannels.firstWelcome({ [weak self] in self?.requestItems(host) != nil },
            confirm: { await owner.answer(reason: reason) != nil },
            current: { [weak self] in
                self?.e2eDataAccount == account && self?.stationRelayUrl == origin && self?.accountGeneration == epoch
            })
        guard requestItems(host) != nil else { throw HostLockError.unreachable }
    }

    @MainActor private var keyRotation: Task<Void, Never>?
    @MainActor private var keyRotationPacing = AtemKeyRotationPacing()
    @MainActor private var keyListCache = AtemKeyListCache()

    /// The account key changes by rule, silently in the background, when this Mac is a key custodian and a removal
    /// or demotion came after the newest `k_backup`. Rotation work a crash or a failed write left is finished first,
    /// due or not. From a commit or a poll alike, an attempt that didn't rotate waits `retryDelay` before the next.
    @MainActor func rotateKeyIfDue() {
        let now = AtemCustodyController.wallMs()
        guard keyRotation == nil, keyRotationPacing.mayTry(now: now),
              let coordinator = accountRecovery, coordinator.accountID == e2eDataAccount, !coordinator.isBusy,
              let log = try? coordinator.custodyMembership(),
              custodyStanding(log: log, deviceId: coordinator.managerID) == .custodian else { return }
        let due = keyListCache.reading(log).due, unfinished = coordinator.unfinishedKey
        guard due || unfinished else { return }
        keyRotationPacing.tried(at: now)
        keyRotation = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.keyRotation = nil }
            let on = await self.atemKeys.onKids()
            do {
                if let kid = try await coordinator.rotateKey(on: on, manual: false) {
                    Log.info("[Keys] Rotated to key \(kid)")
                    self.keyRotationPacing.clear()
                }
            } catch RemoteRecoveryError.busy {
                self.keyRotationPacing.clear()
            } catch {
                Log.warn("[Keys] Rotation stopped: \(error.localizedDescription)")
                self.atemKeys.rotationStopped(error)
            }
        }
    }

    /// Settings' rotation. The new kid, or nil when another manager changed the key first. Its errors are
    /// Settings' to show, not the automatic rotation's.
    @MainActor func rotateAccountKey() async throws -> String? {
        let coordinator = try recoveryCoordinator()
        let on = await atemKeys.onKids()
        return try await coordinator.rotateKey(on: on, manual: true)
    }

    /// After the owner's in-app confirmation.
    @MainActor func deleteUnreadable(kid: String, count: Int) async throws {
        try await atemKeys.deleteUnreadable(kid: kid, count: count)
    }

    @MainActor func accountKeyStatus() -> AtemKeyStatus { accountKeyReading().status }

    /// The key's status, and how many hosts the device list holds to use it.
    @MainActor func accountKeyReading() -> (status: AtemKeyStatus, hosts: Int) {
        guard let coordinator = accountRecovery, coordinator.accountID == e2eDataAccount,
              let log = try? coordinator.custodyMembership() else { return (.unavailable, 0) }
        let reading = keyListCache.reading(log)
        return (atemKeys.status(log: log, hosts: reading.hosts, due: reading.due), reading.hosts.count)
    }

    // MARK: - Devices and Security

    /// The device list's native members; none while this Mac can't read the list.
    @MainActor func accountDeviceMembers() -> [AccountDeviceRow.Member] {
        guard !needsAccountSignIn, portalSettings != nil, let coordinator = try? recoveryCoordinator(),
              let log = try? coordinator.custodyMembership(), log.accountId() == coordinator.accountID,
              log.frozen() == nil else { return [] }
        return log.members().filter { $0.kind == "native" && $0.status == .active }
            .map { AccountDeviceRow.Member(id: $0.deviceId, roles: $0.roles) }
    }

    @MainActor func accountDevicesPending() -> AccountDeviceRow.Pending {
        guard let coordinator = accountRecovery, coordinator.accountID == e2eDataAccount,
              coordinator.relayURL == stationRelayUrl else { return .init() }
        return .init(removal: try? coordinator.pendingDeviceRemoval(), access: try? coordinator.pendingDeviceAccess(),
            offer: coordinator.managerOfferTarget)
    }

    /// Devices and Security's list: the device list's members and the devices Station registers, as one.
    @MainActor func accountDeviceRows(lastSeen: (Int64) -> String) -> [AccountDeviceRow] {
        AccountDeviceRow.rows(thisMac: AstationIdentity.shared.id, macName: thisMacName, registered: relayAccountDevices,
            members: accountDeviceMembers(), pending: accountDevicesPending(), lastSeen: lastSeen)
    }

    /// Station's name for one of the account's devices, else its ID.
    func accountDeviceName(_ id: String) -> String {
        if id == AstationIdentity.shared.id, let name = thisMacName { return name }
        return relayAccountDevices.first { $0.astationId == id }.map(\.label).flatMap { $0.isEmpty ? nil : $0 } ?? id
    }

    @MainActor private func keyEnvironment() -> AtemKeyController.Environment {
        AtemKeyController.Environment(
            scope: { [weak self] in self?.custodyScope() },
            log: { [weak self] in
                guard let self else { throw RemoteChannelError.staleLink }
                return try self.recoveryCoordinator().custodyMembership()
            },
            keys: { scope in
                Dictionary(try DataEncryptionKeyManager.shared.recoveryKeys(dataAccount: scope.account).map { ($0.kid, $0.key) },
                    uniquingKeysWith: { first, _ in first })
            },
            readBook: { [atemE2EIdentity] scope in try atemE2EIdentity.keyBook(account: scope.account) },
            writeBook: { [atemE2EIdentity] scope, book in try atemE2EIdentity.writeKeyBook(book, account: scope.account) },
            signer: { [atemE2EIdentity] scope in try atemE2EIdentity.keySigner(deviceID: scope.device) },
            station: { [accountAuth] scope in
                try RemoteCustodyHTTP(relayURL: scope.station, accessToken: { try await accountAuth.accessToken(relayURL: scope.station) })
            },
            hintKeys: { [atemE2EIdentity] scope in try AstationCustodyKeyProvider(identity: atemE2EIdentity, keyID: scope.device) },
            send: { [weak self] host, operation in
                guard let self else { return nil }
                for link in self.r9Connections.values where link.context.device == host && link.context.account == self.e2eDataAccount {
                    if let id = link.sendKeys(operation) { return id }
                }
                return nil
            },
            ready: { [weak self] in
                guard let self else { return [] }
                return self.r9Connections.values.filter { $0.context.account == self.e2eDataAccount && $0.advertisesKeys }
                    .map(\.context.device)
            },
            reseal: { [weak self, accountAuth, atemE2EIdentity] scope, log, kid, retired, count in
                let keys = try DataEncryptionKeyManager.shared.recoveryKeys(dataAccount: scope.account).map { AccountKey(kid: $0.kid, k: $0.key) }
                let signing = try atemE2EIdentity.remotePublicKeys(create: false).signing
                try await RemoteGroupReposHTTP(relayURL: scope.station,
                    accessToken: { try await accountAuth.accessToken(relayURL: scope.station) }).resealAll(in: log, keys: keys,
                        under: kid, device: scope.device, sign: { try atemE2EIdentity.signRowsRequest($0, expectedPublicKey: signing) })
                guard let self else { throw RemoteChannelError.staleLink }
                return try await RemoteRowsStore(hub: self).sealAgain(listed: keyListedKids(log: log), retired: retired, deleting: count)
            },
            changed: { NotificationCenter.default.post(name: .accountKeyChanged, object: nil) })
    }

    /// A hint about one of this Mac's tasks: only a reason to read on in what the hosts list.
    @MainActor private func taskHinted(_ hint: RemoteTaskHint) {
        guard hint.host.account_id == e2eDataAccount else { return }
        Task { await readActivity() }
    }

    /// A pushed `task_status` hint (`r9_hint`): opened only when it is this Mac's own task's.
    @MainActor func handleTaskPush(_ userInfo: [AnyHashable: Any]) -> Bool {
        guard let json = userInfo["r9_hint"] as? String, json.utf8.count <= 16_384,
              let parsed = try? signedObjectInfo(json: json), parsed.bodyType == "atem-push-hint",
              let body = try? JSONSerialization.jsonObject(with: Data(parsed.bodyJcs.utf8)) as? [String: Any],
              body["kind"] as? String == "task_status" else { return false }
        guard body["account_id"] as? String == e2eDataAccount, atemCustody.receiveTaskHint(json) else { return true }
        startIdentityRelay()
        return true
    }

    // MARK: - Host locks

    /// The unlocks that wait for the owner; each brings up the Agents window with its sheet.
    @MainActor private lazy var hostUnlockRequests: HostUnlockRequests = {
        let requests = HostUnlockRequests()
        requests.changed = { [weak self] host in self?.hostLockChanged(host) }
        return requests
    }()
    /// The hosts' locks, for their pages in the Agents window.
    @MainActor private(set) lazy var hostLocks = HostLocks(store: HostLockStore(custody: atemCustody, requests: hostUnlockRequests,
        state: { [weak self] host in self?.hostCred(host) },
        session: { [weak self] id, host in self?.hostLockSession(id, host: host) ?? .init(id: id, name: "An agent") },
        connect: { [weak self] host, reason, owner in try await self?.connect(host, reason: reason, owner: owner) },
        releaseOldKey: { [weak self] host, stale in
            try await HostLockStore.releaseOldKey(self?.lockHost(host).name ?? host, stale)
        }))
    var showAgentsWindow: (() -> Void)?

    @MainActor private func r9Connections(to host: String) -> [AstationR9Connection] {
        r9Connections.values.filter { $0.context.device == host && $0.context.account == e2eDataAccount }
    }

    /// The host's own report of its lock, while a channel to it says.
    @MainActor private func hostCred(_ host: String) -> CredState? {
        r9Connections(to: host).compactMap(\.hostCred).max { $0.since < $1.since }
    }

    /// How busy the host of `clientID` is, while a channel to it says.
    @MainActor func hostLoad(clientID: String) -> HostLoad? { r9Connections[clientID]?.hostLoad }

    /// The shell commands of the host of `clientID`, kept until the account is signed out.
    @MainActor func commands(clientID: String) -> AtemSessionCommands {
        if let commands = hostCommands[clientID] { return commands }
        let commands = AtemSessionCommands { [weak self] request, question in
            guard let self, await confirmCommand(commandReason(question, clientID: clientID)) else { throw CancellationError() }
            return try atemE2EIdentity.signCommand(request, keyID: AstationIdentity.shared.id,
                expectedPublicKey: atemE2EIdentity.remotePublicKeys(create: false).signing, confirmed: true)
        }
        hostCommands[clientID] = commands
        return commands
    }
    @MainActor private var hostCommands: [String: AtemSessionCommands] = [:]

    /// An agent's chat, for a `!` command.
    @MainActor func commandChat(_ target: AtemSessionTarget, clientID: String) -> AtemSessionCommands.Chat {
        .init(target: target, client: sessionClient(for: clientID, atemId: target.atem_device_id), sender: chatFiles,
            host: hostName(clientID: clientID, device: target.atem_device_id),
            hasTask: tasks(clientID: clientID).contains { $0.status == .working && $0.sessions.contains(target.session_id) })
    }
    /// Asks for Touch ID, each time anew.
    var confirmCommand: @MainActor (_ reason: String) async -> Bool = { reason in
        await withCheckedContinuation { done in
            DeviceOwnerAuth.authenticate(reason: reason, logged: "run a command") { done.resume(returning: $0) }
        }
    }

    /// After "Astation is trying to". It has only the start of the command: the owner has read the whole one in the sheet.
    @MainActor private func commandReason(_ question: AtemSessionCommands.Question, clientID: String) -> String {
        let host = hostName(clientID: clientID, device: StationHostSessions.host(clientID: clientID))
        guard let run = question.run else { return "let you run commands on \(host)" }
        let session = agentsByClientId[clientID]?.first { $0.id == run.sessionId }?.name
        return "run “\(question.start)” on \(host)" + (session.map { " in \($0)" } ?? "")
    }

    /// The defaults that hosts set for themselves, of the hosts that report to this Mac now.
    @MainActor var hostDefaults: [(host: String, set: AtemClient.HostDefault)] {
        Set(r9Connections.values.map(\.context.device)).flatMap { host in (hostCred(host)?.pageDefaults ?? []).map { (host, $0) } }
    }

    /// What the hosts that report to this Mac now say of the agent tools, by host.
    @MainActor var hostTools: [String: HostTools] {
        let reports = r9Connections.values.filter { $0.context.account == e2eDataAccount }
            .compactMap { connection in connection.hostCred?.tools.map { (connection.context.device, $0) } }
        return Dictionary(reports, uniquingKeysWith: { $0.version > $1.version ? $0 : $1 })
    }

    @MainActor private func hostLockChanged(_ host: String) {
        Task { @MainActor [weak self] in
            await self?.hostLocks.read(host)
            self?.reviewNextUnlock()
        }
    }

    /// Shows the next unlock the owner hasn't been shown, one sheet at a time.
    @MainActor func reviewNextUnlock() {
        guard hostLocks.sheet == nil, !hostLocks.busy,
              let host = hostUnlockRequests.next({ hostLocks.locks[$0]?.request != nil }) else { return }
        hostLocks.sheet = .request(lockHost(host))
        showAgentsWindow?()
    }

    /// A host as its lock's views name it. They don't ask for its messaging key.
    @MainActor func lockHost(_ host: String) -> GroupHost {
        let client = supportedAtemClients.first { $0.atemId == host }
        let name = client?.displayName ?? stationHostName(host)
        return GroupHost(id: host, name: HostDisplayName.read(name) ?? host, label: HostDisplayName.label(name: name, atemID: host),
            pairing: pairedOnLabel(host: host), status: hostStatus(clientID: client?.id ?? StationHostSessions.clientID(host)), hasKey: false)
    }

    /// "Claude Code in Astation", for a session the host is unlocked for.
    @MainActor private func hostLockSession(_ id: String, host: String) -> HostLockSession? {
        let clients = r9Connections(to: host).map(\.context.route.clientId)
        let group = sessionAgents(host)?[id]?.group
        return clients.compactMap { agentsByClientId[$0]?.first { $0.id == id } }.first.map {
            HostLockSession(id: id, name: $0.name == $0.kind ? $0.kind : "\($0.kind) in \($0.name)",
                group: accountGroups.groups.first { $0.id == group }?.name)
        }
    }

    @MainActor private func custodyNoticeName(_ host: String) -> String { host.isEmpty ? "A Host" : custodyHostName(host) }

    @MainActor private func custodyHostName(_ host: String) -> String {
        guard let client = connectedClients.first(where: { $0.atemId == host }) else { return host }
        return DeviceAuthentication.deviceLabel(client.hostname) + " (" + host + ")"
    }

    /// What Revoke Host from Account… can do for `host`, read from this Mac's committed device list.
    @MainActor func hostRevoke(_ host: String) -> HostRevoke {
        guard let coordinator = accountRecovery, coordinator.accountID == e2eDataAccount,
              coordinator.relayURL == stationRelayUrl else { return .refused(HostRevoke.listUnavailable) }
        return .decision(host: host, log: try? coordinator.custodyMembership(), account: coordinator.accountID,
            thisMac: coordinator.managerID)
    }

    /// The connections whose keys a host holds, by reference. nil when they can't be read now.
    @MainActor func connections(heldBy host: String) async -> [String]? {
        guard let places = try? await accountGroups.places(readBy: host),
              let custodian = try? atemCredentials.custodian() else { return nil }
        return try? await RemoteCredentialStore(custodian).connections(in: places)
    }

    /// The account's named values, for what New Agent says of its key. nil when they can't be read now.
    @MainActor func namedCredentials() async -> [RemoteScopedItem]? {
        guard let custodian = try? atemCredentials.custodian() else { return nil }
        return try? await RemoteCredentialStore(custodian).items(.credential, when: { _ in "" })
    }

    /// Deny and Revoke, whose denial already went out, and the Agents window's Revoke Host from Account…:
    /// `remove_host` needs its own owner confirmation. Only once the list no longer holds the host does its
    /// pin go here, long after the answer left.
    @MainActor func removeHostFromAccount(_ host: String, generation: UInt64) {
        let account = e2eDataAccount, origin = stationRelayUrl, epoch = accountGeneration
        let current = { [weak self] in
            self?.e2eDataAccount == account && self?.stationRelayUrl == origin && self?.accountGeneration == epoch
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let coordinator = try self.recoveryCoordinator(account: account), name = self.custodyHostName(host)
                let list = try? coordinator.custodyMembership()
                // The coordinator's pin sweep drops the removed host's pin.
                let removed = try await coordinator.removeHost(host, generation: generation, current: current)
                Log.info(removed ? "[Custody] Removed \(host) from the account"
                    : "[Custody] \(host) was paired again since its removal was asked; it stays")
                guard let list, !(await self.atemCredentials.followed(since: list)), current() else { return }
                AtemVerificationUI.custodyNotice(title: AtemCredentialService.notUpdatedTitle, text: HostRevoke.credentialsNotUpdated(name))
            } catch {
                guard current() else { return }
                Log.warn("[Custody] Removing \(host) didn't finish: \(error.localizedDescription)")
                self.offerHostRemoval(host, generation: generation, reason: Self.hostRemovalReason(error))
            }
        }
    }

    /// The group chosen on the safety-code sheet, saved as any group change once the host is paired. The pairing
    /// stands when that fails, and the owner is told.
    @MainActor private func addPairedHost(_ host: String, to group: GroupInfo, confirmedAt: UInt64) {
        let account = e2eDataAccount, origin = stationRelayUrl, epoch = accountGeneration
        let current = { [weak self] in
            self?.e2eDataAccount == account && self?.stationRelayUrl == origin && self?.accountGeneration == epoch
        }
        let name = lockHost(host).name, reason = "add \(name) to \(group.name)"
        let owner = OwnerConfirmation(at: confirmedAt)
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                // The save's device check needs the new host's answer, which its first welcome carries.
                try await self.stationHostChannels.firstWelcome({ [weak self] in
                    self?.r9Connections(to: host).contains(where: \.isWelcomed) != false
                }, confirm: { await owner.answer(reason: reason) != nil }, current: current)
                guard current() else { return }
                try await self.accountGroups.add(host, to: group.id, reason: reason, owner: owner)
            } catch {
                guard current() else { return }
                Log.warn("[Groups] \(host) was paired and its group wasn't fully saved: \(error.localizedDescription)")
                let notice = GroupPage.notAdded(name, to: group.name, error)
                AtemVerificationUI.custodyNotice(title: notice.title, text: notice.text)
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
            case "Retry": self.removeHostFromAccount(host, generation: generation)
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

    /// A removal a failure left saved, offered again when the custodian starts and from Settings.
    @MainActor func offerPendingHostRemoval() {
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
            allowNewDataKey: { [weak self] in self?.e2eDataAccount == account },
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
        coordinator.onListEntry = { [weak self, weak coordinator] before, after, confirmedAt in
            guard let self, let coordinator, self.accountRecovery === coordinator,
                  self.e2eDataAccount == account, self.stationRelayUrl == targetRelay else { return }
            self.atemCredentials.listEntryApplied(before: before, after: after, confirmedAt: confirmedAt)
        }
        coordinator.signCredentialsAgain = { [weak self] manager, log, owner in
            guard let self else { throw AccountLoginError.changed }
            try await self.atemCredentials.signAgain(before: manager, leaves: log, under: owner)
        }
        coordinator.onMembershipCommit = { [weak self, weak coordinator] head in
            guard let self, let coordinator, self.accountRecovery === coordinator,
                  self.e2eDataAccount == account, self.stationRelayUrl == targetRelay else { return }
            self.stationMembershipCommitted(head)
            self.refreshChannelsAfterMembershipCommit(head)
            self.stationHostChannels.membershipCommitted(head)
            self.updateVerifierPolling()
            // The first refresh after launch commits the list this Mac's state is checked against.
            self.atemKeys.resync()
            self.resendSkippedRelaySessions()
            self.rotateKeyIfDue()
            NotificationCenter.default.post(name: .membershipCommitted, object: coordinator)
            NotificationCenter.default.post(name: .accountKeyChanged, object: nil)
        }
        coordinator.onKeyCommitted = { [weak self, weak coordinator] kid in
            guard let self, let coordinator, self.accountRecovery === coordinator else { return false }
            return self.atemKeys.committed(kid: kid)
        }
        coordinator.custodyHandover = { [weak self] log, quiet in
            guard let self else { throw RemoteChannelError.staleLink }
            return try await self.atemCustody.handover(log: log, quiet: quiet)
        }
        coordinator.credentialKeys = { [weak self, weak coordinator] log in
            guard let self, let coordinator, self.accountRecovery === coordinator, self.e2eDataAccount == account,
                  self.stationRelayUrl == targetRelay else { return nil }
            return await self.atemCredentials.keysToHand(at: log)
        }
        accountRecovery = coordinator
        // Set once this coordinator is in place, since dropping a pin refreshes trust, which reads it.
        Task { @MainActor [weak self, weak coordinator] in
            guard let self, let coordinator, self.accountRecovery === coordinator else { return }
            coordinator.dropHostPin = { [weak self] host, listed in
                guard let self else { throw RemoteChannelError.staleLink }
                let dropped: Bool
                do { dropped = try self.atemE2EIdentity.revokeDevice(account: account, deviceId: host, keeping: listed) } catch {
                    Log.warn("[Custody] This Mac's pin of \(host) no longer matches the device list but isn't dropped yet: \(error.localizedDescription)")
                    throw error
                }
                guard dropped else { return }
                Log.info("[Custody] Dropped this Mac's pin of \(host), which the device list no longer holds as verified")
                self.remoteTrustDidChange()
            }
        }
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
        guard let auth = portalAuth, let configuration = auth.configuration else { throw AccountLoginError.configuration }
        return try PortalIntegrationHTTP(configuration: configuration, portalOrigin: settings.portalURL,
            ownerAccount: owner, accessToken: {
                guard try await auth.current()?.session.subject == owner else { throw AccountLoginError.changed }
                return try await auth.accessToken()
            })
    }

    @MainActor private func refreshChannelsAfterMembershipCommit(_ head: LogHead) {
        for (id, link) in Array(r9Connections) where link.membershipHead != head {
            guard link.context.account == e2eDataAccount,
                  sessionContext(for: id) == link.context else { continue }
            Log.info("[R9] Refreshing native channel to \(link.context.device) for committed membership seq \(head.seq)")
            refreshNativeSessionMembership(link.context)
        }
    }
    private lazy var atemVerification = AtemVerificationController(
        identity: atemE2EIdentity,
        account: { [weak self] in self?.e2eDataAccount ?? "" },
        pairingKeys: { [weak self] account, log in
            try MainActor.assumeIsolated { try self?.atemKeys.pairingKeys(account: account, log: log) }
        },
        isCurrent: { [weak self] route in self?.verificationRoute(clientId: route.clientId, relayConnectionId: self?.identityRelayAuthentication.connectionId(for: route.clientId)) == route },
        send: { [weak self] message, route in
            self?.sendMessage(message, to: route.clientId, expectedRelayConnectionId: route.connectionId)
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
                    // A first pairing sets the account up too.
                    let coordinator = try self.recoveryCoordinator(account: account), owner = OwnerConfirmation()
                    let keys = try await coordinator.pairingKeys(nonce: nonce, under: owner)
                    await self.recordOwnerAfterSetup(coordinator, under: owner)
                    completion(.success(keys))
                } catch { completion(.failure(error)) }
            }
        },
        prepareHost: { [weak self] commit, reveal, keys, completion in
            Task { @MainActor in
                do {
                    guard let self, self.e2eDataAccount == commit.context.accountID else { throw AtemIdentityError.identityChanged }
                    let coordinator = try self.recoveryCoordinator(account: commit.context.accountID)
                    let approval = try await coordinator.prepareHostApproval(commit: commit, reveal: reveal, keys: keys,
                        includeMessagingKey: await coordinator.stationOffersHostMessaging())
                    let groups = ((try? coordinator.custodyMembership().groups()) ?? [])
                        .sorted { ($0.name.lowercased(), $0.id) < ($1.name.lowercased(), $1.id) }
                    var publishing: Task<Void, Never>?
                    completion(.success(AtemPreparedHostMembership(publish: { confirmedAt, current, reply in
                        publishing = Task { @MainActor in
                            do {
                                reply(.success(try await coordinator.commitHost(approval: approval, confirmedAt: confirmedAt,
                                    current: current)))
                            }
                            catch { reply(.failure(error)) }
                        }
                    }, cancel: {
                        publishing?.cancel()
                        Task { @MainActor in coordinator.cancelUnsignedHost(request: approval.review.addHost) }
                    }, groups: groups)))
                } catch { completion(.failure(error)) }
            }
        },
        verified: { [weak self] account, genesis, host, certificate, confirmedAt in
            MainActor.assumeIsolated {
                self?.atemCredentials.hostVerified(account: account, genesis: genesis, host: host, certificate: certificate,
                    confirmedAt: confirmedAt)
                self?.atemCustody.paired(host: host, account: account, genesis: genesis)
            }
        },
        addToGroup: { [weak self] route, group, confirmedAt in
            MainActor.assumeIsolated { self?.addPairedHost(route.deviceId, to: group, confirmedAt: confirmedAt) }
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
        repos: { [weak self] group, hash, log in
            guard let self else { throw AtemCredentialServiceError.unavailable("Astation is closing.") }
            return try await self.accountGroups.document(hash, of: group, in: log).keys.sorted()
        }, nameOf: { [weak self] in RepoLabels.shared.byKey[$0] ?? self?.name(of: $0) ?? $0 })
    /// The account's groups. The credentials read the groups' repos through it, so each document is opened once.
    @MainActor private(set) lazy var accountGroups = AccountGroups(hub: self)
    @MainActor private(set) lazy var atemCustody = AtemCustodyController(environment: custodyEnvironment())
    @MainActor private(set) lazy var atemKeys = AtemKeyController(environment: keyEnvironment())

    /// Station relay URL. Priority: test override > ASTATION_RELAY_URL env var > UserDefaults > default.
    var stationRelayUrl: String {
        StationRelayURL.normalizedBase(_testRelayUrlOverride ?? SettingsWindowController.currentAstationRelayUrl)
    }

    var terminalMessageHandler: ((RemoteTerminalMessage, RemoteTerminalConnection) -> Void)?
    var sessionMessageHandler: ((AtemSessionMessage, RemoteTerminalConnection) -> Void)?
    var sessionStateDidChange: ((String) -> Void)?
    var approvalSessionDidChange: ((String, AtemSessionClient, String) -> Void)?
    /// Approval requests from the hosts' agents: the Agents window and Approval Notifications both read it.
    let approvalInbox = ApprovalInbox()
    private var approvalPushRegistration: ApprovalPushRegistration?
    private var approvalPushUnregistration: ApprovalPushPlatform?
    var terminalConnectionsDidChange: (() -> Void)?
    private var nativeSessionClients: [String: AtemSessionClient] = [:]
    /// The chat messages on their way to the hosts.
    let chatFiles = ChatFileSender()
    /// The owner's messages and links of the chats, saved on this Mac.
    let earlierMessages: EarlierMessages
    /// The chat that is open in front of the owner.
    var chatInFront: (() -> AtemSessionTarget?)?
    @MainActor private var r9Connections: [String: AstationR9Connection] = [:]
    @MainActor private var r9Signer: AstationChannelSigner?
    private let injectedStationHostChannels: StationHostChannels?
    private let injectedStationConnector: StationHostChannels.Connector?
    @MainActor private var stationConnector: StationHostChannels.Connector {
        injectedStationConnector ?? { [weak self] genesis, current in
            guard let self else { throw AccountLoginError.changed }
            return try await self.stationChannelSockets(genesis: genesis, current: current)
        }
    }
    @MainActor private lazy var stationSessions = StationHostSessions(connector: stationConnector,
        receive: { [weak self] host, link, bytes in
            guard let connection = self?.r9Connections[StationHostSessions.clientID(host)],
                  connection.generation == link else { return }
            connection.receive(bytes)
        }, closed: { [weak self] host, link, reason in self?.stationLinkClosed(host: host, link: link, reason: reason) })
    /// Hosts on the committed signed device list, which the Agents window offers through Station.
    @Published private(set) var listedHostIDs: [String] = []
    /// How each listed host proves that it's the same computer, from the entry it was paired with.
    @Published private(set) var hostProofs: [String: String] = [:]
    /// The Astation that signed each listed host's newest add_host.
    @Published private(set) var hostPairingSigners: [String: String] = [:]
    @Published private(set) var stationSessionHosts: Set<String> = []
    /// Why a Station session could not start, by host, until the owner retries.
    @Published private(set) var stationHostNotices: [String: String] = [:]
    /// Whether Station's presence answer reaches each listed host; a host is missing until Station answers.
    @Published private(set) var stationHostPresence: [String: Bool] = [:]
    @MainActor private var listedGenesis: String?
    private struct PresenceScope: Equatable { let owner: String, origin: String, genesis: String }
    @MainActor private var stationPresence: (scope: PresenceScope, presence: RemoteHostPresence)?
    /// What shows the hosts now: the Agents window.
    @MainActor private var hostListShown = false
    private let injectedPresenceRead: (@MainActor (_ genesis: String) async throws -> Set<String>)?
    private lazy var hostNames = HostNameCache(defaults: accountDefaults)
    @MainActor private lazy var stationHostChannels: StationHostChannels = injectedStationHostChannels ?? StationHostChannels(
        connector: stationConnector, signer: { [weak self] in
            guard let self else { throw AccountLoginError.changed }
            return try self.channelSigner()
        }, identity: {
            ClientIdentity(kind: .native, deviceId: AstationIdentity.shared.id, keyId: AstationIdentity.shared.id, grantJson: nil)
        })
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

    init(
        skipProjectLoad: Bool = false,
        deviceSessionStore: SessionStore = SessionStore(),
        relayIdentityKeyManager: RelayIdentityKeyManager = RelayIdentityKeyManager(),
        relayIdentityRepairDefaults: UserDefaults = .standard,
        atemE2EIdentity: AtemE2EIdentity? = nil,
        sessionJournal: AtemSessionJournal = .persistent(),
        earlierMessages: EarlierMessages = EarlierMessages(),
        makeIdentityRelayTask: @escaping (URL) -> IdentityRelaySocket = { URLSession.shared.webSocketTask(with: $0) },
        makePairingRelayTask: @escaping (URL) -> IdentityRelaySocket = { URLSession.shared.webSocketTask(with: $0) },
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
        loadStationRouteAnchor: (@MainActor (String) throws -> RemoteStationRoute.Anchor?)? = nil,
        stationHostChannels: StationHostChannels? = nil,
        stationConnector: StationHostChannels.Connector? = nil,
        stationPresenceRead: (@MainActor (_ genesis: String) async throws -> Set<String>)? = nil
    ) {
        self.earlierMessages = earlierMessages
        chatFiles.onChange = { [weak chatFiles] in
            let waiting = (chatFiles?.messages ?? []).filter { ![.sent, .queued].contains($0.state) && !$0.text.isEmpty }
            earlierMessages.keep(underway: Dictionary(grouping: waiting) { .init($0.target) }
                .mapValues { $0.map { ChatCommand.typed($0.text) }.joined(separator: "\n") })
        }
        chatFiles.fetcher.pictured = ChatPictures.forget
        injectedPresenceRead = stationPresenceRead
        self.prepareR9Channel = prepareR9Channel
        injectedStationHostChannels = stationHostChannels
        injectedStationConnector = stationConnector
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
        self.makeIdentityRelayTask = makeIdentityRelayTask
        self.makePairingRelayTask = makePairingRelayTask
        self.workspaceNotifications = workspaceNotifications
        self.screenNotifications = screenNotifications
        self.readRelaySessionGenesis = readRelaySessionGenesis
        self.relayIdentityKeyManager = relayIdentityKeyManager
        self.relayIdentityRepairDefaults = relayIdentityRepairDefaults
        self.atemE2EIdentity = atemE2EIdentity ?? AtemE2EIdentity(storage: AtemIdentityKeychainStorage(astationId: AstationIdentity.shared.id),
            screenLocked: { ManagerRequestWatcher.sessionPauses.contains(.locked) })
        self.sessionJournal = sessionJournal
        Log.info("Initializing Astation Hub Manager")
        chatFiles.askAgain = { [weak self] message, client in
            MainActor.assumeIsolated {
                guard let self else { return }
                let id = client?.context?.route.clientId ?? StationHostSessions.clientID(message.target.atem_device_id)
                self.commands(clientID: id).askInChat(message.text, in: self.commandChat(message.target, clientID: id), again: message.id)
            }
        }
        deviceSessionStore.onSessionGranted = { [weak self] sessionId in
            self?.sendRelayBind(sessionId: sessionId)
        }
        deviceSessionStore.onSessionsRemoved = { [weak self] sessionIds in
            self?.sendRelayUnbind(sessionIds: sessionIds)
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
        NotificationCenter.default.addObserver(self, selector: #selector(accountSignInRefused(_:)),
                                               name: .accountSignInRefused, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(stationServerChanged),
            name: .serverInfoChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(appDidBecomeActive),
            name: NSApplication.didBecomeActiveNotification, object: nil)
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
            relayIdentityStatusMessage = "Device key recovery is paused. Complete the relay reset in Settings > Devices and Security > This Mac, then reconnect."
        }
    }

    @objc private func handleCredentialsChanged() {
        reloadSession()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        workspaceNotifications.removeObserver(self)
        screenNotifications.removeObserver(self)
        sessionTimer?.invalidate()
        sessionExpiryTimer?.invalidate()
        controlReviewTimer?.invalidate()
        verifierReportTimer?.invalidate()
        verifierReportTask?.cancel()
        deviceRound?.cancel()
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
        }

        rtcManager.onJoinSuccess = { channel, uid in
            Log.info("RTC joined channel=\(channel) uid=\(uid)")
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
            closeStationChannels()
        }
        let reconnect = identityRelayActive
        pauseIdentityRelay()
        if reconnect { startIdentityRelay() }
        refreshProjects()
        registerRelayAccountIfPossible()
        NotificationCenter.default.post(name: .accountLoginChanged, object: nil)
    }

    /// After every definite answer about the sign-in. Signed out, this Mac closes its connections to all hosts.
    @MainActor private func followSignIn() {
        let out = signedInAccount == nil || accountSignInRequired
        if !out { accountDefaults.set(true, forKey: signedInKey) }
        guard out != isSignedOut else { return }
        isSignedOut = out
        signInEnded = out && accountDefaults.bool(forKey: signedInKey)
        if out {
            Log.info("[Account] Signed out" + (signInEnded ? ": the sign-in ended by itself" : ""))
            accountDefaults.removeObject(forKey: signedInKey)
            closeStationChannels()
            pauseIdentityRelay()
            relayAccountDevices = []; relayAccountStatusMessage = nil
            NotificationCenter.default.post(name: .relayAccountChanged, object: nil)
        } else if identityRelayWanted { startIdentityRelay() }
    }

    /// Agora.Build refused the saved sign-in, whatever asked for it. Reading it again says whether it's gone.
    @objc private func accountSignInRefused(_ notification: Notification) {
        let refused = notification.object as? AstationAccountAuth
        DispatchQueue.main.async { [weak self] in
            // The Station's own refusal is known once it was read, and comes again with every request.
            guard let self, !self.accountSignInRequired, !self.stationAccountSignInRequired || refused === self.portalAuth else { return }
            self.loadProjects()
        }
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
        followSignIn()
    }

    @MainActor func signOutAccount() async throws {
        // Last, so no open chat saves anything after it. Signing in again after an expired sign-in doesn't come here.
        defer {
            chatFiles.clear()
            ChatPictures.removeOriginals()
            earlierMessages.deleteAll()
        }
        _ = try await clearAccountSessions()
    }

    @MainActor private func clearAccountSessions() async throws -> UUID {
        await discussion?.finish(within: .seconds(3))
        // A guest needs no account.
        if session?.isGuest != true { await session?.finish(within: .seconds(3)) }
        await accountWillClear?()
        accountGeneration = UUID()
        stationRouteAccountDuringTransition = nil
        stationRoutes?.invalidate(); closeRetainedRouteRelays()
        closeStationChannels()
        pairingSession?.contextChanged()
        let epoch = accountGeneration
        let oldPortal = portalAuth, oldRelay = accountAuth
        var retainedAuthorizations = Array(stationAuthorizations.values)
        if !retainedAuthorizations.contains(where: { $0 === oldRelay }) { retainedAuthorizations.append(oldRelay) }
        projectLoadTask?.cancel()
        signedInAccount = nil; signedInName = nil; agoraConnection = nil
        accountSignInRequired = true
        stationAccountSignInRequired = true
        accountDefaults.removeObject(forKey: signedInKey)
        followSignIn()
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
        closeStationChannels()
        pauseIdentityRelay(retainForRouting: true)
        configuredStationOrigin = stationRelayUrl
        if let auth = try? stationAuthorization(origin: stationRelayUrl) { accountAuth = auth }
        relayAccountDevices = []; relayAccountStatusMessage = nil
        relayEncryptionState = nil; relayEncryptionStatusMessage = nil
        relayIdentityKeyRepairRecord = RelayIdentityKeyRepairRecord.load(
            astationId: AstationIdentity.shared.id, relayURL: stationRelayUrl, defaults: relayIdentityRepairDefaults)
        relayIdentityKeyRepairPending = relayIdentityKeyRepairRecord != nil
        relayIdentityRepairReconnectRequested = false
        startIdentityRelay()
        for bridge in retainedRouteRelays.values { bridge.wakeHosts() }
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
                followSignIn()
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
                projectsDidLoad?()
            } catch {
                guard epoch == accountGeneration, !Task.isCancelled else { return }
                if error as? AccountLoginError == .signInRequired || error as? PortalAPIError == .signInRequired {
                    accountSignInRequired = true
                    followSignIn()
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

    /// Cached credentials sign tokens locally, including offline. Project refresh fetches again, and with
    /// `orSaved` false a fetch that fails throws, so what it answers is Agora's now.
    @MainActor func projectWithCertificate(id: String, refresh: Bool = false, orSaved: Bool = true) async throws -> AgoraProject {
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
                followSignIn()
                NotificationCenter.default.post(name: .accountLoginChanged, object: nil)
            }
            if orSaved, epoch == accountGeneration, !Task.isCancelled, !project.signKey.isEmpty, Self.isProjectNetworkFailure(error) {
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

    /// The project to use for RTC and token generation.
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
    
    // MARK: - Client Management

    func addClient(_ client: ConnectedClient, relayConnectionId: String) {
        DispatchQueue.main.async {
            guard self.identityRelayAuthentication.isAuthenticated(
                clientId: client.id,
                connectionId: relayConnectionId
            ) else {
                Log.warn("[AstationHub] Ignored stale relay client registration")
                return
            }
            self.connectedClients.append(client)
            Log.info(" Client connected: \(client.id) (\(client.clientType))")

            MainActor.assumeIsolated {
                if let route = self.stationRouteContext(clientID: client.id, connectionID: relayConnectionId) {
                    self.stationRoutes?.selectionChanged(route)
                    for bridge in self.retainedRouteRelays.values { bridge.remove(host: route.atem) }
                }
            }

            self.requestAgentList(from: client.id)
        }
    }

    func removeClient(withId clientId: String) {
        DispatchQueue.main.async {
            self.atemVerification.disconnect(clientId: clientId)
            MainActor.assumeIsolated { self.atemCustody.linkLost(clientId: clientId) }
            MainActor.assumeIsolated { self.stationRoutes?.disconnected(client: clientId) }
            self.connectedClients.removeAll { $0.id == clientId }
            self.agentsByClientId.removeValue(forKey: clientId)
            self.sessionStatusByClientId.removeValue(forKey: clientId)
            // If the pinned client disconnected, clear the pin
            if self.pinnedClientId == clientId {
                self.pinnedClientId = nil
            }
            Log.info("🔌 Client disconnected and removed: \(clientId.prefix(8))")
        }
    }
    
    // MARK: - System Status
    
    func getSystemStatus() -> SystemStatus {
        let uptime = Date().timeIntervalSince(hubStartTime)
        
        return SystemStatus(
            uptimeSeconds: UInt64(uptime),
            projects: projects.count
        )
    }
    
    // MARK: - Message Handling
    
    func handleMessage(
        _ message: AstationMessage,
        from clientId: String,
        relayConnectionId: String
    ) -> AstationMessage? {
        switch message {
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

        case .session, .terminal, .agentChat:
            // Agent traffic is accepted exclusively through the authenticated r9 channel.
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

        case .custodyUnlockRequest(let request):
            DispatchQueue.main.async { [weak self] in
                guard let self, let route = self.verificationRoute(clientId: clientId, relayConnectionId: relayConnectionId) else { return }
                MainActor.assumeIsolated { self.atemCustody.linkRequest(request, route: route) }
            }
            return nil

        default:
            Log.debug(" Unhandled message type from client: \(clientId)")
            return nil
        }
    }
    
    // MARK: - Video Toggle (driven by global hotkeys)

    /// Starts or stops sharing the screen.
    func toggleVideo() {
        Task { @MainActor in
            if rtcManager.isScreenSharing || rtcManager.isScreenShareStarting {
                rtcManager.stopScreenShare()
            } else if rtcManager.isInChannel {
                await rtcManager.startScreenShare(displayId: 0)
            }
            Log.info("[AstationHub] Video toggled: \(rtcManager.isScreenSharing ? "sharing" : "off")")
        }
    }

    // MARK: - Atem Instance Management

    /// Update a connected client's metadata from a status update.
    /// Keeps the name a host's welcome gave, for its list row now and for the row once it is offline.
    func learnHostName(_ name: String?, clientId: String) {
        let name = HostDisplayName.read(name)
        if let host = StationHostSessions.host(clientID: clientId) {
            hostNames.remember(name, for: host)
            deviceSessionStore.setDisplayName(name, atemId: host)
            objectWillChange.send()
            return
        }
        guard let index = connectedClients.firstIndex(where: { $0.id == clientId }),
              let atemId = connectedClients[index].atemId else { return }
        connectedClients[index].displayName = name
        hostNames.remember(name, for: atemId)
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
              verificationRoute(clientId: clientID, relayConnectionId: connectionID) != nil else { return nil }
        do {
            return RemoteStationRoute.Context(client: clientID, connection: connectionID,
                transport: identityRelaySocketGeneration,
                accountGeneration: accountGeneration, account: stationRouteDataAccount, astation: AstationIdentity.shared.id,
                atem: host, session: sessionID, station: stationRelayUrl,
                anchor: try stationRouteAnchor(host: host))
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
                anchor: try stationRouteAnchor(host: host))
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
        } else {
            guard let socket = identityRelayTask,
                  let envelope = try? RemoteRelayEnvelope.wrap(bytes, host: context.atem, connection: context.connection),
                  let text = String(data: envelope, encoding: .utf8) else { return }
            socket.send(.string(text)) { _ in }
        }
    }

    @MainActor private func stationRouteAccepted(_ context: RemoteStationRoute.Context,
                                                result: RemoteStationRoute.Acceptance) {
        guard stationRouteIsCurrent(context) else { return }
        Log.info("[StationRoute] Atem saved selected relay at routing revision \(result.revision)")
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
            clients: connectedClients, store: deviceSessionStore,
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
        connectedClients.filter { $0.clientType == "Atem" && sessionStatusByClientId[$0.id]?.unsupportedVersion != true }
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
        }, save: { [hostWorkJournal] in try hostWorkJournal.save($0) }, send: { [weak self] json in
            guard let self, let current = self.sessionContext(for: clientID),
                  current.account == context.account, current.device == context.device else { return false }
            return self.r9Connections[clientID]?.sendHostWork(json) ?? false
        })
        work.onChange = { [weak self] in
            self?.hostWorkRevision &+= 1
            self?.readRepos(clientID: clientID)
        }
        work.onStarted = { [weak self] _ in self?.requestAgentList(from: clientID) }
        hostWorkClients[clientID] = work
        hostWorkAccounts[clientID] = owner
        updateHostWork(clientID: clientID)
        return work
    }

    /// The repos seen on the hosts: a group's page suggests them, and they name the memory and vaults of their repos.
    @Published private(set) var seenRepos = RemoteSeenRepos()
    /// The attachment each host was last asked on.
    @MainActor private var reposAsked: [String: String] = [:]

    /// A page that suggests repos opened: every connected host says again which it has.
    @MainActor func readRepos() {
        reposAsked = [:]
        for clientID in r9Connections.keys where hostWorkClient(for: clientID) != nil { readRepos(clientID: clientID) }
    }

    /// Once a connection, as soon as a host's launch profiles are read: it lists its workspaces after them.
    @MainActor private func readRepos(clientID: String) {
        guard let work = hostWorkClients[clientID], let host = sessionContext(for: clientID)?.device,
              let attachment = work.workspaceAttachment, reposAsked[clientID] != attachment, !work.loadingProfiles, !work.profiles.isEmpty
        else { return }
        reposAsked[clientID] = attachment
        let epoch = accountGeneration
        Task { @MainActor [weak self] in
            guard let listing = await work.listWorkspaces(), let self, epoch == self.accountGeneration else { return }
            self.seenRepos.read(listing, from: host)
            RepoLabels.shared.add(self.seenRepos.names)
        }
    }

    /// How a group's Activity list reads and decides: over each host's ready r9 channel on this account.
    @MainActor var activityReading: ActivityReading {
        .hosts { [weak self] host in
            guard let self else { return nil }
            return self.r9Connections.values.first {
                $0.isCurrent && $0.context.device == host && $0.context.account == self.e2eDataAccount && $0.items != nil
            }?.items
        }
    }
    /// The hosts it reaches now.
    @MainActor var activityHosts: Set<String> {
        Set(r9Connections.values.filter { $0.isCurrent && $0.context.account == e2eDataAccount && $0.items != nil }
            .map(\.context.device))
    }
    /// Connects to one of a group's hosts, for its Activity tab.
    @MainActor func connectForActivity(_ host: String, owner: OwnerConfirmation) async throws {
        guard !activityHosts.contains(host) else { return }
        try await connect(host, reason: "read this group’s activity", owner: owner)
    }
    /// Each `activity_changed`, with the host it came from.
    let activityChanges = PassthroughSubject<(entry: ActivityEntry, host: String), Never>()

    /// The messages and tasks of every host this Mac has a channel to: its agents' tasks, and those that wait for the
    /// owner's decision.
    @MainActor private(set) lazy var activity = ActivityModel(group: nil, hosts: [], reading: activityReading)

    /// The schedules of every host this Mac has a channel to, and as they were while a host is away.
    @MainActor private(set) lazy var schedules = HostSchedules(defaults: accountDefaults, account: { [weak self] in self?.signedInAccount },
        items: { [weak self] host in
            guard let self else { return nil }
            return r9Connections.values.first { $0.context.device == host && $0.context.account == self.e2eDataAccount && $0.scheduleItems != nil }?
                .scheduleItems
        })

    /// Reads on in what the reached hosts list.
    @MainActor func readActivity() async {
        activity.hosts = activityHosts.sorted()
        await activity.load()
    }

    /// This Mac may give this running agent a task.
    func canSendTask(clientID: String, to target: AtemSessionTarget) -> Bool {
        sessionClient(for: clientID, at: target)?.canSendTask(target) == true
    }

    /// Whether the Station's AI checks a task before it is sent from the Tasks tab.
    var checksTasks: Bool {
        get { accountDefaults.object(forKey: Self.checksTasksKey) as? Bool ?? true }
        set { accountDefaults.set(newValue, forKey: Self.checksTasksKey) }
    }
    private static let checksTasksKey = "astationChecksTasks"

    /// Gives an agent a task. Returns once its host has it.
    @MainActor func sendTask(_ text: String, hours: Int, clientID: String, to target: AtemSessionTarget) async throws {
        guard canSendTask(clientID: clientID, to: target), let items = r9Connections[clientID]?.items else {
            throw ActivityFailure.notSent
        }
        let entry: AtemClient.ActivityEntry = try await withCheckedThrowingContinuation { reply in
            items.enqueue(session: target.session_id, process: target.process_gen, prompt: text, deadline: UInt64(hours) * 3_600_000,
                device: AstationIdentity.shared.id) { reply.resume(with: $0.mapError(ActivityFailure.init)) }
        }
        activity.sent(ActivityEntry(entry), words: text, to: target.atem_device_id)
    }

    /// The tasks a host's agents have or had, newest first.
    @MainActor func tasks(clientID: String) -> [ActivityEntry] {
        guard let host = hostID(clientID: clientID) else { return [] }
        return activity.list.entries.filter { $0.kind == .task && $0.host == host }
    }

    /// Those that wait for the owner's decision.
    @MainActor func pausedTasks(clientID: String) -> [ActivityEntry] { tasks(clientID: clientID).filter(\.needsDecision) }

    /// The listed agent a task reached.
    func agent(of task: ActivityEntry, clientID: String) -> AtemAgentInfo? {
        agentsByClientId[clientID]?.first { task.sessions.contains($0.id) }
    }

    /// A message's or task's sender or target by name, as the group pages name it.
    @MainActor func activityName(_ principal: String) -> String {
        guard principal.hasPrefix("host:") else { return GroupActivityView.name(principal, names: [:]) }
        return lockHost(String(principal.dropFirst("host:".count))).name
    }

    /// The host behind a row, also while it is away.
    @MainActor func hostID(clientID: String) -> String? { client(withId: clientID)?.atemId ?? AtemClientListModel.host(clientID: clientID) }

    /// The client ID of a host's row: its own link's, else its Station session's.
    func clientID(host: String) -> String {
        supportedAtemClients.first { $0.atemId == host }?.id ?? StationHostSessions.clientID(host)
    }

    @MainActor private func updateHostWork(clientID: String) {
        guard let work = hostWorkClients[clientID] else { return }
        let session = nativeSessionClients[clientID]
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
            journal: sessionJournal, files: chatFiles,
            reconnect: { [weak self] context in self?.reconnectSessionTransport(context) ?? false },
            sendChat: { [weak self] message, route in self?.sendSessionChatMessage(message, to: route) ?? false },
            openChannel: { [weak self] context in
                Task { @MainActor in self?.openR9Channel(context) }
            }, closeChannel: { [weak self] context in
                MainActor.assumeIsolated { self?.closeR9Channel(context) }
            })
        client.onDiagnostic = { Log.warn($0) }
        client.keepsControl = { [weak self] in self?.chatInFront?() == $0 }
        nativeSessionClients[id] = client
        client.onChange = { [weak self, weak client] in
            guard let self, let client else { return }
            self.sessionStatusByClientId[id] = client.connectionStatus
            self.agentsByClientId[id] = client.hasRegistrySnapshot
                ? client.registry.values.sorted { $0.session_id < $1.session_id }.map(AtemAgentInfo.init(session:)) : []
            MainActor.assumeIsolated {
                // Every connected host says which repos it has.
                if client.hasRegistrySnapshot { _ = self.hostWorkClient(for: id) }
                self.updateHostWork(clientID: id)
                if let context = client.context, context.account == self.e2eDataAccount {
                    self.atemCustody.requests()?.agentsChanged(context.device)
                }
            }
            self.sessionStateDidChange?(id)
            let host = self.client(withId: id)?.label ?? "Atem"
            self.approvalSessionDidChange?(id, client, host)
        }
        client.start()
        if sessionTimer == nil {
            sessionTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                guard let self else { return }
                for client in Array(self.nativeSessionClients.values) { client.tick() }
                MainActor.assumeIsolated {
                    for client in Array(self.hostWorkClients.values) { client.tick() }
                    for link in Array(self.r9Connections.values) { link.tick() }
                }
            }
        }
        return client
    }

    private func refreshSessionConnections() {
        for (id, client) in Array(nativeSessionClients) {
            client.connectionChanged()
            if !connectedClients.contains(where: { $0.id == id }), stationSessionContext(id) == nil {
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

    // MARK: - Remote Agent Control

    func terminalConnection(for clientId: String, atemId: String? = nil) -> RemoteTerminalConnection? {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !systemIsSleeping else { return nil }
        if StationHostSessions.host(clientID: clientId) != nil { return stationSessionContext(clientId, atemId: atemId)?.route }
        guard let client = connectedClients.first(where: { $0.id == clientId }),
              client.clientType == "Atem", atemId == nil || client.atemId == atemId,
              let sessionId = client.authenticationSessionId,
              let authenticatedSession = deviceSessionStore.get(sessionId: sessionId),
              authenticatedSession.isValid, authenticatedSession.atemId == client.atemId,
              let deviceId = client.atemId,
              (try? atemE2EIdentity.isVerified(account: e2eDataAccount, deviceId: deviceId)) == true else { return nil }
        guard identityRelayVerified,
              let generation = identityRelayAuthentication.connectionId(for: client.id),
              identityRelayAuthentication.isAuthenticated(clientId: client.id, connectionId: generation) else { return nil }
        return RemoteTerminalConnection(clientId: client.id, connectionId: generation)
    }

    func remoteAccessBlockReason(for clientId: String) -> RemoteAccessBlockReason? {
        dispatchPrecondition(condition: .onQueue(.main))
        // The signed device list, not this Mac's pairing, admits a host reached through Station.
        if StationHostSessions.host(clientID: clientId) != nil { return stationSessionContext(clientId) == nil ? .offline : nil }
        guard let client = connectedClients.first(where: { $0.id == clientId }), client.clientType == "Atem" else { return .offline }
        guard let sessionId = client.authenticationSessionId,
              let session = deviceSessionStore.get(sessionId: sessionId), session.isValid,
              let deviceId = client.atemId, session.atemId == deviceId else { return .authenticationRequired }
        do {
            guard try atemE2EIdentity.isVerified(account: e2eDataAccount, deviceId: deviceId) else { return .verificationRequired }
        } catch { return .identityUnavailable }
        return terminalConnection(for: clientId) == nil ? .authenticationRequired : nil
    }

    private func remoteTrustDidChange() {
        refreshSessionConnections()
        for client in connectedClients where client.clientType == "Atem" {
            _ = sessionClient(for: client.id)
        }
        agentsByClientId = agentsByClientId.filter { terminalConnection(for: $0.key) != nil }
        objectWillChange.send()
        terminalConnectionsDidChange?()
    }

    func remoteVerificationDidComplete(on route: AtemVerificationRoute) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard verificationRoute(clientId: route.clientId, relayConnectionId: route.connectionId) == route,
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
        MainActor.assumeIsolated {
            pairingSession?.identityConnectionClosed(device: String(clientId.dropFirst("relay-".count)), connection: connectionId)
        }
    }

    @discardableResult
    func sendTerminalMessage(_ message: RemoteTerminalMessage, to route: RemoteTerminalConnection) -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        guard terminalConnection(for: route.clientId) == route else { return false }
        guard case .bound(_, let binding) = message,
              let client = nativeSessionClients[route.clientId], client.phase == .ready,
              binding.attachment_gen == client.welcome?.attachment_gen,
              binding == client.binding(for: binding.target, mutation: binding.lease_epoch != nil) else { return false }
        return MainActor.assumeIsolated { r9Connections[route.clientId]?.send(.terminal(message)) ?? false }
    }

    func sessionContext(for clientId: String, atemId: String? = nil) -> AtemSessionContext? {
        if StationHostSessions.host(clientID: clientId) != nil { return stationSessionContext(clientId, atemId: atemId) }
        guard let route = terminalConnection(for: clientId, atemId: atemId),
              let client = connectedClients.first(where: { $0.id == route.clientId }),
              let device = client.atemId, let session = client.authenticationSessionId else { return nil }
        return AtemSessionContext(route: route, account: e2eDataAccount, device: device, pairingSession: session,
            transportGeneration: identityRelaySocketGeneration)
    }

    @discardableResult
    func sendSessionMessage(_ message: AtemSessionMessage, to route: RemoteTerminalConnection) -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        guard sessionContext(for: route.clientId)?.route == route,
              (try? message.validate()) != nil else { return false }
        return MainActor.assumeIsolated { r9Connections[route.clientId]?.send(.session(message)) ?? false }
    }

    private func sendSessionChatMessage(_ message: AgentChatWire, to route: RemoteTerminalConnection) -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        guard sessionContext(for: route.clientId)?.route == route else { return false }
        return MainActor.assumeIsolated { r9Connections[route.clientId]?.send(.agentChat(message)) ?? false }
    }

    @MainActor private func openR9Channel(_ context: AtemSessionContext) {
        guard sessionContext(for: context.route.clientId) == context else { return }
        closeR9Channel(context)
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
                    self.writeR9Envelope(bytes, context: context, link: generation, completion: completion)
                }, welcomed: { [weak self] welcome in
                    self?.nativeSessionClients[context.route.clientId]?.channelWelcomed(welcome, from: context.route)
                    self?.learnHostName(welcome.display_name, clientId: context.route.clientId)
                    self?.stationHostChannels.linkWelcomed()
                    if let self, context.account == self.e2eDataAccount {
                        self.atemCustody.requests()?.channelReady(context.device)
                        let items = self.r9Connections[context.route.clientId]?.scheduleItems
                        Task { await self.schedules.welcomed(context.device, items) }
                    }
                    Task { await self?.readActivity() }
                }, receive: { [weak self] message in
                    self?.receiveR9Application(message, context: context)
                }, failed: { [weak self] message, kind in
                    guard let self, self.r9Connections[context.route.clientId]?.generation == generation else { return }
                    self.stationSessions.closeLink(generation)
                    self.nativeSessionClients[context.route.clientId]?.channelFailed(message, kind: kind)
                }, refreshMembership: { [weak self] head in
                    self?.refreshR9Membership(context, requiredHead: head)
                }, authorizationChanged: { [weak self] stage in
                    self?.nativeSessionClients[context.route.clientId]?.channelAuthorizationStarted(
                        context: context, waitingForForeground: stage == .waitingForForeground)
                }, handshakeStarted: { [weak self] in
                    self?.nativeSessionClients[context.route.clientId]?.channelHandshakeStarted(context: context)
                }, hostWorkEvent: { [weak self] json in
                    self?.hostWorkClients[context.route.clientId]?.receive(json) ?? false
                }, unlockEvent: { [weak self] event in
                    guard let self, context.account == self.e2eDataAccount else { return false }
                    switch event {
                    case .ready: self.atemCustody.channelReady(host: context.device); return true
                    case .message(let op, let json): return self.atemCustody.channelEvent(host: context.device, op: op, json: json)
                    case .refused(let re, let code): return self.atemCustody.channelRefused(re: re, code: code)
                    }
                }, keyEvent: { [weak self] event in
                    guard let self, context.account == self.e2eDataAccount else { return }
                    switch event {
                    case .ready: self.atemKeys.channelReady(host: context.device)
                    case .reply(let reply): self.atemKeys.channelReply(host: context.device, reply)
                    case let .refused(re, code): self.atemKeys.channelRefused(host: context.device, re: re, code: code)
                    }
                }, credChanged: { [weak self] in
                    guard let self, context.account == self.e2eDataAccount else { return }
                    if let cred = self.r9Connections[context.route.clientId]?.hostCred {
                        self.atemCustody.credChanged(host: context.device, cred)
                    }
                    // Connections shows the defaults it reports.
                    self.objectWillChange.send()
                    self.hostLockChanged(context.device)
                }, loadChanged: { [weak self] in self?.objectWillChange.send() }, activityChanged: { [weak self] entry in
                    guard let self, context.account == self.e2eDataAccount else { return }
                    self.atemCustody.requests()?.take(entry, host: context.device)
                    let entry = ActivityEntry(entry)
                    self.activity.take(entry, from: context.device)
                    self.activityChanges.send((entry, context.device))
                }, scheduleChanged: { [weak self] schedule in
                    guard let self, context.account == self.e2eDataAccount else { return }
                    self.schedules.take(schedule, from: context.device)
                }, commands: { [weak self] in self?.commands(clientID: context.route.clientId) },
                generation: generation)
            r9Connections[context.route.clientId] = link
            let retriesBusyHost = nativeSessionClients[context.route.clientId]?.retriesBusyHost == true
            if !retriesBusyHost { nativeSessionClients[context.route.clientId]?.channelAuthorizationStarted(context: context) }
            try link.start(identity: ClientIdentity(kind: .native, deviceId: AstationIdentity.shared.id,
                keyId: AstationIdentity.shared.id, grantJson: nil), log: log, signer: signer,
                deviceCheck: accountRecovery.flatMap { $0.accountID == context.account ? $0.deviceCheck(for: log) : nil },
                quietly: retriesBusyHost)
        } catch {
            nativeSessionClients[context.route.clientId]?.channelFailed(
                "r9 account membership is unavailable. Complete recovery setup and verify this Atem with an r9 build.")
        }
    }

    @MainActor private func writeR9Envelope(_ bytes: Data, context: AtemSessionContext, link: UUID,
                                            completion: @escaping (Error?) -> Void) {
        if let host = StationHostSessions.host(clientID: context.route.clientId) {
            stationSessions.write(bytes, host: host, generation: context.route.connectionId, link: link, completion: completion)
        } else {
            guard let socket = identityRelayTask, identityRelayVerified,
                  identityRelayAuthentication.isAuthenticated(clientId: context.route.clientId, connectionId: context.route.connectionId),
                  let wrapped = try? RemoteRelayEnvelope.wrap(bytes, host: context.device, connection: context.route.connectionId),
                  let text = String(data: wrapped, encoding: .utf8) else { completion(RemoteChannelError.staleLink); return }
            socket.send(.string(text), completionHandler: { completion($0) })
        }
    }

    @MainActor private func channelPreparation(_ context: AtemSessionContext) throws -> (MembershipLog, AstationChannelSigner) {
        if let prepareR9Channel { return try prepareR9Channel(context) }
        let log = try recoveryCoordinator(account: context.account).channelMembership(hostID: context.device)
        return (log, try channelSigner())
    }

    @MainActor private func channelSigner() throws -> AstationChannelSigner {
        if let r9Signer { return r9Signer }
        let signer = try AstationChannelSigner(identity: atemE2EIdentity, keyID: AstationIdentity.shared.id)
        r9Signer = signer
        return signer
    }

    /// One account token, checked against the signed-in owner, opens each host's channel socket.
    @MainActor private func stationChannelSockets(genesis: String, current: @escaping () -> Bool) async throws
        -> (String) throws -> IdentityRelaySocket {
        guard current(), let owner = signedInAccount else { throw AccountLoginError.changed }
        let origin = stationRelayUrl, auth = accountAuth
        guard try await auth.current()?.session.subject == owner, current() else { throw AccountLoginError.changed }
        let token = try await auth.accessToken(relayURL: origin)
        guard try await auth.current()?.session.subject == owner, current(), origin == stationRelayUrl,
              !token.isEmpty, !token.contains("\r"), !token.contains("\n") else { throw AccountLoginError.changed }
        return { host in
            guard let url = StationRelayURL.channelURL(base: origin, genesis: genesis, host: host) else {
                throw RemoteRecoveryTransportError.insecureURL
            }
            var request = URLRequest(url: url)
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            let task = URLSession.shared.webSocketTask(with: request)
            task.maximumMessageSize = RemoteChannelEnvelope.maximumBytes
            return task
        }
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
                    error as? RemoteRecoveryError == .appNeedsUpdate ? error.localizedDescription
                        : "The signed membership update could not be verified or saved. Review account verification before reconnecting.")
            }
        }
    }

    @MainActor private func closeR9Channel(_ context: AtemSessionContext) {
        guard let link = r9Connections[context.route.clientId], link.context == context else { return }
        link.disconnect()
        stationSessions.closeLink(link.generation)
        r9Connections.removeValue(forKey: context.route.clientId)
    }

    // MARK: - Station sessions

    /// The Agents window's entry: the committed list, read once this account's coordinator is loaded.
    @MainActor func loadListedHosts() {
        if !needsAccountSignIn, signedInAccount != nil, portalSettings != nil { _ = try? recoveryCoordinator() }
        refreshListedHosts()
    }

    @MainActor private func refreshListedHosts() {
        var hosts: [String] = [], genesis: String?, signers: [String: String] = [:], proofs: [String: String] = [:]
        if let coordinator = accountRecovery, coordinator.accountID == e2eDataAccount, coordinator.relayURL == stationRelayUrl,
           let log = try? coordinator.custodyMembership(), log.accountId() == coordinator.accountID, log.frozen() == nil,
           let member = log.member(deviceId: coordinator.managerID), member.kind == "native", member.status == .active,
           member.roles.contains("view") {
            hosts = (try? RemotePhoneEnrollment.hosts(in: log).map(\.atem_device_id)) ?? []
            genesis = log.genesisHash()
            signers = HostPairing.signers(entries: log.entries()).filter { hosts.contains($0.key) }
            for host in hosts { proofs[host] = log.host(hostId: host)?.machine?.proof }
        }
        listedGenesis = genesis
        if hosts != listedHostIDs { listedHostIDs = hosts }
        if signers != hostPairingSigners { hostPairingSigners = signers }
        if proofs != hostProofs { hostProofs = proofs }
        updateStationPresence()
    }

    /// "Paired on …" for a listed host, named as Station's device list names the Astation that paired it.
    func pairedOnLabel(host: String) -> String {
        HostPairing.label(signer: hostPairingSigners[host], thisMac: AstationIdentity.shared.id, devices: relayAccountDevices,
            macName: thisMacName)
    }

    /// Station is asked which listed hosts it reaches only while the host list is on screen.
    @MainActor func hostListVisible(_ visible: Bool) {
        // Phones can rename themselves on Station, so reread the device names each time the list opens.
        if visible, !hostListShown { requestRelayAccountState() }
        hostListShown = visible
        updateStationPresence()
    }

    /// One presence per owner, Station and list, so an answer never outlives the sign-in or list it was asked for.
    @MainActor private func updateStationPresence() {
        let scope = signedInAccount.flatMap { owner in
            listedGenesis.map { PresenceScope(owner: owner, origin: stationRelayUrl, genesis: $0) }
        }
        if stationPresence?.scope != scope {
            stationPresence?.presence.stop()
            stationPresence = scope.flatMap { scope in (try? makeStationPresence(scope)).map { (scope, $0) } }
        }
        if hostListShown { stationPresence?.presence.start() } else { stationPresence?.presence.stop() }
        publishStationPresence()
    }

    @MainActor private func makeStationPresence(_ scope: PresenceScope) throws -> RemoteHostPresence {
        let current: @MainActor @Sendable () -> Bool = { [weak self] in
            self?.signedInAccount == scope.owner && self?.stationRelayUrl == scope.origin
                && self?.listedGenesis == scope.genesis
        }
        let read: @MainActor () async throws -> Set<String>
        if let injected = injectedPresenceRead {
            read = { try await injected(scope.genesis) }
        } else {
            let http = try verifierTransport(for: scope.origin, current: current)
            read = { [weak self] in
                let hosts = try await http.hostPresence(genesisHash: scope.genesis)
                if current() { self?.atemCustody.secondCopies(hosts.copies, genesis: scope.genesis) }
                return hosts.connected
            }
        }
        return RemoteHostPresence(read: read, changed: { [weak self] in self?.publishStationPresence() })
    }

    @MainActor private func publishStationPresence() {
        var known: [String: Bool] = [:]
        if let presence = stationPresence?.presence {
            for host in listedHostIDs { known[host] = presence.present(host) }
        }
        if known != stationHostPresence { stationHostPresence = known }
    }

    /// A host's status on this Mac: its session first, then its own link or Station's presence.
    func hostStatus(clientID: String) -> RemoteHostStatus? {
        let present: Bool?
        if let host = StationHostSessions.host(clientID: clientID) { present = stationHostPresence[host] }
        else { present = connectedClients.contains { $0.id == clientID } }
        return RemoteHostStatus(session: sessionStatusByClientId[clientID], present: present)
    }

    /// The owner's click opens a session through Station to a listed host this Mac has no other connection to.
    /// Its link asks for the owner's confirmation as any r9 channel does.
    @MainActor func openStationHost(_ host: String) {
        guard stationSessions.sessions[host] == nil, !systemIsSleeping,
              !connectedClients.contains(where: { $0.clientType == "Atem" && $0.atemId == host }) else { return }
        let account = e2eDataAccount, id = StationHostSessions.clientID(host)
        do {
            let (log, _) = try channelPreparation(AtemSessionContext(route: RemoteTerminalConnection(clientId: id, connectionId: ""),
                account: account, device: host, pairingSession: ""))
            guard log.accountId() == account, log.host(hostId: host) != nil else { throw RemoteRecoveryError.requiresReview }
            stationSessions.open(host: host, account: account, log: log)
        } catch {
            stationHostNotices[host] = error as? RemoteRecoveryError == .requiresReview
                ? "This Mac or this host isn't on the current device list. Review Settings > Devices and Security, then retry."
                : "The device list isn't available on this Mac right now. Retry in a moment, or check Settings > Devices and Security."
            return
        }
        stationHostNotices[host] = nil
        Log.info("[R9] Opening a Station session to \(host)")
        stationSessionsChanged()
        _ = sessionClient(for: id)
    }

    /// Sessions opened at an earlier list close; the owner reopens them at this one.
    @MainActor func stationMembershipCommitted(_ head: LogHead) {
        closeStationSessions { $0.head != head }
        refreshListedHosts()
    }

    /// A connected client, or an open Station session presented as one.
    func client(withId id: String) -> ConnectedClient? {
        if let client = connectedClients.first(where: { $0.id == id }) { return client }
        guard let host = StationHostSessions.host(clientID: id) else { return nil }
        return MainActor.assumeIsolated {
            stationSessions.sessions[host].map { ConnectedClient(id: id, clientType: "Atem", connectedAt: $0.openedAt,
                hostname: host, displayName: stationHostName(host), atemId: host) }
        }
    }

    /// The name the host's last welcome gave, else its pairing's.
    func stationHostName(_ host: String) -> String? {
        hostNames.name(for: host)
            ?? deviceSessionStore.getAllActive().first { $0.atemId == host && $0.displayName != nil }?.displayName
    }

    private func stationSessionContext(_ clientId: String, atemId: String? = nil) -> AtemSessionContext? {
        guard !systemIsSleeping, let host = StationHostSessions.host(clientID: clientId),
              atemId == nil || atemId == host else { return nil }
        return MainActor.assumeIsolated {
            guard let session = stationSessions.sessions[host], session.account == e2eDataAccount else { return nil }
            return AtemSessionContext(route: RemoteTerminalConnection(clientId: clientId, connectionId: session.generation),
                account: session.account, device: host, pairingSession: "")
        }
    }

    @MainActor private func stationLinkClosed(host: String, link: UUID, reason: String?) {
        let id = StationHostSessions.clientID(host)
        guard let connection = r9Connections[id], connection.generation == link, !connection.isClosed else { return }
        // Station upgrades the socket and then closes it when the host isn't there, so the status rarely says so.
        let reason = reason ?? (connection.isWelcomed ? "The connection through Station closed. Retry to reconnect."
            : StationChannelSocket.notConnected)
        Log.warn("[R9] Station session to \(host) closed: \(reason)")
        connection.disconnect(sendClose: false)
        nativeSessionClients[id]?.channelFailed(reason)
    }

    @MainActor private func closeStationSessions(where shouldClose: (StationHostSessions.Session) -> Bool) {
        let closed = stationSessions.close(where: shouldClose)
        guard !closed.isEmpty else { return }
        for host in closed {
            Log.info("[R9] Closed the Station session to \(host)")
            r9Connections.removeValue(forKey: StationHostSessions.clientID(host))?.disconnect(sendClose: false)
        }
        stationSessionsChanged()
    }

    /// A host's own relay connection replaces its Station session.
    @MainActor private func closeLinkedStationSessions() {
        guard !stationSessionHosts.isEmpty else { return }
        let linked = Set(connectedClients.filter { $0.clientType == "Atem" }.compactMap(\.atemId))
        closeStationSessions { linked.contains($0.host) }
    }

    @MainActor private func closeStationChannels() {
        stationHostChannels.closeAll()
        closeStationSessions { _ in true }
        stationHostNotices = [:]
        stationPresence?.presence.stop()
        stationPresence = nil
        updateStationPresence()
    }

    @MainActor private func stationSessionsChanged() {
        let hosts = Set(stationSessions.sessions.keys)
        if hosts != stationSessionHosts { stationSessionHosts = hosts }
        refreshSessionConnections()
        terminalConnectionsDidChange?()
    }

    /// Socket adapters capture their authenticated generation before entering the main actor.
    @MainActor func receiveR9Envelope(_ bytes: Data, clientID: String, connectionID: String) {
        if let context = sessionContext(for: clientID), context.route.connectionId == connectionID {
            r9Connections[clientID]?.receive(bytes)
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
        remoteInputStatusMessage = "Remote console commands were removed. Open the agent in the Agents window and take control on its Screen tab."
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
        if let host = StationHostSessions.host(clientID: expected.route.clientId) {
            guard MainActor.assumeIsolated({ stationSessions.renew(host) }) else { return false }
            // The session client is mid-reconnect; it reads the renewed route afterwards.
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.stationSessionsChanged() } }
        } else {
            Log.info("[Sessions] Resetting the relay transport for fresh session authentication")
            pauseIdentityRelay()
            startIdentityRelay()
        }
        return true
    }

    @objc private func systemWillSleep() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !systemIsSleeping else { return }
        systemIsSleeping = true
        verifierWakeGeneration = UUID()
        verifierReportTask?.cancel()
        deviceRound?.cancel()
        MainActor.assumeIsolated {
            atemCustody.stopPolling()
            closeStationChannels()
        }
        resumeRelayAfterSleep = identityRelayReconnectGeneration > 0
        Log.info("[Sessions] Mac sleeping; closing session transports and releasing local authority")
        refreshSessionConnections()
        pauseIdentityRelay()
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
            // The verification identity reads only while unlocked; a host checked while locked showed it
            // unavailable until something else changed, and one that connected while locked got no session.
            self.refreshSessionConnections()
            self.startSessionsMissedWhileLocked()
            self.objectWillChange.send()
            self.terminalConnectionsDidChange?()
        }
    }

    /// A connected Atem's session starts as it does at connect. The owner's confirmation for its channel still
    /// waits until Astation is in front.
    private func startSessionsMissedWhileLocked(retries: Int = 5) {
        var missed = false
        for client in connectedClients where client.clientType == "Atem" && nativeSessionClients[client.id] == nil {
            requestAgentList(from: client.id)
            missed = missed || nativeSessionClients[client.id] == nil
        }
        // The Keychain can refuse the identity read for a moment after the unlock notice.
        guard missed, retries > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            self?.startSessionsMissedWhileLocked(retries: retries - 1)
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
        identityRelayWanted = true
        guard !systemIsSleeping, !isSignedOut, !identityRelayActive else { return }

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

        Log.info("[AstationHub] Identity relay connecting: \(url.absoluteString)")
        readIdentityRelayMessages(task: task)
    }

    /// Sends a message to a paired Atem over this Mac's identity relay.
    func sendToRelayClient(_ message: AstationMessage, clientId: String) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let message = message.outerSocketMessage else { return }
        guard let task = identityRelayTask,
              let connectionId = identityRelayAuthentication.connectionId(for: clientId) else {
            Log.warn("[AstationHub] Cannot route to relay client without an active connection")
            return
        }
        guard identityRelayAuthentication.isAuthenticated(clientId: clientId, connectionId: connectionId)
            || Self.isRelayAuthenticationControl(message) else {
            Log.warn("[AstationHub] Dropped application message for unauthenticated relay client")
            return
        }
        let atemId = String(clientId.dropFirst("relay-".count))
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

        for client in connectedClients {
            if let connection = identityRelayAuthentication.connectionId(for: client.id) {
                remotePairingConnectionClosed(clientId: client.id, connectionId: connection)
            }
        }
        connectedClients.forEach { removeClient(withId: $0.id) }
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
                    account: accountGeneration, origin: stationRelayUrl, name: deviceNameRevision)
                if pending == current {
                    if ok {
                        stationRegistration = current
                        Task { @MainActor [weak self] in self?.resendOwnerRecord() }
                    }
                    finishStationRegistration(ok ? .success(()) : .failure(StationRegistrationRefusal(reason: message)))
                } else if pending.socket == current.socket, pending.account == current.account,
                          pending.origin == current.origin {
                    // Renamed while this one was on its way: Station holds the earlier name.
                    registerRelayAccountIfPossible()
                }
            }
            if forType == "relayPushRegister" || forType == "relayPushUnregister" { return }
            if ok {
                Log.debug("[RelayIdentity] Relay acknowledged \(forType)")
                if forType == "relayRemoveAstation" || forType == "relayRegisterAccount" {
                    relayAccountStatusMessage = "Account change accepted by the relay."
                    NotificationCenter.default.post(name: .relayAccountChanged, object: nil)
                }
            } else {
                Log.warn("[RelayIdentity] Relay refused \(forType): \(message ?? "no message")")
                if forType == "relayRemoveAstation" ||
                    forType == "relayRegisterAccount" ||
                    forType == "relayAccountList" {
                    relayAccountStatusMessage = message ?? "The relay refused the account change."
                    NotificationCenter.default.post(name: .relayAccountChanged, object: nil)
                } else if forType == "relayEncryptionGet" {
                    relayEncryptionStatusMessage = message ?? "The relay didn't send the encryption state."
                    NotificationCenter.default.post(name: .relayEncryptionChanged, object: nil)
                }
            }
        case .accountState(let devices):
            relayAccountDevices = devices
            relayAccountStatusMessage = nil
            NotificationCenter.default.post(name: .relayAccountChanged, object: nil)
            requestRelayEncryptionState()
        case .accountChanged:
            relayAccountStatusMessage = "The account changed on another Astation."
            NotificationCenter.default.post(name: .relayAccountChanged, object: nil)
            requestRelayAccountState()
            requestRelayEncryptionState()
        case .encryptionState(let state):
            // The Station's replica moves only with a stored v2 state; it is a report, never this Mac's authority.
            relayEncryptionState = state
            relayEncryptionStatusMessage = nil
            NotificationCenter.default.post(name: .relayEncryptionChanged, object: nil)
            NotificationCenter.default.post(name: .accountKeyChanged, object: nil)
        case .encryptionChanged:
            requestRelayEncryptionState()
        }
    }

    var relayIdentityKeyIsBusy: Bool { relayIdentityKeyManager.isBusy }
    var relayIdentityMenuMessage: String? {
        guard relayIdentityStatusMessage != nil else { return nil }
        if case .failed(let failure) = relayIdentityKeyManager.state { return failure.menuDescription }
        if relayIdentityKeyIsBusy { return "Loading this Mac's relay device key" }
        if relayIdentityKeyRepairPending { return "Complete relay device key recovery in Devices and Security" }
        return "Relay device key verification needs attention in Devices and Security"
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
            relayIdentityStatusMessage = "Relay trust recovery is paused. Complete the relay reset in Settings > Devices and Security > This Mac, then reconnect."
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
        for client in connectedClients {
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
                relayIdentityStatusMessage = "Device key recovery is paused. Complete the relay reset in Settings > Devices and Security > This Mac, then reconnect."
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

    @MainActor func encryptionRecoveryKey() throws -> String {
        let account = e2eDataAccount
        let current = (try? recoveryCoordinator(account: account).custodyMembership()).flatMap { keyCurrentKid(log: $0) }
        guard let value = try DataEncryptionKeyManager.shared.load(dataAccount: account, kid: current) else {
            throw DataEncryptionKeyError.invalidKey
        }
        let recovery = try DataEncryptionKeyManager.shared.recoveryKey(for: value)
        accountDefaults.set(value.kid, forKey: Self.shownRecoveryKidKey + account)
        return recovery
    }

    static let shownRecoveryKidKey = "encryptionRecoveryShownKid."

    /// A rotation, automatic ones included, leaves the AEK1 key the owner last saved unable to open new data.
    @MainActor var encryptionRecoveryKeyStale: Bool {
        let account = e2eDataAccount
        let current = (try? recoveryCoordinator(account: account).custodyMembership()).flatMap { keyCurrentKid(log: $0) }
        return AtemKeyStatus.recoveryKeyStale(shown: accountDefaults.string(forKey: Self.shownRecoveryKidKey + account),
            current: current)
    }

    @MainActor func restoreEncryptionKey(_ text: String) async throws {
        let account = relayEncryptionState?.dataAccount ?? currentDataAccount
        let value = try DataEncryptionKeyManager.decodeRecoveryKey(text)
        if let state = relayEncryptionState, state.kid != nil, state.kid != value.kid {
            throw DataEncryptionKeyError.invalidRecoveryKey
        }
        try await recoveryCoordinator(account: account).installBackedUpKey(value)
        guard e2eDataAccount == account else { throw AtemIdentityError.identityChanged }
        // The owner holds this key's AEK1 text, so it is the one the out-of-date note compares.
        accountDefaults.set(value.kid, forKey: Self.shownRecoveryKidKey + account)
    }

    private var currentDataAccount: String {
        relayAccountDevices
            .first(where: { $0.astationId == AstationIdentity.shared.id })?
            .dataAccount ?? AstationIdentity.shared.id
    }

    private var e2eDataAccount: String { relayEncryptionState?.dataAccount ?? currentDataAccount }

    private func captureMigrationContext(clientId: String, relayConnectionId: String) -> MigrationContext? {
        verificationRoute(clientId: clientId, relayConnectionId: relayConnectionId)
            .map { MigrationContext(account: e2eDataAccount, route: $0) }
    }

    private func verificationRoute(clientId: String, relayConnectionId: String?) -> AtemVerificationRoute? {
        guard let client = connectedClients.first(where: { $0.id == clientId }), let deviceId = client.atemId else { return nil }
        guard identityRelayVerified, let relayConnectionId,
              identityRelayAuthentication.isAuthenticated(clientId: clientId, connectionId: relayConnectionId) else { return nil }
        return AtemVerificationRoute(
            clientId: clientId, connectionId: relayConnectionId,
            deviceId: deviceId, deviceName: DeviceAuthentication.deviceLabel(client.hostname)
        )
    }

    func removeRelayAstation(astationId: String) {
        guard let text = RelayIdentityProtocol.removeAstationMessage(astationId: astationId) else { return }
        sendRelayIdentityControl(text, label: "relayRemoveAstation")
    }

    func setApprovalPushRegistration(_ registration: ApprovalPushRegistration) {
        dispatchPrecondition(condition: .onQueue(.main))
        approvalPushRegistration = registration
        approvalPushUnregistration = nil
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
        let context = StationRegistrationContext(socket: generation, account: accountEpoch, origin: relayURL,
            name: deviceNameRevision)
        guard stationRegistration != context, stationRegistrationPending == nil else { return }
        stationRegistrationPending = context
        let ownName = MacDeviceName.custom(accountDefaults)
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
                let rawLabel = ownName ?? MacDeviceName.system ?? ProcessInfo.processInfo.hostName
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

    /// The owner's name for this Mac, else the computer's.
    var thisMacName: String? { MacDeviceName.current(accountDefaults) }

    /// Saves this Mac's name and sends it to Station, which names it to the account's other devices.
    /// False when the name is refused.
    func renameThisMac(_ input: String) -> Bool {
        let before = MacDeviceName.custom(accountDefaults)
        guard MacDeviceName.rename(input, defaults: accountDefaults) else { return false }
        guard MacDeviceName.custom(accountDefaults) != before else { return true }
        deviceNameRevision += 1
        registerRelayAccountIfPossible()
        objectWillChange.send()
        return true
    }

    private func finishStationRegistration(_ result: Result<Void, Error>) {
        let waiters = stationRegistrationWaiters
        stationRegistrationWaiters.removeAll()
        for waiter in waiters.values { waiter.resume(with: result) }
    }

    private func invalidateStationRegistration() {
        stationRegistrationGeneration = UUID()
        stationRegistration = nil; stationRegistrationPending = nil
        finishStationRegistration(.failure(AccountLoginError.changed))
    }

    /// Bind a granted pairing session on the relay.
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
        sendToRelayClient(.statusUpdate(status: "auth_required", data: [
            "astation_id": AstationIdentity.shared.id,
            "challenge": challenge,
            "transport": "relay",
            "protocol": DeviceAuthentication.protocolVersion,
            "hostname": hostname
        ]), clientId: clientId)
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
                sendToRelayClient(.error(message: "Relay client is already authenticated"), clientId: clientId)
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
            sendToRelayClient(.error(message: "Relay identity does not match authentication proof"), clientId: clientId)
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
            sendToRelayClient(.error(message: "Session proof invalid - pairing required"), clientId: clientId)
            return
        }

        guard let pairingCode = data["pairing_code"], let pairingAttemptID = data["pairing_attempt_id"],
              let rawHostname = data["hostname"],
              DeviceAuthentication.isValidPairingCode(pairingCode) else {
            sendToRelayClient(.error(message: "Invalid relay authentication credentials"), clientId: clientId)
            return
        }

        let hostname = DeviceAuthentication.deviceLabel(rawHostname)
        let displayName = HostDisplayName.read(data["display_name"])
        dispatchPrecondition(condition: .onQueue(.main))
        guard MainActor.assumeIsolated({ pairingSession?.beginAuthentication(code: pairingCode,
            attemptID: pairingAttemptID, device: atemId, connection: connectionId) == true }) else {
            sendToRelayClient(.error(message: "Start a current token-free pairing attempt in Astation first"), clientId: clientId)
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
            sendToRelayClient(.auth(info: ["status": "denied", "message": "Pairing denied by user"]), clientId: clientId)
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
            sendToRelayClient(.error(message: "Relay identity does not match authentication proof"), clientId: clientId)
            Log.warn("[AstationHub] Refused stale or mismatched relay authentication for \(clientId)")
            return
        }
        sendToRelayClient(response, clientId: clientId)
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
        expectedRelayConnectionId: String
    ) {
        let sendIfCurrent = { [weak self] in
            guard let self,
                  self.identityRelayAuthentication.connectionId(for: clientId) == expectedRelayConnectionId else {
                Log.warn("[AstationHub] Dropped response for replaced relay connection")
                return
            }
            self.sendToRelayClient(message, clientId: clientId)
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

    enum CodingKeys: String, CodingKey {
        case id, name, vendorKey = "vendor_key", signKey = "sign_key", status, created
    }
}

struct TokenResponse {
    let token: String
    let channel: String
    let uid: String
    let expiresIn: String
}

struct SystemStatus {
    let uptimeSeconds: UInt64
    let projects: Int
}

// MARK: - Notification Names

extension Notification.Name {
    /// Posted with the account's recovery coordinator once a new device-list head is durable.
    static let membershipCommitted = Notification.Name("AstationMembershipCommitted")
}
