import AtemClient
import Foundation

/// A credential statement as the Station carries it: its exact bytes and `r ‖ s`.
public struct RemoteCredentialSigned: Equatable, Hashable, Codable, Sendable {
    public let statement: Data
    public let signature: Data

    public init(statement: Data, signature: Data) {
        self.statement = statement
        self.signature = signature
    }

    public var cred: CredSigned { CredSigned(statement: statement, signature: signature) }
    public var hash: String { credStatementHash(statement: statement) }

    var wire: [String: Any] {
        ["statement": statement.base64EncodedString(), "signature": signature.base64EncodedString()]
    }

    static func parse(_ value: Any?) throws -> Self {
        guard let object = value as? [String: Any], Set(object.keys) == ["statement", "signature"],
              let statement = RemoteCredentialWire.base64(object["statement"]),
              let signature = RemoteCredentialWire.base64(object["signature"]),
              (1...RemoteCredentialWire.maxStatement).contains(statement.count), signature.count == 64 else {
            throw RemoteCredentialStationError.invalidResponse
        }
        return Self(statement: statement, signature: signature)
    }
}

/// A row with its display name's `c1.` text and, on a value read, its value's.
public struct RemoteCredentialRowWire: Equatable, Sendable {
    public let row: RemoteCredentialSigned
    public let value: String?
    public let name: String
}

/// A host's `atem-device-verified-v1` with the ceremony values the Station keeps beside it.
public struct RemoteCredentialCertificate: Equatable, Codable, Sendable {
    public let hostTrustGen: UInt64
    public let certificate: RemoteCredentialSigned
    public let hostChannelPub: Data
    public let nonceA: Data
    public let nonceS: Data

    public init(hostTrustGen: UInt64, certificate: RemoteCredentialSigned, hostChannelPub: Data, nonceA: Data, nonceS: Data) {
        self.hostTrustGen = hostTrustGen
        self.certificate = certificate
        self.hostChannelPub = hostChannelPub
        self.nonceA = nonceA
        self.nonceS = nonceS
    }

    /// The `PUT devices/:device` body.
    public func uploadBody() throws -> Data {
        try RemoteCredentialWire.encode(["v": 1, "certificate": certificate.wire,
            "host_channel_pub": hostChannelPub.base64EncodedString(), "nonce_a": nonceA.base64EncodedString(),
            "nonce_s": nonceS.base64EncodedString()])
    }

    static func parse(_ value: Any?) throws -> Self {
        guard let object = value as? [String: Any],
              Set(object.keys) == ["host_trust_gen", "certificate", "host_channel_pub", "nonce_a", "nonce_s", "uploaded_at"],
              let generation = RemoteCredentialWire.counter(object["host_trust_gen"]),
              let channel = RemoteCredentialWire.base64(object["host_channel_pub"]), channel.count == 32,
              let nonceA = RemoteCredentialWire.base64(object["nonce_a"]), nonceA.count == 32,
              let nonceS = RemoteCredentialWire.base64(object["nonce_s"]), nonceS.count == 32,
              RemoteCredentialWire.counter(object["uploaded_at"]) != nil else {
            throw RemoteCredentialStationError.invalidResponse
        }
        return Self(hostTrustGen: generation, certificate: try .parse(object["certificate"]),
            hostChannelPub: channel, nonceA: nonceA, nonceS: nonceS)
    }
}

/// One fetch-log entry: which host fetched which version of a value, first and last when.
public struct RemoteCredentialFetch: Equatable, Sendable {
    public let seq: UInt64
    public let deviceID: String
    public let scopeHmac: String
    public let nameHmac: String
    public let version: UInt64
    public let firstAt: UInt64
    public let lastAt: UInt64
    public let count: UInt64
}

/// What the Station holds: its newest directory and every manifest, pinned or not.
public struct RemoteCredentialState: Equatable, Sendable {
    public let directory: RemoteCredentialSigned?
    public let manifests: [String: RemoteCredentialSigned]
}

public enum RemoteCredentialStationError: LocalizedError, Equatable {
    case unauthorized, notFound, tooLarge, rateLimited, unavailable, invalidResponse, insecureURL
    case conflict(String)
    case rejected(String)
    case refused(Int, String)

