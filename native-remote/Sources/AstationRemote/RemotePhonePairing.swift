import Foundation
import Security

public enum RemotePhonePairingError: LocalizedError {
    case encryptionStateRequired

    public var errorDescription: String? {
        "Pairing on this phone needs the current account encryption state and key."
    }
}

/// Owns the short-code introduction and its separate, account-authenticated Station room.
/// The request handed to the app is still pending local approval and safety-code verification.
@MainActor
public final class RemotePhonePairing {
    public struct Request: Equatable {
        public let host: String
        public let connection: String
        public let attempt: String
        public let name: String
    }

    public struct SafetyCode: Equatable {
        public let attempt: UUID
        public let host: String
        public let code: String
        public let includesAccountKey: Bool
    }

    public enum StorageStatus {
        case saved, confirmed, abandoned, disconnected, refused(String)
    }

    private let context: NativePairingContext
    private let transport: RemoteRecoveryHTTP
    private let authority: RemotePhoneHostAuthority
    private let register: () async throws -> URLSessionWebSocketTask
    private let current: () -> Bool
    private let observe: (NativePairingState) -> Void
    private let review: (Request) -> Void
    private let compare: (SafetyCode) -> Void
    private let storageChanged: (StorageStatus) -> Void
    private let confirmUnlock: (RemotePhoneUnlockRequest) async -> Bool
    private lazy var home = RemotePhoneHomeLink(authority: authority, managerID: context.astationID,
        current: { [weak self] in self?.current() == true && self?.owner != nil },
        send: { [weak self] data, peer in
            guard let self, let socket = self.owner else { throw RemoteChannelError.staleLink }
            try await self.send(data, peer: peer, socket: socket)
        }, station: { [weak self] text in
            guard let self, self.current(), let owner = self.owner else { throw RemoteChannelError.staleLink }
            try await owner.send(.string(text))
        }, confirm: confirmUnlock, changed: { [weak self] _, state in self?.storageChanged(state) })
    private var owner: URLSessionWebSocketTask?
    private var reader: Task<Void, Never>?
    private var challengedConnection: String?
    private var challenge: String?
    private var binding: RemotePhoneHostAuthority.Session?
    private var peer: NativePairingSession.Peer?
    private var verifiedHost: String?
    private var commit: RemotePairingCommit?
    private var keys: RemotePairingKeys?
    private var prepared: RemotePhoneHostAuthority.Review?
    private var work: Task<Void, Never>?
    private var expiry: Task<Void, Never>?
    public private(set) var request: Request?
    public private(set) var safety: SafetyCode?

