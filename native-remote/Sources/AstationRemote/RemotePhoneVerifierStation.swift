import AtemClient
import Foundation

/// Station reviews are stored separately per origin. Retain their origins across Station changes.
@MainActor
struct RemotePhoneVerifierOrigins {
    let read: () throws -> Data?
    let write: (Data) throws -> Void

    func including(_ selected: String) throws -> [String] {
        let saved = try read().map { try JSONDecoder().decode([String].self, from: $0) } ?? []
        let all = Set(saved).union([selected])
        guard saved == Set(saved).sorted(), all.count <= 64, all.allSatisfy(PortalIntegrationRecord.validOrigin)
        else { throw RemoteVerifierGateError.invalidRoster }
        return all.sorted()
    }

    func retain(_ selected: String) throws {
        let bytes = try JSONEncoder().encode(including(selected))
        if try read() != bytes { try write(bytes) }
    }
}

/// One Station's reviewed replica set and member processes for the lifetime of one signing request.
@MainActor
struct RemotePhoneVerifierStation {
    let transport: RemoteRecoveryHTTP
    let roster: RemoteStationVerifierRoster
    let slots: [RemoteMemberVerifierSlot]
    let answersLocally: Bool
    let process: RemoteMemberVerifierEvidence?
    let poller: RemoteMemberVerifierPoller?
    let replicas: RemoteStationVerifierEvidence
    let check: () throws -> Void

    init(origin: String, selected: Bool, transport: RemoteRecoveryHTTP, roster: RemoteStationVerifierRoster,
        members: [String: RemoteMemberProcessRoster], manager: String, log: MembershipLog,
        current: @escaping () -> Bool, wall: @escaping () -> UInt64,
        membership: @escaping () throws -> MembershipLog, checkRoster: @escaping () throws -> Void) throws {
        guard roster.origin == origin, transport.controlStationOrigin == origin else { throw RemoteVerifierGateError.invalidRoster }
        self.transport = transport
        self.roster = roster
        self.check = checkRoster
        let gate = try RemoteVerifierSigningGate(log: log, station: roster, wall: wall)
        replicas = try RemoteStationVerifierEvidence(gate: gate, roster: roster, log: log)
        slots = try log.members().filter {
            $0.status == .active && ((selected && $0.kind == "native") || members[$0.deviceId] != nil)
        }.flatMap { member -> [RemoteMemberVerifierSlot] in
            guard let row = members[member.deviceId], row.sequence == log.head().seq else { throw RemoteVerifierGateError.invalidRoster }
            try row.requireAncestor(in: log, member: member.deviceId, station: origin)
            try RemotePhoneProcessReview.requireTarget(member.deviceId, in: log, wall: wall())
            return try row.slots()
        }
        answersLocally = members[manager]?.localReporterSlot == RemotePhoneVerifierCheck.slot
        if slots.isEmpty {
            process = nil
            poller = nil
        } else {
            let journal = try RemoteMemberVerifierJournal(log: log, origin: origin)
            let evidence = try RemoteMemberVerifierEvidence(gate: gate, log: log, origin: origin, slots: slots,
                journal: journal, current: current)
            process = evidence
            poller = RemoteMemberVerifierPoller(evidence: evidence, transport: transport, membership: {
                try checkRoster()
                return try membership()
            }, wall: wall)
        }
    }
}
