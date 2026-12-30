import AtemClient
import Foundation

/// Signs a write's statements. The shared core says which confirmation a write asks.
public protocol RemoteCredentialSigning: Sendable {
    /// The raw P-256 `r ‖ s` of each request, in order, after one fresh owner confirmation that shows `summary`.
    func sign(_ requests: [SignRequest], summary: RemoteCredentialSummary) async throws -> [Data]
    /// The same for a routine commit (purpose `credentialsRoutine`): no prompt.
    func signRoutine(_ requests: [SignRequest]) async throws -> [Data]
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

extension CredScope {
    public static let global = CredScope(kind: .global, id: nil)
    public static func host(_ id: String) -> CredScope { CredScope(kind: .host, id: id) }
    public static func group(_ id: String) -> CredScope { CredScope(kind: .group, id: id) }
    public static func repo(_ key: String) -> CredScope { CredScope(kind: .repo, id: key) }

    /// A repo's scope from a picked or typed Git remote, by `RemoteGroupRepo.key`. A `local:` key is never a scope.
    public static func repo(remote: String) throws -> CredScope {
        let text = remote.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix("local:") { throw RemoteCredentialError.localRepo }
        guard let key = RemoteGroupRepo.key(text),
              (try? credScopeHmac(indexKey: Data(repeating: 0, count: 32), scope: .repo(key))) != nil else {
            throw RemoteCredentialError.invalidRepo
        }
        return .repo(key)
    }

    var kindName: String {
        switch kind {
        case .global: return "global"
        case .host: return "host"
        case .group: return "group"
        case .repo: return "repo"
        }
    }

    init?(kindName: String, id: String?) {
        switch kindName {
        case "global": self.init(kind: .global, id: id)
        case "host": self.init(kind: .host, id: id)
        case "group": self.init(kind: .group, id: id)
        case "repo": self.init(kind: .repo, id: id)
        default: return nil
        }
    }
}

/// One change of a write, as the shared core's `CredChange` without the key material:
/// the custodian adds a scope the directory doesn't hold (with a new key) before a row
/// or the list of names is put in it, and makes the key of `newKey`.
public enum RemoteCredentialChange: Equatable, Sendable {
    /// A row: a new one, or its next version.
    case put(scope: CredScope, reference: String, content: CredContent)
    case delete(scope: CredScope, reference: String)
    /// A scope deleted with its rows.
    case deleteScope(CredScope)
    /// A scope's new key: each row sealed again at its version.
    case newKey(CredScope)
    /// The account's new index key: every scope and row written again under its new name. Beside it go only
    /// `deleteScope` and `newKey`.
    case newIndexKey
    /// The list of names, written in the same commit as the rows it describes.
    case names(CredNamesList)
    /// The agent tools.
    case tools(CredAgentTools)
    /// Session ids taken from a `sessions` row; the row goes when none is left.
    case removeSessions(scope: CredScope, reference: String, sessions: [String])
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

    public struct Row: Equatable, Sendable {
        /// A named value's name or a connection's `Service:name`, as it was written.
        public let reference: String
        public let version: UInt64
        public let nameHmac: String
        public let lastFetch: LastFetch?

        public init(reference: String, version: UInt64, nameHmac: String, lastFetch: LastFetch?) {
            self.reference = reference
            self.version = version
            self.nameHmac = nameHmac
            self.lastFetch = lastFetch
        }
    }

    public struct Scope: Equatable, Sendable {
        public let scope: CredScope
        public let scopeHmac: String
        public let kid: String
        /// Every row but the list of names and the agent tools. A host scope's row the list doesn't name is a `sessions` row.
        public let rows: [Row]

        public init(scope: CredScope, scopeHmac: String, kid: String, rows: [Row]) {
            self.scope = scope
            self.scopeHmac = scopeHmac
            self.kid = kid
            self.rows = rows
        }
    }

    public struct Host: Equatable, Sendable {
        public let id: String
        public let state: RemoteCredentialHostState
        public let indexGranted: Bool
        /// `scope_hmac`s granted at their current kid.
        public let grantedScopes: Set<String>
        /// `scope_hmac`s of the scopes whose key the device list gives this host. Empty while a group's repos
        /// can't be read.
        public let calledFor: Set<String>

        public init(id: String, state: RemoteCredentialHostState, indexGranted: Bool, grantedScopes: Set<String>,
            calledFor: Set<String>) {
            self.id = id
            self.state = state
            self.indexGranted = indexGranted
            self.grantedScopes = grantedScopes
            self.calledFor = calledFor
        }
    }

    public let status: Status
    public let directoryCounter: UInt64?
    public let names: CredNamesList
    public let scopes: [Scope]
    public let hosts: [Host]
    /// The fetch log couldn't be read; the rest is current.
    public let fetchLogUnavailable: Bool
    /// Waiting for keys from another manager: the Station's credentials verify, this device doesn't hold
    /// their keys yet, and another current manager can hand them over. `status` is then `takeoverRequired`,
    /// though they aren't started over.
    public let waitingForKeys: Bool

    public init(status: Status, directoryCounter: UInt64?, names: CredNamesList, scopes: [Scope], hosts: [Host],
        fetchLogUnavailable: Bool, waitingForKeys: Bool = false) {
        self.status = status
        self.directoryCounter = directoryCounter
        self.names = names
        self.scopes = scopes
        self.hosts = hosts
        self.fetchLogUnavailable = fetchLogUnavailable
        self.waitingForKeys = waitingForKeys
    }

    /// Grants the device list calls for that a host with a certificate doesn't hold yet.
    public var grantsDue: Int {
        guard status == .ready else { return 0 }
        return hosts.reduce(0) { count, host in
            guard host.state.devicePub != nil else { return count }
            return count + host.calledFor.subtracting(host.grantedScopes).count + (host.indexGranted ? 0 : 1)
        }
    }
}

/// A manager's credentials by Atem's `designs/credentials.md`: it reads the list of names, the
/// scopes and their rows, writes through the shared core's commit builder, and grants keys to the
/// hosts the device list gives them to. Every format, seal, version, counter and check is the
/// core's; this keeps the keystore and talks to the Station.
public actor RemoteCredentialCustodian {
    public static let namesReference = "atem.names"
    static let toolsReference = "atem.tools"
    static let maxCommitAttempts = 3

    public let account: String
    public let genesis: String
    public let signer: String
    private let keyID: String
    private let station: RemoteCredentialStation
    private let storage: RemoteCredentialKeystoreStorage
    private let membership: @Sendable () async throws -> MembershipLog
    private let listView: @Sendable (MembershipLog) async throws -> CredListView
    private let signing: RemoteCredentialSigning
    private let random: @Sendable (Int) throws -> Data
    private let clock: @Sendable () -> HostClock
    private let handedKeys: (@Sendable (MembershipLog) async throws -> [RemoteCredentialKeySet])?
    private let keysChanged: (@Sendable () -> Void)?
    private let certificates: @Sendable () async throws -> [String: RemoteCredentialCertificate]
    private let nameOf: @Sendable (String) async -> String
    /// The operations that use the keystore run one at a time: an actor's calls interleave at every await.
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    /// `listView` is the device list's part that decides who holds which key: its current hosts
    /// and its live groups with their repos (by default the current hosts and no group). It throws
    /// when it can't read them all, and the change that asked isn't made. `handedKeys` gives the
    /// key sets other managers handed to this device, asked when a key of the Station's directory
    /// isn't here. `keysChanged` runs after this device's key set changed and was saved (a commit
    /// that made, replaced or deleted a key landed, or handed keys were taken), so the app can hand
    /// the set on; it runs inside an operation, so it only starts that work. `certificates` are those of
    /// the hosts paired on this device, and `nameOf` is what the owner knows a host or a repo by, else its id.
    public init(account: String, genesis: String, signer: String, keyID: String, station: RemoteCredentialStation,
        storage: RemoteCredentialKeystoreStorage, membership: @escaping @Sendable () async throws -> MembershipLog,
        listView: @escaping @Sendable (MembershipLog) async throws -> CredListView = {
            CredListView(hosts: RemoteCredentialHostCheck.hosts($0), groups: [])
        },
        signing: RemoteCredentialSigning, random: @escaping @Sendable (Int) throws -> Data = { try RemoteCredentialCustodian.secureRandom($0) },
        clock: @escaping @Sendable () -> HostClock = { RemoteSystemClock.now() },
        handedKeys: (@Sendable (MembershipLog) async throws -> [RemoteCredentialKeySet])? = nil,
        keysChanged: (@Sendable () -> Void)? = nil,
        certificates: @escaping @Sendable () async throws -> [String: RemoteCredentialCertificate] = { [:] },
        nameOf: @escaping @Sendable (String) async -> String = { $0 }) {
        self.account = account
        self.genesis = genesis
        self.signer = signer
        self.keyID = keyID
        self.station = station
        self.storage = storage
        self.membership = membership
        self.listView = listView
        self.signing = signing
        self.random = random
        self.clock = clock
        self.handedKeys = handedKeys
        self.keysChanged = keysChanged
        self.certificates = certificates
        self.nameOf = nameOf
    }

    private func enter() async {
        if busy { await withCheckedContinuation { waiting.append($0) } } else { busy = true }
    }

    /// Hands the turn to the next waiting operation.
    private func leave() {
        if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }
    }

