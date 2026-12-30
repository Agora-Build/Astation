import AtemClient
import CryptoKit
import SwiftUI
import XCTest
@testable import AstationRemote
@testable import Menubar

private final class MemoryKeystore: RemoteCredentialKeystoreStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    func read() throws -> Data? { lock.withLock { data } }
    func write(_ data: Data) throws { lock.withLock { self.data = data } }
    func lose() { lock.withLock { data = nil } }

    /// The credentials missed the list's entry at `place`, as the client keeps it.
    func miss(_ place: Int) throws {
        var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(read())) as? [String: Any])
        saved["behind"] = place
        try write(JSONSerialization.data(withJSONObject: saved))
    }
}

/// The Station's credential routes in memory: a compare-and-swap on the directory, each scope's manifest and rows
/// as committed, and the grants as uploaded. It trusts what it is sent; `hostRead` runs the shared core's checks.
private final class MemoryStation: RemoteCredentialStation, @unchecked Sendable {
    static let deviceSecret = Data(repeating: 0x11, count: 32)

    private struct Grant {
        let grant: CredGrant
        let signed: RemoteCredentialSigned
        let encapped: Data
        let ciphertext: Data
    }

    private let lock = NSLock()
    private let log: MembershipLog
    private let certificates: [String: RemoteCredentialCertificate]
    /// The certificate uploads it took, by host.
    private var uploads: [String: Data] = [:]
    private var directory: RemoteCredentialSigned?
    private var manifests: [String: RemoteCredentialSigned] = [:]
    private var rows: [String: [String: RemoteCredentialRowWire]] = [:]
    private var grants: [Grant] = []
    private var fetched: [RemoteCredentialFetch] = []
    private var applied = 0

    init(log: MembershipLog, certificates: [String: RemoteCredentialCertificate]) {
        self.log = log
        self.certificates = certificates
    }

    /// How many commits it took.
    var commits: Int { lock.withLock { applied } }

    var uploaded: [String: Data] { lock.withLock { uploads } }

    func state(genesis: String) async throws -> RemoteCredentialState {
        lock.withLock { RemoteCredentialState(directory: directory, manifests: manifests) }
    }

    func rows(genesis: String, scope: String, names: [String]) async throws -> [String: RemoteCredentialRowWire] {
        lock.withLock { (rows[scope] ?? [:]).filter { names.contains($0.key) } }
    }

    func commit(genesis: String, body: Data) async throws -> (counter: UInt64, hash: String) {
        try lock.withLock {
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            guard object["base"] as? String == directory?.hash else {
                throw RemoteCredentialStationError.conflict("the directory moved on; read it again")
            }
            let signed = try RemoteCredentialSigned.parse(object["directory"])
            guard case .directory(let next) = try credStatementParse(kind: .directory, statement: signed.statement) else {
                throw RemoteCredentialStationError.invalidResponse
            }
            var manifests = manifests, rows = rows
            for value in try XCTUnwrap(object["manifests"] as? [Any]) {
                let manifest = try RemoteCredentialSigned.parse(value)
                guard case .manifest(let parsed) = try credStatementParse(kind: .manifest, statement: manifest.statement) else {
                    throw RemoteCredentialStationError.invalidResponse
                }
                manifests[parsed.scopeHmac] = manifest
                // A row that its scope's new manifest doesn't list is gone.
                rows[parsed.scopeHmac] = rows[parsed.scopeHmac]?.filter { name, _ in parsed.entries.contains { $0.nameHmac == name } }
            }
            for wire in try XCTUnwrap(object["rows"] as? [[String: Any]]) {
                let row = try RemoteCredentialSigned.parse(wire["row"])
                guard case .row(let parsed) = try credStatementParse(kind: .row, statement: row.statement) else {
                    throw RemoteCredentialStationError.invalidResponse
                }
                rows[parsed.scopeHmac, default: [:]][parsed.nameHmac] = RemoteCredentialRowWire(row: row,
                    value: wire["value"] as? String, name: try XCTUnwrap(wire["name"] as? String))
            }
            let issued = try XCTUnwrap(object["grants"] as? [[String: Any]]).map(grant)
            // A scope that the directory no longer pins is gone with its rows.
            let pinned = Set(next.entries.map(\.scopeHmac))
            self.manifests = manifests.filter { pinned.contains($0.key) }
            self.rows = rows.filter { pinned.contains($0.key) }
            grants += issued
            directory = signed
            applied += 1
            return (next.counter, signed.hash)
        }
    }

    func grants(genesis: String, body: Data) async throws {
        try lock.withLock {
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            grants += try XCTUnwrap(object["grants"] as? [[String: Any]]).map(grant)
        }
    }

    private func grant(_ wire: [String: Any]) throws -> Grant {
        let signed = try RemoteCredentialSigned.parse(wire["signed"])
        return Grant(grant: try verifyCredGrantAnyDevice(log: log, statement: signed.statement, signature: signed.signature),
            signed: signed, encapped: try XCTUnwrap(RemoteCredentialWire.base64(wire["encapped_key"])),
            ciphertext: try XCTUnwrap(RemoteCredentialWire.base64(wire["ciphertext"])))
    }

    func devices(genesis: String) async throws -> [String: RemoteCredentialCertificate] { certificates }

    func putDevice(genesis: String, device: String, body: Data) async throws { lock.withLock { uploads[device] = body } }

    func fetches(genesis: String, after: UInt64?) async throws -> (entries: [RemoteCredentialFetch], next: UInt64?) {
        lock.withLock { (fetched.filter { $0.seq > (after ?? 0) }, nil) }
    }

    /// What `atem cred get` reads on dev-1: the shared core's checks of a read over what the Station holds, with
    /// the grants opened by the device's secret. nil when the Station has no such row, or the host no key of its
    /// scope.
    func hostRead(_ scope: CredScope, _ reference: String, at time: UInt64 = 1_800_000_000_000) throws -> CredContent? {
        try lock.withLock {
            guard let directory, case .directory(let held) = try credStatementParse(kind: .directory, statement: directory.statement) else {
                return nil
            }
            let secret = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Self.deviceSecret)
            let device = CredDevice(deviceId: "dev-1", devicePub: secret.publicKey.rawRepresentation)
            let current = grants.filter { grant in
                grant.grant.deviceId == device.deviceId && (grant.grant.grantType == .index ? grant.grant.kid == held.indexKid
                    : held.entries.contains { $0.scopeHmac == grant.grant.scopeHmac && $0.kid == grant.grant.kid })
            }
            func open(_ grant: Grant) throws -> Data {
                let info = try credGrantInfo(account: grant.grant.account, grantType: grant.grant.grantType, device: device,
                    kid: grant.grant.kid, scopeHmac: grant.grant.scopeHmac)
                var recipient = try HPKE.Recipient(privateKey: secret, ciphersuite: .Curve25519_SHA256_ChachaPoly, info: info,
                    encapsulatedKey: grant.encapped)
                return try recipient.open(grant.ciphertext, authenticating: Data())
            }
            guard let index = try current.first(where: { $0.grant.grantType == .index }).map(open) else { return nil }
            let scopeHmac = try credScopeHmac(indexKey: index, scope: scope)
            let nameHmac = try credNameHmac(indexKey: index, scopeHmac: scopeHmac, reference: reference)
            guard let manifest = manifests[scopeHmac], let row = rows[scopeHmac]?[nameHmac], let value = row.value,
                  let key = try current.first(where: { $0.grant.scopeHmac == scopeHmac }).map(open) else { return nil }
            let outcome = try credCheckRead(log: log, input: CredReadInput(device: device, floor: CredFloor(counter: 0, hash: nil),
                grants: current.map(\.signed.cred), directory: directory.cred, refetch: nil, scopeHmac: scopeHmac, nameHmac: nameHmac,
                manifest: manifest.cred, row: row.row.cred, valueC1: value, nameC1: row.name))
            let checked = try XCTUnwrap(outcome.row, outcome.code ?? "the read was refused")
            fetched.append(RemoteCredentialFetch(seq: UInt64(fetched.count + 1), deviceID: device.deviceId, scopeHmac: scopeHmac,
                nameHmac: nameHmac, version: checked.version, firstAt: time, lastAt: time, count: 1))
            return try credOpenValue(scopeKey: key, binding: CredTextBinding(account: checked.account, scopeHmac: scopeHmac,
                kid: checked.kid, nameHmac: nameHmac, version: checked.version), reference: reference, scope: scope, text: value)
        }
    }
}

/// acct-1 of the shared core's credential vectors (`relay-server/src/credentials/fixtures`): mgr-1 (P-256 secret
/// 32 x 0x55) manages it, and dev-1 is its host, in one group that holds one repo. The real client writes to a
/// Station in memory through the Mac's own signer.
private final class Account {
    static let group = "3f0c9a52-7d1e-4b8a-9c46-2e5d8f71a0b3", repo = "github.com/agora-build/dialf"

    let station: MemoryStation
    /// dev-1's certificate, which the Station holds unless the account is made without it.
    let certificate: RemoteCredentialCertificate
    let keystore = MemoryKeystore()
    private(set) lazy var custodian = client(keystore)
    /// What the owner answers at Touch ID, and what each one showed.
    var approve = true
    private(set) var prompts: [String] = []
    var asked: Int { prompts.count }
    private let log: MembershipLog
    private let now: HostClock

    init(certified: Bool = true) throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("relay-server/src/credentials/fixtures/device-list-v1.json")
        let file = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let entries = try XCTUnwrap(file["entries"] as? [[String: Any]]).map {
            String(decoding: try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
        }
        let wall = try XCTUnwrap((file["now"] as? [String: Any])?["wall_ms"] as? NSNumber)
        now = HostClock(wallMs: wall.uint64Value, monoMs: 1000, bootId: "boot-1")
        log = try MembershipLog.verify(accountId: "acct-1", genesisHash: try XCTUnwrap(file["genesis_hash"] as? String),
            entries: entries, now: now)
        certificate = try Self.certificate(log)
        station = MemoryStation(log: log, certificates: certified ? ["dev-1": certificate] : [:])
    }

