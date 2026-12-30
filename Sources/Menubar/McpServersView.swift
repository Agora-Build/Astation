import AstationRemote
import SwiftUI

/// The MCP servers in Settings › Connections, under the services you sign in to.
struct McpServersSection: View {
    let servers: RemoteMcpServers
    let groups: [AccountGroup]
    /// Every paired host.
    let hosts: [GroupHost]
    let saving: McpServerSaving

    @State private var sheet: Sheet?
    @State private var removing: RemoteMcpServer?
    /// A tick that is being saved.
    @State private var tick: (ref: String, on: Bool)?
    @State private var busy = false
    @State private var failure: String?

    private enum Sheet: Identifiable {
        case add, edit(RemoteMcpServer), access(RemoteMcpServer)

        var id: String {
            switch self {
            case .add: return "add"
            case .edit(let server): return "edit \(server.id)"
            case .access(let server): return "access \(server.id)"
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(McpServerPage.title).font(.headline)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button("Add MCP Server…") { sheet = .add }.buttonStyle(.borderedProminent).disabled(busy)
            }
            if servers.servers.isEmpty {
                Text(McpServerPage.none).foregroundStyle(.secondary)
            } else {
                GroupBox {
                    VStack(spacing: 0) {
                        ForEach(Array(servers.servers.enumerated()), id: \.element.id) { index, server in
                            if index > 0 { Divider() }
                            row(server).padding(.vertical, 6).padding(.horizontal, 4)
                        }
                    }
                }
            }
            Text(McpServerPage.hint).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                .alert("Couldn’t Save the Change", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                    Button("OK", role: .cancel) {}
                } message: { Text(failure ?? "") }
        }
        .sheet(item: $sheet, content: sheetView)
        .alert(removing.map(McpServerPage.removeTitle) ?? "", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            presenting: removing) { server in
            Button("Remove with Touch ID", role: .destructive) { work { try await saving.delete(server.id, servers.revision) } }
            Button("Cancel", role: .cancel) {}
        } message: { Text(McpServerPage.removeText($0)) }
    }

    private func row(_ server: RemoteMcpServer) -> some View {
        CheckRow(name: server.name, code: McpServerPage.code(server), lines: [McpServerPage.about(server)],
            chips: ConnectionPage.chips(server.places.compactMap { ConnectionPlace($0) }, groups: groups, hosts: hosts),
            on: Binding(get: { tick?.ref == server.id ? tick?.on ?? server.on : server.on }, set: { on in
                tick = (server.id, on)
                save(server) { $0.on = on }
            }), busy: busy, access: { sheet = .access(server) }) {
            Button("Edit…") { sheet = .edit(server) }
            Divider()
            Button("Remove…", role: .destructive) { removing = server }
        }
    }

    @ViewBuilder private func sheetView(_ sheet: Sheet) -> some View {
        switch sheet {
        case .add: form(McpForm())
        case .edit(let server): form(McpForm(server))
        case .access(let server):
            let places = server.places.compactMap { ConnectionPlace($0) }
            ConnectionAccessSheet(access: ConnectionAccess(server.name, places: places, needsPlace: true, groups: groups, hosts: hosts),
                places: places) { places, _ in
                self.sheet = nil
                save(server) { $0.places = places.map { RemoteConnectionPlace($0) } }
            }
        }
    }

    private func form(_ form: McpForm) -> some View {
        McpServerSheet(form: form, choices: McpForm.choices(groups: groups, hosts: hosts)) { server in
            await run { try await saving.save(server, servers.revision) }
        }
    }

    private func save(_ server: RemoteMcpServer, _ change: (inout RemoteMcpServer) -> Void) {
        var next = server
        change(&next)
        work { [next] in try await saving.save(next, servers.revision) }
    }

    /// A tick, a place or a removal, with what went wrong in an alert.
    private func work(_ save: @escaping () async throws -> Void) {
        Task { @MainActor in
            let refusal = await run(save)
            tick = nil
            if let refusal { failure = refusal.text }
        }
    }

