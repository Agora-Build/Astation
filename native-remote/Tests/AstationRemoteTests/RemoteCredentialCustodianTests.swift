import AtemClient
import Foundation
import XCTest
@testable import AstationRemote

final class RemoteCredentialCustodianTests: XCTestCase {
    private var log: MembershipLog!
    private var genesis: String!
    private var now: HostClock!

    override func setUpWithError() throws {
        (log, genesis, now) = try CredVectors.list()
    }

    private func custodian(_ station: CredMemoryStation, storage: CredMemoryStorage = CredMemoryStorage(),
        signer: CredTestSigner = CredTestSigner(), as device: String = "mgr-1") -> RemoteCredentialCustodian {
        let log = self.log!, now = self.now!
        return RemoteCredentialCustodian(account: CredVectors.account, genesis: genesis, signer: device, keyID: signer.keyID,
            station: station, storage: storage, membership: { log }, signing: signer, clock: { now })
    }

    private func certified() async throws -> CredMemoryStation {
        let station = CredMemoryStation(log: log)
        try await custodian(station).uploadCertificate(device: "dev-1", certificate: CredVectors.certificate(log: log))
        return station
    }

    private func put(_ name: String, _ value: String, scope: RemoteCredentialScope = .global,
        hosts: [String] = ["dev-1"]) -> RemoteCredentialChange {
        .put(scope: scope, label: scope.projectKey.map { _ in "github.com/Agora-Build/DialF" }, name: name, value: value, hosts: hosts)
    }

    // MARK: - Scopes and names

    func testScopesNormalizeEveryRemoteOfAProjectAndRefuseLocalKeys() throws {
        let remotes = try CredVectors.json("credentials-v1.json")["remotes"] as! [String: Any]
        for same in remotes["same_scope"] as! [[String: String]] {
            XCTAssertEqual(try RemoteCredentialScope.project(label: same["remote"]!), .project(same["project_key"]!))
            XCTAssertEqual(try RemoteCredentialScope.project(label: same["label"]!), .project(same["project_key"]!))
        }
        for local in remotes["no_scope"] as! [String] {
            XCTAssertThrowsError(try RemoteCredentialScope.project(label: local)) { XCTAssertEqual($0 as? RemoteCredentialError, .localProject) }
        }
        XCTAssertThrowsError(try RemoteCredentialScope.project(label: "not a remote")) {
            XCTAssertEqual($0 as? RemoteCredentialError, .invalidProject)
        }
    }

    func testWriteTimeChecksRefuseWhatAtemWouldRefuse() async throws {
        let station = try await certified()
        let custodian = custodian(station)
        let refusals: [(RemoteCredentialChange, RemoteCredentialError?)] = [
            (put("-leading", "v"), .invalidName),
            (put(String(repeating: "a", count: 65), "v"), .invalidName),
            (put("TOKEN", ""), .invalidValue),
            (put("TOKEN", "a\u{0}b"), .invalidValue),
            (put("ANTHROPIC_BASE_URL", "http://api.example.com"), .invalidURL),
            (put("ANTHROPIC_BASE_URL", "https://127.0.0.1/v1"), .invalidURL),
            (put("ANTHROPIC_API_KEY", "sk ant"), nil),
        ]
        for (change, expected) in refusals {
            do {
                try await custodian.apply(change)
                XCTFail("\(change) was written")
            } catch let error as RemoteCredentialError {
                if let expected { XCTAssertEqual(error, expected) }
            }
        }
        XCTAssertNil(station.directory)
        try await custodian.apply(put("ANTHROPIC_API_KEY", "sk-ant-one"))
        do {
            try await custodian.apply(put("ANTHROPIC_AUTH_TOKEN", "token"))
            XCTFail("both Anthropic key kinds in one scope")
        } catch RemoteCredentialError.refused(let detail) {
            XCTAssertTrue(detail.contains("ANTHROPIC_API_KEY"))
        }
        try await custodian.apply(put("ANTHROPIC_AUTH_TOKEN", "token", scope: .project(CredVectors.project)))
    }

    // MARK: - Writing and reading back

