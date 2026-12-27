import AtemClient
import Foundation
import XCTest
@testable import AstationRemote

/// acct-1 of the pinned core's vectors: mgr-1 manages it, and dev-1 is its host, in the vectors' project, which
/// holds the vectors' repo. The real custodian writes to the Station in memory.
final class Account {
    let station: CredMemoryStation
    let signer = CredTestSigner()
    private(set) lazy var custodian = client()
    var store: RemoteCredentialStore { RemoteCredentialStore(custodian) }
    private let log: MembershipLog
    private let genesis: String
    private let now: HostClock

    init() async throws {
        let list = try CredVectors.list()
        log = list.log
        genesis = list.genesis
        now = list.now
        station = CredMemoryStation(log: log)
        try await custodian.uploadCertificate(device: "dev-1", certificate: CredVectors.certificate(log: log))
    }

    /// The device's client for the account, with a keystore of its own: a second one is another setup of the device.
    func client() -> RemoteCredentialCustodian {
        let log = log, now = now
        let view = CredListView(hosts: ["dev-1"],
            projects: [CredLiveProject(projectId: CredVectors.projectID, hosts: ["dev-1"], repos: [CredVectors.repo.id!])])
        return RemoteCredentialCustodian(account: CredVectors.account, genesis: genesis, signer: "mgr-1", keyID: signer.keyID,
            station: station, storage: CredMemoryStorage(), membership: { log }, listView: { _ in view }, signing: signer,
            clock: { now })
    }

    /// One more current manager of the account, who could hand this device the keys.
    func addManager() throws { try CredVectors.addManager("mgr-2", to: log, now: now) }

    /// How many commits the Station was sent.
    var commits: Int { station.locked { station.commitBodies.count } }

    /// How many times the owner was asked to confirm.
    var asked: Int { signer.summaries.count }

    func names() async throws -> CredNamesList { try await custodian.names() }

    /// The rows the Station holds in a scope, by reference and version. nil when it has no such scope.
    func rows(_ scope: CredScope) async throws -> [String]? {
        try await custodian.overview().scopes.first { $0.scope == scope }?.rows.map { "\($0.reference) v\($0.version)" }
    }

    /// What `atem cred get` reads on dev-1. nil when the Station has no such row.
    func hostRead(_ scope: CredScope, _ reference: String) throws -> CredContent? {
        do { return try station.hostRead(scope, reference) } catch let error as CredHostReadError where error.code == "not_found" {
            return nil
        }
    }
}

private func namedValue(_ value: String) -> CredContent { .value(value: value, sessions: []) }

private func entry(_ reference: String, _ scopes: [CredScope], service: String? = nil, description: String = "") -> CredListEntry {
    CredListEntry(reference: reference, service: service, description: description, scopes: scopes)
}

private func place(_ scope: CredScope) -> RemoteConnectionPlace { RemoteConnectionPlace(scope)! }

private let global = CredScope.global, project = CredVectors.project, repo = CredVectors.repo, host = CredScope.host("dev-1")

final class RemoteCredentialStoreTests: XCTestCase {
    private func item(_ name: String, _ scope: CredScope, description: String = "", service: String? = nil,
        isDefault: Bool = false) -> RemoteScopedItem {
        RemoteScopedItem(kind: .credential, name: name, description: description, scope: place(scope), service: service,
            isDefault: isDefault)
    }

    private func add(_ item: RemoteScopedItem, _ value: String?) -> RemoteScopedChange { .init(op: .add, item: item, value: value) }
    private func move(_ item: RemoteScopedItem, to scope: CredScope) -> RemoteScopedChange { .init(op: .move, item: item, to: place(scope)) }
    private func copy(_ item: RemoteScopedItem, to scope: CredScope) -> RemoteScopedChange { .init(op: .copy, item: item, to: place(scope)) }
    private func delete(_ item: RemoteScopedItem) -> RemoteScopedChange { .init(op: .delete, item: item) }

    private func credentials(_ store: RemoteCredentialStore) async throws -> [RemoteScopedItem] {
        try await store.items(.credential) { "at \(Int($0.timeIntervalSince1970))" }
    }

    func testAnAddedValueIsOnTheStationAndReadBack() async throws {
        let account = try await Account(), store = account.store
        var read = try await credentials(store)
        XCTAssertEqual(read, [])

        try await store.save(add(item("NPM_TOKEN", project, description: "Publishes the npm packages"), "npm-1"))
        XCTAssertEqual(account.commits, 1, "the row and the list of names in one commit")
        XCTAssertEqual(account.asked, 1, "one confirmation")
        let names = try await account.names()
        XCTAssertEqual(names, CredNamesList(entries: [entry("NPM_TOKEN", [project], description: "Publishes the npm packages")],
            defaults: []))

        read = try await credentials(store)
        XCTAssertEqual(read, [RemoteScopedItem(id: "project \(CredVectors.projectID) npm_token", kind: .credential, name: "NPM_TOKEN",
            description: "Publishes the npm packages", detail: "Version 1 · never fetched", scope: place(project))])

        XCTAssertEqual(try account.hostRead(project, "NPM_TOKEN"), namedValue("npm-1"))
        XCTAssertNil(try account.hostRead(global, "NPM_TOKEN"), "it is in one scope")
        read = try await credentials(store)
        XCTAssertEqual(read.map(\.detail), ["Version 1 · last used by dev-1 at 1800000000"])
    }

    func testTheFirstKeyOfAServiceIsAddedAsItsDefault() async throws {
        let account = try await Account(), store = account.store
        try await store.save(add(item("FISH_AUDIO_API_KEY", global, service: "Fish Audio", isDefault: true), "fa-1"))
        try await store.save(add(item("FISH_AUDIO_DEMO_KEY", host, description: "Customer demos", service: "Fish Audio"), "fa-2"))
        let names = try await account.names()
        XCTAssertEqual(names.entries, [entry("FISH_AUDIO_API_KEY", [global], service: "Fish Audio"),
            entry("FISH_AUDIO_DEMO_KEY", [host], service: "Fish Audio", description: "Customer demos")])
        XCTAssertEqual(names.defaults, [CredListDefault(service: "Fish Audio", reference: "FISH_AUDIO_API_KEY", projectId: nil)])
        let read = try await credentials(store)
        XCTAssertEqual(read.map(\.service), ["Fish Audio", "Fish Audio"])
        XCTAssertEqual(read.map(\.isDefault), [true, false])
        XCTAssertEqual(read.map(\.scope), [place(global), place(host)])
        XCTAssertEqual(read.map(\.id), ["global  fish_audio_api_key", "host dev-1 fish_audio_demo_key"])
        XCTAssertEqual(try account.hostRead(host, "FISH_AUDIO_DEMO_KEY"), namedValue("fa-2"))
    }

    func testChangeValueReplacesTheValueWhereTheCredentialIs() async throws {
        let account = try await Account(), store = account.store
        let token = item("NPM_TOKEN", project, description: "Publishes the npm packages")
        try await store.save(add(token, "npm-1"))
        let names = try await account.names()

        try await store.save(.init(op: .changeValue, item: token, value: "npm-2\nsecond line"))
        XCTAssertEqual(account.commits, 2)
        XCTAssertEqual(account.asked, 2, "a new value is confirmed")
        XCTAssertEqual(try account.hostRead(project, "NPM_TOKEN"), namedValue("npm-2\nsecond line"))
        let after = try await account.names()
        XCTAssertEqual(after, names, "its scope, description, service and default stay")
        let read = try await credentials(store)
        XCTAssertEqual(read.map(\.detail), ["Version 2 · last used by dev-1 at 1800000000"])

        // No value, or a credential that isn't there, writes nothing.
        for change in [RemoteScopedChange(op: .changeValue, item: token),
                       RemoteScopedChange(op: .changeValue, item: item("NPM_TOKEN", global), value: "npm-3"),
                       RemoteScopedChange(op: .changeValue, item: item("OTHER", project), value: "npm-3")] {
            do {
                try await store.save(change)
                XCTFail("saved \(change)")
            } catch let error as RemoteCredentialError {
                XCTAssertTrue([.invalidValue, .notFound].contains(error), "\(error)")
            }
        }
        XCTAssertEqual(account.commits, 2)
        XCTAssertEqual(try account.hostRead(project, "NPM_TOKEN"), namedValue("npm-2\nsecond line"))
    }

