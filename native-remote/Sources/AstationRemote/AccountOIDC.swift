import AtemClient
import CryptoKit
import Foundation
import Security

public enum AccountLoginError: Error, LocalizedError, Equatable {
    case configuration, unavailable, invalidResponse, rejected, cancelled, signInRequired, storage, changed, busy, freshProofUnavailable
    case cancelledAfterSwitch, switchUnconfirmed, invalidTarget, integrationAccessUnavailable
    public var errorDescription: String? {
        switch self {
        case .configuration: return "Check the agora.build server URLs and client registration in Settings > General."
        case .invalidTarget: return "This account cannot access the requested resource."
        case .integrationAccessUnavailable: return "Agora.Build did not grant Portal integration access for this phone and Station. You can return to Chats or Agents."
        case .unavailable: return "The agora.build account service is unavailable. Try again later."
        case .invalidResponse, .rejected: return "The account service returned an invalid or rejected sign-in."
        case .cancelledAfterSwitch: return "Your previous account was signed out. Sign in to continue."
        case .switchUnconfirmed: return "The account switch could not be confirmed. Sign in to continue."
        case .cancelled: return "Account sign-in was cancelled."
        case .signInRequired: return Self.signInAgain(mac: "Sign in to Agora.Build in Settings > Account to continue.")
        case .storage: return "Account credentials could not be saved securely. Sign in again after unlocking this device."
        case .changed: return "The account session changed while this operation was pending. Try again."
        case .busy: return "Finish the current account sign-in first."
        case .freshProofUnavailable: return "This needs a recent Agora.Build sign-in. Sign in again, then try again."
        }
    }

    /// What every phone page says once the Station or the Portal no longer takes the sign-in.
    static let signInAgain = "Sign in to Agora.Build again."

    /// That sentence for an error both apps show. The Mac keeps its own words.
    static func signInAgain(mac: String) -> String {
        #if os(iOS)
        signInAgain
        #else
        mac
        #endif
    }
}

public struct AccountOIDCConfiguration: Codable, Equatable, Sendable {
    public let issuer: String
    public let clientID: String
    public let resource: String
    public let requiredScope: String
    public let additionalScopes: [String]?

    public var apiScopes: [String] { [requiredScope] + (additionalScopes ?? []) }

    public init(issuer: String, clientID: String, resource: String, requiredScope: String, additionalScopes: [String] = []) throws {
        _ = try Self.endpoint(issuer)
        _ = try Self.endpoint(resource)
        let scopes = [requiredScope] + additionalScopes
        guard !clientID.isEmpty, clientID.utf8.count <= 128, !clientID.contains(where: { $0.isWhitespace }),
              scopes.count <= 8, Set(scopes).count == scopes.count,
              scopes.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 128 &&
                  $0.utf8.allSatisfy({ $0 == 0x21 || (0x23...0x5B).contains($0) || (0x5D...0x7E).contains($0) }) &&
                  !["openid", "profile", "offline_access"].contains($0) }) else { throw AccountLoginError.configuration }
        self.issuer = issuer; self.clientID = clientID; self.resource = resource; self.requiredScope = requiredScope
        self.additionalScopes = additionalScopes.isEmpty ? nil : additionalScopes
    }

    static func endpoint(_ value: String) throws -> URL {
        guard let url = URL(string: value), let host = url.host,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.scheme == "https" || url.scheme == "http" && (["127.0.0.1", "::1", "localhost"].contains(host) || host.hasSuffix(".localhost"))
        else { throw AccountLoginError.configuration }
        return url
    }

    public func permitsRelay(_ value: String) -> Bool {
        guard var relay = URLComponents(string: value), let api = URLComponents(string: resource) else { return false }
        if relay.scheme == "wss" { relay.scheme = "https" }
        if relay.scheme == "ws" { relay.scheme = "http" }
        return relay.user == nil && relay.password == nil && relay.host?.lowercased() == api.host?.lowercased() && relay.scheme == api.scheme
            && (relay.port ?? (relay.scheme == "https" ? 443 : 80)) == (api.port ?? (api.scheme == "https" ? 443 : 80))
    }

    public var mobileRedirectURI: String? {
        switch clientID {
        case "astation-ios": return "build.agora.astation.ios:/oauth/callback"
        case "astation-android": return "build.agora.astation.android:/oauth/callback"
        default: return nil
        }
    }

    func validateRedirect(_ value: String) throws {
        if let mobileRedirectURI {
            guard value == mobileRedirectURI else { throw AccountLoginError.configuration }
            return
        }
        guard let redirect = URLComponents(string: value), redirect.scheme == "http", redirect.host == "127.0.0.1",
              redirect.port != nil, redirect.path == "/callback", redirect.user == nil, redirect.password == nil,
              redirect.query == nil, redirect.fragment == nil else { throw AccountLoginError.configuration }
    }
}

public enum AccountAuthorizationMode: Sendable {
    case consent, fresh, selectAccount
}

