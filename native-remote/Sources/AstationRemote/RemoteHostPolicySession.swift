import AtemClient
import Foundation

/// Reconciles one host on the same authenticated attachment that carries its agent traffic.
@MainActor
public final class RemoteHostPolicySession {
    public struct Policy: Equatable {
        public let relayOnly: Bool
        public let revision: UInt64
    }

    struct Mutation: Codable, Equatable {
        let id: String
        let value: Bool
        let revision: UInt64
        let fence: UInt64?
    }

    enum Progress: Codable, Equatable {
        case pending(Mutation)
        case aligned(UInt64)
        case confirmed(revision: UInt64, clearedFence: UInt64?)
        case conflict
    }

    struct Review {
        let id: UUID
        let value: Bool
        let verifiedPin: Bool
        let progress: Progress?
        let fence: UInt64?
    }

    public struct Journal {
        let load: () throws -> Review?
        let save: (Review, Progress) throws -> Void
    }

    private struct Request {
        let wire: String
        let decision: UUID?
        let mutation: Mutation?
        let deadline: TimeInterval
    }

    private let head: LogHead
    private let journal: Journal
    private let send: (RemoteAgentOperation) throws -> String
    private let now: () -> TimeInterval
    private var request: Request?
    var awaitingReply: Bool { request != nil }
    private var retryAt: TimeInterval?
    private var retries = 0
    private var refreshAfterReply = false
    private var revisionFloor: UInt64 = 0
    public private(set) var policy: Policy?
    public private(set) var notice: String?
    public private(set) var confirmedDecision: UUID?

    public init(head: LogHead, journal: Journal, now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        send: @escaping (RemoteAgentOperation) throws -> String) {
        self.head = head
        self.journal = journal
        self.now = now
        self.send = send
    }

    public func read() {
        retries = 0
        if request != nil { refreshAfterReply = true; return }
        startRead()
    }

    private func startRead() {
        refreshAfterReply = false
        retryAt = nil
        policy = nil
        confirmedDecision = nil
        notice = nil
        do {
            let review = try journal.load()
            let wire = try send(.hostPolicyGet(desired: review?.value ?? true))
            request = Request(wire: wire, decision: review?.id, mutation: nil, deadline: now() + 15)
        } catch { unavailable() }
    }

    private func unavailable() {
        retryLater()
        notice = "Could not check the saved policy and host connection. Refresh to retry."
    }

    private func retryLater() {
        policy = nil
        confirmedDecision = nil
        notice = "The host has not confirmed the policy. Refresh to retry."
        if retries < 3 {
            retryAt = now() + Double(1 << retries)
            retries += 1
        }
    }

    @discardableResult public func tick() -> Bool {
        if let request, now() >= request.deadline {
            self.request = nil
            retryLater()
            return true
        }
        if let retryAt, now() >= retryAt { startRead(); return true }
        return false
    }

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

    private func conflict(_ review: Review) throws {
        if review.progress != .conflict { try journal.save(review, .conflict) }
        notice = "Another policy decision conflicts with this request. Review Host connections again."
    }

    private func transmit(_ mutation: Mutation, review: Review) throws {
        let pending = Progress.pending(mutation)
        if review.progress != pending { try journal.save(review, pending) }
        let wire = try send(.hostPolicyRetry(relayOnly: mutation.value, request: mutation.id, expectedRevision: mutation.revision))
        request = Request(wire: wire, decision: review.id, mutation: mutation, deadline: now() + 15)
        policy = nil
    }

    private func reconcile(_ review: Review, policy reported: Policy, ready: Bool) throws {
        var clearedFence: UInt64?
        switch review.progress {
        case .pending(let original):
            try transmit(original, review: review)
            return
        case .conflict:
            try conflict(review)
            return
        case .aligned(let revision):
            guard reported.relayOnly, reported.revision == revision else { try conflict(review); return }
        case .confirmed(let revision, let cleared):
            guard reported.relayOnly == review.value, reported.revision >= revision else { try conflict(review); return }
            clearedFence = cleared
        case nil: break
        }
        let fence = review.fence
        let mustClear = !review.value && fence.map { latest in clearedFence.map { $0 < latest } ?? true } == true
        if reported.relayOnly == review.value && !mustClear {
            guard ready else { retryLater(); return }
            let completed = Progress.confirmed(revision: reported.revision, clearedFence: clearedFence)
            if review.progress != completed { try journal.save(review, completed) }
            confirmedDecision = review.id
            return
        }
        // A false policy already at the route fence must advance through true before a newer false can clear it.
        let align = mustClear && !reported.relayOnly && fence.map { reported.revision <= $0 } == true
        let mutation = Mutation(id: UUID().uuidString.lowercased(), value: align || review.value,
            revision: reported.revision, fence: fence)
        try transmit(mutation, review: review)
    }

    @discardableResult public func receive(_ event: ClientEvent) throws -> Bool {
        switch event {
        case let .hostPolicyChanged(_, revision, _, observed, json):
            guard observed == "ready" || observed == "not_ready", revision >= revisionFloor else { return false }
            try checkHead(json)
            revisionFloor = revision
            confirmedDecision = nil
            policy = nil
            if request != nil { refreshAfterReply = true } else { startRead() }
        case let .error(code, re?, _, _) where re == request?.wire:
            request = nil
            policy = nil
            if refreshAfterReply { startRead() }
            else if code == "busy" { retryLater() }
            else { notice = "Atem refused the policy request. Review manager access and refresh." }
        case let .hostPolicy(re, mutationID, outcome, value, revision, state, observed, json):
            guard let sent = request, sent.wire == re, sent.mutation?.id == mutationID,
                  observed == "ready" || observed == "not_ready" else { return false }
            try checkHead(json)
            request = nil
            policy = nil
            guard now() < sent.deadline else { retryLater(); return true }
            do {
                let review = try journal.load()
                guard review?.id == sent.decision else { startRead(); return true }
                if let review, !review.verifiedPin {
                    if sent.mutation == nil, outcome == "current", state == "durable", !refreshAfterReply, revision >= revisionFloor {
                        revisionFloor = revision
                        policy = Policy(relayOnly: value, revision: revision)
                    }
                    notice = "This phone needs the verified pairing for this host to apply the request."
                    return true
                }
                if let review, let mutation = sent.mutation {
                    guard review.progress == .pending(mutation) else { startRead(); return true }
                    if outcome == "superseded" || outcome == "conflict" { try conflict(review); return true }
                }
                guard state == "durable", outcome != "uncertain", outcome != "save_failed" else { retryLater(); return true }
                if revision < revisionFloor { retryLater(); return true }
                revisionFloor = revision
                let reported = Policy(relayOnly: value, revision: revision)
                if let mutation = sent.mutation, let review {
                    let expectedRevision = outcome == "unchanged" ? mutation.revision : mutation.revision &+ 1
                    guard observed == "ready", ["committed", "unchanged"].contains(outcome), value == mutation.value,
                          revision >= mutation.revision, revision == expectedRevision else {
                        try conflict(review); return true
                    }
                    if value != review.value {
                        try journal.save(review, .aligned(revision))
                        startRead()
                    } else {
                        try journal.save(review, .confirmed(revision: revision, clearedFence: mutation.fence))
                        if refreshAfterReply || review.fence != mutation.fence { startRead() }
                        else { policy = reported; confirmedDecision = review.id }
                    }
                } else if refreshAfterReply { startRead() }
                else if outcome == "current" {
                    policy = reported
                    if let review { try reconcile(review, policy: reported, ready: observed == "ready") }
                } else { retryLater() }
            } catch { unavailable() }
        default: return false
        }
        return true
    }
}