    public var errorDescription: String? {
        switch self {
        case .unauthorized: return AccountLoginError.signInAgain(mac: "Sign in to your Agora.Build account for this Station, then retry.")
        case .notFound: return "This Station doesn't hold this account's device list for your sign-in."
        case .tooLarge: return "This change is too large for one Station commit."
        case .rateLimited: return "The Station is rate limiting credential requests. Retry in a moment."
        case .unavailable: return "The Station's credentials store is unavailable. Retry later."
        case .invalidResponse: return "The Station returned credential data that could not be read. Nothing was trusted from it."
        case .insecureURL: return "Credentials need an HTTPS Station, or a local loopback one."
        case .conflict(let detail): return "The Station's credentials changed (\(detail))."
        case .rejected(let detail): return "The Station refused a credential statement: \(detail)"
        case .refused(let status, let detail): return "The Station refused the request (\(status)\(detail.isEmpty ? "" : ": " + detail))."
        }
    }
}

/// A manager's credential routes under `/api/remote/v1/logs/:genesis/cred`.
public protocol RemoteCredentialStation: Sendable {
    func state(genesis: String) async throws -> RemoteCredentialState
    /// Rows of `scope` with their values (1 to 64 names a request).
    func rows(genesis: String, scope: String, names: [String]) async throws -> [String: RemoteCredentialRowWire]
    /// The commit's exact bytes; answers the committed directory's counter and hash.
    func commit(genesis: String, body: Data) async throws -> (counter: UInt64, hash: String)
    func grants(genesis: String, body: Data) async throws
    func devices(genesis: String) async throws -> [String: RemoteCredentialCertificate]
    func putDevice(genesis: String, device: String, body: Data) async throws
    func fetches(genesis: String, after: UInt64?) async throws -> (entries: [RemoteCredentialFetch], next: UInt64?)
}

enum RemoteCredentialWire {
    static let maxStatement = 256 << 10
    static let maxCommit = 16 << 20
    static let maxResponse = 64 << 20
    static let maxRowsPerRead = 64

    static func base64(_ value: Any?) -> Data? {
        guard let text = value as? String, let data = Data(base64Encoded: text), data.base64EncodedString() == text else {
            return nil
        }
        return data
    }

    static func counter(_ value: Any?) -> UInt64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.stringValue == String(number.uint64Value) else { return nil }
        return number.uint64Value
    }

    static func hmac(_ value: Any?) -> String? {
        guard let text = value as? String, RemoteRecoveryKit.validHash(text) else { return nil }
        return text
    }

    static func encode(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    /// A Station's words, shown plainly: no control or format characters, at most 256 bytes.
    static func plain(_ value: Any?) -> String {
        guard let text = value as? String else { return "" }
        var out = ""
        for scalar in text.unicodeScalars where !CharacterSet.controlCharacters.contains(scalar)
            && scalar.properties.generalCategory != .format {
            if out.utf8.count + String(scalar).utf8.count > 256 { break }
            out.unicodeScalars.append(scalar)
        }
        return out
    }
}

private final class CredentialRedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Account login limits who may write; only the shared core's checks decide what is trusted.
public final class RemoteCredentialHTTP: RemoteCredentialStation, @unchecked Sendable {
    private let baseURL: URL
    private let session: URLSession
    private let accessToken: @Sendable () async throws -> String

    public convenience init(relayURL: String, accessToken: @escaping @Sendable () async throws -> String) throws {
        try self.init(relayURL: relayURL, configuration: .ephemeral, accessToken: accessToken)
    }