    /// The Mac's client for the account, with a keystore of its own: a second one is another setup of this Mac.
    func client(_ keystore: MemoryKeystore = MemoryKeystore()) -> RemoteCredentialCustodian {
        let manager = try! P256.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x55, count: 32))
        let identity = AtemE2EIdentity(storage: TestAtemStorage(), crypto: TestAtemCryptography(signing: manager))
        let signer = AtemCredentialSigner(identity: identity, keyID: "mgr-1", publicKey: try! identity.remotePublicKeys().signing) {
            [unowned self] prompt, reply in
            prompts.append(prompt)
            reply(approve)
            return {}
        }
        let log = log, now = now
        let view = CredListView(hosts: ["dev-1"],
            groups: [CredLiveGroup(groupId: Self.group, hosts: ["dev-1"], repos: [Self.repo])])
        return RemoteCredentialCustodian(account: "acct-1", genesis: log.genesisHash(), signer: "mgr-1", keyID: "mgr-1",
            station: station, storage: keystore, membership: { log }, listView: { _ in view }, signing: signer,
            clock: { now })
    }

    /// dev-1's `atem-device-verified-v1`, as mgr-1 signs it at `atem pair verify`: it authenticates the device key
    /// that the client seals the host's grants to.
    private static func certificate(_ log: MembershipLog) throws -> RemoteCredentialCertificate {
        let host = try XCTUnwrap(log.host(hostId: "dev-1"))
        let devicePub = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: MemoryStation.deviceSecret).publicKey.rawRepresentation
        let signing = Data(repeating: 0x71, count: 32), unlock = Data(repeating: 0x72, count: 32)
        let nonceA = Data(repeating: 0xa1, count: 32), nonceS = Data(repeating: 0x5e, count: 32)
        let commitment = Data(SHA256.hash(data: try AtemE2ECrypto.encode([Data("atem-verify-commit-v1".utf8), devicePub, signing,
            unlock, host.hostKey.raw, nonceA])))
        let statement = try RemotePairingStatements.deviceVerified(account: "acct-1", device: "dev-1", deviceKey: devicePub,
            signingKey: signing, unlockKey: unlock,
            transcript: try AtemE2ECrypto.transcript(commitment: commitment, nonceA: nonceA, nonceS: nonceS), epoch: 3)
        let manager = try P256.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x55, count: 32))
        let signature = try RemoteP256Signature.normalize(manager.signature(for: statement).rawRepresentation)
        return RemoteCredentialCertificate(hostTrustGen: host.hostTrustGen,
            certificate: RemoteCredentialSigned(statement: statement, signature: signature), hostChannelPub: host.hostKey.raw,
            nonceA: nonceA, nonceS: nonceS)
    }

    /// The list of names as the Station holds it.
    func names() async throws -> CredNamesList { try await custodian.names() }

    /// The rows the Station holds in a scope, by reference and version. nil when it has no such scope.
    func rows(_ scope: CredScope) async throws -> [String]? {
        try await custodian.overview().scopes.first { $0.scope == scope }?.rows.map { "\($0.reference) v\($0.version)" }
    }
}

private func namedValue(_ value: String) -> CredContent { .value(value: value, sessions: []) }

private func entry(_ reference: String, _ scopes: [CredScope], service: String? = nil, description: String = "") -> CredListEntry {
    CredListEntry(reference: reference, service: service, description: description, scopes: scopes)
}

@MainActor
final class ScopedCredentialStoreTests: XCTestCase {
    func testThePageLearnsThatTheCredentialsMissedAChangeAndUpdatesThem() async throws {
        let account = try Account(), store = ScopedItemStore.credentials(account.custodian)
        try await store.save(.add(item("NPM_TOKEN", global), value: "npm-1"), nil)
        var unfinished = try await store.unfinished()
        XCTAssertFalse(unfinished)
        try account.keystore.miss(1)
        unfinished = try await store.unfinished()
        XCTAssertTrue(unfinished)
        try await store.finish()
        unfinished = try await store.unfinished()
        XCTAssertFalse(unfinished)
    }

    private let global = CredScope.global, group = CredScope.group(Account.group), repo = CredScope.repo(Account.repo)
    private let host = CredScope.host("dev-1")

    private func item(_ name: String, _ scope: CredScope, description: String = "", service: String? = nil,
        isDefault: Bool = false) throws -> ScopedItem {
        ScopedItem(kind: .credential, name: name, description: description,
            scope: try XCTUnwrap(RemoteConnectionPlace(scope).flatMap { ConnectionPlace($0) }), service: service, isDefault: isDefault)
    }

    func testAnAddedValueIsOnTheStationAndReadBack() async throws {
        let account = try Account(), store = ScopedItemStore.credentials(account.custodian)
        var read = try await store.read(.credential)
        XCTAssertEqual(read, [])

        try await store.save(.add(item("NPM_TOKEN", group, description: "Publishes the npm packages"), value: "npm-1"),
            "save NPM_TOKEN for truck-genie")
        XCTAssertEqual(account.station.commits, 1, "the row and the list of names in one commit")
        XCTAssertEqual(account.prompts.count, 1, "one Touch ID")
        XCTAssertEqual(account.prompts.first?.hasPrefix("sign this change to Atem credentials: Save NPM_TOKEN in group "), true,
            "it shows the client's own summary of the commit, not the page's reason")
        let names = try await account.names()
        XCTAssertEqual(names, CredNamesList(entries: [entry("NPM_TOKEN", [group], description: "Publishes the npm packages")],
            defaults: []))

        read = try await store.read(.credential)
        XCTAssertEqual(read, [ScopedItem(id: "group \(Account.group) npm_token", kind: .credential, name: "NPM_TOKEN",
            description: "Publishes the npm packages", detail: "Version 1 · never fetched", scope: .group(Account.group))])

        let fetched = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(try account.station.hostRead(group, "NPM_TOKEN"), namedValue("npm-1"))
        XCTAssertNil(try account.station.hostRead(global, "NPM_TOKEN"), "it is in one scope")
        read = try await store.read(.credential)
        XCTAssertEqual(read.map(\.detail), ["Version 1 · last used by dev-1 " + HostLockTimes().when(fetched)])
    }

    func testTheFirstKeyOfAServiceIsAddedAsItsDefault() async throws {
        let account = try Account(), store = ScopedItemStore.credentials(account.custodian)
        try await store.save(.add(item("FISH_AUDIO_API_KEY", global, service: "Fish Audio", isDefault: true), value: "fa-1"), "")
        try await store.save(.add(item("FISH_AUDIO_DEMO_KEY", host, description: "Customer demos", service: "Fish Audio"),
            value: "fa-2"), "")
        let names = try await account.names()
        XCTAssertEqual(names.entries, [entry("FISH_AUDIO_API_KEY", [global], service: "Fish Audio"),
            entry("FISH_AUDIO_DEMO_KEY", [host], service: "Fish Audio", description: "Customer demos")])
        XCTAssertEqual(names.defaults, [CredListDefault(service: "Fish Audio", reference: "FISH_AUDIO_API_KEY", groupId: nil)])
        let read = try await store.read(.credential)
        XCTAssertEqual(read.map(\.service), ["Fish Audio", "Fish Audio"])
        XCTAssertEqual(read.map(\.isDefault), [true, false])
        XCTAssertEqual(read.map(\.scope), [.global, .host("dev-1")])
        XCTAssertEqual(try account.station.hostRead(host, "FISH_AUDIO_DEMO_KEY"), namedValue("fa-2"))
    }

    func testChangeScopeLeavesNoRowInTheOldScope() async throws {
        let account = try Account(), store = ScopedItemStore.credentials(account.custodian)
        try await store.save(.add(item("NPM_TOKEN", group, description: "Publishes the npm packages"), value: "npm-1"), "")
        XCTAssertEqual(try account.station.hostRead(group, "NPM_TOKEN"), namedValue("npm-1"))
        let added = try await store.read(.credential)

        try await store.save(.move(try XCTUnwrap(added.first), to: .repo(Account.repo)), "save NPM_TOKEN for agora-build/dialf")
        XCTAssertEqual(account.station.commits, 2, "the new row, the old one's delete and the list in one commit")
        XCTAssertEqual(account.asked, 2)
        XCTAssertEqual(try account.station.hostRead(repo, "NPM_TOKEN"), namedValue("npm-1"))
        XCTAssertNil(try account.station.hostRead(group, "NPM_TOKEN"))
        let old = try await account.rows(group), new = try await account.rows(repo)
        XCTAssertEqual(old, [])
        XCTAssertEqual(new, ["NPM_TOKEN v1"])
        let names = try await account.names()
        XCTAssertEqual(names.entries, [entry("NPM_TOKEN", [repo], description: "Publishes the npm packages")])
        let read = try await store.read(.credential)
        XCTAssertEqual(read.map(\.scope), [.repo(Account.repo)])
    }