    public static func secureRandom(_ count: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else {
            throw RemoteCredentialError.refused("This device's random generator is unavailable.")
        }
        return Data(bytes)
    }

    // MARK: - Reading

    /// The list of names, the scopes with their rows and versions, and each host's grants.
    public func overview() async throws -> RemoteCredentialOverview {
        await enter()
        defer { leave() }
        let loaded = try await load()
        let hosts = try await hostStates(loaded.log)
        var names = CredNamesList(entries: [], defaults: [])
        var scopes: [RemoteCredentialOverview.Scope] = []
        var fetchLogUnavailable = false
        if case .mine(let mine) = loaded.base {
            var fetches: [RemoteCredentialFetch] = []
            do { fetches = try await fetchLog() } catch { fetchLogUnavailable = true }
            for pin in mine.directory.entries {
                guard let record = loaded.keystore.scopes[pin.scopeHmac], let scope = record.scope,
                      let manifest = mine.manifests[pin.scopeHmac] else { continue }
                let stored = try await storedRows(loaded, mine, scopeHmac: pin.scopeHmac,
                    names: manifest.manifest.entries.map(\.nameHmac))
                var rows: [RemoteCredentialOverview.Row] = []
                for row in stored {
                    let reference = try Self.core {
                        try credOpenName(scopeKey: record.key.key, binding: Self.binding(row.row), text: row.name)
                    }
                    if scope == .global, let kind = (try? credReference(reference: reference))?.kind, kind == .names || kind == .tools {
                        if kind == .names { names = try Self.namesList(row, key: record.key) }
                        continue
                    }
                    let last = fetches.filter { $0.scopeHmac == pin.scopeHmac && $0.nameHmac == row.row.nameHmac }
                        .max { $0.lastAt < $1.lastAt }
                    rows.append(.init(reference: reference, version: row.row.version, nameHmac: row.row.nameHmac, lastFetch: last.map {
                        .init(host: $0.deviceID, version: $0.version, at: Date(timeIntervalSince1970: TimeInterval($0.lastAt) / 1000))
                    }))
                }
                rows.sort { $0.reference.lowercased() < $1.reference.lowercased() }
                scopes.append(.init(scope: scope, scopeHmac: pin.scopeHmac, kid: pin.kid, rows: rows))
            }
        }
        // Global first, then hosts, groups and repos by id.
        func order(_ scope: CredScope) -> String { (scope.kind == .global ? "" : scope.kindName) + "/" + (scope.id ?? "") }
        scopes.sort { order($0.scope) < order($1.scope) }
        let keystore = loaded.keystore
        // A group's repos that can't be read leave the credentials readable: only a change needs them.
        let called = (try? await calledFor(loaded.log, scopes: keystore.scopes.values.compactMap(\.scope))) ?? [:]
        let overviewHosts = hosts.keys.sorted().map { id -> RemoteCredentialOverview.Host in
            let state = hosts[id]!
            guard case .mine = loaded.base, let index = keystore.index else {
                return .init(id: id, state: state, indexGranted: false, grantedScopes: [], calledFor: [])
            }
            let wanted = Set((called[id] ?? []).compactMap { try? credScopeHmac(indexKey: index.key, scope: $0) })
            guard let pub = state.devicePub else {
                return .init(id: id, state: state, indexGranted: false, grantedScopes: [], calledFor: wanted)
            }
            let granted = Set(scopes.filter { keystore.granted(device: id, devicePub: pub, scope: $0.scopeHmac, kid: $0.kid) }
                .map(\.scopeHmac))
            return .init(id: id, state: state, indexGranted: keystore.granted(device: id, devicePub: pub, scope: nil, kid: index.kid),
                grantedScopes: granted, calledFor: wanted)
        }
        let status: RemoteCredentialOverview.Status
        switch loaded.base {
        case .empty: status = .empty
        case .mine: status = .ready
        case .waiting(_, let signer), .foreign(_, let signer): status = .takeoverRequired(signer: signer)
        }
        return RemoteCredentialOverview(status: status, directoryCounter: loaded.base.directoryCounter, names: names,
            scopes: scopes, hosts: overviewHosts, fetchLogUnavailable: fetchLogUnavailable,
            waitingForKeys: loaded.base.waiting != nil)
    }

    /// The list of names: global's `atem.names` row, empty when it has none yet.
    public func names() async throws -> CredNamesList { try await namesRead().list }

    /// The list of names with the directory's counter, 0 while there is none, for the save made from it.
    public func namesRead() async throws -> (list: CredNamesList, counter: UInt64) {
        await enter()
        defer { leave() }
        let loaded = try await load()
        if let waiting = loaded.base.waiting { throw waiting }
        return (try await names(loaded), loaded.base.directoryCounter ?? 0)
    }

    /// Global's `atem.tools` row as it was read.
    struct ToolsRead: Equatable {
        /// No entries while there is no row. nil for a row that this app's core can't read.
        let tools: CredAgentTools?
        /// The row's version, 0 while there is none.
        let version: UInt64
        /// The directory's counter, nil while there is none, for the save made from this read.
        let counter: UInt64?
    }

    func toolsRead() async throws -> ToolsRead {
        await enter()
        defer { leave() }
        let loaded = try await load()
        switch loaded.base {
        case .empty, .mine: break
        case .waiting(_, let signer): throw RemoteCredentialError.waitingForKeys(signer: signer)
        case .foreign(_, let signer): throw RemoteCredentialError.takeoverRequired(signer: signer)
        }
        guard let (row, key) = try await globalRow(Self.toolsReference, loaded) else {
            return ToolsRead(tools: CredAgentTools(tools: [], rules: []), version: 0, counter: loaded.base.directoryCounter)
        }
        let tools = try Self.tools {
            try credOpenValue(scopeKey: key.key, binding: Self.binding(row.row), reference: Self.toolsReference, scope: .global, text: row.value)
        }
        return ToolsRead(tools: tools, version: row.row.version, counter: loaded.base.directoryCounter)
    }

    /// The agent tools of a row that was opened, nil when a newer app wrote what this app's core can't read.
    static func tools(_ open: () throws -> CredContent) throws -> CredAgentTools? {
        try core {
            do {
                guard case .tools(let tools) = try open() else { return nil }
                return tools
            } catch AtemError.Credential("malformed", _) { return nil }
        }
    }

    /// One credential's content, opened with this manager's scope key after the core checks its row.
    public func content(scope: CredScope, reference: String) async throws -> CredContent {
        try await contents([(scope, reference)])[0]
    }

    /// The contents of several rows, in one read of the Station's state.
    func contents(_ rows: [(scope: CredScope, reference: String)]) async throws -> [CredContent] {
        guard !rows.isEmpty else { return [] }
        await enter()
        defer { leave() }
        let loaded = try await load()
        var contents: [CredContent] = []
        for row in rows { contents.append(try await content(scope: row.scope, reference: row.reference, loaded)) }
        return contents
    }

