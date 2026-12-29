import AtemClient
import CryptoKit
import Foundation
import XCTest
@testable import AstationRemote

/// The checkpoint of a phone that joined through another device, in its synthesized Codable shape.
private enum JoinedCheckpoint: Encodable {
    case enrolled(Data)
    struct Device: Encodable {
        struct Key: Encodable { let kid: String; let k: String }
        var version = 1
        let issuer: String, owner: String, station: String, account: String, genesis: String, device: String
        let auth: String, encryption: String, membership: String
        let keys: [Key]
    }
}

private let groupID = "6f1e2d3c-4b5a-4978-8a6b-5c4d3e2f1a0b"
private let otherID = "3f0c9a52-7d1e-4b8a-9c46-2e5d8f71a0b3"
private let hashA = String(repeating: "a1", count: 32), hashB = String(repeating: "b2", count: 32)

private func fields(_ action: String) throws -> [String: Any] {
    try XCTUnwrap(JSONSerialization.jsonObject(with: Data(action.utf8)) as? [String: Any])
}

/// A list `manager` signs, with hosts `host` and `peer`. `host` has its messaging key on the list.
@MainActor
private final class GroupListFixture {
    let f: ControlPublicationFixture
    let peer = Curve25519.Signing.PrivateKey()
    var log: MembershipLog { f.log }
    var stamp: UInt64 { f.clock.wallMs }

    init() throws {
        f = try ControlPublicationFixture()
        try f.addHost()
        try f.append(["action": "add_host", "host": ["host_id": "peer", "host_trust_gen": 1,
            "host_key": ["alg": "ed25519", "pub": RemoteRecoveryKit.base64URL(peer.publicKey.rawRepresentation)]]])
        try addKey("host")
    }

    /// The host's `host_enc_key`, as its host signs the key.
    func addKey(_ host: String) throws {
        var entry = try pairingTestBinding(channel: host == "peer" ? peer : f.keys.key, account: log.accountId(),
            genesis: log.genesisHash(), host: host, generation: 1)
        entry["action"] = "host_enc_key"
        try f.append(entry)
    }

    func set(_ group: GroupInfo) throws {
        try f.append(fields(RemoteMessagingGroupChange.set(group).action(in: log, signedAt: stamp)))
    }

    func group(_ name: String = "Site", id: String = groupID, hosts: [String] = ["host", "peer"],
        messaging: Bool = true, reposHash: String? = nil) -> GroupInfo {
        GroupInfo(id: id, name: name, address: name.lowercased(), hosts: hosts, messaging: messaging, reposHash: reposHash)
    }
}

@MainActor
final class RemotePhoneGroupsTests: XCTestCase {
    func testAReadGivesTheLiveGroupsWithTheirReposTheHostsWithAKeyAndTheHead() async throws {
        let list = try GroupListFixture()
        try list.set(list.group("Site", hosts: ["host"], messaging: false, reposHash: hashA))
        try list.set(list.group("Lab", id: otherID, hosts: [], messaging: false))
        var opened: [String] = []
        let vox = "github.com/agora-build/vox", astation = "github.com/agora-build/astation", atem = "github.com/agora-build/atem"
        let labels = [vox: "github.com/Agora-Build/Vox", atem: "github.com/Agora-Build/Atem"]
        let page = try await RemotePhoneGroupPage.read(list.log, manages: true, seen: labels) { group, hash in
            opened.append(group + " " + hash)
            return [atem: atem, astation: "github.com/Agora-Build/Astation"]
        }
        XCTAssertEqual(opened, [groupID + " " + hashA], "a group with no repos_hash has no document to open")
        XCTAssertEqual(page as NSDictionary, ["groups": [
            ["id": otherID, "name": "Lab", "address": "lab", "hosts": [String](), "messaging": false, "repos": [String]()],
            ["id": groupID, "name": "Site", "address": "site", "hosts": ["host"], "messaging": false,
             "repos": [astation, atem]],
        ], "keys": ["host"], "repos": [atem, vox], "names": [vox: "github.com/Agora-Build/Vox",
            atem: "github.com/Agora-Build/Atem", astation: "github.com/Agora-Build/Astation"],
            "revision": list.log.head().hash] as NSDictionary)

        do {
            _ = try await RemotePhoneGroupPage.read(list.log, manages: true, seen: [:]) { _, _ in throw RemoteGroupReposError.refused(404) }
            XCTFail("a document that can't be opened fails the read")
        } catch { XCTAssertEqual(error as? RemoteGroupReposError, .refused(404)) }
    }

    func testThePagesGroupIsReadStrictlyAndItsHostsSorted() throws {
        let sent: [String: Any] = ["id": groupID, "name": "Site", "address": "site", "hosts": ["peer", "host"],
            "messaging": true, "repos": ["github.com/agora-build/atem"]]
        let read = try RemotePhoneGroupPage.group(sent)
        XCTAssertEqual(read.group, GroupInfo(id: groupID, name: "Site", address: "site", hosts: ["host", "peer"],
            messaging: true, reposHash: nil))
        XCTAssertEqual(read.repos, ["github.com/agora-build/atem"])

        var bad: [Any?] = [nil, "Site", sent.filter { $0.key != "repos" }, sent.merging(["repos_hash": hashA]) { $1 }]
        for (key, value) in [("messaging", 1), ("hosts", ["host", 2]), ("repos", "github.com/agora-build/atem"),
            ("name", 7)] as [(String, Any)] {
            bad.append(sent.merging([key: value]) { $1 })
        }
        for value in bad { XCTAssertThrowsError(try RemotePhoneGroupPage.group(value)) }
    }