    func testCopyToMakesASeparateCredentialThatIsNoDefault() async throws {
        let account = try Account(), store = ScopedItemStore.credentials(account.custodian)
        try await store.save(.add(item("FISH_AUDIO_API_KEY", global, service: "Fish Audio", isDefault: true), value: "fa-1"), "")
        try await store.save(.add(item("FISH_AUDIO_DEMO_KEY", group, description: "Customer demos", service: "Fish Audio"),
            value: "fa-2"), "")
        var read = try await store.read(.credential)
        let before = account.station.commits

        try await store.save(.copy(read[1], to: .host("dev-1")), "copy FISH_AUDIO_DEMO_KEY to dev-1")
        XCTAssertEqual(account.station.commits, before + 1)
        XCTAssertEqual(try account.station.hostRead(group, "FISH_AUDIO_DEMO_KEY"), namedValue("fa-2"), "it stays where it was")
        XCTAssertEqual(try account.station.hostRead(host, "FISH_AUDIO_DEMO_KEY"), namedValue("fa-2"))
        var names = try await account.names()
        XCTAssertEqual(Array(names.entries.suffix(2)), [
            entry("FISH_AUDIO_DEMO_KEY", [group], service: "Fish Audio", description: "Customer demos"),
            entry("FISH_AUDIO_DEMO_KEY", [host], service: "Fish Audio", description: "Customer demos"),
        ], "its own entry, in its one scope")
        XCTAssertEqual(names.defaults, [CredListDefault(service: "Fish Audio", reference: "FISH_AUDIO_API_KEY", groupId: nil)])
        read = try await store.read(.credential)
        XCTAssertEqual(read.map(\.isDefault), [true, false, false])
        XCTAssertEqual(Set(read.map(\.id)).count, 3)

        // Each goes alone.
        try await store.save(.delete(read[1]), "delete FISH_AUDIO_DEMO_KEY from truck-genie")
        XCTAssertNil(try account.station.hostRead(group, "FISH_AUDIO_DEMO_KEY"))
        XCTAssertEqual(try account.station.hostRead(host, "FISH_AUDIO_DEMO_KEY"), namedValue("fa-2"))

        // The list's default names a reference, not a scope: a copy of the default one adds no default, and its
        // name is that default in its own scope too.
        try await store.save(.copy(read[0], to: .group(Account.group)), "copy FISH_AUDIO_API_KEY to truck-genie")
        names = try await account.names()
        XCTAssertEqual(names.defaults, [CredListDefault(service: "Fish Audio", reference: "FISH_AUDIO_API_KEY", groupId: nil)])
        read = try await store.read(.credential)
        XCTAssertEqual(read.map { "\($0.name) \($0.scope.scope) \($0.isDefault)" }, ["FISH_AUDIO_API_KEY global true",
            "FISH_AUDIO_DEMO_KEY host false", "FISH_AUDIO_API_KEY group true"])
    }

    func testChangeValueWritesTheRowAgainAndNothingElse() async throws {
        let account = try Account(), store = ScopedItemStore.credentials(account.custodian)
        try await store.save(.add(item("DEPLOY_KEY", group, description: "Deploys the site", service: "Deploy", isDefault: true),
            value: "old"), "")
        let names = try await account.names()
        var read = try await store.read(.credential)
        let added = try XCTUnwrap(read.first)

        let pem = "-----BEGIN PRIVATE KEY-----\nMIIEvQ\r\nIBADAN\n-----END PRIVATE KEY-----\n"
        try await store.save(.changeValue(added, value: pem), "change the value of DEPLOY_KEY in truck-genie")
        XCTAssertEqual(account.station.commits, 2)
        XCTAssertEqual(account.asked, 2, "one Touch ID")
        let rows = try await account.rows(group), after = try await account.names()
        XCTAssertEqual(rows, ["DEPLOY_KEY v2"])
        XCTAssertEqual(after, names, "its scope, description, service and default stay")
        read = try await store.read(.credential)
        var changed = added
        changed.detail = "Version 2 · never fetched"
        XCTAssertEqual(read, [changed])
        XCTAssertEqual(try account.station.hostRead(group, "DEPLOY_KEY"), namedValue(pem), "with its line breaks")

        // One that is gone can't be given a value.
        var gone = added
        gone.scope = .global
        do {
            try await store.save(.changeValue(gone, value: "new"), "")
            XCTFail("changed a credential that isn't there")
        } catch RemoteCredentialError.notFound {}
        XCTAssertEqual(account.station.commits, 2)
        XCTAssertNil(try account.station.hostRead(global, "DEPLOY_KEY"))
    }

    func testMakeDefaultChangesOnlyTheListsDefaults() async throws {
        let account = try Account(), store = ScopedItemStore.credentials(account.custodian)
        try await store.save(.add(item("FISH_AUDIO_API_KEY", global, service: "Fish Audio", isDefault: true), value: "fa-1"), "")
        try await store.save(.add(item("FISH_AUDIO_DEMO_KEY", group, service: "Fish Audio"), value: "fa-2"), "")
        try await store.save(.add(item("OPENAI_API_KEY", global, service: "OpenAI", isDefault: true), value: "sk-1"), "")
        var read = try await store.read(.credential)
        let entries = try await account.names().entries
        let rows = try await account.custodian.overview().scopes
        let commits = account.station.commits, asked = account.asked

        try await store.save(.makeDefault(read[1]), "make FISH_AUDIO_DEMO_KEY the default for Fish Audio")
        XCTAssertEqual(account.station.commits, commits + 1)
        XCTAssertEqual(account.asked, asked + 1)
        let names = try await account.names()
        XCTAssertEqual(names.defaults, [CredListDefault(service: "OpenAI", reference: "OPENAI_API_KEY", groupId: nil),
            CredListDefault(service: "Fish Audio", reference: "FISH_AUDIO_DEMO_KEY", groupId: nil)], "in place of the other")
        XCTAssertEqual(names.entries, entries)
        let after = try await account.custodian.overview().scopes
        XCTAssertEqual(after, rows, "no row has a new version")
        XCTAssertEqual(try account.station.hostRead(group, "FISH_AUDIO_DEMO_KEY"), namedValue("fa-2"))
        read = try await store.read(.credential)
        XCTAssertEqual(read.map(\.isDefault), [false, true, true])
    }

    func testDeleteRemovesTheRowItsEntryAndItsDefault() async throws {
        let account = try Account(), store = ScopedItemStore.credentials(account.custodian)
        try await store.save(.add(item("FISH_AUDIO_API_KEY", group, service: "Fish Audio", isDefault: true), value: "fa-1"), "")
        try await store.save(.add(item("NPM_TOKEN", group), value: "npm-1"), "")
        XCTAssertEqual(try account.station.hostRead(group, "FISH_AUDIO_API_KEY"), namedValue("fa-1"))
        var read = try await store.read(.credential)

        try await store.save(.delete(read[0]), "delete FISH_AUDIO_API_KEY from truck-genie")
        XCTAssertEqual(account.station.commits, 3)
        XCTAssertNil(try account.station.hostRead(group, "FISH_AUDIO_API_KEY"))
        XCTAssertEqual(try account.station.hostRead(group, "NPM_TOKEN"), namedValue("npm-1"))
        let rows = try await account.rows(group)
        XCTAssertEqual(rows, ["NPM_TOKEN v1"])
        let names = try await account.names()
        XCTAssertEqual(names, CredNamesList(entries: [entry("NPM_TOKEN", [group])], defaults: []))
        read = try await store.read(.credential)
        XCTAssertEqual(read.map(\.name), ["NPM_TOKEN"])

        // One that is already gone is refused, and nothing is written.
        do {
            try await store.save(.delete(try item("FISH_AUDIO_API_KEY", group)), "")
            XCTFail("deleted twice")
        } catch RemoteCredentialError.notFound {}
        XCTAssertEqual(account.station.commits, 3)
    }

    func testADefaultStaysWhileAnotherScopeHasItsName() async throws {
        let account = try Account(), store = ScopedItemStore.credentials(account.custodian)
        try await store.save(.add(item("FISH_AUDIO_API_KEY", global, service: "Fish Audio", isDefault: true), value: "fa-1"), "")
        var read = try await store.read(.credential)
        try await store.save(.copy(read[0], to: .group(Account.group)), "")
        try await store.save(.delete(read[0]), "")
        var names = try await account.names()
        XCTAssertEqual(names, CredNamesList(entries: [entry("FISH_AUDIO_API_KEY", [group], service: "Fish Audio")],
            defaults: [CredListDefault(service: "Fish Audio", reference: "FISH_AUDIO_API_KEY", groupId: nil)]))
        XCTAssertNil(try account.station.hostRead(global, "FISH_AUDIO_API_KEY"))
        XCTAssertEqual(try account.station.hostRead(group, "FISH_AUDIO_API_KEY"), namedValue("fa-1"))

        read = try await store.read(.credential)
        try await store.save(.delete(read[0]), "")
        names = try await account.names()
        XCTAssertEqual(names, CredNamesList(entries: [], defaults: []))
    }

    func testARefusedConfirmationThrowsCancellationAndWritesNothing() async throws {
        let account = try Account(), store = ScopedItemStore.credentials(account.custodian)
        account.approve = false
        do {
            try await store.save(.add(item("NPM_TOKEN", group), value: "npm-1"), "save NPM_TOKEN for truck-genie")
            XCTFail("saved without the owner")
        } catch is CancellationError {}
        XCTAssertEqual(account.asked, 1)
        XCTAssertEqual(account.station.commits, 0)

        account.approve = true
        try await store.save(.add(item("NPM_TOKEN", group), value: "npm-1"), "save NPM_TOKEN for truck-genie")
        let read = try await store.read(.credential)
        account.approve = false
        for change in [ScopedChange.delete(read[0]), .move(read[0], to: .global), .copy(read[0], to: .global),
            .changeValue(read[0], value: "npm-2")] {
            do {
                try await store.save(change, "")
                XCTFail("changed without the owner")
            } catch is CancellationError {}
        }
        XCTAssertEqual(account.station.commits, 1)
        let names = try await account.names()
        XCTAssertEqual(names.entries, [entry("NPM_TOKEN", [group])])
        XCTAssertEqual(try account.station.hostRead(group, "NPM_TOKEN"), namedValue("npm-1"))
        XCTAssertNil(try account.station.hostRead(global, "NPM_TOKEN"))
    }

