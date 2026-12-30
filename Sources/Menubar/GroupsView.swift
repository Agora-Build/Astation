import AstationRemote
import SwiftUI

/// A group's page in the Agents window, on the hub's hosts. The signed device list calls a group a group.
struct GroupsPage: View {
    @ObservedObject var hubManager: AstationHubManager
    @ObservedObject var inbox: ApprovalInbox
    @ObservedObject var locks: HostLocks
    @ObservedObject var pages: CredentialPages
    @ObservedObject var groups: AccountGroups
    @ObservedObject var work: GroupWork
    let group: AccountGroup
    var showHost: (String) -> Void = { _ in }
    var showConnections: () -> Void = {}
    @State private var revoking: HostRevokePrompt.Host?

    /// "2 agents" or "1 needs you", by host ID, for the hosts an open session says it of.
    private func agents(_ hosts: [GroupHost]) -> [String: String] {
        let rows = AtemClientListModel.hostRows(
            online: AtemClientListModel.onlineClients(hubManager.supportedAtemClients), listed: hosts.map(\.id),
            agents: { id in
                ((hubManager.agentsByClientId[id] ?? []).filter(\.isRunning).count, inbox.waitingAgents(sourceID: id).count)
            },
            status: hubManager.hostStatus(clientID:))
        return Dictionary(rows.compactMap { row in row.count.map { (row.atemId, $0) } }, uniquingKeysWith: { first, _ in first })
    }

    var body: some View {
        let hosts = hubManager.pairedHosts(keys: groups.hostKeys)
        GroupsView(group: group, groups: groups.groups, created: groups.created[group.id], hosts: hosts,
            agents: agents(hosts),
            locks: Dictionary(hosts.compactMap { host in locks.badge(host).map { (host.id, $0) } }, uniquingKeysWith: { first, _ in first }),
            repoSeen: hubManager.seenRepos, saving: groups.saving,
            offlineDevices: AccountDeviceRow.offline(hubManager.accountDeviceRows(lastSeen: { _ in "" })),
            connections: hubManager.accountConnections(saved: pages.saved), items: pages.items,
            activity: ActivitySource(reading: hubManager.activityReading, connect: hubManager.connectForActivity,
                reached: hubManager.activityHosts, changes: hubManager.activityChanges.eraseToAnyPublisher()),
            work: work, showHost: showHost, showConnections: showConnections, changeLock: changeLock,
            revokeHost: { revoking = .init(id: $0.id, name: $0.name) })
            .modifier(HostRevokePrompt(hubManager: hubManager, asked: $revoking))
            .groupBoxStyle(CardGroupBoxStyle())
            // As this Mac last committed the list, then again once the credentials have read it from the Station.
            .task(id: hubManager.agoraProjectIDs) { await groups.refresh(); await pages.refresh(); await groups.refresh() }
            .onAppear { hubManager.readRepos() }
    }

    /// The host's own page shows how it goes.
    private func changeLock(_ host: GroupHost) {
        showHost(host.id)
        if locks.badge(host)?.locked == true { Task { await locks.unlock(host) } } else { locks.sheet = .lock(host) }
    }
}

/// What is unsaved on the groups' pages and the change that waits for Touch ID, kept while the window shows another page.
@MainActor
final class GroupWork: ObservableObject {
    @Published var drafts: [String: GroupDraft] = [:]
    @Published private(set) var busy = false
    @Published var failure: String?
    /// The change `failure` is about was saved, and its credentials change failed.
    private(set) var saved = false

    /// One the store refuses as stale is read again, so the owner checks what another device changed before trying again.
    func run(_ saving: GroupSaving, _ change: @escaping @MainActor () async throws -> Void) {
        busy = true
        saved = false
        Task {
            defer { busy = false }
            do { try await change() } catch is CancellationError {} catch is StaleRevision {
                do {
                    try await saving.refresh()
                    failure = StaleRevision.text
                } catch { failure = error.localizedDescription }
            } catch {
                saved = [.credentialsNotUpdated, .deletedCredentialsNotUpdated].contains(error as? AccountGroupsError)
                failure = error.localizedDescription
            }
        }
    }
}

struct GroupFailureAlert: ViewModifier {
    @ObservedObject var work: GroupWork