    func testASaveSignsTheMissingHostKeysThenTheWholeGroup() async throws {
        let list = try GroupListFixture()
        var steps: [String] = []
        try await RemotePhoneGroupPage.save(list.group(), repos: ["github.com/agora-build/atem"],
            revision: list.log.head().hash, membership: { list.log }, hostKey: { host, head in
                XCTAssertEqual(head, list.log.head().hash)
                steps.append("key " + host)
                try list.addKey(host)
            }, document: { group, log in
                XCTAssertNil(group.reposHash)
                XCTAssertTrue(RemoteMessagingGroupChange.eligible("peer", in: log), "the document follows the keys")
                steps.append("document")
                return hashA
            }, set: { group, head in
                XCTAssertEqual(head, list.log.head().hash)
                steps.append("set")
                try list.set(group)
            })
        XCTAssertEqual(steps, ["key peer", "document", "set"], "host already has its key")
        XCTAssertEqual(list.log.groups(), [list.group(reposHash: hashA)])
        XCTAssertTrue(list.log.mayMessage(a: "host", b: "peer"))
    }

    func testASaveWithMessagingOffAsksNoHostAndOneWithNoReposStoresNoDocument() async throws {
        let list = try GroupListFixture()
        try await RemotePhoneGroupPage.save(list.group(messaging: false), repos: [], revision: list.log.head().hash,
            membership: { list.log }, hostKey: { host, _ in XCTFail("asked " + host) },
            document: { _, _ in XCTFail("no repos"); return hashA }, set: { group, _ in try list.set(group) })
        XCTAssertEqual(list.log.groups(), [list.group(messaging: false)])
        XCTAssertNil(list.log.hostEncKey(hostId: "peer"))
    }

    func testASaveBasedOnAnOldReadIsStale() async throws {
        let list = try GroupListFixture()
        let read = list.log.head().hash
        try list.set(list.group("Lab", id: otherID, hosts: [], messaging: false))
        do {
            try await RemotePhoneGroupPage.save(list.group(), repos: [], revision: read, membership: { list.log },
                hostKey: { _, _ in XCTFail("nothing is signed") }, document: { _, _ in hashA },
                set: { _, _ in XCTFail("nothing is signed") })
            XCTFail("the list moved since the read")
        } catch { XCTAssertTrue(error is RemotePhoneGroupPage.Stale) }

        // Another device's change lands while this phone signs the host's key.
        do {
            try await RemotePhoneGroupPage.save(list.group(), repos: [], revision: list.log.head().hash,
                membership: { list.log }, hostKey: { host, _ in
                    try list.addKey(host)
                    try list.set(list.group("Lab", id: otherID, hosts: ["host"], messaging: false))
                }, document: { _, _ in hashA }, set: { _, _ in XCTFail("the group isn't signed over another change") })
            XCTFail("the list moved under the save")
        } catch { XCTAssertTrue(error is RemotePhoneGroupPage.Stale) }
        XCTAssertNil(list.log.group(groupId: groupID))
    }

    func testALostAppendsDocumentIsNamedAgainOnlyForTheSameSave() async throws {
        let list = try GroupListFixture()
        let group = list.group(), repos = ["github.com/agora-build/atem", "github.com/Agora-Build/Astation"]
        let signed = RemoteMessagingGroupChange.set(list.group(reposHash: hashA))
        func hash(_ group: GroupInfo, signed: RemoteMessagingGroupChange?, stored: [String]? = repos)
            async throws -> String {
            try await RemotePhoneGroupPage.reposHash(group, repos: repos, signed: signed, read: { hash in
                XCTAssertEqual(hash, hashA)
                return stored.map(RemoteGroupRepo.names)
            }, store: { hashB })
        }
        let again = try await hash(group, signed: signed)
        XCTAssertEqual(again, hashA, "the entry goes again as it was signed")
        let fresh = try await hash(group, signed: nil)
        XCTAssertEqual(fresh, hashB)
        let renamed = try await hash(list.group("Other"), signed: signed)
        XCTAssertEqual(renamed, hashB, "another change gets its own document")
        let otherRepos = try await hash(group, signed: signed, stored: ["github.com/agora-build/atem"])
        XCTAssertEqual(otherRepos, hashB)
        let spelled = try await hash(group, signed: signed, stored: repos.map { $0.lowercased() })
        XCTAssertEqual(spelled, hashB, "a repo spelled another way")
        let gone = try await hash(group, signed: signed, stored: nil)
        XCTAssertEqual(gone, hashB)
        let removal = try await hash(group, signed: .remove(groupID: groupID))
        XCTAssertEqual(removal, hashB)
    }

    func testFailuresAnswerThePagesCodes() {
        func failure(_ error: Error) -> String {
            let failure = RemotePhoneGroupPage.failure(error)
            return failure.code + ": " + failure.message
        }
        XCTAssertEqual(failure(RemotePhoneGroupPage.Stale()), "stale: This changed on another device. Check it and try again.")
        XCTAssertEqual(failure(AccountLoginError.changed), "context_changed: Open the page again.")
        XCTAssertEqual(failure(RemoteRecoveryError.busy), "account_error: Another change is in progress. Try again in a moment.")
        XCTAssertEqual(failure(RemoteRecoveryError.requiresReview),
            "account_error: The device list didn’t take this change. Open the group again and try once more.")
        let declined = "account_error: " + RemoteRecoveryError.confirmationRequired.localizedDescription
        XCTAssertEqual(failure(RemoteOwnerAuthenticationError.denied), declined)
        XCTAssertEqual(failure(RemoteRecoveryError.confirmationRequired), declined)
        XCTAssertEqual(failure(RemoteChannelError.staleLink), "account_error: A host didn’t answer. Check that it’s online, then try again.")
        // The device check's refusals keep their own words.
        XCTAssertEqual(failure(RemoteVerifierGateError.unconfirmedVerifiers),
            "account_error: " + RemoteVerifierGateError.unconfirmedVerifiers.localizedDescription)
        XCTAssertEqual(failure(RemoteGroupReposError.missingKey("0123abcd")),
            "account_error: This device doesn't hold the account key the group's repos are sealed under.")
    }
}

