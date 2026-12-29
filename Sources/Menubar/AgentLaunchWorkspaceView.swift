import AstationRemote
import SwiftUI

struct HostFolder: Hashable {
    let root: String
    let path: String
    let id: String?
    /// The repo it is a checkout of, as Git spells it.
    var repo: String?
    var displayPath: String { path.isEmpty ? root : (root as NSString).appendingPathComponent(path) }
    var selection: [String: String] { id.map { ["id": $0] } ?? ["root": root, "path": path] }
}

/// The chosen workspace, and the host's folders to choose from.
struct AgentLaunchWorkspaceView: View {
    let work: RemoteHostWork
    let attachment: String
    @Binding var selected: HostFolder?
    @State private var choosing = false

    var body: some View {
        Button { choosing = true } label: {
            HStack {
                Text(selected?.displayPath ?? "Choose a folder…").lineLimit(1).truncationMode(.middle)
                Spacer()
                Image(systemName: "chevron.up.chevron.down").font(.caption).foregroundStyle(.secondary)
            }
        }
        .popover(isPresented: $choosing) {
            HostFolderPicker(work: work, attachment: attachment) { folder in
                guard work.workspaceAttachment == attachment else { return }
                selected = folder
                choosing = false
            }
        }
    }
}

private struct HostFolderPicker: View {
    let work: RemoteHostWork
    let attachment: String
    let choose: (HostFolder) -> Void
    @State private var trail: [HostFolder] = []
    @State private var rows: [HostFolder] = []
    @State private var roots: [String] = []
    @State private var unavailable: Set<String> = []
    @State private var more = false
    @State private var loading = true
    @State private var error: String?
    @State private var request = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                if !trail.isEmpty {
                    Button { trail.removeLast(); reload() } label: { Image(systemName: "chevron.left") }
                        .accessibilityLabel("Up one level")
                }
                Text(trail.last?.displayPath ?? "Choose Workspace").font(.headline).lineLimit(2)
            }
            if loading {
                ProgressView("Reading workspaces...").controlSize(.small)
            } else if let error {
                Text(error)
                Button("Try Again") { reload() }
            } else {
                List {
                    if trail.isEmpty && !roots.isEmpty {
                        Section("Browse folders") {
                            ForEach(roots, id: \.self) { root in
                                Button(root) { open(HostFolder(root: root, path: "", id: nil)) }
                            }
                        }
                    }
                    Section(trail.isEmpty ? "Saved workspaces" : "Folders") {
                        ForEach(rows, id: \.self) { row in
                            Button(trail.isEmpty ? row.displayPath : (row.path as NSString).lastPathComponent) {
                                if trail.isEmpty { choose(row) } else { open(row) }
                            }
                        }
                        if rows.isEmpty { Text(trail.isEmpty ? "No ready workspaces." : "No subfolders.").foregroundStyle(.secondary) }
                    }
                }
                if more { Text(trail.isEmpty ? "Browse a folder to find more workspaces." : "Atem returned a partial folder list.").font(.caption) }
                if let folder = trail.last, !folder.path.isEmpty {
                    Button("Use This Folder") { choose(folder) }
                        .disabled(folder.id.map(unavailable.contains) == true)
                }
            }
        }
        .padding().frame(width: 360, height: 310, alignment: .topLeading)
        .task(id: request) { await load() }
    }

    private func open(_ folder: HostFolder) { trail.append(folder); reload() }

    private func reload() { loading = true; error = nil; rows = []; request = UUID() }

    @MainActor private func load() async {
        let token = request
        let folder = trail.last
        for attempt in 0...45 {
            guard !Task.isCancelled, token == request, work.workspaceAttachment == attachment else { return }
            let retry = await withCheckedContinuation { continuation in
                work.readWorkspaces(folder: folder.map { ($0.root, $0.path) }) { answer in
                    guard token == request, work.workspaceAttachment == attachment else {
                        continuation.resume(returning: false)
                        return
                    }
                    if case .failure(.refused("busy")) = answer, attempt < 45 {
                        continuation.resume(returning: true)
                        return
                    }
                    if case let .success(result) = answer { show(result, in: folder) }
                    else { error = "Could not read workspaces from Atem." }
                    loading = false
                    continuation.resume(returning: false)
                }
            }
            guard retry else { return }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    private func show(_ result: [String: Any], in folder: HostFolder?) {
        more = result["more"] as? Bool == true
        if let folder, let entries = result["entries"] as? [[String: Any]] {
            rows = entries.compactMap { entry in
                guard let name = entry["name"] as? String else { return nil }
                return HostFolder(root: folder.root, path: folder.path.isEmpty ? name : folder.path + "/" + name,
                                  id: entry["workspace_id"] as? String, repo: entry["repo"] as? String)
            }
        } else if folder == nil, let entries = result["workspaces"] as? [[String: Any]], let listed = result["roots"] as? [String] {
            roots = listed
            unavailable = Set(entries.filter { $0["state"] as? String != "ready" }.compactMap { $0["id"] as? String })
            rows = entries.compactMap { entry in
                guard let id = entry["id"] as? String, !unavailable.contains(id),
                      let root = entry["root"] as? String, let path = entry["path"] as? String else { return nil }
                return HostFolder(root: root, path: path, id: id, repo: entry["repo"] as? String)
            }
        } else {
            error = "Could not read the workspace listing."
        }
    }
}
