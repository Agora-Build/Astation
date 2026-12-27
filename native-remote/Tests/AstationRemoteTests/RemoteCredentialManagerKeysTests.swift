import AtemClient
import Foundation
import XCTest
@testable import AstationRemote

/// What an app gives one manager's custodian: the key sets handed to that device, and a count of
/// the times its own set changed.
private final class Handed: @unchecked Sendable {
    private let lock = NSLock()
    private var _sets: [RemoteCredentialKeySet] = []
    private var _asked = 0
    private var _changed = 0

    var sets: [RemoteCredentialKeySet] {
        get { lock.withLock { _sets } }
        set { lock.withLock { _sets = newValue } }
    }
    var asked: Int { lock.withLock { _asked } }
    var changed: Int { lock.withLock { _changed } }

    func read() -> [RemoteCredentialKeySet] {
        lock.withLock {
            _asked += 1
            return _sets
        }
    }

    func report() { lock.withLock { _changed += 1 } }
}

/// Every manager holds the credential keys: mgr-1 and mgr-2 are current P-256 managers of one list.
final class RemoteCredentialManagerKeysTests: XCTestCase {
    private var log: MembershipLog!
    private var genesis: String!
    private var now: HostClock!

    private static let thirdManagerSecret = Data(repeating: 0x59, count: 32)

    override func setUpWithError() throws {
        (log, genesis, now) = try CredVectors.list()
        try CredVectors.addManager("mgr-2", to: log, now: now)
    }

    private struct Manager {
        let custodian: RemoteCredentialCustodian
        let storage: CredMemoryStorage
        let handed: Handed
        let signer: CredTestSigner
    }

    /// `device`'s custodian with its own keystore. Without `hook` the app supplies no handed keys.
    private func manager(_ device: String, _ station: CredMemoryStation, hook: Bool = true) -> Manager {
        let secrets = ["mgr-1": CredVectors.managerSecret, "mgr-2": CredVectors.secondManagerSecret,
            "mgr-3": Self.thirdManagerSecret]
        let signer = CredTestSigner(secret: secrets[device]!, keyID: device + "-key")
        let log = self.log!, now = self.now!
        let storage = CredMemoryStorage(), handed = Handed()
        let custodian = RemoteCredentialCustodian(account: CredVectors.account, genesis: genesis, signer: device,
            keyID: signer.keyID, station: station, storage: storage, membership: { log }, signing: signer, clock: { now },
            handedKeys: hook ? { _ in handed.read() } : nil, keysChanged: { handed.report() })
        return Manager(custodian: custodian, storage: storage, handed: handed, signer: signer)
    }

    /// A Station that holds dev-1's certificate.
    private func certified() async throws -> CredMemoryStation {
        let station = CredMemoryStation(log: log)
        try await manager("mgr-1", station).custodian.uploadCertificate(device: "dev-1",
            certificate: CredVectors.certificate(log: log))
        return station
    }

    private func value(_ text: String) -> CredContent { .value(value: text, sessions: []) }

    private func keys(_ manager: Manager) async throws -> RemoteCredentialKeySet {
        let held = await manager.custodian.handing()
        return try XCTUnwrap(held).keys
    }

    // MARK: - Two managers

    func testASecondManagerWithTheFirstsKeysReadsAndWritesAndTheFirstBuildsOnIt() async throws {
        let station = try await certified()
        let first = manager("mgr-1", station), second = manager("mgr-2", station)
        let none = await first.custodian.handing()
        XCTAssertNil(none?.keys, "no index key yet")
        try await first.custodian.save("TOKEN", "one")
        second.handed.sets = [try await keys(first)]

        let read = try await second.custodian.content(scope: .global, reference: "TOKEN")
        XCTAssertEqual(read, value("one"))
        let overview = try await second.custodian.overview()
        XCTAssertEqual(overview.status, .ready)
        XCTAssertFalse(overview.waitingForKeys)
        XCTAssertEqual(overview.scopes.map { $0.rows.map(\.reference) }, [["TOKEN"]])
        XCTAssertEqual(second.handed.asked, 1, "asked once: the keys it took are kept")

        // Directory 2 on mgr-1's directory 1, and the host reads it.
        try await second.custodian.save("TOKEN", "two")
        var directory = try XCTUnwrap(station.directoryStatement)
        XCTAssertEqual([directory.signer, String(directory.counter)], ["mgr-2", "2"])
        XCTAssertEqual(try station.hostValue("TOKEN"), "two")
        var signed = [await first.custodian.handing()?.own, await second.custodian.handing()?.own]
        XCTAssertEqual(signed, [false, true], "the one that signed the directory hands its keys to everyone")

        // mgr-1 holds every key mgr-2's directory names: it reads and builds on it with no one asked.
        let back = try await first.custodian.content(scope: .global, reference: "TOKEN")
        XCTAssertEqual(back, value("two"))
        try await first.custodian.save("TOKEN", "three")
        directory = try XCTUnwrap(station.directoryStatement)
        XCTAssertEqual([directory.signer, String(directory.counter)], ["mgr-1", "3"])
        XCTAssertEqual(try station.hostValue("TOKEN"), "three")
        signed = [await first.custodian.handing()?.own, await second.custodian.handing()?.own]
        XCTAssertEqual(signed, [true, false])
        XCTAssertEqual(first.handed.asked, 0)
        let last = try await second.custodian.content(scope: .global, reference: "TOKEN")
        XCTAssertEqual(last, value("three"))
        XCTAssertEqual(second.handed.asked, 1)
    }

