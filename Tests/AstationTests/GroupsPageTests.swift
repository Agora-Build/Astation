import AstationRemote
import Observation
import XCTest
@testable import Menubar

final class GroupsPageTests: XCTestCase {
    private let truck = GroupHost(id: "Truck-1a2b", name: "Truck", label: "Truck (Truck-1a2b)", pairing: "Paired on Truck",
        status: .connected, hasKey: true)
    private let genie = GroupHost(id: "Genie-3c4d", name: "Genie", label: "Genie (Genie-3c4d)", pairing: "Paired on Truck",
        status: .available, hasKey: false)
    private let mini = GroupHost(id: "Mini-5e6f", name: "Mac mini", label: "Mac mini (Mini-5e6f)", pairing: "Paired on Wraith",
        status: .connecting, hasKey: false)
    private let runner = GroupHost(id: "CI-7a8b", name: "CI Runner", label: "CI Runner (CI-7a8b)", pairing: "Paired on Truck",
        status: .offline, hasKey: true)
    private let laptop = GroupHost(id: "Old-9c0d", name: "Old Laptop", label: "Old Laptop (Old-9c0d)",
        pairing: "Paired on another device", status: .offline, hasKey: false)
    private var hosts: [GroupHost] { [truck, genie, mini, runner, laptop] }
    private let astation = "github.com/agora-build/astation", atem = "github.com/agora-build/atem"

    /// What each host's workspace listing said.
    private func seen(_ byHost: [String: [String]]) -> RemoteSeenRepos {
        var seen = RemoteSeenRepos()
        for (host, repos) in byHost { seen.read(["workspaces": repos.map { ["repo": $0] }], from: host) }
        return seen
    }

    private func group(_ name: String = "truck-genie", hosts: [String] = ["Truck-1a2b", "Genie-3c4d"], messaging: Bool = true,
        repos: [String] = ["github.com/agora-build/astation"]) -> AccountGroup {
        AccountGroup(id: "p-" + name, name: name, address: AccountGroup.address(from: name) ?? "", hosts: hosts,
            messaging: messaging, repos: repos)
    }

    // MARK: - The group

    func testAGroupSaysItsHostsAndMessaging() {
        XCTAssertEqual(group().summary, "2 hosts · 1 repo · Messaging on")
        XCTAssertEqual(group(hosts: ["Truck-1a2b"], messaging: false).summary, "1 host · 1 repo · Messaging off")
        XCTAssertEqual(group().detail, "2 hosts · 1 repo")
        XCTAssertEqual(group(hosts: [], repos: []).detail, "0 hosts · 0 repos")
        let utc = TimeZone(identifier: "UTC")!
        let style = Date.FormatStyle(locale: Locale(identifier: "en_US"), timeZone: utc)
        let created = Date(timeIntervalSince1970: 1_797_768_000), now = created.addingTimeInterval(86_400)
        XCTAssertEqual(GroupPage.detail(group(), created: created, now: now, style: style), "Created Dec 20 · 2 hosts · 1 repo")
        XCTAssertEqual(GroupPage.detail(group(), created: created, now: now.addingTimeInterval(86_400 * 30), style: style),
            "Created Dec 20, 2026 · 2 hosts · 1 repo")
        XCTAssertEqual(GroupPage.detail(group(), created: nil), "2 hosts · 1 repo")
    }

    func testTheAddressIsTheNamesAsciiLettersAndDigitsJoinedByHyphens() {
        XCTAssertEqual(AccountGroup.address(from: "truck-genie"), "truck-genie")
        XCTAssertEqual(AccountGroup.address(from: "  Astation app (v2)! "), "Astation-app-v2")
        XCTAssertEqual(AccountGroup.address(from: "Portal — 発売 2027"), "Portal-2027")
        XCTAssertEqual(AccountGroup.address(from: String(repeating: "a", count: 31) + " bcd"), String(repeating: "a", count: 31),
            "32 characters at most, and no hyphen left at the end")
        XCTAssertEqual(AccountGroup.address(from: String(repeating: "a", count: 40))?.count, 32)
        XCTAssertNil(AccountGroup.address(from: "発売"), "nothing a sender could type")
        XCTAssertNil(AccountGroup.address(from: "Astation"), "reserved for messages to Astation, in any case")
        XCTAssertEqual(AccountGroup.address(from: "Astation 2"), "Astation-2")
    }

