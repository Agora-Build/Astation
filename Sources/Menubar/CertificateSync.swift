import AstationRemote
import Foundation

/// Keeps the Agora certificates in Atem's credentials up to date: once the projects have loaded, when they are
/// refreshed, and every hour while Astation runs. A changed one is saved for the same hosts with no Touch ID.
@MainActor
final class CertificateSync {
    private let custodian: @MainActor () throws -> RemoteCredentialCustodian
    private let projects: @MainActor () -> [AgoraProject]
    private let key: @MainActor (String) async throws -> AgoraProject
    private var timer: Timer?
    private var running = false

    /// `custodian` is the client for the account and Station signed in to now, and `projects` are Agora Console's
    /// now. `key` fetches one with its certificate, and throws when Agora.Build can't give it now.
    init(custodian: @escaping @MainActor () throws -> RemoteCredentialCustodian, projects: @escaping @MainActor () -> [AgoraProject],
        key: @escaping @MainActor (String) async throws -> AgoraProject) {
        self.custodian = custodian
        self.projects = projects
        self.key = key
    }

    convenience init(hub: AstationHubManager) {
        // A saved certificate may be older than the one in the credentials, so only Agora's now will do.
        self.init(custodian: { try hub.atemCredentials.custodian() }, projects: { hub.projects },
            key: { try await hub.projectWithCertificate(id: $0, refresh: true, orSaved: false) })
    }

    deinit { timer?.invalidate() }

    /// A pass every hour from now on.
    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.run() }
        }
    }

    func run() {
        Task { await update() }
    }

    /// One pass, which answers how many projects' certificates it saved. It does nothing while this Mac is signed
    /// out, isn't a manager or can't read the credentials, and while another pass is going.
    @discardableResult
    func update() async -> Int {
        guard !running else { return 0 }
        running = true
        defer { running = false }
        do {
            let agora = RemoteAccountConnection(.agora(projects: projects(), account: nil, saved: nil))
            let updated = try await RemoteCredentialStore(custodian()).update([agora]) { [key] id in
                let project = try await key(id)
                return RemoteAgoraKey(appID: project.vendorKey, certificate: project.signKey)
            }
            if updated > 0 { Log.info("[Connections] Saved the new certificate of \(updated) Agora project(s) for their hosts") }
            return updated
        } catch {
            return 0
        }
    }
}