    func body(content: Content) -> some View {
        content.alert(work.saved ? AtemCredentialService.notUpdatedTitle : "Couldn’t Save the Change",
            isPresented: Binding(get: { work.failure != nil }, set: { if !$0 { work.failure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(work.failure ?? "") }
    }
}

/// Revoke Host from Account…, on a host's page and in a group's menus: about the pairing the device list holds, or why
/// this Mac can't.
struct HostRevokePrompt: ViewModifier {
    struct Host: Equatable {
        let id: String
        let name: String
    }

    @ObservedObject var hubManager: AstationHubManager
    /// The host to ask about. Closing the alert clears it.
    @Binding var asked: Host?
    /// The generation comes from the device list, not from the view.
    @State private var pairing: (host: Host, generation: UInt64)?
    @State private var connections: [String]?
    @State private var confirming = false
    @State private var refusal: String?
    @State private var refused = false

    func body(content: Content) -> some View {
        content
            .alert(HostRevoke.title(pairing?.host.name ?? ""), isPresented: $confirming) {
                Button("Revoke with Touch ID", role: .destructive) {
                    if let pairing { hubManager.removeHostFromAccount(pairing.host.id, generation: pairing.generation) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { Text(HostRevoke.text(connections: connections)) }
            .alert("Can’t Revoke This Host", isPresented: $refused, presenting: refusal) { _ in
                Button("OK", role: .cancel) {}
            } message: { Text($0) }
            .onChange(of: asked) { _, host in
                guard let host else { confirming = false; refused = false; return }
                switch hubManager.hostRevoke(host.id) {
                case .ready(let generation):
                    pairing = (host, generation)
                    Task {
                        connections = await HostRevoke.connections { await hubManager.connections(heldBy: host.id) }
                        // Another page may be open by now.
                        confirming = asked == host
                    }
                case .refused(let reason):
                    refusal = reason
                    refused = true
                }
            }
            .onChange(of: confirming || refused) { _, open in if !open { asked = nil } }
    }
}

extension GroupPage {
    /// "Created Dec 20 · 2 hosts · 1 repo", with the year once it isn't this one.
    static func detail(_ group: AccountGroup, created: Date?, now: Date = Date(), style: Date.FormatStyle = .init()) -> String {
        guard let created else { return group.detail }
        let day = style.month(.abbreviated).day()
        let date = created.formatted(style.calendar.isDate(created, equalTo: now, toGranularity: .year) ? day : day.year())
        return "Created \(date) · \(group.detail)"
    }
}

/// One group's hosts, messaging and repos, with what its agents can use.
struct GroupsView: View {
    let group: AccountGroup
    let groups: [AccountGroup]
    /// When it was first saved.
    var created: Date?
    /// Every paired host.
    let hosts: [GroupHost]
    /// "2 agents" or "1 needs you", by host ID, for the hosts an open session says it of.
    var agents: [String: String] = [:]
    /// Locked or Unlocked, by host ID, for the hosts whose lock is known.
    var locks: [String: HostLockBadge] = [:]
    /// The repos the hosts report.
    var repoSeen = RemoteSeenRepos()
    let saving: GroupSaving
    /// The owner's other devices that are offline.
    var offlineDevices: [String] = []
    var connections: [AccountConnection] = []
    let items: ScopedItemStore
    let activity: ActivitySource
    @ObservedObject var work: GroupWork
    var showHost: (String) -> Void = { _ in }
    var showConnections: () -> Void = {}
    /// Lock Host… or Unlock Host…, whichever the menu offers.
    var changeLock: (GroupHost) -> Void = { _ in }
    var revokeHost: (GroupHost) -> Void = { _ in }

    @State private var tab = Tab.overview
    @State private var showOffline = false
    @State private var addingRepo = false
    @State private var repoInput = ""
    /// Why the remote typed can't be added.
    @State private var repoRefusal: String?
    @State private var sheet: Sheet?
    /// Every credential on the account, for what the sheets say of a group's own. nil while they can't be read.
    @State private var credentials: [ScopedItem]?

    private var busy: Bool { work.busy }

    private enum Tab: String, CaseIterable, Identifiable {
        case overview = "Overview", credentials = "Credentials", memory = "Memory", vault = "Vault"
        case activity = "Activity"

        var id: Self { self }

        /// What the tab lists by scope. Overview has the hosts, messaging and repos.
        var kind: ScopedItem.Kind? {
            switch self {
            case .overview, .activity: return nil
            case .credentials: return .credential
            case .memory: return .fact
            case .vault: return .vault
            }
        }
    }

    private enum Sheet: Identifiable {
        case save(GroupSave), rename(AccountGroup), delete(AccountGroup)

        var id: String {
            switch self {
            case .save(let save): return "save " + save.id
            case .rename(let group): return "rename " + group.id
            case .delete(let group): return "delete " + group.id
            }
        }
    }

    /// What is unsaved on a group's page, as it applies to the group and the paired hosts now.
    private func draft(_ group: AccountGroup) -> GroupDraft {
        (work.drafts[group.id] ?? GroupDraft()).current(for: group, paired: hosts.map(\.id))
    }

    /// The names of a group's own credentials. A host that leaves the group could read them.
    private func credentials(of group: AccountGroup) -> [String]? {
        credentials?.filter { $0.scope == .group(group.id) }.map(\.name)
    }

    var body: some View {
        detail(group)
            // The Credentials tab changes them, so each tab reads them again.
            .task(id: tab) {
                do { credentials = try await items.read(.credential) } catch is CancellationError {} catch { credentials = nil }
            }
            .sheet(item: $sheet, content: sheetView)
            .onChange(of: group.id) { _, _ in closeRepoField() }
    }

    private func detail(_ group: AccountGroup) -> some View {
        let draft = draft(group), ticked = draft.hosts(in: group), repos = draft.repos(in: group)
        return ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 14) {
                    header(group)
                    // A narrow page gets smaller tabs, across its width.
                    ViewThatFits(in: .horizontal) {
                        tabs.fixedSize()
                        tabs.controlSize(.small)
                    }
                }
                if let kind = tab.kind {
                    ScopedItemsView(kind: kind, group: group, groups: groups, hosts: hosts, connections: connections,
                        store: items, showConnections: showConnections)
                        .id(group.id + tab.rawValue)
                } else if tab == .activity {
                    GroupActivityView(group: group, hosts: hosts, source: activity)
                        // The list is of one group and its saved hosts.
                        .id(group.hosts.reduce(group.id) { $0 + " " + $1 })
                } else {
                    hostsSection(group, ticked)
                    section("Messaging") { messagingBox(group, ticked) }
                    reposSection(group, ticked, repos)
                }
            }
            .padding(.horizontal, 22).padding(.vertical, 18)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let unsaved = GroupPage.unsaved(draft, hosts: hosts) {
                VStack(spacing: 0) {
                    Divider()
                    HStack(spacing: 10) {
                        Text(unsaved).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                        Button("Revert") { work.drafts[group.id] = nil }
                        Button("Save Changes…") { sheet = .save(signing(group, .changes)) }
                            .buttonStyle(.borderedProminent)
                    }
                    .disabled(busy)
                    .padding(.horizontal, 22).padding(.vertical, 10)
                }
                .background(.bar)
            }
        }
        .environment(\.openURL, OpenURLAction { url in
            follow(url, group)
            return .handled
        })
    }

    private var tabs: some View {
        Picker("View", selection: $tab) {
            ForEach(Tab.allCases) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }

    private func header(_ group: AccountGroup) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(group.name).font(.system(size: 20, weight: .semibold)).lineLimit(1)
                HStack(spacing: 8) {
                    badge(group.messaging ? "Messaging on" : "Messaging off", on: group.messaging)
                    Text(GroupPage.detail(group, created: created)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            if busy { ProgressView().controlSize(.small) }
            Menu {
                Button("Rename Group…") { sheet = .rename(group) }
                Divider()
                Button("Delete Group…", role: .destructive) { sheet = .delete(group) }
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(busy)
            .help("More for this group")
            .accessibilityLabel("More for \(group.name)")
        }
    }

    private func hostsSection(_ group: AccountGroup, _ ticked: [String]) -> some View {
        let shown = GroupPage.shown(hosts, ticked: ticked, showOffline: showOffline)
        let offline = hosts.filter { $0.status == .offline }.count, hidden = hosts.count - shown.count
        return section("Atem hosts", trailing: { Text("Tick the hosts in this group").font(.caption).foregroundStyle(.secondary) }) {
            if !shown.isEmpty {
                GroupBox {
                    rows(shown) { host in hostRow(host, group, ticked.contains(host.id)) }
                }
            }
            if hidden > 0 || showOffline && offline > 0 {
                Button(hidden > 0 ? "Show \(AccountGroup.counted(hidden, "offline host"))" : "Hide offline hosts") { showOffline.toggle() }
                    .buttonStyle(.link).font(.caption)
            }
        }
    }

    private func hostRow(_ host: GroupHost, _ group: AccountGroup, _ ticked: Bool) -> some View {
        HStack(spacing: 10) {
            Toggle("Include \(host.name)", isOn: Binding(get: { ticked }, set: { tick(host, $0, group) }))
                .toggleStyle(.checkbox)
                .labelsHidden()
                .disabled(busy || (!ticked && !host.canJoin))
            VStack(alignment: .leading, spacing: 2) {
                Button { showHost(host.id) } label: { Text(host.label).fontWeight(.medium).lineLimit(1).truncationMode(.middle) }
                    .buttonStyle(.plain)
                    .help("Open this host")
                Text([host.detail, agents[host.id]].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            if let lock = locks[host.id] { HostLockBadgeView(badge: lock) }
            StatusLabel(status: host.status)
            Menu {
                if ticked {
                    Button("Remove from Group") { remove(host, from: group) }
                } else {
                    Button("Add to Group") { tick(host, true, group) }.disabled(!host.canJoin)
                }
                Button(locks[host.id]?.locked == true ? "Unlock Host…" : "Lock Host…") { changeLock(host) }
                Divider()
                Button("Revoke Host from Account…", role: .destructive) { revokeHost(host) }
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(busy)
            .accessibilityLabel("More for \(host.name)")
        }
        .opacity(host.canJoin ? 1 : 0.55)
    }

    private func messagingBox(_ group: AccountGroup, _ ticked: [String]) -> some View {
        GroupBox {
            HStack(spacing: 10) {
                Text(GroupPage.messaging(group, ticked: ticked, hosts: hosts))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if group.messaging {
                    Button("Turn Off…") { sheet = .save(signing(group, .turnOff)) }
                        .disabled(busy)
                } else {
                    Button("Enable Messaging…") { sheet = .save(signing(group, .enable)) }
                        .buttonStyle(.borderedProminent)
                        .disabled(busy || ticked.count < 2)
                }
            }
            .padding(4)
        }
    }

    private func reposSection(_ group: AccountGroup, _ ticked: [String], _ repos: [String]) -> some View {
        section("Git repositories", trailing: {
            if !addingRepo { Button("Add Repository…") { addingRepo = true }.controlSize(.small).disabled(busy) }
        }) {
            GroupBox {
                VStack(spacing: 0) {
                    rows(repos, id: \.self) { repo in
                        HStack(spacing: 10) {
                            Image(systemName: "arrow.triangle.branch").foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(AccountGroup.shortName(repo: repo)).fontWeight(.medium).lineLimit(1)
                                Text(GroupPage.repoDetail(repo, ticked: ticked, hosts: hosts, seen: repoSeen))
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 8)
                            Button("Remove") { change(group) { $0.keep(repo: repo, false, in: group) } }
                                .controlSize(.small)
                                .disabled(busy)
                        }
                    }
                    if addingRepo {
                        if !repos.isEmpty { Divider() }
                        // An edit made while a save waits for Touch ID would be lost with the saved draft.
                        repoField(group, suggested: suggested(repos)).disabled(busy)
                    } else if repos.isEmpty {
                        Text("No repositories yet.").foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(8)
                    }
                }
            }
            (Text("Each host matches a repo to its own checkout. ")
                + (GroupPage.example(group, ticked: ticked, repos: repos).map {
                    Text("Senders can address ") + Text($0).font(.caption.monospaced()) + Text(", with no route setup on the hosts.")
                } ?? Text("The hosts need no route setup.")))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    /// Repos the hosts report that aren't in the group yet.
    private func suggested(_ repos: [String]) -> [String] {
        repoSeen.repos.filter { !repos.contains($0) }
    }

    private func repoField(_ group: AccountGroup, suggested: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                TextField("github.com/owner/repo", text: $repoInput).onSubmit { addRepo(repoInput, to: group) }
                    .onChange(of: repoInput) { repoRefusal = nil }
                Button("Add") { addRepo(repoInput, to: group) }.buttonStyle(.borderedProminent).controlSize(.small)
                Button("Cancel") { closeRepoField() }.controlSize(.small)
            }
            if let repoRefusal { Text(repoRefusal).font(.caption).foregroundStyle(.red) }
            if !suggested.isEmpty {
                Text(suggested.enumerated().reduce(AttributedString("Seen on your hosts: ")) { text, repo in
                    text + AttributedString(repo.offset == 0 ? "" : " · ")
                        + link(AccountGroup.shortName(repo: repo.element), "repo-\(repo.offset)")
                })
                .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 6).padding(.horizontal, 4)
    }

    // MARK: - Pieces

    private func section<Trailing: View, Content: View>(_ title: String, @ViewBuilder trailing: () -> Trailing = { EmptyView() },
        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                trailing()
            }
            content()
        }
    }

    private func rows<Item: Identifiable, Row: View>(_ items: [Item], @ViewBuilder row: @escaping (Item) -> Row) -> some View {
        rows(items, id: \.id, row: row)
    }

    private func rows<Item, ID: Hashable, Row: View>(_ items: [Item], id: KeyPath<Item, ID>,
        @ViewBuilder row: @escaping (Item) -> Row) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: (\EnumeratedSequence<[Item]>.Element.element).appending(path: id)) { index, item in
                if index > 0 { Divider() }
                row(item).padding(.vertical, 6).padding(.horizontal, 4)
            }
        }
    }

    private func badge(_ text: String, on: Bool) -> some View {
        HStack(spacing: 5) {
            if on { Circle().fill(Color.green).frame(width: 6, height: 6) }
            Text(text).font(.caption.weight(.semibold)).foregroundStyle(on ? Color.green : Color.secondary)
        }
        .padding(.horizontal, 8).padding(.vertical, 2)
        .background((on ? Color.green : Color.secondary).opacity(0.16), in: Capsule())
        .fixedSize()
    }

    private func link(_ title: String, _ action: String) -> AttributedString {
        var text = AttributedString(title)
        text.link = URL(string: "groups:" + action)
        return text
    }

    // MARK: - Actions

    private func follow(_ url: URL, _ group: AccountGroup) {
        let action = url.absoluteString.dropFirst("groups:".count)
        if action.hasPrefix("repo-"), let index = Int(action.dropFirst(5)) {
            let suggested = suggested(draft(group).repos(in: group))
            if suggested.indices.contains(index) { addRepo(suggested[index], to: group) }
        }
    }

    /// A draft that changes nothing is dropped.
    private func change(_ group: AccountGroup, _ edit: (inout GroupDraft) -> Void) {
        var draft = draft(group)
        edit(&draft)
        work.drafts[group.id] = draft.isEmpty ? nil : draft
    }

    private func tick(_ host: GroupHost, _ on: Bool, _ group: AccountGroup) {
        change(group) { $0.tick(host.id, on, in: group) }
    }

    /// What a sheet signs: the draft, or for Turn Off… the saved group with messaging off.
    private func signing(_ group: AccountGroup, _ mode: GroupSave.Mode) -> GroupSave {
        GroupSave(group, draft: draft(group), mode: mode, hosts: hosts, credentials: credentials(of: group))
    }

    /// Remove from Group unticks the host and asks to save at once.
    private func remove(_ host: GroupHost, from group: AccountGroup) {
        tick(host, false, group)
        if !draft(group).isEmpty { sheet = .save(signing(group, .changes)) }
    }

    private func addRepo(_ input: String, to group: AccountGroup) {
        guard !busy else { return }
        var added = false
        change(group) { added = $0.add(input, to: group) }
        if added { closeRepoField() } else { repoRefusal = GroupPage.badRepo }
    }

    private func closeRepoField() {
        addingRepo = false
        repoInput = ""
        repoRefusal = nil
    }

    @ViewBuilder private func sheetView(_ sheet: Sheet) -> some View {
        switch sheet {
        case .save(let save):
            GroupSaveSheet(save: save, offlineDevices: offlineDevices) {
                run {
                    try await saving.set(save.group, save.reason)
                    // Turn Off… signs none of the draft, so it stays unsaved.
                    if save.mode != .turnOff { work.drafts[save.group.id] = nil }
                }
            }
        case .rename(let group):
            GroupRenameSheet(group: group, existing: groups) { renamed, reason in
                run { try await saving.set(renamed, reason) }
            }
        case .delete(let group):
            GroupDeleteSheet(group: group, credentials: credentials(of: group)?.count) { memory in
                run {
                    try await saving.remove(group, memory, GroupPage.deleteReason(group, memory: memory))
                    work.drafts[group.id] = nil
                }
            }
        }
    }

    /// The sheet closes, and the change waits for the owner's Touch ID.
    private func run(_ change: @escaping @MainActor () async throws -> Void) {
        sheet = nil
        work.run(saving, change)
    }
}

/// A host's status as every host list shows it, with its name beside the dot.
private struct StatusLabel: View {
    let status: RemoteHostStatus?

    var body: some View {
        if let status {
            HStack(spacing: 5) {
                StatusDot(status: status)
                Text(status.label).font(.caption).foregroundStyle(.secondary)
            }
            .fixedSize()
        }
    }
}

// MARK: - Sheets

/// A sheet's title, text, fields, and its buttons after the one that closes it. `refusal` takes the note's place, in red.
struct GroupSheet<Fields: View, Actions: View>: View {
    let title: String
    let text: String
    let note: String
    let refusal: String?
    let close: String
    let width: CGFloat
    let fields: Fields
    let actions: Actions
    @Environment(\.dismiss) private var dismiss

    init(title: String, text: String, note: String = "", refusal: String? = nil, close: String = "Cancel", width: CGFloat = 460,
        @ViewBuilder fields: () -> Fields, @ViewBuilder actions: () -> Actions) {
        self.title = title
        self.text = text
        self.note = note
        self.refusal = refusal
        self.close = close
        self.width = width
        self.fields = fields()
        self.actions = actions()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.title3.weight(.semibold))
            Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            fields
            HStack(spacing: 8) {
                Text(refusal ?? note)
                    .font(.caption)
                    .foregroundStyle(refusal == nil ? Color.secondary : .red)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(close) { dismiss() }.keyboardShortcut(.cancelAction)
                actions
            }
        }
        .padding(20)
        .frame(width: width)
    }
}

extension GroupSheet where Fields == EmptyView {
    init(title: String, text: String, @ViewBuilder actions: () -> Actions) {
        self.init(title: title, text: text, fields: { EmptyView() }, actions: actions)
    }
}

struct GroupAddSheet: View {
    /// The hosts on offer.
    let hosts: [GroupHost]
    let repoSeen: RemoteSeenRepos
    let existing: [AccountGroup]
    let create: (AccountGroup, String) -> Void
    @State private var name = ""
    @State private var ticked: Set<String> = []
    @State private var repos: Set<String> = []
    @State private var messaging = true
    @State private var refusal: String?

