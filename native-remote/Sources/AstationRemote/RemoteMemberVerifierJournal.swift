import AtemClient
import Foundation

/// Protected observation history, not live capability evidence or a roster. Expiry,
/// restart and a new connection cannot forget an observed downgrade floor or conflict.
@MainActor
public final class RemoteMemberVerifierJournal {
    public struct ReviewIncident: Equatable, Sendable {
        public struct Challenge: Equatable, Sendable {
            public let nonce: String
            public let expectedProcess: String
            public let observedProcesses: [String]
        }
        public let marker: String
        public let challenges: [Challenge]
        public let legacy: Bool
        public var observedProcesses: [String] { Set(challenges.flatMap(\.observedProcesses)).sorted() }
        public var conflicted: Bool { legacy || challenges.contains { $0.observedProcesses.count > 1 } }
    }

    private struct Key: Hashable { let member: String; let slot: String }
    private struct Incident: Codable {
        let reviewedProcess: String
        let challenge: String
        var reports: [String: String]
    }
    private struct Row: Codable {
        let member: String
        let slot: String
        var version: UInt32?
        var actions: [String]?
        var conflicted: Bool // v1 recorded only this bit, without a nonce or reports.
        var incidents: [Incident]?
        var inventory: VerifierInventory? {
            guard let version, let actions else { return nil }
            return VerifierInventory(version: version, actions: actions)
        }
    }
    private struct Checkpoint: Codable {
        let v: Int
        let account: String
        let genesis: String
        let origin: String
        let rows: [Row]
    }
    private let account: String
    private let genesis: String
    private let origin: String
    private let read: () throws -> Data?
    private let persist: (Data) throws -> Void
    private var saved: Data?
    private var rows: [Key: Row] = [:]
    private var reviews: [Key: ReviewIncident] = [:]
    public private(set) var storageUncertain = false

    public convenience init(log: MembershipLog, origin: String, creating: Bool = false) throws {
        let scope = hashFields(fields: ["astation-member-verifier-history-v1", log.accountId(), log.genesisHash(), origin].map { Data($0.utf8) })
        let store = try RemoteRecoveryStore(accountID: scope, operation: "member-verifiers")
        try self.init(log: log, origin: origin, creating: creating, read: { try store.read() }, persist: { try store.write($0) })
    }

