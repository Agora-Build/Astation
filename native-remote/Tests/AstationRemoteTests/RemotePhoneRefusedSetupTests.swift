import AtemClient
import CryptoKit
import Foundation
import Network
import XCTest
@testable import AstationRemote

/// The Station's manager room, on loopback: it registers any device to account-a, whose encryption is off.
private final class LoopbackRoom: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "loopback-room")

    init() throws {
        let parameters = NWParameters.tcp
        parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async -> UInt16 {
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: queue)
            send(["type": "relayAuthChallenge", "protocol": "relay-auth-1", "challenge": String(repeating: "ab", count: 32)], on: connection)
            receive(on: connection, device: "")
        }
        return await withCheckedContinuation { continuation in
            listener.stateUpdateHandler = { [listener] state in
                guard case .ready = state else { return }
                listener.stateUpdateHandler = nil
                continuation.resume(returning: listener.port!.rawValue)
            }
            listener.start(queue: queue)
        }
    }

    func stop() { listener.cancel() }

    private func receive(on connection: NWConnection, device: String) {
        connection.receiveMessage { [weak self] data, _, _, _ in
            guard let self, let data, let frame = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            let device = frame["astation_id"] as? String ?? device
            switch frame["type"] as? String {
            case "relayAuth": send(["type": "relayAuthResult", "status": "registered"], on: connection)
            case "relayRegisterAccount":
                send(["type": "relayAck", "for": "relayRegisterAccount", "ok": true], on: connection)
                send(["type": "relayAccountState", "devices": [["astation_id": device, "data_account": "account-a"]]], on: connection)
            default:
                send(["type": "relayEncryptionState", "data_account": "account-a", "mode": "off", "kid": NSNull()], on: connection)
            }
            receive(on: connection, device: device)
        }
    }

    private func send(_ frame: [String: Any], on connection: NWConnection) {
        let context = NWConnection.ContentContext(identifier: "frame", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
        connection.send(content: try! JSONSerialization.data(withJSONObject: frame), contentContext: context, completion: .idempotent)
    }
}

private struct FileBackend: RecoveryCheckpointBackend {
    let path: URL
    func read() throws -> Data? { try? Data(contentsOf: path) }
    func write(_ data: Data, creating: Bool) throws { try data.write(to: path, options: .atomic) }
}

/// What the Station holds: an existing list, with one online host, or the one this phone starts.
private final class RefusingStation: @unchecked Sendable {
    let now: HostClock
    let hostKey = Curve25519.Signing.PrivateKey()
    var log: MembershipLog?
    var envelope = Data()
    /// Answers the next appends instead of storing them; nil is a lost reply.
    var refusals: [(Int, Data)?] = []
    private(set) var appended: [String] = []

    init(now: HostClock) { self.now = now }

    func answer(_ request: URLRequest) throws -> (Int, Data) {
        let parts = request.url!.pathComponents
        switch (request.httpMethod!, parts.dropLast().last!, parts.last!) {
        case ("POST", let genesis, "entries"):
            let body = try RemoteRecoveryHTTPTests.requestBody(request), entry = try json(XCTUnwrap(body["entry"]))
            appended.append(entry)
            if !refusals.isEmpty {
                guard let refusal = refusals.removeFirst() else { throw URLError(.networkConnectionLost) }
                return refusal
            }
            if let log { XCTAssertEqual(try log.extend(entries: [entry], now: now).appended, 1) }
            else { log = try MembershipLog.verify(accountId: "account-a", genesisHash: genesis, entries: [entry], now: now) }
            return (200, Data("{\"entry\":\(entry)}".utf8))
        case ("GET", _, "entries"):
            let after = UInt64(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems![0].value!)!
            return (200, try page(XCTUnwrap(log), after: after))
        case ("PUT", "backups", _):
            envelope = Data(try json(RemoteRecoveryHTTPTests.requestBody(request)).utf8)
            return (200, Data("{}".utf8))
        case ("GET", "backups", _): return (200, envelope)
        case ("POST", "probes", _): return (200, try accept(json(RemoteRecoveryHTTPTests.requestBody(request))))
        default:
            XCTFail("Unexpected \(request.httpMethod!) \(request.url!.path)")
            return (500, Data())
        }
    }