    func testARepoKeyIsWhatTheSharedCoreMakesOfARemote() {
        XCTAssertEqual(AccountGroup.repo("git@github.com:Agora-Build/Atem.git"), atem, "the contract's example")
        XCTAssertEqual(AccountGroup.repo(" https://github.com/Agora-Build/Astation.git "), astation)
        XCTAssertEqual(AccountGroup.repo("github.com/agora-build/astation"), astation, "typed with no scheme")
        XCTAssertEqual(AccountGroup.repo("git@github.com:org/repo"), "github.com/org/repo", "an scp-style remote")
        XCTAssertEqual(AccountGroup.repo("ssh://git@github.com:2222/Org/Repo.git"), "github.com/org/repo", "no port")
        XCTAssertEqual(AccountGroup.repo("https://git.example.com:8443/Team/Tool/"), "git.example.com/team/tool",
            "no port and no slash at the end")
        XCTAssertEqual(AccountGroup.repo("https://github.com/org/repo.git/"), "github.com/org/repo")
        XCTAssertEqual(AccountGroup.repo("github.com/org/repo.git/"), "github.com/org/repo")
        XCTAssertEqual(AccountGroup.repo("http://git.example.com/Team/Tool"), "git.example.com/team/tool")
        XCTAssertEqual(AccountGroup.repo(astation), astation, "a key stays as it is")
        for nonsense in ["not a remote", "  ", "https://", "x", "github.com", "github.com/org/re po"] {
            XCTAssertNil(AccountGroup.repo(nonsense), nonsense)
        }
        XCTAssertNil(AccountGroup.repo("local:astation"), "a folder with no remote is no group repo")
        XCTAssertNil(AccountGroup.repo(" Local:astation"))
        XCTAssertEqual(GroupPage.badRepo, "Enter a Git remote such as github.com/owner/repo.")
        XCTAssertEqual(AccountGroup.shortName(repo: astation), "agora-build/astation")
        XCTAssertEqual(AccountGroup.shortName(repo: "git.example.com/team/tool"), "git.example.com/team/tool")
    }

    func testARepoIsShownAsGitSpellsItAndSavedByItsKey() {
        defer { RepoLabels.shared.byKey = [:] }
        let tool = "git.example.com/team/tool"
        var followed = false
        withObservationTracking { _ = AccountGroup.shortName(repo: astation) } onChange: { followed = true }
        RepoLabels.shared.byKey = [astation: "github.com/Agora-Build/Astation", tool: "git.example.com/Team/Tool"]
        XCTAssertTrue(followed, "an open page shows the names once they are read")

        XCTAssertEqual(AccountGroup.shortName(repo: astation), "Agora-Build/Astation")
        XCTAssertEqual(AccountGroup.shortName(repo: tool), "git.example.com/Team/Tool")
        XCTAssertEqual(AccountGroup.shortName(repo: atem), "agora-build/atem", "one with no name known")
        XCTAssertEqual(GroupPage.repoDetail(astation, ticked: ["Truck-1a2b"], hosts: hosts, seen: seen(["Truck-1a2b": ["github.com/Agora-Build/Astation"]])),
            "github.com/Agora-Build/Astation · checked out on Truck")
        XCTAssertEqual(GroupPage.example(group(), ticked: group().hosts, repos: [astation]), "truck-genie/Genie-3c4d/Astation")

        guard case .save(let created, _) = GroupPage.create(name: "Site", hosts: [], repos: [astation], messaging: false, existing: [])
        else { return XCTFail("not saved") }
        XCTAssertEqual(created.repos, [astation])

        // A group saved before its repo's name was known never undoes it.
        RepoLabels.shared.add([astation: astation, atem: "github.com/Agora-Build/Atem"])
        XCTAssertEqual(AccountGroup.shortName(repo: astation), "Agora-Build/Astation")
        XCTAssertEqual(AccountGroup.shortName(repo: atem), "Agora-Build/Atem")
    }

