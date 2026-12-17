import AppKit
import AstationRemote
import AtemClient
import Combine

final class CredentialValueInput: NSStackView {
    let secureField = NSSecureTextField()
    let textView = NSTextView()
    let showButton = NSButton(checkboxWithTitle: "Show multiline value", target: nil, action: nil)
    private let scroll = NSScrollView()

    var value: String {
        get { showButton.state == .on ? textView.string : secureField.stringValue }
        set {
            if showButton.state == .on { textView.string = newValue; secureField.stringValue = "" }
            else { secureField.stringValue = newValue; textView.string = "" }
        }
    }

    init() {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 8
        secureField.placeholderString = "Paste the credential value"
        secureField.setAccessibilityLabel("Credential value, hidden")
        secureField.cell?.isScrollable = true
        textView.isRichText = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.frame = NSRect(x: 0, y: 0, width: 460, height: 100)
        textView.textContainer?.widthTracksTextView = true
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.setAccessibilityLabel("Credential value, visible")
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        showButton.target = self
        showButton.action = #selector(toggleVisibility)
        addArrangedSubview(secureField)
        addArrangedSubview(scroll)
        addArrangedSubview(showButton)
        NSLayoutConstraint.activate([
            secureField.widthAnchor.constraint(equalTo: widthAnchor),
            scroll.widthAnchor.constraint(equalTo: widthAnchor),
            scroll.heightAnchor.constraint(equalToConstant: 100)
        ])
        scroll.isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc func toggleVisibility() {
        if showButton.state == .on {
            textView.string = secureField.stringValue
            secureField.stringValue = ""
        } else {
            secureField.stringValue = textView.string
            textView.string = ""
        }
        secureField.isHidden = showButton.state == .on
        scroll.isHidden = showButton.state != .on
    }

    func clear() {
        secureField.stringValue = ""
        textView.string = ""
        showButton.state = .off
        secureField.isHidden = false
        scroll.isHidden = true
    }
}

/// One credential as the panel lists it: its scope, name, version and last fetch.
struct CredentialEntry: Equatable {
    let scope: RemoteCredentialScope
    let scopeLabel: String
    let name: String
    let version: UInt64
    let lastFetch: RemoteCredentialOverview.LastFetch?
}

final class CredentialEditor: NSObject {
    let panel: NSPanel
    let nameField = NSTextField()
    let projectField = NSComboBox()
    let projectButton = NSButton(checkboxWithTitle: "Use project scope", target: nil, action: nil)
    let input = CredentialValueInput()
    let status = NSTextField(wrappingLabelWithString: "")
    let saveButton = NSButton(title: "Save Securely", target: nil, action: nil)
    let entry: CredentialEntry?
    private let savedProjects: [String]
    var onSave: (() -> Void)?
    var onCancel: (() -> Void)?

