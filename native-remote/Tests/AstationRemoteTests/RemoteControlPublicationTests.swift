import AtemClient
import CryptoKit
import Foundation
import XCTest
@testable import AstationRemote

final class ControlPublicationKeys: AppKeyProvider, @unchecked Sendable {
    let key = Curve25519.Signing.PrivateKey()
    var signs = 0
    var beforeSign: (() throws -> Void)?
    func publicKey(keyId: String) throws -> PublicKeyData { PublicKeyData(alg: .ed25519, raw: key.publicKey.rawRepresentation) }
    func sign(request: SignRequest) throws -> Data {
        try beforeSign?()
        signs += 1
        return try key.signature(for: request.input)
    }
    func x25519(keyId: String, peer: Data) throws -> Data { throw RemoteChannelError.invalidInput }
    func hpkeOpen(keyId: String, enc: Data, ct: Data, info: Data, aad: Data) throws -> Data { throw RemoteChannelError.invalidInput }
}

@MainActor
final class ControlPublicationFixture {
    let keys = ControlPublicationKeys()
    let origin = "https://station.example"
    let integration = "i-01234567890123456789012345"
    let feed = UUID().uuidString.lowercased()
    let clock = HostClock(wallMs: 1_792_400_000_000, monoMs: 100, bootId: "control-publication")
    let log: MembershipLog
    var stored: Data?
    var writeFailure = false
    var failAfterWrite = false
    var journal: RemoteControlPublication!
    var authorBytes: [String: Data] = [:]

    func authorJournal(_ log: MembershipLog, _ manager: String) throws -> RemoteControlSigningJournal {
        try RemoteControlSigningJournal(log: log, memberID: manager, read: { self.authorBytes[manager] },
            persist: { self.authorBytes[manager] = $0 })
    }

    init() throws {
        let publicKey: [String: Any] = ["alg": "ed25519", "pub": RemoteRecoveryKit.base64URL(keys.key.publicKey.rawRepresentation)]
        let body: [String: Any] = ["type": "atem-membership-entry", "v": 1, "account_id": "account-test",
            "seq": 1, "prev_hash": String(repeating: "0", count: 64), "action": "genesis", "signer": "manager",
            "signed_at": clock.wallMs, "member": ["device_id": "manager", "kind": "native", "roles": ["control", "manage", "view"],
                "auth_key": publicKey, "enc_key": ["alg": "x25519", "pub": RemoteRecoveryKit.base64URL(Data(repeating: 7, count: 32))]],
            "recovery_key": publicKey]
        let genesis = try Self.signed(body, keys: keys)
        log = try MembershipLog.verify(accountId: "account-test", genesisHash: XCTUnwrap(signedObjectInfo(json: genesis).entryHash), entries: [genesis], now: clock)
        try append(["action": "add", "member": ["device_id": "service", "kind": "service", "roles": ["service"],
            "auth_key": publicKey, "scope": ["hosts": ["host"], "ops": ["view"]], "expires_at": clock.wallMs + 3_600_000]])
        journal = try RemoteControlPublication(accountID: log.accountId(), genesisHash: log.genesisHash(), stationOrigin: origin,
            draftJournal: { [unowned self] in try self.authorJournal($0, $1) }, persist: { [unowned self] in try persist($0) })
    }

    func readAuthorJournal(_ member: String) throws -> RemoteControlSigningJournal {
        try authorJournal(log, member)
    }

    func append(_ action: [String: Any], signer: String = "manager", signingKeys: ControlPublicationKeys? = nil) throws {
        let body = try log.draftEntry(signer: signer, signedAt: clock.wallMs,
            actionJson: String(decoding: JSONSerialization.data(withJSONObject: action), as: UTF8.self))
        let entry = try Self.signed(JSONSerialization.jsonObject(with: Data(body.utf8)), keys: signingKeys ?? keys)
        let result = try log.extend(entries: [entry], now: clock)
        XCTAssertEqual(result.appended, 1)
    }

    func replaceManager() throws -> ControlPublicationKeys {
        let next = ControlPublicationKeys()
        try append(["action": "add", "member": ["device_id": "other-manager", "kind": "native",
            "roles": ["control", "manage", "view"],
            "auth_key": ["alg": "ed25519", "pub": RemoteRecoveryKit.base64URL(next.key.publicKey.rawRepresentation)],
            "enc_key": ["alg": "x25519", "pub": RemoteRecoveryKit.base64URL(Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation)]]])
        try append(["action": "set_roles", "device_id": "manager", "roles": ["control", "view"]])
        return next
    }

    private static func signed(_ body: Any, keys: ControlPublicationKeys) throws -> String {
        let info = try signedObjectInfo(json: String(decoding: JSONSerialization.data(withJSONObject: ["body": body,
            "sig": RemoteRecoveryKit.base64URL(Data(repeating: 0, count: 64))]), as: UTF8.self))
        return String(decoding: try JSONSerialization.data(withJSONObject: ["body": body,
            "sig": RemoteRecoveryKit.base64URL(keys.key.signature(for: info.signingInput))]), as: UTF8.self)
    }

    func persist(_ bytes: Data) throws {
        if writeFailure { throw RemoteControlPublicationError.storageUncertain }
        stored = bytes
        if failAfterWrite { failAfterWrite = false; throw RemoteControlPublicationError.storageUncertain }
    }
    func restore(_ data: Data? = nil) throws {
        journal = try RemoteControlPublication(checkpoint: XCTUnwrap(data ?? stored), accountID: log.accountId(),
            genesisHash: log.genesisHash(), stationOrigin: origin, draftJournal: { [unowned self] in try self.authorJournal($0, $1) }, persist: { [unowned self] in try persist($0) })
    }
    func body(action: String = "revoke", interrupt: Bool? = false) throws -> ControlRecordBody {
        ControlRecordBody(accountId: log.accountId(), genesisHash: log.genesisHash(), origin: origin, feedId: feed,
            principal: "service:service", principalKey: try serviceKeyFingerprint(authKey: keys.publicKey(keyId: "manager")),
            signer: "member:manager", action: action, interruptRunning: interrupt,
            recordId: UUID().uuidString.lowercased(), issuedAt: clock.wallMs, integrationId: integration, by: "owner")
    }
    func mirror(interrupt: Bool = false) throws -> RemoteControlPortalMirror {
        try RemoteControlPortalMirror(issuer: "https://auth.example", ownerAccount: "ab00000000000000000000000000",
            stationOrigin: origin, integrationID: integration, interruptRunning: interrupt)
    }
    func addHost() throws {
        try append(["action": "add_host", "host": ["host_id": "host", "host_trust_gen": 1,
            "host_key": ["alg": "ed25519", "pub": RemoteRecoveryKit.base64URL(keys.key.publicKey.rawRepresentation)]]])
    }
    func prepare(_ body: ControlRecordBody) throws -> SignRequest {
        try journal.prepare(body: body, log: log, portalMirror: body.action == "revoke" ? mirror(interrupt: body.interruptRunning!) : nil)
    }
    func sign(_ body: ControlRecordBody, current: () -> Bool = { true }) throws -> String {
        try journal.sign(recordID: body.recordId, log: log, provider: keys, authorJournal: authorJournal, confirmedAt: 100, now: { 100 }, current: current)
    }
}

