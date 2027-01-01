import AppKit
import AstationRemote
import CryptoKit
import Foundation
import LocalAuthentication
import NIO
import NIOHTTP1
import Security

struct AccountKeychainStorage: AccountSessionStorage {
    private let bytes: AccountKeychainDataStorage
    private let lockURL: URL
    init(service: String = "build.agora.astation.oidc-account-v1", whileLocked: Bool = false) {
        bytes = AccountKeychainDataStorage(service: service, account: "account-session", whileLocked: whileLocked)
        let key = SHA256.hash(data: Data(service.utf8)).map { String(format: "%02x", $0) }.joined()
        lockURL = FileManager.default.temporaryDirectory.appendingPathComponent("astation-account-" + key + ".lock")
    }

    // The two consumers use one actor in the app. Fence simultaneous Keychain users in another process too.
    private func locked<T>(_ operation: () throws -> T) throws -> T {
        let fd = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw AccountLoginError.storage }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw AccountLoginError.storage }
        return try operation()
    }

    func read() throws -> AccountSessionRecord? { try locked { try readRecord() } }

    private func readRecord() throws -> AccountSessionRecord? {
        guard let data = try bytes.read() else { return nil }
        guard let record = try? PropertyListDecoder().decode(AccountSessionRecord.self, from: data) else { throw AccountLoginError.storage }
        let stored = record.removingAccessToken()
        if record.session != stored.session { try writeRecord(stored) }
        return stored
    }

    private func writeRecord(_ record: AccountSessionRecord?) throws {
        try bytes.write(record.map { try PropertyListEncoder().encode($0.removingAccessToken()) })
    }

    func write(_ record: AccountSessionRecord?) throws { try locked { try writeRecord(record) } }

    func replace(_ previous: AccountSessionRecord, with next: AccountSessionRecord?) throws {
        try locked {
            guard let saved = try readRecord(), saved.matchesCredential(previous) else { throw AccountLoginError.changed }
            try writeRecord(next)
        }
    }
}

protocol AccountDataStorage {
    func read() throws -> Data?
    func write(_ data: Data?) throws
}

struct AccountKeychainDataStorage: AccountDataStorage {
    let service: String
    let account: String
    /// Readable with this Mac's screen locked too: the sign-ins that an automatic unlock of a host needs.
    var whileLocked = false
    private var accessible: CFString {
        whileLocked ? kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly : kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    }
    private var query: [String: Any] {
        let context = LAContext(); context.interactionNotAllowed = true
        return [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account, kSecUseDataProtectionKeychain as String: true,
            kSecUseAuthenticationContext as String: context]
    }
    func read() throws -> Data? {
        var request = query; request[kSecReturnData as String] = true; request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw AccountLoginError.storage }
        return data
    }
    func write(_ data: Data?) throws {
        guard let data else {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw AccountLoginError.storage }
            return
        }
        let attributes: [String: Any] = [kSecValueData as String: data, kSecAttrAccessible as String: accessible]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var item = query; item.removeValue(forKey: kSecUseAuthenticationContext as String)
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = accessible
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw AccountLoginError.storage }
        } else if status != errSecSuccess { throw AccountLoginError.storage }
    }
}

enum SsoError: Error, LocalizedError {
    case timeout
    var errorDescription: String? { "Login timed out." }
}

enum AccountSwitchError: LocalizedError {
    case outcomeUnknown
    var errorDescription: String? { "The browser switch could not be confirmed. Sign in to continue." }
}

final class AstationAccountAuth: Sendable {
    typealias Authorize = @MainActor @Sendable (AccountOIDCClient, AccountAuthorizationMode) async throws -> AccountLoginSession
    typealias AuthorizeAccount = @MainActor @Sendable (AccountOIDCClient, AccountOIDCConfiguration, AccountAuthorizationMode) async throws -> AccountSignInGrants
    let configuration: AccountOIDCConfiguration?
    private let client: AccountOIDCClient?
    private let provider: AccountTokenProvider?
    private let portalProvider: AccountTokenProvider?
    private let authorize: Authorize
    private let authorizeAccount: AuthorizeAccount

    init(environment: [String: String] = ProcessInfo.processInfo.environment,
         info: [String: Any] = Bundle.main.infoDictionary ?? [:], storage: AccountSessionStorage = AccountKeychainStorage(),
         defaults: UserDefaults = .standard) {
        authorize = { client, mode in try await Self.authorizeInBrowser(client: client, mode: mode) }
        authorizeAccount = Self.authorizeAccountInBrowser
        portalProvider = nil
        func value(_ env: String, _ key: String) -> String? { environment[env] ?? defaults.string(forKey: key) ?? info[key] as? String }
        let settings = try? AccountServiceSettings.load(defaults: defaults, environment: environment, info: info)
        if let clientID = settings?.clientID,
           let resource = value("ASTATION_ACCOUNT_RESOURCE", "AstationAccountResource"),
           let scope = value("ASTATION_ACCOUNT_SCOPE", "AstationAccountScope"),
           let issuer = settings?.issuer,
           let config = try? AccountOIDCConfiguration(issuer: issuer,
                clientID: clientID, resource: resource, requiredScope: scope) {
            configuration = config
            let oidc = AccountOIDCClient(configuration: config); client = oidc
            provider = AccountTokenProvider(configuration: config, client: oidc, storage: storage)
        } else { configuration = nil; client = nil; provider = nil }
    }

