import Foundation

public struct NativePairingContext: Equatable {
    public let accountGeneration: UUID
    public let account: String
    public let station: String
    public let astationID: String

    public init(accountGeneration: UUID, account: String, station: String, astationID: String) {
        self.accountGeneration = accountGeneration
        self.account = account
        self.station = station
        self.astationID = astationID
    }
}

public enum NativePairingState: Equatable {
    case idle, preparing, connecting, waitingForHost, waitingForVerification, confirmingPairing, verifying, verified
    case failed(String), cancelled

    public var active: Bool {
        switch self {
        case .preparing, .connecting, .waitingForHost, .waitingForVerification, .confirmingPairing, .verifying: return true
        default: return false
        }
    }
}

/// A pairing code as it is typed: letters and digits upper-cased, with the dash after the fourth once a fifth
/// follows, so it never needs typing and backspace never stops on it. Nothing is cut, so a long code is refused.
public enum PairingCode {
    public static func formatted(_ raw: String) -> String {
        let characters = raw.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.uppercased()
        guard characters.count > 4 else { return characters }
        return String(characters.prefix(4)) + "-" + String(characters.dropFirst(4))
    }

    /// `formatted(raw)` with the caret (a UTF-16 offset into `raw`) kept after the same letters and digits, so an
    /// edit in the middle of a code stays where it was made.
    public static func formatted(_ raw: String, caret: Int) -> (text: String, caret: Int) {
        let before = String(decoding: Array(raw.utf16.prefix(max(0, caret))), as: UTF16.self)
        let kept = before.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.count
        return (formatted(raw), kept > 4 ? kept + 1 : kept)
    }
}

@MainActor
public final class NativePairingSession {
    public struct Peer: Equatable {
        public let device: String
        public let session: String
        public let connection: String

        public init(device: String, session: String, connection: String) {
            self.device = device
            self.session = session
            self.connection = connection
        }
    }
    public private(set) var state = NativePairingState.idle { didSet { changed(state) } }
    public private(set) var code = ""
    private var captured: NativePairingContext?
    private var generation = UUID()
    private var helloID: String?
    private var route: PairingIntroductionFrame.Route?
    private var peer: Peer?
    private var identityConnection: String?
    private var socket: IdentityRelaySocket?
    private var preparation: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var introductionTimeout: Task<Void, Never>?
    private var noticeCount = 0
    private var helloCount = 0
    private let context: () -> NativePairingContext?
    private let authorize: () async throws -> Void
    private let makeSocket: (URL) -> IdentityRelaySocket
    private let changed: (NativePairingState) -> Void
    private let cancelPeer: (Peer) -> Void
    private let deadline: UInt64
    private let introductionDeadline: UInt64

    private let endpoint: (String, String) -> URL?
    private let diagnostic: (String) -> Void

    public init(context: @escaping () -> NativePairingContext?, authorize: @escaping () async throws -> Void,
         endpoint: @escaping (String, String) -> URL?, makeSocket: @escaping (URL) -> IdentityRelaySocket,
         deadline: UInt64 = 600_000_000_000,
         introductionDeadline: UInt64 = 20_000_000_000,
         changed: @escaping (NativePairingState) -> Void, cancelPeer: @escaping (Peer) -> Void = { _ in },
         diagnostic: @escaping (String) -> Void = { _ in }) {
        self.endpoint = endpoint
        self.diagnostic = diagnostic
        self.context = context; self.authorize = authorize; self.makeSocket = makeSocket
        self.deadline = deadline; self.changed = changed; self.cancelPeer = cancelPeer
        self.introductionDeadline = introductionDeadline
    }

    deinit {
        preparation?.cancel()
        timeout?.cancel()
        introductionTimeout?.cancel()
        socket?.cancel(with: .goingAway, reason: nil)
    }