    private func content(scope: CredScope, reference: String, _ loaded: Loaded) async throws -> CredContent {
        guard case .mine(let mine) = loaded.base, let index = loaded.keystore.index else {
            throw loaded.base.waiting ?? RemoteCredentialError.notFound
        }
        let scopeHmac = try Self.core { try credScopeHmac(indexKey: index.key, scope: scope) }
        guard let record = loaded.keystore.scopes[scopeHmac], let manifest = mine.manifests[scopeHmac] else {
            throw RemoteCredentialError.noScope
        }
        let nameHmac = try Self.core { try credNameHmac(indexKey: index.key, scopeHmac: scopeHmac, reference: reference) }
        guard manifest.manifest.entries.contains(where: { $0.nameHmac == nameHmac }),
              let row = try await storedRows(loaded, mine, scopeHmac: scopeHmac, names: [nameHmac]).first else {
            throw RemoteCredentialError.notFound
        }
        return try Self.core {
            try credOpenValue(scopeKey: record.key.key, binding: Self.binding(row.row), reference: reference, scope: scope,
                text: row.value)
        }
    }

    /// This device's credential keys, for the handoff it seals to another manager, and whether it signed
    /// the Station's directory: its keys may then be ones no other manager holds yet. Nil while it holds
    /// no index key. A state that can't be read hands the saved keys as another's.
    public func handing() async -> RemoteCredentialHanding? {
        await enter()
        defer { leave() }
        var own = false
        if let loaded = try? await load(), case .mine(let mine) = loaded.base { own = mine.directory.signer == signer }
        guard let keys = try? readKeystore().keySet() else { return nil }
        return (keys, own)
    }

    /// The keys as they are saved, without a turn: for a handoff that holds the lock other operations wait for.
    public func savedKeys() -> RemoteCredentialKeySet? { try? readKeystore().keySet() }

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

    /// The changes as one commit, built by the core from the verified state. The core says which
    /// confirmation it asks: a routine one is signed with no prompt, a fresh one asks the owner.
    /// `counter` is the directory's when what the change is made from was read, 0 for none. When another
    /// manager changed the credentials since, it throws `RemoteCredentialStoreError.stale`: nothing is
    /// built again on what the owner hasn't seen.
    /// `routineOnly` is for a change made with nobody there to confirm it: a commit that asks the
    /// owner throws instead, with nothing signed or written.
    public func apply(_ changes: [RemoteCredentialChange], readAt counter: UInt64? = nil, routineOnly: Bool = false) async throws {
        await enter()
        defer { leave() }
        let loaded = try await load()
        if let counter, counter != loaded.base.directoryCounter ?? 0 { throw RemoteCredentialStoreError.stale }
        guard try await write(changes, on: loaded, routineOnly: routineOnly) else { throw RemoteCredentialStoreError.stale }
    }

    /// Commits `changes` on `loaded`. False, with nothing changed, when another manager's commit came first.
    /// `named` are earlier lists, which name the groups that the current one no longer has. `followed` is `Called`'s.
    private func write(_ changes: [RemoteCredentialChange], on loaded: Loaded, named: [MembershipLog] = [],
        followed: Int? = nil, routineOnly: Bool = false, retry: Bool = false) async throws -> Bool {
        let draft = try await build(changes, loaded: loaded, named: named, retry: retry)
        let requests = draft.commit.signRequests()
        let signatures: [Data]
        var grants: [GrantDraft] = []
        switch draft.commit.confirmation() {
        case .routine:
            // Only a secret, ended sessions or a tick: no key is made, so no grant.
            signatures = try await signing.signRoutine(requests)
        case .fresh:
            guard !routineOnly else {
                throw RemoteCredentialError.refused("This change needs the owner's confirmation. Nothing was changed.")
            }
            grants = draft.grants
            signatures = try await signing.sign(requests + grants.map { $0.request.signRequest() }, summary: draft.summary)
        }
        guard signatures.count == requests.count + grants.count else { throw RemoteCredentialError.cancelled }
        let signed = try Self.core { try draft.commit.finish(signatures: Array(signatures.prefix(requests.count))) }
        let grantWires = try zip(grants, signatures.dropFirst(requests.count)).map { try $0.wire(signature: $1) }
        let body = try draft.body(signed, grants: grantWires)
        // Bytes the Station can never take are never kept to resend.
        guard body.count <= RemoteCredentialWire.maxCommit else { throw RemoteCredentialStationError.tooLarge }
        var next = loaded.keystore
        next.usedKids = draft.usedKids
        return try await commit(try draft.pending(body: body, grants: grants.map(\.issued), followed: followed), in: next)
    }

    /// Keeps `pending` in `keystore` and sends it. False, with nothing changed, when another manager's commit came first.
    private func commit(_ pending: RemoteCredentialPendingCommit, in keystore: RemoteCredentialKeystore) async throws -> Bool {
        var next = keystore
        next.pending = pending
        try save(next)
        switch try await send(pending, of: &next) {
        case .landed: return true
        case .refused(let error): throw error
        case .conflict(let state, let detail):
            // Nothing moved, so building again would sign other bytes at the same counters: the caller's to decide.
            guard state.directory?.hash != pending.base else {
                throw RemoteCredentialError.refused("The Station refused this change\(detail.isEmpty ? "" : " (\(detail))"). "
                    + "Its credentials are as they were; nothing was saved.")
            }
            return false
        }
    }

    private enum Sent {
        case landed
        /// A 409, and the Station's state read again doesn't hold the commit.
        case conflict(RemoteCredentialState, String)
        /// Bytes the Station can never take.
        case refused(RemoteCredentialStationError)
    }

    /// Sends the pending commit's exact bytes and settles it in `keystore`: applied once the Station
    /// holds it, dropped only when those bytes can never land. Any other failure throws and keeps it.
    private func send(_ pending: RemoteCredentialPendingCommit, of keystore: inout RemoteCredentialKeystore) async throws -> Sent {
        let sent: Sent
        do {
            let answer = try await station.commit(genesis: genesis, body: pending.body)
            guard answer.counter == pending.directory.counter, answer.hash == pending.directory.hash else {
                throw RemoteCredentialStationError.invalidResponse
            }
            sent = .landed
        } catch RemoteCredentialStationError.conflict(let detail) {
            // A 409 also answers bytes that landed before (a lost answer, sent again): read before deciding.
            let state = try await station.state(genesis: genesis)
            sent = state.directory?.hash == pending.directory.hash ? .landed : .conflict(state, detail)
        } catch let error as RemoteCredentialStationError {
            switch error {
            case .rejected, .refused(400, _), .tooLarge: sent = .refused(error)
            default: throw error
            }
        }
        if case .landed = sent { try land(&keystore) } else {
            keystore.pending = nil
            try save(keystore)
        }
        return sent
    }

    /// The pending commit is on the Station: its keys and floors become this device's, and once they
    /// are saved a key set it changed is reported.
    private func land(_ keystore: inout RemoteCredentialKeystore) throws {
        let held = keystore.keySet()?.digest
        keystore.applyPending()
        try save(keystore)
        if keystore.keySet()?.digest != held { keysChanged?() }
    }

    /// Seals and uploads every grant the device list calls for that a host with a certificate
    /// lacks: the index key, and the key of each scope the list gives that host.
    @discardableResult
    public func grant() async throws -> Int {
        await enter()
        defer { leave() }
        return try await sendGrants()
    }