    init(configuration: AccountOIDCConfiguration, storage: AccountSessionStorage,
         http: AccountOIDCHTTP = AccountURLSessionHTTP(),
         authorize: @escaping Authorize = { client, mode in
             try await AstationAccountAuth.authorizeInBrowser(client: client, mode: mode)
         }, authorizeAccount: @escaping AuthorizeAccount = AstationAccountAuth.authorizeAccountInBrowser) {
        self.configuration = configuration
        self.authorize = authorize
        self.authorizeAccount = authorizeAccount
        portalProvider = nil
        let oidc = AccountOIDCClient(configuration: configuration, http: http)
        client = oidc
        provider = AccountTokenProvider(configuration: configuration, client: oidc, storage: storage)
    }

    init(station: AstationAccountAuth, sharingGrantWith portal: AstationAccountAuth?) {
        configuration = station.configuration
        client = station.client
        provider = station.provider
        authorize = station.authorize
        authorizeAccount = station.authorizeAccount
        portalProvider = portal?.provider
    }

    func sharesGrant(with portal: AstationAccountAuth?) -> Bool { portalProvider === portal?.provider }

    private func tokenProvider() async throws -> AccountTokenProvider {
        guard let provider, let configuration else { throw AccountLoginError.configuration }
        // An independently authorized Station owns its own grant.
        if let portalProvider, try await provider.current() == nil,
           try await portalProvider.current(for: configuration) != nil { return portalProvider }
        return provider
    }

    func accessToken() async throws -> String {
        try await sayingRefusal { try await tokenProvider().validToken(for: configuration) }
    }

    /// The caller only fails. The hub has to hear that the sign-in is over.
    private func sayingRefusal<Value>(_ operation: () async throws -> Value) async throws -> Value {
        do { return try await operation() } catch {
            if error as? AccountLoginError == .signInRequired {
                NotificationCenter.default.post(name: .accountSignInRefused, object: self)
            }
            throw error
        }
    }

    func performAuthorized<Value: Sendable>(
        _ operation: @Sendable (String) async throws -> Value,
        unauthorized: @Sendable (Error) -> Bool
    ) async throws -> Value {
        try await sayingRefusal {
            try await tokenProvider().performAuthorized(operation, unauthorized: unauthorized, for: configuration)
        }
    }

    func clearSession() async throws { try await provider?.signOut() }

    func accessToken(relayURL: String) async throws -> String {
        guard let configuration, configuration.permitsRelay(relayURL) else { throw AccountLoginError.configuration }
        return try await accessToken()
    }

    func current() async throws -> AccountSessionRecord? {
        try await tokenProvider().current(for: configuration)
    }

    func signOut() async throws { try await tokenProvider().signOut() }

    @MainActor func signIn() async throws {
        guard let client, let provider else { throw AccountLoginError.configuration }
        let generation = try await provider.beginLogin()
        do {
            let session = try await authorize(client, .consent)
            try await provider.finishLogin(session, attempt: generation)
        } catch { await provider.cancelLogin(generation); throw error }
    }

    @MainActor func requestAccountGrants(station: AstationAccountAuth, mode: AccountAuthorizationMode) async throws -> AccountSignInGrants {
        guard let client, let stationConfiguration = station.configuration else { throw AccountLoginError.configuration }
        return try await authorizeAccount(client, stationConfiguration, mode)
    }

    func install(_ grants: AccountSignInGrants) async throws {
        guard let provider else { throw AccountLoginError.configuration }
        try await provider.install(grants)
    }

    @MainActor static func authorizeInBrowser(client: AccountOIDCClient, mode: AccountAuthorizationMode) async throws -> AccountLoginSession {
        try await withBrowserCode(client: client, mode: mode, station: nil) { code, attempt, redirect in
            try await client.exchange(code: code, attempt: attempt, redirectURI: redirect)
        }
    }

    @MainActor static func authorizeAccountInBrowser(client: AccountOIDCClient, station: AccountOIDCConfiguration,
                                                     mode: AccountAuthorizationMode) async throws -> AccountSignInGrants {
        try await withBrowserCode(client: client, mode: mode, station: station) { code, attempt, redirect in
            try await client.exchangeAccountGrants(code: code, attempt: attempt, redirectURI: redirect, station: station)
        }
    }