    var body: some View {
        GroupSheet(title: "New Group",
            text: "Its hosts and repos share credentials, memory and vaults. Turn on messaging to let its hosts send each other messages and tasks.",
            note: "One Touch ID creates it.", refusal: refusal) {
            field("Name") { TextField("e.g. Portal release", text: $name) }
            if !hosts.isEmpty {
                field("Atem hosts") {
                    GroupBox {
                        VStack(spacing: 0) {
                            ForEach(Array(hosts.enumerated()), id: \.element.id) { index, host in
                                if index > 0 { Divider() }
                                Toggle(isOn: binding($ticked, host.id)) {
                                    HStack(spacing: 10) {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(host.label).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(host.id)
                                            Text(host.pairing).font(.caption).foregroundStyle(.secondary)
                                        }
                                        Spacer(minLength: 8)
                                        StatusLabel(status: host.status)
                                    }
                                }
                                .toggleStyle(.checkbox)
                                .disabled(!host.canJoin)
                                .padding(.vertical, 5).padding(.horizontal, 4)
                            }
                        }
                    }
                }
            }
            let seen = repoSeen.repos
            if !seen.isEmpty {
                field("Git repositories") {
                    ScrollView {
                        GroupBox {
                            VStack(spacing: 0) {
                                ForEach(Array(seen.enumerated()), id: \.element) { index, repo in
                                    if index > 0 { Divider() }
                                    Toggle(isOn: binding($repos, repo)) {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(AccountGroup.shortName(repo: repo)).fontWeight(.medium)
                                            Text(GroupPage.seenOn(repo, hosts: hosts, seen: repoSeen))
                                                .font(.caption).foregroundStyle(.secondary)
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                    .toggleStyle(.checkbox)
                                    .padding(.vertical, 5).padding(.horizontal, 4)
                                }
                            }
                        }
                    }
                    .frame(maxHeight: 200)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            Toggle("Enable messaging between these hosts", isOn: $messaging).toggleStyle(.checkbox)
        } actions: {
            Button("Create with Touch ID") {
                switch GroupPage.create(name: name, hosts: hosts.map(\.id).filter(ticked.contains), repos: Array(repos),
                    messaging: messaging, existing: existing) {
                case .save(let group, let reason): create(group, reason)
                case .refused(let why): refusal = why
                }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
        }
        // What it refused may be put right by now.
        .onChange(of: name) { refusal = nil }
        .onChange(of: ticked) { refusal = nil }
        .onChange(of: repos) { refusal = nil }
        .onChange(of: messaging) { refusal = nil }
    }

    private func field<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            content()
        }
    }

    private func binding(_ set: Binding<Set<String>>, _ item: String) -> Binding<Bool> {
        Binding(get: { set.wrappedValue.contains(item) },
            set: { if $0 { set.wrappedValue.insert(item) } else { set.wrappedValue.remove(item) } })
    }
}

struct GroupSaveSheet: View {
    let save: GroupSave
    /// The owner's other devices that are offline.
    let offlineDevices: [String]
    let confirm: () -> Void

