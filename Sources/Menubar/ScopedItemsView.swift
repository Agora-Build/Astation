import AstationRemote
import SwiftUI

/// Settings › Credentials: every credential on the account, by scope.
struct AccountCredentialsView: View {
    let groups: [AccountGroup]
    /// Every paired host.
    let hosts: [GroupHost]
    /// What the Connections page lists, for the rows above the named values.
    var connections: [AccountConnection] = []
    let store: ScopedItemStore
    var servers: RemoteMcpServers?
    var serverSaving: McpServerSaving?
    var requests: AgentRequests?
    var sessions: SessionAccesses?
    var showConnections: () -> Void = {}

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text("Credentials").font(.system(size: 20, weight: .semibold))
                ScopedItemsView(kind: .credential, groups: groups, hosts: hosts, connections: connections, store: store,
                    servers: servers, serverSaving: serverSaving, requests: requests, sessions: sessions, showConnections: showConnections)
            }
            .padding(.horizontal, 24).padding(.vertical, 20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// The one list of credentials, facts or vaults by scope: what a group's agents can use, or with no group
/// everything on the account.
struct ScopedItemsView: View {
    let kind: ScopedItem.Kind
    var group: AccountGroup?
    let groups: [AccountGroup]
    /// Every paired host.
    let hosts: [GroupHost]
    var connections: [AccountConnection] = []
    let store: ScopedItemStore
    /// The MCP servers, whose keys are at the end of the account's list.
    var servers: RemoteMcpServers?
    var serverSaving: McpServerSaving?
    /// Agents' requests for a named value or for something new, above the account's list.
    var requests: AgentRequests?
    /// What agents have for one session. Only the account's list of credentials shows it.
    var sessions: SessionAccesses?
    var showConnections: () -> Void = {}

    /// nil until the list is read.
    @State private var items: [ScopedItem]?
    /// The account's credentials missed a change to the hosts or groups.
    @State private var unfinished = false
    @State private var filter: String?
    @State private var sheet: ScopePick?
    /// The credential that Change Value… is open for.
    @State private var changing: ValueChange?
    /// The agent that needs what Add Credential… is open for.
    @State private var need: AgentRequest?
    @State private var busy = false
    /// Why the list couldn't be read.
    @State private var unread: String?
    @State private var startsOver = false
    @State private var failure: String?

    var body: some View {
        let connected = kind == .credential && filter == nil
            ? ScopedList.connected(connections, in: group, groups: groups, hosts: hosts) : []
        VStack(alignment: .leading, spacing: 18) {
            if unfinished { update }
            lead
            if let requests {
                AgentRequestRows(requests: requests, page: .credentials, groups: groups, hosts: hosts,
                    addCredential: busy || items == nil ? nil : { request in
                        sheet = ScopePick(.add(.credential), in: group, groups: groups, hosts: hosts)
                        need = request
                    })
            }
            if let sessions { SessionAccessRows(sessions: sessions, groups: groups, hosts: hosts) }
            if !connected.isEmpty { connectedSection(connected) }
            VStack(alignment: .leading, spacing: 8) {
                if !connected.isEmpty { Text(ScopedList.named).font(.headline) }
                if let unread {
                    Text(unread).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if startsOver { StartOverButton(busy: busy, start: startOver) }
                } else if let items {
                    VStack(alignment: .leading, spacing: 18) {
                        ForEach(ScopedList.parts(kind, items, in: group, groups: groups, hosts: hosts, filter: filter),
                            content: part)
                    }
                }
            }
            if filter == nil, let servers, let serverSaving, servers.servers.contains(where: { !$0.keys.isEmpty }) {
                McpKeysSection(servers: servers, saving: serverSaving)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task { await read() }
        .task { await requests?.read() }
        .task { await sessions?.read() }
        .sheet(item: $sheet, onDismiss: { need = nil }) { pick in
            ScopedItemSheet(pick: pick, items: items ?? [], connections: connections, save: save)
        }
        .sheet(item: $changing) { change in
            ScopedValueSheet(change: change, items: items ?? [], save: save)
        }
        .alert("Couldn’t Save the Change", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(failure ?? "") }
    }

    private var update: some View {
        HStack(spacing: 10) {
            Text(ScopedList.unfinished).fixedSize(horizontal: false, vertical: true)
            Button("Update") { working { try await store.finish() } }.disabled(busy)
        }
    }

    private var lead: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(group.map { kind.lead(group: $0.name) } ?? ScopedList.allCredentials)
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            // The button goes under the filter when one line can't hold both.
            ViewThatFits(in: .horizontal) {
                HStack {
                    filterPicker.fixedSize()
                    Spacer()
                    addButton
                }
                VStack(alignment: .leading, spacing: 10) {
                    filterPicker
                    addButton
                }
            }
        }
    }

    private var filterPicker: some View {
        Picker("Scope", selection: $filter) {
            ForEach(ScopedList.filters, id: \.label) { Text($0.label).tag($0.scope) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }

    private var addButton: some View {
        HStack {
            if busy { ProgressView().controlSize(.small) }
            Button(kind.addButton) { sheet = ScopePick(.add(kind), in: group, groups: groups, hosts: hosts) }
                .buttonStyle(.borderedProminent)
                .disabled(busy || items == nil)
        }
    }

    private func connectedSection(_ connected: [ScopedList.Connected]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(ScopedList.fromConnections).font(.headline)
                Spacer()
                Text(ScopedList.connectionsNote).font(.caption).foregroundStyle(.secondary)
            }
            GroupBox {
                rows(connected) { item in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(item.title).fontWeight(.medium).lineLimit(1)
                                ForEach(item.pills, id: \.self) { pill($0, accent: $0 == "Default") }
                            }
                            Text(item.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        Button("Show Connection", action: showConnections).controlSize(.small)
                    }
                }
            }
        }
    }

    private func part(_ part: ScopedList.Part) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                pill(ScopedList.label(part.scope), accent: part.scope.scope == "group")
                Text(part.title).font(.headline).lineLimit(1).truncationMode(.middle).layoutPriority(1)
                Spacer(minLength: 8)
                Text(part.who).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            GroupBox {
                if part.rows.isEmpty {
                    Text(ScopedList.nothing).foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(8)
                } else {
                    rows(part.rows, row: row)
                }
            }
        }
    }

    private func row(_ row: ScopedList.Row) -> some View {
        let item = row.item
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                // A fact's sentence wraps. A credential's name is one word.
                Text(item.name).fontWeight(.medium).strikethrough(row.unused)
                    .foregroundStyle(row.unused ? Color.secondary : Color.primary)
                    .lineLimit(kind == .credential ? 1 : nil).truncationMode(.middle)
                    .fixedSize(horizontal: false, vertical: true)
                Text(row.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            if let service = item.service { pill(service, accent: false) }
            if item.isDefault { pill("Default", accent: true) }
            Menu {
                Button("Change Scope…") { sheet = ScopePick(.move(item), in: group, groups: groups, hosts: hosts) }
                Button("Copy To…") { sheet = ScopePick(.copy(item), in: group, groups: groups, hosts: hosts) }
                if kind == .credential {
                    Button("Change Value…") { changing = ValueChange(item, groups: groups, hosts: hosts) }
                }
                if let service = item.service, !item.isDefault {
                    Button("Make Default for \(service)") { save(.makeDefault(item), ScopedList.defaultReason(item)) }
                }
                Divider()
                Button(kind.deleteButton, role: .destructive) {
                    save(.delete(item), ScopedList.deleteReason(item, groups: groups, hosts: hosts))
                }
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(busy)
            .accessibilityLabel("More for \(item.name)")
        }
    }

    private func rows<Item: Identifiable, Row: View>(_ items: [Item], @ViewBuilder row: @escaping (Item) -> Row) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                if index > 0 { Divider() }
                row(item).padding(.vertical, 6).padding(.horizontal, 4)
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

    /// A list that can't be read takes the one shown with it, so nothing is added or changed from stale items.
    private func read() async {
        do {
            let read = try await store.read(kind)
            unfinished = kind == .credential && group == nil ? try await store.unfinished() : false
            items = read
            unread = nil
        } catch is CancellationError {} catch {
            items = nil
            unread = ScopedList.unread(error, in: group)
            startsOver = ScopedList.startsOver(error, in: group)
        }
    }

    /// It may have gone through though it failed here, a lost answer say: the list is read again either way.
    private func startOver() {
        working {
            do { try await store.startOver() } catch {
                await read()
                throw error
            }
        }
    }

    /// The sheet closes. A credential waits for the owner's Touch ID; a fact or a vault is saved at once. An agent
    /// that needed the new credential is told it's there.
    private func save(_ change: ScopedChange, _ reason: String?) {
        let need = need
        sheet = nil
        changing = nil
        working {
            try await store.save(change, reason)
            if let need, case .add(let item, _) = change {
                await requests?.reply(need, AgentReply.added(item, groups: groups, hosts: hosts))
            }
        }
    }

    /// Runs `work` with the page busy, then reads the list again.
    private func working(_ work: @escaping @MainActor () async throws -> Void) {
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do {
                try await work()
                await read()
            } catch is CancellationError {} catch is StaleRevision {
                await read()
                failure = StaleRevision.text
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}

/// Add, Change Scope… and Copy To…: a new item's fields, and one scope to pick.
struct ScopedItemSheet: View {
    let pick: ScopePick
    /// The account's items of the same kind.
    let items: [ScopedItem]
    var connections: [AccountConnection] = []
    let save: (ScopedChange, String?) -> Void
    @State private var name = ""
    @State private var value = ""
    @State private var description = ""
    @State private var service = ""
    /// The row picked.
    @State private var scope: String?
    /// Each row's choice.
    @State private var chosen: [String: ConnectionPlace]
    @State private var refusal: String?

    init(pick: ScopePick, items: [ScopedItem], connections: [AccountConnection] = [], save: @escaping (ScopedChange, String?) -> Void) {
        self.pick = pick
        self.items = items
        self.connections = connections
        self.save = save
        _scope = State(initialValue: pick.initial)
        _chosen = State(initialValue: Dictionary(uniqueKeysWithValues: pick.rows.compactMap { row in row.initial.map { (row.scope, $0) } }))
    }

    private var place: ConnectionPlace? { scope.flatMap { chosen[$0] } }

    /// Change Scope… has nothing to save until another scope is picked.
    private var unchanged: Bool {
        if case .move(let item) = pick.mode { return item.scope == place }
        return false
    }

    var body: some View {
        GroupSheet(title: pick.title, text: pick.text, note: pick.note, refusal: refusal) {
            if case .add(let kind) = pick.mode { fields(kind) }
            field("Scope") {
                GroupBox {
                    VStack(spacing: 0) {
                        ForEach(Array(pick.rows.enumerated()), id: \.element.id) { index, row in
                            if index > 0 { Divider() }
                            scopeRow(row).padding(.vertical, 5).padding(.horizontal, 4)
                        }
                    }
                }
            }
        } actions: {
            Button(pick.button) {
                guard let place else { return }
                switch pick.edit(name: name, value: value, description: description, service: service, to: place, among: items,
                    connections: connections) {
                case .save(let change, let reason): save(change, reason)
                case .refused(let why): refusal = why
                }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(place == nil || unchanged)
        }
    }

    @ViewBuilder private func fields(_ kind: ScopedItem.Kind) -> some View {
        switch kind {
        case .credential:
            field("Name") { TextField("e.g. FISH_AUDIO_API_KEY", text: $name) }
            ScopedValueField(title: "Value", value: $value)
            field("Description") { TextField(ConnectionDescription.placeholder, text: $description) }
            field("Service (optional)") {
                TextField("e.g. Fish Audio", text: $service)
                Text(ScopePick.serviceHint).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        case .fact:
            field("Fact") { TextField("One short, lasting fact", text: $name) }
        case .vault:
            field("What it’s for") { TextField("e.g. Release notes draft", text: $name) }
        }
    }

    private func scopeRow(_ row: ScopePick.Row) -> some View {
        let picked = scope == row.scope
        return HStack(spacing: 10) {
            Button { scope = row.scope } label: {
                HStack(spacing: 8) {
                    Image(systemName: picked ? "circle.inset.filled" : "circle")
                        .foregroundStyle(picked ? Color.accentColor : Color.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                        Text(row.choices.first { $0.place == chosen[row.scope] }?.who ?? row.empty)
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(picked ? .isSelected : [])
            if row.menu, let initial = row.initial {
                // Choosing from a row's menu picks the row.
                Picker(row.title, selection: Binding(get: { chosen[row.scope] ?? initial },
                    set: { chosen[row.scope] = $0; scope = row.scope })) {
                    ForEach(row.choices) { Text($0.name).tag($0.place) }
                }
                .labelsHidden()
                .frame(maxWidth: 190, alignment: .trailing)
                .fixedSize()
            }
        }
        .disabled(row.choices.isEmpty)
    }

    private func field<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            content()
        }
    }
}

/// Change Value…: the credential's name, and its new value.
struct ScopedValueSheet: View {
    let change: ValueChange
    /// The account's credentials.
    let items: [ScopedItem]
    let save: (ScopedChange, String?) -> Void
    @State private var value = ""
    @State private var refusal: String?

    var body: some View {
        GroupSheet(title: change.title, text: change.text, refusal: refusal) {
            ScopedValueField(title: "New value", value: $value)
        } actions: {
            Button("Save with Touch ID") {
                switch change.edit(value: value, among: items) {
                case .save(let change, let reason): save(change, reason)
                case .refused(let why): refusal = why
                }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
        }
    }
}

/// A credential's value under its title.
struct ScopedValueField: View {
    let title: String
    @Binding var value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            SecretInput(title: title, value: $value)
        }
    }
}

/// A secret: dots until it has a line break, and in full from then on, with a sentence that says so. A secure field
/// would draw a pasted key as one line of dots.
struct SecretInput: View {
    let title: String
    var prompt = ""
    @Binding var value: String

    var body: some View {
        if ScopePick.severalLines(value) {
            VStack(alignment: .leading, spacing: 4) {
                // A text field leaves quotes and dashes as typed, which a text editor doesn't.
                TextField("", text: $value, axis: .vertical).lineLimit(2...6).autocorrectionDisabled().accessibilityLabel(title)
                Text(ScopePick.valueShown).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        } else {
            SecureField("", text: $value, prompt: Text(prompt)).accessibilityLabel(title)
        }
    }
}