    private func sendGrants() async throws -> Int {
        let loaded = try await load()
        guard case .mine(let mine) = loaded.base, let index = loaded.keystore.index else { return 0 }
        let keystore = loaded.keystore
        let hosts = try await hostStates(loaded.log)
        let called = try await calledFor(loaded.log, scopes: keystore.scopes.values.compactMap(\.scope))
        var grants: [GrantDraft] = []
        for host in called.keys.sorted() {
            guard let pub = hosts[host]?.devicePub else { continue }
            let device = CredDevice(deviceId: host, devicePub: pub)
            if !keystore.granted(device: host, devicePub: pub, scope: nil, kid: index.kid) {
                let key = try Self.core { try credKeyToGrantIndex(log: loaded.log, floor: mine.floor, directory: mine.signed.cred) }
                grants.append(try grantDraft(key, key: index, device: device, log: loaded.log))
            }
            for scope in called[host] ?? [] {
                let scopeHmac = try Self.core { try credScopeHmac(indexKey: index.key, scope: scope) }
                guard let record = keystore.scopes[scopeHmac],
                      !keystore.granted(device: host, devicePub: pub, scope: scopeHmac, kid: record.key.kid) else { continue }
                let key = try Self.core {
                    try credKeyToGrantScope(log: loaded.log, floor: mine.floor, directory: mine.signed.cred, index: index.cred,
                        scope: scope)
                }
                grants.append(try grantDraft(key, key: record.key, device: device, log: loaded.log))
            }
        }
        guard !grants.isEmpty else { return 0 }
        let summary = RemoteCredentialSummary(title: "Grant access to Atem credentials.", details: await grantDetails(grants, in: [loaded.log]))
        let signatures = try await signing.sign(grants.map { $0.request.signRequest() }, summary: summary)
        guard signatures.count == grants.count else { throw RemoteCredentialError.cancelled }
        let wires = try zip(grants, signatures).map { try $0.wire(signature: $1) }
        try await station.grants(genesis: genesis, body: RemoteCredentialWire.encode(["v": 1, "grants": wires]))
        var next = try readKeystore()
        next.record(grants: grants.map(\.issued))
        try save(next)
        return grants.count
    }

    /// What one device-list entry calls for, by the core: `before` is the list before that entry,
    /// `after` the list after it. A scope that lost a holder gets a new key and a removed
    /// group's or host's scope is deleted, in one commit; then every grant due is sent.
    /// After a host was removed that commit replaces the index key too, with every key's grants in it.
    /// `routineOnly` is for an entry applied with nobody there to confirm it: a commit that asks
    /// the owner throws with nothing changed, and no grant is sent.
    @discardableResult
    public func listChanged(before: CredListView, after: CredListView, routineOnly: Bool = false) async throws -> CredKeyChanges {
        await enter()
        defer { leave() }
        return try await changeKeys(routineOnly: routineOnly) { _, scopes in
            Called(calls: try Self.core { try credChangeCallsFor(before: before, after: after, scopes: scopes) })
        }
    }

    /// The same for the lists themselves, read through this client's `listView`.
    @discardableResult
    public func listChanged(before: MembershipLog, after: MembershipLog, routineOnly: Bool = false) async throws -> CredKeyChanges {
        await enter()
        defer { leave() }
        return try await changeKeys(routineOnly: routineOnly) { _, scopes in
            Called(calls: try await self.calls(before: before, after: after, scopes: scopes), named: [before])
        }
    }

    /// The same for an entry signed on this device: the one after the first `place` entries of `after`. It starts
    /// from an earlier one that the credentials didn't follow, if there is one, and what fails here is made up for
    /// by the next, or by `finish`.
    @discardableResult
    public func listChanged(signedAt place: Int, in after: MembershipLog) async throws -> CredKeyChanges {
        await enter()
        defer { leave() }
        var keystore = try readKeystore()
        let behind = min(keystore.behind ?? place, place)
        if keystore.behind != behind {
            keystore.behind = behind
            try save(keystore)
        }
        return try await follow(to: after)
    }

    /// Before the entry that takes `manage` from `manager` goes on `list`: what that manager signed counts only while it
    /// manages the account, so this device signs everything again, in one commit with new keys. Nothing is done when none
    /// of it is that manager's. Throws, and the entry waits, only when the owner declines or the Station can't be
    /// reached: nothing the manager wrote may hold back its own removal. The caller holds the turn on `list`.
    public func signAgain(before manager: String, leaves list: MembershipLog) async throws {
        await enter()
        defer { leave() }
        for attempt in 0..<Self.maxCommitAttempts {
            do {
                let loaded = try await load(list)
                guard case .mine(let mine) = loaded.base, try await signed(by: manager, loaded, mine) else { return }
                let keys = loaded.keystore.scopes.values.compactMap(\.scope).map(RemoteCredentialChange.newKey)
                if try await write([.newIndexKey] + keys, on: loaded, retry: attempt > 0) { return }
            } catch RemoteCredentialError.invalidStation {
                // Another write between the directory and its rows reads like this too.
            } catch {
                guard error is CancellationError || error as? RemoteCredentialError == .cancelled
                    || error as? RemoteCredentialStationError == .unavailable
                    || error as? RemoteGroupReposError == .unavailable else { return }
                throw error
            }
        }
    }

    /// Whether `manager` signed the directory, a manifest or a row.
    private func signed(by manager: String, _ loaded: Loaded, _ mine: Mine) async throws -> Bool {
        if mine.directory.signer == manager || mine.manifests.values.contains(where: { $0.manifest.signer == manager }) { return true }
        for (scopeHmac, manifest) in mine.manifests {
            let rows = try await storedRows(loaded, mine, scopeHmac: scopeHmac, names: manifest.manifest.entries.map(\.nameHmac))
            if rows.contains(where: { $0.row.signer == manager }) { return true }
        }
        return false
    }

    /// Starts the credentials over, for ones that no manager can open or sign again: a directory with no scope and a
    /// new index key, above every counter read here by the core's margin. Once it is on the Station the hosts get that
    /// key; until they have it, it is owed like an entry not followed (`finish`). The next save makes its scope.
    /// `RemoteCredentialStoreError.stale` when they can be opened after all, or another manager's commit came first.
    public func startOver() async throws {
        await enter()
        defer { leave() }
        let loaded = try await load()
        if let waiting = loaded.base.waiting { throw waiting }
        guard let read = try await lost(loaded) else { throw RemoteCredentialStoreError.stale }
        var keystore = loaded.keystore
        let index = try newKey(avoiding: Set(keystore.usedKids))
        let counter = try Self.core { try credTakeoverCounter(highestRead: max(read, keystore.directory?.counter ?? 0)) }
        let statement = try Self.core {
            try credStatementEncode(statement: .directory(directory: CredDirectory(account: account, signer: signer,
                counter: counter, indexKid: index.kid, entries: [])))
        }
        let request = try Self.core {
            try CredStatementRequest(log: loaded.log, kind: .directory, statement: statement, signer: signer, keyId: keyID)
        }
        guard let signature = try await signing.sign([request.signRequest()], summary: RemoteCredentialSummary(
            title: "Delete the saved credentials and start over with new keys.", details: [])).first else {
            throw RemoteCredentialError.cancelled
        }
        let directory = RemoteCredentialSigned(statement: statement, signature: try Self.core { try request.finish(signature: signature) })
        let base = loaded.state.directory?.hash
        let body = try RemoteCredentialWire.encode(["v": 1, "base": base ?? NSNull(), "directory": directory.wire,
            "manifests": [Any](), "rows": [Any](), "grants": [Any]()])
        // Nothing is left of what they missed before: only the hosts' grants are owed.
        let followed = loaded.log.entries().count
        keystore.behind = min(keystore.behind ?? followed, followed)
        keystore.usedKids.append(index.kid)
        let pending = RemoteCredentialPendingCommit(base: base, body: body,
            directory: RemoteCredentialFloorRecord(counter: counter, hash: directory.hash), manifests: [:], index: index,
            scopes: [:], grants: [], followed: followed)
        guard try await commit(pending, in: keystore) else { throw RemoteCredentialStoreError.stale }
        _ = try await follow(to: nil)
    }

    /// The counter of a directory that only `startOver` replaces: its keys are gone, or it or a row under it was signed
    /// by a manager that is. Nil for any other.
    private func lost(_ loaded: Loaded) async throws -> UInt64? {
        switch loaded.base {
        case .empty, .waiting: return nil
        case .foreign(let counter, _): return counter
        case .mine(let mine):
            do {
                for (scopeHmac, manifest) in mine.manifests {
                    _ = try await storedRows(loaded, mine, scopeHmac: scopeHmac, names: manifest.manifest.entries.map(\.nameHmac))
                }
                return nil
            } catch RemoteCredentialError.takeoverRequired { return mine.directory.counter }
        }
    }