    func testWhatAHostsCredentialsModeRefusesIsNotWritten() async throws {
        let account = try Account(), store = ScopedItemStore.credentials(account.custodian)
        func refused(_ change: ScopedChange) async -> String? {
            do { try await store.save(change, "") } catch { return error.localizedDescription }
            return nil
        }
        var why = await refused(.add(try item("ANTHROPIC_BASE_URL", global), value: "http://api.example.com"))
        XCTAssertEqual(why, RemoteCredentialError.invalidURL.errorDescription)
        why = await refused(.add(try item("ANTHROPIC_API_KEY", global), value: "sk ant"))
        XCTAssertEqual(why, "ANTHROPIC_API_KEY must be 1 to 4,096 bytes of visible ASCII.")
        XCTAssertEqual(account.station.commits, 0)
        XCTAssertEqual(account.asked, 0, "refused before Touch ID")

        try await store.save(.add(item("ANTHROPIC_BASE_URL", global), value: "https://api.example.com"), "")
        try await store.save(.add(item("ANTHROPIC_API_KEY", global), value: "sk-ant-1"), "")
        let both = "This scope already holds ANTHROPIC_API_KEY. Keep one of ANTHROPIC_API_KEY and ANTHROPIC_AUTH_TOKEN."
        why = await refused(.add(try item("ANTHROPIC_AUTH_TOKEN", global), value: "token"))
        XCTAssertEqual(why, both)
        try await store.save(.add(item("ANTHROPIC_AUTH_TOKEN", group), value: "token"), "")
        XCTAssertEqual(try account.station.hostRead(group, "ANTHROPIC_AUTH_TOKEN"), namedValue("token"), "another scope may hold it")

        // Change Scope… and Copy To… write the value in another scope, which holds one of the two as well.
        let read = try await store.read(.credential)
        let token = try XCTUnwrap(read.first { $0.name == "ANTHROPIC_AUTH_TOKEN" })
        let commits = account.station.commits, asked = account.asked
        why = await refused(.move(token, to: .global))
        XCTAssertEqual(why, both)
        why = await refused(.copy(token, to: .global))
        XCTAssertEqual(why, both)
        XCTAssertEqual(account.station.commits, commits)
        XCTAssertEqual(account.asked, asked)
        XCTAssertNil(try account.station.hostRead(global, "ANTHROPIC_AUTH_TOKEN"))
        try await store.save(.move(token, to: .host("dev-1")), "")
        XCTAssertEqual(try account.station.hostRead(host, "ANTHROPIC_AUTH_TOKEN"), namedValue("token"))
    }

    func testCredentialsAnotherSetupWroteCantBeReadAndAreStartedOver() async throws {
        let account = try Account(), first = ScopedItemStore.credentials(account.custodian)
        do { try await first.startOver(); XCTFail("they can be opened") } catch is StaleRevision {}
        try await first.save(.add(item("NPM_TOKEN", global), value: "npm-1"), "")
        // The same manager with none of the keys.
        let other = ScopedItemStore.credentials(account.client())
        do {
            _ = try await other.read(.credential)
            XCTFail("read as empty")
        } catch let error as RemoteCredentialError {
            XCTAssertEqual(error.localizedDescription,
                "The devices that could open this account’s saved credentials are gone. Start over, then enter them again.")
        }

        try await other.startOver()
        XCTAssertEqual(account.prompts.dropFirst(),
            ["sign this change to Atem credentials: Delete the saved credentials and start over with new keys."],
            "one Touch ID covers the hosts' new keys")
        var read = try await other.read(.credential)
        XCTAssertEqual(read, [])
        let unfinished = try await other.unfinished()
        XCTAssertFalse(unfinished)
        try await other.save(.add(item("NPM_TOKEN", global), value: "npm-2"), "")
        read = try await other.read(.credential)
        XCTAssertEqual(read.map(\.name), ["NPM_TOKEN"])
        XCTAssertEqual(try account.station.hostRead(global, "NPM_TOKEN"), namedValue("npm-2"))
    }
}

@MainActor
final class AgoraConnectionSavingTests: XCTestCase {
    private let global = CredScope.global, group = CredScope.group(Account.group), host = CredScope.host("dev-1")
    private let dev = AgoraProject(id: "0123456789abcdef0123456789abcdef", name: "Astation dev",
        vendorKey: "0123456789abcdef0123456789abcdef", signKey: "00112233445566778899aabbccddeeff", status: "active", created: 0)
    /// An Agora project with no certificate.
    private let playground = AgoraProject(id: "fedcba9876543210fedcba9876543210", name: "Playground",
        vendorKey: "fedcba9876543210fedcba9876543210", signKey: "", status: "active", created: 0)
    private let groups = [AccountGroup(id: Account.group, name: "truck-genie", address: "truck-genie", hosts: ["dev-1"],
        messaging: true, repos: [Account.repo])]
    private let hosts = [GroupHost(id: "dev-1", name: "Genie", label: "Genie (dev-1)", pairing: "Paired on Truck", status: .connected,
        hasKey: true)]

    private var account: Account!
    private var saving: ConnectionSaving!
    /// What the store read last, as the page keeps it.
    private var saved: AccountConnection?
    /// The projects whose certificate was fetched.
    private var fetched: [String] = []
    private var signInEnded = false

    override func setUp() async throws {
        account = try Account()
        saving = connection(account.custodian)
    }

    private func connection(_ custodian: RemoteCredentialCustodian) -> ConnectionSaving {
        .agora(custodian, projects: { [unowned self] in signInEnded ? nil : [dev, playground] }, key: { [unowned self] id in
            fetched.append(id)
            return try XCTUnwrap([dev, playground].first { $0.id == id })
        }, read: { [unowned self] in saved = $0 })
    }

    /// The page's connection: every Agora project, carrying what was read.
    private var shown: AccountConnection { .agora(projects: [dev, playground], account: "Example Inc", saved: saved) }

    /// A change as the Connections page saves it: the whole list, and what hosts read of it.
    private func save(_ reason: String = "change where agents can use Agora", from connection: AccountConnection? = nil,
        _ change: (inout AccountConnection) -> Void) async throws {
        var next = connection ?? shown
        change(&next)
        try await saving.save([next], ConnectionNames([next]), reason)
    }

    private func key(_ project: AgoraProject) -> CredContent {
        .connection(publicFields: [CredField(name: "app_id", value: project.vendorKey)],
            secretFields: project.signKey.isEmpty ? [] : [CredField(name: "certificate", value: project.signKey)], sessions: [])
    }

    func testAnItemTickedInTwoPlacesHasTwoRowsWithOneContent() async throws {
        try await save {
            $0.see([dev.id])
            $0.update(dev.id) { $0.places = [.group(Account.group), .host("dev-1")] }
        }
        XCTAssertEqual(account.station.commits, 1, "both rows and the list of names in one commit")
        XCTAssertEqual(account.asked, 1, "one Touch ID")
        XCTAssertEqual(fetched, [dev.id], "its certificate is fetched once")
        XCTAssertEqual(try account.station.hostRead(group, "Agora:Astation dev"), key(dev))
        XCTAssertEqual(try account.station.hostRead(host, "Agora:Astation dev"), key(dev))
        XCTAssertNil(try account.station.hostRead(global, "Agora:Astation dev"))
        let names = try await account.names()
        XCTAssertEqual(names, CredNamesList(entries: [entry("Agora:Astation dev", [group, host])], defaults: []))

        XCTAssertEqual(saved?.only, [dev.id])
        XCTAssertEqual(saved?.items.map(\.places), [[.group(Account.group), .host("dev-1")], []])
        XCTAssertEqual(saved?.revision, "1")
    }

    func testUntickingOnePlaceDeletesThatRowOnly() async throws {
        try await save {
            $0.see([dev.id])
            $0.update(dev.id) { $0.places = [.group(Account.group), .host("dev-1")] }
        }
        XCTAssertEqual(try account.station.hostRead(host, "Agora:Astation dev"), key(dev))

        try await save { $0.update(dev.id) { $0.places = [.group(Account.group)] } }
        XCTAssertEqual(account.station.commits, 2)
        XCTAssertNil(try account.station.hostRead(host, "Agora:Astation dev"))
        XCTAssertEqual(try account.station.hostRead(group, "Agora:Astation dev"), key(dev))
        let gone = try await account.rows(host), kept = try await account.rows(group)
        XCTAssertEqual(gone, [])
        XCTAssertEqual(kept, ["Agora:Astation dev v1"], "the row that stays isn't written again")
        XCTAssertEqual(fetched, [dev.id], "taking access away fetches no certificate")
        let names = try await account.names()
        XCTAssertEqual(names.entries, [entry("Agora:Astation dev", [group])])
    }

    func testAnItemThatGainsAPlaceIsWrittenInAllOfThem() async throws {
        try await save {
            $0.see([dev.id])
            $0.update(dev.id) { $0.places = [.group(Account.group)] }
        }
        try await save { $0.update(dev.id) { $0.places = [.group(Account.group), .global] } }
        XCTAssertEqual(try account.station.hostRead(global, "Agora:Astation dev"), key(dev))
        XCTAssertEqual(try account.station.hostRead(group, "Agora:Astation dev"), key(dev))
        let first = try await account.rows(group), second = try await account.rows(global)
        XCTAssertEqual(first, ["Agora:Astation dev v2"])
        XCTAssertEqual(second, ["Agora:Astation dev v1"])
        XCTAssertEqual(fetched, [dev.id, dev.id])
    }

    func testAnItemTickedWithNoPlaceHasAnEntryAndNoRow() async throws {
        try await save {
            $0.see([dev.id, playground.id])
            $0.update(playground.id) { $0.description = "Demos and experiments" }
        }
        XCTAssertEqual(account.station.commits, 1)
        XCTAssertEqual(fetched, [], "no certificate is fetched until it has access")
        let names = try await account.names()
        XCTAssertEqual(names.entries,
            [entry("Agora:Astation dev", []), entry("Agora:Playground", [], description: "Demos and experiments")])
        let rows = try await account.custodian.overview().scopes.map(\.rows)
        XCTAssertEqual(rows, [[]], "global holds only the list")
        XCTAssertEqual(saved?.shown.map(\.name), ["Astation dev", "Playground"])
        XCTAssertEqual(saved?.items.map(\.description), ["", "Demos and experiments"])
        XCTAssertEqual(saved?.items.map(\.places), [[], []])
    }

