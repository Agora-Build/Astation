import AtemClient
import CryptoKit
import Foundation
import XCTest
@testable import AstationRemote

private let groupID = "8b4c0d1e-4e8a-4a75-9a3a-5d0a5c1e2f3b"
private let repo = "github.com/agora-build/astation"

/// A manager phone that keeps the account's credentials, on a list with two hosts and a group of both. The Station
/// keeps the list, the group's repos document and the credentials.
@MainActor
private final class FollowFixture {
    let phones: RotatingPhoneFixture
    let credentials: CredMemoryStation
    let check = CredOwnerCheck()
    /// The sealed repos documents by digest.
    let documents = ReposDocuments()
    let reposHash: String
    /// The hosts the app was told were paired without their credentials.
    var pairedWithout: [String] = []
    var clock: HostClock
    /// The owner's confirmations of the list changes.
    var confirmations = 0

    init() throws {
        let f = try RotatingPhoneFixture()
        phones = f
        clock = f.list.now
        for host in ["host-b", "host-c"] {
            try f.list.append(["action": "add_host", "host": ["host_id": host, "host_trust_gen": 1,
                "host_key": ["alg": "ed25519", "pub": RemoteRecoveryKit.base64URL(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)]]])
        }
        let built = try groupReposBuild(groupId: groupID, labels: [repo])
        reposHash = built.reposHash
        documents.keep(try groupReposSeal(kid: f.key.kid, accountKey: f.key.k, document: built.document), as: built.reposHash)
        let group = GroupInfo(id: groupID, name: "Site", address: "site", hosts: ["host-b", "host-c"], messaging: false,
            reposHash: built.reposHash)
        try f.list.append(XCTUnwrap(JSONSerialization.jsonObject(with: Data(groupSetAction(group: group,
            signedAt: f.list.now.wallMs).utf8)) as? [String: Any]))
        f.station.entries = f.list.log.entries()
        credentials = CredMemoryStation(log: f.list.log)
        documents.install()
    }

    func close() {
        documents.remove()
        phones.close()
    }

    func phone() async throws -> RemotePhoneEnrollment {
        let phone = RemotePhoneEnrollment(issuer: "https://auth.dev.agora.build", owner: "account-a", station: phones.origin,
            transport: phones.http, identity: phones.identity, read: { [self] in phones.checkpoint },
            write: { [self] in phones.checkpoint = $0 }, now: { [self] in clock })
        _ = try await phone.activateManager(current: { true }) { _ in true }
        phone.useCredentials(current: { true }, confirm: { [check] in check.ask($0) },
            pairedWithout: { [weak self] in self?.pairedWithout.append($0) })
        _ = try phone.credentials(station: credentials, repos: documents.client())
        return phone
    }

    /// The phone hands new credential keys to manager-a in the background: that has ended.
    func settle() async throws { try await phones.settle() }

    /// A credential in every scope the hosts and the group hold a key of; the directory's keys then, by scope.
    @discardableResult
    func fill(_ phone: RemotePhoneEnrollment) async throws -> [String: String] {
        let custodian = try phone.credentials()
        try await custodian.save("GLOBAL_TOKEN", "test-value")
        try await custodian.save("GROUP_TOKEN", "test-value", in: .group(groupID))
        try await custodian.save("REPO_TOKEN", "test-value", in: .repo(repo))
        XCTAssertEqual(keys.count, 3)
        try await settle()
        return keys
    }

    var keys: [String: String] {
        Dictionary(uniqueKeysWithValues: (credentials.directoryStatement?.entries ?? []).map { ($0.scopeHmac, $0.kid) })
    }

    func remove(_ host: String, from phone: RemotePhoneEnrollment) async throws -> RemotePhoneCredentialFollow {
        let follow = RemotePhoneCredentialFollow(current: { true }), log = try phones.station.log()
        try await phone.removeHost(genesis: log.genesisHash(), head: log.head().hash, host: host, generation: 1,
            current: { true }, credentials: follow, confirm: { self.confirmations += 1; return true })
        return follow
    }

