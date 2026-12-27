import AtemClient
import XCTest
@testable import AstationRemote

private final class ViewBox: @unchecked Sendable {
    private let lock = NSLock()
    private var held: CredListView
    init(_ view: CredListView) { held = view }
    var view: CredListView {
        get { lock.withLock { held } }
        set { lock.withLock { held = newValue } }
    }
}

/// A device-list entry applied with nobody there to confirm it: `listChanged(routineOnly:)`.
final class RemoteCredentialQuietListChangeTests: XCTestCase {
    private func project(_ hosts: [String]) -> CredListView {
        CredListView(hosts: ["dev-1", "dev-2"], projects: [CredLiveProject(projectId: CredVectors.projectID, hosts: hosts, repos: [])])
    }

    func testAnEntryAppliedWithNobodyThereAsksTheOwnerNothingAndLeavesWhatNeedsThem() async throws {
        let (log, genesis, now) = try CredVectors.list()
        try CredVectors.addHost("dev-2", to: log, now: now)
        let station = CredMemoryStation(log: log), signer = CredTestSigner()
        let box = ViewBox(project(["dev-1"]))
        let custodian = RemoteCredentialCustodian(account: CredVectors.account, genesis: genesis, signer: "mgr-1", keyID: signer.keyID,
            station: station, storage: CredMemoryStorage(), membership: { log }, listView: { _ in box.view }, signing: signer,
            clock: { now })
        try await custodian.uploadCertificate(device: "dev-1", certificate: CredVectors.certificate(log: log))
        try await custodian.uploadCertificate(device: "dev-2", certificate: CredVectors.certificate(log: log, device: "dev-2",
            devicePub: Data(repeating: 0x42, count: 32), host: "dev-2"))
        try await custodian.save("AGORA_KEY", "project", in: CredVectors.project)
        func scope() async throws -> RemoteCredentialOverview.Scope {
            let overview = try await custodian.overview()
            return try XCTUnwrap(overview.scopes.first { $0.scope == CredVectors.project })
        }
        let first = try await scope()
        func holders() -> Set<String> {
            station.locked { Set(station.grants.filter { $0.grant.scopeHmac == first.scopeHmac }.map(\.grant.deviceId)) }
        }
        func state() -> [Int] { [signer.summaries.count, signer.signed, station.locked { station.commitBodies.count }] }
        XCTAssertEqual(holders(), ["dev-1"])
        let asked = state()

        // dev-2 joins the project on another device: its grant asks the owner, so none is sent.
        let joined = project(["dev-1", "dev-2"])
        box.view = joined
        let join = try await custodian.listChanged(before: project(["dev-1"]), after: joined, routineOnly: true)
        XCTAssertEqual(join, CredKeyChanges(indexKey: false, newKeys: [], deleted: []))
        XCTAssertEqual(holders(), ["dev-1"])
        XCTAssertEqual(state(), asked)

        // The same entry with the owner there: one confirmation, and dev-2 holds the project's key.
        _ = try await custodian.listChanged(before: project(["dev-1"]), after: joined)
        XCTAssertEqual(holders(), ["dev-1", "dev-2"])
        XCTAssertEqual(signer.summaries.count, asked[0] + 1)
        XCTAssertEqual(signer.summaries.last?.title, "Grant access to Atem credentials.")
        let granted = state()

        // dev-2 leaves it on another device: the new key asks the owner, so nothing is signed or written.
        let left = project(["dev-1"])
        box.view = left
        do {
            _ = try await custodian.listChanged(before: joined, after: left, routineOnly: true)
            XCTFail("a new key was made with nobody there")
        } catch {
            XCTAssertEqual(error as? RemoteCredentialError, .refused("This change needs the owner's confirmation. Nothing was changed."))
        }
        XCTAssertEqual(state(), granted)
        let kept = try await scope()
        XCTAssertEqual(kept.kid, first.kid)

        // With the owner there the project gets its new key.
        let calls = try await custodian.listChanged(before: joined, after: left)
        XCTAssertEqual(calls.newKeys, [CredVectors.project])
        XCTAssertEqual(signer.summaries.count, granted[0] + 1)
        let next = try await scope()
        XCTAssertNotEqual(next.kid, first.kid)
    }

    func testARemovedHostsNewKeysWaitForTheOwnerWhenNobodyIsThere() async throws {
        let (log, genesis, now) = try CredVectors.list()
        let station = CredMemoryStation(log: log), signer = CredTestSigner()
        let custodian = RemoteCredentialCustodian(account: CredVectors.account, genesis: genesis, signer: "mgr-1", keyID: signer.keyID,
            station: station, storage: CredMemoryStorage(), membership: { log }, signing: signer, clock: { now })
        try await custodian.uploadCertificate(device: "dev-1", certificate: CredVectors.certificate(log: log))
        try await custodian.save("TOKEN", "global")
        let global = try XCTUnwrap(station.directoryStatement?.entries.first)
        let asked = signer.summaries.count

        // remove_host signed on another device: the new keys it calls for wait for the owner.
        let before = log.snapshot()
        try CredVectors.removeHost("dev-1", from: log, now: now)
        do {
            _ = try await custodian.listChanged(before: before, after: log, routineOnly: true)
            XCTFail("a new key was made with nobody there")
        } catch {
            XCTAssertEqual(error as? RemoteCredentialError, .refused("This change needs the owner's confirmation. Nothing was changed."))
        }
        XCTAssertEqual(signer.summaries.count, asked)
        XCTAssertEqual(station.directoryStatement?.entries.first?.kid, global.kid)
    }
}