    /// One save. The answer is why it can't be, for its sheet, which stays open then and when the owner doesn't confirm
    /// it.
    private func run(_ save: () async throws -> Void) async -> McpServerPage.Refusal? {
        guard !busy else { return nil }
        busy = true
        defer { busy = false }
        do {
            try await save()
            sheet = nil
            return nil
        } catch is CancellationError { return nil } catch is StaleRevision {
            sheet = nil
            do {
                try await saving.refresh()
                failure = StaleRevision.text
            } catch { failure = error.localizedDescription }
            return nil
        } catch { return McpServerPage.refusal(of: error) }
    }
}

/// The keys of the MCP servers, at the end of Settings › Credentials. Each is changed here and belongs to its server.
struct McpKeysSection: View {
    let servers: RemoteMcpServers
    let saving: McpServerSaving
    @State private var changing: McpKeyChange?
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(McpServerPage.title).font(.headline)
                Spacer()
                Text(ScopedList.connectionsNote).font(.caption).foregroundStyle(.secondary)
            }
            GroupBox {
                VStack(spacing: 0) {
                    ForEach(Array(McpKeyChange.all(servers.servers).enumerated()), id: \.element.id) { index, key in
                        if index > 0 { Divider() }
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(key.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                                Text(key.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 8)
                            Button("Change Value…") { changing = key }.controlSize(.small)
                        }
                        .padding(.vertical, 6).padding(.horizontal, 4)
                    }
                }
            }
        }
        .sheet(item: $changing) { key in
            McpKeySheet(change: key) { value in
                do {
                    try await saving.changeKey(key, value, servers.revision)
                    changing = nil
                    return nil
                } catch is CancellationError { return nil } catch is StaleRevision {
                    changing = nil
                    do {
                        try await saving.refresh()
                        failure = StaleRevision.text
                    } catch { failure = error.localizedDescription }
                    return nil
                } catch { return McpServerPage.refusal(of: error).text }
            }
        }
        .alert("Couldn’t Save the Change", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(failure ?? "") }
    }
}

// MARK: - Sheets

/// Change Value… of an MCP server's key.
struct McpKeySheet: View {
    let change: McpKeyChange
    /// Why it can't be saved.
    let save: (String) async -> String?
    @State private var value = ""
    @State private var refusal: String?

    var body: some View {
        GroupSheet(title: change.title, text: change.text, refusal: refusal) {
            ScopedValueField(title: change.field, value: $value)
        } actions: {
            SheetSaveButton(isReady: !value.isEmpty) { refusal = await save(change.key.kind.value(value)) }
        }
    }
}

/// Add MCP Server… and Edit…
struct McpServerSheet: View {
    let choices: [McpForm.Choice]
    /// Why it can't be saved.
    let save: (RemoteMcpServer) async -> McpServerPage.Refusal?
    @State private var form: McpForm
    @State private var refusal: McpServerPage.Refusal?
    /// The servers that the pasted JSON has, when it has several.
    @State private var found: [RemoteMcpPasted.Server] = []

    init(form: McpForm, choices: [McpForm.Choice], save: @escaping (RemoteMcpServer) async -> McpServerPage.Refusal?) {
        self.choices = choices
        self.save = save
        _form = State(initialValue: form)
    }

