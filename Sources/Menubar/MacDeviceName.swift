import AstationRemote
import Foundation

/// This Mac's name on Station, in manager offers and on "Paired on" rows: the owner's, else the computer's.
enum MacDeviceName {
    /// Read once: `Host.current()` can wait on name lookups, and rows ask on every redraw.
    static let system: String? = Host.current().localizedName

    static let refusal = "Use a shorter name, without tabs, line breaks or other control characters."

    /// The owner's name for this Mac, under the rule the phones' names follow.
    static func custom(_ defaults: UserDefaults = .standard) -> String? {
        defaults.string(forKey: RemotePhoneName.defaultsKey).flatMap(RemotePhoneName.checked)
    }

    static func current(_ defaults: UserDefaults = .standard, system: String? = MacDeviceName.system) -> String? {
        custom(defaults) ?? system
    }

    /// Saves the owner's name. An empty one, or the computer's own, goes back to following the computer's.
    /// False when the name is refused, and nothing changed.
    static func rename(_ input: String, defaults: UserDefaults = .standard, system: String? = MacDeviceName.system) -> Bool {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == system {
            defaults.removeObject(forKey: RemotePhoneName.defaultsKey)
        } else if let name = RemotePhoneName.checked(trimmed) {
            defaults.set(name, forKey: RemotePhoneName.defaultsKey)
        } else {
            return false
        }
        return true
    }
}
