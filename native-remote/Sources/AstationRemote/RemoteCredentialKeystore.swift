import AtemClient
import Foundation

public struct RemoteCredentialKey: Codable, Equatable, Sendable {
    public let kid: String
    public let key: Data

    var cred: CredKey { CredKey(kid: kid, key: key) }
}

/// A scope this manager holds the key of.
public struct RemoteCredentialScopeRecord: Codable, Equatable, Sendable {
    /// `global`, `host`, `project` or `repo`.
    public let kind: String
    public let id: String?
    public let key: RemoteCredentialKey

    init(_ scope: CredScope, key: RemoteCredentialKey) {
        kind = scope.kindName
        id = scope.id
        self.key = key
    }

    var scope: CredScope? { CredScope(kindName: kind, id: id) }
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
    /// How many entries of the device list the credentials have followed once this lands; nil for a commit that
    /// follows none, or not all of them.
    public var followed: Int?
}

/// The custodian's keystore for one account and genesis: its keys, its own durable
/// floor, the kids it used, and the exact bytes of an unconfirmed commit.
public struct RemoteCredentialKeystore: Codable, Equatable, Sendable {
    public static let format = 2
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
    public var grants: [RemoteCredentialIssuedGrant] = []
    public var pending: RemoteCredentialPendingCommit?
    /// How many entries the device list had before the first one signed on this device that the credentials
    /// haven't followed.
    public var behind: Int?

    public init(account: String, genesis: String, signer: String) {
        self.account = account
        self.genesis = genesis
        self.signer = signer
    }

