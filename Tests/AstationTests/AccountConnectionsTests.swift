import AstationRemote
import AtemClient
import XCTest
@testable import Menubar

final class AccountConnectionsTests: XCTestCase {
    private typealias Item = AccountConnection.Item

    private let truck = GroupHost(id: "Truck-1a2b", name: "Truck", label: "Truck (Truck-1a2b)", pairing: "Paired on Truck",
        status: .connected, hasKey: true)
    private let genie = GroupHost(id: "Genie-3c4d", name: "Genie", label: "Genie (Genie-3c4d)", pairing: "Paired on Truck",
        status: .available, hasKey: true)
    private let mini = GroupHost(id: "Mini-5e6f", name: "Mac mini", label: "Mac mini (Mini-5e6f)", pairing: "Paired on Wraith",
        status: .offline, hasKey: false)
    private var hosts: [GroupHost] { [truck, genie, mini] }
    private let astation = "github.com/agora-build/astation", atem = "github.com/agora-build/atem"

    private var truckGenie: AccountGroup {
        AccountGroup(id: "p1", name: "truck-genie", address: "truck-genie", hosts: ["Truck-1a2b", "Genie-3c4d"], messaging: true,
            repos: [astation])
    }
    private var app: AccountGroup {
        AccountGroup(id: "p2", name: "Astation app", address: "Astation-app", hosts: [], messaging: false, repos: [atem])
    }
    private var groups: [AccountGroup] { [truckGenie, app] }

    private let dev = Item(id: "a1", name: "Astation dev", description: "Test calls for Astation", places: [.group("p1")], isDefault: true)
    private let playground = Item(id: "a2", name: "Playground", description: "Demos and experiments", places: [.host("Genie-3c4d")],
        defaultIn: ["p2"])
    private let production = Item(id: "a3", name: "Production")
    private let billing = Item(id: "a4", name: "Billing", description: "Invoices for live customers")

    private let every: Set = ["a1", "a2", "a3", "a4"]

    private func agora(only: Set<String> = ["a1", "a2", "a3"], items: [Item]? = nil) -> AccountConnection {
        AccountConnection(id: "agora", source: "Agora Console", service: "Agora", account: "Example Inc", only: only,
            items: items ?? [dev, playground, production, billing])
    }

    // MARK: - The connection

    func testAConnectionShowsOnlyWhatAtemSees() {
        let connection = agora()
        XCTAssertEqual(connection.shown.map(\.name), ["Astation dev", "Playground", "Production"])
        XCTAssertEqual(connection.hiddenLine, "Hidden from Atem: Billing")
        XCTAssertEqual(connection.signedIn, "Signed in to Agora Console · Example Inc")
        XCTAssertEqual(connection.fullName(dev), "Agora: Astation dev")

        XCTAssertEqual(agora(only: every).shown.count, 4)
        XCTAssertNil(agora(only: every).hiddenLine)
        var unnamed = agora(only: [])
        unnamed.account = nil
        XCTAssertEqual(unnamed.shown, [])
        XCTAssertEqual(unnamed.hiddenLine, "Hidden from Atem: Astation dev, Playground, Production, Billing")
        XCTAssertEqual(unnamed.signedIn, "Signed in to Agora Console")
        unnamed.needsSignIn = true
        XCTAssertEqual(unnamed.signedIn, "Agora Console · Needs sign-in")
        XCTAssertNil(unnamed.signedOut, "nothing was saved for it")
    }