    func testAScopeTheSecondManagerMakesReachesTheFirstOnlyThroughANewKeySet() async throws {
        let station = try await certified()
        let first = manager("mgr-1", station), second = manager("mgr-2", station)
        try await first.custodian.save("TOKEN", "one")
        XCTAssertEqual(first.handed.changed, 1, "its first commit made the index key and Global's")
        let old = try await keys(first)
        second.handed.sets = [old]
        _ = try await second.custodian.overview()
        XCTAssertEqual(second.handed.changed, 1, "it took the handed keys")
        let taken = try await keys(second)
        XCTAssertEqual(taken.digest, old.digest)

        try await second.custodian.save("TOKEN", "two")
        XCTAssertEqual(second.handed.changed, 1, "a new value makes no key")
        try await second.custodian.save("GITHUB_TOKEN", "ghp", in: CredVectors.repo)
        XCTAssertEqual(second.handed.changed, 2, "the commit that made the repo's key landed")
        let new = try await keys(second)
        XCTAssertNotEqual(new.digest, old.digest)

        // mgr-1 holds no key for the repo, and the set it had before doesn't bring one: it waits.
        let held = try first.storage.keystore()
        first.handed.sets = [old]
        let waiting = try await first.custodian.overview()
        XCTAssertTrue(waiting.waitingForKeys)
        XCTAssertEqual(waiting.status, .takeoverRequired(signer: "mgr-2"))
        XCTAssertEqual(waiting.scopes, [])
        do { _ = try await first.custodian.content(scope: .global, reference: "TOKEN"); XCTFail("read") }
        catch RemoteCredentialError.waitingForKeys(let signer) { XCTAssertEqual(signer, "mgr-2") }
        let sent = station.locked { station.commitBodies.count }
        do { try await first.custodian.save("TOKEN", "three"); XCTFail("wrote") } catch RemoteCredentialError.waitingForKeys {}
        XCTAssertEqual(station.locked { station.commitBodies.count }, sent)
        XCTAssertEqual(first.handed.changed, 1)
        XCTAssertEqual(try first.storage.keystore().scopes, held.scopes)

        // The new set arrives: mgr-1 takes the repo's key, reports it, and reads and writes there.
        first.handed.sets = [new]
        let read = try await first.custodian.content(scope: CredVectors.repo, reference: "GITHUB_TOKEN")
        XCTAssertEqual(read, value("ghp"))
        XCTAssertEqual(first.handed.changed, 2)
        let ready = try await first.custodian.overview()
        XCTAssertEqual(ready.status, .ready)
        XCTAssertFalse(ready.waitingForKeys)
        XCTAssertEqual(ready.scopes.map(\.scope), [.global, CredVectors.repo])
        let now = try await keys(first)
        XCTAssertEqual(now.digest, new.digest)
        try await first.custodian.save("GITHUB_TOKEN", "ghp-2", in: CredVectors.repo)
        XCTAssertEqual(first.handed.changed, 2)
        let other = try await second.custodian.content(scope: CredVectors.repo, reference: "GITHUB_TOKEN")
        XCTAssertEqual(other, value("ghp-2"))
    }

    func testAKeyTheSecondManagerReplacedOrDeletedIsFollowed() async throws {
        let station = try await certified()
        let first = manager("mgr-1", station), second = manager("mgr-2", station)
        try await first.custodian.save("TOKEN", "one")
        try await first.custodian.save("GITHUB_TOKEN", "ghp", in: CredVectors.repo)
        XCTAssertEqual(first.handed.changed, 2)
        let old = try await keys(first)
        second.handed.sets = [old]

        // A new key for Global: the commit that replaced it is reported, and dev-1 still reads.
        try await second.custodian.apply([.newKey(.global)])
        XCTAssertEqual(second.handed.changed, 2, "the keys it took, then the key it replaced")
        XCTAssertEqual(try station.hostValue("TOKEN"), "one")
        let global = try XCTUnwrap(station.directoryStatement?.entries.first { pin in
            old.records()?.scopes[pin.scopeHmac]?.scope == .global
        })
        XCTAssertNotEqual(global.kid, old.records()?.scopes[global.scopeHmac]?.key.kid)

        // mgr-1 holds Global's key at the old kid only: it waits, then takes the new one in the old one's place.
        first.handed.sets = [old]
        let waiting = try await first.custodian.overview()
        XCTAssertTrue(waiting.waitingForKeys)
        first.handed.sets = [try await keys(second)]
        let read = try await first.custodian.content(scope: .global, reference: "TOKEN")
        XCTAssertEqual(read, value("one"))
        XCTAssertEqual(try first.storage.keystore().scopes[global.scopeHmac]?.key.kid, global.kid)
        XCTAssertEqual(first.handed.changed, 3)

        // A scope mgr-2 deletes leaves no key missing: mgr-1 drops its key with no one asked.
        var list = try await second.custodian.names()
        list.entries.removeAll { $0.scopes == [CredVectors.repo] }
        try await second.custodian.apply([.deleteScope(CredVectors.repo), .names(list)])
        XCTAssertEqual(second.handed.changed, 3, "a deleted scope changes the set")
        let asked = first.handed.asked
        let after = try await first.custodian.overview()
        XCTAssertEqual(after.status, .ready)
        XCTAssertEqual(after.scopes.map(\.scope), [.global])
        XCTAssertEqual(first.handed.asked, asked)
        let mine = try await keys(first), theirs = try await keys(second)
        XCTAssertEqual(mine.digest, theirs.digest)
    }

