import AtemClient
import Foundation

/// Owner approval covers the configured servers, including those currently offline.
public struct RemotePhoneStationServers {
    public let id = UUID().uuidString
    public let candidate: RemoteStationVerifierRoster
    public let previous: RemoteStationVerifierRoster?
    let member: String
    let genesis: String
    let account: String
    let head: LogHead
    let openedAt: UInt64

    init(snapshot: RemoteStationVerifierSnapshot, log: MembershipLog, member: String, origin: String,
         previous: RemoteStationVerifierRoster?, now: UInt64) throws {
        guard snapshot.accountID == log.accountId(), snapshot.genesisHash == log.genesisHash(),
              snapshot.head == log.head(), snapshot.roster.origin == origin, log.frozen() == nil else {
            throw RemoteRecoveryError.requiresReview
        }
        if let previous {
            guard previous.origin == origin, snapshot.roster.generation > previous.generation || snapshot.roster == previous
            else { throw RemoteRecoveryError.requiresReview }
        }
        self.member = member
        self.account = snapshot.accountID
        self.genesis = snapshot.genesisHash
        self.head = snapshot.head
        self.previous = previous
        self.candidate = snapshot.roster
        self.openedAt = now
    }

    func check(log: MembershipLog, member: String, previous: RemoteStationVerifierRoster?, now: UInt64) throws {
        guard self.member == member, self.previous == previous, log.accountId() == account,
              log.genesisHash() == genesis, log.head() == head, log.frozen() == nil,
              now >= openedAt, now - openedAt < 300_000 else { throw RemoteRecoveryError.requiresReview }
    }
}