    func testAgoraBringsEveryProjectAndKeepsWhatWasSaved() {
        func project(_ id: String, _ name: String) -> AgoraProject {
            AgoraProject(id: id, name: name, vendorKey: id, signKey: "", status: "active", created: 0)
        }
        let fresh = AccountConnection.agora(projects: [project("a1", "Astation dev")], account: "Example Inc", saved: nil)
        XCTAssertEqual(fresh.items, [Item(id: "a1", name: "Astation dev")])
        XCTAssertEqual(fresh.shown, [], "a new connection starts with nothing ticked")
        XCTAssertEqual([fresh.source, fresh.service, fresh.signedIn], ["Agora Console", "Agora", "Signed in to Agora Console · Example Inc"])

        // Billing left Agora Console, Astation dev was renamed there, and Sandbox is new.
        let now = [project("a1", "Astation development"), project("a2", "Playground"), project("a3", "Production"), project("a9", "Sandbox")]
        let some = AccountConnection.agora(projects: now, account: nil, saved: agora())
        XCTAssertEqual(some.items.map(\.name), ["Astation development", "Playground", "Production", "Sandbox"])
        XCTAssertEqual(some.items[0].places, [.group("p1")])
        XCTAssertTrue(some.items[0].isDefault)
        XCTAssertEqual(some.items[1].defaultIn, ["p2"])
        XCTAssertEqual(some.items[1].description, "Demos and experiments")
        XCTAssertEqual(some.hiddenLine, "Hidden from Atem: Sandbox", "a new one starts hidden")
        XCTAssertEqual(AccountConnection.agora(projects: now, account: nil, saved: agora(only: every)).hiddenLine,
            "Hidden from Atem: Sandbox", "however many were ticked before")

        XCTAssertNil(fresh.revision, "nothing saved yet")
        var read = agora()
        read.revision = "r4"
        XCTAssertEqual(AccountConnection.agora(projects: now, account: nil, saved: read).revision, "r4",
            "the revision read goes back with the next change")
    }

    // MARK: - What Atem reads

    func testAReferenceIsTheServiceThenTheName() {
        let connection = agora()
        XCTAssertEqual(connection.ref(dev), "Agora:Astation dev")
        XCTAssertEqual(connection.ref(Item(id: "x", name: " Voice: demo ")), "Agora:Voice: demo", "the first colon ends the service")
        XCTAssertNil(connection.ref(Item(id: "x", name: "  ")))
        XCTAssertNil(connection.ref(Item(id: "x", name: String(repeating: "a", count: 65))), "a name has at most 64 characters")
        XCTAssertNotNil(connection.ref(Item(id: "x", name: String(repeating: "a", count: 64))))

        func service(_ name: String) -> String? {
            AccountConnection(id: "s", source: name, service: name, items: []).ref(dev)
        }
        XCTAssertEqual(service("Open Router.v2_x-1"), "Open Router.v2_x-1:Astation dev")
        XCTAssertNotNil(service(String(repeating: "a", count: 32)))
        for bad in ["", "-Agora", "Agora.", "Ag:ora", "Agorá", String(repeating: "a", count: 33)] {
            XCTAssertNil(service(bad), bad)
        }
    }

    func testAtemSeesOnlyWhatItCanReferTo() {
        let twin = Item(id: "a5", name: "astation DEV"), long = Item(id: "a6", name: String(repeating: "a", count: 65))
        let connection = agora(only: ["a1", "a5", "a6", "a4"], items: [dev, twin, long, billing])
        XCTAssertEqual(connection.nameable, ["a1", "a4"], "names that differ only in ASCII case are one, and the first keeps it")
        XCTAssertEqual(connection.shown.map(\.id), ["a1", "a4"])
        XCTAssertFalse(connection.sees(twin))

        var pick = ConnectionPick([connection])
        XCTAssertEqual(pick.parts[0].ticks.map(\.on), [true, false, false, true])
        XCTAssertEqual(pick.say(connection), "2 of 4. New ones stay hidden")
        pick.parts[0].ticks[1].on = true
        XCTAssertEqual(pick.say(connection), "2 of 4. New ones stay hidden", "a tick on one Atem can't refer to doesn't count")
        XCTAssertEqual(pick.only([connection]), ["agora": ["a1", "a4", "a5", "a6"]], "so nothing changed")
        pick.parts[0].ticks[3].on = false
        XCTAssertEqual(pick.only([connection]), ["agora": ["a1"]])

        let none = agora(only: ["a6"], items: [long])
        XCTAssertEqual(ConnectionPick([none]).only([none]), ["agora": ["a6"]], "one with nothing to tick keeps what it had")
    }

