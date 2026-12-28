import AstationRemote
import Observation
import XCTest
@testable import Menubar

final class ProjectsPageTests: XCTestCase {
    private let truck = ProjectHost(id: "Truck-1a2b", name: "Truck", label: "Truck (Truck-1a2b)", pairing: "Paired on Truck",
        status: .connected, hasKey: true)
    private let genie = ProjectHost(id: "Genie-3c4d", name: "Genie", label: "Genie (Genie-3c4d)", pairing: "Paired on Truck",
        status: .available, hasKey: false)
    private let mini = ProjectHost(id: "Mini-5e6f", name: "Mac mini", label: "Mac mini (Mini-5e6f)", pairing: "Paired on Wraith",
        status: .connecting, hasKey: false)
    private let runner = ProjectHost(id: "CI-7a8b", name: "CI Runner", label: "CI Runner (CI-7a8b)", pairing: "Paired on Truck",
        status: .offline, hasKey: true)
    private let laptop = ProjectHost(id: "Old-9c0d", name: "Old Laptop", label: "Old Laptop (Old-9c0d)",
        pairing: "Paired on another device", status: .offline, hasKey: false)
    private var hosts: [ProjectHost] { [truck, genie, mini, runner, laptop] }
    private let astation = "github.com/agora-build/astation", atem = "github.com/agora-build/atem"

    /// What each host's workspace listing said.
    private func seen(_ byHost: [String: [String]]) -> RemoteSeenRepos {
        var seen = RemoteSeenRepos()
        for (host, repos) in byHost { seen.read(["workspaces": repos.map { ["project": $0] }], from: host) }
        return seen
    }

    private func project(_ name: String = "truck-genie", hosts: [String] = ["Truck-1a2b", "Genie-3c4d"], messaging: Bool = true,
        repos: [String] = ["github.com/agora-build/astation"]) -> AccountProject {
        AccountProject(id: "p-" + name, name: name, address: AccountProject.address(from: name) ?? "", hosts: hosts,
            messaging: messaging, repos: repos)
    }

    // MARK: - The project

    func testAProjectSaysItsHostsAndMessaging() {
        XCTAssertEqual(project().summary, "2 hosts · Messaging on")
        XCTAssertEqual(project(hosts: ["Truck-1a2b"], messaging: false).summary, "1 host · Messaging off")
        XCTAssertEqual(project().detail, "2 hosts · 1 repo")
        XCTAssertEqual(project(hosts: [], repos: []).detail, "0 hosts · 0 repos")
        let utc = TimeZone(identifier: "UTC")!
        let style = Date.FormatStyle(locale: Locale(identifier: "en_US"), timeZone: utc)
        let created = Date(timeIntervalSince1970: 1_797_768_000), now = created.addingTimeInterval(86_400)
        XCTAssertEqual(ProjectPage.detail(project(), created: created, now: now, style: style), "Created Dec 20 · 2 hosts · 1 repo")
        XCTAssertEqual(ProjectPage.detail(project(), created: created, now: now.addingTimeInterval(86_400 * 30), style: style),
            "Created Dec 20, 2026 · 2 hosts · 1 repo")
        XCTAssertEqual(ProjectPage.detail(project(), created: nil), "2 hosts · 1 repo")
    }

    func testTheAddressIsTheNamesAsciiLettersAndDigitsJoinedByHyphens() {
        XCTAssertEqual(AccountProject.address(from: "truck-genie"), "truck-genie")
        XCTAssertEqual(AccountProject.address(from: "  Astation app (v2)! "), "Astation-app-v2")
        XCTAssertEqual(AccountProject.address(from: "Portal — 発売 2027"), "Portal-2027")
        XCTAssertEqual(AccountProject.address(from: String(repeating: "a", count: 31) + " bcd"), String(repeating: "a", count: 31),
            "32 characters at most, and no hyphen left at the end")
        XCTAssertEqual(AccountProject.address(from: String(repeating: "a", count: 40))?.count, 32)
        XCTAssertNil(AccountProject.address(from: "発売"), "nothing a sender could type")
        XCTAssertNil(AccountProject.address(from: "Astation"), "reserved for messages to Astation, in any case")
        XCTAssertEqual(AccountProject.address(from: "Astation 2"), "Astation-2")
    }