    func testFirstWriteStartsAtOneAndTheGrantedHostReadsIt() async throws {
        let station = try await certified()
        let signer = CredTestSigner()
        let custodian = custodian(station, signer: signer)
        let empty = try await custodian.overview()
        XCTAssertEqual(empty.status, .empty)
        XCTAssertEqual(empty.hosts.map(\.id), ["dev-1"])
        XCTAssertNotNil(empty.hosts.first?.state.devicePub)

        try await custodian.apply(put("ANTHROPIC_API_KEY", "sk-ant-global"))
        XCTAssertEqual(station.directoryStatement?.counter, 1)
        XCTAssertEqual(signer.summaries.count, 1, "one confirmation per write")
        XCTAssertEqual(signer.summaries[0].title, "Add ANTHROPIC_API_KEY to Global.")
        XCTAssertTrue(signer.summaries[0].details.contains { $0.contains("dev-1") })
        // One row, its manifest, the directory, the index and scope grants.
        XCTAssertEqual(signer.signed, 5)
        XCTAssertEqual(try station.hostRead(project: nil, name: "ANTHROPIC_API_KEY"), "sk-ant-global")

        try await custodian.apply(put("GITHUB_TOKEN", "ghp-project", scope: .project(CredVectors.project)))
        XCTAssertEqual(station.directoryStatement?.counter, 2)
        XCTAssertEqual(try station.hostRead(project: CredVectors.project, name: "GITHUB_TOKEN"), "ghp-project")
        XCTAssertThrowsError(try station.hostRead(project: nil, name: "GITHUB_TOKEN"))

        let overview = try await custodian.overview()
        XCTAssertEqual(overview.status, .ready)
        XCTAssertEqual(overview.scopes.map(\.label), ["Global", "github.com/Agora-Build/DialF"])
        XCTAssertEqual(overview.scopes[0].credentials.map(\.name), ["ANTHROPIC_API_KEY"])
        XCTAssertEqual(overview.scopes[0].credentials[0].lastFetch?.host, "dev-1")
        XCTAssertEqual(overview.scopes[1].hosts, ["dev-1"])
        XCTAssertEqual(overview.hosts.first?.grantedScopes, Set(overview.scopes.map(\.scopeHmac)))
        XCTAssertEqual(overview.hosts.first?.indexGranted, true)
        let copied = try await custodian.value(scope: .project(CredVectors.project), name: "GITHUB_TOKEN")
        XCTAssertEqual(copied, "ghp-project")
    }

    func testVersionsRiseAndAreNeverReusedAfterADelete() async throws {
        let station = try await certified()
        let custodian = custodian(station)
        try await custodian.apply(put("TOKEN", "one"))
        try await custodian.apply(put("TOKEN", "two"))
        let scope = try XCTUnwrap(station.directoryStatement?.entries.first?.scopeHmac)
        XCTAssertEqual(station.manifest(scope)?.entries.first?.version, 2)
        try await custodian.apply(.delete(scope: .global, name: "TOKEN"))
        XCTAssertEqual(station.manifest(scope)?.entries, [])
        XCTAssertThrowsError(try station.hostRead(project: nil, name: "TOKEN"))
        try await custodian.apply(put("TOKEN", "three"))
        XCTAssertEqual(station.manifest(scope)?.entries.first?.version, 3)
        XCTAssertEqual(station.manifest(scope)?.counter, 4)
        XCTAssertEqual(station.directoryStatement?.counter, 4)
        XCTAssertEqual(try station.hostRead(project: nil, name: "TOKEN"), "three")
        do {
            try await custodian.apply(.delete(scope: .global, name: "MISSING"))
            XCTFail("deleted a missing name")
        } catch RemoteCredentialError.notFound {}
    }