/// A manager phone signing with its own identity, the appends applied to the list as the Station would.
@MainActor
private final class SigningPhoneFixture {
    let device = DeviceIdentityFixture()
    let identity: RemoteAppleDeviceIdentity
    let list: HandoffFixture
    let hostKey = Curve25519.Signing.PrivateKey()
    var saved: Data?
    var appended: [String] = []
    var asked = 0
    /// The next append never reaches the Station.
    var loseAppend = false
    var log: MembershipLog { list.log }

    init() throws {
        identity = try device.load(account: "account-a")
        list = try HandoffFixture(member: identity.publicIdentity)
        try list.append(["action": "add_host", "host": ["host_id": "host-a", "host_trust_gen": 1,
            "host_key": ["alg": "ed25519", "pub": RemoteRecoveryKit.base64URL(hostKey.publicKey.rawRepresentation)]]])
    }

    var publisher: RemotePhoneDecisionPublisher {
        RemotePhoneDecisionPublisher(identity: identity, appendEntry: { [self] _, request in
            if loseAppend { loseAppend = false; throw URLError(.networkConnectionLost) }
            appended.append(request.entryJson)
            XCTAssertEqual(try log.extend(entries: [request.entryJson], now: list.now).appended, 1)
            return .stored
        }, now: { [self] in list.now }, read: { [self] in saved }, write: { [self] in saved = $0 },
            readServiceReceipt: { nil }, writeServiceReceipt: { _ in })
    }

    /// `deviceCheck` stands in for the device check: one that passes when left out, none for nil.
    func publish(_ change: RemotePhoneMemberDecision, deviceCheck: RemotePhoneDecisionPublisher.DeviceCheck? = { _, _ in { _ in } },
        validate: (RemotePhoneMemberDecision) async throws -> Void = { _ in }, reusing confirmation: HostClock? = nil,
        credentials: RemotePhoneCredentialFollow? = nil) async throws {
        try await publisher.publish(head: log.head().hash, decision: change, verified: { [self] in log.snapshot() },
            check: {}, deviceCheck: deviceCheck, validate: validate, reusing: confirmation, credentials: credentials,
            confirm: { [self] _ in asked += 1; return true })
    }
}

@MainActor
final class RemotePhoneGroupSigningTests: XCTestCase {
    func testAHostsFirstKeyThenItsGroupAreSignedAndALostAppendGoesAgainAsSigned() async throws {
        let f = try SigningPhoneFixture()
        let key = try RemotePairingHostKey(fields: pairingTestBinding(channel: f.hostKey, account: f.log.accountId(),
            genesis: f.log.genesisHash(), host: "host-a", generation: 1))
        try await f.publish(.hostKey(key), deviceCheck: nil)
        XCTAssertEqual(f.log.hostEncKey(hostId: "host-a")?.current.key, try key.publicKey)
        XCTAssertTrue(RemoteMessagingGroupChange.eligible("host-a", in: f.log))
        do {
            try await f.publish(.hostKey(key), deviceCheck: nil)
            XCTFail("a host that has a key gets no second one from this phone")
        } catch { XCTAssertEqual(error as? RemoteRecoveryError, .requiresReview) }

        let group = GroupInfo(id: groupID, name: "Site", address: "site", hosts: ["host-a"], messaging: true,
            reposHash: hashA)
        do {
            try await f.publish(.group(.set(group)), deviceCheck: nil)
            XCTFail("a group change waits for the device check")
        } catch { XCTAssertEqual(error as? RemoteVerifierGateError, .unconfirmedVerifiers) }
        XCTAssertEqual(f.asked, 1, "the owner is asked only once the check passed")

        f.loseAppend = true
        do {
            try await f.publish(.group(.set(group)))
            XCTFail("the append was lost")
        } catch { XCTAssertTrue(error is URLError) }
        XCTAssertEqual(f.asked, 2)
        XCTAssertTrue(f.log.groups().isEmpty)
        let pending = try XCTUnwrap(f.publisher.pendingGroup(in: f.log))
        XCTAssertEqual(pending.change, .set(group))
        XCTAssertEqual(pending.head, f.log.head().hash)

        try await f.publish(.group(.set(group)))
        XCTAssertEqual(f.asked, 2, "the signed entry goes again without another confirmation")
        XCTAssertEqual(f.appended.count, 2)
        XCTAssertEqual(f.log.groups(), [group])
        XCTAssertNil(try f.publisher.pendingGroup(in: f.log))
    }

    private func site(_ name: String) -> RemotePhoneMemberDecision {
        .group(.set(GroupInfo(id: groupID, name: name, address: "site", hosts: ["host-a"], messaging: false, reposHash: nil)))
    }

