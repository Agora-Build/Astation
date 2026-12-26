import SwiftUI

/// "Locked" or "Unlocked", beside a host's connection status.
struct HostLockBadgeView: View {
    let badge: HostLockBadge

    var body: some View {
        Text(badge.word).font(.caption.weight(.semibold))
            .foregroundStyle(badge.locked ? Color.primary : Color.secondary)
            .padding(.horizontal, 8).padding(.vertical, 2)
            .background((badge.locked ? Color.orange : Color.secondary).opacity(0.16), in: Capsule())
            .fixedSize()
            .help(badge.help)
    }
}

/// The host's badge, once something says whether it is locked.
struct HostLockStatusView: View {
    @ObservedObject var locks: HostLocks
    let host: ProjectHost

    var body: some View {
        if let badge = locks.badge(host) { HostLockBadgeView(badge: badge) }
    }
}

/// When and why the host was last locked or unlocked, and how it proves that it's the same computer.
struct HostLockChangeView: View {
    @ObservedObject var locks: HostLocks
    let host: ProjectHost
    /// The proof the host was paired with.
    let proof: String?
    let device: (String) -> String

    var body: some View {
        let parts = [HostLockPage.change(locks.locks[host.id], host: host, device: device), proof.map { "Machine proof: \($0)" }]
            .compactMap { $0 }
        if !parts.isEmpty { Text(parts.joined(separator: " · ")).fixedSize(horizontal: false, vertical: true) }
    }
}

/// The bar above a locked host's agents. Nothing while the host is unlocked.
struct HostLockBarView: View {
    @ObservedObject var locks: HostLocks
    let host: ProjectHost

    var body: some View {
        if let bar = locks.bar(host) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(lead(bar)).fixedSize(horizontal: false, vertical: true)
                    Text(bar.hint).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Group {
                    ForEach(bar.actions, id: \.self) { action in
                        if action == bar.actions.last {
                            button(action).buttonStyle(.borderedProminent)
                        } else {
                            button(action)
                        }
                    }
                }
                .controlSize(.small)
                .disabled(locks.busy)
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 9))
        }
    }

    /// The title in bold, then the sentence.
    private func lead(_ bar: HostLockBar) -> AttributedString {
        var title = AttributedString(bar.title)
        title.inlinePresentationIntent = .stronglyEmphasized
        return title + AttributedString(" · " + bar.text)
    }

    private func button(_ action: HostLockBar.Action) -> some View {
        Button(action.rawValue) {
            switch action {
            case .review: locks.sheet = .request(host)
            case .endNow: Task { await locks.endSessions(host) }
            case .unlock: Task { await locks.unlock(host) }
            }
        }
    }
}

/// Lock Host… or Unlock Host…, and Unlock Automatically, for a host's ⋯ menu.
struct HostLockMenuItems: View {
    @ObservedObject var locks: HostLocks
    let host: ProjectHost

    var body: some View {
        Group {
            if locks.isLocked(host) {
                Button("Unlock Host…") { Task { await locks.unlock(host) } }
            } else {
                Button("Lock Host…") { locks.sheet = .lock(host) }
            }
            Toggle("Unlock Automatically", isOn: Binding(get: { locks.automatic(host) },
                set: { on in Task { await locks.setAutomatic(host, on) } }))
        }
        .disabled(locks.busy)
    }
}

/// The Agents window's lock sheets: the ones its host pages open, and each unlock that waits for the owner in turn.
struct HostLockWindow: ViewModifier {
    let hubManager: AstationHubManager
    @ObservedObject var locks: HostLocks
    @State private var revoking: HostRevokePrompt.Host?

    func body(content: Content) -> some View {
        content
            .modifier(HostLockSheets(locks: locks, revoke: { revoking = .init(id: $0.id, name: $0.name) }))
            .modifier(HostRevokePrompt(hubManager: hubManager, asked: $revoking))
            .onChange(of: locks.sheet == nil && !locks.busy) { _, free in if free { hubManager.reviewNextUnlock() } }
    }
}

/// Shows the sheets a host's menu and bar ask for, and why a change didn't go.
struct HostLockSheets: ViewModifier {
    @ObservedObject var locks: HostLocks
    /// Opens the page's Revoke Host from Account…. nil while the page can't.
    var revoke: ((ProjectHost) -> Void)?

    func body(content: Content) -> some View {
        content
            .sheet(item: $locks.sheet, content: sheet)
            .alert("Couldn’t Change the Lock", isPresented: Binding(get: { locks.failure != nil },
                set: { if !$0 { locks.failure = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(locks.failure ?? "") }
    }

    @ViewBuilder private func sheet(_ sheet: HostLockSheet) -> some View {
        switch sheet {
        case .lock(let host):
            LockHostSheet(host: host) { send { await locks.lock(host) } }
        case .request(let host):
            if let review = locks.review(host) {
                HostUnlockSheet(review: review, approve: { session in send { await locks.unlock(host, for: session) } },
                    deny: { send { await locks.deny(host) } },
                    revoke: revoke.map { revoke in { locks.sheet = nil; revoke(host) } })
            }
        }
    }

    /// The sheet closes, and an unlock waits for the owner's Touch ID.
    private func send(_ change: @escaping () async -> Void) {
        locks.sheet = nil
        Task { await change() }
    }
}

/// "Lock Truck?"
struct LockHostSheet: View {
    let host: ProjectHost
    let lock: () -> Void

    var body: some View {
        ProjectSheet(title: HostLockPage.lockTitle(host), text: HostLockPage.lockText) {
            Text(HostLockPage.lockNote(host)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } actions: {
            Button(HostLockPage.lockButton, action: lock).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
        }
    }
}

/// "Unlock Truck?": who asks and why, then Approve with Touch ID, or Deny.
struct HostUnlockSheet: View {
    let review: HostUnlockReview
    /// The session to unlock for. nil unlocks the whole host.
    let approve: (HostLockSession?) -> Void
    let deny: () -> Void
    var revoke: (() -> Void)?
    @State private var untilLocked = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(review.title).font(.title3.weight(.semibold))
            GroupBox { rows(review.lines, row: line) }
            if !review.choices.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(HostUnlockReview.label).font(.caption).foregroundStyle(.secondary)
                    GroupBox { rows(review.choices, row: choice) }
                }
            }
            Text(review.text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                if review.offersRevoke, let revoke {
                    Button("Revoke Host from Account…", role: .destructive, action: revoke)
                }
                Spacer()
                Button("Deny", action: deny)
                Button("Approve with Touch ID") { approve(review.session(untilLocked: untilLocked)) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 480)
        // Esc leaves the request open. The bar's Review Request… shows it again.
        .onExitCommand { dismiss() }
    }

    private func rows<Item: Identifiable, Row: View>(_ items: [Item], @ViewBuilder row: @escaping (Item) -> Row) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                if index > 0 { Divider() }
                row(item).padding(.vertical, 5).padding(.horizontal, 4)
            }
        }
    }

    private func line(_ line: HostUnlockReview.Line) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(line.label).font(.caption).foregroundStyle(.secondary)
            Text(line.value).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func choice(_ choice: HostUnlockReview.Choice) -> some View {
        let on = untilLocked == choice.untilLocked
        return Button { untilLocked = choice.untilLocked } label: {
            HStack(spacing: 8) {
                Image(systemName: on ? "circle.inset.filled" : "circle").foregroundStyle(on ? Color.accentColor : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(choice.title).fontWeight(.medium)
                    Text(choice.detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}
