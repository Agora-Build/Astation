import AtemClient
import Foundation

/// What the Station did with a manager's v2 account state. Only `stored` moved its encryption replica.
public enum RemoteKeyStateStore: Equatable, Sendable {
    case stored
    /// An `enabling` for a kid this signer or the account is already `on` for (409 `account_state_superseded`).
    case superseded
    /// The replica can't move to it yet (409 `migration_incomplete`: fields still sealed under an older kid, or
    /// `migration_not_started`): no host gets an `on` meanwhile; try again later.
    case notYet(String)
    /// The Station's list moved under the state (409 `account_state_changed`): read the list again, then try again.
    case listChanged
}

/// The Station's copies of each manager's `atem-account-state-v2` (K rotation v2), at
/// `/logs/{genesis}/account-states/{signer}`: at most one `enabling` (while its kid is current) and the newest `on`
/// (while its kid is listed), each `{"statement","signature"}` in standard base64. Storing one moves the Station's
/// encryption replica in the same transaction. Every Station call of K rotation v2's states goes through here.
public protocol RemoteKeyStation: Sendable {
    /// The signer's kept states, `enabling` first; empty when it keeps none. The caller verifies each against its
    /// own list.
    func keyStates(genesis: String, signer: String) async throws -> [KeySignedState]
    /// Stores the signer's own state. Throws for a state the Station finds malformed (400 `invalid_account_state`).
    /// `leaveObsolete`: the owner chose to leave rows no host could move behind, so an `on` finishes with fields
    /// still under older kids (`?leave_obsolete=true`) instead of waiting for them.
    func storeKeyState(_ state: KeySignedState, genesis: String, signer: String, leaveObsolete: Bool) async throws
        -> RemoteKeyStateStore
}

extension RemoteKeyStation {
    public func storeKeyState(_ state: KeySignedState, genesis: String, signer: String) async throws -> RemoteKeyStateStore {
        try await storeKeyState(state, genesis: genesis, signer: signer, leaveObsolete: false)
    }
}

public enum RemoteKeyStateWire {
    static let maximumField = 1024
    static let maximumBody = 4096

    /// The spec's wire: exactly `statement` and `signature`, standard base64 with canonical padding.
    public static func parse(_ data: Data) throws -> KeySignedState {
        guard let object = try? JSONSerialization.jsonObject(with: data) else { throw RemoteCustodyStationError.invalidResponse }
        return try parse(object: object)
    }

    /// The Station's `{"enabling"?, "on"?}` answer, `enabling` first.
    public static func parseKept(_ data: Data) throws -> [KeySignedState] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              !object.isEmpty, Set(object.keys).isSubset(of: ["enabling", "on"]) else {
            throw RemoteCustodyStationError.invalidResponse
        }
        return try ["enabling", "on"].compactMap { mode in
            guard let value = object[mode] else { return nil }
            let state = try parse(object: value)
            guard (try? keyStateParse(statement: state.statement).mode) == (mode == "on" ? .on : .enabling) else {
                throw RemoteCustodyStationError.invalidResponse
            }
            return state
        }
    }

    public static func json(_ state: KeySignedState) throws -> Data {
        let body = Data(try keyStateToJson(state: state).utf8)
        guard body.count <= maximumBody else { throw RemoteCustodyStationError.invalidResponse }
        return body
    }

    private static func parse(object: Any) throws -> KeySignedState {
        guard let object = object as? [String: Any], Set(object.keys) == ["statement", "signature"],
              let statement = (object["statement"] as? String).flatMap(decode),
              let signature = (object["signature"] as? String).flatMap(decode) else {
            throw RemoteCustodyStationError.invalidResponse
        }
        return KeySignedState(statement: statement, signature: signature)
    }

    private static func decode(_ text: String) -> Data? {
        guard let bytes = Data(base64Encoded: text), (1...maximumField).contains(bytes.count),
              bytes.base64EncodedString() == text else { return nil }
        return bytes
    }
}

extension RemoteCustodyHTTP: RemoteKeyStation {
    public func keyStates(genesis: String, signer: String) async throws -> [KeySignedState] {
        var request = URLRequest(url: try url(genesis, ["account-states", signer]))
        request.httpMethod = "GET"
        do { return try RemoteKeyStateWire.parseKept(try await call(request, limit: 8192)) }
        catch RemoteCustodyStationError.refused(404, "account_state_not_found") { return [] }
    }

    public func storeKeyState(_ state: KeySignedState, genesis: String, signer: String, leaveObsolete: Bool) async throws
        -> RemoteKeyStateStore {
        var url = try url(genesis, ["account-states", signer])
        if leaveObsolete {
            guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw RemoteChannelError.invalidInput }
            parts.query = "leave_obsolete=true"
            guard let leaving = parts.url else { throw RemoteChannelError.invalidInput }
            url = leaving
        }
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.httpBody = try RemoteKeyStateWire.json(state)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        do {
            guard try RemoteKeyStateWire.parseKept(try await call(request, limit: 8192)).contains(state) else {
                throw RemoteCustodyStationError.invalidResponse
            }
            return .stored
        } catch RemoteCustodyStationError.refused(409, let code) {
            switch code {
            case "account_state_superseded": return .superseded
            case "migration_incomplete", "migration_not_started": return .notYet(code)
            case "account_state_changed": return .listChanged
            default: throw RemoteCustodyStationError.refused(409, code)
            }
        }
    }
}
