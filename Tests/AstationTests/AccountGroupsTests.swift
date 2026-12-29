import AstationRemote
import AtemClient
import CryptoKit
import XCTest
@testable import Menubar

/// The credential vectors' device list (mgr-1, P-256 secret 32 x 0x55, manages acct-1 with the host dev-1) and
/// two more hosts, Genie and Truck, whose messaging keys aren't on it. Its signer stands in for this Mac's: it
/// appends each change as mgr-1, with no prompt and no device check, and notes what a save asked of it.
@MainActor
final class GroupListFixture {
    struct Unreachable: Error, Equatable {}

    let now: HostClock
    private(set) var log: MembershipLog
    private var channels: [String: Curve25519.Signing.PrivateKey] = [:]
    /// The documents the Station keeps, by `repos_hash`: their repos as they spell them.
    var documents: [String: [String]] = [:]
    /// Why the Station can't be read; nil while it can.
    var unreachable: Error?
    var signedOut = false
    /// Hosts with a verified link to this Mac.
    var linked: Set<String> = ["genie", "truck"]
    /// What the signer answers in place of signing, or once it signed the hosts' keys.
    var refusal: Error?, groupRefusal: Error?
    /// Whether the credentials follow the entries after the list that ends at this seq.
    var credentialsFollow: (UInt64) -> Bool = { _ in true }
    /// Whether the owner confirms, and why the group's memory can't move.
    var confirms = true
    var moveRefusal: Error?
    /// What a save did, in order.
    var events: [String] = []
    /// The reasons the owner was asked under.
    var asked: [String] = []

    init() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("relay-server/src/credentials/fixtures/device-list-v1.json")
        let file = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let entries = try (file["entries"] as! [[String: Any]]).map {
            String(decoding: try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
        }
        now = HostClock(wallMs: ((file["now"] as! [String: Any])["wall_ms"] as! NSNumber).uint64Value, monoMs: 1000, bootId: "boot-1")
        log = try MembershipLog.verify(accountId: "acct-1", genesisHash: file["genesis_hash"] as! String, entries: entries, now: now)
        for host in ["genie", "truck"] { try pair(host) }
    }

    func pair(_ host: String) throws {
        let channel = Curve25519.Signing.PrivateKey()
        channels[host] = channel
        try append(["action": "add_host", "host": ["host_id": host, "host_trust_gen": 1,
            "host_key": ["alg": "ed25519", "pub": Self.base64URL(channel.publicKey.rawRepresentation)]]])
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "=", with: "")
    }

    /// One more entry, signed by mgr-1.
    func append(_ action: [String: Any]) throws {
        try append(String(decoding: JSONSerialization.data(withJSONObject: action), as: UTF8.self))
    }

    /// `earlier`: how many milliseconds before now it was signed.
    func append(_ action: String, earlier: UInt64 = 0) throws {
        let body = try JSONSerialization.jsonObject(with: Data(log.draftEntry(signer: "mgr-1", signedAt: now.wallMs - earlier,
            actionJson: action).utf8))
        func entry(_ signature: Data) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: ["body": body, "sig": Self.base64URL(signature)]), as: UTF8.self)
        }
        let input = try signedObjectInfo(json: entry(Data(repeating: 0, count: 64))).signingInput
        let signature = try RemoteP256Signature.normalize(P256.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x55, count: 32))
            .signature(for: input).rawRepresentation)
        XCTAssertEqual(try log.extend(entries: [entry(signature)], now: now).appended, 1)
    }

    /// The host's messaging key, as it gives it over its verified link.
    func key(_ host: String) throws -> RemotePairingHostKey {
        try testPairingHostKey(channel: XCTUnwrap(channels[host]), account: "acct-1", genesis: log.genesisHash(), host: host,
            generation: 1)
    }

    /// The last entry's action, as it was signed.
    func lastAction() throws -> [String: Any] {
        let body = try signedObjectInfo(json: XCTUnwrap(log.entries().last)).bodyJcs
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])
    }

    var access: AccountGroups.Access {
        AccountGroups.Access(
            list: { [unowned self] in
                guard !signedOut else { throw AtemCredentialServiceError.signedOut }
                return log.snapshot()
            },
            readRepos: { [unowned self] _, hash, _ in
                events.append("read repos")
                if let unreachable { throw unreachable }
                return documents[hash].map(RemoteGroupRepo.names)
            },
            saveRepos: { [unowned self] group, labels, _ in
                events.append("save repos " + labels.joined(separator: " "))
                if let unreachable { throw unreachable }
                let hash = try groupReposBuild(groupId: group, labels: labels).reposHash
                documents[hash] = labels
                return hash
            },
            hostKey: { [unowned self] host, head in
                events.append("ask \(host) for its key at \(head.seq)")
                guard linked.contains(host) else { throw AccountGroupsError.hostNotConnected(host) }
                return try key(host)
            },
            confirm: { [unowned self] reason, owner in
                events.append("confirm \(reason)")
                return await owner.answer { self.asked.append(reason); return self.confirms } != nil
            },
            moveToGlobal: { [unowned self] group in
                events.append("move the memory of \(log.group(groupId: group)?.name ?? group)")
                if let moveRefusal { throw moveRefusal }
            },
            sign: { [unowned self] change, keys, head, reason, owner in
                guard head == log.head() else { throw StaleRevision() }
                events.append("sign \((keys.map { $0.hostID + "’s key" } + ["the group"]).joined(separator: ", ")) at \(head.seq): \(reason)")
                if let refusal { throw refusal }
                _ = await owner.answer { self.asked.append(reason); return true }
                for key in keys { try append(key.initialAction(in: log, signedAt: now.wallMs)) }
                if let groupRefusal { throw groupRefusal }
                let before = log.snapshot()
                try append(change.action(in: log, signedAt: now.wallMs))
                return before
            },
            followed: { [unowned self] in
                events.append("credentials follow")
                return credentialsFollow($0.head().seq)
            })
    }
}