    func testARepoKeyIsWhatTheSharedCoreMakesOfARemote() {
        XCTAssertEqual(AccountProject.repo("git@github.com:Agora-Build/Atem.git"), atem, "the contract's example")
        XCTAssertEqual(AccountProject.repo(" https://github.com/Agora-Build/Astation.git "), astation)
        XCTAssertEqual(AccountProject.repo("github.com/agora-build/astation"), astation, "typed with no scheme")
        XCTAssertEqual(AccountProject.repo("git@github.com:org/repo"), "github.com/org/repo", "an scp-style remote")
        XCTAssertEqual(AccountProject.repo("ssh://git@github.com:2222/Org/Repo.git"), "github.com/org/repo", "no port")
        XCTAssertEqual(AccountProject.repo("https://git.example.com:8443/Team/Tool/"), "git.example.com/team/tool",
            "no port and no slash at the end")
        XCTAssertEqual(AccountProject.repo("https://github.com/org/repo.git/"), "github.com/org/repo")
        XCTAssertEqual(AccountProject.repo("github.com/org/repo.git/"), "github.com/org/repo")
        XCTAssertEqual(AccountProject.repo("http://git.example.com/Team/Tool"), "git.example.com/team/tool")
        XCTAssertEqual(AccountProject.repo(astation), astation, "a key stays as it is")
        for nonsense in ["not a remote", "  ", "https://", "x", "github.com", "github.com/org/re po"] {
            XCTAssertNil(AccountProject.repo(nonsense), nonsense)
        }
        XCTAssertNil(AccountProject.repo("local:astation"), "a folder with no remote is no project repo")
        XCTAssertNil(AccountProject.repo(" Local:astation"))
        XCTAssertEqual(ProjectPage.badRepo, "Enter a Git remote such as github.com/owner/repo.")
        XCTAssertEqual(AccountProject.shortName(repo: astation), "agora-build/astation")
        XCTAssertEqual(AccountProject.shortName(repo: "git.example.com/team/tool"), "git.example.com/team/tool")
    }

    func testARepoIsShownAsGitSpellsItAndSavedByItsKey() {
        defer { RepoLabels.shared.byKey = [:] }
        let tool = "git.example.com/team/tool"
        var followed = false
        withObservationTracking { _ = AccountProject.shortName(repo: astation) } onChange: { followed = true }
        RepoLabels.shared.byKey = [astation: "github.com/Agora-Build/Astation", tool: "git.example.com/Team/Tool"]
        XCTAssertTrue(followed, "an open page shows the names once they are read")

        XCTAssertEqual(AccountProject.shortName(repo: astation), "Agora-Build/Astation")
        XCTAssertEqual(AccountProject.shortName(repo: tool), "git.example.com/Team/Tool")
        XCTAssertEqual(AccountProject.shortName(repo: atem), "agora-build/atem", "one with no name known")
        XCTAssertEqual(ProjectPage.repoDetail(astation, ticked: ["Truck-1a2b"], hosts: hosts, seen: seen(["Truck-1a2b": [astation]])),
            "github.com/Agora-Build/Astation · checked out on Truck")
        XCTAssertEqual(ProjectPage.example(project(), ticked: project().hosts, repos: [astation]), "truck-genie/Genie-3c4d/Astation")

        guard case .save(let created, _) = ProjectPage.create(name: "Site", hosts: [], repos: [astation], messaging: false, existing: [])
        else { return XCTFail("not saved") }
        XCTAssertEqual(created.repos, [astation])

        // A project saved before its repo's name was known never undoes it.
        RepoLabels.shared.add([astation: astation, atem: "github.com/Agora-Build/Atem"])
        XCTAssertEqual(AccountProject.shortName(repo: astation), "Agora-Build/Astation")
        XCTAssertEqual(AccountProject.shortName(repo: atem), "Agora-Build/Atem")
    }

