import AtemClient
import Foundation

extension RemoteCredentialCustodian {
    struct DueGrant {
        let device: String
        let devicePub: Data
        let type: CredGrantType
        let scope: String?
        let kid: String
        let key: Data
    }

    struct GrantStatement {
        let statement: Data
        let sealed: CredSealedGrant
        let issued: RemoteCredentialIssuedGrant
    }

    struct RowStatement {
        let statement: Data
        let value: String
        let name: String
    }

    /// A write's statements, before their signatures.
    struct Draft {
        let requests: [CredStatementRequest]
        let summary: RemoteCredentialSummary
        /// Counters, versions and kids already raised: they never restart, even if this commit never lands.
        let keystore: RemoteCredentialKeystore
        let base: String?
        let directoryCounter: UInt64
        let directoryHash: String
        let directory: Data
        let manifests: [(scope: String, statement: Data)]
        let rows: [RowStatement]
        let grants: [GrantStatement]
        let index: RemoteCredentialKey
        let scopes: [String: RemoteCredentialScopeRecord]

        /// The commit's exact bytes; `signatures` follow `requests`: rows, manifests, the directory, grants.
        func body(_ signatures: [Data]) throws -> Data {
            var next = signatures.makeIterator()
            func signed(_ statement: Data) -> [String: Any] {
                RemoteCredentialSigned(statement: statement, signature: next.next() ?? Data()).wire
            }
            let rowWires = rows.map { ["row": signed($0.statement), "value": $0.value, "name": $0.name] as [String: Any] }
            let manifestWires = manifests.map { signed($0.statement) }
            let directoryWire = signed(directory)
            let grantWires = grants.map { Builder.grantWire(signed: RemoteCredentialSigned(statement: $0.statement,
                signature: next.next() ?? Data()), sealed: $0.sealed) }
            return try RemoteCredentialWire.encode(["v": 1, "base": base ?? NSNull(), "directory": directoryWire,
                "manifests": manifestWires, "rows": rowWires, "grants": grantWires])
        }

        func pending(body: Data) -> RemoteCredentialPendingCommit {
            var floors: [String: RemoteCredentialFloorRecord] = [:]
            for manifest in manifests {
                if case .manifest(let parsed)? = try? credStatementParse(kind: .manifest, statement: manifest.statement) {
                    floors[manifest.scope] = RemoteCredentialFloorRecord(counter: parsed.counter,
                        hash: credStatementHash(statement: manifest.statement))
                }
            }
            return RemoteCredentialPendingCommit(base: base, body: body,
                directory: RemoteCredentialFloorRecord(counter: directoryCounter, hash: directoryHash),
                manifests: floors, index: index, scopes: scopes, grants: grants.map(\.issued))
        }
    }

    struct Builder {
        let custodian: RemoteCredentialCustodian
        let loaded: Loaded
        let hosts: [String: RemoteCredentialHostState]
        var keystore: RemoteCredentialKeystore
        var index: RemoteCredentialKey
        var scopes: [String: RemoteCredentialScopeRecord]
        var pins: [String: CredDirectoryPin]
        let current: [String: CredManifest]
        var manifests: [String: (manifest: CredManifest, statement: Data)] = [:]
        var rows: [String: [(row: CredRow, value: String, name: String)]] = [:]
        /// The verified directory counter this write builds on (a takeover's: the one it read).
        let dirBase: UInt64
        let directoryCounter: UInt64
        var title = ""
        var details: [String] = []

