import AtemClient
import CryptoKit
import Foundation
import XCTest
@testable import AstationRemote

/// A manager phone (this device's software identity) and manager-a on one list, with a tablet asking to manage it.
@MainActor
private final class PhoneManagerFixture {
    let device = DeviceIdentityFixture()
    let identity: RemoteAppleDeviceIdentity
    let list: HandoffFixture
    let tabletAuth = P256.Signing.PrivateKey()
    let tabletEnc = Curve25519.KeyAgreement.PrivateKey()
    let code = "482915"
    var clock: HostClock
    var saved: Data?
    var appended: [String] = []
    var log: MembershipLog { list.log }
    var phone: String { identity.publicIdentity.deviceID }

    init() throws {
        identity = try device.load(account: "account-a")
        list = try HandoffFixture(member: identity.publicIdentity)
        clock = list.now
        try list.append(["action": "add", "member": ["device_id": "tablet", "kind": "native", "roles": ["view"],
            "auth_key": ["alg": "p256", "pub": RemoteRecoveryKit.base64URL(tabletAuth.publicKey.x963Representation)],
            "enc_key": ["alg": "x25519", "pub": RemoteRecoveryKit.base64URL(tabletEnc.publicKey.rawRepresentation)]]])
    }

    /// Another native device, added by manager-a.
    func add(_ device: String, roles: [String]) throws {
        try list.append(["action": "add", "member": ["device_id": device, "kind": "native", "roles": roles,
            "auth_key": ["alg": "p256", "pub": RemoteRecoveryKit.base64URL(P256.Signing.PrivateKey().publicKey.x963Representation)],
            "enc_key": ["alg": "x25519",
                        "pub": RemoteRecoveryKit.base64URL(Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation)]]])
    }

    /// The tablet's signed request, committing `code` to every current manager.
    func request(station: String, created: UInt64? = nil) throws -> RemoteManagerAccessRequest.Envelope {
        let id = RemoteEnrollmentCoding.text(RemoteEnrollmentCoding.random())
        var commitments = [String: String]()
        for manager in log.members() where manager.roles.contains("manage") {
            let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: XCTUnwrap(manager.encKey).raw)
            let shared = try tabletEnc.sharedSecretFromKeyAgreement(with: peer).withUnsafeBytes { Data($0) }
            let opening = try RemoteManagerAccessRequest.opening(code: code, id: id, station: station, log: log,
                target: "tablet", manager: manager.deviceId, sharedSecret: shared)
            commitments[manager.deviceId] = RemoteManagerAccessRequest.commitment(opening)
        }
        let start = created ?? clock.wallMs - 1_000
        let body = RemoteManagerAccessRequest.Body(station: station, account: log.accountId(), genesis: log.genesisHash(),
            head: log.head().hash, id: id, target: "tablet", name: "Hai's iPad", created: start, expires: start + 300_000,
            commitments: commitments)
        let input = try RemoteManagerAccessRequest.input(RemoteManagerAccessRequest.requestLabel, body)
        let sig = try RemoteP256Signature.normalize(tabletAuth.signature(for: input).rawRepresentation)
        return .init(body: body, sig: RemoteEnrollmentCoding.text(sig))
    }

    func review(_ envelope: RemoteManagerAccessRequest.Envelope) throws -> RemoteManagerAccessReview {
        try RemoteManagerAccessReview(request: envelope, id: envelope.body.id, station: envelope.body.station,
            manager: phone, log: log, now: clock.wallMs)
    }

    /// manager-a's signed decision on `envelope`, as Station would serve the winner. An approval opens manager-a's
    /// commitment with the code.
    func managerADecision(_ envelope: RemoteManagerAccessRequest.Envelope, action: String) throws -> String {
        var opening: String?
        if action == "approve" {
            let shared = try list.managerEnc.sharedSecretFromKeyAgreement(with: tabletEnc.publicKey).withUnsafeBytes { Data($0) }
            opening = RemoteEnrollmentCoding.text(try RemoteManagerAccessRequest.opening(code: code, id: envelope.body.id,
                station: envelope.body.station, log: log, target: "tablet", manager: "manager-a", sharedSecret: shared))
        }
        let body = try RemoteManagerAccessRequest.Decision.Body(request: envelope.digest, signer: "manager-a",
            answer: .init(action: action, opening: opening))
        let input = try RemoteManagerAccessRequest.input(RemoteManagerAccessRequest.decisionLabel, body)
        return try RemoteEnrollmentCoding.json(RemoteManagerAccessRequest.Decision(body: body,
            sig: RemoteEnrollmentCoding.text(list.manager.signRaw(input))))
    }

    /// The phone's own publication path, with the Station append applied to this list.
    func publish(_ change: RemotePhoneMemberDecision, _ reviewed: MembershipLog, _ confirmation: HostClock?,
        confirm: () async -> Bool) async throws {
        let publisher = RemotePhoneDecisionPublisher(identity: identity, appendEntry: { [self] _, request in
            appended.append(request.entryJson)
            let change = try log.extend(entries: [request.entryJson], now: clock)
            XCTAssertEqual(change.appended, 1)
            return .stored
        }, now: { [self] in clock }, read: { [self] in saved }, write: { [self] in saved = $0 },
            readServiceReceipt: { nil }, writeServiceReceipt: { _ in }, archiveSupersededHostEntry: { _ in })
        try await publisher.publish(head: reviewed.head().hash, decision: change, verified: { [self] in log.snapshot() },
            check: {}, reusing: confirmation, confirm: { _ in await confirm() })
    }
}

