import AtemClient
import Foundation

/// The shared reader owns clock, recovery-decision and signature validation.
/// Callers commit the returned state immediately, before using its effects.
public enum RemoteMembershipCheckpoint {
    /// Revocation can outlive a host's enrollment. Manager screens also need those historical IDs.
    public static func historicalHostIDs(in log: MembershipLog) throws -> [String] {
        var ids = Set<String>()
        for entry in log.entries() {
            let body = try JSONSerialization.jsonObject(with: Data(signedObjectInfo(json: entry).bodyJcs.utf8)) as? [String: Any]
            if let host = body?["host"] as? [String: Any], let id = host["host_id"] as? String { ids.insert(id) }
        }
        return ids.sorted()
    }

    static func hosts(in log: MembershipLog) throws -> [HostInfo] {
        try historicalHostIDs(in: log).compactMap { log.host(hostId: $0) }
    }

    public static func load(accountID: String, genesisHash: String, entries: [String],
        storedJSON: String?, now: HostClock) throws -> MembershipLog {
        guard let storedJSON else {
            return try MembershipLog.verify(accountId: accountID, genesisHash: genesisHash, entries: entries, now: now)
        }
        let log = try MembershipLog.fromStored(accountId: accountID, genesisHash: genesisHash,
            storedJson: storedJSON, now: now)
        guard log.entries() == entries else { throw RemoteRecoveryError.invalidCheckpoint }
        return log
    }

    @MainActor static func fetch(accountID: String, genesisHash: String, from transport: RemoteRecoveryTransport,
        now: () -> HostClock, check: () throws -> Void) async throws -> MembershipLog {
        var entries: [String] = []
        var bytes = 0
        for _ in 0..<128 {
            try check()
            let page = try await transport.entries(genesisHash: genesisHash, after: UInt64(entries.count))
            try check()
            bytes += page.entries.reduce(0) { $0 + $1.utf8.count }
            guard !page.entries.isEmpty, bytes <= 8_388_608, entries.count + page.entries.count <= 8_192 else {
                throw RemoteRecoveryTransportError.invalidResponse
            }
            entries.append(contentsOf: page.entries)
            if !page.more {
                let log = try MembershipLog.verify(accountId: accountID, genesisHash: genesisHash, entries: entries, now: now())
                guard log.unknownAction() == nil else { throw RemoteRecoveryError.appNeedsUpdate }
                guard log.head() == page.head, log.frozen() == nil else { throw RemoteRecoveryError.requiresReview }
                return log
            }
        }
        throw RemoteRecoveryTransportError.invalidResponse
    }

    /// Persist recovery decisions and verified entries, including a freeze, before using the new head.
    @MainActor public static func refresh(_ log: MembershipLog, from transport: RemoteRecoveryTransport,
        now: () -> HostClock, check: () throws -> Void, commit: (MembershipLog) throws -> Void) async throws {
        try check()
        _ = try log.advance(now: now())
        try commit(log)
        for _ in 0..<128 {
            let page = try await transport.entries(genesisHash: log.genesisHash(), after: log.head().seq)
            try check()
            let result = try log.extend(entries: page.entries, now: now())
            try commit(log)
            if case .unknownAction = result.stop { throw RemoteRecoveryError.appNeedsUpdate }
            guard result.stop == nil, log.frozen() == nil else { throw RemoteRecoveryError.requiresReview }
            if !page.more {
                guard log.head() == page.head else { throw RemoteRecoveryTransportError.invalidResponse }
                return
            }
            guard !page.entries.isEmpty else { throw RemoteRecoveryTransportError.invalidResponse }
        }
        throw RemoteRecoveryTransportError.invalidResponse
    }
}
