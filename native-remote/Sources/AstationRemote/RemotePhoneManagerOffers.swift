import AtemClient
import Foundation

/// Where a manager phone's offer stands. Each case names the offered device.
public enum RemotePhoneManagerOfferStatus: Equatable, Sendable {
    case none
    case waiting(device: String, expires: UInt64)
    case added(String), declined(String), withdrawn(String), expired(String), changed(String)
}

/// A manager phone's offer of manager access to another device of its list (designs/manager-offers.md), made as the
/// Mac makes one: one owner confirmation signs the offer and the device's `set_roles` entry. The entry stays here and
/// is appended only after the device's signed acceptance verifies. The caller then seals the new manager's handoff.
@MainActor
struct RemotePhoneManagerOffers {
    struct Journal: Codable, Equatable {
        let offer: RemoteManagerOffer
        /// The signed `set_roles` entry, chained to the offer's head.
        let entry: String
        /// Saved before the entry's first append, once the device's signed acceptance verified.
        var accepted = false
    }

    let identity: RemoteAppleDeviceIdentity
    let transport: RemoteRecoveryHTTP
    let now: () -> HostClock
    let read: () throws -> Data?
    let write: (Data) throws -> Void
    let append: (String, AppendRequest) async throws -> RemoteRecoveryAppendReply

    private var manager: String { identity.publicIdentity.deviceID }

    func saved() throws -> Journal? {
        guard let data = try read(), !data.isEmpty else { return nil }
        let journal = try PropertyListDecoder().decode(Journal.self, from: data)
        let body = journal.offer.body
        guard body.manager == manager, body.station == transport.controlStationOrigin,
              try Self.request(journal.entry, manager: manager, target: body.target).expected.hash == body.head else {
            throw RemoteRecoveryError.invalidCheckpoint
        }
        return journal
    }

