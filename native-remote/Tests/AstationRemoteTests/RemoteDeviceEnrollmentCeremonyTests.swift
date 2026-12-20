import AtemClient
import CryptoKit
import Foundation
import XCTest
@testable import AstationRemote

@MainActor
private final class CeremonyFixture {
    let manager: EnrollmentFixture
    let phone = DeviceIdentityFixture()
    let identity: RemoteAppleDeviceIdentity
    let issuer = "https://auth.dev.agora.build"
    let owner = "owner-login"
    let station = "https://station-dev.agora.build"
    var stored: Data?
    var failWrite = false
    var writes = 0
    let keys = [AccountKey(kid: "0123abcd", k: Data(repeating: 0x55, count: 32))]

    init() throws {
        manager = try EnrollmentFixture()
        identity = try phone.load(account: "owner-login")
    }
    var clock: HostClock { manager.clock }
    func invitation(roles: [String] = ["control", "view"]) throws -> RemoteDeviceEnrollmentInvitation {
        try RemoteDeviceEnrollmentInvitation(issuer: issuer, owner: owner, station: station, log: manager.log,
            manager: "manager", roles: roles, now: clock)
    }
    func session(_ invitation: RemoteDeviceEnrollmentInvitation) throws -> RemoteDeviceEnrollmentSession {
        try RemoteDeviceEnrollmentSession(invitation: invitation, now: clock, persist: persist)
    }
    func persist(_ value: Data) throws {
        writes += 1
        if failWrite { throw RemoteRecoveryError.storageUncertain }
        stored = value
    }
    func restore() throws -> RemoteDeviceEnrollmentSession {
        try RemoteDeviceEnrollmentSession(checkpoint: XCTUnwrap(stored), issuer: issuer, owner: owner,
            station: station, now: clock, persist: persist)
    }
    func request(_ invitation: RemoteDeviceEnrollmentInvitation, name: String = "My phone") async throws -> RemoteDeviceEnrollmentRequest {
        try await identity.enrollmentRequest(invitation: invitation, station: station, deviceName: name,
            now: { self.clock }, current: { true }, confirm: { true }, persist: { _ in })
    }
    func commit(_ session: RemoteDeviceEnrollmentSession) throws -> MembershipLog {
        let review = try session.review(log: manager.log, now: clock)
        _ = try review.prepare(publication: manager.publication, managerID: "manager", now: clock)
        _ = try manager.sign(review)
        _ = try manager.publication.relayStored(now: clock)
        return try review.committedLog(publication: manager.publication, now: clock)
    }
    func changed(_ json: String, _ change: (inout [String: Any]) throws -> Void) throws -> String {
        var value = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        try change(&value)
        return try canonicalJson(json: String(decoding: JSONSerialization.data(withJSONObject: value), as: UTF8.self))
    }
}

final class RemoteDeviceEnrollmentCeremonyTests: XCTestCase {
    @MainActor
    func testPhoneRestartsFromSignedRequestAndCommitsHandoffOnlyAfterMembershipAndStorage() async throws {
        let f = try CeremonyFixture()
        let invitation = try f.invitation()
        let session = try f.session(invitation)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecoveryHTTPStub.self]
        let http = try RemoteRecoveryHTTP(relayURL: f.station, configuration: config, accessToken: { "test-account-token" })
        let host = try XCTUnwrap(URL(string: f.station)?.host)
        defer { RecoveryHTTPStub.remove(host: host) }

        var checkpoint: Data?
        var failWrite = false
        var failRead = false
        func applicant() -> RemotePhoneEnrollment {
            RemotePhoneEnrollment(issuer: f.issuer, owner: f.owner, station: f.station, transport: http,
                identity: f.identity, read: {
                    if failRead { throw RemoteRecoveryError.storageUncertain }
                    return checkpoint
                }, write: {
                    if failWrite { throw RemoteRecoveryError.storageUncertain }
                    checkpoint = $0
                }, now: { f.clock })
        }
        let first = applicant()
        XCTAssertEqual(try first.setupState(), .notEnrolled)
        let code = try await first.apply(invitation, name: "Test phone", current: { true }, confirm: { true })
        let pending = try XCTUnwrap(checkpoint)
        let phone = applicant()
        XCTAssertEqual(try phone.setupState(), .pending)
        XCTAssertEqual(try phone.pendingCode(), code)
        XCTAssertNil(try phone.enrolledDevice())