@MainActor
final class RemotePhoneManagerRequestsTests: XCTestCase {
    private func station(_ handler: @escaping RecoveryHTTPStub.Handler) throws -> (RemoteRecoveryHTTP, String, String) {
        let host = "phone-manager-" + UUID().uuidString.lowercased() + ".example"
        RecoveryHTTPStub.install(host: host, handler: handler)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecoveryHTTPStub.self]
        return (try RemoteRecoveryHTTP(relayURL: "https://" + host, configuration: config, accessToken: { "manager-token" }),
            "https://" + host, host)
    }

    /// Serves one request's record and records the decisions posted to it. `lost` drops a reply after Station acted.
    private final class RequestStation {
        var envelope: RemoteManagerAccessRequest.Envelope?
        var winner: String?
        var posted: [[String: Any]] = []
        var reads = 0
        var lost: (_ method: String) -> Bool = { _ in false }

        func handle(_ request: URLRequest, genesis: String) throws -> (Int, Data) {
            let envelope = try XCTUnwrap(envelope)
            XCTAssertEqual(request.url?.path, "/api/remote/v1/logs/\(genesis)/manager-requests/\(envelope.body.id)")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer manager-token")
            if request.httpMethod == "POST" {
                let body = try RemoteRecoveryHTTPTests.requestBody(request)
                posted.append(body)
                winner = String(decoding: try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]), as: UTF8.self)
            } else {
                XCTAssertEqual(request.httpMethod, "GET")
                reads += 1
            }
            if lost(request.httpMethod ?? "") { return (503, Data()) }
            return (200, Data("{\"request\":\(try RemoteEnrollmentCoding.json(envelope)),\"decision\":\(winner ?? "null")}".utf8))
        }
    }

    private func setUp(_ f: PhoneManagerFixture) throws -> (RemoteRecoveryHTTP, RequestStation, RemoteManagerAccessReview, String) {
        let state = RequestStation()
        let genesis = f.log.genesisHash()
        let (http, origin, host) = try station { try state.handle($0, genesis: genesis) }
        addTeardownBlock { RecoveryHTTPStub.remove(host: host) }
        state.envelope = try f.request(station: origin)
        return (http, state, try f.review(XCTUnwrap(state.envelope)), origin)
    }

    func testApprovalPostsTheDecisionAndPublishesManagerRolesUnderOneConfirmation() async throws {
        let f = try PhoneManagerFixture()
        let (http, state, review, _) = try setUp(f)
        var confirmations = 0
        let result = try await RemotePhoneManagerReview(identity: f.identity, transport: http, now: { f.clock })
            .decide(review, code: f.code, current: { true }, confirm: { confirmations += 1; return true },
                membership: { f.log.snapshot() }, publish: { change, reviewed, confirmation in
                    try await f.publish(change, reviewed, confirmation) { confirmations += 1; return true }
                })
        XCTAssertEqual(result, .approved)
        XCTAssertEqual(confirmations, 1, "one Face ID covers the decision and the role entry")
        XCTAssertEqual(state.posted.count, 1)
        let body = try XCTUnwrap(state.posted.first?["body"] as? [String: Any])
        XCTAssertEqual(body["signer"] as? String, f.phone)
        XCTAssertEqual((body["answer"] as? [String: Any])?["action"] as? String, "approve")
        XCTAssertEqual(f.appended.count, 1)
        let entry = try signedObjectInfo(json: XCTUnwrap(f.appended.first))
        let action = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(entry.bodyJcs.utf8)) as? [String: Any])
        XCTAssertEqual(action["action"] as? String, "set_roles")
        XCTAssertEqual(action["signer"] as? String, f.phone)
        XCTAssertEqual(f.log.member(deviceId: "tablet")?.roles.sorted(), ["control", "manage", "view"])
        XCTAssertNil(f.saved.flatMap { $0.isEmpty ? nil : $0 }, "nothing is left to retry")
    }

    func testRoleEntryAsksAgainOnceTheDecisionsConfirmationIsOlderThan25Seconds() async throws {
        let f = try PhoneManagerFixture()
        let (http, _, review, _) = try setUp(f)
        var confirmations = 0
        var reads = 0
        let result = try await RemotePhoneManagerReview(identity: f.identity, transport: http, now: { f.clock })
            .decide(review, code: f.code, current: { true }, confirm: { confirmations += 1; return true },
                membership: {
                    reads += 1
                    // The list check after Face ID took long: the entry is signed 26 s after the confirmation.
                    if reads == 2 { f.clock.monoMs += 26_000 }
                    return f.log.snapshot()
                }, publish: { change, reviewed, confirmation in
                    try await f.publish(change, reviewed, confirmation) { confirmations += 1; return true }
                })
        XCTAssertEqual(result, .approved)
        XCTAssertEqual(confirmations, 2)
        XCTAssertEqual(f.log.member(deviceId: "tablet")?.roles.sorted(), ["control", "manage", "view"])
    }

    func testRoleThatCannotBePublishedLeavesAClearError() async throws {
        let f = try PhoneManagerFixture()
        let (http, state, review, _) = try setUp(f)
        do {
            _ = try await RemotePhoneManagerReview(identity: f.identity, transport: http, now: { f.clock })
                .decide(review, code: f.code, current: { true }, confirm: { true },
                    membership: { f.log.snapshot() }, publish: { _, _, _ in throw RemoteRecoveryError.busy })
            XCTFail("an unpublished role was reported as done")
        } catch let error as RemoteManagerReviewError {
            XCTAssertEqual(error, .notFinished(name: "Hai's iPad", reason: RemoteRecoveryError.busy.localizedDescription))
            XCTAssertTrue(error.localizedDescription.contains("couldn't be finished"))
            XCTAssertTrue(error.localizedDescription.contains("request a new code"))
        }
        XCTAssertEqual(state.posted.count, 1, "the approval itself was recorded")
        XCTAssertEqual(f.log.member(deviceId: "tablet")?.roles, ["view"])
    }

    func testOnlyGrantingManageMayAddControlWithIt() throws {
        let f = try PhoneManagerFixture()
        try f.add("laptop", roles: ["control", "view"])
        func body(_ roles: [String], _ role: RemotePhoneTrustedDevice.Role, device: String = "tablet") throws -> String {
            try RemotePhoneMemberDecision.setRoles(device: device, roles: roles, changing: role)
                .body(in: f.log, manager: f.phone, signedAt: f.clock.wallMs, now: f.clock)
        }
        XCTAssertNoThrow(try body(["control", "manage", "view"], .manage))
        XCTAssertNoThrow(try body(["manage", "view"], .manage))
        XCTAssertThrowsError(try body(["control", "manage", "view"], .control))
        XCTAssertThrowsError(try body(["control", "view"], .manage))
        XCTAssertNoThrow(try body(["control", "manage", "view"], .manage, device: "laptop"))
        // Adds manage and drops control: the same two roles change, but it isn't a promotion.
        XCTAssertThrowsError(try body(["manage", "view"], .manage, device: "laptop"))
    }

    func testTakingManageAwaySetsControlInTheSameEntry() throws {
        let f = try PhoneManagerFixture()
        try f.add("laptop", roles: ["control", "manage", "view"])
        try f.add("desktop", roles: ["manage", "view"])
        func body(_ roles: [String], _ role: RemotePhoneTrustedDevice.Role, device: String) throws -> String {
            try RemotePhoneMemberDecision.setRoles(device: device, roles: roles, changing: role)
                .body(in: f.log, manager: f.phone, signedAt: f.clock.wallMs, now: f.clock)
        }
        for device in ["laptop", "desktop"] {
            for roles in [["view"], ["control", "view"]] {
                let fields = try JSONSerialization.jsonObject(with: Data(body(roles, .manage, device: device).utf8)) as? [String: Any]
                XCTAssertEqual(fields?["action"] as? String, "set_roles")
                XCTAssertEqual(fields?["roles"] as? [String], roles, device)
            }
            XCTAssertThrowsError(try body([], .manage, device: device), "view stays")
        }
        // Only as a change of manager access.
        XCTAssertThrowsError(try body(["view"], .control, device: "laptop"))
        XCTAssertThrowsError(try body(["control", "view"], .control, device: "desktop"))
    }

    func testDenialPostsOnlyTheDecision() async throws {
        let f = try PhoneManagerFixture()
        let (http, state, review, _) = try setUp(f)
        var confirmations = 0
        let result = try await RemotePhoneManagerReview(identity: f.identity, transport: http, now: { f.clock })
            .decide(review, code: nil, current: { true }, confirm: { confirmations += 1; return true },
                membership: { f.log.snapshot() }, publish: { _, _, _ in XCTFail("a denial published a role") })
        XCTAssertEqual(result, .denied)
        XCTAssertEqual(confirmations, 1)
        let answer = try XCTUnwrap((state.posted.first?["body"] as? [String: Any])?["answer"] as? [String: Any])
        XCTAssertEqual(answer["action"] as? String, "deny")
        XCTAssertNil(answer["opening"])
        XCTAssertEqual(f.log.member(deviceId: "tablet")?.roles, ["view"])
    }

    func testWrongCodeIsRefusedBeforeTheOwnerIsAskedOrAnythingIsSent() async throws {
        let f = try PhoneManagerFixture()
        let (http, state, review, _) = try setUp(f)
        var confirmations = 0
        do {
            _ = try await RemotePhoneManagerReview(identity: f.identity, transport: http, now: { f.clock })
                .decide(review, code: "482916", current: { true }, confirm: { confirmations += 1; return true },
                    membership: { f.log.snapshot() }, publish: { _, _, _ in XCTFail("published") })
            XCTFail("a wrong code was accepted")
        } catch { XCTAssertEqual(error as? RemoteDeviceEnrollmentError, .invalidProof) }
        XCTAssertEqual(confirmations, 0)
        XCTAssertTrue(state.posted.isEmpty)
        XCTAssertEqual(f.device.crypto.signatures, 0)
    }

    func testAWinnerAlreadyDecidedIsReturnedWithoutSigning() async throws {
        let f = try PhoneManagerFixture()
        let (http, state, review, _) = try setUp(f)
        let envelope = try XCTUnwrap(state.envelope)
        state.winner = try f.managerADecision(envelope, action: "deny")
        var confirmations = 0
        let decider = RemotePhoneManagerReview(identity: f.identity, transport: http, now: { f.clock })
        let first = try await decider.decide(review, code: f.code, current: { true },
            confirm: { confirmations += 1; return true }, membership: { f.log.snapshot() },
            publish: { _, _, _ in XCTFail("published") })
        XCTAssertEqual(first, .denied)
        XCTAssertEqual(confirmations, 0)

        // manager-a answers while this phone's owner is still authenticating.
        state.winner = nil
        let second = try await decider.decide(review, code: f.code, current: { true }, confirm: {
            confirmations += 1
            state.winner = try? f.managerADecision(envelope, action: "deny")
            return true
        }, membership: { f.log.snapshot() }, publish: { _, _, _ in XCTFail("published") })
        XCTAssertEqual(second, .denied)
        XCTAssertEqual(confirmations, 1)
        XCTAssertTrue(state.posted.isEmpty)
        XCTAssertEqual(f.device.crypto.signatures, 0)
    }

    func testALostApprovalIsFinishedOnRetryAndReportedAddedOnlyOnceTheRoleIsListed() async throws {
        let f = try PhoneManagerFixture()
        let (http, state, review, _) = try setUp(f)
        let decider = RemotePhoneManagerReview(identity: f.identity, transport: http, now: { f.clock })
        var confirmations = 0
        func publish(_ change: RemotePhoneMemberDecision, _ reviewed: MembershipLog, _ confirmation: HostClock?) async throws {
            try await f.publish(change, reviewed, confirmation) { confirmations += 1; return true }
        }
        // Station records the approval, but its reply and the read-back after it are both lost.
        state.lost = { $0 == "POST" || state.reads > 2 }
        do {
            let result = try await decider.decide(review, code: f.code, current: { true },
                confirm: { confirmations += 1; return true }, membership: { f.log.snapshot() }, publish: publish)
            XCTFail("reported \(result) with no role on the list")
        } catch {
            XCTAssertEqual(error as? RemoteRecoveryTransportError, .unavailable)
        }
        XCTAssertEqual(state.posted.count, 1)
        XCTAssertTrue(f.appended.isEmpty)
        XCTAssertEqual(f.log.member(deviceId: "tablet")?.roles, ["view"])

        // The owner approves again: the recorded approval is finished, not decided twice.
        state.lost = { _ in false }
        let result = try await decider.decide(review, code: f.code, current: { true },
            confirm: { confirmations += 1; return true }, membership: { f.log.snapshot() }, publish: publish)
        XCTAssertEqual(result, .approved)
        XCTAssertEqual(state.posted.count, 1)
        XCTAssertEqual(confirmations, 2, "finishing asks the owner once")
        XCTAssertEqual(f.appended.count, 1)
        XCTAssertEqual(f.log.member(deviceId: "tablet")?.roles.sorted(), ["control", "manage", "view"])
    }

    func testAnotherManagersUnpublishedApprovalIsFinishedOnlyByAnApprovingPhone() async throws {
        let f = try PhoneManagerFixture()
        let (http, state, review, _) = try setUp(f)
        state.winner = try f.managerADecision(XCTUnwrap(state.envelope), action: "approve")
        let decider = RemotePhoneManagerReview(identity: f.identity, transport: http, now: { f.clock })
        var confirmations = 0
        do {
            let result = try await decider.decide(review, code: nil, current: { true },
                confirm: { confirmations += 1; return true }, membership: { f.log.snapshot() },
                publish: { _, _, _ in XCTFail("a denial published a role") })
            XCTFail("reported \(result) with no role on the list")
        } catch {
            XCTAssertEqual(error as? RemoteManagerReviewError, .alreadyApproved(name: "Hai's iPad"))
        }
        XCTAssertEqual(confirmations, 0)

        let result = try await decider.decide(review, code: f.code, current: { true },
            confirm: { confirmations += 1; return true }, membership: { f.log.snapshot() },
            publish: { change, reviewed, confirmation in
                XCTAssertNil(confirmation, "the owner hasn't confirmed anything yet")
                try await f.publish(change, reviewed, confirmation) { confirmations += 1; return true }
            })
        XCTAssertEqual(result, .approved)
        XCTAssertEqual(confirmations, 1)
        XCTAssertTrue(state.posted.isEmpty, "manager-a's decision stands")
        let entry = try signedObjectInfo(json: XCTUnwrap(f.appended.first))
        let action = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(entry.bodyJcs.utf8)) as? [String: Any])
        XCTAssertEqual(action["signer"] as? String, f.phone)
        XCTAssertEqual(f.log.member(deviceId: "tablet")?.roles.sorted(), ["control", "manage", "view"])
    }

    func testAnApprovalCantBeFinishedOnceTheListMoves() async throws {
        let f = try PhoneManagerFixture()
        let (http, state, review, _) = try setUp(f)
        do {
            let result = try await RemotePhoneManagerReview(identity: f.identity, transport: http, now: { f.clock })
                .decide(review, code: f.code, current: { true }, confirm: { true }, membership: { f.log.snapshot() },
                    publish: { change, reviewed, confirmation in
                        // Another manager changes the list between the approval and its role entry.
                        try f.add("laptop", roles: ["view"])
                        try await f.publish(change, reviewed, confirmation) { true }
                    })
            XCTFail("reported \(result) with no role on the list")
        } catch let error as RemoteManagerReviewError {
            XCTAssertEqual(error, .notFinished(name: "Hai's iPad",
                reason: "The device list changed before its manager access was added."))
            XCTAssertTrue(error.localizedDescription.contains("couldn't be finished"))
            XCTAssertTrue(error.localizedDescription.contains("request a new code"))
        }
        XCTAssertEqual(state.posted.count, 1)
        XCTAssertTrue(f.appended.isEmpty)
        XCTAssertEqual(f.log.member(deviceId: "tablet")?.roles, ["view"])
    }

    func testARoleAlreadyOnTheListIsReportedAddedWithoutPublishing() async throws {
        let f = try PhoneManagerFixture()
        let (http, state, review, _) = try setUp(f)
        let decider = RemotePhoneManagerReview(identity: f.identity, transport: http, now: { f.clock })
        // This phone's approval wins, but manager-a publishes the role first, so this phone's entry is refused.
        let result = try await decider.decide(review, code: f.code, current: { true }, confirm: { true },
            membership: { f.log.snapshot() }, publish: { change, reviewed, confirmation in
                try f.list.append(["action": "set_roles", "device_id": "tablet", "roles": ["control", "manage", "view"]])
                try await f.publish(change, reviewed, confirmation) { true }
            })
        XCTAssertEqual(result, .approved)
        XCTAssertTrue(f.appended.isEmpty)

        // Reviewed again later: the listed role answers before anything is read, confirmed or signed.
        let reads = state.reads
        let signatures = f.device.crypto.signatures
        var confirmations = 0
        for code in [f.code, nil] {
            let again = try await decider.decide(review, code: code, current: { true },
                confirm: { confirmations += 1; return true }, membership: { f.log.snapshot() },
                publish: { _, _, _ in XCTFail("published") })
            XCTAssertEqual(again, .approved)
        }
        XCTAssertEqual(confirmations, 0)
        XCTAssertEqual(state.reads, reads)
        XCTAssertEqual(state.posted.count, 1)
        XCTAssertEqual(f.device.crypto.signatures, signatures)
    }

    func testSeenIsARoutineSignatureByThisManager() async throws {
        let f = try PhoneManagerFixture()
        var posted: [String: Any]?
        var envelope: RemoteManagerAccessRequest.Envelope?
        let genesis = f.log.genesisHash()
        let (http, origin, host) = try station { request in
            let id = try XCTUnwrap(envelope).body.id
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.path, "/api/remote/v1/logs/\(genesis)/manager-requests/\(id)/seen")
            posted = try RemoteRecoveryHTTPTests.requestBody(request)
            return (200, Data(#"{"seen":1}"#.utf8))
        }
        defer { RecoveryHTTPStub.remove(host: host) }
        envelope = try f.request(station: origin)
        let review = try f.review(XCTUnwrap(envelope))
        try await http.reportManagerSeen(review, log: f.log, at: f.clock.wallMs, sign: f.identity.signManagerReport)

        let report = try XCTUnwrap(posted)
        let body = try XCTUnwrap(report["body"] as? [String: Any])
        XCTAssertEqual(body["device"] as? String, f.phone)
        XCTAssertEqual(body["request"] as? String, try XCTUnwrap(envelope).digest)
        let canonical = try canonicalJson(json: String(decoding: JSONSerialization.data(withJSONObject: body), as: UTF8.self))
        try RemoteManagerAccessRequest.verify(key: f.identity.publicIdentity.authKey, sig: XCTUnwrap(report["sig"] as? String),
            input: encodeFields(fields: [Data(RemoteManagerReport.seenLabel.utf8), Data(canonical.utf8)]))
        XCTAssertEqual(f.device.crypto.noninteractiveSignatures, 1, "no owner prompt")
        XCTAssertEqual(f.device.crypto.signatures, 0)

        let decision = try review.prepare(code: nil, log: f.log, now: f.clock.wallMs) { _ in Data() }
        XCTAssertThrowsError(try f.identity.signManagerReport(decision.signingInput), "the routine signer signs reports only")
    }

    // MARK: The notice poller

    private func inbox(_ f: PhoneManagerFixture, now: UInt64, _ rows: [(RemoteManagerAccessReview, UInt64?)]) -> RemoteManagerInbox {
        RemoteManagerInbox(now: now, requests: rows.map(\.0), recentlyExpired: false, schedule: Dictionary(uniqueKeysWithValues:
            rows.map { ($0.0.id, RemoteManagerNoticeSchedule(desktop: $0.0.envelope.body.created, mobile: $0.1)) }))
    }

    func testPollerShowsOnlyPhoneDueRequestsAndAsksAgainWhenTheNextFallsDue() async throws {
        let f = try PhoneManagerFixture()
        let origin = "https://station-dev.agora.build"
        let created = f.clock.wallMs - 1_000
        let deskFirst = try f.review(f.request(station: origin, created: created))
        let noDesk = try f.review(f.request(station: origin, created: created))
        // Seen on a desktop before it fell due on phones: it never does.
        let seenEarly = try f.review(f.request(station: origin, created: created))
        var replies = [
            // A desktop manager was active for one request; the other has none.
            inbox(f, now: created + 1_000, [(deskFirst, created + 60_000), (noDesk, created), (seenEarly, nil)]),
            inbox(f, now: created + 55_000, [(deskFirst, created + 60_000), (noDesk, created), (seenEarly, nil)]),
            inbox(f, now: created + 60_000, [(deskFirst, created + 60_000), (noDesk, created), (seenEarly, nil)]),
            // Decided elsewhere: it leaves the inbox.
            inbox(f, now: created + 61_000, [(deskFirst, created + 60_000), (seenEarly, nil)]),
            // Seen once due on phones: it stays due until it closes.
            inbox(f, now: created + 62_000, [(deskFirst, created + 60_000), (seenEarly, nil)]),
            inbox(f, now: created + 63_000, [(seenEarly, nil)])
        ]
        var changes = 0
        let notices = RemotePhoneManagerNotices(read: { replies.removeFirst() }, changed: { changes += 1 })

        var delay = await notices.poll()
        XCTAssertEqual(notices.due.map(\.id), [noDesk.id])
        XCTAssertEqual(delay, RemotePhoneManagerNotices.pollInterval)
        XCTAssertEqual(changes, 1)
        delay = await notices.poll()
        XCTAssertEqual(delay, 5, accuracy: 0.001, "polls again when the 60 s notice falls due")
        XCTAssertEqual(changes, 1, "an unchanged list isn't announced")
        delay = await notices.poll()
        XCTAssertEqual(Set(notices.due.map(\.id)), [deskFirst.id, noDesk.id])
        XCTAssertEqual(delay, RemotePhoneManagerNotices.pollInterval)
        await notices.poll()
        XCTAssertEqual(notices.due.map(\.id), [deskFirst.id])
        await notices.poll()
        XCTAssertEqual(notices.due.map(\.id), [deskFirst.id])
        await notices.poll()
        XCTAssertEqual(notices.due, [])
        XCTAssertEqual(changes, 4)
    }

    func testPollerBacksOffOnFailureAndClearsOnStopEvenWithAReplyInFlight() async throws {
        let f = try PhoneManagerFixture()
        let request = try f.review(f.request(station: "https://station-dev.agora.build"))
        let due = inbox(f, now: f.clock.wallMs, [(request, f.clock.wallMs - 1_000)])
        var failing = true
        var changes = 0
        let notices = RemotePhoneManagerNotices(read: {
            if failing { throw RemoteRecoveryTransportError.unavailable }
            return due
        }, changed: { changes += 1 })
        var delays: [TimeInterval] = []
        for _ in 0..<4 { delays.append(await notices.poll()) }
        XCTAssertEqual(delays, [20, 40, 60, 60])
        failing = false
        let recovered = await notices.poll()
        XCTAssertEqual(recovered, RemotePhoneManagerNotices.pollInterval)
        XCTAssertEqual(notices.due, [request])
        failing = true
        await notices.poll()
        XCTAssertEqual(notices.due, [request], "a failed poll keeps what was shown")
        notices.stop()
        XCTAssertEqual(notices.due, [])
        XCTAssertEqual(changes, 2)

        var release: CheckedContinuation<Void, Never>?
        let slow = RemotePhoneManagerNotices(read: {
            await withCheckedContinuation { release = $0 }
            return due
        }, changed: { changes += 1 })
        let poll = Task { await slow.poll() }
        while release == nil { await Task.yield() }
        slow.stop()
        release?.resume()
        _ = await poll.value
        XCTAssertEqual(slow.due, [], "a reply that arrives after stop shows nothing")
        XCTAssertEqual(changes, 2)
    }

    func testStartedPollerWaitsBetweenPollsUntilStopped() async throws {
        let f = try PhoneManagerFixture()
        let request = try f.review(f.request(station: "https://station-dev.agora.build"))
        let created = request.envelope.body.created
        var reads = 0
        var waits: [TimeInterval] = []
        let paused = expectation(description: "three polls")
        let notices = RemotePhoneManagerNotices(read: {
            reads += 1
            return self.inbox(f, now: created + 57_000, [(request, created + 60_000)])
        }, changed: {}, pause: { delay in
            await MainActor.run {
                waits.append(delay)
                if waits.count == 3 { paused.fulfill() }
            }
            await Task.yield()
        })
        notices.start()
        XCTAssertTrue(notices.isPolling)
        await fulfillment(of: [paused], timeout: 5)
        notices.stop()
        XCTAssertFalse(notices.isPolling)
        XCTAssertEqual(Array(waits.prefix(3)).map { ($0 * 1000).rounded() }, [3_000, 3_000, 3_000])
        XCTAssertGreaterThanOrEqual(reads, 3)
    }
}