    private func save(_ journal: Journal) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try write(encoder.encode(journal))
    }

    private func clear() throws { try write(Data()) }

    /// The saved offer's entry can still land at `log`'s head, so this phone signs no other list change.
    func blocks(_ log: MembershipLog) throws -> Bool {
        guard let journal = try saved(), journal.offer.body.genesis == log.genesisHash() else { return false }
        return try Self.request(journal.entry, manager: manager, target: journal.offer.target).expected == log.head()
    }

    static func request(_ entry: String, manager: String, target: String) throws -> AppendRequest {
        let info = try signedObjectInfo(json: entry)
        guard let hash = info.entryHash,
              let body = try JSONSerialization.jsonObject(with: Data(info.bodyJcs.utf8)) as? [String: Any],
              body["signer"] as? String == manager, body["action"] as? String == "set_roles",
              body["device_id"] as? String == target, (body["roles"] as? [String])?.contains("manage") == true,
              let seq = body["seq"] as? UInt64, seq >= 2,
              let previous = body["prev_hash"] as? String, RemoteRecoveryKit.validHash(previous) else {
            throw RemoteRecoveryError.invalidCheckpoint
        }
        return AppendRequest(entryJson: entry, entryHash: hash, expected: LogHead(seq: seq - 1, hash: previous))
    }

    private static func holdsManage(_ device: String, in log: MembershipLog) -> Bool {
        RemotePhoneManagerReview.holdsManage(device, in: log)
    }

    /// Offers `target` manager access after `confirm`. `membership` refreshes the list and requires this phone to manage
    /// it; `canSign` refuses while another signed list change is outstanding. An earlier offer is settled first.
    func offer(to target: String, name: String, membership: () async throws -> MembershipLog,
        canSign: (MembershipLog) throws -> Void, check: () throws -> Void,
        confirm: () async -> Bool) async throws -> RemotePhoneManagerOfferStatus {
        if try saved() != nil {
            let previous = try await settle(withdraw: false, membership: membership, check: check)
            switch previous {
            case .waiting: throw RemoteManagerOfferError.offerWaiting
            case .added: return previous
            default: break
            }
        }
        let log = try await membership()
        try check()
        try canSign(log)
        let stamp = now().wallMs
        let body = try RemoteManagerOffer.draft(station: transport.controlStationOrigin, log: log, manager: manager,
            target: target, name: name, now: stamp)
        // As an approved request promotes: manage comes with control, and nothing is dropped.
        let roles = Array(Set(log.member(deviceId: target)?.roles ?? []).union(["control", "manage", "view"])).sorted()
        let decision = RemotePhoneMemberDecision.setRoles(device: target, roles: roles, changing: .manage)
        let entryBody = try decision.body(in: log, manager: manager, signedAt: stamp, now: now())
        guard await confirm() else { throw RemoteRecoveryError.confirmationRequired }
        let confirmed = now()
        try check()
        let latest = try await membership()
        try check()
        guard latest.head() == log.head() else { return .changed(target) }
        try canSign(latest)
        let publisher = EntryPublisher()
        try publisher.prepare(log: latest, bodyJson: entryBody)
        let signer = try identity.signMemberDecision(decision, signedAt: stamp, confirmed: confirmed, now: now, log: latest,
            expected: entryBody, authorize: nil, check: check)
        let entry = try publisher.sign(provider: signer, keyId: manager, cosignKit: nil)
        let offer = try RemoteManagerOffer.signed(body, signature: identity.signManagerOffer(body, log: latest), log: latest)
        // Saved before the PUT: a lost reply is sent again while the offer can still be answered.
        try save(Journal(offer: offer, entry: entry.entryJson))
        do {
            guard try await transport.publishManagerOffer(offer, log: latest) == nil else {
                return try await settle(withdraw: false, membership: membership, check: check)
            }
        } catch let error as RemoteManagerOfferError {
            try clear()
            throw error
        } catch RemoteDeviceEnrollmentTransportError.conflict {
            try clear()
            return .changed(target)
        }
        return .waiting(device: target, expires: offer.expires)
    }

    /// Reads the saved offer's answer and finishes or discards it; with `withdraw`, an open offer is withdrawn first.
    /// A withdrawal that loses to an acceptance finishes the promotion. Once accepted, the saved entry is appended with
    /// no new confirmation, also after a restart.
    func settle(withdraw: Bool, membership: () async throws -> MembershipLog,
        check: () throws -> Void) async throws -> RemotePhoneManagerOfferStatus {
        guard var journal = try saved() else { return .none }
        let offer = journal.offer, target = offer.target
        let log = try await membership()
        try check()
        if !journal.accepted {
            var outcome: RemoteManagerOffer.Outcome?
            do {
                do { outcome = try await transport.managerOfferOutcome(offer, log: log) }
                catch RemoteDeviceEnrollmentTransportError.notFound where now().wallMs < offer.expires {
                    outcome = try await transport.publishManagerOffer(offer, log: log)
                }
                try check()
                if outcome == nil, withdraw {
                    let cancel = try offer.withdrawal(by: manager)
                    outcome = try await transport.withdrawManagerOffer(offer, manager: manager, log: log) { input in
                        guard try input == RemoteManagerOffer.decisionInput(cancel) else { throw RemoteRecoveryError.requiresReview }
                        return try identity.signManagerOfferWithdrawal(cancel, log: log)
                    }
                }
            } catch RemoteDeviceEnrollmentTransportError.closed { try clear(); return .expired(target) }
              catch RemoteDeviceEnrollmentTransportError.notFound { try clear(); return .expired(target) }
              catch RemoteDeviceEnrollmentTransportError.conflict { try clear(); return .changed(target) }
              catch let error as RemoteManagerOfferError { try clear(); throw error }
            switch outcome {
            case nil: return .waiting(device: target, expires: offer.expires)
            case .declined?: try clear(); return .declined(target)
            case .withdrawn?: try clear(); return .withdrawn(target)
            case .accepted?:
                journal.accepted = true
                try save(journal)
            }
        }
        let request = try Self.request(journal.entry, manager: manager, target: target)
        var latest = log
        if !Self.holdsManage(target, in: latest), latest.head() == request.expected {
            try check()
            // A conflict means another entry took the slot: the refreshed list shows the role didn't land.
            _ = try await append(latest.genesisHash(), request)
            latest = try await membership()
            try check()
        }
        // The added manager's offer stays until its handoff is answered (`finish`), so a restart still sends its keys.
        if Self.holdsManage(target, in: latest) { return .added(target) }
        try clear()
        // Another list change took the offer's place before the role was added; its entry can't apply now.
        return .changed(target)
    }

    /// The accepted offer that added `target` is done once its handoff is answered.
    func finish(_ target: String) throws {
        guard let journal = try saved(), journal.accepted, journal.offer.target == target else { return }
        try clear()
    }
}