    /// Whether the credentials haven't followed an entry signed on this device.
    public func unfinished() async throws -> Bool {
        await enter()
        defer { leave() }
        return try readKeystore().behind != nil
    }

    /// Makes the credentials follow the entries signed on this device that they didn't, up to the list as it is now.
    /// Nil when there are none.
    @discardableResult
    public func finish() async throws -> CredKeyChanges? {
        await enter()
        defer { leave() }
        guard try readKeystore().behind != nil else { return nil }
        return try await follow(to: nil)
    }

    /// `list`: nil for the one as it is now. Each entry signed on this device is asked about alone, since a host that
    /// was removed and paired again is in both ends of the list. The device that signed another makes its change.
    private func follow(to list: MembershipLog?) async throws -> CredKeyChanges {
        let calls = try await changeKeys(routineOnly: false) { loaded, scopes in
            let log = loaded.log, entries = (list ?? log).entries()
            // Read after the Station was: a commit whose answer was lost may have followed the entries already.
            let behind = loaded.keystore.behind ?? entries.count
            var all = CredKeyChanges(indexKey: false, newKeys: [], deleted: []), lists: [MembershipLog] = []
            let after = try MembershipLog.verify(accountId: log.accountId(), genesisHash: log.genesisHash(),
                entries: Array(entries.prefix(behind)), now: self.clock())
            for entry in entries.dropFirst(behind) {
                let before = after.snapshot()
                guard try after.extend(entries: [entry], now: self.clock()).appended == 1 else {
                    throw RemoteCredentialError.refused("An entry of the device list couldn't be read again.")
                }
                guard try RemoteCredentialHostCheck.body(entry)["signer"] as? String == self.signer else { continue }
                let one = try await self.calls(before: before, after: after, scopes: scopes)
                all.indexKey = all.indexKey || one.indexKey
                all.deleted += one.deleted.filter { !all.deleted.contains($0) }
                all.newKeys += one.newKeys.filter { !all.newKeys.contains($0) }
                lists.append(before)
            }
            all.newKeys.removeAll(where: all.deleted.contains)
            return Called(calls: all, named: lists, followed: entries.count)
        }
        var keystore = try readKeystore()
        keystore.behind = nil
        try save(keystore)
        return calls
    }

    /// What one entry calls for among `scopes`: by the core for the hosts, and every key when it takes `manage` from a
    /// member, which held them all.
    private func calls(before: MembershipLog, after: MembershipLog, scopes: [CredScope]) async throws -> CredKeyChanges {
        let (old, new) = (try await listView(before), try await listView(after))
        var calls = try Self.core { try credChangeCallsFor(before: old, after: new, scopes: scopes) }
        func managers(_ log: MembershipLog) -> Set<String> {
            Set(log.members().filter { $0.status == .active && $0.roles.contains("manage") }.map(\.deviceId))
        }
        if !managers(before).isSubset(of: managers(after)) {
            calls.indexKey = true
            calls.newKeys = scopes.filter { !calls.deleted.contains($0) }
        }
        return calls
    }

    /// What device-list entries call for, with lists that name the groups the current one no longer has. `followed`
    /// is how many entries the list has once they are followed.
    private struct Called {
        let calls: CredKeyChanges
        var named: [MembershipLog] = []
        var followed: Int?
    }

    /// `ask` says what is called for among the scopes the directory holds. It is asked only once there are credentials
    /// to change, and again when another manager changed them first.
    private func changeKeys(routineOnly: Bool, ask: (Loaded, _ scopes: [CredScope]) async throws -> Called) async throws
        -> CredKeyChanges {
        var attempt = 0, gone: [CredScope] = []
        while attempt < Self.maxCommitAttempts {
            let loaded = try await load()
            if !routineOnly { try await certify(loaded.log) }
            switch loaded.base {
            case .mine: break
            case .empty: return CredKeyChanges(indexKey: false, newKeys: [], deleted: [])
            case .waiting(_, let other): throw RemoteCredentialError.waitingForKeys(signer: other)
            case .foreign(_, let other): throw RemoteCredentialError.takeoverRequired(signer: other)
            }
            let called = try await ask(loaded, loaded.keystore.scopes.values.compactMap(\.scope)), calls = called.calls
            let deletions = calls.deleted.map(RemoteCredentialChange.deleteScope)
            var names: [RemoteCredentialChange] = []
            if !calls.deleted.isEmpty {
                let list = try await self.names(loaded), without = Self.removing(calls.deleted, from: list)
                if without != list { names = [.names(without)] }
            }
            // A commit with a new index key changes no list: the names go first, with the scopes they named, and what
            // is left is asked again.
            let first = calls.indexKey && !names.isEmpty
            let changes = first ? deletions + names
                : (calls.indexKey ? [.newIndexKey] : []) + calls.newKeys.map(RemoteCredentialChange.newKey) + deletions + names
            if !changes.isEmpty {
                do {
                    guard try await write(changes, on: loaded, named: called.named, followed: first ? nil : called.followed,
                        routineOnly: routineOnly, retry: attempt > 0) else { attempt += 1; continue }
                } catch RemoteCredentialStationError.tooLarge { throw RemoteCredentialError.tooMuchToReplace }
                if first { gone += calls.deleted; continue }
            }
            if !routineOnly { _ = try await sendGrants() }
            return CredKeyChanges(indexKey: calls.indexKey, newKeys: calls.newKeys, deleted: gone + calls.deleted)
        }
        throw RemoteCredentialError.stationKeptChanging
    }

    /// Gives the Station the certificate of each host paired on this device that it lacks: a key is sealed only to
    /// a host whose certificate it has.
    private func certify(_ log: MembershipLog) async throws {
        let held = try await certificates()
        guard !held.isEmpty else { return }
        for (host, state) in try await hostStates(log) where state.devicePub == nil {
            guard let certificate = held[host], RemoteCredentialHostCheck.check(log: log, hostID: host, certificate: certificate,
                now: clock()).devicePub != nil else { continue }
            try await station.putDevice(genesis: genesis, device: host, body: certificate.uploadBody())
        }
    }

    /// The list without the deleted scopes: a named value or an MCP server left with no scope goes, and so does a
    /// default whose credential or group went. A service's connection left with none stays listed.
    static func removing(_ deleted: [CredScope], from list: CredNamesList) -> CredNamesList {
        var entries: [CredListEntry] = []
        for var entry in list.entries {
            let had = entry.scopes.count
            entry.scopes.removeAll(where: deleted.contains)
            if entry.scopes.count == had || !entry.scopes.isEmpty || isServiceConnection(entry.reference) { entries.append(entry) }
        }
        let kept = Set(entries.map { key($0.reference) })
        let groups = Set(deleted.filter { $0.kind == .group }.compactMap(\.id))
        return CredNamesList(entries: entries, defaults: list.defaults.filter {
            kept.contains(key($0.reference)) && !($0.groupId.map(groups.contains) ?? false)
        })
    }

    // MARK: - The Station's state against the floor

    enum Base {
        case empty
        case mine(Mine)
        /// A verified directory whose keys another current manager can hand to this device.
        case waiting(readCounter: UInt64, signer: String?)
        /// Credentials that only `startOver` replaces: their keys, or the manager that signed them, are gone.
        case foreign(readCounter: UInt64, signer: String?)

        var directoryCounter: UInt64? {
            switch self {
            case .empty: return nil
            case .mine(let mine): return mine.directory.counter
            case .waiting(let counter, _), .foreign(let counter, _): return counter
            }
        }