    /// manager-a's own client, with the keys the phone would hand it.
    func otherManager(_ phone: RemotePhoneEnrollment) async throws -> RemoteCredentialCustodian {
        let held = await (try phone.credentials()).handing(), log = phones.list.log, now = phones.list.now
        let keys = try XCTUnwrap(held).keys
        let signer = CredTestSigner(secret: phones.list.manager.key.rawRepresentation, keyID: "key-a")
        return RemoteCredentialCustodian(account: log.accountId(), genesis: log.genesisHash(), signer: "manager-a", keyID: "key-a",
            station: credentials, storage: CredMemoryStorage(), membership: { log },
            listView: { CredListView(hosts: RemoteCredentialHostCheck.hosts($0), groups: []) }, signing: signer, clock: { now },
            handedKeys: { _ in [keys] })
    }

    /// Removes manager-a, or takes its `manage`.
    func leave(_ demoted: Bool, _ phone: RemotePhoneEnrollment) async throws -> RemotePhoneCredentialFollow {
        let follow = RemotePhoneCredentialFollow(current: { true })
        let row = try XCTUnwrap(phone.trustedDevices()?.first { $0.device == "manager-a" })
        if demoted {
            try await phone.changeDeviceRole(on: row, control: true, current: { true }, credentials: follow) {
                self.confirmations += 1
                return true
            }
        } else {
            try await phone.removeTrustedDevice(genesis: row.genesis, head: row.head, device: row.device, current: { true },
                credentials: follow) { self.confirmations += 1; return true }
        }
        return follow
    }

    var commits: Int { credentials.locked { credentials.commitBodies.count } }
}

private final class ReposDocuments: @unchecked Sendable {
    private let host = "credential-follow-repos.station.invalid"
    private let lock = NSLock()
    private var copies: [String: Data] = [:]

    func copy(_ hash: String) -> String? { lock.withLock { copies[hash] }.map { String(decoding: $0, as: UTF8.self) } }
    func keep(_ text: String?, as hash: String) { lock.withLock { copies[hash] = text.map { Data($0.utf8) } } }

    func install() {
        RecoveryHTTPStub.install(host: host) { [self] request in
            let hash = request.url!.lastPathComponent
            if request.httpMethod == "PUT" {
                keep(String(decoding: bodyData(request), as: UTF8.self), as: hash)
                return (204, Data())
            }
            return copy(hash).map { (200, Data($0.utf8)) } ?? (404, Data())
        }
    }

    func remove() { RecoveryHTTPStub.remove(host: host) }

    func client() throws -> RemoteGroupReposHTTP {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecoveryHTTPStub.self]
        return try RemoteGroupReposHTTP(relayURL: "https://" + host, configuration: config, accessToken: { "test-account-token" })
    }
}

@MainActor
final class RemotePhoneCredentialFollowTests: XCTestCase {
    /// The removal's one confirmation covers the new key of every scope the host held: global, its group and the
    /// group's repo.
    func testARemovedHostsKeysChangeUnderTheRemovalsConfirmation() async throws {
        let f = try FollowFixture()
        defer { f.close() }
        let phone = try await f.phone(), before = try await f.fill(phone), asked = f.check.shown.count

        let follow = try await f.remove("host-b", from: phone)
        XCTAssertNil(try phone.localMembership().host(hostId: "host-b"))
        XCTAssertEqual(f.confirmations, 1)
        XCTAssertEqual(f.check.shown.count, asked, "no second prompt")
        XCTAssertFalse(follow.missed)
        XCTAssertNoThrow(try follow.check("The device list was changed."))
        // A new index key names every scope anew.
        XCTAssertEqual(f.keys.count, before.count)
        XCTAssertTrue(Set(f.keys.keys).isDisjoint(with: before.keys))
        XCTAssertTrue(Set(f.keys.values).isDisjoint(with: before.values))
        XCTAssertEqual(f.credentials.directoryStatement?.signer, f.phones.phoneID)

        // The answer was the removal's: a save of the Credentials page asks for its own.
        try await phone.credentials().save("ANOTHER_TOKEN", "test-value")
        XCTAssertEqual(f.check.shown.count, asked + 1)
        try await f.settle()
    }