    // MARK: - Waiting, or a takeover

    func testWithoutAHandedKeySetAManagerWaitsWhileAnotherManagerIsCurrent() async throws {
        let station = try await certified()
        try await manager("mgr-1", station).custodian.save("TOKEN", "one")
        let held = station.locked { station.directory }

        // A set of another account history (its own index kid) is no more use than none.
        let elsewhere = CredMemoryStation(log: log)
        let stranger = manager("mgr-1", elsewhere)
        try await stranger.custodian.save("TOKEN", "other")
        let handsStranger = manager("mgr-2", station)
        handsStranger.handed.sets = [try await keys(stranger)]

        for second in [manager("mgr-2", station, hook: false), manager("mgr-2", station), handsStranger] {
            let overview = try await second.custodian.overview()
            XCTAssertTrue(overview.waitingForKeys)
            XCTAssertEqual(overview.status, .takeoverRequired(signer: "mgr-1"))
            XCTAssertEqual(overview.directoryCounter, 1)
            XCTAssertEqual(overview.scopes, [])
            XCTAssertEqual(overview.grantsDue, 0)
            do { try await second.custodian.save("TOKEN", "two"); XCTFail("wrote over it") }
            catch RemoteCredentialError.waitingForKeys(let signer) { XCTAssertEqual(signer, "mgr-1") }
            do { _ = try await second.custodian.content(scope: .global, reference: "TOKEN"); XCTFail("read") }
            catch RemoteCredentialError.waitingForKeys {}
            do { _ = try await second.custodian.names(); XCTFail("read the list") } catch RemoteCredentialError.waitingForKeys {}
            do { _ = try await second.custodian.listChanged(before: log, after: log); XCTFail("followed an entry") }
            catch RemoteCredentialError.waitingForKeys {}
            let granted = try await second.custodian.grant()
            XCTAssertEqual(granted, 0)
            XCTAssertNil(try second.storage.keystore().index)
            XCTAssertEqual(second.handed.changed, 0)
            let none = await second.custodian.handing()
            XCTAssertNil(none?.keys)
        }
        XCTAssertEqual(station.locked { station.directory }, held)
        XCTAssertEqual(try station.hostValue("TOKEN"), "one")
        XCTAssertNotNil(RemoteCredentialError.waitingForKeys(signer: "mgr-1").errorDescription)
    }

    func testWithNoOtherP256ManagerALostKeystoreNeedsATakeover() async throws {
        // The vectors' list alone: mgr-ed manages with an Ed25519 key and viewer-1 doesn't manage.
        (log, genesis, now) = try CredVectors.list()
        let station = try await certified()
        try await manager("mgr-1", station).custodian.save("TOKEN", "one")
        let fresh = manager("mgr-1", station)
        let overview = try await fresh.custodian.overview()
        XCTAssertEqual(overview.status, .takeoverRequired(signer: "mgr-1"))
        XCTAssertFalse(overview.waitingForKeys)
        XCTAssertEqual(fresh.handed.asked, 1, "asked, and nothing was handed")
        do { try await fresh.custodian.save("TOKEN", "two"); XCTFail("wrote over it") } catch RemoteCredentialError.takeoverRequired {}
        do { _ = try await fresh.custodian.listChanged(before: log, after: log); XCTFail("followed an entry") }
        catch RemoteCredentialError.takeoverRequired {}
        let none = try await fresh.custodian.names()
        XCTAssertEqual(none, CredNamesList(entries: [], defaults: []))
    }

    func testARemovedManagersDirectoryNeedsATakeoverWhateverIsHanded() async throws {
        try CredVectors.addManager("mgr-3", secret: Self.thirdManagerSecret, to: log, now: now)
        let station = try await certified()
        let first = manager("mgr-1", station), second = manager("mgr-2", station)
        try await first.custodian.save("TOKEN", "one")
        second.handed.sets = [try await keys(first)]
        try await second.custodian.save("TOKEN", "two")
        XCTAssertEqual(station.directoryStatement?.signer, "mgr-2")
        let every = try await keys(second)
        try CredVectors.removeMember("mgr-2", from: log, now: now)

        // mgr-3 is current and is handed every key, but nothing mgr-2 signed verifies now.
        let third = manager("mgr-3", station)
        third.handed.sets = [every]
        let overview = try await third.custodian.overview()
        XCTAssertEqual(overview.status, .takeoverRequired(signer: "mgr-2"))
        XCTAssertFalse(overview.waitingForKeys)
        XCTAssertEqual(overview.directoryCounter, 2)
        XCTAssertEqual(third.handed.asked, 0)
        XCTAssertNil(try third.storage.keystore().index)
        do { try await third.custodian.save("TOKEN", "three"); XCTFail("wrote over it") }
        catch RemoteCredentialError.takeoverRequired(let signer) { XCTAssertEqual(signer, "mgr-2") }
    }

    // MARK: - A manager that leaves

    /// The two entries that take `manage` from mgr-2.
    private var leaving: [(String, () throws -> Void)] {
        [("removed", { try CredVectors.removeMember("mgr-2", from: self.log, now: self.now) }),
         ("demoted", { try CredVectors.setRoles("mgr-2", ["control", "view"], in: self.log, now: self.now) })]
    }

