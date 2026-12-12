import AtemClient
import Foundation

/// Keeps one reviewed request and its live participants across the manager's confirmation.
@MainActor
public struct RemoteHostMembershipEvidence {
    public typealias Check = (SignRequest, MembershipLog) throws -> Void
    public typealias ListCheck = (MembershipLog) throws -> Void
    public let check: Check
    public let refresh: (MembershipLog) async throws -> Check

    public static func collect(request: SignRequest, manager: String, log: MembershipLog, enrollment: RemoteServiceApproval? = nil,
        current: @escaping () -> Bool, hosts: @escaping ListCheck,
        members: @escaping (MembershipLog) async throws -> ListCheck,
        stations: @escaping (MembershipLog) async throws -> ListCheck,
        services: @escaping (MembershipLog, () throws -> Void) async throws ->
            (custody: [String: Set<String>], evidence: [RemoteManagedServiceVerifierEvidence])) async throws -> Self {
        let head = log.head(), account = log.accountId(), genesis = log.genesisHash()
        let enrollmentID = enrollment.map { "svc-" + $0.integrationID }
        let supported = enrollment.map { $0.sdkPublicKeyJSON == nil && $0.genesisHash == genesis &&
            $0.bodyJSON == request.bodyJson && request.purpose == ($0.previousExpiry == nil ? .enroll : .roles) } ??
            [.hostEncKey, .project, .hostSender].contains(request.purpose)
        guard let body = request.bodyJson, supported,
              request == (try RemoteConfirmedSigner.membershipRequest(bodyJSON: body, keyID: manager)),
              let fields = try JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any],
              fields["account_id"] as? String == account, fields["genesis_hash"] as? String == genesis,
              fields["signer"] as? String == manager, fields["prev_hash"] as? String == head.hash,
              fields["seq"] as? UInt64 == head.seq + 1 else { throw RemoteVerifierGateError.staleMembership }

        func requireContext(_ exact: SignRequest, _ latest: MembershipLog) throws {
            try Task.checkCancellation()
            guard current(), exact == request, latest.frozen() == nil, latest.head() == head,
                  latest.accountId() == account, latest.genesisHash() == genesis,
                  let signer = latest.member(deviceId: manager), signer.kind == "native",
                  signer.status == .active, signer.roles.contains("manage") else { throw RemoteVerifierGateError.staleMembership }
        }

        var reviewedCustody: [String: Set<String>]?
        var originalServices: [RemoteManagedServiceVerifierEvidence]?
        var generation = UUID()
        var refreshing = false
        let refresh: (MembershipLog) async throws -> Check = { latest in
            guard !refreshing else { throw RemoteVerifierGateError.staleConnection }
            refreshing = true
            defer { refreshing = false }
            let round = UUID()
            generation = round
            try requireContext(request, latest)
            try hosts(latest)
            let processCheck = try await members(latest)
            let stationCheck = try await stations(latest)
            let result = try await services(latest) {
                try requireContext(request, latest)
                try hosts(latest)
                try stationCheck(latest)
            }
            if let enrollment, let enrollmentID {
                guard result.custody[enrollment.stationOrigin]?.contains(enrollmentID) == true, !result.evidence.isEmpty
                else { throw RemoteVerifierGateError.unconfirmedVerifiers }
            }
            guard reviewedCustody == nil || reviewedCustody == result.custody else { throw RemoteVerifierGateError.staleConnection }
            reviewedCustody = result.custody
            // Refreshing custody may shorten a lease. The first observation still bounds this review.
            let servicesToCheck = (originalServices ?? []) + result.evidence
            if originalServices == nil { originalServices = result.evidence }
            let check: Check = { exact, verified in
                guard generation == round else { throw RemoteVerifierGateError.staleConnection }
                try requireContext(exact, verified)
                try hosts(verified)
                try processCheck(verified)
                try stationCheck(verified)
                for source in servicesToCheck {
                    if let enrollment, let enrollmentID {
                        try source.requireServiceChange(exact, service: enrollmentID, origin: enrollment.stationOrigin, log: verified)
                    } else { try source.requireEnrollment(log: verified) }
                }
            }
            try check(request, latest)
            return check
        }
        return Self(check: try await refresh(log), refresh: refresh)
    }

    /// Check Station-held service keys even for services which also have a reviewed SDK process.
    public static func serviceCustody(request: SignRequest, log: MembershipLog,
        rosters: [String: RemoteStationVerifierRoster], processMembers: Set<String>,
        generations: [String: [UInt64]], portal: PortalIntegrationHTTP?,
        transport: (String) throws -> any RemoteManagedServiceVerifierTransport,
        wall: @escaping () -> UInt64, now: @escaping () -> UInt64, validate: () throws -> Void
    ) async throws -> (custody: [String: Set<String>], evidence: [RemoteManagedServiceVerifierEvidence]) {
        let services = log.members().filter { $0.status == .active && $0.kind == "service" }.map(\.deviceId).sorted()
        var uncovered = Set(services).subtracting(processMembers)
        var custody: [String: Set<String>] = [:]
        var evidence: [RemoteManagedServiceVerifierEvidence] = []
        for (origin, roster) in rosters.sorted(by: { $0.key < $1.key }) where !services.isEmpty {
            try validate()
            guard roster.origin == origin else { throw RemoteVerifierGateError.invalidRoster }
            let carrier = try transport(origin)
            let portal = portal.flatMap { $0.confirmsBuiltInStation(origin) ? $0 : nil }
            for start in stride(from: 0, to: services.count, by: 64) {
                let page = Array(services[start..<min(start + 64, services.count)])
                let snapshot = try await carrier.managedServiceVerifiers(genesisHash: log.genesisHash(), memberIDs: page, expected: log.head())
                try validate()
                guard snapshot.memberIDs == page, snapshot.station.roster == roster,
                      snapshot.station.accountID == log.accountId(), snapshot.station.genesisHash == log.genesisHash(),
                      snapshot.station.head == log.head() else { throw RemoteVerifierGateError.staleMembership }
                let live = snapshot.station.replicas.compactMap(\.connectionGeneration)
                guard live == generations[origin] else { throw RemoteVerifierGateError.staleConnection }
                let held = try page.filter { id in
                    guard let key = snapshot.services[id] else { return false }
                    guard key == log.member(deviceId: id)?.authKey else { throw RemoteVerifierGateError.staleMembership }
                    return true
                }
                guard !held.isEmpty else { continue }
                let gate = try RemoteVerifierSigningGate(log: log, station: roster, wall: wall, now: now)
                let source = try RemoteManagedServiceVerifierEvidence(gate: gate, roster: roster, log: log,
                    memberIDs: held, hostMembershipRequest: request)
                let confirmed = try await source.refreshHostMembership(using: carrier, custodyPortal: portal, current: validate)
                guard confirmed == live else { throw RemoteVerifierGateError.staleConnection }
                evidence.append(source)
                custody[origin, default: []].formUnion(held)
                uncovered.subtract(held)
            }
        }
        guard uncovered.isEmpty else { throw RemoteVerifierGateError.unconfirmedVerifiers }
        return (custody, evidence)
    }
}
