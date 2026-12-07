import Foundation
import Security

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

    private let context: NativePairingContext
    private let transport: RemoteRecoveryHTTP
    private let register: () async throws -> URLSessionWebSocketTask
    private let current: () -> Bool
    private let observe: (NativePairingState) -> Void
    private let review: (Request) -> Void
    private var owner: URLSessionWebSocketTask?
    private var reader: Task<Void, Never>?
    private var challengedConnection: String?
    private var challenge: String?
    public private(set) var request: Request?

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
                self.introduction.ownerRoomClosed()
            }
        }
    }, endpoint: { [transport] base, code in
        base == transport.controlStationOrigin ? transport.managerRoomURL(code: code) : nil
    }, makeSocket: transport.pairingRoomSocket, changed: { [weak self] state in
        guard let self else { return }
        if !state.active { self.closeOwner() }
        self.observe(state)
    })

    init(context: NativePairingContext, transport: RemoteRecoveryHTTP,
        register: @escaping () async throws -> URLSessionWebSocketTask, current: @escaping () -> Bool,
        observe: @escaping (NativePairingState) -> Void, review: @escaping (Request) -> Void) {
        self.context = context
        self.transport = transport
        self.register = register
        self.current = current
        self.observe = observe
        self.review = review
    }

    deinit {
        reader?.cancel()
        owner?.cancel(with: .goingAway, reason: nil)
    }

    func start(code: String) { introduction.start(code: code) }
    public func cancel() { introduction.cancel(); closeOwner() }

    private func closeOwner() {
        reader?.cancel()
        reader = nil
        owner?.cancel(with: .goingAway, reason: nil)
        owner = nil
        challengedConnection = nil
        challenge = nil
        request = nil
    }

    private func receive(_ text: String, socket: URLSessionWebSocketTask) async throws {
        let bytes = Data(text.utf8)
        guard bytes.count <= 262_144 else { throw RemoteRecoveryTransportError.invalidResponse }
        let frame = try RawFields.read(bytes)
        guard let host = frame.string("atem_id"), let connection = frame.string("connection_id"),
              connection.utf8.count == 36, UUID(uuidString: connection) != nil else { return }
        let fields = Set(frame.values.keys)
        if let pending = request, pending.host.utf8.elementsEqual(host.utf8) {
            if fields == ["atem_id", "connection_id", "relay_event"],
               (connection == pending.connection && frame.string("relay_event") == "disconnected") ||
               (connection != pending.connection && frame.string("relay_event") == "connected") {
                introduction.identityConnectionClosed(device: pending.host, connection: pending.connection)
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
        let payload = try JSONSerialization.data(withJSONObject: ["type": "statusUpdate", "data": [
            "status": "auth_required", "data": ["challenge": challenge, "protocol": "2", "transport": "relay",
                "astation_id": context.astationID, "hostname": "unknown"]]])
        let wrapped = try RemoteRelayEnvelope.wrap(payload, host: host, connection: connection)
        try await socket.send(.string(String(decoding: wrapped, as: UTF8.self)))
    }
}