    /// Two managers that hold every key of Global and the repo, all signed by mgr-1.
    private func pair() async throws -> (station: CredMemoryStation, first: Manager, second: Manager) {
        let station = try await certified()
        let first = manager("mgr-1", station), second = manager("mgr-2", station)
        try await first.custodian.save("TOKEN", "one")
        try await first.custodian.save("REPO_TOKEN", "repo", in: CredVectors.repo)
        second.handed.sets = [try await keys(first)]
        _ = try await second.custodian.overview()
        return (station, first, second)
    }

    private func commits(_ station: CredMemoryStation) -> Int { station.locked { station.commitBodies.count } }

    /// Every key's ID: the index's and each scope's.
    private func kids(_ station: CredMemoryStation) throws -> Set<String> {
        let directory = try XCTUnwrap(station.directoryStatement)
        return Set([directory.indexKid] + directory.entries.map(\.kid))
    }

    /// Whatever mgr-2 signed, mgr-1 signs it again before the entry. The credentials then read at the new list, here
    /// and on a host, and the entry's own change makes new keys once more: mgr-2 held the ones before.
    func testWhatALeavingManagerSignedIsSignedAgainBeforeItsEntry() async throws {
        let wrote: [(String, (Manager, Manager) async throws -> Void)] = [
            ("the directory", { _, second in try await second.custodian.save("TOKEN", "two") }),
            // Global's list of names, its manifest and the directory are mgr-1's again.
            ("a manifest", { first, second in
                try await second.custodian.save("REPO_TOKEN", "two", in: CredVectors.repo)
                try await first.custodian.save("OTHER", "one")
            }),
            ("a row", { first, second in
                try await second.custodian.save("REPO_TOKEN", "two", in: CredVectors.repo)
                try await first.custodian.save("OTHER", "one", in: CredVectors.repo)
            }),
        ]
        for (what, write) in wrote {
            for (how, leave) in leaving {
                try setUpWithError()
                let (station, first, second) = try await pair()
                try await write(first, second)
                let before = try kids(station), sent = commits(station)
                let repo = try await first.custodian.content(scope: CredVectors.repo, reference: "REPO_TOKEN")
                let token = try station.hostValue("TOKEN")

                try await first.custodian.signAgain(before: "mgr-2", leaves: log.snapshot())
                XCTAssertEqual(commits(station), sent + 1, "\(what), \(how)")
                let between = try kids(station)
                XCTAssertTrue(between.isDisjoint(with: before))
                XCTAssertEqual(try station.hostValue("TOKEN"), token, "its grants went with it")

                try leave()
                let read = try await first.custodian.content(scope: CredVectors.repo, reference: "REPO_TOKEN")
                XCTAssertEqual(read, repo, "\(what), \(how)")
                XCTAssertEqual(try station.hostValue("TOKEN"), token)
                let calls = try await first.custodian.listChanged(signedAt: log.entries().count - 1, in: log)
                XCTAssertTrue(calls.indexKey)
                XCTAssertEqual(Set(calls.newKeys), [.global, CredVectors.repo])
                XCTAssertEqual(commits(station), sent + 2, "one commit")
                XCTAssertTrue(try kids(station).isDisjoint(with: between))
                XCTAssertEqual(try station.hostValue("TOKEN"), token)
                XCTAssertNil(try first.storage.keystore().behind)
            }
        }
    }

    /// Without that step nothing of it reads any more, and no key can change.
    func testWhatALeavingManagerSignedIsLostWithoutThatStep() async throws {
        for (_, leave) in leaving {
            try setUpWithError()
            let (station, first, second) = try await pair()
            try await second.custodian.save("TOKEN", "two")
            _ = try await first.custodian.overview()
            try leave()
            do { _ = try await first.custodian.listChanged(signedAt: log.entries().count - 1, in: log); XCTFail("followed") }
            catch RemoteCredentialError.takeoverRequired {}
            XCTAssertThrowsError(try station.hostValue("TOKEN"))
            // Its credentials can't be saved this way, and the next manager can still be removed.
            let sent = commits(station)
            try await first.custodian.signAgain(before: "mgr-2", leaves: log.snapshot())
            XCTAssertEqual(commits(station), sent)
        }
    }

    /// Nothing current is the leaving manager's, or this device can't sign it again: no commit goes before the entry.
    func testNothingIsSignedAgainWhenTheManagerSignedNothingCurrentOrTheKeysAreMissing() async throws {
        let (station, first, second) = try await pair()
        try await second.custodian.save("TOKEN", "two")
        try await first.custodian.save("TOKEN", "three")
        let sent = commits(station), state = station.locked { station.directory }
        try await first.custodian.signAgain(before: "mgr-2", leaves: log.snapshot())
        XCTAssertEqual(commits(station), sent)

        // A manager without the keys goes on too.
        try await second.custodian.signAgain(before: "mgr-1", leaves: log.snapshot())
        XCTAssertEqual(commits(station), sent + 1, "it holds them")
        try await manager("mgr-1", station).custodian.signAgain(before: "mgr-2", leaves: log.snapshot())
        XCTAssertEqual(commits(station), sent + 1)
        XCTAssertNotEqual(station.locked { station.directory }, state)
        let empty = CredMemoryStation(log: log)
        try await manager("mgr-1", empty).custodian.signAgain(before: "mgr-2", leaves: log.snapshot())
        XCTAssertEqual(commits(empty), 0)
    }