    func testATypedRepoKeepsItsCapitals() {
        defer { RepoLabels.shared.byKey = [:] }
        for (typed, name) in ["github.com/Agora-Build/Astation": "github.com/Agora-Build/Astation",
            " git@github.com:Agora-Build/Astation.git ": "github.com/Agora-Build/Astation",
            "https://user:TOKEN@GitHub.com:443/Agora-Build/Astation.git/": "github.com/Agora-Build/Astation", astation: astation] {
            XCTAssertEqual(AccountGroup.spelled(typed, repo: AccountGroup.repo(typed) ?? ""), name, typed)
        }
        XCTAssertEqual(AccountGroup.spelled("elsewhere", repo: astation), astation)

        // One the group has in lowercase, taken out and typed again, or only typed: there is a change to save.
        RepoLabels.shared.byKey = [astation: astation]
        var group = group()
        var draft = GroupDraft()
        draft.keep(repo: astation, false, in: group)
        XCTAssertTrue(draft.add("github.com/Agora-Build/Astation", to: group))
        XCTAssertTrue(draft.add("git@github.com:Agora-Build/Atem.git", to: group))
        XCTAssertFalse(draft.add("the portal repo", to: group))
        draft = draft.current(for: group, paired: hosts.map(\.id))
        XCTAssertEqual(GroupPage.unsaved(draft, hosts: hosts), "Unsaved: Adding 1 repo, renaming 1 repo.")
        let save = GroupSave(group, draft: draft, mode: .changes, hosts: hosts)
        XCTAssertEqual(save.group.repos, [astation, atem])
        XCTAssertEqual(save.lines.suffix(2).map(\.title), ["github.com/Agora-Build/Atem", "github.com/Agora-Build/Astation"])

        // The name is known here now, from a draft that was dropped or from a host, but not to the other devices.
        draft = GroupDraft()
        for _ in 1...2 { XCTAssertTrue(draft.add("github.com/Agora-Build/Astation", to: group)) }
        XCTAssertEqual(GroupPage.unsaved(draft, hosts: hosts), "Unsaved: Renaming 1 repo.")

        // Nothing to save once the group's document has it.
        group.savedNames = [astation: "github.com/Agora-Build/Astation"]
        XCTAssertTrue(draft.current(for: group, paired: hosts.map(\.id)).isEmpty)
        draft = GroupDraft()
        XCTAssertTrue(draft.add("github.com/Agora-Build/Astation", to: group))
        XCTAssertTrue(draft.isEmpty)
    }

    func testCredentialsInARemoteNeverReachThePage() {
        let key = AccountGroup.repo("https://user:TOKEN@github.com/Org/Repo.git")
        XCTAssertEqual(key, "github.com/org/repo")
        XCTAssertNil(AccountGroup.repo("user:TOKEN@github.com/org/repo.git"),
            "with no scheme the core reads an scp remote, and its key would hold the token")

        let group = group()
        var draft = GroupDraft()
        draft.keep(repo: key ?? "", true, in: group)
        let save = GroupSave(group, draft: draft, mode: .changes, hosts: hosts)
        let shown = [AccountGroup.shortName(repo: key ?? ""), GroupPage.badRepo, GroupPage.unsaved(draft, hosts: hosts) ?? "",
            GroupPage.repoDetail(key ?? "", ticked: group.hosts, hosts: hosts, seen: seen(["Truck-1a2b": [key ?? ""]])),
            GroupPage.example(group, ticked: group.hosts, repos: [key ?? ""]) ?? "", save.text, save.reason]
            + save.lines.map(\.title) + save.group.repos
        for text in shown {
            XCTAssertFalse(text.lowercased().contains("token") || text.contains("user"), text)
        }
        XCTAssertEqual(save.group.repos, [astation, "github.com/org/repo"])
    }

    func testAKeyTheCoreCouldNotPlaceIsRefused() {
        XCTAssertNil(AccountGroup.repo("https://github.com/org/repo.git?x=1#frag"))
        XCTAssertNil(AccountGroup.repo("file:///Users/someone/repo"))
        XCTAssertNil(AccountGroup.repo("user:secret@github.com/org/repo.git"))
        XCTAssertEqual(AccountGroup.repo("https://github.com:443/org/repo/"), "github.com/org/repo")
    }

    func testOnlyReposAGroupCanHoldAreSuggested() {
        let seen = seen(["Truck-1a2b": [atem], "Genie-3c4d": ["local:scratch", atem], "Mini-5e6f": [], "Gone-0000": [astation]])
        XCTAssertEqual(seen.repos, [astation, atem], "a folder with no remote isn't offered")
        XCTAssertEqual(GroupPage.seenOn(atem, hosts: hosts, seen: seen), "Seen on Truck, Genie")
        XCTAssertEqual(GroupPage.seenOn(astation, hosts: hosts, seen: seen), "Seen on your hosts", "its host isn't offered")
    }

    // MARK: - Hosts

    func testAHostJoinsWithItsKeyOnFileOrWhileItCanGiveOne() {
        XCTAssertEqual(hosts.map(\.canJoin), [true, true, true, true, false])
        XCTAssertEqual(genie.detail, "Paired on Truck")
        XCTAssertEqual(laptop.detail, "Paired on another device · Connect it once to add it to a group")
        let unknown = GroupHost(id: "h", name: "h", label: "h", pairing: "Paired on Truck", status: nil, hasKey: false)
        XCTAssertFalse(unknown.canJoin, "until Station answers, nothing says the host can give its key")
    }

