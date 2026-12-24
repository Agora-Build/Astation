import AtemClient
import Foundation

public enum RemoteProjectRepo {
    /// A Git remote's repo key, as the shared core makes it: `<host>/<path>` in lowercase, without credentials, port
    /// or `.git`. nil for an input the core gives no key for, and for a `local:` key, which names a folder with no
    /// remote.
    public static func key(_ input: String) -> String? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.lowercased().hasPrefix("local:"),
              let key = projectKeyOfRemote(url: text) ?? projectKeyOfRemote(url: "https://" + text),
              // The core keeps what it can't place: `user:token@host/path` with no scheme reads as an scp remote
              // and keeps the token, a query or fragment stays, and `file:` reads as a host.
              !key.contains(where: { "@:?#".contains($0) }) else { return nil }
        return key
    }
}