    func testCredentialsInARemoteNeverReachThePage() {
        let key = AccountProject.repo("https://user:TOKEN@github.com/Org/Repo.git")
        XCTAssertEqual(key, "github.com/org/repo")
        XCTAssertNil(AccountProject.repo("user:TOKEN@github.com/org/repo.git"),
            "with no scheme the core reads an scp remote, and its key would hold the token")

        let project = project()
        var draft = ProjectDraft()
        draft.keep(repo: key ?? "", true, in: project)
        let save = ProjectSave(project, draft: draft, mode: .changes, hosts: hosts)
        let shown = [AccountProject.shortName(repo: key ?? ""), ProjectPage.badRepo, ProjectPage.unsaved(draft, hosts: hosts) ?? "",
            ProjectPage.repoDetail(key ?? "", ticked: project.hosts, hosts: hosts, seen: seen(["Truck-1a2b": [key ?? ""]])),
            ProjectPage.example(project, ticked: project.hosts, repos: [key ?? ""]) ?? "", save.text, save.reason]
            + save.lines.map(\.title) + save.project.repos
        for text in shown {
            XCTAssertFalse(text.lowercased().contains("token") || text.contains("user"), text)
        }
        XCTAssertEqual(save.project.repos, [astation, "github.com/org/repo"])
    }

    func testAKeyTheCoreCouldNotPlaceIsRefused() {
        XCTAssertNil(AccountProject.repo("https://github.com/org/repo.git?x=1#frag"))
        XCTAssertNil(AccountProject.repo("file:///Users/someone/repo"))
        XCTAssertNil(AccountProject.repo("user:secret@github.com/org/repo.git"))
        XCTAssertEqual(AccountProject.repo("https://github.com:443/org/repo/"), "github.com/org/repo")
    }

    func testOnlyReposAProjectCanHoldAreSuggested() {
        var seen = seen(["Truck-1a2b": [atem], "Genie-3c4d": ["local:scratch", atem], "Mini-5e6f": []])
        seen.named = [astation]
        XCTAssertEqual(seen.repos, [astation, atem], "a folder with no remote isn't offered")
        XCTAssertEqual(ProjectPage.seenOn(atem, hosts: hosts, seen: seen), "Seen on Truck, Genie")
        XCTAssertEqual(ProjectPage.seenOn(astation, hosts: hosts, seen: seen), "Used on your hosts", "nothing says on which")
    }

    // MARK: - Hosts

    func testAHostJoinsWithItsKeyOnFileOrWhileItCanGiveOne() {
        XCTAssertEqual(hosts.map(\.canJoin), [true, true, true, true, false])
        XCTAssertEqual(genie.detail, "Paired on Truck")
        XCTAssertEqual(laptop.detail, "Paired on another device · Connect it once to add it to a project")
        let unknown = ProjectHost(id: "h", name: "h", label: "h", pairing: "Paired on Truck", status: nil, hasKey: false)
        XCTAssertFalse(unknown.canJoin, "until Station answers, nothing says the host can give its key")
    }

    func testOnlyTheDeviceListsHostsAreProjectHosts() {
        let rows = [
            AtemClientListModel.HostRow(atemId: "Truck-1a2b", clientID: "relay-Truck-1a2b", label: "Truck (Truck-1a2b)",
                status: .connected, pairing: "Paired on Truck"),
            AtemClientListModel.HostRow(atemId: "Loose-0000", clientID: "socket-1", label: "Loose-0000", status: .connected),
            AtemClientListModel.HostRow(atemId: "Genie-3c4d", clientID: "station-Genie-3c4d", label: "Genie-3c4d", status: nil,
                pairing: "Paired on another device"),
        ]
        let hosts = ProjectHost.hosts(rows, name: { $0 == "Truck-1a2b" ? "Truck" : nil }, keys: ["Truck-1a2b"])
        XCTAssertEqual(hosts, [
            ProjectHost(id: "Truck-1a2b", name: "Truck", label: "Truck (Truck-1a2b)", pairing: "Paired on Truck", status: .connected,
                hasKey: true),
            ProjectHost(id: "Genie-3c4d", name: "Genie-3c4d", label: "Genie-3c4d", pairing: "Paired on another device", status: nil,
                hasKey: false),
        ], "a host linked to this Mac but off the device list can't be in a project")
    }

    func testOfflineHostsStayBehindTheLinkUnlessTicked() {
        let project = project(hosts: ["Truck-1a2b", "CI-7a8b"])
        XCTAssertEqual(ProjectPage.shown(hosts, ticked: project.hosts, showOffline: false).map(\.name),
            ["Truck", "Genie", "Mac mini", "CI Runner"])
        XCTAssertEqual(ProjectPage.shown(hosts, ticked: project.hosts, showOffline: true), hosts)
        XCTAssertEqual(ProjectPage.offered(hosts).map(\.name), ["Truck", "Genie", "Mac mini", "CI Runner"],
            "Add Project offers an offline host only with its key on file")
    }

