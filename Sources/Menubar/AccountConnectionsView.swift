import AstationRemote
import SwiftUI

/// Settings › Connections on the hub's Agora account and hosts. `saved`, `projects` and `saving` come from where the
/// owner's choices are kept.
struct AccountConnectionsPage: View {
    @ObservedObject var hubManager: AstationHubManager
    /// What was saved for Agora Console; nil until something is.
    let saved: AccountConnection?
    /// Why what was saved can't be read now.
    var unread: String?
    let projects: [AccountProject]
    let saving: ConnectionSaving
    /// Starts the credentials over, once no device can open them any more; nil while one can.
    var startOver: (() async throws -> Void)?
    var requests: AgentRequests?
    var showCredentials: () -> Void = {}

    /// Agora.Build's account page, where Agora Projects already sends you to link the Agora account.
    private var openPortal: (() -> Void)? {
        guard hubManager.signedInAccount != nil, !hubManager.accountSignInRequired, !hubManager.accountSignInInProgress,
              let url = hubManager.portalSettings?.accountURL else { return nil }
        return { NSWorkspace.shared.open(url) }
    }

    var body: some View {
        AccountConnectionsView(connections: hubManager.accountConnections(saved: saved), projects: projects,
            hosts: hubManager.pairedHosts, saving: saving, unread: unread, startOver: startOver, requests: requests,
            openPortal: openPortal, showCredentials: showCredentials)
            // The owner may be back from signing in to Agora Console on Agora.Build.
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                if hubManager.agoraSignInEnded { hubManager.refreshProjects() }
            }
    }
}

extension AstationHubManager {
    /// Agora Console isn't connected on Agora.Build, or must be connected again, so it gives no projects.
    var agoraSignInEnded: Bool { agoraConnection.map { $0.ready && !$0.connected } ?? false }

    /// What was saved is read again once these change: Agora Console's projects, nil once its sign-in ended.
    var agoraProjectIDs: [String]? { agoraSignInEnded ? nil : projects.map(\.id) }

    /// The account's connections, each carrying what was saved for it. Agora Console is the only service today,
    /// once its account is linked. Once that sign-in ends, it is here only with what was saved.
    @MainActor func accountConnections(saved: AccountConnection?) -> [AccountConnection] {
        if agoraSignInEnded { return [saved?.signedOut?.with(hostDefaults: hostDefaults)].compactMap { $0 } }
        guard agoraConnection?.connected == true || !projects.isEmpty else { return [] }
        return [.agora(projects: projects, account: agoraConnection?.name, saved: saved).with(hostDefaults: hostDefaults)]
    }

    /// Every paired host, as Connections and Credentials list them.
    var pairedHosts: [ProjectHost] { pairedHosts(keys: []) }

    /// `keys`: the hosts whose messaging key is on the device list.
    func pairedHosts(keys: Set<String>) -> [ProjectHost] {
        let rows = AtemClientListModel.hostRows(
            online: AtemClientListModel.onlineClients(supportedAtemClients),
            listed: needsAccountSignIn ? [] : listedHostIDs,
            displayName: stationHostName, pairedOn: pairedOnLabel(host:), status: hostStatus(clientID:))
        return ProjectHost.hosts(rows, name: { host in
            supportedAtemClients.first { $0.atemId == host }?.displayName ?? stationHostName(host)
        }, keys: keys)
    }
}

/// The account's connections, each with what it brings and where agents can use it.
struct AccountConnectionsView: View {
    let connections: [AccountConnection]
    let projects: [AccountProject]
    /// Every paired host.
    let hosts: [ProjectHost]
    let saving: ConnectionSaving
    /// Why what was saved can't be read now, shown under the header.
    var unread: String?
    /// Takes the list's place, under `unread`, once no device can open what was saved any more.
    var startOver: (() async throws -> Void)?
    /// Agents' requests for a connection, above the list.
    var requests: AgentRequests?
    /// Opens Agora.Build, where you sign in to a service and out of it. nil while this Mac can't.
    var openPortal: (() -> Void)?
    var showCredentials: () -> Void = {}

    @State private var sheet: Sheet?
    @State private var busy = false
    @State private var failure: String?

    private enum Sheet: Identifiable {
        case pick
        case access(AccountConnection, AccountConnection.Item)
        case makeDefault(AccountConnection, AccountConnection.Item)
        case describe(AccountConnection, AccountConnection.Item)