    func testARemovedScopeComesBackAboveItsLastManifest() async throws {
        let station = try await certified()
        let custodian = custodian(station)
        let project = RemoteCredentialScope.project(CredVectors.project)
        try await custodian.apply(put("TOKEN", "one", scope: project))
        try await custodian.apply(put("TOKEN", "two", scope: project))
        try await custodian.apply(.removeScope(project))
        XCTAssertEqual(station.directoryStatement?.entries, [])
        XCTAssertThrowsError(try station.hostRead(project: CredVectors.project, name: "TOKEN"))
        try await custodian.apply(put("TOKEN", "back", scope: project))
        let scope = try XCTUnwrap(station.directoryStatement?.entries.first?.scopeHmac)
        XCTAssertEqual(station.manifest(scope)?.counter, 4, "above the removed scope's manifest 2, at the directory's counter")
        XCTAssertEqual(station.manifest(scope)?.entries.first?.version, 3)
        XCTAssertEqual(try station.hostRead(project: CredVectors.project, name: "TOKEN"), "back")
    }

    func testABatchIsOneConfirmationAndOneCommit() async throws {
        let station = try await certified()
        let signer = CredTestSigner()
        let custodian = custodian(station, signer: signer)
        try await custodian.apply(put("TOKEN", "old"))
        try await custodian.apply(.batch([put("TOKEN", "new"), put("OTHER", "first"), put("OTHER", "second"),
            put("GITHUB_TOKEN", "ghp", scope: .project(CredVectors.project))]))
        XCTAssertEqual(signer.summaries.count, 2)
        XCTAssertEqual(signer.summaries[1].title, "Save 4 credential(s): TOKEN, OTHER, OTHER, GITHUB_TOKEN.")
        let directory = try XCTUnwrap(station.directoryStatement)
        XCTAssertEqual(directory.counter, 2)
        // Global's next manifest and the new project scope's first, at the directory's counter.
        XCTAssertEqual(directory.entries.map(\.manifestCounter), [2, 2])
        for pin in directory.entries { XCTAssertEqual(station.manifest(pin.scopeHmac)?.counter, pin.manifestCounter) }
        XCTAssertEqual(try station.hostRead(project: nil, name: "TOKEN"), "new")
        XCTAssertEqual(try station.hostRead(project: nil, name: "OTHER"), "second")
        XCTAssertEqual(try station.hostRead(project: CredVectors.project, name: "GITHUB_TOKEN"), "ghp")
        do {
            try await custodian.apply(.batch([put("A", "a"), .delete(scope: .global, name: "TOKEN")]))
            XCTFail("a delete in a batch")
        } catch RemoteCredentialError.refused {}
    }

    // MARK: - Conflicts, lost answers and the floor

    func testAConflictRebuildsAtTheNextCountersWithAFreshConfirmation() async throws {
        let station = try await certified()
        let signer = CredTestSigner()
        let custodian = custodian(station, signer: signer)
        try await custodian.apply(put("TOKEN", "one"))
        station.locked { station.faults = [.conflict] }
        try await custodian.apply(put("TOKEN", "two"))
        XCTAssertEqual(signer.summaries.count, 3)
        XCTAssertTrue(signer.summaries[2].details.first?.contains("approve again") == true)
        // The refused attempt's directory 2 and manifest 2 are never reused.
        XCTAssertEqual(station.directoryStatement?.counter, 3)
        XCTAssertEqual(try station.hostRead(project: nil, name: "TOKEN"), "two")

        station.locked { station.faults = [.conflict, .conflict, .conflict] }
        do {
            try await custodian.apply(put("TOKEN", "three"))
            XCTFail("kept retrying")
        } catch RemoteCredentialError.stationKeptChanging {}
        XCTAssertEqual(try station.hostRead(project: nil, name: "TOKEN"), "two")
    }