    // MARK: - The page

    func testUnsavedSaysWhatTheTicksChange() {
        let project = project()
        var draft = ProjectDraft()
        XCTAssertNil(ProjectPage.unsaved(draft, hosts: hosts))
        draft.tick("Truck-1a2b", false, in: project)
        XCTAssertEqual(draft.hosts(in: project), ["Genie-3c4d"])
        draft.tick("Truck-1a2b", true, in: project)
        XCTAssertTrue(draft.isEmpty, "ticking a host back leaves nothing to save")
        XCTAssertEqual(draft.hosts(in: project), project.hosts)
        XCTAssertNil(ProjectPage.unsaved(draft, hosts: hosts))

        draft.tick("Mini-5e6f", true, in: project)
        XCTAssertFalse(draft.isEmpty)
        XCTAssertEqual(draft.hosts(in: project), ["Truck-1a2b", "Genie-3c4d", "Mini-5e6f"])
        XCTAssertEqual(ProjectPage.unsaved(draft, hosts: hosts), "Unsaved: Adding Mac mini.")
        draft.tick("Truck-1a2b", false, in: project)
        draft.tick("Genie-3c4d", false, in: project)
        draft.keep(repo: atem, true, in: project)
        draft.keep(repo: atem, true, in: project)
        draft.keep(repo: astation, false, in: project)
        XCTAssertEqual(draft.repos(in: project), [atem])
        XCTAssertEqual(ProjectPage.unsaved(draft, hosts: hosts),
            "Unsaved: Adding Mac mini, removing Truck and Genie, adding 1 repo, removing 1 repo.")
        XCTAssertEqual(ProjectPage.names(["Truck", "Genie", "Mac mini"]), "Truck, Genie and Mac mini")
        XCTAssertEqual(ProjectPage.names(["gone-host"], in: hosts), "gone-host", "a host this Mac can't name shows its ID")
    }

    func testADraftIsAppliedToTheProjectAsItNowIs() {
        let project = project(hosts: ["Truck-1a2b", "Genie-3c4d"], repos: [astation])
        var draft = ProjectDraft()
        draft.tick("Mini-5e6f", true, in: project)
        draft.tick("Genie-3c4d", false, in: project)
        draft.keep(repo: atem, true, in: project)
        draft.keep(repo: astation, false, in: project)
        let paired = hosts.map(\.id)

        // Another device added CI Runner and a repo meanwhile: both stay, and the owner's edits still apply.
        let vox = "github.com/agora-build/vox"
        let grown = self.project(hosts: ["Truck-1a2b", "Genie-3c4d", "CI-7a8b"], repos: [astation, vox])
        let onGrown = draft.current(for: grown, paired: paired)
        XCTAssertEqual(onGrown, draft)
        XCTAssertEqual(onGrown.hosts(in: grown), ["Truck-1a2b", "CI-7a8b", "Mini-5e6f"])
        XCTAssertEqual(onGrown.repos(in: grown), [atem, vox])
        XCTAssertEqual(ProjectSave(grown, draft: draft, mode: .changes, hosts: hosts).project.hosts, ["Truck-1a2b", "CI-7a8b", "Mini-5e6f"],
            "the save doesn't take CI Runner out again")

        // Another device did the same edits: nothing is left to save.
        let same = self.project(hosts: ["Truck-1a2b", "Mini-5e6f"], repos: [atem])
        XCTAssertTrue(draft.current(for: same, paired: paired).isEmpty)
        XCTAssertNil(ProjectPage.unsaved(draft.current(for: same, paired: paired), hosts: hosts))

        // Mac mini was unpaired and Genie revoked meanwhile: both edits fall out by themselves.
        let fewer = self.project(hosts: ["Truck-1a2b"], repos: [astation])
        let left = draft.current(for: fewer, paired: paired.filter { $0 != "Mini-5e6f" && $0 != "Genie-3c4d" })
        XCTAssertEqual(left.addedHosts, [])
        XCTAssertEqual(left.removedHosts, [])
        XCTAssertEqual(left.hosts(in: fewer), ["Truck-1a2b"])
        XCTAssertEqual(ProjectPage.unsaved(left, hosts: hosts), "Unsaved: Adding 1 repo, removing 1 repo.")
        let unpaired = hosts.filter { $0.id != "Mini-5e6f" }
        XCTAssertEqual(ProjectSave(project, draft: draft, mode: .changes, hosts: unpaired).project.hosts, ["Truck-1a2b"],
            "a host that is no longer paired is never signed into a project")
    }