    var body: some View {
        GroupSheet(title: form.title, text: McpForm.text, refusal: form.tab == .json ? nil : why(nil), width: 520) {
            Picker("How agents reach it", selection: Binding(get: { form.tab }, set: { form.tab = $0; refusal = nil })) {
                ForEach(McpForm.Tab.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            if form.tab == .json { json } else { fields }
        } actions: {
            if form.tab == .json {
                Button("Fill In", action: read).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(form.json.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } else {
                SheetSaveButton(isReady: form.isFilled) {
                    do { refusal = await save(try form.server()) } catch { refusal = McpServerPage.refusal(of: error) }
                }
            }
        }
    }

    private func why(_ field: McpServerPage.Refusal.Field?) -> String? { refusal.flatMap { $0.field == field ? $0.text : nil } }

    @ViewBuilder private var fields: some View {
        SheetField(title: "Name", refusal: why(.name)) { TextField("GitHub", text: $form.name).autocorrectionDisabled() }
        if form.tab == .web {
            SheetField(title: "Address", refusal: why(.address)) {
                TextField("https://…", text: $form.address).autocorrectionDisabled()
            }
            SheetField(title: "Key", hint: form.isFound ? McpForm.foundHint : McpForm.keyHint, refusal: why(.keys)) {
                keys($form.headers, name: "Header", value: "Bearer …", add: "Add Header")
            }
        } else {
            SheetField(title: "Command", refusal: why(.command)) {
                TextField("npx @playwright/mcp", text: $form.command).autocorrectionDisabled()
            }
            SheetField(title: "Key", hint: form.isFound ? McpForm.foundHint : McpForm.commandHint, refusal: why(.keys)) {
                keys($form.variables, name: "GITHUB_TOKEN", value: "None", add: "Add Variable")
            }
        }
        SheetField(title: "Access", hint: form.severalPlaces ?? "") {
            Picker("Access", selection: Binding(get: { form.places.count == 1 ? form.places.first : nil },
                set: { if let place = $0 { form.places = [place] } })) {
                if form.places.count > 1 { Text("\(form.places.count) places").tag(ConnectionPlace?.none) }
                ForEach(choices) { Text($0.label).tag(ConnectionPlace?.some($0.place)) }
            }
            .labelsHidden()
        }
        if form.tab == .command {
            Text(McpForm.runsHint).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Rows of a name and its secret. A saved one keeps its name, and its value until another is typed.
    private func keys(_ keys: Binding<[McpForm.Key]>, name: String, value: String, add: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(keys) { $key in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if key.isSaved {
                        Text(key.name).lineLimit(1).truncationMode(.middle).help(key.name).frame(width: 140, alignment: .leading)
                    } else {
                        TextField(name, text: $key.name).autocorrectionDisabled().frame(width: 140)
                    }
                    SecretInput(title: "Value of \(key.name)", prompt: key.isSaved ? McpForm.saved : value, value: $key.value)
                    remove(key.name) { keys.wrappedValue.removeAll { $0.id == key.id } }
                }
            }
            if form.tab == .web, let query = form.query {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("In the address").frame(width: 140, alignment: .leading)
                    Text(query.isSaved ? McpForm.saved : "••••••••").foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                    remove("the key in the address") { form.query = nil }
                }
            }
            Button(add) { keys.wrappedValue.append(McpForm.Key()) }.controlSize(.small)
        }
    }

    private func remove(_ name: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: "minus.circle") }.buttonStyle(.borderless).foregroundStyle(.secondary)
            .accessibilityLabel("Remove \(name)")
    }

    private var json: some View {
        SheetField(title: "JSON from its instructions", refusal: why(nil)) {
            // A text field leaves quotes as typed, which a text editor doesn't.
            TextField("", text: Binding(get: { form.json }, set: { form.json = $0; refusal = nil; found = [] }), axis: .vertical)
                .font(.system(size: 12, design: .monospaced)).lineLimit(8...12).autocorrectionDisabled()
                .accessibilityLabel("JSON from its instructions")
            if !found.isEmpty {
                Text(McpForm.several).padding(.top, 4)
                FlowLayout(spacing: 6) {
                    ForEach(Array(found.enumerated()), id: \.offset) { _, server in Button(server.name) { fill(server) } }
                }
            }
        }
    }

    private func read() {
        let pasted = RemoteMcpPasted(form.json)
        refusal = pasted.refusal.map(McpServerPage.refusal)
        found = pasted.servers.count > 1 ? pasted.servers : []
        if pasted.servers.count == 1 { fill(pasted.servers[0]) }
    }

    /// Fills the form in. One that agents can't have by its name is filled in too, and asks for another.
    private func fill(_ server: RemoteMcpPasted.Server) {
        if let why = server.refusal {
            refusal = McpServerPage.Refusal(text: McpServerPage.refusal(why).text)
            return
        }
        form.fill(server)
        refusal = server.nameRefusal == "name" && !server.name.isEmpty ? McpServerPage.refusal(RemoteMcpRefusal(code: .name)) : nil
    }
}
