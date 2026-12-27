import AtemClient
import CryptoKit
import Foundation
import XCTest
@testable import AstationRemote

/// The pinned core's credential vectors (Fixtures/credentials-v1.json and its device list):
/// account acct-1 whose P-256 manager mgr-1 signs, and dev-1 the current host.
enum CredVectors {
    /// Where the relay's PostgreSQL suite reads Astation's writes from.
    static let relayFixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("relay-server/src/credentials/fixtures")

    static func json(_ name: String) throws -> [String: Any] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    static func hex(_ text: String) -> Data {
        var data = Data()
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            data.append(UInt8(text[index..<next], radix: 16)!)
            index = next
        }
        return data
    }

    static let account = "acct-1"
    static let managerSecret = Data(repeating: 0x55, count: 32)
    static let managerEncryptionSecret = Data(repeating: 0x61, count: 32)
    static let removedManagerSecret = Data(repeating: 0x56, count: 32)
    static let secondManagerSecret = Data(repeating: 0x57, count: 32)
    static let viewerSecret = Data(repeating: 0x58, count: 32)
    static let deviceSecret = Data(repeating: 0x11, count: 32)
    static let repo = CredScope.repo("github.com/agora-build/dialf")
    static let projectID = "3f0c9a52-7d1e-4b8a-9c46-2e5d8f71a0b3"
    static let project = CredScope.project(projectID)

    static func list() throws -> (log: MembershipLog, genesis: String, now: HostClock) {
        let file = try json("credentials-device-list-v1")
        let entries = try (file["entries"] as! [[String: Any]]).map {
            String(decoding: try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
        }
        let now = file["now"] as! [String: Any]
        let clock = HostClock(wallMs: (now["wall_ms"] as! NSNumber).uint64Value, monoMs: (now["mono_ms"] as! NSNumber).uint64Value,
            bootId: now["boot_id"] as! String)
        let genesis = file["genesis_hash"] as! String
        let log = try MembershipLog.verify(accountId: file["account_id"] as! String, genesisHash: genesis, entries: entries, now: clock)
        return (log, genesis, clock)
    }

    /// One more current host, added by mgr-1.
    static func addHost(_ id: String, trust: Int = 1, to log: MembershipLog, now: HostClock) throws {
        try append(["action": "add_host", "host": ["host_id": id, "host_trust_gen": trust,
            "host_key": ["alg": "ed25519", "pub": RemoteRecoveryKit.base64URL(Data(repeating: 0x33, count: 32))]]], to: log, now: now)
    }

    /// One more current native P-256 manager, added by mgr-1.
    static func addManager(_ id: String, secret: Data = secondManagerSecret, to log: MembershipLog, now: HostClock) throws {
        let auth = try P256.Signing.PrivateKey(rawRepresentation: secret).publicKey.x963Representation
        let enc = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: secret).publicKey.rawRepresentation
        try append(["action": "add", "member": ["auth_key": ["alg": "p256", "pub": RemoteRecoveryKit.base64URL(auth)],
            "device_id": id, "enc_key": ["alg": "x25519", "pub": RemoteRecoveryKit.base64URL(enc)], "kind": "native",
            "roles": ["control", "manage", "view"]]], to: log, now: now)
    }

    /// A host removed by mgr-1, or by another manager.
    static func removeHost(_ id: String, by signer: String = "mgr-1", secret: Data = managerSecret, from log: MembershipLog,
        now: HostClock) throws {
        try append(["action": "remove_host", "host_id": id], by: signer, secret: secret, to: log, now: now)
    }

    /// A member removed by mgr-1.
    static func removeMember(_ id: String, from log: MembershipLog, now: HostClock) throws {
        try append(["action": "remove", "device_id": id], to: log, now: now)
    }

    /// A member's roles set by mgr-1.
    static func setRoles(_ id: String, _ roles: [String], in log: MembershipLog, now: HostClock) throws {
        try append(["action": "set_roles", "device_id": id, "roles": roles], to: log, now: now)
    }

    /// A project saved by mgr-1.
    static func setProject(_ project: ProjectInfo, to log: MembershipLog, now: HostClock) throws {
        let action = try RemoteMessagingProjectChange.set(project).action(in: log, signedAt: now.wallMs)
        try append(XCTUnwrap(JSONSerialization.jsonObject(with: Data(action.utf8)) as? [String: Any]), to: log, now: now)
    }

    /// A project removed by mgr-1.
    static func removeProject(_ id: String, from log: MembershipLog, now: HostClock) throws {
        let action = try RemoteMessagingProjectChange.remove(projectID: id).action(in: log, signedAt: now.wallMs)
        try append(XCTUnwrap(JSONSerialization.jsonObject(with: Data(action.utf8)) as? [String: Any]), to: log, now: now)
    }

    /// One more entry, signed by mgr-1 unless another manager does.
    private static func append(_ action: [String: Any], by signer: String = "mgr-1", secret: Data = managerSecret,
        to log: MembershipLog, now: HostClock) throws {
        let body = try JSONSerialization.jsonObject(with: Data(log.draftEntry(signer: signer, signedAt: now.wallMs,
            actionJson: String(decoding: JSONSerialization.data(withJSONObject: action), as: UTF8.self)).utf8))
        func entry(_ signature: Data) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: ["body": body, "sig": RemoteRecoveryKit.base64URL(signature)]),
                as: UTF8.self)
        }
        let input = try signedObjectInfo(json: entry(Data(repeating: 0, count: 64))).signingInput
        XCTAssertEqual(try log.extend(entries: [entry(sign(input, secret: secret))], now: now).appended, 1)
    }

    static func devicePub() throws -> Data {
        hex(try json("credentials-v1")["derived"].flatMap { ($0 as? [String: Any])?["device_pub"] as? String } ?? "")
    }

    /// A vector's scope, `{"scope": kind, "id": id}`.
    static func scope(_ value: Any?) throws -> CredScope {
        let object = try XCTUnwrap(value as? [String: Any])
        return try XCTUnwrap(CredScope(kindName: object["scope"] as? String ?? "", id: object["id"] as? String))
    }

    /// A vector's content, read by the core as the sealed JSON it is.
    static func content(_ value: Any?) throws -> CredContent {
        var object = try XCTUnwrap(value as? [String: Any])
        object["v"] = 1
        return try credContentParse(json: String(decoding: JSONSerialization.data(withJSONObject: object), as: UTF8.self))
    }

    static func sign(_ message: Data, secret: Data = managerSecret) throws -> Data {
        try RemoteP256Signature.normalize(P256.Signing.PrivateKey(rawRepresentation: secret).signature(for: message).rawRepresentation)
    }

    /// A host's `atem-device-verified-v1` as the Mac makes it at `atem pair verify` (dev-1's by default).
    static func certificate(log: MembershipLog, device: String = "dev-1", devicePub: Data? = nil, channel: Data? = nil,
        trustGen: UInt64? = nil, nonceS: Data = Data(repeating: 0x5e, count: 32), signer: Data = managerSecret,
        account: String = account, host: String = "dev-1") throws -> RemoteCredentialCertificate {
        let host = try XCTUnwrap(log.host(hostId: host))
        let devicePub = try devicePub ?? self.devicePub()
        let channel = channel ?? host.hostKey.raw
        let nonceA = Data(repeating: 0xa1, count: 32)
        let signing = Data(repeating: 0x71, count: 32), unlock = Data(repeating: 0x72, count: 32)
        let commitment = Data(SHA256.hash(data: try AtemE2ECrypto.encode([Data("atem-verify-commit-v1".utf8), devicePub,
            signing, unlock, channel, nonceA])))
        let transcript = try AtemE2ECrypto.transcript(commitment: commitment, nonceA: nonceA, nonceS: nonceS)
        let statement = try RemotePairingStatements.deviceVerified(account: account, device: device, deviceKey: devicePub,
            signingKey: signing, unlockKey: unlock, transcript: transcript, epoch: 3)
        return RemoteCredentialCertificate(hostTrustGen: trustGen ?? host.hostTrustGen,
            certificate: RemoteCredentialSigned(statement: statement, signature: try sign(statement, secret: signer)),
            hostChannelPub: channel, nonceA: nonceA, nonceS: Data(repeating: 0x5e, count: 32))
    }
}

