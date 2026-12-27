import SwiftUI

/// "For one session" on the account's list of credentials. Nothing while no agent has anything for its session.
struct SessionAccessRows: View {
    @ObservedObject var sessions: SessionAccesses
    let projects: [AccountProject]
    /// Every paired host.
    let hosts: [ProjectHost]

    var body: some View {
        // An agent may stop while the alert is up, so the section stays, even empty, until the alert closes.
        if !sessions.list.isEmpty || sessions.failure != nil {
            VStack(alignment: .leading, spacing: 6) {
                if !sessions.list.isEmpty {
                    HStack {
                        Text(SessionAccess.title).font(.headline)
                        Spacer()
                        Text(SessionAccess.note).font(.caption).foregroundStyle(.secondary)
                    }
                    GroupBox {
                        VStack(spacing: 0) {
                            ForEach(Array(sessions.list.enumerated()), id: \.element.id) { index, access in
                                if index > 0 { Divider() }
                                row(access).padding(.vertical, 6).padding(.horizontal, 4)
                            }
                        }
                    }
                }
            }
            .alert("Couldn’t Save the Change", isPresented: Binding(get: { sessions.failure != nil },
                set: { if !$0 { sessions.failure = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(sessions.failure ?? "") }
        }
    }

    private func row(_ access: SessionAccess) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(access.name).fontWeight(.medium).fixedSize(horizontal: false, vertical: true)
                Text(access.detail(projects: projects, hosts: hosts)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            Button("Remove") { Task { await sessions.remove(access, hosts: hosts) } }
                .controlSize(.small)
                .disabled(sessions.busy)
        }
    }
}