    func testOnlyTheDeviceListsHostsAreGroupHosts() {
        let rows = [
            AtemClientListModel.HostRow(atemId: "Truck-1a2b", clientID: "relay-Truck-1a2b", label: "Truck (Truck-1a2b)",
                status: .connected, pairing: "Paired on Truck"),
            AtemClientListModel.HostRow(atemId: "Loose-0000", clientID: "socket-1", label: "Loose-0000", status: .connected),
            AtemClientListModel.HostRow(atemId: "Genie-3c4d", clientID: "station-Genie-3c4d", label: "Genie-3c4d", status: nil,
                pairing: "Paired on another device"),
        ]
        let hosts = GroupHost.hosts(rows, name: { $0 == "Truck-1a2b" ? "Truck" : nil }, keys: ["Truck-1a2b"])
        XCTAssertEqual(hosts, [
            GroupHost(id: "Truck-1a2b", name: "Truck", label: "Truck (Truck-1a2b)", pairing: "Paired on Truck", status: .connected,
                hasKey: true),
            GroupHost(id: "Genie-3c4d", name: "Genie-3c4d", label: "Genie-3c4d", pairing: "Paired on another device", status: nil,
                hasKey: false),
        ], "a host linked to this Mac but off the device list can't be in a group")
    }

    func testOfflineHostsStayBehindTheLinkUnlessTicked() {
        let group = group(hosts: ["Truck-1a2b", "CI-7a8b"])
        XCTAssertEqual(GroupPage.shown(hosts, ticked: group.hosts, showOffline: false).map(\.name),
            ["Truck", "Genie", "Mac mini", "CI Runner"])
        XCTAssertEqual(GroupPage.shown(hosts, ticked: group.hosts, showOffline: true), hosts)
        XCTAssertEqual(GroupPage.offered(hosts).map(\.name), ["Truck", "Genie", "Mac mini", "CI Runner"],
            "Add Group offers an offline host only with its key on file")
    }

    // MARK: - The page

    func testUnsavedSaysWhatTheTicksChange() {
        let group = group()
        var draft = GroupDraft()
        XCTAssertNil(GroupPage.unsaved(draft, hosts: hosts))
        draft.tick("Truck-1a2b", false, in: group)
        XCTAssertEqual(draft.hosts(in: group), ["Genie-3c4d"])
        draft.tick("Truck-1a2b", true, in: group)
        XCTAssertTrue(draft.isEmpty, "ticking a host back leaves nothing to save")
        XCTAssertEqual(draft.hosts(in: group), group.hosts)
        XCTAssertNil(GroupPage.unsaved(draft, hosts: hosts))

        draft.tick("Mini-5e6f", true, in: group)
        XCTAssertFalse(draft.isEmpty)
        XCTAssertEqual(draft.hosts(in: group), ["Truck-1a2b", "Genie-3c4d", "Mini-5e6f"])
        XCTAssertEqual(GroupPage.unsaved(draft, hosts: hosts), "Unsaved: Adding Mac mini.")
        draft.tick("Truck-1a2b", false, in: group)
        draft.tick("Genie-3c4d", false, in: group)
        draft.keep(repo: atem, true, in: group)
        draft.keep(repo: atem, true, in: group)
        draft.keep(repo: astation, false, in: group)
        XCTAssertEqual(draft.repos(in: group), [atem])
        XCTAssertEqual(GroupPage.unsaved(draft, hosts: hosts),
            "Unsaved: Adding Mac mini, removing Truck and Genie, adding 1 repo, removing 1 repo.")
        XCTAssertEqual(GroupPage.names(["Truck", "Genie", "Mac mini"]), "Truck, Genie and Mac mini")
        XCTAssertEqual(GroupPage.names(["gone-host"], in: hosts), "gone-host", "a host this Mac can't name shows its ID")
    }

