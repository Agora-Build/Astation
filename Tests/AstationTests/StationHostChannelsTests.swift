import AtemClient
import AstationRemote
import CryptoKit
import XCTest
@testable import Menubar

/// A signed list whose hosts this Mac reaches only through Station.
@MainActor
private final class ListedHostsFixture {
    let crypto: TestAtemCryptography
    let identity: AtemE2EIdentity
    let log: MembershipLog
    var sockets: [String: TerminalHubSocket] = [:]
    var connects = 0
    var confirmations = 0
    var confirm = true

    static func json(_ object: Any) throws -> String { String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self) }
    static func base64(_ bytes: Data) -> String {
        bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    /// `sharing` keeps another fixture's manager keys, so its channels can open at this list too.
    init(account: String = "account-a", manager: String = "manager-a", hosts: [String], sharing: ListedHostsFixture? = nil) throws {
        crypto = sharing?.crypto ?? TestAtemCryptography()
        identity = sharing?.identity ?? AtemE2EIdentity(storage: TestAtemStorage(), crypto: crypto)
        let keys = try identity.remotePublicKeys()
        let body: [String: Any] = ["type": "atem-membership-entry", "v": 1, "account_id": account, "seq": 1,
            "prev_hash": String(repeating: "0", count: 64), "action": "genesis", "signer": manager, "signed_at": 1_792_400_000_000,
            "member": ["device_id": manager, "kind": "native", "roles": ["control", "manage", "view"],
                "auth_key": ["alg": "p256", "pub": Self.base64(keys.signing)],
                "enc_key": ["alg": "x25519", "pub": Self.base64(keys.encryption)]],
            "recovery_key": ["alg": "ed25519", "pub": Self.base64(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)]]
        let signing = crypto.signing
        func signed(_ body: [String: Any]) throws -> String {
            let info = try signedObjectInfo(json: Self.json(["body": body, "sig": Self.base64(Data(repeating: 0, count: 64))]))
            let signature = try AtemE2ECrypto.normalizedP256Signature(signing.signature(for: info.signingInput).rawRepresentation)
            return try Self.json(["body": body, "sig": Self.base64(signature)])
        }
        let genesis = try signed(body)
        let clock = HostClock(wallMs: 1_792_400_000_000, monoMs: 100, bootId: "test-boot")
        log = try MembershipLog.verify(accountId: account, genesisHash: XCTUnwrap(signedObjectInfo(json: genesis).entryHash),
            entries: [genesis], now: clock)
        for host in hosts {
            let draft = try log.draftEntry(signer: manager, signedAt: clock.wallMs,
                actionJson: Self.json(["action": "add_host", "host": ["host_id": host, "host_trust_gen": 3,
                    "host_key": ["alg": "ed25519", "pub": Self.base64(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)]]]))
            let entry = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(draft.utf8)) as? [String: Any])
            XCTAssertNil(try log.extend(entries: [signed(entry)], now: clock).stop)
        }
    }

    func channels() throws -> StationHostChannels {
        let signer = try AstationChannelSigner(identity: identity, keyID: "manager-a", active: { true }, confirm: { [unowned self] in
            confirmations += 1
            return confirm
        }, restoreForeground: {})
        return StationHostChannels(connector: { [unowned self] _, _ in
            connects += 1
            return { [unowned self] host in
                let socket = TerminalHubSocket()
                sockets[host] = socket
                return socket
            }
        }, signer: { signer }, identity: {
            ClientIdentity(kind: .native, deviceId: "manager-a", keyId: "manager-a", grantJson: nil)
        })
    }

    func envelopes(_ host: String) -> [[String: Any]] {
        sockets[host]?.sent.filter { $0["type"] as? String == "channel" } ?? []
    }
}

@MainActor
final class StationHostChannelsTests: XCTestCase {
    private let head = LogHead(seq: 7, hash: String(repeating: "a", count: 64))
    private let older = LogHead(seq: 6, hash: String(repeating: "b", count: 64))

    func testPlanOpensListedHostsWithoutAChannelAndReusesLinkedOnes() {
        let plan = StationHostChannels.plan(listed: ["mac-paired", "phone-paired", "offline"], logAccount: "account-a",
            account: "account-a", head: head, linked: ["mac-paired"], held: [:])
        XCTAssertEqual(plan, .init(open: ["offline", "phone-paired"], close: []))

        let held = StationHostChannels.plan(listed: ["mac-paired", "phone-paired"], logAccount: "account-a",
            account: "account-a", head: head, linked: ["mac-paired"],
            held: ["phone-paired": .init(account: "account-a", head: head)])
        XCTAssertEqual(held, .init(), "A channel already held at this list is reused")
    }

    func testPlanClosesChannelsForHostsThatLeftTheListOrMovedOn() {
        let plan = StationHostChannels.plan(listed: ["kept", "stale", "now-linked"], logAccount: "account-a",
            account: "account-a", head: head, linked: ["now-linked"], held: [
                "kept": .init(account: "account-a", head: head),
                "stale": .init(account: "account-a", head: older),
                "removed": .init(account: "account-a", head: head),
                "now-linked": .init(account: "account-a", head: head)])
        XCTAssertEqual(plan.close, ["now-linked", "removed", "stale"])
        XCTAssertEqual(plan.open, ["stale"], "A channel at an older list reopens at this one")
    }