    func testChangeScopeLeavesNoRowInTheOldScope() async throws {
        let account = try await Account(), store = account.store
        try await store.save(add(item("NPM_TOKEN", project, description: "Publishes the npm packages"), "npm-1"))
        XCTAssertEqual(try account.hostRead(project, "NPM_TOKEN"), namedValue("npm-1"))
        let added = try await credentials(store)

        try await store.save(move(try XCTUnwrap(added.first), to: repo))
        XCTAssertEqual(account.commits, 2, "the new row, the old one's delete and the list in one commit")
        XCTAssertEqual(account.asked, 2)
        XCTAssertEqual(try account.hostRead(repo, "NPM_TOKEN"), namedValue("npm-1"))
        XCTAssertNil(try account.hostRead(project, "NPM_TOKEN"))
        let old = try await account.rows(project), new = try await account.rows(repo)
        XCTAssertEqual(old, [])
        XCTAssertEqual(new, ["NPM_TOKEN v1"])
        let names = try await account.names()
        XCTAssertEqual(names.entries, [entry("NPM_TOKEN", [repo], description: "Publishes the npm packages")])
        let read = try await credentials(store)
        XCTAssertEqual(read.map(\.scope), [place(repo)])
    }

    func testCopyToMakesASeparateCredentialThatIsNoDefault() async throws {
        let account = try await Account(), store = account.store
        try await store.save(add(item("FISH_AUDIO_API_KEY", global, service: "Fish Audio", isDefault: true), "fa-1"))
        try await store.save(add(item("FISH_AUDIO_DEMO_KEY", project, description: "Customer demos", service: "Fish Audio"), "fa-2"))
        var read = try await credentials(store)
        let before = account.commits

        try await store.save(copy(read[1], to: host))
        XCTAssertEqual(account.commits, before + 1)
        XCTAssertEqual(try account.hostRead(project, "FISH_AUDIO_DEMO_KEY"), namedValue("fa-2"), "it stays where it was")
        XCTAssertEqual(try account.hostRead(host, "FISH_AUDIO_DEMO_KEY"), namedValue("fa-2"))
        var names = try await account.names()
        XCTAssertEqual(Array(names.entries.suffix(2)), [
            entry("FISH_AUDIO_DEMO_KEY", [project], service: "Fish Audio", description: "Customer demos"),
            entry("FISH_AUDIO_DEMO_KEY", [host], service: "Fish Audio", description: "Customer demos"),
        ], "its own entry, in its one scope")
        XCTAssertEqual(names.defaults, [CredListDefault(service: "Fish Audio", reference: "FISH_AUDIO_API_KEY", projectId: nil)])
        read = try await credentials(store)
        XCTAssertEqual(read.map(\.isDefault), [true, false, false])
        XCTAssertEqual(Set(read.map(\.id)).count, 3)

        // Each goes alone.
        try await store.save(delete(read[1]))
        XCTAssertNil(try account.hostRead(project, "FISH_AUDIO_DEMO_KEY"))
        XCTAssertEqual(try account.hostRead(host, "FISH_AUDIO_DEMO_KEY"), namedValue("fa-2"))

        // The list's default names a reference, not a scope: a copy of the default one adds no default, and its
        // name is that default in its own scope too.
        try await store.save(copy(read[0], to: project))
        names = try await account.names()
        XCTAssertEqual(names.defaults, [CredListDefault(service: "Fish Audio", reference: "FISH_AUDIO_API_KEY", projectId: nil)])
        read = try await credentials(store)
        XCTAssertEqual(read.map { "\($0.name) \($0.scope.scope) \($0.isDefault)" }, ["FISH_AUDIO_API_KEY global true",
            "FISH_AUDIO_DEMO_KEY host false", "FISH_AUDIO_API_KEY project true"])
    }

    func testMakeDefaultChangesOnlyTheListsDefaults() async throws {
        let account = try await Account(), store = account.store
        try await store.save(add(item("FISH_AUDIO_API_KEY", global, service: "Fish Audio", isDefault: true), "fa-1"))
        try await store.save(add(item("FISH_AUDIO_DEMO_KEY", project, service: "Fish Audio"), "fa-2"))
        try await store.save(add(item("OPENAI_API_KEY", global, service: "OpenAI", isDefault: true), "sk-1"))
        var read = try await credentials(store)
        let entries = try await account.names().entries
        let rows = try await account.custodian.overview().scopes
        let commits = account.commits, asked = account.asked

        try await store.save(RemoteScopedChange(op: .makeDefault, item: read[1]))
        XCTAssertEqual(account.commits, commits + 1)
        XCTAssertEqual(account.asked, asked + 1)
        let names = try await account.names()
        XCTAssertEqual(names.defaults, [CredListDefault(service: "OpenAI", reference: "OPENAI_API_KEY", projectId: nil),
            CredListDefault(service: "Fish Audio", reference: "FISH_AUDIO_DEMO_KEY", projectId: nil)], "in place of the other")
        XCTAssertEqual(names.entries, entries)
        let after = try await account.custodian.overview().scopes
        XCTAssertEqual(after, rows, "no row has a new version")
        XCTAssertEqual(try account.hostRead(project, "FISH_AUDIO_DEMO_KEY"), namedValue("fa-2"))
        read = try await credentials(store)
        XCTAssertEqual(read.map(\.isDefault), [false, true, true])

        // One with no service has no default to be.
        try await store.save(add(item("NPM_TOKEN", global), "npm-1"))
        do {
            try await store.save(RemoteScopedChange(op: .makeDefault, item: item("NPM_TOKEN", global)))
            XCTFail("a default of no service")
        } catch RemoteCredentialError.notFound {}
    }

    func testDeleteRemovesTheRowItsEntryAndItsDefault() async throws {
        let account = try await Account(), store = account.store
        try await store.save(add(item("FISH_AUDIO_API_KEY", project, service: "Fish Audio", isDefault: true), "fa-1"))
        try await store.save(add(item("NPM_TOKEN", project), "npm-1"))
        XCTAssertEqual(try account.hostRead(project, "FISH_AUDIO_API_KEY"), namedValue("fa-1"))
        var read = try await credentials(store)

        try await store.save(delete(read[0]))
        XCTAssertEqual(account.commits, 3)
        XCTAssertNil(try account.hostRead(project, "FISH_AUDIO_API_KEY"))
        XCTAssertEqual(try account.hostRead(project, "NPM_TOKEN"), namedValue("npm-1"))
        let rows = try await account.rows(project)
        XCTAssertEqual(rows, ["NPM_TOKEN v1"])
        let names = try await account.names()
        XCTAssertEqual(names, CredNamesList(entries: [entry("NPM_TOKEN", [project])], defaults: []))
        read = try await credentials(store)
        XCTAssertEqual(read.map(\.name), ["NPM_TOKEN"])

        // One that is already gone is refused, and nothing is written.
        do {
            try await store.save(delete(item("FISH_AUDIO_API_KEY", project)))
            XCTFail("deleted twice")
        } catch RemoteCredentialError.notFound {}
        XCTAssertEqual(account.commits, 3)
    }