    func testTheListOfNamesHasAnEntryForEachItemAtemSeesAndTheDefaults() {
        var both = playground
        both.places = [.global, .group("p1"), .host("Genie-3c4d"), .repo(atem)]
        let names = ConnectionNames([agora(items: [dev, both, production, billing])])
        XCTAssertEqual(names.entries, [
            .init(ref: "Agora:Astation dev", description: "Test calls for Astation", scopes: [.group("p1")]),
            .init(ref: "Agora:Playground", description: "Demos and experiments",
                scopes: [.global, .group("p1"), .host("Genie-3c4d"), .repo(atem)]),
            .init(ref: "Agora:Production", description: "", scopes: []),
        ], "Billing isn't ticked, so it has no entry")
        XCTAssertEqual(names.defaults, [
            .init(service: "Agora", ref: "Agora:Astation dev", groupID: nil),
            .init(service: "Agora", ref: "Agora:Playground", groupID: "p2"),
        ])
        XCTAssertEqual(names.entries[1].scopes.map(\.scope), ["global", "group", "host", "repo"])
        XCTAssertEqual(names.entries[1].scopes.map(\.id), [nil, "p1", "Genie-3c4d", atem])

        XCTAssertEqual(ConnectionNames([agora(only: [])]), ConnectionNames([]))
    }

    /// The lists this Mac shows may be old or not read yet: what they don't have isn't shown, and a save keeps it.
    func testTheListOfNamesKeepsPlacesThisMacDoesNotList() {
        var item = dev
        item.places = [.group("p1"), .group("deleted"), .host("Gone-0000"), .host("Mini-5e6f"), .repo(astation),
            .repo("git.example.com/team/tool"), .global]
        item.defaultIn = ["deleted", "p2"]
        let connection = agora(items: [item])
        XCTAssertTrue(ConnectionPlace.repo(astation).isLive(groups: groups, hosts: hosts))
        XCTAssertFalse(ConnectionPlace.repo(astation).isLive(groups: [app], hosts: hosts), "a repo no group holds reaches no host")
        XCTAssertFalse(ConnectionPlace.host("Gone-0000").isLive(groups: groups, hosts: hosts))
        XCTAssertFalse(ConnectionPlace.group("deleted").isLive(groups: groups, hosts: hosts))
        XCTAssertTrue(ConnectionPlace.global.isLive(groups: [], hosts: []))

        let names = ConnectionNames([connection])
        XCTAssertEqual(names.entries.map(\.scopes), [item.places])
        XCTAssertEqual(names.defaults.map(\.groupID), [nil, "deleted", "p2"])
    }

    func testTheListOfNamesCleansADescriptionWhereverItCameFrom() {
        var item = dev
        item.description = " Voice\ncalls\u{0} for\u{200B} the app\t"
        var long = playground
        long.description = String(repeating: "語", count: 120)
        let names = ConnectionNames([agora(items: [item, long])])
        XCTAssertEqual(names.entries.map(\.description), ["Voice calls for the app", String(repeating: "語", count: 85)],
            "one line of at most 256 bytes with no control or format character")
        XCTAssertEqual(ConnectionDescription.listed(String(repeating: "a", count: 200)).count, 200,
            "the sheet's 120 characters are the sheet's, not the list's")
    }

    func testHidingAnItemTakesItsAccessAndItsDefaults() {
        var connection = agora()
        connection.see(["a2", "a4"])
        XCTAssertEqual(connection.shown.map(\.name), ["Playground", "Billing"])
        XCTAssertEqual(connection.items[0], Item(id: "a1", name: "Astation dev", description: "Test calls for Astation"))
        XCTAssertEqual(connection.items[1], playground)
        XCTAssertEqual(ConnectionNames([connection]).defaults,
            [.init(service: "Agora", ref: "Agora:Playground", groupID: "p2")])
    }