    func testMessagingSaysWhoCanMessageOrWhatItNeeds() {
        let on = project()
        XCTAssertEqual(ProjectPage.messaging(on, ticked: on.hosts, hosts: hosts), "Truck and Genie can send each other "
            + "messages and tasks. Controlled here, with nothing to set on the hosts. Encrypted to the receiving host; "
            + "Station only relays it.")
        let off = project(hosts: ["Truck-1a2b"], messaging: false)
        XCTAssertEqual(ProjectPage.messaging(off, ticked: off.hosts, hosts: hosts), "Tick at least two hosts above, then enable messaging.")
        XCTAssertEqual(ProjectPage.messaging(off, ticked: ["Truck-1a2b", "Genie-3c4d"], hosts: hosts),
            "Let Truck and Genie send each other messages and tasks.", "Enable Messaging… turns it on between the ticked hosts")
    }

    func testARepoSaysWhereItIsCheckedOutOnceHostsReport() {
        let ticked = project().hosts
        XCTAssertEqual(ProjectPage.repoDetail(astation, ticked: ticked, hosts: hosts, seen: RemoteSeenRepos()), astation,
            "with no repo reports, nothing is claimed")
        let seen = seen(["Truck-1a2b": [astation], "Genie-3c4d": [astation], "Mini-5e6f": [astation, atem]])
        XCTAssertEqual(ProjectPage.repoDetail(astation, ticked: ticked, hosts: hosts, seen: seen),
            astation + " · checked out on Truck, Genie")
        XCTAssertEqual(ProjectPage.repoDetail(atem, ticked: ticked, hosts: hosts, seen: seen),
            atem + " · not checked out on these hosts yet")
        XCTAssertEqual(ProjectPage.repoDetail(atem, ticked: ticked + ["CI-7a8b"], hosts: hosts, seen: seen), atem,
            "CI Runner hasn't said")
        XCTAssertEqual(ProjectPage.example(project(), ticked: ticked, repos: [astation]), "truck-genie/Genie-3c4d/astation")
        XCTAssertNil(ProjectPage.example(project(), ticked: ["Truck-1a2b"], repos: []))
    }

    // MARK: - What the sheets save

    func testAddProjectSavesANewProjectUnderOneTouchID() {
        let existing = [project()]
        func create(_ name: String, hosts: [String] = ["Truck-1a2b", "Genie-3c4d"], messaging: Bool = true) -> ProjectEdit {
            ProjectPage.create(name: name, hosts: hosts, repos: [atem, astation], messaging: messaging, existing: existing, id: "new-id")
        }
        XCTAssertEqual(create("  Portal release "), .save(AccountProject(id: "new-id", name: "Portal release", address: "Portal-release",
            hosts: ["Truck-1a2b", "Genie-3c4d"], messaging: true, repos: [astation, atem]), reason: "create the project “Portal release”"))
        XCTAssertEqual(create("Solo", hosts: ["Truck-1a2b"], messaging: false), .save(AccountProject(id: "new-id", name: "Solo",
            address: "Solo", hosts: ["Truck-1a2b"], messaging: false, repos: [astation, atem]), reason: "create the project “Solo”"))
        XCTAssertEqual(create("   "), .refused("Give the project a name."))
        XCTAssertEqual(create("Truck-Genie"), .refused("A project with that name already exists."))
        XCTAssertEqual(create("truck genie"), .refused("A project with that name already exists."), "senders would type the same address")
        XCTAssertEqual(create("Solo", hosts: ["Truck-1a2b"]), .refused("Pick at least two hosts to turn on messaging, or untick it."))
        XCTAssertEqual(create("line\nbreak"), .refused(MacDeviceName.refusal))
        XCTAssertEqual(create("発売"), .refused(ProjectPage.noAddress))
        guard case .save(let made, _) = ProjectPage.create(name: "Fresh", hosts: [], repos: [], messaging: false, existing: [])
        else { return XCTFail("a project needs no hosts") }
        XCTAssertNotNil(UUID(uuidString: made.id))
        XCTAssertNil(made.revision, "a new project has no revision to pass back")
    }