extension RemoteCredentialKeySet {
    /// Global's key and `repos` repo scopes whose ids are `idBytes` bytes, every kid distinct.
    static func sample(repos: Int = 0, idBytes: Int = 32, used: [String]? = nil) -> RemoteCredentialKeySet {
        func key(_ number: Int) -> RemoteCredentialKey {
            RemoteCredentialKey(kid: String(format: "%08x", number), key: Data(repeating: UInt8(number % 251), count: 32))
        }
        let scopes = [RemoteCredentialScopeRecord(.global, key: key(1))] + (0..<repos).map { number in
            let name = "github.com/agora-build/" + String(format: "%04d", number)
            return RemoteCredentialScopeRecord(.repo(name + String(repeating: "x", count: idBytes - name.utf8.count)), key: key(number + 2))
        }
        return RemoteCredentialKeySet(index: key(0), scopes: scopes, usedKids: used ?? ([key(0).kid] + scopes.map(\.key.kid)))
    }
}

/// Signs as mgr-1. `summaries` are the owner's confirmations; `routine` counts the statements signed with none.
final class CredTestSigner: RemoteCredentialSigning, @unchecked Sendable {
    private let lock = NSLock()
    private var _summaries: [RemoteCredentialSummary] = []
    private var _signed = 0
    private var _routine = 0
    var cancel = false
    let secret: Data
    let keyID: String