@MainActor
final class AccountGroupsTests: XCTestCase {
    private let astation = "github.com/agora-build/astation", atem = "github.com/agora-build/atem"

    private func created(_ name: String, hosts: [String], repos: [String] = [], messaging: Bool = false,
        existing: [AccountGroup] = []) throws -> (group: AccountGroup, reason: String) {
        guard case .save(let group, let reason) = GroupPage.create(name: name, hosts: hosts, repos: repos, messaging: messaging,
            existing: existing) else {
            XCTFail("the page refused the group")
            throw CancellationError()
        }
        return (group, reason)
    }

    func testThePageShowsTheListsGroupsWithTheirReposAndTheHostsWhoseKeyIsOnIt() async throws {
        let list = try GroupListFixture(), groups = AccountGroups(access: list.access)
        await groups.refresh()
        XCTAssertEqual(groups.groups, [])
        XCTAssertEqual(groups.hostKeys, [])

        // Saved on another device: the page shows them when it appears again, by name.
        let web = try created("Web", hosts: ["dev-1", "truck"], repos: [atem, astation]).group
        let hash = try groupReposBuild(groupId: web.id, labels: web.repos).reposHash
        list.documents[hash] = web.repos
        try list.append(RemoteMessagingGroupChange.set(GroupInfo(id: web.id, name: "Web", address: "Web",
            hosts: ["dev-1", "truck"], messaging: false, reposHash: hash)).action(in: list.log, signedAt: list.now.wallMs))
        try list.append(list.key("truck").initialAction(in: list.log, signedAt: list.now.wallMs))
        let api = try created("api", hosts: ["truck"]).group
        try list.append(RemoteMessagingGroupChange.set(GroupInfo(id: api.id, name: "api", address: "api", hosts: ["truck"],
            messaging: false, reposHash: nil)).action(in: list.log, signedAt: list.now.wallMs))
        await groups.refresh()
        let head = list.log.head().hash
        XCTAssertEqual(groups.groups, [
            AccountGroup(id: api.id, name: "api", address: "api", hosts: ["truck"], messaging: false, repos: [], revision: head),
            AccountGroup(id: web.id, name: "Web", address: "Web", hosts: ["dev-1", "truck"], messaging: false,
                repos: [astation, atem], revision: head)])
        XCTAssertEqual(groups.hostKeys, ["truck"])

        // A document never changes under its hash, so it is read once.
        list.events = []
        try await groups.saving.refresh()
        XCTAssertEqual(list.events, [])
    }