/// Station's `manager-handoffs/{target}`: the latest handoff per target, as `manager_handoffs.rs` serves it.
private final class HandoffStation {
    var stored: [String: RemoteManagerHandoff] = [:]
    var puts: [String] = []
    /// Answers a PUT instead of storing it, as when another manager's newer handoff or a list change came first.
    var refuse: ((String) -> (Int, String))?

    func handle(_ request: URLRequest, genesis: String) throws -> (Int, Data) {
        let prefix = "/api/remote/v1/logs/\(genesis)/manager-handoffs/"
        let path = try XCTUnwrap(request.url?.path)
        XCTAssertTrue(path.hasPrefix(prefix))
        let target = String(path.dropFirst(prefix.count))
        if request.httpMethod == "PUT" {
            puts.append(target)
            if let (status, code) = refuse?(target) {
                return (status, Data("{\"error\":{\"code\":\"\(code)\"}}".utf8))
            }
            let body = try JSONSerialization.data(withJSONObject: RemoteRecoveryHTTPTests.requestBody(request))
            let handoff = try RemoteManagerHandoff(json: String(decoding: body, as: UTF8.self))
            XCTAssertEqual(handoff.target, target)
            stored[target] = handoff
            return (200, Data(try handoff.json().utf8))
        }
        XCTAssertEqual(request.httpMethod, "GET")
        guard let handoff = stored[target] else {
            return (404, Data("{\"error\":{\"code\":\"manager_handoff_not_found\"}}".utf8))
        }
        return (200, Data(try handoff.json().utf8))
    }
}

