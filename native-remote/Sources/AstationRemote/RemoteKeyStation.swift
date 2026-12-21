import AtemClient
import Foundation

/// What the Station did with a manager's v2 account state.
public enum RemoteKeyStateStore: Equatable, Sendable {
    case stored
    /// It keeps a stronger state from this signer (409 `account_state_superseded`).
    case superseded
    /// An `on` while it still keeps sealed fields under an older kid (409 `migration_incomplete`): no host gets the
    /// `on` yet; try again later.
    case migrationIncomplete
}

/// The Station's copy of each manager's latest `atem-account-state-v2` (K rotation v2), at
/// `/logs/{genesis}/account-states/{signer}` as `{"statement","signature"}` in standard base64. A stored state moves
/// the Station's own encryption replica. Every Station call of K rotation v2's states goes through here.
public protocol RemoteKeyStation: Sendable {
    /// Nil when the Station keeps none for `signer`. The caller verifies it against its own list.
    func keyState(genesis: String, signer: String) async throws -> KeySignedState?
    func storeKeyState(_ state: KeySignedState, genesis: String, signer: String) async throws -> RemoteKeyStateStore
}

public enum RemoteKeyStateWire {
    static let maximumField = 1024

    /// The spec's wire: exactly `statement` and `signature`, standard base64 with canonical padding.
    public static func parse(_ data: Data) throws -> KeySignedState {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == ["statement", "signature"],
              let statement = (object["statement"] as? String).flatMap(decode),
              let signature = (object["signature"] as? String).flatMap(decode) else {
            throw RemoteCustodyStationError.invalidResponse
        }
        return KeySignedState(statement: statement, signature: signature)
    }

    public static func json(_ state: KeySignedState) throws -> Data { Data(try keyStateToJson(state: state).utf8) }

    private static func decode(_ text: String) -> Data? {
        guard let bytes = Data(base64Encoded: text), (1...maximumField).contains(bytes.count),
              bytes.base64EncodedString() == text else { return nil }
        return bytes
    }
}

extension RemoteCustodyHTTP: RemoteKeyStation {
    public func keyState(genesis: String, signer: String) async throws -> KeySignedState? {
        var request = URLRequest(url: try url(genesis, ["account-states", signer]))
        request.httpMethod = "GET"
        do { return try RemoteKeyStateWire.parse(try await call(request, limit: 8192)) }
        catch RemoteCustodyStationError.refused(404, "account_state_not_found") { return nil }
    }

    public func storeKeyState(_ state: KeySignedState, genesis: String, signer: String) async throws -> RemoteKeyStateStore {
        var request = URLRequest(url: try url(genesis, ["account-states", signer]))
        request.httpMethod = "PUT"
        request.httpBody = try RemoteKeyStateWire.json(state)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        do {
            guard try RemoteKeyStateWire.parse(try await call(request, limit: 8192)) == state else {
                throw RemoteCustodyStationError.invalidResponse
            }
            return .stored
        } catch RemoteCustodyStationError.refused(409, "account_state_superseded") {
            return .superseded
        } catch RemoteCustodyStationError.refused(409, "migration_incomplete") {
            return .migrationIncomplete
        }
    }
}
