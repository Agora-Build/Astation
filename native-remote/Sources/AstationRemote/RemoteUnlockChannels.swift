import AtemClient
import Foundation

/// A channel to a host that reads and answers its unlocks.
@MainActor
public protocol RemoteUnlockChannel: AnyObject {
    /// The operation's id, or nil when it wasn't sent.
    func sendUnlock(_ operation: RemoteAgentOperation) -> String?
    func close()
}

/// The channels an app opens by itself while an unlock that may need nobody waits on a host it has no channel to. The
/// owner isn't asked, so each carries `unlock_get` and `unlock_answer` and nothing else (`RemoteAgentChannel.unlockOnly`),
/// whatever the owner does goes over another, and it closes once the unlock ended or needs a person.
@MainActor
public final class RemoteUnlockChannels {
    public typealias Open = @MainActor (_ host: String, _ events: @escaping @MainActor (RemoteAgentChannel.Event) -> Void)
        async throws -> RemoteUnlockChannel

    public struct Environment {
        public var open: Open
        /// The hinted unlocks on `host` that may still be answered with nobody asked (`RemoteUnlockCustodian.needsChannel`).
        public var waiting: @MainActor (_ host: String) -> [String: UnlockPlain]
        /// Whether the app has a channel to `host` anyway: its unlocks go there.
        public var hasChannel: @MainActor (_ host: String) -> Bool
        public var pending: @MainActor (UnlockPendingInfo, _ host: String) -> Void
        public var result: @MainActor (UnlockResultInfo, _ host: String) -> Void
        /// The channel to `host` closed with an unlock still on it.
        public var lost: @MainActor (_ host: String) -> Void
        public var wall: () -> UInt64

        public init(open: @escaping Open, waiting: @escaping @MainActor (String) -> [String: UnlockPlain],
            hasChannel: @escaping @MainActor (String) -> Bool, pending: @escaping @MainActor (UnlockPendingInfo, String) -> Void,
            result: @escaping @MainActor (UnlockResultInfo, String) -> Void, lost: @escaping @MainActor (String) -> Void,
            wall: @escaping () -> UInt64) {
            self.open = open; self.waiting = waiting; self.hasChannel = hasChannel; self.pending = pending
            self.result = result; self.lost = lost; self.wall = wall
        }
    }

    private final class Entry {
        var channel: RemoteUnlockChannel?
        var ready = false
        /// Unlocks fetched here, with their `unlock_get`'s id.
        var asked: [String: String] = [:]
        /// When the answers whose `unlock_result` hasn't come were sent.
        var answering: [String: UInt64] = [:]
        /// The host answered here: a close after that isn't backed off.
        var answered = false
        /// `unlock_get`s refused in a row, and when to ask again.
        var refusals = 0
        var retryAt: UInt64 = 0
    }

    /// How long an answer holds the channel open for the host's `unlock_result`.
    static let patience: UInt64 = 30_000
    private let env: Environment
    private var entries: [String: Entry] = [:]
    /// When a host whose channel failed may be tried again.
    private var retries: [String: (failures: Int, at: UInt64)] = [:]

    public init(environment: Environment) { env = environment }

    public var hosts: [String] { Array(entries.keys) }
    public func isReady(_ host: String) -> Bool { entries[host]?.ready == true }

    /// Opens, uses or closes the channel to `host`, as what waits there calls for: at each hint, poll, prompt and result.
    public func update(_ host: String) {
        let waiting = env.waiting(host), now = env.wall()
        guard let entry = entries[host] else {
            if waiting.isEmpty { retries[host] = nil }
            else if !env.hasChannel(host), (retries[host]?.at ?? 0) <= now { open(host) }
            return
        }
        entry.answering = entry.answering.filter { now < $0.value + Self.patience }
        guard !waiting.isEmpty || !entry.answering.isEmpty else {
            entries[host] = nil
            entry.channel?.close()
            return
        }
        guard entry.ready, let channel = entry.channel, entry.retryAt <= now else { return }
        for (unlockID, hinted) in waiting where entry.asked[unlockID] == nil {
            entry.asked[unlockID] = channel.sendUnlock(.unlockGet(unlockID: unlockID, hinted: hinted))
        }
    }

    /// Closes the channel to `host` once nothing there needs it. It never opens one, unlike `update`.
    public func release(_ host: String) {
        if entries[host] != nil { update(host) }
    }

    /// False with no channel opened here to `host`.
    public func answer(_ host: String, unlockID: String, _ body: UnlockAnswerBody) -> Bool {
        guard let entry = entries[host], entry.ready,
              entry.channel?.sendUnlock(.unlockAnswer(unlockID: unlockID, body: body)) != nil else { return false }
        entry.answering[unlockID] = env.wall()
        return true
    }

    public func closeAll() {
        let closing = entries.values
        entries = [:]
        for entry in closing { entry.channel?.close() }
    }

    private func open(_ host: String) {
        let entry = Entry(), open = env.open
        entries[host] = entry
        Task { @MainActor [weak self, entry] in
            do {
                let channel = try await open(host) { [weak self, weak entry] event in
                    guard let self, let entry, self.entries[host] === entry else { return }
                    self.received(event, host: host, entry: entry)
                }
                guard let self, self.entries[host] === entry else { return channel.close() }
                entry.channel = channel
                self.update(host)
            } catch {
                guard let self, self.entries[host] === entry else { return }
                self.entries[host] = nil
                // While nothing may be signed (the device locked, the app away), the next poll tries.
                if !(error is RemoteOwnerAuthenticationError) { self.backOff(host) }
            }
        }
    }

    private func received(_ event: RemoteAgentChannel.Event, host: String, entry: Entry) {
        switch event {
        case .ready(let info):
            guard unlockAllowed(features: info.features) else {
                entries[host] = nil
                entry.channel?.close()
                return backOff(host)
            }
            entry.ready = true
            update(host)
        case .update(.family("session", let op?, let json)) where op == "unlock_pending":
            guard let pending = try? unlockPendingRead(messageJson: json), let hinted = env.waiting(host)[pending.unlockId],
                  (try? unlockPendingMatches(pending: pending, hinted: hinted)) == true else { return }
            entry.answered = true
            entry.refusals = 0
            retries[host] = nil
            env.pending(pending, host)
        case .update(.family("session", let op?, let json)) where op == "unlock_result":
            guard let result = try? unlockResultRead(messageJson: json) else { return }
            entry.answered = true
            entry.answering[result.unlockId] = nil
            env.result(result, host)
            update(host)
        case .update(.error(_, let re?, _, _)):
            // A refused `unlock_get` (`busy`, say) is asked again after a backoff.
            guard let unlockID = entry.asked.first(where: { $0.value == re })?.key else { return }
            entry.asked[unlockID] = nil
            entry.refusals += 1
            entry.retryAt = env.wall() + Self.delay(entry.refusals)
        case .closed:
            entries[host] = nil
            if !entry.answered { backOff(host) }
            env.lost(host)
        default: break
        }
    }

    private func backOff(_ host: String) {
        let failures = (retries[host]?.failures ?? 0) + 1
        retries[host] = (failures, env.wall() + Self.delay(failures))
    }

    /// 10 seconds, doubled with each failure up to a minute.
    private static func delay(_ failures: Int) -> UInt64 { min(5_000 << UInt64(min(failures, 4)), 60_000) }
}