    init(secret: Data = CredVectors.managerSecret, keyID: String = "mgr-1-key") {
        self.secret = secret
        self.keyID = keyID
    }

    var summaries: [RemoteCredentialSummary] { lock.withLock { _summaries } }
    var signed: Int { lock.withLock { _signed } }
    var routine: Int { lock.withLock { _routine } }

    func sign(_ requests: [SignRequest], summary: RemoteCredentialSummary) async throws -> [Data] {
        lock.withLock { _summaries.append(summary) }
        if cancel { throw RemoteCredentialError.cancelled }
        return try requests.map { ask in
            guard ask.purpose == .credentials, ask.freshConfirmation, ask.keyId == keyID, ask.bodyJson == nil else {
                throw RemoteCredentialError.refused("an unexpected sign request")
            }
            lock.withLock { _signed += 1 }
            return try CredVectors.sign(ask.input, secret: secret)
        }
    }

    func signRoutine(_ requests: [SignRequest]) async throws -> [Data] {
        try requests.map { ask in
            guard ask.purpose == .credentialsRoutine, !ask.freshConfirmation, ask.keyId == keyID, ask.bodyJson == nil else {
                throw RemoteCredentialError.refused("an unexpected routine sign request")
            }
            lock.withLock { _routine += 1 }
            return try CredVectors.sign(ask.input, secret: secret)
        }
    }
}

/// What an app composes for the custodian: a credential's rows with the list of names that describes them.
extension RemoteCredentialCustodian {
    /// A named value in one scope, the list naming it there (its own entry: Copy To).
    func save(_ name: String, _ value: String, in scope: CredScope = .global) async throws {
        var list = try await names()
        let put = RemoteCredentialChange.put(scope: scope, reference: name, content: .value(value: value, sessions: []))
        if try credNamesEntry(list: list, reference: name, scope: scope) != nil { return try await apply([put]) }
        list.entries.append(CredListEntry(reference: name, service: nil, description: "", scopes: [scope]))
        try await apply([put, .names(list)])
    }

    /// A named value deleted from its scope and from the list.
    func remove(_ name: String, from scope: CredScope = .global) async throws {
        var list = try await names()
        list.entries.removeAll { $0.reference == name && $0.scopes == [scope] }
        try await apply([.delete(scope: scope, reference: name), .names(list)])
    }