    /// The backend must be protected, atomic and exclusively owned across app processes.
    /// Production uses the no-interaction Keychain store and its cross-process file lock.
    /// `creating` is only for the initial protected roster review. Reopening a
    /// previously accepted roster must use the default and refuse missing history.
    public init(log: MembershipLog, origin: String, creating: Bool = false, read: @escaping () throws -> Data?,
                persist: @escaping (Data) throws -> Void) throws {
        account = log.accountId(); genesis = log.genesisHash(); self.origin = origin
        self.read = read; self.persist = persist
        saved = try read()
        if saved == nil {
            guard creating else { throw RemoteVerifierGateError.invalidInventory }
            let bytes = try JSONEncoder().encode(Checkpoint(v: 2, account: account, genesis: genesis, origin: origin, rows: []))
            try persist(bytes)
            guard try read() == bytes else { throw RemoteRecoveryStoreError.changed }
            saved = bytes
        }
        if let saved {
            guard saved.count <= 4_194_304, let text = String(data: saved, encoding: .utf8) else {
                throw RemoteVerifierGateError.invalidInventory
            }
            let checkpoint = try JSONDecoder().decode(Checkpoint.self, from: saved)
            guard [1, 2].contains(checkpoint.v), checkpoint.account == account, checkpoint.genesis == genesis,
                  checkpoint.origin == origin else { throw RemoteVerifierGateError.staleMembership }
            // Reject duplicate/unknown keys and explicit nulls at any nesting level.
            let encoded = try JSONEncoder().encode(checkpoint)
            guard checkpoint.rows.count <= 4096, try canonicalJson(json: text) ==
                canonicalJson(json: String(decoding: encoded, as: UTF8.self)) else {
                throw RemoteVerifierGateError.invalidInventory
            }
            for row in checkpoint.rows {
                let key = Key(member: row.member, slot: row.slot)
                guard RemoteRecoveryKit.validID(row.member), RemoteRecoveryKit.validID(row.slot), rows[key] == nil,
                      (row.version == nil) == (row.actions == nil), checkpoint.v == 2 || row.incidents == nil,
                      row.incidents?.isEmpty != true, row.inventory != nil || row.conflicted || row.incidents != nil else {
                    throw RemoteVerifierGateError.invalidInventory
                }
                if let inventory = row.inventory { try RemoteVerifierSigningGate.validateInventory(inventory) }
                var nonces = Set<String>()
                for incident in row.incidents ?? [] {
                    let challenge = try parseVerifierReportChallenge(challengeJson: incident.challenge)
                    guard nonces.insert(challenge.nonce).inserted, challenge.origin == origin, challenge.slot == row.slot,
                          incident.reports.count <= 4,
                          ["member:" + row.member, "service:" + row.member].contains(challenge.signer),
                          RemoteRecoveryKit.decodeBase64URL(incident.reviewedProcess, count: 16) != nil,
                          incident.reports.keys.contains(where: { $0 != incident.reviewedProcess }) else {
                        throw RemoteVerifierGateError.invalidInventory
                    }
                    for (process, report) in incident.reports {
                        let body = try signedObjectInfo(json: report).bodyJcs
                        guard RemoteRecoveryKit.decodeBase64URL(process, count: 16) != nil,
                              let fields = try JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any],
                              fields["process"] as? String == process, fields["signer"] as? String == challenge.signer,
                              fields["slot"] as? String == row.slot, fields["account_id"] as? String == account,
                              fields["genesis_hash"] as? String == genesis,
                              let bound = fields["challenge"] as? [String: Any],
                              bound["nonce"] as? String == challenge.nonce, bound["origin"] as? String == origin,
                              bound["connection"] as? UInt64 == challenge.connection, bound["issued_at"] as? UInt64 == challenge.issuedAt,
                              bound["expires_at"] as? UInt64 == challenge.expiresAt else { throw RemoteVerifierGateError.invalidInventory }
                    }
                }
                rows[key] = row
                reviews[key] = try review(row)
            }
        }
    }

    func require(log: MembershipLog, origin: String) throws {
        guard !storageUncertain else { throw RemoteRecoveryError.storageUncertain }
        guard log.accountId() == account, log.genesisHash() == genesis, origin == self.origin else {
            throw RemoteVerifierGateError.staleMembership
        }
        do {
            guard try read() == saved else { throw RemoteRecoveryStoreError.changed }
        } catch { storageUncertain = true; throw error }
    }

    private func review(_ row: Row) throws -> ReviewIncident? {
        guard row.conflicted || row.incidents != nil else { return nil }
        // Earlier markers could cover challenges the protected dialog did not display.
        var fields = ["astation-verifier-slot-review-v2", account, genesis, origin, row.member, row.slot,
                      row.conflicted ? "legacy-conflict" : "signed"]
        var challenges: [ReviewIncident.Challenge] = []
        for incident in row.incidents ?? [] {
            let challenge = try parseVerifierReportChallenge(challengeJson: incident.challenge)
            challenges.append(.init(nonce: challenge.nonce, expectedProcess: incident.reviewedProcess,
                                    observedProcesses: incident.reports.keys.sorted()))
            fields += [incident.reviewedProcess, incident.challenge, String(incident.reports.count)]
            for (process, signed) in incident.reports.sorted(by: { $0.key < $1.key }) { fields += [process, signed] }
        }
        return ReviewIncident(marker: hashFields(fields: fields.map { Data($0.utf8) }),
                              challenges: challenges, legacy: row.conflicted)
    }

    /// Snapshot before protected review and compare again before persisting the selected process and marker.
    public func reviewIncidents(member: String, log: MembershipLog, origin: String) throws -> [String: ReviewIncident] {
        try require(log: log, origin: origin)
        guard log.member(deviceId: member) != nil else { throw RemoteVerifierGateError.staleMembership }
        return Dictionary(uniqueKeysWithValues: reviews.filter { $0.key.member == member }.map { ($0.key.slot, $0.value) })
    }

    func retained(_ slot: RemoteMemberVerifierSlot) throws -> (highest: VerifierInventory?, incident: ReviewIncident?) {
        let key = Key(member: slot.memberID, slot: slot.slot)
        let review = reviews[key]
        guard slot.reviewedIncident == nil || review != nil else { throw RemoteVerifierGateError.invalidInventory }
        return (rows[key]?.inventory, review?.marker == slot.reviewedIncident ? nil : review)
    }

    /// Conflicts belong to a member and slot even after its reviewed process is replaced.
    public func nativeConflicts(log: MembershipLog, origin: String) throws -> [(member: String, slot: String)] {
        try require(log: log, origin: origin)
        var conflicts: [(member: String, slot: String)] = []
        for (key, review) in reviews where review.conflicted {
            guard let member = log.member(deviceId: key.member) else { throw RemoteVerifierGateError.staleMembership }
            if member.kind == "native" { conflicts.append((key.member, key.slot)) }
        }
        return conflicts.sorted { ($0.member, $0.slot) < ($1.member, $1.slot) }
    }

    func recordIncident(_ slot: RemoteMemberVerifierSlot, challenge: String, reports: [String: String]) throws {
        guard reports.count <= 4 else { throw RemoteVerifierGateError.invalidInventory }
        let key = Key(member: slot.memberID, slot: slot.slot)
        var row = rows[key] ?? Row(member: slot.memberID, slot: slot.slot, conflicted: false)
        var incidents = row.incidents ?? []
        let canonical = try reports.mapValues { try canonicalJson(json: $0) }
        if let index = incidents.lastIndex(where: { $0.challenge == challenge }) {
            var incident = incidents[index]
            let additions = canonical.filter { incident.reports[$0.key] == nil }
            guard !additions.isEmpty else { return }
            guard incident.reports.count + additions.count <= 4 else { throw RemoteVerifierGateError.invalidInventory }
            incident.reports.merge(additions) { first, _ in first }
            incidents.remove(at: index)
            incidents.append(incident)
        } else {
            incidents.append(Incident(reviewedProcess: slot.process, challenge: challenge, reports: canonical))
        }
        row.incidents = incidents
        let descriptor = try review(row)
        try save(row, key: key)
        reviews[key] = descriptor
    }

    func record(_ slot: RemoteMemberVerifierSlot, inventory: VerifierInventory) throws {
        guard !storageUncertain else { throw RemoteRecoveryError.storageUncertain }
        let key = Key(member: slot.memberID, slot: slot.slot)
        var row = rows[key] ?? Row(member: slot.memberID, slot: slot.slot, conflicted: false)
        try RemoteVerifierSigningGate.validateInventory(inventory)
        if let highest = row.inventory {
            guard inventory.version >= highest.version, Set(highest.actions).isSubset(of: Set(inventory.actions)),
                  inventory.version != highest.version || inventory == highest else {
                throw RemoteVerifierGateError.downgradedInventory
            }
        }
        row.version = inventory.version; row.actions = inventory.actions
        try save(row, key: key)
    }

    private func save(_ row: Row, key: Key) throws {
        guard !storageUncertain else { throw RemoteRecoveryError.storageUncertain }
        var next = rows; next[key] = row
        guard next.count <= 4096 else { throw RemoteVerifierGateError.invalidRoster }
        let ordered = next.values.sorted { [$0.member, $0.slot].lexicographicallyPrecedes([$1.member, $1.slot]) }
        let bytes = try JSONEncoder().encode(Checkpoint(v: 2, account: account, genesis: genesis, origin: origin, rows: ordered))
        guard bytes.count <= 4_194_304 else { throw RemoteVerifierGateError.invalidInventory }
        do {
            guard try read() == saved else { throw RemoteRecoveryStoreError.changed }
            try persist(bytes)
            guard try read() == bytes else { throw RemoteRecoveryStoreError.changed }
        } catch { storageUncertain = true; throw error }
        saved = bytes; rows = next
    }
}