    func testAProjectStaysWithinTheDeviceListsBounds() {
        func create(hosts: Int = 2, repos: Int = 1, existing: Int = 1) -> ProjectEdit {
            ProjectPage.create(name: "Portal release", hosts: (0..<hosts).map { "host-\($0)" },
                repos: (0..<repos).map { "github.com/org/repo-\($0)" }, messaging: false,
                existing: (0..<existing).map { self.project("project \($0)") }, id: "new-id")
        }
        func saved(_ edit: ProjectEdit) -> Bool { if case .save = edit { return true } else { return false } }
        XCTAssertTrue(saved(create(hosts: 64, repos: 256, existing: 63)))
        XCTAssertEqual(create(hosts: 65), .refused("A project can have 64 hosts at most."))
        XCTAssertEqual(create(repos: 257), .refused("A project can have 256 repos at most."))
        XCTAssertEqual(create(existing: 64), .refused("An account can have 64 projects. Delete one before you add another."))

        // The same bounds hold for what Save Changes… signs.
        let many = (0..<65).map { ProjectHost(id: "host-\($0)", name: "Host \($0)", label: "Host \($0)", pairing: "Paired on Truck",
            status: .connected, hasKey: true) }
        let project = project(hosts: many.prefix(63).map(\.id), repos: (0..<255).map { "github.com/org/repo-\($0)" })
        var draft = ProjectDraft()
        draft.tick("host-63", true, in: project)
        draft.keep(repo: "github.com/org/repo-255", true, in: project)
        XCTAssertNil(ProjectSave(project, draft: draft, mode: .changes, hosts: many).refusal, "64 hosts and 256 repos fit")
        draft.keep(repo: "github.com/org/repo-256", true, in: project)
        XCTAssertEqual(ProjectSave(project, draft: draft, mode: .changes, hosts: many).refusal, "A project can have 256 repos at most.")
        draft.tick("host-64", true, in: project)
        XCTAssertEqual(ProjectSave(project, draft: draft, mode: .changes, hosts: many).refusal, "A project can have 64 hosts at most.")
    }

    func testEnableMessagingSavesTheTickedHostsWithMessagingOn() {
        var project = project(hosts: ["Truck-1a2b", "Mini-5e6f"], messaging: false)
        project.revision = "r7"
        var draft = ProjectDraft()
        draft.tick("Genie-3c4d", true, in: project)
        draft.tick("Mini-5e6f", false, in: project)
        let save = ProjectSave(project, draft: draft, mode: .enable, hosts: hosts, credentials: ["NPM_TOKEN"])
        XCTAssertEqual(save.title, "Enable messaging in truck-genie")
        XCTAssertEqual(save.text, "Truck and Genie will be able to send each other messages and tasks. Each host gets the others’ "
            + "public keys from your signed device list.")
        XCTAssertEqual(save.lines, [
            .init(mark: .kept, title: "Truck (Truck-1a2b)", note: "Messaging key on file", status: .connected),
            .init(mark: .added, title: "Genie (Genie-3c4d)", note: "Key fetched from the host over its verified link\n"
                + "Gets 1 project credential, and the project’s memory and vaults", status: .available),
            .init(mark: .removed, title: "Mac mini (Mini-5e6f)", note: "Leaves the project. It stays paired. It could read "
                + "NPM_TOKEN: change it at the provider if you don’t trust this host."),
        ], "the sheet lists every host the change signs: the ticked ones, and the one unticked")
        XCTAssertEqual(save.button, "Continue with Touch ID")
        XCTAssertEqual(save.reason, "turn on messaging in truck-genie")
        XCTAssertEqual(save.project, AccountProject(id: project.id, name: "truck-genie", address: "truck-genie",
            hosts: ["Truck-1a2b", "Genie-3c4d"], messaging: true, repos: [astation], revision: "r7"),
            "the ticked hosts with messaging on; the revision read goes back with the change")
        XCTAssertNil(save.refusal)
        XCTAssertEqual(ProjectSave.note, "One Touch ID signs everything.")
    }

