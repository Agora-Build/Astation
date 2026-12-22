import AtemClient
import Foundation

/// Each authenticated host gets its own connection challenge. A replacement connection
/// ends the unlock requests that arrived on the previous one.
@MainActor
final class RemotePhoneHomeLink {
    typealias Peer = NativePairingSession.Peer

    private struct Link {
        let id = UUID()
        let connection: String
        var challenge: String?
        var session: String?
    }

    private let authority: RemotePhoneHostAuthority
    private let context: NativePairingContext
    private let current: () -> Bool
    private let room: () -> URLSessionWebSocketTask?
    private let authenticated: (String) -> Void
    private weak var custody: RemotePhoneCustody?
    private var links: [String: Link] = [:]

    init(authority: RemotePhoneHostAuthority, context: NativePairingContext, current: @escaping () -> Bool,
        room: @escaping () -> URLSessionWebSocketTask?,
        authenticated: @escaping (String) -> Void = { _ in }, custody: RemotePhoneCustody? = nil) {
        self.authority = authority
        self.custody = custody
        self.context = context
        self.current = current
        self.room = room
        self.authenticated = authenticated
    }

    func close() {
        for (host, link) in links { custody?.linkLost(host: host, link: link.id.uuidString) }
        links.removeAll()
        routes.invalidate()
    }

    private func remove(_ host: String) {
        if let link = links.removeValue(forKey: host) { custody?.linkLost(host: host, link: link.id.uuidString) }
        routes.disconnected(client: host)
    }

    func adopt(_ peer: Peer) {
        remove(peer.device)
        let link = Link(connection: peer.connection, session: peer.session)
        links[peer.device] = link
        custody?.linkUp(host: peer.device, link: link.id.uuidString)
    }

    /// Sends a custodian's answer on the authenticated link `link`; false once it is gone.
    func sendCustody(link: String, unlockID: String, body: UnlockAnswerBody) -> Bool {
        guard current(), let (host, live) = links.first(where: { $0.value.id.uuidString == link }), let session = live.session,
              let bytes = try? RemoteCustodyLink.answer(body, unlockID: unlockID) else { return false }
        let peer = Peer(device: host, session: session, connection: live.connection)
        Task { [weak self] in try? await self?.send(bytes, peer) }
        return true
    }

