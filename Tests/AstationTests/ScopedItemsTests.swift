import AstationRemote
import SwiftUI
import XCTest
@testable import Menubar

private final class ValueModel: ObservableObject {
    @Published var value = ""
}

private struct ValueHost: View {
    @ObservedObject var model: ValueModel
    var body: some View { ScopedValueField(title: "Value", value: $model.value).frame(width: 420) }
}

final class ScopedItemsTests: XCTestCase {
    private let truck = ProjectHost(id: "Truck-1a2b", name: "Truck", label: "Truck (Truck-1a2b)", pairing: "Paired on Truck",
        status: .connected, hasKey: true)
    private let genie = ProjectHost(id: "Genie-3c4d", name: "Genie", label: "Genie (Genie-3c4d)", pairing: "Paired on Truck",
        status: .available, hasKey: true)
    private let linux = ProjectHost(id: "Linux-5e6f", name: "Build Linux", label: "Build Linux (Linux-5e6f)",
        pairing: "Paired on Xiaomi", status: .disconnected, hasKey: true)
    private var hosts: [ProjectHost] { [truck, genie, linux] }
    private let astation = "github.com/agora-build/astation", atem = "github.com/agora-build/atem"

    private var truckGenie: AccountProject {
        AccountProject(id: "p1", name: "truck-genie", address: "truck-genie", hosts: ["Truck-1a2b", "Genie-3c4d"], messaging: true,
            repos: [astation])
    }
    private var app: AccountProject {
        AccountProject(id: "p2", name: "Astation app", address: "Astation-app", hosts: ["Truck-1a2b", "Linux-5e6f"], messaging: false,
            repos: [astation, atem])
    }
    private var projects: [AccountProject] { [truckGenie, app] }

    private func credential(_ id: String, _ name: String, _ scope: ConnectionPlace, description: String = "", detail: String = "",
        service: String? = nil, isDefault: Bool = false) -> ScopedItem {
        ScopedItem(id: id, kind: .credential, name: name, description: description, detail: detail, scope: scope, service: service,
            isDefault: isDefault)
    }

    private var credentials: [ScopedItem] {
        [
            credential("c1", "APPLE_NOTARY_KEY", .repo(astation), description: "Notarizes the Mac app", detail: "Version 1 · never fetched"),
            credential("c2", "ANTHROPIC_API_KEY", .project("p1"), description: "Claude Code in this project",
                detail: "Version 2 · last used by Genie at 21:40"),
            credential("c8", "FISH_AUDIO_API_KEY", .project("p1"), service: "Fish Audio", isDefault: true),
            credential("c4", "NPM_TOKEN", .project("p2")),
            credential("c7", "GENIE_PROXY_TOKEN", .host("Genie-3c4d")),
            credential("c9", "FISH_AUDIO_DEMO_KEY", .host("Genie-3c4d"), service: "Fish Audio"),
            credential("c5", "ANTHROPIC_API_KEY", .global, description: "Claude Code everywhere else"),
            credential("c6", "OPENAI_API_KEY", .global, detail: "Version 1 · last used by Truck on Dec 20"),
        ]
    }

    private func fact(_ id: String, _ text: String, _ scope: ConnectionPlace) -> ScopedItem {
        ScopedItem(id: id, kind: .fact, name: text, detail: "Saved by Truck on Dec 18", scope: scope)
    }

    private func groups(_ items: [ScopedItem], in project: AccountProject?, filter: String? = nil) -> [ScopedList.Group] {
        ScopedList.groups(items.first?.kind ?? .credential, items, in: project, projects: projects, hosts: hosts, filter: filter)
    }

    private func pick(_ mode: ScopePick.Mode, in project: AccountProject? = nil, projects: [AccountProject]? = nil,
        hosts: [ProjectHost]? = nil) -> ScopePick {
        ScopePick(mode, in: project, projects: projects ?? self.projects, hosts: hosts ?? self.hosts)
    }

    // MARK: - Scopes

    func testAScopeAppliesToAProjectsAgents() {
        let places: [ConnectionPlace] = [.global, .project("p1"), .project("p2"), .host("Genie-3c4d"), .host("Linux-5e6f"),
            .repo(astation), .repo(atem)]
        XCTAssertEqual(places.map { $0.applies(to: truckGenie) }, [true, true, false, true, false, true, false])
        XCTAssertEqual(places.map { $0.applies(to: app) }, [true, false, true, false, true, true, true])
    }

    func testAScopeIsNamedAsSentencesWriteIt() {
        func name(_ scope: ConnectionPlace) -> String { ScopedList.name(scope, projects: projects, hosts: hosts) }
        XCTAssertEqual(name(.global), "Global")
        XCTAssertEqual(name(.project("p2")), "Astation app")
        XCTAssertEqual(name(.host("Linux-5e6f")), "Build Linux")
        XCTAssertEqual(name(.repo(astation)), "agora-build/astation")
        XCTAssertEqual(ScopedList.label(.repo(astation)), "Git repo")
        XCTAssertEqual(ScopedList.label(.global), "Global")
        XCTAssertEqual(ScopedList.filters.map(\.label), ["All", "Git repo", "Project", "Host", "Global"])
    }