private final class Counter { var value = 0 }
private final class Markers { var saved: [String: String] = [:] }

/// Records what a handoff asked of this phone's custody copies.
private final class CustodyHandingStub: RemoteCustodyHanding {
    var receivers: [String] = []
    func bridges(to receiver: String, log: MembershipLog) throws -> RemoteCustodyBridging {
        receivers.append(receiver)
        return .none
    }
}

@MainActor
final class RemotePhoneManagerHandoffsTests: XCTestCase {
    private func setUp(_ f: PhoneManagerFixture) throws -> (RemoteRecoveryHTTP, HandoffStation) {
        let station = HandoffStation()
        let genesis = f.log.genesisHash()
        let host = "phone-handoff-" + UUID().uuidString.lowercased() + ".example"
        RecoveryHTTPStub.install(host: host) { try station.handle($0, genesis: genesis) }
        addTeardownBlock { RecoveryHTTPStub.remove(host: host) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecoveryHTTPStub.self]
        return (try RemoteRecoveryHTTP(relayURL: "https://" + host, configuration: config, accessToken: { "manager-token" }),
            station)
    }

    /// The tablet, promoted on a list with a `k_backup`.
    private func promoted() throws -> PhoneManagerFixture {
        let f = try PhoneManagerFixture()
        try f.list.backUp(f.list.accountKey)
        try f.list.append(["action": "set_roles", "device_id": "tablet", "roles": ["control", "manage", "view"]])
        return f
    }