        init(custodian: RemoteCredentialCustodian, loaded: Loaded, hosts: [String: RemoteCredentialHostState],
            retry: Bool) throws {
            self.custodian = custodian
            self.loaded = loaded
            self.hosts = hosts
            keystore = loaded.keystore
            let used = Set(keystore.usedKids)
            switch loaded.base {
            case .empty:
                index = try custodian.newKey(avoiding: used)
                scopes = [:]; pins = [:]; current = [:]
                dirBase = 0
                directoryCounter = keystore.highestDirectory + 1
                try Self.counter(keystore.highestDirectory, directoryCounter)
            case .mine(let mine):
                guard let held = keystore.index else { throw RemoteCredentialError.keystoreUnreadable }
                index = held
                scopes = keystore.scopes
                pins = Dictionary(uniqueKeysWithValues: mine.directory.entries.map { ($0.scopeHmac, $0) })
                current = mine.manifests.mapValues { $0.manifest }
                dirBase = mine.directory.counter
                let highest = max(mine.directory.counter, keystore.highestDirectory)
                directoryCounter = highest + 1
                try Self.counter(highest, directoryCounter)
            case .foreign(let read, _):
                // A takeover: new keys, at least 2^32 above what the Station may have withheld.
                index = try custodian.newKey(avoiding: used)
                scopes = [:]; pins = [:]; current = [:]
                dirBase = read
                do { directoryCounter = try credTakeoverCounter(highestRead: max(read, keystore.highestDirectory)) }
                catch AtemError.Credential(_, let detail) { throw RemoteCredentialError.refused(detail) }
                details.append("This Mac takes over the account's credentials with new keys: the earlier ones can't be read here and must be entered again.")
            }
            if !keystore.usedKids.contains(index.kid) { keystore.usedKids.append(index.kid) }
            keystore.highestDirectory = directoryCounter
            if retry { details.insert("The Station changed while saving; approve again.", at: 0) }
        }

        /// A scope holds one of these, never both (Atem refuses a scope with both).
        static let keyNames = ["ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN"]

        static func counter(_ highest: UInt64, _ counter: UInt64) throws {
            do { try credCheckCounter(highestVerified: highest, counter: counter) }
            catch AtemError.Credential(_, let detail) { throw RemoteCredentialError.refused(detail) }
        }

        private mutating func freshKey() throws -> RemoteCredentialKey {
            let key = try custodian.newKey(avoiding: Set(keystore.usedKids + [index.kid]))
            keystore.usedKids.append(key.kid)
            return key
        }

        /// A scope's entries as this write has them so far.
        private func entries(_ scopeHmac: String) -> [CredManifestEntry]? {
            manifests[scopeHmac]?.manifest.entries ?? current[scopeHmac]?.entries
        }

        private func label(_ scopeHmac: String, _ scope: RemoteCredentialScope) -> String {
            scopes[scopeHmac]?.label ?? scope.projectKey ?? "Global"
        }

        mutating func apply(_ change: RemoteCredentialChange) async throws {
            switch change {
            case .put(let scope, let label, let name, let value, let hosts):
                try put(scope: scope, label: label, name: name, value: value, hosts: hosts)
            case .delete(let scope, let name):
                if case .foreign = loaded.base { throw RemoteCredentialError.noScope }
                guard credNameValid(name: name) else { throw RemoteCredentialError.invalidName }
                let scopeHmac = try credScopeHmac(indexKey: index.key, projectKey: scope.projectKey)
                guard let record = scopes[scopeHmac], let entries = entries(scopeHmac) else { throw RemoteCredentialError.noScope }
                let nameHmac = try credNameHmac(indexKey: index.key, scopeHmac: scopeHmac, name: name)
                guard entries.contains(where: { $0.nameHmac == nameHmac }) else { throw RemoteCredentialError.notFound }
                try setManifest(scopeHmac, kid: record.key.kid, entries: entries.filter { $0.nameHmac != nameHmac })
                title = "Delete \(name) from \(self.label(scopeHmac, scope))."
            case .removeScope(let scope):
                if case .foreign = loaded.base { throw RemoteCredentialError.noScope }
                let scopeHmac = try credScopeHmac(indexKey: index.key, projectKey: scope.projectKey)
                guard scopes[scopeHmac] != nil, let manifest = current[scopeHmac] else { throw RemoteCredentialError.noScope }
                title = "Remove the scope \(self.label(scopeHmac, scope)) and its \(manifest.entries.count) credential(s)."
                pins.removeValue(forKey: scopeHmac)
                scopes.removeValue(forKey: scopeHmac)
            case .setHosts(let scope, let wanted):
                try await rotate(scope: scope, hosts: wanted)
            case .batch(let changes):
                var names: [String] = []
                for change in changes {
                    guard case .put(let scope, let label, let name, let value, let hosts) = change else {
                        throw RemoteCredentialError.refused("Only additions and updates can be saved together.")
                    }
                    try put(scope: scope, label: label, name: name, value: value, hosts: hosts)
                    names.append(name)
                }
                title = "Save \(names.count) credential(s): \(names.joined(separator: ", "))."
            }
        }

