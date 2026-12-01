import AstationRemote
import Foundation

/// The manager reviews all SDK processes holding this member key, including offline ones.
struct AstationProcessRoster: Codable, Equatable {
    let origin: String
    let member: String
    let genesis: String
    let sequence: UInt64
    let headHash: String
    let lines: [String]
    // Keep this Mac's configured slot across SDK process restarts. The signed
    // report always contains the running process ID, including after a restart.
    var localReporterSlot: String?
    // Only incidents shown in this protected review can be acknowledged.
    var reviewedIncidents: [String: String]?
    // A removed slot can still have authored a stop before it left the list.
    struct EarlierSlot: Codable, Equatable {
        let line: String
        let sequence: UInt64
        let headHash: String
    }
    var earlier: [EarlierSlot]?

    mutating func retainDisplacedSlots(from previous: Self) {
        var retained = previous.earlier ?? []
        var known = Set(retained.map(\.line))
        let current = Set(lines)
        for line in previous.lines where !current.contains(line) && known.insert(line).inserted {
            retained.append(EarlierSlot(line: line, sequence: previous.sequence, headHash: previous.headHash))
        }
        earlier = retained.isEmpty ? nil : retained
    }

    func slots() throws -> [RemoteMemberVerifierSlot] {
        let slots = try Self.rows(member: member, text: lines.joined(separator: "\n"))
        guard slots.map({ $0.slot + " " + $0.process }) == lines else { throw RemoteVerifierGateError.invalidRoster }
        guard let reviewedIncidents else { return slots }
        guard !reviewedIncidents.isEmpty, Set(reviewedIncidents.keys).isSubset(of: Set(slots.map(\.slot))) else {
            throw RemoteVerifierGateError.invalidRoster
        }
        return try slots.map {
            try RemoteMemberVerifierSlot(memberID: member, slot: $0.slot, process: $0.process,
                                         reviewedIncident: reviewedIncidents[$0.slot])
        }
    }

    static func rows(member: String, text: String) throws -> [RemoteMemberVerifierSlot] {
        guard text.utf8.count <= 1_048_576 else { throw RemoteVerifierGateError.invalidRoster }
        var names = Set<String>()
        var result: [RemoteMemberVerifierSlot] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            if fields.isEmpty { continue }
            guard fields.count == 2, result.count < 4096,
                  names.insert(String(fields[0])).inserted else { throw RemoteVerifierGateError.invalidRoster }
            result.append(try RemoteMemberVerifierSlot(memberID: member, slot: String(fields[0]), process: String(fields[1])))
        }
        guard !result.isEmpty else { throw RemoteVerifierGateError.invalidRoster }
        return result.sorted { $0.slot < $1.slot }
    }
}
