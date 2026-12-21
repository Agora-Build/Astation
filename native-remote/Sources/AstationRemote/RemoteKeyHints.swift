import AtemClient
import Foundation

/// Verified `key_needed` hints for this custodian (session-v1 R9.9, K rotation v2), deduplicated by the core's book.
/// An open one says which kid the host needs and what for; answer it on a channel with `key_get`, then `key_put`.
/// A need's resolved hint dominates its opens whatever order they arrive in.
@MainActor
public final class RemoteKeyHints {
    public enum Event: Equatable, Sendable {
        case open(KeyNeedRef, kid: String, need: KeyNeedKind, expiresAt: UInt64)
        /// The need ended: `applied` (what it asked for arrived) or `ended`.
        case resolved(KeyNeedRef, KeyReason)
    }

    /// A verified open hint for this device whose sealed part didn't open; the next copy tries again.
    public struct OpenFailed: Error {
        public let need: KeyNeedRef
        public let underlying: Error
    }

    private let book = PushHintBook()
    private let device: String
    private let encKeyID: String
    private let provider: AppKeyProvider
    /// Accepted opens whose sealed part didn't open yet, by `need_id`, until the hint expires.
    private var unopened: [String: UInt64] = [:]

    public init(device: String, encKeyID: String, provider: AppKeyProvider) {
        self.device = device
        self.encKeyID = encKeyID
        self.provider = provider
    }

    /// Nil for a repeat, an open after its resolved hint, or an open for another device.
    public func receive(_ json: String, log: MembershipLog, now: UInt64) throws -> Event? {
        let hint = try verifyKeyHint(hintJson: json, log: log, nowMs: now, verifier: .client)
        book.prune(nowMs: now)
        unopened = unopened.filter { $0.value + 300_000 > now }
        let offer = try book.offerKey(hint: hint)
        let need = hint.need()
        switch hint.state() {
        case .open(let recipient, _, _):
            guard recipient == device,
                  offer == .accepted || (offer == .idempotent && unopened[need.needId] != nil) else { return nil }
            let plain: KeyPlainInfo
            do { plain = try hint.open(provider: provider, encKeyId: encKeyID, deviceId: device) }
            catch {
                unopened[need.needId] = hint.expiresAt()
                throw OpenFailed(need: need, underlying: error)
            }
            unopened[need.needId] = nil
            return .open(need, kid: plain.kid, need: plain.need, expiresAt: hint.expiresAt())
        case .resolved(let reason, _):
            unopened[need.needId] = nil
            guard offer == .accepted else { return nil }
            return .resolved(need, reason)
        }
    }

    public func isResolved(_ need: KeyNeedRef) -> Bool {
        (try? book.isKeyResolved(need: need)) == true
    }
}