    /// Another manager's commit first: the state is read again. Only an owner who declines and a Station that can't be
    /// reached hold back the entry; whatever else fails, the manager can't stop its own removal.
    func testSigningAgainRepeatsAfterAConflictAndHoldsBackTheEntryOnlyForTheOwnerOrTheStation() async throws {
        let (station, first, second) = try await pair()
        try await second.custodian.save("TOKEN", "two")
        typealias Kept = (RemoteCredentialSigned?, [String: RemoteCredentialSigned], [String: [String: RemoteCredentialRowWire]])
        let old: Kept = station.locked { (station.directory, station.manifests, station.rows) }
        try await second.custodian.save("TOKEN", "three")
        let later: Kept = station.locked { (station.directory, station.manifests, station.rows) }
        station.locked {
            (station.directory, station.manifests, station.rows) = old
            station.beforeCommit = {
                (station.directory, station.manifests, station.rows) = later
                station.beforeCommit = nil
            }
        }
        let sent = commits(station)
        try await first.custodian.signAgain(before: "mgr-2", leaves: log.snapshot())
        XCTAssertEqual(commits(station), sent + 2)
        XCTAssertEqual(try station.hostValue("TOKEN"), "three")
        XCTAssertEqual(station.directoryStatement?.signer, "mgr-1")

        second.handed.sets = [try await keys(first)]
        try await second.custodian.save("TOKEN", "four")
        let held = station.locked { station.directory }
        first.signer.cancel = true
        do { try await first.custodian.signAgain(before: "mgr-2", leaves: log.snapshot()); XCTFail("the owner declined") }
        catch { XCTAssertEqual(error as? RemoteCredentialError, .cancelled) }
        first.signer.cancel = false

        for fault in [CredMemoryStation.Fault.tooLarge, .conflict] {
            station.locked { station.faults = [fault] }
            try await first.custodian.signAgain(before: "mgr-2", leaves: log.snapshot())
            XCTAssertEqual(station.locked { station.directory }, held)
        }
        // The other manager writes every time.
        var states: [Kept] = []
        for number in 0..<4 {
            try await second.custodian.save("TOKEN", "again \(number)")
            states.append(station.locked { (station.directory, station.manifests, station.rows) })
        }
        let start = states.removeFirst()
        station.locked {
            (station.directory, station.manifests, station.rows) = start
            station.beforeCommit = { (station.directory, station.manifests, station.rows) = states.removeFirst() }
        }
        try await first.custodian.signAgain(before: "mgr-2", leaves: log.snapshot())
        XCTAssertEqual(station.directoryStatement?.signer, "mgr-2")
        // Its row can't be read.
        station.locked {
            station.beforeCommit = nil
            station.rows = station.rows.mapValues { $0.mapValues { RemoteCredentialRowWire(row: $0.row, value: "broken", name: $0.name) } }
        }
        try await first.custodian.signAgain(before: "mgr-2", leaves: log.snapshot())
        XCTAssertEqual(station.directoryStatement?.signer, "mgr-2")

        let (offline, manager, other) = try await pair()
        try await other.custodian.save("TOKEN", "two")
        offline.locked { offline.faults = [.loseBeforeApply] }
        do { try await manager.custodian.signAgain(before: "mgr-2", leaves: log.snapshot()); XCTFail("the Station can't be reached") }
        catch { XCTAssertEqual(error as? RemoteCredentialStationError, .unavailable) }
        XCTAssertEqual(offline.directoryStatement?.signer, "mgr-2")
    }

    /// Every key changes in one commit when a manager leaves, and none does for a device that managed nothing.
    func testOnlyAManagerThatLeavesCallsForNewKeys() async throws {
        for (how, leave) in leaving {
            try setUpWithError()
            let (station, first, _) = try await pair()
            let before = try kids(station), sent = commits(station)
            try CredVectors.setRoles("viewer-1", ["control", "view"], in: log, now: now)
            var calls = try await first.custodian.listChanged(signedAt: log.entries().count - 1, in: log)
            try CredVectors.removeMember("viewer-1", from: log, now: now)
            calls = try await first.custodian.listChanged(signedAt: log.entries().count - 1, in: log)
            XCTAssertEqual(calls, CredKeyChanges(indexKey: false, newKeys: [], deleted: []))
            XCTAssertEqual(commits(station), sent)

            try leave()
            // Signed on another device, it is left to that one.
            do {
                try await first.custodian.listChanged(before: MembershipLog.verify(accountId: log.accountId(), genesisHash: genesis,
                    entries: Array(log.entries().dropLast()), now: now), after: log, routineOnly: true)
                XCTFail("changed with nobody asked")
            } catch RemoteCredentialError.refused {}
            XCTAssertEqual(commits(station), sent)

            calls = try await first.custodian.listChanged(signedAt: log.entries().count - 1, in: log)
            XCTAssertTrue(calls.indexKey, how)
            XCTAssertEqual(Set(calls.newKeys), [.global, CredVectors.repo])
            XCTAssertEqual(calls.deleted, [])
            XCTAssertEqual(commits(station), sent + 1)
            XCTAssertTrue(try kids(station).isDisjoint(with: before))
            XCTAssertEqual(try station.hostValue("TOKEN"), "one")
        }
    }

    // MARK: - Starting over

    private func assertLost(_ manager: Manager, _ message: String = "", line: UInt = #line) async throws {
        do {
            _ = try await RemoteCredentialStore(manager.custodian).items(.credential) { _ in "" }
            XCTFail("read \(message)", line: line)
        } catch RemoteCredentialError.takeoverRequired {}
    }