    /// The owner confirmed a change that never arrived. The next change sends it first, as it was signed, and asks
    /// only for itself.
    func testAnEarlierSignedChangeGoesFirst() async throws {
        let f = try SigningPhoneFixture()
        f.loseAppend = true
        do {
            try await f.publish(site("Site"))
            XCTFail("the append was lost")
        } catch { XCTAssertTrue(error is URLError) }
        let signed = try XCTUnwrap(f.saved)
        XCTAssertEqual(f.asked, 1)

        let credentials = RemotePhoneCredentialFollow(current: { true })
        try await f.publish(.removeHost("host-a"), credentials: credentials)
        XCTAssertEqual(f.asked, 2)
        XCTAssertEqual(f.appended.count, 2)
        XCTAssertEqual(f.appended.first.map { Data($0.utf8) }, signed)
        XCTAssertEqual(f.log.group(groupId: groupID)?.name, "Site")
        XCTAssertNil(f.log.host(hostId: "host-a"))
        XCTAssertEqual(credentials.takeLanded().map(\.entryJson), f.appended, "the credentials follow both")
        XCTAssertEqual(f.saved, Data())
    }

    /// One that isn't valid any more is dropped, and holds nothing up.
    func testAnEarlierSignedChangeThatIsNoLongerValidIsDropped() async throws {
        let f = try SigningPhoneFixture()
        f.loseAppend = true
        do {
            try await f.publish(site("Site"))
            XCTFail("the append was lost")
        } catch { XCTAssertTrue(error is URLError) }
        try await f.publish(site("Lab"), validate: { [self] in
            if $0 == site("Site") { throw RemoteRecoveryError.requiresReview }
        })
        XCTAssertEqual(f.asked, 2)
        XCTAssertEqual(f.appended.count, 1)
        XCTAssertEqual(f.log.group(groupId: groupID)?.name, "Lab")
        XCTAssertEqual(f.saved, Data())
    }

    func testTheDeviceCheckRunsBeforeTheOwnerIsAskedAndHoldsAtTheSignature() async throws {
        let f = try SigningPhoneFixture()
        let change = RemotePhoneMemberDecision.group(.set(GroupInfo(id: groupID, name: "Site", address: "site",
            hosts: ["host-a"], messaging: false, reposHash: nil)))
        var checks: [Int] = []
        do {
            try await f.publish(change, deviceCheck: { need, log in
                XCTAssertEqual(need.action, "group_set")
                XCTAssertEqual(log.head(), f.log.head())
                checks.append(f.asked)
                throw RemoteDeviceCheck.Blocker.hostSilent("host-a")
            })
            XCTFail("the check didn't pass")
        } catch { XCTAssertEqual(error as? RemoteDeviceCheck.Blocker, .hostSilent("host-a")) }
        XCTAssertEqual(checks, [0])
        XCTAssertEqual(f.asked, 0)

        checks = []
        do {
            try await f.publish(change, deviceCheck: { _, _ in
                checks.append(f.asked)
                return { _ in throw RemoteDeviceCheck.Blocker.station }
            })
            XCTFail("the check no longer holds at the signature")
        } catch { XCTAssertEqual(error as? RemoteDeviceCheck.Blocker, .station) }
        XCTAssertEqual(checks, [0, 1], "before the owner is asked, and again after")
        XCTAssertTrue(f.appended.isEmpty)
        XCTAssertNil(f.saved, "nothing was signed")

        // The owner's confirmation of the same save, still inside its 25 seconds.
        try await f.publish(change, reusing: f.list.now)
        XCTAssertEqual(f.asked, 1)
        XCTAssertEqual(f.appended.count, 1)
    }
}

/// The phone's own calls, on a list with two hosts and a group whose repos the Station keeps.
@MainActor
final class RemotePhoneGroupCallsTests: XCTestCase {
    private let reposHost = "group-calls-repos.station.invalid"
    private let repos = ["github.com/agora-build/astation", "github.com/agora-build/atem"]
    /// As the group's document spells them.
    private let labels = ["github.com/Agora-Build/Astation", "github.com/agora-build/atem"]
    private var names: [String: String] { [repos[0]: labels[0], repos[1]: labels[1]] }

    /// The Station's group repos routes: the sealed copies by digest, and the digests stored in order.
    private final class ReposStation: @unchecked Sendable {
        private let lock = NSLock()
        private var copies: [String: Data] = [:]
        private var puts: [String] = []
        var stored: [String] { lock.withLock { puts } }
        func copy(_ hash: String) -> Data? { lock.withLock { copies[hash] } }
        func keep(_ text: String, as hash: String) { lock.withLock { copies[hash] = Data(text.utf8) } }

        func answer(_ request: URLRequest) -> (Int, Data) {
            let hash = request.url!.lastPathComponent
            if request.httpMethod == "PUT" {
                let body = bodyData(request)
                lock.withLock { copies[hash] = body; puts.append(hash) }
                return (204, Data())
            }
            return copy(hash).map { (200, $0) } ?? (404, Data())
        }
    }

    private func station(_ state: ReposStation) throws -> RemoteGroupReposHTTP {
        RecoveryHTTPStub.install(host: reposHost) { state.answer($0) }
        addTeardownBlock { [reposHost] in RecoveryHTTPStub.remove(host: reposHost) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecoveryHTTPStub.self]
        return try RemoteGroupReposHTTP(relayURL: "https://" + reposHost, configuration: config,
            accessToken: { "test-account-token" })
    }

