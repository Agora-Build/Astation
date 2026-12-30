import AstationRemote
import AtemClient
import SwiftUI

/// Settings › Agent Tools on the hub's hosts and the account's groups.
struct AgentToolsPane: View {
    @ObservedObject var hubManager: AstationHubManager
    let pages: CredentialPages
    @ObservedObject var groups: AccountGroups

    var body: some View {
        AgentToolsView(groups: groups.groups, hosts: hubManager.pairedHosts, reports: hubManager.hostTools, store: pages.tools)
            .groupBoxStyle(CardGroupBoxStyle())
            .task { await groups.refresh() }
    }
}

/// What agents know from their start: the tools on their hosts, and the rules for how they work together.
struct AgentToolsView: View {
    let groups: [AccountGroup]
    /// Every paired host.
    let hosts: [GroupHost]
    let reports: [String: HostTools]
    let store: AgentToolsStore

    /// nil until the list is read.
    @State private var tools: RemoteAgentTools?
    /// Why it can't be read now.
    @State private var unread: String?
    @State private var sheet: Sheet?
    @State private var removing: RemoteAgentTool?
    @State private var busy = false
    @State private var failure: String?

    private enum Sheet: Identifiable {
        case told(RemoteAgentTool), access(RemoteAgentTool), add(RemoteAgentTool.Kind)

        var id: String {
            switch self {
            case .told(let entry): return "told \(entry.id)"
            case .access(let entry): return "access \(entry.id)"
            case .add(let kind): return "add \(kind.rawValue)"
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(AgentToolsPage.title).font(.system(size: 20, weight: .semibold))
                        Spacer()
                        if busy { ProgressView().controlSize(.small) }
                    }
                    Text(AgentToolsPage.lead).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if let unread {
                    Text(unread).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else if let tools {
                    if tools.needsUpdate {
                        Text(RemoteCredentialStore.needsUpdate).foregroundStyle(.secondary)
                    } else {
                        part(.tool, of: tools)
                        part(.rule, of: tools)
                    }
                }
            }
            .padding(.horizontal, 24).padding(.vertical, 20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .alert("Couldn’t Save the Change", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(failure ?? "") }
        }
        .task { await read() }
        .sheet(item: $sheet, content: sheetView)
        .alert(removing.map(AgentToolsPage.removeTitle) ?? "", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            presenting: removing) { entry in
            Button("Remove", role: .destructive) { change { $0.removeAll { $0.id == entry.id } } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in Text(AgentToolsPage.removeText) }
    }

    private func part(_ kind: RemoteAgentTool.Kind, of tools: RemoteAgentTools) -> some View {
        let entries = tools.entries.filter { $0.kind == kind }
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(kind == .tool ? AgentToolsPage.onHosts : AgentToolsPage.together).font(.headline)
                Spacer()
                Button(kind == .tool ? "Add Tool…" : "Add Rule…") { sheet = .add(kind) }.disabled(busy)
            }
            GroupBox {
                VStack(spacing: 0) {
                    ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                        if index > 0 { Divider() }
                        row(entry, version: tools.version).padding(.vertical, 6).padding(.horizontal, 4)
                    }
                }
            }
            if kind == .tool { Text(AgentToolsPage.permission).font(.caption).foregroundStyle(.secondary) }
        }
    }

    private func hostLine(_ entry: RemoteAgentTool, version: UInt64) -> String? {
        AgentToolsPage.hostLine(entry, version: version, hosts: hosts, reports: reports)
    }

    private func row(_ entry: RemoteAgentTool, version: UInt64) -> some View {
        CheckRow(name: entry.name, code: AgentToolsPage.command(entry),
            lines: [AgentToolsPage.what(entry), hostLine(entry, version: version)].compactMap { $0 },
            chips: ConnectionPage.chips(entry.places.compactMap { ConnectionPlace($0) }, groups: groups, hosts: hosts),
            on: Binding(get: { entry.on }, set: { on in
                change { list in list.indices.filter { list[$0].id == entry.id }.forEach { list[$0].on = on } }
            }), busy: busy, access: { sheet = .access(entry) }) {
            Button("What Agents Are Told…") { sheet = .told(entry) }
            if !entry.builtIn {
                Divider()
                Button("Remove…", role: .destructive) { removing = entry }
            }
        }
    }

    @ViewBuilder private func sheetView(_ sheet: Sheet) -> some View {
        switch sheet {
        case .told(let entry):
            AgentToolSheet(entry: entry, hosts: hostLine(entry, version: tools?.version ?? 0)) { changed in
                await save { list in list.indices.filter { list[$0].id == changed.id }.forEach { list[$0].text = changed.text } }
            }
        case .add(let kind):
            AgentToolSheet(entry: RemoteAgentTool(kind: kind, places: [RemoteConnectionPlace(.global)], name: "",
                command: kind == .tool ? "" : nil, text: "")) { entry in
                await save { $0.append(entry) }
            }
        case .access(let entry):
            let places = entry.places.compactMap { ConnectionPlace($0) }
            ConnectionAccessSheet(access: ConnectionAccess(entry.name, places: places, button: "Save", needsPlace: true, groups: groups,
                hosts: hosts), places: places) { places, _ in
                self.sheet = nil
                change { list in
                    list.indices.filter { list[$0].id == entry.id }.forEach { list[$0].places = places.map { RemoteConnectionPlace($0) } }
                }
            }
        }
    }

    private func read() async {
        do {
            let read = try await store.read()
            tools = read
            unread = nil
        } catch is CancellationError {} catch {
            tools = nil
            unread = AgentToolsPage.unread(error)
        }
    }

    /// A tick, a place or a removal shows at once, and goes back when it can't be saved.
    private func change(_ change: @escaping (inout [RemoteAgentTool]) -> Void) {
        Task { @MainActor in
            if let refusal = await save(shown: true, change) { failure = refusal.text }
        }
    }

    /// Saves the list with a change. The answer is why it can't be, for its sheet, which stays open then and when the
    /// owner doesn't confirm it.
    private func save(shown: Bool = false, _ change: (inout [RemoteAgentTool]) -> Void) async -> AgentToolsPage.Refusal? {
        guard let before = tools, !busy else { return nil }
        var next = before
        change(&next.entries)
        busy = true
        defer { busy = false }
        if shown { tools = next }
        do {
            try await store.save(next.entries, before.revision)
            sheet = nil
            await read()
            return nil
        } catch {
            tools = before
            switch error {
            case is CancellationError: return nil
            case is StaleRevision:
                sheet = nil
                await read()
                failure = StaleRevision.text
                return nil
            case let refusal as RemoteToolsRefusal: return AgentToolsPage.refusal(refusal)
            default: return AgentToolsPage.Refusal(text: error.localizedDescription)
            }
        }
    }
}

