import AtemClient
import AstationRemote
import CryptoKit
import SwiftUI
import XCTest
@testable import Menubar

/// A signed list whose hosts this Mac reaches only through Station.
@MainActor
final class ListedHostsFixture {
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

    /// Opens channels to `hosts` of `log`, or to every host on this list.
    func open(_ channels: StationHostChannels, _ hosts: Set<String>? = nil, in log: MembershipLog? = nil, linked: Set<String> = [],
        confirm: (() async -> Bool)? = nil, timeout: Duration = .milliseconds(200)) async throws {
        let log = log ?? self.log
        try await channels.open(hosts ?? Set(RemotePhoneEnrollment.hosts(in: log).map(\.atem_device_id)), in: log, account: "account-a",
            linked: linked, deviceCheck: memoryDeviceCheck(log.genesisHash()), confirm: confirm, live: { true }, current: { true },
            timeout: timeout)
    }

    func envelopes(_ host: String) -> [[String: Any]] {
        sockets[host]?.sent.filter { $0["type"] as? String == "channel" } ?? []
    }
}

extension TerminalHubSocket {
    /// The host's answer to an `init` when it has just taken another one.
    func refuseBusy() throws {
        try emit(["type": "channel", "event": "frame", "channel": XCTUnwrap(sent.first?["channel"]),
            "frame": ["ch": "atem-ch1", "op": "error", "code": "busy"]])
    }
}

@MainActor
final class StationHostChannelsTests: XCTestCase {
    private let pause = RemoteHostBusy.pause
    override func tearDown() async throws { RemoteHostBusy.pause = pause }

    /// The host's socket once its `init` has gone.
    private func opened(_ f: ListedHostsFixture, after last: TerminalHubSocket? = nil) async throws -> TerminalHubSocket {
        for _ in 0..<200 where f.sockets["phone-a"] === last || f.envelopes("phone-a").count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        return try XCTUnwrap(f.sockets["phone-a"])
    }

    func testABusyHostIsTriedAgainFiveTimesInAllWhileTheChangeWaits() async throws {
        RemoteHostBusy.pause = { 0 }
        let f = try ListedHostsFixture(hosts: ["phone-a"]), channels = try f.channels()
        channels.retain()
        var waits = true
        let opening = Task { try await f.open(channels, timeout: .seconds(20)); waits = false }
        var socket: TerminalHubSocket?
        for _ in 0..<RemoteHostBusy.limit {
            XCTAssertTrue(waits)
            let next = try await opened(f, after: socket)
            XCTAssertFalse(next === socket)
            try next.refuseBusy()
            socket = next
        }
        try await opening.value
        XCTAssertEqual(channels.hosts, [])
        XCTAssertEqual([f.confirmations, f.connects], [1, 1])
        XCTAssertEqual(socket?.cancelCount, 1)
    }

    func testAClosedChannelIsntTriedAgain() async throws {
        // Long enough for a slow machine to get to the release first.
        RemoteHostBusy.pause = { 0.5 }
        let f = try ListedHostsFixture(hosts: ["phone-a"]), channels = try f.channels()
        channels.retain()
        let opening = Task { try await f.open(channels, timeout: .seconds(20)) }
        let socket = try await opened(f)
        try socket.refuseBusy()
        for _ in 0..<100 where socket.cancelCount == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(channels.hosts, ["phone-a"], "the change still waits")
        channels.release()
        try await opening.value
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertTrue(f.sockets["phone-a"] === socket)
        XCTAssertEqual(channels.hosts, [])
    }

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

    func testOpensARelayChannelOnlyToTheAskedHostsThisMacHasNoChannelTo() async throws {
        let f = try ListedHostsFixture(hosts: ["mac-paired", "phone-paired", "remembered"])
        let channels = try f.channels()
        channels.retain()
        let opening = Task {
            try await f.open(channels, ["mac-paired", "phone-paired", "unlisted"], linked: ["mac-paired"], timeout: .seconds(5))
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

        // Station refusing the route (an offline host) settles the wait at once.
        f.sockets["phone-paired"]?.fail()
        try await opening.value
        XCTAssertEqual(channels.hosts, [])
        XCTAssertEqual(f.sockets["phone-paired"]?.cancelCount, 1)

        try await f.open(channels, ["mac-paired", "phone-paired"], linked: ["mac-paired", "phone-paired"], timeout: .milliseconds(50))
        XCTAssertEqual(f.connects, 1, "Every asked host is linked, so nothing opens and nothing prompts")
        XCTAssertEqual(f.confirmations, 1)
    }

    func testReleaseClosesEveryChannelAndNothingOpensWithoutALease() async throws {
        let f = try ListedHostsFixture(hosts: ["phone-a", "phone-b"])
        let channels = try f.channels()
        try await f.open(channels, timeout: .milliseconds(50))
        XCTAssertEqual(f.connects, 0)
        XCTAssertTrue(f.sockets.isEmpty)

        channels.retain(); channels.retain()
        try await f.open(channels)
        XCTAssertEqual(channels.hosts, ["phone-a", "phone-b"])
        channels.release()
        XCTAssertEqual(channels.hosts, ["phone-a", "phone-b"], "Another signing still holds them")
        channels.release()
        XCTAssertEqual(channels.hosts, [])
        XCTAssertEqual(f.sockets.values.map(\.cancelCount), [1, 1])
    }

    func testAMovedListOrAnotherAccountClosesHeldChannels() async throws {
        let f = try ListedHostsFixture(hosts: ["phone-a", "phone-b"])
        let channels = try f.channels()
        channels.retain()
        try await f.open(channels)
        XCTAssertEqual(channels.hosts, ["phone-a", "phone-b"])

        // A list without phone-b: its channel closes, and phone-a's reopens at the new list.
        let shorter = try ListedHostsFixture(hosts: ["phone-a"], sharing: f)
        let first = try XCTUnwrap(f.sockets["phone-a"])
        try await f.open(channels, in: shorter.log)
        XCTAssertEqual(channels.hosts, ["phone-a"])
        XCTAssertEqual(f.sockets["phone-b"]?.cancelCount, 1)
        XCTAssertEqual(first.cancelCount, 1)
        XCTAssertFalse(first === f.sockets["phone-a"])

        channels.membershipCommitted(f.log.head())
        XCTAssertEqual(channels.hosts, [], "A committed list moves every held channel on")

        let other = try ListedHostsFixture(account: "account-b", hosts: ["phone-a"])
        let connects = f.connects
        try await f.open(channels, in: other.log, timeout: .milliseconds(50))
        XCTAssertEqual(f.connects, connects, "Another account's list opens nothing")
        XCTAssertEqual(channels.hosts, [])
        channels.release()
    }

    /// A host this Mac just paired welcomes the link this Mac opens to it itself, not a channel over Station.
    func testAChangeForAHostJustPairedWaitsForItsFirstWelcome() async throws {
        let f = try ListedHostsFixture(hosts: ["studio"])
        let channels = try f.channels()
        var welcomed = false, asked = 0, waited = false
        let waiting = Task {
            try await channels.firstWelcome({ welcomed }, confirm: { asked += 1; return true }, current: { true }, timeout: .seconds(5))
            waited = true
        }
        try await Task.sleep(for: .milliseconds(50))
        channels.linkWelcomed()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(waited, "another host's link")
        welcomed = true
        channels.linkWelcomed()
        try await waiting.value
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(f.confirmations, 0, "the change's answer covers the link too")
        XCTAssertEqual(f.connects, 0)

        // A host that never answers holds the change no longer than a save waits for one.
        XCTAssertEqual(StationHostChannels.patience, .seconds(15))
        try await channels.firstWelcome({ false }, confirm: { asked += 1; return true }, current: { true }, timeout: .milliseconds(50))
        XCTAssertEqual(asked, 1, "a confirmed connection isn't confirmed again")

        let declined = try f.channels()
        do {
            try await declined.firstWelcome({ true }, confirm: { false }, current: { true })
            XCTFail("The owner declined")
        } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
    }

    /// The link to a host just paired asks to connect first. A change that follows in the same turn takes that question over.
    func testTheChangeAsksInPlaceOfTheLinkThatOpenedJustBeforeIt() async throws {
        let f = try ListedHostsFixture(hosts: ["studio"])
        var asked = 0
        let signer = try AstationChannelSigner(identity: f.identity, keyID: "manager-a", active: { true },
            confirm: { f.confirmations += 1; return true }, restoreForeground: {})
        let channels = StationHostChannels(connector: { _, _ in throw CancellationError() }, signer: { signer }, identity: {
            ClientIdentity(kind: .native, deviceId: "manager-a", keyId: "manager-a", grantJson: nil)
        })
        let link = Task { try await signer.prepare(isCurrent: { true }) }
        let change = Task {
            try await channels.firstWelcome({ true }, confirm: { asked += 1; return true }, current: { true })
        }
        try await link.value
        try await change.value
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(f.confirmations, 0)
    }

    /// Another app comes in front as Touch ID closes. Astation asks for the front a second time before it gives up.
    func testAnotherAppInFrontAfterTheConfirmationIsNotAChangedAccount() async throws {
        for returns in [true, false] {
            let f = try ListedHostsFixture(hosts: ["phone-a"])
            var front = true, restores = 0
            let signer = try AstationChannelSigner(identity: f.identity, keyID: "manager-a", active: { front },
                confirm: { front = false; return true },
                restoreForeground: { restores += 1; if returns, restores == 2 { front = true } })
            let channels = StationHostChannels(connector: { _, _ in f.connects += 1; return { _ in TerminalHubSocket() } },
                signer: { signer }, identity: {
                    ClientIdentity(kind: .native, deviceId: "manager-a", keyId: "manager-a", grantJson: nil)
                })
            channels.retain()
            defer { channels.release() }
            do {
                try await f.open(channels)
                XCTAssertTrue(returns)
            } catch {
                XCTAssertFalse(returns)
                XCTAssertEqual(error as? StationHostChannelsError, .notInFront)
            }
            XCTAssertEqual(restores, 2)
            XCTAssertEqual(f.connects, returns ? 1 : 0)
        }
    }

    func testDeclinedOwnerConfirmationOpensNothing() async throws {
        let f = try ListedHostsFixture(hosts: ["phone-a"])
        f.confirm = false
        let channels = try f.channels()
        channels.retain()
        do {
            try await f.open(channels)
            XCTFail("A declined confirmation must not open a channel")
        } catch {
            XCTAssertEqual(error as? RemoteRecoveryError, .confirmationRequired)
        }
        XCTAssertEqual(f.confirmations, 1)
        // The change it connects for asks in place of the signer, and its owner declining ends the change.
        var asked = 0
        do {
            try await f.open(channels, confirm: { asked += 1; return false })
            XCTFail("A declined confirmation must not open a channel")
        } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(f.connects, 0)
        XCTAssertTrue(channels.hosts.isEmpty)

        f.confirm = true
        try await f.open(channels, confirm: { asked += 1; return true })
        XCTAssertEqual(asked, 2)
        XCTAssertEqual(f.confirmations, 1, "one question, in the change's own words")
        XCTAssertEqual(f.connects, 1)
        channels.release()
    }
}

@MainActor
final class StationSockets {
    var made: [TerminalHubSocket] = []
    var connects = 0
    var closed: [(host: String, link: UUID, reason: String?)] = []
    var confirmations = 0

