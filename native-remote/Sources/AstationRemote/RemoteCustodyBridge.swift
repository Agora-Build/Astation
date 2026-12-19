import AtemClient
import CryptoKit
import Foundation

/// One host's bridge in a manager handoff (e2e-encryption.md "The bridge while locked"): the custody object the
/// handing manager read, as the exact text the Station served it (still sealed to the handing manager), and the
/// 32-byte storage key it opened. Only inside the handoff's sealed part.
public struct RemoteCustodyBridge: Codable, Equatable, Sendable {
    /// A bridge as the sealed part encodes it: its canonical JSON, escapes included. An honest host's copy comes to
    /// about 1 KB, under 1.4 KB with 128-byte ids; a larger one isn't handed on.
    public static let maximumEncodedBytes = 2_048

    public let custody: String
    let storageKey: String

    enum CodingKeys: String, CodingKey {
        case custody
        case storageKey = "storage_key"
    }

    public init(custody: String, storageKey: Data) {
        self.custody = custody
        self.storageKey = RemoteEnrollmentCoding.text(storageKey)
    }

    func key() throws -> Data { try RemoteEnrollmentCoding.bytes(storageKey, count: 32) }

    /// The copy's host, read strictly by the core.
    func host() throws -> String { try custodyParse(objectJson: custody).body.rotation.hostId }

    func encodedBytes() throws -> Int { try RemoteEnrollmentCoding.json(self).utf8.count }

    /// Why a handoff can't carry it (`malformed`, `too_large`), or nil.
    func problem() -> String? {
        guard (try? key()) != nil, (try? host()) != nil else { return "malformed" }
        guard let bytes = try? encodedBytes(), bytes <= Self.maximumEncodedBytes else { return "too_large" }
        return nil
    }
}

/// A host whose copy wasn't handed on, or wasn't taken: the core's code, or the app's.
public struct RemoteCustodyRefusal: Equatable, Sendable {
    public let host: String
    public let code: String

    public init(host: String, code: String) { self.host = host; self.code = code }
}

/// What one handoff carries for its target, and the copies left out of it.
public struct RemoteCustodyBridging: Equatable, Sendable {
    public let bridges: [RemoteCustodyBridge]
    public let leftOut: [RemoteCustodyRefusal]

    public static let none = RemoteCustodyBridging(bridges: [], leftOut: [])

    public init(bridges: [RemoteCustodyBridge], leftOut: [RemoteCustodyRefusal]) {
        self.bridges = bridges
        self.leftOut = leftOut
    }

    /// Names the copies carried (not their keys), so a later handoff can tell whether it carries anything new.
    public var digest: String {
        SHA256.hash(data: encodeFields(fields: bridges.map { Data($0.custody.utf8) }))
            .map { String(format: "%02x", $0) }.joined()
    }
}

/// The handing manager's copies at one head, checked for each target it hands off to.
public protocol RemoteCustodyHanding {
    func bridges(to receiver: String, log: MembershipLog) throws -> RemoteCustodyBridging
}

/// The handing manager's copies, read once (`RemoteCustodian.handover`) for every target it hands off to at
/// the same head. Holds plain storage keys: drop it when the handoffs are sealed.
public struct RemoteCustodyHandover: RemoteCustodyHanding, @unchecked Sendable {
    let custodian: RemoteCustodian
    let held: [RemoteCustodyHeld]
    /// Copies that didn't read: left out of every target's handoff.
    public let unread: [RemoteCustodyRefusal]

    /// The core's `check_bridge` for `receiver` at `log`'s head, run before sealing: a copy it refuses, or one
    /// no handoff can carry, is left out with its code, never sent. The receiver's floor is its own, so it is
    /// judged again there.
    public func bridges(to receiver: String, log: MembershipLog) throws -> RemoteCustodyBridging {
        var leftOut = unread
        guard let now = try? custodian.now() else {
            return .init(bridges: [], leftOut: leftOut + held.map { .init(host: $0.body.rotation.hostId, code: "clock_unavailable") })
        }
        var bridges: [RemoteCustodyBridge] = []
        var hosts = Set<String>()
        for copy in held {
            let host = copy.body.rotation.hostId
            let bridge = RemoteCustodyBridge(custody: copy.copy, storageKey: copy.storageKey)
            if let problem = bridge.problem() {
                leftOut.append(.init(host: host, code: problem))
                continue
            }
            guard hosts.insert(host).inserted else {
                leftOut.append(.init(host: host, code: "duplicate"))
                continue
            }
            do {
                _ = try custodyCheckBridge(log: log, objectJson: copy.copy, handing: custodian.device, receiver: receiver,
                    floor: nil, nowMs: now, storageKey: copy.storageKey)
                bridges.append(bridge)
            } catch AtemError.Custody(let code, _, _) {
                leftOut.append(.init(host: host, code: code))
            } catch {
                leftOut.append(.init(host: host, code: "malformed"))
            }
        }
        return .init(bridges: bridges, leftOut: leftOut)
    }
}

/// What a custodian took from a handoff's bridge.
public struct RemoteCustodyReceipt: Equatable, Sendable {
    public let refused: [RemoteCustodyRefusal]
    /// Raised as a read raises them, so a floor a bridge set doesn't hide a later release of an older key.
    public let alarms: [UnlockReleaseAlarm]
}
