import AtemClient
import Foundation

/// The setup code and sealed handoff stay in the native manager's protected store.
@MainActor
public final class RemotePhoneDeviceInvitations {
    public enum Step {
        case chooseAccess
        case scan(RemoteDeviceEnrollmentInvitation)
        case compare(RemoteDeviceEnrollmentRequest, RemoteNativeEnrollment)
        case deviceIDAlreadyUsed(String)
        case approved
        case expiredPending(RemoteNativeEnrollment)
        case expiredRecorded(String)
    }

    private struct Journal: Codable {
        var session: Data?
        var review: RemoteNativeEnrollment?
        var entry: String?
    }

    private let identity: RemoteAppleDeviceIdentity
    private let issuer: String
    private let owner: String
    private let station: String
    private let mailbox: any RemoteDeviceEnrollmentTransport
    private let append: (String, AppendRequest) async throws -> RemoteRecoveryAppendReply
    private let now: () -> HostClock
    private let write: (Data) throws -> Void
    private let membership: (@escaping () -> Bool) async throws -> MembershipLog
    private let accountKeys: (MembershipLog) async throws -> [AccountKey]
    private let canSign: (MembershipLog) throws -> Void
    private var journal: Journal
    private var busy = false
    private var storageUncertain = false

    init(identity: RemoteAppleDeviceIdentity, issuer: String, owner: String, station: String,
         mailbox: any RemoteDeviceEnrollmentTransport,
         append: @escaping (String, AppendRequest) async throws -> RemoteRecoveryAppendReply,
         now: @escaping () -> HostClock, read: () throws -> Data?, write: @escaping (Data) throws -> Void,
         membership: @escaping (@escaping () -> Bool) async throws -> MembershipLog,
         accountKeys: @escaping (MembershipLog) async throws -> [AccountKey],
         canSign: @escaping (MembershipLog) throws -> Void) throws {
        self.identity = identity
        self.issuer = issuer
        self.owner = owner
        self.station = station
        self.mailbox = mailbox
        self.append = append
        self.now = now
        self.write = write
        self.membership = membership
        self.accountKeys = accountKeys
        self.canSign = canSign
        journal = try read().map { try PropertyListDecoder().decode(Journal.self, from: $0) } ?? Journal()
    }

    private func save(_ next: Journal) throws {
        guard !storageUncertain else { throw RemoteRecoveryError.storageUncertain }
        let data = try PropertyListEncoder().encode(next)
        do { try write(data) } catch {
            storageUncertain = true
            throw error
        }
        journal = next
    }

    private func saveSession(_ bytes: Data) throws {
        var next = journal
        next.session = bytes
        try save(next)
    }

    private func savedSession() throws -> RemoteDeviceEnrollmentSession? {
        try journal.session.map { try RemoteDeviceEnrollmentSession(checkpoint: $0, issuer: issuer, owner: owner,
            station: station, now: now(), persist: saveSession) }
    }

    private func check(_ current: () -> Bool) throws {
        try Task.checkCancellation()
        guard !storageUncertain else { throw RemoteRecoveryError.storageUncertain }
        guard current() else { throw AccountLoginError.changed }
    }

    private func signedRequest() throws -> AppendRequest? {
        guard !storageUncertain else { throw RemoteRecoveryError.storageUncertain }
        guard let entry = journal.entry else { return nil }
        let info = try signedObjectInfo(json: entry)
        guard let review = journal.review, info.bodyJcs == review.bodyJSON, let hash = info.entryHash,
              let fields = try JSONSerialization.jsonObject(with: Data(info.bodyJcs.utf8)) as? [String: Any],
              let seq = fields["seq"] as? UInt64, seq > 1, let previous = fields["prev_hash"] as? String,
              fields["signer"] as? String == identity.publicIdentity.deviceID else { throw RemoteRecoveryError.invalidCheckpoint }
        return AppendRequest(entryJson: entry, entryHash: hash, expected: LogHead(seq: seq - 1, hash: previous))
    }

    func hasOutstanding(in log: MembershipLog) throws -> Bool {
        guard let request = try signedRequest() else { return false }
        let entries = log.entries()
        let seq = request.expected.seq
        guard journal.review?.genesisHash == log.genesisHash(), seq <= UInt64(entries.count),
              try signedObjectInfo(json: entries[Int(seq) - 1]).entryHash == request.expected.hash else {
            throw RemoteRecoveryError.requiresReview
        }
        return log.head() == request.expected
    }

