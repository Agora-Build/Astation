import AtemClient
import Foundation
import XCTest
@testable import AstationRemote

/// The account of the core's vectors with a second host, dev-2, both in the project "Shop". What fails to follow a
/// device-list entry signed here is made up for later.
final class RemoteCredentialMissedChangeTests: XCTestCase {
    private var log: MembershipLog!
    private var now: HostClock!
    private var station: CredMemoryStation!
    private var storage: CredMemoryStorage!
    private var signer: CredTestSigner!
    private var custodian: RemoteCredentialCustodian!
    private let held = Held()

    /// The certificates of the hosts paired on this device.
    private final class Held: @unchecked Sendable {
        private let lock = NSLock()
        private var certificates: [String: RemoteCredentialCertificate] = [:]
        var all: [String: RemoteCredentialCertificate] {
            get { lock.withLock { certificates } }
            set { lock.withLock { certificates = newValue } }
        }
    }

    private static let shop = ProjectInfo(id: CredVectors.projectID, name: "Shop", address: "Shop", hosts: ["dev-1", "dev-2"],
        messaging: false, reposHash: nil)
    /// dev-2's device key before and after it is paired again.
    private static let firstKey = Data(repeating: 0x42, count: 32), secondKey = Data(repeating: 0x43, count: 32)

    override func setUp() async throws {
        let list = try CredVectors.list()
        (log, now) = (list.log, list.now)
        try CredVectors.addHost("dev-2", to: log, now: now)
        try CredVectors.setProject(Self.shop, to: log, now: now)
        (station, storage, signer) = (CredMemoryStation(log: log), CredMemoryStorage(), CredTestSigner())
        let log = self.log!, now = self.now!, held = held
        held.all = [:]
        custodian = RemoteCredentialCustodian(account: CredVectors.account, genesis: list.genesis, signer: "mgr-1",
            keyID: signer.keyID, station: station, storage: storage, membership: { log },
            listView: { log in
                CredListView(hosts: RemoteCredentialHostCheck.hosts(log), projects: log.projects().map {
                    CredLiveProject(projectId: $0.id, hosts: $0.hosts, repos: [])
                })
            }, signing: signer, clock: { now }, certificates: { held.all }, hostName: { $0 == "dev-2" ? "Laptop" : $0 })
        try await custodian.uploadCertificate(device: "dev-1", certificate: CredVectors.certificate(log: log))
        try await custodian.uploadCertificate(device: "dev-2", certificate: certificate(Self.firstKey))
        try await custodian.save("TOKEN", "global")
        try await custodian.save("SHOP_KEY", "project", in: CredVectors.project)
    }

    private func certificate(_ devicePub: Data, signer: Data = CredVectors.managerSecret) throws -> RemoteCredentialCertificate {
        try CredVectors.certificate(log: log, device: "dev-2", devicePub: devicePub, signer: signer, host: "dev-2")
    }

    private var place: Int { log.entries().count }

    /// Follows the entry the list ends with.
    @discardableResult
    private func follow() async throws -> CredKeyChanges { try await custodian.listChanged(signedAt: place - 1, in: log) }

    private func declined(_ work: () async throws -> Void) async {
        signer.cancel = true
        defer { signer.cancel = false }
        do {
            try await work()
            XCTFail("the owner declined")
        } catch { XCTAssertEqual(error as? RemoteCredentialError, .cancelled) }
    }

    /// Each scope's key ID.
    private func keys() async throws -> [CredScope: String] {
        let scopes = try await custodian.overview().scopes
        return Dictionary(uniqueKeysWithValues: scopes.map { ($0.scope, $0.kid) })
    }

    /// The hosts that hold each scope's key as it is now.
    private func holders() async throws -> [CredScope: Set<String>] {
        let scopes = try await custodian.overview().scopes
        return Dictionary(uniqueKeysWithValues: scopes.map { scope in
            (scope.scope, station.locked {
                Set(station.grants.filter { $0.grant.scopeHmac == scope.scopeHmac && $0.grant.kid == scope.kid }.map(\.grant.deviceId))
            })
        })
    }

    private func unfinished() async throws -> Bool { try await custodian.unfinished() }