    func testAGroupWasCreatedWhenItWasFirstSaved() async throws {
        let list = try GroupListFixture(), groups = AccountGroups(access: list.access)
        let web = try created("Web", hosts: ["truck"]).group, first = list.now.wallMs - 60_000
        func entry(_ name: String, signedAt: UInt64) throws -> String {
            try RemoteMessagingGroupChange.set(GroupInfo(id: web.id, name: name, address: name, hosts: ["truck"], messaging: false,
                reposHash: nil)).action(in: list.log, signedAt: signedAt)
        }
        try list.append(entry("Web", signedAt: first), earlier: 60_000)
        try list.append(entry("Site", signedAt: list.now.wallMs))
        await groups.refresh()
        XCTAssertEqual(groups.groups.map(\.name), ["Site"])
        XCTAssertEqual(groups.created, [web.id: Date(timeIntervalSince1970: Double(first) / 1_000)], "a rename keeps the date")
    }

    func testASaveSignsEachMissingKeyWithTheGroupUnderItsReason() async throws {
        let list = try GroupListFixture(), groups = AccountGroups(access: list.access)
        await groups.refresh()
        let (builders, reason) = try created("Builders", hosts: ["truck", "genie"], repos: [astation], messaging: true)
        XCTAssertEqual(reason, "create the group “Builders”")
        let seq = list.log.head().seq

        try await groups.saving.set(builders, reason)
        XCTAssertEqual(list.events, [
            "save repos \(astation)",
            "ask genie for its key at \(seq)", "ask truck for its key at \(seq)",
            "sign genie’s key, truck’s key, the group at \(seq): \(reason)", "credentials follow"])
        XCTAssertEqual(list.asked, [reason])
        let saved = try XCTUnwrap(list.log.group(groupId: builders.id))
        XCTAssertEqual(saved.hosts, ["genie", "truck"], "sorted, as the entry signs them")
        XCTAssertTrue(saved.messaging)
        XCTAssertEqual(list.documents[try XCTUnwrap(saved.reposHash)], [astation])
        XCTAssertEqual(groups.hostKeys, ["genie", "truck"])
        XCTAssertEqual(groups.groups.map(\.name), ["Builders"])
        XCTAssertEqual(groups.groups.first?.repos, [astation])
        XCTAssertEqual(groups.groups.first?.revision, list.log.head().hash)

        // With every key on the list the group is the only entry, and the same repos keep their document.
        list.events = []
        let shown = try XCTUnwrap(groups.groups.first)
        guard case .save(let renamed, let renameReason) = GroupPage.rename(shown, to: "Makers", existing: groups.groups) else {
            return XCTFail("the page refused the name")
        }
        try await groups.saving.set(renamed, renameReason)
        XCTAssertEqual(list.events, ["sign the group at \(seq + 3): rename Builders to Makers", "credentials follow"])
        XCTAssertEqual(list.log.group(groupId: builders.id)?.reposHash, saved.reposHash)
        XCTAssertEqual(list.log.group(groupId: builders.id)?.address, "Makers")
    }

    func testAGroupWithoutMessagingAsksNoHostForItsKey() async throws {
        let list = try GroupListFixture(), groups = AccountGroups(access: list.access)
        await groups.refresh()
        let (web, reason) = try created("Web", hosts: ["truck", "dev-1"])
        try await groups.saving.set(web, reason)
        XCTAssertEqual(list.events, ["sign the group at \(list.log.head().seq - 1): \(reason)", "credentials follow"])
        XCTAssertEqual(try list.lastAction()["action"] as? String, "group_set")
        XCTAssertEqual(list.log.group(groupId: web.id), GroupInfo(id: web.id, name: "Web", address: "Web",
            hosts: ["dev-1", "truck"], messaging: false, reposHash: nil))
        XCTAssertEqual(groups.hostKeys, [])
    }