    func testAProjectAgoraGainsAfterTheWholeConnectionWasTickedStaysHidden() async throws {
        // Agora Console has only Astation dev when the whole connection is ticked.
        let whole = AccountConnection.agora(projects: [dev], account: nil, saved: nil)
        var pick = ConnectionPick([whole])
        pick.parts[0].ticks[0].on = true
        XCTAssertEqual(pick.say(whole), "All 1. New ones stay hidden")
        try await save(ConnectionPick.reason, from: whole) { $0.see(pick.only([whole])[$0.id] ?? []) }

        // The page reads again once Playground is there too.
        XCTAssertEqual(saved?.only, [dev.id])
        XCTAssertEqual(shown.hiddenLine, "Hidden from Atem: Playground")
        XCTAssertEqual(ConnectionPick([shown]).say(shown), "1 of 2. New ones stay hidden")
        let names = try await account.names()
        XCTAssertEqual(names.entries, [entry("Agora:Astation dev", [])])

        // Another change leaves it hidden.
        try await save { $0.update(dev.id) { $0.places = [.global] } }
        XCTAssertEqual(saved?.only, [dev.id])
        XCTAssertEqual(saved?.shown.map(\.name), ["Astation dev"])
    }

    func testAGroupWithNoCertificateHasNoSecret() async throws {
        try await save {
            $0.see([playground.id])
            $0.update(playground.id) { $0.places = [.global] }
        }
        XCTAssertEqual(try account.station.hostRead(global, "Agora:Playground"), .connection(publicFields: [
            CredField(name: "app_id", value: "fedcba9876543210fedcba9876543210")], secretFields: [], sessions: []))
    }

    func testHidingAnItemDeletesItsRowsItsEntryAndItsDefaults() async throws {
        try await save {
            $0.see([dev.id, playground.id])
            $0.update(dev.id) { $0.places = [.group(Account.group), .host("dev-1")] }
            $0.update(playground.id) { $0.places = [.global] }
            $0.makeDefault(dev.id, in: nil)
        }
        XCTAssertEqual(try account.station.hostRead(group, "Agora:Astation dev"), key(dev))

        try await save(ConnectionPick.reason) { $0.see([playground.id]) }
        XCTAssertNil(try account.station.hostRead(group, "Agora:Astation dev"))
        XCTAssertNil(try account.station.hostRead(host, "Agora:Astation dev"))
        XCTAssertEqual(try account.station.hostRead(global, "Agora:Playground"), key(playground))
        let names = try await account.names()
        XCTAssertEqual(names, CredNamesList(entries: [entry("Agora:Playground", [global])], defaults: []))
        XCTAssertEqual(saved?.only, [playground.id])
    }

    func testTheListOfNamesKeepsTheNamedValuesAndTakesTheConnectionsDefaults() async throws {
        let credentials = ScopedItemStore.credentials(account.custodian)
        try await credentials.save(.add(ScopedItem(kind: .credential, name: "FISH_AUDIO_API_KEY", scope: .global,
            service: "Fish Audio", isDefault: true), value: "fa-1"), "")
        try await credentials.save(.add(ScopedItem(kind: .credential, name: "AGORA_TEST_KEY", scope: .global, service: "agora",
            isDefault: true), value: "ag-1"), "")
        try await saving.refresh()

        try await save("make Astation dev the default Agora in truck-genie") {
            $0.see([dev.id, playground.id])
            $0.update(dev.id) {
                $0.places = [.group(Account.group)]
                $0.description = "Test calls for Astation"
            }
            $0.makeDefault(dev.id, in: Account.group)
        }
        var names = try await account.names()
        XCTAssertEqual(names.entries, [entry("Agora:Astation dev", [group], description: "Test calls for Astation"),
            entry("Agora:Playground", []), entry("FISH_AUDIO_API_KEY", [global], service: "Fish Audio"),
            entry("AGORA_TEST_KEY", [global], service: "agora")])
        XCTAssertEqual(names.defaults, [CredListDefault(service: "Agora", reference: "Agora:Astation dev", groupId: Account.group),
            CredListDefault(service: "Fish Audio", reference: "FISH_AUDIO_API_KEY", groupId: nil),
            CredListDefault(service: "agora", reference: "AGORA_TEST_KEY", groupId: nil)])
        XCTAssertEqual(try account.station.hostRead(global, "FISH_AUDIO_API_KEY"), namedValue("fa-1"))
        XCTAssertEqual(saved?.items.map(\.isDefault), [false, false])
        XCTAssertEqual(saved?.items.map(\.defaultIn), [[Account.group], []])
        XCTAssertEqual(saved?.items.first?.description, "Test calls for Astation")

        // A service has one default with no group, whether a named value or a connection has it.
        try await save("make Playground the default Agora") { $0.makeDefault(playground.id, in: nil) }
        names = try await account.names()
        XCTAssertEqual(names.defaults, [CredListDefault(service: "Agora", reference: "Agora:Astation dev", groupId: Account.group),
            CredListDefault(service: "Agora", reference: "Agora:Playground", groupId: nil),
            CredListDefault(service: "Fish Audio", reference: "FISH_AUDIO_API_KEY", groupId: nil)])
        XCTAssertEqual(saved?.items.map(\.isDefault), [false, true])
        let read = try await credentials.read(.credential)
        XCTAssertEqual(read.map(\.isDefault), [true, false])
    }

    func testRefreshReadsWhatTheStationHolds() async throws {
        try await saving.refresh()
        XCTAssertEqual(saved?.shown, [])
        XCTAssertNil(saved?.revision, "nothing is saved yet")

        try await save {
            $0.see([dev.id, playground.id])
            $0.update(dev.id) {
                $0.places = [.group(Account.group), .repo(Account.repo)]
                $0.description = "Test calls for Astation"
            }
            $0.makeDefault(dev.id, in: nil)
            $0.makeDefault(playground.id, in: Account.group)
        }
        // Another window of this Mac reads the same.
        saved = nil
        saving = connection(account.custodian)
        try await saving.refresh()
        XCTAssertEqual(saved?.items, [
            AccountConnection.Item(id: dev.id, name: "Astation dev", description: "Test calls for Astation",
                places: [.group(Account.group), .repo(Account.repo)], isDefault: true),
            AccountConnection.Item(id: playground.id, name: "Playground", defaultIn: [Account.group]),
        ])
        XCTAssertEqual(saved?.only, [dev.id, playground.id])
        XCTAssertEqual(saved?.revision, "1")
        XCTAssertEqual(shown.revision, "1", "the page carries it into its next change")
    }

    func testOnceTheSignInEndsWhatIsSavedIsShownAndNothingChanges() async throws {
        try await save {
            $0.see([dev.id])
            $0.update(dev.id) { $0.places = [.group(Account.group)]; $0.description = "Test calls for Astation" }
            $0.makeDefault(dev.id, in: nil)
        }
        for _ in 0..<2 {
            let ended = try XCTUnwrap(saved?.signedOut)
            XCTAssertEqual(ended.signedIn, "Agora Console · Needs sign-in")
            XCTAssertEqual(ended.shown.map(\.name), ["Astation dev"])
            XCTAssertEqual(ended.shown.map(\.places), [[.group(Account.group)]])
            XCTAssertEqual(ended.shown.map(\.description), ["Test calls for Astation"])
            XCTAssertEqual(ended.shown.map(\.isDefault), [true])
            // Again as the page reads it after the sign-in ended.
            signInEnded = true
            try await saving.refresh()
        }
        do {
            try await saving.save([XCTUnwrap(saved)], ConnectionNames([]), "")
            XCTFail("saved without a sign-in")
        } catch { XCTAssertEqual(error as? PortalAPIError, .connectAgora) }
        XCTAssertEqual(account.station.commits, 1, "nothing saved is changed or deleted")

        // Signed in again: the page reads its groups, with what was saved.
        signInEnded = false
        XCTAssertEqual(shown.shown, [], "what was kept can't stand in for a group")
        try await saving.refresh()
        XCTAssertEqual(saved?.shown.map(\.id), [dev.id])
        XCTAssertEqual(saved?.revision, "1")
    }

    func testASaveOnAStaleRevisionThrowsAndWritesNothing() async throws {
        try await save {
            $0.see([dev.id])
            $0.update(dev.id) { $0.places = [.group(Account.group)] }
        }
        let stale = shown
        XCTAssertEqual(stale.revision, "1")
        // The account's credentials change elsewhere.
        try await ScopedItemStore.credentials(account.custodian).save(.add(ScopedItem(kind: .credential, name: "NPM_TOKEN",
            scope: .global), value: "npm-1"), "")
        let names = try await account.names()
        let asked = account.asked

        do {
            try await save(from: stale) { $0.update(dev.id) { $0.places = [.global] } }
            XCTFail("saved over a change it hadn't read")
        } catch is StaleRevision {}
        XCTAssertEqual(account.station.commits, 2)
        XCTAssertEqual(account.asked, asked, "the owner isn't asked")
        let after = try await account.names()
        XCTAssertEqual(after, names)
        XCTAssertNil(try account.station.hostRead(global, "Agora:Astation dev"))
        XCTAssertEqual(try account.station.hostRead(group, "Agora:Astation dev"), key(dev))

        // Read again, the same change goes through.
        try await saving.refresh()
        XCTAssertEqual(saved?.revision, "2")
        try await save { $0.update(dev.id) { $0.places = [.global] } }
        XCTAssertEqual(try account.station.hostRead(global, "Agora:Astation dev"), key(dev))
        XCTAssertNil(try account.station.hostRead(group, "Agora:Astation dev"))
        XCTAssertEqual(saved?.revision, "3")
    }