    func testAccessFollowsTheScope() {
        func who(_ scope: ConnectionPlace, _ kind: ScopedItem.Kind = .credential) -> String {
            ScopedList.who(scope, kind: kind, projects: projects, hosts: hosts)
        }
        XCTAssertEqual(who(.global), "Every paired host")
        XCTAssertEqual(who(.host("Genie-3c4d")), "Only Genie")
        XCTAssertEqual(who(.project("p1")), "Truck and Genie")
        XCTAssertEqual(who(.repo(astation)), "Truck, Genie and Build Linux", "the hosts of every project that has the repo")
        XCTAssertEqual(who(.repo("github.com/agora-build/vox")), "No hosts yet: add the repo to a project")
        XCTAssertEqual(who(.repo(astation), .fact), "Agents working in this repo", "facts and vaults go to every host")
        XCTAssertEqual(who(.repo(astation), .vault), "Agents working in this repo")
        XCTAssertEqual(who(.project("p1"), .fact), "Truck and Genie")
        let empty = AccountProject(id: "p3", name: "Empty", address: "Empty", hosts: [], messaging: false, repos: [])
        XCTAssertEqual(ScopedList.who(.project("p3"), kind: .credential, projects: [empty], hosts: hosts), "No hosts yet")
    }

    // MARK: - The list

    func testAProjectsListHasWhatItsAgentsCanUseByScope() {
        let groups = groups(credentials, in: truckGenie)
        XCTAssertEqual(groups.map(\.scope), [.repo(astation), .project("p1"), .host("Genie-3c4d"), .global],
            "Git repo, project, host, then Global; Truck has nothing of its own")
        XCTAssertEqual(groups.map(\.title), ["agora-build/astation", "truck-genie", "Genie", "Everywhere"])
        XCTAssertEqual(groups.map(\.who), ["Truck, Genie and Build Linux", "Truck and Genie", "Only Genie", "Every paired host"])
        XCTAssertEqual(groups.map { $0.rows.map(\.item.id) }, [["c1"], ["c2", "c8"], ["c7", "c9"], ["c5", "c6"]],
            "another project's NPM_TOKEN isn't here")
        XCTAssertEqual(groups[0].rows[0].detail, "Notarizes the Mac app · Version 1 · never fetched")
        XCTAssertEqual(groups[1].rows[1].detail, "")
        XCTAssertEqual(groups[3].rows[1].detail, "Version 1 · last used by Truck on Dec 20")
    }

    func testARepoGroupIsTitledAsGitSpellsItAndKeepsItsKey() {
        RepoLabels.shared.byKey = [astation: "github.com/Agora-Build/Astation"]
        defer { RepoLabels.shared.byKey = [:] }
        let repo = groups(credentials, in: truckGenie)[0]
        XCTAssertEqual(repo.title, "Agora-Build/Astation")
        XCTAssertEqual(repo.scope, .repo(astation))
        XCTAssertEqual(repo.rows.map(\.item.scope), [.repo(astation)])
        let choice = pick(.add(.fact), in: truckGenie).rows.first { $0.scope == "repo" }?.choices.first
        XCTAssertEqual(choice?.name, "Agora-Build/Astation")
        XCTAssertEqual(choice?.place, .repo(astation))
    }

    func testAnEmptyRepoOrHostShowsOnlyWhenItsScopeIsAskedFor() {
        XCTAssertEqual(groups([], in: truckGenie).map(\.scope), [.project("p1"), .global],
            "the project and Global say that they hold nothing")
        XCTAssertEqual(groups([], in: truckGenie).map(\.rows.count), [0, 0])
        XCTAssertEqual(groups(credentials, in: truckGenie, filter: "host").map(\.title), ["Truck", "Genie"])
        XCTAssertEqual(groups(credentials, in: truckGenie, filter: "host").map(\.rows.count), [0, 2])
        XCTAssertEqual(groups(credentials, in: app, filter: "repo").map(\.title), ["agora-build/astation", "agora-build/atem"])
        XCTAssertEqual(groups(credentials, in: truckGenie, filter: "project").map(\.rows.count), [2])
        XCTAssertEqual(groups(credentials, in: truckGenie, filter: "global").map(\.title), ["Everywhere"])
    }

    func testTheAccountsListHasEveryScope() {
        let groups = groups(credentials, in: nil)
        XCTAssertEqual(groups.map(\.title), ["agora-build/astation", "truck-genie", "Astation app", "Genie", "Everywhere"],
            "the repos that hold something, every project, the hosts that hold something, then Global")
        XCTAssertEqual(groups.map(\.rows.count), [1, 2, 1, 2, 2])
        XCTAssertEqual(self.groups(credentials, in: nil, filter: "host").map(\.title), ["Truck", "Genie", "Build Linux"])
        XCTAssertEqual(self.groups(credentials, in: nil, filter: "repo").map(\.title), ["agora-build/astation"])
        XCTAssertTrue(groups.flatMap(\.rows).allSatisfy { !$0.unused }, "nothing is hidden outside a project")
        XCTAssertEqual(groups[4].rows[0].detail, "Claude Code everywhere else")
    }

    func testAtemsDirectoryOfRepoNamesIsNotListedAmongTheVaults() {
        func vault(_ id: String, _ name: String, _ scope: ConnectionPlace) -> ScopedItem {
            ScopedItem(id: id, kind: .vault, name: name, scope: scope)
        }
        let vaults = [vault("v1", "Release notes draft", .project("p1")), vault("v2", "atem.repos", .global), vault("v3", "Runbook", .global)]
        XCTAssertTrue(ScopedList.isRepoDirectory(vaults[1]))
        XCTAssertEqual(groups(vaults, in: nil).flatMap(\.rows).map(\.item.id), ["v1", "v3"])
        XCTAssertEqual(groups(vaults, in: truckGenie, filter: "global").flatMap(\.rows).map(\.item.id), ["v3"])
        XCTAssertFalse(ScopedList.isRepoDirectory(credential("c", "atem.repos", .global)), "only the vault is Atem's")

        XCTAssertEqual(pick(.add(.vault)).edit(name: " atem.repos ", to: .global, among: vaults),
            .refused("Atem keeps its list of repo names under that name. Pick another."))
        XCTAssertEqual(pick(.add(.vault)).edit(name: "Atem.Repos", to: .project("p1"), among: []), .refused(ScopePick.vaultReserved))
        XCTAssertEqual(pick(.add(.fact)).edit(name: "atem.repos", to: .global, among: []),
            .save(.add(ScopedItem(kind: .fact, name: "atem.repos", scope: .global), value: nil), reason: nil), "a fact may say it")
    }