    func testReposGetANewDocumentOnlyWhenTheyChange() async throws {
        let list = try GroupListFixture(), groups = AccountGroups(access: list.access)
        await groups.refresh()
        let (web, reason) = try created("Web", hosts: ["truck"], repos: [astation])
        try await groups.saving.set(web, reason)
        let first = try XCTUnwrap(list.log.group(groupId: web.id)?.reposHash)

        var shown = try XCTUnwrap(groups.groups.first)
        shown.repos = [astation, atem]
        list.events = []
        try await groups.saving.set(shown, "update Web")
        let second = try XCTUnwrap(list.log.group(groupId: web.id)?.reposHash)
        XCTAssertNotEqual(second, first)
        XCTAssertEqual(list.documents[second], [astation, atem])
        XCTAssertEqual(list.events.first, "save repos \(astation) \(atem)")

        // A group left with no repos has no document.
        shown = try XCTUnwrap(groups.groups.first)
        XCTAssertEqual(shown.repos, [astation, atem])
        shown.repos = []
        list.events = []
        try await groups.saving.set(shown, "update Web")
        XCTAssertEqual(list.events, ["sign the group at \(list.log.head().seq - 1): update Web", "credentials follow"])
        XCTAssertEqual(list.log.group(groupId: web.id)?.reposHash, .some(nil))
        XCTAssertEqual(groups.groups.first?.repos, [])
    }

    /// Memory and vaults are named by these.
    func testTheReposOfEveryGroupAreKnownOrWhyNot() async throws {
        RepoLabels.shared.byKey = [:]
        defer { RepoLabels.shared.byKey = [:] }
        let list = try GroupListFixture(), groups = AccountGroups(access: list.access)
        await groups.refresh()
        for (name, repos) in [("Web", [astation]), ("App", [astation, atem]), ("Empty", [])] {
            let (group, reason) = try created(name, hosts: ["truck"], repos: repos)
            try await groups.saving.set(group, reason)
        }
        let other = AccountGroups(access: list.access)
        list.unreachable = RemoteGroupReposError.unavailable
        do {
            _ = try await other.repos(in: list.log)
            XCTFail("a group's repos can't be read now")
        } catch { XCTAssertEqual(error as? RemoteGroupReposError, .unavailable) }
        list.unreachable = nil
        for (hash, labels) in list.documents where labels.contains(atem) {
            list.documents[hash] = ["github.com/Agora-Build/Astation", "github.com/Agora-Build/Atem"]
        }
        let known = try await other.repos(in: list.log)
        XCTAssertEqual(Set(known), [astation, "github.com/Agora-Build/Astation", "github.com/Agora-Build/Atem"])
        XCTAssertEqual(AccountGroup.label(repo: atem), "github.com/Agora-Build/Atem", "pages show it so from now on")
    }

    /// A host names a repo as Git spells it: the next save keeps that in the group, and a device that isn't connected to
    /// that host shows it from there.
    func testASaveKeepsTheReposAsGitSpellsThem() async throws {
        RepoLabels.shared.byKey = [:]
        defer { RepoLabels.shared.byKey = [:] }
        let list = try GroupListFixture(), groups = AccountGroups(access: list.access)
        await groups.refresh()
        let (web, reason) = try created("Web", hosts: ["truck"], repos: [astation, atem])
        try await groups.saving.set(web, reason)
        let first = try XCTUnwrap(list.log.group(groupId: web.id)?.reposHash)
        XCTAssertEqual(list.documents[first], [astation, atem], "no name is known yet")

        RepoLabels.shared.add([astation: "github.com/Agora-Build/Astation"])
        var shown = try XCTUnwrap(groups.groups.first)
        shown.name = "Site"
        try await groups.saving.set(shown, "rename Web to Site")
        let second = try XCTUnwrap(list.log.group(groupId: web.id)?.reposHash)
        XCTAssertEqual(list.documents[second], ["github.com/Agora-Build/Astation", atem])
        XCTAssertEqual(groups.groups.first?.repos, [astation, atem], "the page and the credentials use the keys")
        XCTAssertEqual(groups.groups.first?.savedNames, [astation: "github.com/Agora-Build/Astation"])

        // Another Mac: the group's own names show, and a save keeps them.
        RepoLabels.shared.byKey = [:]
        let other = AccountGroups(access: list.access)
        await other.refresh()
        XCTAssertEqual(AccountGroup.shortName(repo: astation), "Agora-Build/Astation")
        shown = try XCTUnwrap(other.groups.first)
        shown.hosts = ["genie", "truck"]
        try await other.saving.set(shown, "add Genie")
        XCTAssertEqual(list.log.group(groupId: web.id)?.reposHash, second)
    }

