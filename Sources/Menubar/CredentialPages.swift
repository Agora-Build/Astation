import AstationRemote
import SwiftUI

/// What Settings › Credentials, Connections and Projects share: the stores of what is in a scope, and what was saved for
/// Agora Console, which the pages show.
@MainActor
final class CredentialPages: ObservableObject {
    /// nil until it is read, and when it can't be.
    @Published private(set) var saved: AccountConnection?
    /// Why what was saved can't be read now; nil while it can.
    @Published private(set) var unread: String?
    /// No device can open the saved credentials any more: Connections offers to start over.
    @Published private(set) var lost = false
    private let custodian: @MainActor () throws -> RemoteCredentialCustodian
    private let rows: @MainActor () throws -> any RemoteScopedStore
    private let projects: @MainActor () -> [AgoraProject]?
    private let key: @MainActor (String) async throws -> AgoraProject
    private let appeared: @MainActor () async -> Void

    /// `custodian` and `rows` are for the account and Station signed in to now, asked again at every read and save.
    /// `projects` are Agora Console's now, nil once its sign-in ended, and `key` fetches one with its certificate.
    /// `appeared` runs before a page that appears reads.
    init(custodian: @escaping @MainActor () throws -> RemoteCredentialCustodian,
        rows: @escaping @MainActor () throws -> any RemoteScopedStore, projects: @escaping @MainActor () -> [AgoraProject]?,
        key: @escaping @MainActor (String) async throws -> AgoraProject, appeared: @escaping @MainActor () async -> Void = {}) {
        self.custodian = custodian
        self.rows = rows
        self.projects = projects
        self.key = key
        self.appeared = appeared
    }

    convenience init(hub: AstationHubManager) {
        self.init(custodian: { try hub.atemCredentials.custodian() }, rows: { try RemoteRowsStore(hub: hub) }, projects: { hub.agoraSignInEnded ? nil : hub.projects },
            key: { try await hub.projectWithCertificate(id: $0) }, appeared: { hub.readRepoLabels(); await hub.atemCredentials.offerCertificates() })
    }

    /// The named values, the memory and the vaults, each in the store of its kind.
    var items: ScopedItemStore {
        ScopedItemStore(read: { try await self.store($0).read($0) }, save: { try await self.store($0.item.kind).save($0, $1) },
            unfinished: { try await self.store(.credential).unfinished() }, finish: { try await self.store(.credential).finish() },
            startOver: { try await self.startOver() })
    }

    private func store(_ kind: ScopedItem.Kind) throws -> ScopedItemStore {
        kind == .credential ? .credentials(try custodian()) : ScopedItemStore(try rows())
    }

    /// Agora Console's connection. Every read of what was saved lands in `saved`.
    var connections: ConnectionSaving {
        ConnectionSaving(save: { try await self.agora().save($0, $1, $2) }, refresh: { try await self.agora().refresh() })
    }

    private func agora() throws -> ConnectionSaving {
        .agora(try custodian(), projects: projects, key: key, read: { self.saved = $0; self.unread = nil; self.lost = false })
    }

    /// Starts the account's credentials over. It may have gone through though it failed here, a lost answer say: what
    /// was saved is read again either way.
    func startOver() async throws {
        let done: Result<Void, Error>
        do { done = .success(try await store(.credential).startOver()) } catch { done = .failure(error) }
        await refresh()
        try done.get()
    }

    /// A page appeared. What was saved for another account, or can't be read now, isn't shown.
    func refresh() async {
        await appeared()
        do { try await connections.refresh() } catch {
            guard !Task.isCancelled else { return }
            saved = nil
            unread = error.localizedDescription
            lost = ScopedList.startsOver(error)
            Log.info("[Connections] What was saved couldn't be read: \(error.localizedDescription)")
        }
    }
}

/// Settings › Projects on the account's device list.
struct ProjectsPane: View {
    @ObservedObject var hubManager: AstationHubManager
    @ObservedObject var pages: CredentialPages
    @ObservedObject var projects: AccountProjects
    var showAgents: (String?) -> Void = { _ in }
    var showConnections: () -> Void = {}

    var body: some View {
        ProjectsPage(hubManager: hubManager, inbox: hubManager.approvalInbox, locks: hubManager.hostLocks,
            projects: projects.projects, created: projects.created, hostKeys: projects.hostKeys, unread: projects.unread, saving: projects.saving,
            connections: hubManager.accountConnections(saved: pages.saved), items: pages.items,
            showAgents: showAgents, showConnections: showConnections)
            .groupBoxStyle(CardGroupBoxStyle())
            // As this Mac last committed the list, then again once the credentials have read it from the Station.
            .task(id: hubManager.agoraProjectIDs) { await projects.refresh(); await pages.refresh(); await projects.refresh() }
    }
}

/// Settings › Credentials on the hub's hosts, the account's projects and its credentials, with what agents ask for and
/// what they have for one session.
struct CredentialsPane: View {
    @ObservedObject var hubManager: AstationHubManager
    @ObservedObject var pages: CredentialPages
    @ObservedObject var projects: AccountProjects
    var showConnections: () -> Void = {}

    var body: some View {
        AccountCredentialsView(projects: projects.projects, hosts: hubManager.pairedHosts,
            connections: hubManager.accountConnections(saved: pages.saved), store: pages.items,
            requests: hubManager.agentRequests, sessions: hubManager.sessionAccesses, showConnections: showConnections)
            .groupBoxStyle(CardGroupBoxStyle())
            // The credentials read the list from the Station; the projects are read as this Mac then committed it.
            .task(id: hubManager.agoraProjectIDs) { await pages.refresh(); await projects.refresh() }
    }
}

/// Settings › Connections on what was saved in the account's credentials.
struct ConnectionsPane: View {
    @ObservedObject var hubManager: AstationHubManager
    @ObservedObject var pages: CredentialPages
    @ObservedObject var projects: AccountProjects
    var showCredentials: () -> Void = {}

    var body: some View {
        AccountConnectionsPage(hubManager: hubManager, saved: pages.saved, unread: pages.unread, projects: projects.projects,
            saving: pages.connections, startOver: pages.lost ? { try await pages.startOver() } : nil,
            requests: hubManager.agentRequests, showCredentials: showCredentials)
            .groupBoxStyle(CardGroupBoxStyle())
            .task(id: hubManager.agoraProjectIDs) { await pages.refresh(); await projects.refresh() }
            .task { await hubManager.agentRequests.read() }
    }
}
