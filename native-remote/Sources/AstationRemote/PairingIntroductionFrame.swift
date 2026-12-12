import AtemClient
import Foundation

/// The short-code room introduces a route. Its frames never establish device trust.
enum PairingIntroductionFrame: Equatable {
    struct Route: Equatable {
        let device: String
        let connection: String

        func matches(device: String) -> Bool { self.device.utf8.elementsEqual(device.utf8) }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.matches(device: rhs.device) && lhs.connection == rhs.connection
        }

        func introduction(id: String, astationID: String) throws -> String {
            guard id.utf8.count == 36, UUID(uuidString: id) != nil, RemoteRecoveryKit.validID(astationID)
            else { throw Invalid.message }
            let payload: [String: Any] = ["type": "pairing", "data": ["v": 1, "op": "introduction",
                "id": id, "astation_id": astationID]]
            let bytes = try JSONSerialization.data(withJSONObject: ["atem_id": device, "connection_id": connection,
                "payload": payload])
            return try canonicalJson(json: String(decoding: bytes, as: UTF8.self))
        }
    }

    case hello(String, Route)
    case error(String, String, Route)
    case relayNotice

    enum Invalid: Error { case message, unsupportedVersion }
    private static let errors = ["unsupported_version", "invalid_request", "not_signed_in", "pairing_cancelled", "pairing_expired"]

    static func parse(_ bytes: Data) throws -> Self {
        guard bytes.count <= 4096, let raw = String(data: bytes, encoding: .utf8) else { throw Invalid.message }
        _ = try canonicalJson(json: raw)
        let wrapper = try RawFields.read(bytes)
        if let type = wrapper.string("type"), ["relayAuthChallenge", "relayAuthResult"].contains(type) { return .relayNotice }
        guard let device = wrapper.string("atem_id"), (1...255).contains(device.utf8.count),
              device.rangeOfCharacter(from: .controlCharacters) == nil, let connection = wrapper.string("connection_id"),
              connection.utf8.count <= 64, UUID(uuidString: connection) != nil else { throw Invalid.message }
        if let event = wrapper.string("relay_event"), ["connected", "disconnected"].contains(event) {
            guard Set(wrapper.values.keys) == ["atem_id", "connection_id", "relay_event"] else { throw Invalid.message }
            return .relayNotice
        }
        guard Set(wrapper.values.keys) == ["atem_id", "connection_id", "payload"], let payload = wrapper.values["payload"]
        else { throw Invalid.message }
        let envelope = try RawFields.read(payload)
        guard envelope.string("type") == "pairing" else { throw Invalid.unsupportedVersion }
        guard Set(envelope.values.keys) == ["type", "data"], let data = envelope.values["data"] else { throw Invalid.message }
        let fields = try RawFields.read(data)
        guard let id = fields.string("id"), id.utf8.count == 36, UUID(uuidString: id) != nil else { throw Invalid.message }
        guard fields.values["v"] == Data("1".utf8) else { throw Invalid.unsupportedVersion }
        let route = Route(device: device, connection: connection)
        switch fields.string("op") {
        case "hello":
            guard Set(fields.values.keys) == ["v", "op", "id"] else { throw Invalid.message }
            return .hello(id, route)
        case "error":
            guard Set(fields.values.keys) == ["v", "op", "id", "code"],
                  let code = fields.string("code"), errors.contains(code) else { throw Invalid.message }
            return .error(id, code, route)
        default: throw Invalid.unsupportedVersion
        }
    }
}