    func page(_ log: MembershipLog, after: UInt64 = 0) throws -> Data {
        let head = log.head()
        let entries = log.entriesAfter(seq: after).joined(separator: ",")
        return Data("{\"head\":{\"seq\":\(head.seq),\"hash\":\"\(head.hash)\"},\"entries\":[\(entries)],\"more\":false}".utf8)
    }

    private func accept(_ frame: String) throws -> Data {
        let head = try XCTUnwrap(log).head()
        var accept: [String: Any] = ["ch": "atem-ch1", "op": "accept",
            "e": RemoteRecoveryKit.base64URL(Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation),
            "n": RemoteRecoveryKit.base64URL(Data(repeating: 2, count: 32)),
            "head": ["seq": head.seq, "hash": head.hash], "sig": RemoteRecoveryKit.base64URL(Data(repeating: 0, count: 64))]
        let th2 = Array(try hostAcceptTh2(initJson: frame, acceptJson: json(accept)))
        let payload = Data(stride(from: 0, to: th2.count, by: 2).map { UInt8(String(th2[$0...($0 + 1)]), radix: 16)! })
        accept["sig"] = RemoteRecoveryKit.base64URL(try hostKey.signature(for: signingInput(label: .channelHost, payload: payload)))
        return Data(try json(accept).utf8)
    }

    private func json(_ object: Any) throws -> String {
        try canonicalJson(json: String(decoding: JSONSerialization.data(withJSONObject: object), as: UTF8.self))
    }
}

/// The Station's owner records: it answers a challenge for the list's head, then records the proof or loses its answer.
private final class OwnerStation: AccountOIDCHTTP, @unchecked Sendable {
    enum Answer { case recorded, lost, unavailable, expired }
    let origin: String, claims: AuthClaims, now: () -> UInt64
    var answers: [Answer] = []
    private(set) var asked: [String] = []
    private(set) var proofs: [Data] = []

    init(origin: String, claims: AuthClaims, now: @escaping () -> UInt64) { (self.origin, self.claims, self.now) = (origin, claims, now) }