        /// What a read or a write throws while the keys are awaited.
        var waiting: RemoteCredentialError? {
            guard case .waiting(_, let signer) = self else { return nil }
            return .waitingForKeys(signer: signer)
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

    /// `list`: the one to check at, when the caller holds its turn.
    private func load(_ list: MembershipLog? = nil) async throws -> Loaded {
        let log: MembershipLog
        if let list { log = list } else { log = try await membership() }
        try requireSigner(log)
        var keystore = try readKeystore()
        var state = try await station.state(genesis: genesis)
        if let pending = keystore.pending {
            let hash = state.directory?.hash
            if hash == pending.directory.hash {
                try land(&keystore)
            } else if hash == pending.base {
                // The answer to our last commit was lost before the Station applied it: the same bytes again.
                _ = try await send(pending, of: &keystore)
                state = try await station.state(genesis: genesis)
            }
        }
        let classified = try classify(state, log: log, keystore: &keystore)
        var base = classified.base
        var adopted = false
        if let directory = classified.lacking, let handedKeys {
            // The keys another manager handed over, then the same state once more.
            for set in try await handedKeys(log) where keystore.adopt(set, directory: directory) { adopted = true }
            if adopted { base = try classify(state, log: log, keystore: &keystore).base }
        }
        // Still pending: the state is neither its directory nor its base. A refused state (thrown above)
        // keeps it; a verified directory means its base is gone, so it can never land.
        if keystore.pending != nil, let hash = state.directory?.hash, keystore.directory?.hash == hash { keystore.pending = nil }
        try save(keystore)
        if adopted { keysChanged?() }
        return Loaded(log: log, keystore: keystore, state: state, base: base)
    }

    /// `lacking` is a verified directory this device doesn't hold every key of.
    private func classify(_ state: RemoteCredentialState, log: MembershipLog,
        keystore: inout RemoteCredentialKeystore) throws -> (base: Base, lacking: CredDirectory?) {
        guard let signed = state.directory else {
            if let floor = keystore.directory { throw RemoteCredentialError.withheld(floor.counter) }
            return (.empty, nil)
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
                // A lost or removed manager's directory: unverifiable now, and none of its keys are here.
                guard case .directory(let parsed)? = try? credStatementParse(kind: .directory, statement: signed.statement),
                      parsed.account == account else { throw RemoteCredentialError.invalidStation(detail) }
                // The one read here before its manager went is the same directory still.
                if let mine = keystore.directory, parsed.counter <= mine.counter, signed.hash != mine.hash {
                    throw RemoteCredentialError.stale("directory \(parsed.counter) isn't above this device's \(mine.counter)")
                }
                return (.foreign(readCounter: parsed.counter, signer: parsed.signer), nil)
            default:
                throw RemoteCredentialError.invalidStation(detail)
            }
        }
        let directory = checked.directory
        guard let hash = checked.floor.hash else { throw RemoteCredentialError.invalidStation("no floor hash") }
        keystore.directory = RemoteCredentialFloorRecord(counter: checked.floor.counter, hash: hash)
        // Any current manager's directory, verified above: this device goes on when it holds its keys.
        guard keystore.index?.kid == directory.indexKid,
              directory.entries.allSatisfy({ keystore.scopes[$0.scopeHmac]?.key.kid == $0.kid }) else {
            let other = log.members().contains { $0.deviceId != signer && Self.isManager($0) }
            return (other ? .waiting(readCounter: directory.counter, signer: directory.signer)
                : .foreign(readCounter: directory.counter, signer: directory.signer), directory)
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
            } catch AtemError.Credential(let code, let detail) {
                if Self.signerGone(code) { return (.foreign(readCounter: directory.counter, signer: directory.signer), nil) }
                throw RemoteCredentialError.invalidStation(detail)
            }
            guard case .pinned(let verified) = pinned else {
                throw RemoteCredentialError.invalidStation("a manifest isn't its directory's pin")
            }
            if let own = keystore.manifests[pin.scopeHmac],
               verified.counter < own.counter || (verified.counter == own.counter && manifest.hash != own.hash) {
                throw RemoteCredentialError.stale("manifest \(verified.counter) isn't this device's \(own.counter)")
            }
            keystore.manifests[pin.scopeHmac] = RemoteCredentialFloorRecord(counter: verified.counter, hash: manifest.hash)
            manifests[pin.scopeHmac] = (manifest, verified)
        }
        keystore.scopes = keystore.scopes.filter { manifests[$0.key] != nil }
        return (.mine(Mine(signed: signed, directory: directory, floor: checked.floor, manifests: manifests)), nil)
    }

    /// The core's refusal of a statement whose signer was removed, or lost `manage`.
    private static func signerGone(_ code: String) -> Bool { ["signer_unknown", "signer_not_manager"].contains(code) }

    /// A current native manager with a P-256 device-list key: the kind that signs credentials.
    private static func isManager(_ member: MemberInfo) -> Bool {
        member.status == .active && member.kind == "native" && member.roles.contains("manage") && member.authKey.alg == .p256
    }

    private func requireSigner(_ log: MembershipLog) throws {
        guard log.frozen() == nil else { throw RemoteCredentialError.notManager("the device list is frozen") }
        guard let member = log.member(deviceId: signer), member.status == .active, member.kind == "native",
              member.roles.contains("manage") else {
            throw RemoteCredentialError.notManager("this device isn't a current manager of the account")
        }
        guard member.authKey.alg == .p256 else { throw RemoteCredentialError.notManager("its device-list key isn't P-256") }
    }

    private func hostStates(_ log: MembershipLog) async throws -> [String: RemoteCredentialHostState] {
        let certificates = try await station.devices(genesis: genesis)
        var states: [String: RemoteCredentialHostState] = [:]
        for host in RemoteCredentialHostCheck.hosts(log) {
            states[host] = RemoteCredentialHostCheck.check(log: log, hostID: host, certificate: certificates[host], now: clock())
        }
        return states
    }

    /// The scopes among `scopes` whose key the device list gives each current host, by the core.
    private func calledFor(_ log: MembershipLog, scopes: [CredScope]) async throws -> [String: [CredScope]] {
        let view = try await listView(log)
        let keys = try Self.core { try credKeysCalledFor(view: view, scopes: scopes) }
        return Dictionary(keys.map { ($0.hostId, $0.scopes) }, uniquingKeysWith: { first, _ in first })
    }

    struct StoredRow {
        let row: CredRow
        let signed: RemoteCredentialSigned
        let value: String
        let name: String

        var cred: CredStoredRow { CredStoredRow(row: signed.cred, valueC1: value, nameC1: name) }
    }

    /// Rows of a pinned scope as the Station stores them, each checked by the core.
    private func storedRows(_ loaded: Loaded, _ mine: Mine, scopeHmac: String, names: [String]) async throws -> [StoredRow] {
        guard let manifest = mine.manifests[scopeHmac] else { throw RemoteCredentialError.noScope }
        var rows: [StoredRow] = []
        for start in stride(from: 0, to: names.count, by: RemoteCredentialWire.maxRowsPerRead) {
            let chunk = Array(names[start..<min(start + RemoteCredentialWire.maxRowsPerRead, names.count)])
            let served = try await station.rows(genesis: genesis, scope: scopeHmac, names: chunk)
            for name in chunk {
                guard let wire = served[name], let value = wire.value else {
                    throw RemoteCredentialError.invalidStation("a listed credential's row is missing")
                }
                do {
                    let row = try credCheckRow(log: loaded.log, floor: mine.floor, directory: mine.signed.cred,
                        scopeHmac: scopeHmac, manifest: manifest.signed.cred, nameHmac: name, row: wire.row.cred,
                        valueC1: value, nameC1: wire.name)
                    rows.append(StoredRow(row: row, signed: wire.row, value: value, name: wire.name))
                } catch AtemError.Credential(let code, let detail) {
                    throw Self.signerGone(code) ? RemoteCredentialError.takeoverRequired(signer: mine.directory.signer)
                        : .invalidStation(detail)
                }
            }
        }
        return rows
    }

    private func names(_ loaded: Loaded) async throws -> CredNamesList {
        guard let (row, key) = try await globalRow(Self.namesReference, loaded) else { return CredNamesList(entries: [], defaults: []) }
        return try Self.namesList(row, key: key)
    }

    /// Global's row of one of Atem's own lists, with global's key. Nil when there is none yet.
    private func globalRow(_ reference: String, _ loaded: Loaded) async throws -> (StoredRow, RemoteCredentialKey)? {
        guard case .mine(let mine) = loaded.base, let index = loaded.keystore.index else { return nil }
        let scopeHmac = try Self.core { try credScopeHmac(indexKey: index.key, scope: .global) }
        let nameHmac = try Self.core { try credNameHmac(indexKey: index.key, scopeHmac: scopeHmac, reference: reference) }
        guard let record = loaded.keystore.scopes[scopeHmac],
              mine.manifests[scopeHmac]?.manifest.entries.contains(where: { $0.nameHmac == nameHmac }) == true,
              let row = try await storedRows(loaded, mine, scopeHmac: scopeHmac, names: [nameHmac]).first else { return nil }
        return (row, record.key)
    }