    func testADefaultStaysWhileAnotherScopeHasItsName() async throws {
        let account = try await Account(), store = account.store
        try await store.save(add(item("FISH_AUDIO_API_KEY", global, service: "Fish Audio", isDefault: true), "fa-1"))
        var read = try await credentials(store)
        try await store.save(copy(read[0], to: project))
        try await store.save(delete(read[0]))
        var names = try await account.names()
        XCTAssertEqual(names, CredNamesList(entries: [entry("FISH_AUDIO_API_KEY", [project], service: "Fish Audio")],
            defaults: [CredListDefault(service: "Fish Audio", reference: "FISH_AUDIO_API_KEY", projectId: nil)]))
        XCTAssertNil(try account.hostRead(global, "FISH_AUDIO_API_KEY"))
        XCTAssertEqual(try account.hostRead(project, "FISH_AUDIO_API_KEY"), namedValue("fa-1"))

        read = try await credentials(store)
        try await store.save(delete(read[0]))
        names = try await account.names()
        XCTAssertEqual(names, CredNamesList(entries: [], defaults: []))
    }

    func testARefusedConfirmationThrowsCancellationAndWritesNothing() async throws {
        let account = try await Account(), store = account.store
        account.signer.cancel = true
        do {
            try await store.save(add(item("NPM_TOKEN", project), "npm-1"))
            XCTFail("saved without the owner")
        } catch is CancellationError {}
        XCTAssertEqual(account.asked, 1)
        XCTAssertEqual(account.commits, 0)

        account.signer.cancel = false
        try await store.save(add(item("NPM_TOKEN", project), "npm-1"))
        let read = try await credentials(store)
        account.signer.cancel = true
        for change in [delete(read[0]), move(read[0], to: global), copy(read[0], to: global)] {
            do {
                try await store.save(change)
                XCTFail("changed without the owner")
            } catch is CancellationError {}
        }
        XCTAssertEqual(account.commits, 1)
        let names = try await account.names()
        XCTAssertEqual(names.entries, [entry("NPM_TOKEN", [project])])
        XCTAssertEqual(try account.hostRead(project, "NPM_TOKEN"), namedValue("npm-1"))
        XCTAssertNil(try account.hostRead(global, "NPM_TOKEN"))
    }

    func testWhatAHostsCredentialsModeRefusesIsNotWritten() async throws {
        let account = try await Account(), store = account.store
        func refused(_ change: RemoteScopedChange) async -> String? {
            do { try await store.save(change) } catch { return error.localizedDescription }
            return nil
        }
        var why = await refused(add(item("ANTHROPIC_BASE_URL", global), "http://api.example.com"))
        XCTAssertEqual(why, "ANTHROPIC_BASE_URL must be an https:// URL with a DNS host name, and no user info, query or fragment.")
        why = await refused(add(item("ANTHROPIC_API_KEY", global), "sk ant"))
        XCTAssertEqual(why, "ANTHROPIC_API_KEY must be 1 to 4,096 bytes of visible ASCII.")
        XCTAssertEqual(account.commits, 0)
        XCTAssertEqual(account.asked, 0, "refused before the owner is asked")

        try await store.save(add(item("ANTHROPIC_BASE_URL", global), "https://api.example.com"))
        try await store.save(add(item("ANTHROPIC_API_KEY", global), "sk-ant-1"))
        let both = "This scope already holds ANTHROPIC_API_KEY. Keep one of ANTHROPIC_API_KEY and ANTHROPIC_AUTH_TOKEN."
        why = await refused(add(item("ANTHROPIC_AUTH_TOKEN", global), "token"))
        XCTAssertEqual(why, both)
        try await store.save(add(item("ANTHROPIC_AUTH_TOKEN", project), "token"))
        XCTAssertEqual(try account.hostRead(project, "ANTHROPIC_AUTH_TOKEN"), namedValue("token"), "another scope may hold it")

        // A move and a copy write the value in another scope, which holds one of the two as well.
        let read = try await credentials(store)
        let token = try XCTUnwrap(read.first { $0.name == "ANTHROPIC_AUTH_TOKEN" })
        let commits = account.commits, asked = account.asked
        why = await refused(move(token, to: global))
        XCTAssertEqual(why, both)
        why = await refused(copy(token, to: global))
        XCTAssertEqual(why, both)
        XCTAssertEqual(account.commits, commits)
        XCTAssertEqual(account.asked, asked)
        XCTAssertNil(try account.hostRead(global, "ANTHROPIC_AUTH_TOKEN"))
        try await store.save(move(token, to: host))
        XCTAssertEqual(try account.hostRead(host, "ANTHROPIC_AUTH_TOKEN"), namedValue("token"))
    }

    func testTheLaunchModesCheckIsOneForASheetAndTheStore() {
        func refusal(_ name: String, _ value: String, holds: String? = nil) -> RemoteCredentialError? {
            RemoteCredentialStore.refusal(name: name, value: value, holds: { $0 == holds })
        }
        XCTAssertEqual(refusal("ANTHROPIC_BASE_URL", "ftp://api.example.com"), .invalidURL)
        XCTAssertEqual(refusal("ANTHROPIC_BASE_URL", "https://user@api.example.com"), .invalidURL)
        XCTAssertNil(refusal("ANTHROPIC_BASE_URL", "https://api.example.com"))
        XCTAssertNil(refusal("OPENAI_BASE_URL", "http://localhost:8080/v1"), "only the names that the launch mode reads")
        XCTAssertEqual(refusal("ANTHROPIC_API_KEY", ""), .refused("ANTHROPIC_API_KEY must be 1 to 4,096 bytes of visible ASCII."))
        XCTAssertEqual(refusal("ANTHROPIC_AUTH_TOKEN", String(repeating: "a", count: 4097)),
            .refused("ANTHROPIC_AUTH_TOKEN must be 1 to 4,096 bytes of visible ASCII."))
        XCTAssertNil(refusal("ANTHROPIC_AUTH_TOKEN", String(repeating: "a", count: 4096)))
        XCTAssertEqual(refusal("ANTHROPIC_API_KEY", "sk-ant", holds: "ANTHROPIC_AUTH_TOKEN"),
            .refused("This scope already holds ANTHROPIC_AUTH_TOKEN. Keep one of ANTHROPIC_API_KEY and ANTHROPIC_AUTH_TOKEN."))
        XCTAssertNil(refusal("ANTHROPIC_API_KEY", "sk-ant", holds: "ANTHROPIC_API_KEY"))
        XCTAssertNil(refusal("NPM_TOKEN", "two words", holds: "ANTHROPIC_API_KEY"), "any other value is saved as typed")
    }

    func testFactsAndVaultsArentCredentials() async throws {
        let account = try await Account(), store = account.store
        for kind in [RemoteScopedItem.Kind.fact, .vault] {
            do {
                _ = try await store.items(kind) { _ in "" }
                XCTFail("read a \(kind)")
            } catch RemoteChannelError.invalidInput {}
            do {
                try await store.save(add(RemoteScopedItem(kind: kind, name: "Run tests before committing", scope: place(global)), nil))
                XCTFail("saved a \(kind)")
            } catch RemoteChannelError.invalidInput {}
        }
        XCTAssertEqual(account.commits, 0)
    }