    /// A connection in every scope of its one entry, with one content.
    func connect(_ reference: String, _ content: CredContent, in scopes: [CredScope]) async throws {
        var list = try await names()
        let puts = scopes.map { RemoteCredentialChange.put(scope: $0, reference: reference, content: content) }
        if list.entries.contains(where: { $0.reference == reference && $0.scopes == scopes }) { return try await apply(puts) }
        list.entries.removeAll { $0.reference == reference }
        list.entries.append(CredListEntry(reference: reference, service: nil, description: "", scopes: scopes))
        try await apply(puts + [.names(list)])
    }
}

final class CredMemoryStorage: RemoteCredentialKeystoreStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?

    func read() throws -> Data? { lock.withLock { data } }
    func write(_ data: Data) throws { lock.withLock { self.data = data } }

    func keystore() throws -> RemoteCredentialKeystore {
        try JSONDecoder().decode(RemoteCredentialKeystore.self, from: XCTUnwrap(read()))
    }

    func edit(_ change: (inout RemoteCredentialKeystore) -> Void) throws {
        var keystore = try keystore()
        change(&keystore)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        try write(encoder.encode(keystore))
    }
}

struct CredHostReadError: Error, Equatable {
    let code: String?
}

/// The Station's manager and host routes in memory, with the relay's commit rules
/// (manager.rs `check_commit`): a compare-and-swap on the directory, rising counters,
/// each manifest its pin, each row its entry, grants only to certified devices.
final class CredMemoryStation: RemoteCredentialStation, @unchecked Sendable {
    /// `conflict` and `tooLarge` refuse a commit with nothing applied; `slow` holds one before it is weighed.
    enum Fault { case conflict, applyThenLose, loseBeforeApply, applyThenConflict, tooLarge, slow }

    struct Grant {
        let grant: CredGrant
        let signed: RemoteCredentialSigned
        let encapped: Data
        let ciphertext: Data
    }

    private let lock = NSLock()
    let log: MembershipLog
    var directory: RemoteCredentialSigned?
    var manifests: [String: RemoteCredentialSigned] = [:]
    var rows: [String: [String: RemoteCredentialRowWire]] = [:]
    var grants: [Grant] = []
    var certificates: [String: RemoteCredentialCertificate] = [:]
    var fetchLog: [RemoteCredentialFetch] = []
    var faults: [Fault] = []
    /// Takes no certificate, as a Station that can't be reached.
    var refusesUploads = false
    var commitBodies: [Data] = []
    /// Runs inside the lock as a commit arrives, before it is weighed (another write landing first, say).
    var beforeCommit: (() -> Void)?
    /// Every request the Station applied, in order, as the relay fixture replays them.
    var journal: [[String: Any]] = []

    init(log: MembershipLog) { self.log = log }

    func locked<T>(_ body: () throws -> T) rethrows -> T { try lock.withLock(body) }

    func state(genesis: String) async throws -> RemoteCredentialState {
        locked { RemoteCredentialState(directory: directory, manifests: manifests) }
    }

    func rows(genesis: String, scope: String, names: [String]) async throws -> [String: RemoteCredentialRowWire] {
        locked { (rows[scope] ?? [:]).filter { names.contains($0.key) } }
    }

    func commit(genesis: String, body: Data) async throws -> (counter: UInt64, hash: String) {
        let fault = locked { () -> Fault? in
            commitBodies.append(body)
            return faults.isEmpty ? nil : faults.removeFirst()
        }
        if fault == .slow { try await Task.sleep(nanoseconds: 100_000_000) }
        return try locked {
            beforeCommit?()
            if fault == .conflict { throw RemoteCredentialStationError.conflict("refused by a test") }
            if fault == .loseBeforeApply { throw RemoteCredentialStationError.unavailable }
            if fault == .tooLarge { throw RemoteCredentialStationError.tooLarge }
            let answer = try apply(body)
            journal.append(["commit": try JSONSerialization.jsonObject(with: body)])
            if fault == .applyThenLose { throw RemoteCredentialStationError.unavailable }
            if fault == .applyThenConflict { throw RemoteCredentialStationError.conflict("the directory moved on; read it again") }
            return answer
        }
    }

    private static func signed(_ value: Any?) throws -> RemoteCredentialSigned { try RemoteCredentialSigned.parse(value) }

