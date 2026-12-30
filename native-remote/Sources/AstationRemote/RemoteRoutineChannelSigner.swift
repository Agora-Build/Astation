import AtemClient
import Foundation

public enum RemoteOwnerAuthenticationError: String, Error, Equatable {
    case notForeground
    case staleContext
    case cancelled
    case invalidated
    case denied
    case expired
}

public enum RemoteOwnerAuthenticationStage: Equatable {
    case beforeConfirmation
    case afterConfirmation
}

/// One owner confirmation shared by routine channel signers, and those that need it at the same time wait for the same
/// prompt. It counts for five minutes on the Mac. On a phone it counts while the app is in front and for 15 minutes after
/// it left, also when the phone was locked meanwhile. Ending it also fences a prompt still in flight.
@MainActor
public final class RemoteRoutineConfirmation {
    fileprivate var confirmedAt: UInt64?
    fileprivate var generation = UUID()
    fileprivate var pending: (id: UUID, task: Task<UInt64?, Never>)?
    fileprivate let onPhone: Bool
    private var leftAt: UInt64?

    public nonisolated init(onPhone: Bool = false) { self.onPhone = onPhone }

    fileprivate func counts(at time: UInt64) -> Bool {
        guard let confirmedAt, time >= confirmedAt else { return false }
        guard onPhone else { return time - confirmedAt < 300_000 }
        return leftAt.map { time >= $0 && time - $0 < 900_000 } ?? true
    }

    /// The phone's app left the front.
    public func left(at time: UInt64 = RemoteVerifierSigningGate.evidenceTimeMilliseconds()) { leftAt = leftAt ?? time }

    public func cameBack(at time: UInt64 = RemoteVerifierSigningGate.evidenceTimeMilliseconds()) {
        if !counts(at: time) { confirmedAt = nil }
        leftAt = nil
    }

    public func end() {
        generation = UUID()
        confirmedAt = nil
        pending?.task.cancel()
        pending = nil
    }
}

/// R9.6 owner-confirmation reuse applies only to channel transcript signatures.
@MainActor
public final class RemoteRoutineChannelSigner {
    private let keyID: String
    private let now: () -> UInt64
    private let active: () -> Bool
    private let waitForForeground: (RemoteOwnerAuthenticationStage) async throws -> Void
    private let confirm: () async -> Bool
    private let primitive: (SignRequest) throws -> Data
    private let shared: RemoteRoutineConfirmation
    private var confirmedAt: UInt64? {
        get { shared.confirmedAt }
        set { shared.confirmedAt = newValue }
    }
    private var generation: UUID { shared.generation }

    public init(keyID: String, now: @escaping () -> UInt64, active: @escaping () -> Bool,
        waitForForeground: @escaping (RemoteOwnerAuthenticationStage) async throws -> Void = { _ in },
        confirmation: RemoteRoutineConfirmation = RemoteRoutineConfirmation(),
        confirm: @escaping () async -> Bool, sign: @escaping (SignRequest) throws -> Data) {
        self.keyID = keyID
        self.now = now
        self.active = active
        self.waitForForeground = waitForForeground
        shared = confirmation
        self.confirm = confirm
        primitive = sign
    }

    public nonisolated static func validate(_ request: SignRequest, keyID: String) throws {
        guard request.keyId == keyID, request.purpose == .channel, !request.freshConfirmation,
              request.bodyJson == nil, request.label == "atem-ch1-client-sig-v1",
              request.input.count >= 32,
              request.input == signingInput(label: .channelClient, payload: Data(request.input.suffix(32))) else {
            throw RemoteChannelError.invalidInput
        }
    }

    /// `quietly`: only under a confirmation that is still live, never asking the owner (a key need is silent).
    public func sign(_ request: SignRequest, isCurrent: () -> Bool, quietly: Bool = false) async throws -> Data {
        try Self.validate(request, keyID: keyID)
        try await prepare(isCurrent: isCurrent, quietly: quietly)
        let time = now()
        try checkContext(isCurrent)
        guard shared.counts(at: time) else { throw RemoteOwnerAuthenticationError.expired }
        do { return try primitive(request) }
        catch { invalidate(); throw error }
    }

