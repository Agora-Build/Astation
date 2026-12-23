import Darwin
import Foundation

/// A host row's status, the same five on the Mac, iPhone and Android.
public enum RemoteHostStatus: String, Sendable, CaseIterable {
    case connected, connecting, disconnected, available, offline

    /// `failed`: this app's last attempt failed or its session ended with an error, other than the owner not
    /// confirming. `present`: Station, or the app's own link, reaches the host now; nil until Station first
    /// answers, when a host that no session decides shows no status rather than Offline.
    public init?(open: Bool, opening: Bool, failed: Bool, present: Bool?) {
        if open { self = .connected }
        else if opening { self = .connecting }
        else if let present { self = !present ? .offline : failed ? .disconnected : .available }
        else { return nil }
    }
}

/// Station's answer to which listed hosts a channel would reach now, polled every 15 s while the app shows a
/// host list in front. A failed poll keeps the last answer for 60 s from when it was asked; after that, or after
/// a failed first ask, no host is present. Before any answer or failure, presence is unknown.
@MainActor
public final class RemoteHostPresence {
    public static let pollInterval: UInt64 = 15_000
    public static let answerLifetime: UInt64 = 60_000
    private let read: @MainActor () async throws -> Set<String>
    private let changed: @MainActor () -> Void
    private let now: () -> UInt64
    private let pause: (UInt64) async -> Void
    private var polling: Task<Void, Never>?
    private var reading = false
    private var attemptedAt: UInt64?
    private var answer: (hosts: Set<String>, at: UInt64)?
    private var lastAskFailed = false
    private var announced: Set<String>?

    /// `now` is monotonic milliseconds that keep counting while the device sleeps.
    public init(read: @escaping @MainActor () async throws -> Set<String>, changed: @escaping @MainActor () -> Void,
        now: @escaping () -> UInt64 = { clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1_000_000 },
        pause: @escaping (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0 * 1_000_000) }) {
        self.read = read
        self.changed = changed
        self.now = now
        self.pause = pause
    }

    public var isPolling: Bool { polling != nil }

    /// Whether Station reaches `host`: nil until an answer within its lifetime or a failed ask says.
    public func present(_ host: String) -> Bool? { known ? current.contains(host) : nil }

    public func start() {
        guard polling == nil else { return }
        let pause = self.pause
        polling = Task { [weak self] in
            while !Task.isCancelled {
                guard let delay = await self?.poll() else { return }
                await pause(delay)
            }
        }
    }

    /// Stops polling; the last answer still lapses 60 s after it was asked.
    public func stop() {
        polling?.cancel()
        polling = nil
    }

    /// Asks Station unless an ask started under 15 s ago, and announces any change to the hosts present.
    /// Returns the delay before the next call: the poll interval, or sooner when the answer lapses first.
    @discardableResult
    public func poll() async -> UInt64 {
        announce()
        let started = now()
        if !reading, attemptedAt.map({ started &- $0 >= Self.pollInterval }) ?? true {
            reading = true
            attemptedAt = started
            // Not the poll's task: stopping the poll keeps an answer already on its way.
            let reply = await Task { [read] in try await read() }.result
            reading = false
            switch reply {
            case .success(let hosts): answer = (hosts, started); lastAskFailed = false
            case .failure: lastAskFailed = true
            }
            announce()
        }
        let time = now()
        var delay = attemptedAt.map { Self.pollInterval &- min(Self.pollInterval, time &- $0) } ?? Self.pollInterval
        if reading { delay = Self.pollInterval }
        if let answer, !current.isEmpty { delay = min(delay, Self.answerLifetime &- min(Self.answerLifetime, time &- answer.at)) }
        return max(delay, 250)
    }

    private var current: Set<String> {
        guard let answer, now() &- answer.at < Self.answerLifetime else { return [] }
        return answer.hosts
    }

    /// Reopening a list after its answer lapsed shows no status until the next answer, not a flash of Offline.
    private var known: Bool { lastAskFailed || answer.map { now() &- $0.at < Self.answerLifetime } == true }

    private func announce() {
        let hosts = known ? current : nil
        guard hosts != announced else { return }
        announced = hosts
        changed()
    }
}
