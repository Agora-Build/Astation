import AtemClient
import Foundation

/// The shared reader owns clock, recovery-decision and signature validation.
/// Callers commit the returned state immediately, before using its effects.
public enum RemoteMembershipCheckpoint {
    static func hosts(in log: MembershipLog) throws -> [HostInfo] {
        var hosts: [String: HostInfo] = [:]
        for entry in log.entries() {
            let body = try JSONSerialization.jsonObject(with: Data(signedObjectInfo(json: entry).bodyJcs.utf8)) as? [String: Any]
            if let host = body?["host"] as? [String: Any], let id = host["host_id"] as? String,
               let current = log.host(hostId: id) { hosts[id] = current }
        }
        return hosts.values.sorted { $0.hostId < $1.hostId }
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
