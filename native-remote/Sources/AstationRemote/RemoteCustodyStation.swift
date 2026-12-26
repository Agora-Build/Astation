import AtemClient
import Foundation

public enum RemoteCustodyStationError: Error, Equatable, LocalizedError {
    case insecureURL, unauthorized, invalidResponse, unavailable, rateLimited
    /// The Station's `{"error":{"code"}}`, with its HTTP status.
    case refused(Int, String)

    public var errorDescription: String? {
        switch self {
        case .insecureURL: return "The Station address must use HTTPS."
        case .unauthorized: return AccountLoginError.signInAgain(mac: "Sign in to your account again to reach the Station.")
        case .invalidResponse: return "The Station sent an unexpected custody answer."
        case .unavailable: return "The Station's custody store is unavailable. Try again shortly."
        case .rateLimited: return "Too many custody reads are open. Try again shortly."
        case .refused(let status, let code): return "The Station refused the custody request (\(status) \(code))."
        }
    }
}

/// The Station's custodian routes (designs/custody-station.md).
public protocol RemoteCustodyStation: Sendable {
    /// A 60 s, single-use challenge for `device`'s next read.
    func challenge(genesis: String, device: String) async throws -> String
    /// The slot's exact bytes, or nil when the Station keeps no copy (`custody_not_found`).
    func copy(genesis: String, host: String, device: String, challenge: String, signature: Data) async throws -> String?
    /// Every open hint addressed to `device` and every resolved hint, as their signed JSON text.
    func unlockHints(genesis: String, device: String) async throws -> [String]
    /// The same for `cred_requested` hints: an agent's requests for access.
    func credRequestHints(genesis: String, device: String) async throws -> [String]
    /// `device`'s own `task_status` hints: the latest of each task until it is stale.
    func taskHints(genesis: String, device: String) async throws -> [String]
    /// The `astation_message` hints addressed to `device`: one per message, until it is stale.
    func messageHints(genesis: String, device: String) async throws -> [String]
    /// Every `key_needed` hint open for `device` and every resolved one (K rotation v2). Silent: no push.
    func keyHints(genesis: String, device: String) async throws -> [String]
}

public enum RemoteCustodyRead {
    private struct Body: Encodable {
        let challenge: String
        let device_id: String
        let genesis_hash: String
        let host_id: String
    }

    /// `enc([label, jcs({challenge, device_id, genesis_hash, host_id})])`: the custody read's label, or
    /// `astation-host-unlocked-v1` for the report of an unlock.
    public static func input(label: String = custodyReadLabel(), challenge: String, device: String, genesis: String,
        host: String) throws -> Data {
        try RemoteManagerAccessRequest.input(label,
            Body(challenge: challenge, device_id: device, genesis_hash: genesis, host_id: host))
    }

    /// Reads `device`'s copy of `host` with a fresh challenge. `sign` is the routine `auth_key`
    /// signature (no owner confirmation); it is normalized to low S here.
    public static func copy(station: RemoteCustodyStation, genesis: String, host: String, device: String,
        sign: (Data) throws -> Data) async throws -> String? {
        let challenge = try await station.challenge(genesis: genesis, device: device)
        let signature = try RemoteP256Signature.normalize(sign(input(challenge: challenge, device: device,
            genesis: genesis, host: host)))
        return try await station.copy(genesis: genesis, host: host, device: device, challenge: challenge, signature: signature)
    }
}

private final class CustodyRedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public final class RemoteCustodyHTTP: RemoteCustodyStation, @unchecked Sendable {
    static let maxCopy = 64 << 10
    static let maxHints = 1 << 20
    private let baseURL: URL
    private let session: URLSession
    private let accessToken: @Sendable () async throws -> String

    public convenience init(relayURL: String, accessToken: @escaping @Sendable () async throws -> String) throws {
        try self.init(relayURL: relayURL, configuration: .ephemeral, accessToken: accessToken)
    }