    private static func namesList(_ row: StoredRow, key: RemoteCredentialKey) throws -> CredNamesList {
        let content = try core {
            try credOpenValue(scopeKey: key.key, binding: binding(row.row), reference: namesReference, scope: .global, text: row.value)
        }
        guard case .names(let list) = content else { throw RemoteCredentialError.invalidStation("the list of names isn't one") }
        return list
    }

    static func binding(_ row: CredRow) -> CredTextBinding {
        CredTextBinding(account: row.account, scopeHmac: row.scopeHmac, kid: row.kid, nameHmac: row.nameHmac, version: row.version)
    }

    /// A core call, its refusals in this client's words.
    static func core<T>(_ call: () throws -> T) throws -> T {
        do {
            return try call()
        } catch AtemError.Credential(let code, let detail) {
            if code.hasPrefix("signer_") { throw RemoteCredentialError.notManager(detail) }
            if code == "not_listed" { throw RemoteCredentialError.notFound }
            if code == "too_large" { throw RemoteCredentialStationError.tooLarge }
            throw RemoteCredentialError.refused(detail)
        }
    }

    private func newKey(avoiding used: Set<String>) throws -> RemoteCredentialKey {
        for _ in 0..<16 {
            let kid = try random(4).map { String(format: "%02x", $0) }.joined()
            if !used.contains(kid) { return RemoteCredentialKey(kid: kid, key: try random(32)) }
        }
        throw RemoteCredentialError.refused("No unused key id could be drawn.")
    }

    // MARK: - A commit

    struct GrantDraft {
        let sealed: CredSealedGrant
        let request: CredStatementRequest
        let issued: RemoteCredentialIssuedGrant
        let scope: CredScope?

        func wire(signature: Data) throws -> [String: Any] {
            let signed = RemoteCredentialSigned(statement: request.statementBytes(),
                signature: try RemoteCredentialCustodian.core { try request.finish(signature: signature) })
            return ["signed": signed.wire, "encapped_key": sealed.encappedKey.base64EncodedString(),
                "ciphertext": sealed.ciphertext.base64EncodedString()]
        }
    }

    struct Draft {
        let commit: CredCommit
        let base: String?
        /// The index key, the scopes and their keys once the commit lands.
        let index: RemoteCredentialKey
        let scopes: [String: RemoteCredentialScopeRecord]
        let usedKids: [String]
        let grants: [GrantDraft]
        let summary: RemoteCredentialSummary

        /// The commit's exact bytes; `signed` follow the commit's statements: rows, manifests, the directory.
        func body(_ signed: [CredSigned], grants: [[String: Any]]) throws -> Data {
            let rows = commit.rows()
            guard signed.count == rows.count + commit.manifests().count + 1, let directory = signed.last else {
                throw RemoteCredentialError.refused("The commit's statements don't match its signatures.")
            }
            func wire(_ statement: CredSigned) -> [String: Any] {
                RemoteCredentialSigned(statement: statement.statement, signature: statement.signature).wire
            }
            let rowWires = zip(rows, signed).map { ["row": wire($1), "value": $0.valueC1, "name": $0.nameC1] as [String: Any] }
            return try RemoteCredentialWire.encode(["v": 1, "base": base ?? NSNull(), "directory": wire(directory),
                "manifests": signed[rows.count..<(signed.count - 1)].map(wire), "rows": rowWires, "grants": grants])
        }

        func pending(body: Data, grants: [RemoteCredentialIssuedGrant], followed: Int?) throws -> RemoteCredentialPendingCommit {
            let statement = commit.directory()
            guard case .directory(let directory) = try RemoteCredentialCustodian.core({
                try credStatementParse(kind: .directory, statement: statement)
            }) else { throw RemoteCredentialError.refused("The commit has no directory.") }
            var floors: [String: RemoteCredentialFloorRecord] = [:]
            for manifest in commit.manifests() {
                if case .manifest(let parsed)? = try? credStatementParse(kind: .manifest, statement: manifest) {
                    floors[parsed.scopeHmac] = RemoteCredentialFloorRecord(counter: parsed.counter,
                        hash: credStatementHash(statement: manifest))
                }
            }
            return RemoteCredentialPendingCommit(base: base, body: body,
                directory: RemoteCredentialFloorRecord(counter: directory.counter, hash: credStatementHash(statement: statement)),
                manifests: floors, index: index, scopes: scopes, grants: grants, followed: followed)
        }
    }