    func testServiceNamesThatDifferOnlyInCaseAreOne() {
        XCTAssertTrue(AccountConnection.sameService("Agora", "AGORA"))
        XCTAssertTrue(AccountConnection.sameService("Open Router", "open router"))
        XCTAssertFalse(AccountConnection.sameService("Agora", "Agora2"))
    }

    func testAServiceHasOneDefaultEverywhereAndOneInEachGroup() {
        var connection = agora()
        connection.makeDefault("a3", in: nil)
        XCTAssertEqual(connection.items.map(\.isDefault), [false, false, true, false])
        XCTAssertEqual(connection.items[1].defaultIn, ["p2"], "a group's own default stays")

        connection.makeDefault("a1", in: "p2")
        connection.makeDefault("a1", in: "p1")
        connection.makeDefault("a1", in: "p1")
        XCTAssertEqual(connection.items.map(\.defaultIn), [["p2", "p1"], [], [], []])
        XCTAssertEqual(ConnectionNames([connection]).defaults, [
            .init(service: "Agora", ref: "Agora:Astation dev", groupID: "p2"),
            .init(service: "Agora", ref: "Agora:Astation dev", groupID: "p1"),
            .init(service: "Agora", ref: "Agora:Production", groupID: nil),
        ])

        connection.update("a3") { $0.description = "Live calls" }
        XCTAssertEqual(connection.items[2].description, "Live calls")
    }

    // MARK: - A row

    func testARowSaysWhereItIsTheDefault() {
        XCTAssertEqual(ConnectionPage.pills(dev, groups: groups, hosts: hosts), ["Default"])
        XCTAssertEqual(ConnectionPage.pills(playground, groups: groups, hosts: hosts), ["Default in Astation app"])
        XCTAssertEqual(ConnectionPage.pills(playground, groups: [truckGenie], hosts: hosts), [], "a deleted group isn't named")
        XCTAssertEqual(ConnectionPage.pills(production, groups: groups, hosts: hosts), [])
    }

    func testARowSaysWhereAHostSetTheDefault() throws {
        let connection = agora(), (host, name) = (hosts[0].id, hosts[0].name)
        func set(_ ref: String, _ scope: DefaultScope) -> HostDefault { HostDefault(service: "Agora", reference: ref, scope: scope) }
        let shown = connection.with(hostDefaults: [
            (host, set("agora:PRODUCTION", .group(groupId: truckGenie.id))), (host, set("Agora:Production", .host)),
            (host, set("Agora:Production", .group(groupId: "gone"))), ("gone", set("Agora:Production", .host)),
            (host, set("Other:Production", .host)),
        ])
        let item = try XCTUnwrap(shown.items.first { $0.name == "Production" })
        XCTAssertEqual(ConnectionPage.pills(item, groups: groups, hosts: hosts),
            ["Default in \(truckGenie.name), on \(name)", "Default on \(name)"])
        XCTAssertEqual(shown.items.filter { !$0.hostDefaults.isEmpty }.map(\.name), ["Production"])
        XCTAssertEqual(ConnectionNames([shown]), ConnectionNames([connection]),
            "a host's own default isn't in the list of names")
    }

    func testARowListsItsPlacesByScopeAndLeavesOutOnesThatAreGone() {
        var item = production
        XCTAssertEqual(ConnectionPage.chips(item, groups: groups, hosts: hosts), [])

        item.places = [.global, .host("Mini-5e6f"), .host("Gone-0000"), .group("p2"), .group("deleted"), .repo(astation),
            .host("Truck-1a2b"), .repo("git.example.com/team/tool")]
        XCTAssertEqual(ConnectionPage.chips(item, groups: groups, hosts: hosts).map { "\($0.scope) \($0.name)" }, [
            "Git repo agora-build/astation", "Group Astation app", "Host Mac mini", "Host Truck", "Global Every host",
        ], "a repo no group holds is gone, like a deleted group or an unpaired host")
    }

