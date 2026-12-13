import AtemClient
import Foundation

public struct RemotePhoneProcessReview {
    public let id = UUID().uuidString
    public let member: String
    public let station: String
    public let head: LogHead
    public let previous: RemoteMemberProcessRoster?
    public let incidents: [String: RemoteMemberVerifierJournal.ReviewIncident]
    public let localProcess: String?
    let manager: String
    let genesis: String

    init(member: String, manager: String, station: String, log: MembershipLog, previous: RemoteMemberProcessRoster?,
         incidents: [String: RemoteMemberVerifierJournal.ReviewIncident], wall: UInt64) throws {
        try Self.requireTarget(member, in: log, wall: wall)
        if let previous {
            try previous.requireAncestor(in: log, member: member, station: station)
        }
        self.member = member; self.manager = manager; self.station = station; self.head = log.head()
        self.genesis = log.genesisHash(); self.previous = previous; self.incidents = incidents
        localProcess = member == manager ? verifierReportProcess() : nil
    }

    static func requireTarget(_ member: String, in log: MembershipLog, wall: UInt64) throws {
        guard let target = log.member(deviceId: member), target.status == .active, log.frozen() == nil,
              target.kind == "native" || (target.kind == "service" && (target.expiresAt ?? 0) > wall)
        else { throw RemoteRecoveryError.requiresReview }
    }

    func requireCurrent(_ log: MembershipLog, wall: UInt64) throws {
        guard genesis == log.genesisHash(), head == log.head() else { throw RemoteRecoveryError.requiresReview }
        try Self.requireTarget(member, in: log, wall: wall)
    }

    func candidate(lines: [String]) throws -> RemoteMemberProcessRoster {
        guard (1...4096).contains(lines.count), lines.allSatisfy({ $0.utf8.count <= 151 })
        else { throw RemoteVerifierGateError.invalidRoster }
        let slots = try RemoteMemberProcessRoster.rows(member: member, text: lines.joined(separator: "\n"))
        guard lines == slots.map({ $0.slot + " " + $0.process }) else { throw RemoteVerifierGateError.invalidRoster }
        var row = RemoteMemberProcessRoster(origin: station, member: member, genesis: genesis, sequence: head.seq,
                                             headHash: head.hash, lines: lines)
        let chosen = Set(slots.map(\.slot))
        let markers = incidents.filter { chosen.contains($0.key) }.mapValues(\.marker)
        row.reviewedIncidents = markers.isEmpty ? nil : markers
        if let localProcess {
            guard slots.contains(where: { $0.slot == RemotePhoneVerifierCheck.slot && $0.process == localProcess }) else {
                throw RemoteVerifierGateError.invalidRoster
            }
            row.localReporterSlot = RemotePhoneVerifierCheck.slot
        }
        if let previous { row.retainDisplacedSlots(from: previous) }
        return row
    }
}

extension RemoteMemberProcessRoster {
    func requireAncestor(in log: MembershipLog, member: String, station: String) throws {
        let entries = log.entries()
        guard self.member == member, origin == station, genesis == log.genesisHash(),
              sequence > 0, sequence <= UInt64(entries.count),
              try signedObjectInfo(json: entries[Int(sequence - 1)]).entryHash == headHash
        else { throw RemoteRecoveryError.invalidCheckpoint }
        _ = try slots()
    }
}