    /// Resolving a lost answer uses the entry hash at its signed position in the verified list.
    private func contains(_ request: AppendRequest, in log: MembershipLog) throws -> Bool {
        guard !(try hasOutstanding(in: log)) else { return false }
        return try signedObjectInfo(json: log.entries()[Int(request.expected.seq)]).entryHash == request.entryHash
    }

    public func read(roles: [String]? = nil, current: @escaping () -> Bool) async throws -> Step {
        guard !busy else { throw RemoteRecoveryError.busy }
        busy = true
        defer { busy = false }
        try check(current)
        var session = try savedSession()
        if let old = session, now().wallMs >= old.invitation.expires {
            if let entry = try signedRequest(), let review = journal.review {
                let log = try await membership(current)
                try check(current)
                if try hasOutstanding(in: log) { return .expiredPending(review) }
                if try contains(entry, in: log) { return .expiredRecorded(review.deviceID) }
            }
            try save(Journal())
            session = nil
        }
        if session == nil {
            guard let roles else { return .chooseAccess }
            let log = try await membership(current)
            try check(current)
            _ = try await accountKeys(log)
            try check(current)
            let invitation = try RemoteDeviceEnrollmentInvitation(issuer: issuer, owner: owner, station: station,
                log: log, manager: identity.publicIdentity.deviceID, roles: roles, now: now())
            session = try RemoteDeviceEnrollmentSession(invitation: invitation, now: now(), persist: saveSession)
        }
        guard let session, roles == nil || roles == session.invitation.roles else { throw RemoteRecoveryError.requiresReview }
        let invitation = session.invitation
        let result: RemoteDeviceEnrollmentMailbox
        do {
            result = try await mailbox.readEnrollment(invitation, now: now().wallMs)
        } catch RemoteDeviceEnrollmentTransportError.closed where journal.entry == nil {
            try check(current)
            try save(Journal())
            return .chooseAccess
        } catch RemoteDeviceEnrollmentTransportError.notFound {
            try check(current)
            _ = try session.qrJSON(now: now())
            result = try await mailbox.createEnrollment(invitation, now: now().wallMs)
        }
        try check(current)
        _ = try session.qrJSON(now: now())
        guard let request = result.request else { return .scan(invitation) }
        _ = try session.bind(requestJSON: request.json(), now: now())
        if let response = result.response {
            guard try session.matchesHandoff(response, now: now()) else { throw RemoteDeviceEnrollmentError.invalidProof }
            return .approved
        }
        let log = try await membership(current)
        try check(current)
        try invitation.checkManager(log: log, now: now())
        if let saved = journal.review, saved.requestID == invitation.id, saved.deviceID == request.deviceID {
            if let entry = try signedRequest() {
                if try hasOutstanding(in: log) || contains(entry, in: log) { return .compare(request, saved) }
            } else if (try? saved.validate(log: log, managerID: invitation.manager, now: now())) != nil {
                return .compare(request, saved)
            }
        }
        if log.member(deviceId: request.deviceID) != nil { return .deviceIDAlreadyUsed(request.deviceID) }
        let review = try session.review(log: log, now: now())
        var next = journal
        next.review = review
        next.entry = nil
        try save(next)
        return .compare(request, review)
    }

