import AtemClient
import Foundation

/// Signs a write's statements after one fresh owner confirmation that shows `summary`.
public protocol RemoteCredentialSigning: Sendable {
    /// The raw P-256 `r ‖ s` of each request's `signRequest()`, in order.
    func sign(_ requests: [CredStatementRequest], summary: RemoteCredentialSummary) async throws -> [Data]
}

public struct RemoteCredentialSummary: Equatable, Sendable {
    public let title: String
    public let details: [String]
    public var text: String { ([title] + details).joined(separator: " ") }

    public init(title: String, details: [String]) {
        self.title = title
        self.details = details
    }
}

/// A credential scope: global, or a project by its lowercase canonical key.
public enum RemoteCredentialScope: Hashable, Sendable {
    case global
    case project(String)

    /// A picked label or typed remote, normalized by the shared core. A `local:` key is never a scope.
    public static func project(label: String) throws -> Self {
        let text = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix("local:") { throw RemoteCredentialError.localProject }
        guard let key = projectKeyOfRemote(url: text) ?? projectKeyOfRemote(url: "https://" + text),
              (try? credScopeHmac(indexKey: Data(repeating: 0, count: 32), projectKey: key)) != nil else {
            throw RemoteCredentialError.invalidProject
        }
        return .project(key)
    }

    public var projectKey: String? {
        if case .project(let key) = self { return key }
        return nil
    }
}

public enum RemoteCredentialChange: Sendable {
    /// Add or update `name`. A new scope is granted to `hosts`.
    case put(scope: RemoteCredentialScope, label: String?, name: String, value: String, hosts: [String])
    case delete(scope: RemoteCredentialScope, name: String)
    case removeScope(RemoteCredentialScope)
    /// The hosts granted a scope. Unticking one gives the scope a new key.
    case setHosts(scope: RemoteCredentialScope, hosts: [String])
    /// Several additions or updates as one write (one confirmation, one commit).
    case batch([RemoteCredentialChange])
}

public struct RemoteCredentialOverview: Sendable {
    public enum Status: Equatable, Sendable {
        case empty, ready
        case takeoverRequired(signer: String?)
    }

    public struct LastFetch: Equatable, Sendable {
        public let host: String
        public let version: UInt64
        public let at: Date

        public init(host: String, version: UInt64, at: Date) {
            self.host = host
            self.version = version
            self.at = at
        }
    }

    public struct Credential: Equatable, Sendable {
        public let name: String
        public let version: UInt64
        public let nameHmac: String
        public let lastFetch: LastFetch?

        public init(name: String, version: UInt64, nameHmac: String, lastFetch: LastFetch?) {
            self.name = name
            self.version = version
            self.nameHmac = nameHmac
            self.lastFetch = lastFetch
        }
    }

    public struct Scope: Equatable, Sendable {
        public let scope: RemoteCredentialScope
        public let label: String
        public let scopeHmac: String
        public let kid: String
        public let credentials: [Credential]
        public let hosts: [String]

        public init(scope: RemoteCredentialScope, label: String, scopeHmac: String, kid: String, credentials: [Credential], hosts: [String]) {
            self.scope = scope
            self.label = label
            self.scopeHmac = scopeHmac
            self.kid = kid
            self.credentials = credentials
            self.hosts = hosts
        }
    }

    public struct Host: Equatable, Sendable {
        public let id: String
        public let state: RemoteCredentialHostState
        public let indexGranted: Bool
        /// `scope_hmac`s granted at their current kid.
        public let grantedScopes: Set<String>

        public init(id: String, state: RemoteCredentialHostState, indexGranted: Bool, grantedScopes: Set<String>) {
            self.id = id
            self.state = state
            self.indexGranted = indexGranted
            self.grantedScopes = grantedScopes
        }
    }

    public let status: Status
    public let directoryCounter: UInt64?
    public let scopes: [Scope]
    public let hosts: [Host]
    /// The fetch log couldn't be read; the rest is current.
    public let fetchLogUnavailable: Bool

    public init(status: Status, directoryCounter: UInt64?, scopes: [Scope], hosts: [Host], fetchLogUnavailable: Bool) {
        self.status = status
        self.directoryCounter = directoryCounter
        self.scopes = scopes
        self.hosts = hosts
        self.fetchLogUnavailable = fetchLogUnavailable
    }