    private func verify(_ kind: CredStatementKind, _ signed: RemoteCredentialSigned, value: String? = nil) throws -> CredStatement {
        do {
            return try verifyCredStatement(log: log, kind: kind, statement: signed.statement, signature: signed.signature,
                device: nil, valueC1: value)
        } catch { throw RemoteCredentialStationError.rejected("\(kind)") }
    }

    private func apply(_ body: Data) throws -> (counter: UInt64, hash: String) {
        guard let object = try JSONSerialization.jsonObject(with: body) as? [String: Any],
              Set(object.keys) == ["v", "base", "directory", "manifests", "rows", "grants"] else {
            throw RemoteCredentialStationError.refused(400, "invalid")
        }
        let signedDirectory = try Self.signed(object["directory"])
        guard case .directory(let newDirectory) = try verify(.directory, signedDirectory) else { throw RemoteCredentialStationError.invalidResponse }
        let base = object["base"] as? String
        guard base == directory?.hash else { throw RemoteCredentialStationError.conflict("the directory moved on; read it again") }
        let held = try directory.map { signed -> CredDirectory in
            guard case .directory(let d) = try credStatementParse(kind: .directory, statement: signed.statement) else { throw RemoteCredentialStationError.invalidResponse }
            return d
        }
        guard newDirectory.counter > (held?.counter ?? 0) else { throw RemoteCredentialStationError.conflict("the directory counter must rise") }
        var newManifests: [String: (RemoteCredentialSigned, CredManifest)] = [:]
        for value in object["manifests"] as! [Any] {
            let signed = try Self.signed(value)
            guard case .manifest(let manifest) = try verify(.manifest, signed) else { throw RemoteCredentialStationError.invalidResponse }
            guard let pin = newDirectory.entries.first(where: { $0.scopeHmac == manifest.scopeHmac }),
                  pin.manifestCounter == manifest.counter, pin.kid == manifest.kid, pin.manifestHash == signed.hash else {
                throw RemoteCredentialStationError.refused(400, "a manifest that isn't its directory's pin")
            }
            if let old = manifests[manifest.scopeHmac], case .manifest(let parsed) = try credStatementParse(kind: .manifest, statement: old.statement),
               manifest.counter <= parsed.counter {
                throw RemoteCredentialStationError.conflict("a manifest counter must rise")
            }
            guard newManifests.updateValue((signed, manifest), forKey: manifest.scopeHmac) == nil else {
                throw RemoteCredentialStationError.refused(400, "a scope's manifest twice")
            }
        }
        for pin in newDirectory.entries where newManifests[pin.scopeHmac] == nil {
            guard held?.entries.contains(pin) == true, manifests[pin.scopeHmac]?.hash == pin.manifestHash else {
                throw RemoteCredentialStationError.conflict("a pin names a manifest this Station doesn't hold")
            }
        }
        var newRows: [String: [String: RemoteCredentialRowWire]] = [:]
        for value in object["rows"] as! [[String: Any]] {
            let signed = try Self.signed(value["row"])
            let text = value["value"] as! String, name = value["name"] as! String
            guard case .row(let row) = try verify(.row, signed, value: text) else { throw RemoteCredentialStationError.invalidResponse }
            guard let manifest = newManifests[row.scopeHmac]?.1,
                  manifest.entries.contains(CredManifestEntry(nameHmac: row.nameHmac, version: row.version, ctHash: row.ctHash)),
                  credCtHash(text: name) == row.nameCtHash else {
                throw RemoteCredentialStationError.refused(400, "a row that isn't its manifest entry")
            }
            newRows[row.scopeHmac, default: [:]][row.nameHmac] = RemoteCredentialRowWire(row: signed, value: text, name: name)
        }
        for (scope, (_, manifest)) in newManifests {
            for entry in manifest.entries where newRows[scope]?[entry.nameHmac] == nil {
                guard let held = rows[scope]?[entry.nameHmac],
                      case .row(let row) = try credStatementParse(kind: .row, statement: held.row.statement),
                      row.version == entry.version, row.ctHash == entry.ctHash else {
                    throw RemoteCredentialStationError.refused(400, "a manifest lists a name with no row")
                }
                newRows[scope, default: [:]][entry.nameHmac] = held
            }
        }
        let checked = try (object["grants"] as! [[String: Any]]).map { try checkGrant($0, newest: newDirectory.counter) }
        directory = signedDirectory
        for (scope, (signed, _)) in newManifests {
            manifests[scope] = signed
            rows[scope] = newRows[scope] ?? [:]
        }
        for scope in rows.keys where !newDirectory.entries.contains(where: { $0.scopeHmac == scope }) { rows[scope] = nil }
        if let held {
            grants.removeAll { grant in
                if grant.grant.grantType == .index { return grant.grant.kid == held.indexKid && held.indexKid != newDirectory.indexKid }
                guard let old = held.entries.first(where: { $0.scopeHmac == grant.grant.scopeHmac }),
                      let now = newDirectory.entries.first(where: { $0.scopeHmac == grant.grant.scopeHmac }) else { return false }
                return grant.grant.kid == old.kid && old.kid != now.kid
            }
        }
        upsert(checked)
        return (newDirectory.counter, signedDirectory.hash)
    }

