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

    /// Repos as Git spells them, by key: the core makes one's key by putting its `A`-`Z` in lowercase.
    public static func names(_ labels: [String]) -> [String: String] {
        Dictionary(labels.map { label in
            (String(decoding: label.utf8.map { (0x41...0x5a).contains($0) ? $0 | 0x20 : $0 }, as: UTF8.self), label)
        }, uniquingKeysWith: spelling)
    }

    /// Of two spellings of one repo, the one every device shows: the lesser, as the core picks, since capitals come first.
    public static func spelling(_ one: String, _ other: String) -> String { min(one, other) }
}