    func testFactsAndVaultsShowEveryScopeThatApplies() {
        let facts = [fact("m1", "Relay tests need Valkey on :56379", .repo(astation)),
            fact("m2", "Run the delegated tests with one test thread", .repo(atem)),
            fact("m3", "Run tests before committing", .project("p1")), fact("m4", "Run tests before committing", .global)]
        let groups = groups(facts, in: truckGenie)
        XCTAssertEqual(groups.map(\.title), ["agora-build/astation", "truck-genie", "Everywhere"])
        XCTAssertEqual(groups.map(\.who), ["Agents working in this repo", "Truck and Genie", "Every paired host"])
        XCTAssertEqual(groups.flatMap(\.rows).map(\.detail), Array(repeating: "Saved by Truck on Dec 18", count: 3),
            "a closer scope hides no fact")
        XCTAssertTrue(groups.flatMap(\.rows).allSatisfy { !$0.unused })
    }

    // MARK: - The closest scope wins

    func testACloserScopeHidesACredentialOfTheSameName() {
        func hidden(_ item: ScopedItem, _ items: [ScopedItem], in project: AccountProject? = nil) -> String? {
            ScopedList.hidden(item, among: items, in: project ?? truckGenie, hosts: hosts)
        }
        let everywhere = credential("g", "ANTHROPIC_API_KEY", .global), project = credential("p", "anthropic_api_key", .project("p1"))
        let onGenie = credential("h", "ANTHROPIC_API_KEY", .host("Genie-3c4d")), onTruck = credential("t", "ANTHROPIC_API_KEY", .host("Truck-1a2b"))
        let repo = credential("r", "ANTHROPIC_API_KEY", .repo(astation)), other = credential("o", "ANTHROPIC_API_KEY", .repo(atem))

        XCTAssertEqual(hidden(everywhere, [everywhere, project]), "Not used here: truck-genie has its own", "ASCII case doesn't count")
        XCTAssertEqual(hidden(onGenie, [onGenie, project, repo]), "Not used here: agora-build/astation and truck-genie have their own",
            "every closer scope that has its own is named, in the lookup's order")
        XCTAssertEqual(hidden(everywhere, [everywhere, onGenie, project, repo]),
            "Not used here: agora-build/astation, truck-genie and Genie have their own")
        XCTAssertEqual(hidden(everywhere, [everywhere, onGenie, project]), "Not used here: truck-genie and Genie have their own")
        XCTAssertEqual(hidden(project, [everywhere, project, onGenie]), nil, "the project's wins over the host's and Global")
        XCTAssertEqual(hidden(project, [project, repo]), "Except in agora-build/astation: the repo has its own")
        XCTAssertEqual(hidden(everywhere, [everywhere, repo, onGenie]), "Except in agora-build/astation and on Genie: each has its own",
            "the host's own is named too, not only the repo's")
        XCTAssertEqual(hidden(everywhere, [everywhere, repo, onGenie, onTruck]),
            "Except in agora-build/astation and on Genie and Truck: each has its own")
        XCTAssertEqual(hidden(onGenie, [onGenie, repo]), "Except in agora-build/astation: the repo has its own")
        XCTAssertEqual(hidden(everywhere, [everywhere, onGenie]), "Except on Genie: the host has its own")
        XCTAssertEqual(hidden(everywhere, [everywhere, onGenie, onTruck]), "Except on Genie and Truck: the host has its own")
        XCTAssertEqual(hidden(repo, [everywhere, project, onGenie, repo]), nil, "nothing is closer than the repo")
        XCTAssertEqual(hidden(onGenie, [everywhere, onGenie]), nil)
        XCTAssertEqual(hidden(everywhere, [everywhere, other]), nil, "a repo the project doesn't have")
        XCTAssertEqual(hidden(everywhere, [everywhere, other, repo], in: app),
            "Except in agora-build/atem and agora-build/astation: the repo has its own")
        XCTAssertEqual(hidden(everywhere, [everywhere, credential("x", "OPENAI_API_KEY", .project("p1"))]), nil)
        let facts = [fact("m1", "Run tests", .project("p1")), fact("m2", "Run tests", .global)]
        XCTAssertEqual(hidden(facts[1], facts), nil)

        let rows = groups(credentials, in: truckGenie).flatMap(\.rows)
        XCTAssertEqual(rows.first { $0.item.id == "c5" }?.detail, "Not used here: truck-genie has its own")
        XCTAssertEqual(rows.filter(\.unused).map(\.item.id), ["c5"], "only one that is never used is struck through")
        let except = groups([credential("g", "NPM_TOKEN", .global, description: "Publishes"), credential("h", "NPM_TOKEN", .host("Genie-3c4d"))],
            in: truckGenie).flatMap(\.rows)
        XCTAssertEqual(except.map(\.detail), ["", "Except on Genie: the host has its own"])
        XCTAssertEqual(except.map(\.unused), [false, false])
    }

    // MARK: - From connections