    /// The phone's memory and vaults, as `memory` keeps them.
    private func rows(_ f: RotatingPhoneFixture, _ memory: RowsStation) -> (MembershipLog) throws -> RemoteRowsStore {
        let host = "group-calls-rows.station.invalid", identity = f.identity
        RecoveryHTTPStub.install(host: host, handler: memory.take)
        addTeardownBlock { RecoveryHTTPStub.remove(host: host) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecoveryHTTPStub.self]
        return { log in
            let http = try RemoteRowsHTTP(relayURL: "https://" + host, configuration: config, device: f.phoneID,
                genesis: log.genesisHash(), time: { f.list.now.wallMs }, sign: { input in
                    try DispatchQueue.main.sync { try MainActor.assumeIsolated { try identity.signRowsRequest(input) } }
                }, accessToken: { "test-account-token" })
            return RemoteRowsStore(http, keys: [f.key], kid: keyCurrentKid(log: log), repos: { [] }, name: { _ in nil },
                log: { XCTFail($0) })
        }
    }

    private func page(_ group: GroupInfo, repos: [String]) -> [String: Any] {
        ["id": group.id, "name": group.name, "address": group.address, "hosts": group.hosts,
         "messaging": group.messaging, "repos": repos]
    }

    func testThePhoneReadsItsGroupsFromItsListAndTheirReposFromTheStation() async throws {
        let f = try RotatingPhoneFixture()
        defer { f.close() }
        let hostKey = Curve25519.Signing.PrivateKey(), state = ReposStation()
        for host in ["host-a", "host-b"] {
            try f.list.append(["action": "add_host", "host": ["host_id": host, "host_trust_gen": 1,
                "host_key": ["alg": "ed25519", "pub": RemoteRecoveryKit.base64URL(hostKey.publicKey.rawRepresentation)]]])
        }
        var key = try pairingTestBinding(channel: hostKey, account: f.list.kit.accountID, genesis: f.list.kit.genesisHash,
            host: "host-b", generation: 1)
        key["action"] = "host_enc_key"
        try f.list.append(key)
        let built = try groupReposBuild(groupId: groupID, labels: labels)
        state.keep(try groupReposSeal(kid: f.key.kid, accountKey: f.key.k, document: built.document), as: built.reposHash)
        let group = GroupInfo(id: groupID, name: "Site", address: "site", hosts: ["host-a", "host-b"],
            messaging: false, reposHash: built.reposHash)
        try f.list.append(fields(groupSetAction(group: group, signedAt: f.list.now.wallMs)))
        f.station.entries = f.list.log.entries()

        let phone = f.phone()
        _ = try await phone.activateManager(current: { true }) { _ in true }
        func expect(_ seen: [String: String]) async throws {
            let read = try await phone.accountGroups(station: station(state), current: { true })
            XCTAssertEqual(read as NSDictionary, ["groups": [page(group, repos: repos)], "keys": ["host-b"],
                "repos": seen.keys.sorted(), "names": names.merging(seen) { $1 }, "revision": f.list.log.head().hash] as NSDictionary)
        }
        try await expect([:])
        // What a host said it has when the phone connected to it.
        var seen = RemoteSeenRepos()
        seen.read(["workspaces": [["repo": "github.com/Agora-Build/Atem"], ["repo": "github.com/Agora-Build/Vox"], ["repo": "local:notes"]]],
            from: "host-a")
        phone.seenRepos = { seen }
        try await expect(["github.com/agora-build/atem": "github.com/Agora-Build/Atem",
            "github.com/agora-build/vox": "github.com/Agora-Build/Vox"])

        // Another use of the list, here one that asks the owner, only holds the page up.
        var answer: CheckedContinuation<Bool, Never>?
        let other = Task { @MainActor in
            try await phone.exportedRecoveryKit(genesis: f.list.kit.genesisHash, current: { true },
                confirm: { await withCheckedContinuation { answer = $0 } })
        }
        while answer == nil { try await Task.sleep(for: .milliseconds(5)) }
        let held = Task { @MainActor in try await expect(seen.names) }
        try await Task.sleep(for: .milliseconds(50))
        answer?.resume(returning: false)
        try await held.value
        _ = await other.result

        // The Station lost the copy: the page fails, never showing the group without its repos.
        let fresh = f.phone()
        do {
            _ = try await fresh.accountGroups(station: station(ReposStation()), current: { true })
            XCTFail("the document is missing")
        } catch { XCTAssertEqual(error as? RemoteGroupReposError, .refused(404)) }
    }

    /// Any phone on the list reads the groups. One that isn't a manager keeps the keys it joined with, so it can't
    /// open repos sealed under a later one.
    func testAPhoneThatIsNotAManagerReadsGroupsWithTheKeysItJoinedWith() async throws {
        let f = try RotatingPhoneFixture()
        defer { f.close() }
        try f.list.append(["action": "set_roles", "device_id": f.phoneID, "roles": ["control", "view"]])
        let built = try groupReposBuild(groupId: groupID, labels: labels), state = ReposStation()
        state.keep(try groupReposSeal(kid: f.key.kid, accountKey: f.key.k, document: built.document), as: built.reposHash)
        let group = GroupInfo(id: groupID, name: "Site", address: "site", hosts: [], messaging: false,
            reposHash: built.reposHash)
        try f.list.append(fields(groupSetAction(group: group, signedAt: f.list.now.wallMs)))
        f.station.entries = f.list.log.entries()
        let device = f.identity.publicIdentity
        f.checkpoint = try PropertyListEncoder().encode(JoinedCheckpoint.enrolled(PropertyListEncoder().encode(JoinedCheckpoint.Device(
            issuer: "https://auth.dev.agora.build", owner: "account-a", station: f.origin, account: f.list.kit.accountID,
            genesis: f.list.kit.genesisHash, device: device.deviceID, auth: RemoteEnrollmentCoding.text(device.authKey.raw),
            encryption: RemoteEnrollmentCoding.text(device.encryptionKey.raw), membership: f.list.log.storedJson(),
            keys: [.init(kid: f.key.kid, k: RemoteEnrollmentCoding.text(f.key.k))]))))

        func read() async throws -> [String: Any] {
            // Opened again each time, as after a new account key.
            try await f.phone().accountGroups(station: station(state), current: { true })
        }
        let answer = try await read()
        XCTAssertEqual(answer as NSDictionary, ["groups": [page(group, repos: repos)], "keys": [], "repos": [],
            "names": names, "revision": f.list.log.head().hash] as NSDictionary)

        state.keep(try groupReposSeal(kid: "0a0b0c0d", accountKey: Data(repeating: 7, count: 32), document: built.document),
            as: built.reposHash)
        let later = try await read()
        let shown = try XCTUnwrap((later["groups"] as? [[String: Any]])?.first)
        XCTAssertEqual(shown["name"] as? String, "Site")
        XCTAssertTrue(shown["repos"] is NSNull)
    }