    private func tablet(_ f: PhoneManagerFixture) -> RemoteDevicePublicIdentity {
        RemoteDevicePublicIdentity(deviceID: "tablet", authKey: PublicKeyData(alg: .p256, raw: f.tabletAuth.publicKey.x963Representation),
            encryptionKey: PublicKeyData(alg: .x25519, raw: f.tabletEnc.publicKey.rawRepresentation))
    }

    private func handoffs(_ f: PhoneManagerFixture, _ http: RemoteRecoveryHTTP, keys: [AccountKey]?,
        custody: RemoteCustodyHanding? = nil, keyReads: Counter? = nil, markers: Markers = Markers(),
        credentials: RemoteCredentialKeySet? = nil, signedCredentials: Bool = false) -> RemotePhoneManagerHandoffs {
        RemotePhoneManagerHandoffs(identity: f.identity, transport: http, keys: { _ in
            keyReads?.value += 1
            return keys
        }, handover: { _ in custody }, credentials: { _ in credentials.map { ($0, signedCredentials) } },
            sealed: { markers.saved[$0] },
            record: { markers.saved[$0] = $1 })
    }

    private func open(_ handoff: RemoteManagerHandoff?, _ f: PhoneManagerFixture) throws -> RemoteManagerAuthority {
        try XCTUnwrap(handoff).open(log: f.log, identity: tablet(f)) { enc, ciphertext, info, aad in
            var recipient = try HPKE.Recipient(privateKey: f.tabletEnc, ciphersuite: .Curve25519_SHA256_ChachaPoly,
                info: info, encapsulatedKey: enc)
            return try recipient.open(ciphertext, authenticating: aad)
        }
    }

