import AtemClient
import Foundation

/// What a verified `task_status` hint (Atem #297, offline-tasks.md §4.4) said about one of this
/// device's own tasks. A nudge only: `work_query` stays the authority on the task.
public struct RemoteTaskHint: Equatable, Sendable {
    public let host: RemoteWorkHost
    public let taskID: String
    /// The task's state when the host signed the hint, never `outcome_unknown`.
    public let state: String
    /// Plain text, at most 256 bytes, perhaps empty.
    public let detail: String
    public let createdAt: UInt64
}

/// A task sender's hints, as the Station serves them while the app is open: each verified against
/// the list for this device, which must still hold `control`, then opened with its `enc_key`.
/// A task's later hint wins whatever order they arrive in.
@MainActor
public final class RemoteTaskHints {
    private let book = PushHintBook()
    private let device: String
    private let encKeyID: String
    private let provider: AppKeyProvider

    public init(device: String, encKeyID: String, provider: AppKeyProvider) {
        self.device = device
        self.encKeyID = encKeyID
        self.provider = provider
    }

    /// Nil for a repeat or a task's earlier hint after a later one.
    public func receive(_ json: String, log: MembershipLog, now: UInt64) throws -> RemoteTaskHint? {
        guard let member = log.member(deviceId: device), member.kind == "native", member.status == .active,
              member.roles.contains("control"), let encKey = member.encKey else { throw RemoteChannelError.notReady }
        let hint = try verifyPushHint(hintJson: json, log: log, nowMs: now, verifier: .client)
        guard case .taskStatus(let recipient, let kid, _) = hint.state(), recipient == device,
              try encKid(encKey: encKey) == kid else { throw RemoteChannelError.invalidInput }
        // Opened before the book takes it, so a hint that fails to open is tried again on its next copy.
        guard case .taskStatus(let taskID, let state, let detail) =
                try hint.open(provider: provider, encKeyId: encKeyID, deviceId: device) else {
            throw RemoteChannelError.invalidInput
        }
        book.prune(nowMs: now)
        guard try book.offer(hint: hint) == .accepted else { return nil }
        let task = try hint.task()
        return RemoteTaskHint(host: RemoteWorkHost(account: task.accountId, device: task.hostId, trust: task.hostTrustGen),
            taskID: taskID, state: state, detail: detail, createdAt: hint.createdAt())
    }
}