/// A ticked thing that agents get, in Agent Tools and among the MCP servers: what it is, where, and what can be done with it.
struct CheckRow<Actions: View>: View {
    let name: String
    /// Its command or its address.
    let code: String?
    let lines: [String]
    let chips: [ConnectionPage.Chip]
    @Binding var on: Bool
    let busy: Bool
    let access: () -> Void
    @ViewBuilder let actions: Actions

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Toggle(name, isOn: $on).toggleStyle(.checkbox).labelsHidden().disabled(busy)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(name).fontWeight(.medium).lineLimit(1).layoutPriority(1)
                    if let code {
                        Text(code).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            .help(code)
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(lines, id: \.self) {
                        Text($0).font(.caption).foregroundStyle(.secondary).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    }
                }
                PlaceChips(chips: chips)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button("Change Access…", action: access).controlSize(.small).disabled(busy)
            Menu { actions } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .disabled(busy)
                .accessibilityLabel("More for \(name)")
        }
    }
}

// MARK: - Sheets

/// A sheet's field under its title, with what it can't take in red, else its hint.
struct SheetField<Content: View>: View {
    let title: String
    var hint = ""
    var refusal: String?
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            content
            let line = refusal ?? hint
            if !line.isEmpty {
                Text(line).font(.caption).foregroundStyle(refusal == nil ? Color.secondary : .red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Save with Touch ID in a sheet that stays open until its page closes it.
struct SheetSaveButton: View {
    let isReady: Bool
    let save: () async -> Void
    @State private var busy = false

    var body: some View {
        if busy { ProgressView().controlSize(.small) }
        Button("Save with Touch ID") {
            busy = true
            Task { @MainActor in
                await save()
                busy = false
            }
        }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut(.defaultAction)
        .disabled(busy || !isReady)
    }
}

/// What Agents Are Told…, and with a new entry Add Tool… and Add Rule….
struct AgentToolSheet: View {
    /// Which hosts have the tool.
    let hosts: String?
    /// Why it can't be saved. The page closes the sheet once it is.
    let save: (RemoteAgentTool) async -> AgentToolsPage.Refusal?
    @State private var entry: RemoteAgentTool
    @State private var refusal: AgentToolsPage.Refusal?

    init(entry: RemoteAgentTool, hosts: String? = nil, save: @escaping (RemoteAgentTool) async -> AgentToolsPage.Refusal?) {
        self.hosts = hosts
        self.save = save
        _entry = State(initialValue: entry)
    }

    private var isNew: Bool { entry.id.isEmpty }
    private var isRule: Bool { entry.kind == .rule }

    private var filled: Bool {
        [entry.name, entry.command ?? "-", entry.text ?? ""].allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    var body: some View {
        if entry.text == nil {
            GroupSheet(title: entry.name, text: AgentToolsPage.told(entry, hosts: hosts), close: "Done") {
                SheetField(title: "What agents are told") {
                    Text(AgentToolsPage.memory).fixedSize(horizontal: false, vertical: true)
                }
            } actions: { EmptyView() }
        } else {
            GroupSheet(title: isNew ? (isRule ? "Add Rule" : "Add Tool") : entry.name,
                text: !isNew ? AgentToolsPage.told(entry, hosts: hosts)
                    : isRule ? "How your agents work with each other." : "A program that is on one of your hosts already.",
                refusal: refusal.flatMap { $0.field == nil ? $0.text : nil }) {
                fields
            } actions: {
                SheetSaveButton(isReady: filled) { refusal = await save(entry) }
            }
        }
    }

    @ViewBuilder private var fields: some View {
        if isNew {
            SheetField(title: "Name", refusal: why(.name)) {
                TextField(isRule ? "One agent merges" : "GitHub command line", text: $entry.name)
            }
            if !isRule {
                SheetField(title: "Command", refusal: why(.command)) {
                    TextField("gh", text: Binding(get: { entry.command ?? "" }, set: { entry.command = $0 })).autocorrectionDisabled()
                }
            }
        }
        SheetField(title: "What agents are told", refusal: why(.text)) {
            TextField(isRule ? "What they should do, in a few sentences." : "When to use it, and how to start.",
                text: Binding(get: { entry.text ?? "" }, set: { entry.text = $0 }), axis: .vertical)
                .lineLimit(6...12)
            if !isNew, entry.builtIn, let original = AgentToolsPage.original(entry), original != entry.text {
                Button("Use Original Words") { entry.text = original }.controlSize(.small)
            }
        }
    }

    private func why(_ field: AgentToolsPage.Refusal.Field) -> String? { refusal.flatMap { $0.field == field ? $0.text : nil } }
}
