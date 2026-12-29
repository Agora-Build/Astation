import Foundation
import Security

/// v0.20.0 with groups begins a new device list (designs/groups/README.md, section 8). The first launch of it deletes all this
/// phone holds of the earlier one, unread, and the app opens signed in with no list. The sign-in, this phone's name,
/// the selected Station and the device identity stay: an identity names no list, and its signing key is also the relay
/// key the Station has for this phone.
@MainActor
public struct RemotePhoneFreshStart {
    typealias Item = (service: String, account: String)

    /// Which device lists the stored state belongs to. Those before v0.20.0 left no marker.
    static let listEra = 3
    /// Kept beside the list's own items, because those outlive the app when it is deleted.
    static let marker = "list-era"
    static let identity = "device-identity:"
    /// Sign-ins to the other Stations that ran an earlier list's services.
    static let otherStations = "build.agora.astation.mobile.verifiers.v1|"

    static let hostNamesKey = "astation.host-display-names"
    /// One key for each account.
    public nonisolated static let shownRecoveryKidKey = "encryptionRecoveryShownKid."

    let items: () throws -> [Item]
    let delete: (Item) throws -> Void
    let defaults: UserDefaults

    /// The app's own stores.
    public static func app() -> RemotePhoneFreshStart {
        RemotePhoneFreshStart(items: keychainItems, delete: deleteKeychainItem, defaults: .standard)
    }

    /// Throws when something can't be read or deleted: no list may then be read or set up, as the next launch deletes
    /// it. The marker is written last, so a launch that stopped part-way is finished by the next.
    public func run() throws {
        let marker = RemoteRecoveryStore.backend(Self.marker)
        let saved = try marker.read()
        guard (saved.flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? 0) < Self.listEra else { return }
        for item in try items() where Self.isEarlierList(item) { try delete(item) }
        do { try FileManager.default.removeItem(at: RemoteRecoveryStore.storageDirectory()) } // lock files
        catch CocoaError.fileNoSuchFile {}
        for key in defaults.dictionaryRepresentation().keys
            where key == Self.hostNamesKey || key.hasPrefix(Self.shownRecoveryKidKey) { defaults.removeObject(forKey: key) }
        try marker.write(Data(String(Self.listEra).utf8), creating: saved == nil)
    }

    private static func isEarlierList(_ item: Item) -> Bool {
        if item.service == RemoteRecoveryStore.keychainService { return item.account != marker && !item.account.hasPrefix(identity) }
        return item.service.hasPrefix(otherStations)
    }

    private static func keychainItems() throws -> [Item] {
        var found: CFTypeRef?
        let status = SecItemCopyMatching([kSecClass as String: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain as String: true, kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll] as CFDictionary, &found)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let found = found as? [[String: Any]] else { throw RemoteRecoveryStoreError.keychain(status) }
        return found.compactMap {
            guard let service = $0[kSecAttrService as String] as? String,
                  let account = $0[kSecAttrAccount as String] as? String else { return nil }
            return (service, account)
        }
    }

    private static func deleteKeychainItem(_ item: Item) throws {
        let status = SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecUseDataProtectionKeychain as String: true,
            kSecAttrService as String: item.service, kSecAttrAccount as String: item.account] as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw RemoteRecoveryStoreError.keychain(status) }
    }
}
