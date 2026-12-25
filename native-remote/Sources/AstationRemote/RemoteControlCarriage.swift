import AtemClient
import Foundation

/// Carries signed membership to a host whose device list is behind.
@MainActor
public final class RemoteControlCarriage {
    private struct Pending {
        let id: String
        let through: UInt64
        let deadline: UInt64
    }

    private let log: MembershipLog
    private let hostID: String
    private let send: (RemoteAgentOperation) throws -> String
    private let failed: () -> Void
    private let now: () -> UInt64
    private var head: LogHead?
    private var active = false
    private var pending: Pending?
    private var retryAt: UInt64 = 0
    private var timer: Task<Void, Never>?

    public init(log: MembershipLog, hostID: String,
        send: @escaping (RemoteAgentOperation) throws -> String, failed: @escaping () -> Void,
        now: @escaping () -> UInt64 = { RemoteVerifierSigningGate.evidenceTimeMilliseconds() }) {
        self.log = log.snapshot()
        self.hostID = hostID
        self.send = send
        self.failed = failed
        self.now = now
    }

    deinit { timer?.cancel() }

    public func welcomed(_ welcome: WelcomeInfo, automaticTimer: Bool = true) {
        guard !active, welcome.clientKind == "native", welcome.accountId == log.accountId(),
              welcome.atemDeviceId == hostID, welcome.hostTrustGen == log.host(hostId: hostID)?.hostTrustGen,
              welcome.features.contains("host.delegated") || welcome.features.contains("host.senders") else { return }
        head = welcome.head
        active = true
        refresh()
        if automaticTimer && active {
            timer = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
                    guard let self, self.active else { return }
                    if self.pending != nil || self.retryAt > 0 { self.refresh() }
                }
            }
        }
    }

    public func disconnect() {
        active = false
        timer?.cancel(); timer = nil
        pending = nil
        retryAt = 0
    }

    public func refresh() {
        guard active else { return }
        if let pending {
            if now() >= pending.deadline { stop() }
            return
        }
        guard now() >= retryAt, let head else { return }
        retryAt = 0
        do {
            let relation = try log.relation(head: head)
            guard relation == .same || relation == .hostBehind else { throw RemoteChannelError.staleLink }
            guard relation == .hostBehind else { return }
            var entries: [String] = []
            var bytes = 256
            for entry in log.entriesAfter(seq: head.seq).prefix(64) {
                let size = entry.utf8.count + 1
                if bytes + size > 262_144 { break }
                entries.append(entry); bytes += size
            }
            guard !entries.isEmpty else { throw RemoteChannelError.invalidInput }
            let id = try send(.membership(entries))
            pending = Pending(id: id, through: head.seq + UInt64(entries.count), deadline: try deadline())
        } catch { stop() }
    }

    /// Consume only events emitted by the shared channel core, after strict validation/correlation.
    @discardableResult
    public func receiveVerified(_ event: ClientEvent) -> Bool {
        guard active else { return false }
        switch event {
        case .membershipHead(let re, let received, _):
            // The host gates native work on this channel's own carriage. Announcements
            // from another carrier cannot prove that our outstanding page was applied.
            guard let pending, re == pending.id else { return false }
            do {
                let relation = try log.relation(head: received)
                guard relation == .same || relation == .hostBehind else {
                    // The connection handles a newer or conflicting head by refreshing membership.
                    disconnect()
                    return false
                }
                guard let head, received.seq >= head.seq else { throw RemoteChannelError.staleLink }
                self.head = received
                self.pending = nil
                if received.seq < pending.through { retryAt = try now().adding(5_000) }
                refresh()
            } catch { stop() }
            return false
        case .error(_, let re, _, _):
            guard let pending, re == pending.id else { return false }
            self.pending = nil
            do { retryAt = try now().adding(5_000) } catch { stop() }
            return true
        default: return false
        }
    }

    private func deadline() throws -> UInt64 { try now().adding(30_000) }

    private func stop() {
        disconnect()
        failed()
    }
}

private extension UInt64 {
    func adding(_ interval: UInt64) throws -> UInt64 {
        let value = addingReportingOverflow(interval)
        guard !value.overflow else { throw RemoteChannelError.deadlineExceeded }
        return value.partialValue
    }
}