    func testADraftIsAppliedToTheGroupAsItNowIs() {
        let group = group(hosts: ["Truck-1a2b", "Genie-3c4d"], repos: [astation])
        var draft = GroupDraft()
        draft.tick("Mini-5e6f", true, in: group)
        draft.tick("Genie-3c4d", false, in: group)
        draft.keep(repo: atem, true, in: group)
        draft.keep(repo: astation, false, in: group)
        let paired = hosts.map(\.id)

        // Another device added CI Runner and a repo meanwhile: both stay, and the owner's edits still apply.
        let vox = "github.com/agora-build/vox"
        let grown = self.group(hosts: ["Truck-1a2b", "Genie-3c4d", "CI-7a8b"], repos: [astation, vox])
        let onGrown = draft.current(for: grown, paired: paired)
        XCTAssertEqual(onGrown, draft)
        XCTAssertEqual(onGrown.hosts(in: grown), ["Truck-1a2b", "CI-7a8b", "Mini-5e6f"])
        XCTAssertEqual(onGrown.repos(in: grown), [atem, vox])
        XCTAssertEqual(GroupSave(grown, draft: draft, mode: .changes, hosts: hosts).group.hosts, ["Truck-1a2b", "CI-7a8b", "Mini-5e6f"],
            "the save doesn't take CI Runner out again")

        // Another device did the same edits: nothing is left to save.
        let same = self.group(hosts: ["Truck-1a2b", "Mini-5e6f"], repos: [atem])
        XCTAssertTrue(draft.current(for: same, paired: paired).isEmpty)
        XCTAssertNil(GroupPage.unsaved(draft.current(for: same, paired: paired), hosts: hosts))

        // Mac mini was unpaired and Genie revoked meanwhile: both edits fall out by themselves.
        let fewer = self.group(hosts: ["Truck-1a2b"], repos: [astation])
        let left = draft.current(for: fewer, paired: paired.filter { $0 != "Mini-5e6f" && $0 != "Genie-3c4d" })
        XCTAssertEqual(left.addedHosts, [])
        XCTAssertEqual(left.removedHosts, [])
        XCTAssertEqual(left.hosts(in: fewer), ["Truck-1a2b"])
        XCTAssertEqual(GroupPage.unsaved(left, hosts: hosts), "Unsaved: Adding 1 repo, removing 1 repo.")
        let unpaired = hosts.filter { $0.id != "Mini-5e6f" }
        XCTAssertEqual(GroupSave(group, draft: draft, mode: .changes, hosts: unpaired).group.hosts, ["Truck-1a2b"],
            "a host that is no longer paired is never signed into a group")
    }

    func testMessagingSaysWhoCanMessageOrWhatItNeeds() {
        let on = group()
        XCTAssertEqual(GroupPage.messaging(on, ticked: on.hosts, hosts: hosts), "Truck and Genie can send each other "
            + "messages and tasks. Controlled here, with nothing to set on the hosts. Encrypted to the receiving host; "
            + "Station only relays it.")
        let off = group(hosts: ["Truck-1a2b"], messaging: false)
        XCTAssertEqual(GroupPage.messaging(off, ticked: off.hosts, hosts: hosts), "Tick at least two hosts above, then enable messaging.")
        XCTAssertEqual(GroupPage.messaging(off, ticked: ["Truck-1a2b", "Genie-3c4d"], hosts: hosts),
            "Let Truck and Genie send each other messages and tasks.", "Enable Messaging… turns it on between the ticked hosts")
    }

    func testARepoSaysWhereItIsCheckedOutOnceHostsReport() {
        let ticked = group().hosts
        XCTAssertEqual(GroupPage.repoDetail(astation, ticked: ticked, hosts: hosts, seen: RemoteSeenRepos()), astation,
            "with no repo reports, nothing is claimed")
        let seen = seen(["Truck-1a2b": [astation], "Genie-3c4d": [astation], "Mini-5e6f": [astation, atem]])
        XCTAssertEqual(GroupPage.repoDetail(astation, ticked: ticked, hosts: hosts, seen: seen),
            astation + " · checked out on Truck, Genie")
        XCTAssertEqual(GroupPage.repoDetail(atem, ticked: ticked, hosts: hosts, seen: seen),
            atem + " · no agent has worked in it on these hosts yet")
        XCTAssertEqual(GroupPage.repoDetail(atem, ticked: ticked + ["CI-7a8b"], hosts: hosts, seen: seen), atem,
            "CI Runner hasn't said")
        XCTAssertEqual(GroupPage.example(group(), ticked: ticked, repos: [astation]), "truck-genie/Genie-3c4d/astation")
        XCTAssertNil(GroupPage.example(group(), ticked: ["Truck-1a2b"], repos: []))
    }

    // MARK: - What the sheets save