final class RemoteControlPublicationTests: XCTestCase {
    @MainActor
    func testLocalInventoryIncludesOnlyThisStationsServiceStops() throws {
        let f = try ControlPublicationFixture()
        let other = "https://second.example"
        let box = try RemoteControlPublication(accountID: f.log.accountId(), genesisHash: f.log.genesisHash(),
            stationOrigin: other, draftJournal: f.authorJournal, persist: { _ in })
        let own = try f.body(), signed = try f.prepare(own)
        let record = try f.sign(own)
        var foreign = try f.body(action: "interrupt_running", interrupt: nil)
        foreign.origin = other
        let foreignDraft = try box.prepare(body: foreign, log: f.log)
        let journal = try f.authorJournal(f.log, "manager"), bytes = f.authorBytes
        let local = try journal.inventory(stationOrigin: f.origin, outboxes: [f.journal, box], recoveryCopies: [])
        XCTAssertEqual(local.signedRecords, [record])
        XCTAssertTrue(local.unsignedDraftBodies.isEmpty)
        XCTAssertTrue(local.missingSignatureBodies.isEmpty)
        let elsewhere = try journal.inventory(stationOrigin: other, outboxes: [box, f.journal], recoveryCopies: [])
        XCTAssertEqual(elsewhere.unsignedDraftBodies, [try XCTUnwrap(foreignDraft.bodyJson)])
        XCTAssertTrue(elsewhere.signedRecords.isEmpty)
        XCTAssertFalse(elsewhere.unsignedDraftBodies.contains(try XCTUnwrap(signed.bodyJson)))
        XCTAssertEqual(bytes, f.authorBytes)
    }

    @MainActor
    func testOriginFilteringCannotHideAnotherServiceBodyWithTheSameRecordID() throws {
        let f = try ControlPublicationFixture(), local = try f.body(action: "interrupt_running", interrupt: nil)
        _ = try f.prepare(local)
        let other = "https://second.example"
        let box = try RemoteControlPublication(accountID: f.log.accountId(), genesisHash: f.log.genesisHash(),
            stationOrigin: other, draftJournal: f.authorJournal, persist: { _ in })
        var conflicting = local
        conflicting.origin = other
        _ = try box.prepare(body: conflicting, log: f.log)
        let journal = try f.authorJournal(f.log, "manager")
        for boxes in [[f.journal!, box], [box, f.journal!]] {
            XCTAssertThrowsError(try journal.inventory(stationOrigin: f.origin, outboxes: boxes, recoveryCopies: []))
        }
    }