    func testALostAnswerIsRecognizedAndAnUnappliedCommitResendsTheSameBytes() async throws {
        let station = try await certified()
        let signer = CredTestSigner()
        let storage = CredMemoryStorage()
        let custodian = custodian(station, storage: storage, signer: signer)
        try await custodian.apply(put("TOKEN", "one"))

        // Applied, answer lost: the next read sees its own directory and keeps it.
        station.locked { station.faults = [.applyThenLose] }
        do { try await custodian.apply(put("TOKEN", "two")); XCTFail("no error") } catch RemoteCredentialStationError.unavailable {}
        XCTAssertNotNil(try storage.keystore().pending)
        _ = try await custodian.overview()
        XCTAssertNil(try storage.keystore().pending)
        XCTAssertEqual(try storage.keystore().directory?.counter, 2)

        // Not applied: exactly the signed bytes again, with no new signature.
        station.locked { station.faults = [.loseBeforeApply] }
        do { try await custodian.apply(put("TOKEN", "three")); XCTFail("no error") } catch RemoteCredentialStationError.unavailable {}
        let signed = signer.signed
        let first = try XCTUnwrap(station.locked { station.commitBodies.last })
        _ = try await custodian.overview()
        XCTAssertEqual(station.locked { station.commitBodies.last }, first)
        XCTAssertEqual(signer.signed, signed)
        XCTAssertEqual(station.directoryStatement?.counter, 3)
        XCTAssertEqual(try station.hostRead(project: nil, name: "TOKEN"), "three")
        XCTAssertNil(try storage.keystore().pending)
    }

    func testAPendingCommitOvertakenByAnotherWriteIsDropped() async throws {
        let station = try await certified()
        let storage = CredMemoryStorage()
        let custodian = custodian(station, storage: storage)
        try await custodian.apply(put("TOKEN", "one"))
        let before = station.locked { (station.directory, station.manifests, station.rows) }
        let keystore = try XCTUnwrap(storage.read())
        try await custodian.apply(put("TOKEN", "two"))
        let after = station.locked { (station.directory, station.manifests, station.rows) }
        // As if directory 2 were another write's: rewind to directory 1, then lose an unapplied commit on top of it.
        station.locked { (station.directory, station.manifests, station.rows) = before }
        station.locked { station.faults = [.loseBeforeApply] }
        try storage.write(keystore)
        do { try await custodian.apply(put("TOKEN", "three")); XCTFail("no error") } catch RemoteCredentialStationError.unavailable {}
        // Directory 2 lands instead (another write's): the pending one is dropped, not sent.
        station.locked { (station.directory, station.manifests, station.rows) = after }
        let sent = station.locked { station.commitBodies.count }
        _ = try await custodian.overview()
        XCTAssertEqual(station.locked { station.commitBodies.count }, sent)
        XCTAssertNil(try storage.keystore().pending)
        XCTAssertEqual(try storage.keystore().directory?.hash, after.0?.hash)
        try await custodian.apply(put("TOKEN", "four"))
        XCTAssertEqual(station.directoryStatement?.counter, 3)
    }

    func testAWithheldOrRolledBackDirectoryChangesNothing() async throws {
        let station = try await certified()
        let custodian = custodian(station)
        try await custodian.apply(put("TOKEN", "one"))
        let first = station.locked { (station.directory, station.manifests, station.rows) }
        try await custodian.apply(put("TOKEN", "two"))
        let held = station.locked { (station.directory, station.manifests, station.rows) }

        station.locked { station.directory = nil }
        do { _ = try await custodian.overview(); XCTFail("withheld") } catch RemoteCredentialError.withheld(let floor) {
            XCTAssertEqual(floor, 2)
        }
        station.locked { (station.directory, station.manifests, station.rows) = first }
        let sent = station.locked { station.commitBodies.count }
        do { try await custodian.apply(put("TOKEN", "three")); XCTFail("rolled back") } catch let error as RemoteCredentialError {
            switch error {
            case .stale, .invalidStation: break
            default: XCTFail("\(error)")
            }
        }
        XCTAssertEqual(station.locked { station.commitBodies.count }, sent)
        station.locked { (station.directory, station.manifests, station.rows) = held }
        try await custodian.apply(put("TOKEN", "three"))
        XCTAssertEqual(try station.hostRead(project: nil, name: "TOKEN"), "three")
    }

