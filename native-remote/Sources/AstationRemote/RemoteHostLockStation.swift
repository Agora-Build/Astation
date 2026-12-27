import AtemClient
import Foundation

public enum RemoteHostLockStore: Equatable, Sendable {
    case stored(UInt64)
    /// 409 `lock_conflict`: the counter isn't one above the statement the Station holds, which is this one.
    case conflict(RemoteCredentialSigned?)
}

/// The Station's word on a host's link, with the lock statement it held in the same step.
public struct RemoteHostLink: Equatable, Sendable {
    /// Whether the link comes from the network of the host's last unlock. `unknown` when Station can't tell.
    public enum Network: String, Sendable { case same, changed, unknown }

    public let connected: Bool
    public let network: Network
    public let copies: Bool
    public let lock: RemoteCredentialSigned?

    public init(connected: Bool, network: Network, copies: Bool, lock: RemoteCredentialSigned?) {
        self.connected = connected
        self.network = network
        self.copies = copies
        self.lock = lock
    }
}

/// The Station's host-lock calls (designs/projects/host-lock-station.md).
public protocol RemoteHostLockStation: RemoteCustodyStation {
    /// The newest lock statement of `host`, or nil when it has none. The caller verifies it.
    func hostLock(genesis: String, host: String) async throws -> RemoteCredentialSigned?
    func storeHostLock(_ lock: RemoteCredentialSigned, genesis: String, host: String) async throws -> RemoteHostLockStore
    func hostLink(genesis: String, host: String) async throws -> RemoteHostLink
    /// `device`'s report that `host` accepted its grant.
    func hostUnlocked(genesis: String, host: String, device: String, challenge: String, signature: Data) async throws
}

extension RemoteCustodyHTTP: RemoteHostLockStation {
    static let maxLock = 8192

    public func hostLock(genesis: String, host: String) async throws -> RemoteCredentialSigned? {
        var request = URLRequest(url: try url(genesis, ["hosts", host, "lock"]))
        request.httpMethod = "GET"
        let object = Self.object(try await call(request, limit: Self.maxLock))
        guard let object, Set(object.keys) == ["lock"] else { throw RemoteCustodyStationError.invalidResponse }
        return try Self.lock(object["lock"])
    }

    public func storeHostLock(_ lock: RemoteCredentialSigned, genesis: String, host: String) async throws -> RemoteHostLockStore {
        var request = URLRequest(url: try url(genesis, ["hosts", host, "lock"]))
        request.httpMethod = "PUT"
        request.httpBody = try RemoteCredentialWire.encode(lock.wire)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (status, data) = try await exchange(request, limit: Self.maxLock)
        let object = Self.object(data)
        if status == 409, let object, (object["error"] as? [String: Any])?["code"] as? String == "lock_conflict" {
            return .conflict(try Self.lock(object["lock"]))
        }
        guard status == 200 else { throw Self.refusal(status, data) }
        guard let object, Set(object.keys) == ["counter"], let counter = RemoteCredentialWire.counter(object["counter"]) else {
            throw RemoteCustodyStationError.invalidResponse
        }
        return .stored(counter)
    }

    public func hostLink(genesis: String, host: String) async throws -> RemoteHostLink {
        var request = URLRequest(url: try url(genesis, ["hosts", host, "link"]))
        request.httpMethod = "GET"
        let object = Self.object(try await call(request, limit: Self.maxLock))
        guard let object, Set(object.keys) == ["connected", "network", "copies", "lock"],
              let connected = Self.flag(object["connected"]), let copies = Self.flag(object["copies"]),
              let network = (object["network"] as? String).flatMap(RemoteHostLink.Network.init) else {
            throw RemoteCustodyStationError.invalidResponse
        }
        return RemoteHostLink(connected: connected, network: network, copies: copies, lock: try Self.lock(object["lock"]))
    }

    public func hostUnlocked(genesis: String, host: String, device: String, challenge: String, signature: Data) async throws {
        guard signature.count == 64 else { throw RemoteChannelError.invalidInput }
        var request = URLRequest(url: try url(genesis, ["hosts", host, "custody", device, "unlocked"]))
        request.httpMethod = "POST"
        request.setValue(challenge, forHTTPHeaderField: "Astation-Custody-Challenge")
        request.setValue(RemoteRecoveryKit.base64URL(signature), forHTTPHeaderField: "Astation-Custody-Signature")
        let (status, data) = try await exchange(request, limit: Self.maxLock)
        guard status == 204 else { throw Self.refusal(status, data) }
    }

    private static func object(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func flag(_ value: Any?) -> Bool? {
        guard let flag = value as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { return nil }
        return flag.boolValue
    }

    /// A statement, or the null of a host that has none.
    private static func lock(_ value: Any?) throws -> RemoteCredentialSigned? {
        if value is NSNull { return nil }
        guard let lock = try? RemoteCredentialSigned.parse(value) else { throw RemoteCustodyStationError.invalidResponse }
        return lock
    }
}
