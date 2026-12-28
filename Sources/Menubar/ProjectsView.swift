import AstationRemote
import SwiftUI

/// Settings › Projects on the hub's hosts. `projects`, `hostKeys` and `saving` come from the signed device list.
struct ProjectsPage: View {
    @ObservedObject var hubManager: AstationHubManager
    @ObservedObject var inbox: ApprovalInbox
    @ObservedObject var locks: HostLocks
    let projects: [AccountProject]
    /// When each project was first saved, by its ID.
    var created: [String: Date] = [:]
    /// Hosts whose messaging key is on the device list.
    let hostKeys: Set<String>
    /// Why the projects can't be read.
    var unread: String?
    let saving: ProjectSaving
    /// What the Connections page lists, for the Credentials tab.
    var connections: [AccountConnection] = []
    let items: ScopedItemStore
    var showAgents: (String?) -> Void = { _ in }
    var showConnections: () -> Void = {}
    @State private var revoking: HostRevokePrompt.Host?

    private var rows: [AtemClientListModel.HostRow] {
        AtemClientListModel.hostRows(
            online: AtemClientListModel.onlineClients(hubManager.supportedAtemClients),
            listed: hubManager.needsAccountSignIn ? [] : hubManager.listedHostIDs,
            displayName: hubManager.stationHostName, pairedOn: hubManager.pairedOnLabel(host:),
            agents: { id in
                ((hubManager.agentsByClientId[id] ?? []).filter(\.isRunning).count, inbox.waitingAgents(sourceID: id).count)
            },
            status: hubManager.hostStatus(clientID:))
    }

    var body: some View {
        let rows = rows
        let hosts = ProjectHost.hosts(rows, name: { host in
            hubManager.supportedAtemClients.first { $0.atemId == host }?.displayName ?? hubManager.stationHostName(host)
        }, keys: hostKeys)
        ProjectsView(projects: projects, created: created, hosts: hosts,
            agents: Dictionary(rows.compactMap { row in row.count.map { (row.atemId, $0) } }, uniquingKeysWith: { first, _ in first }),
            locks: Dictionary(hosts.compactMap { host in locks.badge(host).map { (host.id, $0) } }, uniquingKeysWith: { first, _ in first }),
            unread: unread, repoSeen: hubManager.seenRepos, saving: saving,
            offlineDevices: AccountDeviceRow.offline(hubManager.accountDeviceRows(lastSeen: { _ in "" })),
            connections: connections, items: items,
            activity: ActivitySource(reading: hubManager.activityReading, connect: hubManager.connectForActivity,
                reached: hubManager.activityHosts, changes: hubManager.activityChanges.eraseToAnyPublisher()),
            showAgents: showAgents, showConnections: showConnections, changeLock: changeLock,
            revokeHost: { revoking = .init(id: $0.id, name: $0.name) })
            .modifier(HostRevokePrompt(hubManager: hubManager, asked: $revoking))
    }

    /// The Agents window has the lock's sheets.
    private func changeLock(_ host: ProjectHost) {
        showAgents(host.id)
        if locks.badge(host)?.locked == true { Task { await locks.unlock(host) } } else { locks.sheet = .lock(host) }
    }
}

/// Revoke Host from Account…, on a host's page and in a project's menus: about the pairing the device list holds, or why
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

extension ProjectPage {
    /// "Created Dec 20 · 2 hosts · 1 repo", with the year once it isn't this one.
    static func detail(_ project: AccountProject, created: Date?, now: Date = Date(), style: Date.FormatStyle = .init()) -> String {
        guard let created else { return project.detail }
        let day = style.month(.abbreviated).day()
        let date = created.formatted(style.calendar.isDate(created, equalTo: now, toGranularity: .year) ? day : day.year())
        return "Created \(date) · \(project.detail)"
    }
}