public struct AccountLoginAttempt: Sendable {
    public let verifier: String
    public let challenge: String
    public let state: String
    public let nonce: String
    public init() throws {
        func random() throws -> String {
            var bytes = [UInt8](repeating: 0, count: 32)
            guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw AccountLoginError.unavailable }
            return AccountOIDCClient.encode(Data(bytes))
        }
        verifier = try random(); challenge = AccountOIDCClient.encode(Data(SHA256.hash(data: Data(verifier.utf8))))
        state = try random(); nonce = try random()
    }

    public func callbackCode(method: String, uri: String) throws -> String {
        guard method == "GET", uri.utf8.count <= 8192, uri.hasPrefix("/callback?"),
              let parts = URLComponents(string: "http://127.0.0.1" + uri), parts.path == "/callback",
              parts.fragment == nil, let items = parts.queryItems else { throw AccountLoginError.rejected }
        let states = items.filter { $0.name == "state" }
        let codes = items.filter { $0.name == "code" }
        guard states.count == 1, states[0].value == state else { throw AccountLoginError.rejected }
        let errors = items.filter { $0.name == "error" }
        if errors.count == 1, errors[0].value != nil, codes.isEmpty {
            let descriptions = items.filter { $0.name == "error_description" }
            guard descriptions.count <= 1 else { throw AccountLoginError.rejected }
            if errors[0].value == "access_denied",
               descriptions.first?.value == "The account was switched, then this sign-in was cancelled." {
                throw AccountLoginError.cancelledAfterSwitch
            }
            throw AccountLoginError.cancelled
        }
        guard codes.count == 1,
              let code = codes[0].value, !code.isEmpty, code.utf8.count <= 4096,
              !items.contains(where: { $0.name == "error" }) else { throw AccountLoginError.rejected }
        return code
    }

    public func mobileCallbackCode(url: URL, configuration: AccountOIDCConfiguration, selectingAccount: Bool = false) throws -> String {
        guard let expected = configuration.mobileRedirectURI, url.absoluteString.utf8.count <= 8192,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false), parts.fragment == nil,
              let queryStart = url.absoluteString.firstIndex(of: "?"),
              String(url.absoluteString[..<queryStart]) == expected,
              let query = parts.percentEncodedQuery else { throw AccountLoginError.rejected }
        if let items = parts.queryItems, items.filter({ $0.name == "error" }).map(\.value) == ["invalid_target"],
           items.filter({ $0.name == "state" }).map(\.value) == [state],
           !items.contains(where: { $0.name == "code" }) {
            let issuers = items.filter { $0.name == "iss" }
            guard issuers.isEmpty || (issuers.count == 1 && issuers[0].value == configuration.issuer) else {
                throw AccountLoginError.rejected
            }
            throw AccountLoginError.invalidTarget
        }
        if selectingAccount, let items = parts.queryItems {
            let issuers = items.filter { $0.name == "iss" }
            guard issuers.isEmpty || (issuers.count == 1 && issuers[0].value == configuration.issuer) else {
                throw AccountLoginError.rejected
            }
            let errors = items.filter { $0.name == "error" }
            guard errors.isEmpty || (errors.count == 1 && errors[0].value == "access_denied") else {
                throw AccountLoginError.rejected
            }
            if !errors.isEmpty, let description = items.first(where: { $0.name == "error_description" })?.value,
               description != "End-User aborted interaction" && description != "The account was switched, then this sign-in was cancelled." {
                throw AccountLoginError.rejected
            }
        }
        return try callbackCode(method: "GET", uri: "/callback?" + query)
    }
}

/// The name and picture from a verified ID token, for display only.
public struct AccountProfile: Codable, Equatable, Sendable {
    public let name: String?
    public let picture: String?

    init?(claims: [String: Any]) {
        let name = (claims["name"] as? String).flatMap { value in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty || trimmed.count > 200 ? nil : trimmed
        }
        let picture = (claims["picture"] as? String).flatMap { value in
            value.utf8.count <= 2048 && URL(string: value)?.scheme == "https" && URL(string: value)?.host?.isEmpty == false ? value : nil
        }
        guard name != nil || picture != nil else { return nil }
        self.name = name
        self.picture = picture
    }
}

public struct AccountLoginSession: Codable, Equatable, Sendable {
    public let configuration: AccountOIDCConfiguration
    public let subject: String
    public let accessToken: String
    public let refreshToken: String
    public let expiresAt: Date
    public let authenticatedAt: Int64?
    public var profile: AccountProfile? = nil

    func withRefreshToken(_ token: String) -> Self {
        Self(configuration: configuration, subject: subject, accessToken: accessToken, refreshToken: token,
             expiresAt: expiresAt, authenticatedAt: authenticatedAt, profile: profile)
    }

    public func removingAccessToken() -> Self {
        Self(configuration: configuration, subject: subject, accessToken: "", refreshToken: refreshToken,
             expiresAt: .distantPast, authenticatedAt: configuration.mobileRedirectURI == nil ? nil : authenticatedAt,
             profile: profile)
    }
}

public struct AccountSignInGrants: Sendable {
    public let portal: AccountLoginSession
    public let station: AccountLoginSession

    public init(portal: AccountLoginSession, station: AccountLoginSession) throws {
        try portal.configuration.validateStationGrant(station.configuration)
        guard portal.subject == station.subject, portal.refreshToken != station.refreshToken else {
            throw AccountLoginError.rejected
        }
        // Minting the Station token spent the refresh credential in the code response.
        self.portal = portal.withRefreshToken(station.refreshToken)
        self.station = station
    }
}

private extension AccountOIDCConfiguration {
    var exactAccessGrant: Bool {
        mobileRedirectURI != nil || Set(apiScopes) == ["agora:projects", "agora:certificates"] || apiScopes == ["astation.remote"]
    }

    func validateStationGrant(_ station: Self) throws {
        func isOrigin(_ value: String) -> Bool {
            guard let url = URLComponents(string: value), url.host?.isEmpty == false,
                  url.percentEncodedPath.isEmpty else { return false }
            return url.port.map { (1...65535).contains($0) } ?? true
        }
        let portalScopes = mobileRedirectURI == nil ? ["agora:projects", "agora:certificates"]
            : ["integrations:read", "integrations:approve", "agora:projects", "agora:certificates"]
        guard issuer == station.issuer, clientID == station.clientID,
              Set(apiScopes) == Set(portalScopes), station.apiScopes == ["astation.remote"],
              isOrigin(resource), isOrigin(station.resource), !permitsRelay(station.resource)
        else { throw AccountLoginError.configuration }
    }
}