    func testAHostReadsItsGroupsScopesAndTheirRepos() async throws {
        let list = try GroupListFixture(), groups = AccountGroups(access: list.access)
        await groups.refresh()
        let (web, webReason) = try created("Web", hosts: ["truck", "genie"], repos: [atem, astation])
        try await groups.saving.set(web, webReason)
        let (other, otherReason) = try created("Other", hosts: ["genie"])
        try await groups.saving.set(other, otherReason)

        func scopes(_ groups: AccountGroups, _ host: String) async throws -> [String] {
            try await groups.places(readBy: host).map { [$0.scope, $0.id].compactMap { $0 }.joined(separator: " ") }
        }
        let fresh = AccountGroups(access: list.access)
        let truck = try await scopes(fresh, "truck")
        XCTAssertEqual(truck, ["repo \(astation)", "repo \(atem)", "group \(web.id)", "host truck", "global"])
        XCTAssertNil(fresh.revision, "the pages keep what they show")
        let alone = try await scopes(fresh, "dev-1")
        XCTAssertEqual(alone, ["host dev-1", "global"])

        list.unreachable = GroupListFixture.Unreachable()
        do {
            _ = try await scopes(AccountGroups(access: list.access), "truck")
            XCTFail("left out the repos that can't be read")
        } catch { XCTAssertTrue(error is GroupListFixture.Unreachable, "\(error)") }
    }

    func testReposThatCannotBeReadFailTheReadSoASaveNeverDropsThem() async throws {
        let list = try GroupListFixture()
        let web = try created("Web", hosts: ["truck"], repos: [astation]).group
        let hash = try groupReposBuild(groupId: web.id, labels: web.repos).reposHash
        list.documents[hash] = web.repos
        try list.append(RemoteMessagingGroupChange.set(GroupInfo(id: web.id, name: "Web", address: "Web", hosts: ["truck"],
            messaging: false, reposHash: hash)).action(in: list.log, signedAt: list.now.wallMs))

        // Shown without its repos, the group would be saved without them once the Station answers again.
        list.unreachable = GroupListFixture.Unreachable()
        let groups = AccountGroups(access: list.access)
        await groups.refresh()
        XCTAssertEqual(groups.groups, [])
        XCTAssertEqual(groups.unread, GroupListFixture.Unreachable().localizedDescription)

        // The Station answers, and keeps no copy.
        list.unreachable = nil
        list.documents = [:]
        await groups.refresh()
        XCTAssertEqual(groups.groups, [])
        XCTAssertEqual(groups.unread, RemoteGroupReposError.refused(404).localizedDescription)

        // Once they can be read they are shown, and a change to the hosts keeps their document.
        list.documents[hash] = web.repos
        await groups.refresh()
        XCTAssertNil(groups.unread)
        var shown = try XCTUnwrap(groups.groups.first)
        XCTAssertEqual(shown.repos, [astation])
        shown.hosts = ["truck", "dev-1"]
        try await groups.saving.set(shown, "update Web")
        XCTAssertEqual(list.log.group(groupId: web.id), GroupInfo(id: web.id, name: "Web", address: "Web",
            hosts: ["dev-1", "truck"], messaging: false, reposHash: hash))
    }

    func testASaveIsRefusedAsStaleOnceTheListMoved() async throws {
        let list = try GroupListFixture(), groups = AccountGroups(access: list.access)
        await groups.refresh()
        let (web, reason) = try created("Web", hosts: ["truck"], repos: [astation])
        try await groups.saving.set(web, reason)
        let shown = try XCTUnwrap(groups.groups.first)

        // Another device changes the list after the page read it.
        try list.append(["action": "remove_host", "host_id": "genie"])
        list.events = []
        let (api, apiReason) = try created("api", hosts: ["truck"], existing: groups.groups)
        for (group, reason) in [(shown, "update Web"), (api, apiReason)] {
            do {
                try await groups.saving.set(group, reason)
                XCTFail("saved over a list the page hadn't read")
            } catch { XCTAssertTrue(error is StaleRevision, "\(error)") }
        }
        XCTAssertEqual(list.events, [], "nothing is stored, asked or signed")

        // The page reads the list again, as it does after a stale save, and the change goes through.
        try await groups.saving.refresh()
        try await groups.saving.set(try XCTUnwrap(groups.groups.first), "update Web")
        XCTAssertEqual(list.events, ["sign the group at \(list.log.head().seq - 1): update Web", "credentials follow"])
    }

