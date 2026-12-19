import AtemClient
import Foundation

/// A host's name for people. The core's rule decides what counts as a name; names are
/// never identities, so the atem_id always stands beside one.
public enum HostDisplayName {
    /// `raw` when it is already a canonical display name, else nil.
    public static func read(_ raw: String?) -> String? {
        // Swift String equality is canonical equivalence; the rule compares scalars exactly.
        guard let raw, let checked = displayNameCheck(input: raw).displayName,
              checked.utf8.elementsEqual(raw.utf8) else { return nil }
        return raw
    }

    /// The name inside a bidi isolate, so a right-to-left name cannot reorder the text around it.
    public static func isolated(_ name: String) -> String { "\u{2068}\(name)\u{2069}" }

    /// "name (atem_id)" for a host chosen from a list, or the id alone when there is no name.
    public static func label(name: String?, atemID: String) -> String {
        guard let name = read(name) else { return atemID }
        return "\(isolated(name)) (\(atemID))"
    }
}

/// Each host's last welcomed name, kept so an offline host still shows one.
public struct HostNameCache {
    private let defaults: UserDefaults
    private let key = "astation.host-display-names"

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    public func name(for host: String) -> String? {
        HostDisplayName.read((defaults.dictionary(forKey: key) as? [String: String])?[host])
    }

    /// A welcome without a valid name clears the cached one.
    public func remember(_ name: String?, for host: String) {
        let name = HostDisplayName.read(name)
        var names = defaults.dictionary(forKey: key) as? [String: String] ?? [:]
        guard names[host] != name else { return }
        names[host] = name
        defaults.set(names, forKey: key)
    }
}