    /// The Station's verifier routes, in front of the fixture's list. `manager-a`, the account's other device,
    /// answers each challenge at once.
    private final class VerifierStation: @unchecked Sendable {
        private let lock = NSLock()
        private var reports: [String: Data] = [:]
        private var calls: [String] = []
        private var refuses = true
        var seen: [String] { lock.withLock { calls } }
        /// It takes the round.
        func open() { lock.withLock { refuses = false } }

        @MainActor func install(_ f: RotatingPhoneFixture) {
            let station = f.station, origin = f.origin, keys = f.list.manager, wall = f.list.now.wallMs
            RecoveryHTTPStub.install(host: f.host) { [self] request in
                let path = request.url!.pathComponents
                guard path.contains(where: { $0.hasPrefix("verifier") }) else { return try station.answer(request) }
                return try lock.withLock {
                    let log = try station.log()
                    calls.append((request.httpMethod ?? "") + " " + (path.last!.count == 43 ? "nonce" : path.last!))
                    if refuses { return (503, Data()) }
                    if path.last == "verifiers" {
                        return (200, try JSONSerialization.data(withJSONObject: DeviceCheckTestSupport.verifiersReply(
                            [verifierInventory()], log: log, origin: origin)))
                    }
                    if request.httpMethod == "GET" { return (200, reports[path.last!]!) }
                    let body = try XCTUnwrap(JSONSerialization.jsonObject(with: bodyData(request)) as? [String: Any])
                    let challenge = try canonicalJson(json: String(decoding: JSONSerialization.data(withJSONObject: body["challenge"]!), as: UTF8.self))
                    let report = try DeviceCheckTestSupport.report(challenge, member: "manager-a", log: log, origin: origin,
                        wall: wall, sign: keys.signRaw)
                    let mailbox: ([Any]) throws -> Data = {
                        try JSONSerialization.data(withJSONObject: ["challenge": body["challenge"]!, "expected": body["expected"]!, "reports": $0])
                    }
                    reports[try parseVerifierReportChallenge(challengeJson: challenge).nonce] =
                        try mailbox([JSONSerialization.jsonObject(with: Data(report.utf8))])
                    return (200, try mailbox([]))
                }
            }
        }
    }

    func testAPhonesSaveStopsAtAnOldReadAndAtTheDeviceCheckAndThenAsksTheOwnerOnce() async throws {
        let f = try RotatingPhoneFixture()
        defer { f.close() }
        let state = ReposStation(), phone = f.phone(), verifiers = VerifierStation()
        verifiers.install(f)
        _ = try await phone.activateManager(current: { true }) { _ in true }
        let group = GroupInfo(id: groupID, name: "Site", address: "site", hosts: [], messaging: false, reposHash: nil)
        var confirmations = 0
        func save(_ revision: String) async throws {
            try await phone.setAccountGroup(page(group, repos: labels.reversed()), revision: revision,
                station: station(state), current: { true }, credentials: RemotePhoneCredentialFollow(current: { true }),
                confirm: { confirmations += 1; return true })
        }

        do {
            try await save(String(repeating: "0", count: 64))
            XCTFail("the read is old")
        } catch { XCTAssertTrue(error is RemotePhoneGroupPage.Stale) }
        XCTAssertTrue(state.stored.isEmpty)

        // The document is stored before the entry that names it. The Station doesn't take the round, so nothing
        // is asked of the owner and nothing is signed.
        do {
            try await save(f.list.log.head().hash)
            XCTFail("the device check hasn't passed")
        } catch { XCTAssertEqual(error as? RemoteDeviceCheck.Blocker, .station) }
        XCTAssertEqual(verifiers.seen, ["POST verifier-reports"])
        XCTAssertEqual(state.stored.count, 1)
        let hash = try XCTUnwrap(state.stored.first), text = String(decoding: try XCTUnwrap(state.copy(hash)), as: UTF8.self)
        let document = try groupReposOpen(kid: f.key.kid, accountKey: f.key.k, groupId: groupID, text: text)
        let kept = try groupReposAccept(document: document, reposHash: hash, groupId: groupID)
        XCTAssertEqual(kept.repos, repos)
        XCTAssertEqual(kept.labels, labels, "as the page sent them")
        XCTAssertEqual(confirmations, 0, "no entry reached its signature")
        XCTAssertTrue(f.station.appended.isEmpty)

        // The account's other device answers at the first collection, and the Station answers for itself.
        verifiers.open()
        try await save(f.list.log.head().hash)
        XCTAssertEqual(verifiers.seen.suffix(3), ["POST verifier-reports", "GET nonce", "GET verifiers"])
        XCTAssertEqual(confirmations, 1)
        XCTAssertEqual(f.station.appended.count, 1)
        var saved = try XCTUnwrap(f.station.log().group(groupId: groupID))
        XCTAssertEqual(saved.name, "Site")
        XCTAssertEqual(saved.reposHash, state.stored.last)

        // Its answer is remembered: the next save asks only the Station, and the app's own round asks no one.
        let calls = verifiers.seen.count
        let renamed = GroupInfo(id: groupID, name: "Lab", address: "lab", hosts: [], messaging: false, reposHash: nil)
        try await phone.setAccountGroup(page(renamed, repos: []), revision: f.station.log().head().hash,
            station: station(state), current: { true }, credentials: RemotePhoneCredentialFollow(current: { true }),
            confirm: { confirmations += 1; return true })
        saved = try XCTUnwrap(f.station.log().group(groupId: groupID))
        XCTAssertEqual(saved.name, "Lab")
        XCTAssertEqual(verifiers.seen.dropFirst(calls), ["GET verifiers"])
        XCTAssertEqual(confirmations, 2)
        let run = try await phone.beginVerifierCheck(current: { true })
        XCTAssertEqual(run.member, f.phoneID)
        await phone.deviceRound?.value
        XCTAssertEqual(verifiers.seen.count, calls + 1)
    }