    func testARefusedConfirmationThrowsCancellationAndWritesNothing() async throws {
        account.approve = false
        do {
            try await save {
                $0.see([dev.id])
                $0.update(dev.id) { $0.places = [.group(Account.group)] }
            }
            XCTFail("saved without the owner")
        } catch is CancellationError {}
        XCTAssertEqual(account.asked, 1)
        XCTAssertEqual(account.station.commits, 0)
        XCTAssertNil(saved)
        let names = try await account.names()
        XCTAssertEqual(names, CredNamesList(entries: [], defaults: []))
    }

    func testTickingAConnectionWithNoAccessAsksNothingOnceTheListExists() async throws {
        try await ScopedItemStore.credentials(account.custodian).save(.add(ScopedItem(kind: .credential, name: "NPM_TOKEN",
            scope: .global), value: "npm-1"), "")
        try await saving.refresh()
        try await save {
            $0.see([dev.id])
            $0.update(dev.id) { $0.places = [.group(Account.group)] }
        }
        XCTAssertEqual(account.asked, 2)
        // The core says which commit needs the owner: one that only adds a connection's entry with no scope doesn't.
        try await save(ConnectionPick.reason) { $0.see([dev.id, playground.id]) }
        XCTAssertEqual(account.asked, 2)
        XCTAssertEqual(account.station.commits, 3)
        let names = try await account.names()
        XCTAssertEqual(Set(names.entries), [entry("Agora:Astation dev", [group]), entry("Agora:Playground", []),
            entry("NPM_TOKEN", [global])])
    }
}

/// The Agora certificates kept up to date by themselves, through the Mac's own signer.
@MainActor
final class CertificateSyncTests: XCTestCase {
    private let global = CredScope.global
    private let hosts = [GroupHost(id: "dev-1", name: "Genie", label: "Genie (dev-1)", pairing: "Paired on Truck", status: .connected,
        hasKey: true)]
    /// What Agora Console gives for the project now.
    private var appID = "0123456789abcdef0123456789abcdef", certificate = "00112233445566778899aabbccddeeff"
    /// Whether Agora.Build can be reached.
    private var online = true
    private var fetched = 0
    /// This Mac's client for the account signed in to; nil when signed out.
    private var client: RemoteCredentialCustodian?

    private var dev: AgoraProject {
        AgoraProject(id: "0123456789abcdef0123456789abcdef", name: "Astation dev", vendorKey: appID, signKey: certificate,
            status: "active", created: 0)
    }

    private var key: CredContent {
        .connection(publicFields: [CredField(name: "app_id", value: appID)],
            secretFields: [CredField(name: "certificate", value: certificate)], sessions: [])
    }

    private func sync() -> CertificateSync {
        CertificateSync(custodian: { [unowned self] in
            guard let client else { throw AtemCredentialServiceError.signedOut }
            return client
        }, projects: { [unowned self] in [dev] }, key: { [unowned self] _ in
            fetched += 1
            guard online else { throw URLError(.notConnectedToInternet) }
            return dev
        })
    }

    /// An account whose Astation dev is ticked for every host, as the Connections page saves it.
    private func ticked() async throws -> Account {
        let account = try Account(), dev = dev
        client = account.custodian
        var next = AccountConnection.agora(projects: [dev], account: nil, saved: nil)
        next.see([dev.id])
        next.update(dev.id) { $0.places = [.global] }
        try await ConnectionSaving.agora(account.custodian, projects: { [dev] }, key: { _ in dev }, read: { _ in })
            .save([next], ConnectionNames([next]), "")
        XCTAssertEqual(account.asked, 1)
        return account
    }

    func testAChangedCertificateIsSavedForTheSameHostsWithNoTouchID() async throws {
        let account = try await ticked(), sync = sync()
        var saved = await sync.update()
        XCTAssertEqual(saved, 0, "Agora has the one that is saved")
        XCTAssertEqual(fetched, 1)
        XCTAssertEqual(account.station.commits, 1)

        certificate = "ffeeddccbbaa99887766554433221100"
        saved = await sync.update()
        XCTAssertEqual(saved, 1)
        XCTAssertEqual(account.station.commits, 2)
        XCTAssertEqual(account.asked, 1, "no Touch ID")
        XCTAssertEqual(try account.station.hostRead(global, "Agora:Astation dev"), key)
        let names = try await account.names()
        XCTAssertEqual(names.entries, [entry("Agora:Astation dev", [global])])
    }

    func testItDoesNothingWhenItCantReachAgoraOrReadTheCredentials() async throws {
        let account = try await ticked(), sync = sync()
        let first = key
        certificate = "ffeeddccbbaa99887766554433221100"

        // Agora.Build can't be reached: hosts go on with the last one.
        online = false
        var saved = await sync.update()
        XCTAssertEqual(saved, 0)
        XCTAssertEqual(fetched, 1)
        online = true

        // Signed out, and then another setup of this Mac, which holds none of the keys.
        for unreadable in [nil, account.client()] {
            client = unreadable
            saved = await sync.update()
            XCTAssertEqual(saved, 0)
        }
        XCTAssertEqual(fetched, 1, "no certificate is fetched for credentials that can't be read")
        XCTAssertEqual(account.station.commits, 1)
        XCTAssertEqual(account.asked, 1)
        XCTAssertEqual(try account.station.hostRead(global, "Agora:Astation dev"), first)
    }

    func testAChangeTheOwnerWouldConfirmIsNeitherAskedNorSaved() async throws {
        let account = try await ticked(), sync = sync()
        let first = key
        // Another App ID is no new certificate, so the core asks for the owner, and nobody is there.
        appID = "0123456789abcdef0123456789abcdee"
        certificate = "ffeeddccbbaa99887766554433221100"
        let saved = await sync.update()
        XCTAssertEqual(saved, 0)
        XCTAssertEqual(fetched, 1)
        XCTAssertEqual(account.asked, 1, "no Touch ID")
        XCTAssertEqual(account.station.commits, 1)
        XCTAssertEqual(try account.station.hostRead(global, "Agora:Astation dev"), first)
    }
}

/// Settings › Credentials and Settings › Connections on one account, as the Settings window builds them.
@MainActor
final class CredentialPagesTests: XCTestCase {
    private let dev = AgoraProject(id: "0123456789abcdef0123456789abcdef", name: "Astation dev",
        vendorKey: "0123456789abcdef0123456789abcdef", signKey: "00112233445566778899aabbccddeeff", status: "active", created: 0)
    private let hosts = [GroupHost(id: "dev-1", name: "Genie", label: "Genie (dev-1)", pairing: "Paired on Truck", status: .connected,
        hasKey: true)]

    /// The account signed in to; nil when signed out.
    private var account: Account?
    private var appeared = 0
    private let rows = Rows()

    /// A store of memory and vaults that keeps what it is given.
    private final class Rows: RemoteScopedStore {
        var items: [RemoteScopedItem] = []

        func items(_ kind: RemoteScopedItem.Kind, when: (Date) -> String) async throws -> [RemoteScopedItem] {
            items.filter { $0.kind == kind }
        }

        func save(_ change: RemoteScopedChange) async throws {
            if case .add = change.op { return items.append(change.item) }
            guard let index = items.firstIndex(of: change.item) else { throw RemoteCredentialStoreError.stale }
            items.remove(at: index)
        }
    }

    func testMemoryAndVaultsHaveAStoreOfTheirOwn() async throws {
        account = try Account()
        let pages = pages()
        let fact = ScopedItem(id: "fact-1", kind: .fact, name: "Run tests first", scope: .group("web"))
        let vault = ScopedItem(id: "v-1", kind: .vault, name: "Plans", detail: "No entries yet", scope: .repo("github.com/agora-build/atem"))
        for item in [fact, vault] { try await pages.items.save(.add(item, value: nil), nil) }
        let facts = try await pages.items.read(.fact), vaults = try await pages.items.read(.vault)
        XCTAssertEqual(facts, [fact])
        XCTAssertEqual(vaults, [vault])
        XCTAssertEqual(account?.station.commits, 0)
        XCTAssertEqual(account?.asked, 0, "no Touch ID")

        try await pages.items.save(.delete(fact), nil)
        do {
            try await pages.items.save(.move(fact, to: .global), nil)
            XCTFail("moved a fact that is gone")
        } catch { XCTAssertTrue(error is StaleRevision, "\(error)") }
    }

    private func pages() -> CredentialPages {
        CredentialPages(custodian: { [unowned self] in
            guard let account else { throw AtemCredentialServiceError.signedOut }
            return account.custodian
        }, rows: { [unowned self] in rows }, projects: { [dev] in [dev] }, key: { [dev] _ in dev }, appeared: { [unowned self] in appeared += 1 })
    }

    /// Ticks Astation dev for every host, as the Connections page saves it.
    private func tick(_ pages: CredentialPages) async throws {
        var next = AccountConnection.agora(projects: [dev], account: nil, saved: pages.saved)
        next.see([dev.id])
        next.update(dev.id) { $0.places = [.global] }
        try await pages.connections.save([next], ConnectionNames([next]), "")
    }