    /// Nothing is left and nothing is owed, and the next saves reach the host.
    private func assertSavesAgain(_ manager: Manager, _ station: CredMemoryStation, _ message: String = "", line: UInt = #line) async throws {
        let empty = try await manager.custodian.overview(), owed = try await manager.custodian.unfinished()
        XCTAssertEqual(empty.status, .ready, message, line: line)
        XCTAssertEqual(empty.scopes, [], message, line: line)
        XCTAssertEqual(empty.hosts.map(\.indexGranted), [true], message, line: line)
        XCTAssertFalse(owed, message, line: line)
        try await manager.custodian.save("TOKEN", "again")
        try await manager.custodian.save("DEPLOY_TOKEN", "again", in: .host("dev-1"))
        XCTAssertEqual(try station.hostValue("TOKEN"), "again", message, line: line)
        XCTAssertEqual(try station.hostValue("DEPLOY_TOKEN", in: .host("dev-1")), "again", message, line: line)
        let full = try await manager.custodian.overview()
        XCTAssertEqual(full.scopes.map(\.scope), [.global, .host("dev-1")], message, line: line)
        XCTAssertEqual(full.grantsDue, 0, message, line: line)
    }

    /// The directory, one manifest or one row is the manager's that left: no device can open or sign the credentials
    /// again, also one that read them before.
    func testWhatAManagerThatLeftSignedIsStartedOver() async throws {
        let wrote: [(String, (Manager, Manager) async throws -> Void)] = [
            ("the directory", { first, second in
                try await second.custodian.save("TOKEN", "two")
                _ = try await first.custodian.overview()
            }),
            ("a manifest", { first, second in
                try await second.custodian.save("REPO_TOKEN", "two", in: CredVectors.repo)
                try await first.custodian.save("OTHER", "one")
            }),
            ("a row", { first, second in
                try await second.custodian.save("REPO_TOKEN", "two", in: CredVectors.repo)
                try await first.custodian.save("OTHER", "one", in: CredVectors.repo)
            }),
        ]
        for (what, write) in wrote {
            for (how, leave) in leaving {
                try setUpWithError()
                let (station, first, second) = try await pair()
                try await write(first, second)
                let read = try XCTUnwrap(station.directoryStatement).counter, before = try kids(station)
                try leave()
                try await assertLost(first, "\(what), \(how)")

                let asked = first.signer.summaries.count, changed = first.handed.changed
                try await first.custodian.startOver()
                XCTAssertEqual(first.signer.summaries.dropFirst(asked).map(\.text), [
                    "Delete the saved credentials and start over with new keys.",
                    "Grant access to Atem credentials. Grants dev-1: the credential index."])
                let directory = try XCTUnwrap(station.directoryStatement)
                XCTAssertEqual(directory.counter, read + 1 << 32)
                XCTAssertEqual(directory.entries, [])
                XCTAssertFalse(before.contains(directory.indexKid))
                XCTAssertEqual(first.handed.changed, changed + 1, "another manager gets the new keys")
                try await assertSavesAgain(first, station, "\(what), \(how)")
            }
        }
    }

    /// This device's keystore is gone and no other manager is there: also when an answer is lost, before the commit
    /// lands or after.
    func testADirectoryWhoseKeysNobodyHasIsStartedOver() async throws {
        for fault in [nil, CredMemoryStation.Fault.applyThenLose, .loseBeforeApply] {
            (log, genesis, now) = try CredVectors.list()
            let station = try await certified()
            try await manager("mgr-1", station).custodian.save("TOKEN", "one")
            let fresh = manager("mgr-1", station), sent = commits(station)
            try await assertLost(fresh)
            guard let fault else {
                try await fresh.custodian.startOver()
                XCTAssertEqual(commits(station), sent + 1)
                XCTAssertEqual(station.directoryStatement?.counter, 1 + 1 << 32)
                try await assertSavesAgain(fresh, station)
                continue
            }
            station.locked { station.faults = [fault] }
            do { try await fresh.custodian.startOver(); XCTFail("the answer was lost") }
            catch { XCTAssertEqual(error as? RemoteCredentialStationError, .unavailable) }
            let owed = try await fresh.custodian.unfinished()
            XCTAssertTrue(owed, "the hosts' keys")
            XCTAssertEqual(fresh.signer.signed, 1)
            try await fresh.custodian.finish()
            XCTAssertEqual(fresh.signer.signed, 2, "the directory once, then the host's key")
            let bodies = station.locked { station.commitBodies.dropFirst(sent) }
            XCTAssertEqual(bodies.count, fault == .loseBeforeApply ? 2 : 1)
            XCTAssertEqual(Set(bodies).count, 1, "the same bytes")
            XCTAssertEqual(station.directoryStatement?.counter, 1 + 1 << 32)
            try await assertSavesAgain(fresh, station, "\(fault)")
        }
    }

    func testCredentialsThatCanStillBeOpenedAreNotStartedOver() async throws {
        func assertStale(_ manager: Manager, line: UInt = #line) async throws {
            do { try await manager.custodian.startOver(); XCTFail("started over", line: line) }
            catch RemoteCredentialStoreError.stale {}
        }
        let station = try await certified()
        let first = manager("mgr-1", station)
        try await assertStale(first)
        try await first.custodian.save("TOKEN", "one")
        try await assertStale(first)
        // mgr-1 can still hand the keys over.
        do { try await manager("mgr-2", station).custodian.startOver(); XCTFail("started over") }
        catch RemoteCredentialError.waitingForKeys(let signer) { XCTAssertEqual(signer, "mgr-1") }
        XCTAssertEqual(commits(station), 1)
        XCTAssertEqual(first.signer.summaries.count, 1)
    }

