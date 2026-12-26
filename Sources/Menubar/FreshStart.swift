import Foundation
import Security

/// v0.20.0 begins a new device list (designs/projects/README.md, section 8). The first launch of it deletes all this
/// Mac holds of the earlier one, unread, and the app comes up signed in with no list. The sign-ins, the Mac's ID,
/// relay identity key and name, the selected Station and the app's own settings stay.
struct FreshStart {
    /// Which device lists the stored state belongs to. Those before v0.20.0 left no marker.
    static let listEra = 2

    /// Keychain services, emptied whole. The account key's is in the login Keychain, which can refuse while the
    /// protected one is open: it goes first, so then nothing is deleted.
    static let keychainServices: [(name: String, protected: Bool)] = [
        (DataEncryptionKeyManager.service, false), // the account key
        ("build.agora.astation.recovery-v2", true), // the device list, its journals, custody copies, seen notices
        (AtemIdentityKeychainStorage.service, true), // this Mac's member keys, Recovery Kit secret, host pins
        (AtemCredentialService.keystoreService, true), // the credential keys
        ("build.agora.astation.atem-credentials-v1", true), // the credential keys an earlier build kept
        ("build.agora.astation.local-credentials-v1", true), // the values an earlier build saved only on this Mac
        (AtemHostCeremonyStore.service, true) // the hosts' certificates
    ]

    /// In `directory`.
    static let files = [
        "sessions.json", // paired hosts
        "remote-session-receipts.json", // what was sent in chats and answered on approvals
        "remote-host-launches.json", // sessions started on hosts
        "Account Trust" // the device list's lock files
    ]

    static let defaultsKeys = [
        "astation.host-display-names",
        "agentApprovalNotificationResolutions",
        "AstationEncryptionFingerprints" // the hosts' keys an earlier build approved
    ]
    /// One key for each account.
    static let defaultsPrefix = AstationHubManager.shownRecoveryKidKey

    /// Kept in the protected Keychain beside the list, so a build that can't open one deletes nothing.
    let marker: AccountDataStorage
    let emptyKeychain: (_ service: String, _ protected: Bool) throws -> Void
    let directory: URL
    let defaults: UserDefaults

    /// The app's own stores. Only `main.swift` uses it.
    static func app() -> FreshStart {
        FreshStart(marker: AccountKeychainDataStorage(service: "build.agora.astation.list-era", account: "this-mac"),
            emptyKeychain: deleteItems,
            directory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Astation", isDirectory: true),
            defaults: .standard)
    }

    /// Whether it deleted. The marker is written last, so a launch that stopped part-way is finished by the next.
    func run() throws -> Bool {
        let era = try marker.read().flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? 0
        guard era < Self.listEra else { return false }
        for service in Self.keychainServices { try emptyKeychain(service.name, service.protected) }
        for name in Self.files {
            do { try FileManager.default.removeItem(at: directory.appendingPathComponent(name)) }
            catch CocoaError.fileNoSuchFile {}
        }
        let perAccount = defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix(Self.defaultsPrefix) }
        for key in Self.defaultsKeys + perAccount { defaults.removeObject(forKey: key) }
        try marker.write(Data(String(Self.listEra).utf8))
        return true
    }

    /// The login Keychain deletes one match a call, so this repeats until none is left.
    private static func deleteItems(service: String, protected: Bool) throws {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecUseDataProtectionKeychain as String: protected]
        var status = errSecSuccess
        while status == errSecSuccess { status = SecItemDelete(query as CFDictionary) }
        guard status == errSecItemNotFound else { throw AtemIdentityError.keychain(status) }
    }
}