        var requestJSON: String?
        var posts = 0
        RecoveryHTTPStub.install(host: host) { req in
            if req.httpMethod == "POST" {
                let body = try RemoteRecoveryHTTPTests.requestBody(req)
                XCTAssertEqual(body["stage"] as? String, "request")
                let object = try XCTUnwrap(body["message"])
                let text = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
                requestJSON = text
                posts += 1
                // The Station accepted the request before the first reply was lost.
                throw URLError(.networkConnectionLost)
            }
            let message = try requestJSON.map { try JSONSerialization.jsonObject(with: Data($0.utf8)) }
            return (200, try JSONSerialization.data(withJSONObject: ["expires": invitation.expires,
                "request": message ?? NSNull(), "response": NSNull()]))
        }
        do { _ = try await phone.refresh(current: { true }); XCTFail("Lost response") } catch {}
        let retry = try await phone.refresh(current: { true })
        XCTAssertNil(retry)
        XCTAssertEqual(posts, 1)
        XCTAssertEqual(try phone.pendingCode(), code)
        XCTAssertEqual(checkpoint, pending)
        let signed = try session.bind(requestJSON: XCTUnwrap(requestJSON), now: f.clock)
        let log = try f.commit(session)
        let sealed = try session.handoff(committedLog: log, keys: f.keys, now: f.clock)
        let mailbox = try JSONSerialization.data(withJSONObject: ["expires": invitation.expires,
            "request": JSONSerialization.jsonObject(with: Data(signed.json().utf8)),
            "response": JSONSerialization.jsonObject(with: Data(sealed.utf8))])
        let entries = try log.entries().map { try JSONSerialization.jsonObject(with: Data($0.utf8)) }
        func page(_ hash: String) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["head": ["seq": log.head().seq, "hash": hash],
                "more": false, "entries": entries])
        }
        let wrong = try page(String(repeating: "0", count: 64))
        RecoveryHTTPStub.install(host: host) { req in (200, req.url?.lastPathComponent == "entries" ? wrong : mailbox) }
        do { _ = try await phone.refresh(current: { true }); XCTFail("Mismatched signed chain") }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .requiresReview) }
        XCTAssertEqual(checkpoint, pending)
        let valid = try page(log.head().hash)
        RecoveryHTTPStub.install(host: host) { req in (200, req.url?.lastPathComponent == "entries" ? valid : mailbox) }
        var checks = 0
        do {
            _ = try await phone.refresh { checks += 1; return checks == 1 }
            XCTFail("Sign-out or background during read")
        } catch { XCTAssertEqual(error as? AccountLoginError, .changed) }
        XCTAssertEqual(checkpoint, pending)
        failWrite = true
        do { _ = try await phone.refresh(current: { true }); XCTFail("Handoff save failed") }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .storageUncertain) }
        XCTAssertEqual(checkpoint, pending)
        XCTAssertEqual(try applicant().setupState(), .pending)
        failWrite = false
        let device = try await phone.refresh(current: { true })
        XCTAssertEqual(try applicant().setupState(), .enrolled)
        XCTAssertEqual(device?.deviceID, signed.deviceID)
        XCTAssertEqual(try applicant().enrolledDevice()?.accountKeys, f.keys)
        XCTAssertNil(try applicant().pendingCode())

        let scope = try XCTUnwrap(phone.custodyScope())
        XCTAssertEqual(scope.genesis, log.genesisHash())
        failRead = true
        XCTAssertEqual(phone.custodyScope(), scope, "a list that doesn't read for a moment keeps custody where it is")
        XCTAssertNil(applicant().custodyScope())
    }

    @MainActor
    func testARemovedPhoneIsToldSoAndStartsOverAsANewDevice() async throws {
        let f = try CeremonyFixture()
        let invitation = try f.invitation()
        let session = try f.session(invitation)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecoveryHTTPStub.self]
        let http = try RemoteRecoveryHTTP(relayURL: f.station, configuration: config, accessToken: { "test-account-token" })
        let host = try XCTUnwrap(URL(string: f.station)?.host)
        var checkpoint: Data?
        var refuseCheckpoint = false
        let phone = RemotePhoneEnrollment(issuer: f.issuer, owner: f.owner, station: f.station, transport: http,
            identity: f.identity, read: { checkpoint }, write: {
                if refuseCheckpoint { refuseCheckpoint = false; throw RemoteRecoveryError.storageUncertain }
                checkpoint = $0
            }, now: { f.clock })
        _ = try await phone.apply(invitation, name: "Phone", current: { true }, confirm: { true })
        var requestJSON: String?
        RecoveryHTTPStub.install(host: host) { req in
            if req.httpMethod == "POST" {
                let object = try XCTUnwrap(RemoteRecoveryHTTPTests.requestBody(req)["message"])
                requestJSON = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
            }
            let message = try requestJSON.map { try JSONSerialization.jsonObject(with: Data($0.utf8)) }
            return (200, try JSONSerialization.data(withJSONObject: ["expires": invitation.expires,
                "request": message ?? NSNull(), "response": NSNull()]))
        }
        _ = try await phone.refresh(current: { true })
        let signed = try session.bind(requestJSON: XCTUnwrap(requestJSON), now: f.clock)
        let log = try f.commit(session)
        let mailbox = try JSONSerialization.data(withJSONObject: ["expires": invitation.expires,
            "request": JSONSerialization.jsonObject(with: Data(signed.json().utf8)),
            "response": JSONSerialization.jsonObject(with: Data(session.handoff(committedLog: log, keys: f.keys, now: f.clock).utf8))])
        func page(_ log: MembershipLog, after: UInt64) throws -> Data {
            let entries = try log.entries().dropFirst(Int(after)).map { try JSONSerialization.jsonObject(with: Data($0.utf8)) }
            return try JSONSerialization.data(withJSONObject: ["head": ["seq": log.head().seq, "hash": log.head().hash],
                "more": false, "entries": entries])
        }
        func after(_ req: URLRequest) -> UInt64 {
            URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "after" }
                .flatMap { UInt64($0.value ?? "") } ?? 0
        }
        RecoveryHTTPStub.install(host: host) { req in
            (200, req.url?.lastPathComponent == "entries" ? try page(log, after: after(req)) : mailbox)
        }
        let enrolled = try await phone.refresh(current: { true })
        XCTAssertEqual(enrolled?.deviceID, signed.deviceID)
        XCTAssertFalse(phone.wasRemoved())
        XCTAssertThrowsError(try phone.forgetRemovedDevice(), "an active phone keeps its identity")
        XCTAssertThrowsError(try phone.otherVerifierStations(in: log)) {
            XCTAssertEqual($0 as? RemoteDeviceEnrollmentError, .notManager)
            XCTAssertTrue($0.localizedDescription.contains("Recovery Kit"))
        }

        let removal = RemoteMembershipPublication(log: log, persist: { _ in })
        _ = try removal.prepare(actionJSON: RemoteTrustedDeviceRemoval.action(removing: signed.deviceID, signer: "manager", in: log),
            signer: "manager", signedAt: f.clock.wallMs)
        _ = try removal.sign(provider: f.manager.keys, keyID: "manager")
        _ = try removal.relayStored(now: f.clock)
        let removed = try removal.committedLog()
        RecoveryHTTPStub.install(host: host) { req in (200, try page(removed, after: after(req))) }
        do { _ = try await phone.enrolledHosts(current: { true }); XCTFail("removed") }
        catch { XCTAssertEqual(error as? RemoteDeviceEnrollmentError, .removed) }
        XCTAssertTrue(phone.wasRemoved())
        XCTAssertEqual(RemoteDeviceEnrollmentError.removed.localizedDescription,
            "This phone was removed from the account's trusted devices.")

        // Interrupted before the new identity is stored, then before setup is cleared: still removed, and retried.
        f.phone.failBeforeWrite = true
        XCTAssertThrowsError(try phone.forgetRemovedDevice())
        f.phone.failBeforeWrite = false
        XCTAssertTrue(phone.wasRemoved())
        XCTAssertEqual(try phone.setupState(), .enrolled)
        do { _ = try await phone.enrolledHosts(current: { true }); XCTFail("still removed") }
        catch { XCTAssertEqual(error as? RemoteDeviceEnrollmentError, .removed) }
        refuseCheckpoint = true
        XCTAssertThrowsError(try phone.forgetRemovedDevice())
        let replaced = try XCTUnwrap(f.phone.stored)
        XCTAssertTrue(phone.wasRemoved())
        XCTAssertNotEqual(try f.phone.load(account: f.owner).publicIdentity.deviceID, signed.deviceID)

        try phone.forgetRemovedDevice()
        XCTAssertEqual(f.phone.stored, replaced, "the new identity is kept, not replaced again")
        XCTAssertEqual(try phone.setupState(), .notEnrolled)
        XCTAssertFalse(phone.wasRemoved())
        let fresh = try f.phone.load(account: f.owner)
        XCTAssertNotEqual(fresh.publicIdentity.deviceID, signed.deviceID, "ids are never reused")
        XCTAssertNotEqual(fresh.publicIdentity.authKey, f.identity.publicIdentity.authKey)
    }

    @MainActor
    func testExpiredPhoneRequestAllowsFreshScanAndRequiresNewConfirmation() async throws {
        let f = try CeremonyFixture()
        var clock = f.clock
        var checkpoint: Data?
        let http = try RemoteRecoveryHTTP(relayURL: f.station, accessToken: { throw AccountLoginError.signInRequired })
        let phone = RemotePhoneEnrollment(issuer: f.issuer, owner: f.owner, station: f.station, transport: http,
            identity: f.identity, read: { checkpoint }, write: { checkpoint = $0 }, now: { clock })
        let expired = try f.invitation()
        _ = try await phone.apply(expired, name: "Phone", current: { true }, confirm: { true })
        let original = checkpoint
        clock.wallMs = expired.expires
        XCTAssertEqual(try phone.setupState(), .notEnrolled)
        XCTAssertNil(try phone.pendingCode())
        let fresh = try RemoteDeviceEnrollmentInvitation(issuer: f.issuer, owner: f.owner, station: f.station,
            log: f.manager.log, manager: "manager", roles: ["view"], now: clock)
        do {
            _ = try await phone.apply(fresh, name: "Phone", current: { true }, confirm: { false })
            XCTFail("Fresh consent is necessary")
        } catch { XCTAssertEqual(error as? RemoteOwnerAuthenticationError, .denied) }
        XCTAssertEqual(checkpoint, original)
        let code = try await phone.apply(fresh, name: "Phone", current: { true }, confirm: { true })
        XCTAssertEqual(try phone.pendingCode(), code)
        XCTAssertNotEqual(checkpoint, original)
    }

    @MainActor
    func testAppleReadsTheSamePublicCeremonyVectorAsAndroid() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "native-device-enrollment-v1", withExtension: "json", subdirectory: "Fixtures"))
        let vector = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let clock = HostClock(wallMs: try XCTUnwrap(vector["wall"] as? UInt64), monoMs: 100, bootId: "test-vector")
        let invitation = try RemoteDeviceEnrollmentInvitation(scannedJSON: XCTUnwrap(vector["invitation"] as? String),
            issuer: "https://auth.dev.agora.build", owner: "owner-login", station: "https://station-dev.agora.build", now: clock)
        let request = try RemoteDeviceEnrollmentRequest(json: XCTUnwrap(vector["request"] as? String), invitation: invitation, now: clock)
        let handoff = try RemoteDeviceEnrollmentHandoff(json: XCTUnwrap(vector["handoff"] as? String), invitation: invitation, request: request, now: clock)
        let log = try MembershipLog.verify(accountId: invitation.account, genesisHash: invitation.genesis,
            entries: XCTUnwrap(vector["entries"] as? [String]), now: clock)
        let privateKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation:
            RemoteEnrollmentCoding.bytes(XCTUnwrap(vector["recipient_private"] as? String), count: 32))
        let keys = try handoff.open(invitation: invitation, request: request,
            identity: RemoteDevicePublicIdentity(deviceID: request.deviceID, authKey: request.authKey, encryptionKey: request.encryptionKey),
            log: log, now: clock, decrypt: { enc, ct, info, aad in
                var recipient = try HPKE.Recipient(privateKey: privateKey, ciphersuite: .Curve25519_SHA256_ChachaPoly, info: info, encapsulatedKey: enc)
                return try recipient.open(ct, authenticating: aad)
            })
        XCTAssertEqual(try request.safetyCode, vector["safety_code"] as? String)
        XCTAssertEqual(keys.map(\.k), [try RemoteEnrollmentCoding.bytes(XCTUnwrap(vector["account_key"] as? String), count: 32)])
    }

    @MainActor
    func testTrustedScanPinsAccountIssuerStationRootAndDeadline() throws {
        let f = try CeremonyFixture(), invitation = try f.invitation()
        let json = try invitation.qrJSON()
        XCTAssertEqual(try RemoteDeviceEnrollmentInvitation(scannedJSON: json, issuer: f.issuer,
            owner: f.owner, station: f.station, now: f.clock), invitation)
        for (issuer, owner, station) in [("https://auth.agora.build", f.owner, f.station),
            (f.issuer, "someone-else", f.station), (f.issuer, f.owner, "https://station.agora.build")] {
            XCTAssertThrowsError(try RemoteDeviceEnrollmentInvitation(scannedJSON: json, issuer: issuer,
                owner: owner, station: station, now: f.clock))
        }
        let deadline = HostClock(wallMs: invitation.expires, monoMs: 10, bootId: "test")
        XCTAssertThrowsError(try RemoteDeviceEnrollmentInvitation(scannedJSON: json, issuer: f.issuer,
            owner: f.owner, station: f.station, now: deadline))
        XCTAssertThrowsError(try RemoteDeviceEnrollmentInvitation(scannedJSON: f.changed(json) { $0["extra"] = true },
            issuer: f.issuer, owner: f.owner, station: f.station, now: f.clock))
    }

    @MainActor
    func testRealApplicantKeyProofAndInvitationSecretBindEveryRequestField() async throws {
        let f = try CeremonyFixture(), invitation = try f.invitation(), request = try await f.request(invitation)
        XCTAssertNoThrow(try request.validate(invitation: invitation, now: f.clock))
        XCTAssertEqual(try request.safetyCode.count, 14)
        XCTAssertFalse(try request.json().contains(invitation.secret))
        for field in ["device", "auth", "encryption", "roles", "nonce", "name", "invitation"] {
            let altered = try f.changed(request.json()) { value in
                var body = try XCTUnwrap(value["body"] as? [String: Any])
                body[field] = field == "roles" ? ["view"] : "altered"
                value["body"] = body
            }
            XCTAssertThrowsError(try RemoteDeviceEnrollmentRequest(json: altered, invitation: invitation, now: f.clock), field)
        }
        let alteredProof = try f.changed(request.json()) { $0["signature"] = RemoteEnrollmentCoding.text(Data(repeating: 1, count: 64)) }
        XCTAssertThrowsError(try RemoteDeviceEnrollmentRequest(json: alteredProof, invitation: invitation, now: f.clock))
        XCTAssertThrowsError(try RemoteDeviceEnrollmentRequest(json: request.json(), invitation: f.invitation(), now: f.clock))
    }

    @MainActor
    func testKnowingTheInvitationSecretCannotForgeTheApplicantSigningKey() async throws {
        let f = try CeremonyFixture(), invitation = try f.invitation()
        let request = try await f.request(invitation)
        let forged = try f.changed(request.json()) { value in
            let signature = RemoteEnrollmentCoding.text(Data(repeating: 1, count: 64))
            let body = try XCTUnwrap(value["body"] as? [String: Any])
            let bodyJSON = try canonicalJson(json: String(decoding: JSONSerialization.data(withJSONObject: body), as: UTF8.self))
            value["signature"] = signature
            value["mac"] = try RemoteEnrollmentCoding.mac(encodeFields(fields: [Data("astation-device-request-auth-v1".utf8),
                Data(bodyJSON.utf8), Data(repeating: 1, count: 64)]), secret: invitation.secret)
        }
        XCTAssertThrowsError(try RemoteDeviceEnrollmentRequest(json: forged, invitation: invitation, now: f.clock))
    }

    @MainActor
    func testApplicantDenialContextChangesAndFailedPersistenceNeverExposeARequest() async throws {
        let f = try CeremonyFixture(), invitation = try f.invitation()
        var persisted = false
        do {
            _ = try await f.identity.enrollmentRequest(invitation: invitation, station: f.station, deviceName: "Phone",
                now: { f.clock }, current: { true }, confirm: { false }, persist: { _ in persisted = true })
            XCTFail("Owner denied")
        } catch { XCTAssertEqual(error as? RemoteOwnerAuthenticationError, .denied) }
        XCTAssertFalse(persisted)
        XCTAssertEqual(f.phone.crypto.signatures, 0)
        var current = true
        do {
            _ = try await f.identity.enrollmentRequest(invitation: invitation, station: f.station, deviceName: "Phone",
                now: { f.clock }, current: { current }, confirm: { current = false; return true }, persist: { _ in persisted = true })
            XCTFail("Account changed during confirmation")
        } catch { XCTAssertEqual(error as? RemoteChannelError, .staleLink) }
        XCTAssertFalse(persisted)
        XCTAssertEqual(f.phone.crypto.signatures, 0)
        do {
            _ = try await f.identity.enrollmentRequest(invitation: invitation, station: f.station, deviceName: "Phone",
                now: { f.clock }, current: { true }, confirm: { true }, persist: { _ in throw RemoteRecoveryError.storageUncertain })
            XCTFail("Failed protected save")
        } catch { XCTAssertEqual(error as? RemoteRecoveryError, .storageUncertain) }
    }

    @MainActor
    func testPersistedInvitationCannotRebindToAnotherRequestAcrossRestart() async throws {
        let f = try CeremonyFixture(), invitation = try f.invitation(), session = try f.session(invitation)
        XCTAssertNotNil(f.stored)
        let first = try await f.request(invitation), second = try await f.request(invitation, name: "Other phone")
        XCTAssertEqual(try session.bind(requestJSON: first.json(), now: f.clock), first)
        let restored = try f.restore()
        XCTAssertEqual(try restored.bind(requestJSON: first.json(), now: f.clock), first)
        XCTAssertThrowsError(try restored.bind(requestJSON: second.json(), now: f.clock))
        try restored.cancel()
        let cancelled = try f.restore()
        XCTAssertThrowsError(try cancelled.qrJSON(now: f.clock))
        XCTAssertThrowsError(try cancelled.bind(requestJSON: first.json(), now: f.clock))
    }

    @MainActor
    func testFailedManagerSaveFencesEveryFollowingOperation() async throws {
        let f = try CeremonyFixture(), invitation = try f.invitation(), session = try f.session(invitation)
        let request = try await f.request(invitation)
        f.failWrite = true
        XCTAssertThrowsError(try session.bind(requestJSON: request.json(), now: f.clock))
        f.failWrite = false
        XCTAssertTrue(session.storageUncertain)
        XCTAssertThrowsError(try session.review(log: f.manager.log, now: f.clock))
        XCTAssertThrowsError(try session.qrJSON(now: f.clock))
    }

    @MainActor
    func testDurableSignedAddAndSealedHandoffCompleteOnlyTheExactPhone() async throws {
        let f = try CeremonyFixture(), invitation = try f.invitation(), session = try f.session(invitation)
        let request = try await f.request(invitation)
        _ = try session.bind(requestJSON: request.json(), now: f.clock)
        XCTAssertThrowsError(try session.handoff(committedLog: f.manager.log, keys: f.keys, now: f.clock))
        let log = try f.commit(session)
        let sealed = try session.handoff(committedLog: log, keys: f.keys, now: f.clock)
        XCTAssertFalse(sealed.contains(RemoteEnrollmentCoding.text(f.keys[0].k)))
        XCTAssertEqual(try f.restore().handoff(committedLog: log, keys: f.keys, now: f.clock), sealed)
        let handoff = try RemoteDeviceEnrollmentHandoff(json: sealed, invitation: invitation, request: request, now: f.clock)
        var checkpoint: Data?
        let enrolled = try RemoteEnrolledDevice(handoff: handoff, invitation: invitation, request: request,
            identity: f.identity, log: log, now: f.clock, persist: { checkpoint = $0 })
        XCTAssertEqual(enrolled.accountKeys, f.keys)
        XCTAssertEqual(enrolled.accountID, f.manager.log.accountId())
        let restored = try RemoteEnrolledDevice(checkpoint: XCTUnwrap(checkpoint), issuer: f.issuer, owner: f.owner,
            station: f.station, identity: f.identity.publicIdentity, now: f.clock)
        XCTAssertEqual(restored.accountKeys, f.keys)
        XCTAssertEqual(try restored.membership(now: f.clock).head(), log.head())
        XCTAssertThrowsError(try RemoteEnrolledDevice(checkpoint: XCTUnwrap(checkpoint), issuer: f.issuer, owner: "wrong-owner",
            station: f.station, identity: f.identity.publicIdentity, now: f.clock))
        XCTAssertThrowsError(try RemoteEnrolledDevice(handoff: handoff, invitation: invitation, request: request,
            identity: f.identity, log: log, now: f.clock, persist: { _ in throw RemoteRecoveryError.storageUncertain }))
    }

    @MainActor
    func testTamperedHandoffAndAnotherPhoneCannotReadTheAccountKeys() async throws {
        let f = try CeremonyFixture(), invitation = try f.invitation(), session = try f.session(invitation)
        let request = try await f.request(invitation)
        _ = try session.bind(requestJSON: request.json(), now: f.clock)
        let log = try f.commit(session), sealed = try session.handoff(committedLog: log, keys: f.keys, now: f.clock)
        for field in ["enc", "ciphertext", "mac"] {
            let altered = try f.changed(sealed) { $0[field] = RemoteEnrollmentCoding.text(Data(repeating: 3, count: 32)) }
            XCTAssertThrowsError(try RemoteDeviceEnrollmentHandoff(json: altered, invitation: invitation, request: request, now: f.clock))
        }
        let changedHead = try f.changed(sealed) { value in
            var context = try XCTUnwrap(value["context"] as? [String: Any])
            context["head"] = String(repeating: "0", count: 64); value["context"] = context
        }
        XCTAssertThrowsError(try RemoteDeviceEnrollmentHandoff(json: changedHead, invitation: invitation, request: request, now: f.clock))
        let otherFixture = DeviceIdentityFixture(), other = try otherFixture.load(account: f.owner)
        let handoff = try RemoteDeviceEnrollmentHandoff(json: sealed, invitation: invitation, request: request, now: f.clock)
        XCTAssertThrowsError(try RemoteEnrolledDevice(handoff: handoff, invitation: invitation, request: request,
            identity: other, log: log, now: f.clock, persist: { _ in XCTFail("Must not save another recipient") }))
    }

    @MainActor
    func testRemovedApplicantCannotReceiveOrInstallAnEarlierHandoff() async throws {
        let f = try CeremonyFixture(), invitation = try f.invitation(), session = try f.session(invitation)
        let request = try await f.request(invitation)
        _ = try session.bind(requestJSON: request.json(), now: f.clock)
        let log = try f.commit(session), sealed = try session.handoff(committedLog: log, keys: f.keys, now: f.clock)
        let remove = "{\"action\":\"remove\",\"device_id\":\"\(request.deviceID)\"}"
        _ = try f.manager.publication.prepare(actionJSON: remove, signer: "manager", signedAt: f.clock.wallMs)
        _ = try f.manager.publication.sign(provider: f.manager.keys, keyID: "manager")
        _ = try f.manager.publication.relayStored(now: f.clock)
        let revoked = try f.manager.publication.committedLog()
        XCTAssertThrowsError(try session.handoff(committedLog: revoked, keys: f.keys, now: f.clock))
        let handoff = try RemoteDeviceEnrollmentHandoff(json: sealed, invitation: invitation, request: request, now: f.clock)
        XCTAssertThrowsError(try RemoteEnrolledDevice(handoff: handoff, invitation: invitation, request: request,
            identity: f.identity, log: revoked, now: f.clock, persist: { _ in XCTFail("Removed device") }))
    }
}