    public func start(code rawCode: String) {
        let code = PairingCode.formatted(rawCode)
        if state.active && self.code == code && captured == context() { return }
        cancel()
        self.code = code
        let alphabet = Set("ABCDEFGHJKMNPQRSTUVWXYZ23456789".utf8)
        let bytes = Array(code.utf8)
        guard bytes.count == 9, bytes[4] == 45,
              bytes.enumerated().allSatisfy({ $0.offset == 4 || alphabet.contains($0.element) }) else {
            state = .failed("Enter the eight-character pairing code shown by Atem, for example ABCD-2345."); return
        }
        guard let current = context() else {
            state = .failed("Sign in to Agora.Build before pairing Atem."); return
        }
        guard let url = endpoint(current.station, code) else {
            state = .failed("Choose a valid Station before pairing."); return
        }
        captured = current
        let epoch = generation
        state = .preparing
        timeout = Task { [weak self, deadline] in
            do { try await Task.sleep(nanoseconds: deadline) } catch { return }
            guard let self, epoch == self.generation, self.state.active else { return }
            self.fail("Pairing expired. Ask Atem for a fresh code and try again.")
        }
        preparation = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.authorize()
                guard self.current(epoch) else { return }
                self.state = .connecting
                let task = self.makeSocket(url)
                self.socket = task
                task.resume()
                self.state = .waitingForHost
                self.introductionTimeout = Task { [weak self, introductionDeadline] in
                    do { try await Task.sleep(nanoseconds: introductionDeadline) } catch { return }
                    guard let self, self.current(epoch), self.helloID == nil else { return }
                    self.fail("Atem did not start token-free pairing. Upgrade Atem, check the selected Station, and ask Atem for a fresh code.")
                }
                self.receive(task, epoch: epoch)
            } catch {
                guard self.current(epoch) else { return }
                self.fail("Could not prepare pairing. \(error.localizedDescription)")
            }
        }
    }

    public func cancel() {
        let wasActive = state.active
        if let peer, wasActive { cancelPeer(peer) }
        generation = UUID()
        preparation?.cancel(); preparation = nil
        timeout?.cancel(); timeout = nil
        introductionTimeout?.cancel(); introductionTimeout = nil
        socket?.cancel(with: .goingAway, reason: nil); socket = nil
        captured = nil; helloID = nil; route = nil; peer = nil; identityConnection = nil; noticeCount = 0; helloCount = 0
        if wasActive { state = .cancelled }
    }

    public func contextChanged() {
        guard captured != nil, captured != context() else { return }
        if state.active { fail("Your account or selected Station changed. Start pairing again.") }
        else { cancel(); state = .idle }
    }

    func awaitsAuthentication(from host: String) -> Bool {
        state == .waitingForVerification && route?.matches(device: host) == true && current(generation)
    }

    /// The owner room is separate from the short-lived code room.
    func ownerRoomClosed() {
        if state.active { fail("The connection to Station closed. Start pairing again.") }
    }

    func verificationStopped(_ reason: String) {
        if state.active { fail(reason) }
    }

    public func beginAuthentication(code: String, attemptID: String, device: String, connection: String) -> Bool {
        // Record only fixed failure names; pairing codes and routing IDs stay out of diagnostics.
        guard state == .waitingForVerification else {
            diagnostic("[Pairing] Identity introduction rejected: unexpected_state")
            return false
        }
        guard self.code == code else {
            diagnostic("[Pairing] Identity introduction rejected: code_mismatch")
            return false
        }
        guard helloID == attemptID else {
            diagnostic("[Pairing] Identity introduction rejected: attempt_mismatch")
            return false
        }
        guard route?.matches(device: device) == true else {
            diagnostic("[Pairing] Identity introduction rejected: host_mismatch")
            return false
        }
        guard current(generation) else { return false }
        identityConnection = connection
        state = .confirmingPairing
        return true
    }

    public func canFinishAuthentication(code: String, attemptID: String, device: String, connection: String) -> Bool {
        state == .confirmingPairing && self.code == code && helloID == attemptID && route?.matches(device: device) == true
            && identityConnection == connection && current(generation)
    }

    public func authenticated(_ peer: Peer, code: String, attemptID: String) {
        guard canFinishAuthentication(code: code, attemptID: attemptID, device: peer.device, connection: peer.connection) else { return }
        self.peer = peer
        socket?.cancel(with: .normalClosure, reason: nil); socket = nil
        state = .verifying
    }

    public func verificationCompleted(_ peer: Peer) {
        guard state == .verifying, self.peer == peer, current(generation) else { return }
        timeout?.cancel(); timeout = nil
        state = .verified
    }

    public func verificationFailed(_ peer: Peer) {
        guard state == .verifying, self.peer == peer, current(generation) else { return }
        fail("Device verification stopped. Run 'atem pair verify' in Atem to try verification again.")
    }

    public func identityConnectionClosed(device: String, connection: String) {
        guard state == .confirmingPairing || state == .verifying,
              route?.matches(device: device) == true, identityConnection == connection, current(generation) else { return }
        fail("Atem disconnected during pairing. If pairing was saved, run 'atem pair verify'; otherwise request a fresh code.")
    }

    public func reject() { fail("Pairing was declined on this device. Start a new attempt when ready.") }

    private func current(_ epoch: UUID) -> Bool {
        guard epoch == generation, state.active else { return false }
        guard captured == context(), captured != nil else {
            fail("Your account or selected Station changed. Start pairing again."); return false
        }
        return true
    }

    private func fail(_ message: String) {
        cancel()
        state = .failed(message)
    }

    private func receive(_ task: IdentityRelaySocket, epoch: UUID) {
        task.receive { [weak self, weak task] result in
            Task { @MainActor in
                guard let self, let task, self.current(epoch), self.socket === task else { return }
                switch result {
                case .failure:
                    self.socket = nil
                    if self.helloID != nil {
                        // Atem switches from the pairing room to the identity connection.
                        return
                    }
                    self.fail("Could not reach Atem on the selected Station. Check the code and ask Atem to retry.")
                case .success(let message):
                    let bytes: Data
                    switch message {
                    case .string(let text): bytes = Data(text.utf8)
                    case .data(let data): bytes = data
                    @unknown default: self.fail("Invalid pairing response from Atem."); return
                    }
                    do {
                        switch try PairingIntroductionFrame.parse(bytes) {
                        case .relayNotice:
                            self.noticeCount += 1
                            guard self.noticeCount <= 12 else { throw PairingIntroductionFrame.Invalid.message }
                        case .error(let id, let code, let route):
                            guard self.helloID == nil || (self.helloID == id && self.route == route) else {
                                throw PairingIntroductionFrame.Invalid.message
                            }
                            if code == "unsupported_version" { throw PairingIntroductionFrame.Invalid.unsupportedVersion }
                            self.fail(code == "pairing_expired" ? "Pairing expired. Ask Atem for a fresh code."
                                : "Atem stopped pairing (\(code)). Start a new attempt.")
                            return
                        case .hello(let id, let route):
                            self.helloCount += 1
                            guard self.helloCount <= 8 else { throw PairingIntroductionFrame.Invalid.message }
                            guard self.helloID == nil || (self.helloID == id && self.route == route) else {
                                throw PairingIntroductionFrame.Invalid.message
                            }
                            guard let context = self.captured else { return }
                            let response = try route.introduction(id: id, astationID: context.astationID)
                            self.helloID = id
                            self.route = route
                            self.introductionTimeout?.cancel(); self.introductionTimeout = nil
                            task.send(.string(response)) { [weak self, weak task] error in
                                guard error != nil else { return }
                                Task { @MainActor in
                                    guard let self, let task, self.current(epoch), self.socket === task else { return }
                                    self.fail("Could not send the pairing introduction. Try a fresh code.")
                                }
                            }
                            if self.state == .waitingForHost { self.state = .waitingForVerification }
                        }
                        self.receive(task, epoch: epoch)
                    } catch PairingIntroductionFrame.Invalid.unsupportedVersion {
                        self.fail("This Atem version does not support token-free pairing. Upgrade Atem, then try again.")
                    } catch {
                        self.fail("Invalid pairing response from Atem. Upgrade Atem or try a fresh code.")
                    }
                }
            }
        }
    }
}
