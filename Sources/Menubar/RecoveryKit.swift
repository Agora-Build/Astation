import AstationRemote
import Foundation
import LocalAuthentication
import Darwin

/// Astation ID helpers and the restricted-file writer shared by the recovery
/// and journal files. The recovery kit itself is `RemoteRecoveryKit`.
enum RecoveryKit {
    static let idPrefix = "astation-"

    /// Writes sensitive recovery material and fails closed if the resulting
    /// file cannot be restricted to the current user.
    static func save(_ text: String, to url: URL) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".astation-recovery-" + UUID().uuidString)
        let descriptor = open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(descriptor); unlink(temporary.path) }
        guard fchmod(descriptor, 0o600) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        // Restrict the temporary file before writing any recovery secret, then replace atomically.
        try Data(text.utf8).withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                offset += count
            }
        }
        guard fsync(descriptor) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var attributes = stat()
        guard fstat(descriptor, &attributes) == 0, attributes.st_mode & 0o777 == 0o600 else {
            throw CocoaError(.fileWriteNoPermission)
        }
        guard rename(temporary.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    /// `astation-4630…7279625`: enough to recognize the account, shown
    /// before the user authenticates.
    static func masked(_ id: String) -> String {
        let rest = id.hasPrefix(idPrefix) ? String(id.dropFirst(idPrefix.count)) : id
        guard rest.count > 11 else { return id }
        return "\(idPrefix)\(rest.prefix(4))…\(rest.suffix(7))"
    }
}

/// Touch ID, or the Mac's password when Touch ID isn't available or fails.
enum DeviceOwnerAuth {
    /// The LAError code name, so a cancelled prompt can be told apart from one the system dismissed.
    static func failure(_ error: Error?) -> String {
        guard let error = error as? LAError else { return error.map { "\($0)" } ?? "unknown" }
        switch error.code {
        case .userCancel: return "cancelled by the user"
        case .appCancel: return "cancelled by Astation"
        case .systemCancel: return "cancelled by the system (another app came to the front)"
        case .authenticationFailed: return "authentication failed"
        case .notInteractive: return "no prompt could be shown"
        case .passcodeNotSet: return "no Mac password is set"
        case .biometryLockout: return "Touch ID is locked out"
        default: return "LAError \(error.code.rawValue)"
        }
    }

    /// Calls `completion` on the main queue with whether the user authenticated. `logged` stands for a reason that mustn't
    /// be in the log.
    static func authenticate(reason: String, logged: String? = nil, completion: @escaping (Bool) -> Void) {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            Log.error("[OwnerAuth] Unavailable (\(logged ?? reason)): \(failure(error))")
            DispatchQueue.main.async { completion(false) }
            return
        }
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { ok, error in
            if !ok { Log.warn("[OwnerAuth] Not confirmed (\(logged ?? reason)): \(failure(error))") }
            DispatchQueue.main.async { completion(ok) }
        }
    }
}

/// One answer of the owner for everything one change signs. It counts for 25 seconds, since a signature must
/// follow its answer within 30; after that the owner is asked again.
@MainActor
final class OwnerConfirmation {
    private(set) var at: UInt64?
    private let now: () -> UInt64

    /// `at` is an answer the change was already signed under.
    init(at: UInt64? = nil, now: @escaping () -> UInt64 = { AstationRecoveryCoordinator.clock().monoMs }) {
        self.at = at
        self.now = now
    }

    /// When the owner confirmed, or nil when they didn't.
    func answer(_ ask: () async -> Bool) async -> UInt64? {
        let time = now()
        if let at, time >= at, time - at < 25_000 { return at }
        guard await ask() else { return nil }
        at = now()
        return at
    }

    /// The same, asking with Touch ID or the Mac's password under `reason`.
    func answer(reason: String) async -> UInt64? {
        await answer {
            await withCheckedContinuation { done in
                DeviceOwnerAuth.authenticate(reason: reason) { done.resume(returning: $0) }
            }
        }
    }
}