        private mutating func put(scope: RemoteCredentialScope, label: String?, name: String, value: String, hosts wanted: [String]) throws {
            guard credNameValid(name: name) else { throw RemoteCredentialError.invalidName }
            guard (1...65_536).contains(value.utf8.count), !value.utf8.contains(0) else { throw RemoteCredentialError.invalidValue }
            if name == "ANTHROPIC_BASE_URL", !credBaseUrlValid(value: value) { throw RemoteCredentialError.invalidURL }
            if Self.keyNames.contains(name), !credKeyValid(value: value) {
                throw RemoteCredentialError.refused("\(name) must be 1 to 4,096 bytes of visible ASCII.")
            }
            let scopeHmac = try credScopeHmac(indexKey: index.key, projectKey: scope.projectKey)
            var record: RemoteCredentialScopeRecord
            if let held = scopes[scopeHmac] {
                record = held
            } else {
                record = RemoteCredentialScopeRecord(project: scope.projectKey,
                    label: scope.projectKey == nil ? nil : (label?.isEmpty == false ? label : scope.projectKey),
                    key: try freshKey(), hosts: Array(Set(wanted.filter { hosts[$0] != nil })).sorted())
            }
            var entries = self.entries(scopeHmac) ?? []
            let nameHmac = try credNameHmac(indexKey: index.key, scopeHmac: scopeHmac, name: name)
            if let other = Self.keyNames.first(where: { Self.keyNames.contains(name) && $0 != name }), entries.contains(where: { $0.nameHmac == (try? credNameHmac(indexKey: index.key, scopeHmac: scopeHmac, name: other)) }) {
                throw RemoteCredentialError.refused("This scope already holds \(other). Keep one of ANTHROPIC_API_KEY and ANTHROPIC_AUTH_TOKEN.")
            }
            let existing = entries.first { $0.nameHmac == nameHmac }
            let version = max(existing?.version ?? 0, keystore.versions[scopeHmac]?[nameHmac] ?? 0) + 1
            let sealed = try seal(record.key, scopeHmac: scopeHmac, nameHmac: nameHmac, version: version, value: value, name: name)
            keystore.versions[scopeHmac, default: [:]][nameHmac] = version
            entries.removeAll { $0.nameHmac == nameHmac }
            entries.append(CredManifestEntry(nameHmac: nameHmac, version: version, ctHash: sealed.row.ctHash))
            rows[scopeHmac, default: []].removeAll { $0.row.nameHmac == nameHmac }
            rows[scopeHmac, default: []].append(sealed)
            scopes[scopeHmac] = record
            try setManifest(scopeHmac, kid: record.key.kid, entries: entries)
            let where_ = record.label ?? record.project ?? "Global"
            title = existing == nil ? "Add \(name) to \(where_)." : "Update \(name) in \(where_) (version \(version))."
        }