    func testARollbackToAnOlderDirectoryWithTheSameManifestsIsRefused() async throws {
        let station = try await certified()
        let storage = CredMemoryStorage()
        let custodian = custodian(station, storage: storage)
        try await custodian.apply(put("TOKEN", "one"))
        let first = station.locked { (station.directory, station.manifests, station.rows) }
        // Directory 2 adds a scope and leaves Global's manifest as it was.
        try await custodian.apply(put("GITHUB_TOKEN", "ghp", scope: .project(CredVectors.project)))
        let floor = try storage.keystore().directory
        station.locked { (station.directory, station.manifests, station.rows) = first }
        let sent = station.locked { station.commitBodies.count }
        do { try await custodian.apply(put("TOKEN", "two")); XCTFail("built on a rolled-back directory") } catch let error as RemoteCredentialError {
            switch error {
            case .stale, .invalidStation: break
            default: XCTFail("\(error)")
            }
        }
        XCTAssertEqual(station.locked { station.commitBodies.count }, sent)
        XCTAssertEqual(try storage.keystore().directory, floor, "the floor never moves back")
    }

    func testATamperedRowIsNeverOpened() async throws {
        let station = try await certified()
        let custodian = custodian(station)
        try await custodian.apply(put("TOKEN", "one"))
        try await custodian.apply(put("OTHER", "two"))
        let scope = try XCTUnwrap(station.directoryStatement?.entries.first?.scopeHmac)
        station.locked {
            var rows = station.rows[scope]!
            let names = rows.keys.sorted()
            let a = rows[names[0]]!, b = rows[names[1]]!
            rows[names[0]] = RemoteCredentialRowWire(row: a.row, value: b.value, name: a.name)
            rows[names[1]] = RemoteCredentialRowWire(row: b.row, value: a.value, name: b.name)
            station.rows[scope] = rows
        }
        do { _ = try await custodian.value(scope: .global, name: "TOKEN"); XCTFail("opened") } catch RemoteCredentialError.invalidStation {}
    }

    // MARK: - Takeover

    func testTakeoverGoesTwoToTheThirtyTwoAboveWithNewKeys() async throws {
        let station = try await certified()
        let original = CredMemoryStorage()
        try await custodian(station, storage: original).apply(put("TOKEN", "one"))
        let oldIndex = try XCTUnwrap(station.directoryStatement?.indexKid)

        // This Mac's keystore lost (a reinstall): the Station's directory isn't one it holds keys for.
        let fresh = custodian(station)
        let overview = try await fresh.overview()
        XCTAssertEqual(overview.status, .takeoverRequired(signer: "mgr-1"))
        XCTAssertEqual(overview.scopes, [])
        do { try await fresh.apply(put("TOKEN", "two")); XCTFail("took over silently") } catch RemoteCredentialError.takeoverRequired(let signer) {
            XCTAssertEqual(signer, "mgr-1")
        }
        try await fresh.apply(put("TOKEN", "two"), takeover: true)
        let directory = try XCTUnwrap(station.directoryStatement)
        XCTAssertEqual(directory.counter, 1 + (1 << 32))
        XCTAssertNotEqual(directory.indexKid, oldIndex)
        XCTAssertEqual(directory.entries.first?.manifestCounter, directory.counter)
        XCTAssertEqual(try station.hostRead(project: nil, name: "TOKEN"), "two")
        // The superseded custodian now sees someone else's directory.
        let old = try await custodian(station, storage: original).overview()
        XCTAssertEqual(old.status, .takeoverRequired(signer: "mgr-1"))
    }

    func testARemovedManagersDirectoryIsTakenOverAboveItsCounter() async throws {
        let station = try await certified()
        // mgr-old wrote directory 40 while current; it's removed now, so nothing it signed verifies.
        let directory = CredDirectory(account: CredVectors.account, signer: "mgr-old", counter: 40, indexKid: "0badc0de", entries: [])
        let statement = try credStatementEncode(statement: .directory(directory: directory))
        station.locked {
            station.directory = RemoteCredentialSigned(statement: statement,
                signature: try! CredVectors.sign(statement, secret: CredVectors.removedManagerSecret))
        }
        let custodian = custodian(station)
        let overview = try await custodian.overview()
        XCTAssertEqual(overview.status, .takeoverRequired(signer: "mgr-old"))
        try await custodian.apply(put("TOKEN", "mine"), takeover: true)
        XCTAssertEqual(station.directoryStatement?.counter, 40 + (1 << 32))
        XCTAssertEqual(try station.hostRead(project: nil, name: "TOKEN"), "mine")
    }