extension AccountOIDCConfiguration {
    /// A phone's one Portal grant: its integrations, and Agora projects and certificates as the Mac reads them.
    static func phonePortal(issuer: String, clientID: String, resource: String) throws -> Self {
        try Self(issuer: issuer, clientID: clientID, resource: resource, requiredScope: "integrations:read",
                 additionalScopes: ["integrations:approve", "agora:projects", "agora:certificates"])
    }
}

public protocol AccountOIDCHTTP: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, Int)
    /// Sends a request that spends a one-use credential. Throws `AccountRequestNotSent` only when the
    /// request certainly never reached the server; any other failure may have spent it.
    func sendSpending(_ request: URLRequest) async throws -> (Data, Int)
}

public extension AccountOIDCHTTP {
    func sendSpending(_ request: URLRequest) async throws -> (Data, Int) { try await send(request) }
}

public struct AccountRequestNotSent: Error, Equatable, Sendable {
    public init() {}
}

/// A refresh that failed before its one-use credential could reach Auth. The credential is still good.
private struct AccountRefreshUnspent: Error {
    let error: Error
}

private final class AccountNoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

/// Records when each of a task's transactions started sending its request.
private final class AccountTransmissionProbe: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var starts: [Date?]?

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        lock.withLock { starts = metrics.transactionMetrics.map(\.requestStartDate) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }

    /// Metrics can arrive just after the task's error; without them the outcome stays unknown.
    func requestStarts() async -> [Date?]? {
        for _ in 0..<20 {
            if let value = lock.withLock({ starts }) { return value }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return nil
    }
}

public final class AccountURLSessionHTTP: AccountOIDCHTTP, @unchecked Sendable {
    private let session: URLSession
    private let maximumResponseBytes: Int

    public convenience init() {
        self.init(maximumResponseBytes: 65_536)
    }

    public convenience init(maximumResponseBytes: Int) {
        self.init(configuration: .ephemeral, maximumResponseBytes: maximumResponseBytes)
    }

    init(configuration: URLSessionConfiguration, maximumResponseBytes: Int = 65_536) {
        precondition((1...262_144).contains(maximumResponseBytes))
        self.maximumResponseBytes = maximumResponseBytes
        let config = configuration
        config.httpShouldSetCookies = false; config.httpCookieStorage = nil; config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 10; config.timeoutIntervalForResource = 20
        session = URLSession(configuration: config, delegate: AccountNoRedirect(), delegateQueue: nil)
    }
    public func send(_ request: URLRequest) async throws -> (Data, Int) {
        do { return try await transfer(request) }
        catch let error as AccountLoginError { throw error }
        catch { throw AccountLoginError.unavailable }
    }

    public func sendSpending(_ request: URLRequest) async throws -> (Data, Int) {
        let probe = AccountTransmissionProbe()
        do { return try await transfer(request, delegate: probe) }
        catch let error as AccountLoginError { throw error }
        catch let error as URLError {
            if Self.neverSent(error.code, requestStarts: await probe.requestStarts()) { throw AccountRequestNotSent() }
            throw AccountLoginError.unavailable
        }
        catch { throw AccountLoginError.unavailable }
    }

    /// The code alone can't tell: losing the network path also fails a request already written. So URLSession's
    /// own record must also show that no transaction started sending (an empty record: none began). Timeouts and
    /// dropped connections stay ambiguous.
    static func neverSent(_ code: URLError.Code, requestStarts: [Date?]?) -> Bool {
        guard connectionFailures.contains(code), let requestStarts else { return false }
        return requestStarts.allSatisfy { $0 == nil }
    }

    private static let connectionFailures: Set<URLError.Code> = [.notConnectedToInternet, .cannotFindHost, .dnsLookupFailed,
        .cannotConnectToHost, .internationalRoamingOff, .callIsActive, .dataNotAllowed, .serverCertificateUntrusted,
        .serverCertificateHasBadDate, .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot,
        .appTransportSecurityRequiresSecureConnection]

    private func transfer(_ request: URLRequest, delegate: URLSessionTaskDelegate? = nil) async throws -> (Data, Int) {
        let (bytes, response) = try await session.bytes(for: request, delegate: delegate)
        guard let response = response as? HTTPURLResponse, response.expectedContentLength <= maximumResponseBytes else { throw AccountLoginError.invalidResponse }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maximumResponseBytes else { throw AccountLoginError.invalidResponse }
            data.append(byte)
        }
        return (data, response.statusCode)
    }
}