    func testCredentialsAnotherSetupWroteCantBeRead() async throws {
        let account = try await Account()
        try await account.store.save(add(item("NPM_TOKEN", global), "npm-1"))
        // The same manager with none of the keys.
        let other = RemoteCredentialStore(account.client())
        do {
            _ = try await credentials(other)
            XCTFail("read as empty")
        } catch RemoteCredentialError.takeoverRequired {}
        do {
            _ = try await other.read(RemoteAccountConnection(id: "agora", source: "Agora Console", service: "Agora", items: []))
            XCTFail("read as empty")
        } catch RemoteCredentialError.takeoverRequired {}
    }

    func testCredentialsWhoseKeysAnotherManagerCanHandOverAreWaitedFor() async throws {
        let account = try await Account()
        try await account.store.save(add(item("NPM_TOKEN", global), "npm-1"))
        try account.addManager()
        // This manager with none of the keys, while another current manager could hand them over: no takeover.
        let other = RemoteCredentialStore(account.client())
        do {
            _ = try await credentials(other)
            XCTFail("read as empty")
        } catch RemoteCredentialError.waitingForKeys(let signer) { XCTAssertEqual(signer, "mgr-1") }
        do {
            _ = try await other.read(RemoteAccountConnection(id: "agora", source: "Agora Console", service: "Agora", items: []))
            XCTFail("read as empty")
        } catch RemoteCredentialError.waitingForKeys {}
        do {
            try await other.save(add(item("GH_TOKEN", global), "gh-1"))
            XCTFail("saved")
        } catch RemoteCredentialError.waitingForKeys {}
        XCTAssertEqual(account.commits, 1)
    }

    func testAPlaceThatNamesNoScopeIsRefused() async throws {
        let account = try await Account(), store = account.store
        try await store.save(add(item("NPM_TOKEN", global), "npm-1"))
        let saved = try await credentials(store)[0]
        var stray = saved
        stray.scope = RemoteConnectionPlace(scope: "team", id: "t1")
        for change in [RemoteScopedChange(op: .move, item: saved), RemoteScopedChange(op: .copy, item: saved),
            RemoteScopedChange(op: .move, item: saved, to: stray.scope), add(stray, "npm-2"), delete(stray)] {
            do {
                try await store.save(change)
                XCTFail("saved \(change.op) with no scope")
            } catch RemoteCredentialError.noScope {}
        }
        XCTAssertEqual(account.commits, 1)
        XCTAssertEqual(account.asked, 1)
    }