/// The account's projects, and one project's hosts, messaging and repos, with what its agents can use.
struct ProjectsView: View {
    let projects: [AccountProject]
    /// When each project was first saved, by its ID.
    var created: [String: Date] = [:]
    /// Every paired host.
    let hosts: [ProjectHost]
    /// "2 agents" or "1 needs you", by host ID, for the hosts an open session says it of.
    var agents: [String: String] = [:]
    /// Locked or Unlocked, by host ID, for the hosts whose lock is known.
    var locks: [String: HostLockBadge] = [:]
    var unread: String?
    /// The repos the hosts report.
    var repoSeen = RemoteSeenRepos()
    let saving: ProjectSaving
    /// The owner's other devices that are offline.
    var offlineDevices: [String] = []
    var connections: [AccountConnection] = []
    let items: ScopedItemStore
    let activity: ActivitySource
    /// Opens the Agents window, at a host when one is given.
    var showAgents: (String?) -> Void = { _ in }
    var showConnections: () -> Void = {}
    /// Lock Host… or Unlock Host…, whichever the menu offers.
    var changeLock: (ProjectHost) -> Void = { _ in }
    var revokeHost: (ProjectHost) -> Void = { _ in }

    @State private var selected: String?
    @State private var tab = Tab.overview
    @State private var drafts: [String: ProjectDraft] = [:]
    @State private var showOffline = false
    @State private var addingRepo = false
    @State private var repoInput = ""
    /// Why the remote typed can't be added.
    @State private var repoRefusal: String?
    @State private var sheet: Sheet?
    @State private var busy = false
    @State private var failure: String?
    /// The change `failure` is about was saved, and its credentials change failed.
    @State private var saved = false
    /// Every credential on the account, for what the sheets say of a project's own. nil while they can't be read.
    @State private var credentials: [ScopedItem]?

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
        case add, save(ProjectSave), rename(AccountProject), delete(AccountProject)