public actor AccountOIDCClient {
    public let configuration: AccountOIDCConfiguration
    private let http: AccountOIDCHTTP
    private let now: @Sendable () -> Date
    private struct Discovery: Decodable {
        let issuer: String
        let authorization_endpoint: String
        let token_endpoint: String
        let jwks_uri: String
    }
    private var discoveryCache: (Discovery, Date)?
    private var keyCache: ([String: P256.Signing.PublicKey], Date)?
    private var keyAttempt: Date?

    public init(configuration: AccountOIDCConfiguration, http: AccountOIDCHTTP = AccountURLSessionHTTP(), now: @escaping @Sendable () -> Date = { Date() }) {
        self.configuration = configuration; self.http = http; self.now = now
    }

    private func object(_ data: Data) throws -> [String: Any] {
        guard data.count <= 65536, let text = String(data: data, encoding: .utf8),
              let value = try JSONSerialization.jsonObject(with: Data(canonicalJson(json: text).utf8)) as? [String: Any]
        else { throw AccountLoginError.invalidResponse }
        return value
    }

    private func endpoint(_ value: String) throws -> URL {
        let endpoint = try AccountOIDCConfiguration.endpoint(value)
        let issuer = try AccountOIDCConfiguration.endpoint(configuration.issuer)
        guard endpoint.scheme == issuer.scheme, endpoint.host == issuer.host,
              endpoint.port == issuer.port else { throw AccountLoginError.invalidResponse }
        return endpoint
    }

    private func discovery(maximumAge: TimeInterval = 60) async throws -> Discovery {
        if let (value, at) = discoveryCache, now().timeIntervalSince(at) >= 0, now().timeIntervalSince(at) < maximumAge { return value }
        let url = configuration.issuer.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/.well-known/openid-configuration"
        let (data, status) = try await http.send(URLRequest(url: try endpoint(url)))
        guard status == 200 else { throw AccountLoginError.unavailable }
        _ = try object(data)
        let metadata = try JSONDecoder().decode(Discovery.self, from: data)
        guard metadata.issuer == configuration.issuer else { throw AccountLoginError.invalidResponse }
        _ = try endpoint(metadata.authorization_endpoint); _ = try endpoint(metadata.token_endpoint); _ = try endpoint(metadata.jwks_uri)
        discoveryCache = (metadata, now())
        return metadata
    }

    public func authorizationURL(attempt: AccountLoginAttempt, redirectURI: String, fresh: Bool = false) async throws -> URL {
        try await authorizationURL(attempt: attempt, redirectURI: redirectURI, mode: fresh ? .fresh : .consent)
    }

    public func authorizationURL(attempt: AccountLoginAttempt, redirectURI: String, mode: AccountAuthorizationMode,
                                 station: AccountOIDCConfiguration? = nil) async throws -> URL {
        try configuration.validateRedirect(redirectURI)
        if let station { try configuration.validateStationGrant(station) }
        let metadata = try await discovery()
        var parts = URLComponents(url: try endpoint(metadata.authorization_endpoint), resolvingAgainstBaseURL: false)!
        parts.queryItems = [URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: configuration.clientID), URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "scope", value: (["openid", "profile", "offline_access"] + configuration.apiScopes + (station?.apiScopes ?? [])).joined(separator: " ")),
            URLQueryItem(name: "resource", value: configuration.resource),
            URLQueryItem(name: "state", value: attempt.state), URLQueryItem(name: "nonce", value: attempt.nonce),
            URLQueryItem(name: "code_challenge", value: attempt.challenge), URLQueryItem(name: "code_challenge_method", value: "S256")]
        if let station { parts.queryItems?.append(URLQueryItem(name: "resource", value: station.resource)) }
        // The issuer drops offline_access unless consent is present, including during account selection.
        let prompt = mode == .selectAccount ? "select_account consent" : "consent"
        parts.queryItems?.append(URLQueryItem(name: "prompt", value: prompt))
        if mode == .fresh { parts.queryItems?.append(URLQueryItem(name: "max_age", value: "0")) }
        guard let url = parts.url else { throw AccountLoginError.configuration }
        return url
    }

    /// A spending request posts to the endpoint prepared before the spend, so nothing between them needs the network.
    private func token(_ fields: [String: String], retryUnspentTarget: Bool = false, spendingAt prepared: URL? = nil) async throws -> [String: Any] {
        let url: URL
        if let prepared { url = prepared } else { url = try endpoint(try await discovery().token_endpoint) }
        var request = URLRequest(url: url); request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var form = URLComponents(); form.queryItems = fields.sorted(by: { $0.key < $1.key }).map { URLQueryItem(name: $0.key, value: $0.value) }
        request.httpBody = form.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B").data(using: .utf8)
        func post() async throws -> (Data, Int) {
            guard prepared != nil else { return try await http.send(request) }
            do { return try await http.sendSpending(request) }
            catch is AccountRequestNotSent { throw AccountRefreshUnspent(error: AccountLoginError.unavailable) }
        }
        var (data, status) = try await post()
        // Auth checks the target before spending a refresh token. A server error or lost reply is ambiguous.
        if retryUnspentTarget, status == 400,
           (try? object(data)["error"] as? String) == "invalid_target" {
            try Task.checkCancellation()
            (data, status) = try await post()
        }
        guard status == 200 else {
            if status == 400, let error = try? object(data)["error"] as? String {
                if error == "invalid_grant" { throw AccountLoginError.signInRequired }
                if error == "invalid_target" { throw AccountLoginError.invalidTarget }
            }
            throw status >= 500 ? AccountLoginError.unavailable : AccountLoginError.rejected
        }
        return try object(data)
    }

    private func redeem(code: String, attempt: AccountLoginAttempt, redirectURI: String) async throws -> (result: [String: Any], id: [String: Any], subject: String) {
        try configuration.validateRedirect(redirectURI)
        let result = try await token(["grant_type": "authorization_code", "client_id": configuration.clientID,
            "code": code, "code_verifier": attempt.verifier, "redirect_uri": redirectURI, "resource": configuration.resource])
        guard let idToken = result["id_token"] as? String else { throw AccountLoginError.invalidResponse }
        let id = try await claims(idToken, type: "JWT", audience: configuration.clientID)
        guard id["nonce"] as? String == attempt.nonce, let subject = id["sub"] as? String else { throw AccountLoginError.rejected }
        return (result, id, subject)
    }

    public func exchange(code: String, attempt: AccountLoginAttempt, redirectURI: String) async throws -> AccountLoginSession {
        let (result, id, subject) = try await redeem(code: code, attempt: attempt, redirectURI: redirectURI)
        var login = try await session(result, for: configuration, expectedSubject: subject, oldRefresh: nil)
        login.profile = AccountProfile(claims: id)
        if configuration.mobileRedirectURI != nil {
            guard let authenticatedAt = integer(id["auth_time"]), login.authenticatedAt == authenticatedAt else { throw AccountLoginError.rejected }
        }
        return login
    }

    public func exchangeAccountGrants(code: String, attempt: AccountLoginAttempt, redirectURI: String,
                                      station: AccountOIDCConfiguration) async throws -> AccountSignInGrants {
        try configuration.validateStationGrant(station)
        let portal = try await exchange(code: code, attempt: attempt, redirectURI: redirectURI)
        let relay: AccountLoginSession
        do { relay = try await refresh(portal, for: station, retryUnspentTarget: true) }
        catch let unspent as AccountRefreshUnspent { throw unspent.error }
        return try AccountSignInGrants(portal: portal, station: relay)
    }

    public func refresh(_ old: AccountLoginSession) async throws -> AccountLoginSession {
        guard old.configuration == configuration else { throw AccountLoginError.changed }
        do { return try await refresh(old, for: configuration) }
        catch let unspent as AccountRefreshUnspent { throw unspent.error }
    }

    fileprivate struct SpendPreparation {
        let tokenEndpoint: URL
        let keys: [String: P256.Signing.PublicKey]
    }

    /// The token request spends the refresh credential. Load what sending it and checking its reply need first, so
    /// a failure before it leaves the credential unspent. The reply is checked against these keys however long the
    /// request takes; only a key Auth rotated in meanwhile needs a fetch after the spend.
    fileprivate func prepareToSpend() async throws -> SpendPreparation {
        let tokenEndpoint = try endpoint(try await discovery(maximumAge: 30).token_endpoint)
        if let (keys, at) = keyCache, now().timeIntervalSince(at) >= 0, now().timeIntervalSince(at) < 30 {
            return SpendPreparation(tokenEndpoint: tokenEndpoint, keys: keys)
        }
        // Not an unknown-key recovery: a key rotated during the refresh may still be fetched at once.
        return SpendPreparation(tokenEndpoint: tokenEndpoint, keys: try await loadKeys(recordingAttempt: false))
    }

    /// A caller that marks the token pending prepares first and passes the preparation, so nothing is fetched while
    /// the token is marked.
    fileprivate func refresh(_ old: AccountLoginSession, for resource: AccountOIDCConfiguration,
                             retryUnspentTarget: Bool = false, prepared given: SpendPreparation? = nil) async throws -> AccountLoginSession {
        if resource != configuration { try configuration.validateStationGrant(resource) }
        let prepared: SpendPreparation
        if let given { prepared = given } else {
            do { prepared = try await prepareToSpend() } catch { throw AccountRefreshUnspent(error: error) }
        }
        let keys = prepared.keys
        let result = try await token(["grant_type": "refresh_token", "client_id": configuration.clientID,
            "refresh_token": old.refreshToken, "resource": resource.resource], retryUnspentTarget: retryUnspentTarget, spendingAt: prepared.tokenEndpoint)
        var profile = old.profile
        if let idToken = result["id_token"] as? String {
            let id = try await claims(idToken, type: "JWT", audience: configuration.clientID, keys: keys)
            guard id["sub"] as? String == old.subject else { throw AccountLoginError.changed }
            if let authenticatedAt = old.authenticatedAt {
                guard integer(id["auth_time"]) == authenticatedAt else { throw AccountLoginError.rejected }
            }
            profile = AccountProfile(claims: id) ?? profile
        }
        var next = try await session(result, for: resource, expectedSubject: old.subject, oldRefresh: old.refreshToken, keys: keys)
        next.profile = profile
        if let authenticatedAt = old.authenticatedAt {
            guard next.authenticatedAt == authenticatedAt else { throw AccountLoginError.rejected }
        }
        return next
    }

    private func session(_ result: [String: Any], for resource: AccountOIDCConfiguration, expectedSubject: String, oldRefresh: String?,
                         keys: [String: P256.Signing.PublicKey]? = nil) async throws -> AccountLoginSession {
        guard (result["token_type"] as? String)?.lowercased() == "bearer",
              let access = result["access_token"] as? String, let refresh = result["refresh_token"] as? String,
              !refresh.isEmpty, refresh.utf8.count <= 16384, refresh != oldRefresh else { throw AccountLoginError.invalidResponse }
        let value = try await claims(access, type: "at+jwt", audience: resource.resource, singleAudience: resource.exactAccessGrant, keys: keys)
        guard value["sub"] as? String == expectedSubject,
              value["client_id"] as? String == resource.clientID,
              let scopes = value["scope"] as? String,
              let exp = integer(value["exp"]) else { throw AccountLoginError.rejected }
        let apiScopes = Set(scopes.split(separator: " ").map(String.init)).subtracting(["openid", "profile", "offline_access"])
        let required = Set(resource.apiScopes)
        guard required.isSubset(of: apiScopes), !resource.exactAccessGrant || apiScopes == required else { throw AccountLoginError.rejected }
        if resource.mobileRedirectURI != nil, integer(value["auth_time"]) == nil { throw AccountLoginError.rejected }
        return AccountLoginSession(configuration: resource, subject: expectedSubject, accessToken: access,
            refreshToken: refresh, expiresAt: Date(timeIntervalSince1970: Double(exp)), authenticatedAt: integer(value["auth_time"]))
    }

    private func claims(_ token: String, type: String, audience: String, singleAudience: Bool = false,
                        keys: [String: P256.Signing.PublicKey]? = nil) async throws -> [String: Any] {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard token.utf8.count <= 16384, parts.count == 3 else { throw AccountLoginError.rejected }
        let header = try object(Self.decode(String(parts[0])))
        let validType = type == "JWT" ? header["typ"] == nil || header["typ"] as? String == "JWT" : header["typ"] as? String == type
        guard header["alg"] as? String == "ES256", validType,
              header["crit"] == nil, let kid = header["kid"] as? String, !kid.isEmpty, kid.utf8.count <= 128 else { throw AccountLoginError.rejected }
        let payload = try object(Self.decode(String(parts[1])))
        let audiences = (payload["aud"] as? [String]) ?? (payload["aud"] as? String).map { [$0] } ?? []
        if singleAudience, audiences != [audience] { throw AccountLoginError.rejected }
        if type == "JWT", audiences.count > 1 || payload["azp"] != nil {
            guard payload["azp"] as? String == configuration.clientID else { throw AccountLoginError.rejected }
        }
        guard payload["iss"] as? String == configuration.issuer, audiences.contains(audience),
              let subject = payload["sub"] as? String, subject.hasPrefix("ab"), subject.utf8.count == 28,
              subject.dropFirst(2).utf8.allSatisfy({ "0123456789ABCDEFGHJKMNPQRSTVWXYZ".utf8.contains($0) }),
              let exp = integer(payload["exp"]), let iat = integer(payload["iat"]), iat >= 0,
              Double(exp) > now().timeIntervalSince1970, Double(iat) <= now().timeIntervalSince1970 + 30,
              exp > iat, exp - iat <= (type == "at+jwt" ? 900 : 3600) else { throw AccountLoginError.rejected }
        if let nbf = payload["nbf"] { guard let nbf = integer(nbf), Double(nbf) <= now().timeIntervalSince1970 else { throw AccountLoginError.rejected } }
        if let auth = payload["auth_time"] { guard let auth = integer(auth), auth >= 0, auth <= iat + 30 else { throw AccountLoginError.rejected } }
        let key: P256.Signing.PublicKey
        if let prepared = keys?[kid] { key = prepared } else { key = try await signingKey(kid) }
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: Self.decode(String(parts[2])))
        guard key.isValidSignature(signature, for: Data("\(parts[0]).\(parts[1])".utf8)) else { throw AccountLoginError.rejected }
        return payload
    }

    private func signingKey(_ kid: String) async throws -> P256.Signing.PublicKey {
        let fresh = keyCache.map { now().timeIntervalSince($0.1) >= 0 && now().timeIntervalSince($0.1) < 60 } ?? false
        if fresh, let key = keyCache?.0[kid] { return key }
        if let attempted = keyAttempt, now().timeIntervalSince(attempted) < 5 { throw fresh ? AccountLoginError.rejected : AccountLoginError.unavailable }
        guard let key = try await loadKeys()[kid] else { throw AccountLoginError.rejected }
        return key
    }

    private func loadKeys(recordingAttempt: Bool = true) async throws -> [String: P256.Signing.PublicKey] {
        if recordingAttempt { keyAttempt = now() }
        let metadata = try await discovery()
        let (data, status) = try await http.send(URLRequest(url: try endpoint(metadata.jwks_uri)))
        guard status == 200, let values = try object(data)["keys"] as? [[String: Any]], !values.isEmpty, values.count <= 64 else { throw AccountLoginError.unavailable }
        var keys: [String: P256.Signing.PublicKey] = [:]
        for value in values {
            guard value["kty"] as? String == "EC", value["crv"] as? String == "P-256" else { continue }
            if let alg = value["alg"] as? String, alg != "ES256" { continue }
            if let use = value["use"] as? String, use != "sig" { continue }
            if let ops = value["key_ops"] as? [String], !ops.contains("verify") { continue }
            guard let id = value["kid"] as? String, !id.isEmpty, id.utf8.count <= 128, keys[id] == nil,
                  let x = value["x"] as? String, let y = value["y"] as? String else { throw AccountLoginError.invalidResponse }
            let dx = try Self.decode(x), dy = try Self.decode(y)
            guard dx.count == 32, dy.count == 32 else { throw AccountLoginError.invalidResponse }
            keys[id] = try P256.Signing.PublicKey(x963Representation: Data([4]) + dx + dy)
        }
        guard !keys.isEmpty else { throw AccountLoginError.unavailable }
        keyCache = (keys, now())
        return keys
    }

    private func integer(_ value: Any?) -> Int64? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              n.doubleValue.isFinite, n.doubleValue >= 0, n.doubleValue <= 9_007_199_254_740_991,
              n.doubleValue.rounded(.towardZero) == n.doubleValue else { return nil }
        return n.int64Value
    }
    static func encode(_ data: Data) -> String { data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") }
    static func decode(_ string: String) throws -> Data {
        let padded = string.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/") + String(repeating: "=", count: (4 - string.count % 4) % 4)
        guard let bytes = Data(base64Encoded: padded), encode(bytes) == string else { throw AccountLoginError.rejected }
        return bytes
    }
}