    func send(_ request: URLRequest) async throws -> (Data, Int) {
        let parts = request.url!.pathComponents, body = try XCTUnwrap(request.httpBody)
        asked.append(parts.last!)
        let genesis = parts[parts.count - 3]
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        if parts.last == "challenge" {
            let head = try XCTUnwrap(fields["head"] as? [String: Any])
            return (Data(try stationBindingChallenge(action: .bind, origin: origin, claims: claims,
                accountId: XCTUnwrap(fields["account_id"] as? String), genesisHash: genesis,
                head: LogHead(seq: XCTUnwrap(head["seq"] as? NSNumber).uint64Value, hash: XCTUnwrap(head["hash"] as? String)),
                signer: XCTUnwrap(fields["signer"] as? String), expectedBinding: .neverBound,
                issuedAt: now(), expiresAt: now() + 30_000).utf8), 200)
        }
        proofs.append(body)
        switch answers.isEmpty ? .recorded : answers.removeFirst() {
        case .lost: throw URLError(.networkConnectionLost)
        case .unavailable: return (Data(), 503)
        case .expired: return (Data(#"{"error":{"code":"binding_proof_expired"}}"#.utf8), 410)
        case .recorded:
            return (try JSONSerialization.data(withJSONObject: ["account": claims.subject, "accountId": "account-a",
                "genesisHash": genesis, "bindingId": "binding-one", "version": 1, "bindingState": "bound"]), 200)
        }
    }
}

/// A phone's first list, and what the Station refuses of it.
@MainActor
final class RemotePhoneRefusedSetupTests: XCTestCase {
    private let origin = "https://station-dev.agora.build"
    private let issuer = "https://auth.dev.agora.build"
    private let refusals = [#"{"error":{"code":"account_has_device_list"}}"#, #"{"error":{"code":"device_list_ended"}}"#]
    private let device = DeviceIdentityFixture()
    private var room: LoopbackRoom!
    private var list: HandoffFixture!
    private var station: RefusingStation!
    private var stores: URL!
    private var loopback = ""
    private var checkpoint: Data?
    private var owners: OwnerStation!
    private var approvals: [RemotePhoneEnrollment.HomeApproval] = []

    override func setUp() async throws {
        room = try LoopbackRoom()
        loopback = "http://127.0.0.1:\(await room.start())"
        list = try HandoffFixture()
        let station = RefusingStation(now: list.now), wall = list.now.wallMs
        self.station = station
        owners = OwnerStation(origin: origin, claims: AuthClaims(issuer: issuer, subject: "account-a", authTime: wall / 1000), now: { wall })
        for origin in [origin, loopback] {
            RecoveryHTTPStub.install(host: try XCTUnwrap(URL(string: origin)?.host)) { try station.answer($0) }
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        stores = directory
        RemoteRecoveryStore.testStorage = (directory, { name in
            FileBackend(path: directory.appendingPathComponent(
                SHA256.hash(data: Data(name.utf8)).map { String(format: "%02x", $0) }.joined() + ".bin"))
        })
    }

    override func tearDown() async throws {
        room.stop()
        for origin in [origin, loopback] { RecoveryHTTPStub.remove(host: try XCTUnwrap(URL(string: origin)?.host)) }
        RemoteRecoveryStore.testStorage = nil
        try? FileManager.default.removeItem(at: stores)
    }

    /// Only setup opens the manager room, so only it uses the loopback Station.
    private func phone(settingUp: Bool = false) throws -> RemotePhoneEnrollment {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecoveryHTTPStub.self]
        let http = try RemoteRecoveryHTTP(relayURL: settingUp ? loopback : origin, configuration: config, accessToken: { "test-account-token" })
        let now = list.now
        let phone = RemotePhoneEnrollment(issuer: issuer, owner: "account-a", station: origin, transport: http,
            identity: try device.load(account: "account-a"), read: { self.checkpoint }, write: { self.checkpoint = $0 }, now: { now })
        let session = AccountLoginSession(configuration: try AccountOIDCConfiguration(issuer: issuer, clientID: "astation",
            resource: origin, requiredScope: "astation.remote"), subject: "account-a", accessToken: "test-account-token",
            refreshToken: "", expiresAt: .distantFuture, authenticatedAt: Int64(now.wallMs / 1000))
        phone.accountSession = { session }
        phone.ownershipHTTP = owners
        return phone
    }

    private func unfinished() throws -> Bool {
        let phone = try phone()
        return try phone.setupUnfinished(in: phone.localMembership())
    }

    private func setUpList() async throws -> RemoteRecoveryKit {
        try await phone(settingUp: true).prepareHomeManager(name: "Phone", current: { true }) { self.approvals.append($0); return true }
    }

    func testSettingUpAPhoneRecordsItsAccountAsTheHostsOwnerUnderTheBackupsAnswer() async throws {
        try phone().confirmHomeKitSaved(await setUpList())
        XCTAssertEqual(approvals, [.setup, .backup])
        XCTAssertEqual(owners.asked, ["challenge", "commit"])
        XCTAssertFalse(try unfinished())
        try await phone().finishSetup(current: { true }) { XCTFail("nothing is left to finish"); return true }
        XCTAssertEqual(owners.asked.count, 2)
    }

    func testAnOwnersRecordWhoseAnswerWasLostGoesAgainWithNobodyAskedAndAnExpiredOneIsFinishedOnce() async throws {
        owners.answers = [.lost, .unavailable, .expired, .recorded]
        try phone().confirmHomeKitSaved(await setUpList())
        XCTAssertFalse(try unfinished(), "one is on its way")
        for expected in [["challenge", "commit", "receipt"], ["challenge", "commit", "receipt", "receipt"]] {
            let phone = try phone(settingUp: true)
            let serving = Task { try await phone.serveHome(label: "Phone", current: { true }) }
            for _ in 0..<200 where owners.asked != expected { try await Task.sleep(for: .milliseconds(10)) }
            serving.cancel()
            _ = await serving.result
            XCTAssertEqual(owners.asked, expected)
        }
        XCTAssertEqual(Set(owners.proofs).count, 1, "the same signed record each time")
        XCTAssertTrue(try unfinished())
        do { try await phone().finishSetup(current: { true }) { false }; XCTFail("declined") }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .confirmationRequired) }
        XCTAssertTrue(try unfinished())
        var asked = 0
        try await phone().finishSetup(current: { true }) { asked += 1; return true }
        XCTAssertEqual(asked, 1)
        XCTAssertFalse(try unfinished())
    }

    func testAStationThatCantRecordTheOwnerDoesntStopTheSetup() async throws {
        owners.answers = [.unavailable, .expired]
        try phone().confirmHomeKitSaved(await setUpList())
        XCTAssertEqual(try phone().setupState(), .enrolled)
        XCTAssertTrue(try phone().canPairHost())
    }

    private func refuse(_ body: String) async throws {
        checkpoint = nil
        station.refusals = [(409, Data(body.utf8))]
        do { _ = try await setUpList(); XCTFail("the Station refused the list") }
        catch { XCTAssertEqual((error as? RemoteRecoveryTransportError)?.refusesNewList, true, "\(error)") }
        XCTAssertEqual(try phone().setupState(), .notEnrolled)
        XCTAssertFalse(try phone().hasHomeSetup())
    }

    func testARefusedNewListIsDroppedAndSettingUpAgainMakesANewOne() async throws {
        for refusal in refusals {
            station.log = nil
            try await refuse(refusal)
            let kit = try await setUpList()
            let first = try station.appended.suffix(3).map { try signedObjectInfo(json: $0).entryHash }
            XCTAssertNotEqual(first[0], first[1])
            XCTAssertEqual(kit.genesisHash, first[1])
            XCTAssertEqual(station.log?.genesisHash(), kit.genesisHash)
            XCTAssertTrue(try phone().hasHomeSetup())
        }
    }

    func testAPhoneWhoseNewListWasRefusedJoinsByInvitationOrRestoresAndTheOtherManagersStay() async throws {
        try list.append(["action": "add_host", "host": ["host_id": "host-a", "host_trust_gen": 3,
            "host_key": ["alg": "ed25519", "pub": RemoteRecoveryKit.base64URL(station.hostKey.publicKey.rawRepresentation)]]])
        station.envelope = Data(try list.backUp(list.accountKey).utf8)
        for refusal in refusals {
            try await refuse(refusal)
            let invitation = try RemoteDeviceEnrollmentInvitation(issuer: issuer, owner: "account-a", station: origin, log: list.log,
                manager: "manager-a", roles: ["view"], now: list.now)
            let code = try await phone().apply(invitation, name: "Phone", current: { true }, confirm: { true })
            XCTAssertEqual(try phone().pendingCode(), code)

            try await refuse(refusal)
            station.log = list.log.snapshot()
            let restored = try await phone().restoreManager(kit: list.kit, current: { true }) { _ in true }
            XCTAssertEqual(restored, .awaitingApproval)
            let log = try XCTUnwrap(station.log), device = try phone().deviceID
            XCTAssertEqual(log.head().seq, list.log.head().seq + 1)
            XCTAssertEqual(log.member(deviceId: device)?.status, .pending)
            XCTAssertEqual(log.member(deviceId: "manager-a")?.status, .active)
            XCTAssertEqual(log.member(deviceId: "phone-ios")?.status, .active)
        }
    }

    func testAnyOtherAnswerKeepsTheFirstEntryAndSendsItAgain() async throws {
        station.refusals = [nil, (409, Data(#"{"error":{"code":"other"}}"#.utf8)), (409, try station.page(list.log)), (503, Data())]
        for _ in 0..<4 {
            do { _ = try await setUpList(); XCTFail("the entry wasn't stored") } catch {}
            XCTAssertEqual(try phone().setupState(), .pending)
        }
        let kit = try await setUpList()
        XCTAssertEqual(station.appended.prefix(5).map { $0 }, Array(repeating: station.appended[0], count: 5))
        XCTAssertEqual(try signedObjectInfo(json: station.appended[0]).entryHash, kit.genesisHash)
    }
}
