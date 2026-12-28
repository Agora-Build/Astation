import AstationRemote
import AtemClient
import CryptoKit
import XCTest
@testable import Menubar

/// The credential vectors' device list (mgr-1, P-256 secret 32 x 0x55, manages acct-1 with the host dev-1) and
/// two more hosts, Genie and Truck, whose messaging keys aren't on it. Its signer stands in for this Mac's: it
/// appends each change as mgr-1, with no prompt and no device check, and notes what a save asked of it.
@MainActor
final class ProjectListFixture {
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
    var refusal: Error?, projectRefusal: Error?
    /// Whether the credentials follow the entries after the list that ends at this seq.
    var credentialsFollow: (UInt64) -> Bool = { _ in true }
    /// Whether the owner confirms, and why the project's memory can't move.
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

    var access: AccountProjects.Access {
        AccountProjects.Access(
            list: { [unowned self] in
                guard !signedOut else { throw AtemCredentialServiceError.signedOut }
                return log.snapshot()
            },
            readRepos: { [unowned self] _, hash, _ in
                events.append("read repos")
                if let unreachable { throw unreachable }
                return documents[hash].map(RemoteProjectRepo.names)
            },
            saveRepos: { [unowned self] project, labels, _ in
                events.append("save repos " + labels.joined(separator: " "))
                if let unreachable { throw unreachable }
                let hash = try projectReposBuild(projectId: project, labels: labels).reposHash
                documents[hash] = labels
                return hash
            },
            hostKey: { [unowned self] host, head in
                events.append("ask \(host) for its key at \(head.seq)")
                guard linked.contains(host) else { throw AccountProjectsError.hostNotConnected(host) }
                return try key(host)
            },
            confirm: { [unowned self] reason, owner in
                events.append("confirm \(reason)")
                return await owner.answer { self.asked.append(reason); return self.confirms } != nil
            },
            moveToGlobal: { [unowned self] project in
                events.append("move the memory of \(log.project(projectId: project)?.name ?? project)")
                if let moveRefusal { throw moveRefusal }
            },
            sign: { [unowned self] change, keys, head, reason, owner in
                guard head == log.head() else { throw StaleRevision() }
                events.append("sign \((keys.map { $0.hostID + "’s key" } + ["the project"]).joined(separator: ", ")) at \(head.seq): \(reason)")
                if let refusal { throw refusal }
                _ = await owner.answer { self.asked.append(reason); return true }
                for key in keys { try append(key.initialAction(in: log, signedAt: now.wallMs)) }
                if let projectRefusal { throw projectRefusal }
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
final class AccountProjectsTests: XCTestCase {
    private let astation = "github.com/agora-build/astation", atem = "github.com/agora-build/atem"

    private func created(_ name: String, hosts: [String], repos: [String] = [], messaging: Bool = false,
        existing: [AccountProject] = []) throws -> (project: AccountProject, reason: String) {
        guard case .save(let project, let reason) = ProjectPage.create(name: name, hosts: hosts, repos: repos, messaging: messaging,
            existing: existing) else {
            XCTFail("the page refused the project")
            throw CancellationError()
        }
        return (project, reason)
    }

    func testThePageShowsTheListsProjectsWithTheirReposAndTheHostsWhoseKeyIsOnIt() async throws {
        let list = try ProjectListFixture(), projects = AccountProjects(access: list.access)
        await projects.refresh()
        XCTAssertEqual(projects.projects, [])
        XCTAssertEqual(projects.hostKeys, [])

        // Saved on another device: the page shows them when it appears again, by name.
        let web = try created("Web", hosts: ["dev-1", "truck"], repos: [atem, astation]).project
        let hash = try projectReposBuild(projectId: web.id, labels: web.repos).reposHash
        list.documents[hash] = web.repos
        try list.append(RemoteMessagingProjectChange.set(ProjectInfo(id: web.id, name: "Web", address: "Web",
            hosts: ["dev-1", "truck"], messaging: false, reposHash: hash)).action(in: list.log, signedAt: list.now.wallMs))
        try list.append(list.key("truck").initialAction(in: list.log, signedAt: list.now.wallMs))
        let api = try created("api", hosts: ["truck"]).project
        try list.append(RemoteMessagingProjectChange.set(ProjectInfo(id: api.id, name: "api", address: "api", hosts: ["truck"],
            messaging: false, reposHash: nil)).action(in: list.log, signedAt: list.now.wallMs))
        await projects.refresh()
        let head = list.log.head().hash
        XCTAssertEqual(projects.projects, [
            AccountProject(id: api.id, name: "api", address: "api", hosts: ["truck"], messaging: false, repos: [], revision: head),
            AccountProject(id: web.id, name: "Web", address: "Web", hosts: ["dev-1", "truck"], messaging: false,
                repos: [astation, atem], revision: head)])
        XCTAssertEqual(projects.hostKeys, ["truck"])

        // A document never changes under its hash, so it is read once.
        list.events = []
        try await projects.saving.refresh()
        XCTAssertEqual(list.events, [])
    }

    func testAProjectWasCreatedWhenItWasFirstSaved() async throws {
        let list = try ProjectListFixture(), projects = AccountProjects(access: list.access)
        let web = try created("Web", hosts: ["truck"]).project, first = list.now.wallMs - 60_000
        func entry(_ name: String, signedAt: UInt64) throws -> String {
            try RemoteMessagingProjectChange.set(ProjectInfo(id: web.id, name: name, address: name, hosts: ["truck"], messaging: false,
                reposHash: nil)).action(in: list.log, signedAt: signedAt)
        }
        try list.append(entry("Web", signedAt: first), earlier: 60_000)
        try list.append(entry("Site", signedAt: list.now.wallMs))
        await projects.refresh()
        XCTAssertEqual(projects.projects.map(\.name), ["Site"])
        XCTAssertEqual(projects.created, [web.id: Date(timeIntervalSince1970: Double(first) / 1_000)], "a rename keeps the date")
    }

    func testASaveSignsEachMissingKeyWithTheProjectUnderItsReason() async throws {
        let list = try ProjectListFixture(), projects = AccountProjects(access: list.access)
        await projects.refresh()
        let (builders, reason) = try created("Builders", hosts: ["truck", "genie"], repos: [astation], messaging: true)
        XCTAssertEqual(reason, "create the project “Builders”")
        let seq = list.log.head().seq

        try await projects.saving.set(builders, reason)
        XCTAssertEqual(list.events, [
            "save repos \(astation)",
            "ask genie for its key at \(seq)", "ask truck for its key at \(seq)",
            "sign genie’s key, truck’s key, the project at \(seq): \(reason)", "credentials follow"])
        XCTAssertEqual(list.asked, [reason])
        let saved = try XCTUnwrap(list.log.project(projectId: builders.id))
        XCTAssertEqual(saved.hosts, ["genie", "truck"], "sorted, as the entry signs them")
        XCTAssertTrue(saved.messaging)
        XCTAssertEqual(list.documents[try XCTUnwrap(saved.reposHash)], [astation])
        XCTAssertEqual(projects.hostKeys, ["genie", "truck"])
        XCTAssertEqual(projects.projects.map(\.name), ["Builders"])
        XCTAssertEqual(projects.projects.first?.repos, [astation])
        XCTAssertEqual(projects.projects.first?.revision, list.log.head().hash)

        // With every key on the list the project is the only entry, and the same repos keep their document.
        list.events = []
        let shown = try XCTUnwrap(projects.projects.first)
        guard case .save(let renamed, let renameReason) = ProjectPage.rename(shown, to: "Makers", existing: projects.projects) else {
            return XCTFail("the page refused the name")
        }
        try await projects.saving.set(renamed, renameReason)
        XCTAssertEqual(list.events, ["sign the project at \(seq + 3): rename Builders to Makers", "credentials follow"])
        XCTAssertEqual(list.log.project(projectId: builders.id)?.reposHash, saved.reposHash)
        XCTAssertEqual(list.log.project(projectId: builders.id)?.address, "Makers")
    }

    func testAProjectWithoutMessagingAsksNoHostForItsKey() async throws {
        let list = try ProjectListFixture(), projects = AccountProjects(access: list.access)
        await projects.refresh()
        let (web, reason) = try created("Web", hosts: ["truck", "dev-1"])
        try await projects.saving.set(web, reason)
        XCTAssertEqual(list.events, ["sign the project at \(list.log.head().seq - 1): \(reason)", "credentials follow"])
        XCTAssertEqual(try list.lastAction()["action"] as? String, "project_set")
        XCTAssertEqual(list.log.project(projectId: web.id), ProjectInfo(id: web.id, name: "Web", address: "Web",
            hosts: ["dev-1", "truck"], messaging: false, reposHash: nil))
        XCTAssertEqual(projects.hostKeys, [])
    }

    func testReposGetANewDocumentOnlyWhenTheyChange() async throws {
        let list = try ProjectListFixture(), projects = AccountProjects(access: list.access)
        await projects.refresh()
        let (web, reason) = try created("Web", hosts: ["truck"], repos: [astation])
        try await projects.saving.set(web, reason)
        let first = try XCTUnwrap(list.log.project(projectId: web.id)?.reposHash)

        var shown = try XCTUnwrap(projects.projects.first)
        shown.repos = [astation, atem]
        list.events = []
        try await projects.saving.set(shown, "update Web")
        let second = try XCTUnwrap(list.log.project(projectId: web.id)?.reposHash)
        XCTAssertNotEqual(second, first)
        XCTAssertEqual(list.documents[second], [astation, atem])
        XCTAssertEqual(list.events.first, "save repos \(astation) \(atem)")

        // A project left with no repos has no document.
        shown = try XCTUnwrap(projects.projects.first)
        XCTAssertEqual(shown.repos, [astation, atem])
        shown.repos = []
        list.events = []
        try await projects.saving.set(shown, "update Web")
        XCTAssertEqual(list.events, ["sign the project at \(list.log.head().seq - 1): update Web", "credentials follow"])
        XCTAssertEqual(list.log.project(projectId: web.id)?.reposHash, .some(nil))
        XCTAssertEqual(projects.projects.first?.repos, [])
    }

    /// The account's directory names a repo as Git spells it: the next save keeps that in the project, and a device that
    /// can't read the directory shows it from there.
    func testASaveKeepsTheReposAsGitSpellsThem() async throws {
        RepoLabels.shared.byKey = [:]
        defer { RepoLabels.shared.byKey = [:] }
        let list = try ProjectListFixture(), projects = AccountProjects(access: list.access)
        await projects.refresh()
        let (web, reason) = try created("Web", hosts: ["truck"], repos: [astation, atem])
        try await projects.saving.set(web, reason)
        let first = try XCTUnwrap(list.log.project(projectId: web.id)?.reposHash)
        XCTAssertEqual(list.documents[first], [astation, atem], "no name is known yet")

        RepoLabels.shared.add([astation: "github.com/Agora-Build/Astation"])
        var shown = try XCTUnwrap(projects.projects.first)
        shown.name = "Site"
        try await projects.saving.set(shown, "rename Web to Site")
        let second = try XCTUnwrap(list.log.project(projectId: web.id)?.reposHash)
        XCTAssertEqual(list.documents[second], ["github.com/Agora-Build/Astation", atem])
        XCTAssertEqual(projects.projects.first?.repos, [astation, atem], "the page and the credentials use the keys")

        // Another Mac, whose directory isn't read: the project's own names show, and a save keeps them.
        RepoLabels.shared.byKey = [:]
        let other = AccountProjects(access: list.access)
        await other.refresh()
        XCTAssertEqual(AccountProject.shortName(repo: astation), "Agora-Build/Astation")
        shown = try XCTUnwrap(other.projects.first)
        shown.hosts = ["genie", "truck"]
        try await other.saving.set(shown, "add Genie")
        XCTAssertEqual(list.log.project(projectId: web.id)?.reposHash, second)
    }

    func testAHostReadsItsProjectsScopesAndTheirRepos() async throws {
        let list = try ProjectListFixture(), projects = AccountProjects(access: list.access)
        await projects.refresh()
        let (web, webReason) = try created("Web", hosts: ["truck", "genie"], repos: [atem, astation])
        try await projects.saving.set(web, webReason)
        let (other, otherReason) = try created("Other", hosts: ["genie"])
        try await projects.saving.set(other, otherReason)

        func scopes(_ projects: AccountProjects, _ host: String) async throws -> [String] {
            try await projects.places(readBy: host).map { [$0.scope, $0.id].compactMap { $0 }.joined(separator: " ") }
        }
        let fresh = AccountProjects(access: list.access)
        let truck = try await scopes(fresh, "truck")
        XCTAssertEqual(truck, ["repo \(astation)", "repo \(atem)", "project \(web.id)", "host truck", "global"])
        XCTAssertNil(fresh.revision, "the pages keep what they show")
        let alone = try await scopes(fresh, "dev-1")
        XCTAssertEqual(alone, ["host dev-1", "global"])

        list.unreachable = ProjectListFixture.Unreachable()
        do {
            _ = try await scopes(AccountProjects(access: list.access), "truck")
            XCTFail("left out the repos that can't be read")
        } catch { XCTAssertTrue(error is ProjectListFixture.Unreachable, "\(error)") }
    }

    func testReposThatCannotBeReadFailTheReadSoASaveNeverDropsThem() async throws {
        let list = try ProjectListFixture()
        let web = try created("Web", hosts: ["truck"], repos: [astation]).project
        let hash = try projectReposBuild(projectId: web.id, labels: web.repos).reposHash
        list.documents[hash] = web.repos
        try list.append(RemoteMessagingProjectChange.set(ProjectInfo(id: web.id, name: "Web", address: "Web", hosts: ["truck"],
            messaging: false, reposHash: hash)).action(in: list.log, signedAt: list.now.wallMs))

        // Shown without its repos, the project would be saved without them once the Station answers again.
        list.unreachable = ProjectListFixture.Unreachable()
        let projects = AccountProjects(access: list.access)
        await projects.refresh()
        XCTAssertEqual(projects.projects, [])
        XCTAssertEqual(projects.unread, ProjectListFixture.Unreachable().localizedDescription)

        // The Station answers, and keeps no copy.
        list.unreachable = nil
        list.documents = [:]
        await projects.refresh()
        XCTAssertEqual(projects.projects, [])
        XCTAssertEqual(projects.unread, RemoteProjectReposError.refused(404).localizedDescription)

        // Once they can be read they are shown, and a change to the hosts keeps their document.
        list.documents[hash] = web.repos
        await projects.refresh()
        XCTAssertNil(projects.unread)
        var shown = try XCTUnwrap(projects.projects.first)
        XCTAssertEqual(shown.repos, [astation])
        shown.hosts = ["truck", "dev-1"]
        try await projects.saving.set(shown, "update Web")
        XCTAssertEqual(list.log.project(projectId: web.id), ProjectInfo(id: web.id, name: "Web", address: "Web",
            hosts: ["dev-1", "truck"], messaging: false, reposHash: hash))
    }

    func testASaveIsRefusedAsStaleOnceTheListMoved() async throws {
        let list = try ProjectListFixture(), projects = AccountProjects(access: list.access)
        await projects.refresh()
        let (web, reason) = try created("Web", hosts: ["truck"], repos: [astation])
        try await projects.saving.set(web, reason)
        let shown = try XCTUnwrap(projects.projects.first)

        // Another device changes the list after the page read it.
        try list.append(["action": "remove_host", "host_id": "genie"])
        list.events = []
        let (api, apiReason) = try created("api", hosts: ["truck"], existing: projects.projects)
        for (project, reason) in [(shown, "update Web"), (api, apiReason)] {
            do {
                try await projects.saving.set(project, reason)
                XCTFail("saved over a list the page hadn't read")
            } catch { XCTAssertTrue(error is StaleRevision, "\(error)") }
        }
        XCTAssertEqual(list.events, [], "nothing is stored, asked or signed")

        // The page reads the list again, as it does after a stale save, and the change goes through.
        try await projects.saving.refresh()
        try await projects.saving.set(try XCTUnwrap(projects.projects.first), "update Web")
        XCTAssertEqual(list.events, ["sign the project at \(list.log.head().seq - 1): update Web", "credentials follow"])
    }

    func testAHostWithNoLinkStopsTheSaveBeforeAnythingIsConfirmed() async throws {
        let list = try ProjectListFixture(), projects = AccountProjects(access: list.access)
        list.linked = ["genie"]
        await projects.refresh()
        let (builders, reason) = try created("Builders", hosts: ["genie", "truck"], messaging: true)
        let seq = list.log.head().seq
        do {
            try await projects.saving.set(builders, reason)
            XCTFail("saved without Truck's key")
        } catch {
            XCTAssertEqual(error as? AccountProjectsError, .hostNotConnected("truck"))
            XCTAssertEqual(error.localizedDescription,
                "truck isn’t connected to this Mac, so its messaging key can’t be added. Connect it and try again.")
        }
        XCTAssertEqual(list.events, ["ask genie for its key at \(seq)", "ask truck for its key at \(seq)"])
        XCTAssertEqual(list.log.head().seq, seq)
    }

    func testAKeySignedBeforeTheProjectIsRefusedStaysAndThePageFollowsTheList() async throws {
        let list = try ProjectListFixture(), projects = AccountProjects(access: list.access)
        await projects.refresh()
        let (builders, reason) = try created("Builders", hosts: ["genie", "truck"], messaging: true)
        let seq = list.log.head().seq

        // The Station stops answering once both keys are signed.
        list.projectRefusal = RemoteDeviceCheck.Blocker.station
        do {
            try await projects.saving.set(builders, reason)
            XCTFail("saved a project that wasn't signed")
        } catch { XCTAssertEqual(error as? RemoteDeviceCheck.Blocker, .station) }
        XCTAssertEqual(list.log.head().seq, seq + 2)
        XCTAssertEqual(projects.hostKeys, ["genie", "truck"])
        XCTAssertEqual(projects.projects, [])
        XCTAssertEqual(list.events.last, "sign genie’s key, truck’s key, the project at \(seq): \(reason)",
            "the credentials have no project to follow")

        // The next try isn't stale, and asks for no key again.
        list.projectRefusal = nil
        list.events = []
        try await projects.saving.set(builders, reason)
        XCTAssertEqual(list.events, ["sign the project at \(seq + 2): \(reason)", "credentials follow"])
        XCTAssertEqual(projects.projects.map(\.name), ["Builders"])
    }

    func testAProjectWhoseCredentialsDidNotFollowIsSavedAndTheOwnerIsTold() async throws {
        let list = try ProjectListFixture(), projects = AccountProjects(access: list.access)
        await projects.refresh()
        let (builders, reason) = try created("Builders", hosts: ["genie", "truck"], messaging: true)
        let seq = list.log.head().seq

        // A key's entry the credentials didn't follow ends nothing: the project's grants cover it.
        list.credentialsFollow = { $0 >= seq + 2 }
        try await projects.saving.set(builders, reason)

        list.credentialsFollow = { _ in false }
        var shown = try XCTUnwrap(projects.projects.first)
        shown.hosts = ["truck"]
        do {
            try await projects.saving.set(shown, "update Builders")
            XCTFail("said nothing of the credentials")
        } catch {
            XCTAssertEqual(error as? AccountProjectsError, .credentialsNotUpdated)
            XCTAssertEqual(error.localizedDescription,
                "The project is saved, but its hosts’ access to credentials wasn’t fully updated. Open Credentials to finish.")
        }
        XCTAssertEqual(list.log.project(projectId: builders.id)?.hosts, ["truck"])
        XCTAssertEqual(projects.projects.first?.hosts, ["truck"], "the page shows the project as it was saved")
        XCTAssertEqual(projects.projects.first?.revision, list.log.head().hash)
    }

    func testAConfirmationTheOwnerDeclinesEndsTheSave() async throws {
        let list = try ProjectListFixture(), projects = AccountProjects(access: list.access)
        await projects.refresh()
        let (builders, reason) = try created("Builders", hosts: ["genie", "truck"], messaging: true)
        let seq = list.log.head().seq
        list.refusal = CancellationError()
        do {
            try await projects.saving.set(builders, reason)
            XCTFail("saved without the owner")
        } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertEqual(list.events.suffix(1), ["sign genie’s key, truck’s key, the project at \(seq): \(reason)"])
        XCTAssertEqual(list.log.head().seq, seq)
    }

    /// The project chosen on the safety-code sheet: its save is an ordinary one, under the pairing's own answer.
    func testAHostJustPairedIsAddedToItsProjectAsItNowIs() async throws {
        let list = try ProjectListFixture(), projects = AccountProjects(access: list.access)
        await projects.refresh()
        let (builders, reason) = try created("Builders", hosts: ["genie", "truck"], repos: [astation], messaging: true)
        try await projects.saving.set(builders, reason)
        // The host pairs, and another device renamed the project after the page read it.
        try list.pair("studio")
        list.linked.insert("studio")
        let hash = try XCTUnwrap(list.log.project(projectId: builders.id)?.reposHash)
        try list.append(RemoteMessagingProjectChange.set(ProjectInfo(id: builders.id, name: "Makers", address: "Makers",
            hosts: ["genie", "truck"], messaging: true, reposHash: hash)).action(in: list.log, signedAt: list.now.wallMs))
        list.events = []
        list.asked = []

        let seq = list.log.head().seq, owner = OwnerConfirmation(at: 1_000, now: { 25_999 })
        try await projects.add("studio", to: builders.id, reason: "add studio to Makers", owner: owner)
        XCTAssertEqual(list.events, ["credentials follow", "ask studio for its key at \(seq)",
            "sign studio’s key, the project at \(seq): add studio to Makers", "credentials follow"])
        XCTAssertEqual(list.asked, [], "the pairing's answer counts for it")
        XCTAssertEqual(list.log.project(projectId: builders.id), ProjectInfo(id: builders.id, name: "Makers", address: "Makers",
            hosts: ["genie", "studio", "truck"], messaging: true, reposHash: hash))
        XCTAssertEqual(projects.projects.map(\.hosts), [["genie", "studio", "truck"]])

        // Paired again, it is still in its project.
        list.events = []
        try await projects.add("studio", to: builders.id, reason: "add studio to Makers", owner: owner)
        XCTAssertEqual(list.events, ["credentials follow"])
    }

    func testAPairingAnswerOlderThan25SecondsIsAskedForOnceMore() async throws {
        let list = try ProjectListFixture(), projects = AccountProjects(access: list.access)
        await projects.refresh()
        let (web, reason) = try created("Web", hosts: ["genie"])
        try await projects.saving.set(web, reason)
        list.asked = []
        try await projects.add("truck", to: web.id, reason: "add truck to Web", owner: OwnerConfirmation(at: 1_000, now: { 26_000 }))
        XCTAssertEqual(list.asked, ["add truck to Web"])
        XCTAssertEqual(list.log.project(projectId: web.id)?.hosts, ["genie", "truck"])
    }

    func testAHostThatCouldNotBeAddedStaysPairedAndTheOwnerReadsWhy() async throws {
        let list = try ProjectListFixture(), projects = AccountProjects(access: list.access)
        await projects.refresh()
        let (web, reason) = try created("Web", hosts: ["genie"])
        try await projects.saving.set(web, reason)
        let title = "Couldn’t Add Mac Studio to Web", text = "Mac Studio is paired, but it wasn’t added to Web."
        func notice(_ id: String) async -> (title: String, text: String)? {
            do {
                try await projects.add("truck", to: id, reason: "add truck to Web", owner: OwnerConfirmation(at: 1_000, now: { 1_000 }))
                return nil
            } catch { return ProjectPage.notAdded("Mac Studio", to: "Web", error) }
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
        told = await notice("another-project")
        XCTAssertEqual(told?.text, text + " " + StaleRevision.text)
        XCTAssertEqual(list.log.project(projectId: web.id)?.hosts, ["genie"])

        // Added, with credentials that didn't follow: the notice doesn't say it is missing.
        list.credentialsFollow = { _ in false }
        told = await notice(web.id)
        XCTAssertEqual(told?.title, AtemCredentialService.notUpdatedTitle)
        XCTAssertEqual(told?.text, AccountProjectsError.credentialsNotUpdated.localizedDescription)
        XCTAssertEqual(list.log.project(projectId: web.id)?.hosts, ["genie", "truck"])
    }

    func testADeletedProjectsMemoryMovesAfterTheOwnerConfirmsAndBeforeItsRemovalIsSigned() async throws {
        let list = try ProjectListFixture(), projects = AccountProjects(access: list.access)
        await projects.refresh()
        for name in ["Web", "api"] {
            let (project, reason) = try created(name, hosts: ["truck"])
            try await projects.saving.set(project, reason)
        }
        func delete(_ memory: ProjectMemory) async -> Error? {
            list.events = []
            list.asked = []
            do {
                let project = try XCTUnwrap(projects.projects.last)
                try await projects.saving.remove(project, memory, "delete \(project.name)")
                return nil
            } catch { return error }
        }

        // Nothing changes before the owner's answer.
        list.confirms = false
        var error = await delete(.moveToGlobal)
        XCTAssertTrue(error is CancellationError, "\(String(describing: error))")
        XCTAssertEqual(list.events, ["confirm delete Web"])

        // Memory that can't move keeps the project.
        list.confirms = true
        list.moveRefusal = RemoteRowsError.notMoved("The Station refused the vault request (409).")
        error = await delete(.moveToGlobal)
        XCTAssertEqual(error?.localizedDescription,
            "The project wasn’t deleted because its memory couldn’t be moved. The Station refused the vault request (409).")
        XCTAssertEqual(list.events, ["confirm delete Web", "move the memory of Web"])
        XCTAssertEqual(projects.projects.map(\.name), ["api", "Web"])

        list.moveRefusal = nil
        let web = try XCTUnwrap(projects.projects.last), seq = list.log.head().seq
        error = await delete(.moveToGlobal)
        XCTAssertNil(error)
        XCTAssertEqual(list.events, ["confirm delete Web", "move the memory of Web", "sign the project at \(seq): delete Web", "credentials follow"])
        XCTAssertEqual(list.asked, ["delete Web"], "one answer covers it all")
        XCTAssertEqual(try list.lastAction()["action"] as? String, "project_remove")
        XCTAssertEqual(try list.lastAction()["project_id"] as? String, web.id)
        XCTAssertEqual(projects.projects.map(\.name), ["api"])

        // Another device changed the list since the page read it.
        let api = try XCTUnwrap(projects.projects.last)
        try list.append(projectSetAction(project: ProjectInfo(id: api.id, name: "API", address: "api", hosts: ["truck"], messaging: false,
            reposHash: nil), signedAt: list.now.wallMs))
        error = await delete(.delete)
        XCTAssertTrue(error is StaleRevision, "\(String(describing: error))")
        XCTAssertEqual(list.events, [])

        // Delete them: the Station does it, and credentials that didn't follow leave the project deleted.
        await projects.refresh()
        list.credentialsFollow = { _ in false }
        error = await delete(.delete)
        XCTAssertEqual(error as? AccountProjectsError, .deletedCredentialsNotUpdated)
        XCTAssertEqual(list.events.first, "confirm delete API")
        XCTAssertFalse(list.events.contains { $0.hasPrefix("move") })
        XCTAssertEqual(projects.projects, [])
    }

    func testProjectsThatCannotBeReadAreNotShown() async throws {
        let list = try ProjectListFixture(), projects = AccountProjects(access: list.access)
        await projects.refresh()
        let (web, reason) = try created("Web", hosts: ["truck"])
        try await projects.saving.set(web, reason)
        XCTAssertEqual(projects.projects.count, 1)

        // Signed out: another account's projects aren't left on the page, and nothing is saved over them.
        list.signedOut = true
        await projects.refresh()
        XCTAssertEqual(projects.projects, [])
        XCTAssertEqual(projects.hostKeys, [])
        XCTAssertEqual(projects.unread, AtemCredentialServiceError.signedOut.localizedDescription)
        do {
            try await projects.saving.refresh()
            XCTFail("read the projects signed out")
        } catch { XCTAssertEqual(error as? AtemCredentialServiceError, .signedOut) }
        list.signedOut = false
        do {
            try await projects.saving.set(try created("api", hosts: ["truck"]).project, "create the project “api”")
            XCTFail("saved over a list the page hadn't read")
        } catch { XCTAssertTrue(error is StaleRevision, "\(error)") }
    }
}
