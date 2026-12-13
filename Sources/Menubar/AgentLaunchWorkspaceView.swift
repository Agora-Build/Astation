import AstationRemote
import SwiftUI

private struct HostFolder: Hashable {
    let root: String
    let path: String
    let id: String?
    var displayPath: String { path.isEmpty ? root : (root as NSString).appendingPathComponent(path) }
    var selection: [String: String] { id.map { ["id": $0] } ?? ["root": root, "path": path] }
}

struct AgentLaunchWorkspaceView: View {
    let work: RemoteHostWork
    let attachment: String
    let profile: RemoteLaunchProfile
    let launchPending: Bool
    @State private var selected: HostFolder?
    @State private var choosing = false
    @State private var launchError: String?
    @State private var auth: String?
    @State private var model: String?

    /// nil on a host without `host.agent_options`; there a launch carries neither field, as before.
    private var options: RemoteAgentOptions? { work.agentOptions(for: profile) }
    private var optionsMissing: Bool { work.supportsAgentOptions && options == nil }

    var body: some View {
        if let options {
            AgentLaunchOptionsView(options: options, provider: profile.provider, auth: $auth, model: $model,
                enabled: !launchPending)
        } else if optionsMissing {
            Text("Atem did not return this profile's sign-in options. Refresh Profiles to try again.")
                .foregroundStyle(.secondary)
        }
        HStack {
            Button(selected?.displayPath ?? "Choose Workspace...") { choosing = true }
                .popover(isPresented: $choosing) {
                    HostFolderPicker(work: work, attachment: attachment) { folder in
                        guard work.workspaceAttachment == attachment else { return }
                        selected = folder
                        launchError = nil
                        choosing = false
                    }
                }
            Spacer()
            Button("Launch Agent") {
                guard let selected, !selected.path.isEmpty, work.workspaceAttachment == attachment, !optionsMissing else { return }
                let mode = options.map { options in auth.flatMap { options.auth.contains($0) ? $0 : nil } ?? options.auth[0] }
                let chosen = options.flatMap { options in (model ?? options.model).flatMap { options.models.contains($0) ? $0 : nil } }
                launchError = work.launch(profile, workspace: selected.selection, auth: mode, model: chosen) == nil
                    ? "Could not start the launch. Refresh the profiles and choose a workspace again." : nil
            }
            .buttonStyle(.borderedProminent)
            .disabled(selected == nil || launchPending || optionsMissing)
        }
        if let launchError { Text(launchError).foregroundStyle(.secondary) }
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
                                  id: entry["workspace_id"] as? String)
            }
        } else if folder == nil, let entries = result["workspaces"] as? [[String: Any]], let listed = result["roots"] as? [String] {
            roots = listed
            unavailable = Set(entries.filter { $0["state"] as? String != "ready" }.compactMap { $0["id"] as? String })
            rows = entries.compactMap { entry in
                guard let id = entry["id"] as? String, !unavailable.contains(id),
                      let root = entry["root"] as? String, let path = entry["path"] as? String else { return nil }
                return HostFolder(root: root, path: path, id: id)
            }
        } else {
            error = "Could not read the workspace listing."
        }
    }
}
