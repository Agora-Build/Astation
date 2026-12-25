import AtemClient
import Foundation

public enum RemoteManagerReviewError: LocalizedError, Equatable {
    /// An approval won, but the device's manager role isn't on the list and this phone couldn't add it. The device
    /// requests a new code.
    case notFinished(name: String, reason: String?)
    /// A denial lost to an approval whose role isn't on the list. Only an approving owner adds the role.
    case alreadyApproved(name: String)
    /// The device is a manager, but its handoff wasn't stored. The phone sends it by itself (`handOnKeys`).
    case keysNotSent(name: String)
    /// The device is a manager, but this phone doesn't hold every current account key to hand it.
    case keysNotHeld(name: String)

    public var errorDescription: String? {
        switch self {
        case .notFinished(let name, let reason):
            return "The approval for \(name) couldn't be finished, so it can't manage this account yet. " +
                (reason.map { $0 + " " } ?? "") + "On that device, request a new code."
        case .alreadyApproved(let name):
            return "\(name) was already approved, so it wasn't denied. It can't manage this account until its manager " +
                "access is added."
        case .keysNotSent(let name):
            return "\(name) is now a manager, but its account keys weren't sent yet. This phone sends them by itself."
        case .keysNotHeld(let name):
            return "\(name) is now a manager, but this phone doesn't hold the current account keys. " +
                "They arrive by themselves once Astation is open on another manager."
        }
    }
}

enum RemotePhoneManagerHandoffError: Error, Equatable {
    /// A manager needs a handoff, but this phone doesn't hold every key of the newest `k_backup`.
    case keysNotHeld
}

/// A manager phone's sealed handoffs (designs/protocol/mobile-device-enrollment.md, "Activating a promoted manager"):
/// every current account key it holds, its custody copies and its credential keys, sealed to another
/// manager as a Mac seals them. Another manager's handoff at the Station is left alone, since a Mac's may carry
/// custody copies this phone couldn't read; only a phone that signed the account's credentials seals over it, because
/// it may hold keys the target can get from no one else. This phone's own is sealed again once what it would send
/// changes.
@MainActor
struct RemotePhoneManagerHandoffs {
    let identity: RemoteAppleDeviceIdentity
    let transport: RemoteRecoveryHTTP
    /// Every key of `log`'s newest `k_backup`, its first kid first, or none without one. Nil when this phone doesn't
    /// hold them all.
    let keys: (MembershipLog) async throws -> [AccountKey]?
    let handover: (MembershipLog) async throws -> RemoteCustodyHanding?
    /// This phone's credential keys (`RemoteCredentialCustodian.handing`), or nil when it holds none.
    let credentials: (MembershipLog) async throws -> RemoteCredentialHanding?
    /// The marker this phone last sealed a target's handoff under, and saving it.
    let sealed: (String) throws -> String?
    let record: (String, String) throws -> Void

    /// What a handoff from this phone carries apart from its custody copies: the account keys, which a new
    /// `k_backup` changes, and its credential keys by their digest.
    static func marker(_ log: MembershipLog, credentials: RemoteCredentialKeySet?) -> String {
        let keys = log.kBackup()?.backupHash ?? "none"
        return credentials.map { keys + "+" + $0.digest } ?? keys
    }

    /// Hands each of `targets` that is another current manager one sealed at `log`'s verified head, when the Station
    /// holds none for it, or this phone hasn't sealed it one under this marker and the Station's is this phone's or
    /// this phone signed the credentials. Returns those handed to.
    func handOff(to targets: [String], log: MembershipLog, check: () throws -> Void) async throws -> [String] {
        let signer = identity.publicIdentity.deviceID
        let handing = try await credentials(log)
        try check()
        let credentials = handing?.keys
        let marker = Self.marker(log, credentials: credentials)
        var contents: (keys: [AccountKey], handover: RemoteCustodyHanding?)?
        var sent: [String] = []
        for target in targets where target != signer && RemoteManagerHandoff.isManager(target, in: log) {
            try check()
            if let held = try await transport.managerHandoff(log: log, target: target) {
                guard held.signer == signer || handing?.own == true, try sealed(target) != marker else { continue }
            }
            try check()
            if contents == nil {
                guard let keys = try await keys(log) else { throw RemotePhoneManagerHandoffError.keysNotHeld }
                // Read once for every target at this head.
                let handover = try await handover(log)
                try check()
                contents = (keys, handover)
            }
            guard let contents else { continue }
            let bridging = try contents.handover?.bridges(to: target, log: log) ?? .none
            let fitted = try RemoteManagerHandoff.fit(bridging.bridges, keys: contents.keys, credentials: credentials)
            let handoff = try RemoteManagerHandoff.seal(log: log, signer: signer, target: target, keys: contents.keys,
                custody: fitted.bridges, credentials: credentials) { try identity.signManagerHandoff($0, log: log) }
            try check()
            do { try await transport.publishManagerHandoff(handoff, log: log) }
            catch RemoteDeviceEnrollmentTransportError.conflict {
                // Another manager handed off first, at a newer head; anything else is a list that moved.
                guard try await transport.managerHandoff(log: log, target: target) != nil else {
                    throw RemoteRecoveryError.requiresReview
                }
                continue
            }
            try record(target, marker)
            sent.append(target)
        }
        return sent
    }
}

/// A manager phone's answer to another device's manager request, as the Mac's reviewer gives it
/// (designs/protocol/mobile-device-enrollment.md, "Activating a promoted manager"). An approval publishes the role;
/// `RemotePhoneManagerHandoffs` then hands the device the account keys.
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
            throw RemoteManagerReviewError.alreadyApproved(name: review.name)
        }
        guard let member = log.member(deviceId: review.target), member.kind == "native", member.status == .active,
              !member.roles.contains("manage") else {
            throw RemoteManagerReviewError.notFinished(name: review.name, reason: nil)
        }
        let roles = Array(Set(member.roles).union(["control", "manage", "view"])).sorted()
        do {
            try await publish(.setRoles(device: review.target, roles: roles), log, confirmed)
        } catch {
            if await added() { return .approved }
            let reason = error as? RemoteRecoveryError == .requiresReview
                ? "The device list changed before its manager access was added." : error.localizedDescription
            throw RemoteManagerReviewError.notFinished(name: review.name, reason: reason)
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
