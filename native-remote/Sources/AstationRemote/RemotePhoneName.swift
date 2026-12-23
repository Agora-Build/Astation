import AtemClient
import Foundation

/// The name an iPhone gives itself on Station and in new device-list entries.
public enum RemotePhoneName {
    /// Where the owner's own name for this phone is kept.
    public static let defaultsKey = "astation.device-name"
    /// A manager request carries at most this many UTF-8 bytes of name (Station's label takes 128). The core's
    /// rule counts 64 characters, so a name in a multi-byte script can pass it and still be too long.
    public static let maxBytes = 80

    /// `input`, trimmed, in the core's canonical display form and within `maxBytes`; nil when refused.
    public static func checked(_ input: String) -> String? {
        guard let name = displayNameCheck(input: input.trimmingCharacters(in: .whitespacesAndNewlines)).displayName,
              name.utf8.count <= maxBytes else { return nil }
        return name
    }

    /// The owner's name, else the system's (real only with Apple's user-assigned-device-name entitlement;
    /// without it iOS answers the generic model), else the model the hardware code names.
    public static func resolve(custom: String?, system: String, generic: String, machine: String) -> String {
        if let name = custom.flatMap(checked) { return name }
        if system != generic, let name = checked(system) { return name }
        return models[machine] ?? checked(generic) ?? "iPhone"
    }

    /// Hardware codes of the iPhones iOS 17 runs on. A code missing here falls back to the generic name.
    static let models: [String: String] = [
        "iPhone11,2": "iPhone XS", "iPhone11,4": "iPhone XS Max", "iPhone11,6": "iPhone XS Max", "iPhone11,8": "iPhone XR",
        "iPhone12,1": "iPhone 11", "iPhone12,3": "iPhone 11 Pro", "iPhone12,5": "iPhone 11 Pro Max",
        "iPhone12,8": "iPhone SE (2nd generation)",
        "iPhone13,1": "iPhone 12 mini", "iPhone13,2": "iPhone 12", "iPhone13,3": "iPhone 12 Pro", "iPhone13,4": "iPhone 12 Pro Max",
        "iPhone14,4": "iPhone 13 mini", "iPhone14,5": "iPhone 13", "iPhone14,2": "iPhone 13 Pro", "iPhone14,3": "iPhone 13 Pro Max",
        "iPhone14,6": "iPhone SE (3rd generation)",
        "iPhone14,7": "iPhone 14", "iPhone14,8": "iPhone 14 Plus", "iPhone15,2": "iPhone 14 Pro", "iPhone15,3": "iPhone 14 Pro Max",
        "iPhone15,4": "iPhone 15", "iPhone15,5": "iPhone 15 Plus", "iPhone16,1": "iPhone 15 Pro", "iPhone16,2": "iPhone 15 Pro Max",
        "iPhone17,3": "iPhone 16", "iPhone17,4": "iPhone 16 Plus", "iPhone17,1": "iPhone 16 Pro", "iPhone17,2": "iPhone 16 Pro Max",
        "iPhone17,5": "iPhone 16e",
    ]
}