    func connector(failing: Error? = nil) -> StationHostChannels.Connector {
        { [self] _, _ in
            connects += 1
            if let failing { throw failing }
            return { [self] _ in
                let socket = TerminalHubSocket()
                made.append(socket)
                return socket
            }
        }
    }

    func sessions(failing: Error? = nil) -> StationHostSessions {
        StationHostSessions(connector: connector(failing: failing), receive: { _, _, _ in },
            closed: { [unowned self] in closed.append(($0, $1, $2)) })
    }
}

@MainActor
final class StationHostSessionsTests: XCTestCase {
    private func write(_ sessions: StationHostSessions, _ n: Int, host: String = "phone-a", generation: String,
                       link: UUID) async -> Error? {
        await withCheckedContinuation { done in
            sessions.write(Data(#"{"n":\#(n)}"#.utf8), host: host, generation: generation, link: link) { done.resume(returning: $0) }
        }
    }

    func testEachLinkOpensItsOwnSocketWithItsFirstFrame() async throws {
        let f = try ListedHostsFixture(hosts: ["phone-a"])
        let box = StationSockets()
        let sessions = box.sessions()
        let session = sessions.open(host: "phone-a", account: "account-a", log: f.log)
        XCTAssertEqual(sessions.open(host: "phone-a", account: "account-a", log: f.log), session, "An open session is kept")
        XCTAssertEqual(session.head, f.log.head())
        XCTAssertEqual(box.connects, 0, "Nothing reaches Station before a link writes")

        let first = UUID(), second = UUID()
        let opened = await write(sessions, 1, generation: session.generation, link: first)
        XCTAssertNil(opened)
        _ = await write(sessions, 2, generation: session.generation, link: first)
        XCTAssertEqual(box.made.count, 1)
        XCTAssertEqual(box.made.first?.sent.map { $0["n"] as? Int }, [1, 2])
        _ = await write(sessions, 3, generation: session.generation, link: second)
        XCTAssertEqual(box.made.count, 2, "A reopened link gets a socket of its own")

        sessions.closeLink(first)
        XCTAssertEqual(box.made[0].cancelCount, 1)
        XCTAssertTrue(sessions.renew("phone-a"))
        XCTAssertEqual(box.made[1].cancelCount, 1, "A retry closes the session's links")
        let renewed = try XCTUnwrap(sessions.sessions["phone-a"])
        XCTAssertNotEqual(renewed.generation, session.generation)
        let stale = await write(sessions, 4, generation: session.generation, link: UUID())
        XCTAssertEqual(stale as? RemoteChannelError, .staleLink)
        XCTAssertEqual(box.made.count, 2)
        XCTAssertTrue(box.closed.isEmpty, "Links closed on purpose report nothing")
    }

    func testAFailedSocketOrConnectionReportsWhyOnce() async throws {
        let f = try ListedHostsFixture(hosts: ["phone-a"])
        let box = StationSockets()
        let sessions = box.sessions()
        let session = sessions.open(host: "phone-a", account: "account-a", log: f.log)
        let link = UUID()
        _ = await write(sessions, 1, generation: session.generation, link: link)
        box.made[0].fail()
        for _ in 0..<100 where box.closed.isEmpty { await Task.yield() }
        XCTAssertEqual(box.closed.map(\.host), ["phone-a"])
        XCTAssertEqual(box.closed.first?.link, link)
        XCTAssertNil(box.closed.first?.reason, "A socket with no HTTP refusal leaves the wording to the session")
        XCTAssertEqual(box.made[0].cancelCount, 1)

        let failing = StationSockets()
        let refused = failing.sessions(failing: AccountLoginError.signInRequired)
        let other = refused.open(host: "phone-a", account: "account-a", log: f.log)
        let error = await write(refused, 1, generation: other.generation, link: UUID())
        XCTAssertEqual(error as? AccountLoginError, .signInRequired)
        XCTAssertEqual(failing.closed.map(\.reason), [AccountLoginError.signInRequired.errorDescription])
        XCTAssertTrue(failing.made.isEmpty)
    }

    func testOnlySessionsMatchingTheRuleClose() throws {
        let f = try ListedHostsFixture(hosts: ["phone-a"])
        let longer = try ListedHostsFixture(hosts: ["phone-a", "phone-b"], sharing: f)
        let sessions = StationSockets().sessions()
        sessions.open(host: "phone-a", account: "account-a", log: f.log)
        sessions.open(host: "phone-b", account: "account-a", log: longer.log)
        XCTAssertEqual(sessions.close { $0.head != longer.log.head() }, ["phone-a"])
        XCTAssertEqual(Array(sessions.sessions.keys), ["phone-b"])
        XCTAssertFalse(sessions.renew("phone-a"))
    }

    func testStationRefusalsReadAsReasons() {
        XCTAssertNil(StationChannelSocket.refusal(status: nil))
        XCTAssertNil(StationChannelSocket.refusal(status: 101))
        XCTAssertEqual(StationChannelSocket.refusal(status: 503),
            "This host isn't connected to Station right now. Try again in a moment. If that doesn't help, check that Atem is running on it (atem status).")
        XCTAssertEqual(StationChannelSocket.refusal(status: 418), "Station declined the connection (HTTP 418).")
    }

    func testStationClientIDsNameTheirHost() {
        XCTAssertEqual(StationHostSessions.clientID("Genie-dc1649f-956631ec"), "station-Genie-dc1649f-956631ec")
        XCTAssertEqual(StationHostSessions.host(clientID: "station-Genie-dc1649f-956631ec"), "Genie-dc1649f-956631ec")
        XCTAssertNil(StationHostSessions.host(clientID: "relay-Genie-dc1649f-956631ec"))
    }
}

/// The hub routes a Station client id's session and channel to that session's own Station sockets.
@MainActor
final class StationHostSessionRoutingTests: XCTestCase {
    private let host = "phone-host"
    private var id: String { StationHostSessions.clientID(host) }

    private func hub() throws -> (TerminalHubFixture, StationSockets, ListedHostsFixture) {
        let manager = AstationIdentity.shared.id
        let membership = try ListedHostsFixture(account: manager, manager: manager, hosts: [host])
        let box = StationSockets()
        let signer = try AstationChannelSigner(identity: membership.identity, keyID: manager, active: { true }, confirm: {
            box.confirmations += 1
            return true
        }, restoreForeground: {})
        let log = membership.log
        let f = try TerminalHubFixture(prepareR9Channel: { _ in (log, signer) }, stationConnector: box.connector())
        return (f, box, membership)
    }

    private func waitForOpen(_ box: StationSockets, sockets: Int) async throws {
        for _ in 0..<300 where box.made.count < sockets || (box.made.last?.sent.count ?? 0) < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testAStationClientRoutesItsSessionToItsOwnStationSocket() async throws {
        let (f, box, _) = try hub()
        XCTAssertNil(f.hub.sessionContext(for: id))
        XCTAssertEqual(f.hub.remoteAccessBlockReason(for: id), .offline)

        f.hub.openStationHost(host)
        let context = try XCTUnwrap(f.hub.sessionContext(for: id))
        XCTAssertEqual(context.device, host)
        XCTAssertEqual(context.account, AstationIdentity.shared.id)
        XCTAssertEqual(f.hub.terminalConnection(for: id), context.route)
        XCTAssertNil(f.hub.terminalConnection(for: id, atemId: "another-host"))
        XCTAssertNil(f.hub.remoteAccessBlockReason(for: id), "The signed list admits it; no pairing is needed")
        XCTAssertEqual(f.hub.client(withId: id)?.atemId, host)
        XCTAssertEqual(f.hub.stationSessionHosts, [host])
        let client = try XCTUnwrap(f.hub.sessionClient(for: id))

        try await waitForOpen(box, sockets: 1)
        let socket = try XCTUnwrap(box.made.first)
        XCTAssertEqual(box.made.count, 1)
        XCTAssertEqual(box.confirmations, 1)
        XCTAssertEqual(socket.sent.first?["event"] as? String, "open")
        XCTAssertEqual(socket.sent.first?["transport"] as? String, "relay", "Station accepts only relay opens")
        XCTAssertEqual((socket.sent.dropFirst().first?["frame"] as? [String: Any])?["op"] as? String, "init")
        XCTAssertTrue(f.sockets.identity.isEmpty, "Nothing rides this Mac's identity relay")

        // A socket closed before the host's welcome: the host isn't there. Never silent, always with a retry.
        socket.fail()
        for _ in 0..<300 where client.phase != .failed { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(client.status, StationChannelSocket.notConnected)
        XCTAssertTrue(client.connectionStatus.canReconnect)
        XCTAssertEqual(socket.cancelCount, 1)

        f.hub.requestAgentList(from: id)
        try await waitForOpen(box, sockets: 2)
        XCTAssertEqual(box.made.count, 2)
        XCTAssertEqual(box.made.last?.sent.first?["event"] as? String, "open")
        let renewed = try XCTUnwrap(f.hub.sessionContext(for: id))
        XCTAssertNotEqual(renewed.route.connectionId, context.route.connectionId, "A retry opens a fresh route")
        XCTAssertEqual(client.context, renewed)
    }

    /// Two devices that open their channels in the same second: the host answers one of them `busy`.
    func testABusyHostIsTriedAgainOverANewSocketWithoutAskingTheOwnerAgain() async throws {
        let pause = RemoteHostBusy.pause
        RemoteHostBusy.pause = { 0 }
        defer { RemoteHostBusy.pause = pause }
        let (f, box, _) = try hub()
        f.hub.openStationHost(host)
        let client = try XCTUnwrap(f.hub.sessionClient(for: id)), context = client.context
        try await waitForOpen(box, sockets: 1)
        let status = client.status
        try box.made[0].refuseBusy()
        for _ in 0..<300 where !client.retriesBusyHost { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(client.phase, .connecting)
        XCTAssertEqual(client.status, status)
        XCTAssertEqual(box.made[0].cancelCount, 1)
        client.tick()
        try await waitForOpen(box, sockets: 2)
        XCTAssertEqual((box.made[1].sent.dropFirst().first?["frame"] as? [String: Any])?["op"] as? String, "init")
        XCTAssertEqual(client.phase, .connecting)
        XCTAssertEqual(client.context, context)
        XCTAssertEqual(box.confirmations, 1)

        // Another app came in front meanwhile, which ends the owner's confirmation: it fails as before, and doesn't ask.
        try box.made[1].refuseBusy()
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: nil)
        for _ in 0..<300 where client.phase != .failed { client.tick(); try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(client.status, AstationR9Connection.connectionFailureMessage(RemoteOwnerAuthenticationError.expired))
        XCTAssertEqual([box.confirmations, box.made.count], [1, 2])
    }

    /// A message with files goes out later, maybe when the owner is elsewhere. It mustn't leave this Mac in control then.
    /// The host's client once it is welcome and lists two agents.
    private func welcomed(_ f: TerminalHubFixture, _ other: AtemSessionClient? = nil) throws -> (client: AtemSessionClient, process: String) {
        if other == nil { f.hub.openStationHost(host) }
        let client = try XCTUnwrap(other ?? f.hub.sessionClient(for: id)), context = try XCTUnwrap(client.context)
        let process = "22222222-2222-4222-8222-222222222222", runtime = "11111111-1111-4111-8111-111111111111"
        var welcome = AtemSessionMessage(op: "welcome")
        (welcome.revision, welcome.features, welcome.client_kind, welcome.permissions) = (9, AtemSessionWire.features.sorted(), "native", ["view", "control"])
        (welcome.account_id, welcome.atem_device_id, welcome.host_trust_gen, welcome.runtime_gen) = (context.account, host, 1, runtime)
        welcome.controller_session = "44444444-4444-4444-8444-444444444444"
        welcome.attachment_gen = "33333333-3333-4333-8333-333333333333"
        (welcome.authorization_ms_left, welcome.server_time) = (60_000, 1_760_500_000_000)
        client.channelWelcomed(welcome, from: context.route)
        var list = AtemSessionMessage(op: "sessions")
        (list.runtime_gen, list.runtime_epoch, list.seq) = (runtime, 1, 1)
        list.sessions = try ["ses-aaaaaaaaaaaa", "ses-bbbbbbbbbbbb"].map { session in
            try JSONDecoder().decode(AtemSessionDescriptor.self, from: JSONSerialization.data(withJSONObject: [
                "session_id": session, "process_gen": process, "provider": "codex", "cwd_label": "Astation", "state": "running", "activity": "ready",
                "activity_since": 1, "controller": NSNull(), "capabilities": ["terminal-v1", "chat-v1"], "created_at": 1] as [String: Any]))
        }
        client.receive(list, from: context.route)
        return (client, process)
    }

    func testAstationsCommandsStayHereAndTheMessagesThatGoOutAreKept() throws {
        let (f, _, _) = try hub(), controller = AgentTerminalController(hubManager: f.hub), store = f.hub.earlierMessages
        store.use(account: "owner")
        let (client, _) = try welcomed(f), agent = try XCTUnwrap(f.hub.agentsByClientId[id]?.first)
        controller.open(clientId: id, agent: agent)
        defer { controller.close() }
        let target = try XCTUnwrap(controller.session?.target), chat = EarlierMessages.ChatID(target)
        var sent: [String] { client.journal.snapshot.requests.map(\.digest) }

        controller.prompt = "/links \n"
        controller.send()
        XCTAssertEqual(controller.recall.list, .links)
        XCTAssertEqual(controller.prompt, "")
        XCTAssertEqual(sent, [])
        controller.help.explain(.init(id: "m1", text: "Words"), words: nil, before: [])
        XCTAssertNil(controller.recall.list, "one panel at a time")
        controller.recall.open(.history)
        XCTAssertNil(controller.help.explanation)

        controller.prompt = "//links"
        controller.send()
        XCTAssertEqual(sent, [try AtemSessionJSON.object(["text": .string("/links")]).digest()])
        XCTAssertEqual(controller.recall.list, .history)
        XCTAssertEqual(store.chat(chat).messages.map(\.text), ["/links"])
        XCTAssertEqual(store.sentMessages().map(\.chat), [agent.name])
        XCTAssertEqual(controller.prompt, "", "it waits in the chat")
        XCTAssertEqual(f.hub.chatFiles.messages.map(\.text), ["/links"])
        XCTAssertEqual(store.unsentText(in: chat), "")
        controller.open(clientId: id, agent: agent)
        XCTAssertNil(controller.recall.list)
        XCTAssertEqual(store.chat(chat).messages.count, 1)
    }

    func testAShellCommandLeavesTheBoxOnlyWithTheOwnersYes() async throws {
        let (f, _, _) = try hub(), controller = AgentTerminalController(hubManager: f.hub), store = f.hub.earlierMessages, link = FakeCommandLink()
        let copies = ChatFileSource.folder
        ChatFileSource.folder = f.directory.appendingPathComponent("copies")
        defer { ChatFileSource.folder = copies }
        store.use(account: "owner")
        _ = try f.identity.remotePublicKeys()
        link.keyID = AstationIdentity.shared.id
        let (client, _) = try welcomed(f), agents = try XCTUnwrap(f.hub.agentsByClientId[id]), commands = f.hub.commands(clientID: id)
        controller.open(clientId: id, agent: agents[0])
        defer { controller.close() }
        let chat = EarlierMessages.ChatID(try XCTUnwrap(controller.session?.target)), sender = f.hub.chatFiles
        var reasons: [String] = [], yes = false
        f.hub.confirmCommand = { reasons.append($0); return yes }
        func refused(_ why: String, line: UInt = #line) {
            let typed = controller.prompt
            controller.send()
            XCTAssertEqual(controller.files.notes, [why], line: line)
            XCTAssertNil(commands.question, line: line)
            XCTAssertEqual(controller.prompt, typed, line: line)
        }

        controller.prompt = "!npm test \n"
        refused("Not connected to \(host).")
        commands.connected(link, runtime: "r", offered: true, manages: true)
        commands.receive(.commands(re: nil, on: false))
        refused("Commands are off on \(host). Switch them on, on the host’s page.")
        controller.prompt = "!npm test"
        XCTAssertEqual(controller.files.notes, [], "it was about the other text")
        commands.receive(.commands(re: nil, on: true))

        let file = f.directory.appendingPathComponent("a.txt")
        try Data("text".utf8).write(to: file)
        controller.files.add([ChatFileSource(file)])
        for _ in 0..<400 where controller.files.reading > 0 { try await Task.sleep(for: .milliseconds(5)) }
        refused("A ! command can’t have files.")
        XCTAssertEqual(controller.files.drafts.count, 1)
        controller.files.drafts.forEach { controller.files.remove($0.id) }
        controller.openCanvas()
        controller.canvas.press(.box)
        await controller.sendCanvas()
        XCTAssertEqual(controller.files.notes, ["A ! command can’t have files."])
        XCTAssertEqual(controller.canvas.canvas.things.count, 1)
        controller.canvas.close()

        controller.send()
        XCTAssertEqual(controller.files.notes, [])
        XCTAssertEqual(commands.question?.isInChat, true)
        commands.cancelQuestion()
        controller.send()
        await commands.confirm(try XCTUnwrap(commands.question))
        XCTAssertEqual(reasons, ["run “!npm test” on \(host) in \(agents[0].name)"])
        XCTAssertEqual(controller.prompt, "!npm test")
        XCTAssertEqual(controller.files.notes, [], "a no needs no words")
        XCTAssertEqual(sender.messages.count, 0)

        yes = true
        controller.send()
        await commands.confirm(try XCTUnwrap(commands.question))
        XCTAssertEqual(controller.prompt, "")
        XCTAssertEqual(store.unsentText(in: chat), "")
        XCTAssertEqual(store.chat(chat).messages.map(\.text), [], "as nothing typed in the terminal")
        let message = try XCTUnwrap(sender.messages.first)
        XCTAssertEqual(message.text, "!npm test")
        XCTAssertEqual(message.requestID, link.requests.last)
        XCTAssertEqual(client.journal.snapshot.requests.map(\.digest), [try AtemSessionJSON.object(["text": .string("!npm test")]).digest()])

        // Another chat's box doesn't hear of it.
        controller.open(clientId: id, agent: agents[1])
        controller.prompt = "!ls"
        controller.send()
        controller.open(clientId: id, agent: agents[0])
        controller.prompt = "!ls"
        await commands.confirm(try XCTUnwrap(commands.question))
        XCTAssertEqual(controller.prompt, "!ls")
        XCTAssertEqual(sender.messages.map(\.target.session_id), agents.map(\.id))
    }

    func testTryAgainAsksTheOwnerAnew() async throws {
        let (f, _, _) = try hub(), link = FakeCommandLink(), commands = f.hub.commands(clientID: id), sender = f.hub.chatFiles
        _ = try f.identity.remotePublicKeys()
        link.keyID = AstationIdentity.shared.id
        f.hub.confirmCommand = { _ in true }
        let (client, process) = try welcomed(f), target = try XCTUnwrap(client.target(sessionId: "ses-aaaaaaaaaaaa", process: process))
        commands.connected(link, runtime: "r", offered: true, manages: true)
        commands.receive(.commands(re: nil, on: true))
        commands.askInChat("!ls", in: f.hub.commandChat(target, clientID: id))
        await commands.confirm(try XCTUnwrap(commands.question))
        let first = try XCTUnwrap(sender.messages.first)
        sender.notRun(first.requestID, AtemSessionCommands.lost)
        sender.retry(first.id, through: client)
        XCTAssertEqual(commands.question?.run?.text, "!ls")
        await commands.confirm(try XCTUnwrap(commands.question))
        XCTAssertEqual(sender.messages.count, 1)
        XCTAssertNotEqual(sender.messages.first?.requestID, first.requestID)
        XCTAssertEqual(sender.messages.first?.requestID, link.requests.last)
    }

    func testTheCanvasGoesWithTheMessageInTheBox() async throws {
        let (f, _, _) = try hub(), controller = AgentTerminalController(hubManager: f.hub), canvas = controller.canvas, store = f.hub.earlierMessages
        let copies = ChatFileSource.folder, pictures = ChatPictures.folder
        (ChatFileSource.folder, ChatPictures.folder) = (f.directory.appendingPathComponent("copies"), f.directory.appendingPathComponent("pictures"))
        defer { (ChatFileSource.folder, ChatPictures.folder) = (copies, pictures) }
        store.use(account: "owner")
        let (client, _) = try welcomed(f), agents = try XCTUnwrap(f.hub.agentsByClientId[id])
        let agentsWindow = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: true)
        agentsWindow.isReleasedWhenClosed = false
        let controls = CanvasWindowController(terminal: controller, over: agentsWindow), window = try XCTUnwrap(controls.window)
        window.alphaValue = 0
        var isShown: Bool { window.isVisible }
        controller.openCanvas()
        XCTAssertFalse(isShown, "no chat is open")
        controller.open(clientId: id, agent: agents[0])
        defer { controller.close() }
        controller.openCanvas()
        XCTAssertTrue(isShown)
        XCTAssertEqual(window.title, "Canvas")
        XCTAssertFalse(controller.canSendCanvas, "the paper is empty")
        await controller.sendCanvas()
        controller.prompt = " \n"
        XCTAssertFalse(controller.canSendCanvas)
        controller.prompt = "Draw our hosts"
        XCTAssertTrue(controller.canSendCanvas, "the words ask for a drawing")
        controller.prompt = ""
        XCTAssertEqual(f.hub.chatFiles.messages.count, 0)

        // Another chat closes it, and nothing is lost.
        canvas.press(.box)
        let box = canvas.canvas.things
        XCTAssertTrue(controller.canSendCanvas)
        controller.prompt = "Move this up"
        window.performClose(nil)
        XCTAssertFalse(isShown)
        XCTAssertEqual(controller.prompt, "Move this up")
        controller.openCanvas()
        XCTAssertEqual(canvas.canvas.things, box)
        controller.open(clientId: id, agent: agents[1])
        XCTAssertFalse(isShown)
        XCTAssertEqual(controller.prompt, "")
        controller.openCanvas()
        XCTAssertEqual(canvas.canvas.things, [])
        controller.open(clientId: id, agent: agents[0])
        XCTAssertFalse(isShown)
        controller.openCanvas()
        XCTAssertEqual(canvas.canvas.things, box)
        XCTAssertEqual(controller.prompt, "Move this up")

        let texts = try (1...10).map { index in
            let url = f.directory.appendingPathComponent("\(index).txt")
            try Data("text".utf8).write(to: url)
            return ChatFileSource(url)
        }
        controller.files.add(texts)
        XCTAssertFalse(controller.canSendCanvas, "the files aren't read yet")
        for _ in 0..<400 where controller.files.reading > 0 { try await Task.sleep(for: .milliseconds(5)) }
        await controller.sendCanvas()
        XCTAssertEqual(controller.files.notes, [ChatFileBox.tooMany])
        XCTAssertEqual(canvas.canvas.things, box)
        XCTAssertTrue(isShown)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: ChatFileSource.folder.path), [])
        controller.files.drafts.dropFirst(2).forEach { controller.files.remove($0.id) }

        canvas.room = NSSize(width: 800, height: 400)
        async let first: Void = controller.sendCanvas(), second: Void = controller.sendCanvas()
        _ = await (first, second)
        let message = try XCTUnwrap(f.hub.chatFiles.messages.first), drawn = try XCTUnwrap(message.files.dropLast().last)
        XCTAssertEqual(f.hub.chatFiles.messages.count, 1, "once")
        XCTAssertEqual(message.text, "Move this up")
        XCTAssertEqual(message.files.map(\.name), ["1.txt", "2.txt", "Canvas.png", "Canvas.json"])
        let picture = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: drawn.url)))
        XCTAssertEqual([picture.pixelsWide, picture.pixelsHigh], [1600, 800])
        XCTAssertNotNil(ChatPictures.url(drawn.id), "the chat shows it")
        let list = try JSONSerialization.jsonObject(with: Data(contentsOf: XCTUnwrap(message.files.last).url)) as? [String: Any]
        XCTAssertEqual((list?["things"] as? [[String: Any]])?.map { $0["kind"] as? String }, ["box"])
        XCTAssertEqual(controller.prompt, "")
        XCTAssertEqual(controller.files.drafts, [])
        XCTAssertTrue(isShown, "Claude draws on it next")
        XCTAssertEqual(store.canvas(in: .init(message.target)).things, box)
        XCTAssertEqual(canvas.canvas.sent, .init(requests: [message.id: message.requestID], height: 500))
        XCTAssertEqual(store.chat(.init(message.target)).messages.map(\.text), ["Move this up"])