    /// The handshake of a channel that carries an unlock and nothing else, with the owner not asked. Only
    /// `RemoteRelayClient.connectForUnlock` calls it. The owner's confirmation plays no part in it.
    func signForUnlock(_ request: SignRequest, isCurrent: () -> Bool) throws -> Data {
        try Self.validate(request, keyID: keyID)
        try checkForUnlock(isCurrent)
        return try primitive(request)
    }

    func checkForUnlock(_ isCurrent: () -> Bool) throws {
        guard active() else { throw RemoteOwnerAuthenticationError.notForeground }
        guard isCurrent() else { throw RemoteOwnerAuthenticationError.staleContext }
        guard !Task.isCancelled else { throw RemoteOwnerAuthenticationError.cancelled }
    }

    /// Prepare owner presence before starting a time-bounded network handshake.
    /// This grants no signing authority beyond routine, validated channel transcripts.
    public func prepare(isCurrent: () -> Bool, quietly: Bool = false) async throws {
        var context = generation
        if quietly { try checkContext(isCurrent) }
        else { try await requireForeground(context: context, isCurrent: isCurrent, stage: .beforeConfirmation) }
        let time = now()
        if let confirmedAt, time < confirmedAt { invalidate() }
        context = generation
        if !shared.counts(at: time) {
            if quietly { throw RemoteOwnerAuthenticationError.expired }
            let confirmation: (id: UUID, task: Task<UInt64?, Never>)
            if let pending = shared.pending { confirmation = pending }
            else {
                confirmation = (UUID(), Task { [confirm, now] in await confirm() ? now() : nil })
                shared.pending = confirmation
            }
            let acceptedAt = await confirmation.task.value
            defer { if shared.pending?.id == confirmation.id { shared.pending = nil } }
            guard generation == context else { throw RemoteOwnerAuthenticationError.invalidated }
            guard let acceptedAt else { throw RemoteOwnerAuthenticationError.denied }
            try await requireForeground(context: context, isCurrent: isCurrent, stage: .afterConfirmation)
            confirmedAt = max(confirmedAt ?? acceptedAt, acceptedAt)
        }
        let signingTime = now()
        guard generation == context else { throw RemoteOwnerAuthenticationError.invalidated }
        try checkContext(isCurrent)
        guard shared.counts(at: signingTime) else { throw RemoteOwnerAuthenticationError.expired }
    }

    private func requireForeground(context: UUID, isCurrent: () -> Bool, stage: RemoteOwnerAuthenticationStage) async throws {
        guard generation == context else { throw RemoteOwnerAuthenticationError.invalidated }
        guard isCurrent() else { throw RemoteOwnerAuthenticationError.staleContext }
        guard !Task.isCancelled else { throw RemoteOwnerAuthenticationError.cancelled }
        if !active() {
            clearReuse()
            try await waitForForeground(stage)
        }
        guard generation == context else { throw RemoteOwnerAuthenticationError.invalidated }
        try checkContext(isCurrent)
    }

    private func checkContext(_ isCurrent: () -> Bool) throws {
        guard active() else { clearReuse(); throw RemoteOwnerAuthenticationError.notForeground }
        guard isCurrent() else { throw RemoteOwnerAuthenticationError.staleContext }
        guard !Task.isCancelled else { throw RemoteOwnerAuthenticationError.cancelled }
    }

    /// System authentication can temporarily take focus. Retain its in-flight
    /// result, but never cache or use it until the app is foreground again.
    public func clearReuse() {
        if !shared.onPhone { confirmedAt = nil }
    }

    /// Ends the shared confirmation, for every signer holding it.
    public func invalidate() { shared.end() }
}