    func receive(_ frame: RawFields, host: String, connection: String) async throws {
        guard current(), connection.utf8.count == 36, UUID(uuidString: connection) != nil,
              try authority.hasPin(host: host) else { return }
        let fields = Set(frame.values.keys)
        if fields == ["atem_id", "connection_id", "relay_event"] {
            if frame.string("relay_event") == "connected" {
                if links[host]?.connection != connection { remove(host); links[host] = Link(connection: connection) }
                try await challenge(host: host)
            } else if frame.string("relay_event") == "disconnected", links[host]?.connection == connection {
                remove(host)
            }
            return
        }
        guard fields == ["atem_id", "connection_id", "payload"], let bytes = frame.values["payload"] else { return }
        // After registration, Station may already have delivered the connection event.
        if links[host] == nil { links[host] = Link(connection: connection) }
        guard let link = links[host], link.connection == connection else { return }
        if let session = link.session {
            try await receiveAuthenticated(bytes, peer: Peer(device: host, session: session, connection: connection), link: link.id)
            return
        }
        let envelope = try RawFields.read(bytes)
        guard envelope.string("type") == "statusUpdate", let bytes = envelope.values["data"] else { return }
        let status = try RawFields.read(bytes)
        if status.string("status") == "hello" {
            try await challenge(host: host)
            return
        }
        guard status.string("status") == "auth", let challenge = link.challenge, let data = status.values["data"] else { return }
        let auth = try RawFields.read(data)
        guard auth.string("atem_id") == host, let id = auth.string("session_id"), let proof = auth.string("proof") else { return }
        links[host]?.challenge = nil
        let route = Peer(device: host, session: id, connection: connection)
        guard try authority.authenticate(host: host, id: id, proof: proof, challenge: challenge) != nil else {
            try await send(Data(#"{"type":"statusUpdate","data":{"status":"error","data":{"message":"Session proof invalid - pairing required"}}}"#.utf8), route)
            return
        }
        links[host]?.session = id
        custody?.linkUp(host: host, link: link.id.uuidString)
        let response = try JSONSerialization.data(withJSONObject: ["type": "statusUpdate", "data": [
            "status": "authenticated", "data": ["method": "session_proof", "session_id": id, "protocol": "2"]]])
        try await send(response, route)
        authenticated(host)
    }

    private func challenge(host: String) async throws {
        guard var link = links[host], link.session == nil else { return }
        let nonce = try link.challenge ?? RemotePhoneHostAuthority.nonce().map { String(format: "%02x", $0) }.joined()
        link.challenge = nonce
        links[host] = link
        try await send(Self.challengeFrame(nonce: nonce, managerID: context.astationID),
            Peer(device: host, session: "", connection: link.connection))
    }

    static func challengeFrame(nonce: String, managerID: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["type": "statusUpdate", "data": [
            "status": "auth_required", "data": ["challenge": nonce, "protocol": "2", "transport": "relay",
                "astation_id": managerID, "hostname": "unknown"]]])
    }

    private func send(_ bytes: Data, _ peer: Peer) async throws {
        let wrapped = try RemoteRelayEnvelope.wrap(bytes, host: peer.device, connection: peer.connection)
        try await station(String(decoding: wrapped, as: UTF8.self))
    }

    private func station(_ text: String) async throws {
        guard current(), !Task.isCancelled, let socket = room() else { throw RemoteChannelError.staleLink }
        try await socket.send(.string(text))
    }

    private func currentRoute(_ route: RemoteStationRoute.Context) -> Bool {
        guard current(), let link = links[route.atem] else { return false }
        return link.id.uuidString == route.transport && link.connection == route.connection && link.session == route.session
    }

    private lazy var routes = RemoteStationRouteController(codec: .shared, current: { [weak self] in
        self?.currentRoute($0) == true
    }, token: { [weak self] route in
        try? self?.authority.session(host: route.atem, id: route.session)?.token
    }, send: { [weak self] bytes, route in
        guard let self, currentRoute(route), let socket = room(),
              let message = try? RemoteRelayEnvelope.wrap(bytes, host: route.atem, connection: route.connection) else { return }
        socket.send(.string(String(decoding: message, as: UTF8.self))) { error in
            if error != nil { socket.cancel(with: .goingAway, reason: nil) }
        }
    }, accepted: { _, _ in })

    static func stationRouteContext(home: NativePairingContext, peer: Peer, link: UUID,
        anchor: RemoteStationRoute.Anchor) -> RemoteStationRoute.Context? {
        guard anchor.account == home.account, anchor.host == peer.device else { return nil }
        return .init(client: peer.device, connection: peer.connection, transport: link.uuidString,
            accountGeneration: home.accountGeneration, account: home.account, astation: home.astationID,
            atem: peer.device, session: peer.session, station: home.station, direct: false, anchor: anchor)
    }

    private func receiveAuthenticated(_ payload: Data, peer: NativePairingSession.Peer, link: UUID) async throws {
        let frame = try RawFields.read(payload)
        guard let type = frame.string("type"), let data = frame.values["data"] else { return }
        switch type {
        case "stationRoute":
            guard payload.count <= RemoteStationRoute.maximumBytes,
                  let anchor = try? authority.stationRouteAnchor(host: peer.device),
                  let route = Self.stationRouteContext(home: context, peer: peer, link: link, anchor: anchor) else { return }
            routes.receive(payload, context: route)
        case "unlockRequest":
            // A request must name its unlock_id; one without it is dropped.
            guard let request = RemoteCustodyLink.request(data) else { return }
            custody?.linkRequest(host: peer.device, link: link.uuidString, request)
        default: return
        }
    }
}
