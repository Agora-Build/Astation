import AtemClient
import Foundation

public enum RemotePhoneManagerReviewError: LocalizedError, Equatable {
    /// The request was approved, but this phone couldn't publish the role. The device can request again.
    case roleNotPublished(name: String, reason: String)

    public var errorDescription: String? {
        switch self {
        case .roleNotPublished(let name, let reason):
            return "You approved \(name), but this phone couldn't publish its manager access. \(reason) " +
                "On that device, request a new code and approve it again."
        }
    }
}

/// A manager phone's answer to another device's manager request, as the Mac's reviewer gives it
/// (designs/protocol/mobile-device-enrollment.md, "Activating a promoted manager"). A phone publishes the role but
/// doesn't seal a handoff: the promoted device gets the account keys from a Mac manager.
@MainActor
struct RemotePhoneManagerReview {
    let identity: RemoteAppleDeviceIdentity
    let transport: RemoteRecoveryHTTP
    let now: () -> HostClock

    typealias Publish = (_ change: RemotePhoneMemberDecision, _ reviewed: MembershipLog, _ confirmation: HostClock)
        async throws -> Void

    /// `membership` refreshes the list and requires this device to be a current manager of it. `publish` publishes a
    /// list change at `reviewed`'s head, reusing `confirmation` while it still covers the change and otherwise asking
    /// the owner again.
    func decide(_ review: RemoteManagerAccessReview, code: String?, current: () -> Bool, confirm: () async -> Bool,
        membership: () async throws -> MembershipLog, publish: Publish) async throws -> RemoteManagerAccessState {
        func check() throws {
            try Task.checkCancellation()
            guard current() else { throw AccountLoginError.changed }
        }
        guard review.manager == identity.publicIdentity.deviceID, review.station == transport.controlStationOrigin else {
            throw AccountLoginError.changed
        }
        let log = try await membership()
        try check()
        if let winner = try await transport.managerAccessResult(for: review, log: log) { return winner }
        try check()
        // A wrong code fails here, before the owner is asked or anything is sent.
        let decision = try review.prepare(code: code, log: log, now: now().wallMs) { try identity.sharedSecret(peer: $0) }
        guard await confirm() else { throw RemoteRecoveryError.confirmationRequired }
        let confirmed = now()
        try check()
        let latest = try await membership()
        guard latest.genesisHash() == log.genesisHash(), latest.head() == log.head() else {
            throw RemoteRecoveryError.requiresReview
        }
        if let winner = try await transport.managerAccessResult(for: review, log: latest) { return winner }
        try check()
        guard now().wallMs < review.expires else { throw RemoteDeviceEnrollmentTransportError.closed }
        let signature = try identity.signManagerDecision(decision, log: latest)
        try check()
        let result = try await transport.submitManagerDecision(decision, for: review, signature: signature, log: latest)
        // Any current manager may publish the role once a request is approved, whichever manager won.
        guard result == .approved, code != nil else { return result }
        guard let member = latest.member(deviceId: review.target) else { throw RemoteRecoveryError.requiresReview }
        let roles = Array(Set(member.roles).union(["control", "manage", "view"])).sorted()
        do {
            try await publish(.setRoles(device: review.target, roles: roles), latest, confirmed)
        } catch {
            if let list = try? await membership(), RemoteManagerHandoff.isManager(review.target, in: list) { return result }
            throw RemotePhoneManagerReviewError.roleNotPublished(name: review.name, reason: error.localizedDescription)
        }
        return result
    }
}

/// Polls a manager phone's inbox while the app is in front and keeps the requests a phone shows a notice for now
/// (designs/protocol/mobile-device-enrollment.md, "Routing manager request notices").
@MainActor
public final class RemotePhoneManagerNotices {
    public static let pollInterval: TimeInterval = 10
    public static let maximumPollInterval: TimeInterval = 60
    private let read: @MainActor () async throws -> RemoteManagerInbox
    private let changed: @MainActor () -> Void
    private let pause: (TimeInterval) async -> Void
    private var polling: Task<Void, Never>?
    /// Changes on stop and refresh, so a reply still in flight shows nothing.
    private var generation = UUID()
    private var failures = 0
    /// Verified, undecided requests due on a phone at the latest reply.
    public private(set) var due: [RemoteManagerAccessReview] = []

    public init(read: @escaping @MainActor () async throws -> RemoteManagerInbox, changed: @escaping @MainActor () -> Void,
        pause: @escaping (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }) {
        self.read = read
        self.changed = changed
        self.pause = pause
    }

    public var isPolling: Bool { polling != nil }

    public func start() {
        guard polling == nil else { return }
        failures = 0
        let pause = self.pause
        polling = Task { [weak self] in
            while !Task.isCancelled {
                guard let delay = await self?.poll() else { return }
                await pause(delay)
            }
        }
    }

    /// Polls again now, as after the owner answered a request. The notices stay until the reply.
    public func refresh() {
        guard polling != nil else { return }
        polling?.cancel()
        polling = nil
        generation = UUID()
        start()
    }

    /// The app left the front, the account or list changed, or this phone stopped managing: the notices clear.
    public func stop() {
        polling?.cancel()
        polling = nil
        generation = UUID()
        show([])
    }

    /// One poll; returns the delay before the next. Failures keep the notices and back off up to a minute.
    @discardableResult
    public func poll() async -> TimeInterval {
        let epoch = generation
        do {
            let inbox = try await read()
            guard generation == epoch else { return Self.pollInterval }
            failures = 0
            show(inbox.due(desktop: false))
            // Station's clock decides when a notice is due; asking again then keeps its 60 s boundary within a poll.
            guard let wait = inbox.nextDue(desktop: false) else { return Self.pollInterval }
            return min(Self.pollInterval, max(0.25, TimeInterval(wait) / 1000))
        } catch {
            guard generation == epoch else { return Self.pollInterval }
            failures += 1
            return min(Self.pollInterval * pow(2, Double(min(failures, 3))), Self.maximumPollInterval)
        }
    }

    private func show(_ requests: [RemoteManagerAccessReview]) {
        guard requests != due else { return }
        due = requests
        changed()
    }
}
