import AtemClient
import CryptoKit
import Foundation

/// The credential keystore's item in the phone's protected Keychain, kept as the phone's other stores are: this
/// device only, never synced. One item for an account, its device list and this device's id. `item` names another
/// kept the same way.
struct RemotePhoneCredentialKeychain: RemoteCredentialKeystoreStorage, @unchecked Sendable {
    // A Keychain item's name. The one client of a keystore uses it one operation at a time.
    private let backend: RecoveryCheckpointBackend

    @MainActor init(account: String, genesis: String, device: String, item: String = "atem-credentials-v2") throws {
        let scope = try JSONEncoder().encode([account, genesis, device])
        backend = RemoteRecoveryStore.backend(item + ":"
            + SHA256.hash(data: scope).map { String(format: "%02x", $0) }.joined())
    }

    func read() throws -> Data? { try backend.read() }

    func write(_ data: Data) throws { try backend.write(data, creating: backend.read() == nil) }
}

/// Each host's `atem-device-verified-v1` and ceremony values, kept from the pairing this phone confirmed so the
/// Station can be given them (then, or again after it lost them).
struct RemotePhoneHostCertificates {
    private let item: RemotePhoneCredentialKeychain

    @MainActor init(account: String, genesis: String, device: String) throws {
        item = try RemotePhoneCredentialKeychain(account: account, genesis: genesis, device: device,
            item: "atem-host-certificates-v1")
    }

    func keep(_ certificate: RemoteCredentialCertificate, host: String) throws {
        var kept = try kept()
        kept[host] = certificate
        try item.write(JSONEncoder().encode(kept))
    }

    /// host → certificate. An item that can't be read throws, and is left as it is.
    func kept() throws -> [String: RemoteCredentialCertificate] {
        guard let data = try item.read() else { return [:] }
        return try JSONDecoder().decode([String: RemoteCredentialCertificate].self, from: data)
    }
}

/// Signs a write's statements with the phone's device-list key: after one device check that shows the change, or
/// with none for a commit the shared core calls routine.
struct RemotePhoneCredentialSigner: RemoteCredentialSigning {
    /// The owner's device check, shown the change's summary.
    let confirm: @MainActor @Sendable (String) async -> Bool
    /// `RemoteAppleDeviceIdentity.signCredentialStatement`, as a manager of the list this phone holds now.
    let signStatement: @MainActor @Sendable (SignRequest) throws -> Data

    func sign(_ requests: [SignRequest], summary: RemoteCredentialSummary) async throws -> [Data] {
        guard await confirm(summary.text) else { throw RemoteCredentialError.cancelled }
        return try await MainActor.run { try requests.map(signStatement) }
    }

    func signRoutine(_ requests: [SignRequest]) async throws -> [Data] {
        // Only what the core marked routine goes unconfirmed.
        guard requests.allSatisfy({ $0.purpose == .credentialsRoutine }) else {
            throw RemoteCredentialError.refused("A credential change that needs your confirmation was sent without one.")
        }
        return try await MainActor.run { try requests.map(signStatement) }
    }
}

/// The phone's Credentials, Memory and Vaults pages, answered from the shared stores in the pages' own JSON.
public enum RemotePhoneCredentialPage {
    /// `scopedItems`: `{items: [...]}` of the page's `kind`. `unfinished` is true for credentials that weren't fully
    /// updated after a change to the hosts or projects, and left out otherwise: `finishCredentials` updates them.
    public static func items(_ kind: Any?, in store: some RemoteScopedStore, now: Date = Date(),
        calendar: Calendar = .current, locale: Locale = .current) async throws -> [String: Any] {
        guard let name = kind as? String, let kind = RemoteScopedItem.Kind(rawValue: name) else {
            throw RemoteChannelError.invalidInput
        }
        let items = try await store.items(kind) { when($0, now: now, calendar: calendar, locale: locale) }
        var page = ["items": try JSONSerialization.jsonObject(with: JSONEncoder().encode(items))]
        if let credentials = store as? RemoteCredentialStore, try await credentials.unfinished() { page["unfinished"] = true }
        return page
    }

    /// `saveScopedItem`: the page's `change`.
    public static func save(_ change: Any?, in store: some RemoteScopedStore) async throws {
        guard let change, JSONSerialization.isValidJSONObject(change),
              let decoded = try? JSONDecoder().decode(RemoteScopedChange.self,
                  from: JSONSerialization.data(withJSONObject: change)) else { throw RemoteChannelError.invalidInput }
        try await store.save(decoded)
    }

    /// A read or a save that didn't go through, for the Flutter bridge: the page shows the message.
    public static func failure(_ error: Error) -> (code: String, message: String) {
        switch error {
        case AccountLoginError.changed: return ("context_changed", "Open the page again.")
        // The pages offer Start Over.
        case RemoteCredentialError.takeoverRequired: return ("credentials_lost", error.localizedDescription)
        case RemoteCredentialStoreError.stale: return ("stale", "This changed on another device. Check it and try again.")
        // The owner declined the device check.
        case is CancellationError: return ("account_error", RemoteCredentialError.cancelled.localizedDescription)
        default: return ("account_error", error.localizedDescription)
        }
    }

    /// "at 21:40" today, "on Dec 24" before, as the Mac says it.
    static func when(_ date: Date, now: Date, calendar: Calendar, locale: Locale) -> String {
        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        return calendar.isDate(date, inSameDayAs: now) ? "at " + date.formatted(style.hour().minute())
            : "on " + date.formatted(style.month(.abbreviated).day())
    }
}
