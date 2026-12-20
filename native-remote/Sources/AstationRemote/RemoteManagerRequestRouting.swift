import AtemClient
import Foundation

/// When each kind of manager device shows a request's notice, as Station schedules it
/// (designs/protocol/mobile-device-enrollment.md, "Routing manager request notices").
public struct RemoteManagerNoticeSchedule: Equatable, Sendable {
    /// Station times (Unix ms) from which a desktop or a phone shows the notice; nil for never.
    public let desktop: UInt64?
    public let mobile: UInt64?

    public init(desktop: UInt64?, mobile: UInt64?) {
        self.desktop = desktop
        self.mobile = mobile
    }

    /// `now` is Station's, from the same inbox reply: device clocks never decide.
    public func due(desktop isDesktop: Bool, now: UInt64) -> Bool {
        guard let from = isDesktop ? desktop : mobile else { return false }
        return now >= from
    }

    /// Milliseconds after the reply until it falls due, or nil when it is due or never will be.
    public func wait(desktop isDesktop: Bool, now: UInt64) -> UInt64? {
        guard let from = isDesktop ? desktop : mobile, from > now else { return nil }
        return from - now
    }
}

/// Open requests whose own signatures verified against the signed list, with Station's schedule.
public struct RemoteManagerInbox {
    /// Station's clock when it answered.
    public let now: UInt64
    public let requests: [RemoteManagerAccessReview]
    public let recentlyExpired: Bool
    /// By request ID, for every listed request.
    public let schedule: [String: RemoteManagerNoticeSchedule]

    public init(now: UInt64, requests: [RemoteManagerAccessReview], recentlyExpired: Bool,
                schedule: [String: RemoteManagerNoticeSchedule]) {
        self.now = now
        self.requests = requests
        self.recentlyExpired = recentlyExpired
        self.schedule = schedule
    }

    /// Requests a device of this kind shows a notice for now.
    public func due(desktop: Bool) -> [RemoteManagerAccessReview] {
        requests.filter { schedule[$0.id]?.due(desktop: desktop, now: now) == true }
    }

    /// The soonest a not-yet-due notice falls due, in milliseconds after the reply.
    public func nextDue(desktop: Bool) -> UInt64? {
        requests.compactMap { schedule[$0.id]?.wait(desktop: desktop, now: now) }.min()
    }
}

/// Presence and seen: routine reports a manager signs with its enrolled `auth_key`, with no owner prompt.
/// Neither can decide a request.
public enum RemoteManagerReport {
    static let presenceLabel = "astation-manager-presence-v1"
    static let seenLabel = "astation-manager-seen-v1"

    struct Presence: Codable, Equatable {
        let station, account, genesis, device: String
        let at: UInt64
        let active: Bool
    }

    struct Seen: Codable, Equatable {
        let station, account, genesis, request, device: String
        let at: UInt64
    }

    struct Signed<Body: Codable & Equatable>: Codable, Equatable {
        let body: Body
        let sig: String
    }

    private static func prefix(_ label: String) -> Data {
        let bytes = Data(label.utf8)
        return withUnsafeBytes(of: UInt32(bytes.count).bigEndian) { Data($0) } + bytes
    }

    /// Whether `input` is a presence or seen signing input, so a routine signer can refuse anything else.
    public static func isReportInput(_ input: Data) -> Bool {
        input.count <= 4096 && [presenceLabel, seenLabel].contains { input.starts(with: prefix($0)) }
    }

    static func presence(station: String, log: MembershipLog, device: String, at: UInt64, active: Bool) -> Presence {
        Presence(station: station, account: log.accountId(), genesis: log.genesisHash(), device: device, at: at,
                 active: active)
    }

    static func seen(_ review: RemoteManagerAccessReview, log: MembershipLog, at: UInt64) throws -> Seen {
        Seen(station: review.station, account: log.accountId(), genesis: log.genesisHash(),
             request: try review.envelope.digest, device: review.manager, at: at)
    }

    static func signed<Body: Codable & Equatable>(_ body: Body, label: String, key: PublicKeyData,
        sign: (Data) throws -> Data) throws -> Signed<Body> {
        let input = try RemoteManagerAccessRequest.input(label, body)
        let raw = try RemoteP256Signature.normalize(sign(input))
        let sig = RemoteEnrollmentCoding.text(raw)
        // A stale or substituted key fails here rather than at Station.
        try RemoteManagerAccessRequest.verify(key: key, sig: sig, input: input)
        return Signed(body: body, sig: sig)
    }
}
