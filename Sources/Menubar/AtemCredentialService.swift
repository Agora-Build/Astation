import AstationRemote
import AtemClient
import Foundation
import LocalAuthentication
import Security

/// One protected Keychain item (data-protection Keychain, this device only, never synced).
struct AtemCredentialKeychainItem: RemoteCredentialKeystoreStorage {
    let service: String
    let account: String

    private func query(interactive: Bool = false) -> [String: Any] {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: account, kSecUseDataProtectionKeychain as String: true]
        if !interactive {
            let context = LAContext()
            context.interactionNotAllowed = true
            query[kSecUseAuthenticationContext as String] = context
        }
        return query
    }

    func read() throws -> Data? {
        var request = query()
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw LocalCredentialError.keychain(status) }
        guard let data = result as? Data else { throw LocalCredentialError.corrupt }
        return data
    }

    func write(_ data: Data) throws {
        var status = SecItemUpdate(query() as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var request = query(interactive: true)
            request[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            request[kSecValueData as String] = data
            status = SecItemAdd(request as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw LocalCredentialError.keychain(status) }
    }

    func delete() {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: account, kSecUseDataProtectionKeychain as String: true] as CFDictionary)
    }
}

/// Each host's `atem-device-verified-v1` and ceremony values, kept from `atem pair verify`
/// so the Station can be given them (now, or again after it lost them).
final class AtemHostCeremonyStore {
    static let service = "build.agora.astation.atem-host-ceremonies-v1"
    private let storage: RemoteCredentialKeystoreStorage
    private let lock = NSLock()

    private struct Record: Codable {
        var format = 1
        /// genesis → host → certificate.
        var hosts: [String: [String: RemoteCredentialCertificate]] = [:]
    }

    init(account: String, storage: RemoteCredentialKeystoreStorage? = nil) {
        self.storage = storage ?? AtemCredentialKeychainItem(service: Self.service, account: account)
    }

    func record(genesis: String, host: String, certificate: RemoteCredentialCertificate) throws {
        lock.lock(); defer { lock.unlock() }
        var record = try read()
        record.hosts[genesis, default: [:]][host] = certificate
        try storage.write(JSONEncoder().encode(record))
    }

    func certificates(genesis: String) throws -> [String: RemoteCredentialCertificate] {
        lock.lock(); defer { lock.unlock() }
        return try read().hosts[genesis] ?? [:]
    }

    private func read() throws -> Record {
        guard let data = try storage.read() else { return Record() }
        guard let record = try? JSONDecoder().decode(Record.self, from: data), record.format == 1 else {
            throw LocalCredentialError.corrupt
        }
        return record
    }
}

/// Signs each write's statements after one Touch ID or login-password confirmation that names the change.
final class AtemCredentialSigner: RemoteCredentialSigning, @unchecked Sendable {
    private let identity: AtemE2EIdentity
    private let keyID: String
    private let publicKey: Data
    private let authenticate: LocalCredentialActions.Authenticate

    init(identity: AtemE2EIdentity, keyID: String, publicKey: Data, authenticate: @escaping LocalCredentialActions.Authenticate) {
        self.identity = identity
        self.keyID = keyID
        self.publicKey = publicKey
        self.authenticate = authenticate
    }

    func sign(_ requests: [CredStatementRequest], summary: RemoteCredentialSummary) async throws -> [Data] {
        let reason = "sign this change to Atem credentials: " + summary.text
        let approved = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            DispatchQueue.main.async { _ = self.authenticate(reason) { done.resume(returning: $0) } }
        }
        guard approved else { throw RemoteCredentialError.cancelled }
        return try requests.map { try identity.signCredentialStatement($0.signRequest(), keyID: keyID, expectedPublicKey: publicKey) }
    }
}

enum AtemCredentialServiceError: LocalizedError, Equatable {
    case signedOut, noDeviceList, notManager, unavailable(String)

    var errorDescription: String? {
        switch self {
        case .signedOut: return "Sign in to your Agora.Build account (Settings, Account) to use Atem credentials."
        case .noDeviceList: return "This account has no device list on this Mac yet. Pair a host or set up account recovery first."
        case .notManager: return "This Mac isn't a P-256 manager of this account's device list, so it can't sign Atem credentials."
        case .unavailable(let detail): return detail
        }
    }
}

/// What the Credentials panel needs; the hub's service, or a test double.
@MainActor
protocol AtemCredentialBackend: AnyObject {
    /// The Station's host name, for "where values live".
    var stationName: String { get }
    func overview() async throws -> RemoteCredentialOverview
    func apply(_ change: RemoteCredentialChange, takeover: Bool) async throws
    func grantAccess() async throws -> Int
    func value(scope: RemoteCredentialScope, name: String) async throws -> String
    /// The hosts a new scope is granted to: every current host for Global; for a
    /// project, the hosts that reported it (every current host when none did).
    func defaultHosts(for scope: RemoteCredentialScope, among hosts: [String]) -> [String]
}

