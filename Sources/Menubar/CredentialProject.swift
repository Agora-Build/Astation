import Foundation
import Security

enum LocalCredentialError: LocalizedError {
    case invalidProject, corrupt, denied, busy, accountChanged, keychain(OSStatus)

    var errorDescription: String? {
        switch self {
        case .invalidProject: return "Enter a Git remote or a project key such as github.com/owner/repo."
        case .corrupt: return "The credential store is unreadable."
        case .denied: return "Authentication was cancelled or unavailable. Nothing was changed or copied."
        case .busy: return "Finish the current authentication request first."
        case .accountChanged: return "This Mac's identity changed. Reopen Credentials and try again."
        case .keychain(errSecMissingEntitlement): return "Run a provisioned Astation build to use protected credential storage."
        case .keychain: return "Protected credential storage is unavailable. Unlock this Mac and retry."
        }
    }
}

/// Git project names credentials are scoped to.
enum CredentialProject {
    static func project(_ raw: String?) throws -> String? {
        try projectLabel(raw)?.lowercased()
    }

    static func projectLabel(_ raw: String?) throws -> String? {
        guard var value = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        guard value.utf8.count <= 1024 else { throw LocalCredentialError.invalidProject }
        if value.hasPrefix("git@"), let colon = value.firstIndex(of: ":") {
            value = String(value.dropFirst(4).prefix(upTo: colon)) + "/" + value[value.index(after: colon)...]
        } else if value.contains("://") {
            guard let url = URLComponents(string: value), ["https", "http", "ssh", "git"].contains(url.scheme?.lowercased() ?? ""),
                  let host = url.host, !url.path.isEmpty else { throw LocalCredentialError.invalidProject }
            value = host + url.path
        }
        value = value.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if value.lowercased().hasSuffix(".git") { value.removeLast(4) }
        let parts = value.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 2, parts[0].contains("."),
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              !value.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format }),
              !value.contains(where: { "@?#\\:".contains($0) }) else { throw LocalCredentialError.invalidProject }
        return value
    }

    static func projectLabels(_ names: [String]) -> [String] {
        var labels: [String: String] = [:]
        for raw in names {
            guard let label = try? projectLabel(raw) else { continue }
            let key = label.lowercased()
            if labels[key] == nil || (labels[key] == key && label != key) { labels[key] = label }
        }
        return labels.keys.sorted().compactMap { labels[$0] }
    }
}