    /// A host leaves a group: the one confirmation of the save also covers the new keys of the group and its repos.
    /// When the credentials can't be changed the group stays saved, and the page is told so.
    func testTheCredentialsFollowASavedGroupUnderItsConfirmation() async throws {
        let f = try RotatingPhoneFixture()
        defer { f.close() }
        for host in ["host-a", "host-b"] {
            try f.list.append(["action": "add_host", "host": ["host_id": host, "host_trust_gen": 1, "host_key": ["alg": "ed25519",
                "pub": RemoteRecoveryKit.base64URL(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)]]])
        }
        let state = ReposStation(), verifiers = VerifierStation(), built = try groupReposBuild(groupId: groupID, labels: labels)
        state.keep(try groupReposSeal(kid: f.key.kid, accountKey: f.key.k, document: built.document), as: built.reposHash)
        func group(_ hosts: [String]) -> GroupInfo {
            GroupInfo(id: groupID, name: "Site", address: "site", hosts: hosts, messaging: false, reposHash: built.reposHash)
        }
        try f.list.append(fields(groupSetAction(group: group(["host-a", "host-b"]), signedAt: f.list.now.wallMs)))
        f.station.entries = f.list.log.entries()
        verifiers.install(f)
        verifiers.open()
        let phone = f.phone(), check = CredOwnerCheck(), cred = CredMemoryStation(log: f.list.log)
        _ = try await phone.activateManager(current: { true }) { _ in true }
        // Both hosts said in an earlier welcome that they can read the change.
        let scope = hashFields(fields: ["https://auth.dev.agora.build", "account-a", f.list.kit.accountID, f.list.kit.genesisHash,
            f.phoneID, "device-check"].map { Data($0.utf8) })
        let answers = RemoteDeviceCheck(account: f.list.kit.accountID, genesis: f.list.kit.genesisHash,
            read: { try RemoteRecoveryStore(accountID: scope, operation: "phone-device-check").read() },
            write: { try RemoteRecoveryStore(accountID: scope, operation: "phone-device-check").write($0) },
            wall: { f.list.now.wallMs })
        for host in ["host-a", "host-b"] {
            answers.remember(DeviceCheckTestSupport.welcome(host, in: f.list.log), in: f.list.log)
        }
        phone.useCredentials(current: { true }, confirm: { check.ask($0) })
        let custodian = try phone.credentials(station: cred, repos: station(state))
        try await custodian.save("GLOBAL_TOKEN", "test-value")
        try await custodian.save("GROUP_TOKEN", "test-value", in: .group(groupID))
        try await custodian.save("REPO_TOKEN", "test-value", in: .repo(repos[0]))
        try await f.settle()
        func kids() throws -> Set<String> { Set(try XCTUnwrap(cred.directoryStatement).entries.map(\.kid)) }
        let before = try kids(), asked = check.shown.count
        var confirmations = 0
        func save(_ hosts: [String]) async throws -> RemotePhoneCredentialFollow {
            let credentials = RemotePhoneCredentialFollow(current: { true })
            try await phone.setAccountGroup(page(group(hosts), repos: labels), revision: f.station.log().head().hash,
                station: station(state), current: { true }, credentials: credentials,
                confirm: { confirmations += 1; return true })
            return credentials
        }

        let followed = try await save(["host-a"])
        XCTAssertEqual(try f.station.log().group(groupId: groupID)?.hosts, ["host-a"])
        XCTAssertFalse(followed.missed)
        XCTAssertEqual(confirmations, 1)
        XCTAssertEqual(check.shown.count, asked, "no second prompt")
        let after = try kids()
        XCTAssertEqual(after.count, 3)
        XCTAssertEqual(after.intersection(before).count, 1, "host-b still holds Global's")

        cred.faults = [.loseBeforeApply]
        try await f.settle()
        let missed = try await save([])
        XCTAssertEqual(try f.station.log().group(groupId: groupID)?.hosts, [])
        XCTAssertTrue(missed.missed)
        XCTAssertEqual(try kids(), after)
        XCTAssertThrowsError(try missed.check("The group was saved.")) {
            let failure = RemotePhoneGroupPage.failure($0)
            XCTAssertEqual(failure.code, "credentials_unchanged")
            XCTAssertEqual(failure.message, "The group was saved. The credentials weren’t changed. Open Credentials to finish.")
        }
        try await f.settle()
    }

