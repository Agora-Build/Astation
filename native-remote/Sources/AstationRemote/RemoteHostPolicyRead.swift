import AtemClient
import Foundation

/// A manager's view of the policy on one admitted attachment. Only a reply to a read can populate it.
@MainActor
public final class RemoteHostPolicyRead {
    public struct Policy: Equatable {
        public let relayOnly: Bool
        public let revision: UInt64
    }

    private let head: LogHead
    private let send: () throws -> String
    private let now: () -> TimeInterval
    private var request: String?
    private var deadline: TimeInterval = 0
    private var refreshAfterReply = false
    private var revisionFloor: UInt64 = 0
    public private(set) var policy: Policy?

    public init(head: LogHead, now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        send: @escaping () throws -> String) {
        self.head = head
        self.now = now
        self.send = send
    }

    public func read() {
        guard request == nil else { return }
        policy = nil
        deadline = now() + 15
        request = try? send()
    }

    public func tick() {
        if request != nil, now() >= deadline { finishRead() }
    }

    private func finishRead() {
        request = nil
        if refreshAfterReply {
            refreshAfterReply = false
            read()
        }
    }

    /// A policy result carries its own membership head, independently of a membership_head announcement.
    private func checkHead(_ json: String) throws {
        let envelope = try RawFields.read(Data(json.utf8))
        guard let body = envelope.values["data"], let raw = try RawFields.read(body).values["head"] else {
            throw RemoteChannelError.invalidInput
        }
        let fields = try RawFields.read(raw)
        guard fields.values["seq"] == Data(String(head.seq).utf8), fields.string("hash") == head.hash else {
            throw RemoteChannelError.staleLink
        }
    }

    @discardableResult public func receive(_ event: ClientEvent) throws -> Bool {
        switch event {
        case let .hostPolicy(re, mutation, outcome, value, revision, state, observed, json):
            guard observed == "ready" || observed == "not_ready", re == request, mutation == nil else { return false }
            try checkHead(json)
            policy = nil
            if now() < deadline, !refreshAfterReply, revision >= revisionFloor {
                revisionFloor = revision
                if outcome == "current", state == "durable" { policy = Policy(relayOnly: value, revision: revision) }
            }
            finishRead()
        case let .hostPolicyChanged(_, revision, _, observed, json):
            guard observed == "ready" || observed == "not_ready" else { return false }
            try checkHead(json)
            guard revision >= revisionFloor else { return false }
            revisionFloor = revision
            policy = nil
            if request != nil { refreshAfterReply = true } else { read() }
        case let .error(_, re?, _, _) where re == request:
            finishRead()
        default: return false
        }
        return true
    }
}