    func testAnApprovingPhoneHandsTheNewManagerEveryKey() async throws {
        let f = try promoted()
        let (http, station) = try setUp(f)
        let key = f.list.accountKey
        let custody = CustodyHandingStub()
        let sent = try await handoffs(f, http, keys: [key], custody: custody).handOff(to: ["tablet"], log: f.log, check: {})
        XCTAssertEqual(sent, ["tablet"])
        XCTAssertEqual(custody.receivers, ["tablet"], "the phone's copies are checked for the new manager")
        let handoff = try XCTUnwrap(station.stored["tablet"])
        XCTAssertEqual(handoff.signer, f.phone)
        XCTAssertEqual(handoff.seq, f.log.head().seq)
        XCTAssertEqual(try open(handoff, f).readiness(in: f.log, identity: tablet(f)), .ready(keys: [key]))
    }

    func testAHandoffTheStationHoldsIsNeverReplaced() async throws {
        let f = try promoted()
        let (http, station) = try setUp(f)
        let mac = try f.list.seal(keys: [f.list.accountKey], target: "tablet")
        station.stored["tablet"] = mac
        let reads = Counter()
        let sent = try await handoffs(f, http, keys: [f.list.accountKey], keyReads: reads)
            .handOff(to: ["tablet"], log: f.log, check: {})
        XCTAssertEqual(sent, [])
        XCTAssertEqual(station.puts, [])
        XCTAssertEqual(reads.value, 0, "keys are read only for a manager without a handoff")
        XCTAssertEqual(station.stored["tablet"], mac)
    }