        var id: String {
            switch self {
            case .pick: return "pick"
            case .access(let connection, let item): return "access \(connection.id) \(item.id)"
            case .makeDefault(let connection, let item): return "default \(connection.id) \(item.id)"
            case .describe(let connection, let item): return "describe \(connection.id) \(item.id)"
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                if let unread {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(unread).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        if let startOver { StartOverButton(busy: busy) { start(startOver) } }
                    }
                }
                if let requests { AgentRequestRows(requests: requests, page: .connections, projects: projects, hosts: hosts) }
                if startOver == nil {
                    if connections.isEmpty { Text(ConnectionPage.empty).foregroundStyle(.secondary) }
                    ForEach(connections, content: service)
                }
                Text(footer).font(.caption).foregroundStyle(.secondary)
                    .environment(\.openURL, OpenURLAction { _ in
                        showCredentials()
                        return .handled
                    })
            }
            .padding(.horizontal, 24).padding(.vertical, 20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task { await requests?.read() }
        .sheet(item: $sheet, content: sheetView)
        .alert("Couldn’t Save the Change", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(failure ?? "") }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Connections").font(.system(size: 20, weight: .semibold))
                Spacer()
                if busy { ProgressView().controlSize(.small) }
            }
            Text(ConnectionPage.lead).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Choose What Atem Sees…") { sheet = .pick }
                    .disabled(busy || startOver != nil || connections.allSatisfy(\.needsSignIn))
                Spacer()
                Button("Add Connection…") { openPortal?() }.buttonStyle(.borderedProminent).disabled(openPortal == nil)
            }
        }
    }

    private var footer: AttributedString {
        var credentials = AttributedString("Credentials")
        credentials.link = URL(string: "connections:credentials")
        return AttributedString("Not a service you can sign in to? Add its key in ") + credentials
            + AttributedString(". On a host, both are one list.")
    }

    private func service(_ connection: AccountConnection) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(connection.service).font(.headline)
                Spacer()
                Text(connection.signedIn).font(.caption).foregroundStyle(connection.needsSignIn ? .orange : .secondary).lineLimit(1)
                Button(connection.needsSignIn ? "Sign In…" : "Manage…") { openPortal?() }.controlSize(.small).disabled(openPortal == nil)
            }
            if connection.needsSignIn { Text(ConnectionPage.signInEnded).font(.caption).foregroundStyle(.secondary) }
            let shown = connection.shown
            if !shown.isEmpty {
                GroupBox {
                    VStack(spacing: 0) {
                        ForEach(Array(shown.enumerated()), id: \.element.id) { index, item in
                            if index > 0 { Divider() }
                            row(item, of: connection).padding(.vertical, 6).padding(.horizontal, 4)
                        }
                    }
                }
            }
            if let hidden = connection.hiddenLine { Text(hidden).font(.caption).foregroundStyle(.secondary) }
        }
    }

    private func row(_ item: AccountConnection.Item, of connection: AccountConnection) -> some View {
        let chips = ConnectionPage.chips(item, projects: projects, hosts: hosts)
        return HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                FlowLayout(spacing: 6) {
                    Text(item.name).fontWeight(.medium).lineLimit(1)
                    ForEach(ConnectionPage.pills(item, projects: projects, hosts: hosts), id: \.self) { pill($0, accent: $0 == "Default") }
                }
                if item.description.isEmpty {
                    Text(ConnectionPage.noDescription).font(.caption).italic().foregroundStyle(.secondary)
                } else {
                    Text(item.description).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if chips.isEmpty {
                    Text(ConnectionPage.noAccess).font(.caption).foregroundStyle(.secondary)
                } else {
                    FlowLayout(spacing: 6) {
                        ForEach(chips) { chip in
                            HStack(spacing: 5) {
                                Text(chip.scope).foregroundStyle(.secondary)
                                Text(chip.name)
                            }
                            .font(.caption)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Color.secondary.opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
                            .accessibilityElement(children: .combine)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !connection.needsSignIn {
                Button("Change Access…") { sheet = .access(connection, item) }.controlSize(.small).disabled(busy)
                Menu {
                    Button("Make Default…") { sheet = .makeDefault(connection, item) }
                    Button("Edit Description…") { sheet = .describe(connection, item) }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .disabled(busy)
                .accessibilityLabel("More for \(connection.fullName(item))")
            }
        }
    }

    private func pill(_ text: String, accent: Bool) -> some View {
        Text(text).font(.caption2.weight(.semibold))
            .foregroundStyle(accent ? Color.accentColor : Color.secondary)
            .padding(.horizontal, 7).padding(.vertical, 1)
            .background((accent ? Color.accentColor : Color.secondary).opacity(0.14), in: Capsule())
            .fixedSize()
    }

    @ViewBuilder private func sheetView(_ sheet: Sheet) -> some View {
        switch sheet {
        case .pick:
            ConnectionPickSheet(connections: connections, projects: projects, hosts: hosts) { only in
                save(ConnectionPick.reason) { connection in
                    if let only = only[connection.id] { connection.see(only) }
                }
            }
        case .access(let connection, let item):
            ConnectionAccessSheet(access: ConnectionAccess(item, of: connection, projects: projects, hosts: hosts), item: item) { places, reason in
                save(reason, in: connection.id) { $0.update(item.id) { $0.places = places } }
            }
        case .makeDefault(let connection, let item):
            ConnectionDefaultSheet(choice: ConnectionDefault(item, of: connection, projects: projects, hosts: hosts)) { row in
                save(row.reason, in: connection.id) { $0.makeDefault(item.id, in: row.project) }
            }
        case .describe(let connection, let item):
            ConnectionDescriptionSheet(title: ConnectionDescription.title(item, of: connection), description: item.description) { text in
                save(ConnectionDescription.reason(item, of: connection), in: connection.id) { $0.update(item.id) { $0.description = text } }
            }
        }
    }

    private func start(_ startOver: @escaping () async throws -> Void) {
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do { try await startOver() } catch is CancellationError {} catch is StaleRevision { failure = StaleRevision.text }
            catch { failure = error.localizedDescription }
        }
    }

    /// The sheet closes, and a change waits for the owner's Touch ID. Every change is one save of the whole list. One
    /// the store refuses as stale is read again.
    private func save(_ reason: String, in id: String? = nil, _ change: (inout AccountConnection) -> Void) {
        var next = connections
        for index in next.indices where id == nil || next[index].id == id { change(&next[index]) }
        sheet = nil
        guard next != connections else { return }
        busy = true
        Task { @MainActor [next] in
            defer { busy = false }
            do {
                try await saving.save(next, ConnectionNames(next), reason)
            } catch is CancellationError {} catch is StaleRevision {
                do {
                    try await saving.refresh()
                    failure = StaleRevision.text
                } catch { failure = error.localizedDescription }
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}

/// Lays chips out in rows, wrapping at the width it is given.
private struct FlowLayout: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        place(subviews, width: proposal.width ?? .infinity).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, origin) in zip(subviews, place(subviews, width: bounds.width).origins) {
            subview.place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y),
                proposal: ProposedViewSize(size(subview, width: bounds.width)))
        }
    }

    /// One wider than a row gets the row, where its text is cut short.
    private func size(_ subview: LayoutSubview, width: CGFloat) -> CGSize {
        let size = subview.sizeThatFits(.unspecified)
        return size.width > width ? subview.sizeThatFits(ProposedViewSize(width: width, height: nil)) : size
    }

    private func place(_ subviews: Subviews, width: CGFloat) -> (origins: [CGPoint], size: CGSize) {
        var origins: [CGPoint] = [], x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, widest: CGFloat = 0
        for subview in subviews {
            let size = size(subview, width: width)
            if x > 0, x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            origins.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            widest = max(widest, x - spacing)
        }
        return (origins, CGSize(width: widest, height: y + rowHeight))
    }
}