    /// manager-a wrote the credentials last. Under the one confirmation of its removal, or of its demotion, the phone
    /// signs them again before the entry, and gives them new keys after it.
    func testALeavingManagersCredentialsAreSignedAgainAndGetNewKeys() async throws {
        for demoted in [false, true] {
            let f = try FollowFixture()
            defer { f.close() }
            let phone = try await f.phone()
            try await f.fill(phone)
            try await f.otherManager(phone).save("GLOBAL_TOKEN", "by manager-a")
            XCTAssertEqual(f.credentials.directoryStatement?.signer, "manager-a")
            let asked = f.check.shown.count, sent = f.commits
            var between: (signer: String?, keys: [String: String])?
            f.phones.station.beforeAppend = { DispatchQueue.main.sync { MainActor.assumeIsolated {
                between = (f.credentials.directoryStatement?.signer, f.keys)
            } } }

            let follow = try await f.leave(demoted, phone)
            let member = try XCTUnwrap(phone.localMembership().member(deviceId: "manager-a"))
            XCTAssertTrue(demoted ? member.roles == ["control", "view"] : member.status == .removed)
            XCTAssertEqual(between?.signer, f.phones.phoneID, "signed again before the entry")
            XCTAssertEqual(f.confirmations, 1)
            XCTAssertEqual(f.check.shown.count, asked, "no second prompt")
            XCTAssertFalse(follow.missed)
            XCTAssertEqual(f.commits, sent + 2)
            XCTAssertTrue(Set(f.keys.values).isDisjoint(with: try XCTUnwrap(between).keys.values))
            let read = try await phone.credentials().content(scope: .global, reference: "GLOBAL_TOKEN")
            XCTAssertEqual(read, .value(value: "by manager-a", sessions: []))
            try await f.settle()
        }
    }

    /// manager-a signed none of it: only the change after its entry is made.
    func testAManagerThatSignedNoCredentialsLeavesWithOneChange() async throws {
        let f = try FollowFixture()
        defer { f.close() }
        let phone = try await f.phone(), before = try await f.fill(phone), sent = f.commits
        let follow = try await f.leave(false, phone)
        XCTAssertFalse(follow.missed)
        XCTAssertEqual(f.commits, sent + 1)
        XCTAssertTrue(Set(f.keys.values).isDisjoint(with: before.values))
        try await f.settle()
    }

    /// The manager stays while the Station can't be reached. A confirmation that ran out while the credentials were
    /// signed again is asked for again before the entry.
    func testAManagerStaysOnlyWhileTheStationCannotBeReached() async throws {
        let f = try FollowFixture()
        defer { f.close() }
        let phone = try await f.phone()
        try await f.fill(phone)
        try await f.otherManager(phone).save("GLOBAL_TOKEN", "by manager-a")
        let appended = f.phones.station.appended.count
        f.credentials.locked { f.credentials.faults = [.loseBeforeApply] }
        do {
            _ = try await f.leave(false, phone)
            XCTFail("removed")
        } catch { XCTAssertEqual(error as? RemoteCredentialStationError, .unavailable) }
        XCTAssertEqual(f.phones.station.appended.count, appended)
        XCTAssertEqual(try phone.localMembership().member(deviceId: "manager-a")?.status, .active)

        f.credentials.locked { f.credentials.beforeCommit = {
            f.credentials.beforeCommit = nil
            DispatchQueue.main.sync { MainActor.assumeIsolated {
                f.clock = HostClock(wallMs: f.clock.wallMs + 26_000, monoMs: f.clock.monoMs + 26_000, bootId: f.clock.bootId)
            } }
        } }
        let follow = try await f.leave(false, phone)
        XCTAssertFalse(follow.missed)
        XCTAssertEqual(f.confirmations, 3)
        XCTAssertEqual(try phone.localMembership().member(deviceId: "manager-a")?.status, .removed)
        try await f.settle()
    }