    // MARK: - Choose What Atem Sees

    func testThePickSheetStartsFromWhatAtemSeesNow() {
        let pick = ConnectionPick([agora()])
        XCTAssertEqual(pick.parts.map(\.id), ["agora"])
        XCTAssertEqual(pick.parts[0].ticks.map(\.on), [true, true, true, false])
        XCTAssertEqual(pick.say(agora()), "3 of 4. New ones stay hidden")
        XCTAssertEqual(pick.note([agora()], groups: groups, hosts: hosts), "")
        XCTAssertEqual(pick.only([agora()]), ["agora": ["a1", "a2", "a3"]])
        XCTAssertEqual(ConnectionPick.reason, "change what Atem can see")
    }

    func testSavingThePickSheetUntouchedKeepsWhatAConnectionHad() {
        // Billing left Agora Console after it was ticked.
        let was = agora(only: every, items: [dev, playground, production])
        var pick = ConnectionPick([was])
        XCTAssertEqual(pick.parts[0].ticks.map(\.on), [true, true, true])
        XCTAssertEqual(pick.say(was), "All 3. New ones stay hidden")
        XCTAssertEqual(pick.only([was]), ["agora": every], "nothing changed, so there is nothing to save")

        pick.parts[0].ticks[2].on = false
        XCTAssertEqual(pick.only([was]), ["agora": ["a1", "a2"]])
        pick.parts[0].ticks[2].on = true
        XCTAssertEqual(pick.only([was]), ["agora": every], "ticked back, it is as it was")

        let nothingYet = agora(only: every, items: [])
        XCTAssertEqual(ConnectionPick([nothingYet]).only([nothingYet]), ["agora": every], "one that brings nothing yet keeps what it had")
    }

    func testTickingAWholeConnectionTicksWhatItHasNow() {
        var connection = agora()
        var pick = ConnectionPick([connection])
        // The connection's own checkbox ticks every row.
        for index in pick.parts[0].ticks.indices { pick.parts[0].ticks[index].on = true }
        XCTAssertEqual(pick.say(connection), "All 4. New ones stay hidden")
        XCTAssertEqual(pick.only([connection]), ["agora": every])

        // Agora Console gains a project after the whole connection was ticked.
        connection.see(every)
        connection.items.append(Item(id: "a9", name: "Sandbox"))
        XCTAssertEqual(connection.shown.map(\.id), ["a1", "a2", "a3", "a4"])
        XCTAssertEqual(connection.hiddenLine, "Hidden from Atem: Sandbox")
        pick = ConnectionPick([connection])
        XCTAssertEqual(pick.parts[0].ticks.map(\.on), [true, true, true, true, false])
        XCTAssertEqual(pick.say(connection), "4 of 5. New ones stay hidden")
        pick.parts[0].ticks[4].on = true
        XCTAssertEqual(pick.only([connection]), ["agora": every.union(["a9"])], "until the owner ticks it")

        for index in pick.parts[0].ticks.indices { pick.parts[0].ticks[index].on = false }
        XCTAssertEqual(pick.say(connection), "Hidden from Atem")
        XCTAssertEqual(pick.only([connection]), ["agora": []])
    }

    func testThePickSheetSaysWhatUntickingTakesAway() {
        var pick = ConnectionPick([agora()])
        pick.parts[0].ticks[1].on = false
        XCTAssertEqual(pick.note([agora()], groups: groups, hosts: hosts), "Agents lose Agora: Playground.")

        pick.parts[0].ticks[0].on = false
        XCTAssertEqual(pick.note([agora()], groups: groups, hosts: hosts),
            "Agents lose Agora: Astation dev. Agents lose Agora: Playground. Agora will have no default.")

        pick.parts[0].ticks[2].on = false
        XCTAssertEqual(pick.note([agora()], groups: groups, hosts: hosts),
            "Agents lose Agora: Astation dev. Agents lose Agora: Playground.", "with nothing left there is no default to miss")

        var unused = ConnectionPick([agora()])
        unused.parts[0].ticks[2].on = false
        XCTAssertEqual(unused.note([agora()], groups: groups, hosts: hosts), "", "nobody could use Production")
    }