        var id: String {
            switch self {
            case .add: return "add"
            case .save(let save): return "save " + save.id
            case .rename(let project): return "rename " + project.id
            case .delete(let project): return "delete " + project.id
            }
        }
    }

    private var project: AccountProject? { projects.first { $0.id == selected } ?? projects.first }

    /// What is unsaved on a project's page, as it applies to the project and the paired hosts now.
    private func draft(_ project: AccountProject) -> ProjectDraft {
        (drafts[project.id] ?? ProjectDraft()).current(for: project, paired: hosts.map(\.id))
    }

    /// The names of a project's own credentials. A host that leaves the project could read them.
    private func credentials(of project: AccountProject) -> [String]? {
        credentials?.filter { $0.scope == .project(project.id) }.map(\.name)
    }

    var body: some View {
        HStack(spacing: 0) {
            list.frame(width: 210)
            Divider()
            if let project {
                detail(project)
            } else {
                Text(ProjectPage.empty)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(28)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // The Credentials tab changes them, so each tab reads them again.
        .task(id: tab) {
            do { credentials = try await items.read(.credential) } catch is CancellationError {} catch { credentials = nil }
        }
        .sheet(item: $sheet, content: sheetView)
        .alert(saved ? AtemCredentialService.notUpdatedTitle : "Couldn’t Save the Change",
            isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(failure ?? "") }
    }

    // MARK: - Project list

    private var list: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Projects")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
                .padding(.horizontal, 14).padding(.top, 14).padding(.bottom, 6)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    if projects.isEmpty {
                        Text(unread ?? ProjectPage.noProjects).font(.caption).foregroundStyle(.secondary).padding(.horizontal, 6)
                    }
                    ForEach(projects) { item in
                        Button { selected = item.id; closeRepoField() } label: {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.name).fontWeight(.semibold).lineLimit(1)
                                Text(item.summary).font(.caption).foregroundStyle(item.id == project?.id ? Color.white.opacity(0.82) : Color.secondary)
                            }
                            .padding(.horizontal, 10).padding(.vertical, 7)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .foregroundStyle(item.id == project?.id ? Color.white : Color.primary)
                            .background(item.id == project?.id ? Color(SettingsLook.chosenItem) : Color.clear)
                            .cornerRadius(6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(item.id == project?.id ? .isSelected : [])
                    }
                }
                .padding(.horizontal, 8)
            }
            Divider()
            Button { sheet = .add } label: { Label("Add Project", systemImage: "plus").frame(maxWidth: .infinity) }
                .disabled(busy)
                .padding(8)
        }
        .background(Color(SettingsLook.list))
    }

    // MARK: - Project page

    private func detail(_ project: AccountProject) -> some View {
        let draft = draft(project), ticked = draft.hosts(in: project), repos = draft.repos(in: project)
        return ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 14) {
                    header(project)
                    // A narrow page gets smaller tabs, across its width.
                    ViewThatFits(in: .horizontal) {
                        tabs.fixedSize()
                        tabs.controlSize(.small)
                    }
                }
                if let kind = tab.kind {
                    ScopedItemsView(kind: kind, project: project, projects: projects, hosts: hosts, connections: connections,
                        store: items, showConnections: showConnections)
                        .id(project.id + tab.rawValue)
                } else if tab == .activity {
                    ProjectActivityView(project: project, hosts: hosts, source: activity)
                        // The list is of one project and its saved hosts.
                        .id(project.hosts.reduce(project.id) { $0 + " " + $1 })
                } else {
                    hostsSection(project, ticked)
                    section("Messaging") { messagingBox(project, ticked) }
                    reposSection(project, ticked, repos)
                }
            }
            .padding(.horizontal, 24).padding(.vertical, 20)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let unsaved = ProjectPage.unsaved(draft, hosts: hosts) {
                VStack(spacing: 0) {
                    Divider()
                    HStack(spacing: 10) {
                        Text(unsaved).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                        Button("Revert") { drafts[project.id] = nil }
                        Button("Save Changes…") { sheet = .save(signing(project, .changes)) }
                            .buttonStyle(.borderedProminent)
                    }
                    .disabled(busy)
                    .padding(.horizontal, 24).padding(.vertical, 10)
                }
                .background(.bar)
            }
        }
        .environment(\.openURL, OpenURLAction { url in
            follow(url, project)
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

    private func header(_ project: AccountProject) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(project.name).font(.title2.weight(.semibold)).lineLimit(1)
                Text(ProjectPage.detail(project, created: created[project.id])).foregroundStyle(.secondary)
            }
            Spacer()
            if busy { ProgressView().controlSize(.small) }
            badge(project.messaging ? "Messaging on" : "Messaging off", on: project.messaging)
            Menu {
                Button("Rename Project…") { sheet = .rename(project) }
                Divider()
                Button("Delete Project…", role: .destructive) { sheet = .delete(project) }
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(busy)
            .help("More for this project")
            .accessibilityLabel("More for \(project.name)")
        }
    }

    private func hostsSection(_ project: AccountProject, _ ticked: [String]) -> some View {
        let shown = ProjectPage.shown(hosts, ticked: ticked, showOffline: showOffline)
        let offline = hosts.filter { $0.status == .offline }.count, hidden = hosts.count - shown.count
        var hint = AttributedString("Removed hosts aren’t listed. Pair a new host in ") + link("Agents", "agents") + AttributedString(".")
        if hidden > 0 {
            hint = link("Show \(AccountProject.counted(hidden, "offline host"))", "offline") + AttributedString(" · ") + hint
        } else if showOffline, offline > 0 {
            hint = link("Hide offline hosts", "offline") + AttributedString(" · ") + hint
        }
        return section("Atem hosts", trailing: { Text("Tick the hosts in this project").font(.caption).foregroundStyle(.secondary) }) {
            if !shown.isEmpty {
                GroupBox {
                    rows(shown) { host in hostRow(host, project, ticked.contains(host.id)) }
                }
            }
            Text(hint).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func hostRow(_ host: ProjectHost, _ project: AccountProject, _ ticked: Bool) -> some View {
        HStack(spacing: 10) {
            Toggle("Include \(host.name)", isOn: Binding(get: { ticked }, set: { tick(host, $0, project) }))
                .toggleStyle(.checkbox)
                .labelsHidden()
                .disabled(busy || (!ticked && !host.canJoin))
            VStack(alignment: .leading, spacing: 2) {
                Text(host.label).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(host.id)
                Text([host.detail, agents[host.id]].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            if let lock = locks[host.id] { HostLockBadgeView(badge: lock) }
            StatusLabel(status: host.status)
            Menu {
                if ticked {
                    Button("Remove from Project") { remove(host, from: project) }
                } else {
                    Button("Add to Project") { tick(host, true, project) }.disabled(!host.canJoin)
                }
                Button("Show in Agents") { showAgents(host.id) }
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

    private func messagingBox(_ project: AccountProject, _ ticked: [String]) -> some View {
        GroupBox {
            HStack(spacing: 10) {
                badge(project.messaging ? "On" : "Off", on: project.messaging)
                Text(ProjectPage.messaging(project, ticked: ticked, hosts: hosts))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if project.messaging {
                    Button("Turn Off…") { sheet = .save(signing(project, .turnOff)) }
                        .disabled(busy)
                } else {
                    Button("Enable Messaging…") { sheet = .save(signing(project, .enable)) }
                        .buttonStyle(.borderedProminent)
                        .disabled(busy || ticked.count < 2)
                }
            }
            .padding(4)
        }
    }

    private func reposSection(_ project: AccountProject, _ ticked: [String], _ repos: [String]) -> some View {
        section("Git repositories", trailing: {
            if !addingRepo { Button("Add Repository…") { addingRepo = true }.controlSize(.small).disabled(busy) }
        }) {
            GroupBox {
                VStack(spacing: 0) {
                    rows(repos, id: \.self) { repo in
                        HStack(spacing: 10) {
                            Image(systemName: "arrow.triangle.branch").foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(AccountProject.shortName(repo: repo)).fontWeight(.medium).lineLimit(1)
                                Text(ProjectPage.repoDetail(repo, ticked: ticked, hosts: hosts, seen: repoSeen))
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 8)
                            Button("Remove") { change(project) { $0.keep(repo: repo, false, in: project) } }
                                .controlSize(.small)
                                .disabled(busy)
                        }
                    }
                    if addingRepo {
                        if !repos.isEmpty { Divider() }
                        // An edit made while a save waits for Touch ID would be lost with the saved draft.
                        repoField(project, suggested: suggested(repos)).disabled(busy)
                    } else if repos.isEmpty {
                        Text("No repositories yet.").foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(8)
                    }
                }
            }
            (Text("Each host matches a repo to its own checkout. ")
                + (ProjectPage.example(project, ticked: ticked, repos: repos).map {
                    Text("Senders can address ") + Text($0).font(.caption.monospaced()) + Text(", with no route setup on the hosts.")
                } ?? Text("The hosts need no route setup.")))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    /// Repos the hosts report that aren't in the project yet.
    private func suggested(_ repos: [String]) -> [String] {
        repoSeen.repos.filter { !repos.contains($0) }
    }

    private func repoField(_ project: AccountProject, suggested: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                TextField("github.com/owner/repo", text: $repoInput).onSubmit { addRepo(repoInput, to: project) }
                    .onChange(of: repoInput) { repoRefusal = nil }
                Button("Add") { addRepo(repoInput, to: project) }.buttonStyle(.borderedProminent).controlSize(.small)
                Button("Cancel") { closeRepoField() }.controlSize(.small)
            }
            if let repoRefusal { Text(repoRefusal).font(.caption).foregroundStyle(.red) }
            if !suggested.isEmpty {
                Text(suggested.enumerated().reduce(AttributedString("Seen on your hosts: ")) { text, repo in
                    text + AttributedString(repo.offset == 0 ? "" : " · ")
                        + link(AccountProject.shortName(repo: repo.element), "repo-\(repo.offset)")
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
        text.link = URL(string: "projects:" + action)
        return text
    }

    // MARK: - Actions

    private func follow(_ url: URL, _ project: AccountProject) {
        let action = url.absoluteString.dropFirst("projects:".count)
        if action == "agents" { showAgents(nil) }
        else if action == "offline" { showOffline.toggle() }
        else if action.hasPrefix("repo-"), let index = Int(action.dropFirst(5)) {
            let suggested = suggested(draft(project).repos(in: project))
            if suggested.indices.contains(index) { addRepo(suggested[index], to: project) }
        }
    }

    /// A draft that changes nothing is dropped.
    private func change(_ project: AccountProject, _ edit: (inout ProjectDraft) -> Void) {
        var draft = draft(project)
        edit(&draft)
        drafts[project.id] = draft.isEmpty ? nil : draft
    }

    private func tick(_ host: ProjectHost, _ on: Bool, _ project: AccountProject) {
        change(project) { $0.tick(host.id, on, in: project) }
    }

    /// What a sheet signs: the draft, or for Turn Off… the saved project with messaging off.
    private func signing(_ project: AccountProject, _ mode: ProjectSave.Mode) -> ProjectSave {
        ProjectSave(project, draft: draft(project), mode: mode, hosts: hosts, credentials: credentials(of: project))
    }

    /// Remove from Project unticks the host and asks to save at once.
    private func remove(_ host: ProjectHost, from project: AccountProject) {
        tick(host, false, project)
        if !draft(project).isEmpty { sheet = .save(signing(project, .changes)) }
    }

    private func addRepo(_ input: String, to project: AccountProject) {
        guard !busy else { return }
        guard let repo = AccountProject.repo(input) else {
            repoRefusal = ProjectPage.badRepo
            return
        }
        change(project) { $0.keep(repo: repo, true, in: project) }
        closeRepoField()
    }

    private func closeRepoField() {
        addingRepo = false
        repoInput = ""
        repoRefusal = nil
    }

    @ViewBuilder private func sheetView(_ sheet: Sheet) -> some View {
        switch sheet {
        case .add:
            ProjectAddSheet(hosts: ProjectPage.offered(hosts), repoSeen: repoSeen, existing: projects) { project, reason in
                run { try await saving.set(project, reason); selected = project.id }
            }
        case .save(let save):
            ProjectSaveSheet(save: save, offlineDevices: offlineDevices) {
                run {
                    try await saving.set(save.project, save.reason)
                    // Turn Off… signs none of the draft, so it stays unsaved.
                    if save.mode != .turnOff { drafts[save.project.id] = nil }
                }
            }
        case .rename(let project):
            ProjectRenameSheet(project: project, existing: projects) { renamed, reason in
                run { try await saving.set(renamed, reason) }
            }
        case .delete(let project):
            ProjectDeleteSheet(project: project, credentials: credentials(of: project)?.count) { memory in
                run {
                    try await saving.remove(project, memory, ProjectPage.deleteReason(project, memory: memory))
                    drafts[project.id] = nil
                }
            }
        }
    }

    /// The sheet closes, and the change waits for the owner's Touch ID. One the store refuses as stale is read
    /// again, so the owner checks what another device changed before trying again.
    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        sheet = nil
        busy = true
        saved = false
        Task { @MainActor in
            defer { busy = false }
            do { try await work() } catch is CancellationError {} catch is StaleRevision {
                do {
                    try await saving.refresh()
                    failure = StaleRevision.text
                } catch { failure = error.localizedDescription }
            } catch {
                saved = [.credentialsNotUpdated, .deletedCredentialsNotUpdated].contains(error as? AccountProjectsError)
                failure = error.localizedDescription
            }
        }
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

/// A sheet's title, text, fields, and its buttons after Cancel. `refusal` takes the note's place, in red.
struct ProjectSheet<Fields: View, Actions: View>: View {
    let title: String
    let text: String
    let note: String
    let refusal: String?
    let fields: Fields
    let actions: Actions
    @Environment(\.dismiss) private var dismiss

    init(title: String, text: String, note: String = "", refusal: String? = nil, @ViewBuilder fields: () -> Fields,
        @ViewBuilder actions: () -> Actions) {
        self.title = title
        self.text = text
        self.note = note
        self.refusal = refusal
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
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                actions
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}

extension ProjectSheet where Fields == EmptyView {
    init(title: String, text: String, @ViewBuilder actions: () -> Actions) {
        self.init(title: title, text: text, fields: { EmptyView() }, actions: actions)
    }
}

struct ProjectAddSheet: View {
    /// The hosts on offer.
    let hosts: [ProjectHost]
    let repoSeen: RemoteSeenRepos
    let existing: [AccountProject]
    let create: (AccountProject, String) -> Void
    @State private var name = ""
    @State private var ticked: Set<String> = []
    @State private var repos: Set<String> = []
    @State private var messaging = true
    @State private var refusal: String?

    var body: some View {
        ProjectSheet(title: "Add Project",
            text: "Group hosts and repos. Turn on messaging to let these hosts send each other messages and tasks.",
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
                                            Text(AccountProject.shortName(repo: repo)).fontWeight(.medium)
                                            Text(ProjectPage.seenOn(repo, hosts: hosts, seen: repoSeen))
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
                switch ProjectPage.create(name: name, hosts: hosts.map(\.id).filter(ticked.contains), repos: Array(repos),
                    messaging: messaging, existing: existing) {
                case .save(let project, let reason): create(project, reason)
                case .refused(let why): refusal = why
                }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
        }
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

struct ProjectSaveSheet: View {
    let save: ProjectSave
    /// The owner's other devices that are offline.
    let offlineDevices: [String]
    let confirm: () -> Void

    var body: some View {
        ProjectSheet(title: save.title, text: save.text, note: ProjectSave.note, refusal: save.refusal) {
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
                                    Text(ProjectSave.offlineDevice).font(.caption).foregroundStyle(.secondary)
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

/// Delete Project…: its credentials go, and its memory and vaults move to Global or go too.
struct ProjectDeleteSheet: View {
    let project: AccountProject
    /// How many credentials the project has. nil when they couldn't be read.
    let credentials: Int?
    let delete: (ProjectMemory) -> Void
    @State private var memory = ProjectMemory.moveToGlobal

    var body: some View {
        ProjectSheet(title: "Delete \(project.name)?", text: ProjectPage.deleteText(credentials: credentials)) {
            GroupBox {
                Picker("Its memory and vaults", selection: $memory) {
                    ForEach(ProjectMemory.allCases, id: \.self) { Text($0.label).tag($0) }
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

struct ProjectRenameSheet: View {
    let project: AccountProject
    let existing: [AccountProject]
    let save: (AccountProject, String) -> Void
    @State private var name: String
    @State private var refusal: String?

    init(project: AccountProject, existing: [AccountProject], save: @escaping (AccountProject, String) -> Void) {
        self.project = project
        self.existing = existing
        self.save = save
        _name = State(initialValue: project.name)
    }

    var body: some View {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        ProjectSheet(title: "Rename \(project.name)", text: ProjectPage.renameText, refusal: refusal) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Name").font(.caption).foregroundStyle(.secondary)
                TextField("Name", text: $name)
            }
        } actions: {
            Button("Save with Touch ID") {
                switch ProjectPage.rename(project, to: name, existing: existing) {
                case .save(let renamed, let reason): save(renamed, reason)
                case .refused(let why): refusal = why
                }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(trimmed.isEmpty || trimmed == project.name)
        }
    }
}
