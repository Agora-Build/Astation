import AtemClient
import Foundation

public enum RemotePhoneManagerReviewError: LocalizedError, Equatable {
    /// An approval won, but the device's manager role isn't on the list and this phone couldn't add it. The device
    /// requests a new code.
    case notFinished(name: String, reason: String?)
    /// A denial lost to an approval whose role isn't on the list. Only an approving owner adds the role.
    case alreadyApproved(name: String)

    public var errorDescription: String? {
        switch self {
        case .notFinished(let name, let reason):
            return "The approval for \(name) couldn't be finished, so it can't manage this account yet. " +
                (reason.map { $0 + " " } ?? "") + "On that device, request a new code."
        case .alreadyApproved(let name):
            return "\(name) was already approved, so it wasn't denied. It can't manage this account until its manager " +
                "access is added."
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

    typealias Publish = (_ change: RemotePhoneMemberDecision, _ reviewed: MembershipLog, _ confirmation: HostClock?)
        async throws -> Void

    /// `membership` refreshes the list and requires this device to be a current manager of it. `publish` publishes a
    /// list change at `reviewed`'s head, reusing `confirmation` while it still covers the change and otherwise asking
    /// the owner again, and returns once the entry is on the verified list.
    func decide(_ review: RemoteManagerAccessReview, code: String?, current: () -> Bool, confirm: () async -> Bool,
        membership: () async throws -> MembershipLog, publish: Publish) async throws -> RemoteManagerAccessState {
        func check() throws {
            try Task.checkCancellation()
            guard current() else { throw AccountLoginError.changed }
        }
        guard review.manager == identity.publicIdentity.deviceID, review.station == transport.controlStationOrigin else {
            throw AccountLoginError.changed
        }
        func settle(_ winner: RemoteManagerAccessState, at log: MembershipLog,
            confirmed: HostClock?) async throws -> RemoteManagerAccessState {
            guard winner == .approved else { return winner }
            return try await finish(review, code: code, at: log, confirmed: confirmed, membership: membership,
                publish: publish)
        }
        let log = try await membership()
        try check()
        // The role closed the request when it was added, whichever approval added it.
        if Self.holdsManage(review.target, in: log) { return .approved }
        if let winner = try await transport.managerAccessResult(for: review, log: log) {
            return try await settle(winner, at: log, confirmed: nil)
        }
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
        if let winner = try await transport.managerAccessResult(for: review, log: latest) {
            return try await settle(winner, at: latest, confirmed: confirmed)
        }
        try check()
        guard now().wallMs < review.expires else { throw RemoteDeviceEnrollmentTransportError.closed }
        let signature = try identity.signManagerDecision(decision, log: latest)
        try check()
        let result = try await transport.submitManagerDecision(decision, for: review, signature: signature, log: latest)
        return try await settle(result, at: latest, confirmed: confirmed)
    }

    /// An approval verified at `log`'s head adds the device only once its role is on the list. Any current manager
    /// may publish the role, whichever manager won, so an approving phone finishes a promotion a lost reply or another
    /// manager left unpublished. The device is reported added only when the list shows the role.
    private func finish(_ review: RemoteManagerAccessReview, code: String?, at log: MembershipLog, confirmed: HostClock?,
        membership: () async throws -> MembershipLog, publish: Publish) async throws -> RemoteManagerAccessState {
        func added() async -> Bool {
            guard let list = try? await membership() else { return false }
            return Self.holdsManage(review.target, in: list)
        }
        // The owner denied here: their confirmation never publishes a role.
        guard code != nil else {
            if await added() { return .approved }
            throw RemotePhoneManagerReviewError.alreadyApproved(name: review.name)
        }
        guard let member = log.member(deviceId: review.target), member.kind == "native", member.status == .active,
              !member.roles.contains("manage") else {
            throw RemotePhoneManagerReviewError.notFinished(name: review.name, reason: nil)
        }
        let roles = Array(Set(member.roles).union(["control", "manage", "view"])).sorted()
        do {
            try await publish(.setRoles(device: review.target, roles: roles), log, confirmed)
        } catch {
            if await added() { return .approved }
            let reason = error as? RemoteRecoveryError == .requiresReview
                ? "The device list changed before its manager access was added." : error.localizedDescription
            throw RemotePhoneManagerReviewError.notFinished(name: review.name, reason: reason)
        }
        return .approved
    }

    static func holdsManage(_ device: String, in log: MembershipLog) -> Bool {
        guard let member = log.member(deviceId: device) else { return false }
        return member.kind == "native" && member.status == .active && member.roles.contains("manage")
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
