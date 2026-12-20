import AtemClient
import CryptoKit
import Foundation
import XCTest
@testable import AstationRemote

@MainActor
final class RemoteManagerRequestRoutingTests: XCTestCase {
    private func sha256(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    /// relay-server's manager_requests_tests.rs pins the same digests.
    func testSigningInputsMatchStationsSharedVector() throws {
        let presence = RemoteManagerReport.Presence(station: "https://station.test", account: "account-test",
            genesis: String(repeating: "ab", count: 32), device: "desk", at: 1_700_000_000_000, active: true)
        let seen = RemoteManagerReport.Seen(station: "https://station.test", account: "account-test",
            genesis: String(repeating: "ab", count: 32), request: String(repeating: "cd", count: 32), device: "desk",
            at: 1_700_000_059_999)
        let presenceInput = try RemoteManagerAccessRequest.input(RemoteManagerReport.presenceLabel, presence)
        let seenInput = try RemoteManagerAccessRequest.input(RemoteManagerReport.seenLabel, seen)
        XCTAssertEqual(sha256(presenceInput), "b20d12619159032cd9987735e9dfc5233673c9919c1327b9627f71e5e6433789")
        XCTAssertEqual(sha256(seenInput), "f872abb1339b8216f90c1bc04502b95e94af1d68de3fd0a0a7f2d6187ed11a91")
        XCTAssertTrue(RemoteManagerReport.isReportInput(presenceInput))
        XCTAssertTrue(RemoteManagerReport.isReportInput(seenInput))
        // A routine report signer can't be used for a decision or any other signed object.
        let decision = try RemoteManagerAccessRequest.input(RemoteManagerAccessRequest.decisionLabel,
            RemoteManagerAccessRequest.Decision.Body(request: String(repeating: "cd", count: 32), signer: "desk",
                answer: .init(action: "approve", opening: RemoteEnrollmentCoding.text(Data(repeating: 1, count: 32)))))
        XCTAssertFalse(RemoteManagerReport.isReportInput(decision))
        XCTAssertFalse(RemoteManagerReport.isReportInput(Data("astation-manager-presence-v1".utf8)))
        XCTAssertFalse(RemoteManagerReport.isReportInput(presenceInput + Data(count: 4096)))
    }

    /// Android's reviewer pins the same opening and commitment.
    func testCodeOpeningMatchesTheSharedVector() throws {
        let opening = try RemoteManagerAccessRequest.opening(code: "012345",
            id: RemoteEnrollmentCoding.text(Data(repeating: 0x22, count: 32)), station: "https://station.test",
            account: "account-test", genesis: String(repeating: "ab", count: 32), head: String(repeating: "cd", count: 32),
            target: "tablet", manager: "desk", sharedSecret: Data(repeating: 0x11, count: 32))
        XCTAssertEqual(opening.map { String(format: "%02x", $0) }.joined(),
            "05c81f4d234fb82a336ab5739200f7ac6e3285a397fd6b4d6f7df40cf7d79a41")
        XCTAssertEqual(RemoteManagerAccessRequest.commitment(opening),
            "db281723ab080c110bc090093b740a9923c45bb805764336cd9f05686df5f0c3")
    }

    func testScheduleIsJudgedAgainstStationsClock() {
        let created: UInt64 = 1_700_000_000_000
        let schedule = RemoteManagerNoticeSchedule(desktop: created, mobile: created + 60_000)
        XCTAssertTrue(schedule.due(desktop: true, now: created))
        XCTAssertFalse(schedule.due(desktop: false, now: created + 59_999))
        XCTAssertEqual(schedule.wait(desktop: false, now: created + 59_999), 1)
        XCTAssertTrue(schedule.due(desktop: false, now: created + 60_000))
        XCTAssertNil(schedule.wait(desktop: false, now: created + 60_000))
        let seen = RemoteManagerNoticeSchedule(desktop: created, mobile: nil)
        XCTAssertFalse(seen.due(desktop: false, now: created + 600_000))
        XCTAssertNil(seen.wait(desktop: false, now: created))
    }

    private struct Phone {
        let auth = P256.Signing.PrivateKey()
        let enc = Curve25519.KeyAgreement.PrivateKey()
        var identity: RemoteDevicePublicIdentity {
            RemoteDevicePublicIdentity(deviceID: "phone-ios", authKey: PublicKeyData(alg: .p256, raw: auth.publicKey.x963Representation),
                encryptionKey: PublicKeyData(alg: .x25519, raw: enc.publicKey.rawRepresentation))
        }
    }

    private func signedRequest(_ fixture: HandoffFixture, phone: Phone, station: String, now: UInt64,
        head: String? = nil) throws -> RemoteManagerAccessRequest.Envelope {
        let log = fixture.log
        let id = RemoteEnrollmentCoding.text(RemoteEnrollmentCoding.random())
        let body = RemoteManagerAccessRequest.Body(station: station, account: log.accountId(), genesis: log.genesisHash(),
            head: head ?? log.head().hash, id: id, target: "phone-ios", name: "Hai's iPhone", created: now - 1_000, expires: now + 299_000,
            commitments: ["manager-a": String(repeating: "0", count: 64)])
        let input = try RemoteManagerAccessRequest.input(RemoteManagerAccessRequest.requestLabel, body)
        let sig = try RemoteP256Signature.normalize(phone.auth.signature(for: input).rawRepresentation)
        return .init(body: body, sig: RemoteEnrollmentCoding.text(sig))
    }

    private func transport(_ handler: @escaping RecoveryHTTPStub.Handler) throws -> (RemoteRecoveryHTTP, String) {
        let host = "routing-" + UUID().uuidString.lowercased() + ".example"
        RecoveryHTTPStub.install(host: host, handler: handler)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecoveryHTTPStub.self]
        return (try RemoteRecoveryHTTP(relayURL: "https://" + host, configuration: config, accessToken: { "manager-token" }), host)
    }