        /// Unticking a host: a new scope key, every value re-encrypted at its version,
        /// and the remaining hosts' grants at the new kid in the same commit.
        private mutating func rotate(scope: RemoteCredentialScope, hosts wanted: [String]) async throws {
            guard case .mine(let mine) = loaded.base else { throw RemoteCredentialError.noScope }
            let scopeHmac = try credScopeHmac(indexKey: index.key, projectKey: scope.projectKey)
            guard let old = scopes[scopeHmac], let manifest = mine.manifests[scopeHmac] else { throw RemoteCredentialError.noScope }
            let key = try freshKey()
            let held = try await custodian.verifiedRows(loaded: loaded, mine: mine, scopeHmac: scopeHmac,
                manifest: manifest.signed, entries: manifest.manifest.entries)
            var entries: [CredManifestEntry] = []
            for row in held {
                let binding = custodian.binding(row.row)
                guard let text = row.value else { throw RemoteCredentialError.invalidStation("a row without its value") }
                let value = try credOpen(kind: .value, scopeKey: old.key.key, binding: binding, text: text)
                let name = try credOpen(kind: .displayName, scopeKey: old.key.key, binding: binding, text: row.name)
                let sealed = try seal(key, scopeHmac: scopeHmac, nameHmac: row.row.nameHmac, version: row.row.version,
                    value: value, name: name)
                rows[scopeHmac, default: []].append(sealed)
                entries.append(CredManifestEntry(nameHmac: row.row.nameHmac, version: row.row.version, ctHash: sealed.row.ctHash))
            }
            let removed = Set(old.hosts).subtracting(wanted).sorted()
            scopes[scopeHmac] = RemoteCredentialScopeRecord(project: old.project, label: old.label, key: key,
                hosts: Array(Set(wanted)).sorted())
            try setManifest(scopeHmac, kid: key.kid, entries: entries)
            title = "Remove \(removed.joined(separator: ", ")) from \(label(scopeHmac, scope))."
            details.append("The scope gets a new key and its \(entries.count) credential(s) are encrypted again.")
        }

        private func seal(_ key: RemoteCredentialKey, scopeHmac: String, nameHmac: String, version: UInt64,
            value: String, name: String) throws -> (row: CredRow, value: String, name: String) {
            let binding = CredTextBinding(account: custodian.account, scopeHmac: scopeHmac, kid: key.kid, nameHmac: nameHmac, version: version)
            let valueText = try credSeal(kind: .value, scopeKey: key.key, binding: binding, plaintext: value)
            let nameText = try credSeal(kind: .displayName, scopeKey: key.key, binding: binding, plaintext: name)
            let row = CredRow(account: custodian.account, signer: custodian.signer, scopeHmac: scopeHmac, kid: key.kid,
                nameHmac: nameHmac, version: version, ctHash: credCtHash(text: valueText), nameCtHash: credCtHash(text: nameText))
            return (row, valueText, nameText)
        }

        /// A pinned scope's next manifest is one counter up from its highest. Any other scope
        /// (new, or listed again after a removal) starts at the counter of the directory that
        /// lists it, which is above every manifest an earlier directory pinned.
        private mutating func setManifest(_ scopeHmac: String, kid: String, entries: [CredManifestEntry]) throws {
            let counter: UInt64
            if let built = manifests[scopeHmac] {
                // Changed again in the same write: the same counter, new contents.
                counter = built.manifest.counter
            } else if let pin = pins[scopeHmac] {
                let highest = max(pin.manifestCounter, keystore.highestManifest[scopeHmac] ?? 0)
                counter = highest + 1
                try Self.counter(highest, counter)
            } else {
                counter = directoryCounter
                try Self.counter(max(dirBase, keystore.highestManifest[scopeHmac] ?? 0), counter)
            }
            keystore.highestManifest[scopeHmac] = counter
            let manifest = CredManifest(account: custodian.account, signer: custodian.signer, scopeHmac: scopeHmac,
                kid: kid, counter: counter, entries: entries.sorted { $0.nameHmac < $1.nameHmac })
            let statement = try credStatementEncode(statement: .manifest(manifest: manifest))
            manifests[scopeHmac] = (manifest, statement)
            pins[scopeHmac] = CredDirectoryPin(scopeHmac: scopeHmac, manifestCounter: counter,
                manifestHash: credStatementHash(statement: statement), kid: kid)
        }