@MainActor
final class AtemCredentialService: AtemCredentialBackend {
    struct Context: Equatable {
        let account: String
        let genesis: String
        let relayURL: String
    }

    static let keystoreService = "build.agora.astation.atem-credentials-v1"

    private let identity: AtemE2EIdentity
    private let managerID: String
    private let context: @MainActor () throws -> (Context, AstationRecoveryCoordinator)
    private let accessToken: @MainActor (String) -> @Sendable () async throws -> String
    private let authenticate: LocalCredentialActions.Authenticate
    private let reportedHosts: @MainActor (String) -> [String]
    private var cached: (context: Context, custodian: RemoteCredentialCustodian)?

    init(identity: AtemE2EIdentity, managerID: String,
        context: @escaping @MainActor () throws -> (Context, AstationRecoveryCoordinator),
        accessToken: @escaping @MainActor (String) -> @Sendable () async throws -> String,
        authenticate: @escaping LocalCredentialActions.Authenticate = LocalCredentialActions.deviceOwner,
        reportedHosts: @escaping @MainActor (String) -> [String]) {
        self.identity = identity
        self.managerID = managerID
        self.context = context
        self.accessToken = accessToken
        self.authenticate = authenticate
        self.reportedHosts = reportedHosts
    }

    var stationName: String {
        guard let context = try? context().0 else { return "the Station" }
        return URLComponents(string: context.relayURL)?.host ?? "the Station"
    }

    private func custodian() throws -> (Context, RemoteCredentialCustodian) {
        let (context, _) = try self.context()
        if let cached, cached.context == context { return (context, cached.custodian) }
        guard let publicKey = try? identity.remotePublicKeys(create: false).signing else { throw AtemCredentialServiceError.notManager }
        let station = try RemoteCredentialHTTP(relayURL: context.relayURL, accessToken: accessToken(context.relayURL))
        let custodian = RemoteCredentialCustodian(account: context.account, genesis: context.genesis, signer: managerID,
            keyID: managerID, station: station,
            storage: AtemCredentialKeychainItem(service: Self.keystoreService, account: context.account + "/" + context.genesis),
            membership: { @MainActor [weak self] in
                guard let self, let current = try? self.context(), current.0 == context else {
                    throw AtemCredentialServiceError.unavailable("The account or Station changed. Refresh Credentials.")
                }
                do { return try await current.1.credentialLog() }
                catch RemoteRecoveryError.requiresReview { throw AtemCredentialServiceError.notManager }
                catch RemoteRecoveryError.enrollmentPending { throw AtemCredentialServiceError.notManager }
                catch RemoteRecoveryError.notCommitted { throw AtemCredentialServiceError.noDeviceList }
            },
            signing: AtemCredentialSigner(identity: identity, keyID: managerID, publicKey: publicKey, authenticate: authenticate))
        cached = (context, custodian)
        return (context, custodian)
    }

    func overview() async throws -> RemoteCredentialOverview {
        let (context, custodian) = try custodian()
        let overview = try await custodian.overview()
        // A host verified by this Mac whose certificate the Station lacks (or holds an older one of).
        let held = (try? AtemHostCeremonyStore(account: context.account).certificates(genesis: context.genesis)) ?? [:]
        var uploaded = false
        for host in overview.hosts where host.state.devicePub == nil {
            guard host.state != .removed, let certificate = held[host.id] else { continue }
            do {
                try await custodian.uploadCertificate(device: host.id, certificate: certificate)
                uploaded = true
            } catch {
                Log.warn("[Credentials] The Station refused a host certificate: \(error.localizedDescription)")
            }
        }
        return uploaded ? try await custodian.overview() : overview
    }

    func apply(_ change: RemoteCredentialChange, takeover: Bool) async throws {
        try await custodian().1.apply(change, takeover: takeover)
    }

    func grantAccess() async throws -> Int {
        try await custodian().1.grantAccess()
    }

    func value(scope: RemoteCredentialScope, name: String) async throws -> String {
        try await custodian().1.value(scope: scope, name: name)
    }

    func defaultHosts(for scope: RemoteCredentialScope, among hosts: [String]) -> [String] {
        guard let project = scope.projectKey else { return hosts }
        let reported = Set(reportedHosts(project)).intersection(hosts)
        return reported.isEmpty ? hosts : reported.sorted()
    }

    /// Keeps a newly verified host's certificate and offers it to the Station.
    func hostVerified(account: String, genesis: String, host: String, certificate: RemoteCredentialCertificate) {
        do { try AtemHostCeremonyStore(account: account).record(genesis: genesis, host: host, certificate: certificate) }
        catch { Log.warn("[Credentials] Could not keep a host certificate: \(error.localizedDescription)") }
        Task { @MainActor in
            do {
                let (context, custodian) = try self.custodian()
                guard context.account == account, context.genesis == genesis else { return }
                try await custodian.uploadCertificate(device: host, certificate: certificate)
            } catch {
                Log.info("[Credentials] A host certificate waits for the next Credentials refresh: \(error.localizedDescription)")
            }
        }
    }
}