    /// The owner declines, or another manager started over first: nothing of this device's lands.
    func testStartingOverThatIsDeclinedOrComesSecondChangesNothing() async throws {
        try CredVectors.addManager("mgr-3", secret: Self.thirdManagerSecret, to: log, now: now)
        let (station, first, second) = try await pair()
        try await second.custodian.save("TOKEN", "two")
        try CredVectors.removeMember("mgr-2", from: log, now: now)
        let lost = station.locked { station.directory }, sent = commits(station)
        first.signer.cancel = true
        do { try await RemoteCredentialStore(first.custodian).startOver(); XCTFail("the owner declined") } catch is CancellationError {}
        first.signer.cancel = false
        XCTAssertEqual(commits(station), sent)

        let third = manager("mgr-3", station)
        try await third.custodian.startOver()
        let theirs = station.locked { station.directory }
        station.locked {
            station.directory = lost
            station.beforeCommit = { station.directory = theirs }
        }
        do { try await first.custodian.startOver(); XCTFail("wrote over it") } catch RemoteCredentialStoreError.stale {}
        XCTAssertEqual(station.locked { station.directory }, theirs)
        XCTAssertNil(try first.storage.keystore().pending)
        first.handed.sets = [try await keys(third)]
        station.locked { station.beforeCommit = nil }
        try await first.custodian.finish()
        try await assertSavesAgain(first, station)
    }

    // MARK: - Taking a handed set

    private func key(_ kid: String, _ byte: UInt8) -> RemoteCredentialKey { RemoteCredentialKey(kid: kid, key: Data(repeating: byte, count: 32)) }

    /// A keystore that holds the index key and Global's, with floors, a grant and a pending commit, and the
    /// directory another manager signed over Global and the vectors' repo.
    private func heldKeystore() throws -> (keystore: RemoteCredentialKeystore, directory: CredDirectory, global: String, repo: String) {
        let index = key("0a0a0a0a", 1)
        let global = try credScopeHmac(indexKey: index.key, scope: .global)
        let repo = try credScopeHmac(indexKey: index.key, scope: CredVectors.repo)
        let hash = String(repeating: "ab", count: 32)
        var keystore = RemoteCredentialKeystore(account: CredVectors.account, genesis: genesis, signer: "mgr-1")
        keystore.index = index
        keystore.scopes[global] = RemoteCredentialScopeRecord(.global, key: key("0b0b0b0b", 2))
        keystore.usedKids = ["0a0a0a0a", "0b0b0b0b"]
        keystore.directory = RemoteCredentialFloorRecord(counter: 5, hash: hash)
        keystore.manifests[global] = RemoteCredentialFloorRecord(counter: 4, hash: hash)
        keystore.grants = [RemoteCredentialIssuedGrant(device: "dev-1", devicePub: Data(repeating: 7, count: 32), type: "index",
            scope: nil, kid: "0a0a0a0a", dirCounter: 1)]
        keystore.pending = RemoteCredentialPendingCommit(base: hash, body: Data("{}".utf8),
            directory: RemoteCredentialFloorRecord(counter: 6, hash: hash), manifests: [:], index: index,
            scopes: keystore.scopes, grants: [])
        let directory = CredDirectory(account: CredVectors.account, signer: "mgr-2", counter: 5, indexKid: "0a0a0a0a", entries: [
            CredDirectoryPin(scopeHmac: global, manifestCounter: 4, manifestHash: hash, kid: "0b0b0b0b"),
            CredDirectoryPin(scopeHmac: repo, manifestCounter: 5, manifestHash: hash, kid: "0c0c0c0c")])
        return (keystore, directory, global, repo)
    }

    private func set(index: RemoteCredentialKey, global: RemoteCredentialKey, repo: RemoteCredentialKey,
        used: [String] = []) -> RemoteCredentialKeySet {
        RemoteCredentialKeySet(index: index, scopes: [RemoteCredentialScopeRecord(.global, key: global),
            RemoteCredentialScopeRecord(CredVectors.repo, key: repo)], usedKids: used)
    }