    /// The phones' pages write and read these as JSON (`toJson` and `fromJson` in `mobile/lib/src/scoped_item.dart`
    /// and `account_connection.dart`).
    func testTheValuesAreThePagesJSON() throws {
        func object(_ value: some Encodable) throws -> NSDictionary {
            try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? NSDictionary)
        }
        let token = RemoteScopedItem(id: "global  npm_token", kind: .credential, name: "NPM_TOKEN", description: "Publishes",
            detail: "Version 1 · never fetched", scope: place(global))
        let change = try JSONDecoder().decode(RemoteScopedChange.self, from: Data(#"""
            {"op": "move", "item": {"id": "global  npm_token", "kind": "credential", "name": "NPM_TOKEN", "description": "Publishes",
              "detail": "Version 1 · never fetched", "scope": {"scope": "global"}, "service": null, "isDefault": false},
             "to": {"scope": "project", "id": "p1"}}
            """#.utf8))
        XCTAssertEqual(change, RemoteScopedChange(op: .move, item: token, to: RemoteConnectionPlace(scope: "project", id: "p1")))
        let added = try JSONDecoder().decode(RemoteScopedChange.self, from: Data(#"""
            {"op": "add", "value": "fa-1", "item": {"id": "", "kind": "credential", "name": "FISH_AUDIO_API_KEY", "description": "",
              "detail": "", "scope": {"scope": "host", "id": "dev-1"}, "service": "Fish Audio", "isDefault": true}}
            """#.utf8))
        XCTAssertEqual(added, add(item("FISH_AUDIO_API_KEY", host, service: "Fish Audio", isDefault: true), "fa-1"))
        for op in ["changeValue", "copy", "makeDefault", "delete"] {
            XCTAssertEqual(try JSONDecoder().decode(RemoteScopedChange.Op.self, from: Data("\"\(op)\"".utf8)).rawValue, op)
        }
        XCTAssertEqual(try object(token), ["id": "global  npm_token", "kind": "credential", "name": "NPM_TOKEN",
            "description": "Publishes", "detail": "Version 1 · never fetched", "scope": ["scope": "global"], "isDefault": false])

        let connection = try JSONDecoder().decode(RemoteAccountConnection.self, from: Data(#"""
            {"id": "agora", "source": "Agora Console", "service": "Agora", "does": "Get RTC and RTM tokens",
             "only": ["a1"], "items": [
              {"id": "a1", "name": "Astation dev", "ref": "Agora:Astation dev", "description": "Test calls",
               "places": [{"scope": "repo", "id": "github.com/agora-build/dialf"}, {"scope": "global"}], "isDefault": true,
               "defaultIn": ["p1"]},
              {"id": "a2", "name": "  ", "ref": null, "description": "", "places": [], "isDefault": false, "defaultIn": []}]}
            """#.utf8))
        let dev = RemoteAccountConnection.Item(id: "a1", name: "Astation dev", ref: "Agora:Astation dev", description: "Test calls",
            places: [place(repo), place(global)], isDefault: true, defaultIn: ["p1"])
        XCTAssertEqual(connection, RemoteAccountConnection(id: "agora", source: "Agora Console", service: "Agora",
            does: "Get RTC and RTM tokens", only: ["a1"], items: [dev, .init(id: "a2", name: "  ")]))
        XCTAssertEqual(try object(connection), ["id": "agora", "source": "Agora Console", "service": "Agora",
            "does": "Get RTC and RTM tokens", "only": ["a1"], "items": [
                ["id": "a1", "name": "Astation dev", "ref": "Agora:Astation dev", "description": "Test calls",
                 "places": [["scope": "repo", "id": "github.com/agora-build/dialf"], ["scope": "global"]], "isDefault": true,
                 "defaultIn": ["p1"]],
                ["id": "a2", "name": "  ", "description": "", "places": [], "isDefault": false, "defaultIn": []],
            ]])

        let names = try JSONDecoder().decode(RemoteConnectionNames.self, from: Data(#"""
            {"entries": [{"ref": "Agora:Astation dev", "description": "Test calls", "scopes": [{"scope": "host", "id": "dev-1"}]}],
             "defaults": [{"service": "Agora", "ref": "Agora:Astation dev"},
              {"service": "Agora", "ref": "Agora:Astation dev", "project_id": "p1"}]}
            """#.utf8))
        XCTAssertEqual(names, RemoteConnectionNames(
            entries: [.init(ref: "Agora:Astation dev", description: "Test calls", scopes: [place(host)])],
            defaults: [.init(service: "Agora", ref: "Agora:Astation dev", projectID: nil),
                .init(service: "Agora", ref: "Agora:Astation dev", projectID: "p1")]))
    }
}

private extension RemoteAccountConnection {
    mutating func update(_ id: String, _ change: (inout Item) -> Void) {
        if let index = items.firstIndex(where: { $0.id == id }) { change(&items[index]) }
    }

    /// What a page makes of it for hosts to read: an entry for each item Atem sees, and the defaults.
    var names: RemoteConnectionNames {
        var names = RemoteConnectionNames(entries: [], defaults: [])
        for item in shown {
            guard let ref = ref(item) else { continue }
            names.entries.append(.init(ref: ref, description: item.description, scopes: item.places))
            if item.isDefault { names.defaults.append(.init(service: service, ref: ref, projectID: nil)) }
            names.defaults += item.defaultIn.map { .init(service: service, ref: ref, projectID: $0) }
        }
        return names
    }
}

final class RemoteCredentialStoreConnectionTests: XCTestCase {
    private typealias Item = RemoteAccountConnection.Item

    private let dev = Item(id: "0123456789abcdef0123456789abcdef", name: "Astation dev")
    /// An Agora project with no certificate.
    private let playground = Item(id: "fedcba9876543210fedcba9876543210", name: "Playground")
    private let inProject = place(project), onHost = place(host), everywhere = place(global)

    private var account: Account!
    private var store: RemoteCredentialStore!
    /// What the store read last, as a page keeps it.
    private var saved: RemoteAccountConnection?
    private var revision: String?
    /// The projects whose certificate was fetched.
    private var fetched: [String] = []

    override func setUp() async throws {
        account = try await Account()
        store = account.store
    }

    /// Agora Console's connection as the service gives it now: every Agora project.
    private var agora: RemoteAccountConnection {
        RemoteAccountConnection(id: "agora", source: "Agora Console", service: "Agora", items: [dev, playground])
    }

    /// A project's key once Agora Console gives another than its first.
    private var changed: [String: RemoteAgoraKey] = [:]

    private func agoraKey(_ id: String) -> RemoteAgoraKey {
        changed[id] ?? RemoteAgoraKey(appID: id, certificate: id == dev.id ? "00112233445566778899aabbccddeeff" : "")
    }

    private func key(_ item: Item, sessions: [String] = []) -> CredContent {
        let key = agoraKey(item.id)
        return .connection(publicFields: [CredField(name: "app_id", value: key.appID)],
            secretFields: key.certificate.isEmpty ? [] : [CredField(name: "certificate", value: key.certificate)], sessions: sessions)
    }

    private func refresh() async throws {
        let read = try await store.read(agora)
        (saved, revision) = (read.connection, read.revision)
    }

    /// A change as a Connections page saves it: the whole connection and what hosts read of it, based on its last
    /// read. Then it reads again.
    private func save(_ change: (inout RemoteAccountConnection) -> Void) async throws {
        var next = saved ?? agora
        change(&next)
        try await store.save([next], names: next.names, revision: revision) { id in
            fetched.append(id)
            return agoraKey(id)
        }
        try await refresh()
    }

    private func add(_ name: String, service: String? = nil, isDefault: Bool = false, _ value: String) async throws {
        try await store.save(RemoteScopedChange(op: .add, item: RemoteScopedItem(kind: .credential, name: name, scope: everywhere,
            service: service, isDefault: isDefault), value: value))
    }

    /// The keys brought up to date, as an app does by itself. Agora Console can't give the `failing` projects' now.
    private func update(_ connection: RemoteAccountConnection? = nil, failing: Set<String> = []) async throws -> Int {
        try await store.update([connection ?? agora]) { id in
            fetched.append(id)
            if failing.contains(id) { throw URLError(.notConnectedToInternet) }
            return agoraKey(id)
        }
    }

    func testAnItemTickedInTwoPlacesHasTwoRowsWithOneContent() async throws {
        try await save {
            $0.only = [dev.id]
            $0.update(dev.id) { $0.places = [inProject, onHost] }
        }
        XCTAssertEqual(account.commits, 1, "both rows and the list of names in one commit")
        XCTAssertEqual(account.asked, 1, "one confirmation")
        XCTAssertEqual(fetched, [dev.id], "its certificate is fetched once")
        XCTAssertEqual(try account.hostRead(project, "Agora:Astation dev"), key(dev))
        XCTAssertEqual(try account.hostRead(host, "Agora:Astation dev"), key(dev))
        XCTAssertNil(try account.hostRead(global, "Agora:Astation dev"))
        let names = try await account.names()
        XCTAssertEqual(names, CredNamesList(entries: [entry("Agora:Astation dev", [project, host])], defaults: []))

        XCTAssertEqual(saved?.only, [dev.id])
        XCTAssertEqual(saved?.items.map(\.places), [[inProject, onHost], []])
        XCTAssertEqual(saved?.items.map(\.ref), ["Agora:Astation dev", "Agora:Playground"])
        XCTAssertEqual(revision, "1")
    }

    func testUntickingOnePlaceDeletesThatRowOnly() async throws {
        try await save {
            $0.only = [dev.id]
            $0.update(dev.id) { $0.places = [inProject, onHost] }
        }
        XCTAssertEqual(try account.hostRead(host, "Agora:Astation dev"), key(dev))

        try await save { $0.update(dev.id) { $0.places = [inProject] } }
        XCTAssertEqual(account.commits, 2)
        XCTAssertNil(try account.hostRead(host, "Agora:Astation dev"))
        XCTAssertEqual(try account.hostRead(project, "Agora:Astation dev"), key(dev))
        let gone = try await account.rows(host), kept = try await account.rows(project)
        XCTAssertEqual(gone, [])
        XCTAssertEqual(kept, ["Agora:Astation dev v1"], "the row that stays isn't written again")
        XCTAssertEqual(fetched, [dev.id], "taking access away fetches no certificate")
        let names = try await account.names()
        XCTAssertEqual(names.entries, [entry("Agora:Astation dev", [project])])
    }

    func testAnItemThatGainsAPlaceIsWrittenInAllOfThem() async throws {
        try await save {
            $0.only = [dev.id]
            $0.update(dev.id) { $0.places = [inProject] }
        }
        try await save { $0.update(dev.id) { $0.places = [inProject, everywhere] } }
        XCTAssertEqual(try account.hostRead(global, "Agora:Astation dev"), key(dev))
        XCTAssertEqual(try account.hostRead(project, "Agora:Astation dev"), key(dev))
        let first = try await account.rows(project), second = try await account.rows(global)
        XCTAssertEqual(first, ["Agora:Astation dev v2"])
        XCTAssertEqual(second, ["Agora:Astation dev v1"])
        XCTAssertEqual(fetched, [dev.id, dev.id])
    }

    func testAnItemTickedWithNoPlaceHasAnEntryAndNoRow() async throws {
        try await save {
            $0.only = Set($0.items.map(\.id))
            $0.update(playground.id) { $0.description = "Demos and experiments" }
        }
        XCTAssertEqual(account.commits, 1)
        XCTAssertEqual(fetched, [], "no certificate is fetched until it has access")
        let names = try await account.names()
        XCTAssertEqual(names.entries,
            [entry("Agora:Astation dev", []), entry("Agora:Playground", [], description: "Demos and experiments")])
        let rows = try await account.custodian.overview().scopes.map(\.rows)
        XCTAssertEqual(rows, [[]], "global holds only the list")
        XCTAssertEqual(saved?.only, [dev.id, playground.id])
        XCTAssertEqual(saved?.items.map(\.description), ["", "Demos and experiments"])
        XCTAssertEqual(saved?.items.map(\.places), [[], []])
    }

    func testAProjectWithNoCertificateHasNoSecret() async throws {
        try await save {
            $0.only = [playground.id]
            $0.update(playground.id) { $0.places = [everywhere] }
        }
        XCTAssertEqual(try account.hostRead(global, "Agora:Playground"), .connection(publicFields: [
            CredField(name: "app_id", value: "fedcba9876543210fedcba9876543210")], secretFields: [], sessions: []))
    }

    func testHidingAnItemDeletesItsRowsItsEntryAndItsDefaults() async throws {
        try await save {
            $0.only = Set($0.items.map(\.id))
            $0.update(dev.id) {
                $0.places = [inProject, onHost]
                $0.isDefault = true
            }
            $0.update(playground.id) { $0.places = [everywhere] }
        }
        XCTAssertEqual(try account.hostRead(project, "Agora:Astation dev"), key(dev))
        var names = try await account.names()
        XCTAssertEqual(names.defaults, [CredListDefault(service: "Agora", reference: "Agora:Astation dev", projectId: nil)])

        try await save { $0.only = [playground.id] }
        XCTAssertNil(try account.hostRead(project, "Agora:Astation dev"))
        XCTAssertNil(try account.hostRead(host, "Agora:Astation dev"))
        XCTAssertEqual(try account.hostRead(global, "Agora:Playground"), key(playground))
        names = try await account.names()
        XCTAssertEqual(names, CredNamesList(entries: [entry("Agora:Playground", [global])], defaults: []))
        XCTAssertEqual(saved?.only, [playground.id])
        XCTAssertEqual(saved?.items.first, Item(id: dev.id, name: "Astation dev", ref: "Agora:Astation dev"), "nothing is saved for it")
    }

    func testAnItemAtemDoesNotSeeGetsNoKey() async throws {
        var next = agora
        next.only = [dev.id]
        next.update(playground.id) { $0.places = [everywhere] }
        var names = next.names
        names.entries.append(.init(ref: "Agora:Playground", description: "", scopes: [everywhere]))
        do {
            try await store.save([next], names: names, revision: nil) { agoraKey($0) }
            XCTFail("wrote the key of an item that isn't ticked")
        } catch RemoteCredentialError.notFound {}
        XCTAssertEqual(account.commits, 0)
        XCTAssertEqual(account.asked, 0)
    }

    func testTheListOfNamesKeepsTheNamedValuesAndTakesTheConnectionsDefaults() async throws {
        try await add("FISH_AUDIO_API_KEY", service: "Fish Audio", isDefault: true, "fa-1")
        try await add("AGORA_TEST_KEY", service: "agora", isDefault: true, "ag-1")
        try await refresh()

        try await save {
            $0.only = Set($0.items.map(\.id))
            $0.update(dev.id) {
                $0.places = [inProject]
                $0.description = "Test calls for Astation"
                $0.defaultIn = [CredVectors.projectID]
            }
        }
        var names = try await account.names()
        XCTAssertEqual(names.entries, [entry("Agora:Astation dev", [project], description: "Test calls for Astation"),
            entry("Agora:Playground", []), entry("FISH_AUDIO_API_KEY", [global], service: "Fish Audio"),
            entry("AGORA_TEST_KEY", [global], service: "agora")])
        XCTAssertEqual(names.defaults, [
            CredListDefault(service: "Agora", reference: "Agora:Astation dev", projectId: CredVectors.projectID),
            CredListDefault(service: "Fish Audio", reference: "FISH_AUDIO_API_KEY", projectId: nil),
            CredListDefault(service: "agora", reference: "AGORA_TEST_KEY", projectId: nil)])
        XCTAssertEqual(try account.hostRead(global, "FISH_AUDIO_API_KEY"), namedValue("fa-1"))
        XCTAssertEqual(saved?.items.map(\.isDefault), [false, false])
        XCTAssertEqual(saved?.items.map(\.defaultIn), [[CredVectors.projectID], []])
        XCTAssertEqual(saved?.items.first?.description, "Test calls for Astation")

        // A service has one default with no project, whether a named value or a connection has it.
        try await save { $0.update(playground.id) { $0.isDefault = true } }
        names = try await account.names()
        XCTAssertEqual(names.defaults, [
            CredListDefault(service: "Agora", reference: "Agora:Astation dev", projectId: CredVectors.projectID),
            CredListDefault(service: "Agora", reference: "Agora:Playground", projectId: nil),
            CredListDefault(service: "Fish Audio", reference: "FISH_AUDIO_API_KEY", projectId: nil)])
        XCTAssertEqual(saved?.items.map(\.isDefault), [false, true])
        let read = try await store.items(.credential) { _ in "" }
        XCTAssertEqual(read.map(\.isDefault), [true, false])
    }

    func testAReadGivesWhatTheStationHolds() async throws {
        try await refresh()
        XCTAssertEqual(saved, RemoteAccountConnection(id: "agora", source: "Agora Console", service: "Agora", items: [
            Item(id: dev.id, name: "Astation dev", ref: "Agora:Astation dev"),
            Item(id: playground.id, name: "Playground", ref: "Agora:Playground"),
        ]))
        XCTAssertNil(revision, "nothing is saved yet")

        try await save {
            $0.only = [dev.id, playground.id]
            $0.update(dev.id) {
                $0.places = [inProject, place(repo)]
                $0.description = "Test calls for Astation"
                $0.isDefault = true
            }
            $0.update(playground.id) { $0.defaultIn = [CredVectors.projectID] }
        }
        // Another page of this device reads the same, whatever it showed before.
        var stale = agora
        stale.only = Set(stale.items.map(\.id))
        stale.update(playground.id) { $0.places = [everywhere] }
        let read = try await RemoteCredentialStore(account.custodian).read(stale)
        XCTAssertEqual(read.connection.items, [
            Item(id: dev.id, name: "Astation dev", ref: "Agora:Astation dev", description: "Test calls for Astation",
                places: [inProject, place(repo)], isDefault: true),
            Item(id: playground.id, name: "Playground", ref: "Agora:Playground", defaultIn: [CredVectors.projectID]),
        ])
        XCTAssertEqual(read.connection.only, [dev.id, playground.id])
        XCTAssertEqual(read.revision, "1")
        XCTAssertEqual(read.connection, saved)
    }

    func testWhatIsSavedIsStillReadOnceTheSignInEnded() async throws {
        let ended = RemoteAccountConnection(id: "agora", source: "Agora Console", service: "Agora", items: [])
        var kept = try await store.kept(ended)
        XCTAssertEqual(kept, ended, "nothing is saved yet")

        try await add("NPM_TOKEN", "npm-1")
        try await refresh()
        try await save {
            $0.only = [dev.id, playground.id]
            $0.update(dev.id) {
                $0.places = [inProject, onHost]
                $0.description = "Test calls for Astation"
                $0.isDefault = true
            }
        }
        let commits = account.commits
        kept = try await store.kept(ended)
        XCTAssertEqual(kept.items, [
            Item(id: "Agora:Astation dev", name: "Astation dev", ref: "Agora:Astation dev", description: "Test calls for Astation",
                places: [inProject, onHost], isDefault: true),
            Item(id: "Agora:Playground", name: "Playground", ref: "Agora:Playground"),
        ], "a named value is no part of it")
        XCTAssertEqual(kept.shown, kept.items)
        XCTAssertEqual(account.commits, commits)
    }

    func testTheConnectionsAHostHoldsAreTheOnesInTheScopesItReads() async throws {
        try await refresh()
        try await save {
            $0.only = [dev.id, playground.id]
            $0.update(dev.id) { $0.places = [inProject, place(repo)] }
        }
        try await store.approve("Agora:Playground", in: onHost, session: "ses-abcdefghijkl", connections: { [agora] }, key: { agoraKey($0) })
        try await add("NPM_TOKEN", "npm-1")

        let all = RemoteConnectionPlace.read(by: "dev-1", projects: [CredVectors.projectID], repos: [CredVectors.repo.id!])
        var held = try await store.connections(in: all)
        XCTAssertEqual(held, ["Agora:Astation dev", "Agora:Playground"], "each once, and one session's too")
        held = try await store.connections(in: RemoteConnectionPlace.read(by: "dev-1", projects: [], repos: []))
        XCTAssertEqual(held, ["Agora:Playground"], "its project's aren't its own")
        held = try await store.connections(in: RemoteConnectionPlace.read(by: "dev-2", projects: [], repos: []))
        XCTAssertEqual(held, [])
    }

    func testOnlyAnItemAtemCanReferToReadsAsTicked() async throws {
        try await save {
            $0.only = Set($0.items.map(\.id))
            $0.update(dev.id) { $0.places = [everywhere] }
        }
        // A project of the same name but for its case, and one whose name can't be part of a reference.
        var now = agora
        now.items += [Item(id: "twin", name: "astation DEV"), Item(id: "blank", name: "  ")]
        let read = try await store.read(now)
        XCTAssertEqual(read.connection.only, [dev.id, playground.id], "the first keeps the reference")
        XCTAssertEqual(read.connection.items.map(\.ref), ["Agora:Astation dev", "Agora:Playground", "Agora:astation DEV", nil])
        XCTAssertEqual(read.connection.items.map(\.places), [[everywhere], [], [], []])
    }

    func testASaveOnAStaleRevisionThrowsAndWritesNothing() async throws {
        try await save {
            $0.only = [dev.id]
            $0.update(dev.id) { $0.places = [inProject] }
        }
        XCTAssertEqual(revision, "1")
        // The account's credentials change elsewhere.
        try await add("NPM_TOKEN", "npm-1")
        let names = try await account.names()
        let asked = account.asked

        do {
            try await save { $0.update(dev.id) { $0.places = [everywhere] } }
            XCTFail("saved over a change it hadn't read")
        } catch RemoteCredentialStoreError.stale {}
        XCTAssertEqual(account.commits, 2)
        XCTAssertEqual(account.asked, asked, "the owner isn't asked")
        let after = try await account.names()
        XCTAssertEqual(after, names)
        XCTAssertNil(try account.hostRead(global, "Agora:Astation dev"))
        XCTAssertEqual(try account.hostRead(project, "Agora:Astation dev"), key(dev))

        // Read again, the same change goes through.
        try await refresh()
        XCTAssertEqual(revision, "2")
        try await save { $0.update(dev.id) { $0.places = [everywhere] } }
        XCTAssertEqual(try account.hostRead(global, "Agora:Astation dev"), key(dev))
        XCTAssertNil(try account.hostRead(project, "Agora:Astation dev"))
        XCTAssertEqual(revision, "3")
    }

    func testARefusedConfirmationThrowsCancellationAndWritesNothing() async throws {
        account.signer.cancel = true
        do {
            try await save {
                $0.only = [dev.id]
                $0.update(dev.id) { $0.places = [inProject] }
            }
            XCTFail("saved without the owner")
        } catch is CancellationError {}
        XCTAssertEqual(account.asked, 1)
        XCTAssertEqual(account.commits, 0)
        XCTAssertNil(saved)
        let names = try await account.names()
        XCTAssertEqual(names, CredNamesList(entries: [], defaults: []))
    }

    func testTickingAConnectionWithNoAccessAsksNothingOnceTheListExists() async throws {
        try await add("NPM_TOKEN", "npm-1")
        try await refresh()
        try await save {
            $0.only = [dev.id]
            $0.update(dev.id) { $0.places = [inProject] }
        }
        XCTAssertEqual(account.asked, 2)
        // The core says which commit needs the owner: one that only adds a connection's entry with no scope doesn't.
        try await save { $0.only = Set($0.items.map(\.id)) }
        XCTAssertEqual(account.asked, 2)
        XCTAssertEqual(account.commits, 3)
        let names = try await account.names()
        XCTAssertEqual(Set(names.entries), [entry("Agora:Astation dev", [project]), entry("Agora:Playground", []),
            entry("NPM_TOKEN", [global])])
    }

    // MARK: - Keeping the keys up to date

    private let devRef = "Agora:Astation dev", playgroundRef = "Agora:Playground"

    private func certificate(_ id: String, _ certificate: String) -> RemoteAgoraKey { RemoteAgoraKey(appID: id, certificate: certificate) }

    func testAChangedCertificateReachesEveryRowAndTheOwnerIsNotAsked() async throws {
        try await save {
            $0.only = Set($0.items.map(\.id))
            $0.update(dev.id) {
                $0.places = [inProject, onHost]
                $0.description = "Test calls for Astation"
                $0.isDefault = true
            }
            $0.update(playground.id) { $0.places = [everywhere] }
        }
        let names = try await account.names()
        let commits = account.commits, asked = account.asked
        fetched = []

        // Agora Console has a new certificate for one project, and the other has its first.
        changed[dev.id] = certificate(dev.id, "ffeeddccbbaa99887766554433221100")
        changed[playground.id] = certificate(playground.id, "89abcdef0123456789abcdef01234567")
        let updated = try await update()
        XCTAssertEqual(updated, 2)
        XCTAssertEqual(fetched, [dev.id, playground.id])
        XCTAssertEqual(account.commits, commits + 1, "every changed row in one commit")
        XCTAssertEqual(account.asked, asked, "the owner isn't asked")
        XCTAssertEqual(account.signer.routine, 7, "three rows, their three manifests and the directory, each signed as routine")
        XCTAssertEqual(try account.hostRead(project, devRef), key(dev))
        XCTAssertEqual(try account.hostRead(host, devRef), key(dev))
        XCTAssertEqual(try account.hostRead(global, playgroundRef), key(playground))
        XCTAssertEqual(try account.hostRead(project, devRef), .connection(publicFields: [CredField(name: "app_id", value: dev.id)],
            secretFields: [CredField(name: "certificate", value: "ffeeddccbbaa99887766554433221100")], sessions: []))
        let first = try await account.rows(project), second = try await account.rows(host)
        XCTAssertEqual(first, ["Agora:Astation dev v2"])
        XCTAssertEqual(second, ["Agora:Astation dev v2"])
        let after = try await account.names()
        XCTAssertEqual(after, names, "who can use them, their descriptions and the defaults stay")

        // A certificate that Agora Console no longer has leaves the hosts as well.
        changed[playground.id] = certificate(playground.id, "")
        let gone = try await update()
        XCTAssertEqual(gone, 1)
        XCTAssertEqual(account.asked, asked)
        XCTAssertEqual(try account.hostRead(global, playgroundRef), .connection(publicFields: [
            CredField(name: "app_id", value: playground.id)], secretFields: [], sessions: []))
    }

    func testAnUpdateWithNothingChangedMakesNoCommit() async throws {
        try await save {
            $0.only = [dev.id]
            $0.update(dev.id) { $0.places = [inProject, onHost] }
        }
        let commits = account.commits, asked = account.asked
        fetched = []
        let updated = try await update()
        XCTAssertEqual(updated, 0)
        XCTAssertEqual(fetched, [dev.id], "its certificate is fetched once, whatever the number of its rows")
        XCTAssertEqual(account.commits, commits)
        XCTAssertEqual(account.asked, asked)
        XCTAssertEqual(account.signer.routine, 0, "nothing is signed")
        let rows = try await account.rows(project)
        XCTAssertEqual(rows, ["Agora:Astation dev v1"])
        XCTAssertEqual(revision, "1")
    }

    func testAnUpdateWithNothingSavedReadsNoKey() async throws {
        let updated = try await update()
        XCTAssertEqual(updated, 0)
        XCTAssertEqual(fetched, [])
        XCTAssertEqual(account.commits, 0)
    }

    func testAFetchThatFailsSkipsOnlyItsProject() async throws {
        try await save {
            $0.only = Set($0.items.map(\.id))
            $0.update(dev.id) { $0.places = [inProject] }
            $0.update(playground.id) { $0.places = [everywhere] }
        }
        let first = key(dev)
        let commits = account.commits, asked = account.asked
        changed[dev.id] = certificate(dev.id, "ffeeddccbbaa99887766554433221100")
        changed[playground.id] = certificate(playground.id, "89abcdef0123456789abcdef01234567")

        var updated = try await update(failing: [dev.id])
        XCTAssertEqual(updated, 1)
        XCTAssertEqual(account.commits, commits + 1)
        XCTAssertEqual(try account.hostRead(global, playgroundRef), key(playground))
        XCTAssertEqual(try account.hostRead(project, devRef), first, "the host goes on with the last one")
        var rows = try await account.rows(project)
        XCTAssertEqual(rows, ["Agora:Astation dev v1"])

        // Nothing can be fetched: nothing is written.
        updated = try await update(failing: [dev.id, playground.id])
        XCTAssertEqual(updated, 0)
        XCTAssertEqual(account.commits, commits + 1)

        // Once it can be fetched again, it is saved.
        updated = try await update()
        XCTAssertEqual(updated, 1)
        XCTAssertEqual(try account.hostRead(project, devRef), key(dev))
        rows = try await account.rows(project)
        XCTAssertEqual(rows, ["Agora:Astation dev v2"])
        XCTAssertEqual(account.asked, asked)
    }

    func testAnEntryWithNoPlaceOrNoItemIsNeverFetched() async throws {
        try await save {
            $0.only = Set($0.items.map(\.id))
            $0.update(playground.id) { $0.places = [everywhere] }
        }
        let commits = account.commits
        fetched = []
        changed[dev.id] = certificate(dev.id, "ffeeddccbbaa99887766554433221100")
        changed[playground.id] = certificate(playground.id, "89abcdef0123456789abcdef01234567")

        // Agora Console no longer has the project that hosts can use.
        var updated = try await update(RemoteAccountConnection(id: "agora", source: "Agora Console", service: "Agora", items: [dev]))
        XCTAssertEqual(updated, 0)
        XCTAssertEqual(fetched, [], "the one that is left has no place")
        XCTAssertEqual(account.commits, commits)

        updated = try await update()
        XCTAssertEqual(updated, 1)
        XCTAssertEqual(fetched, [playground.id])
        XCTAssertEqual(try account.hostRead(global, playgroundRef), key(playground))
        let names = try await account.names()
        XCTAssertEqual(names.entries, [entry(devRef, []), entry(playgroundRef, [global])])
    }

    func testASessionsRowGetsTheNewCertificateAndKeepsItsSessions() async throws {
        try await save {
            $0.only = [dev.id]
            $0.update(dev.id) { $0.places = [inProject] }
        }
        // Approved for two sessions on the host: a row there that the list doesn't name.
        let sessions = ["ses-abcdefghij23", "ses-zyxwvutsrq76"]
        try await account.custodian.apply([.put(scope: host, reference: devRef, content: key(dev, sessions: sessions))])
        XCTAssertEqual(try account.hostRead(host, devRef), key(dev, sessions: sessions))
        let names = try await account.names()
        XCTAssertEqual(names.entries, [entry(devRef, [project])])
        let commits = account.commits, asked = account.asked

        changed[dev.id] = certificate(dev.id, "ffeeddccbbaa99887766554433221100")
        let updated = try await update()
        XCTAssertEqual(updated, 1, "one entry, with both of its rows")
        XCTAssertEqual(account.commits, commits + 1)
        XCTAssertEqual(account.asked, asked, "the owner isn't asked")
        XCTAssertEqual(try account.hostRead(project, devRef), key(dev))
        XCTAssertEqual(try account.hostRead(host, devRef), key(dev, sessions: sessions))
        let after = try await account.names()
        XCTAssertEqual(after, names)
    }

    func testAnUpdateTheOwnerWouldConfirmThrowsAndWritesNothing() async throws {
        try await save {
            $0.only = Set($0.items.map(\.id))
            $0.update(dev.id) { $0.places = [inProject, onHost] }
            $0.update(playground.id) { $0.places = [everywhere] }
        }
        let first = key(dev)
        let commits = account.commits, asked = account.asked, signed = account.signer.signed

        // Another App ID is no new key from the service, so the core asks the owner, and nobody is there.
        changed[dev.id] = RemoteAgoraKey(appID: "0123456789abcdef0123456789abcdee", certificate: "ffeeddccbbaa99887766554433221100")
        changed[playground.id] = certificate(playground.id, "89abcdef0123456789abcdef01234567")
        do {
            _ = try await update()
            XCTFail("saved what the owner confirms")
        } catch RemoteCredentialError.refused(let why) {
            XCTAssertEqual(why, "This change needs the owner's confirmation. Nothing was changed.")
        }
        XCTAssertEqual(account.asked, asked, "the owner isn't asked")
        XCTAssertEqual([account.signer.signed, account.signer.routine], [signed, 0], "nothing is signed")
        XCTAssertEqual(account.commits, commits)
        XCTAssertEqual(try account.hostRead(project, devRef), first)
        XCTAssertEqual(try account.hostRead(host, devRef), first)
        XCTAssertEqual(try account.hostRead(global, playgroundRef), .connection(publicFields: [
            CredField(name: "app_id", value: playground.id)], secretFields: [], sessions: []), "nothing of the commit is written")
    }

    func testAReferenceIsTheServiceThenTheName() {
        func reference(_ name: String, of service: String = "Agora") -> String? {
            RemoteAccountConnection.reference(service: service, name: name)
        }
        XCTAssertEqual(reference("Astation dev"), "Agora:Astation dev")
        XCTAssertEqual(reference(" Voice: demo "), "Agora:Voice: demo", "the first colon ends the service")
        XCTAssertNil(reference("  "))
        XCTAssertNil(reference(String(repeating: "a", count: 65)), "a name has at most 64 characters")
        XCTAssertNotNil(reference(String(repeating: "a", count: 64)))
        XCTAssertEqual(reference("Astation dev", of: "Open Router.v2_x-1"), "Open Router.v2_x-1:Astation dev")
        XCTAssertNotNil(reference("Astation dev", of: String(repeating: "a", count: 32)))
        for bad in ["", "-Agora", "Agora.", "Ag:ora", "Agorá", String(repeating: "a", count: 33)] {
            XCTAssertNil(reference("Astation dev", of: bad), bad)
            XCTAssertFalse(RemoteAccountConnection.isService(bad), bad)
        }
        XCTAssertTrue(RemoteAccountConnection.sameService("Open Router", "open router"))
        XCTAssertFalse(RemoteAccountConnection.sameService("Agora", "Agora2"))

        // Names that differ only in ASCII case are one, and the first keeps it. A tick counts only on one of those.
        var connection = RemoteAccountConnection(id: "agora", source: "Agora Console", service: "Agora",
            only: ["a1", "a5", "a6", "a4"], items: [
            Item(id: "a1", name: "Astation dev"), Item(id: "a5", name: "astation DEV"),
            Item(id: "a6", name: String(repeating: "a", count: 65)), Item(id: "a4", name: "Billing")])
        XCTAssertEqual(connection.nameable, ["a1", "a4"])
        XCTAssertEqual(connection.shown.map(\.id), ["a1", "a4"])
        connection.only = ["a5", "a4"]
        XCTAssertEqual(connection.shown.map(\.id), ["a4"])
    }
}