    func testAHostWithNoLinkStopsTheSaveBeforeAnythingIsConfirmed() async throws {
        let list = try GroupListFixture(), groups = AccountGroups(access: list.access)
        list.linked = ["genie"]
        await groups.refresh()
        let (builders, reason) = try created("Builders", hosts: ["genie", "truck"], messaging: true)
        let seq = list.log.head().seq
        do {
            try await groups.saving.set(builders, reason)
            XCTFail("saved without Truck's key")
        } catch {
            XCTAssertEqual(error as? AccountGroupsError, .hostNotConnected("truck"))
            XCTAssertEqual(error.localizedDescription,
                "truck isn’t connected to this Mac, so its messaging key can’t be added. Connect it and try again.")
        }
        XCTAssertEqual(list.events, ["ask genie for its key at \(seq)", "ask truck for its key at \(seq)"])
        XCTAssertEqual(list.log.head().seq, seq)
    }

    func testAKeySignedBeforeTheGroupIsRefusedStaysAndThePageFollowsTheList() async throws {
        let list = try GroupListFixture(), groups = AccountGroups(access: list.access)
        await groups.refresh()
        let (builders, reason) = try created("Builders", hosts: ["genie", "truck"], messaging: true)
        let seq = list.log.head().seq

        // The Station stops answering once both keys are signed.
        list.groupRefusal = RemoteDeviceCheck.Blocker.station
        do {
            try await groups.saving.set(builders, reason)
            XCTFail("saved a group that wasn't signed")
        } catch { XCTAssertEqual(error as? RemoteDeviceCheck.Blocker, .station) }
        XCTAssertEqual(list.log.head().seq, seq + 2)
        XCTAssertEqual(groups.hostKeys, ["genie", "truck"])
        XCTAssertEqual(groups.groups, [])
        XCTAssertEqual(list.events.last, "sign genie’s key, truck’s key, the group at \(seq): \(reason)",
            "the credentials have no group to follow")

        // The next try isn't stale, and asks for no key again.
        list.groupRefusal = nil
        list.events = []
        try await groups.saving.set(builders, reason)
        XCTAssertEqual(list.events, ["sign the group at \(seq + 2): \(reason)", "credentials follow"])
        XCTAssertEqual(groups.groups.map(\.name), ["Builders"])
    }

    func testAGroupWhoseCredentialsDidNotFollowIsSavedAndTheOwnerIsTold() async throws {
        let list = try GroupListFixture(), groups = AccountGroups(access: list.access)
        await groups.refresh()
        let (builders, reason) = try created("Builders", hosts: ["genie", "truck"], messaging: true)
        let seq = list.log.head().seq

        // A key's entry the credentials didn't follow ends nothing: the group's grants cover it.
        list.credentialsFollow = { $0 >= seq + 2 }
        try await groups.saving.set(builders, reason)

        list.credentialsFollow = { _ in false }
        var shown = try XCTUnwrap(groups.groups.first)
        shown.hosts = ["truck"]
        do {
            try await groups.saving.set(shown, "update Builders")
            XCTFail("said nothing of the credentials")
        } catch {
            XCTAssertEqual(error as? AccountGroupsError, .credentialsNotUpdated)
            XCTAssertEqual(error.localizedDescription,
                "The group is saved, but its hosts’ access to credentials wasn’t fully updated. Open Credentials to finish.")
        }
        XCTAssertEqual(list.log.group(groupId: builders.id)?.hosts, ["truck"])
        XCTAssertEqual(groups.groups.first?.hosts, ["truck"], "the page shows the group as it was saved")
        XCTAssertEqual(groups.groups.first?.revision, list.log.head().hash)
    }

    func testAConfirmationTheOwnerDeclinesEndsTheSave() async throws {
        let list = try GroupListFixture(), groups = AccountGroups(access: list.access)
        await groups.refresh()
        let (builders, reason) = try created("Builders", hosts: ["genie", "truck"], messaging: true)
        let seq = list.log.head().seq
        list.refusal = CancellationError()
        do {
            try await groups.saving.set(builders, reason)
            XCTFail("saved without the owner")
        } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertEqual(list.events.suffix(1), ["sign genie’s key, truck’s key, the group at \(seq): \(reason)"])
        XCTAssertEqual(list.log.head().seq, seq)
    }