    func testWhatAtemSeesOfTheConnectionsComesFirst() {
        typealias Item = AccountConnection.Item
        let agora = AccountConnection(id: "agora", source: "Agora Console", service: "Agora", only: ["a1", "a2", "a3"], items: [
            Item(id: "a1", name: "Astation dev", places: [.project("p1")], isDefault: true),
            Item(id: "a2", name: "Playground", places: [.host("Linux-5e6f"), .repo(atem)], defaultIn: ["p2"]),
            Item(id: "a3", name: "Production"),
            Item(id: "a4", name: "Billing", places: [.global]),
        ])
        let all = ScopedList.connected([agora], in: nil, projects: projects, hosts: hosts)
        XCTAssertEqual(all.map(\.title), ["Agora: Astation dev", "Agora: Playground", "Agora: Production"], "not one hidden from Atem")
        XCTAssertEqual(all.map(\.detail), ["truck-genie", "agora-build/atem, Build Linux", "No access yet"])
        XCTAssertEqual(all.map(\.pills), [["Default"], ["Default in Astation app"], []])
        XCTAssertEqual(ScopedList.connected([agora], in: truckGenie, projects: projects, hosts: hosts).map(\.title), ["Agora: Astation dev"])
        XCTAssertEqual(ScopedList.connected([agora], in: app, projects: projects, hosts: hosts).map(\.title), ["Agora: Playground"])

        let everywhere = AccountConnection(id: "agora", source: "Agora Console", service: "Agora", only: ["a4"],
            items: [Item(id: "a4", name: "Billing", places: [.global])])
        XCTAssertEqual(ScopedList.connected([everywhere], in: app, projects: projects, hosts: hosts).map(\.detail), ["Every host"])
    }

    // MARK: - The sheet

    func testTheSheetSaysWhatItDoes() {
        let key = credentials[1], fact = fact("m1", "Run tests before committing", .global)
        let add = pick(.add(.credential), in: truckGenie)
        XCTAssertEqual([add.title, add.text, add.note, add.button],
            ["Add Credential", "Pick where agents should find it.", "Atem puts it into commands that need it.", "Save with Touch ID"])
        XCTAssertEqual([pick(.add(.fact)).title, pick(.add(.fact)).note, pick(.add(.fact)).button],
            ["Add Fact", "Agents can add these too.", "Save"])
        XCTAssertEqual([pick(.add(.vault)).title, pick(.add(.vault)).button], ["New Vault", "Save"])

        let move = pick(.move(key), in: truckGenie)
        XCTAssertEqual([move.title, move.text, move.button],
            ["Change scope of ANTHROPIC_API_KEY", "Now: truck-genie. Pick where agents should find it.", "Save with Touch ID"])
        XCTAssertEqual(pick(.move(fact)).text, "Now: Global. Pick where agents should find it.")
        XCTAssertEqual(pick(.move(fact)).button, "Save")

        let copy = pick(.copy(key), in: truckGenie)
        XCTAssertEqual([copy.title, copy.text, copy.button], ["Copy ANTHROPIC_API_KEY to",
            "From: truck-genie, where it stays. The copy is separate, so changing one later doesn’t change the other.",
            "Copy with Touch ID"])
        XCTAssertEqual(pick(.copy(fact)).button, "Copy")
        XCTAssertEqual(ScopedItem.Kind.allCases.map(\.addButton), ["Add Credential…", "Add Fact…", "New Vault…"])
        XCTAssertEqual(ScopedItem.Kind.allCases.map(\.deleteButton), ["Delete Credential…", "Delete Fact…", "Delete Vault…"])
    }

    func testAProjectsSheetOffersItsOwnScopes() {
        let add = pick(.add(.credential), in: truckGenie)
        XCTAssertEqual(add.rows.map(\.title), ["One Git repo", "This project: truck-genie", "One host", "Global"])
        XCTAssertEqual(add.rows.map(\.scope), ["repo", "project", "host", "global"])
        XCTAssertEqual(add.rows.map { $0.choices.map(\.name) }, [["agora-build/astation"], ["truck-genie"], ["Truck", "Genie"], ["Global"]])
        XCTAssertEqual(add.rows.map { $0.choices.map(\.who) },
            [["Truck, Genie and Build Linux"], ["Truck and Genie"], ["Only Truck", "Only Genie"], ["Every paired host"]])
        XCTAssertEqual(add.rows.map(\.menu), [true, false, true, false], "the project and Global have nothing to choose")
        XCTAssertEqual(add.rows.map(\.initial), [.repo(astation), .project("p1"), .host("Truck-1a2b"), .global])
        XCTAssertEqual(pick(.add(.fact), in: truckGenie).rows[0].choices.map(\.who), ["Agents working in this repo"])

        let bare = AccountProject(id: "p3", name: "Bare", address: "Bare", hosts: [], messaging: false, repos: [])
        let none = pick(.add(.credential), in: bare, projects: projects + [bare])
        XCTAssertEqual(none.rows.map(\.choices.count), [0, 1, 0, 1], "a row with nothing to choose can't be picked")
        XCTAssertEqual(none.rows.map(\.empty), ["Add a repo to this project first", "No hosts yet", "No hosts yet", ""])
        XCTAssertEqual(none.rows[1].choices.map(\.who), ["No hosts yet"])
    }