    public func approve(_ reviewed: RemoteNativeEnrollment, current: @escaping () -> Bool,
                        confirm: (RemoteDeviceEnrollmentRequest) async -> Bool) async throws {
        guard !busy else { throw RemoteRecoveryError.busy }
        busy = true
        defer { busy = false }
        try check(current)
        guard let session = try savedSession(), journal.review == reviewed else { throw RemoteRecoveryError.requiresReview }
        let invite = session.invitation
        _ = try session.qrJSON(now: now())
        let box = try await mailbox.readEnrollment(invite, now: now().wallMs)
        try check(current)
        guard let request = box.request else { throw RemoteRecoveryError.requiresReview }
        _ = try session.bind(requestJSON: request.json(), now: now())
        if let response = box.response {
            guard try session.matchesHandoff(response, now: now()) else { throw RemoteDeviceEnrollmentError.invalidProof }
            return
        }
        var log = try await membership(current)
        try check(current)
        try invite.checkManager(log: log, now: now())
        let entry: AppendRequest
        if let pending = try signedRequest() {
            entry = pending
        } else {
            try reviewed.validate(log: log, managerID: invite.manager, now: now())
            try canSign(log)
            _ = try await accountKeys(log)
            try check(current)
            guard await confirm(request) else { throw RemoteRecoveryError.confirmationRequired }
            let confirmed = now()
            log = try await membership(current)
            try check(current)
            try canSign(log)
            try request.validate(invitation: invite, now: now())
            try reviewed.validate(log: log, managerID: invite.manager, now: now())
            let time = now()
            guard time.bootId == confirmed.bootId, time.monoMs >= confirmed.monoMs, time.monoMs - confirmed.monoMs < 30_000 else {
                throw RemoteRecoveryError.confirmationRequired
            }
            let publisher = EntryPublisher()
            try publisher.prepare(log: log, bodyJson: reviewed.bodyJSON)
            let provider = try identity.signDeviceEnrollment(reviewed, request: request, invitation: invite, log: log, now: time)
            entry = try publisher.sign(provider: provider, keyId: invite.manager, cosignKit: nil)
            var next = journal
            next.entry = entry.entryJson
            try save(next)
        }
        if try hasOutstanding(in: log) {
            try check(current)
            try request.validate(invitation: invite, now: now())
            _ = try await append(invite.genesis, entry)
            log = try await membership(current)
            try check(current)
        }
        guard try contains(entry, in: log) else { throw RemoteRecoveryError.requiresReview }
        let keys = try await accountKeys(log)
        let verified = try await membership(current)
        try check(current)
        guard verified.kBackup() == log.kBackup(), try contains(entry, in: verified) else { throw RemoteRecoveryError.requiresReview }
        let response = try session.handoff(committedLog: verified, keys: keys, now: now())
        let handoff = try RemoteDeviceEnrollmentHandoff(json: response, invitation: invite, request: request, now: now())
        try check(current)
        _ = try await mailbox.publishEnrollment(handoff, request: request, invitation: invite, now: now().wallMs)
        try check(current)
    }

    /// Resolve an uncertain signed add separately from the expired QR and key handoff.
    public func retryExpiredApproval(_ reviewed: RemoteNativeEnrollment, current: @escaping () -> Bool,
                                     confirm: () async -> Bool) async throws {
        guard !busy else { throw RemoteRecoveryError.busy }
        busy = true
        defer { busy = false }
        try check(current)
        guard let invite = try savedSession()?.invitation, now().wallMs >= invite.expires,
              let entry = try signedRequest(), journal.review == reviewed, reviewed.requestID == invite.id
        else { throw RemoteDeviceEnrollmentError.wrongContext }
        var log = try await membership(current)
        try check(current)
        try invite.checkManager(log: log, now: now())
        guard try hasOutstanding(in: log) else { return }
        guard await confirm() else { throw RemoteRecoveryError.confirmationRequired }
        let confirmed = now()
        try check(current)
        log = try await membership(current)
        try check(current)
        let time = now()
        guard time.bootId == confirmed.bootId, time.monoMs >= confirmed.monoMs, time.monoMs - confirmed.monoMs < 30_000
        else { throw RemoteRecoveryError.confirmationRequired }
        try invite.checkManager(log: log, now: time)
        guard try hasOutstanding(in: log) else { return }
        _ = try await append(invite.genesis, entry)
        try check(current)
    }

    public func cancel(current: @escaping () -> Bool) async throws {
        guard !busy else { throw RemoteRecoveryError.busy }
        busy = true
        defer { busy = false }
        try check(current)
        guard let session = try savedSession() else { return }
        if journal.entry != nil {
            let log = try await membership(current)
            try check(current)
            guard !(try hasOutstanding(in: log)) else { throw RemoteDeviceEnrollmentError.approvalPending }
        }
        // Keep a returned handoff available to the applicant until the mailbox expires.
        if !session.hasHandoff, now().wallMs < session.invitation.expires {
            do { try await mailbox.cancelEnrollment(session.invitation) }
            catch RemoteDeviceEnrollmentTransportError.notFound {}
        }
        try check(current)
        try save(Journal())
    }
}
