import AtemClient
import Foundation

/// What a verified `astation_message` hint (Atem messages.md §4.3) said: an agent's message to the
/// people in Astation. A nudge only: the activity list and `message_query` stay the authority.
/// The Station serves a hint until it is stale, so the same message comes again after a relaunch or a new
/// custody session: whoever shows it keeps one per `messageID`.
public struct RemoteAstationMessage: Equatable, Sendable {
    public let host: RemoteWorkHost
    public let messageID: String
    /// The sending session; nil from the owner's terminal.
    public let fromSession: String?
    /// The start of the message's text: at most 256 bytes, perhaps empty.
    public let text: String
    public let createdAt: UInt64
}

/// A manager's message hints, as the Station serves them while the app is open: each verified against
/// the list for this device, which must still hold `manage`, then opened with its `enc_key`.
/// A message has one hint: nothing follows or replaces it.
@MainActor
public final class RemoteAstationMessages {
    private let book = PushHintBook()
    private let device: String
    private let encKeyID: String
    private let provider: AppKeyProvider

    public init(device: String, encKeyID: String, provider: AppKeyProvider) {
        self.device = device
        self.encKeyID = encKeyID
        self.provider = provider
    }

    /// Nil for a repeat.
    public func receive(_ json: String, log: MembershipLog, now: UInt64) throws -> RemoteAstationMessage? {
        guard let member = log.member(deviceId: device), member.kind == "native", member.status == .active,
              member.roles.contains("manage"), let encKey = member.encKey else { throw RemoteChannelError.notReady }
        let hint = try verifyAstationMessageHint(hintJson: json, log: log, nowMs: now, verifier: .client)
        guard hint.deviceId() == device, try encKid(encKey: encKey) == hint.encKid() else {
            throw RemoteChannelError.invalidInput
        }
        // Opened before the book takes it, so a hint that fails to open is tried again on its next copy.
        let message = try hint.open(provider: provider, encKeyId: encKeyID, deviceId: device)
        book.prune(nowMs: now)
        guard try book.offerAstationMessage(hint: hint) == .accepted else { return nil }
        let about = hint.hint()
        return RemoteAstationMessage(host: RemoteWorkHost(account: about.accountId, device: about.hostId, trust: about.hostTrustGen),
            messageID: message.messageId, fromSession: message.fromSession, text: message.text, createdAt: hint.createdAt())
    }
}