    /// The group chosen on the safety-code sheet: its save is an ordinary one, under the pairing's own answer.
    func testAHostJustPairedIsAddedToItsGroupAsItNowIs() async throws {
        let list = try GroupListFixture(), groups = AccountGroups(access: list.access)
        await groups.refresh()
        let (builders, reason) = try created("Builders", hosts: ["genie", "truck"], repos: [astation], messaging: true)
        try await groups.saving.set(builders, reason)
        // The host pairs, and another device renamed the group after the page read it.
        try list.pair("studio")
        list.linked.insert("studio")
        let hash = try XCTUnwrap(list.log.group(groupId: builders.id)?.reposHash)
        try list.append(RemoteMessagingGroupChange.set(GroupInfo(id: builders.id, name: "Makers", address: "Makers",
            hosts: ["genie", "truck"], messaging: true, reposHash: hash)).action(in: list.log, signedAt: list.now.wallMs))
        list.events = []
        list.asked = []

        let seq = list.log.head().seq, owner = OwnerConfirmation(at: 1_000, now: { 25_999 })
        try await groups.add("studio", to: builders.id, reason: "add studio to Makers", owner: owner)
        XCTAssertEqual(list.events, ["credentials follow", "ask studio for its key at \(seq)",
            "sign studio’s key, the group at \(seq): add studio to Makers", "credentials follow"])
        XCTAssertEqual(list.asked, [], "the pairing's answer counts for it")
        XCTAssertEqual(list.log.group(groupId: builders.id), GroupInfo(id: builders.id, name: "Makers", address: "Makers",
            hosts: ["genie", "studio", "truck"], messaging: true, reposHash: hash))
        XCTAssertEqual(groups.groups.map(\.hosts), [["genie", "studio", "truck"]])

        // Paired again, it is still in its group.
        list.events = []
        try await groups.add("studio", to: builders.id, reason: "add studio to Makers", owner: owner)
        XCTAssertEqual(list.events, ["credentials follow"])
    }

    func testAPairingAnswerOlderThan25SecondsIsAskedForOnceMore() async throws {
        let list = try GroupListFixture(), groups = AccountGroups(access: list.access)
        await groups.refresh()
        let (web, reason) = try created("Web", hosts: ["genie"])
        try await groups.saving.set(web, reason)
        list.asked = []
        try await groups.add("truck", to: web.id, reason: "add truck to Web", owner: OwnerConfirmation(at: 1_000, now: { 26_000 }))
        XCTAssertEqual(list.asked, ["add truck to Web"])
        XCTAssertEqual(list.log.group(groupId: web.id)?.hosts, ["genie", "truck"])
    }

    func testAHostThatCouldNotBeAddedStaysPairedAndTheOwnerReadsWhy() async throws {
        let list = try GroupListFixture(), groups = AccountGroups(access: list.access)
        await groups.refresh()
        let (web, reason) = try created("Web", hosts: ["genie"])
        try await groups.saving.set(web, reason)
        let title = "Couldn’t Add Mac Studio to Web", text = "Mac Studio is paired, but it wasn’t added to Web."
        func notice(_ id: String) async -> (title: String, text: String)? {
            do {
                try await groups.add("truck", to: id, reason: "add truck to Web", owner: OwnerConfirmation(at: 1_000, now: { 1_000 }))
                return nil
            } catch { return GroupPage.notAdded("Mac Studio", to: "Web", error) }
        }
        list.refusal = RemoteDeviceCheck.Blocker.deviceSilent("Wraith")
        var told = await notice(web.id)
        XCTAssertEqual(told?.title, title)
        XCTAssertEqual(told?.text, text
            + " Wraith hasn’t confirmed it can read this change. Open Astation on it, or remove it from the account.")
        list.refusal = CancellationError()
        told = await notice(web.id)
        XCTAssertEqual(told?.text, text, "the owner knows they declined")
        list.refusal = nil
        told = await notice("another-group")
        XCTAssertEqual(told?.text, text + " " + StaleRevision.text)
        XCTAssertEqual(list.log.group(groupId: web.id)?.hosts, ["genie"])

        // Added, with credentials that didn't follow: the notice doesn't say it is missing.
        list.credentialsFollow = { _ in false }
        told = await notice(web.id)
        XCTAssertEqual(told?.title, AtemCredentialService.notUpdatedTitle)
        XCTAssertEqual(told?.text, AccountGroupsError.credentialsNotUpdated.localizedDescription)
        XCTAssertEqual(list.log.group(groupId: web.id)?.hosts, ["genie", "truck"])
    }