        canvas.clear()
        controller.prompt = "Draw our hosts"
        await controller.sendCanvas()
        let empty = try XCTUnwrap(f.hub.chatFiles.messages.last), white = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: empty.files[0].url)))
        XCTAssertEqual(empty.files.map(\.name), ["Canvas.png", "Canvas.json"])
        XCTAssertEqual([white.pixelsWide, white.pixelsHigh], [1600, 800])
        XCTAssertEqual(canvas.canvas.sent?.requests, [empty.id: empty.requestID])
        canvas.stepBack()
        XCTAssertEqual(canvas.canvas.things, box)

        // A host that is away takes no canvas, as it takes no message.
        XCTAssertTrue(controller.canSendCanvas)
        client.channelFailed("The connection ended.")
        XCTAssertFalse(controller.composer.canSend)
        XCTAssertFalse(controller.canSendCanvas)
        await controller.sendCanvas()
        XCTAssertEqual(f.hub.chatFiles.messages.count, 2)
        XCTAssertEqual(canvas.canvas.things, box)
        controller.close()
        XCTAssertFalse(isShown)
    }

    func testLeavingTheChatStopsItsFile() throws {
        let (f, _, _) = try hub(), controller = AgentTerminalController(hubManager: f.hub), fetcher = f.hub.chatFiles.fetcher
        _ = try welcomed(f)
        defer { controller.close() }
        controller.files.openFile = { _ in XCTFail("nothing to open"); return true }
        let agents = try XCTUnwrap(f.hub.agentsByClientId[id])
        let file = ChatFileItem(AgentChatFile(file_id: UUID().uuidString.lowercased(), name: "notes.txt", size: 10, media_type: "text/plain",
            digest: String(repeating: "0", count: 64)))
        let ways: [(String, () -> Void)] = [("a tab", { controller.tab = .terminal }), ("another agent", { controller.open(clientId: self.id, agent: agents[1]) }),
            ("a host", { controller.close() }), ("signing out", { f.hub.chatFiles.clear() })]
        for (what, leave) in ways {
            controller.open(clientId: id, agent: agents[0])
            controller.files.open(file)
            XCTAssertTrue(fetcher.isGetting(file.id), what)
            leave()
            XCTAssertFalse(fetcher.isGetting(file.id), what)
            XCTAssertNil(fetcher.shown, what)
        }
    }

    /// Opens the first agent's page with a discussion that talks to nobody.
    private func discussing(_ f: TerminalHubFixture, _ made: MadeUpTalk) async throws -> AgentTerminalController {
        _ = try welcomed(f)
        let controller = AgentTerminalController(hubManager: f.hub)
        made.put(in: controller)
        controller.open(clientId: id, agent: try XCTUnwrap(f.hub.agentsByClientId[id]?.first))
        controller.openTalk()
        for _ in 0..<200 { if case .ask = controller.talk.page { break }; try await Task.sleep(for: .milliseconds(5)) }
        controller.talk.allow()
        made.start()
        XCTAssertTrue(controller.talk.isRunning)
        return controller
    }

    func testADiscussionStandsBesideEveryPage() async throws {
        let (f, _, _) = try hub(), made = MadeUpTalk(), controller = try await discussing(f, made)
        defer { controller.close() }
        // One panel at a time stands beside the chat.
        controller.help.explain(.init(id: "m1", text: "Words"), words: nil, before: [])
        XCTAssertFalse(controller.talk.isShown)
        controller.openTalk()
        XCTAssertTrue(controller.talk.isShown)
        XCTAssertNil(controller.help.explanation)
        controller.recall.open(.links)
        XCTAssertFalse(controller.talk.isShown)
        controller.openTalk()
        XCTAssertNil(controller.recall.list)
        XCTAssertTrue(made.voice.isOn, "it went on all the time")

        let agents = try XCTUnwrap(f.hub.agentsByClientId[id])
        let pages: [(String, () -> Void)] = [("a tab", { controller.tab = .terminal }), ("another agent", { controller.open(clientId: self.id, agent: agents[1]) }),
            ("a host", { controller.close() }), ("another host", { controller.select(client: "other") }), ("a group", { controller.selectedGroup = "group" })]
        for (what, open) in pages {
            open()
            XCTAssertTrue(controller.talk.isRunning && controller.talk.isShown && made.voice.isOn, what)
        }

        // Made small, it stays small on all of them, and comes back at its own chat.
        for (what, open) in pages {
            controller.talk.shrink()
            open()
            // The window does so for a host and a group.
            if controller.selectedGroup != nil || controller.selectedClientId != id { controller.close() }
            XCTAssertTrue(controller.talk.isRunning && controller.talk.isSmall && made.voice.isOn, what)
            controller.showTalk()
            XCTAssertTrue(controller.talk.isShown && !controller.talk.isSmall, what)
            XCTAssertEqual([controller.opened?.agentID, controller.selectedClientId], [agents[0].id, id], what)
            XCTAssertNil(controller.selectedGroup, what)
        }
        // Covered by another panel it is small too, until another page opens.
        controller.recall.open(.links)
        XCTAssertTrue(controller.talk.isSmall)
        controller.close()
        XCTAssertTrue(controller.talk.isShown)
        XCTAssertEqual(made.link.sent.filter { if case .start = $0 { true } else { false } }.count, 1, "one discussion all the time")
        controller.closeTalk()
        XCTAssertFalse(made.voice.isOn)
        XCTAssertNil(controller.talk.page)

        // The question before it starts belongs to its page.
        for (what, open) in pages.dropFirst() {
            controller.open(clientId: id, agent: agents[0])
            controller.openTalk()
            for _ in 0..<200 { if case .ask = controller.talk.page { break }; try await Task.sleep(for: .milliseconds(1)) }
            open()
            XCTAssertNil(controller.talk.page, what)
        }
    }

    func testADiscussionsMessageGoesThroughTheChat() async throws {
        let (f, _, _) = try hub(), made = MadeUpTalk(), controller = AgentTerminalController(hubManager: f.hub)
        _ = try welcomed(f)
        controller.open(clientId: id, agent: try XCTUnwrap(f.hub.agentsByClientId[id]?.first))
        defer { controller.close() }
        // The hub's channel never opens here, so the chat has its own.
        let client = AtemSessionClient(context: { [id] in f.hub.sessionContext(for: id) }, send: { _, _ in true }, files: f.hub.chatFiles,
            sendChat: { _, _ in true }, openChannel: { _ in })
        client.start()
        _ = try welcomed(f, client)
        let chatted = AgentTalkChat(of: try XCTUnwrap(controller.opened), hub: f.hub) { client }
        let talk = RemoteTalk(chat: chatted, voice: made.voice, link: made.link)
        talk.start(language: "en")
        defer { talk.end() }
        made.start()
        let context = try XCTUnwrap(client.context), target = try XCTUnwrap(controller.session?.target), sender = f.hub.chatFiles
        _ = client.readChat(target)
        let chat = try XCTUnwrap(client.chatSnapshot(target)?.chat_id)
        var sequence: UInt64 = 0
        func event(_ op: String, _ fields: [String: Any]) throws {
            let data: [String: Any] = ["v": 1, "op": op, "conversationId": chat, "agentId": target.session_id, "generation": target.process_gen, "sequence": sequence]
            sequence += 1
            guard case .agentChat(let event) = try AstationMessage.decodePacket(JSONSerialization.data(withJSONObject: ["type": "agentChat",
                "data": data.merging(fields) { $1 }])) else { return XCTFail("chat") }
            client.receiveChat(event, from: context.route)
        }
        func message(_ id: String, _ role: String, _ text: String, request: String? = nil, turn: String = "turn-1") throws {
            var fields: [String: Any] = ["messageId": id, "role": role, "turnId": turn, "createdAt": 1_760_500_000_000, "history": sequence < 3,
                "parts": [["id": "p1", "kind": "text", "markdown": text]]]
            fields["requestId"] = request
            try event("message", fields)
        }
        func activity(_ activity: String, _ seq: UInt64) throws {
            var change = AtemSessionMessage(op: "session_changed")
            (change.runtime_gen, change.runtime_epoch, change.seq) = (client.welcome?.runtime_gen, 1, seq)
            change.descriptor = try JSONDecoder().decode(AtemSessionDescriptor.self, from: JSONSerialization.data(withJSONObject: [
                "session_id": target.session_id, "process_gen": target.process_gen, "provider": "codex", "cwd_label": "Astation", "state": "running",
                "activity": activity, "activity_since": 1, "controller": NSNull(), "capabilities": ["terminal-v1", "chat-v1"], "created_at": 1] as [String: Any]))
            client.receive(change, from: context.route)
        }
        func until(_ what: String, _ met: () -> Bool) async throws {
            for _ in 0..<500 where !met() { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(met(), what)
        }
        try event("opened", ["status": ["state": "ready", "since": 1_760_500_000_000]])
        try message("m1", "assistant", "The checks passed.")
        try event("history_end", ["page": ["selector": "newest", "count": 1, "content_bytes": 100, "wire_bytes": 1000, "end": true,
            "coverage": "complete", "truncated": false, "holes": [], "oldest_retained": NSNull()]])
        // The chat came after the discussion's start.
        try await until("the chat is known") { made.link.sent.contains { if case .context(let about, _) = $0 { about.contains("The checks passed.") } else { false } } }

        made.link.heard(.call(id: "a", .askAgent("Is a restore tested?")))
        let waiting = try XCTUnwrap(sender.messages.first)
        XCTAssertEqual(waiting.text, "Is a restore tested?")
        XCTAssertTrue(sender.isDiscussed(request: waiting.requestID))
        XCTAssertEqual(made.link.results, [], "the host hasn't answered")
        var receipt = AtemSessionMessage(op: "receipt")
        (receipt.request_id, receipt.target, receipt.kind, receipt.state, receipt.updated_at) = (waiting.requestID, target, "prompt", .completed, 100)
        client.receive(receipt, from: context.route)
        client.tick()
        talk.refresh()
        XCTAssertEqual(made.link.results, [.asked])
        XCTAssertEqual(sender.messages, [])
        XCTAssertTrue(sender.isDiscussed(request: waiting.requestID), "the chat still marks it")
        XCTAssertFalse(sender.isDiscussed(request: nil))

        try message("m2", "user", "Is a restore tested?", request: waiting.requestID)
        try activity("working", 2)
        try message("m3", "assistant", "Let me look.")
        try await Task.sleep(for: .milliseconds(1_300))
        XCTAssertEqual(made.link.told, [], "the turn still runs")
        try activity("ready", 3)
        try message("m4", "assistant", "Not yet.")
        // Another prompt was asked and answered before the app looked.
        try message("m5", "user", "And the docs?", turn: "turn-2")
        try message("m6", "assistant", "Up to date.", turn: "turn-2")
        try await until("the answer") { !made.link.told.isEmpty }
        XCTAssertEqual(made.link.told, ["[Codex answered] Not yet."])
        guard case .context(let about, _)? = made.link.sent.dropLast().last else { return XCTFail("the chat comes before the news") }
        XCTAssertTrue(about.contains("Not yet."))

        // Stopped before it said anything, and then another prompt was answered.
        let stopped = try chatted.send("And the tablet?")
        receipt.request_id = try XCTUnwrap(sender.messages.first).requestID
        client.receive(receipt, from: context.route)
        client.tick()
        try message("m7", "user", "And the tablet?", request: receipt.request_id, turn: "turn-3")
        try message("m8", "user", "Go on", turn: "turn-4")
        try message("m9", "assistant", "Going on.", turn: "turn-4")
        _ = chatted.delivery(of: stopped)
        try await Task.sleep(for: .milliseconds(1_100))
        XCTAssertEqual(chatted.delivery(of: stopped), .delivered, "a later prompt's answer isn't its own")

        var approval = AtemSessionMessage(op: "approval_request")
        (approval.approval_id, approval.session_id, approval.process_gen) = ("88888888-8888-4888-8888-888888888888", target.session_id, target.process_gen)
        (approval.tool, approval.summary, approval.created_at, approval.always_rules) = ("Bash", "npm test --token=secret", 1_760_500_000_000, [])
        client.receive(approval, from: context.route)
        f.hub.approvalInbox.sync(sourceID: id, client: client, host: "Genie")
        try await until("the approval") { made.link.told.count == 2 }
        XCTAssertEqual(made.link.told.last, "[Codex waits for an approval on the card.]")
        XCTAssertFalse("\(made.link.sent)".contains("secret"))

        // Cancelled where it waits.
        made.link.heard(.call(id: "b", .askAgent("And the phones?")))
        controller.files.cancel(try XCTUnwrap(sender.messages.first).id, through: client)
        talk.refresh()
        XCTAssertEqual(made.link.results.count, 1, "a message the host may have can't be cancelled")
        (receipt.request_id, receipt.state) = (sender.messages.first?.requestID, .rejected)
        client.receive(receipt, from: context.route)
        client.tick()
        talk.refresh()
        XCTAssertEqual(made.link.results.last, .error("The host refused this message."))
        controller.files.cancel(try XCTUnwrap(sender.messages.first).id, through: client)
        talk.refresh()
        XCTAssertEqual(made.link.told.last, "[The user cancelled the message to Codex.]")
        XCTAssertEqual(controller.prompt, "And the phones?")
    }

    func testTheVoiceAIDrawsOnItsChatsCanvasAndSendsIt() async throws {
        let (f, _, _) = try hub(), made = MadeUpTalk(), copies = ChatFileSource.folder, pictures = ChatPictures.folder
        (ChatFileSource.folder, ChatPictures.folder) = (f.directory.appendingPathComponent("copies"), f.directory.appendingPathComponent("pictures"))
        defer { (ChatFileSource.folder, ChatPictures.folder) = (copies, pictures) }
        f.hub.earlierMessages.use(account: "owner")
        let controller = try await discussing(f, made), canvas = controller.canvas, agents = try XCTUnwrap(f.hub.agentsByClientId[id])
        defer { controller.close() }
        canvas.press(.box)
        guard case .start(_, _, _, _, _, false, _)? = made.link.sent.first else { return XCTFail("it is closed") }
        func change(_ id: String, _ x: Int) -> RemoteTalkJSON {
            .fields(["do": .text("add"), "kind": .text("box"), "id": .text(id), "x": .number(Double(x)), "y": .number(100), "w": .number(100), "h": .number(80)])
        }
        made.link.heard(.call(id: "see", .seeCanvas))
        guard case .canvas(let seen)? = made.link.results.last, case .list(let things)? = seen["things"] else { return XCTFail("\(made.link.sent)") }
        XCTAssertEqual(things.count, 1)
        XCTAssertTrue(made.link.sent.contains { if case .context(_, true) = $0 { true } else { false } })

        // Closed, then opened in between. The window leaves the discussion in sight.
        made.link.heard(.draw(call: "draw-1", changes: [change("v1", 100), change("1", 100)]))
        let agentsWindow = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 1200, height: 700), styleMask: [.titled], backing: .buffered, defer: true)
        agentsWindow.isReleasedWhenClosed = false
        let controls = CanvasWindowController(terminal: controller, over: agentsWindow), window = try XCTUnwrap(controls.window)
        window.alphaValue = 0
        XCTAssertEqual(canvas.room.width, 760, "known before it is shown")
        controller.openCanvas()
        XCTAssertLessThanOrEqual(window.frame.maxX, agentsWindow.frame.maxX - ExplainPanel.width)
        XCTAssertTrue(window.firstResponder === canvas.paperView)
        made.link.heard(.draw(call: "draw-1", changes: [change("v2", 300)]))
        made.link.heard(.call(id: "draw-1", .draw))
        XCTAssertEqual(made.link.results.last, .drew(drawn: 2, leftOut: 1))
        XCTAssertEqual(canvas.canvas.things.map(\.id), ["1", "v1", "v2"])

        // Sent as from the canvas, once the owner says so.
        made.link.heard(.call(id: "show", .showMessage("Add this drawing to the docs.", canvas: true)))
        guard case .talk(let talk)? = controller.talk.page else { return XCTFail("it runs") }
        talk.sendCard()
        for _ in 0..<400 where f.hub.chatFiles.messages.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let message = try XCTUnwrap(f.hub.chatFiles.messages.first)
        XCTAssertEqual(message.text, "Add this drawing to the docs.")
        XCTAssertEqual(message.files.map(\.name), ["Canvas.png", "Canvas.json"])
        XCTAssertEqual(canvas.canvas.sent?.requests, [message.id: message.requestID])

        // Without it.
        made.link.heard(.call(id: "show", .showMessage("Go on.", canvas: true)))
        talk.leaveOutCanvas()
        talk.sendCard()
        XCTAssertEqual(f.hub.chatFiles.messages.map(\.files.count), [2, 0])

        // Another page opens while the picture is made.
        made.link.heard(.call(id: "show", .showMessage("And this.", canvas: true)))
        made.link.heard(.draw(call: "draw-2", changes: [change("v3", 500)]))
        talk.sendCard()
        controller.open(clientId: id, agent: agents[1])
        for _ in 0..<400 where f.hub.chatFiles.messages.count < 3 { try await Task.sleep(for: .milliseconds(5)) }
        let last = try XCTUnwrap(f.hub.chatFiles.messages.last)
        XCTAssertEqual(last.target, message.target, "it goes to its own chat")
        XCTAssertEqual(last.files.count, 2)
        made.link.heard(.draw(call: "draw-2", changes: [change("v4", 700)]))
        XCTAssertEqual(canvas.canvas.things, [])
        controller.closeTalk()
        controller.open(clientId: id, agent: agents[0])
        XCTAssertEqual(canvas.canvas.things.map(\.id), ["1", "v1", "v2", "v3", "v4"], "it stays after the discussion")
        XCTAssertEqual(canvas.canvas.sent?.requests[last.id], last.requestID)
    }

    func testAQuestionGoesFromTheTasksToTheChat() throws {
        let (f, _, _) = try hub(), store = f.hub.earlierMessages
        store.use(account: "owner")
        _ = try welcomed(f)
        let agents = try XCTUnwrap(f.hub.agentsByClientId[id])
        let controller = AgentTerminalController(hubManager: f.hub)
        defer { controller.close() }
        controller.open(clientId: id, agent: agents[0], tab: .tasks)
        controller.tasks.text = "How does the login work?"
        controller.sendInChat(controller.tasks)
        XCTAssertEqual(controller.tab, .chat)
        XCTAssertEqual(f.hub.chatFiles.messages.map(\.text), ["How does the login work?"])
        XCTAssertEqual([controller.prompt, controller.tasks.text], ["", ""])
        let target = try XCTUnwrap(controller.session?.target)
        XCTAssertEqual(store.unsentText(in: .init(target), .task), "")

        (controller.prompt, controller.tab, controller.tasks.text) = ("half a thought", .tasks, "And the logout?")
        controller.sendInChat(controller.tasks)
        XCTAssertEqual(controller.prompt, "half a thought\nAnd the logout?", "the owner sends what they were writing")
        XCTAssertEqual(f.hub.chatFiles.messages.count, 1)
    }

    func testTypedTextStaysWithItsAgent() throws {
        let (f, _, _) = try hub(), store = f.hub.earlierMessages
        store.use(account: "owner")
        let (client, _) = try welcomed(f), agents = try XCTUnwrap(f.hub.agentsByClientId[id])
        var controller = AgentTerminalController(hubManager: f.hub)
        controller.open(clientId: id, agent: agents[0])
        (controller.prompt, controller.tasks.text, controller.help.question.text) = ("half a thought", "Tidy up", "And what if")
        controller.open(clientId: id, agent: agents[1])
        XCTAssertEqual([controller.prompt, controller.tasks.text, controller.help.question.text], ["", "", ""])
        controller.prompt = "for the other one"
        // As when the app starts again.
        controller.close()
        controller = AgentTerminalController(hubManager: f.hub)
        defer { controller.close() }
        controller.open(clientId: id, agent: agents[0])
        XCTAssertEqual([controller.prompt, controller.tasks.text, controller.help.question.text], ["half a thought", "Tidy up", "And what if"])
        let target = try XCTUnwrap(controller.session?.target)

        controller.send()
        XCTAssertEqual(controller.prompt, "")
        XCTAssertEqual(store.unsentText(in: .init(target)), "", "it is among the sent ones")
        var receipt = AtemSessionMessage(op: "receipt")
        (receipt.request_id, receipt.target, receipt.kind, receipt.state, receipt.updated_at) = (client.journal.snapshot.requests.last?.requestId,
            target, "prompt", .rejected, 100)
        client.receive(receipt, from: try XCTUnwrap(client.context).route)
        client.tick()
        let refused = try XCTUnwrap(f.hub.chatFiles.messages.first)
        XCTAssertEqual(refused.state, .failed("The host refused this message."))
        controller.prompt = "and more"
        controller.files.cancel(refused.id, through: client)
        XCTAssertEqual(controller.prompt, "half a thought\nand more")
    }

    /// A host that drops for a moment takes nothing away from its agent's page.
    func testAnAgentsPageWaitsForItsHost() async throws {
        let (f, _, _) = try hub(), controller = AgentTerminalController(hubManager: f.hub)
        f.hub.earlierMessages.use(account: "owner")
        defer { controller.close() }
        /// As the Agents window does when hosts come and go.
        func follow() {
            controller.follow(row: AtemClientListModel.selected(controller.selectedClientId, online: f.hub.supportedAtemClients, listed: [host], pinned: nil))
        }
        try await f.start()
        try f.selectHost(host)
        try await f.authenticate()
        let own = f.clientId
        XCTAssertEqual(own, "relay-" + host)
        _ = try welcomed(f, XCTUnwrap(f.hub.sessionClient(for: own)))
        follow()
        controller.open(clientId: own, agent: try XCTUnwrap(f.hub.agentsByClientId[own]?.first))
        let target = try XCTUnwrap(controller.session?.target)
        XCTAssertTrue(controller.composer.canSend)
        XCTAssertFalse(controller.composer.waits)
        controller.help.explain(.init(id: "m1", text: "Words"), words: nil, before: [])
        (controller.prompt, controller.tasks.text, controller.help.question.text) = ("half a thought", "Tidy up", "And what if")
        func isAllThere(_ when: String, line: UInt = #line) {
            XCTAssertEqual([controller.prompt, controller.tasks.text, controller.help.question.text], ["half a thought", "Tidy up", "And what if"], when, line: line)
            XCTAssertNotNil(controller.help.explanation, when, line: line)
            XCTAssertEqual(controller.opened?.agentID, target.session_id, when, line: line)
            XCTAssertEqual(controller.opened?.clientID, controller.selectedClientId, when + ": the window closes another row's page", line: line)
            XCTAssertEqual(controller.chat, target, when, line: line)
        }
        let page = HostedPage(AgentPageView(hub: f.hub, terminal: controller, inbox: f.hub.approvalInbox, activity: f.hub.activity,
            groups: f.hub.accountGroups, help: controller.help, recall: controller.recall, talk: controller.talk,
            commands: f.hub.commands(clientID: own), schedules: controller.schedules, opened: try XCTUnwrap(controller.opened)), width: 1000, height: 600)
        defer { page.close() }
        func notice() -> String? { page.texts.first { $0.hasPrefix("Connection to") || $0.hasPrefix("Couldn’t reconnect") } }
        XCTAssertNil(notice())

        f.socket.fail()
        await f.drain()
        follow()
        XCTAssertEqual(f.hub.supportedAtemClients.map(\.id), [])
        isAllThere("while the host is away")
        XCTAssertNil(controller.session)
        XCTAssertFalse(controller.composer.canSend)
        XCTAssertTrue(controller.composer.waits, "one can go on typing")
        await page.wait { notice() != nil }
        XCTAssertEqual(notice()?.hasSuffix(" lost. Reconnecting…"), true)
        XCTAssertFalse(page.texts.contains("Stopped"))
        controller.prompt += "!"
        controller.send()
        XCTAssertEqual(controller.prompt, "half a thought!", "nothing goes out")
        controller.prompt.removeLast()
        // The task's field stays too, also when it is empty.
        controller.tasks.text = ""
        controller.tab = .tasks
        await page.wait { page.texts.contains("Task deadline") }
        XCTAssertTrue(page.texts.contains("Task deadline"))
        controller.tasks.text = "Tidy up"
        controller.tab = .chat

        // It is back.
        f.generation = UUID().uuidString
        try await f.start()
        try await f.authenticate()
        _ = try welcomed(f, XCTUnwrap(f.hub.sessionClient(for: own)))
        follow()
        isAllThere("once it is back")
        XCTAssertEqual(controller.session?.target, target)
        XCTAssertTrue(controller.composer.canSend)
        await page.wait { notice() == nil }
        XCTAssertNil(notice())

        // It comes back by another connection.
        f.socket.fail()
        await f.drain()
        follow()
        _ = try welcomed(f)
        follow()
        XCTAssertEqual(controller.selectedClientId, id)
        isAllThere("through Station")
        XCTAssertEqual(controller.session, .init(clientID: id, target: target))
        XCTAssertTrue(controller.composer.canSend)

        // Another host's row closes the page, as the window does.
        controller.follow(row: "relay-other")
        XCTAssertEqual(controller.selectedClientId, "relay-other")
    }

    /// The agent's page with a made-up host's schedules.
    private func schedules(_ made: ScheduleHost, on f: TerminalHubFixture, client: String) throws -> (AgentTerminalController, HostedPage) {
        let controller = AgentTerminalController(hubManager: f.hub), store = f.hub.schedules
        f.hub.earlierMessages.use(account: "owner")
        store.items = { [host, weak f] in $0 == host && f?.hub.sessionStatusByClientId.values.contains { $0.phase == .ready } == true ? made.items : nil }
        made.items.onSchedule = { [host] in store.take($0, from: host) }
        controller.select(client: client)
        controller.open(clientId: client, agent: try XCTUnwrap(f.hub.agentsByClientId[client]?.first), tab: .tasks)
        return (controller, HostedPage(AgentPageView(hub: f.hub, terminal: controller, inbox: f.hub.approvalInbox, activity: f.hub.activity,
            groups: f.hub.accountGroups, help: controller.help, recall: controller.recall, talk: controller.talk,
            commands: f.hub.commands(clientID: client), schedules: controller.schedules, opened: try XCTUnwrap(controller.opened)), width: 1100, height: 900))
    }

    func testATaskIsRepeatedFromItsField() async throws {
        let (f, _, _) = try hub(), made = ScheduleHost(), store = f.hub.schedules
        _ = try welcomed(f)
        let (controller, page) = try schedules(made, on: f, client: id)
        defer { page.close(); controller.close() }
        await page.wait { page.texts.contains("Send") }
        XCTAssertFalse(page.texts.contains("Repeat…"), "this host has no schedules")
        XCTAssertFalse(page.texts.contains("Schedules"))
        await store.welcomed(host, made.items)
        await page.wait { page.texts.contains("Repeat…") }

        controller.tasks.text = "Run the tests."
        controller.tasks.hours = 4
        try page.press("Repeat…")
        await page.wait { page.texts.contains("Repeat this task") }
        let form = try XCTUnwrap(controller.schedules.form)
        for text in ["Every 4 hours", "30 days", "Now", "4 hours", "180 runs over 30 days. You’re asked about renewing 3 days before the end.", "Start Schedule"] {
            XCTAssertTrue(page.texts.contains(text), "\(text): \(page.texts)")
        }
        form.plan.interval = ScheduleText.day
        await page.wait { page.texts.contains { $0.hasPrefix("30 runs over 30 days.") } }
        XCTAssertTrue(page.texts.contains { $0.hasPrefix("30 runs over 30 days.") })

        // Left and back again, it is as it was. Cancelled, its text stays in the field.
        controller.tab = .chat
        await page.wait { !page.texts.contains("Repeat this task") }
        controller.tab = .tasks
        await page.wait { page.texts.contains("Repeat this task") }
        XCTAssertTrue(controller.schedules.form === form)
        try page.press("Cancel")
        await page.wait { !page.texts.contains("Repeat this task") }
        XCTAssertEqual(controller.tasks.text, "Run the tests.")
        try page.press("Repeat…")
        await page.wait { page.texts.contains("Start Schedule") }

        made.refusal = "busy"
        try page.press("Start Schedule")
        await page.wait { page.texts.contains("This host has 20 schedules. End one first.") }
        XCTAssertEqual(page.texts.filter { $0 == "This host has 20 schedules. End one first." }.isEmpty, false)
        XCTAssertEqual(controller.tasks.text, "Run the tests.", "nothing is lost")
        made.refusal = nil
        try page.press("Start Schedule")
        await page.wait { !page.texts.contains("Repeat this task") }
        guard case .schedulePut(let schedule, _, 0, "Run the tests.", 14_400_000, let timing, let session)? = made.sent.last else { return XCTFail("\(made.sent)") }
        XCTAssertEqual(timing, ScheduleTiming(everyMs: 14_400_000, lengthMs: 2_592_000_000, firstAt: nil))
        XCTAssertEqual(session, ScheduleSession(sessionId: ScheduleHost.session, processGen: ScheduleHost.process))
        XCTAssertEqual([controller.tasks.text, controller.tasks.note], ["", "Sent without the check. The AI didn’t answer."])
        XCTAssertEqual(f.hub.earlierMessages.unsentText(in: .init(try XCTUnwrap(controller.chat)), .task), "")
        await page.wait { page.texts.contains("Schedules") }
        // A card's button reads as its words.
        for text in ["Schedules", "Tasks", "Run the tests.", "Every 4 hours"] { XCTAssertTrue(page.texts.contains { $0.contains(text) }, "\(text): \(page.texts)") }

        // Its runs are on its page, not among the tasks.
        f.hub.activity.hosts = [host]
        for (id, schedule) in [("t1", nil), ("t2", schedule)] {
            f.hub.activity.take(ActivityEntry(seq: 1, id: id, kind: .task, from: "host:truck", host: host, status: .working, n: 3, createdAt: Date(),
                sessions: [ScheduleHost.session], schedule: schedule), from: host)
        }
        await page.wait { page.texts.contains("Tasks (1)") }
        XCTAssertTrue(page.texts.contains("Tasks (1)"), "\(page.texts)")

        try page.press("Pause")
        await page.wait { page.texts.contains("Resume") }
        XCTAssertTrue(page.texts.contains { $0.hasPrefix("Paused, Ends ") }, "\(page.texts)")
        controller.schedules.show(schedule, host)
        await page.wait { page.texts.contains("End Schedule") }
        for text in ["Schedule", "None while paused", "Every 4 hours, 4 hours each", "0 done, 0 failed, 0 missed"] {
            XCTAssertTrue(page.texts.contains(text), "\(text): \(page.texts)")
        }
        XCTAssertEqual(made.sent.last, .scheduleGet(id: schedule))
    }

    func testAScheduleStaysInSightWhileItsHostIsAway() async throws {
        let (f, _, _) = try hub(), made = ScheduleHost([ScheduleHost.row()]), store = f.hub.schedules, schedule = ScheduleHost.made(1)
        let text = String(repeating: "Run the tests. ", count: 20)
        made.change(schedule, ["text": text])
        try await f.start()
        try f.selectHost(host)
        try await f.authenticate()
        let own = f.clientId
        _ = try welcomed(f, XCTUnwrap(f.hub.sessionClient(for: own)))
        let (controller, page) = try schedules(made, on: f, client: own)
        defer { page.close(); controller.close() }
        await store.welcomed(host, made.items)
        await page.wait { page.texts.contains("Change…") }
        controller.tasks.text = "Something else"
        try page.press("Change…")
        await page.wait { controller.schedules.form?.hasText == true }
        let form = try XCTUnwrap(controller.schedules.form)
        XCTAssertEqual(form.box.text, text, "all of it")
        XCTAssertTrue(form.canStart)
        form.box.text += "Twice."
        form.plan.run = 4 * ScheduleText.hour
        func follow() {
            controller.follow(row: AtemClientListModel.selected(controller.selectedClientId, online: f.hub.supportedAtemClients, listed: [host], pinned: nil))
        }

        f.socket.fail()
        await f.drain()
        follow()
        XCTAssertNil(store.items(host))
        await page.wait { page.texts.contains { $0.hasPrefix("Connection to") } }
        XCTAssertTrue(controller.schedules.form === form)
        XCTAssertTrue(page.texts.contains("Change this schedule"))
        XCTAssertTrue(page.texts.contains { $0.hasPrefix("Every 4 hours") }, "\(page.texts)")
        try page.press("Save")
        XCTAssertFalse(made.sent.contains { if case .schedulePut = $0 { true } else { false } }, "nothing goes out")
        XCTAssertEqual(form.box.text, text + "Twice.")

        // It comes back by another connection.
        _ = try welcomed(f)
        follow()
        XCTAssertEqual(controller.selectedClientId, id)
        XCTAssertTrue(controller.schedules.form === form)
        await page.wait { page.texts.contains { $0.hasPrefix("Connection to") } == false }
        f.hub.schedules.objectWillChange.send()
        for _ in 0..<50 where store.schedule(schedule, host)?.rev == 1 {
            try page.press("Save")
            try await Task.sleep(for: .milliseconds(50))
        }
        guard case .schedulePut(schedule, _, 1, text + "Twice.", 14_400_000, nil, nil)? = made.sent.last else { return XCTFail("\(made.sent)") }
        await page.wait { !page.texts.contains("Change this schedule") }
        XCTAssertFalse(controller.schedules.isShown)
        XCTAssertEqual(controller.tasks.text, "Something else", "the field has its own text")

        // Another host's page has nothing of it.
        controller.schedules.show(schedule, host)
        XCTAssertTrue(controller.schedules.isShown)
        controller.select(client: "relay-other")
        XCTAssertFalse(controller.schedules.isShown)
    }

    func testAChangesTextWaitsUntilItIsSentOrDropped() async throws {
        let (f, _, _) = try hub(), made = ScheduleHost([ScheduleHost.row()]), store = f.hub.schedules, schedule = ScheduleHost.made(1)
        _ = try welcomed(f)
        let (controller, page) = try schedules(made, on: f, client: id)
        defer { page.close(); controller.close() }
        await store.welcomed(host, made.items)
        func change() async throws -> ScheduleForm {
            controller.schedules.change(try XCTUnwrap(store.schedule(schedule, host)), host)
            let form = try XCTUnwrap(controller.schedules.form)
            await form.read()
            return form
        }
        func draft() -> String { f.hub.earlierMessages.unsentText(in: .init(host: host, session: schedule), .schedule) }
        var form = try await change()
        XCTAssertEqual([form.box.text, draft()], ["Run the tests.", ""])
        form.box.text = "Run all tests."
        XCTAssertEqual(draft(), "Run all tests.")
        controller.close()
        controller.open(clientId: id, agent: try XCTUnwrap(f.hub.agentsByClientId[id]?.first), tab: .tasks)
        XCTAssertFalse(controller.schedules.isShown)
        form = try await change()
        XCTAssertEqual(form.box.text, "Run all tests.")

        // Changed on another device meanwhile. What is typed stays.
        made.change(schedule, ["rev": 2, "text": "Run some tests."], tells: false)
        var isDone = await form.start(anyway: true)
        XCTAssertFalse(isDone)
        XCTAssertEqual([form.box.failure, form.box.text, form.whole], ["This schedule has changed. Look at it again.", "Run all tests.", "Run some tests."])
        isDone = await form.start(anyway: true)
        XCTAssertTrue(isDone)
        XCTAssertEqual(draft(), "")
        XCTAssertEqual(store.schedule(schedule, host)?.text, "Run all tests.")
        controller.finished(form)
        XCTAssertFalse(controller.schedules.isShown)

        // Dropped.
        form = try await change()
        form.box.text = "No"
        controller.schedules.cancel()
        XCTAssertEqual(draft(), "")

        // An ended one starts again as a new one.
        made.change(schedule, ["state": "ended", "ended": ScheduleHost.ended, "next_at": NSNull()])
        controller.schedules.startAgain(try XCTUnwrap(store.schedule(schedule, host)), host)
        form = try XCTUnwrap(controller.schedules.form)
        await form.read()
        XCTAssertEqual([form.title, form.button, form.box.text], ["Repeat this task", "Start Schedule", "Run all tests."])
        isDone = await form.start(anyway: true)
        XCTAssertTrue(isDone)
        XCTAssertEqual(store.all(host).map(\.stage), [.ended, .active])
    }

    func testANoticeOpensTheSchedulesPage() async throws {
        let (f, _, _) = try hub(), none: [String: Any] = ["provider": "claude", "cwd_label": "Vox"], store = f.hub.schedules
        let made = ScheduleHost([ScheduleHost.row(), ScheduleHost.row(ScheduleHost.made(2), ["agent": none, "asks_renewal": true])])
        _ = try welcomed(f)
        let controller = AgentTerminalController(hubManager: f.hub), agents = try XCTUnwrap(f.hub.agentsByClientId[id])
        defer { controller.close() }
        store.items = { _ in made.items }
        await store.welcomed(host, made.items)
        XCTAssertEqual(store.notices.map(\.schedule), [ScheduleHost.made(2)])
        func page() -> String? { if case .schedule(let id)? = controller.schedules.pages.last { id } else { nil } }

        controller.show(schedule: ScheduleHost.made(1), host: host)
        XCTAssertEqual([controller.opened?.agentID, controller.tab.rawValue, page()], [agents[0].id, "Tasks", ScheduleHost.made(1)])
        controller.tasks.text = "half a task"
        controller.tab = .chat
        controller.show(schedule: ScheduleHost.made(1), host: host)
        XCTAssertEqual([controller.tab.rawValue, controller.tasks.text, page()], ["Tasks", "half a task", ScheduleHost.made(1)], "the page was open")
        // Its agent isn't there: beside the host's page.
        controller.show(schedule: ScheduleHost.made(2), host: host)
        XCTAssertNil(controller.opened)
        XCTAssertEqual([controller.selectedClientId, page()], [id, ScheduleHost.made(2)])
        XCTAssertEqual(store.notices, [], "the owner looks at it")

        // One thing at a time stands there.
        controller.talk.willOpen()
        XCTAssertFalse(controller.schedules.isShown)
        controller.show(schedule: ScheduleHost.made(2), host: host)
        controller.selectedGroup = "group"
        XCTAssertFalse(controller.schedules.isShown)
    }

    func testAHostsPageNamesTheSchedulesWithoutAnAgent() async throws {
        let (f, _, _) = try hub(), none: [String: Any] = ["provider": "claude", "cwd_label": "Vox"], store = f.hub.schedules
        let made = ScheduleHost([ScheduleHost.row(), ScheduleHost.row(ScheduleHost.made(2), ["agent": none, "text": "Look for new issues.",
            "waits": ["due_at": ScheduleHost.ms(2027, 1, 7, 9), "reason": "no agent running"] as [String: Any]])])
        _ = try welcomed(f)
        let controller = AgentTerminalController(hubManager: f.hub)
        controller.select(client: id)
        store.items = { _ in made.items }
        made.items.onSchedule = { [host] in store.take($0, from: host) }
        await store.welcomed(host, made.items)
        let page = HostedPage(AgentListPanel(hubManager: f.hub, activity: f.hub.activity, groups: f.hub.accountGroups, schedules: controller.schedules,
            clientId: id, onOpenAgent: { _, _, _ in }).modifier(BesideSchedules(hub: f.hub, terminal: controller, panel: controller.schedules)), width: 900, height: 900)
        defer { page.close() }
        await page.wait { page.texts.contains("1 schedule waits for its agent") }
        try page.press("1 schedule waits for its agent")
        await page.wait { page.texts.contains("End Schedule") }
        for text in ["Look for new issues.", "No agent is running"] { XCTAssertTrue(page.texts.contains(text), "\(text): \(page.texts)") }
        controller.schedules.closeAll()

        made.change(ScheduleHost.made(3), ["agent": none, "text": "Look for updates."])
        await page.wait { page.texts.contains("2 schedules wait for their agents") }
        try page.press("2 schedules wait for their agents")
        func lists(_ text: String) -> Bool { page.texts.contains { $0.contains(text) } }
        await page.wait { lists("Look for updates.") }
        XCTAssertTrue(lists("Look for updates."))
        controller.schedules.show(ScheduleHost.made(3), host)
        await page.wait { page.texts.contains("End Schedule") }
        try page.press("Close")
        await page.wait { !page.texts.contains("End Schedule") }
        XCTAssertTrue(lists("Look for updates."), "back at the list")
    }

    func testAMessageTheHostGivesBackWaitsForItsOwnChat() async throws {
        let (f, _, _) = try hub(), controller = AgentTerminalController(hubManager: f.hub)
        let (client, _) = try welcomed(f), agents = try XCTUnwrap(f.hub.agentsByClientId[id])
        controller.open(clientId: id, agent: agents[0])
        defer { controller.close() }
        let target = try XCTUnwrap(controller.session?.target)
        func give(back text: String) throws {
            let id = f.hub.chatFiles.send(text, files: [], to: target, through: client)
            for state in [AtemReceiptState.accepted, .rejected] {
                var receipt = AtemSessionMessage(op: "receipt")
                (receipt.request_id, receipt.target, receipt.kind, receipt.state, receipt.updated_at) = (
                    f.hub.chatFiles.messages.first { $0.id == id }?.requestID, target, "prompt", state, 100)
                if state == .rejected { receipt.detail = "the session ended; not sent" }
                client.receive(receipt, from: try XCTUnwrap(client.context).route)
                client.tick()
            }
        }
        func settle(_ met: () -> Bool) async throws {
            for _ in 0..<200 where !met() { try await Task.sleep(for: .milliseconds(5)) }
        }
        controller.prompt = "typed since"
        try give(back: "Go on")
        try await settle { f.hub.chatFiles.messages.isEmpty }
        XCTAssertEqual(controller.prompt, "Go on\ntyped since")
        XCTAssertEqual(controller.files.notes, ["The session ended; not sent."])

        controller.prompt = ""
        controller.open(clientId: id, agent: agents[1])
        try give(back: "For the first one")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(controller.prompt, "")
        controller.open(clientId: id, agent: agents[0])
        XCTAssertEqual(controller.prompt, "For the first one")
        XCTAssertTrue(f.hub.chatFiles.messages.isEmpty)
    }

    func testTheMenuOverTheChatTakesClicks() throws {
        let (f, _, _) = try hub(), controller = AgentTerminalController(hubManager: f.hub)
        _ = try welcomed(f)
        controller.open(clientId: id, agent: try XCTUnwrap(f.hub.agentsByClientId[id]?.first))
        defer { controller.close() }
        let hosting = NSHostingView(rootView: AgentPageView(hub: f.hub, terminal: controller, inbox: f.hub.approvalInbox, activity: f.hub.activity,
            groups: f.hub.accountGroups, help: controller.help, recall: controller.recall, talk: controller.talk,
            commands: f.hub.commands(clientID: id), schedules: controller.schedules, opened: try XCTUnwrap(controller.opened)))
        let window = KeyWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.alphaValue = 0; window.contentView = hosting; window.orderBack(nil)
        defer { window.close() }
        func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.2)) }
        settle()
        controller.prompt = "/"; settle()
        // On /links, the lower one.
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: 80, y: 66), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
        }
        settle()
        XCTAssertEqual(controller.recall.list, .links)
        XCTAssertEqual(controller.prompt, "")
    }

    func testAListOpensTheChatAtTheQuestion() throws {
        let (f, _, _) = try hub(), controller = AgentTerminalController(hubManager: f.hub), inbox = f.hub.approvalInbox
        f.hub.approvalSessionDidChange = { inbox.sync(sourceID: $0, client: $1, host: $2) }
        let (client, process) = try welcomed(f), agents = try XCTUnwrap(f.hub.agentsByClientId[id])
        var request = AtemSessionMessage(op: "approval_request")
        (request.approval_id, request.session_id, request.process_gen) = ("88888888-8888-4888-8888-888888888888", agents[0].id, process)
        (request.tool, request.summary, request.created_at, request.always_rules) = ("AskUserQuestion", "Merge?", 1, [])
        request.questions = [AtemQuestion(header: "", question: "Merge?", multi_select: false, options: [.init(label: "Yes", description: "")])]
        client.receive(request, from: try XCTUnwrap(client.context).route)
        let entry = try XCTUnwrap(inbox.entries.first)
        controller.open(clientId: id, agent: agents[1])
        defer { controller.close() }

        controller.show(entry)
        XCTAssertEqual(controller.opened?.agentID, agents[0].id)
        XCTAssertEqual([controller.tab, controller.selectedClientId == id ? .chat : .terminal], [.chat, .chat])
        XCTAssertEqual(inbox.shown, entry.id)
        inbox.drafts[entry].choose(0, of: 0, several: false)
        controller.prompt = "half a message"; controller.tab = .terminal
        controller.show(entry)
        XCTAssertEqual(controller.tab, .chat)
        XCTAssertEqual(controller.prompt, "half a message")
        controller.open(clientId: id, agent: agents[1]); controller.open(clientId: id, agent: agents[0])
        XCTAssertEqual(inbox.drafts[entry].answers, [.init(options: [0])], "the choice is there after a look at another agent")
        XCTAssertFalse(controller.prompt.contains("Yes"))
    }

    func testOnlyTheChatInFrontKeepsControl() throws {
        let (f, _, _) = try hub(), controller = AgentTerminalController(hubManager: f.hub)
        let (client, process) = try welcomed(f), agents = try XCTUnwrap(f.hub.agentsByClientId[id])
        let open = try XCTUnwrap(client.target(sessionId: agents[0].id, process: process))
        let other = try XCTUnwrap(client.target(sessionId: agents[1].id, process: process))
        var front = true
        controller.appIsActive = { front }

        XCTAssertFalse(client.keepsControl(open), "its page isn't open")
        controller.open(clientId: id, agent: agents[0])
        XCTAssertEqual(controller.session?.target, open)
        XCTAssertTrue(client.keepsControl(open))
        XCTAssertFalse(client.keepsControl(other))
        front = false
        XCTAssertFalse(client.keepsControl(open), "the owner is in another app")
        front = true
        controller.open(clientId: id, agent: agents[1])
        XCTAssertFalse(client.keepsControl(open))
        XCTAssertTrue(client.keepsControl(other))
        controller.close()
        XCTAssertFalse(client.keepsControl(other))
    }

    func testAMovedListOrTheHostsOwnConnectionClosesItsStationSession() async throws {
        let (f, box, membership) = try hub()
        f.hub.openStationHost(host)
        let client = try XCTUnwrap(f.hub.sessionClient(for: id))
        try await waitForOpen(box, sockets: 1)

        f.hub.stationMembershipCommitted(membership.log.head())
        XCTAssertEqual(f.hub.stationSessionHosts, [host], "The list it opened at keeps it open")
        f.hub.stationMembershipCommitted(LogHead(seq: 9, hash: String(repeating: "c", count: 64)))
        XCTAssertTrue(f.hub.stationSessionHosts.isEmpty)
        XCTAssertNil(f.hub.sessionContext(for: id))
        XCTAssertNil(f.hub.sessionClient(for: id))
        XCTAssertNil(f.hub.client(withId: id))
        XCTAssertEqual(f.hub.remoteAccessBlockReason(for: id), .offline)
        XCTAssertEqual(client.phase, .offline)
        XCTAssertEqual(box.made.first?.cancelCount, 1)

        f.hub.openStationHost(host)
        XCTAssertEqual(f.hub.stationSessionHosts, [host], "It reopens on the owner's next click")
        f.hub.connectedClients.append(ConnectedClient(id: "relay-" + host, clientType: "Atem", connectedAt: Date(), atemId: host))
        XCTAssertTrue(f.hub.stationSessionHosts.isEmpty, "The host's own connection replaces it")
        f.hub.openStationHost(host)
        XCTAssertTrue(f.hub.stationSessionHosts.isEmpty, "A host with its own connection is not opened through Station")
    }
}