    /// dev-2 leaves the project and the owner declines the new key. The next entry signed here has nothing to do with it,
    /// and makes the change all the same.
    func testAMissedEntryIsFollowedWithTheNextOne() async throws {
        let before = try await keys()
        var left = Self.shop
        left.hosts = ["dev-1"]
        try CredVectors.setProject(left, to: log, now: now)
        let missed = place - 1
        await declined { try await follow() }
        XCTAssertEqual(try storage.keystore().behind, missed)
        var open = try await unfinished()
        XCTAssertTrue(open)
        var after = try await keys()
        XCTAssertEqual(after, before)

        try CredVectors.addHost("dev-3", to: log, now: now)
        let calls = try await follow()
        XCTAssertEqual(calls.newKeys, [CredVectors.project])
        XCTAssertNil(try storage.keystore().behind)
        open = try await unfinished()
        XCTAssertFalse(open)
        after = try await keys()
        XCTAssertNotEqual(after[CredVectors.project], before[CredVectors.project])
        XCTAssertEqual(after[.global], before[.global])
        let holders = try await holders()
        XCTAssertEqual(holders, [.global: ["dev-1", "dev-2"], CredVectors.project: ["dev-1"]])
    }

    /// Finishing goes up to the list as it is now, in one commit, and has nothing to do after that.
    func testFinishingMakesTheMissedChangeOnce() async throws {
        let nothing = try await custodian.finish()
        XCTAssertNil(nothing)
        try CredVectors.setProject(ProjectInfo(id: CredVectors.projectID, name: "Shop", address: "Shop", hosts: ["dev-1"],
            messaging: false, reposHash: nil), to: log, now: now)
        await declined { try await follow() }
        try CredVectors.removeHost("dev-2", from: log, now: now)
        await declined { try await follow() }
        let before = try await keys(), commits = station.locked { station.commitBodies.count }

        await declined { _ = try await custodian.finish() }
        var open = try await unfinished()
        XCTAssertTrue(open, "it is still to do")
        let calls = try await custodian.finish()
        XCTAssertEqual(Set(calls?.newKeys ?? []), [.global, CredVectors.project])
        XCTAssertEqual(station.locked { station.commitBodies.count }, commits + 1)
        let after = try await keys()
        for (scope, kid) in before { XCTAssertNotEqual(after[scope], kid) }
        let holders = try await holders()
        XCTAssertEqual(holders, [.global: ["dev-1"], CredVectors.project: ["dev-1"]])
        open = try await unfinished()
        XCTAssertFalse(open)
        let again = try await custodian.finish()
        XCTAssertNil(again)
    }

    /// dev-2 is removed, which the credentials miss, and paired again under its ID. It is in the list before and after,
    /// but the machine that was removed still holds the old keys.
    func testAHostRemovedAndPairedAgainGetsNewKeys() async throws {
        let before = try await keys()
        try CredVectors.removeHost("dev-2", from: log, now: now)
        await declined { try await follow() }
        try CredVectors.addHost("dev-2", trust: 2, to: log, now: now)
        held.all = ["dev-2": try certificate(Self.secondKey)]

        let calls = try await follow()
        XCTAssertEqual(Set(calls.newKeys), [.global, CredVectors.project])
        XCTAssertEqual(calls.indexKey, true)
        let after = try await keys()
        XCTAssertEqual(Set(after.keys), Set(before.keys))
        for (scope, kid) in before { XCTAssertNotEqual(after[scope], kid) }
        let grants = station.locked { station.grants.filter { $0.grant.deviceId == "dev-2" && $0.grant.scopeHmac != nil } }
        XCTAssertFalse(grants.isEmpty)
        for grant in grants where after.values.contains(grant.grant.kid) { XCTAssertEqual(grant.grant.devicePub, Self.secondKey) }
        XCTAssertNil(try storage.keystore().behind)
    }

    /// Another manager signed the removal after the missed entry, and makes its change itself.
    func testAnotherDevicesEntryIsLeftToIt() async throws {
        try CredVectors.addHost("dev-3", to: log, now: now)
        let missed = place - 1
        try storage.edit { $0.behind = missed }
        try CredVectors.addManager("mgr-2", to: log, now: now)
        try CredVectors.removeHost("dev-2", by: "mgr-2", secret: CredVectors.secondManagerSecret, from: log, now: now)
        let before = try await keys()
        let calls = try await custodian.finish()
        XCTAssertEqual(calls, CredKeyChanges(indexKey: false, newKeys: [], deleted: []))
        let after = try await keys()
        XCTAssertEqual(after, before)
    }

    /// A paired host's certificate goes to the Station before its keys are sealed. One that doesn't arrive is a missed
    /// change, not a host without keys that nobody hears of.
    func testAPairedHostsCertificateGoesFirst() async throws {
        try CredVectors.removeHost("dev-2", from: log, now: now)
        try await follow()
        try CredVectors.addHost("dev-2", trust: 2, to: log, now: now)
        held.all = ["dev-2": try certificate(Self.secondKey), "dev-9": try certificate(Self.firstKey)]
        station.locked { station.refusesUploads = true }
        do {
            try await follow()
            XCTFail("the certificate wasn't taken")
        } catch { XCTAssertEqual(error as? RemoteCredentialStationError, .unavailable) }
        XCTAssertEqual(try storage.keystore().behind, place - 1)

        station.locked { station.refusesUploads = false }
        try await custodian.finish()
        let holders = try await holders()
        XCTAssertEqual(holders[.global], ["dev-1", "dev-2"])
        XCTAssertNil(try storage.keystore().behind)
    }