    private lazy var introduction: NativePairingSession = NativePairingSession(context: { [weak self] in
        guard let self, self.current() else { return nil }
        return self.context
    }, authorize: { [weak self] in
        guard let self else { throw CancellationError() }
        let socket = try await self.register()
        guard self.current(), !Task.isCancelled else {
            socket.cancel(with: .goingAway, reason: nil)
            throw AccountLoginError.changed
        }
        self.owner = socket
        self.reader = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    let message = try await socket.receive()
                    guard let self, self.owner === socket else { return }
                    guard self.current() else { self.introduction.contextChanged(); return }
                    guard case .string(let text) = message else { throw RemoteRecoveryTransportError.invalidResponse }
                    try await self.receive(text, socket: socket)
                }
            } catch {
                guard let self, self.owner === socket else { return }
                self.ownerClosed()
            }
        }
    }, endpoint: { [transport] base, code in
        base == transport.controlStationOrigin ? transport.managerRoomURL(code: code) : nil
    }, makeSocket: transport.pairingRoomSocket, changed: { [weak self] state in
        guard let self else { return }
        if state == .verified {
            self.expiry?.cancel()
            self.expiry = nil
        } else if !state.active { self.closeOwner() }
        self.observe(state)
    })

    init(context: NativePairingContext, transport: RemoteRecoveryHTTP, authority: RemotePhoneHostAuthority,
        register: @escaping () async throws -> URLSessionWebSocketTask, current: @escaping () -> Bool,
        observe: @escaping (NativePairingState) -> Void, review: @escaping (Request) -> Void,
        compare: @escaping (SafetyCode) -> Void, storageChanged: @escaping (StorageStatus) -> Void,
        confirmUnlock: @escaping (RemotePhoneUnlockRequest) async -> Bool) {
        self.context = context
        self.transport = transport
        self.authority = authority
        self.register = register
        self.current = current
        self.observe = observe
        self.review = review
        self.compare = compare
        self.storageChanged = storageChanged
        self.confirmUnlock = confirmUnlock
    }

    deinit {
        reader?.cancel()
        work?.cancel()
        expiry?.cancel()
        owner?.cancel(with: .goingAway, reason: nil)
    }

    func start(code: String) { introduction.start(code: code) }
    public func cancel() { introduction.cancel(); closeOwner() }

    public func allow(_ candidate: Request) async throws {
        guard let socket = owner, let request, request == candidate, binding == nil, current(),
              introduction.canFinishAuthentication(code: introduction.code, attemptID: request.attempt,
                device: request.host, connection: request.connection) else { throw RemoteChannelError.staleLink }
        let session = try authority.grant(host: request.host)
        binding = session
        do {
            try await socket.send(.string(RemoteEnrollmentCoding.json(["type": "relayBind", "session_id": session.id])))
        } catch { if owner === socket { introduction.ownerRoomClosed() }; throw error }
    }

    public func confirm(_ candidate: SafetyCode, authenticate: @escaping () async -> Bool) {
        guard let prepared, safety == candidate, let socket = owner, let peer, work == nil,
              isCurrent(peer, socket) else { return }
        safety = nil
        self.prepared = nil
        work = Task { [weak self] in
            guard let self else { return }
            do {
                guard await authenticate() else { throw RemoteOwnerAuthenticationError.denied }
                guard self.isCurrent(peer, socket), !Task.isCancelled else { return }
                let certificate = try await self.authority.complete(prepared,
                    confirmedAt: RemoteSystemClock.now().monoMs, current: { self.isCurrent(peer, socket) })
                guard self.isCurrent(peer, socket) else { return }
                // Atem may send the first rotation before send()'s continuation resumes.
                self.verifiedHost = peer.device
                self.home.adopt(peer)
                try await self.send(certificate, peer: peer, socket: socket)
                guard self.isCurrent(peer, socket) else { return }
                self.introduction.verificationCompleted(peer)
                if self.authority.hasEncryptionOperation {
                    try await socket.send(.string(#"{"type":"relayEncryptionGet"}"#))
                }
            } catch { await self.abort(error, peer: peer, socket: socket) }
        }
    }

    private func isCurrent(_ expected: NativePairingSession.Peer, _ socket: URLSessionWebSocketTask) -> Bool {
        current() && owner === socket && peer == expected && introduction.state == .verifying
    }

    private func closeOwner() {
        home.close()
        work?.cancel()
        work = nil
        expiry?.cancel()
        expiry = nil
        peer = nil
        verifiedHost = nil
        commit = nil
        keys = nil
        safety = nil
        prepared = nil
        binding = nil
        reader?.cancel()
        reader = nil
        owner?.cancel(with: .goingAway, reason: nil)
        owner = nil
        challengedConnection = nil
        challenge = nil
        request = nil
    }

    private func ownerClosed() {
        if introduction.state == .verified {
            closeOwner()
            storageChanged(.disconnected)
        } else { introduction.ownerRoomClosed() }
    }

    private func receive(_ text: String, socket: URLSessionWebSocketTask) async throws {
        let bytes = Data(text.utf8)
        guard bytes.count <= 262_144 else { throw RemoteRecoveryTransportError.invalidResponse }
        let frame = try RawFields.read(bytes)
        if frame.values["atem_id"] == nil, frame.values["connection_id"] == nil {
            try await home.receiveStation(frame)
        }
        if let binding, let request, frame.values["atem_id"] == nil, frame.values["connection_id"] == nil,
           frame.string("type") == "relayAck", frame.string("for") == "relayBind" {
            guard frame.values["ok"] == Data("true".utf8) else { throw RemoteRecoveryTransportError.registrationRequired }
            guard introduction.canFinishAuthentication(code: introduction.code, attemptID: request.attempt,
                device: request.host, connection: request.connection), current() else { return }
            let peer = NativePairingSession.Peer(device: request.host, session: binding.id, connection: request.connection)
            self.peer = peer
            self.binding = nil
            introduction.authenticated(peer, code: introduction.code, attemptID: request.attempt)
            guard isCurrent(peer, socket) else { return }
            let response = try JSONSerialization.data(withJSONObject: ["type": "statusUpdate", "data": [
                "status": "auth", "data": ["status": "granted", "session_id": binding.id, "token": binding.token, "protocol": "2"]]])
            try await send(response, peer: peer, socket: socket)
            return
        }
        guard let host = frame.string("atem_id"), let connection = frame.string("connection_id"),
              connection.utf8.count == 36, UUID(uuidString: connection) != nil else { return }
        let fields = Set(frame.values.keys)
        if verifiedHost == host {
            try await home.receive(frame, host: host, connection: connection)
            return
        }
        if let pending = request, pending.host.utf8.elementsEqual(host.utf8) {
            if fields == ["atem_id", "connection_id", "relay_event"],
               (connection == pending.connection && frame.string("relay_event") == "disconnected") ||
               (connection != pending.connection && frame.string("relay_event") == "connected") {
                introduction.identityConnectionClosed(device: pending.host, connection: pending.connection)
            } else if connection == pending.connection, fields == ["atem_id", "connection_id", "payload"],
                let payload = frame.values["payload"], let peer, isCurrent(peer, socket) {
                do { try verification(payload, peer: peer, socket: socket) }
                catch { await abort(error, peer: peer, socket: socket) }
            }
            return
        }
        guard introduction.awaitsAuthentication(from: host) else { return }
        if fields == ["atem_id", "connection_id", "relay_event"] {
            switch frame.string("relay_event") {
            case "connected": try await challengeHost(host, connection: connection, socket: socket)
            case "disconnected" where challengedConnection == connection:
                challengedConnection = nil
                challenge = nil
            default: break
            }
            return
        }
        guard fields == ["atem_id", "connection_id", "payload"], let payload = frame.values["payload"] else { return }
        let envelope = try RawFields.read(payload)
        guard envelope.string("type") == "statusUpdate", let data = envelope.values["data"] else { return }
        let status = try RawFields.read(data)
        switch status.string("status") {
        case "hello":
            try await challengeHost(host, connection: connection, socket: socket)
        case "auth":
            guard challengedConnection == connection, let raw = status.values["data"] else { return }
            let auth = try RawFields.read(raw)
            guard auth.values["session_id"] == nil, let device = auth.string("atem_id"),
                  host.utf8.elementsEqual(device.utf8), let code = auth.string("pairing_code"),
                  let attempt = auth.string("pairing_attempt_id"), let label = auth.string("hostname"),
                  introduction.beginAuthentication(code: code, attemptID: attempt, device: host, connection: connection),
                  introduction.canFinishAuthentication(code: code, attemptID: attempt, device: host, connection: connection)
            else { return }
            let name = label.components(separatedBy: .controlCharacters).joined().trimmingCharacters(in: .whitespacesAndNewlines)
            let pending = Request(host: host, connection: connection, attempt: attempt,
                name: (1...255).contains(name.utf8.count) ? name : host)
            request = pending
            review(pending)
        default: break
        }
    }

    private func verification(_ bytes: Data, peer: NativePairingSession.Peer, socket: URLSessionWebSocketTask) throws {
        let frame = try RawFields.read(bytes)
        switch frame.string("type") {
        case "verifyAbort":
            introduction.verificationStopped("Atem cancelled device verification.")
        case "verifyCommit":
            guard commit == nil, work == nil, let generation = UUID(uuidString: peer.connection) else {
                throw RemoteChannelError.invalidInput
            }
            let received = try RemotePairingCommit(originalJSON: bytes, context: RemotePairingContext(
                accountID: context.account, hostID: peer.device, linkGeneration: generation))
            commit = received
            expiry = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(180)) } catch { return }
                guard let self, self.isCurrent(peer, socket) else { return }
                await self.abort(RemoteDeviceEnrollmentError.expired, peer: peer, socket: socket)
            }
            work = Task { [weak self] in
                guard let self else { return }
                do {
                    let keys = try await self.authority.keys(for: received, current: { self.isCurrent(peer, socket) })
                    guard self.isCurrent(peer, socket) else { return }
                    self.keys = keys
                    self.work = nil
                    try await self.send(keys.wireJSON(), peer: peer, socket: socket)
                } catch { await self.abort(error, peer: peer, socket: socket) }
            }
        case "verifyReveal":
            guard let commit, let keys, prepared == nil, safety == nil, work == nil else { throw RemoteChannelError.invalidInput }
            let reveal = try RemotePairingReveal(originalJSON: bytes)
            try reveal.verifyHostKey(commit: commit, keys: keys)
            self.keys = nil
            work = Task { [weak self] in
                guard let self else { return }
                do {
                    let ready = try await self.authority.prepare(commit: commit, keys: keys, reveal: reveal,
                        current: { self.isCurrent(peer, socket) })
                    guard self.isCurrent(peer, socket) else { return }
                    let safety = try SafetyCode(attempt: UUID(), host: peer.device, code: reveal.safetyCode(keys: keys),
                        includesAccountKey: ready.encryption?.grantKid != nil)
                    self.prepared = ready
                    self.safety = safety
                    self.work = nil
                    self.compare(safety)
                } catch { await self.abort(error, peer: peer, socket: socket) }
            }
        default: break
        }
    }

    private func send(_ payload: Data, peer: NativePairingSession.Peer, socket: URLSessionWebSocketTask) async throws {
        let wrapped = try RemoteRelayEnvelope.wrap(payload, host: peer.device, connection: peer.connection)
        try await socket.send(.string(String(decoding: wrapped, as: UTF8.self)))
    }

    private func abort(_ error: Error, peer: NativePairingSession.Peer, socket: URLSessionWebSocketTask) async {
        guard isCurrent(peer, socket) else { return }
        // Fence pending owner callbacks before waiting for delivery of the abort.
        self.peer = nil
        let payload = Data(#"{"type":"verifyAbort","data":{"reason":"The manager stopped device verification."}}"#.utf8)
        try? await send(payload, peer: peer, socket: socket)
        if owner === socket { introduction.verificationStopped(error.localizedDescription) }
    }

    private func challengeHost(_ host: String, connection: String, socket: URLSessionWebSocketTask) async throws {
        if challengedConnection != connection || challenge == nil {
            var random = [UInt8](repeating: 0, count: 32)
            guard SecRandomCopyBytes(kSecRandomDefault, random.count, &random) == errSecSuccess else {
                throw RemoteDeviceIdentityError.invalidIdentity
            }
            challenge = random.map { String(format: "%02x", $0) }.joined()
            challengedConnection = connection
        }
        guard let challenge else { throw RemoteDeviceIdentityError.invalidIdentity }
        let payload = try RemotePhoneHomeLink.challengeFrame(nonce: challenge, managerID: context.astationID)
        let wrapped = try RemoteRelayEnvelope.wrap(payload, host: host, connection: connection)
        try await socket.send(.string(String(decoding: wrapped, as: UTF8.self)))
    }
}