    func testEnableMessagingListsAndSignsTheRepoEdits() {
        let project = project(hosts: ["Truck-1a2b"], messaging: false)
        var draft = ProjectDraft()
        draft.tick("Genie-3c4d", true, in: project)
        draft.keep(repo: atem, true, in: project)
        draft.keep(repo: astation, false, in: project)

        let save = ProjectSave(project, draft: draft, mode: .enable, hosts: hosts)
        XCTAssertEqual(save.lines, [
            .init(mark: .kept, title: "Truck (Truck-1a2b)", note: "Messaging key on file", status: .connected),
            .init(mark: .added, title: "Genie (Genie-3c4d)", note: "Key fetched from the host over its verified link\n"
                + "Gets the project’s memory and vaults", status: .available),
            .init(mark: .added, title: atem),
            .init(mark: .removed, title: astation),
        ], "the sheet lists every host and every repo edit the change signs")
        XCTAssertEqual(save.project, AccountProject(id: project.id, name: "truck-genie", address: "truck-genie",
            hosts: ["Truck-1a2b", "Genie-3c4d"], messaging: true, repos: [atem]), "the whole draft, with messaging on")
        XCTAssertTrue(draft.current(for: save.project, paired: hosts.map(\.id)).isEmpty, "once it is saved nothing is left unsaved")
    }

    func testTurnOffKeepsTheProjectAndItsHosts() {
        let project = project()
        var draft = ProjectDraft()
        draft.tick("Mini-5e6f", true, in: project)
        draft.tick("Genie-3c4d", false, in: project)
        draft.keep(repo: astation, false, in: project)
        let save = ProjectSave(project, draft: draft, mode: .turnOff, hosts: hosts)
        XCTAssertEqual(save.title, "Turn off messaging in truck-genie")
        XCTAssertEqual(save.text, "Truck and Genie will stop accepting messages and tasks from each other. The project and its hosts stay.")
        XCTAssertEqual(save.lines, [])
        XCTAssertEqual(save.button, "Turn Off with Touch ID")
        XCTAssertEqual(save.reason, "turn off messaging in truck-genie")
        var saved = project
        saved.messaging = false
        XCTAssertEqual(save.project, saved, "it signs the project as it is saved, with none of the unsaved ticks")
    }

    func testSaveChangesListsWhatJoinsAndLeaves() {
        let project = project()
        var draft = ProjectDraft()
        draft.tick("Genie-3c4d", false, in: project)
        draft.keep(repo: astation, false, in: project)
        let fewer = ProjectSave(project, draft: draft, mode: .changes, hosts: hosts)
        XCTAssertEqual(fewer.title, "Save changes to truck-genie")
        XCTAssertEqual(fewer.text, "Messaging turns off, because it needs at least two hosts.")
        XCTAssertEqual(fewer.lines, [
            .init(mark: .kept, title: "Truck (Truck-1a2b)", status: .connected),
            .init(mark: .removed, title: "Genie (Genie-3c4d)", note: "Leaves the project. It stays paired."),
            .init(mark: .removed, title: astation),
        ])
        XCTAssertEqual(fewer.reason, "update truck-genie")
        XCTAssertFalse(fewer.project.messaging)
        XCTAssertEqual(fewer.project.hosts, ["Truck-1a2b"])
        XCTAssertNil(fewer.refusal)

        draft = ProjectDraft()
        draft.tick("Mini-5e6f", true, in: project)
        let more = ProjectSave(project, draft: draft, mode: .changes, hosts: hosts)
        XCTAssertTrue(more.text.hasPrefix("Truck, Genie and Mac mini will be able to send each other messages and tasks."))
        XCTAssertEqual(more.lines.last, .init(mark: .added, title: "Mac mini (Mini-5e6f)",
            note: "Key fetched from the host over its verified link\nGets the project’s memory and vaults", status: .connecting))
        XCTAssertTrue(more.project.messaging)

        let quiet = self.project(messaging: false)
        XCTAssertEqual(ProjectSave(quiet, draft: draft, mode: .changes, hosts: hosts).text, "These hosts and repos will make up the project.")
        XCTAssertNil(ProjectSave(quiet, draft: draft, mode: .changes, hosts: hosts).lines.first?.note, "no key lines with messaging off")
    }