    private func checkGrant(_ wire: [String: Any], newest: UInt64) throws -> Grant {
        let signed = try Self.signed(wire["signed"])
        let grant: CredGrant
        do { grant = try verifyCredGrantAnyDevice(log: log, statement: signed.statement, signature: signed.signature) }
        catch { throw RemoteCredentialStationError.rejected("grant") }
        guard let certificate = certificates[grant.deviceId] else {
            throw RemoteCredentialStationError.conflict("grant: no certificate")
        }
        let fields = try AtemE2ECrypto.decode(certificate.certificate.statement, maximumFields: 9)
        guard fields[4] == grant.devicePub else { throw RemoteCredentialStationError.conflict("grant: device_pub") }
        guard grant.dirCounter <= newest else { throw RemoteCredentialStationError.conflict("grant: dir_counter") }
        return Grant(grant: grant, signed: signed, encapped: Data(base64Encoded: wire["encapped_key"] as! String)!,
            ciphertext: Data(base64Encoded: wire["ciphertext"] as! String)!)
    }

    private func upsert(_ checked: [Grant]) {
        for grant in checked {
            grants.removeAll { $0.grant.deviceId == grant.grant.deviceId && $0.grant.grantType == grant.grant.grantType
                && $0.grant.scopeHmac == grant.grant.scopeHmac && $0.grant.kid == grant.grant.kid }
            grants.append(grant)
        }
    }

    func grants(genesis: String, body: Data) async throws {
        try locked {
            guard let object = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let list = object["grants"] as? [[String: Any]], let directory,
                  case .directory(let held) = try credStatementParse(kind: .directory, statement: directory.statement) else {
                throw RemoteCredentialStationError.refused(400, "invalid")
            }
            upsert(try list.map { try checkGrant($0, newest: held.counter) })
            journal.append(["grants": object])
        }
    }

    func devices(genesis: String) async throws -> [String: RemoteCredentialCertificate] { locked { certificates } }

    func putDevice(genesis: String, device: String, body: Data) async throws {
        try locked {
            if refusesUploads { throw RemoteCredentialStationError.unavailable }
            let object = try JSONSerialization.jsonObject(with: body) as! [String: Any]
            let host = log.host(hostId: device)
            var stored = object
            stored["host_trust_gen"] = host?.hostTrustGen ?? 0
            stored["uploaded_at"] = 1
            stored.removeValue(forKey: "v")
            let certificate = try RemoteCredentialCertificate.parse(stored)
            if let old = certificates[device], old.certificate.statement != certificate.certificate.statement {
                grants.removeAll { $0.grant.deviceId == device }
            }
            certificates[device] = certificate
            journal.append(["device": device, "upload": object])
        }
    }

    func fetches(genesis: String, after: UInt64?) async throws -> (entries: [RemoteCredentialFetch], next: UInt64?) {
        locked { (fetchLog.filter { $0.seq > (after ?? 0) }, nil) }
    }

