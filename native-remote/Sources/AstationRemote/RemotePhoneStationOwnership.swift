import AtemClient
import Foundation

/// This phone's record at Station of which Agora.Build account owns its list's hosts. The signed proof is saved before
/// it's sent, so one whose answer was lost goes again without asking.
@MainActor
struct RemotePhoneStationOwnership {
    private struct Journal: Codable {
        var receipt: RemoteStationBindingReceipt?
        var proof: String?
    }

    let identity: RemoteAppleDeviceIdentity
    let client: RemoteStationBindingApproval
    let read: () throws -> Data?
    let write: (Data) throws -> Void
    let now: () -> HostClock

    private func load() throws -> Journal {
        guard let data = try read() else { return Journal() }
        return try PropertyListDecoder().decode(Journal.self, from: data)
    }

    private func save(_ journal: Journal) throws { try write(PropertyListEncoder().encode(journal)) }

    enum State { case missing, waiting, recorded }

    var state: State {
        get throws {
            let journal = try load()
            return journal.receipt != nil ? .recorded : journal.proof != nil ? .waiting : .missing
        }
    }

    func record(log: MembershipLog, session: AccountLoginSession, current: () -> Bool,
        confirm: () async -> Bool) async throws {
        var journal = try load()
        guard journal.receipt == nil else { return }
        let retry = journal.proof != nil
        let proof: String
        if let saved = journal.proof { proof = saved } else {
            proof = try await client.prove(session: session, managerID: identity.publicIdentity.deviceID, membership: { log },
                now: { now().wallMs }, current: current, confirm: confirm, sign: identity.signStationBinding)
            journal.proof = proof
            try save(journal)
        }
        do {
            journal.receipt = try await client.submit(proof: proof, session: session, accountID: log.accountId(),
                genesisHash: log.genesisHash(), retry: retry, now: { now().wallMs }, current: current)
        } catch RemoteStationBindingError.expiredWithoutCommit {
            journal.proof = nil
            try save(journal)
            throw RemoteStationBindingError.expiredWithoutCommit
        }
        journal.proof = nil
        try save(journal)
    }
}