    func checked(account: String, genesis: String, signer: String) throws -> Self {
        guard format == Self.format, self.account == account, self.genesis == genesis, self.signer == signer,
              directory.map({ RemoteRecoveryKit.validHash($0.hash) }) ?? true,
              index.map(Self.validKey) ?? true, scopes.values.allSatisfy({ Self.validKey($0.key) && $0.scope != nil }),
              scopes.keys.allSatisfy(RemoteRecoveryKit.validHash) else {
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
        // Under a new index key no scope keeps its name.
        if index?.kid != pending.index.kid { manifests = [:] }
        index = pending.index
        scopes = pending.scopes
        directory = pending.directory
        for (scope, floor) in pending.manifests { manifests[scope] = floor }
        let replaced = Set(pending.grants.map { GrantSlot($0) })
        // Grants at a superseded kid are gone from the Station too.
        grants = grants.filter { !replaced.contains(GrantSlot($0)) && $0.kid == ($0.scope.map { scopes[$0]?.key.kid } ?? index?.kid) }
            + pending.grants
        if let open = behind, let followed = pending.followed { behind = max(open, followed) }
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

    /// The committed keys, as a handoff carries them to another manager. Nil without an index key.
    func keySet() -> RemoteCredentialKeySet? {
        guard let index else { return nil }
        return RemoteCredentialKeySet(index: index, scopes: scopes.keys.sorted().compactMap { scopes[$0] }, usedKids: usedKids)
    }

    /// Takes from `set` each key `directory` names that isn't held under that kid, and merges its used
    /// kids. A set with another index kid, or of another shape, is ignored. A key held under a named
    /// kid, the floors, the grants and a pending commit stay as they are. True when a key was added.
    mutating func adopt(_ set: RemoteCredentialKeySet, directory: CredDirectory) -> Bool {
        guard set.index.kid == directory.indexKid, let keys = set.records() else { return false }
        var taken: [String] = []
        if index?.kid != directory.indexKid {
            index = keys.index
            taken.append(keys.index.kid)
        }
        for pin in directory.entries where scopes[pin.scopeHmac]?.key.kid != pin.kid {
            guard let record = keys.scopes[pin.scopeHmac], record.key.kid == pin.kid else { continue }
            scopes[pin.scopeHmac] = record
            taken.append(pin.kid)
        }
        var used = Set(usedKids)
        for kid in set.usedKids + taken where used.insert(kid).inserted { usedKids.append(kid) }
        return !taken.isEmpty
    }
}

/// What a manager hands on: its credential keys, and whether it signed the account's credentials as they are now.
public typealias RemoteCredentialHanding = (keys: RemoteCredentialKeySet, own: Bool)

/// A manager's credential keys: the index key, each scope's key and the kids already used. Every
/// manager holds them; one that makes or changes a key hands the others this set in its sealed handoff.
public struct RemoteCredentialKeySet: Codable, Equatable, Sendable {
    public static let maximumScopes = 1_024

    public struct Key: Codable, Equatable, Sendable {
        public let kid: String
        /// The key's 32 bytes, base64url.
        let key: String
    }

    public struct Scope: Codable, Equatable, Sendable {
        /// `global`, `host`, `project` or `repo`.
        public let kind: String
        /// None for `global`.
        public let id: String?
        public let kid: String
        /// The key's 32 bytes, base64url.
        let key: String
    }

    public let index: Key
    public let scopes: [Scope]
    public let usedKids: [String]

    enum CodingKeys: String, CodingKey {
        case index, scopes
        case usedKids = "used_kids"
    }

    init(index: RemoteCredentialKey, scopes: [RemoteCredentialScopeRecord], usedKids: [String]) {
        self.index = Key(kid: index.kid, key: RemoteEnrollmentCoding.text(index.key))
        self.scopes = scopes.map { Scope(kind: $0.kind, id: $0.id, kid: $0.key.kid, key: RemoteEnrollmentCoding.text($0.key.key)) }
        self.usedKids = usedKids
    }

    /// What identifies the set: the index kid and each scope with its kid, in any order. Never key bytes.
    public var digest: String {
        let lines = scopes.map { [$0.kind, $0.id ?? "", $0.kid] }.sorted { $0.lexicographicallyPrecedes($1) }
        return hashFields(fields: (["astation-credential-key-set-v1", index.kid] + lines.flatMap { $0 }).map { Data($0.utf8) })
    }

    /// The index key and each scope's record under its `scope_hmac` by that key. Nil for a set of
    /// another shape: over 1,024 scopes, a scope twice or outside the core's rule, a key that isn't
    /// 32 bytes, or a kid that isn't 8 hex digits.
    func records() -> (index: RemoteCredentialKey, scopes: [String: RemoteCredentialScopeRecord])? {
        func key(_ kid: String, _ text: String) -> RemoteCredentialKey? {
            guard RemoteCredentialKeystore.validKid(kid), let bytes = try? RemoteEnrollmentCoding.bytes(text, count: 32) else { return nil }
            return RemoteCredentialKey(kid: kid, key: bytes)
        }
        guard scopes.count <= Self.maximumScopes, usedKids.allSatisfy(RemoteCredentialKeystore.validKid),
              let index = key(index.kid, index.key) else { return nil }
        var records: [String: RemoteCredentialScopeRecord] = [:]
        for entry in scopes {
            guard let key = key(entry.kid, entry.key), let scope = CredScope(kindName: entry.kind, id: entry.id),
                  let scopeHmac = try? credScopeHmac(indexKey: index.key, scope: scope),
                  records.updateValue(RemoteCredentialScopeRecord(scope, key: key), forKey: scopeHmac) == nil else { return nil }
        }
        return (index, records)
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
    /// No manager can open or sign the credentials again: only starting over replaces them.
    case takeoverRequired(signer: String?)
    /// Another current manager made the keys and hasn't handed them to this device yet.
    case waitingForKeys(signer: String?)
    case localProject
    case invalidProject
    case invalidName
    case invalidValue
    case invalidURL
    case notFound
    case noScope
    case cancelled
    case stationKeptChanging
    /// One commit can't hold what a change to the keys writes again.
    case tooMuchToReplace
    case refused(String)

    public var errorDescription: String? {
        switch self {
        case .keystoreUnreadable: return "This device's credential keys are unreadable. They were kept; nothing was changed."
        case .notManager(let detail): return "This device can't sign Atem credentials: \(detail)"
        case .withheld(let floor): return "The Station holds no credentials, but this device already saw directory \(floor). The Station may be withholding them; nothing was changed."
        case .stale(let detail): return "The Station's credentials are older than this device's record (\(detail)). Nothing was changed."
        case .invalidStation(let detail): return "The Station's credentials didn't verify (\(detail)). Nothing was trusted or changed."
        case .takeoverRequired: return "The devices that could open this account’s saved credentials are gone. Start over, then enter them again."
        case .waitingForKeys: return "This device is waiting for the credential keys from another manager of this account. Nothing was changed."
        case .localProject: return "A local project (no Git remote) has no credential scope. Use Global, or a project with a remote."
        case .invalidProject: return "Enter a Git remote or a project key such as github.com/owner/repo."
        case .invalidName: return "Use a name of 1 to 64 letters, digits, '.', '_' or '-', starting with a letter or digit."
        case .invalidValue: return "Enter a value of 1 to 65,536 bytes with no NUL character."
        case .invalidURL: return "ANTHROPIC_BASE_URL must be an https:// URL with a DNS host name, and no user info, query or fragment."
        case .notFound: return "That credential no longer exists. Refresh and try again."
        case .noScope: return "That scope no longer exists. Refresh and try again."
        case .cancelled: return "Authentication was cancelled. Nothing was changed."
        case .stationKeptChanging: return "The Station's credentials kept changing while saving. Refresh and try again."
        case .tooMuchToReplace: return "This account holds too many credentials to replace their keys. Delete some of them, then try again."
        case .refused(let detail): return detail
        }
    }
}