public struct AccountSessionRecord: Codable, Sendable {
    public let session: AccountLoginSession
    public var refreshPending: Bool
    public let station: AccountOIDCConfiguration?
    public init(session: AccountLoginSession, refreshPending: Bool = false, station: AccountOIDCConfiguration? = nil) {
        self.session = session
        self.refreshPending = refreshPending
        self.station = station
    }

    public func removingAccessToken() -> Self {
        Self(session: session.removingAccessToken(), refreshPending: refreshPending, station: station)
    }
}

public protocol AccountSessionStorage: Sendable {
    func read() throws -> AccountSessionRecord?
    func write(_ record: AccountSessionRecord?) throws
    func replace(_ previous: AccountSessionRecord, with next: AccountSessionRecord?) throws
}

public extension AccountSessionStorage {
    func replace(_ previous: AccountSessionRecord, with next: AccountSessionRecord?) throws {
        guard let saved = try read(), saved.matchesCredential(previous) else { throw AccountLoginError.changed }
        try write(next)
    }
}

public extension AccountSessionRecord {
    func matchesCredential(_ other: Self) -> Bool {
        session.configuration == other.session.configuration && session.subject == other.session.subject &&
            session.refreshToken == other.session.refreshToken && station == other.station && refreshPending == other.refreshPending
    }
}

