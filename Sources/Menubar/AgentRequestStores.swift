import AstationRemote
import AtemClient
import Foundation

// Agents' requests and sessions in the Mac's models, over the ones this Mac and the iPhone share.

extension AgentRequest {
    init(_ request: RemoteAgentRequests.Request, agent: String?) {
        let kind: Kind
        switch request.kind {
        case .credential: kind = .credential
        case .connection: kind = .connection
        case .need: kind = .need
        }
        func date(_ time: UInt64) -> Date { Date(timeIntervalSince1970: TimeInterval(time) / 1000) }
        self.init(id: request.id, kind: kind, ref: request.reference ?? "", why: request.why, host: request.host,
            session: request.session, agent: agent, group: request.group, repo: request.repo,
            createdAt: date(request.createdAt), expiresAt: request.expiresAt.map(date))
    }
}

extension CredAnswer {
    init(_ answer: AgentRequest.Answer) {
        switch answer {
        case .session: self = .session
        case .repo: self = .repo
        case .group: self = .group
        case .host: self = .host
        case .global: self = .global
        case .denied: self = .denied
        }
    }
}

extension AgentRequestStore {
    /// `agents` are a host's running agents by session. `channel` gives a host's channel, opened when there is none;
    /// its one confirmation covers the credential's change too.
    @MainActor
    init(requests: @escaping @MainActor () -> RemoteAgentRequests?,
        agents: @escaping @MainActor (_ host: String) -> [String: RemoteAgentRequests.Agent]?,
        channel: @escaping @MainActor (_ host: String, _ owner: OwnerConfirmation) async throws -> RemoteHostItems) {
        @MainActor func current() throws -> RemoteAgentRequests {
            guard let requests = requests() else { throw HostLockError(reason: HostRevoke.listUnavailable) }
            return requests
        }
        self.init(read: { @MainActor in
            try current().open.map { request in
                AgentRequest(request, agent: request.session.flatMap { agents(request.host)?[$0]?.name })
            }
        }, answer: { @MainActor request, answer, _ in
            let owner = OwnerConfirmation(), requests = try current(), items = try await channel(request.host, owner)
            // Touch ID shows the signer's own summary of the change, as for every other credential.
            return try await AtemCredentialSigner.$entry.withValue(owner) {
                try await requests.answer(request.id, CredAnswer(answer), over: items) == .recorded ? .recorded : .ended
            }
        }, reply: { @MainActor request, text in
            let requests = try current()
            try await requests.reply(request.id, text, over: channel(request.host, OwnerConfirmation()))
        })
    }
}

extension SessionAccessStore {
    @MainActor
    init(store: @escaping @MainActor () throws -> RemoteCredentialStore,
        agents: @escaping @MainActor (_ host: String) -> [String: RemoteAgentRequests.Agent]?) {
        self.init(read: { @MainActor in
            try await store().sessions().map { access in
                let agent = agents(access.host)?[access.session]
                return SessionAccess(id: access.id, name: RemoteMcpServer.label(access.reference), host: access.host, agent: agent?.name, group: agent?.group)
            }
        }, remove: { @MainActor access in
            let store = try store()
            try await store.end(store.sessions().filter { $0.id == access.id })
        })
    }
}