    /// The owner reads the names the pages use, also of the project the list no longer has. A host with no name keeps
    /// its ID.
    func testTheConfirmationNamesHostsAndProjects() async throws {
        try await custodian.save("HOST_KEY", "host", in: .host("dev-2"))
        XCTAssertEqual(signer.summaries.last?.title, "Save HOST_KEY in host Laptop.")
        try await custodian.save("SHOP_TOKEN", "project", in: CredVectors.project)
        XCTAssertEqual(signer.summaries.last?.title, "Save SHOP_TOKEN in project Shop.")
        try CredVectors.removeHost("dev-1", from: log, now: now)
        try await follow()
        XCTAssertTrue(["Grants Laptop: Global, project Shop.", "Grants Laptop: project Shop, Global."]
            .contains(signer.summaries.last?.details.last))
        try CredVectors.removeProject(CredVectors.projectID, from: log, now: now)
        try await follow()
        XCTAssertEqual(signer.summaries.last?.title, "Delete project Shop and its credentials.")
        for summary in signer.summaries { XCTAssertFalse(summary.text.contains(CredVectors.projectID), summary.text) }
    }

    // MARK: - The Credentials and Connections pages

    /// A value saved after a missed removal is never sealed to a key the removed host holds. When the update isn't
    /// confirmed, nothing is saved.
    func testASavedCredentialWaitsForTheMissedChange() async throws {
        let store = RemoteCredentialStore(custodian)
        try CredVectors.removeHost("dev-2", from: log, now: now)
        await declined { try await follow() }
        var open = try await store.unfinished()
        XCTAssertTrue(open)
        let before = try await keys(), commits = station.locked { station.commitBodies.count }
        let change = RemoteScopedChange(op: .add, item: RemoteScopedItem(kind: .credential, name: "NEW_TOKEN",
            scope: RemoteConnectionPlace(scope: "global", id: nil)), value: "new")

        signer.cancel = true
        do {
            try await store.save(change)
            XCTFail("the owner declined")
        } catch is CancellationError {}
        signer.cancel = false
        XCTAssertEqual(station.locked { station.commitBodies.count }, commits)

        try await store.save(change)
        XCTAssertEqual(station.locked { station.commitBodies.count }, commits + 2)
        let after = try await keys(), holders = try await holders()
        XCTAssertNotEqual(after[.global], before[.global])
        XCTAssertEqual(holders[.global], ["dev-1"])
        XCTAssertEqual(try station.hostRead(.global, "NEW_TOKEN"), .value(value: "new", sessions: []))
        open = try await store.unfinished()
        XCTAssertFalse(open)
    }

    /// The project went and the credentials missed it. A Connections page opened before still has the project's access:
    /// its save brings the credentials up to date and leaves that access out.
    func testAConnectionsSaveLeavesOutAProjectThatWent() async throws {
        let store = RemoteCredentialStore(custodian), item = RemoteAccountConnection.Item(id: "0123456789abcdef0123456789abcdef", name: "Dev")
        let connection = RemoteAccountConnection(id: "agora", source: "Agora Console", service: "Agora", only: [item.id], items: [item])
        let project = try XCTUnwrap(RemoteConnectionPlace(CredVectors.project))
        func names(_ description: String) -> RemoteConnectionNames {
            RemoteConnectionNames(entries: [.init(ref: "Agora:Dev", description: description, scopes: [project])],
                defaults: [.init(service: "Agora", ref: "Agora:Dev", projectID: CredVectors.projectID),
                    .init(service: "Agora", ref: "Agora:Dev", projectID: nil)])
        }
        func save(_ description: String, _ revision: String?) async throws {
            try await store.save([connection], names: names(description), revision: revision) {
                RemoteAgoraKey(appID: $0, certificate: "00112233445566778899aabbccddeeff")
            }
        }
        try await save("First", store.read(connection).revision)
        let revision = try await store.read(connection).revision
        try CredVectors.removeProject(CredVectors.projectID, from: log, now: now)
        await declined { try await follow() }

        try await save("Second", revision)
        let list = try await custodian.names()
        XCTAssertEqual(list.entries.filter { isConnection($0.reference) },
            [CredListEntry(reference: "Agora:Dev", service: nil, description: "Second", scopes: [])])
        XCTAssertEqual(list.defaults, [CredListDefault(service: "Agora", reference: "Agora:Dev", projectId: nil)])
        XCTAssertNil(try storage.keystore().behind)
    }
}