        func dueGrants(index: RemoteCredentialKey, scopes: [String: RemoteCredentialScopeRecord]) -> [DueGrant] {
            var due: [DueGrant] = []
            for (host, state) in hosts.sorted(by: { $0.key < $1.key }) {
                guard let pub = state.devicePub else { continue }
                if !keystore.granted(device: host, devicePub: pub, scope: nil, kid: index.kid) {
                    due.append(DueGrant(device: host, devicePub: pub, type: .index, scope: nil, kid: index.kid, key: index.key))
                }
                for (scope, record) in scopes.sorted(by: { $0.key < $1.key }) where record.hosts.contains(host)
                    && !keystore.granted(device: host, devicePub: pub, scope: scope, kid: record.key.kid) {
                    due.append(DueGrant(device: host, devicePub: pub, type: .scope, scope: scope, kid: record.key.kid, key: record.key.key))
                }
            }
            return due
        }

        func grant(_ due: DueGrant, dirCounter: UInt64) throws -> GrantStatement {
            let device = CredDevice(deviceId: due.device, devicePub: due.devicePub)
            let sealed = try credSealGrant(account: custodian.account, grantType: due.type, device: device, kid: due.kid,
                scopeHmac: due.scope, key: due.key)
            let grant = CredGrant(account: custodian.account, signer: custodian.signer, grantType: due.type,
                deviceId: due.device, devicePub: due.devicePub, kid: due.kid, scopeHmac: due.scope,
                dirCounter: dirCounter, sealedHash: sealed.sealedHash)
            return GrantStatement(statement: try credStatementEncode(statement: .grant(grant: grant)), sealed: sealed,
                issued: RemoteCredentialIssuedGrant(device: due.device, devicePub: due.devicePub,
                    type: due.type == .index ? "index" : "scope", scope: due.scope, kid: due.kid, dirCounter: dirCounter))
        }

        static func grantWire(signed: RemoteCredentialSigned, sealed: CredSealedGrant) -> [String: Any] {
            ["signed": signed.wire, "encapped_key": sealed.encappedKey.base64EncodedString(),
             "ciphertext": sealed.ciphertext.base64EncodedString()]
        }

        static func grantDetails(_ due: [DueGrant], scopes: [String: RemoteCredentialScopeRecord]) -> [String] {
            var byHost: [String: [String]] = [:]
            for grant in due {
                let what = grant.scope.map { scopes[$0]?.label ?? scopes[$0]?.project ?? "Global" } ?? "the credential index"
                byHost[grant.device, default: []].append(what)
            }
            return byHost.keys.sorted().map { "Grants \($0): \(byHost[$0]!.joined(separator: ", "))." }
        }

        mutating func finish() throws -> Draft {
            let directory = CredDirectory(account: custodian.account, signer: custodian.signer, counter: directoryCounter,
                indexKid: index.kid, entries: pins.values.sorted { $0.scopeHmac < $1.scopeHmac })
            let directoryStatement = try credStatementEncode(statement: .directory(directory: directory))
            let due = dueGrants(index: index, scopes: scopes)
            let grants = try due.map { try grant($0, dirCounter: directoryCounter) }
            let rowStatements = try rows.keys.sorted().flatMap { scope in
                try rows[scope]!.map { RowStatement(statement: try credStatementEncode(statement: .row(row: $0.row)),
                    value: $0.value, name: $0.name) }
            }
            let manifestStatements = manifests.keys.sorted().map { (scope: $0, statement: manifests[$0]!.statement) }
            let log = loaded.log
            let requests = try rowStatements.map { try custodian.request(.row, $0.statement, log: log) }
                + manifestStatements.map { try custodian.request(.manifest, $0.statement, log: log) }
                + [try custodian.request(.directory, directoryStatement, log: log)]
                + grants.map { try custodian.request(.grant, $0.statement, log: log) }
            let summary = RemoteCredentialSummary(title: title, details: details + Self.grantDetails(due, scopes: scopes))
            return Draft(requests: requests, summary: summary, keystore: keystore, base: loaded.state.directory?.hash,
                directoryCounter: directoryCounter, directoryHash: credStatementHash(statement: directoryStatement),
                directory: directoryStatement, manifests: manifestStatements, rows: rowStatements, grants: grants,
                index: index, scopes: scopes)
        }
    }
}