    func testTakingASetAddsTheMissingKeyAndNeverReplacesAHeldOneOrTouchesFloorsOrAPendingCommit() throws {
        let held = try heldKeystore()
        var keystore = held.keystore
        // Global under the kid this device holds, with other bytes; the repo's key, which it lacks.
        let handed = set(index: key("0a0a0a0a", 1), global: key("0b0b0b0b", 9), repo: key("0c0c0c0c", 3),
            used: ["0d0d0d0d", "0b0b0b0b"])
        XCTAssertTrue(keystore.adopt(handed, directory: held.directory))
        XCTAssertEqual(keystore.index, key("0a0a0a0a", 1))
        XCTAssertEqual(keystore.scopes[held.global], RemoteCredentialScopeRecord(.global, key: key("0b0b0b0b", 2)), "the held key stays")
        XCTAssertEqual(keystore.scopes[held.repo], RemoteCredentialScopeRecord(CredVectors.repo, key: key("0c0c0c0c", 3)))
        XCTAssertEqual(keystore.scopes.count, 2)
        XCTAssertEqual(keystore.usedKids, ["0a0a0a0a", "0b0b0b0b", "0d0d0d0d", "0c0c0c0c"], "merged, each once")
        XCTAssertEqual(keystore.directory, held.keystore.directory)
        XCTAssertEqual(keystore.manifests, held.keystore.manifests)
        XCTAssertEqual(keystore.grants, held.keystore.grants)
        XCTAssertEqual(keystore.pending, held.keystore.pending)
        // Nothing more to take from it.
        let once = keystore
        XCTAssertFalse(keystore.adopt(handed, directory: held.directory))
        XCTAssertEqual(keystore, once)

        // An index key under the held kid with other bytes: the held one stays, and its scopes aren't this directory's.
        var kept = held.keystore
        XCTAssertFalse(kept.adopt(set(index: key("0a0a0a0a", 8), global: key("0b0b0b0b", 2), repo: key("0c0c0c0c", 3)),
            directory: held.directory))
        XCTAssertEqual(kept, held.keystore)

        // A device that holds nothing takes the index key and every key the directory names.
        var empty = RemoteCredentialKeystore(account: CredVectors.account, genesis: genesis, signer: "mgr-1")
        XCTAssertTrue(empty.adopt(handed, directory: held.directory))
        XCTAssertEqual(empty.index, key("0a0a0a0a", 1))
        XCTAssertEqual(empty.scopes[held.global]?.key, key("0b0b0b0b", 9))
        XCTAssertEqual(empty.scopes[held.repo]?.key, key("0c0c0c0c", 3))
        XCTAssertEqual(empty.usedKids, ["0d0d0d0d", "0b0b0b0b", "0a0a0a0a", "0c0c0c0c"])
        XCTAssertNil(empty.directory)
        XCTAssertNoThrow(try empty.checked(account: CredVectors.account, genesis: genesis, signer: "mgr-1"))
    }

    func testASetWhoseKidsArentTheDirectorysOrOfAnotherShapeIsIgnored() throws {
        let held = try heldKeystore()
        let index = key("0a0a0a0a", 1), global = key("0b0b0b0b", 2), repo = key("0c0c0c0c", 3)
        func untouched(_ handed: RemoteCredentialKeySet, _ why: String) {
            var keystore = held.keystore
            XCTAssertFalse(keystore.adopt(handed, directory: held.directory), why)
            XCTAssertEqual(keystore, held.keystore, why)
        }
        untouched(set(index: key("0f0f0f0f", 1), global: global, repo: repo, used: ["0d0d0d0d"]), "another index kid")
        untouched(set(index: index, global: global, repo: RemoteCredentialKey(kid: "0c0c0c0c", key: Data(repeating: 3, count: 31))),
            "a key of 31 bytes")
        untouched(set(index: index, global: global, repo: key("0C0C0C0C", 3)), "a kid that isn't lowercase hex")
        untouched(set(index: index, global: global, repo: repo, used: ["not-a-kid"]), "a used kid that isn't one")
        untouched(RemoteCredentialKeySet(index: index, scopes: [RemoteCredentialScopeRecord(CredVectors.repo, key: repo),
            RemoteCredentialScopeRecord(CredVectors.repo, key: repo)], usedKids: []), "a scope twice")
        untouched(RemoteCredentialKeySet(index: index, scopes: [RemoteCredentialScopeRecord(.project("not-a-uuid"), key: repo)],
            usedKids: []), "a scope outside the core's rule")

        // The repo's key under a kid the directory doesn't pin isn't taken; the set's used kids still merge.
        var keystore = held.keystore
        XCTAssertFalse(keystore.adopt(set(index: index, global: global, repo: key("0e0e0e0e", 3), used: ["0e0e0e0e"]),
            directory: held.directory))
        XCTAssertEqual(keystore.scopes, held.keystore.scopes)
        XCTAssertEqual(keystore.usedKids, ["0a0a0a0a", "0b0b0b0b", "0e0e0e0e"])
    }

    func testAKeySetsDigestCoversItsKidsAndScopesAndNeverKeyBytes() throws {
        let index = key("0a0a0a0a", 1), global = key("0b0b0b0b", 2), repo = key("0c0c0c0c", 3)
        let one = set(index: index, global: global, repo: repo, used: ["0a0a0a0a"])
        XCTAssertEqual(one.digest.count, 64)
        // The same kids and scopes: other key bytes, another order, other used kids.
        XCTAssertEqual(set(index: key("0a0a0a0a", 7), global: key("0b0b0b0b", 8), repo: key("0c0c0c0c", 9)).digest, one.digest)
        XCTAssertEqual(RemoteCredentialKeySet(index: index, scopes: [RemoteCredentialScopeRecord(CredVectors.repo, key: repo),
            RemoteCredentialScopeRecord(.global, key: global)], usedKids: ["0d0d0d0d"]).digest, one.digest)
        // Another index kid, a replaced key, a scope more or less, another scope under the same kid.
        let others = [set(index: key("0f0f0f0f", 1), global: global, repo: repo),
            set(index: index, global: key("0e0e0e0e", 2), repo: repo),
            RemoteCredentialKeySet(index: index, scopes: [RemoteCredentialScopeRecord(.global, key: global)], usedKids: []),
            RemoteCredentialKeySet(index: index, scopes: [RemoteCredentialScopeRecord(.global, key: global),
                RemoteCredentialScopeRecord(.host("dev-1"), key: repo)], usedKids: [])]
        XCTAssertEqual(Set(others.map(\.digest) + [one.digest]).count, 5)
    }
}