    func testAPhoneThatSignedTheCredentialsSealsOverAnotherManagersHandoffOnce() async throws {
        let f = try promoted()
        let (http, station) = try setUp(f)
        let mac = try f.list.seal(keys: [f.list.accountKey], target: "tablet")
        station.stored["tablet"] = mac
        let markers = Markers(), held = RemoteCredentialKeySet.sample()

        // Keys another manager made are that manager's to hand on.
        var sent = try await handoffs(f, http, keys: [f.list.accountKey], markers: markers, credentials: held)
            .handOff(to: ["tablet"], log: f.log, check: {})
        XCTAssertEqual(sent, [])
        XCTAssertEqual(station.stored["tablet"], mac)

        // This phone's own may be ones the tablet can get from no one else.
        let own = handoffs(f, http, keys: [f.list.accountKey], markers: markers, credentials: held, signedCredentials: true)
        sent = try await own.handOff(to: ["tablet"], log: f.log, check: {})
        XCTAssertEqual(sent, ["tablet"])
        XCTAssertEqual(station.stored["tablet"]?.signer, f.phone)
        XCTAssertEqual(try open(station.stored["tablet"], f).credentials, held)

        // The Mac seals its own again; this phone has handed these keys, so it leaves that one alone.
        station.stored["tablet"] = mac
        sent = try await own.handOff(to: ["tablet"], log: f.log, check: {})
        XCTAssertEqual(sent, [])
        XCTAssertEqual(station.stored["tablet"], mac)
    }

    func testAPhoneWithoutEveryCurrentKeySendsNothing() async throws {
        let f = try promoted()
        let (http, station) = try setUp(f)
        let custody = CustodyHandingStub()
        do {
            _ = try await handoffs(f, http, keys: nil, custody: custody).handOff(to: ["tablet"], log: f.log, check: {})
            XCTFail("No keys to hand off")
        } catch { XCTAssertEqual(error as? RemotePhoneManagerHandoffError, .keysNotHeld) }
        XCTAssertEqual(station.puts, [])
        XCTAssertEqual(custody.receivers, [])
    }

    func testGapFillHandsOnlyOtherManagersWithoutAHandoffAndReadsKeysOnce() async throws {
        let f = try promoted()
        try f.add("laptop", roles: ["view"])
        let (http, station) = try setUp(f)
        let reads = Counter()
        let markers = Markers()
        let custody = CustodyHandingStub()
        let everyone = f.log.members().map(\.deviceId)
        XCTAssertEqual(Set(everyone), ["manager-a", f.phone, "tablet", "laptop"])
        let sent = try await handoffs(f, http, keys: [f.list.accountKey], custody: custody, keyReads: reads, markers: markers)
            .handOff(to: everyone, log: f.log, check: {})
        XCTAssertEqual(Set(sent), ["manager-a", "tablet"])
        XCTAssertEqual(Set(station.puts), ["manager-a", "tablet"])
        XCTAssertEqual(reads.value, 1)
        XCTAssertEqual(Set(custody.receivers), ["manager-a", "tablet"])
        // Every manager now holds one: opening the reviewer again sends nothing.
        let again = try await handoffs(f, http, keys: [f.list.accountKey], markers: markers)
            .handOff(to: everyone, log: f.log, check: {})
        XCTAssertEqual(again, [])
        XCTAssertEqual(station.puts.count, 2)
        // Without a record of what it sent, as after a reinstall, this phone seals its own once more.
        let unknown = try await handoffs(f, http, keys: [f.list.accountKey]).handOff(to: everyone, log: f.log, check: {})
        XCTAssertEqual(Set(unknown), ["manager-a", "tablet"])
    }

    /// A rotation is a new `k_backup`, so its hash alone says when this phone's own handoff is out of date.
    func testThisPhonesOwnHandoffIsSealedAgainAfterARotationAndNoOtherIs() async throws {
        let f = try promoted()
        let (http, station) = try setUp(f)
        let key = f.list.accountKey
        let markers = Markers()
        _ = try await handoffs(f, http, keys: [key], markers: markers).handOff(to: ["tablet"], log: f.log, check: {})
        XCTAssertEqual(markers.saved, ["tablet": try XCTUnwrap(f.log.kBackup()?.backupHash)])
        let again = try await handoffs(f, http, keys: [key], markers: markers).handOff(to: ["tablet"], log: f.log, check: {})
        XCTAssertEqual(again, [])
        XCTAssertEqual(station.puts, ["tablet"])

        let next = HandoffFixture.key(0x66)
        try f.list.backUp(next, key, version: 2)
        let resealed = try await handoffs(f, http, keys: [next, key], markers: markers)
            .handOff(to: ["tablet"], log: f.log, check: {})
        XCTAssertEqual(resealed, ["tablet"])
        XCTAssertEqual(try open(station.stored["tablet"], f).readiness(in: f.log, identity: tablet(f)), .ready(keys: [next, key]))
        // Another manager's handoff, as a Mac's with custody copies, is never replaced, whatever this phone holds.
        let mac = try f.list.seal(keys: [next, key], target: "tablet")
        station.stored["tablet"] = mac
        markers.saved = [:]
        _ = try await handoffs(f, http, keys: [next, key], markers: markers).handOff(to: ["tablet"], log: f.log, check: {})
        XCTAssertEqual(station.stored["tablet"], mac)
        XCTAssertEqual(station.puts.count, 2)
    }