    func testPlanNeverOpensForAnotherAccount() {
        let plan = StationHostChannels.plan(listed: ["phone-paired"], logAccount: "account-b", account: "account-a",
            head: head, linked: [], held: ["phone-paired": .init(account: "account-a", head: head)])
        XCTAssertEqual(plan, .init(open: [], close: ["phone-paired"]))

        let switched = StationHostChannels.plan(listed: ["phone-paired"], logAccount: "account-b", account: "account-b",
            head: head, linked: [], held: ["phone-paired": .init(account: "account-a", head: head)])
        XCTAssertEqual(switched, .init(open: ["phone-paired"], close: ["phone-paired"]))
    }

    func testOpensARelayChannelOnlyToListedHostsThisMacHasNoChannelTo() async throws {
        let f = try ListedHostsFixture(hosts: ["mac-paired", "phone-paired"])
        let channels = try f.channels()
        channels.retain()
        let opening = Task {
            try await channels.open(f.log, account: "account-a", linked: ["mac-paired"], live: { true }, current: { true },
                timeout: .seconds(5))
        }
        for _ in 0..<200 where f.envelopes("phone-paired").count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(Array(f.sockets.keys), ["phone-paired"])
        XCTAssertEqual(f.connects, 1)
        XCTAssertEqual(f.confirmations, 1)
        let sent = f.envelopes("phone-paired")
        XCTAssertEqual(sent.first?["event"] as? String, "open")
        XCTAssertEqual(sent.first?["transport"] as? String, "relay", "Station accepts only relay opens")
        XCTAssertEqual((sent.dropFirst().first?["frame"] as? [String: Any])?["op"] as? String, "init")
        XCTAssertEqual(channels.hosts, ["phone-paired"])
        XCTAssertEqual(channels.connections.map(\.context.device), ["phone-paired"])

        // Station refusing the route (an offline host) settles the wait at once.
        f.sockets["phone-paired"]?.fail()
        try await opening.value
        XCTAssertEqual(channels.hosts, [])
        XCTAssertEqual(f.sockets["phone-paired"]?.cancelCount, 1)

        try await channels.open(f.log, account: "account-a", linked: ["mac-paired", "phone-paired"], live: { true },
            current: { true }, timeout: .milliseconds(50))
        XCTAssertEqual(f.connects, 1, "Every listed host is linked, so nothing opens and nothing prompts")
        XCTAssertEqual(f.confirmations, 1)
    }

    func testReleaseClosesEveryChannelAndNothingOpensWithoutALease() async throws {
        let f = try ListedHostsFixture(hosts: ["phone-a", "phone-b"])
        let channels = try f.channels()
        try await channels.open(f.log, account: "account-a", linked: [], live: { true }, current: { true }, timeout: .milliseconds(50))
        XCTAssertEqual(f.connects, 0)
        XCTAssertTrue(f.sockets.isEmpty)

        channels.retain(); channels.retain()
        try await channels.open(f.log, account: "account-a", linked: [], live: { true }, current: { true }, timeout: .milliseconds(200))
        XCTAssertEqual(channels.hosts, ["phone-a", "phone-b"])
        channels.release()
        XCTAssertEqual(channels.hosts, ["phone-a", "phone-b"], "Another signing still holds them")
        channels.release()
        XCTAssertEqual(channels.hosts, [])
        XCTAssertEqual(f.sockets.values.map(\.cancelCount), [1, 1])
        XCTAssertTrue(channels.connections.isEmpty)
    }

    func testAMovedListOrAnotherAccountClosesHeldChannels() async throws {
        let f = try ListedHostsFixture(hosts: ["phone-a", "phone-b"])
        let channels = try f.channels()
        channels.retain()
        try await channels.open(f.log, account: "account-a", linked: [], live: { true }, current: { true }, timeout: .milliseconds(200))
        XCTAssertEqual(channels.hosts, ["phone-a", "phone-b"])

        // A list without phone-b: its channel closes, and phone-a's reopens at the new list.
        let shorter = try ListedHostsFixture(hosts: ["phone-a"], sharing: f)
        let first = try XCTUnwrap(f.sockets["phone-a"])
        try await channels.open(shorter.log, account: "account-a", linked: [], live: { true }, current: { true },
            timeout: .milliseconds(200))
        XCTAssertEqual(channels.hosts, ["phone-a"])
        XCTAssertEqual(f.sockets["phone-b"]?.cancelCount, 1)
        XCTAssertEqual(first.cancelCount, 1)
        XCTAssertFalse(first === f.sockets["phone-a"])

        channels.membershipCommitted(f.log.head())
        XCTAssertEqual(channels.hosts, [], "A committed list moves every held channel on")

        let other = try ListedHostsFixture(account: "account-b", hosts: ["phone-a"])
        let connects = f.connects
        try await channels.open(other.log, account: "account-a", linked: [], live: { true }, current: { true },
            timeout: .milliseconds(50))
        XCTAssertEqual(f.connects, connects, "Another account's list opens nothing")
        XCTAssertEqual(channels.hosts, [])
        channels.release()
    }

    func testDeclinedOwnerConfirmationOpensNothing() async throws {
        let f = try ListedHostsFixture(hosts: ["phone-a"])
        f.confirm = false
        let channels = try f.channels()
        channels.retain()
        do {
            try await channels.open(f.log, account: "account-a", linked: [], live: { true }, current: { true })
            XCTFail("A declined confirmation must not open a channel")
        } catch {
            XCTAssertEqual(error as? RemoteRecoveryError, .confirmationRequired)
        }
        XCTAssertEqual(f.connects, 0)
        XCTAssertTrue(channels.hosts.isEmpty)
        channels.release()
    }
}