    func testAddGroupSavesANewGroupUnderOneTouchID() {
        let existing = [group()]
        func create(_ name: String, hosts: [String] = ["Truck-1a2b", "Genie-3c4d"], messaging: Bool = true) -> GroupEdit {
            GroupPage.create(name: name, hosts: hosts, repos: [atem, astation], messaging: messaging, existing: existing, id: "new-id")
        }
        XCTAssertEqual(create("  Portal release "), .save(AccountGroup(id: "new-id", name: "Portal release", address: "Portal-release",
            hosts: ["Truck-1a2b", "Genie-3c4d"], messaging: true, repos: [astation, atem]), reason: "create the group “Portal release”"))
        XCTAssertEqual(create("Solo", hosts: ["Truck-1a2b"], messaging: false), .save(AccountGroup(id: "new-id", name: "Solo",
            address: "Solo", hosts: ["Truck-1a2b"], messaging: false, repos: [astation, atem]), reason: "create the group “Solo”"))
        XCTAssertEqual(create("   "), .refused("Give the group a name."))
        XCTAssertEqual(create("Truck-Genie"), .refused("A group with that name already exists."))
        XCTAssertEqual(create("truck genie"), .refused("A group with that name already exists."), "senders would type the same address")
        XCTAssertEqual(create("Solo", hosts: ["Truck-1a2b"]), .refused("Pick at least two hosts to turn on messaging, or untick it."))
        XCTAssertEqual(create("line\nbreak"), .refused(MacDeviceName.refusal))
        XCTAssertEqual(create("発売"), .refused(GroupPage.noAddress))
        guard case .save(let made, _) = GroupPage.create(name: "Fresh", hosts: [], repos: [], messaging: false, existing: [])
        else { return XCTFail("a group needs no hosts") }
        XCTAssertNotNil(UUID(uuidString: made.id))
        XCTAssertNil(made.revision, "a new group has no revision to pass back")
    }

    func testAGroupStaysWithinTheDeviceListsBounds() {
        func create(hosts: Int = 2, repos: Int = 1, existing: Int = 1) -> GroupEdit {
            GroupPage.create(name: "Portal release", hosts: (0..<hosts).map { "host-\($0)" },
                repos: (0..<repos).map { "github.com/org/repo-\($0)" }, messaging: false,
                existing: (0..<existing).map { self.group("group \($0)") }, id: "new-id")
        }
        func saved(_ edit: GroupEdit) -> Bool { if case .save = edit { return true } else { return false } }
        XCTAssertTrue(saved(create(hosts: 64, repos: 256, existing: 63)))
        XCTAssertEqual(create(hosts: 65), .refused("A group can have 64 hosts at most."))
        XCTAssertEqual(create(repos: 257), .refused("A group can have 256 repos at most."))
        XCTAssertEqual(create(existing: 64), .refused("An account can have 64 groups. Delete one before you add another."))

        // The same bounds hold for what Save Changes… signs.
        let many = (0..<65).map { GroupHost(id: "host-\($0)", name: "Host \($0)", label: "Host \($0)", pairing: "Paired on Truck",
            status: .connected, hasKey: true) }
        let group = group(hosts: many.prefix(63).map(\.id), repos: (0..<255).map { "github.com/org/repo-\($0)" })
        var draft = GroupDraft()
        draft.tick("host-63", true, in: group)
        draft.keep(repo: "github.com/org/repo-255", true, in: group)
        XCTAssertNil(GroupSave(group, draft: draft, mode: .changes, hosts: many).refusal, "64 hosts and 256 repos fit")
        draft.keep(repo: "github.com/org/repo-256", true, in: group)
        XCTAssertEqual(GroupSave(group, draft: draft, mode: .changes, hosts: many).refusal, "A group can have 256 repos at most.")
        draft.tick("host-64", true, in: group)
        XCTAssertEqual(GroupSave(group, draft: draft, mode: .changes, hosts: many).refusal, "A group can have 64 hosts at most.")
    }

    func testEnableMessagingSavesTheTickedHostsWithMessagingOn() {
        var group = group(hosts: ["Truck-1a2b", "Mini-5e6f"], messaging: false)
        group.revision = "r7"
        var draft = GroupDraft()
        draft.tick("Genie-3c4d", true, in: group)
        draft.tick("Mini-5e6f", false, in: group)
        let save = GroupSave(group, draft: draft, mode: .enable, hosts: hosts, credentials: ["NPM_TOKEN"])
        XCTAssertEqual(save.title, "Enable messaging in truck-genie")
        XCTAssertEqual(save.text, "Truck and Genie will be able to send each other messages and tasks. Each host gets the others’ "
            + "public keys from your signed device list.")
        XCTAssertEqual(save.lines, [
            .init(mark: .kept, title: "Truck (Truck-1a2b)", note: "Messaging key on file", status: .connected),
            .init(mark: .added, title: "Genie (Genie-3c4d)", note: "Key fetched from the host over its verified link\n"
                + "Gets 1 group credential, and the group’s memory and vaults", status: .available),
            .init(mark: .removed, title: "Mac mini (Mini-5e6f)", note: "Leaves the group. It stays paired. It could read "
                + "NPM_TOKEN: change it at the provider if you don’t trust this host."),
        ], "the sheet lists every host the change signs: the ticked ones, and the one unticked")
        XCTAssertEqual(save.button, "Continue with Touch ID")
        XCTAssertEqual(save.reason, "turn on messaging in truck-genie")
        XCTAssertEqual(save.group, AccountGroup(id: group.id, name: "truck-genie", address: "truck-genie",
            hosts: ["Truck-1a2b", "Genie-3c4d"], messaging: true, repos: [astation], revision: "r7"),
            "the ticked hosts with messaging on; the revision read goes back with the change")
        XCTAssertNil(save.refusal)
        XCTAssertEqual(GroupSave.note, "One Touch ID signs everything.")
    }