    /// The core's commit for `changes` on the verified state: the scopes it touches with the
    /// stored rows the core asks for, a new key for each scope added or given one, and the
    /// grants of the keys it makes, or names again, to the hosts the device list gives them to.
    private func build(_ changes: [RemoteCredentialChange], loaded: Loaded, named: [MembershipLog], retry: Bool) async throws -> Draft {
        var used = Set(loaded.keystore.usedKids)
        var drawn: [String] = []
        func fresh() throws -> RemoteCredentialKey {
            let key = try newKey(avoiding: used)
            used.insert(key.kid)
            drawn.append(key.kid)
            return key
        }
        let index: RemoteCredentialKey
        var mine: Mine?
        var scopes: [String: RemoteCredentialScopeRecord] = [:]
        switch loaded.base {
        case .empty:
            index = try fresh()
        case .mine(let held):
            guard let key = loaded.keystore.index else { throw RemoteCredentialError.keystoreUnreadable }
            index = key
            mine = held
            scopes = loaded.keystore.scopes
        case .waiting(_, let other):
            throw RemoteCredentialError.waitingForKeys(signer: other)
        case .foreign(_, let other):
            throw RemoteCredentialError.takeoverRequired(signer: other)
        }
        func hmac(_ scope: CredScope) throws -> String { try Self.core { try credScopeHmac(indexKey: index.key, scope: scope) } }
        /// The `name_hmac` of `reference` when the scope's committed manifest lists it.
        func listed(_ scopeHmac: String, _ reference: String) throws -> String? {
            let name = try Self.core { try credNameHmac(indexKey: index.key, scopeHmac: scopeHmac, reference: reference) }
            return mine?.manifests[scopeHmac]?.manifest.entries.contains { $0.nameHmac == name } == true ? name : nil
        }

        var added: [CredChange] = []
        var core: [CredChange] = []
        var lines: [String] = []
        var nextIndex: RemoteCredentialKey?
        /// Committed scopes whose state the commit needs, each with the stored rows it needs.
        var states: [String: Set<String>] = [:]
        var needsList = false
        /// A scope a row or the list goes in: added with a new key when the directory doesn't hold it.
        func target(_ scope: CredScope) throws -> String {
            let scopeHmac = try hmac(scope)
            if scopes[scopeHmac] == nil {
                let key = try fresh()
                scopes[scopeHmac] = RemoteCredentialScopeRecord(scope, key: key)
                added.append(.addScope(scope: scope, key: key.cred))
            } else if mine?.manifests[scopeHmac] != nil, states[scopeHmac] == nil {
                states[scopeHmac] = []
            }
            return scopeHmac
        }
        let lists = [loaded.log] + named
        func held(_ scope: CredScope) throws -> String {
            let scopeHmac = try hmac(scope)
            guard mine?.manifests[scopeHmac] != nil, scopes[scopeHmac] != nil else { throw RemoteCredentialError.noScope }
            return scopeHmac
        }
        for change in changes {
            switch change {
            case .put(let scope, let reference, let content):
                let scopeHmac = try target(scope)
                // The committed row lets the core see that only a connection's secret changed.
                if let name = try listed(scopeHmac, reference) { states[scopeHmac]?.insert(name) }
                core.append(.put(scope: scope, reference: reference, content: content))
                if RemoteMcpServer.name(in: reference) != nil {
                    lines.append("Save \(RemoteMcpServer.label(reference)) for \(await place(scope, in: lists)).")
                } else {
                    lines.append("Save \(reference) in \(await title(scope, in: lists)).")
                }
                needsList = true
            case .delete(let scope, let reference):
                let scopeHmac = try held(scope)
                if states[scopeHmac] == nil { states[scopeHmac] = [] }
                core.append(.delete(scope: scope, reference: reference))
                if RemoteMcpServer.name(in: reference) != nil {
                    lines.append("Delete \(RemoteMcpServer.label(reference)) from \(await place(scope, in: lists)).")
                } else {
                    lines.append("Delete \(reference) from \(await title(scope, in: lists)).")
                }
                needsList = true
            case .deleteScope(let scope):
                let scopeHmac = try held(scope)
                scopes.removeValue(forKey: scopeHmac)
                states.removeValue(forKey: scopeHmac)
                core.append(.deleteScope(scope: scope))
                lines.append("Delete \(await title(scope, in: lists)) and its credentials.")
                needsList = true
            case .newKey(let scope):
                let scopeHmac = try held(scope)
                let key = try fresh()
                scopes[scopeHmac] = RemoteCredentialScopeRecord(scope, key: key)
                states[scopeHmac] = Set(mine?.manifests[scopeHmac]?.manifest.entries.map(\.nameHmac) ?? [])
                core.append(.newKey(scope: scope, key: key.cred))
                lines.append("Give \(await title(scope, in: lists)) a new key and seal its credentials again.")
            case .newIndexKey:
                let key = try fresh()
                nextIndex = key
                core.append(.newIndexKey(key: key.cred))
                lines.append("Replace the key that names this account's credentials.")
            case .names(let list):
                _ = try target(.global)
                core.append(.names(list: list))
                lines.append("Update the list of names.")
                needsList = true
            case .tools(let tools):
                let scopeHmac = try target(.global)
                // The core compares them with the committed ones.
                if let name = try listed(scopeHmac, Self.toolsReference) { states[scopeHmac]?.insert(name) }
                core.append(.tools(tools: tools))
                lines.append("Save the agent tools.")
            case .removeSessions(let scope, let reference, let sessions):
                let scopeHmac = try held(scope)
                guard let name = try listed(scopeHmac, reference) else { throw RemoteCredentialError.notFound }
                states[scopeHmac, default: []].insert(name)
                core.append(.removeSessions(scope: scope, reference: reference, sessions: sessions))
                lines.append("End \(sessions.count) session(s) of \(reference) on \(await title(scope, in: lists)).")
            }
        }
        if needsList {
            // A commit that changes a row, a scope or the list is built on the stored list of names.
            let global = try hmac(.global)
            if mine?.manifests[global] != nil, scopes[global] != nil {
                states[global, default: []].formUnion(try listed(global, Self.namesReference).map { [$0] } ?? [])
            }
        }

        if nextIndex != nil {
            // It names every scope and row again, those of a deleted scope too, so the core is given them all.
            for (scopeHmac, manifest) in mine?.manifests ?? [:] {
                states[scopeHmac] = Set(manifest.manifest.entries.map(\.nameHmac))
            }
        }

        var input = CredCommitInput(signer: signer, index: index.cred, floor: mine?.floor ?? CredFloor(counter: 0, hash: nil),
            directory: mine?.signed.cred, scopes: [])
        if let mine {
            for scopeHmac in states.keys.sorted() {
                // The key the committed manifest names: a new key replaces it only once the commit lands.
                guard let record = loaded.keystore.scopes[scopeHmac], let scope = record.scope,
                      let manifest = mine.manifests[scopeHmac] else { throw RemoteCredentialError.noScope }
                let rows = try await storedRows(loaded, mine, scopeHmac: scopeHmac, names: states[scopeHmac]!.sorted())
                input.scopes.append(CredScopeState(scope: scope, key: record.key.cred, manifest: manifest.signed.cred,
                    rows: rows.map(\.cred)))
            }
        }
        let log = loaded.log
        let commit = try Self.core { try CredCommit(log: log, input: input, changes: added + core, keyId: keyID) }

        let landed = nextIndex ?? index
        if nextIndex != nil {
            scopes = Dictionary(uniqueKeysWithValues: try scopes.values.compactMap { record in
                try record.scope.map { scope in (try Self.core { try credScopeHmac(indexKey: landed.key, scope: scope) }, record) }
            })
        }
        var grants: [GrantDraft] = []
        let keys = commit.grants()
        if !keys.isEmpty {
            let hosts = try await hostStates(log)
            let called = try await calledFor(log, scopes: scopes.values.compactMap(\.scope))
            for key in keys {
                let material = key.scopeHmac.flatMap { scopes[$0]?.key } ?? landed
                for host in called.keys.sorted() {
                    guard let pub = hosts[host]?.devicePub, key.scope.map({ called[host]?.contains($0) == true }) ?? true else {
                        continue
                    }
                    grants.append(try grantDraft(key, key: material, device: CredDevice(deviceId: host, devicePub: pub), log: log))
                }
            }
        }
        var details = Array(lines.dropFirst()) + (await grantDetails(grants, in: lists))
        if retry { details.insert("The Station changed while saving; approve again.", at: 0) }
        return Draft(commit: commit, base: loaded.state.directory?.hash, index: landed, scopes: scopes,
            usedKids: loaded.keystore.usedKids + drawn, grants: grants,
            summary: RemoteCredentialSummary(title: lines.first ?? "Change Atem credentials.", details: details))
    }

    /// One key sealed to one host by the core, with its statement to sign.
    private func grantDraft(_ grant: CredKeyToGrant, key: RemoteCredentialKey, device: CredDevice,
        log: MembershipLog) throws -> GrantDraft {
        let toSign = try Self.core { try credGrantRequest(log: log, signer: signer, grant: grant, key: key.cred, device: device) }
        let request = try Self.core {
            try CredStatementRequest(log: log, kind: .grant, statement: toSign.statement, signer: signer, keyId: keyID)
        }
        return GrantDraft(sealed: toSign.sealed, request: request, issued: RemoteCredentialIssuedGrant(device: device.deviceId,
            devicePub: device.devicePub, type: grant.grantType == .index ? "index" : "scope", scope: grant.scopeHmac,
            kid: grant.kid, dirCounter: grant.dirCounter), scope: grant.scope)
    }

    private func grantDetails(_ grants: [GrantDraft], in lists: [MembershipLog]) async -> [String] {
        var byHost: [String: [String]] = [:]
        for grant in grants {
            var title = "the credential index"
            if let scope = grant.scope { title = await self.title(scope, in: lists) }
            byHost[grant.issued.device, default: []].append(title)
        }
        var lines: [String] = []
        for host in byHost.keys.sorted() {
            lines.append("Grants \(await nameOf(host)): \(byHost[host]!.joined(separator: ", ")).")
        }
        return lines
    }

    /// The same where a page says who can use something: "every host" for Global.
    private func place(_ scope: CredScope, in lists: [MembershipLog]) async -> String {
        scope == .global ? "every host" : await title(scope, in: lists)
    }

    /// A scope as the owner knows it: `Global`, or a host, a group or a repo by name, else by its id.
    private func title(_ scope: CredScope, in lists: [MembershipLog]) async -> String {
        let id = scope.id ?? ""
        switch scope.kind {
        case .global: return "Global"
        case .host: return "host \(await nameOf(id))"
        case .group:
            let name = lists.lazy.compactMap { $0.groups().first { $0.id == id }?.name }.first
            return "group \(name ?? id)"
        case .repo: return await nameOf(id)
        }
    }

    // MARK: - The keystore

    private func readKeystore() throws -> RemoteCredentialKeystore {
        guard let data = try storage.read() else {
            return RemoteCredentialKeystore(account: account, genesis: genesis, signer: signer)
        }
        guard let stored = try? JSONDecoder().decode(RemoteCredentialKeystore.self, from: data) else {
            throw RemoteCredentialError.keystoreUnreadable
        }
        return try stored.checked(account: account, genesis: genesis, signer: signer)
    }

    private func save(_ keystore: RemoteCredentialKeystore) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        try storage.write(encoder.encode(keystore))
    }
}