    init(entry: CredentialEntry?, savedProjects: [String] = [], reportedProjects: [String] = []) {
        self.entry = entry
        self.savedProjects = savedProjects
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 500, height: 560),
            styleMask: [.titled], backing: .buffered, defer: false)
        panel.title = entry == nil ? "Add Credential" : "Update Credential"
        panel.isReleasedWhenClosed = false
        super.init()
        nameField.placeholderString = "OPENAI_API_KEY"
        nameField.setAccessibilityLabel("Credential name")
        projectField.placeholderString = "Choose a project or enter a Git remote"
        projectField.setAccessibilityLabel("Credential project")
        projectField.isEditable = true
        updateProjectSuggestions(reportedProjects)
        nameField.stringValue = entry?.name ?? ""
        if let entry, entry.scope != .global { projectField.stringValue = entry.scopeLabel }
        projectButton.state = entry == nil || entry?.scope == .global ? .off : .on
        projectButton.target = self
        projectButton.action = #selector(scopeChanged)
        nameField.isEnabled = entry == nil
        projectButton.isEnabled = entry == nil
        projectField.isEnabled = entry == nil && projectButton.state == .on
        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        status.stringValue = "Names use letters, digits, '.', '_' or '-'. Choose a project reported by Atem, reuse a scope, or enter another Git remote. Values may contain up to 64 KiB; show multiline input for PEM or JSON. This Mac encrypts the value before it leaves, then asks for Touch ID or your login password to sign the change."
        saveButton.target = self
        saveButton.action = #selector(save)
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancel))
        cancel.keyEquivalent = "\u{1b}"
        let buttons = NSStackView(views: [cancel, saveButton])
        buttons.orientation = .horizontal
        let stack = NSStackView(views: [NSTextField(labelWithString: "Name"), nameField, projectButton, projectField,
            NSTextField(labelWithString: entry == nil ? "Value" : "Replacement Value"), input, status, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        let content = panel.contentView!
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -20),
            nameField.widthAnchor.constraint(equalTo: stack.widthAnchor),
            projectField.widthAnchor.constraint(equalTo: stack.widthAnchor),
            input.widthAnchor.constraint(equalTo: stack.widthAnchor),
            status.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
    }

    @objc private func scopeChanged() { projectField.isEnabled = projectButton.state == .on }

    func updateProjectSuggestions(_ reported: [String]) {
        let value = projectField.stringValue
        let projects = LocalCredentialStore.projectLabels(savedProjects + reported)
        projectField.removeAllItems()
        projectField.addItems(withObjectValues: projects)
        projectField.stringValue = value
    }
    @objc private func save() { onSave?() }
    @objc private func cancel() { onCancel?() }

    /// The scope comes from the shared core's normalization; the typed spelling is kept as its label.
    func validatedInput() throws -> (name: String, scope: RemoteCredentialScope, label: String?, value: String) {
        if let entry { return (entry.name, entry.scope, entry.scope == .global ? nil : entry.scopeLabel, try Self.value(input.value)) }
        let name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard credNameValid(name: name) else { throw RemoteCredentialError.invalidName }
        var scope = RemoteCredentialScope.global, label: String?
        if projectButton.state == .on {
            let text = projectField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            scope = try RemoteCredentialScope.project(label: text)
            label = (try? LocalCredentialStore.projectLabel(text)).flatMap { $0?.lowercased() == scope.projectKey ? $0 : nil }
                ?? scope.projectKey
        }
        return (name, scope, label, try Self.value(input.value))
    }

    static func value(_ value: String) throws -> String {
        guard (1...65_536).contains(value.utf8.count), !value.utf8.contains(0) else { throw RemoteCredentialError.invalidValue }
        return value
    }

    func clear() { input.clear(); onSave = nil; onCancel = nil }
}