    var body: some View {
        GroupSheet(title: save.title, text: save.text, note: GroupSave.note, refusal: save.refusal) {
            if !save.lines.isEmpty {
                GroupBox {
                    VStack(spacing: 0) {
                        ForEach(Array(save.lines.enumerated()), id: \.element.id) { index, line in
                            if index > 0 { Divider() }
                            HStack(spacing: 10) {
                                Image(systemName: line.mark == .kept ? "checkmark" : line.mark == .added ? "plus" : "minus")
                                    .foregroundStyle(line.mark == .removed ? Color.red : .green)
                                    .frame(width: 14)
                                    .accessibilityLabel(line.mark == .kept ? "Stays" : line.mark == .added ? "Added" : "Removed")
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(line.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                                    if let note = line.note {
                                        Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                                Spacer(minLength: 8)
                                StatusLabel(status: line.status)
                            }
                            .padding(.vertical, 5).padding(.horizontal, 4)
                        }
                    }
                }
            }
            if !offlineDevices.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Your other devices").font(.callout.weight(.semibold))
                    GroupBox {
                        VStack(spacing: 0) {
                            ForEach(Array(offlineDevices.enumerated()), id: \.offset) { index, name in
                                if index > 0 { Divider() }
                                HStack {
                                    Text(name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                                    Spacer(minLength: 8)
                                    Text(GroupSave.offlineDevice).font(.caption).foregroundStyle(.secondary)
                                }
                                .padding(.vertical, 5).padding(.horizontal, 4)
                            }
                        }
                    }
                }
            }
        } actions: {
            if save.mode == .turnOff {
                Button(save.button, role: .destructive, action: confirm)
            } else {
                Button(save.button, action: confirm).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(save.refusal != nil)
            }
        }
    }
}

/// Delete Group…: its credentials go, and its memory and vaults move to Global or go too.
struct GroupDeleteSheet: View {
    let group: AccountGroup
    /// How many credentials the group has. nil when they couldn't be read.
    let credentials: Int?
    let delete: (GroupMemory) -> Void
    @State private var memory = GroupMemory.moveToGlobal