    /// What can't be signed again never holds back the removal; the page says the credentials weren't changed.
    func testAManagerIsRemovedWhenItsCredentialsCannotBeSignedAgain() async throws {
        let f = try FollowFixture()
        defer { f.close() }
        let phone = try await f.phone()
        try await f.fill(phone)
        try await f.otherManager(phone).save("GLOBAL_TOKEN", "by manager-a")
        f.credentials.locked { f.credentials.faults = [.tooLarge] }
        let follow = try await f.leave(false, phone)
        XCTAssertEqual(try phone.localMembership().member(deviceId: "manager-a")?.status, .removed)
        XCTAssertEqual(f.confirmations, 1)
        XCTAssertTrue(follow.missed)
        try await f.settle()
    }

    /// The credentials of a manager that left can't be read or signed again. One device check starts them over, and
    /// covers the hosts' new keys.
    func testCredentialsOfAManagerThatLeftAreStartedOverUnderOneDeviceCheck() async throws {
        let f = try FollowFixture()
        defer { f.close() }
        let phone = try await f.phone()
        try await f.fill(phone)
        let host = try PhoneHostPairing(identity: f.phones.identity, list: f.phones.list)
        var paired: (certificate: RemoteCredentialCertificate, confirmed: HostClock)?
        _ = try await host.pair { paired = ($1, $2) }
        let (certificate, confirmed) = try XCTUnwrap(paired)
        f.phones.station.entries = f.phones.list.log.entries()
        _ = try await phone.currentMembership(current: { true })
        await phone.hostVerified("host-a", certificate, confirmed: confirmed, account: "account-a",
            genesis: f.phones.list.log.genesisHash()).value
        // They can be opened: nothing is deleted.
        let sent = f.commits, asked = f.check.shown.count
        do { try await phone.startCredentialsOver(current: { true }); XCTFail("started over") }
        catch { XCTAssertEqual(RemotePhoneCredentialPage.failure(error).code, "stale") }

        try await f.otherManager(phone).save("GLOBAL_TOKEN", "by manager-a")
        f.credentials.locked { f.credentials.faults = [.tooLarge] }
        _ = try await f.leave(false, phone)
        func items() async throws -> NSArray? {
            try await phone.withCredentials(current: { true }) { try await RemotePhoneCredentialPage.items("credential", in: $0) }["items"] as? NSArray
        }
        do {
            _ = try await items()
            XCTFail("read")
        } catch { XCTAssertEqual(RemotePhoneCredentialPage.failure(error).code, "credentials_lost") }

        f.check.allow = false
        do { try await phone.startCredentialsOver(current: { true }); XCTFail("the owner declined") }
        catch { XCTAssertEqual(RemotePhoneCredentialPage.failure(error).message, "Authentication was cancelled. Nothing was changed.") }
        XCTAssertEqual(f.commits, sent + 2, "manager-a's save, and the one refused as too large")
        f.check.allow = true
        try await phone.startCredentialsOver(current: { true })
        XCTAssertEqual(Array(f.check.shown.dropFirst(asked)),
            Array(repeating: "Delete the saved credentials and start over with new keys.", count: 2))
        XCTAssertEqual(f.keys, [:])
        let empty = try await items()
        XCTAssertEqual(empty, [])
        let index = try XCTUnwrap(f.credentials.directoryStatement).indexKid
        XCTAssertTrue(f.credentials.locked { f.credentials.grants.contains { $0.grant.deviceId == "host-a" && $0.grant.kid == index } })
        try await phone.credentials().save("GLOBAL_TOKEN", "again")
        let read = try await phone.credentials().content(scope: .global, reference: "GLOBAL_TOKEN")
        XCTAssertEqual(read, .value(value: "again", sessions: []))
        try await f.settle()
    }