    func testOnlyACurrentP256ManagerWrites() async throws {
        let station = try await certified()
        for device in ["viewer-1", "mgr-ed", "mgr-old", "svc-1", "nobody"] {
            do {
                try await custodian(station, as: device).apply(put("TOKEN", "v"))
                XCTFail("\(device) wrote")
            } catch RemoteCredentialError.notManager {}
        }
        XCTAssertNil(station.directory)
    }

    // MARK: - Grants

    func testUntickingAHostRotatesTheScopeAndRegrantsTheRestInTheSameCommit() async throws {
        let station = try await certified()
        let storage = CredMemoryStorage()
        let custodian = custodian(station, storage: storage)
        try await custodian.apply(put("TOKEN", "one"))
        try await custodian.apply(put("OTHER", "two"))
        let before = try XCTUnwrap(station.directoryStatement?.entries.first)
        // host-old was ticked before its removal from the device list.
        try storage.edit { keystore in
            for key in keystore.scopes.keys { keystore.scopes[key]!.hosts.append("host-old") }
        }
        try await custodian.apply(.setHosts(scope: .global, hosts: ["dev-1"]))
        let after = try XCTUnwrap(station.directoryStatement?.entries.first)
        XCTAssertNotEqual(after.kid, before.kid)
        XCTAssertEqual(station.manifest(after.scopeHmac)?.entries.map(\.version), [1, 1])
        // dev-1's grant at the new kid came with the rotation; the old kid's is gone.
        XCTAssertEqual(try station.hostRead(project: nil, name: "TOKEN"), "one")
        XCTAssertEqual(try station.hostRead(project: nil, name: "OTHER"), "two")
        XCTAssertFalse(station.locked { station.grants.contains { $0.grant.kid == before.kid } })
    }

    func testUntickingTheLastHostRevokesAndTickingItAgainRegrants() async throws {
        let station = try await certified()
        let custodian = custodian(station)
        try await custodian.apply(put("TOKEN", "one"))
        try await custodian.apply(.setHosts(scope: .global, hosts: []))
        XCTAssertThrowsError(try station.hostRead(project: nil, name: "TOKEN")) {
            XCTAssertEqual($0 as? CredHostReadError, CredHostReadError(code: "no_grant"))
        }
        let overview = try await custodian.overview()
        XCTAssertEqual(overview.scopes.first?.hosts, [])
        XCTAssertEqual(overview.hosts.first?.grantedScopes, [])
        let commits = station.locked { station.commitBodies.count }
        try await custodian.apply(.setHosts(scope: .global, hosts: ["dev-1"]))
        XCTAssertEqual(station.locked { station.commitBodies.count }, commits, "adding a host needs no new key")
        XCTAssertEqual(try station.hostRead(project: nil, name: "TOKEN"), "one")
    }

    func testAHostVerifiedAfterTheWriteIsGrantedOnRequest() async throws {
        let station = CredMemoryStation(log: log)
        let custodian = custodian(station)
        try await custodian.apply(put("TOKEN", "one"))
        XCTAssertEqual(station.locked { station.grants.count }, 0)
        let waiting = try await custodian.overview()
        XCTAssertEqual(waiting.hosts.first?.state, .missing)
        XCTAssertEqual(waiting.scopes.first?.hosts, ["dev-1"], "the owner's choice is kept until the host verifies")
        try await custodian.uploadCertificate(device: "dev-1", certificate: CredVectors.certificate(log: log))
        let granted = try await custodian.grantAccess()
        XCTAssertEqual(granted, 2)
        XCTAssertEqual(try station.hostRead(project: nil, name: "TOKEN"), "one")
        let again = try await custodian.grantAccess()
        XCTAssertEqual(again, 0)
    }

