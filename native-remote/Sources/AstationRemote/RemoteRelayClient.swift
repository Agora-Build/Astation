import AtemClient
import Foundation

public struct RemoteRelayHandshakeError: LocalizedError {
    public let statusCode: Int
    public var errorDescription: String? { "Station declined the connection (HTTP \(statusCode))." }
}

/// A native/mobile/service controller's own outbound connection. No running Mac or pairing-room owner is used.
@MainActor
public final class RemoteRelayClient {
    private let socket: URLSessionWebSocketTask
    private let hostID: String
    private let generation = UUID()
    private var router: RemoteChannelRouter!
    private var queue: RemoteSocketQueue!
    private var channel: RemoteAgentChannel?
    private var reader: Task<Void, Never>?
    private var connected = false
    private var started = false
    private let observe: (RemoteAgentChannel.Event) -> Void
    private var operationReply: ((RemoteAgentChannel.Event) -> Void)?
    public var sessions: [SessionInfo] { channel?.sessions ?? [] }

    public init(relayURL: URL, genesis: String, hostID: String, accessToken: String,
                session: URLSession = .shared, observe: @escaping (RemoteAgentChannel.Event) -> Void) throws {
        guard var url = URLComponents(url: relayURL, resolvingAgainstBaseURL: false),
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              ["https", "wss"].contains(url.scheme) || (["http", "ws"].contains(url.scheme) && ["127.0.0.1", "localhost", "::1"].contains(url.host)),
              genesis.utf8.count == 64, genesis.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              !hostID.isEmpty, hostID.utf8.count <= 128, !accessToken.isEmpty,
              !accessToken.contains("\r"), !accessToken.contains("\n") else { throw RemoteChannelError.invalidInput }
        url.scheme = ["https", "wss"].contains(url.scheme) ? "wss" : "ws"
        url.path = "/api/remote/v1/channels"
        url.queryItems = [URLQueryItem(name: "genesis", value: genesis), URLQueryItem(name: "host", value: hostID)]
        guard let endpoint = url.url else { throw RemoteChannelError.invalidInput }
        var request = URLRequest(url: endpoint)
        request.setValue("Bearer " + accessToken, forHTTPHeaderField: "Authorization")
        socket = session.webSocketTask(with: request)
        self.hostID = hostID
        socket.maximumMessageSize = RemoteChannelEnvelope.maximumBytes
        self.observe = observe
        queue = RemoteSocketQueue(write: { [weak self] frame, completion in
            guard let self, self.connected, let text = String(data: frame, encoding: .utf8) else {
                completion(RemoteChannelError.staleLink); return
            }
            self.socket.send(.string(text)) { completion($0) }
        }, failed: { [weak self] _ in self?.disconnect() })
        router = RemoteChannelRouter(generation: generation, transport: .relay) { [weak self] frame in
            guard let self, self.connected else { throw RemoteChannelError.staleLink }
            try self.queue.enqueue(frame)
        }
    }

    public func connect(identity: ClientIdentity, log: MembershipLog,
                        sign: @escaping (SignRequest) async throws -> Data) throws {
        guard !started else { throw RemoteChannelError.alreadyStarted }
        started = true
        connected = true
        socket.resume()
        do {
            channel = try router.open(hostID: hostID, identity: identity, log: log, sign: sign,
                observe: { [weak self] event in
                    guard let self else { return }
                    self.operationReply?(event)
                    if case .closed = event,
                       let response = self.socket.response as? HTTPURLResponse, response.statusCode != 101 {
                        self.observe(.closed(RemoteRelayHandshakeError(statusCode: response.statusCode)))
                    } else {
                        self.observe(event)
                    }
                })
        } catch { disconnect(); throw error }
        reader = Task { [weak self, socket] in
            while !Task.isCancelled {
                do {
                    let message = try await socket.receive()
                    guard let self, self.connected, !Task.isCancelled else { return }
                    let bytes: Data
                    switch message {
                    case .string(let text): bytes = Data(text.utf8)
                    case .data(let data): bytes = data
                    @unknown default: throw RemoteChannelError.invalidInput
                    }
                    self.router.receive(bytes, generation: self.generation)
                    if self.channel?.phase == .closed { self.disconnect(); return }
                } catch { self?.disconnect(); return }
            }
        }
    }

    @discardableResult public func perform(_ operation: RemoteAgentOperation) throws -> String {
        guard connected, let channel else { throw RemoteChannelError.notReady }
        return try channel.perform(operation)
    }

    /// Unlock custody's `unlock_get` and `unlock_answer`, to a host whose welcome lists `host.unlock`.
    public func sendUnlock(_ operation: RemoteAgentOperation) -> String? {
        guard connected, let channel, channel.phase == .ready, channel.advertises("host.unlock") == true else { return nil }
        switch operation {
        case .unlockGet, .unlockAnswer: return try? channel.perform(operation)
        default: return nil
        }
    }

    func hostVerifierInventory(member: String, log: MembershipLog, requiredControlFeatures: Set<String> = []) -> VerifierInventory? {
        guard connected else { return nil }
        return channel?.hostVerifierInventory(hostID: hostID, member: member, log: log, requiredControlFeatures: requiredControlFeatures)
    }

