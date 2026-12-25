import AtemClient
import Foundation

public enum RemoteProjectRepo {
    /// A Git remote's repo key, as the shared core makes it: `<host>/<path>` in lowercase, without credentials, port
    /// or `.git`. nil for an input the core gives no key for, and for a `local:` key, which names a folder with no
    /// remote.
    public static func key(_ input: String) -> String? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.lowercased().hasPrefix("local:") else { return nil }
        // `github.com/owner/repo`, typed with no scheme, is read as an https remote. A text with a `:` is a remote as
        // it stands: the core gives none for `user:token@host/path`, and it isn't read again without its token.
        return repoKeyOfRemote(url: text.contains(":") ? text : "https://" + text)
    }
}