    func testANewCertificateForTheHostGetsFreshGrants() async throws {
        let station = try await certified()
        let custodian = custodian(station)
        try await custodian.apply(put("TOKEN", "one"))
        // Re-verified with another device key: the Station drops the old grants.
        let other = Data(repeating: 0x42, count: 32)
        try await custodian.uploadCertificate(device: "dev-1", certificate: CredVectors.certificate(log: log, devicePub: other))
        XCTAssertEqual(station.locked { station.grants.count }, 0)
        let granted = try await custodian.grantAccess()
        XCTAssertEqual(granted, 2)
        XCTAssertTrue(station.locked { station.grants.allSatisfy { $0.grant.devicePub == other } })
    }
}

final class RemoteCredentialHostCheckTests: XCTestCase {
    func testOnlyACertificateBoundToTheNewestAddHostAuthenticatesTheDeviceKey() throws {
        let (log, _, now) = try CredVectors.list()
        XCTAssertEqual(RemoteCredentialHostCheck.hosts(log), ["dev-1"])
        let devicePub = try CredVectors.devicePub()
        let good = try CredVectors.certificate(log: log)
        XCTAssertEqual(RemoteCredentialHostCheck.check(log: log, hostID: "dev-1", certificate: good, now: now), .bound(devicePub: devicePub))
        XCTAssertEqual(RemoteCredentialHostCheck.check(log: log, hostID: "dev-1", certificate: nil, now: now), .missing)
        XCTAssertEqual(RemoteCredentialHostCheck.check(log: log, hostID: "host-old", certificate: good, now: now), .removed)
        XCTAssertEqual(RemoteCredentialHostCheck.check(log: log, hostID: "nobody", certificate: good, now: now), .removed)

        let refused: [(String, RemoteCredentialCertificate)] = [
            ("another channel key", try CredVectors.certificate(log: log, channel: Data(repeating: 0x5d, count: 32))),
            ("a stale trust generation", try CredVectors.certificate(log: log, trustGen: (log.host(hostId: "dev-1")?.hostTrustGen ?? 0) + 1)),
            ("another host's certificate", try CredVectors.certificate(log: log, device: "host-old")),
            ("another account's", try CredVectors.certificate(log: log, account: "acct-2")),
            ("a certificate by a manager that didn't add the host", try CredVectors.certificate(log: log, signer: CredVectors.viewerSecret)),
            ("a removed manager's", try CredVectors.certificate(log: log, signer: CredVectors.removedManagerSecret)),
            ("another ceremony's transcript", try CredVectors.certificate(log: log, nonceS: Data(repeating: 0x5f, count: 32))),
        ]
        for (what, certificate) in refused {
            guard case .refused = RemoteCredentialHostCheck.check(log: log, hostID: "dev-1", certificate: certificate, now: now) else {
                XCTFail("accepted \(what)")
                continue
            }
        }
        var bytes = good.certificate.statement
        bytes.append(0)
        let trailing = RemoteCredentialCertificate(hostTrustGen: good.hostTrustGen,
            certificate: RemoteCredentialSigned(statement: bytes, signature: try CredVectors.sign(bytes)),
            hostChannelPub: good.hostChannelPub, nonceA: good.nonceA, nonceS: good.nonceS)
        guard case .refused = RemoteCredentialHostCheck.check(log: log, hostID: "dev-1", certificate: trailing, now: now) else {
            return XCTFail("accepted trailing bytes")
        }
    }

    func testAStationWithARefusedCertificateGetsNoGrant() async throws {
        let (log, genesis, now) = try CredVectors.list()
        let station = CredMemoryStation(log: log)
        let bad = try CredVectors.certificate(log: log, signer: CredVectors.viewerSecret)
        station.locked { station.certificates["dev-1"] = bad }
        let custodian = RemoteCredentialCustodian(account: CredVectors.account, genesis: genesis, signer: "mgr-1", keyID: "mgr-1-key",
            station: station, storage: CredMemoryStorage(), membership: { log }, signing: CredTestSigner(), clock: { now })
        try await custodian.apply(.put(scope: .global, label: nil, name: "TOKEN", value: "v", hosts: ["dev-1"]))
        XCTAssertEqual(station.locked { station.grants.count }, 0)
        let overview = try await custodian.overview()
        guard case .refused = overview.hosts.first?.state else { return XCTFail("\(String(describing: overview.hosts.first))") }
    }
}