    func testEnableMessagingListsAndSignsTheRepoEdits() {
        let group = group(hosts: ["Truck-1a2b"], messaging: false)
        var draft = GroupDraft()
        draft.tick("Genie-3c4d", true, in: group)
        draft.keep(repo: atem, true, in: group)
        draft.keep(repo: astation, false, in: group)

        let save = GroupSave(group, draft: draft, mode: .enable, hosts: hosts)
        XCTAssertEqual(save.lines, [
            .init(mark: .kept, title: "Truck (Truck-1a2b)", note: "Messaging key on file", status: .connected),
            .init(mark: .added, title: "Genie (Genie-3c4d)", note: "Key fetched from the host over its verified link\n"
                + "Gets the group’s memory and vaults", status: .available),
            .init(mark: .added, title: atem),
            .init(mark: .removed, title: astation),
        ], "the sheet lists every host and every repo edit the change signs")
        XCTAssertEqual(save.group, AccountGroup(id: group.id, name: "truck-genie", address: "truck-genie",
            hosts: ["Truck-1a2b", "Genie-3c4d"], messaging: true, repos: [atem]), "the whole draft, with messaging on")
        XCTAssertTrue(draft.current(for: save.group, paired: hosts.map(\.id)).isEmpty, "once it is saved nothing is left unsaved")
    }

    func testTurnOffKeepsTheGroupAndItsHosts() {
        let group = group()
        var draft = GroupDraft()
        draft.tick("Mini-5e6f", true, in: group)
        draft.tick("Genie-3c4d", false, in: group)
        draft.keep(repo: astation, false, in: group)
        let save = GroupSave(group, draft: draft, mode: .turnOff, hosts: hosts)
        XCTAssertEqual(save.title, "Turn off messaging in truck-genie")
        XCTAssertEqual(save.text, "Truck and Genie will stop accepting messages and tasks from each other. The group and its hosts stay.")
        XCTAssertEqual(save.lines, [])
        XCTAssertEqual(save.button, "Turn Off with Touch ID")
        XCTAssertEqual(save.reason, "turn off messaging in truck-genie")
        var saved = group
        saved.messaging = false
        XCTAssertEqual(save.group, saved, "it signs the group as it is saved, with none of the unsaved ticks")
    }

    func testSaveChangesListsWhatJoinsAndLeaves() {
        let group = group()
        var draft = GroupDraft()
        draft.tick("Genie-3c4d", false, in: group)
        draft.keep(repo: astation, false, in: group)
        let fewer = GroupSave(group, draft: draft, mode: .changes, hosts: hosts)
        XCTAssertEqual(fewer.title, "Save changes to truck-genie")
        XCTAssertEqual(fewer.text, "Messaging turns off, because it needs at least two hosts.")
        XCTAssertEqual(fewer.lines, [
            .init(mark: .kept, title: "Truck (Truck-1a2b)", status: .connected),
            .init(mark: .removed, title: "Genie (Genie-3c4d)", note: "Leaves the group. It stays paired."),
            .init(mark: .removed, title: astation),
        ])
        XCTAssertEqual(fewer.reason, "update truck-genie")
        XCTAssertFalse(fewer.group.messaging)
        XCTAssertEqual(fewer.group.hosts, ["Truck-1a2b"])
        XCTAssertNil(fewer.refusal)

        draft = GroupDraft()
        draft.tick("Mini-5e6f", true, in: group)
        let more = GroupSave(group, draft: draft, mode: .changes, hosts: hosts)
        XCTAssertTrue(more.text.hasPrefix("Truck, Genie and Mac mini will be able to send each other messages and tasks."))
        XCTAssertEqual(more.lines.last, .init(mark: .added, title: "Mac mini (Mini-5e6f)",
            note: "Key fetched from the host over its verified link\nGets the group’s memory and vaults", status: .connecting))
        XCTAssertTrue(more.group.messaging)

        let quiet = self.group(messaging: false)
        XCTAssertEqual(GroupSave(quiet, draft: draft, mode: .changes, hosts: hosts).text, "These hosts and repos will make up the group.")
        XCTAssertNil(GroupSave(quiet, draft: draft, mode: .changes, hosts: hosts).lines.first?.note, "no key lines with messaging off")
    }