    func testADeletedGroupsMemoryMovesAfterTheOwnerConfirmsAndBeforeItsRemovalIsSigned() async throws {
        let list = try GroupListFixture(), groups = AccountGroups(access: list.access)
        await groups.refresh()
        for name in ["Web", "api"] {
            let (group, reason) = try created(name, hosts: ["truck"])
            try await groups.saving.set(group, reason)
        }
        func delete(_ memory: GroupMemory) async -> Error? {
            list.events = []
            list.asked = []
            do {
                let group = try XCTUnwrap(groups.groups.last)
                try await groups.saving.remove(group, memory, "delete \(group.name)")
                return nil
            } catch { return error }
        }

        // Nothing changes before the owner's answer.
        list.confirms = false
        var error = await delete(.moveToGlobal)
        XCTAssertTrue(error is CancellationError, "\(String(describing: error))")
        XCTAssertEqual(list.events, ["confirm delete Web"])

        // Memory that can't move keeps the group.
        list.confirms = true
        list.moveRefusal = RemoteRowsError.notMoved("The Station refused the vault request (409).")
        error = await delete(.moveToGlobal)
        XCTAssertEqual(error?.localizedDescription,
            "The group wasn’t deleted because its memory couldn’t be moved. The Station refused the vault request (409).")
        XCTAssertEqual(list.events, ["confirm delete Web", "move the memory of Web"])
        XCTAssertEqual(groups.groups.map(\.name), ["api", "Web"])

        list.moveRefusal = nil
        let web = try XCTUnwrap(groups.groups.last), seq = list.log.head().seq
        error = await delete(.moveToGlobal)
        XCTAssertNil(error)
        XCTAssertEqual(list.events, ["confirm delete Web", "move the memory of Web", "sign the group at \(seq): delete Web", "credentials follow"])
        XCTAssertEqual(list.asked, ["delete Web"], "one answer covers it all")
        XCTAssertEqual(try list.lastAction()["action"] as? String, "group_remove")
        XCTAssertEqual(try list.lastAction()["group_id"] as? String, web.id)
        XCTAssertEqual(groups.groups.map(\.name), ["api"])

        // Another device changed the list since the page read it.
        let api = try XCTUnwrap(groups.groups.last)
        try list.append(groupSetAction(group: GroupInfo(id: api.id, name: "API", address: "api", hosts: ["truck"], messaging: false,
            reposHash: nil), signedAt: list.now.wallMs))
        error = await delete(.delete)
        XCTAssertTrue(error is StaleRevision, "\(String(describing: error))")
        XCTAssertEqual(list.events, [])

        // Delete them: the Station does it, and credentials that didn't follow leave the group deleted.
        await groups.refresh()
        list.credentialsFollow = { _ in false }
        error = await delete(.delete)
        XCTAssertEqual(error as? AccountGroupsError, .deletedCredentialsNotUpdated)
        XCTAssertEqual(list.events.first, "confirm delete API")
        XCTAssertFalse(list.events.contains { $0.hasPrefix("move") })
        XCTAssertEqual(groups.groups, [])
    }

    func testGroupsThatCannotBeReadAreNotShown() async throws {
        let list = try GroupListFixture(), groups = AccountGroups(access: list.access)
        await groups.refresh()
        let (web, reason) = try created("Web", hosts: ["truck"])
        try await groups.saving.set(web, reason)
        XCTAssertEqual(groups.groups.count, 1)

        // Signed out: another account's groups aren't left on the page, and nothing is saved over them.
        list.signedOut = true
        await groups.refresh()
        XCTAssertEqual(groups.groups, [])
        XCTAssertEqual(groups.hostKeys, [])
        XCTAssertEqual(groups.unread, AtemCredentialServiceError.signedOut.localizedDescription)
        do {
            try await groups.saving.refresh()
            XCTFail("read the groups signed out")
        } catch { XCTAssertEqual(error as? AtemCredentialServiceError, .signedOut) }
        list.signedOut = false
        do {
            try await groups.saving.set(try created("api", hosts: ["truck"]).group, "create the group “api”")
            XCTFail("saved over a list the page hadn't read")
        } catch { XCTAssertTrue(error is StaleRevision, "\(error)") }
    }
}
