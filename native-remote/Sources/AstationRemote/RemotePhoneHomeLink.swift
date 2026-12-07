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
    private let managerID: String
    private let current: () -> Bool
    private let send: (Data, Peer) async throws -> Void
    private let confirm: (RemotePhoneUnlockRequest) async -> Bool
    private let changed: (String, RemotePhonePairing.StorageStatus) -> Void
    private var links: [String: Link] = [:]
    private var approval: (id: UUID, host: String, task: Task<Void, Never>)?

    init(authority: RemotePhoneHostAuthority, managerID: String, current: @escaping () -> Bool,
        send: @escaping (Data, Peer) async throws -> Void, confirm: @escaping (RemotePhoneUnlockRequest) async -> Bool,
        changed: @escaping (String, RemotePhonePairing.StorageStatus) -> Void) {
        self.authority = authority
        self.managerID = managerID
        self.current = current
        self.send = send
        self.confirm = confirm
        self.changed = changed
    }

    func close() {
        links.removeAll()
        approval?.task.cancel()
        approval = nil
    }

    private func remove(_ host: String) {
        links.removeValue(forKey: host)
        if approval?.host == host { approval?.task.cancel(); approval = nil }
    }

    func adopt(_ peer: Peer) {
        remove(peer.device)
        links[peer.device] = Link(connection: peer.connection, session: peer.session)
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
            try await storage(bytes, peer: Peer(device: host, session: session, connection: connection), link: link.id)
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
        let response = try JSONSerialization.data(withJSONObject: ["type": "statusUpdate", "data": [
            "status": "authenticated", "data": ["method": "session_proof", "session_id": id, "protocol": "2"]]])
        try await send(response, route)
    }

    private func challenge(host: String) async throws {
        guard var link = links[host], link.session == nil else { return }
        let nonce = try link.challenge ?? RemotePhoneHostAuthority.nonce().map { String(format: "%02x", $0) }.joined()
        link.challenge = nonce
        links[host] = link
        try await send(Self.challengeFrame(nonce: nonce, managerID: managerID),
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

    private func storage(_ payload: Data, peer: NativePairingSession.Peer, link: UUID) async throws {
        let current = { self.current() && self.links[peer.device]?.id == link && self.links[peer.device]?.session == peer.session }
        let frame = try RawFields.read(payload)
        guard let type = frame.string("type"), let data = frame.values["data"] else { return }
        switch type {
        case "unlockRequest":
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