    func testABadRowIsLeftOutAndTimesAreJudgedOnStationsClock() async throws {
        let phone = Phone()
        let fixture = try HandoffFixture(phoneRoles: ["control", "view"], member: phone.identity)
        // This device's clock runs an hour ahead of Station's.
        let station = AstationRemoteTestClock.now - 3_600_000
        var records: [String: String] = [:]
        var listed: [String] = []
        let prefix = "/api/remote/v1/logs/\(fixture.log.genesisHash())/manager-requests"
        let (http, host) = try transport { request in
            let path = try XCTUnwrap(request.url?.path)
            XCTAssertEqual(request.httpMethod, "GET")
            if path == prefix {
                return (200, try JSONSerialization.data(withJSONObject: ["now": station, "requests": listed.map {
                    ["id": $0, "notify": ["desktop": station, "mobile": station]] as [String: Any]
                }] as [String: Any]))
            }
            return (200, Data(try XCTUnwrap(records[String(path.dropFirst(prefix.count + 1))]).utf8))
        }
        defer { RecoveryHTTPStub.remove(host: host) }
        let origin = "https://" + host
        func list(_ envelope: RemoteManagerAccessRequest.Envelope) throws {
            records[envelope.body.id] = "{\"request\":\(try RemoteEnrollmentCoding.json(envelope)),\"decision\":null}"
            listed.append(envelope.body.id)
        }
        let good = try signedRequest(fixture, phone: phone, station: origin, now: station)
        try list(good)
        // Signed by a key the list doesn't hold for that device.
        try list(signedRequest(fixture, phone: Phone(), station: origin, now: station))
        let garbled = RemoteEnrollmentCoding.text(RemoteEnrollmentCoding.random())
        records[garbled] = #"{"request":{"body":{},"sig":""},"decision":null}"#
        listed.append(garbled)
        let entries = fixture.log.entries()
        XCTAssertGreaterThan(entries.count, 1)
        try list(signedRequest(fixture, phone: phone, station: origin, now: station,
            head: signedObjectInfo(json: entries[0]).entryHash))
        // Expired by Station's clock.
        try list(signedRequest(fixture, phone: phone, station: origin, now: station - 300_000))

        let inbox = try await http.managerAccessInbox(log: fixture.log, manager: "manager-a", check: {})
        XCTAssertEqual(inbox.requests.map(\.id), [good.body.id])
        XCTAssertTrue(inbox.recentlyExpired)
        XCTAssertEqual(inbox.due(desktop: false).map(\.id), [good.body.id])

        // A request at a head this list hasn't reached still asks the caller to refresh the list.
        try list(signedRequest(fixture, phone: phone, station: origin, now: station, head: String(repeating: "ef", count: 32)))
        do {
            _ = try await http.managerAccessInbox(log: fixture.log, manager: "manager-a", check: {})
            XCTFail("a request at a newer head was left out")
        } catch { XCTAssertEqual(error as? RemoteRecoveryError, .requiresReview) }
    }