    func testAPickRowSaysWhereItIsUsedElseItsDescription() {
        var everywhere = dev
        everywhere.places = [.global, .group("p1")]
        XCTAssertEqual(ConnectionPick.detail(everywhere, groups: groups, hosts: hosts), "Used in truck-genie, every host")
        XCTAssertEqual(ConnectionPick.detail(playground, groups: groups, hosts: hosts), "Used in Genie")
        XCTAssertEqual(ConnectionPick.detail(billing, groups: groups, hosts: hosts), "Invoices for live customers")
        XCTAssertEqual(ConnectionPick.detail(production, groups: groups, hosts: hosts), "No description")
    }

    // MARK: - Change Access

    func testChangeAccessListsEveryHostTheGroupsTheHostsAndTheRepos() {
        let access = ConnectionAccess(dev, of: agora(), groups: groups, hosts: hosts)
        XCTAssertEqual(access.title, "Access for Agora: Astation dev")
        XCTAssertEqual(access.reason, "change where agents can use Agora")
        XCTAssertEqual(access.parts.map(\.title), ["Global", "Groups", "Hosts", "Git repos"])
        XCTAssertEqual(access.parts[0].rows, [.init(place: .global, title: "Every host", detail: "All agents on your account")])
        XCTAssertEqual(access.parts[1].rows, [
            .init(place: .group("p1"), title: "truck-genie", detail: "Truck and Genie"),
            .init(place: .group("p2"), title: "Astation app", detail: "No hosts yet"),
        ])
        XCTAssertEqual(access.parts[2].rows.map(\.title), ["Truck (Truck-1a2b)", "Genie (Genie-3c4d)", "Mac mini (Mini-5e6f)"])
        XCTAssertEqual(Set(access.parts[2].rows.map(\.detail)), ["All agents on this host"])
        XCTAssertEqual(access.parts[3].rows, [
            .init(place: .repo(astation), title: "agora-build/astation", detail: "Truck and Genie"),
            .init(place: .repo(atem), title: "agora-build/atem", detail: "No hosts yet: add the repo to a group"),
        ])

        let bare = ConnectionAccess(dev, of: agora(), groups: [], hosts: [])
        XCTAssertEqual(bare.parts.map(\.title), ["Global"], "a part with nothing to tick isn't shown")
    }

    func testAnAgentToolOrAnMCPServerNeedsAPlace() {
        let access = ConnectionAccess("Phone control", places: [.global], button: "Save", needsPlace: true, groups: groups, hosts: hosts)
        XCTAssertEqual(access.title, "Access for Phone control")
        XCTAssertEqual(access.refusal([]), "Tick at least one place.")
        XCTAssertNil(access.refusal([.group("p1")]))
        XCTAssertNil(ConnectionAccess(dev, of: agora(), groups: groups, hosts: hosts).refusal([]), "a connection can stay without one")
    }

    func testChangeAccessStartsFromThePlacesStillOnOffer() {
        var item = dev
        item.places = [.group("p1"), .group("deleted"), .host("Gone-0000"), .repo("git.example.com/team/tool"), .repo(atem)]
        let access = ConnectionAccess(item, of: agora(), groups: groups, hosts: hosts)
        XCTAssertEqual(access.ticked(item.places), [.group("p1"), .repo(atem)])
        XCTAssertEqual(access.parts[3].rows.map(\.title), ["agora-build/astation", "agora-build/atem"],
            "a repo no group holds any more isn't offered")
        XCTAssertEqual(access.places([.repo(atem)]),
            [.repo(atem), .group("deleted"), .host("Gone-0000"), .repo("git.example.com/team/tool")],
            "what the sheet couldn't show stays as it was")
        XCTAssertEqual(access.note([]), "", "it can still be used where the sheet doesn't show")
        XCTAssertEqual(access.places([.global]), [.global])
        XCTAssertEqual(ConnectionPage.repos(groups: groups), [astation, atem])
    }