    func testTheAccountsSheetAndACopyOfferEveryScope() {
        let add = pick(.add(.credential))
        XCTAssertEqual(add.rows.map(\.title), ["One Git repo", "One project", "One host", "Global"])
        XCTAssertEqual(add.rows.map { $0.choices.map(\.name) }, [["agora-build/astation", "agora-build/atem"],
            ["truck-genie", "Astation app"], ["Truck", "Genie", "Build Linux"], ["Global"]])
        XCTAssertEqual(add.rows.map(\.menu), [true, true, true, false])
        XCTAssertEqual(pick(.add(.credential), projects: []).rows[0].empty, "Add a repo to a project first")

        let onGenie = credentials[4]
        XCTAssertEqual(pick(.copy(onGenie), in: truckGenie).rows.map { $0.choices.map(\.name) }, add.rows.map { $0.choices.map(\.name) },
            "a copy may go to any project, host or repo")
        XCTAssertEqual(pick(.copy(onGenie), in: truckGenie).rows.map(\.initial),
            [.repo(astation), .project("p1"), .host("Genie-3c4d"), .global], "each menu starts at the item's own, else the first")
        let stray = credential("s", "VOX_KEY", .repo("github.com/agora-build/vox"))
        XCTAssertEqual(pick(.move(stray)).rows[0].choices.map(\.name), ["agora-build/astation", "agora-build/atem", "agora-build/vox"],
            "with the item's own repo, though no project has it")
    }

    func testANewItemStartsInTheProjectElseTheHostAndNeverGlobal() {
        XCTAssertEqual(pick(.add(.credential), in: truckGenie).initial, "project")
        XCTAssertEqual(pick(.add(.fact)).initial, "project")
        XCTAssertEqual(pick(.add(.vault), projects: []).initial, "host")
        XCTAssertNil(pick(.add(.credential), projects: [], hosts: []).initial, "nothing is picked rather than Global")
        XCTAssertEqual(pick(.move(credentials[6]), in: truckGenie).initial, "global", "Change Scope starts at the item's own")
        XCTAssertEqual(pick(.move(credentials[4])).initial, "host")
        XCTAssertNil(pick(.copy(credentials[1]), in: truckGenie).initial, "a copy waits for a scope to be picked")
    }

    // MARK: - Saving

    func testAddingACredentialGivesOneChangeToConfirm() {
        let add = pick(.add(.credential), in: truckGenie)
        XCTAssertEqual(add.edit(name: " NPM_TOKEN ", value: "secret", description: " Publishes\nthe packages ", service: "", to: .project("p1"),
            among: credentials),
            .save(.add(ScopedItem(kind: .credential, name: "NPM_TOKEN", description: "Publishes the packages", scope: .project("p1")),
                value: "secret"), reason: "save NPM_TOKEN for truck-genie"),
            "the same name may exist in another project")
        XCTAssertEqual(add.edit(name: "DEPLOY_KEY", value: "secret", to: .global, among: []),
            .save(.add(ScopedItem(kind: .credential, name: "DEPLOY_KEY", scope: .global), value: "secret"), reason: "save DEPLOY_KEY for Global"))
        guard case .save(_, let reason) = add.edit(name: "K", value: "v", to: .repo(astation), among: []) else { return XCTFail() }
        XCTAssertEqual(reason, "save K for agora-build/astation")
        guard case .save(_, let onHost) = add.edit(name: "K", value: "v", to: .host("Genie-3c4d"), among: []) else { return XCTFail() }
        XCTAssertEqual(onHost, "save K for Genie")
    }

    func testACredentialNeedsANameAValueAndAFreeNameInItsScope() {
        let add = pick(.add(.credential), in: truckGenie)
        func refused(_ name: String, _ value: String = "secret", service: String = "", to place: ConnectionPlace = .project("p1")) -> String? {
            if case .refused(let why) = add.edit(name: name, value: value, service: service, to: place, among: credentials) { return why }
            return nil
        }
        XCTAssertEqual(refused("  "), "Give it a name.")
        XCTAssertEqual(refused("NPM TOKEN"), "Use a name of 1 to 64 letters, digits, '.', '_' or '-', starting with a letter or digit.")
        XCTAssertEqual(refused("-NPM"), RemoteCredentialError.invalidName.errorDescription)
        XCTAssertEqual(refused("Atem.Names"), "Atem keeps its list of names under that name. Pick another.")
        XCTAssertEqual(refused("NPM_TOKEN", ""), "Enter a value of 1 to 65,536 bytes with no NUL character.")
        XCTAssertEqual(refused("NPM_TOKEN", "a\0b"), RemoteCredentialError.invalidValue.errorDescription)
        XCTAssertEqual(refused("NPM_TOKEN", service: "Fish/Audio"), ScopePick.badService)
        XCTAssertEqual(refused("NPM_TOKEN", service: String(repeating: "a", count: 33)), ScopePick.badService)
        XCTAssertEqual(refused("anthropic_api_key"), "That name is already in this scope.", "ASCII case doesn't count")
        XCTAssertEqual(refused("ANTHROPIC_API_KEY", to: .global), "That name is already in this scope.")
        XCTAssertNil(refused("ANTHROPIC_API_KEY", to: .host("Genie-3c4d")), "the same name may exist in several scopes")
        XCTAssertNil(refused("NPM_TOKEN", service: " Fish Audio "))
    }