    /// The owner answers once, then what the group holds moves, then its removal is signed.
    func testADeletedGroupsMemoryMovesToGlobalUnderItsOneConfirmation() async throws {
        let f = try RotatingPhoneFixture()
        defer { f.close() }
        try f.list.append(fields(groupSetAction(group: GroupInfo(id: groupID, name: "Site", address: "site", hosts: [],
            messaging: false, reposHash: nil), signedAt: f.list.now.wallMs)))
        f.station.entries = f.list.log.entries()
        let verifiers = VerifierStation(), phone = f.phone(), genesis = f.list.kit.genesisHash, revision = f.list.log.head().hash
        verifiers.install(f)
        verifiers.open()
        _ = try await phone.activateManager(current: { true }) { _ in true }

        let memory = RowsStation(device: f.phoneID, genesis: genesis, key: f.identity.publicIdentity.authKey)
        let scope = try rowScopeGroup(groupId: groupID)
        try memory.fact("Deploy on Friday", in: scope, key: f.key)
        try memory.vault("Plans", in: scope, key: f.key)
        let rows = rows(f, memory)
        var answers: [Bool] = [], asked = 0
        func remove(_ revision: String, moveToGlobal: Bool = true) async throws {
            try await phone.removeAccountGroup(groupID, revision: revision, moveToGlobal: moveToGlobal, rows: rows,
                current: { true }, credentials: RemotePhoneCredentialFollow(current: { true }), confirm: {
                asked += 1
                XCTAssertTrue(memory.calls.isEmpty, "nothing moves before the answer")
                return answers.removeFirst()
            })
        }

        do {
            try await remove(String(repeating: "0", count: 64))
            XCTFail("the read is old")
        } catch { XCTAssertTrue(error is RemotePhoneGroupPage.Stale) }
        XCTAssertEqual(asked, 0)

        answers = [false]
        do {
            try await remove(revision)
            XCTFail("the owner declined")
        } catch { XCTAssertEqual(error as? RemoteRecoveryError, .confirmationRequired) }
        XCTAssertTrue(memory.calls.isEmpty)
        XCTAssertTrue(f.station.appended.isEmpty)

        // Memory that can't move keeps the group.
        let facts = memory.facts
        memory.facts[0]["content"] = "e1.0123abcd.AAAA"
        answers = [true]
        do {
            try await remove(revision)
            XCTFail("the fact can't be opened")
        } catch {
            XCTAssertEqual(RemotePhoneGroupPage.failure(error).message, "The group wasn’t deleted because its memory couldn’t be moved. "
                + "This device doesn’t hold the account key that memory and vaults are sealed under.")
        }
        XCTAssertTrue(memory.ops.isEmpty)
        XCTAssertTrue(f.station.appended.isEmpty)

        memory.facts = facts
        memory.forget()
        answers = [true]
        asked = 0
        try await remove(revision)
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(f.station.appended.count, 1)
        XCTAssertNil(try f.station.log().group(groupId: groupID))
        XCTAssertEqual(try memory.opened([f.key]).map(\.scope), ["global"])
        XCTAssertEqual(memory.vaults.map { $0["scope"] as? String }, ["global"])
        XCTAssertEqual(memory.refused, 0)
    }

    /// Delete them: the Station erases what is in the group with the entry, so nothing is read or sent for it.
    func testADeletedGroupsCredentialsGoWithItAndItsMemoryIsLeftToTheStation() async throws {
        let f = try RotatingPhoneFixture()
        defer { f.close() }
        try f.list.append(fields(groupSetAction(group: GroupInfo(id: groupID, name: "Site", address: "site", hosts: [],
            messaging: false, reposHash: nil), signedAt: f.list.now.wallMs)))
        f.station.entries = f.list.log.entries()
        let verifiers = VerifierStation(), phone = f.phone(), check = CredOwnerCheck(), cred = CredMemoryStation(log: f.list.log)
        verifiers.install(f)
        verifiers.open()
        _ = try await phone.activateManager(current: { true }) { _ in true }
        phone.useCredentials(current: { true }, confirm: { check.ask($0) })
        let custodian = try phone.credentials(station: cred, repos: station(ReposStation()))
        try await custodian.save("GLOBAL_TOKEN", "test-value")
        try await custodian.save("GROUP_TOKEN", "test-value", in: .group(groupID))
        try await f.settle()
        let prompts = check.shown.count
        var asked = 0
        let credentials = RemotePhoneCredentialFollow(current: { true })
        try await phone.removeAccountGroup(groupID, revision: f.station.log().head().hash, moveToGlobal: false, rows: { _ in
            XCTFail("nothing to move")
            throw RemoteChannelError.invalidInput
        }, current: { true }, credentials: credentials, confirm: { asked += 1; return true })
        XCTAssertNil(try f.station.log().group(groupId: groupID))
        XCTAssertFalse(credentials.missed)
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(check.shown.count, prompts, "under the same answer")
        let left = try await custodian.overview()
        XCTAssertEqual(left.names.entries.map(\.reference), ["GLOBAL_TOKEN"])
        XCTAssertEqual(left.scopes.filter { !$0.rows.isEmpty }.map(\.scope), [.global])
        try await f.settle()
    }
}