/// A phone sign-in saved with other Portal permissions than this build asks for reads as having no Portal grant, so
/// the phone asks for the Portal again. Its refresh credential still serves the Station.
private struct PhoneGrantStorage: AccountSessionStorage {
    let portal: AccountOIDCConfiguration
    let station: AccountOIDCConfiguration
    let storage: AccountSessionStorage

    func read() throws -> AccountSessionRecord? {
        guard let record = try storage.read() else { return nil }
        let saved = record.session
        if saved.configuration == portal || saved.configuration == station { return record }
        guard record.station == station else { return nil }
        let session = AccountLoginSession(configuration: station, subject: saved.subject, accessToken: "",
            refreshToken: saved.refreshToken, expiresAt: .distantPast, authenticatedAt: saved.authenticatedAt,
            profile: saved.profile)
        return AccountSessionRecord(session: session, refreshPending: record.refreshPending)
    }

    func write(_ record: AccountSessionRecord?) throws { try storage.write(record) }
}

/// Persist the one-use refresh intent before network I/O. A lost reply never
/// causes a second use of a rotated token, including after a process restart.
public actor AccountTokenProvider {
    private let storage: AccountSessionStorage
    private let client: AccountOIDCClient
    private let configuration: AccountOIDCConfiguration
    private let standaloneStation: AccountOIDCConfiguration?
    private let now: @Sendable () -> Date
    private var generation = UUID()
    private var login: UUID?
    private var refresh: (resource: AccountOIDCConfiguration, task: Task<String, Error>)?
    private var uncertain = false
    private var liveSession: AccountLoginSession?

    public init(configuration: AccountOIDCConfiguration, client: AccountOIDCClient, storage: AccountSessionStorage, now: @escaping @Sendable () -> Date = { Date() }) {
        self.configuration = configuration; self.client = client; self.storage = storage; self.now = now
        standaloneStation = nil
    }

    // A phone may already have a Station-only sign-in in this storage slot.
    // Both grant shapes use the same rotation lock and durable pending marker.
    init(phonePortal: AccountOIDCConfiguration, station: AccountOIDCConfiguration, client: AccountOIDCClient,
         storage: AccountSessionStorage, now: @escaping @Sendable () -> Date = { Date() }) throws {
        guard phonePortal.mobileRedirectURI != nil, client.configuration == phonePortal else { throw AccountLoginError.configuration }
        try phonePortal.validateStationGrant(station)
        configuration = phonePortal; standaloneStation = station
        self.client = client; self.now = now
        self.storage = PhoneGrantStorage(portal: phonePortal, station: station, storage: storage)
    }
    private var liveStation: AccountLoginSession?

    public func current(for resource: AccountOIDCConfiguration? = nil) throws -> AccountSessionRecord? {
        guard let record = try storage.read() else { return nil }
        let stored = record.session.configuration
        guard (stored == configuration && (standaloneStation == nil || record.station == nil || record.station == standaloneStation))
                || (stored == standaloneStation && record.station == nil) else { throw AccountLoginError.changed }
        let target = resource ?? stored
        let primary = target == stored
        guard primary || record.station == target else { return nil }
        if !record.refreshPending, let cached = primary ? liveSession : liveStation,
           cached.configuration == target, cached.subject == record.session.subject, cached.refreshToken == record.session.refreshToken {
            return AccountSessionRecord(session: cached, station: record.station)
        }
        if primary { return record }
        let session = AccountLoginSession(configuration: target, subject: record.session.subject, accessToken: "",
            refreshToken: record.session.refreshToken, expiresAt: .distantPast, authenticatedAt: record.session.authenticatedAt,
            profile: record.session.profile)
        return AccountSessionRecord(session: session, refreshPending: record.refreshPending, station: record.station)
    }

    public func beginLogin() throws -> UUID {
        guard login == nil else { throw AccountLoginError.busy }
        generation = UUID(); refresh?.task.cancel(); refresh = nil; login = generation
        liveSession = nil; liveStation = nil
        return generation
    }

    public func beginAccountSelection() async throws -> UUID {
        let epoch = generation
        while let refresh {
            // A refresh may have already spent the credential the chooser would need to restore.
            _ = try? await refresh.task.value
            guard generation == epoch else { throw AccountLoginError.changed }
        }
        return try beginLogin()
    }

    public func finishLogin(_ session: AccountLoginSession, attempt: UUID) throws {
        try saveLogin(session, station: nil, attempt: attempt)
    }

    private func saveLogin(_ session: AccountLoginSession, station: AccountLoginSession?, attempt: UUID) throws {
        guard generation == attempt, login == attempt,
              session.configuration == configuration || (session.configuration == standaloneStation && station == nil),
              standaloneStation == nil || station == nil || station?.configuration == standaloneStation else { throw AccountLoginError.changed }
        do { try storage.write(AccountSessionRecord(session: session, station: station?.configuration)) }
        catch { uncertain = true; login = nil; throw AccountLoginError.storage }
        liveSession = session; liveStation = station; uncertain = false; login = nil
    }

    public func install(_ grants: AccountSignInGrants) throws {
        try saveLogin(grants.portal, station: grants.station, attempt: beginLogin())
    }

    func finishLogin(_ grants: AccountSignInGrants, attempt: UUID) throws {
        try saveLogin(grants.portal, station: grants.station, attempt: attempt)
    }

    public func cancelLogin(_ attempt: UUID) { if login == attempt { login = nil } }

    /// Keep the old credential only in memory while the browser may revoke its grant.
    public func takeLoginForSelection(_ attempt: UUID) throws -> AccountSessionRecord? {
        guard login == attempt else { throw AccountLoginError.changed }
        guard let previous = try current() else { return nil }
        try storage.replace(previous, with: nil)
        return previous.refreshPending || uncertain ? nil : previous
    }

    public func cancelSelection(_ attempt: UUID, restoring previous: AccountSessionRecord) throws {
        guard login == attempt, previous.session.configuration == configuration || previous.session.configuration == standaloneStation,
              try storage.read() == nil else { throw AccountLoginError.changed }
        try storage.write(previous)
        login = nil
    }
    public func signOut() throws {
        generation = UUID(); login = nil; refresh?.task.cancel(); refresh = nil; liveSession = nil; liveStation = nil
        do { try storage.write(nil); uncertain = false }
        catch { uncertain = true; throw AccountLoginError.storage }
    }
    public func validToken(for resource: AccountOIDCConfiguration? = nil) async throws -> String {
        try await validToken(for: resource ?? configuration, rejectedToken: nil)
    }

    /// Explicit renewal shares the same rotation and crash-safety gates as API retries.
    public func renewToken(for resource: AccountOIDCConfiguration? = nil) async throws -> String {
        let target = resource ?? configuration
        let token = try current(for: target)?.session.accessToken
        return try await validToken(for: target, rejectedToken: token)
    }

    /// Retry a rejected access token once, sharing rotation with concurrent callers.
    /// A sign-out or new login fences both the retry and its eventual response.
    public func performAuthorized<Value: Sendable>(
        _ operation: @Sendable (String) async throws -> Value,
        unauthorized: @Sendable (Error) -> Bool, for resource: AccountOIDCConfiguration? = nil
    ) async throws -> Value {
        try Task.checkCancellation()
        let epoch = generation
        let token = try await validToken(for: resource)
        try Task.checkCancellation()
        guard generation == epoch else { throw AccountLoginError.changed }
        do {
            let value = try await operation(token)
            try Task.checkCancellation()
            guard generation == epoch else { throw AccountLoginError.changed }
            return value
        } catch {
            try Task.checkCancellation()
            guard generation == epoch else { throw AccountLoginError.changed }
            guard unauthorized(error) else { throw error }
        }
        let replacement = try await validToken(for: resource ?? configuration, rejectedToken: token)
        try Task.checkCancellation()
        guard generation == epoch else { throw AccountLoginError.changed }
        let value = try await operation(replacement)
        try Task.checkCancellation()
        guard generation == epoch else { throw AccountLoginError.changed }
        return value
    }

    private func validToken(for resource: AccountOIDCConfiguration, rejectedToken: String?) async throws -> String {
        let epoch = generation
        while let refresh {
            let result = await refresh.task.result
            guard generation == epoch else { throw AccountLoginError.changed }
            if refresh.resource == resource { return try result.get() }
            // A rotation for the other audience has persisted its replacement. Read it before the next request.
        }
        guard !uncertain else { throw AccountLoginError.storage }
        guard login == nil else { throw AccountLoginError.busy }
        guard let record = try current(for: resource), !record.refreshPending else { throw AccountLoginError.signInRequired }
        if !record.session.accessToken.isEmpty, record.session.accessToken != rejectedToken,
           record.session.expiresAt.timeIntervalSince(now()) > 60 { return record.session.accessToken }
        let task = Task {
            defer { if generation == epoch { refresh = nil } }
            return try await rotate(record.session, epoch: epoch)
        }
        refresh = (resource, task)
        let token = try await task.value
        guard generation == epoch else { throw AccountLoginError.changed }
        return token
    }

    private func rotate(_ session: AccountLoginSession, epoch: UUID) async throws -> String {
        guard generation == epoch, let previous = try current(), !previous.refreshPending,
              previous.session.refreshToken == session.refreshToken else { throw AccountLoginError.changed }
        let prepared = try await client.prepareToSpend()
        guard generation == epoch else { throw AccountLoginError.changed }
        var pending = previous
        pending.refreshPending = true
        do { try storage.replace(previous, with: pending) }
        catch AccountLoginError.changed { throw AccountLoginError.changed }
        catch { uncertain = true; throw AccountLoginError.storage }

        let next: AccountLoginSession
        do { next = try await client.refresh(session, for: session.configuration, prepared: prepared) }
        catch AccountLoginError.invalidTarget where previous.station == session.configuration {
            guard generation == epoch else { throw AccountLoginError.changed }
            // Auth refuses a removed Station before spending the credential. Portal remains authorized.
            try storage.replace(pending, with: AccountSessionRecord(session: previous.session))
            liveStation = nil
            throw AccountLoginError.invalidTarget
        }
        catch AccountLoginError.signInRequired {
            guard generation == epoch else { throw AccountLoginError.changed }
            liveSession = nil; liveStation = nil
            try storage.replace(pending, with: nil)
            throw AccountLoginError.signInRequired
        }
        catch let unspent as AccountRefreshUnspent {
            guard generation == epoch else { throw AccountLoginError.changed }
            try storage.replace(pending, with: previous)
            throw unspent.error
        }
        guard generation == epoch, login == nil else { throw AccountLoginError.changed }
        let isPrimary = next.configuration == previous.session.configuration
        let primary = isPrimary ? next : previous.session.withRefreshToken(next.refreshToken)
        do { try storage.replace(pending, with: AccountSessionRecord(session: primary, station: previous.station)) }
        catch AccountLoginError.changed { throw AccountLoginError.changed }
        catch {
            liveSession = nil; liveStation = nil; uncertain = true
            try? storage.replace(pending, with: nil)
            throw AccountLoginError.storage
        }
        liveSession = primary
        if !isPrimary { liveStation = next }
        else if liveStation?.refreshToken == session.refreshToken { liveStation = liveStation?.withRefreshToken(next.refreshToken) }
        else { liveStation = nil }
        return next.accessToken
    }
}
