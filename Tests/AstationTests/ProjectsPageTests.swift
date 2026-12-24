import AstationRemote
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

    func testARemoteIsKeptWithoutItsSchemeOrGitEndingInLowercase() {
        XCTAssertEqual(AccountProject.repo(" https://github.com/Agora-Build/Astation.git "), astation)
        XCTAssertEqual(AccountProject.repo("github.com/agora-build/astation"), astation)
        XCTAssertEqual(AccountProject.repo("http://git.example.com/Team/Tool"), "git.example.com/team/tool")
        XCTAssertNil(AccountProject.repo("  "))
        XCTAssertNil(AccountProject.repo("https://"))
        XCTAssertEqual(AccountProject.shortName(repo: astation), "agora-build/astation")
        XCTAssertEqual(AccountProject.shortName(repo: "git.example.com/team/tool"), "git.example.com/team/tool")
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
        XCTAssertEqual(ProjectPage.shown(hosts, draft: ProjectDraft(project), showOffline: false).map(\.name),
            ["Truck", "Genie", "Mac mini", "CI Runner"])
        XCTAssertEqual(ProjectPage.shown(hosts, draft: ProjectDraft(project), showOffline: true), hosts)
        XCTAssertEqual(ProjectPage.offered(hosts).map(\.name), ["Truck", "Genie", "Mac mini", "CI Runner"],
            "Add Project offers an offline host only with its key on file")
    }

    // MARK: - The page

    func testUnsavedSaysWhatTheTicksChange() {
        let project = project()
        var draft = ProjectDraft(project)
        XCTAssertNil(ProjectPage.unsaved(project, draft: draft, hosts: hosts))
        draft.tick("Truck-1a2b", false)
        draft.tick("Truck-1a2b", true)
        XCTAssertEqual(draft.hosts, ["Genie-3c4d", "Truck-1a2b"])
        XCTAssertFalse(draft.changes(project), "the same hosts in another order change nothing")
        XCTAssertNil(ProjectPage.unsaved(project, draft: draft, hosts: hosts))
        draft = ProjectDraft(project)
        draft.tick("Mini-5e6f", true)
        XCTAssertTrue(draft.changes(project))
        XCTAssertEqual(ProjectPage.unsaved(project, draft: draft, hosts: hosts), "Unsaved: Adding Mac mini.")
        draft.tick("Truck-1a2b", false)
        draft.tick("Genie-3c4d", false)
        draft.add(repo: atem)
        draft.add(repo: atem)
        draft.repos.removeAll { $0 == astation }
        XCTAssertEqual(draft.repos, [atem])
        XCTAssertEqual(ProjectPage.unsaved(project, draft: draft, hosts: hosts),
            "Unsaved: Adding Mac mini, removing Truck and Genie, adding 1 repo, removing 1 repo.")
        XCTAssertEqual(ProjectPage.names(["Truck", "Genie", "Mac mini"]), "Truck, Genie and Mac mini")
        XCTAssertEqual(ProjectPage.names(["gone-host"], in: hosts), "gone-host", "a host this Mac can't name shows its ID")
    }

    func testMessagingSaysWhoCanMessageOrWhatItNeeds() {
        let on = project()
        XCTAssertEqual(ProjectPage.messaging(on, draft: ProjectDraft(on), hosts: hosts), "Truck and Genie can send each other "
            + "messages and tasks. Controlled here, with nothing to set on the hosts. Encrypted to the receiving host; "
            + "Station only relays it.")
        let off = project(hosts: ["Truck-1a2b"], messaging: false)
        var draft = ProjectDraft(off)
        XCTAssertEqual(ProjectPage.messaging(off, draft: draft, hosts: hosts), "Tick at least two hosts above, then enable messaging.")
        draft.tick("Genie-3c4d", true)
        XCTAssertEqual(ProjectPage.messaging(off, draft: draft, hosts: hosts), "Let Truck and Genie send each other messages and tasks.")
    }

    func testARepoSaysWhereItIsCheckedOutOnceHostsReport() {
        let draft = ProjectDraft(project())
        XCTAssertEqual(ProjectPage.repoDetail(astation, draft: draft, hosts: hosts, seen: [:]), astation,
            "with no repo reports, nothing is claimed")
        let seen = [astation: ["Truck-1a2b", "Genie-3c4d", "Mini-5e6f"], atem: ["Mini-5e6f"]]
        XCTAssertEqual(ProjectPage.repoDetail(astation, draft: draft, hosts: hosts, seen: seen),
            astation + " · checked out on Truck, Genie")
        XCTAssertEqual(ProjectPage.repoDetail(atem, draft: draft, hosts: hosts, seen: seen),
            atem + " · not checked out on these hosts yet")
        XCTAssertEqual(ProjectPage.example(project(), draft: draft), "truck-genie/Genie-3c4d/astation")
        XCTAssertNil(ProjectPage.example(project(), draft: ProjectDraft(hosts: ["Truck-1a2b"], repos: [])))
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
    }

    func testEnableMessagingSavesTheTickedHostsWithMessagingOn() {
        let project = project(hosts: ["Truck-1a2b"], messaging: false)
        var draft = ProjectDraft(project)
        draft.tick("Genie-3c4d", true)
        draft.add(repo: atem)
        let save = ProjectSave(project, draft: draft, mode: .enable, hosts: hosts)
        XCTAssertEqual(save.title, "Enable messaging in truck-genie")
        XCTAssertEqual(save.text, "Truck and Genie will be able to send each other messages and tasks. Each host gets the others’ "
            + "public keys from your signed device list.")
        XCTAssertEqual(save.lines, [
            .init(mark: .kept, title: "Truck (Truck-1a2b)", note: "Messaging key on file", status: .connected),
            .init(mark: .added, title: "Genie (Genie-3c4d)", note: "Key fetched from the host over its verified link", status: .available),
            .init(mark: .added, title: atem),
        ])
        XCTAssertEqual(save.button, "Continue with Touch ID")
        XCTAssertEqual(save.reason, "turn on messaging in truck-genie")
        XCTAssertEqual(save.project, AccountProject(id: project.id, name: "truck-genie", address: "truck-genie",
            hosts: ["Truck-1a2b", "Genie-3c4d"], messaging: true, repos: [astation, atem]))
        XCTAssertEqual(ProjectSave.note, "One Touch ID signs everything as one change.")
    }

    func testTurnOffKeepsTheProjectAndItsHosts() {
        let project = project()
        let save = ProjectSave(project, draft: ProjectDraft(project), mode: .turnOff, hosts: hosts)
        XCTAssertEqual(save.title, "Turn off messaging in truck-genie")
        XCTAssertEqual(save.text, "Truck and Genie will stop accepting messages and tasks from each other. The project and its hosts stay.")
        XCTAssertEqual(save.lines, [])
        XCTAssertEqual(save.button, "Turn Off with Touch ID")
        XCTAssertEqual(save.reason, "turn off messaging in truck-genie")
        var saved = project
        saved.messaging = false
        XCTAssertEqual(save.project, saved)
    }

    func testSaveChangesListsWhatJoinsAndLeaves() {
        let project = project()
        var draft = ProjectDraft(project)
        draft.tick("Genie-3c4d", false)
        draft.repos = []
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

        draft = ProjectDraft(project)
        draft.tick("Mini-5e6f", true)
        let more = ProjectSave(project, draft: draft, mode: .changes, hosts: hosts)
        XCTAssertTrue(more.text.hasPrefix("Truck, Genie and Mac mini will be able to send each other messages and tasks."))
        XCTAssertEqual(more.lines.last, .init(mark: .added, title: "Mac mini (Mini-5e6f)",
            note: "Key fetched from the host over its verified link", status: .connecting))
        XCTAssertTrue(more.project.messaging)

        let quiet = self.project(messaging: false)
        XCTAssertEqual(ProjectSave(quiet, draft: draft, mode: .changes, hosts: hosts).text, "These hosts and repos will make up the project.")
        XCTAssertNil(ProjectSave(quiet, draft: draft, mode: .changes, hosts: hosts).lines.first?.note, "no key lines with messaging off")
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
        XCTAssertEqual(ProjectPage.deleteReason(project), "delete truck-genie")
        XCTAssertEqual(ProjectPage.deleteText, "Its hosts stay paired and its repos aren’t touched.")
    }
}
