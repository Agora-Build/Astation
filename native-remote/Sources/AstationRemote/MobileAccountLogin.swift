#if os(iOS)
import AuthenticationServices
import Foundation
import Security
import UIKit

private struct VerifierStationSignIn: LocalizedError {
    let origin: String
    var errorDescription: String? { "Open Account → Station → Review Station servers and sign in to " + origin + "." }
}

private struct MobileAccountStorage: AccountSessionStorage {
    let slot: String
    var service = "build.agora.astation.mobile.oidc.v1"
    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: slot,
         kSecAttrSynchronizable as String: false]
    }
    func read() throws -> AccountSessionRecord? {
        var query = query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              let record = try? PropertyListDecoder().decode(AccountSessionRecord.self, from: data)
        else { throw AccountLoginError.storage }
        return record
    }
    func write(_ record: AccountSessionRecord?) throws {
        guard let record else {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw AccountLoginError.storage }
            return
        }
        // Access tokens stay in memory; a durable pending marker prevents refresh reuse after a crash.
        let saved = record.removingAccessToken()
        let data = try PropertyListEncoder().encode(saved)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw AccountLoginError.storage }
        } else if status != errSecSuccess { throw AccountLoginError.storage }
    }

    static func clear(service: String) throws {
        let status = SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrSynchronizable as String: false] as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw AccountLoginError.storage }
    }
}

/// iOS presentation and storage around the same OAuth verifier/provider used on Mac.
@MainActor
public final class MobileAccountLogin: NSObject, ASWebAuthenticationPresentationContextProviding {
    public let configuration: AccountOIDCConfiguration
    private let client: AccountOIDCClient
    private let portalConfiguration: AccountOIDCConfiguration
    private let portalClient: AccountOIDCClient
    private let provider: AccountTokenProvider
    private let verifierStorageService: String
    private var verifierAccounts: [String: RemotePhoneVerifierAccount] = [:]
    private var browser: ASWebAuthenticationSession?
    private var completeBrowser: ((Result<URL, Error>) -> Void)?
    private var generation = UUID()
    private var authorizationMode: AccountAuthorizationMode?
    public var authorizing: Bool { authorizationMode != nil }
    public private(set) var subject: String?
    public private(set) var profile: AccountProfile?
    /// The owner's device check for a change to Atem credentials, shown the change's summary. Without one, no
    /// change that needs confirming is signed.
    public var confirmCredentialChange: (@MainActor @Sendable (String) async -> Bool)?

    public static func builtInStation(development: Bool) -> String {
        development ? "https://station-dev.agora.build" : "https://station.agora.build"
    }