    /// The marker covers the credential keys' digest: this phone's handoff is sealed again when those keys change,
    /// and only then.
    func testThisPhonesHandoffIsSealedAgainWhenItsCredentialKeysChangeAndNotOtherwise() async throws {
        let f = try promoted()
        let (http, station) = try setUp(f)
        let key = f.list.accountKey, markers = Markers()
        let backup = try XCTUnwrap(f.log.kBackup()?.backupHash)
        func round(_ credentials: RemoteCredentialKeySet?) async throws -> [String] {
            try await handoffs(f, http, keys: [key], markers: markers, credentials: credentials)
                .handOff(to: ["tablet"], log: f.log, check: {})
        }
        // No credential keys: the marker is the k_backup's hash alone, and the sealed part carries none.
        var sent = try await round(nil)
        XCTAssertEqual(sent, ["tablet"])
        XCTAssertEqual(markers.saved, ["tablet": backup])
        XCTAssertNil(try open(station.stored["tablet"], f).credentials)

        // This phone's first credential keys: sealed again, with them.
        let one = RemoteCredentialKeySet.sample()
        sent = try await round(one)
        XCTAssertEqual(sent, ["tablet"])
        XCTAssertEqual(markers.saved, ["tablet": backup + "+" + one.digest])
        XCTAssertEqual(try open(station.stored["tablet"], f).credentials, one)

        // The same keys, also with other used kids: nothing is sealed.
        sent = try await round(one)
        XCTAssertEqual(sent, [])
        let sameKeys = RemoteCredentialKeySet.sample(used: ["0f0f0f0f"])
        XCTAssertEqual(sameKeys.digest, one.digest)
        sent = try await round(sameKeys)
        XCTAssertEqual(sent, [])
        XCTAssertEqual(station.puts.count, 2)

        // A scope's key more: sealed again, with the new set.
        let two = RemoteCredentialKeySet.sample(repos: 1)
        sent = try await round(two)
        XCTAssertEqual(sent, ["tablet"])
        XCTAssertEqual(try open(station.stored["tablet"], f).credentials, two)
        XCTAssertEqual(station.puts.count, 3)
        XCTAssertEqual(RemotePhoneManagerHandoffs.marker(f.log, credentials: nil), backup)
        XCTAssertNotEqual(RemotePhoneManagerHandoffs.marker(f.log, credentials: one),
            RemotePhoneManagerHandoffs.marker(f.log, credentials: two))
    }

    /// A handoff with the largest credential key set is past the transport's and this phone's earlier limits: it is
    /// published, read back and opened with the phone's key.
    func testAHandoffWithTheLargestCredentialKeySetIsPublishedReadAndOpenedByThePhone() async throws {
        let f = try promoted()
        let (http, _) = try setUp(f)
        let credentials = RemoteCredentialKeySet.sample(repos: 1_023, idBytes: 256)
        let handoff = try f.list.seal(keys: [f.list.accountKey], target: f.phone, credentials: credentials)
        XCTAssertGreaterThan(try handoff.json().utf8.count, 480_000)
        try await http.publishManagerHandoff(handoff, log: f.log)
        let read = try await http.managerHandoff(log: f.log, target: f.phone)
        XCTAssertEqual(read, handoff)
        let authority = try XCTUnwrap(read).open(log: f.log, identity: f.identity.publicIdentity) {
            try f.identity.open(enc: $0, ciphertext: $1, info: $2, aad: $3)
        }
        XCTAssertEqual(authority.credentials, credentials)
    }

    func testANewerHandoffThatWonIsAcceptedAndAChangedListIsNot() async throws {
        let f = try promoted()
        let (http, station) = try setUp(f)
        let mac = try f.list.seal(keys: [f.list.accountKey], target: "tablet")
        station.refuse = { target in
            station.stored[target] = mac
            return (409, "manager_handoff_superseded")
        }
        let won = try await handoffs(f, http, keys: [f.list.accountKey]).handOff(to: ["tablet"], log: f.log, check: {})
        XCTAssertEqual(won, [])
        XCTAssertEqual(station.stored["tablet"], mac)
        station.stored = [:]
        station.refuse = { _ in (409, "manager_handoff_changed") }
        do {
            _ = try await handoffs(f, http, keys: [f.list.accountKey]).handOff(to: ["tablet"], log: f.log, check: {})
            XCTFail("The list moved")
        } catch { XCTAssertEqual(error as? RemoteRecoveryError, .requiresReview) }
    }

    func testAChangedContextStopsBeforeSealing() async throws {
        let f = try promoted()
        let (http, station) = try setUp(f)
        var checks = 0
        do {
            _ = try await handoffs(f, http, keys: [f.list.accountKey]).handOff(to: ["tablet"], log: f.log) {
                checks += 1
                if checks > 1 { throw AccountLoginError.changed }
            }
            XCTFail("Signed out")
        } catch { XCTAssertEqual(error as? AccountLoginError, .changed) }
        XCTAssertEqual(station.puts, [])
    }

    func testTheHandoffSignerSignsOnlyHandoffsAsACurrentManager() throws {
        let f = try promoted()
        let input = RemoteAppleDeviceIdentity.managerHandoffPrefix + Data("context".utf8)
        let signature = try f.identity.signManagerHandoff(input, log: f.log)
        XCTAssertNoThrow(try RemoteManagerAccessRequest.verify(key: f.identity.publicIdentity.authKey,
            sig: RemoteEnrollmentCoding.text(signature), input: input))
        XCTAssertThrowsError(try f.identity.signManagerHandoff(Data("astation-manager-decision-v1".utf8), log: f.log))
        XCTAssertThrowsError(try f.identity.signManagerHandoff(encodeFields(fields: [Data(RemoteManagerReport.presenceLabel.utf8)]), log: f.log))
        try f.list.append(["action": "set_roles", "device_id": f.phone, "roles": ["control", "view"]])
        XCTAssertThrowsError(try f.identity.signManagerHandoff(input, log: f.log), "no longer a manager")
    }
}
