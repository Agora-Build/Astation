import Foundation

/// The manager reviews all SDK processes holding this member key, including offline ones.
public struct RemoteMemberProcessRoster: Codable, Equatable {
    public let origin: String
    public let member: String
    public let genesis: String
    public let sequence: UInt64
    public let headHash: String
    public let lines: [String]
    // Keep this device's configured slot across SDK process restarts. The signed
    // report always contains the running process ID, including after a restart.
    public var localReporterSlot: String?
    // Only incidents shown in this protected review can be acknowledged.
    public var reviewedIncidents: [String: String]?
    // A removed slot can still have authored a stop before it left the list.
    public struct EarlierSlot: Codable, Equatable {
        public let line: String
        public let sequence: UInt64
        public let headHash: String
    }
    public var earlier: [EarlierSlot]?
    // The Mac's digest of the member's signed-list state at review. While it's unchanged the
    // review also counts at later revisions of the same chain; without one, only at `sequence`.
    public var memberDigest: String?

    public init(origin: String, member: String, genesis: String, sequence: UInt64, headHash: String, lines: [String]) {
        self.origin = origin; self.member = member; self.genesis = genesis
        self.sequence = sequence; self.headHash = headHash; self.lines = lines
    }

    public mutating func retainDisplacedSlots(from previous: Self) {
        var retained = previous.earlier ?? []
        var known = Set(retained.map(\.line))
        let current = Set(lines)
        for line in previous.lines where !current.contains(line) && known.insert(line).inserted {
            retained.append(EarlierSlot(line: line, sequence: previous.sequence, headHash: previous.headHash))
        }
        earlier = retained.isEmpty ? nil : retained
    }

    public func slots() throws -> [RemoteMemberVerifierSlot] {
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

    public static func rows(member: String, text: String) throws -> [RemoteMemberVerifierSlot] {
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