    public init(development: Bool, station selected: String? = nil) throws {
        let station = selected ?? Self.builtInStation(development: development)
        guard station.utf8.count <= 2048,
              station.range(of: #"\Ahttps://[a-z0-9-]+(?:\.[a-z0-9-]+)+(?::[1-9][0-9]{0,4})?\z"#, options: .regularExpression) != nil,
              PortalIntegrationRecord.validOrigin(station) else { throw AccountLoginError.configuration }
        let configuration = try AccountOIDCConfiguration(
            issuer: development ? "https://auth.dev.agora.build" : "https://auth.agora.build",
            clientID: "astation-ios",
            resource: station,
            requiredScope: "astation.remote")
        self.configuration = configuration
        client = AccountOIDCClient(configuration: configuration)
        portalConfiguration = try .phonePortal(issuer: configuration.issuer, clientID: configuration.clientID,
            resource: development ? "https://dev.agora.build" : "https://agora.build")
        portalClient = AccountOIDCClient(configuration: portalConfiguration)
        let environment = development ? "development" : "production"
        let slot = station == Self.builtInStation(development: development) ? environment : environment + "|" + station
        verifierStorageService = "build.agora.astation.mobile.verifiers.v1|" + slot
        provider = try AccountTokenProvider(phonePortal: portalConfiguration, station: configuration, client: portalClient,
            storage: MobileAccountStorage(slot: slot))
    }

    public func restore() async throws {
        let epoch = generation
        guard try await provider.current(for: configuration) != nil else { return }
        _ = try await provider.validToken(for: configuration)
        let restored = try await provider.current(for: configuration)?.session
        guard generation == epoch else { throw AccountLoginError.changed }
        subject = restored?.subject
        profile = restored?.profile
    }

    public func signIn(selectAccount: Bool = false, integrationOwner: String? = nil) async throws {
        guard authorizationMode == nil else { throw AccountLoginError.busy }
        if let integrationOwner {
            guard !selectAccount, subject == integrationOwner else { throw AccountLoginError.changed }
        } else { generation = UUID() }
        authorizationMode = selectAccount ? .selectAccount : .consent
        let epoch = generation
        defer { if generation == epoch { authorizationMode = nil } }
        let confirmed = subject
        let login = try await provider.beginAccountSelection()
        var previous: AccountSessionRecord?
        var held = false
        var opened = false
        var cancelledByIssuer = false
        do {
            let attempt = try AccountLoginAttempt()
            let redirect = configuration.mobileRedirectURI!
            let existing = try await provider.current(for: portalConfiguration)
            let grouped = integrationOwner != nil || existing != nil
            let authorization = grouped ? portalClient : client
            let url = try await authorization.authorizationURL(attempt: attempt, redirectURI: redirect,
                mode: selectAccount ? .selectAccount : .consent, station: grouped ? configuration : nil)
            guard generation == epoch else { throw AccountLoginError.changed }
            if selectAccount {
                previous = try await provider.takeLoginForSelection(login)
                held = true
                guard generation == epoch else { throw AccountLoginError.changed }
            }
            let callback = try await authenticate(url: url) { opened = true }
            guard generation == epoch else { throw AccountLoginError.changed }
            let code: String
            do { code = try attempt.mobileCallbackCode(url: callback, configuration: configuration, selectingAccount: selectAccount) }
            catch AccountLoginError.cancelled { cancelledByIssuer = true; throw AccountLoginError.cancelled }
            catch AccountLoginError.invalidTarget where integrationOwner != nil { throw AccountLoginError.integrationAccessUnavailable }
            let owner: String
            let signedIn: AccountLoginSession
            if grouped {
                let grants = try await portalClient.exchangeAccountGrants(code: code, attempt: attempt, redirectURI: redirect, station: configuration)
                signedIn = grants.station
                owner = grants.station.subject
                guard generation == epoch, integrationOwner == nil || owner == integrationOwner else { throw AccountLoginError.changed }
                if confirmed != owner { try await clearVerifierAccess() }
                try await provider.finishLogin(grants, attempt: login)
            } else {
                let session = try await client.exchange(code: code, attempt: attempt, redirectURI: redirect)
                signedIn = session
                owner = session.subject
                guard generation == epoch else { throw AccountLoginError.changed }
                if confirmed != owner { try await clearVerifierAccess() }
                try await provider.finishLogin(session, attempt: login)
            }
            guard generation == epoch else { throw AccountLoginError.changed }
            subject = owner
            profile = signedIn.profile
        } catch {
            if selectAccount && held && generation == epoch {
                subject = nil
                profile = nil
                if (!opened || cancelledByIssuer), let previous {
                    do {
                        try await provider.cancelSelection(login, restoring: previous)
                        guard generation == epoch else { throw AccountLoginError.changed }
                        subject = previous.session.subject == confirmed ? confirmed : nil
                        profile = subject == nil ? nil : previous.session.profile
                    } catch { await provider.cancelLogin(login); throw error }
                }
            }
            await provider.cancelLogin(login)
            if selectAccount && opened && !cancelledByIssuer && generation == epoch,
               error as? AccountLoginError != .cancelledAfterSwitch { throw AccountLoginError.switchUnconfirmed }
            throw error
        }
    }

    public func refresh() async throws {
        let epoch = generation
        _ = try await provider.validToken(for: configuration)
        let refreshed = try await provider.current(for: configuration)?.session
        guard generation == epoch else { throw AccountLoginError.changed }
        subject = refreshed?.subject
        profile = refreshed?.profile
    }

    public func signOut() async throws {
        generation = UUID()
        authorizationMode = nil
        subject = nil
        profile = nil
        browser?.cancel()
        completeBrowser?(.failure(AccountLoginError.cancelled))
        try await provider.signOut()
        try await clearVerifierAccess()
    }

    private func clearVerifierAccess() async throws {
        let accounts = verifierAccounts
        verifierAccounts.removeAll()
        for account in accounts.values { try await account.provider.signOut() }
        try MobileAccountStorage.clear(service: verifierStorageService)
    }

    private func verifierAccount(for target: AccountOIDCConfiguration) throws -> RemotePhoneVerifierAccount {
        if let existing = verifierAccounts[target.resource] {
            guard existing.client.configuration == target else { throw AccountLoginError.configuration }
            return existing
        }
        guard verifierAccounts.count < 64 else { throw AccountLoginError.configuration }
        let account = try RemotePhoneVerifierAccount(selected: configuration, client: AccountOIDCClient(configuration: target),
            storage: MobileAccountStorage(slot: target.resource, service: verifierStorageService))
        verifierAccounts[target.resource] = account
        return account
    }

    /// Consent applies only to the reviewed Station. Keep the selected Station and Portal grant active.
    public func authorizeVerifierStation(_ origin: String, owner: String, review: () async throws -> Void) async throws {
        guard subject == owner, authorizationMode == nil else { throw AccountLoginError.changed }
        let epoch = generation
        authorizationMode = .consent
        defer { if generation == epoch { authorizationMode = nil } }
        let target = try AccountOIDCConfiguration(issuer: configuration.issuer, clientID: configuration.clientID,
            resource: origin, requiredScope: "astation.remote")
        let account = try verifierAccount(for: target)
        try await account.authorize(owner: owner, review: {
            try await review()
            guard generation == epoch, subject == owner else { throw AccountLoginError.changed }
        }) {
            let attempt = try AccountLoginAttempt()
            guard let redirect = target.mobileRedirectURI else { throw AccountLoginError.configuration }
            let url = try await account.client.authorizationURL(attempt: attempt, redirectURI: redirect, mode: .consent)
            guard generation == epoch, subject == owner else { throw AccountLoginError.changed }
            let callback = try await authenticate(url: url, onOpen: {})
            let code = try attempt.mobileCallbackCode(url: callback, configuration: target)
            guard generation == epoch, subject == owner else { throw AccountLoginError.changed }
            return try await account.client.exchange(code: code, attempt: attempt, redirectURI: redirect)
        }
    }

    /// Keep the Station token inside the native transport and bind every request
    /// to the sign-in that opened the enrollment screen.
    public func phoneEnrollment(existingOnly: Bool = false) throws -> RemotePhoneEnrollment {
        guard let owner = subject else { throw AccountLoginError.signInRequired }
        let epoch = generation
        let http = try RemoteRecoveryHTTP(relayURL: configuration.resource) { [weak self] in
            guard let self else { throw AccountLoginError.changed }
            return try await self.enrollmentToken(owner: owner, epoch: epoch)
        }
        let portal = try integrationPortal(for: owner)
        let device = try RemotePhoneEnrollment(issuer: configuration.issuer, owner: owner,
            station: configuration.resource, transport: http, existingOnly: existingOnly, stationTransport: { [weak self] origin in
                guard let self, self.generation == epoch, self.subject == owner else { throw AccountLoginError.changed }
                let target = try AccountOIDCConfiguration(issuer: self.configuration.issuer, clientID: self.configuration.clientID,
                    resource: origin, requiredScope: "astation.remote")
                return try RemoteRecoveryHTTP(relayURL: origin) { [weak self] in
                    guard let self else { throw AccountLoginError.changed }
                    do { return try await self.authorizedResourceToken(target, owner: owner, epoch: epoch) }
                    catch AccountLoginError.signInRequired { throw VerifierStationSignIn(origin: origin) }
                }
            }, custodyPortal: portal)
        device.useCredentials(current: { [weak self] in self?.generation == epoch && self?.subject == owner },
            confirm: { [weak self] summary in await self?.confirmCredentialChange?(summary) ?? false })
        return device
    }

    /// Station's host presence for the signed-in owner's `genesis` list, read with this sign-in. `copied`: the hosts
    /// it sees a second copy of.
    public func hostPresence(genesis: String, copied: @escaping @MainActor (Set<String>) -> Void = { _ in },
        changed: @escaping @MainActor () -> Void) throws -> RemoteHostPresence {
        guard let owner = subject else { throw AccountLoginError.signInRequired }
        let epoch = generation
        let http = try RemoteRecoveryHTTP(relayURL: configuration.resource) { [weak self] in
            guard let self else { throw AccountLoginError.changed }
            return try await self.enrollmentToken(owner: owner, epoch: epoch)
        }
        return RemoteHostPresence(read: {
            let presence = try await http.hostPresence(genesisHash: genesis)
            copied(presence.copies)
            return presence.connected
        }, changed: changed)
    }

    public func integrationPortal(for owner: String) throws -> PortalIntegrationHTTP? {
        guard subject == owner else { throw AccountLoginError.changed }
        let epoch = generation
        let portalConfig = portalConfiguration
        return try PortalIntegrationRecord.validAccountID(owner) ? PortalIntegrationHTTP(
            configuration: portalConfig, portalOrigin: portalConfig.resource, ownerAccount: owner) { [weak self] in
            guard let self else { throw AccountLoginError.changed }
            return try await self.authorizedResourceToken(portalConfig, owner: owner, epoch: epoch)
        } : nil
    }

    /// Agora Console through the Portal, read with this sign-in's Portal grant.
    public func agoraPortal(for owner: String) throws -> PortalAgoraHTTP {
        guard subject == owner else { throw AccountLoginError.changed }
        let epoch = generation
        let portalConfig = portalConfiguration
        return try PortalAgoraHTTP(origin: portalConfig.resource) { [weak self] in
            guard let self else { throw AccountLoginError.changed }
            return try await self.authorizedResourceToken(portalConfig, owner: owner, epoch: epoch)
        }
    }

    public func hasIntegrationAccess(for owner: String) async throws -> Bool {
        let epoch = generation
        let grant = try await provider.current(for: portalConfiguration)
        guard generation == epoch, subject == owner else { throw AccountLoginError.changed }
        return grant?.session.subject == owner && grant?.station == configuration
    }

    public func integrationStation(for owner: String) throws -> StationIntegrationHTTP {
        guard subject == owner else { throw AccountLoginError.changed }
        let epoch = generation
        return try StationIntegrationHTTP(origin: configuration.resource) { [weak self] in
            guard let self else { throw AccountLoginError.changed }
            return try await self.enrollmentToken(owner: owner, epoch: epoch)
        }
    }

    private func authorizedResourceToken(_ target: AccountOIDCConfiguration, owner: String, epoch: UUID) async throws -> String {
        guard generation == epoch, subject == owner else { throw AccountLoginError.changed }
        let source = target == portalConfiguration ? provider : try verifierAccount(for: target).provider
        guard try await source.current(for: target)?.session.subject == owner else { throw AccountLoginError.signInRequired }
        let token = try await source.validToken(for: target)
        guard generation == epoch, subject == owner,
              let session = try await source.current(for: target)?.session, session.subject == owner,
              session.configuration == target, session.accessToken == token else { throw AccountLoginError.changed }
        return token
    }

    private func enrollmentToken(owner: String, epoch: UUID) async throws -> String {
        try await stationSession(owner: owner, epoch: epoch).accessToken
    }

    private func stationSession(owner: String, epoch: UUID) async throws -> AccountLoginSession {
        guard generation == epoch, subject == owner else { throw AccountLoginError.changed }
        let token = try await provider.validToken(for: configuration)
        let session = try await provider.current(for: configuration)?.session
        guard generation == epoch, subject == owner, let session, session.subject == owner, session.accessToken == token else {
            throw AccountLoginError.changed
        }
        return session
    }

    public func changeStationOwnership(on enrollment: RemotePhoneEnrollment, owner: String, action: String,
        revision: String, reference: String?, current: () -> Bool, confirm: (String) async -> Bool) async throws -> RemotePhoneOwnershipView {
        let epoch = generation
        let session = try await stationSession(owner: owner, epoch: epoch)
        return try await enrollment.changeStationOwnership(action: action, revision: revision, reference: reference,
            session: session, current: { self.generation == epoch && self.subject == owner && current() }, confirm: confirm)
    }

    public func reviewStationOwnership(owner: String, current: () -> Bool, confirm: (String) async -> Bool) async throws -> String {
        let epoch = generation
        let session = try await stationSession(owner: owner, epoch: epoch)
        let approval = try RemoteStationBindingApproval(origin: configuration.resource)
        let outcome = try await approval.reviewConsent(session: session, now: { UInt64(Date().timeIntervalSince1970 * 1000) },
            current: { self.generation == epoch && self.subject == owner && current() }) { challenge in
                let reason = "Allow " + challenge.subject + " to own device list " + challenge.accountId +
                    " on " + challenge.origin + "? This account will control whether Station serves its hosts."
                return await confirm(reason)
            }
        switch outcome {
        case .noRequest: return "none"
        case .cancelled: return "cancelled"
        case .recorded: return "recorded"
        }
    }

    /// Redacted acceptance evidence. A missing membership log is expected before enrollment.
    public func verifyLogin() async throws -> [String: Any] {
        let epoch = generation
        let before = try await provider.current(for: configuration)
        _ = try await provider.renewToken(for: configuration)
        guard generation == epoch, let after = try await provider.current(for: configuration),
              let before, before.session.refreshToken != after.session.refreshToken,
              let authenticatedAt = after.session.authenticatedAt,
              before.session.authenticatedAt == authenticatedAt
        else { throw AccountLoginError.rejected }
        let token = try await provider.validToken(for: configuration)
        var request = URLRequest(url: URL(string: configuration.resource + "/api/remote/v1/logs/" + String(repeating: "0", count: 64) + "/entries?after=0")!)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let (data, status) = try await AccountURLSessionHTTP().send(request)
        guard generation == epoch else { throw AccountLoginError.changed }
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard status == 404, (body?["error"] as? [String: Any])?["code"] as? String == "recovery_record_not_found" else {
            throw status == 401 ? AccountLoginError.signInRequired : AccountLoginError.rejected
        }
        return ["clientId": configuration.clientID, "station": configuration.resource,
                "refreshRotated": true, "authTimeUnchanged": true, "stationTokenAccepted": true,
                "memberChannelVerified": false]
    }

    private func authenticate(url: URL, onOpen: () -> Void) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            var completed = false
            let finish: (Result<URL, Error>) -> Void = { [weak self] result in
                guard !completed else { return }
                completed = true
                self?.browser = nil
                self?.completeBrowser = nil
                continuation.resume(with: result)
            }
            completeBrowser = finish
            browser = ASWebAuthenticationSession(url: url, callbackURLScheme: "build.agora.astation.ios") { callback, _ in
                Task { @MainActor in
                    if let callback { finish(.success(callback)) }
                    else { finish(.failure(AccountLoginError.cancelled)) }
                }
            }
            browser?.presentationContextProvider = self
            guard browser?.start() == true else { finish(.failure(AccountLoginError.unavailable)); return }
            onOpen()
        }
    }

    public func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow) ?? ASPresentationAnchor()
    }
}
#endif
