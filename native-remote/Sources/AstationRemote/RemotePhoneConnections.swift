import Foundation

/// The phone's Connections page, answered from Agora.Build's Portal and the shared store in the page's own JSON.
/// Agora Console is the one connection, named as the Mac names it, so both devices mean the same rows. One read or
/// save asks the Portal once whether Agora Console is connected, and for its projects.
public struct RemotePhoneConnectionPage: Sendable {
    /// What a read or a save answers while this phone hasn't been allowed to use the Portal. The page goes by the
    /// code, on both phones: it offers Continue to Agora.Build in its own words.
    public static let needsConsent = (code: "needs_consent",
        message: "Allow Astation to read your Agora projects and their certificates in Agora.Build Portal.")

    private let portal: PortalAgoraHTTP
    /// Agora Console's projects now. nil while it isn't connected on Agora.Build, or must be connected again.
    private let projects: [PortalAgoraHTTP.Project]?

    public init(_ portal: PortalAgoraHTTP) async throws {
        self.portal = portal
        projects = try await Self.projects(portal)
    }

    private static func projects(_ portal: PortalAgoraHTTP) async throws -> [PortalAgoraHTTP.Project]? {
        do {
            let connection = try await portal.connection()
            guard connection.ready, connection.connected, connection.reconnect != true else { return nil }
            return try await portal.projects()
        } catch PortalAgoraError.connectAgora {
            return nil
        }
    }

    /// The connections an agent's request can name: none while Agora Console isn't connected.
    public var connections: [RemoteAccountConnection] { projects == nil ? [] : [agora] }

    /// Agora Console's connection under the Mac's ids: the connection is "agora", and every Agora project is an
    /// item whose id is its App ID.
    private var agora: RemoteAccountConnection {
        RemoteAccountConnection(id: "agora", source: "Agora Console", service: "Agora",
            items: (projects ?? []).map { .init(id: $0.appId, name: $0.name) })
    }

    /// One project's App ID and certificate from the Portal. A project with no certificate has an empty one.
    public func key(_ id: String) async throws -> RemoteAgoraKey {
        guard let projects else { throw PortalAgoraError.connectAgora }
        guard let project = projects.first(where: { $0.appId == id }) else { throw RemoteCredentialError.notFound }
        return RemoteAgoraKey(appID: project.appId,
            certificate: try await portal.certificate(projectId: project.projectId, appId: project.appId) ?? "")
    }

    /// `accountConnections`: `{connections: [...], revision}`, each item with what is saved for it. While Agora
    /// Console isn't connected, what is saved is all there is of it, marked `needsSignIn`; with nothing saved there
    /// is no connection. A certificate that changed on Agora Console is saved for the same hosts on the way, with
    /// nobody asked; when that fails, the page still reads.
    public func read(in store: RemoteCredentialStore) async throws -> [String: Any] {
        let agora = agora
        guard projects != nil else {
            let kept = try await store.kept(agora)
            guard !kept.items.isEmpty else { return ["connections": [[String: Any]](), "revision": ""] }
            return ["connections": [try Self.json(kept).merging(["needsSignIn": true]) { $1 }], "revision": ""]
        }
        var saved = try await store.read(agora)
        if let updated = try? await store.update([agora], key: key), updated > 0 { saved = try await store.read(agora) }
        // The page's revision is a string, so an empty one stands for none yet.
        return ["connections": [try Self.json(saved.connection)], "revision": saved.revision ?? ""]
    }

    private static func json(_ connection: RemoteAccountConnection) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(connection)) as? [String: Any] ?? [:]
    }

    /// `saveAccountConnections`: the page's `connections` and `names` as one commit, based on the read at
    /// `revision`. An item that gains a place gets its project's key from the Portal.
    public func save(_ connections: Any?, names: Any?, revision: Any?, in store: RemoteCredentialStore) async throws {
        guard let revision = revision as? String, let connections: [RemoteAccountConnection] = Self.decode(connections),
              let names: RemoteConnectionNames = Self.decode(names) else { throw RemoteChannelError.invalidInput }
        try await store.save(connections, names: names, revision: revision.isEmpty ? nil : revision, key: key)
    }

    private static func decode<T: Decodable>(_ value: Any?) -> T? {
        guard let value, JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    /// A read or a save that didn't go through, for the Flutter bridge: the page shows the message. What
    /// Agora.Build refuses is worded as on the Mac.
    public static func failure(_ error: Error) -> (code: String, message: String) {
        let message: String
        switch error {
        case PortalAgoraError.connectAgora: message = "Connect or reconnect Agora Console through Agora.Build, then try again."
        case PortalAgoraError.signInRequired: message = AccountLoginError.signInAgain
        case PortalAgoraError.permission:
            message = "Agora.Build has not granted the requested project or certificate access. Sign in again with the required permissions."
        case PortalAgoraError.unavailable: message = "Agora projects are unavailable. Check your Agora.Build connection and try again."
        case PortalAgoraError.invalidResponse: message = "The Agora.Build service returned an invalid project response."
        default: return RemotePhoneCredentialPage.failure(error)
        }
        return ("account_error", message)
    }
}