    func testBothPagesShowWhatIsSavedForAgoraConsole() async throws {
        account = try Account()
        let pages = pages()
        XCTAssertNil(pages.saved, "nothing is read until a page appears")

        await pages.refresh()
        XCTAssertEqual(appeared, 1)
        XCTAssertEqual(pages.saved?.shown, [])
        XCTAssertNil(pages.saved?.revision)

        try await tick(pages)
        XCTAssertEqual(pages.saved?.shown.map(\.name), ["Astation dev"], "a save reads what it left")
        XCTAssertEqual(pages.saved?.shown.first?.places, [.global])
        XCTAssertEqual(pages.saved?.revision, "1")
        // The Credentials page lists it above the named values.
        let shown = [AccountConnection.agora(projects: [dev], account: nil, saved: pages.saved)]
        XCTAssertEqual(ScopedList.connected(shown, in: nil, groups: [], hosts: hosts).map(\.title), ["Agora: Astation dev"])

        try await pages.items.save(.add(ScopedItem(kind: .credential, name: "NPM_TOKEN", scope: .global), value: "npm-1"), "")
        let named = try await pages.items.read(.credential)
        XCTAssertEqual(named.map(\.name), ["NPM_TOKEN"], "a connection's row isn't a named value")
        await pages.refresh()
        XCTAssertEqual(pages.saved?.shown.map(\.name), ["Astation dev"], "the named value left the connection as it was")
        XCTAssertEqual(pages.saved?.revision, "2")
    }

    func testAgentToolsAreSavedAndReadBack() async throws {
        let account = try Account()
        self.account = account
        let pages = pages()
        var tools = try await pages.tools.read()
        XCTAssertEqual(appeared, 1)
        XCTAssertNil(tools.revision)
        XCTAssertEqual(Set(tools.entries.map(\.id)), Set(credToolsBuiltIn().map(\.id)), "with nothing saved, what comes with Atem")
        XCTAssertEqual(account.station.commits, 0)

        let first = tools.revision
        tools.entries.append(RemoteAgentTool(kind: .tool, places: [RemoteConnectionPlace(.global)], name: "GitHub command line", command: "gh",
            text: "For issues, use gh."))
        try await pages.tools.save(tools.entries, tools.revision)
        XCTAssertEqual(account.prompts.last?.hasPrefix("sign this change to Atem credentials: Save the agent tools"), true)
        tools = try await pages.tools.read()
        XCTAssertEqual([tools.revision, tools.entries.last?.name], ["1", "GitHub command line"])

        // A tick asks nothing.
        let asked = account.asked, dialf = try XCTUnwrap(tools.entries.firstIndex { $0.id == "dialf" })
        tools.entries[dialf].on = true
        try await pages.tools.save(tools.entries, tools.revision)
        XCTAssertEqual(account.asked, asked)
        let read = try await pages.tools.read()
        XCTAssertEqual(read.entries, tools.entries)
        do {
            try await pages.tools.save(read.entries, first)
            XCTFail("saved over a newer list")
        } catch { XCTAssertTrue(error is StaleRevision, "\(error)") }
        let named = try await pages.items.read(.credential)
        XCTAssertEqual(named, [], "it is no named value")
    }

    func testMCPServersAreReadAgainAfterEverySave() async throws {
        let account = try Account()
        self.account = account
        let pages = pages(), saving = pages.serverSaving
        await pages.refresh()
        XCTAssertEqual(pages.servers, RemoteMcpServers(revision: nil, servers: []))

        try await saving.save(RemoteMcpServer(name: "GitHub", places: [RemoteConnectionPlace(.global)], url: "https://mcp.example.com/",
            keys: [RemoteMcpKey(kind: .header, name: "Authorization", value: "Bearer sample-1")]), pages.servers?.revision)
        let github = try XCTUnwrap(pages.servers?.servers.first)
        XCTAssertEqual([github.ref, github.name, github.url], ["MCP:GitHub", "GitHub", "https://mcp.example.com/"])
        XCTAssertEqual(github.keys, [RemoteMcpKey(kind: .header, name: "Authorization")], "a page never gets the value")
        XCTAssertEqual(pages.saved?.revision, "1", "Agora Console's connection is read with them")
        XCTAssertEqual(pages.saved?.shown, [], "which they are no part of")

        // Each save of the account's credentials is what the next one of either is based on.
        try await tick(pages)
        try await saving.changeKey(try XCTUnwrap(McpKeyChange.all([github]).first), "Bearer sample-2", pages.servers?.revision)
        try await pages.items.save(.add(ScopedItem(kind: .credential, name: "NPM_TOKEN", scope: .global), value: "npm-1"), "")
        var off = github
        off.on = false
        let asked = account.asked
        try await saving.save(off, pages.servers?.revision)
        XCTAssertEqual(account.asked, asked, "a tick asks nothing")
        XCTAssertEqual(pages.servers?.servers, [off])
        XCTAssertEqual(pages.saved?.shown.map(\.name), ["Astation dev"])
        let named = try await pages.items.read(.credential)
        XCTAssertEqual(named.map(\.name), ["NPM_TOKEN"], "a server's row isn't a named value")

        do {
            try await saving.delete(github.id, "1")
            XCTFail("deleted on an older list")
        } catch { XCTAssertTrue(error is StaleRevision, "\(error)") }
        try await saving.delete(github.id, pages.servers?.revision)
        XCTAssertEqual(pages.servers?.servers, [])
        XCTAssertNil(try account.station.hostRead(.global, "MCP:GitHub"))
        XCTAssertEqual(pages.saved?.shown.map(\.name), ["Astation dev"])
    }

    func testEveryReadAndSaveIsOnTheAccountSignedInToNow() async throws {
        let first = try Account(), second = try Account()
        account = first
        let pages = pages()
        try await tick(pages)
        try await pages.items.save(.add(ScopedItem(kind: .credential, name: "NPM_TOKEN", scope: .global), value: "npm-1"), "")

        // Signed out: each page says why, and the last account's choices aren't shown.
        account = nil
        do {
            _ = try await pages.items.read(.credential)
            XCTFail("read while signed out")
        } catch let error as AtemCredentialServiceError { XCTAssertEqual(error, .signedOut) }
        do {
            try await pages.connections.refresh()
            XCTFail("read while signed out")
        } catch let error as AtemCredentialServiceError { XCTAssertEqual(error, .signedOut) }
        XCTAssertNotNil(pages.saved, "a refresh the page asked for itself keeps what it shows")
        XCTAssertNil(pages.unread)
        await pages.refresh()
        XCTAssertNil(pages.saved)
        XCTAssertEqual(pages.unread, AtemCredentialServiceError.signedOut.localizedDescription, "Connections says why")

        // Another account has its own.
        account = second
        await pages.refresh()
        XCTAssertEqual(pages.saved?.shown, [])
        XCTAssertNil(pages.unread)
        let named = try await pages.items.read(.credential)
        XCTAssertEqual(named, [])
        XCTAssertEqual(second.station.commits, 0)
        XCTAssertEqual(first.station.commits, 2)
    }

    func testConnectionsSaysThatNoDeviceCanOpenWhatIsSavedAndStartsOver() async throws {
        let account = try Account()
        self.account = account
        let pages = pages()
        try await tick(pages)
        account.keystore.lose()

        await pages.refresh()
        XCTAssertTrue(pages.lost)
        XCTAssertNil(pages.saved)
        XCTAssertEqual(pages.unread, RemoteCredentialError.takeoverRequired(signer: nil).localizedDescription)

        account.approve = false
        do { try await pages.startOver(); XCTFail("started over without the owner") } catch is CancellationError {}
        XCTAssertTrue(pages.lost)
        XCTAssertEqual(account.station.commits, 1)

        account.approve = true
        try await pages.items.startOver()
        XCTAssertFalse(pages.lost)
        XCTAssertNil(pages.unread)
        XCTAssertEqual(pages.saved?.shown, [])
        try await tick(pages)
        XCTAssertEqual(pages.saved?.shown.map(\.name), ["Astation dev"])

        // It can be opened: nothing is deleted.
        do { try await pages.startOver(); XCTFail("started over") } catch is StaleRevision {}
        XCTAssertEqual(pages.saved?.shown.map(\.name), ["Astation dev"])
    }

    func testAHostsCertificateThatTheStationLacksIsUploaded() async throws {
        let account = try Account(certified: false)
        let stranger = RemoteCredentialCertificate(hostTrustGen: 1,
            certificate: RemoteCredentialSigned(statement: Data("statement".utf8), signature: Data(repeating: 1, count: 64)),
            hostChannelPub: Data(repeating: 2, count: 32), nonceA: Data(repeating: 3, count: 32), nonceS: Data(repeating: 4, count: 32))
        try await account.custodian.offer([:])
        XCTAssertEqual(account.station.uploaded, [:])

        // dev-1 is a host of the account. dev-9 isn't, so its certificate stays here.
        try await account.custodian.offer(["dev-1": account.certificate, "dev-9": stranger])
        XCTAssertEqual(account.station.uploaded, ["dev-1": try account.certificate.uploadBody()])

        // A Station that holds it is sent nothing.
        let certified = try Account()
        try await certified.custodian.offer(["dev-1": certified.certificate])
        XCTAssertEqual(certified.station.uploaded, [:])
    }

