import AstationRemote
import Foundation
import LocalAuthentication
import Darwin

/// Astation ID helpers and the restricted-file writer shared by the recovery
/// and journal files. The recovery kit itself is `RemoteRecoveryKit`.
enum RecoveryKit {
    static let idPrefix = "astation-"

    /// `astation-` followed by a UUID, the form `AstationIdentity` generates.
    static func canonicalAstationId(_ id: String) -> String? {
        guard id.lowercased().hasPrefix(idPrefix),
              let uuid = UUID(uuidString: String(id.dropFirst(idPrefix.count))) else { return nil }
        return "\(idPrefix)\(uuid.uuidString)"
    }

    static func isValidAstationId(_ id: String) -> Bool {
        canonicalAstationId(id) != nil
    }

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
    /// Calls `completion` on the main queue with whether the user authenticated.
    static func authenticate(reason: String, completion: @escaping (Bool) -> Void) {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            Log.error("[RecoveryKit] Device owner authentication unavailable: \(error?.localizedDescription ?? "unknown")")
            DispatchQueue.main.async { completion(false) }
            return
        }
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { ok, _ in
            DispatchQueue.main.async { completion(ok) }
        }
    }
}