    func testWhatAHostsCredentialsModeRefusesIsRefusedBeforeItIsSaved() {
        let add = pick(.add(.credential), in: truckGenie)
        func refused(_ name: String, _ value: String, to place: ConnectionPlace = .host("Linux-5e6f")) -> String? {
            if case .refused(let why) = add.edit(name: name, value: value, to: place, among: credentials) { return why }
            return nil
        }
        XCTAssertEqual(refused("ANTHROPIC_BASE_URL", "http://api.example.com"),
            "ANTHROPIC_BASE_URL must be an https:// URL with a DNS host name, and no user info, query or fragment.")
        XCTAssertEqual(refused("ANTHROPIC_BASE_URL", "https://user@api.example.com"), RemoteCredentialError.invalidURL.errorDescription)
        XCTAssertNil(refused("ANTHROPIC_BASE_URL", "https://api.example.com"))
        XCTAssertNil(refused("OPENAI_BASE_URL", "http://localhost:8080/v1"), "only the names that the launch mode reads")

        XCTAssertEqual(refused("ANTHROPIC_API_KEY", "sk ant"), "ANTHROPIC_API_KEY must be 1 to 4,096 bytes of visible ASCII.")
        XCTAssertEqual(refused("ANTHROPIC_AUTH_TOKEN", String(repeating: "a", count: 4097)),
            "ANTHROPIC_AUTH_TOKEN must be 1 to 4,096 bytes of visible ASCII.")
        XCTAssertNil(refused("ANTHROPIC_AUTH_TOKEN", String(repeating: "a", count: 4096)))
        XCTAssertNil(refused("NPM_TOKEN", "two words"), "any other value is saved as typed")

        // The project and Global each hold ANTHROPIC_API_KEY.
        let both = "This scope already holds ANTHROPIC_API_KEY. Keep one of ANTHROPIC_API_KEY and ANTHROPIC_AUTH_TOKEN."
        XCTAssertEqual(refused("ANTHROPIC_AUTH_TOKEN", "token", to: .project("p1")), both)
        XCTAssertEqual(refused("ANTHROPIC_AUTH_TOKEN", "token", to: .global), both)
        XCTAssertNil(refused("ANTHROPIC_AUTH_TOKEN", "token", to: .project("p2")), "another scope may hold the other key")
    }