    func testAHostThatJoinsIsListedWithWhatItGets() {
        let project = project(hosts: ["Truck-1a2b"], messaging: false)
        var draft = ProjectDraft()
        draft.tick("Genie-3c4d", true, in: project)
        func notes(_ credentials: [String]?) -> [String?] {
            ProjectSave(project, draft: draft, mode: .changes, hosts: hosts, credentials: credentials).lines.map(\.note)
        }
        XCTAssertEqual(notes(["ANTHROPIC_API_KEY", "FISH_AUDIO_API_KEY"]), [nil, "Gets 2 project credentials, and the project’s memory and vaults"])
        XCTAssertEqual(notes(["NPM_TOKEN"]), [nil, "Gets 1 project credential, and the project’s memory and vaults"])
        XCTAssertEqual(notes([]), [nil, "Gets the project’s memory and vaults"])
        XCTAssertEqual(notes(nil), [nil, "Gets the project’s credentials, memory and vaults"], "they couldn't be read")
    }

    func testAHostThatLeavesIsListedWithTheCredentialsItCouldRead() {
        let project = project(hosts: ["Truck-1a2b", "Genie-3c4d", "Mini-5e6f"])
        var draft = ProjectDraft()
        draft.tick("Genie-3c4d", false, in: project)
        func note(_ credentials: [String]) -> String? {
            ProjectSave(project, draft: draft, mode: .changes, hosts: hosts, credentials: credentials).lines.last?.note
        }
        XCTAssertEqual(note(["ANTHROPIC_API_KEY", "FISH_AUDIO_API_KEY"]), "Leaves the project. It stays paired. It could read "
            + "ANTHROPIC_API_KEY, FISH_AUDIO_API_KEY: change them at the provider if you don’t trust this host.")
        XCTAssertEqual(note(["NPM_TOKEN"]),
            "Leaves the project. It stays paired. It could read NPM_TOKEN: change it at the provider if you don’t trust this host.")
        XCTAssertEqual(note([]), "Leaves the project. It stays paired.", "a project with no credentials of its own")
        draft.tick("Mini-5e6f", true, in: project)
        XCTAssertNil(ProjectSave(project, draft: ProjectDraft(), mode: .changes, hosts: hosts, credentials: ["NPM_TOKEN"]).lines
            .first { $0.note?.contains("NPM_TOKEN") ?? false }, "a host that stays isn't told about")
    }

    func testRenameChangesTheNameAndItsAddressOnly() {
        let project = project(), other = self.project("Astation app", messaging: false)
        var renamed = project
        renamed.name = "Night shift"
        renamed.address = "Night-shift"
        XCTAssertEqual(ProjectPage.rename(project, to: " Night shift ", existing: [project, other]),
            .save(renamed, reason: "rename truck-genie to Night shift"))
        XCTAssertEqual(ProjectPage.rename(project, to: "astation APP", existing: [project, other]),
            .refused("A project with that name already exists."))
        var recased = project
        recased.name = "Truck-Genie"
        recased.address = "Truck-Genie"
        XCTAssertEqual(ProjectPage.rename(project, to: "Truck-Genie", existing: [project, other]),
            .save(recased, reason: "rename truck-genie to Truck-Genie"), "a project's own name doesn't block it")
        var read = project
        read.revision = "r7"
        guard case .save(let again, _) = ProjectPage.rename(read, to: "Night shift", existing: [read, other]) else { return XCTFail() }
        XCTAssertEqual(again.revision, "r7", "the revision read goes back with the change")
    }

    func testDeleteProjectSaysWhatGoesAndAsksAboutItsMemoryAndVaults() {
        XCTAssertEqual(ProjectPage.deleteText(credentials: 2),
            "Its hosts stay paired and its repos aren’t touched. Its 2 credentials are deleted.")
        XCTAssertEqual(ProjectPage.deleteText(credentials: 1),
            "Its hosts stay paired and its repos aren’t touched. Its 1 credential is deleted.")
        XCTAssertEqual(ProjectPage.deleteText(credentials: nil),
            "Its hosts stay paired and its repos aren’t touched. Its credentials are deleted.", "when they couldn't be counted")
        XCTAssertEqual(ProjectMemory.allCases.map(\.label), ["Move its memory and vaults to Global", "Delete its memory and vaults too"],
            "moving them to Global comes first, and is picked first")
        XCTAssertEqual(ProjectPage.deleteReason(project(), memory: .moveToGlobal),
            "delete truck-genie and move its memory and vaults to Global")
        XCTAssertEqual(ProjectPage.deleteReason(project(), memory: .delete), "delete truck-genie with its memory and vaults")
    }

    func testAStaleSaveSaysThatItChangedElsewhere() {
        XCTAssertEqual(StaleRevision.text, "This changed on another device. Check it and try again.")
    }
}
