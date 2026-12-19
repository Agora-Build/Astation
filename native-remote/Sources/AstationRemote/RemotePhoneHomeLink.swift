import AtemClient
import Foundation

public struct RemotePhoneUnlockRequest {
    public let host: String
    public let bootID: String
    public let previousUnlock: UInt64?
}

/// Each authenticated host gets its own connection challenge. A replacement connection
/// cancels any owner prompt that belonged to the previous one.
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
    private let policyChanged: (String) -> Void
    private let encryptionChanged: () -> Void
    private let confirm: (RemotePhoneUnlockRequest) async -> Bool
    private let changed: (String, RemotePhonePairing.StorageStatus) -> Void
    private let authenticated: (String) -> Void
    private weak var custody: RemotePhoneCustody?
    private var links: [String: Link] = [:]
    private var replicaRetry: Task<Void, Never>?
    private var approval: (id: UUID, host: String, task: Task<Void, Never>)?

    init(authority: RemotePhoneHostAuthority, context: NativePairingContext, current: @escaping () -> Bool,
        room: @escaping () -> URLSessionWebSocketTask?,
        policyChanged: @escaping (String) -> Void = { _ in }, encryptionChanged: @escaping () -> Void = {}, confirm: @escaping (RemotePhoneUnlockRequest) async -> Bool,
        changed: @escaping (String, RemotePhonePairing.StorageStatus) -> Void,
        authenticated: @escaping (String) -> Void = { _ in }, custody: RemotePhoneCustody? = nil) {
        self.authority = authority
        self.custody = custody
        self.context = context
        self.current = current
        self.room = room
        self.policyChanged = policyChanged
        self.encryptionChanged = encryptionChanged
        self.confirm = confirm
        self.changed = changed
        self.authenticated = authenticated
    }

    func close() {
        for (host, link) in links { custody?.linkLost(host: host, link: link.id.uuidString) }
        links.removeAll()
        routes.invalidate()
        replicaRetry?.cancel()
        replicaRetry = nil
        approval?.task.cancel()
        approval = nil
    }

    private func remove(_ host: String) {
        if let link = links.removeValue(forKey: host) { custody?.linkLost(host: host, link: link.id.uuidString) }
        routes.disconnected(client: host)
        if approval?.host == host { approval?.task.cancel(); approval = nil }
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
        try await sendEncryptionState(route, link: link.id)
    }

    private struct Frame<Body: Encodable>: Encodable {
        let type: String
        let data: Body
    }

    private static func frame<T: Encodable>(_ type: String, _ data: T) throws -> Data {
        try JSONEncoder().encode(Frame(type: type, data: data))
    }

    private func sendEncryptionState(_ peer: Peer, link: UUID) async throws {
        let valid = { self.current() && self.links[peer.device]?.id == link && self.links[peer.device]?.session == peer.session }
        guard valid(), let signed = try await authority.hostState(host: peer.device, current: valid), valid() else { return }
        try await send(Self.frame("encryptionMode", ["account_state": signed]), peer)
    }

    func synchronizeEncryption() async throws {
        guard current() else { return }
        retryReplicaUntilConfirmed()
        try await station(#"{"type":"relayEncryptionGet"}"#)
        for (host, link) in links {
            guard let session = link.session else { continue }
            try await sendEncryptionState(Peer(device: host, session: session, connection: link.connection), link: link.id)
        }
    }

    // Station may lose a reply or defer a final transition while a store still has records to migrate.
    private func retryReplicaUntilConfirmed() {
        guard replicaRetry == nil else { return }
        replicaRetry = Task { [weak self] in
            var seconds = 2
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
                guard let self, current(), !Task.isCancelled else { return }
                try? await station(#"{"type":"relayEncryptionGet"}"#)
                seconds = min(seconds * 2, 30)
            }
        }
    }

    func receiveStation(_ frame: RawFields) async throws {
        guard current(), frame.values["atem_id"] == nil, frame.values["connection_id"] == nil,
              frame.values["payload"] == nil, authority.hasEncryptionOperation else { return }
        if frame.string("type") == "relayEncryptionChanged" {
            retryReplicaUntilConfirmed()
            try await station(#"{"type":"relayEncryptionGet"}"#)
        } else if frame.string("type") == "relayEncryptionState", authority.isReplicaState(frame) {
            let update = try await authority.stationUpdate(frame, current: current)
            guard current() else { return }
            if let update {
                retryReplicaUntilConfirmed()
                try await station(update)
            } else {
                replicaRetry?.cancel()
                replicaRetry = nil
            }
        }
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

    private func deny(_ reason: String, _ peer: Peer) async throws {
        let reply = try JSONSerialization.data(withJSONObject: ["type": "unlockDenied", "data": ["reason": reason, "revoked": false]])
        try await send(reply, peer)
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
    }, accepted: { [weak self] route, receipt in
        guard let self, currentRoute(route) else { return }
        do { if try authority.acceptedRoute(route, receipt) { policyChanged(route.atem) } }
        catch { room()?.cancel(with: .goingAway, reason: nil) }
    })

    func selectionChanged() {
        for (host, link) in links {
            guard let session = link.session, let selection = try? authority.stationRouteSelection(host: host),
                  let route = Self.stationRouteContext(home: context, peer: Peer(device: host, session: session,
                    connection: link.connection), link: link.id, anchor: selection.anchor, relayOnly: selection.relayOnly) else { continue }
            routes.selectionChanged(route)
        }
    }

    static func stationRouteContext(home: NativePairingContext, peer: Peer, link: UUID,
        anchor: RemoteStationRoute.Anchor, relayOnly: Bool = false) -> RemoteStationRoute.Context? {
        guard anchor.account == home.account, anchor.host == peer.device else { return nil }
        return .init(client: peer.device, connection: peer.connection, transport: link.uuidString,
            accountGeneration: home.accountGeneration, account: home.account, astation: home.astationID,
            atem: peer.device, session: peer.session, station: home.station, relayOnly: relayOnly, direct: false, anchor: anchor)
    }

    private func receiveAuthenticated(_ payload: Data, peer: NativePairingSession.Peer, link: UUID) async throws {
        let current = { self.current() && self.links[peer.device]?.id == link && self.links[peer.device]?.session == peer.session }
        let frame = try RawFields.read(payload)
        guard let type = frame.string("type"), let data = frame.values["data"] else { return }
        switch type {
        case "stationRoute":
            guard payload.count <= RemoteStationRoute.maximumBytes,
                  let selection = try? authority.stationRouteSelection(host: peer.device),
                  let route = Self.stationRouteContext(home: context, peer: peer, link: link,
                    anchor: selection.anchor, relayOnly: selection.relayOnly) else { return }
            routes.receive(payload, context: route)
        case "keyRequest":
            guard let fields = try? RawFields.read(data), let text = fields.string("public_key"),
                  let key = Data(base64Encoded: text), key.count == 32, key.base64EncodedString() == text,
                  let grant = try? await authority.keyGrant(host: peer.device, publicKey: key, current: current),
                  current() else { return }
            try await send(Self.frame("keyGrant", ["grant": grant]), peer)
        case "encryptionMigrationComplete":
            guard let fields = try? RawFields.read(data), let mode = fields.string("mode"), let kid = fields.string("kid"),
                  let bytes = fields.values["completion"], let signed = try? JSONDecoder().decode(AtemSignedWire.self, from: bytes)
            else { return }
            guard current() else { return }
            do { try authority.acceptEncryption(signed, host: peer.device, mode: mode, kid: kid) }
            catch is AtemMigrationError { return }
            catch is AtemStorageKeyError { return }
            if try await authority.finishAcceptedEncryption(current: self.current) { encryptionChanged() }
            guard self.current() else { return }
            try await synchronizeEncryption()
        case "unlockRequest":
            if let request = RemoteCustodyLink.request(data) {
                custody?.linkRequest(host: peer.device, link: link.uuidString, request)
                return
            }
            guard approval == nil else {
                try await deny("Another unlock request is being reviewed.", peer)
                return
            }
            let id = UUID()
            approval = (id, peer.device, Task { [weak self] in
                guard let self else { return }
                defer { if self.approval?.id == id { self.approval = nil } }
                do {
                    let wire = try JSONDecoder().decode(AtemUnlockRequestWire.self, from: data)
                    let grant = try await self.authority.unlock(wire, host: peer.device, current: current, confirm: self.confirm)
                    guard current(), !Task.isCancelled else { return }
                    let bytes = try JSONEncoder().encode(grant)
                    let payload = Data((#"{"type":"unlockGrant","data":"# + String(decoding: bytes, as: UTF8.self) + "}").utf8)
                    try await self.send(payload, peer)
                } catch {
                    if current(), !Task.isCancelled { try? await self.deny(error.localizedDescription, peer) }
                }
            })
        case "storageKeyRotate":
            let ack: AtemSignedWire
            do {
                let wire = try JSONDecoder().decode(AtemStorageRotateWire.self, from: data)
                ack = try await authority.rotate(wire, host: peer.device, current: current)
            } catch {
                guard current() else { return }
                var detail = ["reason": error.localizedDescription]
                detail["pending_kid"] = (error as? AtemStorageKeyError)?.pendingKid
                let response = try JSONSerialization.data(withJSONObject: ["type": "storageKeyRejected", "data": detail])
                try await send(response, peer)
                changed(peer.device, .refused(error.localizedDescription))
                return
            }
            guard current() else { return }
            let body = try JSONEncoder().encode(["ack": ack])
            let response = Data((#"{"type":"storageKeyAck","data":"# + String(decoding: body, as: UTF8.self) + "}").utf8)
            try await send(response, peer)
            if current() { changed(peer.device, .saved) }
        case "storageKeyConfirm", "storageKeyAbandon":
            let abandoning = type == "storageKeyAbandon"
            guard let body = try? RawFields.read(data), let value = body.values[abandoning ? "abandon" : "confirm"],
                  let signed = try? JSONDecoder().decode(AtemSignedWire.self, from: value) else { return }
            // A settlement has no reply. Discard a stale or invalid one on this host's link.
            if (try? await authority.settle(signed, host: peer.device, abandoning: abandoning, current: current)) == true, current() {
                changed(peer.device, abandoning ? .abandoned : .confirmed)
            }
        default: return
        }
    }
}