    @MainActor
    func testRecoveryExportPreservesSignedStopsAndSeparatesUnsignedIntentWithoutSigningOrWriting() throws {
        let f = try ControlPublicationFixture(), signed = try f.body()
        _ = try f.prepare(signed)
        let record = try f.sign(signed)
        let delivery = try XCTUnwrap(f.journal.retainedDelivery(recordID: signed.recordId))
        try f.journal.stationStored(delivery)
        try f.journal.portalMirrored(delivery)
        let unsigned = try f.body(action: "interrupt_running", interrupt: nil)
        _ = try f.prepare(unsigned)
        let bytes = f.stored, signs = f.keys.signs
        let exported = try f.journal.recoveryEvidenceJSON(authorJournal: f.readAuthorJournal)
        let value = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(exported.utf8)) as? [String: Any])
        let records = try XCTUnwrap(value["records"] as? [[String: Any]])
        XCTAssertEqual(records.count, 1)
        XCTAssertTrue(exported.contains(record), "The original signed bytes must not be rebuilt")
        XCTAssertEqual(try parseControlRecord(recordJson: String(decoding: JSONSerialization.data(withJSONObject: records[0]), as: UTF8.self)), signed)
        let reviews = try XCTUnwrap(value["unsigned_reviews"] as? [[String: Any]])
        XCTAssertEqual(reviews.count, 1)
        XCTAssertEqual(reviews[0]["record_id"] as? String, unsigned.recordId)
        XCTAssertEqual(value["account_id"] as? String, f.log.accountId())
        XCTAssertEqual(value["genesis_hash"] as? String, f.log.genesisHash())
        XCTAssertEqual(value["station_origin"] as? String, f.origin)
        for key in ["complete_history", "signing_clock_complete", "snapshot_complete"] {
            XCTAssertEqual(value[key] as? Bool, false)
        }
        XCTAssertEqual(value["retained_history_only"] as? Bool, true)
        XCTAssertNil(value["portalMirror"])
        XCTAssertNil(value["signerPublicKey"])
        XCTAssertEqual(f.stored, bytes)
        XCTAssertEqual(f.keys.signs, signs)
        try f.restore()
        XCTAssertEqual(try f.journal.recoveryEvidenceJSON(authorJournal: f.readAuthorJournal), exported)
    }

    @MainActor
    func testRecoveryExportKeepsRemovedManagersSupersededStopAndReplacement() throws {
        let f = try ControlPublicationFixture(), body = try f.body(interrupt: true)
        _ = try f.prepare(body)
        let original = try f.sign(body)
        let next = try f.replaceManager()
        let review = try f.journal.prepareResign(recordID: body.recordId, managerID: "other-manager",
            issuedAt: body.issuedAt + 1, feedID: UUID().uuidString.lowercased(), log: f.log)
        let replacement = try f.journal.sign(recordID: review.body.recordId, log: f.log, provider: next, authorJournal: f.authorJournal,
            confirmedAt: 100, now: { 100 }, current: { true })
        let before = f.stored, signs = f.keys.signs + next.signs
        let exported = try f.journal.recoveryEvidenceJSON(authorJournal: f.readAuthorJournal)
        XCTAssertTrue(exported.contains(original))
        XCTAssertTrue(exported.contains(replacement))
        XCTAssertEqual(f.stored, before)
        XCTAssertEqual(f.keys.signs + next.signs, signs)
        try f.restore()
        XCTAssertEqual(try f.journal.recoveryEvidenceJSON(authorJournal: f.readAuthorJournal), exported)
    }

    @MainActor
    func testRecoveryExportKeepsEveryRecordBeyondWirePageLimitAndItsDestination() throws {
        let f = try ControlPublicationFixture()
        var last = ""
        for _ in 0..<65 {
            let body = try f.body()
            _ = try f.prepare(body)
            _ = try f.sign(body)
            last = body.recordId
        }
        let exported = try f.journal.recoveryEvidenceJSON(authorJournal: f.readAuthorJournal)
        let value = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(exported.utf8)) as? [String: Any])
        XCTAssertEqual((value["records"] as? [Any])?.count, 65, "Export must not silently truncate at a wire-page bound")
        let destinations = try XCTUnwrap(value["destinations"] as? [String: [String]])
        XCTAssertEqual(destinations[last], [f.origin])
    }

    @MainActor
    func testRecoveryExportRefusesUncertainStorageRatherThanPublishingOlderEvidence() throws {
        let f = try ControlPublicationFixture(), body = try f.body()
        _ = try f.prepare(body)
        f.keys.beforeSign = { f.failAfterWrite = true }
        XCTAssertThrowsError(try f.sign(body))
        XCTAssertTrue(f.journal.storageUncertain)
        XCTAssertThrowsError(try f.journal.recoveryEvidenceJSON(authorJournal: f.readAuthorJournal)) { error in
            XCTAssertEqual(error as? RemoteControlPublicationError, .storageUncertain)
        }
    }

    @MainActor
    func testNativeCarriageSendsMembershipOnEitherCapability() throws {
        let f = try ControlPublicationFixture()
        try f.addHost()
        let behind = f.log.head()
        _ = try f.replaceManager()
        let suffix = f.log.entriesAfter(seq: behind.seq)
        for feature in ["host.delegated", "host.senders"] {
            var sent: [RemoteAgentOperation] = []
            let carriage = RemoteControlCarriage(log: f.log, hostID: "host",
                send: { sent.append($0); return "request" }, failed: { XCTFail("Valid membership page failed") })
            carriage.welcomed(controlWelcome(f.log, head: behind, features: [feature]), automaticTimer: false)
            XCTAssertEqual(sent, [.membership(suffix)])
            _ = carriage.receiveVerified(.membershipHead(re: "request", head: f.log.head(), pendingRecovery: []))
            carriage.refresh()
            XCTAssertEqual(sent.count, 1)
        }
    }

    @MainActor
    func testDelegatedNativeCarriageAdvancesToTheNextPageAfterItsOwnReply() throws {
        let f = try ControlPublicationFixture()
        try f.addHost()
        let behind = f.log.head()
        let action: [String: Any] = ["action": "set_roles", "device_id": "manager", "roles": ["control", "manage", "view"]]
        for _ in 0..<64 { try f.append(action) }
        let pageHead = f.log.head()
        try f.append(action)
        let suffix = f.log.entriesAfter(seq: behind.seq)
        var sent: [RemoteAgentOperation] = []
        let carriage = RemoteControlCarriage(log: f.log, hostID: "host",
            send: { sent.append($0); return "page-\(sent.count)" }, failed: { XCTFail("Valid pages failed") })
        carriage.welcomed(controlWelcome(f.log, head: behind, features: ["host.delegated"]), automaticTimer: false)
        XCTAssertEqual(sent, [.membership(Array(suffix.prefix(64)))])
        _ = carriage.receiveVerified(.membershipHead(re: "page-1", head: pageHead, pendingRecovery: []))
        XCTAssertEqual(sent, [.membership(Array(suffix.prefix(64))), .membership(Array(suffix.dropFirst(64)))])
        _ = carriage.receiveVerified(.membershipHead(re: "page-2", head: f.log.head(), pendingRecovery: []))
        carriage.refresh()
        XCTAssertEqual(sent.count, 2)
    }

    @MainActor
    func testNativeCarriageRequiresItsOwnReplyAndBacksOffWhenAnEntryIsDeferred() throws {
        let f = try ControlPublicationFixture()
        try f.addHost()
        let behind = f.log.head()
        try f.append(["action": "set_roles", "device_id": "manager", "roles": ["control", "manage", "view"]])
        var sent: [RemoteAgentOperation] = [], time: UInt64 = 100
        let carriage = RemoteControlCarriage(log: f.log, hostID: "host",
            send: { sent.append($0); return "request-\(sent.count)" },
            failed: { XCTFail("Deferred membership is retryable") }, now: { time })
        carriage.welcomed(controlWelcome(f.log, head: behind), automaticTimer: false)
        let suffix = RemoteAgentOperation.membership(f.log.entriesAfter(seq: behind.seq))
        for re in [nil, "other-request"] as [String?] {
            _ = carriage.receiveVerified(.membershipHead(re: re, head: f.log.head(), pendingRecovery: []))
            XCTAssertEqual(sent, [suffix])
        }
        _ = carriage.receiveVerified(.membershipHead(re: "request-1", head: behind, pendingRecovery: []))
        _ = carriage.receiveVerified(.membershipHead(re: nil, head: f.log.head(), pendingRecovery: []))
        time = 5_099
        carriage.refresh()
        XCTAssertEqual(sent, [suffix])
        time = 5_100
        carriage.refresh()
        XCTAssertEqual(sent, [suffix, suffix], "This channel still owes its own carriage")
        _ = carriage.receiveVerified(.membershipHead(re: "request-2", head: f.log.head(), pendingRecovery: []))
        time = 100_000
        carriage.refresh()
        XCTAssertEqual(sent, [suffix, suffix], "A host at the head is owed nothing")
    }

    @MainActor
    func testNativeCarriageIgnoresUnsupportedOrForeignWelcome() throws {
        let f = try ControlPublicationFixture()
        try f.addHost()
        let behind = f.log.head()
        _ = try f.replaceManager()
        var sends = 0
        let carriage = RemoteControlCarriage(log: f.log, hostID: "host",
            send: { _ in sends += 1; return "" }, failed: { XCTFail("An ignored welcome failed") })
        carriage.welcomed(controlWelcome(f.log, head: behind, features: []), automaticTimer: false)
        carriage.welcomed(controlWelcome(f.log, head: behind, account: "another-account"), automaticTimer: false)
        XCTAssertEqual(sends, 0)
        carriage.welcomed(controlWelcome(f.log, head: behind), automaticTimer: false)
        XCTAssertEqual(sends, 1)
    }

    @MainActor
    func testNativeCarriageFailsOnceWhenItsPageIsNotAnswered() throws {
        let f = try ControlPublicationFixture()
        try f.addHost()
        let behind = f.log.head()
        _ = try f.replaceManager()
        var time: UInt64 = 100, failures = 0, sends = 0
        let carriage = RemoteControlCarriage(log: f.log, hostID: "host",
            send: { _ in sends += 1; return "" }, failed: { failures += 1 }, now: { time })
        carriage.welcomed(controlWelcome(f.log, head: behind), automaticTimer: false)
        time = 30_099; carriage.refresh(); XCTAssertEqual(failures, 0)
        time = 30_100; carriage.refresh(); XCTAssertEqual(failures, 1)
        time = 90_000; carriage.refresh(); XCTAssertEqual(sends, 1)
        XCTAssertEqual(failures, 1)
    }

    @MainActor
    func testNativeCarriageWriteFailureFailsAndOnlyItsOwnErrorSchedulesARetry() throws {
        let f = try ControlPublicationFixture()
        try f.addHost()
        let behind = f.log.head()
        _ = try f.replaceManager()
        var failures = 0, time: UInt64 = 100, sent: [RemoteAgentOperation] = []
        let lost = RemoteControlCarriage(log: f.log, hostID: "host",
            send: { _ in throw RemoteChannelError.staleLink }, failed: { failures += 1 })
        lost.welcomed(controlWelcome(f.log, head: behind), automaticTimer: false)
        XCTAssertEqual(failures, 1)
        let replacement = RemoteControlCarriage(log: f.log, hostID: "host",
            send: { sent.append($0); return "page-\(sent.count)" }, failed: { XCTFail("Retry failed") }, now: { time })
        replacement.welcomed(controlWelcome(f.log, head: behind), automaticTimer: false)
        XCTAssertFalse(replacement.receiveVerified(.error(code: "busy", re: "another-request", detail: nil, json: "")))
        XCTAssertTrue(replacement.receiveVerified(.error(code: "busy", re: "page-1", detail: nil, json: "")))
        time = 5_099; replacement.refresh()
        XCTAssertEqual(sent.count, 1)
        time = 5_100; replacement.refresh()
        XCTAssertEqual(sent, [.membership(f.log.entriesAfter(seq: behind.seq)), .membership(f.log.entriesAfter(seq: behind.seq))])
    }

    private func controlWelcome(_ log: MembershipLog, head: LogHead? = nil, account: String? = nil,
        features: [String] = ["host.senders"]) -> WelcomeInfo {
        WelcomeInfo(principal: "member:manager", clientKind: "native", permissions: ["control", "manage", "view"],
            revision: 9, features: features, accountId: account ?? log.accountId(), atemDeviceId: "host", hostTrustGen: 1,
            attachmentGen: "attachment", controllerSession: "controller", runtimeGen: "runtime",
            authorizationMsLeft: 60_000, serverTime: 1_792_400_000_000, head: head ?? log.head(),
            pendingRecovery: [], channelId: "channel", scopeJson: nil, verifier: nil, displayName: nil, cred: nil, json: "")
    }

    @MainActor
    func testFreshManagerCopyKeepsExactStopAndIndependentPortalIntentAcrossRestart() throws {
        let f = try ControlPublicationFixture(), body = try f.body(interrupt: true)
        _ = try f.prepare(body)
        let original = try f.sign(body)
        let keys = try f.replaceManager()
        let review = try f.journal.prepareResign(recordID: body.recordId, managerID: "other-manager",
            issuedAt: body.issuedAt + 1, feedID: f.feed, log: f.log)
        XCTAssertNotEqual(review.body.recordId, body.recordId)
        XCTAssertEqual(review.resignsRecordID, body.recordId)
        XCTAssertEqual(review.body.signer, "member:other-manager")
        XCTAssertEqual(review.body.principal, body.principal)
        XCTAssertEqual(review.body.principalKey, body.principalKey)
        XCTAssertEqual(review.body.action, "revoke")
        XCTAssertEqual(review.body.interruptRunning, true)
        XCTAssertEqual(review.body.integrationId, body.integrationId)
        XCTAssertEqual(review.body.by, body.by)
        XCTAssertTrue(review.request.freshConfirmation)
        XCTAssertEqual(keys.signs, 0, "preparing a review cannot ask the key to sign")
        try f.restore()
        let resumed = try f.journal.prepareResign(recordID: body.recordId, managerID: "other-manager",
            issuedAt: body.issuedAt + 100, feedID: UUID().uuidString.lowercased(), log: f.log)
        XCTAssertEqual(resumed, review, "resume the exact saved request instead of reserving another stop")
        XCTAssertTrue(try f.journal.stationDeliveryNeeded(recordID: body.recordId), "an unsigned draft cannot replace a signed stop")
        XCTAssertThrowsError(try f.journal.sign(recordID: review.body.recordId, log: f.log, provider: f.keys, authorJournal: f.authorJournal,
            confirmedAt: 100, now: { 100 }, current: { true }))
        XCTAssertEqual(keys.signs, 0)
        let signed = try f.journal.sign(recordID: review.body.recordId, log: f.log, provider: keys, authorJournal: f.authorJournal,
            confirmedAt: 100, now: { 100 }, current: { true })
        XCTAssertFalse(try f.journal.stationDeliveryNeeded(recordID: body.recordId))
        let old = try XCTUnwrap(f.journal.retainedDelivery(recordID: body.recordId))
        XCTAssertEqual(old.recordJSON, original)
        XCTAssertFalse(old.stationStored, "superseding a retry cannot fabricate a receipt")
        XCTAssertNotNil(old.portalMirror)
        let new = try XCTUnwrap(f.journal.delivery(recordID: review.body.recordId, log: f.log))
        XCTAssertNil(new.portalMirror, "the copy must never create another Portal revoke")
        XCTAssertEqual(Set(try f.journal.pendingDeliveryIDs()), Set([body.recordId, review.body.recordId]))
        try f.journal.portalMirrored(old)
        try f.restore()
        XCTAssertEqual(try f.journal.pendingDeliveryIDs(), [review.body.recordId])
        XCTAssertEqual(try f.journal.sign(recordID: review.body.recordId, log: f.log, provider: keys, authorJournal: f.authorJournal,
            confirmedAt: 0, now: { 100_000 }, current: { true }), signed, "a signed retry needs no approval or key call")
        XCTAssertEqual(keys.signs, 1)
        XCTAssertEqual(try f.journal.activity(log: f.log).first(where: { $0.body.recordId == body.recordId })?.replacementRecordID,
            review.body.recordId)
    }

    @MainActor
    func testFreshManagerCopyRequiresRemovedSignerAndCurrentReviewHead() throws {
        let f = try ControlPublicationFixture(), body = try f.body()
        _ = try f.prepare(body)
        _ = try f.sign(body)
        XCTAssertThrowsError(try f.journal.prepareResign(recordID: body.recordId, managerID: "manager",
            issuedAt: body.issuedAt + 1, feedID: f.feed, log: f.log))
        let keys = try f.replaceManager()
        XCTAssertThrowsError(try f.journal.prepareResign(recordID: body.recordId, managerID: "other-manager",
            issuedAt: body.issuedAt, feedID: f.feed, log: f.log), "a stale reservation cannot create the replacement")
        let review = try f.journal.prepareResign(recordID: body.recordId, managerID: "other-manager",
            issuedAt: body.issuedAt + 1, feedID: f.feed, log: f.log)
        try f.append(["action": "set_roles", "device_id": "manager", "roles": ["control", "manage", "view"]],
            signer: "other-manager", signingKeys: keys)
        XCTAssertThrowsError(try f.journal.signingRequest(recordID: review.body.recordId, log: f.log))
        XCTAssertThrowsError(try f.journal.sign(recordID: review.body.recordId, log: f.log, provider: keys, authorJournal: f.authorJournal,
            confirmedAt: 100, now: { 100 }, current: { true }))
        XCTAssertEqual(keys.signs, 0)
        try f.journal.cancelUnsigned(recordID: review.body.recordId, authorJournal: f.readAuthorJournal)
        XCTAssertNil(try f.journal.savedResignReview(recordID: body.recordId))
        XCTAssertEqual(f.journal.recordIDs, [body.recordId])
    }

    @MainActor
    func testImportedServiceStopCannotInventAPortalRevokeOrOverwriteAnotherBodyUnderTheSameID() throws {
        let f = try ControlPublicationFixture(), body = try f.body()
        let record = try buildControlRecord(provider: f.keys, keyId: "manager", body: body)
        XCTAssertThrowsError(try f.journal.retainRemovedManagerStop(recordJSON: record, log: f.log))
        _ = try f.replaceManager()
        try f.journal.retainRemovedManagerStop(recordJSON: record, log: f.log)
        try f.journal.retainRemovedManagerStop(recordJSON: record, log: f.log)
        XCTAssertEqual(f.journal.recordIDs, [body.recordId])
        XCTAssertNil(try f.journal.retainedDelivery(recordID: body.recordId)?.portalMirror)
        var conflict = body
        conflict.interruptRunning = true
        XCTAssertThrowsError(try f.journal.retainRemovedManagerStop(
            recordJSON: buildControlRecord(provider: f.keys, keyId: "manager", body: conflict), log: f.log))
        var foreign = body
        foreign.origin = "https://other.example"
        foreign.recordId = UUID().uuidString.lowercased()
        XCTAssertThrowsError(try f.journal.retainRemovedManagerStop(
            recordJSON: buildControlRecord(provider: f.keys, keyId: "manager", body: foreign), log: f.log))
        XCTAssertEqual(f.journal.recordIDs, [body.recordId])
        try f.restore()
        XCTAssertTrue(try f.journal.pendingDeliveryIDs().isEmpty)
    }

    @MainActor
    func testUncertainFreshCopyWritesRecoverExactDraftAndSignatureAndRejectTamperedLinks() throws {
        let f = try ControlPublicationFixture(), body = try f.body()
        _ = try f.prepare(body)
        _ = try f.sign(body)
        let keys = try f.replaceManager()
        f.failAfterWrite = true
        XCTAssertThrowsError(try f.journal.prepareResign(recordID: body.recordId, managerID: "other-manager",
            issuedAt: body.issuedAt + 1, feedID: f.feed, log: f.log))
        try f.restore()
        let review = try XCTUnwrap(f.journal.savedResignReview(recordID: body.recordId))
        keys.beforeSign = { f.failAfterWrite = true }
        XCTAssertThrowsError(try f.journal.sign(recordID: review.body.recordId, log: f.log, provider: keys, authorJournal: f.authorJournal,
            confirmedAt: 100, now: { 100 }, current: { true }))
        try f.restore()
        let signed = try XCTUnwrap(f.journal.retainedDelivery(recordID: review.body.recordId))
        XCTAssertEqual(try f.journal.sign(recordID: review.body.recordId, log: f.log, provider: keys, authorJournal: f.authorJournal,
            confirmedAt: 0, now: { 100_000 }, current: { true }), signed.recordJSON)
        XCTAssertEqual(keys.signs, 1)
        var checkpoint = try XCTUnwrap(PropertyListSerialization.propertyList(from: XCTUnwrap(f.stored), format: nil) as? [String: Any])
        var operations = try XCTUnwrap(checkpoint["operations"] as? [[String: Any]])
        operations[1]["resignsRecordID"] = UUID().uuidString.lowercased()
        checkpoint["operations"] = operations
        XCTAssertThrowsError(try f.restore(PropertyListSerialization.data(fromPropertyList: checkpoint, format: .binary, options: 0)))
    }

    @MainActor
    func testControlActivityDistinguishesDraftStorageAndReportedHostEffectsAcrossRestart() throws {
        let f = try ControlPublicationFixture(), body = try f.body()
        _ = try f.prepare(body)
        let draft = try XCTUnwrap(f.journal.activity(log: f.log, status: [body.recordId: .effectsReported]).first)
        XCTAssertFalse(draft.signed)
        XCTAssertNil(draft.application, "a Station cannot give application status to an unsigned review")
        XCTAssertTrue(draft.summary.contains("confirmation required"))
        _ = try f.sign(body)
        try f.journal.stationStored(XCTUnwrap(f.journal.retainedDelivery(recordID: body.recordId)))
        try f.restore()
        let stored = try XCTUnwrap(f.journal.activity(log: f.log).first)
        XCTAssertTrue(stored.stationStored)
        XCTAssertTrue(stored.summary.contains("not checked"))
        let pending = try XCTUnwrap(f.journal.activity(log: f.log, status: [body.recordId: .awaitingApplication]).first)
        XCTAssertTrue(pending.summary.contains("Waiting for covered hosts"))
        let reported = try XCTUnwrap(f.journal.activity(log: f.log, status: [body.recordId: .effectsReported]).first)
        XCTAssertTrue(reported.summary.contains("Station reports"))
        XCTAssertTrue(reported.portalPending, "host evidence never settles the independent Portal mirror")
        XCTAssertEqual(f.keys.signs, 1)
        try f.restore()
        XCTAssertNil(try f.journal.activity(log: f.log).first?.application, "a fresh view must refresh Station reports")
    }

    @MainActor
    func testExactSDKRequestIsPersistedBeforeSignAndBothDeliveriesSurviveRestart() throws {
        let f = try ControlPublicationFixture(), body = try f.body(interrupt: true)
        let request = try f.prepare(body)
        XCTAssertEqual(f.keys.signs, 0)
        XCTAssertEqual(request.purpose, .controlRecord)
        XCTAssertTrue(request.freshConfirmation)
        f.keys.beforeSign = {
            let saved = try XCTUnwrap(f.stored)
            let restored = try RemoteControlPublication(checkpoint: saved, accountID: f.log.accountId(), genesisHash: f.log.genesisHash(), stationOrigin: f.origin, persist: { _ in })
            XCTAssertEqual(restored.recordIDs, [body.recordId])
            XCTAssertNil(try restored.delivery(recordID: body.recordId, log: f.log))
        }
        let signed = try f.sign(body)
        f.keys.beforeSign = nil
        XCTAssertEqual(try signedObjectInfo(json: signed).bodyJcs, request.bodyJson)
        try f.restore()
        let first = try XCTUnwrap(f.journal.delivery(recordID: body.recordId, log: f.log))
        XCTAssertEqual(first.recordJSON, signed)
        XCTAssertFalse(first.stationStored)
        XCTAssertFalse(first.portalMirrored)
        XCTAssertTrue(try XCTUnwrap(first.portalMirror).interruptRunning)
        try f.journal.stationStored(first)
        try f.restore()
        let second = try XCTUnwrap(f.journal.delivery(recordID: body.recordId, log: f.log))
        XCTAssertTrue(second.stationStored)
        XCTAssertFalse(second.portalMirrored)
        try f.journal.portalMirrored(second)
        try f.restore()
        let final = try XCTUnwrap(f.journal.delivery(recordID: body.recordId, log: f.log))
        XCTAssertTrue(final.stationStored)
        XCTAssertTrue(final.portalMirrored)
        XCTAssertEqual(final.recordJSON, signed)
        XCTAssertEqual(try f.sign(body), signed)
        XCTAssertEqual(f.keys.signs, 1, "a lost reply/restart never signs again")
    }

    @MainActor
    func testPreparedRecordRequiresSameHeadFreshExactConfirmationAndCurrentContext() throws {
        let f = try ControlPublicationFixture(), body = try f.body()
        let request = try f.prepare(body)
        let signer = try RemoteConfirmedSigner(provider: f.keys, request: request, confirmedAt: 100, now: { 100 })
        var changed = request
        changed.keyId = "other-manager"
        XCTAssertThrowsError(try signer.sign(request: changed))
        _ = try signer.sign(request: request)
        XCTAssertThrowsError(try signer.sign(request: request))
        XCTAssertThrowsError(try RemoteConfirmedSigner(provider: f.keys, request: request, confirmedAt: 100, now: { 30_100 }))
        XCTAssertThrowsError(try f.sign(body, current: { false }))
        let signs = f.keys.signs
        try f.append(["action": "add_host", "host": ["host_id": "host", "host_trust_gen": 1,
            "host_key": ["alg": "ed25519", "pub": RemoteRecoveryKit.base64URL(f.keys.key.publicKey.rawRepresentation)]]])
        XCTAssertThrowsError(try f.sign(body)) { XCTAssertEqual($0 as? RemoteControlPublicationError, .requiresReview) }
        XCTAssertEqual(f.keys.signs, signs)
    }

    @MainActor
    func testNativeProviderRefusesServiceSignaturesAndHoldReleaseAndCoverBeforeSign() throws {
        let f = try ControlPublicationFixture()
        for action in ["cover", "hold", "release"] {
            let body = try f.body(action: action, interrupt: nil)
            XCTAssertThrowsError(try f.journal.prepare(body: body, log: f.log))
        }
        var own = try f.body()
        own.signer = own.principal
        XCTAssertThrowsError(try f.journal.prepare(body: own, log: f.log, portalMirror: f.mirror()))
        var wrongKey = try f.body()
        wrongKey.principalKey = String(repeating: "ff", count: 32)
        XCTAssertThrowsError(try f.prepare(wrongKey))
        let revoke = try f.body()
        XCTAssertThrowsError(try f.journal.prepare(body: revoke, log: f.log), "native service revoke must retain its Portal mirror")
        XCTAssertThrowsError(try f.journal.prepare(body: revoke, log: f.log, portalMirror: f.mirror(interrupt: true)))
        XCTAssertEqual(f.keys.signs, 0)
        XCTAssertNil(f.stored)
    }

    @MainActor
    func testUncertainAuthorAppendNeverCallsKeyAndCannotBecomeAnUnsignedDraftOnRestart() throws {
        let f = try ControlPublicationFixture(), body = try f.body()
        let request = try f.prepare(body)
        for committed in [false, true] {
            let factory: @MainActor (MembershipLog, String) throws -> RemoteControlSigningJournal = { log, member in
                try RemoteControlSigningJournal(log: log, memberID: member, read: { f.authorBytes[member] },
                    persist: { bytes in
                        if committed { f.authorBytes[member] = bytes }
                        throw RemoteControlPublicationError.storageUncertain
                    })
            }
            XCTAssertThrowsError(try f.journal.sign(recordID: body.recordId, log: f.log, provider: f.keys,
                authorJournal: factory, confirmedAt: 100, now: { 100 }, current: { true }))
            XCTAssertEqual(f.keys.signs, 0)
            try f.restore()
            XCTAssertThrowsError(try f.journal.cancelUnsigned(recordID: body.recordId, authorJournal: f.readAuthorJournal))
            XCTAssertThrowsError(try f.journal.recoveryEvidenceJSON(authorJournal: f.readAuthorJournal))
            XCTAssertNil(try f.journal.retainedDelivery(recordID: body.recordId))
        }
        let saved = try XCTUnwrap(f.authorBytes["manager"])
        let fields = try XCTUnwrap(PropertyListSerialization.propertyList(from: saved, format: nil) as? [String: Any])
        let entries = try XCTUnwrap(fields["entries"] as? [String: [String: String]])
        XCTAssertEqual(entries[body.recordId], ["body": try XCTUnwrap(request.bodyJson)])
        _ = try f.sign(body)
        XCTAssertEqual(f.keys.signs, 1)
    }

    @MainActor
    func testLostOutboxSignatureRecoversTheJournalRecordWithoutCallingTheKeyAgain() throws {
        let f = try ControlPublicationFixture(), body = try f.body()
        _ = try f.prepare(body)
        f.keys.beforeSign = {
            XCTAssertEqual(try f.authorJournal(f.log, "manager").revision, 1)
            f.writeFailure = true
        }
        XCTAssertThrowsError(try f.sign(body))
        XCTAssertEqual(f.keys.signs, 1)
        try f.restore()
        XCTAssertThrowsError(try f.journal.cancelUnsigned(recordID: body.recordId, authorJournal: f.readAuthorJournal))
        let export = try f.journal.recoveryEvidenceJSON(authorJournal: f.readAuthorJournal)
        XCTAssertTrue(export.contains(body.recordId))
        XCTAssertNil(try f.journal.retainedDelivery(recordID: body.recordId))
        f.writeFailure = false
        let before = f.authorBytes
        let record = try f.sign(body)
        XCTAssertEqual(f.keys.signs, 1)
        XCTAssertEqual(f.authorBytes, before)
        XCTAssertEqual(try f.journal.retainedDelivery(recordID: body.recordId)?.recordJSON, record)
        XCTAssertNoThrow(try f.journal.recoveryEvidenceJSON(authorJournal: f.readAuthorJournal))
    }

    @MainActor
    func testRestoredDraftConsultsIndependentAuthorHistoryBeforeCancelOrRecoveryExport() throws {
        for signatureSaved in [false, true] {
            let f = try ControlPublicationFixture(), body = try f.body()
            _ = try f.prepare(body)
            let beforeAttempt = try XCTUnwrap(f.stored)
            let factory: @MainActor (MembershipLog, String) throws -> RemoteControlSigningJournal = { log, member in
                try RemoteControlSigningJournal(log: log, memberID: member, read: { f.authorBytes[member] },
                    persist: { bytes in
                        if f.keys.signs > 0 {
                            if signatureSaved { f.authorBytes[member] = bytes }
                            throw RemoteControlPublicationError.storageUncertain
                        }
                        f.authorBytes[member] = bytes
                    })
            }
            XCTAssertThrowsError(try f.journal.sign(recordID: body.recordId, log: f.log, provider: f.keys,
                authorJournal: factory, confirmedAt: 100, now: { 100 }, current: { true }))
            try f.restore(beforeAttempt)
            let journalBytes = f.authorBytes
            XCTAssertThrowsError(try f.journal.cancelUnsigned(recordID: body.recordId, authorJournal: f.readAuthorJournal))
            if signatureSaved {
                let archive = try f.journal.recoveryEvidenceJSON(authorJournal: f.readAuthorJournal)
                let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(archive.utf8)) as? [String: Any])
                XCTAssertEqual((object["unsigned_reviews"] as? [Any])?.count, 0)
                let records = try XCTUnwrap(object["records"] as? [[String: Any]])
                XCTAssertEqual(records.count, 1)
                let record = String(decoding: try JSONSerialization.data(withJSONObject: records[0]), as: UTF8.self)
                guard case .valid = try verifyControlRecord(log: f.log, recordJson: record) else { return XCTFail() }
                XCTAssertEqual(try parseControlRecord(recordJson: record), body)
            } else {
                XCTAssertThrowsError(try f.journal.recoveryEvidenceJSON(authorJournal: f.readAuthorJournal))
            }
            XCTAssertNil(try f.journal.retainedDelivery(recordID: body.recordId))
            XCTAssertEqual(f.keys.signs, 1)
            XCTAssertEqual(f.authorBytes, journalBytes)
        }
    }

    @MainActor
    func testLegacyUnsignedOutboxCannotBeExportedOrErasedWithoutAnExactSignedRetry() throws {
        let f = try ControlPublicationFixture(), body = try f.body()
        _ = try f.prepare(body)
        var fields = try XCTUnwrap(PropertyListSerialization.propertyList(from: XCTUnwrap(f.stored), format: nil) as? [String: Any])
        var ops = try XCTUnwrap(fields["operations"] as? [[String: Any]])
        ops[0].removeValue(forKey: "attempted")
        fields["operations"] = ops
        fields["version"] = 1
        try f.restore(PropertyListSerialization.data(fromPropertyList: fields, format: .binary, options: 0))
        XCTAssertThrowsError(try f.journal.cancelUnsigned(recordID: body.recordId, authorJournal: f.readAuthorJournal))
        XCTAssertThrowsError(try f.journal.recoveryEvidenceJSON(authorJournal: f.readAuthorJournal))
        _ = try f.sign(body)
        XCTAssertNoThrow(try f.journal.recoveryEvidenceJSON(authorJournal: f.readAuthorJournal))
    }

    @MainActor
    func testSigningAndReceiptCommitFailuresFenceTheInstanceAndRequireReload() throws {
        let f = try ControlPublicationFixture(), body = try f.body()
        _ = try f.prepare(body)
        f.writeFailure = true
        XCTAssertThrowsError(try f.sign(body))
        XCTAssertTrue(f.journal.storageUncertain)
        XCTAssertThrowsError(try f.journal.delivery(recordID: body.recordId, log: f.log))
        f.writeFailure = false
        try f.restore()
        XCTAssertNil(try f.journal.delivery(recordID: body.recordId, log: f.log))
        let record = try f.sign(body)
        let delivery = try XCTUnwrap(f.journal.delivery(recordID: body.recordId, log: f.log))
        f.writeFailure = true
        XCTAssertThrowsError(try f.journal.stationStored(delivery))
        f.writeFailure = false
        try f.restore()
        let retry = try XCTUnwrap(f.journal.delivery(recordID: body.recordId, log: f.log))
        XCTAssertFalse(retry.stationStored)
        XCTAssertEqual(retry.recordJSON, record)
    }

    @MainActor
    func testReentrancyAndContextChangeDuringKeyCallbackCannotExposeASignature() throws {
        let f = try ControlPublicationFixture(), body = try f.body()
        _ = try f.prepare(body)
        var current = true
        f.keys.beforeSign = {
            XCTAssertThrowsError(try f.journal.delivery(recordID: body.recordId, log: f.log)) {
                XCTAssertEqual($0 as? RemoteControlPublicationError, .busy)
            }
            current = false
        }
        XCTAssertThrowsError(try f.sign(body, current: { current }))
        XCTAssertFalse(f.journal.storageUncertain)
        XCTAssertNil(try f.journal.delivery(recordID: body.recordId, log: f.log))
    }

    @MainActor
    func testAWriteThatCommittedBeforeThrowingRecoversItsExactSignatureAndReceipt() throws {
        let f = try ControlPublicationFixture(), body = try f.body()
        _ = try f.prepare(body)
        f.keys.beforeSign = { f.failAfterWrite = true }
        XCTAssertThrowsError(try f.sign(body))
        XCTAssertTrue(f.journal.storageUncertain)
        try f.restore()
        let delivery = try XCTUnwrap(f.journal.delivery(recordID: body.recordId, log: f.log))
        XCTAssertEqual(try f.sign(body), delivery.recordJSON)
        XCTAssertEqual(f.keys.signs, 1)
        f.failAfterWrite = true
        XCTAssertThrowsError(try f.journal.stationStored(delivery))
        try f.restore()
        XCTAssertTrue(try XCTUnwrap(f.journal.delivery(recordID: body.recordId, log: f.log)).stationStored)
    }

    @MainActor
    func testAStoredCheckpointWithADamagedSignatureCannotProduceAPortalIntent() throws {
        let f = try ControlPublicationFixture(), body = try f.body()
        _ = try f.prepare(body)
        _ = try f.sign(body)
        var object = try XCTUnwrap(PropertyListSerialization.propertyList(from: XCTUnwrap(f.stored), format: nil) as? [String: Any])
        var operations = try XCTUnwrap(object["operations"] as? [[String: Any]])
        let record = try XCTUnwrap(operations[0]["recordJSON"] as? String)
        var envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(record.utf8)) as? [String: Any])
        envelope["sig"] = RemoteRecoveryKit.base64URL(Data(repeating: 0, count: 64))
        operations[0]["recordJSON"] = String(decoding: try JSONSerialization.data(withJSONObject: envelope), as: UTF8.self)
        object["operations"] = operations
        XCTAssertThrowsError(try f.restore(PropertyListSerialization.data(fromPropertyList: object, format: .binary, options: 0)))
    }

    @MainActor
    func testSignedRetryRevalidatesManagerAndRetainsEvidenceWhenItNeedsResigning() throws {
        let f = try ControlPublicationFixture(), body = try f.body()
        _ = try f.prepare(body)
        _ = try f.sign(body)
        try f.append(["action": "add", "member": ["device_id": "other-manager", "kind": "native",
            "roles": ["control", "manage", "view"],
            "auth_key": ["alg": "ed25519", "pub": RemoteRecoveryKit.base64URL(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)],
            "enc_key": ["alg": "x25519", "pub": RemoteRecoveryKit.base64URL(Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation)]]])
        try f.append(["action": "set_roles", "device_id": "manager", "roles": ["control", "view"]])
        try f.restore()
        XCTAssertEqual(f.journal.recordIDs, [body.recordId])
        XCTAssertNotNil(try f.journal.retainedDelivery(recordID: body.recordId)?.portalMirror,
            "manager removal cannot erase the already-confirmed Portal revoke intent")
        XCTAssertThrowsError(try f.journal.delivery(recordID: body.recordId, log: f.log)) {
            XCTAssertEqual($0 as? RemoteControlPublicationError, .requiresReview)
        }
        let alert = try XCTUnwrap(f.journal.activity(log: f.log).first)
        XCTAssertEqual(alert.body.recordId, body.recordId)
        XCTAssertTrue(alert.managerReviewRequired)
        XCTAssertTrue(alert.summary.contains("Fresh manager review"))
        XCTAssertTrue(alert.portalPending)
        XCTAssertTrue(try XCTUnwrap(f.journal.activity(log: f.log, status: [body.recordId: .effectsReported]).first)
            .summary.contains("Station reports"), "an effect already reported in force needs no automatic re-sign")
        XCTAssertEqual(f.keys.signs, 1)
    }

    @MainActor
    func testCheckpointCannotMoveToAnotherAccountGenesisStationOrClaimAnUnsignedDelivery() throws {
        let f = try ControlPublicationFixture(), body = try f.body()
        _ = try f.prepare(body)
        let saved = try XCTUnwrap(f.stored)
        for (account, genesis, origin) in [("foreign", f.log.genesisHash(), f.origin),
            (f.log.accountId(), String(repeating: "aa", count: 32), f.origin),
            (f.log.accountId(), f.log.genesisHash(), "https://other.example")] {
            XCTAssertThrowsError(try RemoteControlPublication(checkpoint: saved, accountID: account, genesisHash: genesis, stationOrigin: origin, persist: { _ in }))
        }
        var object = try XCTUnwrap(PropertyListSerialization.propertyList(from: saved, format: nil) as? [String: Any])
        var operations = try XCTUnwrap(object["operations"] as? [[String: Any]])
        operations[0]["stationStored"] = true
        object["operations"] = operations
        XCTAssertThrowsError(try f.restore(PropertyListSerialization.data(fromPropertyList: object, format: .binary, options: 0)))
    }

    @MainActor
    func testSameIDCannotBeReusedAndDifferentReceiptsCannotSettleEachOther() throws {
        let f = try ControlPublicationFixture(), first = try f.body(), second = try f.body(interrupt: true)
        _ = try f.prepare(first)
        _ = try f.prepare(first)
        var changed = first
        changed.interruptRunning = true
        XCTAssertThrowsError(try f.prepare(changed))
        _ = try f.prepare(second)
        _ = try f.sign(first)
        _ = try f.sign(second)
        let one = try XCTUnwrap(f.journal.delivery(recordID: first.recordId, log: f.log))
        let two = try XCTUnwrap(f.journal.delivery(recordID: second.recordId, log: f.log))
        let forged = RemoteControlDelivery(recordID: first.recordId, recordJSON: two.recordJSON, stationOrigin: f.origin,
            stationStored: false, portalMirror: one.portalMirror, portalMirrored: false, portalRefusal: nil)
        XCTAssertThrowsError(try f.journal.stationStored(forged))
        try f.journal.portalMirrored(one)
        XCTAssertFalse(try XCTUnwrap(f.journal.delivery(recordID: second.recordId, log: f.log)).portalMirrored)
        XCTAssertFalse(try XCTUnwrap(f.journal.delivery(recordID: first.recordId, log: f.log)).stationStored)
    }

    @MainActor
    func testFinalPortalRefusalSurvivesRestartWithoutClaimingStationOrHostDelivery() throws {
        for reason: RemoteControlPortalRefusal in [.tooLate, .stationRemoved] {
            let f = try ControlPublicationFixture(), body = try f.body(interrupt: true)
            _ = try f.prepare(body)
            let signed = try f.sign(body)
            let delivery = try XCTUnwrap(f.journal.retainedDelivery(recordID: body.recordId))
            try f.journal.portalRefused(delivery, reason: reason)
            try f.restore()
            let settled = try XCTUnwrap(f.journal.retainedDelivery(recordID: body.recordId))
            XCTAssertTrue(settled.portalSettled)
            XCTAssertFalse(settled.portalMirrored)
            XCTAssertEqual(settled.portalRefusal, reason)
            XCTAssertFalse(settled.stationStored)
            XCTAssertEqual(settled.recordJSON, signed)
            XCTAssertEqual(try f.journal.pendingDeliveryIDs(), [body.recordId], "Station leg remains pending")
            XCTAssertThrowsError(try f.journal.portalMirrored(delivery), "final refusal must not become confirmation")
            try f.journal.portalRefused(delivery, reason: reason)
            XCTAssertThrowsError(try f.journal.portalRefused(delivery, reason: reason == .tooLate ? .stationRemoved : .tooLate))
            try f.journal.stationStored(settled)
            try f.restore()
            XCTAssertTrue(try f.journal.pendingDeliveryIDs().isEmpty)
            XCTAssertEqual(f.keys.signs, 1)
        }
    }

    @MainActor
    func testUncertainFinalSettlementRequiresReloadAndRetainsTheOriginalSignature() throws {
        for committed in [false, true] {
            let f = try ControlPublicationFixture(), body = try f.body(interrupt: true)
            _ = try f.prepare(body)
            let signed = try f.sign(body)
            let delivery = try XCTUnwrap(f.journal.retainedDelivery(recordID: body.recordId))
            try f.journal.stationStored(delivery)
            f.writeFailure = !committed
            f.failAfterWrite = committed
            XCTAssertThrowsError(try f.journal.portalRefused(delivery, reason: .tooLate))
            XCTAssertTrue(f.journal.storageUncertain)
            XCTAssertThrowsError(try f.journal.pendingDeliveryIDs())
            f.writeFailure = false
            try f.restore()
            let resumed = try XCTUnwrap(f.journal.retainedDelivery(recordID: body.recordId))
            XCTAssertEqual(resumed.recordJSON, signed)
            XCTAssertEqual(resumed.portalRefusal, committed ? .tooLate : nil)
            XCTAssertEqual(try f.journal.pendingDeliveryIDs(), committed ? [] : [body.recordId])
            XCTAssertEqual(f.keys.signs, 1)
        }
    }

    @MainActor
    func testFinalRefusalCannotSettleNoninterruptingOrAlreadyConfirmedMirrors() throws {
        for interrupt in [false, true] {
            let f = try ControlPublicationFixture(), body = try f.body(interrupt: interrupt)
            _ = try f.prepare(body)
            _ = try f.sign(body)
            let delivery = try XCTUnwrap(f.journal.retainedDelivery(recordID: body.recordId))
            if interrupt { try f.journal.portalMirrored(delivery) }
            XCTAssertThrowsError(try f.journal.portalRefused(delivery, reason: .stationRemoved))
            try f.restore()
            XCTAssertNil(try f.journal.retainedDelivery(recordID: body.recordId)?.portalRefusal)
        }
    }
}