    /// A read of the credentials that waits for the list's turn, which the removal has, gives way to the removal.
    func testAReadThatWaitsForTheListGivesWayToTheRemoval() async throws {
        let f = try FollowFixture()
        defer { f.close() }
        let phone = try await f.phone()
        try await f.fill(phone)
        try await f.otherManager(phone).save("GLOBAL_TOKEN", "by manager-a")
        let row = try XCTUnwrap(phone.trustedDevices()?.first { $0.device == "manager-a" }), start = ContinuousClock.now
        var read: Task<Void, Error>?
        try await phone.removeTrustedDevice(genesis: row.genesis, head: row.head, device: row.device, current: { true }) {
            read = Task { _ = try await phone.credentials().overview() }
            try? await Task.sleep(for: .milliseconds(200))
            return true
        }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(10))
        do {
            try await read?.value
            XCTFail("read")
        } catch { XCTAssertEqual(error as? RemoteRecoveryError, .busy) }
        try await f.settle()
    }

    /// A device that managed nothing held no credential key: its removal changes none, and says nothing about them.
    func testARemovedDeviceThatManagedNothingLeavesTheCredentialsAlone() async throws {
        let f = try FollowFixture()
        defer { f.close() }
        let before = try await f.fill(f.phone())
        try f.phones.list.append(["action": "add", "member": ["device_id": "tablet", "kind": "native", "roles": ["control", "view"],
            "auth_key": ["alg": "p256", "pub": RemoteRecoveryKit.base64URL(HandoffManagerKeys().raw)],
            "enc_key": ["alg": "x25519",
                        "pub": RemoteRecoveryKit.base64URL(Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation)]]])
        f.phones.station.entries = f.phones.list.log.entries()
        // The credentials couldn't change now.
        f.documents.keep(nil, as: f.reposHash)
        let phone = try await f.phone(), follow = RemotePhoneCredentialFollow(current: { true }), log = try f.phones.station.log()
        try await phone.removeTrustedDevice(genesis: log.genesisHash(), head: log.head().hash, device: "tablet", current: { true },
            credentials: follow) { true }
        XCTAssertFalse(follow.missed)
        XCTAssertEqual(f.keys, before)
        try await f.settle()
    }

    /// Once the removal's confirmation is over, the owner is asked once more with what changes. Declined, the removal
    /// stands, the keys don't change, and the page says so.
    func testALapsedConfirmationAsksOnceMoreWithTheChange() async throws {
        let f = try FollowFixture()
        defer { f.close() }
        let phone = try await f.phone(), before = try await f.fill(phone)
        var asked = f.check.shown.count
        func lapse() { f.clock = HostClock(wallMs: f.clock.wallMs + 26_000, monoMs: f.clock.monoMs + 26_000, bootId: f.clock.bootId) }

        f.phones.station.beforeAppend = { DispatchQueue.main.sync { MainActor.assumeIsolated { lapse() } } }
        f.check.allow = false
        let declined = try await f.remove("host-b", from: phone)
        XCTAssertNil(try phone.localMembership().host(hostId: "host-b"))
        XCTAssertEqual(f.confirmations, 1)
        XCTAssertEqual(f.check.shown.count, asked + 1)
        XCTAssertTrue(declined.missed)
        XCTAssertEqual(f.keys, before)
        XCTAssertThrowsError(try declined.check("The device list was changed.")) {
            XCTAssertEqual($0.localizedDescription, "The device list was changed. The credentials weren’t changed. Open Credentials to finish.")
        }

        asked = f.check.shown.count
        f.phones.station.beforeAppend = { DispatchQueue.main.sync { MainActor.assumeIsolated { lapse() } } }
        f.check.allow = true
        let followed = try await f.remove("host-c", from: phone)
        XCTAssertFalse(followed.missed)
        XCTAssertEqual(f.confirmations, 2)
        XCTAssertEqual(f.check.shown.count, asked + 1)
        XCTAssertNotEqual(f.keys, before)
        try await f.settle()
    }

    /// The owner declined the new keys. The Credentials page's Update makes them.
    func testTheCredentialsPageFinishesAMissedChange() async throws {
        let f = try FollowFixture()
        defer { f.close() }
        let phone = try await f.phone(), before = try await f.fill(phone)
        f.phones.station.beforeAppend = { [f] in DispatchQueue.main.sync { MainActor.assumeIsolated {
            f.clock = HostClock(wallMs: f.clock.wallMs + 26_000, monoMs: f.clock.monoMs + 26_000, bootId: f.clock.bootId)
        } } }
        f.check.allow = false
        let declined = try await f.remove("host-b", from: phone)
        XCTAssertTrue(declined.missed)
        let store = RemoteCredentialStore(try phone.credentials())
        var open = try await store.unfinished()
        XCTAssertTrue(open)

        f.check.allow = true
        try await phone.withCredentials(current: { true }) { _ = try await $0.finish() }
        for (scope, kid) in before { XCTAssertNotEqual(f.keys[scope], kid) }
        open = try await store.unfinished()
        XCTAssertFalse(open)
        try await f.settle()
    }

    /// A group's document the Station lost never counts as no repos: no key changes, and the removal stands.
    func testAReposDocumentThatCannotBeReadChangesNoKey() async throws {
        let f = try FollowFixture()
        defer { f.close() }
        let before = try await f.fill(f.phone())
        f.documents.keep(nil, as: f.reposHash)

        // Nothing opened before is left after a relaunch.
        let phone = try await f.phone()
        let follow = try await f.remove("host-b", from: phone)
        XCTAssertNil(try phone.localMembership().host(hostId: "host-b"))
        XCTAssertTrue(follow.missed)
        XCTAssertEqual(f.keys, before)
        try await f.settle()
    }

    /// The removal landed but its answer was lost. Retried, the host is gone and nothing is signed again; its keys
    /// still change, once the owner confirms them.
    func testTheCredentialsFollowARemovalWhoseAnswerWasLost() async throws {
        let f = try FollowFixture()
        defer { f.close() }
        let phone = try await f.phone(), before = try await f.fill(phone), asked = f.check.shown.count
        f.phones.station.loseAppendReply = true
        do {
            _ = try await f.remove("host-b", from: phone)
            XCTFail("the answer was lost")
        } catch {}
        XCTAssertEqual(f.keys, before)

        let follow = RemotePhoneCredentialFollow(current: { true })
        let removed = try await phone.revokeHost("host-b", generation: 1, current: { true }, credentials: follow, confirm: {
            XCTFail("the entry is signed")
            return false
        })
        XCTAssertTrue(removed)
        XCTAssertFalse(follow.missed)
        XCTAssertEqual(f.check.shown.count, asked + 1)
        for (scope, kid) in before { XCTAssertNotEqual(f.keys[scope], kid) }

        // It is followed once.
        _ = try await phone.revokeHost("host-b", generation: 1, current: { true },
            credentials: RemotePhoneCredentialFollow(current: { true }), confirm: { false })
        XCTAssertEqual(f.check.shown.count, asked + 1)
        try await f.settle()
    }

    /// The account key changes while the credentials wait: they take their turn after it.
    func testTheCredentialsWaitForAnotherChangeOfTheList() async throws {
        let f = try FollowFixture()
        defer { f.close() }
        let phone = try await f.phone()
        try await f.fill(phone)
        let started = expectation(description: "the rotation began")
        let rotation = Task {
            started.fulfill()
            return try await phone.rotateKey(on: [], current: { true })
        }
        await fulfillment(of: [started])
        try await phone.credentials().save("ANOTHER_TOKEN", "test-value")
        let kid = try await rotation.value
        XCTAssertNotNil(kid)
        try await f.settle()
    }

    /// A paired host gets its keys under the pairing's confirmation, once the Station has its certificate.
    func testAPairedHostGetsItsKeysUnderThePairingsConfirmation() async throws {
        let f = try FollowFixture()
        defer { f.close() }
        let phone = try await f.phone()
        try await f.fill(phone)
        let asked = f.check.shown.count, host = try PhoneHostPairing(identity: f.phones.identity, list: f.phones.list)
        var paired: (certificate: RemoteCredentialCertificate, confirmed: HostClock)?
        _ = try await host.pair { paired = ($1, $2) }
        let (certificate, confirmed) = try XCTUnwrap(paired)
        XCTAssertEqual(confirmed, f.clock)
        f.phones.station.entries = f.phones.list.log.entries()
        _ = try await phone.currentMembership(current: { true })
        let genesis = f.phones.list.log.genesisHash()
        func granted() -> [CredGrantType] { f.credentials.locked { f.credentials.grants.map(\.grant.grantType) } }

        // The Station takes no certificate: no key is sent, and the app hears of it.
        f.credentials.refusesUploads = true
        await phone.hostVerified("host-a", certificate, confirmed: confirmed, account: "account-a", genesis: genesis).value
        XCTAssertEqual(granted(), [])
        XCTAssertEqual(f.pairedWithout, ["host-a"])

        f.credentials.refusesUploads = false
        await phone.hostVerified("host-a", certificate, confirmed: confirmed, account: "account-a", genesis: genesis).value
        XCTAssertEqual(f.pairedWithout, ["host-a"])
        XCTAssertEqual(f.credentials.certificates["host-a"], certificate)
        XCTAssertEqual(f.check.shown.count, asked, "no second prompt")
        XCTAssertEqual(granted().count, 2, "the index key and Global's: it is in no group")
        try await f.settle()
    }

    /// Paired long before the Station could be reached, the owner is asked with the grants; declined, none goes.
    func testAPairingsLapsedConfirmationAsksBeforeKeysAreSent() async throws {
        let f = try FollowFixture()
        defer { f.close() }
        let phone = try await f.phone()
        try await f.fill(phone)
        let asked = f.check.shown.count, host = try PhoneHostPairing(identity: f.phones.identity, list: f.phones.list)
        var certificate: RemoteCredentialCertificate?
        _ = try await host.pair { certificate = $1; _ = ($0, $2) }
        f.phones.station.entries = f.phones.list.log.entries()
        _ = try await phone.currentMembership(current: { true })
        let earlier = HostClock(wallMs: f.clock.wallMs, monoMs: f.clock.monoMs + 25_000, bootId: f.clock.bootId)
        (f.clock, f.check.allow) = (earlier, false)
        await phone.hostVerified("host-a", try XCTUnwrap(certificate), confirmed: f.phones.list.now, account: "account-a",
            genesis: f.phones.list.log.genesisHash()).value
        XCTAssertEqual(f.check.shown.count, asked + 1)
        XCTAssertEqual(f.check.shown.last?.hasPrefix("Grant access to Atem credentials."), true)
        XCTAssertEqual(f.pairedWithout, ["host-a"])
        XCTAssertTrue(f.credentials.locked { f.credentials.grants.isEmpty })
        try await f.settle()
    }

    /// Before the `on` of a new account key, with the phone's own keys and signature: the group's document is stored
    /// again under it, then every row, a repo's named by the group and by a connected host. What nobody can seal is counted. A document that can't be stored, or another
    /// list's scope, throws, so no `on` is signed.
    func testWhatNoHostSealedIsStoredAgainUnderANewAccountKey() async throws {
        let f = try FollowFixture()
        defer { f.close() }
        let phone = try await f.phone(), old = f.phones.key
        let rotated = try await phone.rotateKey(on: [], current: { true })
        let kid = try XCTUnwrap(rotated), log = try phone.localMembership(), scope = f.phones.scope
        let key = AccountKey(kid: kid, k: try XCTUnwrap(phone.custodyAccountKeys(scope)[kid]))
        let sealed = try XCTUnwrap(f.documents.copy(f.reposHash))
        XCTAssertEqual(try fieldKid(text: sealed), old.kid)

        let memory = RowsStation(device: f.phones.phoneID, genesis: log.genesisHash(), key: f.phones.identity.publicIdentity.authKey)
        try memory.fact("Deploy on Friday", in: rowScopeGroup(groupId: groupID), key: old)
        try memory.skill("build", version: 1, in: rowScopeHost(atemId: "host-b"), files: ["SKILL.md": "make"], key: old)
        try memory.vault("Plans", in: rowScopeGlobal(), entries: ["one"], key: old)
        let lost = try rowScopeRepo(kid: old.kid, accountKey: old.k, repoKey: "github.com/agora-build/lost")
        for named in [repo, "github.com/agora-build/vox"] {
            try memory.fact("Named", in: rowScopeRepo(kid: old.kid, accountKey: old.k, repoKey: named), key: old)
        }
        var seen = RemoteSeenRepos()
        seen.read(["workspaces": [["repo": "github.com/Agora-Build/Vox"]]], from: "host-b")
        phone.seenRepos = { seen }
        try memory.fact("Lost", in: lost, key: old)
        let host = "reseal-rows.station.invalid", config = URLSessionConfiguration.ephemeral, identity = f.phones.identity
        config.protocolClasses = [RecoveryHTTPStub.self]
        RecoveryHTTPStub.install(host: host, handler: memory.take)
        defer { RecoveryHTTPStub.remove(host: host) }
        let http = try RemoteRowsHTTP(relayURL: "https://" + host, configuration: config, device: f.phones.phoneID,
            genesis: log.genesisHash(), time: { 1_798_761_600_000 }, sign: { input in
                let signature: @MainActor () throws -> Data = { try identity.signRowsRequest(input) }
                return try Thread.isMainThread ? MainActor.assumeIsolated(signature)
                    : DispatchQueue.main.sync { try MainActor.assumeIsolated(signature) }
            }, accessToken: { "test-account-token" })
        func reseal(_ scope: RemotePhoneCustody.Scope? = nil, retired: Set<String> = [], deleting count: Int = 0) async throws -> Int {
            try await phone.reseal(scope ?? f.phones.scope, in: log, under: kid, retired: retired, deleting: count,
                repos: f.documents.client(), rows: http)
        }

        let left = try await reseal()
        XCTAssertEqual(left, 1)
        let again = try XCTUnwrap(f.documents.copy(f.reposHash))
        XCTAssertEqual(try fieldKid(text: again), kid)
        XCTAssertEqual(try groupReposOpen(kid: kid, accountKey: key.k, groupId: groupID, text: again),
            try groupReposOpen(kid: old.kid, accountKey: old.k, groupId: groupID, text: sealed))
        XCTAssertEqual(memory.refused, 0)
        let kept = memory.facts.removeLast()
        XCTAssertEqual(memory.kids, [kid])
        memory.facts.append(kept)
        let rest = try await reseal(deleting: left)
        XCTAssertEqual(rest, 0)
        XCTAssertEqual(memory.kids, [kid])
        XCTAssertEqual(memory.facts.last?["deleted"] as? Bool, true)

        // A key that an `on` retired opens nothing, though the phone still holds it.
        try memory.fact("Forged", in: rowScopeGlobal(), key: old)
        let refused = try await reseal(retired: [old.kid])
        XCTAssertEqual(refused, 1)

        do {
            _ = try await reseal(RemotePhoneCustody.Scope(account: "account-a", genesis: String(repeating: "0", count: 64),
                device: f.phones.phoneID, station: f.phones.origin))
            XCTFail("another list")
        } catch { XCTAssertEqual(error as? AccountLoginError, .changed) }
        f.documents.keep(nil, as: f.reposHash)
        do {
            _ = try await reseal()
            XCTFail("the document is missing")
        } catch { XCTAssertEqual(error as? RemoteGroupReposError, .refused(404)) }
        try await f.settle()
    }

    /// The answer an entry was signed under holds for 25 seconds, in the same boot, while the page is open; then the
    /// owner's next one does.
    func testTheEntrysAnswerCoversTheCredentialsForItsTime() async {
        func at(_ mono: UInt64, _ boot: String = "boot") -> HostClock { HostClock(wallMs: 1_000, monoMs: mono, bootId: boot) }
        var open = true, shown: [String] = []
        let follow = RemotePhoneCredentialFollow(current: { open })
        func confirm(_ now: HostClock, _ allow: Bool = true) async -> Bool {
            await follow.confirm("New keys.", now: { now }, ask: { shown.append($0); return allow })
        }
        var allowed = await confirm(at(0), false)
        XCTAssertFalse(allowed, "no answer yet")
        XCTAssertEqual(shown, ["New keys."])
        follow.confirmed(at: at(0))
        allowed = await confirm(at(24_999), false)
        XCTAssertTrue(allowed)
        XCTAssertEqual(shown.count, 1)
        allowed = await confirm(at(25_000), false)
        XCTAssertFalse(allowed)
        allowed = await confirm(at(1, "another boot"), false)
        XCTAssertFalse(allowed)
        XCTAssertEqual(shown.count, 3)
        allowed = await confirm(at(30_000))
        XCTAssertTrue(allowed)
        allowed = await confirm(at(54_999), false)
        XCTAssertTrue(allowed, "the new answer covers what comes next")
        open = false
        allowed = await confirm(at(54_999))
        XCTAssertFalse(allowed)
        XCTAssertEqual(shown.count, 4)
    }
}