    func testAValueIsSavedAsTypedWithinWhatAtemSeals() {
        let add = pick(.add(.credential), in: truckGenie)
        func edit(_ value: String) -> ScopedEdit { add.edit(name: "DEPLOY_KEY", value: value, to: .project("p1"), among: []) }
        func saved(_ value: String) -> String? {
            if case .save(.add(_, let kept), _) = edit(value) { return kept }
            return nil
        }
        let pem = "-----BEGIN PRIVATE KEY-----\nMIIEvQ\r\nIBADAN\n-----END PRIVATE KEY-----\n"
        XCTAssertEqual(saved(pem), pem, "a pasted key keeps its line breaks")
        XCTAssertEqual(saved("  padded  "), "  padded  ")

        // Atem seals {"v":1,"kind":"value","value":"…"}, and its 65,536 bytes count that: 33 bytes around the value.
        XCTAssertEqual(ScopePick.sealed(value: "a\"b\n"), #"{"kind":"value","v":1,"value":"a\"b\n"}"#)
        XCTAssertEqual(ScopePick.sealed(value: "")?.utf8.count, 33)
        XCTAssertNotNil(saved(String(repeating: "a", count: 65_503)), "the longest plain value that fits")
        XCTAssertEqual(edit(String(repeating: "a", count: 65_504)),
            .refused("That value is too long. Atem keeps at most 65,536 bytes, counting what it adds to store it."))
        XCTAssertNotNil(saved(String(repeating: "a\n", count: 21_834)), "a line break is two bytes sealed")
        XCTAssertEqual(edit(String(repeating: "a\n", count: 21_835)), .refused(ScopePick.valueTooLong),
            "65,505 bytes of value, which sealing makes too long")
        XCTAssertNotNil(saved(String(repeating: "語", count: 21_834)))
        XCTAssertEqual(edit(String(repeating: "語", count: 21_835)), .refused(ScopePick.valueTooLong))
    }

    func testAValueWithALineBreakIsShownWhileItIsEdited() {
        XCTAssertFalse(ScopePick.severalLines(""))
        XCTAssertFalse(ScopePick.severalLines("two words"), "one line stays hidden")
        XCTAssertTrue(ScopePick.severalLines("-----BEGIN PRIVATE KEY-----\nMIIEvQ"))
        XCTAssertTrue(ScopePick.severalLines("{\r\n  \"type\": \"service_account\"\r\n}"), "a key file saved on Windows")
        XCTAssertTrue(ScopePick.severalLines("secret\n"))
        XCTAssertEqual(ScopePick.valueShown, "This value has several lines, so it is shown while you edit it.")
    }

    func testOnlyTheAccountsListOffersToStartOver() {
        let lost = RemoteCredentialError.takeoverRequired(signer: "mgr-1")
        XCTAssertTrue(ScopedList.startsOver(lost))
        XCTAssertEqual(ScopedList.unread(lost, in: nil), lost.localizedDescription)
        XCTAssertFalse(ScopedList.startsOver(lost, in: app), "it deletes the credentials of every scope")
        XCTAssertEqual(ScopedList.unread(lost, in: app),
            "The devices that could open this account’s saved credentials are gone. Start over in Settings › Credentials.")
        XCTAssertFalse(ScopedList.startsOver(RemoteCredentialError.waitingForKeys(signer: "mgr-1")), "another manager can hand them over")
        XCTAssertFalse(ScopedList.startsOver(AtemCredentialServiceError.signedOut))
    }

    @MainActor func testTheValueFieldHidesOneLineAndShowsSeveral() throws {
        _ = NSApplication.shared
        let model = ValueModel(), hosting = NSHostingView(rootView: ValueHost(model: model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 200), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func field() -> NSTextField? { descendants(hosting).compactMap { $0 as? NSTextField }.first(where: \.isEditable) }
        func wait(_ done: () -> Bool) {
            let end = Date().addingTimeInterval(5)
            while !done(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        }

        wait { field() != nil }
        let hidden = try XCTUnwrap(field() as? NSSecureTextField, "one line is drawn as dots")
        XCTAssertTrue(window.makeFirstResponder(hidden))
        // Pasted from a pasteboard of the test's own.
        let pem = "-----BEGIN PRIVATE KEY-----\nMIIEvQ\r\nIBADAN\n-----END PRIVATE KEY-----\n"
        let board = NSPasteboard(name: NSPasteboard.Name("ScopedItemsTests.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.setString(pem, forType: .string)
        XCTAssertEqual((hidden.currentEditor() as? NSTextView)?.readSelection(from: board), true)
        wait { field().map { !($0 is NSSecureTextField) } ?? false }
        XCTAssertEqual(model.value, pem, "a pasted key keeps its line breaks")
        let shown = try XCTUnwrap(field())
        XCTAssertFalse(shown is NSSecureTextField)
        XCTAssertEqual(shown.stringValue, pem, "several lines are shown in full")

        // A secret is typed as it is: nothing is corrected or substituted.
        XCTAssertTrue(window.makeFirstResponder(shown))
        let editor = try XCTUnwrap(shown.currentEditor() as? NSTextView)
        XCTAssertFalse(editor.isAutomaticQuoteSubstitutionEnabled)
        XCTAssertFalse(editor.isAutomaticDashSubstitutionEnabled)
        XCTAssertFalse(editor.isAutomaticSpellingCorrectionEnabled)

        model.value = "one line"
        wait { field() is NSSecureTextField }
        XCTAssertTrue(field() is NSSecureTextField, "one line is hidden again")
    }

    func testChangeValueSavesTheNewValueWhereTheCredentialIs() {
        let key = credentials[1], notary = credentials[0]
        let change = ValueChange(key, projects: projects, hosts: hosts)
        XCTAssertEqual(change.title, "Change value of ANTHROPIC_API_KEY")
        XCTAssertEqual(change.text, "In truck-genie. The new value takes the place of the old one.")
        XCTAssertEqual(change.edit(value: "sk-ant-2", among: credentials),
            .save(.changeValue(key, value: "sk-ant-2"), reason: "change the value of ANTHROPIC_API_KEY in truck-genie"))

        let pem = "-----BEGIN PRIVATE KEY-----\nMIIEvQ\r\nIBADAN\n-----END PRIVATE KEY-----\n"
        XCTAssertEqual(ValueChange(notary, projects: projects, hosts: hosts).edit(value: pem, among: credentials),
            .save(.changeValue(notary, value: pem), reason: "change the value of APPLE_NOTARY_KEY in agora-build/astation"),
            "a pasted key keeps its line breaks")
        XCTAssertEqual(ValueChange(credentials[6], projects: projects, hosts: hosts).text,
            "In Global. The new value takes the place of the old one.")
    }

    func testChangeValueRefusesWhatAddRefusesForAValue() {
        func refused(_ item: ScopedItem, _ value: String, among items: [ScopedItem]? = nil) -> String? {
            let edit = ValueChange(item, projects: projects, hosts: hosts).edit(value: value, among: items ?? credentials)
            if case .refused(let why) = edit { return why }
            return nil
        }
        let npm = credentials[3], key = credentials[1]
        XCTAssertEqual(refused(npm, ""), "Enter a value of 1 to 65,536 bytes with no NUL character.")
        XCTAssertEqual(refused(npm, "a\0b"), RemoteCredentialError.invalidValue.errorDescription)
        XCTAssertEqual(refused(npm, String(repeating: "a", count: 65_504)), ScopePick.valueTooLong)
        XCTAssertNil(refused(npm, String(repeating: "a", count: 65_503)))
        XCTAssertNil(refused(npm, "two words"), "any other value is saved as typed")

        // What a host's credentials launch mode can't use.
        XCTAssertEqual(refused(key, "sk ant"), "ANTHROPIC_API_KEY must be 1 to 4,096 bytes of visible ASCII.")
        XCTAssertNil(refused(key, "sk-ant-2"))
        let url = credential("c10", "ANTHROPIC_BASE_URL", .host("Linux-5e6f"))
        XCTAssertEqual(refused(url, "http://api.example.com"), RemoteCredentialError.invalidURL.errorDescription)
        XCTAssertNil(refused(url, "https://api.example.com"))
        let token = credential("c11", "ANTHROPIC_AUTH_TOKEN", .project("p1"))
        let elsewhere = credential("c12", "ANTHROPIC_AUTH_TOKEN", .project("p2"))
        XCTAssertEqual(refused(token, "token", among: credentials + [token, elsewhere]),
            "This scope already holds ANTHROPIC_API_KEY. Keep one of ANTHROPIC_API_KEY and ANTHROPIC_AUTH_TOKEN.")
        XCTAssertNil(refused(elsewhere, "token", among: credentials + [token, elsewhere]), "another scope may hold the other key")
    }

    func testTheFirstKeySavedForAServiceIsItsDefault() {
        typealias Item = AccountConnection.Item
        let add = pick(.add(.credential), in: truckGenie)
        func added(_ service: String, connections: [AccountConnection] = []) -> ScopedItem? {
            if case .save(.add(let item, _), _) = add.edit(name: "NEW_KEY", value: "secret", service: service, to: .project("p1"),
                among: credentials, connections: connections) { return item }
            return nil
        }
        XCTAssertEqual(added(" ElevenLabs ")?.service, "ElevenLabs")
        XCTAssertEqual(added("ElevenLabs")?.isDefault, true)
        XCTAssertEqual(added("Fish Audio")?.isDefault, false, "Fish Audio has its default")
        XCTAssertEqual(added("fish audio")?.isDefault, false, "a service's name doesn't count ASCII case")
        XCTAssertNil(added("")?.service)
        XCTAssertEqual(added("")?.isDefault, false)

        // A service has one default for the account, whether its keys are named values or come from a connection.
        let agora = AccountConnection(id: "agora", source: "Agora Console", service: "Agora", only: ["a1"],
            items: [Item(id: "a1", name: "Astation dev", isDefault: true), Item(id: "a2", name: "Billing")])
        XCTAssertEqual(added("Agora", connections: [agora])?.isDefault, false, "the connection's keys came first")
        XCTAssertEqual(added("AGORA", connections: [agora])?.isDefault, false)
        XCTAssertEqual(added("ElevenLabs", connections: [agora])?.isDefault, true)
        var unseen = agora
        unseen.see([])
        XCTAssertEqual(added("Agora", connections: [unseen])?.isDefault, true, "a connection Atem sees nothing of has no key yet")
    }

    func testAFactOrAVaultIsSavedAtOnce() {
        let facts = [fact("m1", "Run tests before committing", .global)]
        XCTAssertEqual(pick(.add(.fact), in: truckGenie).edit(name: " Node is under ~/.local/bin ", to: .host("Genie-3c4d"), among: facts),
            .save(.add(ScopedItem(kind: .fact, name: "Node is under ~/.local/bin", scope: .host("Genie-3c4d")), value: nil), reason: nil),
            "no reason, so no Touch ID")
        XCTAssertEqual(pick(.add(.vault), in: truckGenie).edit(name: "Release notes draft", to: .project("p1"), among: []),
            .save(.add(ScopedItem(kind: .vault, name: "Release notes draft", scope: .project("p1")), value: nil), reason: nil))
        XCTAssertEqual(pick(.add(.fact)).edit(name: " ", to: .global, among: []), .refused("Write something first."))
        XCTAssertEqual(pick(.add(.vault)).edit(name: "", to: .global, among: []), .refused("Write something first."))
        XCTAssertEqual(pick(.add(.fact)).edit(name: "Run tests before committing", to: .global, among: facts),
            .save(.add(ScopedItem(kind: .fact, name: "Run tests before committing", scope: .global), value: nil), reason: nil),
            "only a credential's name is checked")
    }

    func testChangeScopeMovesTheItem() {
        let key = credentials[1], everywhere = credentials[6], fact = fact("m1", "Run tests before committing", .global)
        XCTAssertEqual(pick(.move(key), in: truckGenie).edit(to: .host("Genie-3c4d"), among: credentials),
            .save(.move(key, to: .host("Genie-3c4d")), reason: "save ANTHROPIC_API_KEY for Genie"))
        XCTAssertEqual(pick(.move(key), in: truckGenie).edit(to: .global, among: credentials), .refused("That name is already in this scope."))
        XCTAssertEqual(pick(.move(everywhere), in: truckGenie).edit(to: .project("p1"), among: credentials),
            .refused("That name is already in this scope."))
        XCTAssertEqual(pick(.move(everywhere)).edit(to: .project("p2"), among: credentials),
            .save(.move(everywhere, to: .project("p2")), reason: "save ANTHROPIC_API_KEY for Astation app"))
        XCTAssertEqual(pick(.move(fact), in: truckGenie).edit(to: .project("p1"), among: [fact]), .save(.move(fact, to: .project("p1")), reason: nil))
    }

    func testCopyToMakesASeparateItem() {
        let key = credentials[1], fact = fact("m1", "Run tests before committing", .global)
        XCTAssertEqual(pick(.copy(key)).edit(to: .project("p2"), among: credentials),
            .save(.copy(key, to: .project("p2")), reason: "copy ANTHROPIC_API_KEY to Astation app"))
        XCTAssertEqual(pick(.copy(key)).edit(to: .global, among: credentials), .refused("That name is already in this scope."))
        XCTAssertEqual(pick(.copy(key)).edit(to: .project("p1"), among: credentials), .refused("That name is already in this scope."))
        XCTAssertEqual(pick(.copy(fact)).edit(to: .global, among: [fact]), .refused("It’s already in this scope. Pick another."))
        XCTAssertEqual(pick(.copy(fact)).edit(to: .repo(atem), among: [fact]), .save(.copy(fact, to: .repo(atem)), reason: nil))
    }

    func testDeletingAndTheDefaultSayWhatTouchIDConfirms() {
        XCTAssertEqual(ScopedList.deleteReason(credentials[1], projects: projects, hosts: hosts), "delete ANTHROPIC_API_KEY from truck-genie")
        XCTAssertEqual(ScopedList.deleteReason(credentials[6], projects: projects, hosts: hosts), "delete ANTHROPIC_API_KEY from Global")
        XCTAssertNil(ScopedList.deleteReason(fact("m1", "Run tests", .global), projects: projects, hosts: hosts), "deleted at once")
        XCTAssertEqual(ScopedList.defaultReason(credentials[5]), "make FISH_AUDIO_DEMO_KEY the default for Fish Audio")
    }

    func testAProjectsTabSaysWhatItLists() {
        XCTAssertEqual(ScopedItem.Kind.credential.lead(project: "truck-genie"),
            "Keys and passwords agents in truck-genie can use. The closest scope wins: Git repo, project, host, then Global.")
        XCTAssertEqual(ScopedItem.Kind.fact.lead(project: "truck-genie"),
            "Facts agents in truck-genie are told. They see every scope that applies to them.")
        XCTAssertEqual(ScopedItem.Kind.vault.lead(project: "truck-genie"),
            "Shared notes agents in truck-genie can read and add to. They see every scope that applies to them.")
    }
}