    var directoryStatement: CredDirectory? {
        locked {
            guard let directory, case .directory(let d)? = try? credStatementParse(kind: .directory, statement: directory.statement) else { return nil }
            return d
        }
    }

    func manifest(_ scope: String) -> CredManifest? {
        locked {
            guard let signed = manifests[scope], case .manifest(let m)? = try? credStatementParse(kind: .manifest, statement: signed.statement) else { return nil }
            return m
        }
    }

    /// A named value as dev-1 reads it.
    func hostValue(_ name: String, in scope: CredScope = .global) throws -> String {
        guard case .value(let value, _) = try hostRead(scope, name) else { throw CredHostReadError(code: "not_a_value") }
        return value
    }

    /// What `atem cred get` does on dev-1: the shared core's `check_read` over the
    /// Station's answers, the grants opened with the device secret, then the content.
    func hostRead(_ scope: CredScope, _ reference: String, device: String = "dev-1") throws -> CredContent {
        try locked {
            guard let directory, case .directory(let held) = try credStatementParse(kind: .directory, statement: directory.statement) else {
                throw CredHostReadError(code: "no_directory")
            }
            let current = grants.filter { grant in
                grant.grant.deviceId == device && (grant.grant.grantType == .index ? grant.grant.kid == held.indexKid
                    : held.entries.contains { $0.scopeHmac == grant.grant.scopeHmac && $0.kid == grant.grant.kid })
            }
            let devicePub = try CredVectors.devicePub()
            func open(_ grant: Grant) throws -> Data {
                let info = try credGrantInfo(account: grant.grant.account, grantType: grant.grant.grantType,
                    device: CredDevice(deviceId: device, devicePub: devicePub), kid: grant.grant.kid, scopeHmac: grant.grant.scopeHmac)
                var recipient = try HPKE.Recipient(privateKey: Curve25519.KeyAgreement.PrivateKey(rawRepresentation: CredVectors.deviceSecret),
                    ciphersuite: .Curve25519_SHA256_ChachaPoly, info: info, encapsulatedKey: grant.encapped)
                return try recipient.open(grant.ciphertext, authenticating: Data())
            }
            guard let indexGrant = current.first(where: { $0.grant.grantType == .index }) else { throw CredHostReadError(code: "no_index_grant") }
            let index = try open(indexGrant)
            let place = scope
            let scope = try credScopeHmac(indexKey: index, scope: place)
            let nameHmac = try credNameHmac(indexKey: index, scopeHmac: scope, reference: reference)
            guard let manifest = manifests[scope], let row = rows[scope]?[nameHmac], let value = row.value else {
                throw CredHostReadError(code: "not_found")
            }
            let outcome = try credCheckRead(log: log, input: CredReadInput(device: CredDevice(deviceId: device, devicePub: devicePub),
                floor: CredFloor(counter: 0, hash: nil), grants: current.map(\.signed.cred), directory: directory.cred, refetch: nil,
                scopeHmac: scope, nameHmac: nameHmac, manifest: manifest.cred, row: row.row.cred, valueC1: value, nameC1: row.name))
            guard outcome.exit == 0, let checked = outcome.row else { throw CredHostReadError(code: outcome.code) }
            guard let scopeGrant = current.first(where: { $0.grant.scopeHmac == scope && $0.grant.kid == checked.kid }) else {
                throw CredHostReadError(code: "no_scope_grant")
            }
            let key = try open(scopeGrant)
            let content = try credOpenValue(scopeKey: key, binding: CredTextBinding(account: checked.account,
                scopeHmac: scope, kid: checked.kid, nameHmac: nameHmac, version: checked.version), reference: reference,
                scope: place, text: value)
            fetchLog.append(RemoteCredentialFetch(seq: UInt64(fetchLog.count + 1), deviceID: device, scopeHmac: scope,
                nameHmac: nameHmac, version: checked.version, firstAt: 1_800_000_000_000, lastAt: 1_800_000_000_000 + UInt64(fetchLog.count), count: 1))
            return content
        }
    }
}