    var body: some View {
        GroupSheet(title: "Delete \(group.name)?", text: GroupPage.deleteText(credentials: credentials)) {
            GroupBox {
                Picker("Its memory and vaults", selection: $memory) {
                    ForEach(GroupMemory.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                .padding(4)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } actions: {
            Button("Delete with Touch ID", role: .destructive) { delete(memory) }
        }
    }
}

struct GroupRenameSheet: View {
    let group: AccountGroup
    let existing: [AccountGroup]
    let save: (AccountGroup, String) -> Void
    @State private var name: String
    @State private var refusal: String?

    init(group: AccountGroup, existing: [AccountGroup], save: @escaping (AccountGroup, String) -> Void) {
        self.group = group
        self.existing = existing
        self.save = save
        _name = State(initialValue: group.name)
    }

    var body: some View {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        GroupSheet(title: "Rename \(group.name)", text: GroupPage.renameText, refusal: refusal) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Name").font(.caption).foregroundStyle(.secondary)
                TextField("Name", text: $name)
            }
        } actions: {
            Button("Save with Touch ID") {
                switch GroupPage.rename(group, to: name, existing: existing) {
                case .save(let renamed, let reason): save(renamed, reason)
                case .refused(let why): refusal = why
                }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(trimmed.isEmpty || trimmed == group.name)
        }
        .onChange(of: name) { refusal = nil }
    }
}