    func testAHostThatJoinsIsListedWithWhatItGets() {
        let group = group(hosts: ["Truck-1a2b"], messaging: false)
        var draft = GroupDraft()
        draft.tick("Genie-3c4d", true, in: group)
        func notes(_ credentials: [String]?) -> [String?] {
            GroupSave(group, draft: draft, mode: .changes, hosts: hosts, credentials: credentials).lines.map(\.note)
        }
        XCTAssertEqual(notes(["ANTHROPIC_API_KEY", "FISH_AUDIO_API_KEY"]), [nil, "Gets 2 group credentials, and the group’s memory and vaults"])
        XCTAssertEqual(notes(["NPM_TOKEN"]), [nil, "Gets 1 group credential, and the group’s memory and vaults"])
        XCTAssertEqual(notes([]), [nil, "Gets the group’s memory and vaults"])
        XCTAssertEqual(notes(nil), [nil, "Gets the group’s credentials, memory and vaults"], "they couldn't be read")
    }

    func testAHostThatLeavesIsListedWithTheCredentialsItCouldRead() {
        let group = group(hosts: ["Truck-1a2b", "Genie-3c4d", "Mini-5e6f"])
        var draft = GroupDraft()
        draft.tick("Genie-3c4d", false, in: group)
        func note(_ credentials: [String]) -> String? {
            GroupSave(group, draft: draft, mode: .changes, hosts: hosts, credentials: credentials).lines.last?.note
        }
        XCTAssertEqual(note(["ANTHROPIC_API_KEY", "FISH_AUDIO_API_KEY"]), "Leaves the group. It stays paired. It could read "
            + "ANTHROPIC_API_KEY, FISH_AUDIO_API_KEY: change them at the provider if you don’t trust this host.")
        XCTAssertEqual(note(["NPM_TOKEN"]),
            "Leaves the group. It stays paired. It could read NPM_TOKEN: change it at the provider if you don’t trust this host.")
        XCTAssertEqual(note([]), "Leaves the group. It stays paired.", "a group with no credentials of its own")
        draft.tick("Mini-5e6f", true, in: group)
        XCTAssertNil(GroupSave(group, draft: GroupDraft(), mode: .changes, hosts: hosts, credentials: ["NPM_TOKEN"]).lines
            .first { $0.note?.contains("NPM_TOKEN") ?? false }, "a host that stays isn't told about")
    }

    func testRenameChangesTheNameAndItsAddressOnly() {
        let group = group(), other = self.group("Astation app", messaging: false)
        var renamed = group
        renamed.name = "Night shift"
        renamed.address = "Night-shift"
        XCTAssertEqual(GroupPage.rename(group, to: " Night shift ", existing: [group, other]),
            .save(renamed, reason: "rename truck-genie to Night shift"))
        XCTAssertEqual(GroupPage.rename(group, to: "astation APP", existing: [group, other]),
            .refused("A group with that name already exists."))
        var recased = group
        recased.name = "Truck-Genie"
        recased.address = "Truck-Genie"
        XCTAssertEqual(GroupPage.rename(group, to: "Truck-Genie", existing: [group, other]),
            .save(recased, reason: "rename truck-genie to Truck-Genie"), "a group's own name doesn't block it")
        var read = group
        read.revision = "r7"
        guard case .save(let again, _) = GroupPage.rename(read, to: "Night shift", existing: [read, other]) else { return XCTFail() }
        XCTAssertEqual(again.revision, "r7", "the revision read goes back with the change")
    }

    func testDeleteGroupSaysWhatGoesAndAsksAboutItsMemoryAndVaults() {
        XCTAssertEqual(GroupPage.deleteText(credentials: 2),
            "Its hosts stay paired and its repos aren’t touched. Its 2 credentials are deleted.")
        XCTAssertEqual(GroupPage.deleteText(credentials: 1),
            "Its hosts stay paired and its repos aren’t touched. Its 1 credential is deleted.")
        XCTAssertEqual(GroupPage.deleteText(credentials: nil),
            "Its hosts stay paired and its repos aren’t touched. Its credentials are deleted.", "when they couldn't be counted")
        XCTAssertEqual(GroupMemory.allCases.map(\.label), ["Move its memory and vaults to Global", "Delete its memory and vaults too"],
            "moving them to Global comes first, and is picked first")
        XCTAssertEqual(GroupPage.deleteReason(group(), memory: .moveToGlobal),
            "delete truck-genie and move its memory and vaults to Global")
        XCTAssertEqual(GroupPage.deleteReason(group(), memory: .delete), "delete truck-genie with its memory and vaults")
    }

    func testAStaleSaveSaysThatItChangedElsewhere() {
        XCTAssertEqual(StaleRevision.text, "This changed on another device. Check it and try again.")
    }
}