    func hasAuthenticatedWelcome(member: String, log: MembershipLog) -> Bool {
        connected && channel?.authenticatedWelcome(hostID: hostID, member: member, log: log) != nil
    }

    func messagingSetting() async throws -> String {
        guard let reports = channel?.advertises("host.senders.status"), let sends = channel?.advertises("host.senders") else {
            throw RemoteChannelError.staleLink
        }
        guard reports else { return sends ? "advertised" : "unavailable" }
        let setting: String = try await queryMessaging(send: { try perform(.hostSendersStatus) }) { id, event in
            guard case .hostSendersStatus(let reply, let state) = event, reply == id else { return nil }
            guard ["enabled", "paused", "disabled"].contains(state) else { throw RemotePhoneMessagingError.unavailable }
            return state
        }
        guard channel?.advertises("host.senders.status") == true else { throw RemoteChannelError.staleLink }
        return setting
    }

    func requireMessagingEnabled() async throws {
        guard channel?.advertises("host.senders") == true, try await messagingSetting() == "enabled" else {
            throw RemotePhoneMessagingError.unavailable
        }
    }

    func messagingKey(rotationID: String? = nil) async throws -> RemotePairingHostKey {
        if rotationID == nil { try await requireMessagingEnabled() }
        let id = UUID().uuidString.lowercased()
        return try await queryMessaging(send: {
            if let rotationID { return try perform(.newHostMessagingKey(requestID: rotationID)) }
            try perform(.message(#"{"type":"session","data":{"v":1,"op":"host_enc_key_get","id":"\#(id)"}}"#))
            return id
        }) { request, event in
            guard case .family("session", "host_enc_key", let json) = event,
                  let root = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
                  (root["data"] as? [String: Any])?["re"] as? String == request else { return nil }
            return try RemotePairingHostKey(sessionReply: json, requestID: request, rotationID: rotationID)
        }
    }

    private func queryMessaging<T: Sendable>(send: () throws -> String,
        read: @escaping (String, ClientEvent) throws -> T?) async throws -> T {
        try Task.checkCancellation()
        guard connected, operationReply == nil else { throw RemoteChannelError.notReady }
        let id = try send()
        let (answers, reply) = AsyncThrowingStream<T, Error>.makeStream(bufferingPolicy: .bufferingOldest(1))
        operationReply = { event in
            switch event {
            case .closed, .update(.fenced):
                reply.finish(throwing: RemoteChannelError.staleLink)
            case let .update(update):
                if case .error(_, let re, _, _) = update, re == id { reply.finish(throwing: RemotePhoneMessagingError.unavailable); return }
                do { if let value = try read(id, update) { reply.yield(value); reply.finish() } }
                catch { reply.finish(throwing: error) }
            default: break
            }
        }
        let timeout = Task {
            try await Task.sleep(for: .seconds(30))
            reply.finish(throwing: RemoteChannelError.deadlineExceeded)
        }
        defer { operationReply = nil; timeout.cancel(); reply.finish() }
        for try await value in answers { try Task.checkCancellation(); return value }
        try Task.checkCancellation()
        throw RemoteChannelError.staleLink
    }

    func applyHostPolicy(head: LogHead, decision: UUID, journal: RemoteHostPolicySession.Journal,
        current: @escaping () -> Bool) async {
        func applicable() -> Bool {
            guard current(), !Task.isCancelled, connected, channel?.supportsHostPolicy(at: head) == true,
                  let review = try? journal.load() else { return false }
            return review.id == decision && review.verifiedPin
        }
        guard operationReply == nil, applicable() else { return }
        let policy = RemoteHostPolicySession(head: head, journal: journal) { operation in
            guard applicable() else { throw RemoteChannelError.staleLink }
            return try self.perform(operation)
        }
        let (completion, done) = AsyncStream<Void>.makeStream()
        var finished = false
        func finish() { finished = true; done.finish() }
        operationReply = { event in
            guard !finished, applicable() else { finish(); return }
            switch event {
            case .closed, .update(.fenced): finish()
            case .update(.membershipHead(_, let next, _)) where next != head: finish()
            case .update(let reply):
                do { _ = try policy.receive(reply) } catch { finish() }
                if !policy.awaitingReply { finish() }
            default: break
            }
        }
        defer { operationReply = nil; done.finish() }
        policy.read()
        guard policy.awaitingReply else { return }
        let timeout = Task { try await Task.sleep(for: .seconds(30)); finish() }
        defer { timeout.cancel() }
        for await _ in completion {}
    }

    public func disconnect() {
        guard connected else { return }
        connected = false
        reader?.cancel(); reader = nil
        queue.disconnect()
        router.linkLost()
        channel = nil
        socket.cancel(with: .goingAway, reason: nil)
    }

    deinit { reader?.cancel(); socket.cancel(with: .goingAway, reason: nil) }
}

enum RemotePhoneMessagingError: LocalizedError {
    case unavailable
    var errorDescription: String? { "Check that the selected Atem is online and has host messaging enabled." }
}