    init(relayURL: String, configuration: URLSessionConfiguration,
        accessToken: @escaping @Sendable () async throws -> String) throws {
        guard var components = URLComponents(string: relayURL) else { throw RemoteCredentialStationError.insecureURL }
        if components.scheme == "wss" { components.scheme = "https" }
        if components.scheme == "ws" { components.scheme = "http" }
        let local = ["localhost", "127.0.0.1", "::1", "[::1]"].contains(components.host?.lowercased() ?? "")
        components.path = ""
        components.query = nil
        components.fragment = nil
        guard components.scheme == "https" || (components.scheme == "http" && local), components.user == nil,
              components.password == nil, let url = components.url else {
            throw RemoteCredentialStationError.insecureURL
        }
        baseURL = url.appendingPathComponent("api/remote/v1/logs", isDirectory: true)
        self.accessToken = accessToken
        let config = configuration
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 120
        session = URLSession(configuration: config, delegate: CredentialRedirectGuard(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    private func url(_ genesis: String, _ suffix: String) throws -> URL {
        guard RemoteRecoveryKit.validHash(genesis) else { throw RemoteChannelError.invalidInput }
        return baseURL.appendingPathComponent(genesis, isDirectory: true).appendingPathComponent(suffix)
    }

    public func state(genesis: String) async throws -> RemoteCredentialState {
        let object = try await call(url(genesis, "cred"), method: "GET")
        guard Set(object.keys) == ["v", "directory", "manifests"], let manifests = object["manifests"] as? [String: Any],
              manifests.count <= 4096 else { throw RemoteCredentialStationError.invalidResponse }
        let directory = object["directory"] is NSNull ? nil : try RemoteCredentialSigned.parse(object["directory"])
        var parsed: [String: RemoteCredentialSigned] = [:]
        for (scope, value) in manifests {
            guard RemoteRecoveryKit.validHash(scope) else { throw RemoteCredentialStationError.invalidResponse }
            parsed[scope] = try .parse(value)
        }
        return RemoteCredentialState(directory: directory, manifests: parsed)
    }

    public func rows(genesis: String, scope: String, names: [String]) async throws -> [String: RemoteCredentialRowWire] {
        guard RemoteRecoveryKit.validHash(scope), (1...RemoteCredentialWire.maxRowsPerRead).contains(names.count),
              Set(names).count == names.count, names.allSatisfy(RemoteRecoveryKit.validHash) else {
            throw RemoteChannelError.invalidInput
        }
        let body = try RemoteCredentialWire.encode(["v": 1, "form": "values", "scope": scope, "names": names])
        let object = try await call(url(genesis, "cred/read"), method: "POST", body: body)
        guard Set(object.keys) == ["v", "rows"], let rows = object["rows"] as? [String: Any] else {
            throw RemoteCredentialStationError.invalidResponse
        }
        var parsed: [String: RemoteCredentialRowWire] = [:]
        for (name, value) in rows {
            guard names.contains(name), let fields = value as? [String: Any], Set(fields.keys) == ["row", "value", "name"],
                  let text = fields["value"] as? String, let display = fields["name"] as? String else {
                throw RemoteCredentialStationError.invalidResponse
            }
            parsed[name] = RemoteCredentialRowWire(row: try .parse(fields["row"]), value: text, name: display)
        }
        return parsed
    }

    public func commit(genesis: String, body: Data) async throws -> (counter: UInt64, hash: String) {
        guard body.count <= RemoteCredentialWire.maxCommit else { throw RemoteCredentialStationError.tooLarge }
        let object = try await call(url(genesis, "cred/commit"), method: "POST", body: body)
        guard Set(object.keys) == ["v", "counter", "hash"], let counter = RemoteCredentialWire.counter(object["counter"]),
              let hash = RemoteCredentialWire.hmac(object["hash"]) else { throw RemoteCredentialStationError.invalidResponse }
        return (counter, hash)
    }

    public func grants(genesis: String, body: Data) async throws {
        guard body.count <= RemoteCredentialWire.maxCommit else { throw RemoteCredentialStationError.tooLarge }
        let object = try await call(url(genesis, "cred/grants"), method: "POST", body: body)
        guard Set(object.keys) == ["v"] else { throw RemoteCredentialStationError.invalidResponse }
    }

    public func devices(genesis: String) async throws -> [String: RemoteCredentialCertificate] {
        let object = try await call(url(genesis, "cred/devices"), method: "GET")
        guard Set(object.keys) == ["v", "devices"], let devices = object["devices"] as? [String: Any] else {
            throw RemoteCredentialStationError.invalidResponse
        }
        var parsed: [String: RemoteCredentialCertificate] = [:]
        for (device, value) in devices {
            guard RemoteRecoveryKit.validID(device) else { throw RemoteCredentialStationError.invalidResponse }
            parsed[device] = try .parse(value)
        }
        return parsed
    }

    public func putDevice(genesis: String, device: String, body: Data) async throws {
        guard RemoteRecoveryKit.validID(device) else { throw RemoteChannelError.invalidInput }
        let object = try await call(url(genesis, "cred/devices/" + device), method: "PUT", body: body)
        guard Set(object.keys) == ["v", "device"] else { throw RemoteCredentialStationError.invalidResponse }
        _ = try RemoteCredentialCertificate.parse(object["device"])
    }

    public func fetches(genesis: String, after: UInt64?) async throws -> (entries: [RemoteCredentialFetch], next: UInt64?) {
        var components = URLComponents(url: try url(genesis, "cred/fetches"), resolvingAgainstBaseURL: false)!
        if let after { components.queryItems = [URLQueryItem(name: "after", value: String(after))] }
        let object = try await call(components.url!, method: "GET")
        guard Set(object.keys) == ["v", "fetches", "next"], let rows = object["fetches"] as? [[String: Any]],
              rows.count <= 1000 else { throw RemoteCredentialStationError.invalidResponse }
        let next = object["next"] is NSNull ? nil : RemoteCredentialWire.counter(object["next"])
        if !(object["next"] is NSNull), next == nil { throw RemoteCredentialStationError.invalidResponse }
        let entries = try rows.map { row -> RemoteCredentialFetch in
            guard Set(row.keys) == ["seq", "device_id", "scope", "name", "version", "first_at", "last_at", "count"],
                  let seq = RemoteCredentialWire.counter(row["seq"]), let device = row["device_id"] as? String,
                  RemoteRecoveryKit.validID(device), let scope = RemoteCredentialWire.hmac(row["scope"]),
                  let name = RemoteCredentialWire.hmac(row["name"]), let version = RemoteCredentialWire.counter(row["version"]),
                  let first = RemoteCredentialWire.counter(row["first_at"]), let last = RemoteCredentialWire.counter(row["last_at"]),
                  let count = RemoteCredentialWire.counter(row["count"]) else { throw RemoteCredentialStationError.invalidResponse }
            return RemoteCredentialFetch(seq: seq, deviceID: device, scopeHmac: scope, nameHmac: name, version: version,
                firstAt: first, lastAt: last, count: count)
        }
        return (entries, next)
    }

    private func call(_ url: URL, method: String, body: Data? = nil) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let token = try await accessToken()
        try Task.checkCancellation()
        guard !token.isEmpty, token.utf8.allSatisfy({ (0x21...0x7e).contains($0) }) else {
            throw RemoteCredentialStationError.unauthorized
        }
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let (stream, response) = try await session.bytes(for: request)
        defer { stream.task.cancel() }
        guard let response = response as? HTTPURLResponse else { throw RemoteCredentialStationError.invalidResponse }
        if response.expectedContentLength > Int64(RemoteCredentialWire.maxResponse) {
            throw RemoteCredentialStationError.invalidResponse
        }
        var data = Data()
        for try await byte in stream {
            guard data.count < RemoteCredentialWire.maxResponse else { throw RemoteCredentialStationError.invalidResponse }
            data.append(byte)
        }
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard response.statusCode == 200 else {
            let detail = RemoteCredentialWire.plain(object?["detail"])
            switch response.statusCode {
            case 401: throw RemoteCredentialStationError.unauthorized
            case 404: throw RemoteCredentialStationError.notFound
            case 409: throw RemoteCredentialStationError.conflict(detail)
            case 413: throw RemoteCredentialStationError.tooLarge
            case 422: throw RemoteCredentialStationError.rejected(detail)
            case 429: throw RemoteCredentialStationError.rateLimited
            case 503: throw RemoteCredentialStationError.unavailable
            default: throw RemoteCredentialStationError.refused(response.statusCode, detail)
            }
        }
        guard let object, RemoteCredentialWire.counter(object["v"]) == 1 else {
            throw RemoteCredentialStationError.invalidResponse
        }
        return object
    }
}