/// Settings → Credentials: the account's Atem credentials, end-to-end encrypted on the
/// Station. This Mac seals and signs each change; the hosts ticked for a scope fetch
/// its values with `atem cred get`.
final class CredentialsViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private enum Phase {
        case loading
        case loaded(RemoteCredentialOverview)
        case failed(String)
    }

    private let backend: () -> AtemCredentialBackend?
    private let legacyStore: () -> LocalCredentialStore?
    private let actions: LocalCredentialActions
    private let clipboard: CredentialClipboard
    private let reportedProjects: () -> [String]
    private let requestProjects: () -> Void
    private var projectSubscription: AnyCancellable?
    private let presentConfirmation: (NSAlert, NSWindow, @escaping (NSApplication.ModalResponse) -> Void) -> Void
    private var phase = Phase.loading
    private var entries: [CredentialEntry] = []
    private var legacy = LocalCredentialSnapshot(revision: nil, entries: [])
    private var generation = 0
    /// The write, copy or load in flight (tests await it).
    private(set) var activity: Task<Void, Never>?
    private var writing = false
    private let table = NSTableView()
    private let availability = NSTextField(wrappingLabelWithString: "")
    private let migrationLabel = NSTextField(wrappingLabelWithString: "")
    private let migrateButton = NSButton(title: "Move to Station…", target: nil, action: nil)
    private lazy var migrationRow = NSStackView(views: [migrationLabel, migrateButton])
    private let status = NSTextField(wrappingLabelWithString: "")
    private let addButton = NSButton(title: "Add Credential", target: nil, action: nil)
    private let updateButton = NSButton(title: "Update", target: nil, action: nil)
    private let copyButton = NSButton(title: "Copy Value", target: nil, action: nil)
    private let deleteButton = NSButton(title: "Delete", target: nil, action: nil)
    private let accessTitle = NSTextField(labelWithString: "Host access")
    private let accessDetail = NSTextField(wrappingLabelWithString: "")
    private let hostsStack = NSStackView()
    private let saveAccessButton = NSButton(title: "Save Access", target: nil, action: nil)
    private let grantButton = NSButton(title: "Grant Missing", target: nil, action: nil)
    private var hostBoxes: [(id: String, box: NSButton)] = []
    private var accessScope: String?
    private(set) var editor: CredentialEditor?
    private var pendingAlert: NSAlert?

    init(backend: @escaping () -> AtemCredentialBackend?,
         legacyStore: @escaping () -> LocalCredentialStore? = { LocalCredentialStore(account: AstationIdentity.shared.id) },
         authenticate: @escaping LocalCredentialActions.Authenticate = LocalCredentialActions.deviceOwner,
         clipboard: CredentialClipboard = .shared,
         reportedProjects: @escaping () -> [String] = { [] },
         requestProjects: @escaping () -> Void = {},
         projectUpdates: AnyPublisher<[String], Never>? = nil,
         presentConfirmation: @escaping (NSAlert, NSWindow, @escaping (NSApplication.ModalResponse) -> Void) -> Void = {
             alert, window, completion in alert.beginSheetModal(for: window, completionHandler: completion)
         }) {
        self.backend = backend
        self.legacyStore = legacyStore
        actions = LocalCredentialActions(account: { "credentials" }, authenticate: authenticate)
        self.clipboard = clipboard
        self.reportedProjects = reportedProjects
        self.requestProjects = requestProjects
        self.presentConfirmation = presentConfirmation
        super.init(nibName: nil, bundle: nil)
        projectSubscription = projectUpdates?.receive(on: DispatchQueue.main).sink { [weak self] projects in
            self?.editor?.updateProjectSuggestions(projects)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        view = NSView()
        let title = NSTextField(labelWithString: "Credentials")
        title.font = .boldSystemFont(ofSize: 22)
        let detail = NSTextField(wrappingLabelWithString: "API keys and passwords for your Atem hosts, end-to-end encrypted: this Mac encrypts and signs each value, the Station keeps only ciphertext, and only the hosts you grant can open a scope's values with `atem cred get`. Choose Global or a Git project. Changes and copies require Touch ID or your Mac login password.")
        detail.textColor = .secondaryLabelColor
        for label in [availability, accessDetail, status] {
            label.font = .systemFont(ofSize: 11)
            label.textColor = .secondaryLabelColor
        }
        availability.setAccessibilityLabel("Credential availability")
        migrationLabel.font = .systemFont(ofSize: 11)
        migrationRow.orientation = .horizontal
        migrationRow.alignment = .centerY
        migrateButton.target = self; migrateButton.action = #selector(moveLocalCredentials)
        table.delegate = self
        table.dataSource = self
        table.rowHeight = 30
        table.allowsMultipleSelection = false
        table.setAccessibilityLabel("Atem credentials")
        for (id, label, width) in [("name", "Name", 160.0), ("scope", "Scope", 190.0), ("version", "Version", 60.0),
                                   ("fetched", "Last Fetched By", 190.0)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = label
            column.width = width
            table.addTableColumn(column)
        }
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = table
        addButton.target = self; addButton.action = #selector(addCredential)
        updateButton.target = self; updateButton.action = #selector(updateCredential)
        copyButton.target = self; copyButton.action = #selector(copyCredential)
        deleteButton.target = self; deleteButton.action = #selector(deleteCredential)
        let refresh = NSButton(title: "Refresh", target: self, action: #selector(refreshAll))
        let buttons = NSStackView(views: [updateButton, copyButton, deleteButton, refresh])
        buttons.orientation = .horizontal
        accessTitle.font = .boldSystemFont(ofSize: 13)
        hostsStack.orientation = .vertical
        hostsStack.alignment = .leading
        hostsStack.spacing = 4
        saveAccessButton.target = self; saveAccessButton.action = #selector(saveAccess)
        grantButton.target = self; grantButton.action = #selector(grantMissing)
        let accessButtons = NSStackView(views: [saveAccessButton, grantButton])
        accessButtons.orientation = .horizontal
        let stack = NSStackView(views: [title, detail, availability, migrationRow, addButton, scroll, buttons,
            accessTitle, accessDetail, hostsStack, accessButtons, status])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.setCustomSpacing(6, after: accessTitle)
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: view.bottomAnchor, constant: -24),
            detail.widthAnchor.constraint(equalTo: stack.widthAnchor),
            availability.widthAnchor.constraint(equalTo: stack.widthAnchor),
            migrationRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 160),
            accessDetail.widthAnchor.constraint(equalTo: stack.widthAnchor),
            status.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        migrationLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        refreshCredentials()
    }

    override func viewWillAppear() { super.viewWillAppear(); refreshCredentials() }
    override func viewDidDisappear() { super.viewDidDisappear(); cancelPending() }

    func refreshForDisplay() {
        if editor == nil && pendingAlert == nil && !actions.isBusy && !writing { refreshCredentials() }
        requestProjects()
    }

    func cancelPending() {
        closeEditor()
        if let alert = pendingAlert {
            pendingAlert = nil
            alert.window.sheetParent?.endSheet(alert.window, returnCode: .cancel)
            alert.window.orderOut(nil)
        }
        actions.cancel()
        updateButtons()
    }

    // MARK: - Loading

    @objc private func refreshCredentials() {
        guard !writing else { return }
        generation += 1
        let current = generation
        loadLegacy()
        guard let backend = backend() else {
            show(.failed(AtemCredentialServiceError.unavailable("Atem credentials aren't available in this window.").localizedDescription))
            return
        }
        if case .loaded = phase {} else { show(.loading) }
        activity = Task { @MainActor [weak self] in
            let result: Phase
            do { result = .loaded(try await backend.overview()) } catch { result = .failed(error.localizedDescription) }
            guard let self, self.generation == current else { return }
            self.show(result)
        }
    }

    @objc private func refreshAll() { refreshCredentials(); requestProjects() }

    private func loadLegacy() {
        legacy = (try? legacyStore()?.snapshot()) ?? LocalCredentialSnapshot(revision: nil, entries: [])
    }

    private var overview: RemoteCredentialOverview? {
        if case .loaded(let overview) = phase { return overview }
        return nil
    }

    private func show(_ phase: Phase) {
        let selected = self.selected
        self.phase = phase
        entries = overview?.scopes.flatMap { scope in
            scope.credentials.map { CredentialEntry(scope: scope.scope, scopeLabel: scope.label, name: $0.name,
                version: $0.version, lastFetch: $0.lastFetch) }
        } ?? []
        table.reloadData()
        if let selected, let row = entries.firstIndex(where: { $0.scope == selected.scope && $0.name == selected.name }) {
            table.selectRowIndexes([row], byExtendingSelection: false)
        }
        availability.stringValue = availabilityText()
        let movable = legacy.entries.count
        migrationRow.isHidden = movable == 0 || overview == nil
        migrationLabel.stringValue = "\(movable) credential(s) are saved only on this Mac by an earlier Astation. Move them to the Station so the hosts you grant can fetch them."
        if case .loaded = phase, status.stringValue.isEmpty || status.stringValue.hasPrefix("Loading") {
            status.stringValue = entries.isEmpty ? "No credentials yet. Add a name and value to get started." :
                "\(entries.count) credential(s). Select one to update, copy or delete, or to see its scope's host access."
        }
        if case .loading = phase { status.stringValue = "Loading credentials from the Station…" }
        renderAccess()
        updateButtons()
    }

    private func availabilityText() -> String {
        let station = backend()?.stationName ?? "the Station"
        switch phase {
        case .loading: return "Values live end-to-end encrypted on \(station)."
        case .failed(let reason): return reason
        case .loaded(let overview):
            switch overview.status {
            case .takeoverRequired:
                return "Another manager, or an earlier setup of this Mac, wrote this account's credentials, and this Mac doesn't hold their keys. Saving a credential here takes over with new keys; the earlier values must be entered again."
            case .empty:
                return "Values will live end-to-end encrypted on \(station). No hosts granted yet. Add a credential, then choose its hosts under Host access."
            case .ready:
                let granted = overview.hosts.filter { $0.indexGranted && !$0.grantedScopes.isEmpty && $0.state.devicePub != nil }
                guard !granted.isEmpty else {
                    return "Values live end-to-end encrypted on \(station). No hosts granted yet: run `atem pair verify` on a host, then tick it under Host access."
                }
                let names = granted.map { host in
                    "\(host.id) (\(overview.scopes.filter { host.grantedScopes.contains($0.scopeHmac) }.map(\.label).joined(separator: ", ")))"
                }
                return "Values live end-to-end encrypted on \(station). Hosts that can fetch them: \(names.joined(separator: "; "))."
            }
        }
    }

    // MARK: - Host access

    private var accessTarget: RemoteCredentialOverview.Scope? {
        guard let overview else { return nil }
        if let selected { return overview.scopes.first { $0.scope == selected.scope } }
        return overview.scopes.first { $0.scopeHmac == accessScope } ?? overview.scopes.first
    }

    static func hostState(_ host: RemoteCredentialOverview.Host, scope: RemoteCredentialOverview.Scope?) -> String {
        switch host.state {
        case .missing: return "Needs verification: run `atem pair verify` on this host"
        case .refused(let reason): return "Needs verification (\(reason))"
        case .removed: return "Removed from this account"
        case .bound:
            guard let scope, scope.hosts.contains(host.id) else { return "Not granted" }
            return host.grantedScopes.contains(scope.scopeHmac) && host.indexGranted ? "Granted" : "Not yet granted"
        }
    }

    private func renderAccess() {
        hostBoxes = []
        hostsStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let target = accessTarget
        accessScope = target?.scopeHmac
        accessTitle.stringValue = target.map { "Host access: \($0.label)" } ?? "Host access"
        guard let overview else {
            accessDetail.stringValue = ""
            return
        }
        accessDetail.stringValue = target == nil
            ? (overview.hosts.isEmpty ? "No hosts are paired with this account yet." : "Add a credential to choose which hosts can fetch it.")
            : "Ticked hosts can fetch this scope's values. Unticking a host gives the scope a new key and encrypts its values again."
        for host in overview.hosts where host.state != .removed {
            let box = NSButton(checkboxWithTitle: host.id, target: self, action: #selector(accessChanged))
            box.state = target?.hosts.contains(host.id) == true ? .on : .off
            box.isEnabled = target != nil && overview.status == .ready
            let state = NSTextField(labelWithString: Self.hostState(host, scope: target))
            state.font = .systemFont(ofSize: 11)
            state.textColor = .secondaryLabelColor
            let row = NSStackView(views: [box, state])
            row.orientation = .horizontal
            row.spacing = 10
            hostsStack.addArrangedSubview(row)
            hostBoxes.append((host.id, box))
        }
    }

    private var tickedHosts: [String] { hostBoxes.filter { $0.box.state == .on }.map(\.id).sorted() }

    @objc private func accessChanged() { updateButtons() }

    @objc private func saveAccess() {
        guard let target = accessTarget, !busy else { return }
        let hosts = tickedHosts
        let removed = Set(target.hosts).subtracting(hosts)
        run(removed.isEmpty ? "Approve to grant access." : "Approve to give \(target.label) a new key without \(removed.sorted().joined(separator: ", ")).",
            done: "Host access saved.") { backend in
            try await backend.apply(.setHosts(scope: target.scope, hosts: hosts), takeover: false)
        }
    }

    @objc private func grantMissing() {
        guard !busy else { return }
        run("Approve to grant access.", done: nil) { [weak self] backend in
            let count = try await backend.grantAccess()
            self?.status.stringValue = count == 0 ? "Every ticked host already holds its grants." : "Sent \(count) grant(s)."
        }
    }

    // MARK: - Actions

    private var busy: Bool { writing || actions.isBusy || editor != nil || pendingAlert != nil }

    private var selected: CredentialEntry? {
        entries.indices.contains(table.selectedRow) ? entries[table.selectedRow] : nil
    }

    private func updateButtons() {
        addButton.isEnabled = overview != nil && !busy
        for button in [updateButton, copyButton, deleteButton] {
            button.isEnabled = addButton.isEnabled && selected != nil && overview?.status == .ready
        }
        let target = accessTarget
        saveAccessButton.isEnabled = !busy && overview?.status == .ready && target != nil && tickedHosts != target?.hosts.sorted()
        grantButton.isEnabled = !busy && overview?.status == .ready && (overview?.grantsDue ?? 0) > 0
        migrateButton.isEnabled = !busy && (overview.map { $0.status == .ready || $0.status == .empty } ?? false)
    }

    /// One signed write: the backend asks for Touch ID or the login password with the change's summary.
    private func run(_ prompt: String, done: String?, _ operation: @escaping @MainActor (AtemCredentialBackend) async throws -> Void,
        finished: (@MainActor (Error?) -> Void)? = nil) {
        guard let backend = backend() else { return }
        writing = true
        status.stringValue = prompt
        updateButtons()
        activity = Task { @MainActor [weak self] in
            var failure: Error?
            do { try await operation(backend) } catch { failure = error }
            guard let self else { return }
            self.writing = false
            if let failure { self.status.stringValue = failure.localizedDescription } else if let done { self.status.stringValue = done }
            finished?(failure)
            self.refreshCredentials()
            self.updateButtons()
        }
    }

    @objc private func addCredential() { openEditor(entry: nil) }
    @objc private func updateCredential() { if let selected { openEditor(entry: selected) } }

    private func openEditor(entry: CredentialEntry?) {
        guard !busy, let overview, let window = view.window else { return }
        let saved = overview.scopes.filter { $0.scope != .global }.map(\.label)
        let form = CredentialEditor(entry: entry, savedProjects: saved, reportedProjects: reportedProjects())
        editor = form
        form.onCancel = { [weak self] in self?.cancelPending() }
        form.onSave = { [weak self, weak form] in
            guard let self, let form, self.editor === form else { return }
            do {
                let input = try form.validatedInput()
                let hosts = overview.scopes.first { $0.scope == input.scope }?.hosts
                    ?? self.backend()?.defaultHosts(for: input.scope, among: overview.hosts.filter { $0.state != .removed }.map(\.id)) ?? []
                let change = RemoteCredentialChange.put(scope: input.scope, label: input.label, name: input.name,
                    value: input.value, hosts: hosts)
                if case .takeoverRequired(let signer) = overview.status {
                    self.confirmTakeover(signer: signer, on: form.panel) { self.save(change, from: form, takeover: true) }
                } else {
                    self.save(change, from: form, takeover: false)
                }
            } catch { form.status.stringValue = error.localizedDescription }
        }
        window.beginSheet(form.panel)
        updateButtons()
        requestProjects()
    }

    private func save(_ change: RemoteCredentialChange, from form: CredentialEditor, takeover: Bool) {
        guard let backend = backend() else { return }
        form.saveButton.isEnabled = false
        form.status.stringValue = "Approve with Touch ID or your Mac login password to sign and save."
        writing = true
        updateButtons()
        activity = Task { @MainActor [weak self, weak form] in
            var failure: Error?
            do { try await backend.apply(change, takeover: takeover) } catch { failure = error }
            guard let self else { return }
            self.writing = false
            if let form, self.editor === form {
                if let failure {
                    form.status.stringValue = failure.localizedDescription
                    form.saveButton.isEnabled = true
                } else {
                    self.closeEditor()
                    self.status.stringValue = "Saved. Granted hosts fetch the new value with `atem cred get`."
                }
            } else if let failure {
                self.status.stringValue = failure.localizedDescription
            }
            self.refreshCredentials()
            self.updateButtons()
        }
    }

    private func confirmTakeover(signer: String?, on window: NSWindow, _ proceed: @escaping () -> Void) {
        let alert = NSAlert()
        alert.messageText = "Take over this account's credentials?"
        alert.informativeText = "\(signer.map { "Device \($0)" } ?? "Another manager"), or an earlier setup of this Mac, wrote them, and this Mac doesn't hold their keys. Taking over starts new keys at a counter far above theirs. Hosts can fetch again once granted, but the earlier values can't be read and must be entered again."
        alert.addButton(withTitle: "Take Over and Save")
        alert.addButton(withTitle: "Cancel")
        alert.alertStyle = .warning
        pendingAlert = alert
        presentConfirmation(alert, window) { [weak self, weak alert] response in
            guard let self, let alert, self.pendingAlert === alert else { return }
            self.pendingAlert = nil
            if response == .alertFirstButtonReturn { proceed() }
            self.updateButtons()
        }
    }

    private func closeEditor() {
        guard let form = editor else { return }
        editor = nil
        form.clear()
        form.panel.sheetParent?.endSheet(form.panel)
        form.panel.orderOut(nil)
    }

    @objc private func copyCredential() {
        guard let selected, !busy, let backend = backend() else { return }
        actions.perform(account: "credentials", reason: "copy \(selected.name)", operation: {}) { [weak self] result in
            guard let self else { return }
            guard case .success = result else {
                self.status.stringValue = LocalCredentialError.denied.localizedDescription
                self.updateButtons()
                return
            }
            self.writing = true
            self.status.stringValue = "Reading \(selected.name) from the Station…"
            self.updateButtons()
            self.activity = Task { @MainActor [weak self] in
                let result: Result<String, Error>
                do { result = .success(try await backend.value(scope: selected.scope, name: selected.name)) } catch { result = .failure(error) }
                guard let self else { return }
                self.writing = false
                switch result {
                case .success(let value):
                    self.clipboard.copy(value)
                    self.status.stringValue = "Copied. The clipboard clears after 30 seconds."
                case .failure(let error): self.status.stringValue = error.localizedDescription
                }
                self.updateButtons()
            }
        }
        updateButtons()
    }

    @objc private func deleteCredential() {
        guard let selected, !busy, let window = view.window else { return }
        let last = entries.filter { $0.scope == selected.scope }.count == 1
        let alert = NSAlert()
        alert.messageText = "Delete \(selected.name)?"
        alert.informativeText = "Hosts can no longer fetch it from \(selected.scopeLabel)." +
            (last ? " It's this scope's last credential, so the scope and its host access are removed too." : "") +
            " You'll approve with Touch ID or your Mac login password."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        pendingAlert = alert
        updateButtons()
        presentConfirmation(alert, window) { [weak self, weak alert] response in
            guard let self, let alert, self.pendingAlert === alert else { return }
            self.pendingAlert = nil
            guard response == .alertFirstButtonReturn else { self.updateButtons(); return }
            let change: RemoteCredentialChange = last ? .removeScope(selected.scope) : .delete(scope: selected.scope, name: selected.name)
            self.run("Approve to delete \(selected.name).", done: "Credential deleted.") { backend in
                try await backend.apply(change, takeover: false)
            }
        }
    }

    // MARK: - Moving credentials an earlier Astation kept on this Mac

    /// A local name Atem can take: letters, digits, '.', '_' or '-', starting with a letter or digit, at most 64.
    static func movableName(_ name: String) -> String? {
        if credNameValid(name: name) { return name }
        var text = String(name.unicodeScalars.map { scalar -> Character in
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || ".-_".unicodeScalars.contains(scalar)) ? Character(scalar) : "_"
        })
        while let first = text.first, !first.isLetter && !first.isNumber { text.removeFirst() }
        text = String(text.prefix(64))
        return credNameValid(name: text) ? text : nil
    }

    struct MovePlan {
        struct Item {
            let entry: LocalCredentialMetadata
            let name: String
            let scope: RemoteCredentialScope
            let label: String?
        }
        var items: [Item] = []
        var kept: [(LocalCredentialMetadata, String)] = []
    }

    static func movePlan(_ entries: [LocalCredentialMetadata]) -> MovePlan {
        var plan = MovePlan()
        var taken = Set<String>()
        for entry in entries {
            guard let name = movableName(entry.name) else {
                plan.kept.append((entry, "no name Atem accepts could be made from it"))
                continue
            }
            let scope: RemoteCredentialScope
            do { scope = try entry.project.map { try RemoteCredentialScope.project(label: entry.projectLabel ?? $0) } ?? .global }
            catch {
                plan.kept.append((entry, error.localizedDescription))
                continue
            }
            guard taken.insert((scope.projectKey ?? "") + "\0" + name).inserted else {
                plan.kept.append((entry, "another credential in its scope moves under the same name"))
                continue
            }
            plan.items.append(.init(entry: entry, name: name, scope: scope, label: scope == .global ? nil : entry.scopeLabel))
        }
        return plan
    }

    @objc private func moveLocalCredentials() {
        guard !busy, let overview, let window = view.window, let store = legacyStore() else { return }
        let snapshot = legacy
        let plan = Self.movePlan(snapshot.entries)
        let alert = NSAlert()
        alert.messageText = plan.items.isEmpty ? "These credentials can't move" : "Move \(plan.items.count) credential(s) to the Station?"
        var lines = plan.items.map { item in
            "\(item.name) (\(item.label ?? "Global"))" + (item.name == item.entry.name ? "" : ", renamed from “\(item.entry.name)”")
        }
        lines += plan.kept.map { "“\($0.0.name)” stays on this Mac: \($0.1)." }
        alert.informativeText = lines.joined(separator: "\n") + "\n\nThis Mac encrypts and signs them (Touch ID or your login password), then removes them from its Keychain."
        if !plan.items.isEmpty { alert.addButton(withTitle: "Move") }
        alert.addButton(withTitle: plan.items.isEmpty ? "OK" : "Cancel")
        pendingAlert = alert
        updateButtons()
        presentConfirmation(alert, window) { [weak self, weak alert] response in
            guard let self, let alert, self.pendingAlert === alert else { return }
            self.pendingAlert = nil
            guard !plan.items.isEmpty, response == .alertFirstButtonReturn else { self.updateButtons(); return }
            let hosts = overview.hosts.filter { $0.state != .removed }.map(\.id)
            var moved: [UUID] = []
            let change: RemoteCredentialChange
            do {
                change = .batch(try plan.items.map { item in
                    let value = try CredentialEditor.value(store.value(id: item.entry.id, expectedRevision: snapshot.revision))
                    moved.append(item.entry.id)
                    let existing = overview.scopes.first { $0.scope == item.scope }?.hosts
                    return .put(scope: item.scope, label: item.label, name: item.name, value: value,
                        hosts: existing ?? self.backend()?.defaultHosts(for: item.scope, among: hosts) ?? [])
                })
            } catch {
                self.status.stringValue = error.localizedDescription
                self.updateButtons()
                return
            }
            self.run("Approve to move \(moved.count) credential(s) to the Station.",
                done: "Moved \(moved.count) credential(s) to the Station and removed them from this Mac.", { backend in
                    try await backend.apply(change, takeover: false)
                }, finished: { [weak self] failure in
                    guard failure == nil else { return }
                    var stayed = 0
                    for id in moved {
                        do { try store.delete(id: id, expectedRevision: try store.snapshot().revision) } catch {
                            stayed += 1
                            Log.warn("[Credentials] A moved credential stayed on this Mac: \(error.localizedDescription)")
                        }
                    }
                    if stayed > 0 {
                        self?.status.stringValue = "Moved \(moved.count) credential(s) to the Station, but \(stayed) couldn't be removed from this Mac's Keychain."
                    }
                })
        }
    }

    // MARK: - Table

    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

    func tableViewSelectionDidChange(_ notification: Notification) {
        renderAccess()
        updateButtons()
    }

    static func lastFetchText(_ fetch: RemoteCredentialOverview.LastFetch?, version: UInt64, logUnavailable: Bool) -> String {
        guard let fetch else { return logUnavailable ? "Unavailable" : "Not fetched yet" }
        let when = DateFormatter.localizedString(from: fetch.at, dateStyle: .short, timeStyle: .short)
        return "\(fetch.host), \(when)" + (fetch.version == version ? "" : " (version \(fetch.version))")
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard entries.indices.contains(row) else { return nil }
        let entry = entries[row]
        let text: String
        switch tableColumn?.identifier.rawValue {
        case "scope": text = entry.scopeLabel
        case "version": text = String(entry.version)
        case "fetched": text = Self.lastFetchText(entry.lastFetch, version: entry.version, logUnavailable: overview?.fetchLogUnavailable ?? false)
        default: text = entry.name
        }
        let field = NSTextField(labelWithString: text)
        field.lineBreakMode = .byTruncatingTail
        return field
    }
}