    func testChangeAccessTakesAsManyPlacesAsOneEntryOfTheListCanName() {
        let many = (0..<65).map { GroupHost(id: "host-\($0)", name: "Host \($0)", label: "Host \($0)", pairing: "Paired on Truck",
            status: .connected, hasKey: true) }
        let access = ConnectionAccess(dev, of: agora(), groups: groups, hosts: many)
        let all = Set(many.map { ConnectionPlace.host($0.id) })
        XCTAssertEqual(access.refusal(all), "Tick 64 places at most, or tick Every host.")
        XCTAssertNil(access.refusal(all.subtracting([.host("host-0")])), "64 fit")
        XCTAssertNil(access.refusal(all.union([.global])), "every host is saved alone")
        XCTAssertNil(access.refusal([]))
    }

    func testChangeAccessSavesWhatIsTickedAndEveryHostAlone() {
        let access = ConnectionAccess(dev, of: agora(), groups: groups, hosts: hosts)
        XCTAssertEqual(access.places([.repo(astation), .host("Genie-3c4d"), .group("p2")]),
            [.group("p2"), .host("Genie-3c4d"), .repo(astation)])
        XCTAssertEqual(access.places([.global, .group("p1"), .host("Truck-1a2b")]), [.global], "every host covers the rest")
        XCTAssertEqual(access.places([]), [])

        XCTAssertEqual(access.note([]), "No agent will be able to use it.")
        XCTAssertEqual(access.note([.global, .group("p1")]), "Every host already covers the rest.")
        XCTAssertEqual(access.note([.group("p1")]), "")
    }

    // MARK: - Make Default and Edit Description

    func testMakeDefaultOffersEverywhereOrOneGroup() {
        let choice = ConnectionDefault(playground, of: agora(), groups: groups, hosts: hosts)
        XCTAssertEqual(choice.title, "Make Playground the default Agora?")
        XCTAssertEqual(choice.text, "Agents that ask for Agora without a name get the default. They still need access to it.")
        XCTAssertEqual(choice.rows, [
            .init(group: nil, title: "Everywhere", detail: "Unless a group has its own", reason: "make Playground the default Agora"),
            .init(group: "p1", title: "Only in truck-genie", detail: "Truck and Genie",
                reason: "make Playground the default Agora in truck-genie"),
            .init(group: "p2", title: "Only in Astation app", detail: "No hosts yet",
                reason: "make Playground the default Agora in Astation app"),
        ])
    }

    func testADescriptionIsOneLineWithinAtemsBounds() {
        XCTAssertEqual(ConnectionDescription.title(dev, of: agora()), "Describe Agora: Astation dev")
        XCTAssertEqual(ConnectionDescription.reason(dev, of: agora()), "change the description of Agora: Astation dev")
        XCTAssertEqual(ConnectionDescription.saved("  Test calls for Astation \n"), "Test calls for Astation")
        XCTAssertEqual(ConnectionDescription.saved("Demos\nand\texperiments"), "Demos and experiments")
        XCTAssertEqual(ConnectionDescription.saved(String(repeating: "a", count: 130)).count, 120)
        XCTAssertEqual(ConnectionDescription.saved("   "), "")
        XCTAssertEqual(ConnectionDescription.saved("Live\u{0} calls\u{200B}\u{7F}"), "Live calls", "no control or format character")
        let wide = ConnectionDescription.saved(String(repeating: "語", count: 120))
        XCTAssertEqual(wide, String(repeating: "語", count: 85), "at most 256 bytes, cut between characters")
    }
}
