import Foundation
import AstationRemote

enum PortalAPIError: LocalizedError, Equatable {
    case signInRequired, connectAgora, permission, unavailable, invalidResponse
    init(_ error: PortalAgoraError) {
        switch error {
        case .signInRequired: self = .signInRequired
        case .connectAgora: self = .connectAgora
        case .permission: self = .permission
        case .unavailable: self = .unavailable
        case .invalidResponse: self = .invalidResponse
        }
    }
    var errorDescription: String? {
        switch self {
        case .signInRequired: return "Sign in to Agora.Build in Settings > Account."
        case .connectAgora: return "Connect or reconnect Agora Console through Agora.Build, then refresh Projects."
        case .permission: return "Agora.Build has not granted the requested project or certificate access. Sign in again with the required permissions."
        case .unavailable: return "Agora projects are unavailable. Check your Agora.Build connection and try again."
        case .invalidResponse: return "The Agora.Build service returned an invalid project response."
        }
    }
}

struct PortalAgoraConnection: Decodable, Equatable, Sendable {
    let ready: Bool
    let connect: Bool
    let connected: Bool
    let name: String?
    var reconnect: Bool? = nil
}

/// Uses the Portal's documented bearer API through the client shared with the iPhone.
struct PortalAPIClient: Sendable {
    let http: AccountOIDCHTTP
    init(http: AccountOIDCHTTP = AccountURLSessionHTTP()) { self.http = http }

    private func portal<Value>(settings: AccountServiceSettings, token: String,
                               _ call: (PortalAgoraHTTP) async throws -> Value) async throws -> Value {
        do { return try await call(PortalAgoraHTTP(origin: settings.portalURL, http: http) { token }) }
        catch let error as PortalAgoraError { throw PortalAPIError(error) }
    }

    func connection(settings: AccountServiceSettings, token: String) async throws -> PortalAgoraConnection {
        let result = try await portal(settings: settings, token: token) { try await $0.connection() }
        return PortalAgoraConnection(ready: result.ready, connect: result.connect, connected: result.connected,
            name: result.name, reconnect: result.reconnect)
    }

    func connection(settings: AccountServiceSettings, auth: AstationAccountAuth) async throws -> PortalAgoraConnection {
        try await authorized(settings: settings, auth: auth) { token in try await connection(settings: settings, token: token) }
    }

    struct Project: Codable, Sendable {
        let projectId: String
        let appId: String
        let name: String
        let status: String
        var localProject: AgoraProject {
            AgoraProject(id: appId, name: name, vendorKey: appId, signKey: "", status: status, created: 0)
        }
    }

    func projects(settings: AccountServiceSettings, token: String) async throws -> [Project] {
        try await portal(settings: settings, token: token) { try await $0.projects() }
            .map { Project(projectId: $0.projectId, appId: $0.appId, name: $0.name, status: $0.status) }
    }

    func projects(settings: AccountServiceSettings, auth: AstationAccountAuth) async throws -> [Project] {
        try await authorized(settings: settings, auth: auth) { token in try await projects(settings: settings, token: token) }
    }

    func certificate(project: Project, settings: AccountServiceSettings, token: String) async throws -> AgoraProject {
        let certificate = try await portal(settings: settings, token: token) {
            try await $0.certificate(projectId: project.projectId, appId: project.appId)
        }
        return AgoraProject(id: project.appId, name: project.name, vendorKey: project.appId,
            signKey: certificate ?? "", status: project.status, created: 0)
    }

    func certificate(project: Project, settings: AccountServiceSettings, auth: AstationAccountAuth) async throws -> AgoraProject {
        try await authorized(settings: settings, auth: auth) { token in try await certificate(project: project, settings: settings, token: token) }
    }

    private func authorized<Value: Sendable>(settings: AccountServiceSettings, auth: AstationAccountAuth,
        operation: @Sendable (String) async throws -> Value) async throws -> Value {
        guard auth.configuration == (try settings.oidcConfiguration) else { throw AccountLoginError.changed }
        return try await auth.performAuthorized(operation, unauthorized: { $0 as? PortalAPIError == .signInRequired })
    }
}
