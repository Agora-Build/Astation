import AtemClient

// Which scopes a host reads, and what a session finds in them (Atem's credentials.md, "Lookup").

extension RemoteConnectionPlace {
    /// The scopes a host reads, the closest first: its projects' repos, its projects, the host, then every host. With
    /// one session's repo and project, it is the order that session looks a name up in.
    public static func read(by host: String, projects: [String], repos: [String]) -> [Self] {
        repos.map { Self(scope: "repo", id: $0) } + projects.map { Self(scope: "project", id: $0) }
            + [Self(scope: "host", id: host), Self(scope: "global", id: nil)]
    }

    /// The scopes a new session would look in. `repo` is its folder's, `project` the project picked for it, and `projects`
    /// the ones its host is in with their repos. With none picked, the host takes the one project that holds the repo.
    public static func session(on host: String, repo: String?, project: String?,
        projects: [(id: String, repos: [String])]) -> [Self] {
        let holding = projects.filter { project in repo.map(project.repos.contains) == true }.map(\.id)
        return read(by: host, projects: [project ?? (holding.count == 1 ? holding[0] : nil)].compactMap { $0 },
            // A repo's scope reaches a host only through a project that holds the repo.
            repos: holding.isEmpty ? [] : [repo].compactMap { $0 })
    }
}

extension RemoteScopedItem {
    /// The key that an agent started with Atem Credentials uses: Codex's is OpenAI's, any other agent's Anthropic's. The
    /// first of `places` that holds a provider's key or base URL is the only one Atem looks in. nil when no scope has
    /// a key, or that one has none to use.
    public static func signInKey(codex: Bool, in places: [RemoteConnectionPlace], of credentials: [Self]) -> Self? {
        let keys = codex ? ["openai_api_key"] : ["anthropic_api_key", "anthropic_auth_token"]
        let names = keys + [codex ? "openai_base_url" : "anthropic_base_url"]
        let held = credentials.filter { $0.kind == .credential && names.contains($0.name.lowercased()) }
        guard let place = places.first(where: { place in held.contains { $0.scope == place } }) else { return nil }
        let usable = held.filter { $0.scope == place && keys.contains($0.name.lowercased()) }
        return usable.count == 1 ? usable[0] : nil
    }
}

extension MachineInfo {
    /// How the host proves that it's the same computer, from the entry it was paired with.
    public var proof: String {
        switch kind {
        case "secure_enclave": return "Secure Enclave"
        case "tpm2": return "TPM"
        default: return "Fingerprint (weaker)"
        }
    }
}

/// Who paired a listed host: the manager device that signed its newest add_host.
public enum HostPairing {
    /// Each host's signer, read from the device list's entries.
    public static func signers(entries: [String]) -> [String: String] {
        var signers: [String: String] = [:]
        for entry in entries {
            guard let body = try? RemoteCredentialHostCheck.body(entry), body["action"] as? String == "add_host",
                  let host = (body["host"] as? [String: Any])?["host_id"] as? String,
                  let signer = body["signer"] as? String else { continue }
            signers[host] = signer
        }
        return signers
    }
}