    func testConnectionsAndCredentialsAreSettingsPanesOnTheSameGroups() async throws {
        _ = NSApplication.shared
        let list = try GroupListFixture(), store = AccountGroups(access: list.access)
        let (connections, tools, credentials) = SettingsWindowController.credentialTabItems(
            hubManager: AstationHubManager(skipProjectLoad: true), pages: pages(), groups: store)
        XCTAssertEqual([connections, tools, credentials].map { $0.identifier as? String }, ["connections", "agent-tools", "credentials"])
        XCTAssertEqual([connections, tools, credentials].map(\.label), ["Connections", "Agent Tools", "Credentials"])
        // Each page has the design's colour behind its symbol.
        for (pane, color) in ["general": 0x8E8E93, "account": 0x3478F6, "groups": 0x6E56CF, "connections": 0x0B7285, "agent-tools": 0x6E56CF,
            "integrations": 0x2F9E57, "credentials": 0xE8890C, "shortcuts": 0x7C7C84, "recording": 0x0F9AA8, "transcription": 0x5B6CF0, "dictation": 0xE5484D,
            "security": 0x1C7ED6, "about": 0x8E8E93] {
            // Drawn as on a Retina screen: a thin symbol has no whole white pixel at 20.
            let tile = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 40, pixelsHigh: 40, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0)?.retagging(with: .sRGB))
            tile.size = NSSize(width: 20, height: 20)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: tile)
            SettingsWindowController.sidebarIcon(pane).draw(in: NSRect(x: 0, y: 0, width: 20, height: 20))
            NSGraphicsContext.restoreGraphicsState()
            func rgb(_ x: Int, _ y: Int) -> [Int] { var p = [Int](repeating: 0, count: 4); tile.getPixel(&p, atX: x, y: y); return Array(p.prefix(3)) }
            let edge = rgb(20, 2), wanted = [color >> 16, color >> 8 & 0xFF, color & 0xFF]
            XCTAssertTrue(zip(edge, wanted).allSatisfy { abs($0 - $1) <= 2 }, "\(pane): \(edge), not \(wanted)")
            XCTAssertTrue((0..<40).contains { x in (0..<40).contains { y in (rgb(x, y).min() ?? 0) > 200 } }, "\(pane) shows no white symbol")
        }

        // Integrations sits between Connections and Credentials in the sidebar.
        let tabs = NSTabView(), integrations = NSTabViewItem(identifier: "integrations")
        for item in [connections, integrations, credentials] { tabs.addTabViewItem(item) }
        tabs.selectTabViewItem(integrations)
        let credentialsPane = try XCTUnwrap(credentials.viewController as? NSHostingController<CredentialsPane>)
        credentialsPane.rootView.showConnections()
        XCTAssertTrue(tabs.selectedTabViewItem === connections)
        let connectionsPane = try XCTUnwrap(connections.viewController as? NSHostingController<ConnectionsPane>)
        connectionsPane.rootView.showCredentials()
        XCTAssertTrue(tabs.selectedTabViewItem === credentials)

        // Both pages show the one store's groups, which a group's page saves through.
        guard case .save(let web, let reason) = GroupPage.create(name: "Web", hosts: ["truck"], repos: [], messaging: false,
            existing: []) else { return XCTFail("the page refused the group") }
        await store.refresh()
        try await store.saving.set(web, reason)
        XCTAssertEqual(store.groups.map(\.name), ["Web"])
        XCTAssertTrue(connectionsPane.rootView.groups === store)
        XCTAssertTrue(credentialsPane.rootView.groups === store)
    }
}

/// Agents' requests and what they have for one session, from dev-1's channel to its credentials.
@MainActor
final class AgentRequestStoresTests: XCTestCase {
    private let session = "ses-abcdefgh2345", id = "3f0c9a52-7d1e-4b8a-9c46-2e5d8f71a0b3"
    private var answers: [CredAnswer] = []
    private var isAsking = true
    private var asksFor = "NPM_TOKEN"
    private lazy var items = RemoteHostItems(host: RemoteWorkHost(account: "acct-1", device: "dev-1", trust: 1)) { [unowned self] in
        try perform($0)
    }

    /// dev-1 at the other end of the channel, with one request until it is answered.
    private func perform(_ operation: RemoteAgentOperation) throws -> String {
        let operationID = UUID().uuidString.lowercased(), op: String, fields: [String: Any]
        switch operation {
        case .credRequests:
            (op, fields) = ("cred_requests_result", ["requests": isAsking ? [["request_id": id, "ref": asksFor,
                "why": "Publish the package", "session_id": session, "group_id": Account.group, "repo": Account.repo,
                "created_at": 1_799_999_999_000, "expires_at": 1_800_086_399_000] as [String: Any]] : []])
        case .credAnswer(let request, let answer):
            answers.append(answer)
            isAsking = false
            (op, fields) = ("cred_answer_result", ["request_id": request, "outcome": "recorded"])
        default: throw RemoteChannelError.notReady
        }
        let data = fields.merging(["v": 1, "op": op, "id": UUID().uuidString.lowercased(), "re": operationID]) { mine, _ in mine }
        let json = String(decoding: try JSONSerialization.data(withJSONObject: ["type": "session", "data": data]), as: UTF8.self)
        Task { XCTAssertTrue(items.receive(.family(family: "session", op: op, json: json))) }
        return operationID
    }

    private func pages(_ account: Account, channel: @escaping @MainActor (OwnerConfirmation) async throws -> Void = { _ in })
        -> (requests: AgentRequests, sessions: SessionAccesses, shared: RemoteAgentRequests) {
        let agents = [session: RemoteAgentRequests.Agent(provider: "claude", process: "p", group: Account.group, state: "running")!]
        let shared = RemoteAgentRequests(device: "mgr-1", environment: .init(items: { [unowned self] _ in items }, agents: { _ in agents },
            store: { RemoteCredentialStore(account.custodian) }, connections: { [] }, key: { _ in throw RemoteChannelError.notReady },
            now: { 1_800_000_000_000 }))
        let sessions = SessionAccesses(store: SessionAccessStore(store: { RemoteCredentialStore(account.custodian) }, agents: { _ in agents }))
        let requests = AgentRequests(store: AgentRequestStore(requests: { shared }, agents: { _ in agents },
            channel: { [unowned self] host, owner in
                XCTAssertEqual(host, "dev-1")
                try await channel(owner)
                return items
            }), sessions: sessions, now: { Date(timeIntervalSince1970: 1_800_000_000) })
        return (requests, sessions, shared)
    }

    private func add(to account: Account) async throws {
        try await ScopedItemStore.credentials(account.custodian)
            .save(.add(ScopedItem(kind: .credential, name: "NPM_TOKEN", scope: .repo(Account.repo)), value: "npm-1"), nil)
    }

    func testAnApprovalForTheSessionIsListedUntilItIsRemoved() async throws {
        let account = try Account(), host = CredScope.host("dev-1"), genie = GroupHost(id: "dev-1", name: "Genie", label: "Genie (dev-1)",
            pairing: "Paired on Truck", status: .connected, hasKey: true)
        try await add(to: account)
        let asked = account.asked, (requests, sessions, shared) = pages(account)
        await shared.read("dev-1")
        await requests.read()
        let request = try XCTUnwrap(requests.on(.credentials).first)
        XCTAssertEqual([request.id, request.ref, request.host, request.agent, request.session, request.group, request.repo],
            [id, "NPM_TOKEN", "dev-1", "Claude Code", session, Account.group, Account.repo])

        await requests.answer(request, .session, reason: "shown by the signer")
        XCTAssertNil(requests.failure)
        XCTAssertEqual(answers, [.session])
        XCTAssertEqual(account.asked, asked + 1, "one Touch ID")
        XCTAssertEqual(account.prompts.last?.hasPrefix("sign this change to Atem credentials: "), true)
        XCTAssertTrue(requests.open.isEmpty)
        XCTAssertEqual(try account.station.hostRead(host, "NPM_TOKEN"), .value(value: "npm-1", sessions: [session]))
        let access = try XCTUnwrap(sessions.list.first)
        XCTAssertEqual([access.name, access.host, access.agent, access.group], ["NPM_TOKEN", "dev-1", "Claude Code", Account.group])

        await sessions.remove(access, hosts: [genie])
        XCTAssertNil(sessions.failure)
        XCTAssertTrue(sessions.list.isEmpty)
        XCTAssertEqual(account.asked, asked + 1, "taking access away asks nothing")
        XCTAssertNil(try account.station.hostRead(host, "NPM_TOKEN"))
    }

    func testAnMCPServerForTheSessionIsListedByItsName() async throws {
        let account = try Account(), host = CredScope.host("dev-1")
        try await RemoteCredentialStore(account.custodian).save(RemoteMcpServer(name: "GitHub",
            places: [RemoteConnectionPlace(.repo(Account.repo))], url: "https://mcp.example.com/",
            keys: [RemoteMcpKey(kind: .header, name: "Authorization", value: "Bearer sample-1")]), revision: nil)
        asksFor = "MCP:GitHub"
        let (requests, sessions, shared) = pages(account)
        await shared.read("dev-1")
        await requests.read()
        let request = try XCTUnwrap(requests.on(.connections).first, "Connections has it")
        await requests.answer(request, .session, reason: nil)
        XCTAssertNil(requests.failure)
        XCTAssertNotNil(try account.station.hostRead(host, "MCP:GitHub"))
        XCTAssertEqual(sessions.list.map(\.name), ["MCP server GitHub"])
    }

    func testTheAnswerThatOpenedTheChannelSignsTheApprovalToo() async throws {
        let account = try Account()
        try await add(to: account)
        let asked = account.asked
        var connects = 0
        let (requests, _, shared) = pages(account) { owner in
            let at = await owner.answer { connects += 1; return true }
            XCTAssertNotNil(at)
        }
        await shared.read("dev-1")
        await requests.read()
        await requests.answer(try XCTUnwrap(requests.open.first), .group, reason: nil)
        XCTAssertNil(requests.failure)
        XCTAssertEqual(answers, [.group])
        XCTAssertEqual([connects, account.asked - asked], [1, 0])
    }

    func testADenialAsksNothingAndOneThatDoesntConfirmStays() async throws {
        let account = try Account()
        try await add(to: account)
        let (requests, _, shared) = pages(account)
        await shared.read("dev-1")
        await requests.read()
        let request = try XCTUnwrap(requests.open.first), commits = account.station.commits
        account.approve = false
        await requests.answer(request, .host, reason: nil)
        XCTAssertNil(requests.failure, "not confirmed is no failure")
        XCTAssertEqual(requests.open, [request])
        XCTAssertEqual(answers, [])
        let asked = account.asked
        await requests.answer(request, .denied, reason: nil)
        XCTAssertEqual(answers, [.denied])
        XCTAssertEqual([account.asked, account.station.commits], [asked, commits])
        XCTAssertTrue(requests.open.isEmpty)
    }
}
