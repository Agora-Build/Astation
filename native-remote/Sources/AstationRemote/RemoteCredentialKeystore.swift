import AtemClient
import Foundation

public struct RemoteCredentialKey: Codable, Equatable, Sendable {
    public let kid: String
    public let key: Data
}

/// A scope this manager holds the key of, and the hosts the owner ticked for it.
public struct RemoteCredentialScopeRecord: Codable, Equatable, Sendable {
    /// The project's lowercase canonical key; nil for global.
    public let project: String?
    public let label: String?
    public let key: RemoteCredentialKey
    public var hosts: [String]
}

/// `(counter, statement hash)` of the newest statement signed or verified.
public struct RemoteCredentialFloorRecord: Codable, Equatable, Sendable {
    public let counter: UInt64
    public let hash: String
}

public struct RemoteCredentialIssuedGrant: Codable, Equatable, Hashable, Sendable {
    public let device: String
    public let devicePub: Data
    /// `index` or `scope`.
    public let type: String
    public let scope: String?
    public let kid: String
    public let dirCounter: UInt64
}

/// A commit signed but not yet seen on the Station: a retry resends exactly `body`.
public struct RemoteCredentialPendingCommit: Codable, Equatable, Sendable {
    public let base: String?
    public let body: Data
    public let directory: RemoteCredentialFloorRecord
    public let manifests: [String: RemoteCredentialFloorRecord]
    public let index: RemoteCredentialKey
    public let scopes: [String: RemoteCredentialScopeRecord]
    public let grants: [RemoteCredentialIssuedGrant]
}

/// The custodian's keystore for one account and genesis: its keys, its own durable
/// floor, counters that never restart, and the exact bytes of an unconfirmed commit.
public struct RemoteCredentialKeystore: Codable, Equatable, Sendable {
    public static let format = 1
    public var format = RemoteCredentialKeystore.format
    public let account: String
    public let genesis: String
    public let signer: String
    public var index: RemoteCredentialKey?
    /// Keyed by `scope_hmac`: the scopes the committed directory pins.
    public var scopes: [String: RemoteCredentialScopeRecord] = [:]
    public var usedKids: [String] = []
    public var directory: RemoteCredentialFloorRecord?
    public var manifests: [String: RemoteCredentialFloorRecord] = [:]
    public var highestDirectory: UInt64 = 0
    public var highestManifest: [String: UInt64] = [:]
    /// `scope_hmac` → `name_hmac` → the highest version used, kept after a delete.
    public var versions: [String: [String: UInt64]] = [:]
    public var grants: [RemoteCredentialIssuedGrant] = []
    public var pending: RemoteCredentialPendingCommit?

    public init(account: String, genesis: String, signer: String) {
        self.account = account
        self.genesis = genesis
        self.signer = signer
    }

    func checked(account: String, genesis: String, signer: String) throws -> Self {
        guard format == Self.format, self.account == account, self.genesis == genesis, self.signer == signer,
              highestDirectory <= RemoteCredentialCustodian.counterMax,
              directory.map({ $0.counter <= highestDirectory && RemoteRecoveryKit.validHash($0.hash) }) ?? true,
              index.map(Self.validKey) ?? true, scopes.values.allSatisfy({ Self.validKey($0.key) }),
              scopes.keys.allSatisfy(RemoteRecoveryKit.validHash),
              manifests.allSatisfy({ $0.value.counter <= (highestManifest[$0.key] ?? 0) }) else {
            throw RemoteCredentialError.keystoreUnreadable
        }
        return self
    }

    static func validKey(_ key: RemoteCredentialKey) -> Bool {
        key.key.count == 32 && validKid(key.kid)
    }

    static func validKid(_ kid: String) -> Bool {
        kid.utf8.count == 8 && kid.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    mutating func applyPending() {
        guard let pending else { return }
        index = pending.index
        scopes = pending.scopes
        directory = pending.directory
        for (scope, floor) in pending.manifests { manifests[scope] = floor }
        let replaced = Set(pending.grants.map { GrantSlot($0) })
        // Grants at a superseded kid are gone from the Station too.
        grants = grants.filter { !replaced.contains(GrantSlot($0)) && $0.kid == ($0.scope.map { scopes[$0]?.key.kid } ?? index?.kid) }
            + pending.grants
        self.pending = nil
    }

    mutating func record(grants issued: [RemoteCredentialIssuedGrant]) {
        let replaced = Set(issued.map { GrantSlot($0) })
        grants = grants.filter { !replaced.contains(GrantSlot($0)) } + issued
    }

    /// Whether `device` at `devicePub` holds a grant at `kid` for `scope` (nil: the index).
    func granted(device: String, devicePub: Data, scope: String?, kid: String) -> Bool {
        grants.contains { $0.device == device && $0.devicePub == devicePub && $0.scope == scope && $0.kid == kid }
    }

    private struct GrantSlot: Hashable {
        let device: String, devicePub: Data, scope: String?, kid: String
        init(_ g: RemoteCredentialIssuedGrant) { device = g.device; devicePub = g.devicePub; scope = g.scope; kid = g.kid }
    }
}

/// Where a custodian keeps its keystore (the Mac: its Keychain, per account and genesis).
public protocol RemoteCredentialKeystoreStorage: Sendable {
    func read() throws -> Data?
    func write(_ data: Data) throws
}

public enum RemoteCredentialError: LocalizedError, Equatable {
    case keystoreUnreadable
    case notManager(String)
    case withheld(UInt64)
    case stale(String)
    case invalidStation(String)
    case takeoverRequired(signer: String?)
    case localProject
    case invalidProject
    case invalidName
    case invalidValue
    case invalidURL
    case notFound
    case noScope
    case cancelled
    case stationKeptChanging
    case refused(String)

    public var errorDescription: String? {
        switch self {
        case .keystoreUnreadable: return "This Mac's credential keys are unreadable. They were kept; nothing was changed."
        case .notManager(let detail): return "This Mac can't sign Atem credentials: \(detail)"
        case .withheld(let floor): return "The Station holds no credentials, but this Mac already saw directory \(floor). The Station may be withholding them; nothing was changed."
        case .stale(let detail): return "The Station's credentials are older than this Mac's record (\(detail)). Nothing was changed."
        case .invalidStation(let detail): return "The Station's credentials didn't verify (\(detail)). Nothing was trusted or changed."
        case .takeoverRequired: return "Another manager, or an earlier setup of this Mac, wrote this account's credentials. This Mac doesn't hold their keys."
        case .localProject: return "A local project (no Git remote) has no credential scope. Use Global, or a project with a remote."
        case .invalidProject: return "Enter a Git remote or a project key such as github.com/owner/repo."
        case .invalidName: return "Use a name of 1 to 64 letters, digits, '.', '_' or '-', starting with a letter or digit."
        case .invalidValue: return "Enter a value of 1 to 65,536 bytes with no NUL character."
        case .invalidURL: return "ANTHROPIC_BASE_URL must be an https:// URL with a DNS host name, and no user info, query or fragment."
        case .notFound: return "That credential no longer exists. Refresh and try again."
        case .noScope: return "That scope no longer exists. Refresh and try again."
        case .cancelled: return "Authentication was cancelled. Nothing was changed."
        case .stationKeptChanging: return "The Station's credentials kept changing while saving. Refresh and try again."
        case .refused(let detail): return detail
        }
    }
}