    @MainActor private static func withBrowserCode<Result: Sendable>(
        client: AccountOIDCClient, mode: AccountAuthorizationMode, station: AccountOIDCConfiguration?,
        exchange: (String, AccountLoginAttempt, String) async throws -> Result
    ) async throws -> Result {
        let attempt = try AccountLoginAttempt()
        let listener = try await AccountLoopbackListener.bind(attempt: attempt)
        var chooserOpened = false
        do {
            let redirect = "http://127.0.0.1:\(listener.port)/callback"
            let url = try await client.authorizationURL(attempt: attempt, redirectURI: redirect, mode: mode, station: station)
            guard NSWorkspace.shared.open(url) else { throw AccountLoginError.unavailable }
            chooserOpened = mode == .selectAccount
            let code = try await listener.code()
            let session = try await exchange(code, attempt, redirect)
            await listener.close()
            return session
        } catch {
            await listener.close()
            if chooserOpened, error as? AccountLoginError != .cancelled,
               error as? AccountLoginError != .cancelledAfterSwitch {
                throw AccountSwitchError.outcomeUnknown
            }
            throw error
        }
    }
}

/// All callbacks, timeouts and cancellation run on this listener's one event loop.
private final class AccountCallbackGate {
    let promise: EventLoopPromise<String>
    var completed = false
    init(_ promise: EventLoopPromise<String>) { self.promise = promise }
    func finish(_ result: Result<String, Error>) {
        guard !completed else { return }; completed = true; promise.completeWith(result)
    }
}

final class AccountLoopbackListener {
    let port: Int
    private let group: MultiThreadedEventLoopGroup
    private let channel: Channel
    private let gate: AccountCallbackGate
    private let timeout: Scheduled<Void>
    private var closed = false
    private init(group: MultiThreadedEventLoopGroup, channel: Channel, gate: AccountCallbackGate, timeout: Scheduled<Void>) {
        self.group = group; self.channel = channel; self.gate = gate; self.timeout = timeout; port = channel.localAddress!.port!
    }
    static func bind(attempt: AccountLoginAttempt, deadline: TimeAmount = .seconds(300)) async throws -> AccountLoopbackListener {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let gate = AccountCallbackGate(group.next().makePromise(of: String.self))
        do {
            let channel = try await ServerBootstrap(group: group).serverChannelOption(ChannelOptions.backlog, value: 4)
                .childChannelInitializer { channel in
                    channel.pipeline.configureHTTPServerPipeline().flatMap {
                        channel.pipeline.addHandler(AccountCallbackHandler(attempt: attempt, gate: gate))
                    }
                }.bind(host: "127.0.0.1", port: 0).get()
            let timeout = gate.promise.futureResult.eventLoop.scheduleTask(in: deadline) { gate.finish(.failure(SsoError.timeout)) }
            return AccountLoopbackListener(group: group, channel: channel, gate: gate, timeout: timeout)
        } catch { try? await group.shutdownGracefully(); throw error }
    }
    func code() async throws -> String {
        try await withTaskCancellationHandler(operation: { try await gate.promise.futureResult.get() }, onCancel: {
            self.gate.promise.futureResult.eventLoop.execute { self.gate.finish(.failure(CancellationError())) }
        })
    }
    func close() async {
        guard !closed else { return }; closed = true
        timeout.cancel()
        await gate.promise.futureResult.eventLoop.submit { self.gate.finish(.failure(CancellationError())) }.getIgnoringFailure()
        try? await channel.close(); try? await group.shutdownGracefully()
    }
}

private final class AccountCallbackHandler: ChannelInboundHandler {
    typealias InboundIn = HTTPServerRequestPart
    let attempt: AccountLoginAttempt
    let gate: AccountCallbackGate
    init(attempt: AccountLoginAttempt, gate: AccountCallbackGate) { self.attempt = attempt; self.gate = gate }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head):
            // Don't let an unfinished body hold the callback channel open.
            let code: String?
            var cancellation: AccountLoginError?
            do { code = try attempt.callbackCode(method: head.method.rawValue, uri: head.uri) }
            catch let error as AccountLoginError where error == .cancelled || error == .cancelledAfterSwitch {
                code = nil
                if !gate.completed { cancellation = error }
            }
            catch { code = nil }
            let accepted = !gate.completed && code != nil
            if let code, accepted { gate.finish(.success(code)) }
            if let cancellation { gate.finish(.failure(cancellation)) }
            let text = accepted ? "Sign-in received. Return to Astation to continue."
                : cancellation != nil ? "Sign-in cancelled. You can return to Astation." : "This is not a valid Astation sign-in callback."
            var headers = HTTPHeaders(); headers.add(name: "Content-Type", value: "text/plain; charset=utf-8")
            headers.add(name: "Content-Length", value: String(text.utf8.count)); headers.add(name: "Connection", value: "close")
            headers.add(name: "Cache-Control", value: "no-store"); headers.add(name: "Referrer-Policy", value: "no-referrer")
            context.write(NIOAny(HTTPServerResponsePart.head(HTTPResponseHead(version: head.version, status: accepted || cancellation != nil ? .ok : .badRequest, headers: headers))), promise: nil)
            var buffer = context.channel.allocator.buffer(capacity: text.utf8.count); buffer.writeString(text)
            context.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(buffer))), promise: nil)
            context.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil))).whenComplete { _ in context.close(promise: nil) }
        default: break
        }
    }
}

private extension EventLoopFuture where Value == Void {
    func getIgnoringFailure() async { _ = try? await get() }
}