    func testInboxCarriesStationsScheduleAndReportsAreSignedByTheManager() async throws {
        let phone = Phone()
        let fixture = try HandoffFixture(phoneRoles: ["control", "view"], member: phone.identity)
        let now = AstationRemoteTestClock.now
        var envelope: RemoteManagerAccessRequest.Envelope?
        var posts: [(String, [String: Any])] = []
        var presenceStatus = 200
        let (http, host) = try transport { request in
            let path = try XCTUnwrap(request.url?.path)
            let prefix = "/api/remote/v1/logs/\(fixture.log.genesisHash())/"
            XCTAssertTrue(path.hasPrefix(prefix), path)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer manager-token")
            let request_ = try XCTUnwrap(envelope)
            switch (request.httpMethod, String(path.dropFirst(prefix.count))) {
            case ("GET", "manager-requests"):
                return (200, try JSONSerialization.data(withJSONObject: ["now": now, "recently_expired": false, "requests": [
                    ["id": request_.body.id, "target": "phone-ios", "name": "spoofed", "created": request_.body.created,
                     "expires": request_.body.expires, "notify": ["desktop": request_.body.created,
                                                                  "mobile": request_.body.created + 60_000]] as [String: Any]
                ]] as [String: Any]))
            case ("GET", "manager-requests/" + request_.body.id):
                return (200, Data("{\"request\":\(try RemoteEnrollmentCoding.json(request_)),\"decision\":null}".utf8))
            case ("POST", "manager-presence"):
                posts.append(("presence", try RemoteRecoveryHTTPTests.requestBody(request)))
                return presenceStatus == 200 ? (200, Data(#"{"until":42}"#.utf8))
                    : (409, Data(#"{"error":{"code":"manager_presence_stale"}}"#.utf8))
            case ("POST", "manager-requests/" + request_.body.id + "/seen"):
                posts.append(("seen", try RemoteRecoveryHTTPTests.requestBody(request)))
                return posts.count > 2 ? (409, Data(#"{"error":{"code":"manager_request_changed"}}"#.utf8))
                    : (200, Data(#"{"seen":1}"#.utf8))
            default:
                XCTFail("unexpected \(request.httpMethod ?? "") \(path)"); throw URLError(.badURL)
            }
        }
        defer { RecoveryHTTPStub.remove(host: host) }
        envelope = try signedRequest(fixture, phone: phone, station: "https://" + host, now: now)
        let request = try XCTUnwrap(envelope)

        let inbox = try await http.managerAccessInbox(log: fixture.log, manager: "manager-a", check: {})
        XCTAssertEqual(inbox.now, now)
        XCTAssertEqual(inbox.requests.map(\.name), ["Hai's iPhone"], "the verified request's own name, not the listing's")
        XCTAssertEqual(inbox.schedule[request.body.id],
            RemoteManagerNoticeSchedule(desktop: request.body.created, mobile: request.body.created + 60_000))
        XCTAssertEqual(inbox.due(desktop: true).map(\.id), [request.body.id])
        XCTAssertEqual(inbox.due(desktop: false), [])
        XCTAssertEqual(inbox.nextDue(desktop: false), 59_000)

        let managerKey = try XCTUnwrap(fixture.log.member(deviceId: "manager-a")?.authKey)
        func verify(_ label: String, _ posted: [String: Any]) throws -> [String: Any] {
            let body = try XCTUnwrap(posted["body"] as? [String: Any])
            let canonical = try canonicalJson(json: String(decoding: JSONSerialization.data(withJSONObject: body), as: UTF8.self))
            let input = encodeFields(fields: [Data(label.utf8), Data(canonical.utf8)])
            try RemoteManagerAccessRequest.verify(key: managerKey, sig: try XCTUnwrap(posted["sig"] as? String), input: input)
            return body
        }
        let until = try await http.reportManagerPresence(log: fixture.log, device: "manager-a", active: true, at: now,
            sign: fixture.manager.signRaw)
        XCTAssertEqual(until, 42)
        let presence = try verify(RemoteManagerReport.presenceLabel, posts[0].1)
        XCTAssertEqual(presence as NSDictionary, ["station": "https://" + host, "account": fixture.log.accountId(),
            "genesis": fixture.log.genesisHash(), "device": "manager-a", "at": now, "active": true] as NSDictionary)
        presenceStatus = 409
        let stale = try await http.reportManagerPresence(log: fixture.log, device: "manager-a", active: false, at: now,
            sign: fixture.manager.signRaw)
        XCTAssertNil(stale)

        let review = try XCTUnwrap(inbox.requests.first)
        try await http.reportManagerSeen(review, log: fixture.log, at: now, sign: fixture.manager.signRaw)
        let seen = try verify(RemoteManagerReport.seenLabel, posts[2].1)
        XCTAssertEqual(seen["request"] as? String, try request.digest)
        XCTAssertEqual(seen["device"] as? String, "manager-a")
        // Decided elsewhere meanwhile: nothing to report, and not an error.
        try await http.reportManagerSeen(review, log: fixture.log, at: now, sign: fixture.manager.signRaw)

        // Only the manager's own key signs; anything else is caught before it leaves the device.
        let stranger = P256.Signing.PrivateKey()
        do {
            _ = try await http.reportManagerPresence(log: fixture.log, device: "manager-a", active: true, at: now + 1) {
                try RemoteP256Signature.normalize(stranger.signature(for: $0).rawRepresentation)
            }
            XCTFail("a stranger's signature was sent")
        } catch {}
        do {
            _ = try await http.reportManagerPresence(log: fixture.log, device: "phone-ios", active: true, at: now + 1) {
                try RemoteP256Signature.normalize(phone.auth.signature(for: $0).rawRepresentation)
            }
            XCTFail("a non-manager reported presence")
        } catch {}
        XCTAssertEqual(posts.count, 4)
    }
}

private enum AstationRemoteTestClock {
    static var now: UInt64 { UInt64(Date().timeIntervalSince1970 * 1000) }
}
