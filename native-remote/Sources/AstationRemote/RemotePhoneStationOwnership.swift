import AtemClient
import Foundation

public struct RemotePhoneOwnershipView {
    public let revision: String
    public let accountID: String
    public let genesis: String
    public let pending: Bool
    public let receipt: String?
}

@MainActor
struct RemotePhoneStationOwnership {
    private struct Journal: Codable {
        var receipt: RemoteStationBindingReceipt?
        var proof: String?
    }

    let origin: String
    let identity: RemoteAppleDeviceIdentity
    let client: RemoteStationBindingApproval
    let read: () throws -> Data?
    let write: (Data) throws -> Void
    let now: () -> HostClock

    private func load() throws -> Journal {
        guard let data = try read() else { return Journal() }
        return try PropertyListDecoder().decode(Journal.self, from: data)
    }

    private func view(_ journal: Journal, log: MembershipLog, subject: String) throws -> RemotePhoneOwnershipView {
        let text = try journal.receipt?.json()
        if let text { _ = try RemoteStationBindingReceipt.read(text, accountID: log.accountId(), genesis: log.genesisHash()) }
        let fields = [origin, subject, identity.publicIdentity.deviceID, log.accountId(), log.genesisHash(),
            log.head().hash, text ?? "", journal.proof ?? ""]
        return RemotePhoneOwnershipView(revision: hashFields(fields: fields.map { Data($0.utf8) }), accountID: log.accountId(),
            genesis: log.genesisHash(), pending: journal.proof != nil, receipt: text)
    }

    func status(log: MembershipLog, subject: String) throws -> RemotePhoneOwnershipView {
        try view(load(), log: log, subject: subject)
    }

    func change(action: String, revision: String, reference: String?, session: AccountLoginSession,
                verified: () async throws -> MembershipLog, current: () -> Bool,
                confirm: (String) async -> Bool) async throws -> RemotePhoneOwnershipView {
        var log = try await verified()
        var journal = try load()
        let reviewed = try view(journal, log: log, subject: session.subject)
        guard current(), reviewed.revision == revision else { throw AccountLoginError.changed }
        let proof: String
        if let pending = journal.proof {
            guard action == "retry", reference == nil else { throw RemoteStationBindingError.awaitingReceipt }
            proof = pending
        } else {
            // A receipt from another manager expresses the owner's expectation. Station independently checks it.
            let previous = try reference.map {
                try RemoteStationBindingReceipt.read($0, accountID: log.accountId(), genesis: log.genesisHash())
            } ?? journal.receipt
            if let saved = journal.receipt, let previous {
                guard previous.bindingId == saved.bindingId, previous.version >= saved.version,
                    previous.version != saved.version || previous == saved else { throw RemoteRecoveryError.requiresReview }
            }
            let operation: BindingAction
            switch (action, previous?.bindingState) {
            case ("bind", nil), ("bind", "unbound"): operation = .bind
            case ("unbind", "bound") where previous?.account == session.subject: operation = .unbind
            case ("transfer", "bound") where previous?.account != session.subject: operation = .transfer
            default: throw RemoteRecoveryError.requiresReview
            }
            proof = try await client.prove(action: operation, previous: previous?.ownership ?? .neverBound,
                session: session, managerID: identity.publicIdentity.deviceID, membership: { log },
                now: { now().wallMs }, current: current, confirm: { review in
                    guard await confirm(review.confirmation) else { return false }
                    log = try await verified()
                    return true
                }, sign: identity.signStationBinding)
            guard current(), !Task.isCancelled else { throw AccountLoginError.changed }
            journal.proof = proof
            try write(PropertyListEncoder().encode(journal))
        }
        do {
            let receipt = try await client.submit(proof: proof, session: session, accountID: reviewed.accountID,
                genesisHash: reviewed.genesis, retry: reviewed.pending, now: { now().wallMs }, current: current, waitForConsent: false)
            journal.receipt = receipt
        } catch RemoteStationBindingError.awaitingConsent {
            return try view(journal, log: log, subject: session.subject)
        } catch RemoteStationBindingError.expiredWithoutCommit {
            journal.proof = nil
            try write(PropertyListEncoder().encode(journal))
            throw RemoteStationBindingError.expiredWithoutCommit
        }
        journal.proof = nil
        try write(PropertyListEncoder().encode(journal))
        return try view(journal, log: log, subject: session.subject)
    }
}