    init(relayURL: String, configuration: URLSessionConfiguration,
        accessToken: @escaping @Sendable () async throws -> String) throws {
        guard var components = URLComponents(string: relayURL) else { throw RemoteCustodyStationError.insecureURL }
        if components.scheme == "wss" { components.scheme = "https" }
        if components.scheme == "ws" { components.scheme = "http" }
        let local = ["localhost", "127.0.0.1", "::1", "[::1]"].contains(components.host?.lowercased() ?? "")
        components.path = ""
        components.query = nil
        components.fragment = nil
        guard components.scheme == "https" || (components.scheme == "http" && local), components.user == nil,
              components.password == nil, let url = components.url else { throw RemoteCustodyStationError.insecureURL }
        baseURL = url.appendingPathComponent("api/remote/v1/logs", isDirectory: true)
        self.accessToken = accessToken
        let config = configuration
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 60
        session = URLSession(configuration: config, delegate: CustodyRedirectGuard(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    func url(_ genesis: String, _ parts: [String]) throws -> URL {
        guard RemoteRecoveryKit.validHash(genesis), parts.allSatisfy(RemoteRecoveryKit.validID) else {
            throw RemoteChannelError.invalidInput
        }
        return parts.reduce(baseURL.appendingPathComponent(genesis, isDirectory: true)) { $0.appendingPathComponent($1) }
    }

    public func challenge(genesis: String, device: String) async throws -> String {
        let body = try JSONSerialization.data(withJSONObject: ["device_id": device])
        var request = URLRequest(url: try url(genesis, ["custody", "challenges"]))
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let data = try await call(request, limit: 4096)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == ["challenge", "expires_at"], let challenge = object["challenge"] as? String,
              RemoteRecoveryKit.decodeBase64URL(challenge, count: 32) != nil,
              let expires = object["expires_at"] as? NSNumber, CFGetTypeID(expires) != CFBooleanGetTypeID() else {
            throw RemoteCustodyStationError.invalidResponse
        }
        return challenge
    }

    public func copy(genesis: String, host: String, device: String, challenge: String, signature: Data) async throws -> String? {
        guard signature.count == 64 else { throw RemoteChannelError.invalidInput }
        var request = URLRequest(url: try url(genesis, ["hosts", host, "custody", device]))
        request.httpMethod = "GET"
        request.setValue(challenge, forHTTPHeaderField: "Astation-Custody-Challenge")
        request.setValue(RemoteRecoveryKit.base64URL(signature), forHTTPHeaderField: "Astation-Custody-Signature")
        do {
            guard let text = String(data: try await call(request, limit: Self.maxCopy), encoding: .utf8) else {
                throw RemoteCustodyStationError.invalidResponse
            }
            return text
        } catch RemoteCustodyStationError.refused(404, "custody_not_found") {
            return nil
        }
    }

    public func unlockHints(genesis: String, device: String) async throws -> [String] {
        try await hints(genesis, ["custody", "unlocks", device])
    }

    public func credRequestHints(genesis: String, device: String) async throws -> [String] {
        try await hints(genesis, ["cred-request-hints", device])
    }

    public func taskHints(genesis: String, device: String) async throws -> [String] {
        try await hints(genesis, ["task-hints", device])
    }

    public func messageHints(genesis: String, device: String) async throws -> [String] {
        try await hints(genesis, ["message-hints", device])
    }

    public func keyHints(genesis: String, device: String) async throws -> [String] {
        try await hints(genesis, ["key-hints", device])
    }

    private func hints(_ genesis: String, _ parts: [String]) async throws -> [String] {
        var request = URLRequest(url: try url(genesis, parts))
        request.httpMethod = "GET"
        let data = try await call(request, limit: Self.maxHints)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == ["hints"], let hints = object["hints"] as? [String], hints.count <= 512,
              hints.allSatisfy({ $0.utf8.count <= 16_384 }) else { throw RemoteCustodyStationError.invalidResponse }
        return hints
    }

    func call(_ request: URLRequest, limit: Int) async throws -> Data {
        let (status, data) = try await exchange(request, limit: limit)
        guard status == 200 else { throw Self.refusal(status, data) }
        return data
    }

    func exchange(_ request: URLRequest, limit: Int) async throws -> (status: Int, data: Data) {
        var request = request
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let token = try await accessToken()
        try Task.checkCancellation()
        guard !token.isEmpty, token.utf8.allSatisfy({ (0x21...0x7e).contains($0) }) else {
            throw RemoteCustodyStationError.unauthorized
        }
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let (stream, response) = try await session.bytes(for: request)
        defer { stream.task.cancel() }
        guard let response = response as? HTTPURLResponse,
              response.expectedContentLength <= Int64(limit) else { throw RemoteCustodyStationError.invalidResponse }
        var data = Data()
        for try await byte in stream {
            guard data.count < limit else { throw RemoteCustodyStationError.invalidResponse }
            data.append(byte)
        }
        return (response.statusCode, data)
    }

    static func refusal(_ status: Int, _ data: Data) -> RemoteCustodyStationError {
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let code = ((object?["error"] as? [String: Any])?["code"] as? String).map {
            String($0.unicodeScalars.filter { $0.isASCII && ($0 == "_" || CharacterSet.alphanumerics.contains($0)) }.prefix(64))
        } ?? ""
        switch status {
        case 401: return .unauthorized
        case 429: return .rateLimited
        case 503: return .unavailable
        default: return .refused(status, code)
        }
    }
}