// MARK: - Sheets

/// A sheet's title, text, fields, and its buttons after Cancel, with a note beside them.
private struct ConnectionSheet<Fields: View, Actions: View>: View {
    let title: String
    let text: String
    var note = ""
    @ViewBuilder let fields: Fields
    @ViewBuilder let actions: Actions
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.title3.weight(.semibold))
            Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            fields
            HStack(spacing: 8) {
                Text(note).font(.caption).foregroundStyle(.secondary)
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

/// A checkbox or radio row's two lines.
private struct ChoiceLabel: View {
    let title: String
    let detail: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
            if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A long list scrolls inside the sheet; a short one takes only its own height.
private struct SheetList<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView { VStack(alignment: .leading, spacing: 10) { content } }
            .frame(maxHeight: 360)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct ConnectionPickSheet: View {
    let connections: [AccountConnection]
    let projects: [AccountProject]
    let hosts: [ProjectHost]
    let save: ([String: Set<String>]) -> Void
    @State private var pick: ConnectionPick

    init(connections: [AccountConnection], projects: [AccountProject], hosts: [ProjectHost],
        save: @escaping ([String: Set<String>]) -> Void) {
        self.connections = connections
        self.projects = projects
        self.hosts = hosts
        self.save = save
        _pick = State(initialValue: ConnectionPick(connections))
    }

    var body: some View {
        ConnectionSheet(title: ConnectionPick.title, text: ConnectionPick.text,
            note: pick.note(connections, projects: projects, hosts: hosts)) {
            SheetList {
                ForEach($pick.groups) { $group in
                    if let connection = connections.first(where: { $0.id == group.id }) {
                        GroupBox {
                            VStack(spacing: 0) {
                                Toggle(sources: $group.ticks, isOn: \.on) {
                                    ChoiceLabel(title: connection.source, detail: pick.say(connection))
                                }
                                .padding(.vertical, 5).padding(.horizontal, 4)
                                ForEach($group.ticks) { $tick in
                                    if let item = connection.items.first(where: { $0.id == tick.id }) {
                                        // One Atem can't refer to can't be ticked.
                                        let nameable = connection.nameable.contains(item.id)
                                        Divider()
                                        Toggle(isOn: nameable ? $tick.on : .constant(false)) {
                                            ChoiceLabel(title: item.name,
                                                detail: ConnectionPick.detail(item, projects: projects, hosts: hosts))
                                        }
                                        .disabled(!nameable)
                                        .padding(.vertical, 5).padding(.leading, 24).padding(.trailing, 4)
                                    }
                                }
                            }
                            .toggleStyle(.checkbox)
                        }
                    }
                }
            }
        } actions: {
            Button("Save with Touch ID") { save(pick.only(connections)) }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
        }
    }
}

struct ConnectionAccessSheet: View {
    let access: ConnectionAccess
    let save: ([ConnectionPlace], String) -> Void
    @State private var ticked: Set<ConnectionPlace>

    init(access: ConnectionAccess, item: AccountConnection.Item, save: @escaping ([ConnectionPlace], String) -> Void) {
        self.access = access
        self.save = save
        _ticked = State(initialValue: access.ticked(item))
    }

    var body: some View {
        let refusal = access.refusal(ticked)
        ConnectionSheet(title: access.title, text: ConnectionAccess.text, note: refusal ?? access.note(ticked)) {
            SheetList {
                ForEach(access.groups) { group in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(group.title).font(.caption).foregroundStyle(.secondary)
                        GroupBox {
                            VStack(spacing: 0) {
                                ForEach(Array(group.rows.enumerated()), id: \.element.id) { index, row in
                                    if index > 0 { Divider() }
                                    Toggle(isOn: binding(row.place)) { ChoiceLabel(title: row.title, detail: row.detail) }
                                        .toggleStyle(.checkbox)
                                        // Every host covers the rest.
                                        .disabled(row.place != .global && ticked.contains(.global))
                                        .padding(.vertical, 5).padding(.horizontal, 4)
                                }
                            }
                        }
                    }
                }
            }
        } actions: {
            Button("Save with Touch ID") { save(access.places(ticked), access.reason) }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(refusal != nil)
        }
    }

    private func binding(_ place: ConnectionPlace) -> Binding<Bool> {
        Binding(get: { ticked.contains(place) }, set: { if $0 { ticked.insert(place) } else { ticked.remove(place) } })
    }
}

struct ConnectionDefaultSheet: View {
    let choice: ConnectionDefault
    let save: (ConnectionDefault.Row) -> Void
    /// Everywhere, until a project is picked.
    @State private var project: String?

    var body: some View {
        ConnectionSheet(title: choice.title, text: choice.text) {
            SheetList {
                GroupBox {
                    Picker("Where it is the default", selection: $project) {
                        ForEach(choice.rows) { row in
                            ChoiceLabel(title: row.title, detail: row.detail).padding(.vertical, 3).tag(row.project)
                        }
                    }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()
                    .padding(4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        } actions: {
            Button("Make Default") { if let row = choice.rows.first(where: { $0.project == project }) { save(row) } }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
        }
    }
}

struct ConnectionDescriptionSheet: View {
    let title: String
    let save: (String) -> Void
    @State private var description: String

    init(title: String, description: String, save: @escaping (String) -> Void) {
        self.title = title
        self.save = save
        _description = State(initialValue: description)
    }

    var body: some View {
        ConnectionSheet(title: title, text: ConnectionDescription.text) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Description").font(.caption).foregroundStyle(.secondary)
                TextField(ConnectionDescription.placeholder, text: $description)
                    .onChange(of: description) { _, text in
                        if text.count > ConnectionDescription.limit { description = String(text.prefix(ConnectionDescription.limit)) }
                    }
                Text(ConnectionDescription.hint).font(.caption).foregroundStyle(.secondary)
            }
        } actions: {
            Button("Save") { save(ConnectionDescription.saved(description)) }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
        }
    }
}
