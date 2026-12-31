import AstationRemote
import Foundation

/// An agent's chat, as a discussion about it reads it and sends to it. The Mac's and the iPhone's.
@MainActor
final class AgentTalkChat: RemoteTalkChat {
    struct Refused: LocalizedError {
        var errorDescription: String? { "This chat can’t be sent to right now." }
    }

    /// What the app says of the chat.
    struct Source {
        var target: () -> AtemSessionTarget?
        /// The same, while it can be sent to.
        var open: () -> AtemSessionTarget?
        /// The host's client. Another one after a lost connection.
        var client: (AtemSessionTarget) -> AtemSessionClient?
        /// Without the messages.
        var about: () -> RemoteTalkContext
        var approvals: (AtemSessionTarget) -> Set<String>
    }

    private struct Look: Equatable {
        let target: AtemSessionTarget
        let sequence: UInt64?
    }

    private let sender: ChatFileSender
    private let source: Source
    private var targets: [String: AtemSessionTarget] = [:]
    private var seen: (look: Look, since: Date)?
    private var read: Look?

    init(sender: ChatFileSender, _ source: Source) { (self.sender, self.source) = (sender, source) }

    var context: RemoteTalkContext {
        let target = source.target(), chat = target.flatMap { source.client($0)?.activitySnapshot($0) }
        read = target.map { Look(target: $0, sequence: chat?.sequence) }
        var context = source.about()
        if !approvals.isEmpty { context.status = "Waiting for an approval" }
        context.messages = chat?.messages.compactMap(\.discussed) ?? []
        return context
    }

    /// Its messages, once the host has sent them, and whether the agent works.
    var messages: (all: [AgentChatWire], isWorking: Bool)? {
        guard let target = source.target(), let client = source.client(target), let chat = client.activitySnapshot(target), chat.loaded else { return nil }
        return (chat.messages, client.registry[target.session_id]?.activity == "working")
    }

    var approvals: Set<String> { source.target().map(source.approvals) ?? [] }

    var hasNews: Bool {
        guard let target = source.target(), settled(target) != nil else { return false }
        return seen?.look != read
    }

    func send(_ text: String) throws -> String { try send(text, files: []) }

    /// With the chat's canvas.
    func send(_ text: String, files: [ChatFileDraft]) throws -> String {
        guard let target = source.open() else { throw Refused() }
        let message = sender.send(text, files: files, to: target, through: source.client(target), discussed: true)
        targets[message] = target
        return message
    }

    func delivery(of message: String) -> RemoteTalkDelivery {
        if let waiting = sender.messages.first(where: { $0.id == message }) {
            switch waiting.state {
            case .sending: return .sending
            case .held: return .failed("Another device controls this agent.")
            case .menu: return .failed("The agent has a menu open.")
            case .failed(let reason): return .failed(reason)
            case .back(let why): return why.map { .failed($0) } ?? .withdrawn
            case .sent, .queued: return .delivered
            }
        }
        guard let request = sender.discussed[message], let target = targets[message] else { return .withdrawn }
        guard let chat = settled(target), let index = chat.messages.lastIndex(where: { $0.requestId == request }) else { return .delivered }
        // One sent into a running turn can have no turn of its own, and shares that turn's answer. A later prompt's isn't for it.
        let rest = chat.messages[index...], turn = rest.first?.turnId
        let answers = rest.filter { $0.role == "assistant" && !$0.written.isEmpty }, later = rest.dropFirst().filter { $0.role == "user" }.map(\.turnId)
        if let answer = answers.last(where: { $0.turnId == turn }) ?? answers.last(where: { !later.contains($0.turnId) }) { return .done(answer.written) }
        // Stopped before it said anything.
        return seen.map { Date().timeIntervalSince($0.since) >= 10 } == true ? .done("") : .delivered
    }

    /// The chat, once no turn runs and nothing has come for a second: the turn's end can be known before its last message.
    private func settled(_ target: AtemSessionTarget) -> AtemSessionChat.Snapshot? {
        guard let client = source.client(target), client.registry[target.session_id]?.activity == "ready",
              let chat = client.activitySnapshot(target), chat.loaded, !chat.closed else { seen = nil; return nil }
        let look = Look(target: target, sequence: chat.sequence)
        if seen?.look != look { seen = (look, Date()) }
        return seen.map { Date().timeIntervalSince($0.since) >= 1 } == true ? chat : nil
    }
}

private extension AgentChatWire {
    /// Without what approvals ask, and without what was run in the agent's terminal and printed there.
    var discussed: RemoteTalkContext.Message? {
        let agent = role == "assistant", text = written
        let tools = agent ? (parts ?? []).filter { $0.kind == "tool" }.map { RemoteTalkContext.Message.Tool($0.name ?? "", $0.summary ?? "") } : []
        let files = (files ?? []).withoutCanvasList(\.name).map(\.name)
        guard !text.isEmpty || !tools.isEmpty || !files.isEmpty else { return nil }
        return .init(fromAgent: agent, at: createdAt?.date, text: text, tools: tools, files: files)
    }
}

extension RemoteSeenRepos {
    /// The repo of an agent in this folder, when exactly one of its host's repos has that name.
    func repo(of folder: String, on host: String) -> String? {
        let named = byHost[host]?.values.filter { ($0 as NSString).lastPathComponent.lowercased() == folder.lowercased() } ?? []
        return named.count == 1 ? named[0] : nil
    }
}
