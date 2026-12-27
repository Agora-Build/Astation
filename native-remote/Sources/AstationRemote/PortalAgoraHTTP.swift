import Foundation

public enum PortalAgoraError: Error, Equatable, Sendable {
    case signInRequired
    /// Agora Console must be connected again through the Portal; the Agora.Build sign-in stays.
    case connectAgora
    case permission, unavailable, invalidResponse
}

/// The Portal's bearer API for Agora Console, for the Mac and the iPhone. Upstream Agora tokens stay on the Portal.
/// A failure of the transport or of `accessToken` passes through unchanged.
public struct PortalAgoraHTTP: Sendable {
    public struct Connection: Decodable, Equatable, Sendable {
        public let ready: Bool
        public let connect: Bool
        public let connected: Bool
        public let name: String?
        public let reconnect: Bool?
    }

    public struct Project: Decodable, Equatable, Sendable {
        public let projectId: String
        public let appId: String
        public let name: String
        public let status: String
    }

    private let origin: String
    private let http: AccountOIDCHTTP
    private let accessToken: @Sendable () async throws -> String

    public init(origin: String, http: AccountOIDCHTTP = AccountURLSessionHTTP(),
                accessToken: @escaping @Sendable () async throws -> String) throws {
        _ = try AccountOIDCConfiguration.endpoint(origin)
        self.origin = origin
        self.http = http
        self.accessToken = accessToken
    }

    /// Whether Agora Console is connected, and under which name.
    public func connection() async throws -> Connection {
        struct Envelope: Decodable { let agora: Connection }
        let result: Envelope = try await request("/api/v1/connections")
        return result.agora
    }

    public func projects() async throws -> [Project] {
        struct Envelope: Decodable { let projects: [Project] }
        let result: Envelope = try await request("/api/v1/connections/agora/projects")
        guard Set(result.projects.map(\.appId)).count == result.projects.count,
              Set(result.projects.map(\.projectId)).count == result.projects.count,
              result.projects.allSatisfy({ !$0.appId.isEmpty && !$0.projectId.isEmpty })
        else { throw PortalAgoraError.invalidResponse }
        return result.projects
    }

    /// The project's certificate, nil when it has none. The reply must name the asked project and App ID.
    public func certificate(projectId: String, appId: String) async throws -> String? {
        struct Certificate: Decodable { let projectId: String; let appId: String; let certificate: String? }
        let result: Certificate = try await request("/api/v1/connections/agora/certificate", body: ["projectId": projectId])
        guard result.projectId == projectId, result.appId == appId else { throw PortalAgoraError.invalidResponse }
        return result.certificate
    }

    private func request<T: Decodable>(_ path: String, body: [String: String]? = nil) async throws -> T {
        var request = URLRequest(url: URL(string: origin + path)!)
        request.setValue("Bearer \(try await accessToken())", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        let (data, code) = try await http.send(request)
        switch code {
        case 200: break
        case 401:
            if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let reconnect = object["reconnect"] as? NSNumber,
               CFGetTypeID(reconnect) == CFBooleanGetTypeID(), reconnect.boolValue {
                throw PortalAgoraError.connectAgora
            }
            throw PortalAgoraError.signInRequired
        case 403: throw PortalAgoraError.permission
        default: throw PortalAgoraError.unavailable
        }
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch { throw PortalAgoraError.invalidResponse }
    }
}
