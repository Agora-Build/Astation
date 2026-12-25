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
    private let channels = ["genie": Curve25519.Signing.PrivateKey(), "truck": Curve25519.Signing.PrivateKey()]
    /// The documents the Station keeps, by `repos_hash`.
    var documents: [String: [String]] = [:]
    /// Why the Station can't be read; nil while it can.
    var unreachable: Error?
    var signedOut = false
    /// Hosts with a verified link to this Mac.
    var linked: Set<String> = ["genie", "truck"]
    /// What the signer answers in place of signing a host's key, or the project.
    var keyRefusal: Error?, projectRefusal: Error?
    /// Whether the credentials follow the entries after the list that ends at this seq.
    var credentialsFollow: (UInt64) -> Bool = { _ in true }
    /// What a save did, in order.
    var events: [String] = []

    init() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("relay-server/src/credentials/fixtures/device-list-v1.json")
        let file = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let entries = try (file["entries"] as! [[String: Any]]).map {
            String(decoding: try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
        }
        now = HostClock(wallMs: ((file["now"] as! [String: Any])["wall_ms"] as! NSNumber).uint64Value, monoMs: 1000, bootId: "boot-1")
        log = try MembershipLog.verify(accountId: "acct-1", genesisHash: file["genesis_hash"] as! String, entries: entries, now: now)
        for (host, channel) in channels.sorted(by: { $0.key < $1.key }) {
            try append(["action": "add_host", "host": ["host_id": host, "host_trust_gen": 1,
                "host_key": ["alg": "ed25519", "pub": Self.base64URL(channel.publicKey.rawRepresentation)]]])
        }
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
                return documents[hash]
            },
            saveRepos: { [unowned self] project, repos, _ in
                events.append("save repos " + repos.joined(separator: " "))
                if let unreachable { throw unreachable }
                let hash = try projectReposBuild(projectId: project, repos: repos).reposHash
                documents[hash] = repos
                return hash
            },
            hostKey: { [unowned self] host, head in
                events.append("ask \(host) for its key at \(head.seq)")
                guard linked.contains(host) else { throw AccountProjectsError.hostNotConnected(host) }
                return try key(host)
            },
            sign: { [unowned self] change, head, reason in
                guard head == log.head() else { throw StaleRevision() }
                switch change {
                case .enrollKey(let host, _):
                    events.append("sign \(host)’s key at \(head.seq): \(reason)")
                    if let keyRefusal { throw keyRefusal }
                case .project:
                    events.append("sign the project at \(head.seq): \(reason)")
                    if let projectRefusal { throw projectRefusal }
                }
                try append(change.action(log: log, signedAt: now.wallMs))
                return log.snapshot()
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
        let hash = try projectReposBuild(projectId: web.id, repos: web.repos).reposHash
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

    func testASaveSignsEachMissingKeyThenTheProjectAndTheOwnerConfirmsItsReasonForEach() async throws {
        let list = try ProjectListFixture(), projects = AccountProjects(access: list.access)
        await projects.refresh()
        let (builders, reason) = try created("Builders", hosts: ["truck", "genie"], repos: [astation], messaging: true)
        XCTAssertEqual(reason, "create the project “Builders”")
        let seq = list.log.head().seq

        try await projects.saving.set(builders, reason)
        XCTAssertEqual(list.events, [
            "save repos \(astation)",
            "ask genie for its key at \(seq)", "ask truck for its key at \(seq)",
            "sign genie’s key at \(seq): \(reason)", "credentials follow",
            "sign truck’s key at \(seq + 1): \(reason)", "credentials follow",
            "sign the project at \(seq + 2): \(reason)", "credentials follow"])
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

    func testReposThatCannotBeReadFailTheReadSoASaveNeverDropsThem() async throws {
        let list = try ProjectListFixture()
        let web = try created("Web", hosts: ["truck"], repos: [astation]).project
        let hash = try projectReposBuild(projectId: web.id, repos: web.repos).reposHash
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

        // The device check refuses the project once both keys are signed.
        list.projectRefusal = RemoteVerifierGateError.invalidRoster
        do {
            try await projects.saving.set(builders, reason)
            XCTFail("saved a project its device check refused")
        } catch { XCTAssertEqual(error as? RemoteVerifierGateError, .invalidRoster) }
        XCTAssertEqual(list.log.head().seq, seq + 2)
        XCTAssertEqual(projects.hostKeys, ["genie", "truck"])
        XCTAssertEqual(projects.projects, [])
        XCTAssertEqual(list.events.last, "sign the project at \(seq + 2): \(reason)", "the credentials have no project to follow")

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
                "The project is saved, but its hosts’ access to credentials wasn’t fully updated.")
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
        list.keyRefusal = CancellationError()
        do {
            try await projects.saving.set(builders, reason)
            XCTFail("saved without the owner")
        } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertEqual(list.events.suffix(1), ["sign genie’s key at \(seq): \(reason)"])
        XCTAssertEqual(list.log.head().seq, seq)
    }

    func testDeleteSaysItIsNotAvailableYet() async throws {
        let list = try ProjectListFixture(), projects = AccountProjects(access: list.access)
        await projects.refresh()
        let (web, reason) = try created("Web", hosts: ["truck"])
        try await projects.saving.set(web, reason)
        list.events = []
        do {
            try await projects.saving.remove(try XCTUnwrap(projects.projects.first), .moveToGlobal, "delete Web")
            XCTFail("deleted a project")
        } catch {
            XCTAssertEqual(error as? AccountProjectsError, .cannotDelete)
            XCTAssertEqual(error.localizedDescription, "Deleting a project isn’t available yet.")
        }
        XCTAssertEqual(list.events, [])
        XCTAssertEqual(projects.projects.map(\.name), ["Web"])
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