    /// Hosts ticked for a scope that hold a certificate but not yet its grant (or the index's).
    public var grantsDue: Int {
        hosts.reduce(0) { count, host in
            guard host.state.devicePub != nil else { return count }
            let scopes = self.scopes.filter { $0.hosts.contains(host.id) && !host.grantedScopes.contains($0.scopeHmac) }.count
            return count + scopes + (host.indexGranted || status != .ready ? 0 : 1)
        }
    }
}

/// The custodian manager's write path (e2e-encryption.md "Writing", "Before a manager
/// seals a grant to a host", "Credentials formats (build step 5)"). Every format, seal,
/// hmac and check is the shared core's; this keeps the keystore and talks to the Station.
public actor RemoteCredentialCustodian {
    public static let counterMax: UInt64 = 1 << 62
    static let maxCommitAttempts = 3

    public let account: String
    public let genesis: String
    public let signer: String
    private let keyID: String
    private let station: RemoteCredentialStation
    private let storage: RemoteCredentialKeystoreStorage
    private let membership: @Sendable () async throws -> MembershipLog
    private let signing: RemoteCredentialSigning
    private let random: @Sendable (Int) throws -> Data
    private let clock: @Sendable () -> HostClock

    public init(account: String, genesis: String, signer: String, keyID: String, station: RemoteCredentialStation,
        storage: RemoteCredentialKeystoreStorage, membership: @escaping @Sendable () async throws -> MembershipLog,
        signing: RemoteCredentialSigning, random: @escaping @Sendable (Int) throws -> Data = { try RemoteCredentialCustodian.secureRandom($0) },
        clock: @escaping @Sendable () -> HostClock = { RemoteSystemClock.now() }) {
        self.account = account
        self.genesis = genesis
        self.signer = signer
        self.keyID = keyID
        self.station = station
        self.storage = storage
        self.membership = membership
        self.signing = signing
        self.random = random
        self.clock = clock
    }

    public static func secureRandom(_ count: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else {
            throw RemoteCredentialError.refused("This device's random generator is unavailable.")
        }
        return Data(bytes)
    }

    // MARK: - Reading

    public func overview() async throws -> RemoteCredentialOverview {
        let loaded = try await load()
        let hosts = try await hostStates(loaded.log)
        var scopes: [RemoteCredentialOverview.Scope] = []
        var fetchLogUnavailable = false
        if case .mine(let mine) = loaded.base {
            var fetches: [RemoteCredentialFetch] = []
            do { fetches = try await fetchLog() } catch { fetchLogUnavailable = true }
            for pin in mine.directory.entries {
                guard let record = loaded.keystore.scopes[pin.scopeHmac], let manifest = mine.manifests[pin.scopeHmac] else { continue }
                let rows = try await verifiedRows(loaded: loaded, mine: mine, scopeHmac: pin.scopeHmac,
                    manifest: manifest.signed, entries: manifest.manifest.entries)
                let credentials = try rows.map { row -> RemoteCredentialOverview.Credential in
                    let name = try credOpen(kind: .displayName, scopeKey: record.key.key, binding: binding(row.row), text: row.name)
                    let last = fetches.filter { $0.scopeHmac == pin.scopeHmac && $0.nameHmac == row.row.nameHmac }
                        .max { $0.lastAt < $1.lastAt }
                    return .init(name: name, version: row.row.version, nameHmac: row.row.nameHmac, lastFetch: last.map {
                        .init(host: $0.deviceID, version: $0.version, at: Date(timeIntervalSince1970: TimeInterval($0.lastAt) / 1000))
                    })
                }.sorted { $0.name.lowercased() < $1.name.lowercased() }
                let scope: RemoteCredentialScope = record.project.map { .project($0) } ?? .global
                scopes.append(.init(scope: scope, label: record.label ?? record.project ?? "Global", scopeHmac: pin.scopeHmac,
                    kid: pin.kid, credentials: credentials, hosts: record.hosts.sorted()))
            }
        }
        scopes.sort { a, b in
            a.scope == .global || b.scope == .global ? a.scope == .global && b.scope != .global : a.label.lowercased() < b.label.lowercased()
        }
        let keystore = loaded.keystore
        let overviewHosts = hosts.keys.sorted().map { id -> RemoteCredentialOverview.Host in
            let state = hosts[id]!
            guard let pub = state.devicePub, let index = keystore.index, case .mine = loaded.base else {
                return .init(id: id, state: state, indexGranted: false, grantedScopes: [])
            }
            let granted = Set(scopes.filter { keystore.granted(device: id, devicePub: pub, scope: $0.scopeHmac, kid: $0.kid) }
                .map(\.scopeHmac))
            return .init(id: id, state: state,
                indexGranted: keystore.granted(device: id, devicePub: pub, scope: nil, kid: index.kid), grantedScopes: granted)
        }
        let status: RemoteCredentialOverview.Status
        switch loaded.base {
        case .empty: status = .empty
        case .mine: status = .ready
        case .foreign(_, let signer): status = .takeoverRequired(signer: signer)
        }
        return RemoteCredentialOverview(status: status, directoryCounter: loaded.base.directoryCounter, scopes: scopes,
            hosts: overviewHosts, fetchLogUnavailable: fetchLogUnavailable)
    }

    /// One value, opened with this manager's scope key after the core checks its row.
    public func value(scope: RemoteCredentialScope, name: String) async throws -> String {
        guard credNameValid(name: name) else { throw RemoteCredentialError.invalidName }
        let loaded = try await load()
        guard case .mine(let mine) = loaded.base, let index = loaded.keystore.index else { throw RemoteCredentialError.notFound }
        let scopeHmac = try credScopeHmac(indexKey: index.key, projectKey: scope.projectKey)
        guard let record = loaded.keystore.scopes[scopeHmac], let manifest = mine.manifests[scopeHmac] else {
            throw RemoteCredentialError.noScope
        }
        let nameHmac = try credNameHmac(indexKey: index.key, scopeHmac: scopeHmac, name: name)
        guard let entry = manifest.manifest.entries.first(where: { $0.nameHmac == nameHmac }) else {
            throw RemoteCredentialError.notFound
        }
        let rows = try await verifiedRows(loaded: loaded, mine: mine, scopeHmac: scopeHmac, manifest: manifest.signed, entries: [entry])
        guard let row = rows.first, let text = row.value else { throw RemoteCredentialError.notFound }
        return try credOpen(kind: .value, scopeKey: record.key.key, binding: binding(row.row), text: text)
    }

    /// Every fetch-log entry (a few pages at most).
    public func fetchLog() async throws -> [RemoteCredentialFetch] {
        var all: [RemoteCredentialFetch] = []
        var after: UInt64?
        for _ in 0..<20 {
            let page = try await station.fetches(genesis: genesis, after: after)
            all += page.entries
            guard let next = page.next, next > (after ?? 0) else { break }
            after = next
        }
        return all
    }

    /// Uploads a host's certificate with its ceremony values, as the verifying manager.
    public func uploadCertificate(device: String, certificate: RemoteCredentialCertificate) async throws {
        try await station.putDevice(genesis: genesis, device: device, body: certificate.uploadBody())
    }

    // MARK: - Writing

    /// One write as one commit. A conflict re-reads, checks against the floor and
    /// rebuilds at the next counters, with a fresh confirmation each time.
    public func apply(_ change: RemoteCredentialChange, takeover: Bool = false) async throws {
        if case .setHosts(let scope, let hosts) = change, try await onlyAdds(scope: scope, hosts: hosts) {
            return
        }
        for attempt in 0..<Self.maxCommitAttempts {
            let loaded = try await load()
            if case .foreign(_, let other) = loaded.base, !takeover { throw RemoteCredentialError.takeoverRequired(signer: other) }
            let hosts = try await hostStates(loaded.log)
            var builder = try Builder(custodian: self, loaded: loaded, hosts: hosts, retry: attempt > 0)
            try await builder.apply(change)
            let draft = try builder.finish()
            let signatures = try await signing.sign(draft.requests, summary: draft.summary)
            guard signatures.count == draft.requests.count else { throw RemoteCredentialError.cancelled }
            let finished = try zip(draft.requests, signatures).map { try $0.finish(signature: $1) }
            let body = try draft.body(finished)
            var next = draft.keystore
            next.pending = draft.pending(body: body)
            try save(next)
            do {
                let answer = try await station.commit(genesis: genesis, body: body)
                guard answer.counter == draft.directoryCounter, answer.hash == draft.directoryHash else {
                    throw RemoteCredentialStationError.invalidResponse
                }
                next.applyPending()
                try save(next)
                return
            } catch RemoteCredentialStationError.conflict {
                // The Station weighed these bytes and refused them: never resent.
                next.pending = nil
                try save(next)
                continue
            } catch let error as RemoteCredentialStationError {
                if case .rejected = error { next.pending = nil; try save(next) }
                if case .refused(400, _) = error { next.pending = nil; try save(next) }
                throw error
            }
        }
        throw RemoteCredentialError.stationKeptChanging
    }

    /// Seals and uploads every grant due to `hosts` (all current hosts when nil): the
    /// index grant to each, and each scope's to the hosts ticked for it.
    @discardableResult
    public func grantAccess(hosts only: [String]? = nil) async throws -> Int {
        let loaded = try await load()
        guard case .mine(let mine) = loaded.base, let index = loaded.keystore.index else { return 0 }
        var hosts = try await hostStates(loaded.log)
        if let only { hosts = hosts.filter { only.contains($0.key) } }
        let builder = try Builder(custodian: self, loaded: loaded, hosts: hosts, retry: false)
        let due = builder.dueGrants(index: index, scopes: loaded.keystore.scopes)
        guard !due.isEmpty else { return 0 }
        let grants = try due.map { try builder.grant($0, dirCounter: mine.directory.counter) }
        let requests = try grants.map { try request(.grant, $0.statement, log: loaded.log) }
        let summary = RemoteCredentialSummary(title: "Grant access to Atem credentials.",
            details: Builder.grantDetails(due, scopes: loaded.keystore.scopes))
        let signatures = try await signing.sign(requests, summary: summary)
        guard signatures.count == requests.count else { throw RemoteCredentialError.cancelled }
        let wires = try zip(zip(requests, signatures), grants).map { pair, grant -> [String: Any] in
            let signed = RemoteCredentialSigned(statement: grant.statement, signature: try pair.0.finish(signature: pair.1))
            return Builder.grantWire(signed: signed, sealed: grant.sealed)
        }
        try await station.grants(genesis: genesis, body: RemoteCredentialWire.encode(["v": 1, "grants": wires]))
        var keystore = try readKeystore()
        keystore.record(grants: grants.map(\.issued))
        try save(keystore)
        return grants.count
    }

    /// Ticking more hosts needs no new key: record them and send their grants.
    private func onlyAdds(scope: RemoteCredentialScope, hosts: [String]) async throws -> Bool {
        let loaded = try await load()
        guard case .mine = loaded.base, let index = loaded.keystore.index else { return false }
        let scopeHmac = try credScopeHmac(indexKey: index.key, projectKey: scope.projectKey)
        guard var record = loaded.keystore.scopes[scopeHmac] else { throw RemoteCredentialError.noScope }
        guard Set(record.hosts).isSubset(of: hosts) else { return false }
        record.hosts = Array(Set(hosts)).sorted()
        var keystore = loaded.keystore
        keystore.scopes[scopeHmac] = record
        try save(keystore)
        try await grantAccess(hosts: hosts)
        return true
    }

    // MARK: - The Station's state against the floor

    enum Base {
        case empty
        case mine(Mine)
        case foreign(readCounter: UInt64, signer: String?)

        var directoryCounter: UInt64? {
            switch self {
            case .empty: return nil
            case .mine(let mine): return mine.directory.counter
            case .foreign(let counter, _): return counter
            }
        }
    }

    struct Mine {
        let signed: RemoteCredentialSigned
        let directory: CredDirectory
        let floor: CredFloor
        let manifests: [String: (signed: RemoteCredentialSigned, manifest: CredManifest)]
    }

    struct Loaded {
        let log: MembershipLog
        let keystore: RemoteCredentialKeystore
        let state: RemoteCredentialState
        let base: Base
    }

    private func load() async throws -> Loaded {
        let log = try await membership()
        try requireSigner(log)
        var keystore = try readKeystore()
        var state = try await station.state(genesis: genesis)
        if let pending = keystore.pending {
            let hash = state.directory?.hash
            if hash == pending.directory.hash {
                keystore.applyPending()
            } else if hash == pending.base {
                // The answer to our last commit was lost before the Station applied it: the same bytes again.
                do {
                    let answer = try await station.commit(genesis: genesis, body: pending.body)
                    guard answer.counter == pending.directory.counter, answer.hash == pending.directory.hash else {
                        throw RemoteCredentialStationError.invalidResponse
                    }
                    keystore.applyPending()
                } catch RemoteCredentialStationError.conflict {
                    keystore.pending = nil
                } catch RemoteCredentialStationError.rejected {
                    keystore.pending = nil
                }
                try save(keystore)
                state = try await station.state(genesis: genesis)
            } else {
                keystore.pending = nil
            }
            try save(keystore)
        }
        let base = try classify(state, log: log, keystore: &keystore)
        try save(keystore)
        return Loaded(log: log, keystore: keystore, state: state, base: base)
    }

    private func classify(_ state: RemoteCredentialState, log: MembershipLog,
        keystore: inout RemoteCredentialKeystore) throws -> Base {
        guard let signed = state.directory else {
            if let floor = keystore.directory { throw RemoteCredentialError.withheld(floor.counter) }
            return .empty
        }
        let floor = CredFloor(counter: keystore.directory?.counter ?? 0, hash: keystore.directory?.hash)
        let checked: CredCheckedDirectory
        do {
            checked = try credCheckDirectory(log: log, floor: floor, directory: signed.cred)
        } catch AtemError.Credential(let code, let detail) {
            switch code {
            case "mismatch":
                throw RemoteCredentialError.stale(detail)
            case "signer_unknown", "signer_not_manager", "signer_not_p256", "bad_signature":
                // A lost or removed custodian's directory: unverifiable now, but hosts may
                // already hold it as their floor, so a takeover goes above its counter.
                guard case .directory(let parsed)? = try? credStatementParse(kind: .directory, statement: signed.statement),
                      parsed.account == account else { throw RemoteCredentialError.invalidStation(detail) }
                if let mine = keystore.directory, parsed.counter <= mine.counter {
                    throw RemoteCredentialError.stale("directory \(parsed.counter) isn't above this Mac's \(mine.counter)")
                }
                return .foreign(readCounter: parsed.counter, signer: parsed.signer)
            default:
                throw RemoteCredentialError.invalidStation(detail)
            }
        }
        let directory = checked.directory
        guard let hash = checked.floor.hash else { throw RemoteCredentialError.invalidStation("no floor hash") }
        keystore.directory = RemoteCredentialFloorRecord(counter: checked.floor.counter, hash: hash)
        keystore.highestDirectory = max(keystore.highestDirectory, directory.counter)
        guard directory.signer == signer, let index = keystore.index, index.kid == directory.indexKid else {
            return .foreign(readCounter: directory.counter, signer: directory.signer)
        }
        var manifests: [String: (signed: RemoteCredentialSigned, manifest: CredManifest)] = [:]
        for pin in directory.entries {
            guard let manifest = state.manifests[pin.scopeHmac] else {
                throw RemoteCredentialError.invalidStation("a pinned manifest is missing")
            }
            let pinned: CredManifestPin
            do {
                pinned = try credCheckManifest(log: log, floor: checked.floor, directory: signed.cred,
                    scopeHmac: pin.scopeHmac, manifest: manifest.cred)
            } catch AtemError.Credential(_, let detail) { throw RemoteCredentialError.invalidStation(detail) }
            guard case .pinned(let verified) = pinned else {
                throw RemoteCredentialError.invalidStation("a manifest isn't its directory's pin")
            }
            guard keystore.scopes[pin.scopeHmac]?.key.kid == pin.kid else {
                throw RemoteCredentialError.invalidStation("this Mac holds no key for a scope it signed")
            }
            if let own = keystore.manifests[pin.scopeHmac],
               verified.counter < own.counter || (verified.counter == own.counter && manifest.hash != own.hash) {
                throw RemoteCredentialError.stale("manifest \(verified.counter) isn't this Mac's \(own.counter)")
            }
            keystore.manifests[pin.scopeHmac] = RemoteCredentialFloorRecord(counter: verified.counter, hash: manifest.hash)
            keystore.highestManifest[pin.scopeHmac] = max(keystore.highestManifest[pin.scopeHmac] ?? 0, verified.counter)
            manifests[pin.scopeHmac] = (manifest, verified)
        }
        keystore.scopes = keystore.scopes.filter { manifests[$0.key] != nil }
        return .mine(Mine(signed: signed, directory: directory, floor: checked.floor, manifests: manifests))
    }

    private func requireSigner(_ log: MembershipLog) throws {
        guard log.frozen() == nil else { throw RemoteCredentialError.notManager("the device list is frozen") }
        guard let member = log.member(deviceId: signer), member.status == .active, member.kind == "native",
              member.roles.contains("manage") else {
            throw RemoteCredentialError.notManager("this device isn't a current manager of the account")
        }
        guard member.authKey.alg == .p256 else { throw RemoteCredentialError.notManager("its device-list key isn't P-256") }
    }

    func hostStates(_ log: MembershipLog) async throws -> [String: RemoteCredentialHostState] {
        let certificates = try await station.devices(genesis: genesis)
        var states: [String: RemoteCredentialHostState] = [:]
        for host in RemoteCredentialHostCheck.hosts(log) {
            states[host] = RemoteCredentialHostCheck.check(log: log, hostID: host, certificate: certificates[host], now: clock())
        }
        return states
    }

    struct VerifiedRow {
        let row: CredRow
        let value: String?
        let name: String
    }

    nonisolated func verifiedRows(loaded: Loaded, mine: Mine, scopeHmac: String, manifest: RemoteCredentialSigned,
        entries: [CredManifestEntry]) async throws -> [VerifiedRow] {
        var rows: [VerifiedRow] = []
        let names = entries.map(\.nameHmac)
        for start in stride(from: 0, to: names.count, by: RemoteCredentialWire.maxRowsPerRead) {
            let chunk = Array(names[start..<min(start + RemoteCredentialWire.maxRowsPerRead, names.count)])
            let served = try await station.rows(genesis: genesis, scope: scopeHmac, names: chunk)
            for name in chunk {
                guard let wire = served[name], let value = wire.value else {
                    throw RemoteCredentialError.invalidStation("a listed credential's row is missing")
                }
                do {
                    let row = try credCheckRow(log: loaded.log, floor: mine.floor, directory: mine.signed.cred,
                        scopeHmac: scopeHmac, manifest: manifest.cred, nameHmac: name, row: wire.row.cred,
                        valueC1: value, nameC1: wire.name)
                    rows.append(VerifiedRow(row: row, value: value, name: wire.name))
                } catch AtemError.Credential(_, let detail) { throw RemoteCredentialError.invalidStation(detail) }
            }
        }
        return rows
    }

    nonisolated func binding(_ row: CredRow) -> CredTextBinding {
        CredTextBinding(account: row.account, scopeHmac: row.scopeHmac, kid: row.kid, nameHmac: row.nameHmac, version: row.version)
    }

    nonisolated func request(_ kind: CredStatementKind, _ statement: Data, log: MembershipLog) throws -> CredStatementRequest {
        do {
            return try CredStatementRequest(log: log, kind: kind, statement: statement, signer: signer, keyId: keyID)
        } catch AtemError.Credential(let code, let detail) where code.hasPrefix("signer_") {
            throw RemoteCredentialError.notManager(detail)
        }
    }

    nonisolated func newKey(avoiding used: Set<String>) throws -> RemoteCredentialKey {
        for _ in 0..<16 {
            let kid = try random(4).map { String(format: "%02x", $0) }.joined()
            if !used.contains(kid) { return RemoteCredentialKey(kid: kid, key: try random(32)) }
        }
        throw RemoteCredentialError.refused("No unused key id could be drawn.")
    }

    // MARK: - The keystore

    func readKeystore() throws -> RemoteCredentialKeystore {
        guard let data = try storage.read() else {
            return RemoteCredentialKeystore(account: account, genesis: genesis, signer: signer)
        }
        guard let stored = try? JSONDecoder().decode(RemoteCredentialKeystore.self, from: data) else {
            throw RemoteCredentialError.keystoreUnreadable
        }
        return try stored.checked(account: account, genesis: genesis, signer: signer)
    }

    func save(_ keystore: RemoteCredentialKeystore) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        try storage.write(encoder.encode(keystore))
    }
}
