import AppKit
import AtemClient
@testable import AstationRemote
import CryptoKit
import os
import Security
import Vision
import XCTest
@testable import Menubar

private actor ApprovalReportMailbox: AstationRecoveryCoordinator.EnrollmentTransport {
    private let station: RecoveryMemoryRelay?
    private var serviceKey: PublicKeyData?
    func setManagedKey(_ key: PublicKeyData?) { serviceKey = key }

    init(station: RecoveryMemoryRelay? = nil, serviceKey: PublicKeyData? = nil) {
        self.station = station
        self.serviceKey = serviceKey
    }

    func stationVerifiers(genesisHash: String) async throws -> RemoteStationVerifierSnapshot {
        try await XCTUnwrap(station).stationVerifiers(genesisHash: genesisHash)
    }

    func managedServiceVerifiers(genesisHash: String, memberIDs: [String], expected: LogHead) async throws -> RemoteManagedServiceVerifierSnapshot {
        let snapshot = try await stationVerifiers(genesisHash: genesisHash)
        XCTAssertEqual(snapshot.head, expected)
        XCTAssertEqual(memberIDs, ["service-test"])
        return RemoteManagedServiceVerifierSnapshot(station: snapshot,
            services: serviceKey.map { ["service-test": $0] } ?? [:], memberIDs: memberIDs)
    }

    private var reports: [String: [String]] = [:]
    private(set) var reads: [String] = []
    var discardOnRead = false
    func discardReports() { discardOnRead = true }

    func submitVerifierChallenge(genesisHash: String, challengeJSON: String, expected: LogHead) throws -> RemoteVerifierReportMailbox {
        XCTAssertNil(reports[challengeJSON], "Approval must not reissue a nonce after confirmation")
        reports[challengeJSON] = []
        return RemoteVerifierReportMailbox(challengeJSON: challengeJSON, reports: [])
    }
    func verifierReports(genesisHash: String, challengeJSON: String, expected: LogHead) throws -> RemoteVerifierReportMailbox {
        reads.append(challengeJSON)
        return RemoteVerifierReportMailbox(challengeJSON: challengeJSON,
            reports: discardOnRead ? [] : try XCTUnwrap(reports[challengeJSON]))
    }
    func verifierChallenges(genesisHash: String, signer: String, slot: String, expected: LogHead) throws -> [String] {
        try reports.keys.filter {
            let challenge = try parseVerifierReportChallenge(challengeJson: $0)
            return challenge.signer == signer && challenge.slot == slot
        }
    }
    func publishVerifierReport(genesisHash: String, challengeJSON: String, expected: LogHead, reportJSON: String) throws -> RemoteVerifierReportMailbox {
        XCTAssertNotNil(reports[challengeJSON])
        reports[challengeJSON] = [reportJSON]
        return RemoteVerifierReportMailbox(challengeJSON: challengeJSON, reports: [reportJSON])
    }
}

private final class RecoveryReportHTTPStub: URLProtocol {
    static let lock = NSLock()
    static var response: ((URLRequest, Data) throws -> Data)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            var bytes = request.httpBody ?? Data()
            if bytes.isEmpty, let stream = request.httpBodyStream {
                stream.open(); defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 4096)
                while true {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    guard count >= 0 else { throw URLError(.cannotDecodeContentData) }
                    if count == 0 { break }
                    bytes.append(contentsOf: buffer.prefix(count))
                }
            }
            let reply = try Self.lock.withLock { try XCTUnwrap(Self.response)(request, bytes) }
            let http = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: reply)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }

    override func stopLoading() {}
}

@MainActor
private final class RecoveryMemoryCheckpoint: AstationRecoveryCheckpointStorage {
    var bytes: Data?
    var failAfterWrite = false
    var failAtEntryCount: Int?
    var failOnRemoval = false
    var failOnControlSignature = false
    var failOnVerifierRoster = false
    var failOnProcessRoster = false
    var writes = 0
    var readFailure = false
    func read() throws -> Data? {
        if readFailure { throw RemoteRecoveryStoreError.keychain(errSecInteractionNotAllowed) }
        return bytes
    }
    func write(_ data: Data) throws {
        writes += 1
        bytes = data
        if failOnProcessRoster,
           let saved = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           saved["processRosters"] != nil {
            failOnProcessRoster = false
            throw RemoteRecoveryError.storageUncertain
        }
        if failOnVerifierRoster,
           let saved = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           (saved["verifierRosters"] as? [String: Any])?.isEmpty == false {
            failOnVerifierRoster = false
            throw RemoteRecoveryError.storageUncertain
        }
        if failOnControlSignature,
           let saved = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let controls = saved["controlPublications"] as? [String: Data],
           try controls.values.contains(where: { bytes in
               let journal = try PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any]
               return (journal?["operations"] as? [[String: Any]])?.contains(where: { $0["recordJSON"] != nil }) == true
           }) {
            failOnControlSignature = false
            throw RemoteRecoveryError.storageUncertain
        }
        if failOnRemoval, let saved = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           saved["serviceRemoval"] != nil {
            failOnRemoval = false
            throw RemoteRecoveryError.storageUncertain
        }
        if let count = failAtEntryCount,
           let saved = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           (saved["entries"] as? [String])?.count == count {
            failAtEntryCount = nil
            throw RemoteRecoveryError.storageUncertain
        }
        if failAfterWrite { failAfterWrite = false; throw RemoteRecoveryError.storageUncertain }
    }
}

private final class RecoveryMemoryKeys: AstationRecoveryDataKeys {
    var keys: [AccountDataKey] = []
    var installs = 0
    var failNextInstall = false
    var didInstall: (() -> Void)?
    func recoveryKeys(dataAccount: String) throws -> [AccountDataKey] { keys }
    /// Its kid is the first 4 bytes of its SHA-256, as a promoted phone checks.
    static let generated: AccountDataKey = {
        let key = Data(repeating: 0x19, count: 32)
        return AccountDataKey(kid: SHA256.hash(data: key).prefix(4).map { String(format: "%02x", $0) }.joined(), key: key)
    }()
    /// Keys `generate` returns first, in order, before `generated`.
    var nextGenerated: [AccountDataKey] = []
    func generate() throws -> AccountDataKey { nextGenerated.isEmpty ? Self.generated : nextGenerated.removeFirst() }
    func install(_ value: AccountDataKey, dataAccount: String) throws {
        if failNextInstall { failNextInstall = false; throw RemoteRecoveryError.storageUncertain }
        keys = [value] + keys.filter { $0.kid != value.kid }
        installs += 1
        didInstall?()
    }
    func installRecovered(_ values: [AccountDataKey], dataAccount: String) throws { keys = values; installs += 1 }
    func replaceAll(_ values: [AccountDataKey], dataAccount: String) throws {
        if failNextInstall { failNextInstall = false; throw RemoteRecoveryError.storageUncertain }
        keys = values
        installs += 1
        didInstall?()
    }
}

private actor RecoveryMemoryRelay: RemoteHostMessagingStation, RemoteDeviceEnrollmentTransport, RemoteControlFeedTransport, RemoteControlStatusTransport, RemoteControlRecoveryOriginalsTransport, RemoteControlRecoveryRetentionTransport, RemoteStationVerifierTransport {
    nonisolated let controlStationOrigin: String
    private var messagingEnrollment = false
    func setMessagingEnrollment(_ enabled: Bool) { messagingEnrollment = enabled }
    func offersHostMessagingEnrollment() -> Bool { messagingEnrollment }
    private var binding: RemoteStationListBinding?
    private(set) var bindingReads: [String] = []
    func setListBinding(_ value: RemoteStationListBinding?) { binding = value }
    func listBinding(genesisHash: String) throws -> RemoteStationListBinding {
        bindingReads.append(genesisHash)
        guard let binding else { throw RemoteRecoveryTransportError.unavailable }
        return binding
    }
    init(stationOrigin: String = "https://configured.example", controlFeedID: String = UUID().uuidString.lowercased()) {
        controlStationOrigin = stationOrigin
        self.controlFeedID = controlFeedID
    }
    var log: MembershipLog?
    var account = "account-a"
    var appends: [AppendRequest] = []
    var uploads: [String] = []
    var envelopes: [UInt64: String] = [:]
    var backupReads = 0
    var loseAppendReply = false
    var refuseNextAppend = false
    var followNextAppend: String?
    var loseAppendNumbers: Set<Int> = []
    var loseUploadReply = false
    var nextUploadOccupied: UInt64?
    var hostOnline = false
    var nextEntries: [String]?
    var entriesUnavailable = false
    var beforeEntriesReply: (@Sendable () async -> Void)?
    var ignoreAppends = false
    var nextAppendLog: MembershipLog?
    var laterAppendLogs: [MembershipLog] = []
    var pageSize = 64
    let hostKey = Curve25519.Signing.PrivateKey()
    var deviceMailboxes: [String: RemoteDeviceEnrollmentMailbox] = [:]
    var loseDeviceResponseReply = false
    let controlFeedID: String
    var controlRecords: [String] = []
    var controlAttempts = 0
    var loseControlReply = false
    var outageAfterControlReply = false
    var controlTime: UInt64 = 1
    var controlStatusWaiter: CheckedContinuation<Void, Never>?
    var holdControlStatus = false
    var statusReads: [[String]] = []
    private var controlApplication: RemoteControlApplicationState? = .awaitingApplication
    func setControlApplication(_ state: RemoteControlApplicationState?) { controlApplication = state }
    var syncReads: [UInt64] = []
    var holdControlSync = false
    var controlSyncWaiter: CheckedContinuation<Void, Never>?
    var wrongSyncCorrelation = false
    var verifierGeneration: UInt64 = 1
    var verifierReplicas = ["a", "b"]
    var preparedRecovery: RemoteControlRecoveryPreparation?
    var recoveryReviewWaiter: CheckedContinuation<Void, Never>?
    var holdRecoveryReview = false
    var recoveryCopies: [String] = []
    var loseRecoveryCopyReply = false
    var holdRecoveryCopy = false
    var recoveryCopyWaiter: CheckedContinuation<Void, Never>?

    func sentRecoveryCopies() -> [String] { recoveryCopies }
    func loseNextRecoveryCopyReply() { loseRecoveryCopyReply = true }
    func holdNextRecoveryCopy() { holdRecoveryCopy = true }
    func recoveryCopyIsWaiting() -> Bool { recoveryCopyWaiter != nil }
    func releaseRecoveryCopy() { holdRecoveryCopy = false; recoveryCopyWaiter?.resume(); recoveryCopyWaiter = nil }
    func retainControlRecoveryCopies(context: RemoteControlRecoveryContext, copiesJSON: String) async throws -> RemoteControlRecoveryRetention {
        XCTAssertEqual(context, preparedRecovery?.context)
        let ids = try RemoteControlRecoveryRetention.requestIDs(context: context, json: copiesJSON)
        recoveryCopies.append(copiesJSON)
        if holdRecoveryCopy { await withCheckedContinuation { recoveryCopyWaiter = $0 } }
        if loseRecoveryCopyReply { loseRecoveryCopyReply = false; throw RemoteRecoveryTransportError.unavailable }
        return RemoteControlRecoveryRetention(recordIDs: ids, reconstructionHash: String(repeating: "e", count: 64))
    }

    var recoveryOriginals: [String] = []
    func setRecoveryOriginals(_ records: [String]) { recoveryOriginals = records }
    func controlRecoveryOriginals(for review: RemoteControlRecoveryPreparation) async throws -> [String] {
        guard preparedRecovery == review else { throw RemoteRecoveryTransportError.unavailable }
        return recoveryOriginals
    }
    func setRecoveryReview(_ value: RemoteControlRecoveryPreparation) { preparedRecovery = value }
    func holdNextRecoveryReview() { holdRecoveryReview = true }
    func releaseRecoveryReview() { holdRecoveryReview = false; recoveryReviewWaiter?.resume(); recoveryReviewWaiter = nil }
    func recoveryReviewIsWaiting() -> Bool { recoveryReviewWaiter != nil }
    func controlRecoveryReview(accountID: String, genesisHash: String, expected: LogHead) async throws -> RemoteControlRecoveryPreparation {
        XCTAssertEqual(accountID, account)
        XCTAssertEqual(genesisHash, log?.genesisHash())
        XCTAssertEqual(expected, log?.head())
        if holdRecoveryReview { await withCheckedContinuation { recoveryReviewWaiter = $0 } }
        guard let preparedRecovery else { throw RemoteRecoveryTransportError.unavailable }
        return preparedRecovery
    }

    func setVerifierRoster(generation: UInt64, replicas: [String]) { verifierGeneration = generation; verifierReplicas = replicas }
    private var verifierConnection: UInt64?
    func setVerifierConnection(_ value: UInt64?) { verifierConnection = value }
    func stationVerifiers(genesisHash: String) throws -> RemoteStationVerifierSnapshot {
        let log = try XCTUnwrap(log)
        XCTAssertEqual(genesisHash, log.genesisHash())
        let data = try JSONSerialization.data(withJSONObject: ["origin": controlStationOrigin,
            "roster_generation": verifierGeneration, "account_id": account, "genesis_hash": genesisHash,
            "head": ["seq": log.head().seq, "hash": log.head().hash],
            "replicas": verifierReplicas.map { id -> [String: Any] in
                guard let verifierConnection else { return ["id": id] }
                let inventory = verifierInventory()
                return ["id": id, "connection_generation": verifierConnection, "authorization_ms_left": 30_000,
                        "verifier": ["version": inventory.version, "actions": inventory.actions]]
            }])
        return try RemoteStationVerifierSnapshot.decode(data, origin: controlStationOrigin, genesis: genesisHash,
            startedAt: RemoteVerifierSigningGate.evidenceTimeMilliseconds())
    }

    func holdNextControlSync() { holdControlSync = true }
    func releaseControlSync() { holdControlSync = false; controlSyncWaiter?.resume(); controlSyncWaiter = nil }
    func corruptControlSync(_ value: Bool = true) { wrongSyncCorrelation = value }
    func replaceControlRecords(_ records: [String]) { controlRecords = records }
    func controlSync(genesisHash: String, callJSON: String) async throws -> String {
        guard case .controlSync(let id, let origin, let feed, let after) = try relayDecodeToStation(message: callJSON) else {
            throw RemoteChannelError.invalidInput
        }
        XCTAssertEqual(log?.genesisHash(), genesisHash)
        XCTAssertEqual(feed, controlFeedID)
        syncReads.append(after)
        if holdControlSync { await withCheckedContinuation { controlSyncWaiter = $0 } }
        let records = controlRecords.enumerated().filter { UInt64($0.offset + 1) > after }.prefix(64)
            .map { RelayFeedRecord(feedSeq: UInt64($0.offset + 1), recordJson: $0.element) }
        return try relayControlSyncResult(requestId: wrongSyncCorrelation ? UUID().uuidString.lowercased() : id,
            origin: origin, feedId: controlFeedID, after: after, head: UInt64(controlRecords.count),
            stationTime: AstationRecoveryCoordinator.clock().wallMs, records: records)
    }

    func holdNextControlStatus() { holdControlStatus = true }
    func releaseControlStatus() { holdControlStatus = false; controlStatusWaiter?.resume(); controlStatusWaiter = nil }
    func controlStatus(genesisHash: String, recordIDs: [String], expected: LogHead) async throws -> [String: RemoteControlApplicationState] {
        XCTAssertEqual(log?.genesisHash(), genesisHash)
        XCTAssertEqual(log?.head(), expected)
        statusReads.append(recordIDs)
        if holdControlStatus { await withCheckedContinuation { controlStatusWaiter = $0 } }
        guard let controlApplication else { throw RemoteRecoveryTransportError.invalidResponse }
        return Dictionary(uniqueKeysWithValues: recordIDs.map { ($0, controlApplication) })
    }

    func dropControlReply(disableEntries: Bool = false) { loseControlReply = true; outageAfterControlReply = disableEntries }
    func controls() -> [String] { controlRecords }
    func controlCallCount() -> Int { controlAttempts }
    func controlHeads(genesisHash: String) async throws -> String {
        let log = try XCTUnwrap(log)
        XCTAssertEqual(log.genesisHash(), genesisHash)
        return try relayHeads(feeds: [RelayFeedHead(origin: controlStationOrigin, feedId: controlFeedID,
            head: UInt64(controlRecords.count), stationTime: AstationRecoveryCoordinator.clock().wallMs)], membership: log.head())
    }
    func reserveControlTime(genesisHash: String, principal: String, managerID: String, expected: LogHead) async throws -> UInt64 {
        XCTAssertEqual(log?.head(), expected)
        controlTime = max(controlTime + 1, AstationRecoveryCoordinator.clock().wallMs)
        return controlTime
    }
    @MainActor func publishControl(log: MembershipLog, recordJSON: String) async throws -> Bool {
        guard case .valid = try verifyControlRecord(log: log, recordJson: recordJSON) else { throw RemoteRecoveryTransportError.invalidResponse }
        return try await acceptControl(recordJSON, expected: log.head())
    }
    private func acceptControl(_ record: String, expected: LogHead) throws -> Bool {
        controlAttempts += 1
        XCTAssertEqual(log?.head(), expected)
        let appended = !controlRecords.contains(record)
        if appended { controlRecords.append(record) }
        if loseControlReply {
            loseControlReply = false
            if outageAfterControlReply { entriesUnavailable = true; outageAfterControlReply = false }
            throw RemoteRecoveryTransportError.unavailable
        }
        return appended
    }

    func dropNextDeviceResponseReply() { loseDeviceResponseReply = true }

    func createEnrollment(_ invitation: RemoteDeviceEnrollmentInvitation, now: UInt64) async throws -> RemoteDeviceEnrollmentMailbox {
        if deviceMailboxes[invitation.id] == nil {
            deviceMailboxes[invitation.id] = RemoteDeviceEnrollmentMailbox(expires: invitation.expires, request: nil, response: nil)
        }
        return deviceMailboxes[invitation.id]!
    }
    func readEnrollment(_ invitation: RemoteDeviceEnrollmentInvitation, now: UInt64) async throws -> RemoteDeviceEnrollmentMailbox {
        guard let value = deviceMailboxes[invitation.id] else { throw RemoteDeviceEnrollmentTransportError.notFound }
        return value
    }
    func submitEnrollment(_ request: RemoteDeviceEnrollmentRequest, invitation: RemoteDeviceEnrollmentInvitation, now: UInt64) async throws -> RemoteDeviceEnrollmentMailbox {
        let previous = try await readEnrollment(invitation, now: now)
        guard previous.request == nil || previous.request == request else { throw RemoteDeviceEnrollmentTransportError.conflict }
        let value = RemoteDeviceEnrollmentMailbox(expires: invitation.expires, request: request, response: previous.response)
        deviceMailboxes[invitation.id] = value
        return value
    }
    func publishEnrollment(_ response: RemoteDeviceEnrollmentHandoff, request: RemoteDeviceEnrollmentRequest,
        invitation: RemoteDeviceEnrollmentInvitation, now: UInt64) async throws -> RemoteDeviceEnrollmentMailbox {
        let previous = try await readEnrollment(invitation, now: now)
        guard previous.request == request, previous.response == nil || previous.response == response else {
            throw RemoteDeviceEnrollmentTransportError.conflict
        }
        let value = RemoteDeviceEnrollmentMailbox(expires: invitation.expires, request: request, response: response)
        deviceMailboxes[invitation.id] = value
        if loseDeviceResponseReply { loseDeviceResponseReply = false; throw RemoteRecoveryTransportError.unavailable }
        return value
    }
    func cancelEnrollment(_ invitation: RemoteDeviceEnrollmentInvitation) async throws { deviceMailboxes.removeValue(forKey: invitation.id) }

    func dropNextAppendReply() { loseAppendReply = true }
    /// The request never reaches the list, and no answer comes back.
    func failNextAppend() { refuseNextAppend = true }
    /// Another device's entry lands right after the next stored append.
    func followNextAppend(with entry: String) { followNextAppend = entry }
    func dropAppendReply(number: Int) { loseAppendNumbers.insert(number) }
    func dropNextUploadReply() { loseUploadReply = true }
    /// The next upload answers 409 with this `max_occupied`.
    func occupyNextUpload(_ version: UInt64) { nextUploadOccupied = version }
    func setHostOnline(_ value: Bool) { hostOnline = value }
    func hostPublicKey() -> Data { hostKey.publicKey.rawRepresentation }
    func injectNextEntries(_ entries: [String]) { nextEntries = entries }
    func forgetEnvelopes() { envelopes = [:] }
    func corruptEnvelopes() { envelopes = envelopes.mapValues { _ in "{}" } }
    func setEntriesUnavailable(_ value: Bool) { entriesUnavailable = value }
    func whenEntriesReply(_ action: @escaping @Sendable () async -> Void) { beforeEntriesReply = action }
    func setIgnoreAppends(_ value: Bool) { ignoreAppends = value }
    func setPageSize(_ value: Int) { pageSize = value }
    func replaceLog(_ value: MembershipLog) { log = value.snapshot() }
    func replaceAtNextAppend(_ value: MembershipLog) { nextAppendLog = value.snapshot() }
    /// One log per append, in order: each append races the entries another manager stored first.
    func replaceAtAppends(_ values: [MembershipLog]) { laterAppendLogs = values.map { $0.snapshot() } }

    func entries(genesisHash: String, after: UInt64) async throws -> RemoteRecoveryLogPage {
        if entriesUnavailable { throw RemoteRecoveryTransportError.unavailable }
        guard let log else { throw RemoteRecoveryTransportError.recordNotFound }
        // Reads are untrusted: tests may deliberately return a different root.
        let page = nextEntries ?? Array(log.entriesAfter(seq: after).prefix(pageSize))
        nextEntries = nil
        await beforeEntriesReply?()
        return RemoteRecoveryLogPage(head: log.head(), entries: page, more: after + UInt64(page.count) < log.head().seq)
    }
    func append(genesisHash: String, request: AppendRequest) async throws -> RemoteRecoveryAppendReply {
        appends.append(request)
        if refuseNextAppend { refuseNextAppend = false; throw RemoteRecoveryTransportError.unavailable }
        if let nextAppendLog { log = nextAppendLog; self.nextAppendLog = nil }
        else if !laterAppendLogs.isEmpty { log = laterAppendLogs.removeFirst() }
        if ignoreAppends { return .stored }
        if log == nil {
            log = try MembershipLog.verify(accountId: account, genesisHash: genesisHash, entries: [request.entryJson], now: AstationRecoveryCoordinator.clock())
        } else if log!.head() == request.expected {
            let result = try log!.extend(entries: [request.entryJson], now: AstationRecoveryCoordinator.clock())
            XCTAssertNil(result.stop)
            XCTAssertEqual(result.appended, 1)
        } else {
            let entry = try signedObjectInfo(json: request.entryJson)
            if try !log!.entries().contains(where: { try signedObjectInfo(json: $0).entryHash == entry.entryHash }) {
                return .conflict(RemoteRecoveryLogPage(head: log!.head(),
                    entries: log!.entriesAfter(seq: request.expected.seq), more: false))
            }
        }
        if let follow = followNextAppend {
            followNextAppend = nil
            XCTAssertEqual(try log!.extend(entries: [follow], now: AstationRecoveryCoordinator.clock()).appended, 1)
        }
        if loseAppendNumbers.remove(appends.count) != nil || loseAppendReply {
            loseAppendReply = false
            throw RemoteRecoveryTransportError.unavailable
        }
        return .stored
    }
    func uploadBackup(genesisHash: String, envelopeJSON: String, signedEntryJSON: String) async throws -> UInt64? {
        let info = try parseKBackup(envelopeJson: envelopeJSON)
        XCTAssertEqual(log?.genesisHash(), genesisHash)
        XCTAssertEqual(try signedObjectInfo(json: signedEntryJSON).bodyType, "atem-membership-entry")
        uploads.append(envelopeJSON)
        if let occupied = nextUploadOccupied { nextUploadOccupied = nil; return occupied }
        if let existing = envelopes[info.blobVersion], existing != envelopeJSON { return info.blobVersion }
        envelopes[info.blobVersion] = envelopeJSON
        if loseUploadReply { loseUploadReply = false; throw RemoteRecoveryTransportError.unavailable }
        return nil
    }
    func backup(log: MembershipLog) async throws -> String {
        backupReads += 1
        guard let value = envelopes[try XCTUnwrap(log.kBackup()).blobVersion] else {
            throw RemoteRecoveryTransportError.recordNotFound
        }
        return value
    }
    func hostAccept(genesisHash: String, hostID: String, initFrame: Data) async throws -> Data {
        guard hostOnline, let log else { throw RemoteRecoveryTransportError.unavailable }
        XCTAssertEqual(log.genesisHash(), genesisHash)
        XCTAssertEqual(hostID, "host-a")
        var accept: [String: Any] = ["ch": "atem-ch1", "op": "accept",
            "e": recoveryTestBase64(Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation),
            "n": recoveryTestBase64(Data(repeating: 2, count: 32)),
            "head": ["seq": log.head().seq, "hash": log.head().hash], "sig": recoveryTestBase64(Data(repeating: 0, count: 64))]
        let th2 = try hostAcceptTh2(initJson: String(decoding: initFrame, as: UTF8.self), acceptJson: recoveryTestJSON(accept))
        let raw = Data(stride(from: 0, to: th2.count, by: 2).map { i in
            UInt8(th2.dropFirst(i).prefix(2), radix: 16)!
        })
        accept["sig"] = recoveryTestBase64(try hostKey.signature(for: signingInput(label: .channelHost, payload: raw)))
        return Data(try recoveryTestJSON(accept).utf8)
    }
}

private func recoveryTestBase64(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
}

private func recoveryTestJSON(_ object: Any) throws -> String {
    String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
}

private actor ServiceApprovalPortal: AccountOIDCHTTP {
    var state = "awaiting_approval"
    var scopes = ["agent.prompt", "agent.view"]
    var fingerprint: String?
    var posts = 0
    var loseReply = false
    var expired = false
    var policyExpiry: Date?
    var interruptRunning = false
    var convergeInterrupt = true
    var revokeError: (String, Int)?
    var beforeRevokeReply: (@Sendable () async -> Void)?
    func revoke(expired: Bool = false, fingerprint: String? = nil) {
        state = "revoking"; self.expired = expired
        if let fingerprint { self.fingerprint = fingerprint }
    }
    func setState(_ value: String) { state = value }
    func renew(key: String, expiry: Date) { state = "ready"; fingerprint = key; policyExpiry = expiry }
    func setScopes(_ value: [String]) { scopes = value }
    func dropNextReply() { loseReply = true }
    func keepEarlierInterruptChoice() { convergeInterrupt = false }
    func refuseRevoke(_ code: String, status: Int = 409) { revokeError = (code, status) }
    func whenRevokeReplies(_ action: @escaping @Sendable () async -> Void) { beforeRevokeReply = action }
    func count() -> Int { posts }
    func send(_ request: URLRequest) async throws -> (Data, Int) {
        if request.httpMethod == "POST" {
            posts += 1
            if request.url?.path.hasSuffix("/revoke") == true {
                if let (code, status) = revokeError {
                    await beforeRevokeReply?()
                    return (try JSONSerialization.data(withJSONObject: ["error": "Interruption refused.", "code": code]), status)
                }
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
                let choice = try XCTUnwrap(body["interruptRunning"] as? Bool)
                if !["revoking", "revoked"].contains(state) {
                    interruptRunning = choice
                    state = "revoking"
                } else if convergeInterrupt {
                    interruptRunning = interruptRunning || choice
                }
            } else {
                fingerprint = (try JSONSerialization.jsonObject(with: request.httpBody!) as? [String: String])?["r9Svc"]
                state = "provisioning"
            }
            if loseReply { loseReply = false; throw AccountLoginError.unavailable }
        }
        var record: [String: Any] = ["id": "i-01234567890123456789012345", "name": "Test bot", "stationOrigin": "https://configured.example",
            "state": state, "scopes": scopes, "expiresAt": ISO8601DateFormatter().string(from: policyExpiry ?? Date().addingTimeInterval(expired ? -3600 : 3600)), "role": "owner"]
        if let fingerprint { record["r9Svc"] = fingerprint }
        if ["revoking", "revoked"].contains(state) { record["interruptRunning"] = interruptRunning }
        return (try JSONSerialization.data(withJSONObject: request.httpMethod == "POST" ? record : ["stale": false, "integrations": [record]]), 200)
    }
}

@MainActor
private final class RecoveryCopyAuthority: RemoteControlRecoveryAuthorizing {
    var context: RemoteControlRecoveryContext?
    var original: String?
    var complete = true
    var reservations = 0
    var reservedTime: UInt64?
    var afterReserve: (() async throws -> Void)?
    func reserve(originalRecordJSON: String, context: RemoteControlRecoveryContext,
        managerID: String, log: MembershipLog) async throws -> UInt64 {
        guard complete, context == self.context, originalRecordJSON == original,
              log.head() == context.membershipHead else { throw RemoteRecoveryError.requiresReview }
        reservations += 1
        let time = try parseControlRecord(recordJson: originalRecordJSON).issuedAt + 1000
        reservedTime = time
        try await afterReserve?()
        return time
    }
    func authorize(_ review: RemoteControlRecoveryReview, log: MembershipLog) throws {
        guard complete, review.context == context, review.originalRecordJSON == original,
              log.head() == review.context.membershipHead, review.body.issuedAt == reservedTime else {
            throw RemoteRecoveryError.requiresReview
        }
    }
}

@MainActor
private final class RecoveryCopySavePanel: NSSavePanel {
    var destination: URL?
    var reply: ((NSApplication.ModalResponse) -> Void)?
    var cancellations = 0
    override var url: URL? { destination }
    override func beginSheetModal(for window: NSWindow,
        completionHandler handler: @escaping (NSApplication.ModalResponse) -> Void) { reply = handler }
    override func cancel(_ sender: Any?) { cancellations += 1; reply?(.cancel) }
}

@MainActor
private final class RecoveryCoordinatorHarness {
    let store = RecoveryMemoryCheckpoint()
    let keys = RecoveryMemoryKeys()
    let relay = RecoveryMemoryRelay()
    var authorBytes: [String: Data] = [:]
    var verifierHistoryBytes: [String: Data] = [:]
    var protectedJournal: ((MembershipLog, String) throws -> RemoteControlSigningJournal)?
    let identityStorage = TestAtemStorage()
    let identityCryptography = TestAtemCryptography()
    lazy var identity = AtemE2EIdentity(storage: identityStorage, crypto: identityCryptography)
    var ownerRequests: [SignRequest] = []
    var savedKits: [String] = []
    var allowNewDataKey = true
    var approve = true
    var save = true
    var ownerConfirmation: ((SignRequest) async throws -> Bool)?
    var serviceOwnerConfirmation: ((RemoteServiceApproval, SignRequest) async -> Bool)?

    func coordinator(relayURL: String = "https://configured.example", transport: RemoteRecoveryTransport? = nil,
        checkpointStore: AstationRecoveryCheckpointStorage? = nil, enrollmentTestStation: String? = nil,
        hostSenderTestAccount: String? = nil,
        authorizeDelegatedControl: ((MembershipLog) throws -> Void)? = nil,
        controlRecoveryAuthority: RemoteControlRecoveryAuthorizing? = nil,
        authorizeNewMembership: ((SignRequest, MembershipLog) throws -> Void)? = nil,
        additionalControlStations: ((MembershipLog) throws -> [String: RemoteControlStationTransport])? = nil,
        retainedControlTransport: ((String) throws -> RemoteControlStationTransport)? = nil,
        confirmVerifierRoster: ((AstationRecoveryCoordinator.VerifierRosterReview) async -> Bool)? = nil,
        confirmProcessRoster: (() async -> Bool)? = nil,
        verifierTime: @escaping () -> UInt64 = { RemoteVerifierSigningGate.evidenceTimeMilliseconds() },
        now: @escaping () -> HostClock = { AstationRecoveryCoordinator.clock() }) throws -> AstationRecoveryCoordinator {
        try AstationRecoveryCoordinator(accountID: "account-a", managerID: "manager-a", identity: identity,
            relayURL: relayURL, store: checkpointStore ?? store, transport: transport ?? relay, dataKeys: keys,
            allowNewDataKey: { [unowned self] in self.allowNewDataKey }, confirmOwner: { [unowned self] request in
                ownerRequests.append(request)
                if let ownerConfirmation {
                    do { return try await ownerConfirmation(request) }
                    catch { XCTFail("owner-confirmation test hook failed: \(error)"); return false }
                }
                return approve
            }, confirmReplacement: { _ in true }, saveKit: { [unowned self] kit in
                savedKits.append(kit)
                return save
            }, confirmServiceOwner: serviceOwnerConfirmation, authorizeDelegatedControl: authorizeDelegatedControl,
            controlRecoveryAuthority: controlRecoveryAuthority, controlSigningJournal: { [unowned self] log, member in
                if let protectedJournal { return try protectedJournal(log, member) }
                return try RemoteControlSigningJournal(log: log, memberID: member, read: { self.authorBytes[member] },
                    persist: { self.authorBytes[member] = $0 })
            },
            authorizeNewMembership: authorizeNewMembership, enrollmentTestStation: enrollmentTestStation, hostSenderTestAccount: hostSenderTestAccount,
            additionalControlStations: additionalControlStations,
            retainedControlTransport: retainedControlTransport,
            confirmVerifierRoster: confirmVerifierRoster, confirmProcessRoster: confirmProcessRoster,
            verifierHistory: { [unowned self] log, origin, creating in
                try RemoteMemberVerifierJournal(log: log, origin: origin, creating: creating,
                    read: { self.verifierHistoryBytes[origin] }, persist: { self.verifierHistoryBytes[origin] = $0 })
            }, verifierTime: verifierTime, now: now)
    }
}

@MainActor
final class AstationRecoveryCoordinatorTests: XCTestCase {
    func testStationTransferUsesTheExistingMacManagerKeyToSignAFreshChallenge() async throws {
        let h = RecoveryCoordinatorHarness()
        var callsAtConfirmation: Int?
        try await verifyStationTransfer(h) { _ in
            callsAtConfirmation = h.identityCryptography.signingCalls
            return true
        }
        XCTAssertEqual(h.identityCryptography.signingCalls, try XCTUnwrap(callsAtConfirmation) + 1)
    }

    func testProvisionedStationTransferWithDeviceOwnerAuthentication() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["ASTATION_REQUIRE_KEYCHAIN_TESTS"] == "1",
              environment["ASTATION_TEST_OWNER_PRESENCE"] == "1" else {
            throw XCTSkip("Run the provisioned test with ASTATION_TEST_OWNER_PRESENCE=1 and the owner present.")
        }
        let account = "station-transfer-test-" + UUID().uuidString
        let storage = AtemIdentityKeychainStorage(astationId: account)
        defer {
            let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "build.agora.astation.atem-e2e-v1", kSecAttrAccount as String: account,
                kSecUseDataProtectionKeychain as String: true]
            let status = SecItemDelete(query as CFDictionary)
            XCTAssertTrue(status == errSecSuccess || status == errSecItemNotFound)
        }
        let h = RecoveryCoordinatorHarness()
        h.identity = AtemE2EIdentity(storage: storage)
        try await verifyStationTransfer(h) { review in
            // The proof must use the same protected manager identity after a reload.
            h.identity = AtemE2EIdentity(storage: storage)
            return await withCheckedContinuation { continuation in
                DeviceOwnerAuth.authenticate(reason: "Local Astation test with a disposable account. " + review.confirmation) {
                    continuation.resume(returning: $0)
                }
            }
        }
    }

    private func verifyStationTransfer(_ h: RecoveryCoordinatorHarness,
        confirm: (RemoteStationBindingApproval.Review) async -> Bool) async throws {
        let origin = "https://station-dev.agora.build"
        let coordinator = try h.coordinator(relayURL: origin)
        _ = try await coordinator.setup()
        let saved = await h.relay.log
        let log = try XCTUnwrap(saved).snapshot()
        let now = AstationRecoveryCoordinator.clock().wallMs
        let claims = AuthClaims(issuer: "https://auth.dev.agora.build", subject: "ab00000000000000000000000001",
            authTime: now / 1000)
        let previous = ExpectedBinding.bound(bindingId: "binding-one", version: 4, owner: "ab00000000000000000000000002")
        let challenge = try stationBindingChallenge(action: .transfer, origin: origin, claims: claims,
            accountId: log.accountId(), genesisHash: log.genesisHash(), head: log.head(), signer: "member:manager-a",
            expectedBinding: previous, issuedAt: now, expiresAt: now + 30_000)
        RecoveryReportHTTPStub.lock.withLock { RecoveryReportHTTPStub.response = { _, _ in Data(challenge.utf8) } }
        defer { RecoveryReportHTTPStub.lock.withLock { RecoveryReportHTTPStub.response = nil } }
        let network = URLSessionConfiguration.ephemeral
        network.protocolClasses = [RecoveryReportHTTPStub.self]
        let approvals = try RemoteStationBindingApproval(origin: origin, http: AccountURLSessionHTTP(configuration: network))
        let configuration = try AccountOIDCConfiguration(issuer: claims.issuer, clientID: "astation",
            resource: origin, requiredScope: "astation.remote")
        let session = AccountLoginSession(configuration: configuration, subject: claims.subject,
            accessToken: "fixture-token", refreshToken: "", expiresAt: Date().addingTimeInterval(60),
            authenticatedAt: Int64(claims.authTime))
        let proof = try await approvals.prove(action: .transfer, previous: previous, session: session,
            managerID: "manager-a", membership: { log }, now: { AstationRecoveryCoordinator.clock().wallMs },
            current: { true }, confirm: { review in
                XCTAssertEqual(review.subject, session.subject)
                XCTAssertEqual(review.previous, previous)
                return await confirm(review)
            }, sign: { try h.identity.signStationBinding($0, expectedKey: $1) })
        let checked = try verifyStationBinding(log: log, proofJson: proof, expectedChallengeJson: challenge,
            nowMs: AstationRecoveryCoordinator.clock().wallMs)
        XCTAssertTrue(checked.atHead)
        XCTAssertEqual(checked.expectedBinding, previous)
        XCTAssertEqual(checked.signer, "member:manager-a")
    }

    func testVerifierRosterAcceptanceIsProtectedDurableAndGrantsNoLiveSigningEvidence() async throws {
        let h = RecoveryCoordinatorHarness()
        var confirmations = 0
        let coordinator = try h.coordinator(confirmVerifierRoster: { _ in confirmations += 1; return true })
        _ = try await coordinator.setup()
        let before = h.ownerRequests.count
        let review = try await coordinator.prepareStationVerifierRoster(current: { true })
        XCTAssertNil(try coordinator.acceptedStationVerifierRoster())
        XCTAssertEqual(review.candidate.replicas, ["a", "b"])
        XCTAssertTrue(HostSenderAccessWindowController.serverReviewText(review).contains("https://configured.example"))
        try await coordinator.acceptStationVerifierRoster(review, current: { true })
        XCTAssertEqual(confirmations, 1)
        XCTAssertEqual(try coordinator.acceptedStationVerifierRoster(), review.candidate)
        XCTAssertEqual(h.ownerRequests.count, before, "Roster acceptance must not repurpose a membership signing request")
        XCTAssertFalse(coordinator.hostSenderControlsAvailable)
        let restarted = try h.coordinator()
        XCTAssertEqual(try restarted.acceptedStationVerifierRoster(), review.candidate)
        XCTAssertFalse(restarted.hostSenderControlsAvailable)
    }

    func testVerifierRosterDenyAndAccountChangeNeverSaveAcceptance() async throws {
        for fault in ["deny", "account"] {
            let h = RecoveryCoordinatorHarness()
            var active = true
            let coordinator = try h.coordinator(confirmVerifierRoster: { _ in
                if fault == "account" { active = false }
                return fault != "deny"
            })
            _ = try await coordinator.setup()
            let review = try await coordinator.prepareStationVerifierRoster(current: { active })
            do { try await coordinator.acceptStationVerifierRoster(review, current: { active }); XCTFail("accepted \(fault)") }
            catch { }
            XCTAssertNil(try coordinator.acceptedStationVerifierRoster())
        }
    }

    func testProcessReviewPersistsAllSlotsAndCanBeRevisedAtANewerHead() async throws {
        let h = RecoveryCoordinatorHarness(), process = verifierReportProcess()
        let member = "manager-a", active = { true }
        let coordinator = try h.coordinator(confirmProcessRoster: { true })
        _ = try await coordinator.setup()
        XCTAssertEqual(try coordinator.memberProcessReviews(), [.init(member: member, status: .needsReview)])
        let review = try await coordinator.prepareProcessReview(member: member, current: active)
        let lines = ["desktop " + process, "offline AQEBAQEBAQEBAQEBAQEBAQ"]
        try await coordinator.acceptProcessReview(review, lines: lines, current: active)
        let restarted = try h.coordinator(confirmProcessRoster: { true })
        let log = try await restarted.hostSenderMembership()
        XCTAssertEqual(try restarted.reviewedProcessSlots(member: member, log: log).map(\.slot), ["desktop", "offline"])
        XCTAssertEqual(try restarted.memberProcessReviews(), [.init(member: member, status: .reviewed(slots: 2))])
        XCTAssertFalse(restarted.hostSenderControlsAvailable)
        do { try await coordinator.acceptProcessReview(review, lines: lines, current: active); XCTFail("replayed review") } catch {}
        let foreign = try h.coordinator(relayURL: "https://another.example")
        XCTAssertThrowsError(try foreign.reviewedProcessSlots(member: member, log: log))
        XCTAssertEqual(try foreign.memberProcessReviews(), [.init(member: member, status: .needsReview)])
        _ = try await addSecondManager(harness: h)
        let changed = try await restarted.hostSenderMembership()
        XCTAssertEqual(try restarted.memberProcessReviews(), [.init(member: member, status: .reviewed(slots: 2)),
            .init(member: "manager-b", status: .needsReview)])
        XCTAssertEqual(try restarted.reviewedProcessSlots(member: member, log: changed).map(\.slot), ["desktop", "offline"])
        XCTAssertThrowsError(try restarted.reviewedProcessSlots(member: member, log: log), "only the committed list")
        let next = try await restarted.prepareProcessReview(member: member, current: active)
        XCTAssertEqual(next.previous?.lines, lines, "Keep offline slots visible while re-reviewing the newer head")
        try await restarted.acceptProcessReview(next, lines: [lines[0]], current: active)
        XCTAssertEqual(try restarted.reviewedProcessSlots(member: member, log: changed).count, 1)
    }

    /// Rewrites the saved roster of `member` at the configured Station, as an older build or a damaged store left it.
    private func editSavedRoster(_ h: RecoveryCoordinatorHarness, member: String,
                                 _ edit: (inout [String: Any], inout [String: Any]) throws -> Void) throws {
        var saved = try checkpoint(h.store)
        var rosters = try XCTUnwrap(saved["processRosters"] as? [String: [String: [String: Any]]])
        var roster = try XCTUnwrap(rosters["https://configured.example"]?[member])
        try edit(&saved, &roster)
        rosters["https://configured.example"]?[member] = roster
        saved["processRosters"] = rosters
        h.store.bytes = try PropertyListSerialization.data(fromPropertyList: saved, format: .binary, options: 0)
    }

    private func reviewProcesses(_ coordinator: AstationRecoveryCoordinator, member: String, lines: [String]) async throws {
        let review = try await coordinator.prepareProcessReview(member: member, current: { true })
        try await coordinator.acceptProcessReview(review, lines: lines, current: { true })
    }

    func testAnUntouchedMemberKeepsItsReviewAcrossUnrelatedListChanges() async throws {
        let h = RecoveryCoordinatorHarness()
        let coordinator = try h.coordinator(confirmProcessRoster: { true })
        _ = try await coordinator.setup()
        try await reviewProcesses(coordinator, member: "manager-a", lines: ["truck " + verifierReportProcess()])
        let reviewedAt = try await coordinator.hostSenderMembership().head()
        XCTAssertEqual(try checkpoint(h.store)["version"] as? Int, 16, "older readers must refuse a roster digest")
        // Another member arrives and leaves, and a host is added: none of it is manager-a's entry.
        _ = try await addNativeMember("phone-c", roles: ["view"], harness: h)
        try await append(["action": "remove", "device_id": "phone-c"], harness: h)
        let (commit, reveal, keys) = try await hostAttempt(coordinator, generation: 1, hostID: "host-b")
        let draft = try await coordinator.prepareHost(commit: commit, reveal: reveal, keys: keys)
        _ = try await coordinator.commitHost(request: draft, confirmedAt: AstationRecoveryCoordinator.clock().monoMs, current: { true })
        let restarted = try h.coordinator(confirmProcessRoster: { true })
        let log = try await restarted.hostSenderMembership()
        XCTAssertGreaterThan(log.head().seq, reviewedAt.seq + 2)
        XCTAssertEqual(try restarted.memberProcessReviews(), [.init(member: "manager-a", status: .reviewed(slots: 1))])
        XCTAssertEqual(try restarted.reviewedProcessSlots(member: "manager-a", log: log).map(\.slot), ["truck"])
        XCTAssertEqual(restarted.localVerifierOrigins, [restarted.relayURL])
    }

    func testAChangeToAMembersRolesOrKeysNeedsAReview() async throws {
        let h = RecoveryCoordinatorHarness()
        let coordinator = try h.coordinator(confirmProcessRoster: { true })
        _ = try await coordinator.setup()
        _ = try await addSecondManager(harness: h)
        try await reviewProcesses(coordinator, member: "manager-a", lines: ["truck " + verifierReportProcess()])
        try await reviewProcesses(coordinator, member: "manager-b", lines: ["phone AQEBAQEBAQEBAQEBAQEBAQ"])
        try await append(["action": "set_roles", "device_id": "manager-b", "roles": ["control", "view"]], harness: h)
        let log = try await coordinator.hostSenderMembership()
        XCTAssertEqual(try coordinator.memberProcessReviews(), [.init(member: "manager-a", status: .reviewed(slots: 1)),
            .init(member: "manager-b", status: .previousRevision)])
        XCTAssertThrowsError(try coordinator.reviewedProcessSlots(member: "manager-b", log: log)) {
            XCTAssertEqual($0 as? RemoteRecoveryError, .requiresReview)
        }

        // Keys can't change under a device ID through the list, so model a review taken while manager-a had other keys.
        var member = try XCTUnwrap(log.member(deviceId: "manager-a"))
        let digest = try XCTUnwrap(AstationProcessRoster.memberDigest(member))
        let changes: [(inout MemberInfo) -> Void] = [
            { $0.authKey = PublicKeyData(alg: .p256, raw: Data(repeating: 7, count: 65)) },
            { $0.encKey = PublicKeyData(alg: .x25519, raw: Data(repeating: 7, count: 32)) }, { $0.encKey = nil },
            { $0.roles = ["view"] }, { $0.kind = "service" }, { $0.expiresAt = 1 }, { $0.scopeJson = "{}" },
            { $0.pendingEntryHash = String(repeating: "d", count: 64) }, { $0.memberJson += " " }]
        for change in changes {
            var other = member
            change(&other)
            XCTAssertNotEqual(AstationProcessRoster.memberDigest(other), digest)
        }
        member.status = .removed
        XCTAssertNil(AstationProcessRoster.memberDigest(member))
        member.status = .active
        member.authKey = PublicKeyData(alg: .p256, raw: Data(repeating: 7, count: 65))
        let earlierKeys = try XCTUnwrap(AstationProcessRoster.memberDigest(member))
        _ = try await addNativeMember("phone-c", roles: ["view"], harness: h)
        try editSavedRoster(h, member: "manager-a") { _, roster in roster["memberDigest"] = earlierKeys }
        let restarted = try h.coordinator()
        let changed = try await restarted.hostSenderMembership()
        XCTAssertEqual(try restarted.memberProcessReviews().first?.status, .previousRevision)
        XCTAssertThrowsError(try restarted.reviewedProcessSlots(member: "manager-a", log: changed))
        XCTAssertTrue(restarted.localVerifierOrigins.isEmpty)
    }

    /// A roster whose review head isn't on this checkpoint's chain means the checkpoint is damaged, as for a roster
    /// at the current revision with another hash. It never counts, and the review lists refuse it rather than offer a review.
    func testARosterFromAnotherChainIsRejected() async throws {
        let h = RecoveryCoordinatorHarness()
        let coordinator = try h.coordinator(confirmProcessRoster: { true })
        _ = try await coordinator.setup()
        try await reviewProcesses(coordinator, member: "manager-a", lines: ["truck " + verifierReportProcess()])
        _ = try await addNativeMember("phone-c", roles: ["view"], harness: h)
        try editSavedRoster(h, member: "manager-a") { _, roster in roster["headHash"] = String(repeating: "c", count: 64) }
        let restarted = try h.coordinator(confirmProcessRoster: { true })
        let log = try await restarted.hostSenderMembership()
        XCTAssertThrowsError(try restarted.memberProcessReviews()) {
            XCTAssertEqual($0 as? RemoteRecoveryError, .invalidCheckpoint)
        }
        XCTAssertThrowsError(try restarted.reviewedProcessSlots(member: "manager-a", log: log)) {
            XCTAssertEqual($0 as? RemoteRecoveryError, .requiresReview)
        }
        XCTAssertTrue(restarted.localVerifierOrigins.isEmpty)
        do { _ = try await restarted.prepareProcessReview(member: "manager-a", current: { true }); XCTFail("reviewed over a foreign roster") }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .invalidCheckpoint) }
    }

    func testARemovedMembersRosterDoesNotCount() async throws {
        let h = RecoveryCoordinatorHarness()
        let coordinator = try h.coordinator(confirmProcessRoster: { true })
        _ = try await coordinator.setup()
        _ = try await addNativeMember("phone-c", roles: ["view"], harness: h)
        try await reviewProcesses(coordinator, member: "phone-c", lines: ["phone AQEBAQEBAQEBAQEBAQEBAQ"])
        try await append(["action": "remove", "device_id": "phone-c"], harness: h)
        let log = try await coordinator.hostSenderMembership()
        XCTAssertEqual(try coordinator.memberProcessReviews(), [.init(member: "manager-a", status: .needsReview)])
        XCTAssertThrowsError(try coordinator.reviewedProcessSlots(member: "phone-c", log: log)) {
            XCTAssertEqual($0 as? RemoteRecoveryError, .requiresReview)
        }
    }

    func testARosterSavedWithoutADigestCountsOnlyAtItsExactHead() async throws {
        let h = RecoveryCoordinatorHarness()
        let coordinator = try h.coordinator(confirmProcessRoster: { true })
        _ = try await coordinator.setup()
        try await reviewProcesses(coordinator, member: "manager-a", lines: ["truck " + verifierReportProcess()])
        let reviewed = try await coordinator.hostSenderMembership()
        try editSavedRoster(h, member: "manager-a") { saved, roster in saved["version"] = 15; roster["memberDigest"] = nil }
        let earlier = try h.coordinator()
        XCTAssertEqual(try earlier.memberProcessReviews(), [.init(member: "manager-a", status: .reviewed(slots: 1))])
        XCTAssertEqual(try earlier.reviewedProcessSlots(member: "manager-a", log: reviewed).count, 1)
        _ = try await addNativeMember("phone-c", roles: ["view"], harness: h)
        let log = try await earlier.hostSenderMembership()
        XCTAssertEqual(try earlier.memberProcessReviews().first, .init(member: "manager-a", status: .previousRevision))
        XCTAssertThrowsError(try earlier.reviewedProcessSlots(member: "manager-a", log: log))
        XCTAssertTrue(earlier.localVerifierOrigins.isEmpty)

        // A digest under an older version is a checkpoint an older reader could have rewritten.
        let digest = try XCTUnwrap(AstationProcessRoster.memberDigest(XCTUnwrap(log.member(deviceId: "manager-a"))))
        try editSavedRoster(h, member: "manager-a") { saved, roster in saved["version"] = 15; roster["memberDigest"] = digest }
        XCTAssertThrowsError(try h.coordinator()) { XCTAssertEqual($0 as? RemoteRecoveryError, .invalidCheckpoint) }
    }

    func testMacCollectsSignedReportsAcrossReviewedSlotsAndRefusesMissingHistory() async throws {
        let h = RecoveryCoordinatorHarness()
        let coordinator = try h.coordinator(confirmVerifierRoster: { _ in true }, confirmProcessRoster: { true })
        _ = try await coordinator.setup()
        _ = try await addSecondManager(harness: h)
        let station = try await coordinator.prepareStationVerifierRoster(current: { true })
        try await coordinator.acceptStationVerifierRoster(station, current: { true })
        let review = try await coordinator.prepareProcessReview(member: coordinator.managerID, current: { true })
        try await coordinator.acceptProcessReview(review, lines: ["offline AQEBAQEBAQEBAQEBAQEBAQ",
            "truck " + verifierReportProcess()], current: { true })
        let peerOrigin = "https://second.example"
        let peer = RecoveryMemoryRelay(stationOrigin: peerOrigin)
        await peer.replaceLog(try await coordinator.hostSenderMembership())
        let peerManager = try h.coordinator(relayURL: peerOrigin, transport: peer,
            confirmVerifierRoster: { _ in true }, confirmProcessRoster: { true })
        let peerServers = try await peerManager.prepareStationVerifierRoster(current: { true })
        try await peerManager.acceptStationVerifierRoster(peerServers, current: { true })
        let peerReview = try await peerManager.prepareProcessReview(member: coordinator.managerID, current: { true })
        try await peerManager.acceptProcessReview(peerReview, lines: ["truck " + verifierReportProcess()], current: { true })
        let restarted = try h.coordinator()
        let log = try await restarted.hostSenderMembership()
        let origin = restarted.relayURL, member = restarted.managerID, identity = h.identity
        let anchor = try RemoteVerifierReportAnchor(log: log)
        let head: [String: Any] = ["seq": log.head().seq, "hash": log.head().hash]
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecoveryReportHTTPStub.self]
        var issued: [String: String] = [:]
        var reads = 0
        var rosterGeneration = 1
        let inventory = verifierInventory()
        RecoveryReportHTTPStub.lock.withLock {
            RecoveryReportHTTPStub.response = { request, data in
                let requestOrigin = "https://" + (try XCTUnwrap(request.url?.host))
                XCTAssertTrue([origin, peerOrigin].contains(requestOrigin))
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + (requestOrigin == origin ? "selected-token" : "peer-token"))
                if request.url?.lastPathComponent == "verifiers" {
                    XCTAssertEqual(request.httpMethod, "GET")
                    let rows: [[String: Any]] = [
                        ["id": "a", "connection_generation": 2, "authorization_ms_left": 30_000,
                         "verifier": ["version": inventory.version, "actions": inventory.actions]],
                        ["id": "b", "connection_generation": 1]]
                    return try JSONSerialization.data(withJSONObject: ["origin": requestOrigin, "account_id": log.accountId(),
                        "genesis_hash": log.genesisHash(), "roster_generation": rosterGeneration, "head": head, "replicas": rows])
                }
                let nonce: String
                if request.httpMethod == "POST" {
                    let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                    XCTAssertEqual(body["expected"] as? NSDictionary, head as NSDictionary)
                    let bytes = try JSONSerialization.data(withJSONObject: XCTUnwrap(body["challenge"]))
                    let json = String(decoding: bytes, as: UTF8.self)
                    nonce = try parseVerifierReportChallenge(challengeJson: json).nonce
                    issued[nonce] = json
                } else {
                    XCTAssertEqual(request.httpMethod, "GET")
                    nonce = try XCTUnwrap(request.url?.lastPathComponent)
                    reads += 1
                }
                let json = try XCTUnwrap(issued[nonce])
                let challenge = try parseVerifierReportChallenge(challengeJson: json)
                var reports: [Any] = []
                XCTAssertEqual(challenge.origin, requestOrigin)
                if request.httpMethod == "GET", challenge.slot == "truck", requestOrigin == origin {
                    let report = try identity.verifierReport(log: log, anchor: anchor, memberID: member,
                        challengeJSON: json, slot: challenge.slot, origin: origin,
                        wallMs: AstationRecoveryCoordinator.clock().wallMs, current: { true })
                    reports.append(try JSONSerialization.jsonObject(with: Data(report.utf8)))
                }
                return try JSONSerialization.data(withJSONObject: ["challenge": JSONSerialization.jsonObject(with: Data(json.utf8)),
                    "expected": head, "reports": reports] as [String: Any])
            }
        }
        defer { RecoveryReportHTTPStub.lock.withLock { RecoveryReportHTTPStub.response = nil } }
        var activeAccount = true
        func check(wait: @escaping @Sendable () async throws -> Void = {}) async throws -> AstationRecoveryCoordinator.ProcessCheck {
            try await restarted.checkMemberProcesses(current: { activeAccount }, transport: { target, active in
                try RemoteRecoveryHTTP(relayURL: target, configuration: config) {
                    guard await active() else { throw AccountLoginError.changed }
                    return target == origin ? "selected-token" : "peer-token"
                }
            }, waitForReport: wait, progress: { _, _, _ in })
        }
        let result = try await check()
        XCTAssertEqual(issued.count, 3)
        XCTAssertEqual(reads, 1 + 2 * AstationRecoveryCoordinator.processReportReads, "only silent slots are read again")
        XCTAssertEqual(result.stations.map(\.origin), [origin, peerOrigin])
        let first = try XCTUnwrap(result.stations.first { $0.origin == origin })
        let second = try XCTUnwrap(result.stations.first { $0.origin == peerOrigin })
        XCTAssertEqual(first.slots, 2)
        XCTAssertEqual(first.unanswered.map(\.slot), ["offline"])
        XCTAssertEqual(first.pendingMembers, ["manager-b"])
        XCTAssertEqual(first.serverCount, 2)
        XCTAssertEqual(first.unconfirmedServers, ["b"])
        XCTAssertEqual(second.slots, 1)
        XCTAssertEqual(second.unanswered.map(\.slot), ["truck"])
        XCTAssertEqual(second.pendingMembers, [])
        XCTAssertEqual(second.serverCount, 2)
        XCTAssertEqual(second.unconfirmedServers, ["b"])
        XCTAssertFalse(restarted.hostSenderControlsAvailable)
        rosterGeneration = 2
        do { _ = try await check(); XCTFail("unreviewed server roster accepted") }
        catch RemoteVerifierGateError.staleMembership {}
        XCTAssertEqual(issued.count, 3, "validate the reviewed server list before creating challenges")
        rosterGeneration = 1
        do {
            _ = try await check { await MainActor.run { activeAccount = false } }
            XCTFail("signed-out check returned a result")
        } catch {}
        XCTAssertEqual(reads, 1 + 2 * AstationRecoveryCoordinator.processReportReads, "a retired inspection cannot read the mailbox")
        activeAccount = true
        let requestsBeforeStorageLoss = issued.count
        h.verifierHistoryBytes.removeValue(forKey: origin)
        do { _ = try await check(); XCTFail("a missing journal was recreated") }
        catch RemoteVerifierGateError.invalidInventory {}
        XCTAssertEqual(issued.count, requestsBeforeStorageLoss)
        XCTAssertNil(h.verifierHistoryBytes[origin])
    }

    func testLiveServerCheckWorksBeforeProcessReviewAndDropsRepliesAfterAccountChange() async throws {
        let h = RecoveryCoordinatorHarness()
        let coordinator = try h.coordinator(confirmVerifierRoster: { _ in true })
        _ = try await coordinator.setup()
        let (commit, reveal, keys) = try await hostAttempt(coordinator, generation: 1)
        let request = try await coordinator.prepareHost(commit: commit, reveal: reveal, keys: keys)
        _ = try await coordinator.commitHost(request: request, confirmedAt: AstationRecoveryCoordinator.clock().monoMs,
            current: { true })
        let roster = try await coordinator.prepareStationVerifierRoster(current: { true })
        try await coordinator.acceptStationVerifierRoster(roster, current: { true })
        let log = try await coordinator.hostSenderMembership()
        let origin = coordinator.relayURL
        let body = try JSONSerialization.data(withJSONObject: ["origin": origin, "account_id": log.accountId(),
            "genesis_hash": log.genesisHash(), "roster_generation": 1, "replicas": [["id": "a"], ["id": "b"]],
            "head": ["seq": log.head().seq, "hash": log.head().hash]])
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecoveryReportHTTPStub.self]
        RecoveryReportHTTPStub.lock.withLock {
            RecoveryReportHTTPStub.response = { request, _ in
                XCTAssertEqual(request.url?.lastPathComponent, "verifiers")
                return body
            }
        }
        defer { RecoveryReportHTTPStub.lock.withLock { RecoveryReportHTTPStub.response = nil } }
        var selected = true
        func check(switchAccount: Bool) async throws -> AstationRecoveryCoordinator.ProcessCheck {
            try await coordinator.checkMemberProcesses(current: { selected }, transport: { target, _ in
                try RemoteRecoveryHTTP(relayURL: target, configuration: config) {
                    if switchAccount { await MainActor.run { selected = false } }
                    return "test-token"
                }
            }, progress: { _, _, _ in })
        }
        let result = try await check(switchAccount: false)
        let station = try XCTUnwrap(result.stations.first)
        XCTAssertEqual(station.unconfirmedServers, ["a", "b"])
        XCTAssertEqual(result.hostCount, 1)
        XCTAssertEqual(result.unconfirmedHosts, ["host-a"])
        XCTAssertEqual(station.pendingMembers, [coordinator.managerID])
        XCTAssertEqual(station.slots, 0)
        XCTAssertTrue(h.verifierHistoryBytes.isEmpty)
        do { _ = try await check(switchAccount: true); XCTFail("accepted a response for the previous account") }
        catch RemoteVerifierGateError.staleConnection {}
    }

    func testReviewedMacAnswersStationInboxAndRetriesOnlyUnconfirmedReports() async throws {
        let h = RecoveryCoordinatorHarness()
        let coordinator = try h.coordinator(confirmProcessRoster: { true })
        _ = try await coordinator.setup()
        let origin = coordinator.relayURL, member = coordinator.managerID
        let log = try await coordinator.hostSenderMembership()
        let review = try await coordinator.prepareProcessReview(member: member, current: { true })
        try await coordinator.acceptProcessReview(review, lines: ["truck " + verifierReportProcess()], current: { true })
        // Model restarting under a new SDK process. The independently saved slot
        // still identifies this installation; the old expected process cannot sign.
        let bytes = try XCTUnwrap(h.store.bytes)
        var checkpoint = try XCTUnwrap(PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any])
        var rosters = try XCTUnwrap(checkpoint["processRosters"] as? [String: [String: [String: Any]]])
        rosters[origin]?[member]?["lines"] = ["truck AQEBAQEBAQEBAQEBAQEBAQ"]
        checkpoint["processRosters"] = rosters
        h.store.bytes = try PropertyListSerialization.data(fromPropertyList: checkpoint, format: .binary, options: 0)
        let localReview = try h.coordinator(relayURL: origin).memberProcessReviews()
        XCTAssertEqual(localReview.first(where: { $0.member == member })?.status, .localProcessChanged)
        let restarted = try h.coordinator(relayURL: "https://elsewhere.example")
        XCTAssertEqual(restarted.localVerifierOrigins, [origin])
        XCTAssertFalse(restarted.delegatedControlsAvailable)

        let wall = AstationRecoveryCoordinator.clock().wallMs
        let challenge = try verifierReportChallenge(signer: "member:" + member, slot: "truck",
            origin: origin, connection: 1, issuedAt: wall, expiresAt: wall + 30_000)
        let challengeObject = try JSONSerialization.jsonObject(with: Data(challenge.utf8))
        let head: [String: Any] = ["seq": log.head().seq, "hash": log.head().hash]
        var reads = 0, posts = 0
        RecoveryReportHTTPStub.lock.withLock {
            RecoveryReportHTTPStub.response = { request, bytes in
                let input = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer verifier-test")
                if request.url?.lastPathComponent == "verifier-requests" {
                    reads += 1
                    XCTAssertEqual(input["signer"] as? String, "member:" + member)
                    XCTAssertEqual(input["slot"] as? String, "truck")
                    XCTAssertEqual(input["expected"] as? NSDictionary, head as NSDictionary)
                    return try JSONSerialization.data(withJSONObject: ["challenges": [challengeObject]])
                }
                posts += 1
                var report = try XCTUnwrap(input["report"] as? [String: Any])
                let json = String(decoding: try JSONSerialization.data(withJSONObject: report), as: UTF8.self)
                let checked = try verifyVerifierReport(log: log, reportJson: json, expectedChallengeJson: challenge, nowMs: wall)
                XCTAssertTrue(checked.atHead)
                XCTAssertEqual(checked.process, verifierReportProcess())
                XCTAssertEqual(checked.inventory, verifierInventory())
                // A real signed body paired with a corrupted signature is not a receipt.
                if posts == 1 { report["sig"] = "AA" }
                return try JSONSerialization.data(withJSONObject: ["challenge": challengeObject, "expected": head,
                    "reports": [report]] as [String: Any])
            }
        }
        defer { RecoveryReportHTTPStub.lock.withLock { RecoveryReportHTTPStub.response = nil } }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecoveryReportHTTPStub.self]
        func poll() async throws {
            try await restarted.answerVerifierChallenges(at: origin, current: { true }) { active in
                try RemoteRecoveryHTTP(relayURL: origin, configuration: config, accessToken: {
                    guard await active() else { throw AccountLoginError.changed }
                    return "verifier-test"
                })
            }
        }
        let prompts = h.ownerRequests.count
        do { try await poll(); XCTFail("missing retained report") } catch RemoteRecoveryTransportError.invalidResponse {}
        try await poll()
        try await poll()
        XCTAssertEqual(reads, 3)
        XCTAssertEqual(posts, 2)
        XCTAssertEqual(h.ownerRequests.count, prompts)
        XCTAssertEqual(h.identityCryptography.noninteractiveSigningCalls, 2)
        let other = try await addSecondManager(harness: h)
        _ = try await restarted.hostSenderMembership()
        XCTAssertEqual(restarted.localVerifierOrigins, [origin], "another member's change keeps this Mac's review")
        try await append(["action": "set_roles", "device_id": member, "roles": ["manage", "view"]],
            harness: h, signer: "manager-b", identity: other)
        _ = try await restarted.hostSenderMembership()
        XCTAssertTrue(restarted.localVerifierOrigins.isEmpty)
        try await restarted.answerVerifierChallenges(at: origin, current: { true }) { _ in
            XCTFail("stale roster started a request"); throw AccountLoginError.changed
        }
    }

    func testMacWithoutManagerRoleAnswersUnderThePlatformSlot() async throws {
        let h = RecoveryCoordinatorHarness()
        let coordinator = try h.coordinator(confirmProcessRoster: { true })
        _ = try await coordinator.setup()
        let origin = coordinator.relayURL, member = coordinator.managerID
        XCTAssertNil(coordinator.platformVerifierLine)
        let other = try await addSecondManager(harness: h)
        try await append(["action": "set_roles", "device_id": member, "roles": ["control", "view"]],
            harness: h, signer: "manager-b", identity: other)
        // The manager-only load still refreshes the list before it refuses.
        do { _ = try await coordinator.hostSenderMembership(); XCTFail("a demoted Mac loaded manager controls") }
        catch RemoteRecoveryError.requiresReview {}
        let stored = await h.relay.log
        let log = try XCTUnwrap(stored)
        XCTAssertEqual(coordinator.platformVerifierLine, "mac " + verifierReportProcess())
        XCTAssertEqual(coordinator.localVerifierOrigins, [origin])

        let wall = AstationRecoveryCoordinator.clock().wallMs
        let challenge = try verifierReportChallenge(signer: "member:" + member, slot: "mac",
            origin: origin, connection: 1, issuedAt: wall, expiresAt: wall + 30_000)
        let challengeObject = try JSONSerialization.jsonObject(with: Data(challenge.utf8))
        let head: [String: Any] = ["seq": log.head().seq, "hash": log.head().hash]
        var reads = 0, posts = 0
        RecoveryReportHTTPStub.lock.withLock {
            RecoveryReportHTTPStub.response = { request, bytes in
                let input = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                if request.url?.lastPathComponent == "verifier-requests" {
                    reads += 1
                    XCTAssertEqual(input["signer"] as? String, "member:" + member)
                    XCTAssertEqual(input["slot"] as? String, "mac")
                    XCTAssertEqual(input["expected"] as? NSDictionary, head as NSDictionary)
                    return try JSONSerialization.data(withJSONObject: ["challenges": [challengeObject]])
                }
                posts += 1
                let report = try XCTUnwrap(input["report"] as? [String: Any])
                let json = String(decoding: try JSONSerialization.data(withJSONObject: report), as: UTF8.self)
                let checked = try verifyVerifierReport(log: log, reportJson: json, expectedChallengeJson: challenge, nowMs: wall)
                XCTAssertTrue(checked.atHead)
                XCTAssertEqual(checked.process, verifierReportProcess())
                return try JSONSerialization.data(withJSONObject: ["challenge": challengeObject, "expected": head,
                    "reports": [report]] as [String: Any])
            }
        }
        defer { RecoveryReportHTTPStub.lock.withLock { RecoveryReportHTTPStub.response = nil } }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecoveryReportHTTPStub.self]
        let prompts = h.ownerRequests.count
        try await coordinator.answerVerifierChallenges(at: origin, current: { true }) { active in
            try RemoteRecoveryHTTP(relayURL: origin, configuration: config, accessToken: {
                guard await active() else { throw AccountLoginError.changed }
                return "verifier-test"
            })
        }
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(posts, 1)
        XCTAssertEqual(h.ownerRequests.count, prompts, "answering never asks the owner")
        XCTAssertEqual(h.identityCryptography.noninteractiveSigningCalls, 1)

        // Restored to manager, it reviews itself again before it answers.
        try await append(["action": "set_roles", "device_id": member, "roles": ["control", "manage", "view"]],
            harness: h, signer: "manager-b", identity: other)
        _ = try await coordinator.hostSenderMembership()
        XCTAssertNil(coordinator.platformVerifierLine)
        XCTAssertTrue(coordinator.localVerifierOrigins.isEmpty)
        try await coordinator.answerVerifierChallenges(at: origin, current: { true }) { _ in
            XCTFail("an unreviewed manager requested a token"); throw AccountLoginError.changed
        }
    }

    func testLocalVerifierNeedsAReviewedSlotAndCurrentContextThroughTokenAcquisition() async throws {
        let h = RecoveryCoordinatorHarness()
        let coordinator = try h.coordinator(confirmProcessRoster: { true })
        _ = try await coordinator.setup()
        XCTAssertTrue(coordinator.localVerifierOrigins.isEmpty)
        try await coordinator.answerVerifierChallenges(at: coordinator.relayURL, current: { true }) { _ in
            XCTFail("unreviewed Mac requested a token"); throw AccountLoginError.changed
        }
        let review = try await coordinator.prepareProcessReview(member: coordinator.managerID, current: { true })
        try await coordinator.acceptProcessReview(review, lines: ["truck " + verifierReportProcess()], current: { true })
        var signedIn = true
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecoveryReportHTTPStub.self]
        RecoveryReportHTTPStub.lock.withLock {
            RecoveryReportHTTPStub.response = { _, _ in XCTFail("signed-out request reached Station"); throw AccountLoginError.changed }
        }
        defer { RecoveryReportHTTPStub.lock.withLock { RecoveryReportHTTPStub.response = nil } }
        do {
            try await coordinator.answerVerifierChallenges(at: coordinator.relayURL, current: { signedIn }) { active in
                try RemoteRecoveryHTTP(relayURL: coordinator.relayURL, configuration: config, accessToken: {
                    await MainActor.run { signedIn = false }
                    guard await active() else { throw AccountLoginError.changed }
                    return "unexpected"
                })
            }
            XCTFail("changed context accepted")
        } catch AccountLoginError.changed {}
        XCTAssertEqual(h.identityCryptography.noninteractiveSigningCalls, 0)
    }

    func testProtectedProcessReviewAcknowledgesOnlyEvidenceShownBeforeConsent() async throws {
        let h = RecoveryCoordinatorHarness()
        var duringConfirmation: () -> Void = {}
        let coordinator = try h.coordinator(confirmProcessRoster: { duringConfirmation(); return true })
        _ = try await coordinator.setup()
        let member = coordinator.managerID, origin = coordinator.relayURL
        let log = try await coordinator.hostSenderMembership()
        let line = "truck " + verifierReportProcess()
        let first = try await coordinator.prepareProcessReview(member: member, current: { true })
        try await coordinator.acceptProcessReview(first, lines: [line], current: { true })

        // A deployed v1 journal retains a block without recording the process IDs.
        func legacyJournal(slots: [String]) throws -> Data {
            try JSONSerialization.data(withJSONObject: [
                "v": 1, "account": log.accountId(), "genesis": log.genesisHash(), "origin": origin,
                "rows": slots.map { ["member": member, "slot": $0, "conflicted": true] }
            ])
        }
        h.verifierHistoryBytes[origin] = try legacyJournal(slots: ["truck"])
        let changed = try await coordinator.prepareProcessReview(member: member, current: { true })
        XCTAssertEqual(changed.incidents["truck"]?.legacy, true)
        let newer = try legacyJournal(slots: ["truck", "other"])
        duringConfirmation = { h.verifierHistoryBytes[origin] = newer }
        do {
            try await coordinator.acceptProcessReview(changed, lines: [line], current: { true })
            XCTFail("A changed incident list requires another protected review")
        } catch {
            XCTAssertEqual(error as? AstationRecoveryCoordinator.ProcessReviewError, .incidentsChanged)
        }
        XCTAssertNil(try coordinator.reviewedProcessSlots(member: member, log: log).first?.reviewedIncident)

        duringConfirmation = {}
        let reviewed = try await coordinator.prepareProcessReview(member: member, current: { true })
        XCTAssertEqual(Set(reviewed.incidents.keys), ["truck", "other"])
        try await coordinator.acceptProcessReview(reviewed, lines: [line], current: { true })
        let restored = try h.coordinator()
        let stored = try restored.reviewedProcessSlots(member: member, log: log)
        XCTAssertEqual(stored.map(\.slot), ["truck"])
        XCTAssertEqual(stored.first?.reviewedIncident, try XCTUnwrap(reviewed.incidents["truck"]?.marker))
        XCTAssertEqual(h.verifierHistoryBytes[origin], newer)
    }

    func testProcessReviewRefusesInvalidRowsBeforeConfirmation() async throws {
        let h = RecoveryCoordinatorHarness(), process = verifierReportProcess()
        let coordinator = try h.coordinator(confirmProcessRoster: { XCTFail("confirmed an invalid candidate"); return true })
        _ = try await coordinator.setup()
        for lines in [[], ["a " + process, "a " + process], ["invalid/slot " + process], ["a malformed"], ["b " + process, "a " + process]] {
            let review = try await coordinator.prepareProcessReview(member: "manager-a", current: { true })
            do { try await coordinator.acceptProcessReview(review, lines: lines, current: { true }); XCTFail("accepted invalid candidate") } catch {}
        }
        let log = try await coordinator.hostSenderMembership()
        XCTAssertThrowsError(try coordinator.reviewedProcessSlots(member: "manager-a", log: log))
    }

    func testRecoveryProcessExportKeepsAnOfflineAndReplacedProcessAcrossRestartAndSavePanel() async throws {
        _ = NSApplication.shared
        let h = RecoveryCoordinatorHarness(), (_, plan) = try await preparedRecoverySource(h)
        let writer = try h.coordinator(confirmProcessRoster: { true })
        let local = verifierReportProcess(), other = "AQEBAQEBAQEBAQEBAQEBAQ", member = "manager-a"
        for lines in [["desktop " + local, "offline " + other], ["desktop " + other]] {
            let review = try await writer.prepareProcessReview(member: member, current: { true })
            try await writer.acceptProcessReview(review, lines: lines, current: { true })
        }
        let origin = plan.context.stationOrigin
        let log = try await writer.hostSenderMembership()
        // The export must include a conflict retained by an older app, even for a removed slot.
        h.verifierHistoryBytes[origin] = try JSONSerialization.data(withJSONObject: [
            "v": 1, "account": log.accountId(), "genesis": log.genesisHash(), "origin": origin,
            "rows": [["member": member, "slot": "offline", "conflicted": true]]
        ])
        let restarted = try h.coordinator(confirmProcessRoster: { true })
        let panel = RecoveryCopySavePanel(), url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        panel.destination = url
        defer { try? FileManager.default.removeItem(at: url) }
        let controller = ControlRecoveryWindowController(stationOrigin: plan.context.stationOrigin, loadAccess: {
            .init(coordinator: restarted, current: { true }, canSign: { true })
        }, makeSavePanel: { panel })
        showRecovery(controller)
        defer { controller.close() }
        let save = try recoveryButton("Save Reviewed Processes...", window: controller.window)
        XCTAssertFalse(save.isEnabled)
        try clickRecovery(recoveryButton("Load Station Review", window: controller.window))
        try await waitForRecoveryUI { save.isEnabled }
        try clickRecovery(save)
        try XCTUnwrap(panel.reply)(.OK)
        try await waitForRecoveryUI { FileManager.default.fileExists(atPath: url.path) }
        let file = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let object = try XCTUnwrap(file["roster"] as? [String: Any])
        XCTAssertEqual(file["manager"] as? String, member)
        let raw = try restarted.exportAuthorRoster(plan, current: { true })
        let input = encodeFields(fields: [Data("astation-recovery-process-export-v1".utf8),
            Data(member.utf8), Data(SHA256.hash(data: Data(raw.utf8)))])
        let encoded = try XCTUnwrap(file["signature"] as? String)
        let signature = try XCTUnwrap(Data(base64Encoded: encoded.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/") + "=="))
        let key = try P256.Signing.PublicKey(x963Representation: XCTUnwrap(log.member(deviceId: member)).authKey.raw)
        XCTAssertTrue(key.isValidSignature(try P256.Signing.ECDSASignature(rawRepresentation: signature), for: input))
        let rows = try XCTUnwrap(object["slots"] as? [[String: Any]])
        XCTAssertEqual(rows.compactMap { $0["slot"] as? String }, ["desktop", "desktop", "offline"])
        XCTAssertEqual(rows.compactMap { $0["process"] as? String }, [other, local, other])
        XCTAssertEqual(rows.compactMap { $0["selected"] as? Bool }, [true, false, false])
        XCTAssertEqual(object["conflicted_slots"] as? [[String: String]], [["member": member, "slot": "offline"]])
        XCTAssertEqual(object["evidence_hash"] as? String, plan.context.evidenceHash)
        XCTAssertEqual(object["reconstruction_hash"] as? String, plan.reconstructionHash)
        XCTAssertFalse(restarted.controlRecoveryAvailable)
        XCTAssertThrowsError(try restarted.exportAuthorRoster(plan, current: { false }))
        let foreign = try h.coordinator(relayURL: "https://another.example")
        XCTAssertThrowsError(try foreign.exportAuthorRoster(plan, current: { true }))
        let pinned = h.verifierHistoryBytes.removeValue(forKey: origin)
        XCTAssertThrowsError(try restarted.exportAuthorRoster(plan, current: { true }))
        XCTAssertNil(h.verifierHistoryBytes[origin])
        h.verifierHistoryBytes[origin] = pinned
        h.store.readFailure = true
        XCTAssertThrowsError(try restarted.exportAuthorRoster(plan, current: { true }))
    }

    func testProcessExportRequiresConfirmationOfTheExactProtectedRoster() async throws {
        let h = RecoveryCoordinatorHarness(), (_, plan) = try await preparedRecoverySource(h)
        var current = true
        var confirm = false
        let coordinator = try h.coordinator(confirmProcessRoster: {
            if confirm { current = false }
            return confirm
        })
        let raw = try coordinator.exportAuthorRoster(plan, current: { current })
        let before = h.identityCryptography.signingCalls
        for approved in [false, true] {
            confirm = approved
            do {
                _ = try await coordinator.signAuthorRoster(plan, reviewed: raw, current: { current })
                XCTFail("signed after cancellation or a changed account")
            } catch {}
        }
        XCTAssertEqual(h.identityCryptography.signingCalls, before)
        current = true
        do {
            _ = try await coordinator.signAuthorRoster(plan, reviewed: raw + " ", current: { true })
            XCTFail("signed a caller-supplied export")
        } catch {}
        XCTAssertEqual(h.identityCryptography.signingCalls, before)
    }

    func testProcessReviewCanRemainOpenUntilOwnerRequestsConfirmation() async throws {
        for headChanged in [false, true] {
            let h = RecoveryCoordinatorHarness()
            var time: UInt64 = 1, confirmations = 0
            let coordinator = try h.coordinator(confirmProcessRoster: { confirmations += 1; return true },
                verifierTime: { time })
            _ = try await coordinator.setup()
            let review = try await coordinator.prepareProcessReview(member: coordinator.managerID, current: { true })
            time += 720_000
            if headChanged { _ = try await addSecondManager(harness: h) }
            let process = verifierReportProcess()
            if headChanged {
                do {
                    try await coordinator.acceptProcessReview(review, lines: ["truck " + process], current: { true })
                    XCTFail("The device list changed while the editor was open")
                } catch { XCTAssertEqual(error as? AstationRecoveryCoordinator.ProcessReviewError, .membershipChanged) }
                XCTAssertEqual(confirmations, 0)
            } else {
                try await coordinator.acceptProcessReview(review, lines: ["truck " + process], current: { true })
                XCTAssertEqual(confirmations, 1)
                let restarted = try h.coordinator()
                let log = try await restarted.hostSenderMembership()
                let slots = try restarted.reviewedProcessSlots(member: coordinator.managerID, log: log)
                XCTAssertEqual(slots.map(\.slot), ["truck"])
                XCTAssertEqual(slots.map(\.process), [process])
            }
        }
    }

    /// Host Sending Access follows the committed list without the lock, and a process review pins to the
    /// list it fetches rather than an older one a window still shows.
    func testCommittedHostSenderListFollowsWhatThisMacCommittedAndPinsProcessReviews() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator(confirmProcessRoster: { true })
        _ = try await coordinator.setup()
        let shown = try await coordinator.hostSenderMembership().head()
        XCTAssertEqual(coordinator.committedHead, shown)
        XCTAssertEqual(try coordinator.committedHostSenderMembership().head(), shown)
        var heads: [LogHead] = []
        coordinator.onMembershipCommit = { heads.append($0) }
        defer { coordinator.onMembershipCommit = nil }
        _ = try await addSecondManager(harness: h)
        XCTAssertEqual(coordinator.committedHead, shown, "Another manager's entry isn't committed here until it is fetched")
        XCTAssertTrue(heads.isEmpty)

        let review = try await coordinator.prepareProcessReview(member: coordinator.managerID, current: { true })
        XCTAssertEqual(review.head.seq, shown.seq + 1)
        XCTAssertEqual(coordinator.committedHead, review.head)
        XCTAssertEqual(heads, [review.head], "The window hears of the new list once the review's fetch commits it")
        let followed = try coordinator.committedHostSenderMembership()
        XCTAssertEqual(followed.head(), review.head)
        XCTAssertNotNil(followed.member(deviceId: "manager-b"))
        try await coordinator.acceptProcessReview(review, lines: ["truck " + verifierReportProcess()], current: { true })
        XCTAssertEqual(try coordinator.reviewedProcessSlots(member: coordinator.managerID, log: followed).map(\.slot), ["truck"])
    }

    func testProcessReviewRefusesDeniedStaleOrSupersededConfirmation() async throws {
        for fault in ["denied", "head", "selection", "expiry", "superseded"] {
            let h = RecoveryCoordinatorHarness()
            var active = true, time: UInt64 = 5, confirmations = 0
            let coordinator = try h.coordinator(confirmProcessRoster: {
                confirmations += 1
                if fault == "head" {
                    do { _ = try await self.addSecondManager(harness: h) } catch { XCTFail("membership fixture failed") }
                }
                if fault == "selection" { active = false }
                if fault == "expiry" { time += 300_000 }
                return fault != "denied"
            }, verifierTime: { time })
            _ = try await coordinator.setup()
            let review = try await coordinator.prepareProcessReview(member: "manager-a", current: { active })
            if fault == "superseded" { _ = try await coordinator.prepareProcessReview(member: "manager-a", current: { active }) }
            do {
                try await coordinator.acceptProcessReview(review, lines: ["mac " + verifierReportProcess()], current: { active })
                XCTFail("accepted " + fault)
            } catch {
                switch fault {
                case "denied": XCTAssertEqual(error as? RemoteRecoveryError, .confirmationRequired)
                case "head": XCTAssertEqual(error as? AstationRecoveryCoordinator.ProcessReviewError, .membershipChanged)
                case "selection": XCTAssertEqual(error as? AstationRecoveryCoordinator.ProcessReviewError, .contextChanged)
                case "expiry": XCTAssertEqual(error as? AstationRecoveryCoordinator.ProcessReviewError, .expired)
                case "superseded": XCTAssertEqual(error as? AstationRecoveryCoordinator.ProcessReviewError, .replaced)
                default: XCTFail("Unexpected fault")
                }
            }
            XCTAssertEqual(confirmations, fault == "superseded" ? 0 : 1)
            let log = try await coordinator.hostSenderMembership()
            XCTAssertThrowsError(try coordinator.reviewedProcessSlots(member: "manager-a", log: log))
        }
    }

    func testUncertainProcessListWriteRequiresReloadAndFreshEvidence() async throws {
        let h = RecoveryCoordinatorHarness()
        let coordinator = try h.coordinator(confirmProcessRoster: { true })
        _ = try await coordinator.setup()
        let review = try await coordinator.prepareProcessReview(member: "manager-a", current: { true })
        h.store.failOnProcessRoster = true
        do {
            try await coordinator.acceptProcessReview(review, lines: ["mac " + verifierReportProcess()], current: { true })
            XCTFail("acknowledged uncertain write")
        } catch {}
        let restarted = try h.coordinator()
        let log = try await restarted.hostSenderMembership()
        XCTAssertThrowsError(try coordinator.reviewedProcessSlots(member: "manager-a", log: log))
        XCTAssertEqual(try restarted.reviewedProcessSlots(member: "manager-a", log: log).first?.process, verifierReportProcess())
        XCTAssertFalse(restarted.hostSenderControlsAvailable)
    }

    func testVerifierRosterChangedDuringConfirmationRequiresANewExactReview() async throws {
        let h = RecoveryCoordinatorHarness()
        let coordinator = try h.coordinator(confirmVerifierRoster: { _ in
            await h.relay.setVerifierRoster(generation: 2, replicas: ["a"])
            return true
        })
        _ = try await coordinator.setup()
        let review = try await coordinator.prepareStationVerifierRoster(current: { true })
        do { try await coordinator.acceptStationVerifierRoster(review, current: { true }); XCTFail("saved a different roster") }
        catch { }
        XCTAssertNil(try coordinator.acceptedStationVerifierRoster())
    }

    func testVerifierRosterRemovalIsExplicitAndRollbackNeverReplacesAcceptedState() async throws {
        let h = RecoveryCoordinatorHarness()
        let coordinator = try h.coordinator(confirmVerifierRoster: { _ in true })
        _ = try await coordinator.setup()
        let first = try await coordinator.prepareStationVerifierRoster(current: { true })
        try await coordinator.acceptStationVerifierRoster(first, current: { true })
        await h.relay.setVerifierRoster(generation: 2, replicas: ["a"])
        let changed = try await coordinator.prepareStationVerifierRoster(current: { true })
        XCTAssertEqual(changed.removed, ["b"])
        XCTAssertTrue(HostSenderAccessWindowController.serverReviewText(changed).contains("Servers removed from the current list:\nb"))
        XCTAssertEqual(try coordinator.acceptedStationVerifierRoster(), first.candidate)
        try await coordinator.acceptStationVerifierRoster(changed, current: { true })
        await h.relay.setVerifierRoster(generation: 1, replicas: ["a", "b"])
        do { _ = try await coordinator.prepareStationVerifierRoster(current: { true }); XCTFail("accepted a rolled back manifest") }
        catch { }
        XCTAssertEqual(try coordinator.acceptedStationVerifierRoster(), changed.candidate)
    }

    func testVerifierRosterUncertainWriteFencesTheInstanceAndReloadsOnlyTheConfirmedList() async throws {
        let h = RecoveryCoordinatorHarness()
        let coordinator = try h.coordinator(confirmVerifierRoster: { _ in true })
        _ = try await coordinator.setup()
        let review = try await coordinator.prepareStationVerifierRoster(current: { true })
        h.store.failOnVerifierRoster = true
        do { try await coordinator.acceptStationVerifierRoster(review, current: { true }); XCTFail("uncertain write succeeded") }
        catch { }
        XCTAssertThrowsError(try coordinator.acceptedStationVerifierRoster())
        let reloaded = try h.coordinator()
        XCTAssertEqual(try reloaded.acceptedStationVerifierRoster(), review.candidate)
        XCTAssertFalse(reloaded.hostSenderControlsAvailable)
    }

    func testVerifierRosterManagerDemotionAndHeadMovementDuringConfirmationNeverSave() async throws {
        for demote in [false, true] {
            let h = RecoveryCoordinatorHarness()
            var manager: AtemE2EIdentity?
            let coordinator = try h.coordinator(confirmVerifierRoster: { _ in
                do {
                    try await self.append(["action": "set_roles", "device_id": "manager-a",
                        "roles": demote ? ["view"] : ["control", "manage", "view"]],
                        harness: h, signer: "manager-b", identity: manager)
                } catch { XCTFail("membership update failed: \(error)") }
                return true
            })
            _ = try await coordinator.setup()
            manager = try await addSecondManager(harness: h)
            let review = try await coordinator.prepareStationVerifierRoster(current: { true })
            do { try await coordinator.acceptStationVerifierRoster(review, current: { true }); XCTFail("saved an obsolete membership review") }
            catch { }
            let stored = await h.relay.log
            let log = try XCTUnwrap(stored)
            XCTAssertGreaterThan(log.head().seq, review.head.seq)
            XCTAssertNil(try coordinator.acceptedStationVerifierRoster())
        }
    }

    func testVerifierRosterReplacedOrConsumedReviewNeverReusesOwnerConfirmation() async throws {
        let h = RecoveryCoordinatorHarness()
        var confirmations = 0
        let coordinator = try h.coordinator(confirmVerifierRoster: { _ in confirmations += 1; return true })
        _ = try await coordinator.setup()
        let obsolete = try await coordinator.prepareStationVerifierRoster(current: { true })
        let current = try await coordinator.prepareStationVerifierRoster(current: { true })
        do { try await coordinator.acceptStationVerifierRoster(obsolete, current: { true }); XCTFail("accepted a replaced review") }
        catch { }
        XCTAssertEqual(confirmations, 0)
        try await coordinator.acceptStationVerifierRoster(current, current: { true })
        XCTAssertEqual(confirmations, 1)
        do { try await coordinator.acceptStationVerifierRoster(current, current: { true }); XCTFail("replayed a consumed review") }
        catch { }
        XCTAssertEqual(confirmations, 1)
        XCTAssertEqual(try coordinator.acceptedStationVerifierRoster(), current.candidate)
    }

    func testVerifierRosterExpiresBeforeOrDuringOwnerConfirmation() async throws {
        for duringConfirmation in [false, true] {
            let h = RecoveryCoordinatorHarness()
            var time: UInt64 = 100
            var confirmations = 0
            let coordinator = try h.coordinator(confirmVerifierRoster: { _ in
                confirmations += 1
                time += 300_000
                return true
            }, verifierTime: { time })
            _ = try await coordinator.setup()
            let review = try await coordinator.prepareStationVerifierRoster(current: { true })
            if !duringConfirmation { time = review.validBefore }
            do { try await coordinator.acceptStationVerifierRoster(review, current: { true }); XCTFail("accepted an expired review") }
            catch { XCTAssertEqual(error as? RemoteRecoveryError, .requiresReview) }
            XCTAssertEqual(confirmations, duringConfirmation ? 1 : 0)
            XCTAssertNil(try coordinator.acceptedStationVerifierRoster())
        }
    }

    func testNativeEnrollmentQRCodePreservesTheCompleteTrustAnchorWhenDecoded() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
        _ = try await coordinator.setup()
        let invitation = try await coordinator.startDeviceEnrollment(issuer: "https://auth.dev.agora.build", owner: "login-owner",
            roles: ["view"], current: { true })
        let json = try invitation.qrJSON()
        let image = try DeviceEnrollmentWindowController.qrImage(json)
        let cg = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        try VNImageRequestHandler(cgImage: cg).perform([request])
        XCTAssertEqual(request.results?.first?.payloadStringValue, json)
    }

    func testShowCodeAfterExpiryDiscardsUnsignedReviewAndRestoresOnlyTheNewInvitation() async throws {
        let h = RecoveryCoordinatorHarness()
        var clock = AstationRecoveryCoordinator.clock()
        var coordinator = try h.coordinator(now: { clock })
        _ = try await coordinator.setup()
        let (first, request, _) = try await deviceReview(coordinator, harness: h)
        clock.wallMs = first.expires
        coordinator = try h.coordinator(now: { clock })
        let fresh = try await coordinator.startDeviceEnrollment(issuer: first.issuer, owner: first.owner,
            roles: ["view"], current: { true })
        XCTAssertNotEqual(fresh.id, first.id)
        XCTAssertEqual(fresh.created, clock.wallMs)
        XCTAssertEqual(fresh.roles, ["view"])
        let restored = try h.coordinator(now: { clock })
        let retry = try await restored.startDeviceEnrollment(issuer: first.issuer, owner: first.owner,
            roles: ["view"], current: { true })
        XCTAssertEqual(retry, fresh)
        let log = await h.relay.log
        XCTAssertNil(log?.member(deviceId: request.deviceID))
    }

    func testShowCodeAfterExpiryPreservesAnUnresolvedSignedAppend() async throws {
        let h = RecoveryCoordinatorHarness()
        var clock = AstationRecoveryCoordinator.clock()
        var coordinator = try h.coordinator(now: { clock })
        _ = try await coordinator.setup()
        let (invitation, _, review) = try await deviceReview(coordinator, harness: h)
        await h.relay.dropNextAppendReply()
        do {
            try await coordinator.approveDeviceEnrollment(review, issuer: invitation.issuer, owner: invitation.owner,
                current: { true })
            XCTFail("The reply was lost")
        } catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .unavailable) }
        clock.wallMs = invitation.expires
        coordinator = try h.coordinator(now: { clock })
        do {
            _ = try await coordinator.startDeviceEnrollment(issuer: invitation.issuer, owner: invitation.owner,
                roles: ["view"], current: { true })
            XCTFail("A new invitation must not discard the signed append")
        } catch { XCTAssertEqual(error as? RemoteRecoveryError, .requiresReview) }
    }

    private func deviceRequest(_ invitation: RemoteDeviceEnrollmentInvitation, key: P256.Signing.PrivateKey = .init(),
        encryption: Curve25519.KeyAgreement.PrivateKey = .init()) throws -> RemoteDeviceEnrollmentRequest {
        let value = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(invitation.qrJSON().utf8)) as? [String: Any])
        let secret = try XCTUnwrap(value["secret"] as? String)
        let body: [String: Any] = ["version": 1, "invitation": try invitation.commitment,
            "device": "phone-" + UUID().uuidString.lowercased(), "name": "Test phone",
            "auth": recoveryTestBase64(key.publicKey.x963Representation),
            "encryption": recoveryTestBase64(encryption.publicKey.rawRepresentation), "roles": invitation.roles,
            "nonce": recoveryTestBase64(Data(repeating: 0x42, count: 32))]
        let canonical = try canonicalJson(json: recoveryTestJSON(body))
        let input = encodeFields(fields: [Data("astation-device-applicant-proof-v1".utf8), Data(canonical.utf8)])
        let signature = try RemoteP256Signature.normalize(key.signature(for: input).rawRepresentation)
        let macInput = encodeFields(fields: [Data("astation-device-request-auth-v1".utf8), Data(canonical.utf8), signature])
        let bytes = try XCTUnwrap(Data(base64Encoded: secret.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/") + "="))
        let mac = Data(HMAC<SHA256>.authenticationCode(for: macInput, using: SymmetricKey(data: bytes)))
        return try RemoteDeviceEnrollmentRequest(json: recoveryTestJSON(["body": body,
            "signature": recoveryTestBase64(signature), "mac": recoveryTestBase64(mac)]),
            invitation: invitation, now: AstationRecoveryCoordinator.clock())
    }

    private func deviceReview(_ coordinator: AstationRecoveryCoordinator, harness h: RecoveryCoordinatorHarness) async throws
        -> (RemoteDeviceEnrollmentInvitation, RemoteDeviceEnrollmentRequest, RemoteNativeEnrollment) {
        let invitation = try await coordinator.startDeviceEnrollment(issuer: "https://auth.dev.agora.build", owner: "login-owner",
            roles: ["control", "view"], current: { true })
        let request = try deviceRequest(invitation)
        _ = try await h.relay.submitEnrollment(request, invitation: invitation, now: AstationRecoveryCoordinator.clock().wallMs)
        let received = try await coordinator.readDeviceEnrollment(issuer: invitation.issuer, owner: invitation.owner, current: { true })
        XCTAssertEqual(received.request, request)
        XCTAssertFalse(received.handedOff)
        let review = try await coordinator.prepareDeviceEnrollment(issuer: invitation.issuer, owner: invitation.owner,
            request: request, current: { true })
        return (invitation, request, review)
    }

    func testDeviceManagerUsesTheExistingWriterAndPublishesOnlyAfterFreshConfirmation() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
        _ = try await coordinator.setup()
        let (invitation, request, review) = try await deviceReview(coordinator, harness: h)
        do { _ = try await coordinator.serviceMembership(); XCTFail("Pending device review must own the writer") }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .busy) }
        let prompts = h.ownerRequests.count
        try await coordinator.approveDeviceEnrollment(review, issuer: invitation.issuer, owner: invitation.owner, current: { true })
        XCTAssertEqual(h.ownerRequests.count, prompts + 1)
        XCTAssertEqual(h.ownerRequests.last?.bodyJson, review.bodyJSON)
        let log = try await coordinator.serviceMembership()
        XCTAssertEqual(log.member(deviceId: request.deviceID)?.roles, ["control", "view"])
        let mailbox = try await coordinator.readDeviceEnrollment(issuer: invitation.issuer, owner: invitation.owner, current: { true })
        XCTAssertTrue(mailbox.handedOff)
        let value = try await h.relay.readEnrollment(invitation, now: AstationRecoveryCoordinator.clock().wallMs)
        XCTAssertNotNil(value.response)
        for key in h.keys.keys { XCTAssertFalse(try value.response!.json().contains(recoveryTestBase64(key.key))) }
    }

    func testDeviceManagerRequiresReturnFromOwnerPromptBeforePublishing() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
        _ = try await coordinator.setup()
        let (invitation, request, review) = try await deviceReview(coordinator, harness: h)
        var stages: [Bool] = []
        h.ownerConfirmation = { _ in
            XCTAssertEqual(stages, [true])
            return true
        }
        do {
            try await coordinator.approveDeviceEnrollment(review, issuer: invitation.issuer, owner: invitation.owner,
                current: { true }, ownerPrompt: { presenting in
                    stages.append(presenting)
                    if !presenting { throw RemoteOwnerAuthenticationError.notForeground }
                })
            XCTFail("The window did not regain focus")
        } catch { XCTAssertEqual(error as? RemoteOwnerAuthenticationError, .notForeground) }
        XCTAssertEqual(stages, [true, false])
        let before = await h.relay.log
        XCTAssertNil(before?.member(deviceId: request.deviceID))
        stages = []
        try await coordinator.approveDeviceEnrollment(review, issuer: invitation.issuer, owner: invitation.owner,
            current: { true }, ownerPrompt: { stages.append($0) })
        XCTAssertEqual(stages, [true, false])
        let mailbox = try await h.relay.readEnrollment(invitation, now: AstationRecoveryCoordinator.clock().wallMs)
        XCTAssertNotNil(mailbox.response)
    }

    func testDeviceManagerRestartReconcilesLostAppendAndHandoffRepliesWithoutResigning() async throws {
        let h = RecoveryCoordinatorHarness()
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator()
        _ = try await coordinator!.setup()
        let (invitation, request, review) = try await deviceReview(coordinator!, harness: h)
        await h.relay.dropNextAppendReply()
        do {
            try await coordinator!.approveDeviceEnrollment(review, issuer: invitation.issuer, owner: invitation.owner, current: { true })
            XCTFail("Lost append reply")
        } catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .unavailable) }
        let prompts = h.ownerRequests.count
        coordinator = nil
        coordinator = try h.coordinator()
        do {
            try await coordinator!.cancelDeviceEnrollment(issuer: invitation.issuer, owner: invitation.owner, current: { true })
            XCTFail("A signed uncertain append must not be discarded after restart")
        } catch { XCTAssertEqual(error as? RemoteRecoveryError, .requiresReview) }
        await h.relay.dropNextDeviceResponseReply()
        do {
            try await coordinator!.approveDeviceEnrollment(review, issuer: invitation.issuer, owner: invitation.owner, current: { true })
            XCTFail("Lost encrypted handoff reply")
        } catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .unavailable) }
        let original = try await h.relay.readEnrollment(invitation, now: AstationRecoveryCoordinator.clock().wallMs)
        coordinator = nil
        coordinator = try h.coordinator()
        try await coordinator!.approveDeviceEnrollment(review, issuer: invitation.issuer, owner: invitation.owner, current: { true })
        let recovered = try await h.relay.readEnrollment(invitation, now: AstationRecoveryCoordinator.clock().wallMs)
        XCTAssertEqual(recovered.response, original.response)
        XCTAssertEqual(h.ownerRequests.count, prompts)
        let appends = await h.relay.appends
        XCTAssertEqual(try appends.filter { try signedObjectInfo(json: $0.entryJson).bodyJcs == review.bodyJSON }.count, 1)
        let log = try await coordinator!.serviceMembership()
        XCTAssertEqual(log.member(deviceId: request.deviceID)?.status, .active)
    }

    func testDeviceManagerDenialAndChangedAccountNeverAppendOrReleaseKeys() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
        _ = try await coordinator.setup()
        let (invitation, request, review) = try await deviceReview(coordinator, harness: h)
        h.approve = false
        do {
            try await coordinator.approveDeviceEnrollment(review, issuer: invitation.issuer, owner: invitation.owner, current: { true })
            XCTFail("Denied confirmation")
        } catch { XCTAssertEqual(error as? RemoteRecoveryError, .confirmationRequired) }
        var current = true
        h.ownerConfirmation = { _ in current = false; return true }
        do {
            try await coordinator.approveDeviceEnrollment(review, issuer: invitation.issuer, owner: invitation.owner, current: { current })
            XCTFail("Account changed during confirmation")
        } catch { XCTAssertEqual(error as? RemoteRecoveryError, .confirmationRequired) }
        let log = await h.relay.log
        XCTAssertNil(log?.member(deviceId: request.deviceID))
        let mailbox = try await h.relay.readEnrollment(invitation, now: AstationRecoveryCoordinator.clock().wallMs)
        XCTAssertNil(mailbox.response)
        try await coordinator.cancelDeviceEnrollment(issuer: invitation.issuer, owner: invitation.owner, current: { true })
        _ = try await coordinator.serviceMembership()
    }

    func testDeviceManagerHeadMovementDuringOwnerPromptRequiresAnotherReview() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
        _ = try await coordinator.setup()
        let manager = try await addSecondManager(harness: h)
        let (invitation, request, review) = try await deviceReview(coordinator, harness: h)
        h.ownerConfirmation = { _ in
            try await self.append(["action": "add_host", "host": ["host_id": "other-host", "host_trust_gen": 1,
                "host_key": ["alg": "ed25519", "pub": recoveryTestBase64(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)]]],
                harness: h, signer: "manager-b", identity: manager)
            return true
        }
        do {
            try await coordinator.approveDeviceEnrollment(review, issuer: invitation.issuer, owner: invitation.owner, current: { true })
            XCTFail("The owner reviewed an older head")
        } catch { XCTAssertEqual(error as? RemoteRecoveryError, .requiresReview) }
        let log = await h.relay.log
        XCTAssertNil(log?.member(deviceId: request.deviceID))
        let mailbox = try await h.relay.readEnrollment(invitation, now: AstationRecoveryCoordinator.clock().wallMs)
        XCTAssertNil(mailbox.response)
        try await coordinator.cancelDeviceEnrollment(issuer: invitation.issuer, owner: invitation.owner, current: { true })
        _ = try await coordinator.serviceMembership()
    }

    func testNewStationRetainsIdentityKeysKitAndHostsAndPublishesAnEncryptedBackup() async throws {
        let h = RecoveryCoordinatorHarness()
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator()
        let (commit, reveal, keys) = try await hostAttempt(coordinator!, generation: 1)
        let request = try await coordinator!.prepareHost(commit: commit, reveal: reveal, keys: keys)
        _ = try await coordinator!.commitHost(request: request, confirmedAt: AstationRecoveryCoordinator.clock().monoMs, current: { true })
        let oldLog = try await coordinator!.serviceMembership()
        let oldKit = try XCTUnwrap(h.savedKits.first)
        let dataKeys = h.keys.keys, identity = try h.identity.remotePublicKeys()
        coordinator = nil
        let target = RecoveryMemoryRelay()
        coordinator = try h.coordinator(relayURL: "https://new-station.example", transport: target)
        do { _ = try await coordinator!.serviceMembership(); XCTFail("Station has no account log") }
        catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .recordNotFound) }
        try await coordinator!.connectAccountSecurity(current: { true }, confirm: { true })
        let connected = try await coordinator!.serviceMembership()
        XCTAssertEqual(connected.genesisHash(), oldLog.genesisHash())
        XCTAssertEqual(connected.host(hostId: "host-a"), oldLog.host(hostId: "host-a"))
        XCTAssertEqual(Array(connected.entries().prefix(oldLog.entries().count)), oldLog.entries())
        XCTAssertEqual(try h.identity.remotePublicKeys().signing, identity.signing)
        XCTAssertEqual(try h.identity.remotePublicKeys().encryption, identity.encryption)
        XCTAssertEqual(h.keys.keys, dataKeys)
        XCTAssertEqual(h.savedKits, [oldKit])
        let envelope = try await target.backup(log: connected)
        XCTAssertEqual(try RemoteRecoveryKit(text: oldKit).openBackup(envelope), dataKeys.map { AccountKey(kid: $0.kid, k: $0.key) })
        let count = await target.appends.count
        try await coordinator!.connectAccountSecurity(current: { true }, confirm: { true })
        let retryCount = await target.appends.count
        XCTAssertEqual(retryCount, count, "A duplicate connect must not append or rotate keys again")
    }

    func testStationPublicationRequiresOwnerConfirmationAndTheCurrentSelection() async throws {
        let h = RecoveryCoordinatorHarness()
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator()
        _ = try await coordinator!.setup()
        coordinator = nil
        let target = RecoveryMemoryRelay()
        coordinator = try h.coordinator(relayURL: "https://new-station.example", transport: target)
        do {
            try await coordinator!.connectAccountSecurity(current: { true }, confirm: { false })
            XCTFail("Owner refused publication")
        } catch { XCTAssertEqual(error as? RemoteRecoveryError, .confirmationRequired) }
        var current = true
        do {
            try await coordinator!.connectAccountSecurity(current: { current }, confirm: { current = false; return true })
            XCTFail("Selection changed during confirmation")
        } catch { XCTAssertEqual(error as? RemoteRecoveryError, .confirmationRequired) }
        let count = await target.appends.count
        XCTAssertEqual(count, 0)
    }

    func testStationPublicationResumesAfterLostReplyAndAProcessRestart() async throws {
        let h = RecoveryCoordinatorHarness()
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator()
        _ = try await coordinator!.setup()
        let old = try await coordinator!.serviceMembership()
        coordinator = nil
        let target = RecoveryMemoryRelay()
        await target.dropNextAppendReply()
        coordinator = try h.coordinator(relayURL: "https://new-station.example", transport: target)
        do {
            try await coordinator!.connectAccountSecurity(current: { true }, confirm: { true })
            XCTFail("Lost the stored genesis reply")
        } catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .unavailable) }
        coordinator = nil
        coordinator = try h.coordinator(relayURL: "https://new-station.example", transport: target)
        try await coordinator!.connectAccountSecurity(current: { true }, confirm: { true })
        let connected = try await coordinator!.serviceMembership()
        XCTAssertEqual(connected.genesisHash(), old.genesisHash())
        let requests = await target.appends
        XCTAssertEqual(requests.filter { $0.expected.seq == 0 }.count, 1)
        XCTAssertEqual(h.savedKits.count, 1)
    }

    func testStationPublicationRejectsAConflictingLogAndAnUnavailableStationBeforeWriting() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
        _ = try await coordinator.setup()
        let log = try await coordinator.serviceMembership()
        let other = RecoveryCoordinatorHarness(), otherCoordinator = try other.coordinator()
        _ = try await otherCoordinator.setup()
        let different = try await otherCoordinator.serviceMembership()
        let target = RecoveryMemoryRelay()
        await target.replaceLog(different)
        do {
            try await RemoteRecoveryLogReplication.publish(log: log, transport: target, current: { true })
            XCTFail("A different genesis is not a prefix")
        } catch { XCTAssertEqual(error as? RemoteRecoveryError, .requiresReview) }
        await target.setEntriesUnavailable(true)
        do {
            try await RemoteRecoveryLogReplication.publish(log: log, transport: target, current: { true })
            XCTFail("An outage is not an empty Station")
        } catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .unavailable) }
        let count = await target.appends.count
        XCTAssertEqual(count, 0)
    }

    func testStationPublicationRequiresReadbackAfterAcknowledgements() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
        _ = try await coordinator.setup()
        let log = try await coordinator.serviceMembership(), target = RecoveryMemoryRelay()
        await target.setIgnoreAppends(true)
        do {
            try await RemoteRecoveryLogReplication.publish(log: log, transport: target, current: { true })
            XCTFail("Acknowledgements without persisted entries cannot enable access")
        } catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .invalidResponse) }
    }

    func testStationPublicationChecksEveryPageAndRejectsADifferentEntryUnderTheSameHead() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
        _ = try await coordinator.setup()
        let log = try await coordinator.serviceMembership(), target = RecoveryMemoryRelay()
        await target.replaceLog(log)
        await target.setPageSize(1)
        try await RemoteRecoveryLogReplication.publish(log: log, transport: target, current: { true })
        await target.injectNextEntries([try XCTUnwrap(log.entries().last)])
        do {
            try await RemoteRecoveryLogReplication.publish(log: log, transport: target, current: { true })
            XCTFail("The advertised head cannot hide a mismatched prefix")
        } catch { XCTAssertEqual(error as? RemoteRecoveryError, .requiresReview) }
        let count = await target.appends.count
        XCTAssertEqual(count, 0)
    }

    func testStationConnectionRecoversALostBackupCommitReplyWithoutReplacingTheKeys() async throws {
        let h = RecoveryCoordinatorHarness()
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator()
        _ = try await coordinator!.setup()
        let old = try await coordinator!.serviceMembership(), keys = h.keys.keys
        coordinator = nil
        let target = RecoveryMemoryRelay()
        await target.dropAppendReply(number: old.entries().count + 1)
        coordinator = try h.coordinator(relayURL: "https://new-station.example", transport: target)
        do {
            try await coordinator!.connectAccountSecurity(current: { true }, confirm: { true })
            XCTFail("Lost the new encrypted backup commit reply")
        } catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .unavailable) }
        XCTAssertNotNil(try checkpoint(h.store)["backup"])
        coordinator = nil
        coordinator = try h.coordinator(relayURL: "https://new-station.example", transport: target)
        try await coordinator!.connectAccountSecurity(current: { true }, confirm: { true })
        XCTAssertNil(try checkpoint(h.store)["backup"])
        XCTAssertEqual(h.keys.keys, keys)
        let connected = try await coordinator!.serviceMembership()
        XCTAssertEqual(connected.head().seq, old.head().seq + 1)
        XCTAssertEqual(connected.genesisHash(), old.genesisHash())
        let envelopes = await target.envelopes
        XCTAssertEqual(envelopes.count, 1)
    }

    func testStationConnectionNeverCreatesAReplacementForAMissingAccountKey() async throws {
        let h = RecoveryCoordinatorHarness()
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator()
        _ = try await coordinator!.setup()
        coordinator = nil
        h.keys.keys = []
        let target = RecoveryMemoryRelay()
        coordinator = try h.coordinator(relayURL: "https://new-station.example", transport: target)
        do {
            try await coordinator!.connectAccountSecurity(current: { true }, confirm: { XCTFail("Missing keys require recovery first"); return true })
            XCTFail("A Station switch cannot generate replacement keys")
        } catch { XCTAssertEqual(error.localizedDescription, DataEncryptionKeyError.invalidKey.localizedDescription) }
        XCTAssertTrue(h.keys.keys.isEmpty)
        XCTAssertEqual(h.savedKits.count, 1)
        let requests = await target.appends
        XCTAssertTrue(requests.isEmpty)
    }

    private func hostAttempt(_ coordinator: AstationRecoveryCoordinator, generation: UInt64, hostID: String = "host-a") async throws
        -> (RemotePairingCommit, RemotePairingReveal, AtemVerifyKeys) {
        let keys = try await coordinator.pairingKeys(nonce: Data(repeating: 8, count: 32))
        let channel = Curve25519.Signing.PrivateKey()
        let hostKey = try testPairingHostKey(channel: channel, account: XCTUnwrap(keys.accountID),
            genesis: XCTUnwrap(keys.genesisHash), host: hostID, generation: generation)
        let reveal = try RemotePairingReveal(originalJSON: JSONSerialization.data(withJSONObject: [
            "type": "verifyReveal", "data": [
                "device_pub": Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation.base64EncodedString(),
                "device_sign_pub": Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString(),
                "unlock_auth_pub": Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString(),
                "host_channel_pub": recoveryTestBase64(channel.publicKey.rawRepresentation),
                "host_enc_key": try JSONSerialization.jsonObject(with: JSONEncoder().encode(hostKey)),
                "nonce": Data(repeating: 9, count: 32).base64EncodedString()
            ]]))
        let commit = try RemotePairingCommit(context: RemotePairingContext(accountID: "account-a", hostID: hostID, linkGeneration: UUID()),
            hostTrustGeneration: generation, commitment: reveal.commitment())
        return (commit, reveal, keys)
    }

    func testDenyAndRevokeRemovesTheHostAfterItsOwnConfirmationAndResumesADeclinedOne() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
        let (commit, reveal, keys) = try await hostAttempt(coordinator, generation: 1)
        let draft = try await coordinator.prepareHost(commit: commit, reveal: reveal, keys: keys)
        _ = try await coordinator.commitHost(request: draft, confirmedAt: AstationRecoveryCoordinator.clock().monoMs, current: { true })
        let before = await h.relay.appends.count
        let prompts = h.ownerRequests.count

        let kept = try await coordinator.removeHost("host-a", generation: 2, current: { true })
        XCTAssertFalse(kept)
        let unchanged = await h.relay.appends.count
        XCTAssertEqual(unchanged, before, "a host paired again since the prompt isn't removed")
        XCTAssertEqual(h.ownerRequests.count, prompts)

        h.approve = false
        do { try await coordinator.removeHost("host-a", generation: 1, current: { true }); XCTFail("declined") }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .confirmationRequired) }
        let declined = await h.relay.appends.count
        XCTAssertEqual(declined, before)
        XCTAssertNotNil(try checkpoint(h.store)["hostRemoval"])
        XCTAssertEqual(try checkpoint(h.store)["version"] as? Int, 14)
        let pending = try XCTUnwrap(try coordinator.pendingHostRemoval())
        XCTAssertEqual(pending.hostID, "host-a")
        XCTAssertEqual(pending.generation, 1)

        h.approve = true
        let removed = try await coordinator.removeHost("host-a", generation: 1, current: { true })
        XCTAssertTrue(removed)
        XCTAssertNil(try coordinator.pendingHostRemoval())
        let request = try XCTUnwrap(h.ownerRequests.last)
        XCTAssertEqual(request.purpose, .host)
        XCTAssertTrue(try XCTUnwrap(request.bodyJson).contains(#""action":"remove_host""#))
        let after = await h.relay.appends.count
        XCTAssertEqual(after, before + 1)
        XCTAssertNil(try coordinator.custodyMembership().host(hostId: "host-a"))
        XCTAssertNil(try checkpoint(h.store)["hostRemoval"])
        XCTAssertNil(try checkpoint(h.store)["publication"])
        let gone = try await coordinator.removeHost("host-a", generation: 1, current: { true })
        XCTAssertTrue(gone)
        let again = await h.relay.appends.count
        XCTAssertEqual(again, after, "nothing left to remove")
    }

    func testACancelledHostRemovalClearsOnlyItsOwnDraftAndKeepsASignedOneAsEvidence() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
        let (commit, reveal, keys) = try await hostAttempt(coordinator, generation: 1)
        let draft = try await coordinator.prepareHost(commit: commit, reveal: reveal, keys: keys)
        _ = try await coordinator.commitHost(request: draft, confirmedAt: AstationRecoveryCoordinator.clock().monoMs, current: { true })
        let before = await h.relay.appends.count

        h.approve = false
        do { try await coordinator.removeHost("host-a", generation: 1, current: { true }); XCTFail("declined") }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .confirmationRequired) }
        XCTAssertNotNil(try coordinator.pendingHostRemoval())
        XCTAssertFalse(try coordinator.cancelHostRemoval("host-b", generation: 1), "another host's alert")
        XCTAssertFalse(try coordinator.cancelHostRemoval("host-a", generation: 2), "another generation's alert")
        XCTAssertNotNil(try checkpoint(h.store)["hostRemoval"], "a stale alert cancels nothing")
        XCTAssertTrue(try coordinator.cancelHostRemoval("host-a", generation: 1))
        XCTAssertNil(try coordinator.pendingHostRemoval())
        XCTAssertNil(try checkpoint(h.store)["publication"])
        XCTAssertNil(try checkpoint(h.store)["supersededHostRemovals"], "an unsigned draft leaves nothing behind")
        XCTAssertFalse(try coordinator.cancelHostRemoval("host-a", generation: 1), "nothing left to cancel")

        h.approve = true
        await h.relay.dropNextAppendReply()
        do { try await coordinator.removeHost("host-a", generation: 1, current: { true }); XCTFail("reply lost") }
        catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .unavailable) }
        let signed = await h.relay.appends.count
        XCTAssertEqual(signed, before + 1)
        XCTAssertNotNil(try coordinator.pendingHostRemoval())
        XCTAssertTrue(try coordinator.cancelHostRemoval("host-a", generation: 1))
        XCTAssertNil(try coordinator.pendingHostRemoval())
        XCTAssertNil(try checkpoint(h.store)["publication"])
        XCTAssertEqual((try checkpoint(h.store)["supersededHostRemovals"] as? [Any])?.count, 1)

        let removed = try await coordinator.removeHost("host-a", generation: 1, current: { true })
        XCTAssertTrue(removed, "the Station kept the signed removal")
        let after = await h.relay.appends.count
        XCTAssertEqual(after, signed)
    }

    @discardableResult
    private func pairHost(_ hostID: String, generation: UInt64 = 1, harness h: RecoveryCoordinatorHarness,
        coordinator: AstationRecoveryCoordinator) async throws -> RemotePairingReveal {
        let (commit, reveal, keys) = try await hostAttempt(coordinator, generation: generation, hostID: hostID)
        let draft = try await coordinator.prepareHost(commit: commit, reveal: reveal, keys: keys)
        _ = try await coordinator.commitHost(request: draft, confirmedAt: AstationRecoveryCoordinator.clock().monoMs, current: { true })
        return reveal
    }

    /// The pin `AtemVerificationController` writes once this Mac's add_host is listed.
    private func pinHost(_ hostID: String, reveal: RemotePairingReveal, harness h: RecoveryCoordinatorHarness,
        coordinator: AstationRecoveryCoordinator) throws {
        var verified = AtemVerifyReveal(devicePub: reveal.devicePublicKey, deviceSignPub: reveal.deviceSigningPublicKey,
            unlockAuthPub: reveal.unlockAuthPublicKey, nonce: reveal.nonce, hostChannelPub: reveal.hostChannelPublicKey)
        verified.hostEncryptionKey = reveal.hostEncryptionKey
        _ = try h.identity.completeVerification(account: "account-a", deviceId: hostID, reveal: verified,
            transcript: Data(repeating: 7, count: 32), expectedSigningKey: h.identity.remotePublicKeys().signing, keys: nil,
            listed: coordinator.custodyMembership().host(hostId: hostID))
    }

    private func pin(_ hostID: String, harness h: RecoveryCoordinatorHarness) throws -> AtemDevicePin? {
        try h.identity.credentialProjectPin(account: "account-a", deviceId: hostID)
    }

    private func pairAndPin(_ hosts: [String], harness h: RecoveryCoordinatorHarness,
        coordinator: AstationRecoveryCoordinator) async throws {
        for host in hosts {
            let reveal = try await pairHost(host, harness: h, coordinator: coordinator)
            try pinHost(host, reveal: reveal, harness: h, coordinator: coordinator)
        }
    }

    /// A pin written before pins kept their list entry.
    private func pinWithoutEntry(_ hostID: String, harness h: RecoveryCoordinatorHarness) throws {
        let reveal = AtemVerifyReveal(devicePub: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation,
            deviceSignPub: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation,
            unlockAuthPub: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation, nonce: Data(repeating: 4, count: 32))
        _ = try h.identity.completeVerification(account: "account-a", deviceId: hostID, reveal: reveal,
            transcript: Data(repeating: 7, count: 32), expectedSigningKey: h.identity.remotePublicKeys().signing, keys: nil)
        XCTAssertNil(try pin(hostID, harness: h)?.hostTrustGen)
    }

    /// The hub's `dropHostPin`, recording each pin it dropped; `failing` makes every drop throw.
    private final class PinDrops {
        var dropped: [String] = []
        var attempts: [String] = []
        var seen: [HostInfo?] = []
        var failing = false
    }

    private func dropPins(_ coordinator: AstationRecoveryCoordinator, harness h: RecoveryCoordinatorHarness,
        into drops: PinDrops = PinDrops()) -> PinDrops {
        coordinator.dropHostPin = { host, listed in
            drops.attempts.append(host)
            drops.seen.append(listed)
            if drops.failing { throw RemoteRecoveryError.storageUncertain }
            if try h.identity.revokeDevice(account: "account-a", deviceId: host, keeping: listed) { drops.dropped.append(host) }
        }
        return drops
    }

    private func removeAsManagerB(_ hostID: String, harness h: RecoveryCoordinatorHarness, managerB: AtemE2EIdentity) async throws {
        try await append(["action": "remove_host", "host_id": hostID], harness: h, signer: "manager-b", identity: managerB)
    }

    private func pairAsManagerB(_ hostID: String, generation: UInt64, harness h: RecoveryCoordinatorHarness,
        managerB: AtemE2EIdentity) async throws {
        let channel = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        try await append(["action": "add_host", "host": ["host_id": hostID, "host_trust_gen": generation,
            "host_key": ["alg": "ed25519", "pub": recoveryTestBase64(channel)]]], harness: h, signer: "manager-b", identity: managerB)
    }

    func testAHostRemovalAlreadyAnsweredIsSetAsideNotSignedAgainAndTheArchiveKeepsTheNewest() async throws {
        let h = RecoveryCoordinatorHarness()
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator()
        try await pairHost("host-a", harness: h, coordinator: coordinator!)
        await h.relay.failNextAppend()
        do { try await coordinator!.removeHost("host-a", generation: 1, current: { true }); XCTFail("not sent") }
        catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .unavailable) }
        coordinator = nil

        // A crash after its answer, before the draft was cleared: saved without a request to send.
        var saved = try checkpoint(h.store)
        let stored = await h.relay.log
        var answered: Data?
        let publication = try RemoteMembershipPublication(checkpoint: XCTUnwrap(saved["publication"] as? Data),
            accountID: "account-a", genesisHash: XCTUnwrap(stored).genesisHash(), now: AstationRecoveryCoordinator.clock(),
            persist: { answered = $0 })
        _ = try publication.relayStored(now: AstationRecoveryCoordinator.clock())
        XCTAssertNil(try publication.outstanding())
        XCTAssertFalse(try publication.unsigned())
        saved["publication"] = try XCTUnwrap(answered)
        saved["supersededHostRemovals"] = (0..<16).map { Data("evidence-\($0)".utf8) }
        h.store.bytes = try PropertyListSerialization.data(fromPropertyList: saved, format: .binary, options: 0)

        let reloaded = try h.coordinator()
        let appends = await h.relay.appends.count
        let prompts = h.ownerRequests.count
        do { try await reloaded.removeHost("host-a", generation: 1, current: { true }); XCTFail("answered already") }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .requiresReview) }
        let after = await h.relay.appends.count
        XCTAssertEqual(after, appends, "nothing is sent again")
        XCTAssertEqual(h.ownerRequests.count, prompts, "nothing is signed again")
        XCTAssertNil(try reloaded.pendingHostRemoval())
        let archived = try XCTUnwrap(try checkpoint(h.store)["supersededHostRemovals"] as? [Data])
        XCTAssertEqual(archived.count, 16)
        XCTAssertEqual(archived.first, Data("evidence-1".utf8), "the oldest goes first")
        XCTAssertNotNil(try PropertyListSerialization.propertyList(from: XCTUnwrap(archived.last), format: nil) as? [String: Data])

        // The next attempt reads the list: the host is still there, so a new removal is confirmed again.
        XCTAssertEqual(try reloaded.custodyMembership().host(hostId: "host-a")?.hostTrustGen, 1)
        let removed = try await reloaded.removeHost("host-a", generation: 1, current: { true })
        XCTAssertTrue(removed)
        XCTAssertEqual(h.ownerRequests.count, prompts + 1)
        XCTAssertNil(try reloaded.custodyMembership().host(hostId: "host-a"))
    }

    func testAHostRemovalLeftNeedingARefreshIsSetAsideOrCancelledInsteadOfStuck() async throws {
        let h = RecoveryCoordinatorHarness()
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator()
        try await pairHost("host-a", harness: h, coordinator: coordinator!)
        await h.relay.failNextAppend()
        do { try await coordinator!.removeHost("host-a", generation: 1, current: { true }); XCTFail("not sent") }
        catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .unavailable) }
        coordinator = nil
        _ = try await addNativeMember("phone-c", roles: ["control", "view"], harness: h)

        // Its answer was a partial conflict page, and the refresh it asked for never happened.
        var saved = try checkpoint(h.store)
        let stationLog = await h.relay.log, lastSent = await h.relay.appends.last
        let station = try XCTUnwrap(stationLog), sent = try XCTUnwrap(lastSent)
        var answered: Data?
        let publication = try RemoteMembershipPublication(checkpoint: XCTUnwrap(saved["publication"] as? Data),
            accountID: "account-a", genesisHash: station.genesisHash(), now: AstationRecoveryCoordinator.clock(),
            persist: { answered = $0 })
        _ = try publication.relayConflict(head: station.head(), entries: station.entriesAfter(seq: sent.expected.seq), more: true,
            now: AstationRecoveryCoordinator.clock())
        XCTAssertTrue(publication.requiresRefresh)
        saved["publication"] = try XCTUnwrap(answered)
        h.store.bytes = try PropertyListSerialization.data(fromPropertyList: saved, format: .binary, options: 0)
        let copy = RecoveryMemoryCheckpoint()
        copy.bytes = h.store.bytes

        let cancelling = try h.coordinator(checkpointStore: copy)
        XCTAssertTrue(try cancelling.cancelHostRemoval("host-a", generation: 1))
        XCTAssertNil(try cancelling.pendingHostRemoval())
        XCTAssertEqual((try checkpoint(copy)["supersededHostRemovals"] as? [Any])?.count, 1, "signed: kept as evidence")

        let reloaded = try h.coordinator()
        let appends = await h.relay.appends.count
        let prompts = h.ownerRequests.count
        do { try await reloaded.removeHost("host-a", generation: 1, current: { true }); XCTFail("answered already") }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .requiresReview) }
        let after = await h.relay.appends.count
        XCTAssertEqual(after, appends)
        XCTAssertEqual(h.ownerRequests.count, prompts)
        XCTAssertNil(try reloaded.pendingHostRemoval())
        XCTAssertEqual((try checkpoint(h.store)["supersededHostRemovals"] as? [Any])?.count, 1)
        let removed = try await reloaded.removeHost("host-a", generation: 1, current: { true })
        XCTAssertTrue(removed)
        XCTAssertEqual(h.ownerRequests.count, prompts + 1)
    }

    func testAHostRemovalTheStationStoredIsSettledByAListReadAndOneNeverStoredIsSentWithoutAsking() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
        try await pairAndPin(["host-a", "host-b", "host-c"], harness: h, coordinator: coordinator)
        let drops = dropPins(coordinator, harness: h)

        // Stored, reply lost: whatever reads the list next settles it, and the host's pin goes.
        await h.relay.dropNextAppendReply()
        do { try await coordinator.removeHost("host-a", generation: 1, current: { true }); XCTFail("reply lost") }
        catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .unavailable) }
        XCTAssertEqual(try coordinator.pendingHostRemoval()?.hostID, "host-a")
        XCTAssertEqual(drops.attempts, [], "listed until a read shows otherwise")
        _ = try await coordinator.credentialLog()
        XCTAssertNil(try coordinator.pendingHostRemoval())
        XCTAssertNil(try checkpoint(h.store)["publication"])
        XCTAssertNil(try checkpoint(h.store)["supersededHostRemovals"])
        XCTAssertEqual(drops.dropped, ["host-a"])
        var appends = await h.relay.appends.count
        var prompts = h.ownerRequests.count
        let gone = try await coordinator.removeHost("host-a", generation: 1, current: { true })
        XCTAssertTrue(gone, "nothing left to remove")
        var after = await h.relay.appends.count
        XCTAssertEqual(after, appends)
        XCTAssertEqual(h.ownerRequests.count, prompts)

        // A retry whose own list read settles it drops the pin once, without asking or sending.
        await h.relay.dropNextAppendReply()
        do { try await coordinator.removeHost("host-b", generation: 1, current: { true }); XCTFail("reply lost") }
        catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .unavailable) }
        appends = await h.relay.appends.count
        prompts = h.ownerRequests.count
        let settled = try await coordinator.removeHost("host-b", generation: 1, current: { true })
        XCTAssertTrue(settled)
        after = await h.relay.appends.count
        XCTAssertEqual(after, appends)
        XCTAssertEqual(h.ownerRequests.count, prompts)
        XCTAssertEqual(drops.dropped, ["host-a", "host-b"])

        // Never stored: a list read leaves it waiting, and the retry sends the signed removal without asking.
        await h.relay.failNextAppend()
        do { try await coordinator.removeHost("host-c", generation: 1, current: { true }); XCTFail("not sent") }
        catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .unavailable) }
        _ = try await coordinator.credentialLog()
        XCTAssertEqual(try coordinator.pendingHostRemoval()?.hostID, "host-c")
        XCTAssertNotNil(try pin("host-c", harness: h))
        appends = await h.relay.appends.count
        prompts = h.ownerRequests.count
        let resent = try await coordinator.removeHost("host-c", generation: 1, current: { true })
        XCTAssertTrue(resent)
        after = await h.relay.appends.count
        XCTAssertEqual(after, appends + 1)
        XCTAssertEqual(h.ownerRequests.count, prompts, "confirmed once")
        XCTAssertNil(try coordinator.pendingHostRemoval())
        XCTAssertEqual(drops.dropped, ["host-a", "host-b", "host-c"])
        XCTAssertEqual(drops.attempts, drops.dropped, "each pin is dropped once")
        for host in ["host-a", "host-b", "host-c"] { XCTAssertNil(try coordinator.custodyMembership().host(hostId: host)) }
    }
    func testAPinThatCannotBeDroppedYetIsTriedOnEachPassAndAfterARelaunchUntilItGoes() async throws {
        let h = RecoveryCoordinatorHarness()
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator()
        try await pairAndPin(["host-a", "host-b"], harness: h, coordinator: coordinator!)
        let drops = PinDrops()
        drops.failing = true
        _ = dropPins(coordinator!, harness: h, into: drops)

        let removed = try await coordinator!.removeHost("host-a", generation: 1, current: { true })
        XCTAssertTrue(removed)
        XCTAssertEqual(drops.attempts, ["host-a"])
        XCTAssertNotNil(try pin("host-a", harness: h))
        _ = try await coordinator!.credentialLog()
        XCTAssertEqual(drops.attempts, ["host-a", "host-a"], "tried again when the next account operation ends")
        XCTAssertNotNil(try pin("host-a", harness: h))
        XCTAssertNil(try checkpoint(h.store)["hostPinDrops"], "nothing is saved for it")

        // Found again after a relaunch from the committed list alone, and dropped once the pin store works.
        coordinator = nil
        drops.failing = false
        let reloaded = try h.coordinator()
        _ = dropPins(reloaded, harness: h, into: drops)
        XCTAssertEqual(drops.dropped, ["host-a"])
        XCTAssertNil(try pin("host-a", harness: h))
        _ = try await reloaded.credentialLog()
        XCTAssertEqual(drops.attempts, ["host-a", "host-a", "host-a"], "nothing is tried once it went")

        // This Mac pairs host-b again: its old pin goes when the new entry is committed, and the new pin stays.
        let reveal = try await pairHost("host-b", generation: 2, harness: h, coordinator: reloaded)
        XCTAssertEqual(drops.dropped, ["host-a", "host-b"])
        try pinHost("host-b", reveal: reveal, harness: h, coordinator: reloaded)
        _ = try await reloaded.credentialLog()
        XCTAssertEqual(drops.dropped, ["host-a", "host-b"])
        XCTAssertEqual(try pin("host-b", harness: h)?.hostTrustGen, 2)
        XCTAssertEqual(try pin("host-b", harness: h)?.hostChannelPub, reveal.hostChannelPublicKey)
    }
    func testAPinOfAHostAnotherManagerPairedAgainIsDroppedAndOneAtTheListedEntryStays() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
        try await pairAndPin(["host-a", "host-b"], harness: h, coordinator: coordinator)
        let managerB = try await addSecondManager(harness: h)
        let drops = dropPins(coordinator, harness: h)

        // Manager B pairs host-a again; this Mac's pin still names the old pairing's entry and keys.
        try await pairAsManagerB("host-a", generation: 2, harness: h, managerB: managerB)
        XCTAssertNotNil(try pin("host-a", harness: h), "not yet read")
        _ = try await coordinator.credentialLog()
        let listed = try XCTUnwrap(coordinator.custodyMembership().host(hostId: "host-a"))
        XCTAssertEqual(listed.hostTrustGen, 2)
        XCTAssertEqual(drops.seen, [listed])
        XCTAssertEqual(drops.dropped, ["host-a"])
        XCTAssertNil(try pin("host-a", harness: h))
        XCTAssertEqual(try pin("host-b", harness: h)?.hostTrustGen, 1, "at the listed entry")
    }
    func testAStoredRemovalOfAHostPairedAgainSinceReportsItStaysAndDropsOnlyThisMacsOldPin() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
        try await pairAndPin(["host-a"], harness: h, coordinator: coordinator)
        let managerB = try await addSecondManager(harness: h)
        let drops = dropPins(coordinator, harness: h)
        await h.relay.dropNextAppendReply()
        do { try await coordinator.removeHost("host-a", generation: 1, current: { true }); XCTFail("reply lost") }
        catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .unavailable) }
        XCTAssertEqual(drops.attempts, [], "listed until a read shows otherwise")
        try await pairAsManagerB("host-a", generation: 2, harness: h, managerB: managerB)

        let appends = await h.relay.appends.count
        let prompts = h.ownerRequests.count
        let gone = try await coordinator.removeHost("host-a", generation: 1, current: { true })
        XCTAssertFalse(gone, "paired again since")
        let after = await h.relay.appends.count
        XCTAssertEqual(after, appends)
        XCTAssertEqual(h.ownerRequests.count, prompts)
        XCTAssertNil(try coordinator.pendingHostRemoval())
        let listed = try XCTUnwrap(coordinator.custodyMembership().host(hostId: "host-a"))
        XCTAssertEqual(listed.hostTrustGen, 2)
        XCTAssertEqual(drops.seen, [listed], "decided once, against the listed pairing")
        XCTAssertNil(try pin("host-a", harness: h), "this Mac never verified the new pairing")
    }

    func testCancellingARemovalTheStationStoredStillDropsThePinAtTheNextListRead() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
        try await pairAndPin(["host-a"], harness: h, coordinator: coordinator)
        let drops = dropPins(coordinator, harness: h)
        await h.relay.dropNextAppendReply()
        do { try await coordinator.removeHost("host-a", generation: 1, current: { true }); XCTFail("reply lost") }
        catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .unavailable) }
        XCTAssertTrue(try coordinator.cancelHostRemoval("host-a", generation: 1))
        XCTAssertNil(try coordinator.pendingHostRemoval())
        XCTAssertNotNil(try pin("host-a", harness: h), "the list this Mac committed still holds it")

        _ = try await coordinator.credentialLog()
        XCTAssertNil(try coordinator.custodyMembership().host(hostId: "host-a"))
        XCTAssertEqual(drops.dropped, ["host-a"])
        XCTAssertNil(try pin("host-a", harness: h))
    }

    func testAHostAnotherManagerRemovedLosesThisMacsPinAtTheNextListRead() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
        try await pairAndPin(["host-a", "host-b"], harness: h, coordinator: coordinator)
        let managerB = try await addSecondManager(harness: h)
        let drops = dropPins(coordinator, harness: h)
        try await removeAsManagerB("host-a", harness: h, managerB: managerB)
        XCTAssertNotNil(try pin("host-a", harness: h))

        _ = try await coordinator.credentialLog()
        XCTAssertEqual(drops.dropped, ["host-a"])
        XCTAssertNil(try pin("host-a", harness: h))
        XCTAssertNotNil(try pin("host-b", harness: h))
        XCTAssertNil(try checkpoint(h.store)["hostRemoval"], "this Mac removed nothing")
    }

    func testAPinWithoutAListEntryStaysWhileItsHostIsListedAndGoesOnceItIsNot() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
        for host in ["host-a", "host-b", "host-c"] { try await pairHost(host, harness: h, coordinator: coordinator) }
        for host in ["host-a", "host-b", "host-c", "never-listed"] { try pinWithoutEntry(host, harness: h) }
        let managerB = try await addSecondManager(harness: h)
        let drops = dropPins(coordinator, harness: h)
        XCTAssertEqual(drops.dropped, ["never-listed"])

        try await removeAsManagerB("host-b", harness: h, managerB: managerB)
        try await pairAsManagerB("host-c", generation: 2, harness: h, managerB: managerB)
        _ = try await coordinator.credentialLog()
        XCTAssertEqual(drops.dropped, ["never-listed", "host-b"])
        XCTAssertNotNil(try pin("host-a", harness: h))
        XCTAssertNotNil(try pin("host-c", harness: h), "listed, and no entry to tell its pairing apart")
        _ = try await coordinator.credentialLog()
        XCTAssertEqual(drops.attempts, ["never-listed", "host-b"], "kept pins aren't tried")
    }
    func testAHostRemovalThatLosesItsPlaceIsKeptAsEvidenceAndDraftedOnceMore() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
        try await pairHost("host-a", harness: h, coordinator: coordinator)
        let other = try await addSecondManager(harness: h)

        // manager-b adds a phone just before this Mac's signed removal reaches the Station.
        let stationLog = await h.relay.log
        let raced = RemoteMembershipPublication(log: try XCTUnwrap(stationLog), persist: { _ in })
        let phone = try AtemE2EIdentity(storage: TestAtemStorage(), crypto: TestAtemCryptography()).remotePublicKeys()
        _ = try raced.prepare(actionJSON: recoveryTestJSON(["action": "add", "member": ["device_id": "phone-c", "kind": "native",
            "roles": ["control", "view"], "auth_key": ["alg": "p256", "pub": recoveryTestBase64(phone.signing)],
            "enc_key": ["alg": "x25519", "pub": recoveryTestBase64(phone.encryption)]]]),
            signer: "manager-b", signedAt: AstationRecoveryCoordinator.clock().wallMs)
        let signer = AstationMembershipKeyProvider(identity: other, keyID: "manager-b", publicKey: try other.remotePublicKeys().signing)
        _ = try raced.sign(provider: signer, keyID: "manager-b")
        _ = try raced.relayStored(now: AstationRecoveryCoordinator.clock())
        await h.relay.replaceAtNextAppend(try raced.committedLog())
        let prompts = h.ownerRequests.count

        let removed = try await coordinator.removeHost("host-a", generation: 1, current: { true })
        XCTAssertTrue(removed)
        XCTAssertEqual(h.ownerRequests.count, prompts + 2, "the new draft is confirmed again")
        XCTAssertEqual((try checkpoint(h.store)["supersededHostRemovals"] as? [Any])?.count, 1, "the losing one is kept")
        XCTAssertNil(try coordinator.pendingHostRemoval())
        XCTAssertNil(try coordinator.custodyMembership().host(hostId: "host-a"))
        XCTAssertEqual(try coordinator.custodyMembership().member(deviceId: "phone-c")?.status, .active)
    }

    func testAHostRemovalWhoseLastAttemptLosesToAnotherManagersRemovalDropsThePin() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
        try await pairAndPin(["host-a"], harness: h, coordinator: coordinator)
        let other = try await addSecondManager(harness: h)
        let drops = dropPins(coordinator, harness: h)

        // manager-b stores an entry just before each of this Mac's three attempts; the last removes host-a.
        let signer = AstationMembershipKeyProvider(identity: other, keyID: "manager-b", publicKey: try other.remotePublicKeys().signing)
        func raced(_ log: MembershipLog, _ action: [String: Any]) throws -> MembershipLog {
            let publication = RemoteMembershipPublication(log: log, persist: { _ in })
            _ = try publication.prepare(actionJSON: recoveryTestJSON(action), signer: "manager-b",
                signedAt: AstationRecoveryCoordinator.clock().wallMs)
            _ = try publication.sign(provider: signer, keyID: "manager-b")
            _ = try publication.relayStored(now: AstationRecoveryCoordinator.clock())
            return try publication.committedLog()
        }
        func phone(_ id: String) throws -> [String: Any] {
            let keys = try AtemE2EIdentity(storage: TestAtemStorage(), crypto: TestAtemCryptography()).remotePublicKeys()
            return ["action": "add", "member": ["device_id": id, "kind": "native", "roles": ["control", "view"],
                "auth_key": ["alg": "p256", "pub": recoveryTestBase64(keys.signing)],
                "enc_key": ["alg": "x25519", "pub": recoveryTestBase64(keys.encryption)]]]
        }
        let stationLog = await h.relay.log
        let first = try raced(try XCTUnwrap(stationLog), try phone("phone-c"))
        let second = try raced(first, try phone("phone-d"))
        let third = try raced(second, ["action": "remove_host", "host_id": "host-a"])
        await h.relay.replaceAtAppends([first, second, third])
        let appends = await h.relay.appends.count

        let removed = try await coordinator.removeHost("host-a", generation: 1, current: { true })
        XCTAssertTrue(removed, "another manager's entry removed it")
        let after = await h.relay.appends.count
        XCTAssertEqual(after, appends + 3)
        XCTAssertEqual((try checkpoint(h.store)["supersededHostRemovals"] as? [Any])?.count, 3)
        XCTAssertNil(try coordinator.pendingHostRemoval())
        XCTAssertNil(try coordinator.custodyMembership().host(hostId: "host-a"))
        XCTAssertEqual(drops.dropped, ["host-a"], "dropped once the removal ends")
    }

    func testAPendingHostRemovalIsNamedByTheChangesItBlocksAndKeepsItsDraft() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
        try await pairHost("host-a", harness: h, coordinator: coordinator)
        _ = try await addSecondManager(harness: h)
        h.approve = false
        do { try await coordinator.removeHost("host-a", generation: 1, current: { true }); XCTFail("declined") }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .confirmationRequired) }
        let draft = try XCTUnwrap(try checkpoint(h.store)["publication"] as? Data)
        h.approve = true

        let (commit, reveal, keys) = try await hostAttempt(coordinator, generation: 1, hostID: "host-b")
        do { _ = try await coordinator.prepareHost(commit: commit, reveal: reveal, keys: keys); XCTFail("pending") }
        catch {
            XCTAssertEqual(error as? HostRemovalError, .pending("host-a"))
            XCTAssertTrue(error.localizedDescription.contains("Finish Removing host-a..."))
        }
        XCTAssertEqual(try checkpoint(h.store)["publication"] as? Data, draft, "pairing doesn't replace the draft")
        do { _ = try await coordinator.removableDevices(current: { true }); XCTFail("pending") }
        catch { XCTAssertEqual(error as? HostRemovalError, .pending("host-a")) }
        do { try await coordinator.removeTrustedDevice("manager-b", current: { true }) { XCTFail("pending") }; XCTFail("pending") }
        catch { XCTAssertEqual(error as? HostRemovalError, .pending("host-a")) }
        do { try await coordinator.removeHost("host-b", generation: 1, current: { true }); XCTFail("pending") }
        catch { XCTAssertEqual(error as? HostRemovalError, .pending("host-a")) }
        // Changes that refused any waiting draft now say which one.
        do {
            _ = try await coordinator.startDeviceEnrollment(issuer: "https://auth.dev.agora.build", owner: "login-owner",
                roles: ["control", "view"], current: { true })
            XCTFail("pending")
        } catch { XCTAssertEqual(error as? HostRemovalError, .pending("host-a")) }
        do { try await coordinator.connectAccountSecurity(current: { true }, confirm: { XCTFail("pending"); return false }); XCTFail("pending") }
        catch { XCTAssertEqual(error as? HostRemovalError, .pending("host-a")) }
        let head = try XCTUnwrap(coordinator.committedHead)
        let project = AstationRecoveryCoordinator.HostMessagingChange.createProject(name: "builders", hosts: ["host-a"])
        let collect: AstationRecoveryCoordinator.CollectMembershipCheck = { _, _ in
            XCTFail("pending"); throw RemoteRecoveryError.requiresReview
        }
        do {
            try await coordinator.approveHostMessaging(project, expected: head, collect: collect,
                review: { _ in XCTFail("pending"); return false }, current: { true })
            XCTFail("pending")
        } catch { XCTAssertEqual(error as? HostRemovalError, .pending("host-a")) }
        XCTAssertEqual(try checkpoint(h.store)["publication"] as? Data, draft)

        // And Deny and Revoke names a device removal that waits, as do the others.
        XCTAssertTrue(try coordinator.cancelHostRemoval("host-a", generation: 1))
        await h.relay.failNextAppend()
        do { try await coordinator.removeTrustedDevice("manager-b", current: { true }) {}; XCTFail("not sent") }
        catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .unavailable) }
        do { try await coordinator.removeHost("host-a", generation: 1, current: { true }); XCTFail("pending") }
        catch { XCTAssertEqual(error as? DeviceRemovalError, .otherPending("manager-b")) }
        do {
            _ = try await coordinator.startDeviceEnrollment(issuer: "https://auth.dev.agora.build", owner: "login-owner",
                roles: ["control", "view"], current: { true })
            XCTFail("pending")
        } catch { XCTAssertEqual(error as? DeviceRemovalError, .otherPending("manager-b")) }
        do { try await coordinator.connectAccountSecurity(current: { true }, confirm: { XCTFail("pending"); return false }); XCTFail("pending") }
        catch { XCTAssertEqual(error as? DeviceRemovalError, .otherPending("manager-b")) }
        do {
            try await coordinator.approveHostMessaging(project, expected: head, collect: collect,
                review: { _ in XCTFail("pending"); return false }, current: { true })
            XCTFail("pending")
        } catch { XCTAssertEqual(error as? DeviceRemovalError, .otherPending("manager-b")) }
    }

    func testRemovingANativeDeviceRefusesThisMacAndResumesALostReplyWithoutAskingAgain() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
        _ = try await coordinator.setup()
        do { try await coordinator.removeTrustedDevice("manager-a", current: { true }) { XCTFail("refused first") }; XCTFail("only manager") }
        catch { XCTAssertEqual(error as? RemoteTrustedDeviceRemoval.Refusal, .lastManager) }
        _ = try await addSecondManager(harness: h)
        let devices = try await coordinator.removableDevices(current: { true }).devices
        XCTAssertEqual(devices.map(\.device), ["manager-b"], "this Mac isn't offered")
        do { try await coordinator.removeTrustedDevice("manager-a", current: { true }) { XCTFail("refused first") }; XCTFail("self") }
        catch { XCTAssertEqual(error as? RemoteTrustedDeviceRemoval.Refusal, .thisDevice) }
        do { try await coordinator.removeTrustedDevice("phone-x", current: { true }) { XCTFail("refused first") }; XCTFail("unknown") }
        catch { XCTAssertEqual(error as? RemoteTrustedDeviceRemoval.Refusal, .notListed) }
        let before = await h.relay.appends.count

        do {
            try await coordinator.removeTrustedDevice("manager-b", current: { true }) { throw RemoteRecoveryError.confirmationRequired }
            XCTFail("declined")
        } catch { XCTAssertEqual(error as? RemoteRecoveryError, .confirmationRequired) }
        XCTAssertNil(try checkpoint(h.store)["deviceRemoval"], "an unsigned draft leaves nothing behind")
        XCTAssertNil(try checkpoint(h.store)["publication"])

        var confirmations = 0
        await h.relay.dropNextAppendReply()
        do { try await coordinator.removeTrustedDevice("manager-b", current: { true }) { confirmations += 1 }; XCTFail("reply lost") }
        catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .unavailable) }
        let signed = await h.relay.appends.count
        XCTAssertEqual(signed, before + 1)
        XCTAssertNotNil(try checkpoint(h.store)["deviceRemoval"], "the signed draft is kept")
        do { try await coordinator.removeTrustedDevice("phone-x", current: { true }) { XCTFail("pending") }; XCTFail("another") }
        catch { XCTAssertEqual(error as? DeviceRemovalError, .otherPending("manager-b")) }

        try await coordinator.removeTrustedDevice("manager-b", current: { true }) { XCTFail("asked once") }
        XCTAssertEqual(confirmations, 1)
        XCTAssertFalse(h.ownerRequests.contains { $0.purpose == .remove }, "the explicit confirmation signs")
        let after = await h.relay.appends.count
        XCTAssertEqual(after, signed, "the Station kept the signed removal")
        XCTAssertEqual(try coordinator.custodyMembership().member(deviceId: "manager-b")?.status, .removed)
        XCTAssertNil(try checkpoint(h.store)["deviceRemoval"])
        XCTAssertNil(try checkpoint(h.store)["publication"])
        let remaining = try await coordinator.removableDevices(current: { true })
        XCTAssertNil(remaining.finished)
        XCTAssertTrue(remaining.devices.isEmpty)
    }

    func testARemovalWhoseAnswerWasLostIsFinishedByTheNextListReadOrBeforeThePicker() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
        _ = try await coordinator.setup()
        _ = try await addSecondManager(harness: h)
        _ = try await addNativeMember("phone-c", roles: ["control", "view"], harness: h)
        var confirmations = 0

        // The Station stored it: whatever reads the list next settles it.
        await h.relay.dropNextAppendReply()
        do { try await coordinator.removeTrustedDevice("manager-b", current: { true }) { confirmations += 1 }; XCTFail("reply lost") }
        catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .unavailable) }
        XCTAssertEqual(try coordinator.pendingDeviceRemoval(), "manager-b")
        do { try await coordinator.removeTrustedDevice("phone-c", current: { true }) { XCTFail("pending") }; XCTFail("blocked") }
        catch {
            XCTAssertEqual(error as? DeviceRemovalError, .otherPending("manager-b"))
            XCTAssertTrue(error.localizedDescription.contains("Open Settings > Devices and Security to finish it first."))
        }
        _ = try await coordinator.credentialLog()
        XCTAssertNil(try coordinator.pendingDeviceRemoval())
        XCTAssertNil(try checkpoint(h.store)["publication"])

        // The Station never got it: the picker's list read sends it again first, without asking.
        await h.relay.failNextAppend()
        do { try await coordinator.removeTrustedDevice("phone-c", current: { true }) { confirmations += 1 }; XCTFail("not sent") }
        catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .unavailable) }
        XCTAssertEqual(try coordinator.pendingDeviceRemoval(), "phone-c")
        XCTAssertNotEqual(try coordinator.custodyMembership().member(deviceId: "phone-c")?.status, .removed)
        let sent = await h.relay.appends.count
        let listed = try await coordinator.removableDevices(current: { true })
        XCTAssertEqual(listed.finished?.device, "phone-c")
        XCTAssertEqual(listed.finished?.removed, true)
        XCTAssertTrue(listed.devices.isEmpty)
        let resent = await h.relay.appends.count
        XCTAssertEqual(resent, sent + 1)
        XCTAssertEqual(confirmations, 2, "each removal was confirmed once")
        XCTAssertFalse(h.ownerRequests.contains { $0.purpose == .remove })
        XCTAssertEqual(try coordinator.custodyMembership().member(deviceId: "phone-c")?.status, .removed)
        XCTAssertNil(try coordinator.pendingDeviceRemoval())
        XCTAssertNil(try checkpoint(h.store)["deviceRemoval"])
    }

    func testAFinishedRemovalIsReportedWhenThisMacWasRemovedRightAfter() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
        _ = try await coordinator.setup()
        let other = try await addSecondManager(harness: h)
        _ = try await addNativeMember("phone-c", roles: ["control", "view"], harness: h)
        await h.relay.failNextAppend()
        do { try await coordinator.removeTrustedDevice("phone-c", current: { true }) {}; XCTFail("not sent") }
        catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .unavailable) }

        // manager-b removes this Mac right after the resent removal is stored.
        let sent = await h.relay.appends.last
        let current = await h.relay.log
        let next = try XCTUnwrap(current).snapshot()
        XCTAssertEqual(try next.extend(entries: [XCTUnwrap(sent).entryJson], now: AstationRecoveryCoordinator.clock()).appended, 1)
        let removal = RemoteMembershipPublication(log: next, persist: { _ in })
        _ = try removal.prepare(actionJSON: recoveryTestJSON(["action": "remove", "device_id": "manager-a"]), signer: "manager-b",
            signedAt: AstationRecoveryCoordinator.clock().wallMs)
        let signer = AstationMembershipKeyProvider(identity: other, keyID: "manager-b", publicKey: try other.remotePublicKeys().signing)
        await h.relay.followNextAppend(with: try removal.sign(provider: signer, keyID: "manager-b").entryJson)

        let listed = try await coordinator.removableDevices(current: { true })
        XCTAssertEqual(listed.finished?.device, "phone-c")
        XCTAssertEqual(listed.finished?.removed, true)
        XCTAssertTrue(listed.devices.isEmpty)
        XCTAssertEqual(listed.unavailable as? DeviceRemovalError, .notManager)
        XCTAssertNil(try coordinator.pendingDeviceRemoval())
    }

    /// Another manager's change that ends this Mac's manage role: removing it, or keeping it without manage.
    func testRevokeHostFromAccountAsksAboutTheListedPairingAndRefusesWhatItCannotRevoke() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
        try await pairHost("host-a", generation: 3, harness: h, coordinator: coordinator)
        let log = try coordinator.custodyMembership()
        func decision(_ host: String, _ log: MembershipLog?, account: String = "account-a", mac: String = "manager-a") -> HostRevoke {
            HostRevoke.decision(host: host, log: log, account: account, thisMac: mac)
        }
        XCTAssertEqual(decision("host-a", log), .ready(generation: 3), "the generation is the list's")
        XCTAssertEqual(decision("host-b", log), .refused(HostRevoke.notListed))
        XCTAssertEqual(decision("host-a", nil), .refused(HostRevoke.listUnavailable))
        XCTAssertEqual(decision("host-a", log, account: "account-b"), .refused(HostRevoke.listUnavailable))
        XCTAssertEqual(decision("host-a", log, mac: "manager-x"), .refused(HostRevoke.notManager))

        for change in endsThisMacsManagement {
            let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
            try await pairHost("host-a", harness: h, coordinator: coordinator)
            let other = try await addSecondManager(harness: h)
            try await append(change, harness: h, signer: "manager-b", identity: other)
            let latest = try await coordinator.refreshCustodyMembership()
            XCTAssertEqual(decision("host-a", latest), .refused(HostRevoke.notManager), "\(change)")
        }
    }

    private let endsThisMacsManagement: [[String: Any]] = [
        ["action": "remove", "device_id": "manager-a"],
        ["action": "set_roles", "device_id": "manager-a", "roles": ["control", "view"]]
    ]

    // MARK: Change Access

    private func lastAppendedAction(_ h: RecoveryCoordinatorHarness) async throws -> [String: Any] {
        let entry = await h.relay.appends.last?.entryJson
        let body = try signedObjectInfo(json: XCTUnwrap(entry)).bodyJcs
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])
    }

    func testChangeAccessSignsSetRolesAfterTheConfirmationAndRefusesWhatItCannotChange() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
        _ = try await coordinator.setup()
        _ = try await addNativeMember("phone-c", roles: ["control", "view"], harness: h)
        let refused: [(String, Bool, DeviceAccessChange.Refusal)] = [("manager-a", false, .thisDevice),
            ("phone-x", false, .notListed), ("phone-c", true, .unchanged)]
        for (device, control, refusal) in refused {
            do {
                try await coordinator.changeDeviceAccess(device, control: control, current: { true }) { XCTFail("refused first") }
                XCTFail(device)
            } catch { XCTAssertEqual(error as? DeviceAccessChange.Refusal, refusal, device) }
        }
        let before = await h.relay.appends.count

        do {
            try await coordinator.changeDeviceAccess("phone-c", control: false, current: { true }) {
                throw RemoteRecoveryError.confirmationRequired
            }
            XCTFail("declined")
        } catch { XCTAssertEqual(error as? RemoteRecoveryError, .confirmationRequired) }
        XCTAssertNil(try checkpoint(h.store)["deviceRemoval"], "an unsigned draft leaves nothing behind")
        XCTAssertNil(try checkpoint(h.store)["publication"])
        let unsigned = await h.relay.appends.count
        XCTAssertEqual(unsigned, before, "nothing is sent without the confirmation")

        var confirmations = 0
        try await coordinator.changeDeviceAccess("phone-c", control: false, current: { true }) { confirmations += 1 }
        XCTAssertEqual(confirmations, 1)
        XCTAssertFalse(h.ownerRequests.contains { $0.purpose == .roles }, "the explicit confirmation signs")
        XCTAssertEqual(try coordinator.custodyMembership().member(deviceId: "phone-c")?.roles, ["view"])
        let action = try await lastAppendedAction(h)
        XCTAssertEqual(action["action"] as? String, "set_roles", "the entry the phones sign")
        XCTAssertEqual(action["device_id"] as? String, "phone-c")
        XCTAssertEqual(action["roles"] as? [String], ["view"])
        XCTAssertNil(try checkpoint(h.store)["deviceRemoval"])
        XCTAssertNil(try checkpoint(h.store)["publication"])
        XCTAssertNil(try coordinator.pendingDeviceAccess())

        try await coordinator.changeDeviceAccess("phone-c", control: true, current: { true }) { confirmations += 1 }
        XCTAssertEqual(try coordinator.custodyMembership().member(deviceId: "phone-c")?.roles.sorted(), ["control", "view"])
        XCTAssertFalse(RemoteKeyRotation.due(try coordinator.custodyMembership(), now: AstationRecoveryCoordinator.clock()),
            "no manager lost its role, so the key stays")
        XCTAssertEqual(try coordinator.custodyMembership().member(deviceId: "phone-c")?.status, .active)
    }

    func testChangeAccessOnAManagerTakesManageAwayAndMakesAKeyChangeDue() async throws {
        for control in [true, false] {
            let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
            _ = try await coordinator.setup()
            _ = try await addSecondManager(harness: h)
            let before = try await coordinator.credentialLog()
            XCTAssertFalse(RemoteKeyRotation.due(before, now: AstationRecoveryCoordinator.clock()))
            try await coordinator.changeDeviceAccess("manager-b", control: control, current: { true }) {}
            let log = try coordinator.custodyMembership()
            XCTAssertEqual(log.member(deviceId: "manager-b")?.roles.sorted(), control ? ["control", "view"] : ["view"])
            XCTAssertEqual(log.member(deviceId: "manager-a")?.roles.contains("manage"), true)
            XCTAssertTrue(RemoteKeyRotation.due(log, now: AstationRecoveryCoordinator.clock()),
                "a demotion changes the account key by rule")
        }
    }

    func testChangeAccessIsRefusedOnceThisMacStopsManaging() async throws {
        for change in endsThisMacsManagement {
            let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
            _ = try await coordinator.setup()
            let other = try await addSecondManager(harness: h)
            _ = try await addNativeMember("phone-c", roles: ["control", "view"], harness: h)
            try await append(change, harness: h, signer: "manager-b", identity: other)
            let appends = await h.relay.appends.count
            do {
                try await coordinator.changeDeviceAccess("phone-c", control: false, current: { true }) { XCTFail("refused first") }
                XCTFail("\(change)")
            } catch {
                XCTAssertEqual(error as? DeviceAccessChange.Refusal, .notManager, "\(change)")
                XCTAssertTrue(error.localizedDescription.contains("isn't a manager"))
            }
            let after = await h.relay.appends.count
            XCTAssertEqual(after, appends, "nothing is sent")
            XCTAssertNil(try checkpoint(h.store)["deviceRemoval"])
        }
    }

    func testAnAccessChangeWhoseAnswerWasLostIsFinishedWithoutAskingAgain() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
        _ = try await coordinator.setup()
        _ = try await addSecondManager(harness: h)
        _ = try await addNativeMember("phone-c", roles: ["control", "view"], harness: h)
        var confirmations = 0

        // The Station stored it: whatever reads the list next settles it.
        await h.relay.dropNextAppendReply()
        do { try await coordinator.changeDeviceAccess("phone-c", control: false, current: { true }) { confirmations += 1 }; XCTFail("reply lost") }
        catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .unavailable) }
        XCTAssertEqual(try coordinator.pendingDeviceAccess(), "phone-c")
        XCTAssertNil(try coordinator.pendingDeviceRemoval(), "it isn't a removal")
        do { try await coordinator.removeTrustedDevice("manager-b", current: { true }) { XCTFail("pending") }; XCTFail("blocked") }
        catch {
            XCTAssertEqual(error as? DeviceAccessChange.Refusal, .pending("phone-c"))
            XCTAssertTrue(error.localizedDescription.contains("Open Settings > Devices and Security to finish it first."))
        }
        do { try await coordinator.changeDeviceAccess("phone-c", control: true, current: { true }) { XCTFail("pending") }; XCTFail("another choice") }
        catch { XCTAssertEqual(error as? DeviceAccessChange.Refusal, .pending("phone-c")) }
        _ = try await coordinator.credentialLog()
        XCTAssertNil(try coordinator.pendingDeviceAccess())
        XCTAssertNil(try checkpoint(h.store)["publication"])
        XCTAssertEqual(try coordinator.custodyMembership().member(deviceId: "phone-c")?.roles, ["view"])

        // The Station never got it: Devices sends it again first, without asking.
        await h.relay.failNextAppend()
        do { try await coordinator.changeDeviceAccess("phone-c", control: true, current: { true }) { confirmations += 1 }; XCTFail("not sent") }
        catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .unavailable) }
        XCTAssertEqual(try coordinator.pendingDeviceAccess(), "phone-c")
        XCTAssertEqual(try coordinator.custodyMembership().member(deviceId: "phone-c")?.roles, ["view"])
        let sent = await h.relay.appends.count
        let listed = try await coordinator.removableDevices(current: { true })
        XCTAssertNil(listed.finished, "nothing was removed")
        XCTAssertEqual(listed.access?.device, "phone-c")
        XCTAssertEqual(listed.access?.roles, ["control", "view"])
        XCTAssertEqual(listed.access?.changed, true)
        XCTAssertEqual(listed.devices.map(\.device), ["manager-b", "phone-c"])
        let resent = await h.relay.appends.count
        XCTAssertEqual(resent, sent + 1)
        XCTAssertEqual(confirmations, 2, "each change was confirmed once")
        XCTAssertFalse(h.ownerRequests.contains { $0.purpose == .roles })
        XCTAssertEqual(try coordinator.custodyMembership().member(deviceId: "phone-c")?.roles.sorted(), ["control", "view"])
        XCTAssertNil(try coordinator.pendingDeviceAccess())
        XCTAssertNil(try checkpoint(h.store)["deviceRemoval"])
    }

    func testAnAccessChangeThatLostItsPlaceIsSetAsideAndReportedAsNotChanged() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
        _ = try await coordinator.setup()
        let other = try await addSecondManager(harness: h)
        _ = try await addNativeMember("phone-c", roles: ["control", "view"], harness: h)
        await h.relay.failNextAppend()
        do { try await coordinator.changeDeviceAccess("phone-c", control: false, current: { true }) {}; XCTFail("not sent") }
        catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .unavailable) }
        // Another manager removes the phone first, so the signed change can't apply.
        try await append(["action": "remove", "device_id": "phone-c"], harness: h, signer: "manager-b", identity: other)
        let appends = await h.relay.appends.count

        let listed = try await coordinator.removableDevices(current: { true })
        XCTAssertEqual(listed.access?.device, "phone-c")
        XCTAssertEqual(listed.access?.changed, false)
        XCTAssertNil(listed.finished)
        XCTAssertNil(try coordinator.pendingDeviceAccess())
        XCTAssertNil(try checkpoint(h.store)["publication"])
        XCTAssertNotNil(try checkpoint(h.store)["supersededDeviceRemovals"], "the signed draft is kept as evidence")
        let after = await h.relay.appends.count
        XCTAssertEqual(after, appends, "nothing is sent")
    }

    func testAStoredAccessChangeThatAnotherManagerReplacedIsReportedAsNotChanged() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
        _ = try await coordinator.setup()
        let other = try await addSecondManager(harness: h)
        _ = try await addNativeMember("phone-c", roles: ["control", "view"], harness: h)
        await h.relay.dropNextAppendReply()
        do { try await coordinator.changeDeviceAccess("phone-c", control: false, current: { true }) {}; XCTFail("reply lost") }
        catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .unavailable) }
        // The Station stored it, and another manager then gave the phone its control back.
        try await append(["action": "set_roles", "device_id": "phone-c", "roles": ["control", "view"]], harness: h,
            signer: "manager-b", identity: other)
        let appends = await h.relay.appends.count

        let listed = try await coordinator.removableDevices(current: { true })
        XCTAssertEqual(listed.access?.device, "phone-c")
        XCTAssertEqual(listed.access?.changed, false, "the list shows the other manager's choice")
        XCTAssertNil(try coordinator.pendingDeviceAccess())
        XCTAssertNil(try checkpoint(h.store)["publication"])
        XCTAssertNil(try checkpoint(h.store)["deviceRemoval"])
        XCTAssertEqual(try coordinator.custodyMembership().member(deviceId: "phone-c")?.roles.sorted(), ["control", "view"])
        let after = await h.relay.appends.count
        XCTAssertEqual(after, appends, "nothing is sent")
    }

    func testARemovalStoredWithALostReplyIsReportedAfterThisMacStopsManaging() async throws {
        for change in endsThisMacsManagement {
            let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
            _ = try await coordinator.setup()
            let other = try await addSecondManager(harness: h)
            _ = try await addNativeMember("phone-c", roles: ["control", "view"], harness: h)
            await h.relay.dropNextAppendReply()
            do { try await coordinator.removeTrustedDevice("phone-c", current: { true }) {}; XCTFail("reply lost") }
            catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .unavailable) }
            XCTAssertEqual(try coordinator.pendingDeviceRemoval(), "phone-c")
            try await append(change, harness: h, signer: "manager-b", identity: other)
            let appends = await h.relay.appends.count

            let listed = try await coordinator.removableDevices(current: { true })
            XCTAssertEqual(listed.finished?.device, "phone-c", "\(change)")
            XCTAssertEqual(listed.finished?.removed, true)
            XCTAssertTrue(listed.devices.isEmpty)
            XCTAssertEqual(listed.unavailable as? DeviceRemovalError, .notManager)
            XCTAssertNil(try coordinator.pendingDeviceRemoval())
            let after = await h.relay.appends.count
            XCTAssertEqual(after, appends, "nothing is sent")
        }
    }

    func testAHostRemovalStoredWithALostReplyIsReportedAfterThisMacStopsManaging() async throws {
        for change in endsThisMacsManagement {
            let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
            for host in ["host-a", "host-b"] { try await pairHost(host, harness: h, coordinator: coordinator) }
            let other = try await addSecondManager(harness: h)
            await h.relay.dropNextAppendReply()
            do { try await coordinator.removeHost("host-a", generation: 1, current: { true }); XCTFail("reply lost") }
            catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .unavailable) }
            try await append(change, harness: h, signer: "manager-b", identity: other)
            let appends = await h.relay.appends.count
            let prompts = h.ownerRequests.count

            let removed = try await coordinator.removeHost("host-a", generation: 1, current: { true })
            XCTAssertTrue(removed, "\(change)")
            XCTAssertNil(try coordinator.pendingHostRemoval())
            let after = await h.relay.appends.count
            XCTAssertEqual(after, appends, "nothing is sent")
            XCTAssertEqual(h.ownerRequests.count, prompts)

            // A removal that still has to be written needs the manage role.
            do { try await coordinator.removeHost("host-b", generation: 1, current: { true }); XCTFail("not a manager") }
            catch { XCTAssertEqual(error as? RemoteRecoveryError, .requiresReview) }
            XCTAssertNil(try coordinator.pendingHostRemoval())
        }
    }

    func testASavedRemovalAlreadyAnsweredIsSetAsideUnsignedAgainAndTheArchiveKeepsTheNewest() async throws {
        let h = RecoveryCoordinatorHarness()
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator()
        _ = try await coordinator!.setup()
        _ = try await addSecondManager(harness: h)
        await h.relay.failNextAppend()
        do { try await coordinator!.removeTrustedDevice("manager-b", current: { true }) {}; XCTFail("not sent") }
        catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .unavailable) }
        coordinator = nil

        // A crash after its answer, before the draft was cleared: saved without a request to send.
        var saved = try checkpoint(h.store)
        let stored = await h.relay.log
        let genesis = try XCTUnwrap(stored).genesisHash()
        var answered: Data?
        let publication = try RemoteMembershipPublication(checkpoint: XCTUnwrap(saved["publication"] as? Data),
            accountID: "account-a", genesisHash: genesis, now: AstationRecoveryCoordinator.clock(), persist: { answered = $0 })
        _ = try publication.relayStored(now: AstationRecoveryCoordinator.clock())
        XCTAssertNil(try publication.outstanding())
        XCTAssertFalse(try publication.unsigned())
        saved["publication"] = try XCTUnwrap(answered)
        saved["supersededDeviceRemovals"] = (0..<16).map { Data("evidence-\($0)".utf8) }
        h.store.bytes = try PropertyListSerialization.data(fromPropertyList: saved, format: .binary, options: 0)

        let reloaded = try h.coordinator()
        let appends = await h.relay.appends.count
        let prompts = h.ownerRequests.count
        do { _ = try await reloaded.removableDevices(current: { true }); XCTFail("answered already") }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .requiresReview) }
        let after = await h.relay.appends.count
        XCTAssertEqual(after, appends, "nothing is sent again")
        XCTAssertEqual(h.ownerRequests.count, prompts, "nothing is signed again")
        XCTAssertNil(try reloaded.pendingDeviceRemoval())
        let archived = try XCTUnwrap(try checkpoint(h.store)["supersededDeviceRemovals"] as? [Data])
        XCTAssertEqual(archived.count, 16)
        XCTAssertEqual(archived.first, Data("evidence-1".utf8), "the oldest goes first")
        XCTAssertNotNil(try PropertyListSerialization.propertyList(from: XCTUnwrap(archived.last), format: nil) as? [String: Data])

        let listed = try await reloaded.removableDevices(current: { true })
        XCTAssertNil(listed.finished)
        XCTAssertEqual(listed.devices.map(\.device), ["manager-b"], "it is still trusted")
        var confirmations = 0
        try await reloaded.removeTrustedDevice("manager-b", current: { true }) { confirmations += 1 }
        XCTAssertEqual(confirmations, 1, "a new removal is confirmed again")
        XCTAssertEqual(try reloaded.custodyMembership().member(deviceId: "manager-b")?.status, .removed)
    }

    func testAMacRemovedFromTheListIsPointedToAnotherManagerOrTheRecoveryKit() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
        _ = try await coordinator.setup()
        let other = try await addSecondManager(harness: h)
        try await append(["action": "remove", "device_id": "manager-a"], harness: h, signer: "manager-b", identity: other)
        do { _ = try await coordinator.removableDevices(current: { true }); XCTFail("removed") }
        catch {
            XCTAssertEqual(error as? DeviceRemovalError, .notManager)
            XCTAssertTrue(error.localizedDescription.contains("Settings > Devices and Security > Recovery"))
        }
    }

    func testARetriedRemovalKeepsAHostPairedAgainAfterItsLostReply() async throws {
        let h = RecoveryCoordinatorHarness()
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator()
        let (commit, reveal, keys) = try await hostAttempt(coordinator!, generation: 1)
        let draft = try await coordinator!.prepareHost(commit: commit, reveal: reveal, keys: keys)
        _ = try await coordinator!.commitHost(request: draft, confirmedAt: AstationRecoveryCoordinator.clock().monoMs, current: { true })
        let otherStore = RecoveryMemoryCheckpoint()
        otherStore.bytes = h.store.bytes

        await h.relay.dropNextAppendReply()
        do { try await coordinator!.removeHost("host-a", generation: 1, current: { true }); XCTFail("reply lost") }
        catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .unavailable) }
        XCTAssertNotNil(try coordinator!.pendingHostRemoval())
        coordinator = nil

        // Another manager's copy sees the stored removal and pairs the host again before this one retries.
        var otherManager: AstationRecoveryCoordinator? = try h.coordinator(checkpointStore: otherStore)
        let (repair, repairReveal, repairKeys) = try await hostAttempt(otherManager!, generation: 2)
        let repairDraft = try await otherManager!.prepareHost(commit: repair, reveal: repairReveal, keys: repairKeys)
        _ = try await otherManager!.commitHost(request: repairDraft, confirmedAt: AstationRecoveryCoordinator.clock().monoMs,
            current: { true })
        otherManager = nil
        let appended = await h.relay.appends.count

        coordinator = try h.coordinator()
        let removed = try await coordinator!.removeHost("host-a", generation: 1, current: { true })
        XCTAssertFalse(removed, "paired again since the removal: it stays, and so does its pin")
        XCTAssertNil(try coordinator!.pendingHostRemoval())
        let after = await h.relay.appends.count
        XCTAssertEqual(after, appended)
        XCTAssertEqual(try coordinator!.channelMembership(hostID: "host-a").host(hostId: "host-a")?.hostTrustGen, 2)
    }

    func testHostRetryRejectsSameGenerationBeforeDraftAndAcceptsHigherGenerationWithoutRemoval() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
        let (commit, reveal, keys) = try await hostAttempt(coordinator, generation: 1)
        let first = try await coordinator.prepareHost(commit: commit, reveal: reveal, keys: keys)
        _ = try await coordinator.commitHost(request: first, confirmedAt: AstationRecoveryCoordinator.clock().monoMs, current: { true })
        let count = await h.relay.appends.count
        let (retry, retryReveal, retryKeys) = try await hostAttempt(coordinator, generation: 1)
        do { _ = try await coordinator.prepareHost(commit: retry, reveal: retryReveal, keys: retryKeys); XCTFail("duplicate generation") }
        catch { XCTAssertTrue(error is AstationHostEnrollmentError) }
        XCTAssertNil(try checkpoint(h.store)["publication"])
        let afterRefusal = await h.relay.appends.count
        XCTAssertEqual(count, afterRefusal)
        let (replacement, replacementReveal, replacementKeys) = try await hostAttempt(coordinator, generation: 2)
        let draft = try await coordinator.prepareHost(commit: replacement, reveal: replacementReveal, keys: replacementKeys)
        _ = try await coordinator.commitHost(request: draft, confirmedAt: AstationRecoveryCoordinator.clock().monoMs, current: { true })
        let log = try coordinator.channelMembership(hostID: "host-a")
        XCTAssertEqual(log.host(hostId: "host-a")?.hostTrustGen, 2)
        XCTAssertEqual(log.host(hostId: "host-a")?.hostKey.raw, replacementReveal.hostChannelPublicKey)
        _ = try replacementKeys.remote().membershipEntries(log: log, managerID: "manager-a", commit: replacement, reveal: replacementReveal)
    }

    func testHostPairingPublishesBothReviewedBodiesAndRetriesOnlyTheSignedKey() async throws {
        let h = RecoveryCoordinatorHarness()
        let coordinator = try h.coordinator(authorizeNewMembership: { request, log in
            XCTAssertEqual(request.purpose, .hostEncKey)
            XCTAssertEqual(log.host(hostId: "host-a")?.hostTrustGen, 1)
        })
        let (commit, reveal, keys) = try await hostAttempt(coordinator, generation: 1)
        let approval = try await coordinator.prepareHostApproval(commit: commit, reveal: reveal, keys: keys)
        XCTAssertTrue(approval.includesEncryptionKey)
        XCTAssertEqual(approval.review.keyID, try encKid(encKey: reveal.hostEncryptionKey.publicKey))
        let before = await h.relay.appends.count
        await h.relay.dropAppendReply(number: before + 2)
        let prompts = h.ownerRequests.count
        let chain = try await coordinator.commitHost(approval: approval,
            confirmedAt: AstationRecoveryCoordinator.clock().monoMs, current: { true })
        let appends = Array(await h.relay.appends.dropFirst(before))
        XCTAssertEqual(appends.count, 3)
        XCTAssertEqual(appends.suffix(2).first, appends.last)
        let bodies = try chain.suffix(2).map { try signedObjectInfo(json: $0).bodyJcs }
        XCTAssertEqual(bodies, [try XCTUnwrap(approval.review.addHost.bodyJson), try XCTUnwrap(approval.review.encryptionKey.bodyJson)])
        XCTAssertEqual(h.ownerRequests.count, prompts)
        XCTAssertNil(try checkpoint(h.store)["pendingPairingKey"])
        _ = try keys.remote().membershipEntries(log: coordinator.channelMembership(hostID: "host-a"),
            managerID: "manager-a", commit: commit, reveal: reveal)
    }

    func testClosedOrChangedVerifierGateCompletesPairingWithOnlyTheHostEntry() async throws {
        for installed in [false, true] {
            let h = RecoveryCoordinatorHarness()
            let gate: ((SignRequest, MembershipLog) throws -> Void)? = installed
                ? { _, _ in throw RemoteVerifierGateError.unconfirmedVerifiers } : nil
            let coordinator = try h.coordinator(authorizeNewMembership: gate)
            let (commit, reveal, keys) = try await hostAttempt(coordinator, generation: 1)
            let approval = try await coordinator.prepareHostApproval(commit: commit, reveal: reveal, keys: keys)
            XCTAssertEqual(approval.includesEncryptionKey, installed)
            let chain = try await coordinator.commitHost(approval: approval, confirmedAt: AstationRecoveryCoordinator.clock().monoMs,
                current: { true })
            XCTAssertEqual(try signedObjectInfo(json: XCTUnwrap(chain.last)).bodyJcs, approval.review.addHost.bodyJson)
            let log = try coordinator.channelMembership(hostID: "host-a")
            XCTAssertNil(log.hostEncKey(hostId: "host-a"))
            XCTAssertEqual(try keys.remote().membershipEntries(log: log, managerID: "manager-a", commit: commit, reveal: reveal), chain)
        }
    }

    func testMessagingKeysAndTwoHostProjectUseLiveReportsAndExactOwnerReview() async throws {
        let origin = "https://configured.example"
        let h = RecoveryCoordinatorHarness()
        let coordinator = try h.coordinator(confirmVerifierRoster: { _ in true }, confirmProcessRoster: { true })
        await h.relay.setMessagingEnrollment(true)
        let mailbox = ApprovalReportMailbox(station: h.relay)
        var hostChannels = [String: Set<UUID>]()
        let collect: AstationRecoveryCoordinator.CollectMembershipCheck = { request, log in
            try await coordinator.hostMembershipVerifier(request: request, log: log, portal: nil, current: { true },
                channels: { _, _ in hostChannels }, transport: { target, active in
                    XCTAssertEqual(target, origin)
                    XCTAssertTrue(active())
                    return mailbox
                }, waitForReport: {})
        }
        var keys: [String: RemotePairingHostKey] = [:]
        for id in ["truck", "genie"] {
            let (commit, reveal, verifyKeys) = try await hostAttempt(coordinator, generation: 1, hostID: id)
            let approval = try await coordinator.prepareHostApproval(commit: commit, reveal: reveal, keys: verifyKeys,
                collectVerifierReports: true)
            let chain = try await coordinator.commitHost(approval: approval, confirmedAt: AstationRecoveryCoordinator.clock().monoMs,
                collect: collect, current: { true })
            XCTAssertEqual(try signedObjectInfo(json: XCTUnwrap(chain.last)).bodyJcs, approval.review.addHost.bodyJson)
            keys[id] = reveal.hostEncryptionKey
            hostChannels[id] = [UUID()]
        }
        await h.relay.setVerifierConnection(1)
        _ = try await coordinator.hostSenderMembership(checkMessagingStation: true)
        XCTAssertTrue(coordinator.hostMessagingEnrollmentAvailable)
        XCTAssertFalse(coordinator.sdkVerifierEnrollmentAvailable)
        let roster = try await coordinator.prepareStationVerifierRoster(current: { true })
        try await coordinator.acceptStationVerifierRoster(roster, current: { true })
        func reviewProcesses() async throws {
            let review = try await coordinator.prepareProcessReview(member: coordinator.managerID, current: { true })
            try await coordinator.acceptProcessReview(review, lines: ["truck " + verifierReportProcess()], current: { true })
        }
        let unreviewed = try coordinator.channelMembership(hostID: "truck")
        do {
            try await coordinator.approveHostMessaging(.enrollKey(host: "truck", key: XCTUnwrap(keys["truck"])),
                expected: unreviewed.head(), collect: collect,
                review: { _ in XCTFail("review shown without a process review"); return false }, current: { true })
            XCTFail("signed without a current process review")
        } catch let error as AstationRecoveryCoordinator.ProcessReviewsRequired {
            XCTAssertEqual(error, .init(revision: unreviewed.head().seq, members: [coordinator.managerID]))
        }
        for id in ["truck", "genie"] {
            try await reviewProcesses()
            let log = try coordinator.channelMembership(hostID: id)
            let key = try XCTUnwrap(keys[id])
            let before = try XCTUnwrap(HostSenderAccessWindowController.senderRows(log: log).first { $0.hostID == id })
            XCTAssertEqual(before.enrollment, "Needs messaging key")
            XCTAssertFalse(before.hasMessagingKey)
            var reviewed: SignRequest?
            try await coordinator.approveHostMessaging(.enrollKey(host: id, key: key), expected: log.head(), collect: collect,
                review: { reviewed = $0; return true }, current: { true })
            XCTAssertEqual(h.ownerRequests.last, reviewed)
            XCTAssertEqual(reviewed?.purpose, .hostEncKey)
            let latest = try coordinator.channelMembership(hostID: id)
            XCTAssertEqual(latest.hostEncKey(hostId: id)?.current.encKid, try encKid(encKey: key.publicKey))
            let enrolledKey = try XCTUnwrap(HostSenderAccessWindowController.senderRows(log: latest).first { $0.hostID == id })
            XCTAssertEqual(enrolledKey.enrollment, "Needs project")
            XCTAssertTrue(enrolledKey.hasMessagingKey)
        }
        let serviceKey = P256.Signing.PrivateKey().publicKey.x963Representation
        try await append(["action": "add", "member": ["device_id": "service-test", "kind": "service", "roles": ["service"],
            "auth_key": ["alg": "p256", "pub": recoveryTestBase64(serviceKey)],
            "scope": ["hosts": ["truck"], "ops": ["view"]],
            "expires_at": AstationRecoveryCoordinator.clock().wallMs + 600_000]], harness: h)
        try await reviewProcesses()
        let head = try coordinator.channelMembership(hostID: "truck").head()
        let project = AstationRecoveryCoordinator.HostMessagingChange.createProject(name: "builders", hosts: ["truck", "genie"])
        let prior = await h.relay.appends.count
        do {
            try await coordinator.approveHostMessaging(project, expected: head, collect: collect,
                review: { _ in XCTFail("must establish service custody before review"); return true }, current: { true })
            XCTFail("a service without verified custody must hold signing")
        } catch { XCTAssertEqual(error as? RemoteVerifierGateError, .unconfirmedVerifiers) }
        await mailbox.setManagedKey(PublicKeyData(alg: .p256, raw: serviceKey))
        h.ownerConfirmation = { _ in
            await h.relay.setMessagingEnrollment(false)
            return true
        }
        do {
            try await coordinator.approveHostMessaging(project, expected: head, collect: collect,
                review: { _ in true }, current: { true })
            XCTFail("A Station which withdrew enrollment during owner confirmation must hold the new signature")
        } catch { XCTAssertEqual(error as? RemoteRecoveryError, .requiresReview) }
        _ = try await coordinator.hostSenderMembership(checkMessagingStation: true)
        XCTAssertFalse(coordinator.hostMessagingEnrollmentAvailable)
        h.ownerConfirmation = nil
        await h.relay.setMessagingEnrollment(true)
        do {
            try await coordinator.approveHostMessaging(project, expected: head, collect: collect, review: { _ in
                hostChannels["genie"] = [UUID()]
                return true
            }, current: { true })
            XCTFail("a changed host connection must retire the review")
        } catch { XCTAssertEqual(error as? RemoteVerifierGateError, .staleConnection) }
        let after = await h.relay.appends.count
        XCTAssertEqual(after, prior)
        h.ownerConfirmation = { _ in
            await h.relay.setVerifierConnection(2)
            return true
        }
        do {
            try await coordinator.approveHostMessaging(project, expected: head, collect: collect,
                review: { _ in true }, current: { true })
            XCTFail("a Station replica replacement must retire the review")
        } catch { XCTAssertEqual(error as? RemoteVerifierGateError, .unconfirmedVerifiers) }
        h.ownerConfirmation = nil
        await h.relay.dropAppendReply(number: prior + 1)
        try await coordinator.approveHostMessaging(project, expected: head, collect: collect,
            review: { request in XCTAssertEqual(request.purpose, .project); return true }, current: { true })
        let latest = try coordinator.channelMembership(hostID: "truck")
        XCTAssertEqual(latest.projects(), [ProjectInfo(name: "builders", hosts: ["genie", "truck"], members: ["genie", "truck"],
            ops: ["message", "notify", "prompt"])])
        let rows = try HostSenderAccessWindowController.senderRows(log: latest)
        XCTAssertEqual(rows.map(\.enrollment), ["Enrolled", "Enrolled"])
        for row in rows {
            XCTAssertEqual(row.projects, ["builders"])
            XCTAssertTrue(row.details(session: .disconnected).contains("no verified connection"))
            XCTAssertTrue(row.details(session: .canOpen).contains("Open a session"))
            XCTAssertTrue(row.details(session: .observed(.init(state: .unavailable, observedAt: Date()))).contains("unavailable"))
            XCTAssertTrue(row.details(session: .observed(.init(state: .advertised, observedAt: Date()))).contains("advertises host messaging"))
        }
        let attempts = Array(await h.relay.appends.dropFirst(prior))
        XCTAssertEqual(attempts.count, 2)
        XCTAssertEqual(attempts.first, attempts.last)

        let grant = try XCTUnwrap(latest.projects().first)
        let reduce = AstationRecoveryCoordinator.HostMessagingChange.restrictProject(grant,
            hosts: Set(grant.members), operations: ["message"])
        try await reviewProcesses()
        try await coordinator.approveHostMessaging(reduce, expected: latest.head(), collect: collect,
            review: { $0.purpose == .project }, current: { true })
        let restricted = try await coordinator.hostSenderMembership()
        let remaining = try XCTUnwrap(restricted.projects().first)
        XCTAssertEqual(remaining.ops, ["message"])
        XCTAssertThrowsError(try AstationRecoveryCoordinator.HostMessagingChange.removeProject(grant)
            .action(log: restricted, signedAt: AstationRecoveryCoordinator.clock().wallMs))
        try await reviewProcesses()
        let beforeRemove = await h.relay.appends.count
        let remove = AstationRecoveryCoordinator.HostMessagingChange.removeProject(remaining)
        do {
            try await coordinator.approveHostMessaging(remove, expected: restricted.head(), collect: collect,
                review: { _ in false }, current: { true })
            XCTFail("Cancelling project removal must keep the grant")
        } catch { XCTAssertEqual(error as? RemoteRecoveryError, .confirmationRequired) }
        let stillStored = await h.relay.appends.count
        XCTAssertEqual(stillStored, beforeRemove)
        await h.relay.dropAppendReply(number: beforeRemove + 1)
        var removalReview: SignRequest?
        try await coordinator.approveHostMessaging(remove, expected: restricted.head(), collect: collect,
            review: { removalReview = $0; return true }, current: { true })
        XCTAssertEqual(removalReview?.purpose, .project)
        XCTAssertEqual(h.ownerRequests.last, removalReview)
        let removed = try await coordinator.hostSenderMembership()
        XCTAssertTrue(removed.projects().isEmpty)
        XCTAssertEqual(try signedObjectInfo(json: XCTUnwrap(removed.entries().last)).bodyJcs, removalReview?.bodyJson)
        let retries = Array(await h.relay.appends.dropFirst(beforeRemove))
        XCTAssertEqual(retries.count, 2)
        XCTAssertEqual(retries.first, retries.last)
    }

    func testMessagingProjectRestrictionCanOnlyReduceEffectiveMembershipAndPermissions() {
        let grant = ProjectInfo(name: "builders", hosts: ["genie", "removed", "truck", "vm"],
            members: ["genie", "truck", "vm"], ops: ["message", "notify", "prompt"])
        let validate = AstationRecoveryCoordinator.HostMessagingChange.restrictionProblem
        XCTAssertNil(validate(grant, ["genie", "truck"], Set(grant.ops)))
        XCTAssertNil(validate(grant, Set(grant.members), ["message"]))
        XCTAssertNotNil(validate(grant, ["removed", "truck"], ["message"]))
        XCTAssertNotNil(validate(grant, Set(grant.members), ["launch"]))
        XCTAssertNotNil(validate(grant, ["truck"], ["message"]))
        XCTAssertNotNil(validate(grant, Set(grant.members), []))
        XCTAssertNotNil(validate(grant, Set(grant.members), ["message", "notify"]))
        XCTAssertNotNil(validate(grant, Set(grant.members), Set(grant.ops)))
    }

    func testMessagingEnrollmentNeedsAKeyedPeerWithSharedTaskPermission() async throws {
        let h = RecoveryCoordinatorHarness()
        let coordinator = try h.coordinator(authorizeNewMembership: { _, _ in })
        for id in ["truck", "genie"] {
            let (commit, reveal, keys) = try await hostAttempt(coordinator, generation: 1, hostID: id)
            let approval = try await coordinator.prepareHostApproval(commit: commit, reveal: reveal, keys: keys)
            _ = try await coordinator.commitHost(approval: approval, confirmedAt: AstationRecoveryCoordinator.clock().monoMs,
                current: { true })
        }
        try await append(["action": "add_host", "host": ["host_id": "keyless", "host_trust_gen": 1,
            "host_key": ["alg": "ed25519", "pub": recoveryTestBase64(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)]]], harness: h)
        func project(_ name: String, _ peer: String, ops: [String]) async throws {
            try await append(["action": "project_set", "project": ["name": name, "hosts": [peer, "truck"].sorted(), "ops": ops]],
                harness: h, authorizeNewMembership: { _ in })
        }
        func truck() async throws -> HostSenderAccessWindowController.Row {
            let log = try await coordinator.hostSenderMembership()
            return try XCTUnwrap(HostSenderAccessWindowController.senderRows(log: log).first { $0.hostID == "truck" })
        }
        try await project("partial", "genie", ops: ["message", "prompt"])
        try await project("other", "keyless", ops: ["message", "notify", "prompt"])
        var row = try await truck()
        XCTAssertEqual(row.projects, ["other", "partial"])
        XCTAssertEqual(row.enrollment, "Needs messaging peer")
        XCTAssertTrue(row.details(session: .observed(.init(state: .advertised, observedAt: Date()))).contains("Two-way messaging requires"))

        try await project("partial", "genie", ops: ["message", "notify", "prompt"])
        row = try await truck()
        XCTAssertEqual(row.enrollment, "Enrolled")
        let revoke = try hostSenderRevokeAction(hostId: "genie", interruptRunning: false,
            signedAt: AstationRecoveryCoordinator.clock().wallMs)
        try await append(try XCTUnwrap(JSONSerialization.jsonObject(with: Data(revoke.utf8)) as? [String: Any]),
            harness: h, authorizeNewMembership: { _ in })
        row = try await truck()
        XCTAssertEqual(row.enrollment, "Needs messaging peer")
    }

    func testPairingKeyRecoversAfterBothResponsesAreLostAndTheManagerRestarts() async throws {
        let h = RecoveryCoordinatorHarness()
        var manager: AstationRecoveryCoordinator? = try h.coordinator(authorizeNewMembership: { _, _ in })
        let (commit, reveal, keys) = try await hostAttempt(try XCTUnwrap(manager), generation: 1)
        let approval = try await XCTUnwrap(manager).prepareHostApproval(commit: commit, reveal: reveal, keys: keys)
        let before = await h.relay.appends.count
        await h.relay.dropAppendReply(number: before + 2)
        await h.relay.dropAppendReply(number: before + 3)
        let chain = try await XCTUnwrap(manager).commitHost(approval: approval,
            confirmedAt: AstationRecoveryCoordinator.clock().monoMs, current: { true })
        XCTAssertEqual(try signedObjectInfo(json: XCTUnwrap(chain.last)).bodyJcs, approval.review.addHost.bodyJson)
        XCTAssertNotNil(try checkpoint(h.store)["pendingPairingKey"])
        manager = nil
        let resumed = try h.coordinator(authorizeNewMembership: { _, _ in XCTFail("A stored key must never be signed again") })
        let recovered = try await resumed.hostSenderMembership()
        XCTAssertEqual(try signedObjectInfo(json: XCTUnwrap(recovered.entries().last)).bodyJcs, approval.review.encryptionKey.bodyJson)
        XCTAssertNil(try checkpoint(h.store)["pendingPairingKey"])
        let count = await h.relay.appends.count
        XCTAssertEqual(count, before + 3)
    }

    func testHostHigherGenerationReconcilesLostCommittedReplyAcrossRestart() async throws {
        let h = RecoveryCoordinatorHarness()
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator()
        let (commit, reveal, keys) = try await hostAttempt(coordinator!, generation: 1)
        let first = try await coordinator!.prepareHost(commit: commit, reveal: reveal, keys: keys)
        await h.relay.dropNextAppendReply()
        do { _ = try await coordinator!.commitHost(request: first, confirmedAt: AstationRecoveryCoordinator.clock().monoMs, current: { true }); XCTFail("lost reply") }
        catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .unavailable) }
        coordinator = nil
        coordinator = try h.coordinator()
        let (replacement, replacementReveal, replacementKeys) = try await hostAttempt(coordinator!, generation: 2)
        let draft = try await coordinator!.prepareHost(commit: replacement, reveal: replacementReveal, keys: replacementKeys)
        _ = try await coordinator!.commitHost(request: draft, confirmedAt: AstationRecoveryCoordinator.clock().monoMs, current: { true })
        XCTAssertEqual(try coordinator!.channelMembership(hostID: "host-a").host(hostId: "host-a")?.hostTrustGen, 2)
        XCTAssertNil(try checkpoint(h.store)["publication"])
    }

    func testHostHigherGenerationPreservesEvidenceOfInvalidSignedDuplicate() async throws {
        let h = RecoveryCoordinatorHarness()
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator()
        let (commit, reveal, keys) = try await hostAttempt(coordinator!, generation: 1)
        let first = try await coordinator!.prepareHost(commit: commit, reveal: reveal, keys: keys)
        _ = try await coordinator!.commitHost(request: first, confirmedAt: AstationRecoveryCoordinator.clock().monoMs, current: { true })
        let log = try coordinator!.channelMembership(hostID: "host-a")
        var pendingCheckpoint: Data?
        var invalid: RemoteMembershipPublication? = RemoteMembershipPublication(log: log, persist: { pendingCheckpoint = $0 })
        let body = try invalid!.prepareHost(commit: commit, hostChannelKey: PublicKeyData(alg: .ed25519, raw: reveal.hostChannelPublicKey),
            signer: "manager-a", signedAt: AstationRecoveryCoordinator.clock().wallMs)
        let provider = AstationMembershipKeyProvider(identity: h.identity, keyID: "manager-a", publicKey: try h.identity.remotePublicKeys().signing)
        _ = try invalid!.sign(provider: provider, keyID: "manager-a")
        invalid = nil
        coordinator = nil
        var stored = try checkpoint(h.store)
        stored["publication"] = try XCTUnwrap(pendingCheckpoint)
        stored["hostBody"] = body
        h.store.bytes = try PropertyListSerialization.data(fromPropertyList: stored, format: .binary, options: 0)
        coordinator = try h.coordinator()
        let (replacement, replacementReveal, replacementKeys) = try await hostAttempt(coordinator!, generation: 2)
        let draft = try await coordinator!.prepareHost(commit: replacement, reveal: replacementReveal, keys: replacementKeys)
        _ = try await coordinator!.commitHost(request: draft, confirmedAt: AstationRecoveryCoordinator.clock().monoMs, current: { true })
        XCTAssertEqual((try checkpoint(h.store)["supersededHostPublications"] as? [Data])?.count, 1)
        XCTAssertEqual(try coordinator!.channelMembership(hostID: "host-a").host(hostId: "host-a")?.hostTrustGen, 2)
    }

    func testAccountSecurityRequiresExplicitSetupAndSavedKit() async throws {
        let h = RecoveryCoordinatorHarness()
        let coordinator = try h.coordinator()
        XCTAssertFalse(try coordinator.securitySetupComplete)
        do { _ = try await coordinator.serviceMembership(); XCTFail("uninitialized account admitted a service") }
        catch { XCTAssertTrue(h.ownerRequests.isEmpty); XCTAssertTrue(h.savedKits.isEmpty) }
        h.save = false
        do { _ = try await coordinator.setup(); XCTFail("unsaved kit completed setup") }
        catch { XCTAssertFalse(try coordinator.securitySetupComplete) }
        h.save = true
        _ = try await coordinator.setup()
        XCTAssertTrue(try coordinator.securitySetupComplete)
        let entries = try await coordinator.serviceMembership().entries()
        XCTAssertFalse(entries.isEmpty)
    }

    func testResumedSetupAndLaterExportsUseVerifiedConfiguredRelay() async throws {
        let h = RecoveryCoordinatorHarness()
        h.save = false
        do { _ = try await h.coordinator().setup(); XCTFail("unsaved kit completed setup") }
        catch { XCTAssertEqual(error.localizedDescription, AtemIdentityError.recoveryNotSaved.localizedDescription) }
        let original = try RemoteRecoveryKit(text: XCTUnwrap(h.savedKits.first))
        let previousBootstrap = try XCTUnwrap(checkpoint(h.store)["bootstrap"] as? Data)
        h.save = true
        let relay = "https://new-station.example"
        let resumed = try await h.coordinator(relayURL: relay).setup()
        let saved = try RemoteRecoveryKit(text: XCTUnwrap(h.savedKits.last))
        XCTAssertEqual(resumed.relayURL, relay)
        XCTAssertEqual(saved, resumed)
        XCTAssertEqual(resumed.genesisHash, original.genesisHash)
        XCTAssertEqual(resumed.recoveryKey, original.recoveryKey)
        XCTAssertEqual(resumed.text().replacingOccurrences(of: relay, with: original.relayURL), original.text())
        XCTAssertEqual(h.ownerRequests.filter { $0.purpose == .genesis }.count, 1)
        let before = try XCTUnwrap(PropertyListSerialization.propertyList(from: previousBootstrap, format: nil) as? [String: Any])
        let current = try XCTUnwrap(checkpoint(h.store)["bootstrap"] as? Data)
        let after = try XCTUnwrap(PropertyListSerialization.propertyList(from: current, format: nil) as? [String: Any])
        XCTAssertEqual(before["body"] as? String, after["body"] as? String)
        XCTAssertEqual(before["entry"] as? String, after["entry"] as? String)
        XCTAssertEqual(after["relayURL"] as? String, original.relayURL)
        let exported = try await h.coordinator(relayURL: "https://third-station.example").exportedKit()
        XCTAssertEqual(exported.relayURL, "https://third-station.example")
        XCTAssertEqual(exported.genesisHash, original.genesisHash)
        XCTAssertEqual(h.savedKits.count, 2, "Exporting a routing hint must not create another kit-saving acknowledgment")
    }

    func testRelayHintIsNotExportedWhenConfiguredStationCannotConfirmHistory() async throws {
        let h = RecoveryCoordinatorHarness()
        let original = try await h.coordinator().setup()
        let bootstrap = try XCTUnwrap(checkpoint(h.store)["bootstrap"] as? Data)
        let approvals = h.ownerRequests.count
        await h.relay.setEntriesUnavailable(true)
        do {
            _ = try await h.coordinator(relayURL: "https://unavailable-station.example").exportedKit()
            XCTFail("unavailable Station was exported as the recovery destination")
        } catch { XCTAssertTrue(error is RemoteRecoveryTransportError) }
        XCTAssertEqual(h.savedKits.count, 1)
        XCTAssertEqual(h.ownerRequests.count, approvals)
        XCTAssertEqual(try checkpoint(h.store)["bootstrap"] as? Data, bootstrap)
        await h.relay.setEntriesUnavailable(false)
        let retried = try await h.coordinator().exportedKit()
        XCTAssertEqual(retried, original)
    }

    private func service(_ coordinator: AstationRecoveryCoordinator, sessions: [String]? = nil,
                         projects: [String]? = nil, operations: [String] = ["prompt", "view"],
                         stationKey: P256.Signing.PublicKey? = nil, deviceID: String = "service-test") async throws -> RemoteServiceApproval {
        let log = try await coordinator.serviceMembership()
        let time = AstationRecoveryCoordinator.clock()
        var scope: [String: Any] = ["hosts": ["host-a"], "ops": operations]
        if let sessions { scope["sessions"] = sessions }
        if let projects { scope["projects"] = projects }
        let action: [String: Any] = ["action": "add", "member": ["device_id": deviceID, "kind": "service", "roles": ["service"],
            "auth_key": stationKey.map { ["alg": "p256", "pub": recoveryTestBase64($0.x963Representation)] }
                ?? ["alg": "ed25519", "pub": recoveryTestBase64(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)],
            "scope": scope, "expires_at": time.wallMs + 600_000]]
        return try RemoteServiceApproval(operationID: UUID().uuidString, integrationID: "i-01234567890123456789012345",
            issuer: "https://auth.example", ownerAccount: "ab01234567890123456789012345", stationOrigin: "https://configured.example",
            bodyJSON: log.draftEntry(signer: "manager-a", signedAt: time.wallMs, actionJson: recoveryTestJSON(action)),
            log: log, managerID: "manager-a", now: time)
    }

    private func portal(_ http: AccountOIDCHTTP) throws -> PortalIntegrationHTTP {
        let config = try AccountOIDCConfiguration(issuer: "https://auth.example", clientID: "astation", resource: "https://portal.example",
            requiredScope: "integrations:read", additionalScopes: ["integrations:approve"])
        return try PortalIntegrationHTTP(configuration: config, portalOrigin: "https://portal.example",
            ownerAccount: "ab01234567890123456789012345", http: http, accessToken: { "test-only-token" })
    }

    func testIntegrationApprovalRetainsSelectionAndVerifiedScopeWhenReopened() async throws {
        _ = NSApplication.shared
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator(), transport = ServiceApprovalPortal()
        _ = try await coordinator.setup()
        let approval = try await service(coordinator, sessions: ["ses-aaaaaaaaaaaa"])
        let portal = try portal(transport)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = "Astation.integration-reopen.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let settings = try AccountServiceSettings(portalURL: "https://portal.example", issuer: "https://auth.example",
            clientID: "astation", resource: "https://portal.example")
        let hub = AstationHubManager(skipProjectLoad: true,
            deviceSessionStore: SessionStore(storageURL: directory.appendingPathComponent("devices")),
            relayIdentityRepairDefaults: defaults, atemE2EIdentity: h.identity,
            sessionJournal: AtemSessionJournal(), portalSettings: settings, accountDefaults: defaults)
        hub._testRelayUrlOverride = "https://configured.example"
        let controller = IntegrationApprovalViewController(hub: hub)
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let views = descendants(controller.view)
        let picker = try XCTUnwrap(views.compactMap { $0 as? NSPopUpButton }.first)
        func button(_ title: String) throws -> NSButton {
            try XCTUnwrap(descendants(controller.view).compactMap { $0 as? NSButton }.first { $0.title == title })
        }
        let approve = try button("Approve on This Mac…"), review = try button("Review Access")
        let load = try button("Load Requests")
        let sessions = try XCTUnwrap(views.compactMap { $0 as? NSTextField }.first { $0.accessibilityLabel() == "Session restrictions" })
        func shows(_ text: String) -> Bool {
            views.compactMap { $0 as? NSTextField }.contains { $0.stringValue.contains(text) }
        }
        var records = try await portal.owned(stationOrigin: coordinator.relayURL)
        let retired = try JSONDecoder().decode(PortalIntegrationRecord.self, from: JSONSerialization.data(withJSONObject: [
            "id": "i-01234567890123456789012346", "name": "Retired bot", "stationOrigin": "https://retired.example",
            "state": "revoked", "scopes": ["agent.view"], "expiresAt": "2025-01-01T00:00:00Z", "role": "owner",
            "stationRemoved": true, "pendingHostRevocation": true, "r9Svc": String(repeating: "a", count: 64)
        ]))
        let retiredLabel = "Retired bot · https://retired.example"
        try controller.presentPortalList((records, [retired]), current: { true })
        let notice = try XCTUnwrap(views.compactMap { $0 as? NSTextField }.first { $0.stringValue.contains(retiredLabel) })
        XCTAssertFalse(notice.isHidden)
        XCTAssertEqual(picker.itemTitles, ["Test bot · awaiting approval"])
        let accountEpoch = hub.integrationAccountGeneration
        let initialMembership = try await coordinator.serviceMembership()
        let hosted = try await service(coordinator, operations: ["message", "prompt", "view"])
        try await coordinator.prepareService(hosted)
        try controller.presentRequests(records, membership: initialMembership, coordinator: coordinator,
            portal: portal, current: { hub.integrationAccountGeneration == accountEpoch })
        XCTAssertFalse(approve.isEnabled)
        XCTAssertTrue(shows("Open Devices and Security > This Mac > Manage Host Senders"))
        XCTAssertTrue(load.isEnabled)
        try coordinator.cancelUnsignedService(hosted)
        try await coordinator.prepareService(approval)
        try controller.presentRequests(records, membership: initialMembership, coordinator: coordinator,
            portal: portal, current: { hub.integrationAccountGeneration == accountEpoch })
        XCTAssertEqual(picker.titleOfSelectedItem, "Test bot · awaiting approval")
        XCTAssertTrue(shows("Review saved for “Test bot”. Choose Approve on This Mac to sign it."))
        XCTAssertTrue(approve.isEnabled)
        await h.relay.dropNextAppendReply()
        approve.performClick(nil)
        for _ in 0..<200 where !load.isEnabled { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(load.isEnabled)
        let confirmations = h.ownerRequests.count
        try controller.presentRequests(records, membership: initialMembership, coordinator: coordinator,
            portal: portal, current: { hub.integrationAccountGeneration == accountEpoch })
        XCTAssertEqual(approve.title, "Continue Approval")
        XCTAssertTrue(shows("This Mac signed the request for “Test bot”"))
        let recorded = try await coordinator.serviceMembership()
        try controller.presentRequests(records, membership: recorded, coordinator: coordinator,
            portal: portal, current: { hub.integrationAccountGeneration == accountEpoch })
        XCTAssertEqual(approve.title, "Continue Approval")
        XCTAssertTrue(shows("The signed request for “Test bot” is on the account device list"))
        approve.performClick(nil)
        for _ in 0..<200 {
            if load.isEnabled { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(load.isEnabled, "Approval must complete")
        XCTAssertEqual(h.ownerRequests.count, confirmations)
        XCTAssertEqual(picker.titleOfSelectedItem, "Test bot · provisioning", "Approval must not clear the integration selector")
        XCTAssertTrue(notice.stringValue.contains(retiredLabel), "Updating a selected integration preserves other Stations' notices")
        XCTAssertFalse(notice.isHidden)
        XCTAssertTrue(shows("The Station is preparing this integration"))
        XCTAssertEqual(approve.title, "Approved")
        XCTAssertFalse(approve.isEnabled)
        XCTAssertFalse(review.isEnabled)
        XCTAssertFalse(sessions.isEnabled)
        XCTAssertEqual(sessions.stringValue, "ses-aaaaaaaaaaaa")
        let posts = await transport.count()
        XCTAssertEqual(posts, 1)

        // Changing the Station retires the displayed account context while the tab remains open.
        hub._testRelayUrlOverride = "https://replacement.example"
        try hub.configureIntegrationRelayAuth()
        XCTAssertNotEqual(hub.integrationAccountGeneration, accountEpoch)
        for _ in 0..<100 where !notice.isHidden { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(notice.isHidden)
        XCTAssertEqual(notice.stringValue, "")
        XCTAssertThrowsError(try controller.presentPortalList((records, [retired]), current: { false }))
        XCTAssertTrue(notice.isHidden)
        XCTAssertEqual(notice.stringValue, "")
        XCTAssertEqual(picker.titleOfSelectedItem, "Load requests to choose an integration")
        XCTAssertEqual(approve.title, "Approve on This Mac…")
        XCTAssertFalse(shows("The Station is preparing this integration"), "Closing clears stale status text")
        XCTAssertEqual(sessions.stringValue, "")
        XCTAssertFalse(picker.isEnabled)
        await transport.setState("ready")
        records = try await portal.owned(stationOrigin: coordinator.relayURL)
        let membership = try await coordinator.serviceMembership()
        try controller.presentPortalList(([], [retired]), current: { true })
        XCTAssertEqual(picker.itemTitles, ["No integrations on this Station"])
        XCTAssertTrue(notice.stringValue.contains(retiredLabel))
        try controller.presentPortalList((records, []), current: { true })
        XCTAssertTrue(notice.isHidden)
        XCTAssertEqual(notice.stringValue, "")
        try controller.presentRequests(records, membership: membership, coordinator: coordinator,
            portal: portal, current: { true }, selectedID: approval.integrationID)
        XCTAssertEqual(picker.titleOfSelectedItem, "Test bot · ready")
        XCTAssertEqual(approve.title, "Approved")
        XCTAssertTrue(shows("The Station reports this integration as ready"))
        XCTAssertEqual(sessions.stringValue, "ses-aaaaaaaaaaaa")
        let host = try button("host-a")
        XCTAssertEqual(host.state, .on)
        XCTAssertFalse(host.isEnabled, "Approved scope is visible but cannot silently change")
        XCTAssertFalse(approve.isEnabled)
        XCTAssertFalse(review.isEnabled)
        XCTAssertThrowsError(try controller.presentRequests([], membership: membership, coordinator: coordinator,
            portal: portal, current: { false }))
        XCTAssertEqual(picker.titleOfSelectedItem, "Test bot · ready", "A delayed response from an old context cannot replace the list")

        // Reopening with no saved account authorization must finish without starting browser login.
        controller.cancelPending()
        controller.refreshForDisplay()
        for _ in 0..<200 {
            if load.isEnabled { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(load.isEnabled)
        XCTAssertTrue(shows("Authorization needs to be renewed"))
        XCTAssertFalse(approve.isEnabled)
        XCTAssertFalse(review.isEnabled)
        let finalPosts = await transport.count()
        XCTAssertEqual(finalPosts, 1, "Reopening must not resubmit the approval")
        controller.cancelPending()
    }

    func testSessionRestrictionChecksPortalAndRecoversLostAppendWithoutAnotherApproval() async throws {
        let h = RecoveryCoordinatorHarness()
        var manager: AstationRecoveryCoordinator? = try h.coordinator()
        _ = try await manager!.setup()
        let id = "svc-i-01234567890123456789012345"
        let sessions = ["ses-aaaaaaaaaaaa", "ses-bbbbbbbbbbbb"]
        let grant = try await service(manager!, sessions: sessions, deviceID: id)
        let server = ServiceApprovalPortal(), portal = try portal(server)
        try await manager!.prepareService(grant)
        let enrolled = try await manager!.approveService(grant, portal: portal, current: { true })
        let change = try RemoteServiceApproval(restrictingSessions: [sessions[0]], record: enrolled.record,
            issuer: grant.issuer, ownerAccount: grant.ownerAccount, log: enrolled.membership, managerID: manager!.managerID,
            now: AstationRecoveryCoordinator.clock())
        try await manager!.prepareService(change)
        let confirmations = h.ownerRequests.count
        await server.setState("paused")
        do {
            try await manager!.approveService(change, portal: portal, current: { true })
            XCTFail("A paused grant cannot be signed")
        } catch AccountLoginError.changed {}
        XCTAssertEqual(h.ownerRequests.count, confirmations)
        await server.setState("ready")
        await h.relay.dropNextAppendReply()
        do {
            try await manager!.approveService(change, portal: portal, current: { true })
            XCTFail("The Station stored the restriction but lost its response")
        } catch RemoteRecoveryTransportError.unavailable {}
        manager = nil
        let recovered = try h.coordinator()
        let result = try await recovered.approveService(change, portal: portal, current: { true })
        XCTAssertEqual(h.ownerRequests.count, confirmations + 1)
        let posts = await server.count()
        XCTAssertEqual(posts, 1, "Only the original enrollment posts an approval to Portal")
        XCTAssertEqual(result.membership.head().seq, enrolled.membership.head().seq + 1)
        XCTAssertEqual(result.membership.serviceGrant(deviceId: id)?.scope.sessions, [sessions[0]])
        XCTAssertNil(try recovered.pendingServiceApproval())
    }

    func testHostWorkApprovalCannotSignWithoutHostAuthorizationOrAfterHostDisconnectsDuringConfirmation() async throws {
        let h = RecoveryCoordinatorHarness()
        let coordinator = try h.coordinator(authorizeNewMembership: { _, _ in })
        let transport = ServiceApprovalPortal()
        _ = try await coordinator.setup()
        let approval = try await service(coordinator, operations: ["launch", "view"])
        try await coordinator.prepareService(approval)
        let before = await h.relay.appends.count
        let confirmations = h.ownerRequests.count
        do {
            try await coordinator.approveService(approval, portal: portal(transport), current: { true })
            XCTFail("New operations require host authorization before signing")
        } catch StationIntegrationError.hostUpgradeRequired { }
        XCTAssertEqual(h.ownerRequests.count, confirmations)
        var checks = 0
        do {
            try await coordinator.approveService(approval, portal: portal(transport), authorizeNewOperations: { log in
                XCTAssertEqual(log.accountId(), "account-a")
                checks += 1
                if checks == 2 { throw StationIntegrationError.hostUpgradeRequired }
            }, current: { true })
            XCTFail("A host that disconnected during owner authentication cannot be enrolled")
        } catch StationIntegrationError.hostUpgradeRequired { }
        XCTAssertEqual(checks, 2)
        XCTAssertEqual(h.ownerRequests.count, confirmations + 1)
        let appends = await h.relay.appends.count, posts = await transport.count()
        XCTAssertEqual(appends, before)
        XCTAssertEqual(posts, 0)
        XCTAssertEqual(try coordinator.pendingServiceApproval(), approval)
    }

    func testNewServiceOperationsCannotUseHostFeaturesAsCompleteVerifierEvidence() async throws {
        for operations in [["launch", "view"], ["message", "view"], ["message", "notify", "prompt", "view"]] {
            let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator(), transport = ServiceApprovalPortal()
            _ = try await coordinator.setup()
            let approval = try await service(coordinator, operations: operations)
            try await coordinator.prepareService(approval)
            let appends = await h.relay.appends.count, confirmations = h.ownerRequests.count
            do {
                try await coordinator.approveService(approval, portal: portal(transport),
                    authorizeNewOperations: { _ in }, current: { true })
                XCTFail("Host features cannot confirm every strict verifier")
            } catch { XCTAssertEqual(error as? RemoteVerifierGateError, .unconfirmedVerifiers) }
            XCTAssertEqual(h.ownerRequests.count, confirmations)
            let after = await h.relay.appends.count, posts = await transport.count()
            XCTAssertEqual(after, appends)
            XCTAssertEqual(posts, 0)
        }
    }

    func testKeyProviderRequiresInventoryForServiceEnrollmentAndRoleChanges() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
        _ = try await coordinator.setup()
        let key = try h.identity.remotePublicKeys(create: false).signing
        let provider = AstationMembershipKeyProvider(identity: h.identity, keyID: coordinator.managerID, publicKey: key)
        let log = try await coordinator.serviceMembership()
        let clock = AstationRecoveryCoordinator.clock()
        for operations in [["view"], ["launch", "view"], ["message", "view"], ["notify", "view"]] {
            let enrollment = try await service(coordinator, operations: operations)
            let roles: [String: Any] = ["action": "set_roles", "device_id": "service-test", "roles": ["service"],
                "scope": ["hosts": ["host-a"], "ops": operations], "expires_at": clock.wallMs + 600_000]
            let change = try log.draftEntry(signer: coordinator.managerID, signedAt: clock.wallMs, actionJson: recoveryTestJSON(roles))
            for body in [enrollment.bodyJSON, change] {
                let request = try RemoteConfirmedSigner.membershipRequest(bodyJSON: body, keyID: coordinator.managerID)
                let before = h.identityCryptography.signingCalls
                if operations == ["view"] {
                    XCTAssertNoThrow(try provider.sign(request: request))
                    XCTAssertEqual(h.identityCryptography.signingCalls, before + 1)
                } else {
                    XCTAssertThrowsError(try provider.sign(request: request))
                    XCTAssertEqual(h.identityCryptography.signingCalls, before)
                }
            }
        }
    }

    func testServiceApprovalRequiresOutOfScopeHostAndRejectsReplacedChannelAtKey() async throws {
        let h = RecoveryCoordinatorHarness()
        let coordinator = try h.coordinator(authorizeNewMembership: { _, _ in }, confirmVerifierRoster: { _ in true })
        _ = try await coordinator.setup()
        for id in ["host-a", "host-b"] {
            let (commit, reveal, keys) = try await hostAttempt(coordinator, generation: 1, hostID: id)
            let draft = try await coordinator.prepareHost(commit: commit, reveal: reveal, keys: keys)
            _ = try await coordinator.commitHost(request: draft, confirmedAt: AstationRecoveryCoordinator.clock().monoMs, current: { true })
        }
        let roster = try await coordinator.prepareStationVerifierRoster(current: { true })
        try await coordinator.acceptStationVerifierRoster(roster, current: { true })
        let approval = try await service(coordinator, operations: ["launch", "view"])
        try await coordinator.prepareService(approval)
        let portal = try portal(ServiceApprovalPortal())
        let original = UUID(), other = UUID()
        let before = h.identityCryptography.signingCalls
        let confirmations = h.ownerRequests.count
        let incomplete = try coordinator.serviceHostVerifier(for: approval, current: { true }) { gate, required in
            XCTAssertEqual(gate.enrolledHostIDs, ["host-a", "host-b"])
            XCTAssertEqual(required.action, "add")
            return ["host-a": [original]]
        }
        do {
            _ = try await coordinator.approveService(approval, portal: portal, authorizeNewOperations: incomplete, current: { true })
            XCTFail("An offline host outside this service's scope still verifies the account list")
        } catch { XCTAssertEqual(error as? RemoteVerifierGateError, .unconfirmedHosts(["host-b"])) }
        XCTAssertEqual(h.ownerRequests.count, confirmations)
        var checks = 0
        let replaced = try coordinator.serviceHostVerifier(for: approval, current: { true }) { _, _ in
            checks += 1
            return ["host-a": [original], "host-b": [checks < 3 ? other : UUID()]]
        }
        do {
            _ = try await coordinator.approveService(approval, portal: portal, authorizeNewOperations: replaced, current: { true })
            XCTFail("Replacement at the private key must cancel this signature")
        } catch { XCTAssertTrue(error is AtemError, "UniFFI wraps the refusal at the key provider") }
        XCTAssertEqual(h.ownerRequests.count, confirmations + 1)
        XCTAssertEqual(checks, 3)
        XCTAssertEqual(h.identityCryptography.signingCalls, before)
        XCTAssertEqual(try coordinator.pendingServiceApproval(), approval)
    }

    func testEnrollmentNamesExpiredServiceBeforeCheckingHostsOrPrompting() async throws {
        let h = RecoveryCoordinatorHarness(), server = ServiceApprovalPortal()
        let origin = "https://configured.example", oldID = "i-01234567890123456789012346"
        let oldService = "svc-" + oldID
        var wallFloor: UInt64 = 0
        let coordinator = try h.coordinator(enrollmentTestStation: origin, confirmVerifierRoster: { _ in true }, now: {
            var clock = AstationRecoveryCoordinator.clock()
            clock.wallMs = max(wallFloor, clock.wallMs)
            return clock
        })
        _ = try await coordinator.setup()
        let oldKey = P256.Signing.PrivateKey().publicKey.x963Representation
        let expiry = AstationRecoveryCoordinator.clock().wallMs + 60_000
        try await append(["action": "add", "member": ["device_id": oldService, "kind": "service", "roles": ["service"],
            "auth_key": ["alg": "p256", "pub": recoveryTestBase64(oldKey)],
            "scope": ["hosts": ["host-a"], "ops": ["view"]], "expires_at": expiry]], harness: h)
        let roster = try await coordinator.prepareStationVerifierRoster(current: { true })
        try await coordinator.acceptStationVerifierRoster(roster, current: { true })
        let approval = try await service(coordinator, operations: ["launch", "view"])
        try await coordinator.prepareService(approval)
        let log = try await coordinator.serviceMembership()
        let oldMember = try XCTUnwrap(log.member(deviceId: oldService))
        let portal = try portal(server)
        let signs = h.identityCryptography.signingCalls, prompts = h.ownerRequests.count
        wallFloor = expiry
        do {
            _ = try await coordinator.approveReviewedService(approval, portal: portal, participants: nil, validateScope: { _ in },
                channels: { _, _ in XCTFail("Expiry is already known from the signed list"); return [:] },
                transport: { _, _ in XCTFail("No verifier request is needed"); throw AccountLoginError.unavailable },
                verifierCurrent: { true }, current: { true })
            XCTFail("An expired service still on the signed list must block enrollment")
        } catch {
            XCTAssertEqual(error as? RemoteVerifierGateError, .expiredEnrolledService(oldService))
            let record: [String: Any] = ["id": oldID, "name": "Previous test", "stationOrigin": origin, "state": "expired",
                "scopes": ["agent.view"], "expiresAt": "2026-01-01T00:00:00Z", "role": "owner",
                "r9Svc": try RemoteServiceKeyFingerprint.compute(oldMember.authKey)]
            let old = try JSONDecoder().decode(PortalIntegrationRecord.self, from: JSONSerialization.data(withJSONObject: record))
            let message = IntegrationApprovalViewController.approvalFailureMessage(error, records: [old], log: log)
            XCTAssertTrue(message.contains(old.name))
            XCTAssertTrue(message.contains("Remove Revoked Access"))

            typealias Expired = HostSenderAccessWindowController.ExpiredService
            XCTAssertEqual(HostSenderAccessWindowController.expiredServices(log: log, records: [old], nowMs: expiry - 1), [])
            XCTAssertEqual(HostSenderAccessWindowController.expiredServices(log: log, records: [old], nowMs: expiry),
                           [Expired(id: oldService, name: "Previous test", revoked: false, integrationID: oldID)])
            var revoked = record
            revoked["state"] = "revoked"
            let revokedRecord = try JSONDecoder().decode(PortalIntegrationRecord.self, from: JSONSerialization.data(withJSONObject: revoked))
            XCTAssertEqual(HostSenderAccessWindowController.expiredServices(log: log, records: [revokedRecord], nowMs: expiry),
                           [Expired(id: oldService, name: "Previous test", revoked: true, integrationID: oldID)])
            var rekeyed = record
            rekeyed["r9Svc"] = String(repeating: "A", count: 43)
            let rekeyedRecord = try JSONDecoder().decode(PortalIntegrationRecord.self, from: JSONSerialization.data(withJSONObject: rekeyed))
            XCTAssertEqual(HostSenderAccessWindowController.expiredServices(log: log, records: [rekeyedRecord], nowMs: expiry),
                           [Expired(id: oldService, name: nil, revoked: false)], "a record with another key is not this service")
        }
        XCTAssertEqual(h.identityCryptography.signingCalls, signs)
        XCTAssertEqual(h.ownerRequests.count, prompts)
        XCTAssertEqual(try coordinator.pendingServiceApproval(), approval)
    }

    func testReviewedEnrollmentUsesEveryCarrierWithoutAnInjectedSigningOverride() async throws {
        enum Scenario: CaseIterable { case healthy, wrongStation, differentApproval, missingReplica, lostProcess, lostHostAtKey }
        let origin = "https://configured.example"
        for scenario in Scenario.allCases {
            let h = RecoveryCoordinatorHarness(), server = ServiceApprovalPortal()
            let key = P256.Signing.PrivateKey().publicKey
            let mailbox = ApprovalReportMailbox(station: h.relay, serviceKey: PublicKeyData(alg: .p256, raw: key.x963Representation))
            var confirmations = 0
            h.serviceOwnerConfirmation = { _, _ in
                confirmations += 1
                if scenario == .lostProcess { await mailbox.discardReports() }
                return true
            }
            let coordinator = try h.coordinator(enrollmentTestStation: scenario == .wrongStation ? nil : origin,
                confirmVerifierRoster: { _ in true }, confirmProcessRoster: { true })
            _ = try await coordinator.setup()
            let (commit, reveal, keys) = try await hostAttempt(coordinator, generation: 1, hostID: "host-a")
            let draft = try await coordinator.prepareHost(commit: commit, reveal: reveal, keys: keys)
            _ = try await coordinator.commitHost(request: draft, confirmedAt: AstationRecoveryCoordinator.clock().monoMs, current: { true })
            await h.relay.setVerifierConnection(scenario == .missingReplica ? nil : 1)
            let roster = try await coordinator.prepareStationVerifierRoster(current: { true })
            try await coordinator.acceptStationVerifierRoster(roster, current: { true })
            let member = try await coordinator.prepareProcessReview(member: coordinator.managerID, current: { true })
            try await coordinator.acceptProcessReview(member, lines: ["truck " + verifierReportProcess()], current: { true })
            let approval = try await service(coordinator, operations: ["launch", "view"], stationKey: key)
            let shown = scenario == .differentApproval ? try await service(coordinator, operations: ["message", "view"], stationKey: key) : approval
            let log = try await coordinator.serviceMembership()
            let review = try coordinator.enrollmentParticipants(for: shown, log: log)
            XCTAssertTrue(review.rows.contains("Enrolled hosts: host-a"))
            XCTAssertTrue(review.rows.contains(coordinator.managerID + " / truck / " + verifierReportProcess()))
            try await coordinator.prepareService(approval)
            await server.setScopes(["agent.launch", "agent.view"])
            let generation = UUID(), signs = h.identityCryptography.signingCalls, before = await h.relay.appends.count
            var hostReads = 0
            do {
                _ = try await coordinator.approveReviewedService(approval, portal: portal(server), participants: review,
                    validateScope: { _ in }, channels: { _, requirement in
                        XCTAssertEqual(requirement.action, "add")
                        hostReads += 1
                        return scenario == .lostHostAtKey && hostReads == 3 ? [:] : ["host-a": [generation]]
                    }, transport: { target, current in
                        XCTAssertEqual(target, origin)
                        XCTAssertTrue(current())
                        return mailbox
                    }, verifierCurrent: { true }, current: { true })
                XCTAssertEqual(scenario, .healthy)
            } catch {
                switch scenario {
                case .healthy: XCTFail("Complete reviewed reports must authorize the exact service: \(error)")
                case .wrongStation: XCTAssertTrue(error is AstationDelegatedControlError)
                case .differentApproval: XCTAssertEqual(error as? RemoteVerifierGateError, .staleMembership)
                case .missingReplica: XCTAssertTrue(error is RemoteVerifierGateError)
                case .lostProcess: XCTAssertEqual(error as? RemoteRecoveryTransportError, .invalidResponse)
                case .lostHostAtKey: XCTAssertTrue(error is AtemError)
                }
            }
            let signed = scenario == .healthy ? 1 : 0
            let appends = await h.relay.appends.count, approvals = await server.count()
            XCTAssertEqual(confirmations, [.healthy, .lostProcess, .lostHostAtKey].contains(scenario) ? 1 : 0)
            XCTAssertEqual(h.identityCryptography.signingCalls, signs + signed)
            XCTAssertEqual(appends, before + signed)
            XCTAssertEqual(approvals, signed)
        }
    }

    func testServiceApprovalChecksProtectedKeyAndBothReplicaProcessesThroughSigning() async throws {
        enum Scenario: CaseIterable { case healthy, missingKey, missingExistingService, replacedReplica, expiredAtKey, renewedPastReview }
        for scenario in Scenario.allCases {
            let h = RecoveryCoordinatorHarness(), portalServer = ServiceApprovalPortal()
            var extraTime: UInt64 = 0
            let coordinator = try h.coordinator(authorizeNewMembership: { _, _ in },
                confirmVerifierRoster: { _ in true },
                verifierTime: { RemoteVerifierSigningGate.evidenceTimeMilliseconds() + extraTime })
            _ = try await coordinator.setup()
            let existingKey = P256.Signing.PrivateKey().publicKey.x963Representation
            let existingID = "existing-service"
            let existingAuth = ["alg": "p256", "pub": recoveryTestBase64(existingKey)]
            try await append(["action": "add", "member": ["device_id": existingID, "kind": "service", "roles": ["service"],
                "auth_key": existingAuth, "scope": ["hosts": ["host-a"], "ops": ["view"]],
                "expires_at": AstationRecoveryCoordinator.clock().wallMs + 600_000]], harness: h)
            let serverReview = try await coordinator.prepareStationVerifierRoster(current: { true })
            try await coordinator.acceptStationVerifierRoster(serverReview, current: { true })
            let key = P256.Signing.PrivateKey().publicKey
            let approval = try await service(coordinator, operations: ["launch", "view"], stationKey: key)
            let log = try await coordinator.serviceMembership()
            try await coordinator.prepareService(approval)
            await portalServer.setScopes(["agent.launch", "agent.view"])
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [RecoveryReportHTTPStub.self]
            let reads = OSAllocatedUnfairLock(initialState: 0)
            let head: [String: Any] = ["seq": log.head().seq, "hash": log.head().hash]
            let inventory = verifierInventory()
            RecoveryReportHTTPStub.lock.withLock {
                RecoveryReportHTTPStub.response = { request, bytes in
                    XCTAssertEqual(request.url?.path, "/agora-build/v1/logs/" + log.genesisHash() + "/verifiers/services")
                    let body = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                    XCTAssertEqual(body["member_ids"] as? [String], [existingID, "service-test"])
                    XCTAssertEqual(body["expected"] as? NSDictionary, head as NSDictionary)
                    let call = reads.withLock { $0 += 1; return $0 }
                    var member: [String: Any] = ["id": "service-test"]
                    if scenario != .missingKey { member["auth_key"] = ["alg": "p256", "pub": recoveryTestBase64(key.x963Representation)] }
                    var existing: [String: Any] = ["id": existingID]
                    if scenario != .missingExistingService { existing["auth_key"] = existingAuth }
                    let rows = serverReview.candidate.replicas.map { id -> [String: Any] in
                        let replaced = scenario == .replacedReplica && call == 2 && id == serverReview.candidate.replicas.last
                        let shortLease = scenario == .renewedPastReview && call == 1 && id == serverReview.candidate.replicas.last
                        return ["id": id, "connection_generation": replaced ? 2 : 1, "authorization_ms_left": shortLease ? 2_000 : 30_000,
                                "verifier": ["version": inventory.version, "actions": inventory.actions]]
                    }
                    return try JSONSerialization.data(withJSONObject: ["origin": approval.stationOrigin, "account_id": log.accountId(),
                        "genesis_hash": log.genesisHash(), "roster_generation": serverReview.candidate.generation,
                        "head": head, "replicas": rows, "services": [existing, member]])
                }
            }
            defer { RecoveryReportHTTPStub.lock.withLock { RecoveryReportHTTPStub.response = nil } }
            let reports = coordinator.serviceStationVerifier(for: approval, current: { true }) { _ in
                try RemoteRecoveryHTTP(relayURL: approval.stationOrigin, configuration: config) { "test-token" }
            }
            let before = h.identityCryptography.signingCalls, prompts = h.ownerRequests.count
            var checks = 0
            do {
                _ = try await coordinator.approveService(approval, portal: portal(portalServer), authorizeNewOperations: { _ in
                    checks += 1
                    if scenario == .expiredAtKey && checks == 3 { extraTime = 30_000 }
                    if scenario == .renewedPastReview && checks == 3 { extraTime = 2_000 }
                }, refreshServiceReports: reports, current: { true })
                XCTAssertEqual(scenario, .healthy)
            } catch {
                switch scenario {
                case .healthy: XCTFail("healthy Station reports refused: \(error)")
                case .missingKey, .missingExistingService: XCTAssertEqual(error as? RemoteVerifierGateError, .unconfirmedVerifiers)
                case .replacedReplica: XCTAssertEqual(error as? RemoteVerifierGateError, .staleConnection)
                case .expiredAtKey, .renewedPastReview: XCTAssertTrue(error is AtemError)
                }
            }
            let missing = scenario == .missingKey || scenario == .missingExistingService
            XCTAssertEqual(reads.withLock { $0 }, missing ? 1 : 2)
            XCTAssertEqual(h.ownerRequests.count, prompts + (missing ? 0 : 1))
            XCTAssertEqual(h.identityCryptography.signingCalls, before + (scenario == .healthy ? 1 : 0))
        }
    }

    func testServiceApprovalReadsEveryNativeSlotAndRechecksOriginalNonceAfterConfirmation() async throws {
        enum Scenario: CaseIterable { case healthy, missingMember, missingReply, expiredAtKey }
        for scenario in Scenario.allCases {
            let h = RecoveryCoordinatorHarness(), mailbox = ApprovalReportMailbox(), portalServer = ServiceApprovalPortal()
            var prompts = 0, extraTime: UInt64 = 0
            h.serviceOwnerConfirmation = { _, _ in
                prompts += 1
                if scenario == .missingReply { await mailbox.discardReports() }
                return true
            }
            let coordinator = try h.coordinator(authorizeNewMembership: { _, _ in }, confirmVerifierRoster: { _ in true },
                confirmProcessRoster: { true }, verifierTime: { RemoteVerifierSigningGate.evidenceTimeMilliseconds() + extraTime })
            _ = try await coordinator.setup()
            if scenario == .missingMember { _ = try await addSecondManager(harness: h) }
            let serverReview = try await coordinator.prepareStationVerifierRoster(current: { true })
            try await coordinator.acceptStationVerifierRoster(serverReview, current: { true })
            let review = try await coordinator.prepareProcessReview(member: coordinator.managerID, current: { true })
            try await coordinator.acceptProcessReview(review, lines: ["truck " + verifierReportProcess()], current: { true })
            let approval = try await service(coordinator, operations: ["launch", "view"])
            try await coordinator.prepareService(approval)
            await portalServer.setScopes(["agent.launch", "agent.view"])
            let reports = coordinator.serviceMemberProcessVerifier(for: approval, current: { true }, transport: { _, _ in mailbox }, waitForReport: {})
            let signs = h.identityCryptography.signingCalls
            var checks = 0
            do {
                _ = try await coordinator.approveService(approval, portal: portal(portalServer), authorizeNewOperations: { _ in
                    checks += 1
                    if scenario == .expiredAtKey && checks == 3 { extraTime = 30_000 }
                }, refreshServiceReports: reports, current: { true })
                XCTAssertEqual(scenario, .healthy)
            } catch {
                switch scenario {
                case .healthy: XCTFail("A current signed manager report should pass: \(error)")
                case .missingMember:
                    XCTAssertEqual((error as? AstationRecoveryCoordinator.ProcessReviewsRequired)?.members, ["manager-b"])
                case .missingReply: XCTAssertEqual(error as? RemoteRecoveryTransportError, .invalidResponse)
                case .expiredAtKey: XCTAssertTrue(error is AtemError)
                }
            }
            let reads = await mailbox.reads
            XCTAssertEqual(prompts, scenario == .missingMember ? 0 : 1)
            XCTAssertEqual(reads.count, scenario == .missingMember ? 0 : 2)
            XCTAssertEqual(Set(reads).count, scenario == .missingMember ? 0 : 1)
            XCTAssertEqual(h.identityCryptography.signingCalls, signs + (scenario == .healthy ? 1 : 0))
        }
    }

    func testServiceApprovalRequiresEveryReviewedServiceProcess() async throws {
        enum Scenario: CaseIterable { case healthy, late, offline, staleReview }
        for scenario in Scenario.allCases {
            let h = RecoveryCoordinatorHarness(), mailbox = ApprovalReportMailbox(), server = ServiceApprovalPortal()
            let coordinator = try h.coordinator(authorizeNewMembership: { _, _ in }, confirmVerifierRoster: { _ in true },
                confirmProcessRoster: { true })
            _ = try await coordinator.setup()
            let key = Curve25519.Signing.PrivateKey(), id = "existing-service"
            try await append(["action": "add", "member": ["device_id": id, "kind": "service", "roles": ["service"],
                "auth_key": ["alg": "ed25519", "pub": recoveryTestBase64(key.publicKey.rawRepresentation)],
                "scope": ["hosts": ["host-a"], "ops": ["view"]], "expires_at": AstationRecoveryCoordinator.clock().wallMs + 600_000]], harness: h)
            let roster = try await coordinator.prepareStationVerifierRoster(current: { true })
            try await coordinator.acceptStationVerifierRoster(roster, current: { true })
            for (member, slots) in [(id, ["observer", "worker"]), (coordinator.managerID, ["truck"])] {
                if scenario == .staleReview && member == coordinator.managerID {
                    // Adding a host leaves the service's review in place; narrowing the service voids it.
                    let (commit, reveal, keys) = try await hostAttempt(coordinator, generation: 1, hostID: "host-b")
                    let draft = try await coordinator.prepareHost(commit: commit, reveal: reveal, keys: keys)
                    _ = try await coordinator.commitHost(request: draft, confirmedAt: AstationRecoveryCoordinator.clock().monoMs, current: { true })
                    XCTAssertEqual(try coordinator.memberProcessReviews().first { $0.member == id }?.status, .reviewed(slots: 2))
                    let stored = await h.relay.log
                    let narrowing = try XCTUnwrap(stored).serviceNarrowingAction(deviceId: id,
                        scope: ServiceScopeInfo(hosts: ["host-a"], projects: nil, sessions: nil, ops: ["view"]),
                        expiresAt: AstationRecoveryCoordinator.clock().wallMs + 500_000, signedAt: AstationRecoveryCoordinator.clock().wallMs)
                    try await append(XCTUnwrap(JSONSerialization.jsonObject(with: Data(narrowing.utf8)) as? [String: Any]), harness: h)
                    _ = try await coordinator.serviceMembership()
                    XCTAssertEqual(try coordinator.memberProcessReviews().first { $0.member == id }?.status, .previousRevision)
                }
                let review = try await coordinator.prepareProcessReview(member: member, current: { true })
                try await coordinator.acceptProcessReview(review, lines: slots.map { $0 + " " + verifierReportProcess() }, current: { true })
            }
            let approval = try await service(coordinator, operations: ["launch", "view"])
            let log = try await coordinator.serviceMembership()
            try await coordinator.prepareService(approval)
            await server.setScopes(["agent.launch", "agent.view"])
            var waits = 0
            let reports = coordinator.serviceMemberProcessVerifier(for: approval, current: { true }, transport: { _, _ in mailbox }) {
                waits += 1
                let silent = scenario == .offline || (scenario == .late && waits == 1)
                for slot in silent ? ["worker"] : ["observer", "worker"] {
                    let requests = try await mailbox.verifierChallenges(genesisHash: log.genesisHash(), signer: "service:" + id,
                        slot: slot, expected: log.head())
                    let challenge = try XCTUnwrap(requests.first)
                    let request = try VerifierReportRequest(log: log, challengeJson: challenge, signer: "service:" + id,
                        slot: slot, origin: approval.stationOrigin, keyId: id, nowMs: AstationRecoveryCoordinator.clock().wallMs)
                    let report = try request.finish(signature: key.signature(for: request.signRequest().input))
                    _ = try await mailbox.publishVerifierReport(genesisHash: log.genesisHash(), challengeJSON: challenge,
                        expected: log.head(), reportJSON: report)
                }
            }
            let before = h.identityCryptography.signingCalls, confirmations = h.ownerRequests.count
            do {
                _ = try await coordinator.approveService(approval, portal: portal(server), authorizeNewOperations: { _ in },
                    refreshServiceReports: reports, current: { true })
                XCTAssertTrue([.healthy, .late].contains(scenario))
            } catch {
                switch scenario {
                case .healthy, .late: XCTFail("Every reviewed process answered: \(error)")
                case .offline: XCTAssertEqual(error as? RemoteVerifierGateError, .unconfirmedVerifiers)
                case .staleReview: XCTAssertEqual((error as? AstationRecoveryCoordinator.ProcessReviewsRequired)?.members, [id])
                }
            }
            let signed = [.healthy, .late].contains(scenario)
            XCTAssertEqual(h.identityCryptography.signingCalls - before, signed ? 1 : 0)
            XCTAssertEqual(h.ownerRequests.count - confirmations, signed ? 1 : 0)
            let reads = await mailbox.reads
            XCTAssertEqual(Set(reads).count, scenario == .staleReview ? 0 : 3)
            // Three slots read once, then only the silent one again; a signed change rereads all three.
            let expected: [Scenario: Int] = [.healthy: 3 + 3, .late: 3 + 1 + 3,
                .offline: 3 + AstationRecoveryCoordinator.processReportReads - 1, .staleReview: 0]
            XCTAssertEqual(reads.count, expected[scenario])
        }
    }

    func testApprovalRequiresSignedProcessReportsAtEachReviewedStation() async throws {
        let previousOrigin = "https://second.example"
        for loseReply in [true, false] {
            let h = RecoveryCoordinatorHarness(), previous = RecoveryMemoryRelay(stationOrigin: previousOrigin)
            let initial = try h.coordinator()
            _ = try await initial.setup()
            await previous.replaceLog(try await initial.serviceMembership())
            let previousMailbox = ApprovalReportMailbox(), selectedMailbox = ApprovalReportMailbox()
            var confirmations = 0
            h.serviceOwnerConfirmation = { _, _ in
                confirmations += 1
                if loseReply { await previousMailbox.discardReports() }
                return true
            }
            for (origin, relay) in [(previousOrigin, previous), (initial.relayURL, h.relay)] {
                let manager = try h.coordinator(relayURL: origin, transport: relay,
                    confirmVerifierRoster: { _ in true }, confirmProcessRoster: { true })
                let servers = try await manager.prepareStationVerifierRoster(current: { true })
                try await manager.acceptStationVerifierRoster(servers, current: { true })
                let review = try await manager.prepareProcessReview(member: manager.managerID, current: { true })
                try await manager.acceptProcessReview(review, lines: ["desktop " + verifierReportProcess()], current: { true })
            }
            let coordinator = try h.coordinator(authorizeNewMembership: { _, _ in })
            let approval = try await service(coordinator, operations: ["launch", "view"])
            try await coordinator.prepareService(approval)
            let server = ServiceApprovalPortal()
            await server.setScopes(["agent.launch", "agent.view"])
            let verify = coordinator.serviceMemberProcessVerifier(for: approval, current: { true }, transport: { origin, active in
                XCTAssertTrue(active())
                if origin == previousOrigin { return previousMailbox }
                XCTAssertEqual(origin, approval.stationOrigin)
                return selectedMailbox
            }, waitForReport: {})
            let before = h.identityCryptography.signingCalls
            do {
                _ = try await coordinator.approveService(approval, portal: portal(server), authorizeNewOperations: { _ in },
                    refreshServiceReports: verify, current: { true })
                XCTAssertFalse(loseReply)
            } catch {
                XCTAssertTrue(loseReply)
                XCTAssertEqual(error as? RemoteRecoveryTransportError, .invalidResponse)
            }
            XCTAssertEqual(confirmations, 1)
            XCTAssertEqual(h.identityCryptography.signingCalls, before + (loseReply ? 0 : 1))
            let selectedReads = await selectedMailbox.reads, previousReads = await previousMailbox.reads
            for (origin, nonces) in [(approval.stationOrigin, selectedReads), (previousOrigin, previousReads)] {
                XCTAssertEqual(nonces.count, 2)
                XCTAssertEqual(Set(nonces).count, 1)
                XCTAssertEqual(try parseVerifierReportChallenge(challengeJson: XCTUnwrap(nonces.first)).origin, origin)
            }
            XCTAssertNotEqual(selectedReads.first, previousReads.first)
        }
    }

    func testServiceApprovalRechecksPreviouslyReviewedStationAfterChangingSelection() async throws {
        enum Scenario: CaseIterable { case healthy, unreviewed, offline, replaced, expiredAtKey }
        let origin = "https://second.example"
        for scenario in Scenario.allCases {
            let h = RecoveryCoordinatorHarness(), other = RecoveryMemoryRelay(stationOrigin: origin)
            let initial = try h.coordinator()
            _ = try await initial.setup()
            await other.replaceLog(try await initial.serviceMembership())
            let selected = try h.coordinator(relayURL: origin, transport: other, confirmVerifierRoster: { _ in true },
                confirmProcessRoster: { true })
            if scenario == .unreviewed {
                let review = try await selected.prepareProcessReview(member: selected.managerID, current: { true })
                try await selected.acceptProcessReview(review, lines: ["desktop " + verifierReportProcess()], current: { true })
            } else {
                let roster = try await selected.prepareStationVerifierRoster(current: { true })
                try await selected.acceptStationVerifierRoster(roster, current: { true })
            }
            if scenario != .offline { await other.setVerifierConnection(1) }
            var ticks: UInt64 = 0, confirmations = 0
            h.serviceOwnerConfirmation = { _, _ in
                confirmations += 1
                if scenario == .replaced { await other.setVerifierConnection(2) }
                return true
            }
            var origins: [String] = []
            let coordinator = try h.coordinator(authorizeNewMembership: { _, _ in },
                verifierTime: { RemoteVerifierSigningGate.evidenceTimeMilliseconds() + ticks })
            let approval = try await service(coordinator, operations: ["launch", "view"])
            try await coordinator.prepareService(approval)
            let check = coordinator.serviceAdditionalStationVerifier(for: approval, current: { true }) { target, current in
                XCTAssertTrue(current())
                origins.append(target)
                return other
            }
            let server = ServiceApprovalPortal()
            await server.setScopes(["agent.launch", "agent.view"])
            let before = h.identityCryptography.signingCalls
            var checks = 0
            do {
                _ = try await coordinator.approveService(approval, portal: portal(server), authorizeNewOperations: { _ in
                    checks += 1
                    if scenario == .expiredAtKey && checks == 3 { ticks = 30_000 }
                }, refreshServiceReports: check, current: { true })
                XCTAssertEqual(scenario, .healthy)
            } catch {
                switch scenario {
                case .healthy: XCTFail("Current peer Station was refused: \(error)")
                case .unreviewed: XCTAssertEqual(error as? RemoteVerifierGateError, .invalidRoster)
                case .offline, .replaced: XCTAssertEqual(error as? RemoteVerifierGateError, .unconfirmedVerifiers)
                case .expiredAtKey: XCTAssertTrue(error is AtemError)
                }
            }
            if scenario == .unreviewed { XCTAssertEqual(origins, []) }
            else { XCTAssertEqual(origins, Array(repeating: origin, count: scenario == .offline ? 1 : 2)) }
            XCTAssertEqual(confirmations, scenario == .offline || scenario == .unreviewed ? 0 : 1)
            XCTAssertEqual(h.identityCryptography.signingCalls, before + (scenario == .healthy ? 1 : 0))
        }
    }

    func testServiceConfirmationExpiresWhileRecheckingParticipants() async throws {
        let h = RecoveryCoordinatorHarness(), transport = ServiceApprovalPortal()
        let coordinator = try h.coordinator(authorizeNewMembership: { _, _ in })
        _ = try await coordinator.setup()
        let approval = try await service(coordinator, operations: ["launch", "view"])
        try await coordinator.prepareService(approval)
        let initialSigns = h.identityCryptography.signingCalls
        let tick = OSAllocatedUnfairLock(initialState: UInt64(10))
        for expiryCheck in [2, 3] {
            var checks = 0
            do {
                _ = try await coordinator.approveService(approval, portal: portal(transport), authorizeNewOperations: { _ in
                    checks += 1
                    if checks == expiryCheck { tick.withLock { $0 += 30_000 } }
                }, confirmationClock: { tick.withLock { $0 } }, current: { true })
                XCTFail("The post-confirmation checks consumed the approval window")
            } catch {
                if expiryCheck == 2 { XCTAssertEqual(error as? RemoteRecoveryError, .confirmationRequired) }
                else { XCTAssertTrue(error is AtemError, "The key refused an expired confirmation") }
            }
            XCTAssertEqual(checks, expiryCheck)
        }
        XCTAssertEqual(h.identityCryptography.signingCalls, initialSigns)
        XCTAssertEqual(try coordinator.pendingServiceApproval(), approval)
    }

    func testNewServiceOperationsRecheckInventoryAfterConfirmationAndAtTheKeyBoundary() async throws {
        for failAt in [2, 3] {
            let h = RecoveryCoordinatorHarness(), transport = ServiceApprovalPortal()
            var checks = 0
            let coordinator = try h.coordinator(authorizeNewMembership: { request, log in
                XCTAssertEqual(request.purpose, .enroll)
                XCTAssertEqual(log.accountId(), "account-a")
                checks += 1
                if checks == failAt { throw RemoteVerifierGateError.unconfirmedVerifiers }
            })
            _ = try await coordinator.setup()
            let approval = try await service(coordinator, operations: ["launch", "view"])
            try await coordinator.prepareService(approval)
            let appends = await h.relay.appends.count, confirmations = h.ownerRequests.count
            do {
                try await coordinator.approveService(approval, portal: portal(transport),
                    authorizeNewOperations: { _ in }, current: { true })
                XCTFail("Expired inventory cannot authorize a service signature")
            } catch {
                if failAt == 2 { XCTAssertEqual(error as? RemoteVerifierGateError, .unconfirmedVerifiers) }
                else { XCTAssertTrue(error is AtemError, "UniFFI wraps a rejected key-provider callback: \(error)") }
            }
            XCTAssertEqual(checks, failAt)
            XCTAssertEqual(h.ownerRequests.count, confirmations + 1)
            let after = await h.relay.appends.count, posts = await transport.count()
            XCTAssertEqual(after, appends)
            XCTAssertEqual(posts, 0)
            XCTAssertEqual(try coordinator.pendingServiceApproval(), approval)
        }
    }

    func testAlreadySignedServiceOperationsRecoverWithoutNewInventoryOrOwnerConfirmation() async throws {
        let h = RecoveryCoordinatorHarness(), transport = ServiceApprovalPortal()
        var checks = 0
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator(authorizeNewMembership: { _, _ in checks += 1 })
        _ = try await coordinator!.setup()
        let approval = try await service(coordinator!, operations: ["launch", "view"])
        await transport.setScopes(["agent.launch", "agent.view"])
        try await coordinator!.prepareService(approval)
        await h.relay.dropNextAppendReply()
        do {
            try await coordinator!.approveService(approval, portal: portal(transport),
                authorizeNewOperations: { _ in }, current: { true })
            XCTFail("The durable append reply should be lost")
        } catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .unavailable) }
        XCTAssertEqual(checks, 3, "Check before/after owner confirmation and at the private key")
        let confirmations = h.ownerRequests.count
        let before = await h.relay.appends
        let signed = try XCTUnwrap(before.last).entryJson
        coordinator = nil
        let recovered = try h.coordinator(authorizeNewMembership: { _, _ in
            XCTFail("A saved signature is delivery recovery, never new signing")
            throw RemoteVerifierGateError.unconfirmedVerifiers
        })
        try await recovered.approveService(approval, portal: portal(transport), current: { true })
        XCTAssertEqual(h.ownerRequests.count, confirmations)
        let after = await h.relay.appends
        XCTAssertEqual(after.last?.entryJson, signed)
        XCTAssertNil(try recovered.pendingServiceApproval())
    }

    func testServiceConfirmationUsesTheExactReviewedApprovalAndCannotBeBypassed() async throws {
        let h = RecoveryCoordinatorHarness()
        var presented: [RemoteServiceApproval] = []
        var confirmed = false
        h.serviceOwnerConfirmation = { approval, _ in
            presented.append(approval)
            return confirmed
        }
        let coordinator = try h.coordinator(), transport = ServiceApprovalPortal()
        _ = try await coordinator.setup()
        let approval = try await service(coordinator)
        try await coordinator.prepareService(approval)
        let before = await h.relay.appends.count
        let genericConfirmations = h.ownerRequests.count
        do {
            try await coordinator.approveService(approval, portal: portal(transport), current: { true })
            XCTFail("A refused integration confirmation cannot use the generic owner confirmation")
        } catch { XCTAssertEqual(error as? RemoteRecoveryError, .confirmationRequired) }
        let refusedAppends = await h.relay.appends.count
        let refusedPosts = await transport.count()
        XCTAssertEqual(refusedAppends, before)
        XCTAssertEqual(refusedPosts, 0)
        XCTAssertEqual(presented, [approval])
        XCTAssertEqual(h.ownerRequests.count, genericConfirmations)
        confirmed = true
        try await coordinator.approveService(approval, portal: portal(transport), current: { true })
        XCTAssertEqual(presented, [approval, approval])
        let posts = await transport.count()
        XCTAssertEqual(posts, 1)
    }

    func testApprovedIntegrationScopeReloadsFromCommittedMembership() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator(), transport = ServiceApprovalPortal()
        _ = try await coordinator.setup()
        let approval = try await service(coordinator, sessions: ["ses-aaaaaaaaaaaa"], projects: ["h1.0123abcd." + String(repeating: "a", count: 64)])
        try await coordinator.prepareService(approval)
        try await coordinator.approveService(approval, portal: portal(transport), current: { true })
        let records = try await portal(transport).owned(stationOrigin: "https://configured.example")
        let record = try XCTUnwrap(records.first)
        let reloaded = try h.coordinator()
        let log = try await reloaded.serviceMembership()
        let scope = try XCTUnwrap(IntegrationApprovalViewController.approvedScope(record: record, log: log))
        XCTAssertEqual(scope.hosts, ["host-a"])
        XCTAssertEqual(scope.sessions, ["ses-aaaaaaaaaaaa"])
        XCTAssertEqual(scope.projects, ["h1.0123abcd." + String(repeating: "a", count: 64)])
        XCTAssertNil(try reloaded.pendingServiceApproval(), "Display must not depend on a completed approval's draft")
    }

    func testApprovedIntegrationUnrestrictedScopeDoesNotInventSessionRestrictions() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator(), transport = ServiceApprovalPortal()
        _ = try await coordinator.setup()
        let approval = try await service(coordinator)
        try await coordinator.prepareService(approval)
        try await coordinator.approveService(approval, portal: portal(transport), current: { true })
        let records = try await portal(transport).owned(stationOrigin: "https://configured.example")
        let record = try XCTUnwrap(records.first)
        let log = try await coordinator.serviceMembership()
        let scope = try XCTUnwrap(IntegrationApprovalViewController.approvedScope(record: record, log: log))
        XCTAssertEqual(scope.hosts, ["host-a"])
        XCTAssertNil(scope.sessions)
        XCTAssertNil(scope.projects)
        let clock = AstationRecoveryCoordinator.clock()
        let now = HostClock(wallMs: clock.wallMs + 700_000, monoMs: clock.monoMs + 700_000, bootId: clock.bootId)
        XCTAssertNil(try IntegrationApprovalViewController.approvedScope(record: record, log: log, now: now), "An expired service must not appear active")
    }

    func testApprovedIntegrationDoesNotUseAnUncommittedOrDifferentServiceKey() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator(), transport = ServiceApprovalPortal()
        _ = try await coordinator.setup()
        let before = try await coordinator.serviceMembership()
        let approval = try await service(coordinator)
        try await coordinator.prepareService(approval)
        try await coordinator.approveService(approval, portal: portal(transport), current: { true })
        let records = try await portal(transport).owned(stationOrigin: "https://configured.example")
        let record = try XCTUnwrap(records.first)
        XCTAssertNil(try IntegrationApprovalViewController.approvedScope(record: record, log: before))
        let object: [String: Any] = ["id": record.id, "name": record.name, "stationOrigin": record.stationOrigin, "state": record.state,
                  "scopes": record.scopes, "expiresAt": record.expiresAt, "role": record.role, "r9Svc": String(repeating: "0", count: 64)]
        let differentKey = try JSONDecoder().decode(PortalIntegrationRecord.self, from: JSONSerialization.data(withJSONObject: object))
        let log = try await coordinator.serviceMembership()
        XCTAssertNil(try IntegrationApprovalViewController.approvedScope(record: differentKey, log: log))
        try await append(["action": "remove", "device_id": "service-test"], harness: h)
        let removed = await h.relay.log
        XCTAssertNil(try IntegrationApprovalViewController.approvedScope(record: record, log: XCTUnwrap(removed)), "A removed service must not appear approved")
    }

    func testServiceCommitNotifiesAfterDurabilityAndUnlockEvenWhenPortalReplyIsLost() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
        let (commit, reveal, keys) = try await hostAttempt(coordinator, generation: 1)
        let request = try await coordinator.prepareHost(commit: commit, reveal: reveal, keys: keys)
        _ = try await coordinator.commitHost(request: request,
            confirmedAt: AstationRecoveryCoordinator.clock().monoMs, current: { true })
        var heads: [LogHead] = []
        coordinator.onMembershipCommit = { head in
            heads.append(head)
            do {
                // This read refuses a busy coordinator and any uncommitted log.
                let log = try coordinator.channelMembership(hostID: "host-a")
                XCTAssertEqual(log.head(), head)
                XCTAssertEqual(log.member(deviceId: "service-test")?.roles, ["service"])
                let saved = try XCTUnwrap(self.checkpoint(h.store)["entries"] as? [String])
                XCTAssertEqual(saved, log.entries())
            } catch { XCTFail("Committed head was not available to the channel: \(error)") }
        }
        let approval = try await service(coordinator)
        try await coordinator.prepareService(approval)
        XCTAssertTrue(heads.isEmpty, "Preparing an unsigned draft must not replace channels")
        let transport = ServiceApprovalPortal()
        await transport.dropNextReply()
        do { try await coordinator.approveService(approval, portal: portal(transport), current: { true }); XCTFail("lost reply") }
        catch { XCTAssertEqual(error as? AccountLoginError, .unavailable) }
        let committed = try coordinator.channelMembership(hostID: "host-a").head()
        XCTAssertEqual(heads, [committed], "A lost Portal reply cannot hide a durable membership change")
        try await coordinator.approveService(approval, portal: portal(transport), current: { true })
        _ = try await coordinator.serviceMembership()
        try coordinator.checkpointPendingWaits()
        XCTAssertEqual(heads, [committed], "Retries and unchanged checkpoints cannot loop channel replacement")
        coordinator.onMembershipCommit = nil
    }

    func testUncertainCheckpointDoesNotAdvertiseANewMembershipHead() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
        _ = try await coordinator.setup()
        let approval = try await service(coordinator)
        try await coordinator.prepareService(approval)
        var heads: [LogHead] = []
        coordinator.onMembershipCommit = { heads.append($0) }
        h.store.failAtEntryCount = try XCTUnwrap(checkpoint(h.store)["entries"] as? [String]).count + 1
        do {
            try await coordinator.approveService(approval, portal: portal(ServiceApprovalPortal()), current: { true })
            XCTFail("uncertain checkpoint")
        }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .storageUncertain) }
        let remote = await h.relay.log
        XCTAssertNotNil(remote?.member(deviceId: "service-test"), "The relay stored the entry before local persistence failed")
        XCTAssertTrue(heads.isEmpty)
        XCTAssertThrowsError(try coordinator.channelMembership(hostID: "host-a"))
    }

    func testMultipleMembershipCommitsNotifyOnceAfterAccountOperationCompletes() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
        var heads: [LogHead] = []
        coordinator.onMembershipCommit = { head in
            heads.append(head)
            do {
                try coordinator.checkpointPendingWaits()
                let entries = try XCTUnwrap(self.checkpoint(h.store)["entries"] as? [String])
                XCTAssertEqual(try signedObjectInfo(json: XCTUnwrap(entries.last)).entryHash, head.hash)
            } catch { XCTFail("Membership notification preceded its durable checkpoint: \(error)") }
        }
        _ = try await coordinator.setup()
        XCTAssertEqual(heads.count, 1, "Genesis and backup publication should reconcile channels once")
        XCTAssertGreaterThan(try XCTUnwrap(heads.last).seq, 1)
        _ = try await coordinator.serviceMembership()
        XCTAssertEqual(heads.count, 1, "Unchanged refreshes must not replace channels again")
        coordinator.onMembershipCommit = nil
    }

    private func revokedService(_ coordinator: AstationRecoveryCoordinator, transport: ServiceApprovalPortal,
                                expired: Bool = false) async throws -> PortalIntegrationRecord {
        _ = try await coordinator.setup()
        let approval = try await service(coordinator)
        try await coordinator.prepareService(approval)
        try await coordinator.approveService(approval, portal: portal(transport), current: { true })
        await transport.revoke(expired: expired)
        let records = try await portal(transport).owned(stationOrigin: "https://configured.example")
        return try XCTUnwrap(records.first)
    }

    private func activeService(_ coordinator: AstationRecoveryCoordinator, transport: ServiceApprovalPortal) async throws -> PortalIntegrationRecord {
        _ = try await coordinator.setup()
        let approval = try await service(coordinator)
        try await coordinator.prepareService(approval)
        try await coordinator.approveService(approval, portal: portal(transport), current: { true })
        let records = try await portal(transport).owned(stationOrigin: "https://configured.example")
        return try XCTUnwrap(records.first)
    }

    func testRevokedServiceRemovalPersistsAndNotifiesWithoutChangingOtherAccess() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator(), transport = ServiceApprovalPortal()
        let record = try await revokedService(coordinator, transport: transport, expired: true)
        let before = try await coordinator.serviceMembership()
        let host = before.host(hostId: "host-a")
        var notified = false
        coordinator.onMembershipCommit = { head in
            let entries = (try? self.checkpoint(h.store)["entries"] as? [String]) ?? []
            notified = head.seq == before.head().seq + 1 && entries.count == Int(head.seq)
        }
        XCTAssertEqual(try AstationRecoveryCoordinator.removableService(record: record, log: before), "service-test")
        XCTAssertFalse(try AstationRecoveryCoordinator.serviceRemovalComplete(record: record, log: before))
        try await coordinator.removeRevokedService(record, ownerAccount: "ab01234567890123456789012345",
            portal: portal(transport), current: { true })
        let after = try await coordinator.serviceMembership()
        XCTAssertEqual(after.member(deviceId: "service-test")?.status, .removed)
        XCTAssertEqual(after.host(hostId: "host-a"), host)
        XCTAssertEqual(after.member(deviceId: "manager-a")?.roles, before.member(deviceId: "manager-a")?.roles)
        XCTAssertNil(try coordinator.pendingServiceRemovalID())
        XCTAssertEqual(try checkpoint(h.store)["version"] as? Int, 3, "older readers must reject an account with removal state")
        XCTAssertTrue(notified)
        XCTAssertEqual(h.ownerRequests.last?.purpose, .remove)
        XCTAssertNil(try AstationRecoveryCoordinator.removableService(record: record, log: after))
        XCTAssertTrue(try AstationRecoveryCoordinator.serviceRemovalComplete(record: record, log: after))
    }

    func testServiceRemovalReopensChannelBeforeTheUIRefreshesAccountMembership() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator(), transport = ServiceApprovalPortal()
        let (commit, reveal, keys) = try await hostAttempt(coordinator, generation: 1)
        let enrollment = try await coordinator.prepareHost(commit: commit, reveal: reveal, keys: keys)
        _ = try await coordinator.commitHost(request: enrollment,
            confirmedAt: AstationRecoveryCoordinator.clock().monoMs, current: { true })
        let record = try await revokedService(coordinator, transport: transport)
        let context = AtemSessionContext(route: RemoteTerminalConnection(clientId: "local-host", connectionId: "connection-a"),
            account: "account-a", device: "host-a", pairingSession: "pairing-a")
        var opened: [LogHead] = []
        let client = AtemSessionClient(context: { context }, send: { _, _ in false }, openChannel: { _ in
            do { opened.append(try coordinator.channelMembership(hostID: "host-a").head()) }
            catch { XCTFail("Channel initialization raced another account operation: \(error)") }
        })
        client.start()
        let before = try XCTUnwrap(opened.last)
        coordinator.onMembershipCommit = { _ in client.channelMembershipRefreshed(context: context) }
        try await coordinator.removeRevokedService(record, ownerAccount: "ab01234567890123456789012345",
            portal: portal(transport), current: { true })
        let after = try await coordinator.serviceMembership()
        XCTAssertEqual(opened.map(\.seq), [before.seq, after.head().seq])
        XCTAssertEqual(after.head().seq, before.seq + 1)
        XCTAssertEqual(client.phase, .connecting)
        XCTAssertNil(client.welcome, "The replacement channel still requires an authenticated welcome")
    }

    func testRemovalLostReplyResumesExactSignatureWithoutAnotherOwnerPrompt() async throws {
        let h = RecoveryCoordinatorHarness(), transport = ServiceApprovalPortal()
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator()
        let record = try await revokedService(coordinator!, transport: transport)
        await h.relay.dropNextAppendReply()
        do {
            try await coordinator!.removeRevokedService(record, ownerAccount: "ab01234567890123456789012345", portal: portal(transport), current: { true })
            XCTFail("lost relay reply")
        } catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .unavailable) }
        let first = await h.relay.appends.last, confirmations = h.ownerRequests.count
        XCTAssertEqual(try coordinator!.pendingServiceRemovalID(), record.id)
        coordinator = nil; coordinator = try h.coordinator()
        try await coordinator!.removeRevokedService(record, ownerAccount: "ab01234567890123456789012345", portal: portal(transport), current: { true })
        let retry = await h.relay.appends.last
        XCTAssertEqual(first, retry)
        XCTAssertEqual(h.ownerRequests.count, confirmations)
        XCTAssertNil(try coordinator!.pendingServiceRemovalID())
        let log = try await coordinator!.serviceMembership()
        XCTAssertEqual(log.member(deviceId: "service-test")?.status, .removed)
    }

    func testRemovalAccountChangeOrDeclinedOwnerSendsNoEntry() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator(), transport = ServiceApprovalPortal()
        let record = try await revokedService(coordinator, transport: transport)
        let count = await h.relay.appends.count
        var current = true
        h.ownerConfirmation = { _ in current = false; return true }
        do {
            try await coordinator.removeRevokedService(record, ownerAccount: "ab01234567890123456789012345", portal: portal(transport), current: { current })
            XCTFail("stale account")
        } catch { XCTAssertEqual(error as? RemoteRecoveryError, .confirmationRequired) }
        current = true; h.ownerConfirmation = { _ in false }
        do {
            try await coordinator.removeRevokedService(record, ownerAccount: "ab01234567890123456789012345", portal: portal(transport), current: { current })
            XCTFail("declined owner")
        } catch { XCTAssertEqual(error as? RemoteRecoveryError, .confirmationRequired) }
        let after = await h.relay.appends.count
        XCTAssertEqual(after, count)
    }

    func testRemovalRejectsActiveGrantAndChangedFingerprint() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator(), transport = ServiceApprovalPortal()
        let record = try await revokedService(coordinator, transport: transport)
        await transport.revoke(fingerprint: String(repeating: "f", count: 64))
        let count = h.ownerRequests.count
        do {
            try await coordinator.removeRevokedService(record, ownerAccount: "ab01234567890123456789012345", portal: portal(transport), current: { true })
            XCTFail("changed key")
        } catch { XCTAssertEqual(error as? AccountLoginError, .changed) }
        let records = try await portal(transport).owned(stationOrigin: "https://configured.example")
        let log = try await coordinator.serviceMembership()
        XCTAssertNil(try AstationRecoveryCoordinator.removableService(record: XCTUnwrap(records.first), log: log))
        await transport.setState("provisioning")
        let activeRecords = try await portal(transport).owned(stationOrigin: "https://configured.example")
        do {
            try await coordinator.removeRevokedService(XCTUnwrap(activeRecords.first), ownerAccount: "ab01234567890123456789012345", portal: portal(transport), current: { true })
            XCTFail("an active grant needs Portal revocation first")
        } catch { XCTAssertEqual(error as? RemoteRecoveryError, .requiresReview) }
        XCTAssertEqual(h.ownerRequests.count, count)
    }

    func testRemovalUncertainPreparedCheckpointCannotSendUntilReloaded() async throws {
        let h = RecoveryCoordinatorHarness(), transport = ServiceApprovalPortal()
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator()
        let record = try await revokedService(coordinator!, transport: transport)
        let count = await h.relay.appends.count
        h.store.failOnRemoval = true
        do {
            try await coordinator!.removeRevokedService(record, ownerAccount: "ab01234567890123456789012345", portal: portal(transport), current: { true })
            XCTFail("uncertain durable store")
        } catch { XCTAssertEqual(error as? RemoteRecoveryError, .storageUncertain) }
        let after = await h.relay.appends.count
        XCTAssertEqual(after, count)
        XCTAssertThrowsError(try coordinator!.pendingServiceRemovalID())
        coordinator = nil; coordinator = try h.coordinator()
        try await coordinator!.removeRevokedService(record, ownerAccount: "ab01234567890123456789012345", portal: portal(transport), current: { true })
        let log = try await coordinator!.serviceMembership()
        XCTAssertEqual(log.member(deviceId: "service-test")?.status, .removed)
    }

    func testRemovalCompetingHeadRetainsEvidenceAndRequiresFreshConfirmation() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator(), transport = ServiceApprovalPortal()
        let record = try await revokedService(coordinator, transport: transport)
        let manager = try await addSecondManager(harness: h)
        h.ownerConfirmation = { _ in
            try await self.append(["action": "add_host", "host": ["host_id": "other-host", "host_trust_gen": 1,
                "host_key": ["alg": "ed25519", "pub": recoveryTestBase64(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)]]],
                harness: h, signer: "manager-b", identity: manager)
            return true
        }
        do {
            try await coordinator.removeRevokedService(record, ownerAccount: "ab01234567890123456789012345", portal: portal(transport), current: { true })
            XCTFail("head changed during confirmation")
        } catch { XCTAssertEqual(error as? RemoteRecoveryError, .requiresReview) }
        XCTAssertNil(try coordinator.pendingServiceRemovalID())
        XCTAssertEqual((try checkpoint(h.store)["supersededServiceRemovals"] as? [Data])?.count, 1)
        let confirmations = h.ownerRequests.count
        h.ownerConfirmation = nil
        try await coordinator.removeRevokedService(record, ownerAccount: "ab01234567890123456789012345", portal: portal(transport), current: { true })
        XCTAssertEqual(h.ownerRequests.count, confirmations + 1)
    }

    func testRemovalAcceptedBeforeUncertainCommitResumesWithoutAnotherAppend() async throws {
        let h = RecoveryCoordinatorHarness(), transport = ServiceApprovalPortal()
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator()
        let record = try await revokedService(coordinator!, transport: transport)
        let before = try await coordinator!.serviceMembership()
        h.store.failAtEntryCount = Int(before.head().seq + 1)
        do {
            try await coordinator!.removeRevokedService(record, ownerAccount: "ab01234567890123456789012345", portal: portal(transport), current: { true })
            XCTFail("uncertain committed checkpoint")
        } catch { XCTAssertEqual(error as? RemoteRecoveryError, .storageUncertain) }
        let count = await h.relay.appends.count, confirmations = h.ownerRequests.count
        coordinator = nil; coordinator = try h.coordinator()
        try await coordinator!.removeRevokedService(record, ownerAccount: "ab01234567890123456789012345", portal: portal(transport), current: { true })
        let after = await h.relay.appends.count
        XCTAssertEqual(after, count)
        XCTAssertEqual(h.ownerRequests.count, confirmations)
        XCTAssertNil(try coordinator!.pendingServiceRemovalID())
    }

    func testRemovalManagerRevokedDuringConfirmationCannotSignOrSend() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator(), transport = ServiceApprovalPortal()
        let record = try await revokedService(coordinator, transport: transport)
        let manager = try await addSecondManager(harness: h)
        h.ownerConfirmation = { _ in
            try await self.append(["action": "remove", "device_id": "manager-a"], harness: h,
                signer: "manager-b", identity: manager)
            return true
        }
        do {
            try await coordinator.removeRevokedService(record, ownerAccount: "ab01234567890123456789012345", portal: portal(transport), current: { true })
            XCTFail("removed manager")
        } catch { XCTAssertEqual(error as? RemoteRecoveryError, .requiresReview) }
        let log = await h.relay.log
        XCTAssertEqual(log?.member(deviceId: "manager-a")?.status, .removed)
        XCTAssertEqual(log?.member(deviceId: "service-test")?.status, .active)
        h.ownerConfirmation = nil
    }

    func testServiceApprovalResumesAfterLostPortalReplyWithoutResigningOrReposting() async throws {
        let h = RecoveryCoordinatorHarness()
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator()
        _ = try await coordinator!.setup()
        let approval = try await service(coordinator!)
        try await coordinator!.prepareService(approval)
        let transport = ServiceApprovalPortal()
        await transport.dropNextReply()
        do { try await coordinator!.approveService(approval, portal: portal(transport), current: { true }); XCTFail("reply should be lost") }
        catch { XCTAssertEqual(error as? AccountLoginError, .unavailable) }
        XCTAssertEqual(try coordinator!.pendingServiceApproval(), approval)
        let confirmations = h.ownerRequests.count
        coordinator = nil
        coordinator = try h.coordinator()
        let committed = try await coordinator!.serviceMembership()
        XCTAssertEqual(try coordinator!.serviceApprovalProgress(approval, membership: committed), .recorded)
        try await coordinator!.approveService(approval, portal: portal(transport), current: { true })
        XCTAssertNil(try coordinator!.pendingServiceApproval())
        XCTAssertEqual(h.ownerRequests.count, confirmations)
        let count = await transport.count(); XCTAssertEqual(count, 1)
        let remote = await h.relay.log
        XCTAssertEqual(remote?.member(deviceId: "service-test")?.roles, ["service"])
    }

    func testIndependentSDKKeyRechecksOwnerPolicyAndRecoversItsPortalApproval() async throws {
        let h = RecoveryCoordinatorHarness(), server = ServiceApprovalPortal(), portal = try portal(server)
        await server.setScopes(["agent.view"])
        var pauseDuringConfirmation = true
        var confirmations = 0
        h.serviceOwnerConfirmation = { _, _ in
            confirmations += 1
            if pauseDuringConfirmation { await server.setState("paused") }
            return true
        }
        let origin = "https://configured.example"
        var manager: AstationRecoveryCoordinator? = try h.coordinator(enrollmentTestStation: origin)
        _ = try await manager!.setup()
        try await append(["action": "add_host", "host": ["host_id": "host-a", "host_trust_gen": 1,
            "host_key": ["alg": "ed25519", "pub": recoveryTestBase64(await h.relay.hostPublicKey())]]], harness: h)
        let log = try await manager!.serviceMembership()
        let rows = try await portal.owned(stationOrigin: manager!.relayURL)
        let record = try XCTUnwrap(rows.first)
        let raw = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        let key = try recoveryTestJSON(["alg": "ed25519", "pub": recoveryTestBase64(raw)])
        let change = try RemoteServiceApproval(sdkPublicKeyJSON: key, record: record, issuer: portal.configuration.issuer,
            ownerAccount: portal.ownerAccount, hosts: ["host-a"], sessions: nil, projects: nil, log: log,
            managerID: manager!.managerID, now: AstationRecoveryCoordinator.clock())
        let ordinary = try h.coordinator()
        XCTAssertFalse(ordinary.sdkVerifierEnrollmentAvailable)
        do {
            try await ordinary.prepareService(change)
            XCTFail("A Station outside the joint run offered SDK enrollment")
        } catch AstationDelegatedControlError.notVerified {}
        try await manager!.prepareService(change)
        do {
            try await manager!.approveService(change, portal: portal, current: { true })
            XCTFail("Policy changed during confirmation")
        } catch AccountLoginError.changed {}
        let refused = await h.relay.log
        XCTAssertEqual(refused?.head(), log.head())
        pauseDuringConfirmation = false
        await server.setState("awaiting_approval")
        await server.dropNextReply()
        do {
            try await manager!.approveService(change, portal: portal, current: { true })
            XCTFail("Portal reply should be lost")
        } catch AccountLoginError.unavailable {}
        manager = nil
        manager = try h.coordinator(enrollmentTestStation: origin)
        let result = try await manager!.approveService(change, portal: portal, current: { true })
        XCTAssertEqual(result.membership.member(deviceId: "svc-" + record.id)?.authKey, PublicKeyData(alg: .ed25519, raw: raw))
        XCTAssertEqual(result.record.r9Svc, change.fingerprint)
        XCTAssertEqual(confirmations, 2)
        let posts = await server.count()
        XCTAssertEqual(posts, 1)
    }

    func testServiceApprovalAccountChangeDuringConfirmationSendsNoEntryOrPortalRequest() async throws {
        let h = RecoveryCoordinatorHarness(), transport = ServiceApprovalPortal()
        let coordinator = try h.coordinator(); _ = try await coordinator.setup()
        let approval = try await service(coordinator)
        try await coordinator.prepareService(approval)
        var current = true
        h.ownerConfirmation = { _ in current = false; return true }
        do { try await coordinator.approveService(approval, portal: portal(transport), current: { current }); XCTFail("account changed") }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .confirmationRequired) }
        let remote = await h.relay.log, count = await transport.count()
        XCTAssertNil(remote?.member(deviceId: "service-test")); XCTAssertEqual(count, 0)
    }

    func testRenewalRechecksPortalAfterOwnerPresenceAndRecoversAcceptedAppendDuringPause() async throws {
        let h = RecoveryCoordinatorHarness(), server = ServiceApprovalPortal()
        let id = "i-01234567890123456789012345", deviceID = "svc-" + id
        let clock = AstationRecoveryCoordinator.clock()
        var earlier = clock
        earlier.wallMs -= 2 * 86_400_000
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator(now: { earlier })
        _ = try await coordinator!.setup()
        let key = P256.Signing.PrivateKey().publicKey.x963Representation
        try await append(["action": "add", "member": ["device_id": deviceID, "kind": "service", "roles": ["service"],
            "auth_key": ["alg": "p256", "pub": recoveryTestBase64(key)],
            "scope": ["hosts": ["host-a"], "ops": ["prompt", "view"]], "expires_at": earlier.wallMs + 3_600_000]],
            harness: h, signedAt: earlier.wallMs + 1)
        coordinator = try h.coordinator()
        let live = try await coordinator!.serviceMembership()
        let fingerprint = try RemoteServiceKeyFingerprint.compute(XCTUnwrap(live.member(deviceId: deviceID)).authKey)
        let expiry = (clock.wallMs / 1_000 + 86_400) * 1_000
        await server.renew(key: fingerprint, expiry: Date(timeIntervalSince1970: Double(expiry) / 1_000))
        let portal = try portal(server), origin = coordinator!.relayURL
        let records = try await portal.owned(stationOrigin: origin)
        let record = try XCTUnwrap(records.first)
        XCTAssertTrue(try record.extendsSignedService(in: live, at: clock.wallMs))
        let action = try live.serviceRenewalAction(deviceId: deviceID, expiresAt: expiry, signedAt: clock.wallMs)
        let approval = try RemoteServiceApproval(operationID: "same-service", integrationID: id, issuer: portal.configuration.issuer,
            ownerAccount: portal.ownerAccount, stationOrigin: origin,
            bodyJSON: live.draftEntry(signer: "manager-a", signedAt: clock.wallMs, actionJson: action),
            log: live, managerID: "manager-a", now: clock, renewing: record)
        try await coordinator!.prepareService(approval)
        let before = await h.relay.appends.count
        h.ownerConfirmation = { _ in await server.setState("paused"); return true }
        do {
            _ = try await coordinator!.approveService(approval, portal: portal, current: { true })
            XCTFail("A pause during the owner's review must invalidate unsigned access")
        } catch { XCTAssertEqual(error as? AccountLoginError, .changed) }
        let refused = await h.relay.appends.count
        XCTAssertEqual(before, refused)
        XCTAssertEqual(try coordinator!.pendingServiceApproval(), approval)
        h.ownerConfirmation = nil
        await server.setState("ready")
        await h.relay.dropNextAppendReply()
        do {
            _ = try await coordinator!.approveService(approval, portal: portal, current: { true })
            XCTFail("Expected a lost Station reply")
        } catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .unavailable) }
        await server.setState("paused")
        let confirmations = h.ownerRequests.count, signs = h.identityCryptography.signingCalls
        coordinator = nil
        coordinator = try h.coordinator()
        let result = try await coordinator!.approveService(approval, portal: portal, current: { true })
        XCTAssertEqual(result.record.state, "paused")
        XCTAssertEqual(result.membership.member(deviceId: deviceID)?.expiresAt, expiry)
        XCTAssertEqual(try RemoteServiceKeyFingerprint.compute(XCTUnwrap(result.membership.member(deviceId: deviceID)).authKey), fingerprint)
        let appends = await h.relay.appends.count, posts = await server.count()
        XCTAssertEqual(appends, before + 1)
        XCTAssertEqual(posts, 0)
        XCTAssertEqual(h.ownerRequests.count, confirmations)
        XCTAssertEqual(h.identityCryptography.signingCalls, signs)
        XCTAssertNil(try coordinator!.pendingServiceApproval())
        let explanation = IntegrationApprovalViewController.approvalFailureMessage(
            RemoteVerifierGateError.expiredEnrolledService(deviceID), records: records, log: live, renewing: id)
        XCTAssertTrue(explanation.contains("fresh verifier evidence"))
    }

    func testServiceApprovalLostRelayReplyRetriesItsDurablySavedSignature() async throws {
        let h = RecoveryCoordinatorHarness(), transport = ServiceApprovalPortal()
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator(); _ = try await coordinator!.setup()
        let approval = try await service(coordinator!)
        try await coordinator!.prepareService(approval)
        let initial = try await coordinator!.serviceMembership()
        XCTAssertEqual(try coordinator!.serviceApprovalProgress(approval, membership: initial), .needsSignature)
        await h.relay.dropNextAppendReply()
        do { try await coordinator!.approveService(approval, portal: portal(transport), current: { true }); XCTFail("lost relay reply") }
        catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .unavailable) }
        let first = await h.relay.appends.last, confirmations = h.ownerRequests.count
        coordinator = nil; coordinator = try h.coordinator()
        let writesBeforeInspection = h.store.writes
        XCTAssertEqual(try coordinator!.serviceApprovalProgress(approval, membership: initial), .signed)
        XCTAssertEqual(h.store.writes, writesBeforeInspection)
        let current = try await coordinator!.serviceMembership()
        XCTAssertEqual(try coordinator!.serviceApprovalProgress(approval, membership: current), .recorded)
        XCTAssertThrowsError(try coordinator!.cancelUnsignedService(approval), "a signed retry must survive a new process")
        XCTAssertEqual(try coordinator!.pendingServiceApproval(), approval)
        try await coordinator!.approveService(approval, portal: portal(transport), current: { true })
        let retry = await h.relay.appends.last
        XCTAssertEqual(first, retry); XCTAssertEqual(h.ownerRequests.count, confirmations)
        XCTAssertNil(try coordinator!.pendingServiceApproval())
    }

    func testServiceReviewCanBeReplacedOnlyAfterAnAnchoredHeadSupersedesIt() async throws {
        let h = RecoveryCoordinatorHarness()
        let coordinator = try h.coordinator(); _ = try await coordinator.setup()
        let otherManager = try await addSecondManager(harness: h)
        let approval = try await service(coordinator)
        try await coordinator.prepareService(approval)
        do { try await coordinator.reviewServiceAgain(approval); XCTFail("unresolved draft must remain") } catch {}
        try await append(["action": "add_host", "host": ["host_id": "other-host", "host_trust_gen": 1,
            "host_key": ["alg": "ed25519", "pub": recoveryTestBase64(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)]]],
            harness: h, signer: "manager-b", identity: otherManager)
        let changed = try await coordinator.serviceMembership()
        XCTAssertEqual(try coordinator.serviceApprovalProgress(approval, membership: changed), .needsReview)
        try await coordinator.reviewServiceAgain(approval)
        XCTAssertNil(try coordinator.pendingServiceApproval())
        XCTAssertEqual((try checkpoint(h.store)["supersededServiceReviews"] as? [Data])?.count, 1)
    }
    func testChannelRefreshCommitsSignedMembershipAndAllowsViewOnlyButNeverRemovedDevices() async throws {
        let h = RecoveryCoordinatorHarness()
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator()
        _ = try await coordinator!.setup()
        try await append(["action": "add_host", "host": ["host_id": "host-a", "host_trust_gen": 1,
            "host_key": ["alg": "ed25519", "pub": recoveryTestBase64(await h.relay.hostPublicKey())]]], harness: h)
        let manager = try await addSecondManager(harness: h)
        try await append(["action": "set_roles", "device_id": "manager-a", "roles": ["view"]],
            harness: h, signer: "manager-b", identity: manager)
        let updatedValue = await h.relay.log
        let updated = try XCTUnwrap(updatedValue)
        try await coordinator!.refreshChannelMembership(hostID: "host-a", requiredHead: updated.head())
        XCTAssertEqual(try coordinator!.channelMembership(hostID: "host-a").member(deviceId: "manager-a")?.roles, ["view"])
        coordinator = nil
        coordinator = try h.coordinator()
        XCTAssertEqual(try coordinator!.channelMembership(hostID: "host-a").head(), updated.head())
        XCTAssertThrowsError(try coordinator!.channelMembership(hostID: "unknown-host"))
        do {
            try await coordinator!.refreshChannelMembership(hostID: "host-a", requiredHead: LogHead(seq: updated.head().seq, hash: String(repeating: "f", count: 64)))
            XCTFail("An authenticated head still needs a verified matching chain")
        } catch { XCTAssertEqual(error as? RemoteRecoveryError, .requiresReview) }
        try await append(["action": "remove", "device_id": "manager-a"], harness: h, signer: "manager-b", identity: manager)
        let removedValue = await h.relay.log
        let removed = try XCTUnwrap(removedValue)
        try await coordinator!.refreshChannelMembership(hostID: "host-a", requiredHead: removed.head())
        XCTAssertThrowsError(try coordinator!.channelMembership(hostID: "host-a"))
    }

    private func checkpoint(_ store: RecoveryMemoryCheckpoint) throws -> [String: Any] {
        try XCTUnwrap(PropertyListSerialization.propertyList(from: XCTUnwrap(store.bytes), format: nil) as? [String: Any])
    }

    func testOldEntryOnlyCheckpointMigratesAndCommitsImmediatelyWithoutNetworkOrResigning() async throws {
        let h = RecoveryCoordinatorHarness()
        _ = try await h.coordinator().setup()
        var old = try checkpoint(h.store)
        old.removeValue(forKey: "membership")
        h.store.bytes = try PropertyListSerialization.data(fromPropertyList: old, format: .binary, options: 0)
        let writes = h.store.writes
        let signatures = h.ownerRequests.count
        let appends = await h.relay.appends.count
        let loaded = try h.coordinator()
        XCTAssertEqual(h.store.writes, writes + 1)
        XCTAssertNotNil(try checkpoint(h.store)["membership"] as? String)
        XCTAssertEqual(h.ownerRequests.count, signatures)
        let after = await h.relay.appends.count
        XCTAssertEqual(after, appends)
        try loaded.checkpointPendingWaits()
    }

    func testFailedImmediateLoadCommitPreventsAnyOperationAndReloadReconcilesCommittedBytes() async throws {
        let h = RecoveryCoordinatorHarness()
        _ = try await h.coordinator().setup()
        let appends = await h.relay.appends.count
        let installs = h.keys.installs
        h.store.failAfterWrite = true
        XCTAssertThrowsError(try h.coordinator())
        XCTAssertEqual(h.keys.installs, installs)
        let after = await h.relay.appends.count
        XCTAssertEqual(after, appends)
        let resumed = try h.coordinator()
        _ = try await resumed.exportedKit()
        XCTAssertEqual(h.keys.installs, installs)
    }

    func testCorruptMembershipSnapshotFailsClosedWithoutDiscardingCheckpoint() async throws {
        let h = RecoveryCoordinatorHarness()
        _ = try await h.coordinator().setup()
        var corrupt = try checkpoint(h.store)
        corrupt["membership"] = "{}"
        h.store.bytes = try PropertyListSerialization.data(fromPropertyList: corrupt, format: .binary, options: 0)
        let before = h.store.bytes
        let writes = h.store.writes
        XCTAssertThrowsError(try h.coordinator())
        XCTAssertEqual(h.store.bytes, before)
        XCTAssertEqual(h.store.writes, writes)
    }

    func testConflictFreezeIsCommittedBeforeRefusalAndSurvivesAppRestart() async throws {
        let h = RecoveryCoordinatorHarness()
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator()
        let kit = try await coordinator!.setup()
        let storedChain = await h.relay.log
        let chain = try XCTUnwrap(storedChain)
        let genesis = try MembershipLog.verify(accountId: "account-a", genesisHash: kit.genesisHash,
            entries: [XCTUnwrap(chain.entries().first)], now: AstationRecoveryCoordinator.clock())
        let body = try genesis.draftEntry(signer: "manager-a", signedAt: AstationRecoveryCoordinator.clock().wallMs,
            actionJson: recoveryTestJSON(["action": "add_host", "host": ["host_id": "fork-host", "host_trust_gen": 1,
                "host_key": ["alg": "ed25519", "pub": recoveryTestBase64(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)]]]))
        let provider = AstationMembershipKeyProvider(identity: h.identity, keyID: "manager-a", publicKey: try h.identity.remotePublicKeys().signing)
        let request = try RemoteConfirmedSigner.membershipRequest(bodyJSON: body, keyID: "manager-a")
        let entry = try recoveryTestJSON(["body": JSONSerialization.jsonObject(with: Data(body.utf8)),
            "sig": recoveryTestBase64(provider.sign(request: request))])
        await h.relay.injectNextEntries([entry])
        do { _ = try await coordinator!.exportedKit(); XCTFail("fork must stop the operation") } catch {}
        let stored = try XCTUnwrap(checkpoint(h.store)["membership"] as? String)
        XCTAssertNotNil(try MembershipLog.fromStored(accountId: "account-a", genesisHash: kit.genesisHash,
            storedJson: stored, now: AstationRecoveryCoordinator.clock()).frozen())
        coordinator = nil
        coordinator = try h.coordinator()
        let signatures = h.ownerRequests.count
        do { _ = try await coordinator!.pairingKeys(nonce: Data(repeating: 8, count: 32)); XCTFail("freeze survives restart") } catch {}
        XCTAssertEqual(h.ownerRequests.count, signatures)
    }

    func testPendingRecoveryPeriodicCheckpointSurvivesRestartAndHaltsOnWriteFailure() async throws {
        let h = RecoveryCoordinatorHarness()
        let kit = try await h.coordinator().setup()
        let hostKey = await h.relay.hostPublicKey()
        try await append(["action": "add_host", "host": ["host_id": "host-a", "host_trust_gen": 3,
            "host_key": ["alg": "ed25519", "pub": recoveryTestBase64(hostKey)]]], harness: h)
        await h.relay.setHostOnline(true)
        let store = RecoveryMemoryCheckpoint()
        let identity = AtemE2EIdentity(storage: TestAtemStorage(), crypto: TestAtemCryptography())
        let keys = RecoveryMemoryKeys()
        let first = AstationRecoveryCoordinator.clock()
        var time = first
        func replacement() throws -> AstationRecoveryCoordinator {
            try AstationRecoveryCoordinator(accountID: "account-a", managerID: "replacement-a", identity: identity,
                relayURL: "https://configured.example", store: store, transport: h.relay, dataKeys: keys,
                allowNewDataKey: { false }, confirmOwner: { _ in false }, confirmReplacement: { _ in true },
                saveKit: { _ in false }, now: { time })
        }
        var coordinator: AstationRecoveryCoordinator? = try replacement()
        _ = try await coordinator!.restoreAccount(kit: kit)
        func at(_ hours: UInt64) -> HostClock {
            HostClock(wallMs: first.wallMs + hours * 3_600_000,
                monoMs: first.monoMs + hours * 3_600_000, bootId: first.bootId)
        }
        func deadline() throws -> UInt64? {
            let saved = try XCTUnwrap(checkpoint(store)["membership"] as? String)
            let log = try MembershipLog.fromStored(accountId: "account-a", genesisHash: kit.genesisHash, storedJson: saved, now: time)
            return try log.pendingRecovery(now: time).first?.effectiveAt
        }
        let original = try XCTUnwrap(deadline())
        time = at(10)
        try coordinator!.checkpointPendingWaits()
        coordinator = nil
        time = at(12)
        coordinator = try replacement()
        XCTAssertEqual(try deadline(), original, "An app restart must not restart the 24-hour wait")
        let appends = await h.relay.appends.count
        let installs = keys.installs
        store.failAfterWrite = true
        time = at(13)
        XCTAssertThrowsError(try coordinator!.checkpointPendingWaits())
        do { _ = try await coordinator!.exportedKit(); XCTFail("Uncertain periodic write must halt") }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .storageUncertain) }
        let after = await h.relay.appends.count
        XCTAssertEqual(after, appends)
        XCTAssertEqual(keys.installs, installs)
    }

    private func append(_ action: [String: Any], harness h: RecoveryCoordinatorHarness,
        signer: String = "manager-a", identity: AtemE2EIdentity? = nil, signedAt: UInt64? = nil,
        authorizeNewMembership: ((SignRequest) throws -> Void)? = nil) async throws {
        let stored = await h.relay.log
        let log = try XCTUnwrap(stored)
        let publisher = RemoteMembershipPublication(log: log, persist: { _ in })
        _ = try publisher.prepare(actionJSON: recoveryTestJSON(action), signer: signer, signedAt: signedAt ?? AstationRecoveryCoordinator.clock().wallMs)
        let identity = identity ?? h.identity
        let provider = AstationMembershipKeyProvider(identity: identity, keyID: signer, publicKey: try identity.remotePublicKeys().signing,
            authorizeNewMembership: authorizeNewMembership)
        let request = try publisher.sign(provider: provider, keyID: signer)
        _ = try await h.relay.append(genesisHash: log.genesisHash(), request: request)
        _ = try publisher.relayStored(now: AstationRecoveryCoordinator.clock())
    }

    private func addSecondManager(harness h: RecoveryCoordinatorHarness) async throws -> AtemE2EIdentity {
        try await addNativeMember("manager-b", roles: ["control", "manage", "view"], harness: h)
    }

    private func addNativeMember(_ device: String, roles: [String], harness h: RecoveryCoordinatorHarness) async throws -> AtemE2EIdentity {
        let identity = AtemE2EIdentity(storage: TestAtemStorage(), crypto: TestAtemCryptography())
        let keys = try identity.remotePublicKeys()
        try await append(["action": "add", "member": ["device_id": device, "kind": "native", "roles": roles,
            "auth_key": ["alg": "p256", "pub": recoveryTestBase64(keys.signing)],
            "enc_key": ["alg": "x25519", "pub": recoveryTestBase64(keys.encryption)]]], harness: h)
        return identity
    }

    func testRepeatedSetupReusesTheCommittedBackupWithoutSigningAgain() async throws {
        let h = RecoveryCoordinatorHarness()
        let coordinator = try h.coordinator()
        let kit = try await coordinator.setup()
        let reexported = try await coordinator.exportedKit()
        XCTAssertEqual(kit, reexported)
        XCTAssertEqual(h.ownerRequests.map(\.purpose), [.genesis, .keyBackup])
        let uploads = await h.relay.uploads
        XCTAssertEqual(uploads.count, 1)
    }

    // MARK: K rotation v2

    private func rotationKey(_ byte: UInt8) -> AccountDataKey {
        let key = Data(repeating: byte, count: 32)
        return AccountDataKey(kid: SHA256.hash(data: key).prefix(4).map { String(format: "%02x", $0) }.joined(), key: key)
    }

    /// A host joins and leaves after the newest k_backup: a rotation is due.
    private func addAndRemoveHost(harness h: RecoveryCoordinatorHarness) async throws {
        let hostKey = await h.relay.hostPublicKey()
        try await append(["action": "add_host", "host": ["host_id": "host-a", "host_trust_gen": 3,
            "host_key": ["alg": "ed25519", "pub": recoveryTestBase64(hostKey)]]], harness: h)
        try await append(["action": "remove_host", "host_id": "host-a"], harness: h)
    }

    private func assertKids(_ h: RecoveryCoordinatorHarness, _ expected: [String], _ message: String = "",
                            line: UInt = #line) async throws {
        let stored = await h.relay.log
        XCTAssertEqual(try XCTUnwrap(XCTUnwrap(stored).kBackup()).kids, expected, message, line: line)
    }

    func testTheFirstKeyCommitsOneKidAndIsAnnouncedOnlyAfterItsBackupCommits() async throws {
        let h = RecoveryCoordinatorHarness()
        let coordinator = try h.coordinator()
        var announced: [(kid: String, listed: [String]?, held: [String])] = []
        coordinator.onKeyCommitted = { kid in
            announced.append((kid, try? coordinator.custodyMembership().kBackup()?.kids, h.keys.keys.map(\.kid)))
            return true
        }
        _ = try await coordinator.setup()
        let kid = RecoveryMemoryKeys.generated.kid
        try await assertKids(h, [kid])
        XCTAssertEqual(announced.map(\.kid), [kid])
        XCTAssertEqual(announced.first?.listed, [kid], "announced on the committed list")
        XCTAssertEqual(announced.first?.held, [kid], "with the key installed")
        _ = try await coordinator.setup()
        XCTAssertEqual(announced.count, 1, "a repeated setup announces nothing new")
    }

    func testARemovalAfterTheNewestKBackupRotatesSilentlyAndKeepsKidsUpToTheNewestOn() async throws {
        let h = RecoveryCoordinatorHarness()
        let coordinator = try h.coordinator()
        var announced: [String] = []
        coordinator.onKeyCommitted = { announced.append($0); return true }
        _ = try await coordinator.setup()
        let first = RecoveryMemoryKeys.generated
        let noRemoval = try await coordinator.rotateKey(on: [], manual: false)
        XCTAssertNil(noRemoval, "nothing removed since the k_backup")

        try await addAndRemoveHost(harness: h)
        let second = rotationKey(0x21)
        h.keys.nextGenerated = [second]
        let prompts = h.ownerRequests.count
        let rotated = try await coordinator.rotateKey(on: [], manual: false)
        XCTAssertEqual(rotated, second.kid)
        XCTAssertEqual(h.ownerRequests.count, prompts, "a rotation by rule asks nobody")
        try await assertKids(h, [second.kid, first.kid])
        XCTAssertEqual(h.keys.keys, [second, first])
        XCTAssertEqual(announced, [first.kid, second.kid])
        let again = try await coordinator.rotateKey(on: [], manual: false)
        XCTAssertNil(again, "the new k_backup answers the removal")

        _ = try await addNativeMember("phone-gone", roles: ["view"], harness: h)
        try await append(["action": "remove", "device_id": "phone-gone"], harness: h)
        let third = rotationKey(0x22)
        h.keys.nextGenerated = [third]
        let pruned = try await coordinator.rotateKey(on: [second.kid], manual: false)
        XCTAssertEqual(pruned, third.kid)
        try await assertKids(h, [third.kid, second.kid], "on for the second key retired the first")
        XCTAssertEqual(h.keys.keys, [third, second], "this Mac keeps exactly what the k_backup lists")
        let stored = await h.relay.log
        let envelope = try await h.relay.backup(log: XCTUnwrap(stored))
        let kit = try await coordinator.exportedKit()
        XCTAssertEqual(try kit.openBackup(envelope), [third, second].map { AccountKey(kid: $0.kid, k: $0.key) })
    }

    func testRotateKeyFromSettingsAsksTheOwnerAndARotationNeedsEveryListedKey() async throws {
        let h = RecoveryCoordinatorHarness()
        let coordinator = try h.coordinator()
        _ = try await coordinator.setup()
        let first = RecoveryMemoryKeys.generated
        let manual = rotationKey(0x23)
        h.keys.nextGenerated = [manual]
        let prompts = h.ownerRequests.count
        let rotated = try await coordinator.rotateKey(on: [], manual: true)
        XCTAssertEqual(rotated, manual.kid)
        XCTAssertEqual(h.ownerRequests.dropFirst(prompts).map(\.purpose), [.keyBackup])
        try await assertKids(h, [manual.kid, first.kid])

        try await addAndRemoveHost(harness: h)
        h.keys.keys = [manual]
        h.keys.nextGenerated = [rotationKey(0x24)]
        do {
            _ = try await coordinator.rotateKey(on: [], manual: false)
            XCTFail("this Mac lacks a listed key")
        } catch { XCTAssertEqual(error as? AstationKeyRotationError, .keysMissing) }
        try await assertKids(h, [manual.kid, first.kid])
    }

    func testOfTwoMacsRotatingTheOneThatSeesANewerKBackupStops() async throws {
        let h = RecoveryCoordinatorHarness()
        let coordinator = try h.coordinator()
        _ = try await coordinator.setup()
        let first = RecoveryMemoryKeys.generated
        try await addAndRemoveHost(harness: h)
        let before = await h.relay.log
        let start = try XCTUnwrap(before).snapshot()

        // The other Mac: its own checkpoint and keys on the same Station.
        let otherStore = RecoveryMemoryCheckpoint()
        otherStore.bytes = h.store.bytes
        let otherKeys = RecoveryMemoryKeys()
        otherKeys.keys = h.keys.keys
        let theirs = rotationKey(0x31)
        otherKeys.nextGenerated = [theirs]
        let other = try AstationRecoveryCoordinator(accountID: "account-a", managerID: "manager-a", identity: h.identity,
            relayURL: "https://configured.example", store: otherStore, transport: h.relay, dataKeys: otherKeys,
            allowNewDataKey: { true }, confirmOwner: { _ in XCTFail("a rotation by rule asks nobody"); return false },
            confirmReplacement: { _ in true }, saveKit: { _ in true })
        let otherRotated = try await other.rotateKey(on: [], manual: false)
        XCTAssertEqual(otherRotated, theirs.kid)
        let afterOther = await h.relay.log
        let raced = try XCTUnwrap(afterOther).snapshot()

        // This Mac signs against the list before the other Mac's k_backup, which lands first.
        await h.relay.replaceLog(start)
        await h.relay.replaceAtNextAppend(raced)
        var announced: [String] = []
        coordinator.onKeyCommitted = { announced.append($0); return true }
        h.keys.nextGenerated = [rotationKey(0x32)]
        let mine = try await coordinator.rotateKey(on: [], manual: false)
        XCTAssertNil(mine, "the newer k_backup stops this Mac's rotation")
        try await assertKids(h, [theirs.kid, first.kid])
        XCTAssertEqual(h.keys.keys, [first], "the unused key is dropped, never installed")
        XCTAssertTrue(announced.isEmpty)
        let later = try await coordinator.rotateKey(on: [], manual: false)
        XCTAssertNil(later, "nothing is due after the other Mac's k_backup")
    }

    /// Review fix (#396): a k_backup that committed while its install failed is rotation work of its own, which the
    /// background finishes although no rotation is due any more.
    func testAKeyWhoseBackupCommittedButDidntInstallIsFinishedThoughNothingIsDue() async throws {
        let h = RecoveryCoordinatorHarness()
        let coordinator = try h.coordinator()
        var announced: [String] = []
        coordinator.onKeyCommitted = { announced.append($0); return true }
        _ = try await coordinator.setup()
        let first = RecoveryMemoryKeys.generated
        try await addAndRemoveHost(harness: h)
        let second = rotationKey(0x41)
        h.keys.nextGenerated = [second]
        h.keys.failNextInstall = true
        do {
            _ = try await coordinator.rotateKey(on: [], manual: false)
            XCTFail("the key store refused the install")
        } catch { XCTAssertEqual(error as? RemoteRecoveryError, .storageUncertain) }
        try await assertKids(h, [second.kid, first.kid])
        let committed = try coordinator.custodyMembership()
        XCTAssertFalse(RemoteKeyRotation.due(committed, now: AstationRecoveryCoordinator.clock()), "the k_backup answers the removal")
        XCTAssertTrue(coordinator.unfinishedKey, "yet the key isn't installed")
        XCTAssertEqual(h.keys.keys, [first])
        XCTAssertEqual(announced, [first.kid])

        let prompts = h.ownerRequests.count
        let finished = try await coordinator.rotateKey(on: [], manual: false)
        XCTAssertEqual(finished, second.kid)
        XCTAssertEqual(h.keys.keys, [second, first])
        XCTAssertEqual(announced, [first.kid, second.kid])
        XCTAssertEqual(h.ownerRequests.count, prompts, "nothing to sign: it committed already")
        XCTAssertFalse(coordinator.unfinishedKey)
        try await assertKids(h, [second.kid, first.kid])
    }

    /// Another Mac on the same Station, from a copy of `h`'s checkpoint, holding `keys`.
    private func otherMac(_ h: RecoveryCoordinatorHarness, store: RecoveryMemoryCheckpoint,
                          keys: [AccountDataKey], next: [AccountDataKey]) throws -> AstationRecoveryCoordinator {
        let otherKeys = RecoveryMemoryKeys()
        otherKeys.keys = keys
        otherKeys.nextGenerated = next
        return try AstationRecoveryCoordinator(accountID: "account-a", managerID: "manager-a", identity: h.identity,
            relayURL: "https://configured.example", store: store, transport: h.relay, dataKeys: otherKeys,
            allowNewDataKey: { true }, confirmOwner: { _ in XCTFail("a rotation by rule asks nobody"); return false },
            confirmReplacement: { _ in true }, saveKit: { _ in true })
    }

    /// This Mac commits `mine` but its install fails; another manager then rotates by rule, keeping `on`'s kids.
    private func commitUninstalledKeyThenRotateElsewhere(_ h: RecoveryCoordinatorHarness,
        _ coordinator: AstationRecoveryCoordinator, mine: AccountDataKey, theirs: [AccountDataKey],
        on: (_ index: Int) -> Set<String>) async throws {
        let otherStore = RecoveryMemoryCheckpoint()
        otherStore.bytes = h.store.bytes
        try await addAndRemoveHost(harness: h)
        h.keys.nextGenerated = [mine]
        h.keys.failNextInstall = true
        do {
            _ = try await coordinator.rotateKey(on: [], manual: false)
            XCTFail("the key store refused the install")
        } catch { XCTAssertEqual(error as? RemoteRecoveryError, .storageUncertain) }
        try await assertKids(h, [mine.kid, RecoveryMemoryKeys.generated.kid])
        // The other manager got `mine` from the k_backup with its Kit.
        let other = try otherMac(h, store: otherStore, keys: [mine, RecoveryMemoryKeys.generated], next: theirs)
        for (index, key) in theirs.enumerated() {
            _ = try await addNativeMember("phone-gone-\(index)", roles: ["view"], harness: h)
            try await append(["action": "remove", "device_id": "phone-gone-\(index)"], harness: h)
            let rotated = try await other.rotateKey(on: on(index), manual: false)
            XCTAssertEqual(rotated, key.kid)
        }
    }

    /// Review fix (#396, Codex): a key this Mac committed stays when another manager rotates after it and still lists
    /// it; it isn't current, so it isn't announced.
    func testACommittedKeyAnotherManagersLaterRotationStillListsIsKept() async throws {
        let h = RecoveryCoordinatorHarness()
        let coordinator = try h.coordinator()
        var announced: [String] = []
        coordinator.onKeyCommitted = { announced.append($0); return true }
        _ = try await coordinator.setup()
        let first = RecoveryMemoryKeys.generated, mine = rotationKey(0x51), theirs = rotationKey(0x52)
        try await commitUninstalledKeyThenRotateElsewhere(h, coordinator, mine: mine, theirs: [theirs], on: { _ in [] })
        try await assertKids(h, [theirs.kid, mine.kid, first.kid])
        XCTAssertEqual(h.keys.keys, [first])

        let after = try await coordinator.rotateKey(on: [], manual: false)
        XCTAssertNil(after, "the other manager's key is current")
        XCTAssertEqual(h.keys.keys, [mine, first], "the committed key stays with the listed keys")
        XCTAssertFalse(coordinator.unfinishedKey)
        XCTAssertEqual(announced, [first.kid])
        try await assertKids(h, [theirs.kid, mine.kid, first.kid])
    }

    /// Review fix (#396, Codex): once a later rotation no longer lists it, the committed key is dropped.
    func testACommittedKeyNoLaterRotationListsIsDropped() async throws {
        let h = RecoveryCoordinatorHarness()
        let coordinator = try h.coordinator()
        _ = try await coordinator.setup()
        let first = RecoveryMemoryKeys.generated, mine = rotationKey(0x53)
        let theirs = [rotationKey(0x54), rotationKey(0x55)]
        try await commitUninstalledKeyThenRotateElsewhere(h, coordinator, mine: mine, theirs: theirs,
            on: { $0 == 0 ? [] : [theirs[0].kid] })
        try await assertKids(h, [theirs[1].kid, theirs[0].kid])

        let after = try await coordinator.rotateKey(on: [], manual: false)
        XCTAssertNil(after)
        XCTAssertEqual(h.keys.keys, [first], "nothing this Mac holds is listed any more")
        XCTAssertFalse(coordinator.unfinishedKey)
    }

    /// Another manager rotated; this Mac holds only the old key.
    private func rotateOnAnotherManager(_ h: RecoveryCoordinatorHarness, first: AccountDataKey,
        theirs: AccountDataKey) async throws {
        let otherStore = RecoveryMemoryCheckpoint()
        otherStore.bytes = h.store.bytes
        let other = try otherMac(h, store: otherStore, keys: [first], next: [theirs])
        try await addAndRemoveHost(harness: h)
        let rotated = try await other.rotateKey(on: [], manual: false)
        XCTAssertEqual(rotated, theirs.kid)
        try await assertKids(h, [theirs.kid, first.kid])
    }

    /// Truck, 2026-12-22: after Wraith's rotation the Mac approved a pairing and backed up only the key it held,
    /// dropping Wraith's. An owner step now takes the listed keys with the Kit and writes no k_backup.
    func testAnOwnerStepAfterAnotherManagersRotationTakesItsKeyWithTheKitAndWritesNothing() async throws {
        let h = RecoveryCoordinatorHarness()
        let coordinator = try h.coordinator()
        _ = try await coordinator.setup()
        let first = RecoveryMemoryKeys.generated, theirs = rotationKey(0x56)
        try await rotateOnAnotherManager(h, first: first, theirs: theirs)
        let appends = await h.relay.appends.count, uploads = await h.relay.uploads.count
        let asked = h.ownerRequests.count, reads = await h.relay.backupReads

        _ = try await coordinator.setup()
        try await assertKids(h, [theirs.kid, first.kid], "the other manager's key stays listed")
        XCTAssertEqual(h.keys.keys, [theirs, first])
        let appendsAfter = await h.relay.appends.count, uploadsAfter = await h.relay.uploads.count
        XCTAssertEqual(appendsAfter, appends)
        XCTAssertEqual(uploadsAfter, uploads)
        XCTAssertEqual(h.ownerRequests.count, asked, "nothing to sign")
        let readsAfter = await h.relay.backupReads
        XCTAssertEqual(readsAfter, reads + 1, "the backup is read and opened once")
    }

    func testAnOwnerStepThatCantOpenAnotherManagersKeyBacksUpNothing() async throws {
        for unreadable in [false, true] {
            let h = RecoveryCoordinatorHarness()
            let coordinator = try h.coordinator()
            _ = try await coordinator.setup()
            let first = RecoveryMemoryKeys.generated, theirs = rotationKey(0x57)
            try await rotateOnAnotherManager(h, first: first, theirs: theirs)
            if unreadable { await h.relay.corruptEnvelopes() } else { await h.relay.forgetEnvelopes() }
            let appends = await h.relay.appends.count

            do {
                _ = try await coordinator.setup()
                XCTFail("the other manager's key isn't held")
            } catch { XCTAssertEqual(error as? AstationKeyRotationError, .keysMissing, "unreadable: \(unreadable)") }
            try await assertKids(h, [theirs.kid, first.kid])
            XCTAssertEqual(h.keys.keys, [first])
            let appendsAfter = await h.relay.appends.count
            XCTAssertEqual(appendsAfter, appends)
        }
    }

    /// A writer without a new key (here a Station switch's) whose upload reply was lost resumes after another manager
    /// rotated: it stops, drops its checkpoint, and the next try takes the newer keys with the Kit.
    func testAWriterWithoutANewKeyStopsWhenANewerKBackupLandedFirst() async throws {
        let h = RecoveryCoordinatorHarness()
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator()
        _ = try await coordinator!.setup()
        let first = RecoveryMemoryKeys.generated, theirs = rotationKey(0x5a)
        coordinator = nil
        let target = RecoveryMemoryRelay()
        await target.dropNextUploadReply()
        coordinator = try h.coordinator(relayURL: "https://new-station.example", transport: target)
        do {
            try await coordinator!.connectAccountSecurity(current: { true }, confirm: { true })
            XCTFail("lost the upload reply")
        } catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .unavailable) }
        XCTAssertNotNil(try checkpoint(h.store)["backup"])
        coordinator = nil

        let stored = await target.log
        let rotation = try RemoteRecoveryBackup(log: try XCTUnwrap(stored), kids: [theirs.kid, first.kid],
            signer: "manager-a", persist: { _ in })
        _ = try await rotation.publish(keys: [theirs, first].map { AccountKey(kid: $0.kid, k: $0.key) },
            managerID: "manager-a", transport: target, now: { AstationRecoveryCoordinator.clock() }, check: {}) { _, request in
                try RemoteConfirmedSigner(provider: AstationMembershipKeyProvider(identity: h.identity, keyID: "manager-a",
                    publicKey: try h.identity.remotePublicKeys().signing), request: request,
                    confirmedAt: AstationRecoveryCoordinator.clock().monoMs, now: { AstationRecoveryCoordinator.clock().monoMs })
            }

        coordinator = try h.coordinator(relayURL: "https://new-station.example", transport: target)
        do {
            try await coordinator!.connectAccountSecurity(current: { true }, confirm: { true })
            XCTFail("the newer k_backup landed first")
        } catch { XCTAssertEqual(error as? AstationKeyRotationError, .superseded) }
        XCTAssertNil(try checkpoint(h.store)["backup"])
        let after = await target.log
        XCTAssertEqual(try XCTUnwrap(after).kBackup()?.kids, [theirs.kid, first.kid])

        try await coordinator!.connectAccountSecurity(current: { true }, confirm: { true })
        XCTAssertEqual(h.keys.keys, [theirs, first])
        let final = await target.log
        XCTAssertEqual(try XCTUnwrap(final).kBackup()?.kids, [theirs.kid, first.kid])
    }

    /// Review fix (#397, Claude #4, the Mac's twin): a rotation whose backup writer failed drops its key and checkpoint,
    /// so the next try starts a new rotation instead of resuming the failed one forever.
    func testARotationWhoseWriterFailedStartsOverWithANewKey() async throws {
        let h = RecoveryCoordinatorHarness()
        let coordinator = try h.coordinator()
        _ = try await coordinator.setup()
        let first = RecoveryMemoryKeys.generated, failed = rotationKey(0x56), next = rotationKey(0x57)
        try await addAndRemoveHost(harness: h)
        h.keys.nextGenerated = [failed, next]
        // A max_occupied this far above the committed version stops the writer (relay misbehaviour).
        await h.relay.occupyNextUpload(5_000)
        do {
            _ = try await coordinator.rotateKey(on: [], manual: false)
            XCTFail("the writer failed")
        } catch { XCTAssertEqual(error as? RemoteRecoveryError, .requiresReview) }
        XCTAssertFalse(coordinator.unfinishedKey, "the failed rotation's key is dropped")
        XCTAssertNil(try checkpoint(h.store)["backup"], "and its writer checkpoint")
        try await assertKids(h, [first.kid])

        let rotated = try await coordinator.rotateKey(on: [], manual: false)
        XCTAssertEqual(rotated, next.kid)
        try await assertKids(h, [next.kid, first.kid])
        XCTAssertEqual(h.keys.keys, [next, first])
    }

    /// Review fix (#396): the pending-key journal gives way to a marker in one write, and the kid is offered again,
    /// across a relaunch too, until the key controller says it recorded it.
    func testACommittedKeyIsOfferedAgainUntilTheKeyRecordKeepsIt() async throws {
        let h = RecoveryCoordinatorHarness()
        let coordinator = try h.coordinator()
        var offered: [String] = []
        coordinator.onKeyCommitted = { offered.append($0); return false }
        _ = try await coordinator.setup()
        let kid = RecoveryMemoryKeys.generated.kid
        XCTAssertEqual(offered, [kid])
        coordinator.announceCommittedKey()
        XCTAssertEqual(offered, [kid, kid], "not recorded yet: offered again")

        let relaunched = try h.coordinator()
        var after: [String] = []
        relaunched.onKeyCommitted = { after.append($0); return true }
        relaunched.announceCommittedKey()
        XCTAssertEqual(after, [kid], "the marker outlives the process")
        relaunched.announceCommittedKey()
        XCTAssertEqual(after, [kid], "recorded: never offered again")
    }

    /// Review fix (#396): the background never prompts. A Settings rotation the owner didn't approve is left for the
    /// owner, unless a rule asks for a rotation now: then it finishes silently, as the rule's rotation.
    func testABackgroundRotationNeverPromptsForAKeyTheOwnerStarted() async throws {
        let h = RecoveryCoordinatorHarness()
        let coordinator = try h.coordinator()
        _ = try await coordinator.setup()
        // The declined backup keeps this Mac's append in flight: another manager removes the host.
        let other = try await addSecondManager(harness: h)
        let first = RecoveryMemoryKeys.generated
        let manual = rotationKey(0x42)
        h.keys.nextGenerated = [manual]
        h.approve = false
        do {
            _ = try await coordinator.rotateKey(on: [], manual: true)
            XCTFail("the owner declined")
        } catch {}
        h.approve = true
        XCTAssertFalse(coordinator.unfinishedKey, "the owner's key isn't the background's work")
        let prompts = h.ownerRequests.count
        let nothing = try await coordinator.rotateKey(on: [], manual: false)
        XCTAssertNil(nothing)
        XCTAssertEqual(h.ownerRequests.count, prompts, "no prompt from the background")
        try await assertKids(h, [first.kid])

        let hostKey = await h.relay.hostPublicKey()
        try await append(["action": "add_host", "host": ["host_id": "host-a", "host_trust_gen": 3,
            "host_key": ["alg": "ed25519", "pub": recoveryTestBase64(hostKey)]]], harness: h, signer: "manager-b", identity: other)
        try await append(["action": "remove_host", "host_id": "host-a"], harness: h, signer: "manager-b", identity: other)
        let rotated = try await coordinator.rotateKey(on: [], manual: false)
        XCTAssertEqual(rotated, manual.kid, "the removal's rotation finishes it")
        XCTAssertEqual(h.ownerRequests.count, prompts, "silently")
        try await assertKids(h, [manual.kid, first.kid])
    }

    /// Review fix (#396): Settings renders the key status again once the hub has its coordinator.
    @MainActor
    func testTheKeyStatusIsAnnouncedWhenTheHubGetsItsCoordinator() async throws {
        let h = RecoveryCoordinatorHarness()
        let coordinator = try h.coordinator()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = "Astation.key-status.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let settings = try AccountServiceSettings(portalURL: "https://portal.example", issuer: "https://auth.example",
            clientID: "astation", resource: "https://portal.example")
        let hub = AstationHubManager(skipProjectLoad: true,
            deviceSessionStore: SessionStore(storageURL: directory.appendingPathComponent("devices")),
            relayIdentityRepairDefaults: defaults, atemE2EIdentity: h.identity,
            sessionJournal: AtemSessionJournal(), portalSettings: settings, accountDefaults: defaults)
        hub._testRelayUrlOverride = "https://configured.example"
        try await Task.sleep(nanoseconds: 50_000_000)
        let changed = expectation(forNotification: .accountKeyChanged, object: nil)
        hub._testInstallRecovery(coordinator)
        await fulfillment(of: [changed], timeout: 2)
    }

    func testKeyRotationBacksUpCurrentAndRetainedKeysBeforeInstallAndRetriesExactBytes() async throws {
        let h = RecoveryCoordinatorHarness()
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator()
        let kit = try await coordinator!.setup()
        let old = h.keys.keys
        let next = AccountDataKey(kid: "89abcdef", key: Data(repeating: 0x72, count: 32))
        await h.relay.dropNextUploadReply()
        do { try await coordinator!.installBackedUpKey(next); XCTFail("the upload reply was lost") } catch {}
        XCTAssertEqual(h.keys.keys, old)
        coordinator = nil
        coordinator = try h.coordinator()
        try await coordinator!.installBackedUpKey(next)
        XCTAssertEqual(h.keys.keys, [next] + old)
        let logValue = await h.relay.log
        let log = try XCTUnwrap(logValue)
        let envelope = try await h.relay.backup(log: log)
        XCTAssertEqual(try kit.openBackup(envelope), ([next] + old).map { AccountKey(kid: $0.kid, k: $0.key) })
        let uploads = await h.relay.uploads
        XCTAssertEqual(uploads[1], uploads[2])
        XCTAssertEqual(h.ownerRequests.map(\.purpose), [.genesis, .keyBackup, .keyBackup])
    }

    func testRestoreWaitsForHostThenPublishesExactlyOneReplacementAndCanResumeAfterApproval() async throws {
        let h = RecoveryCoordinatorHarness()
        let kit = try await h.coordinator().setup()
        let hostKey = await h.relay.hostPublicKey()
        try await append(["action": "add_host", "host": ["host_id": "host-a", "host_trust_gen": 3,
            "host_key": ["alg": "ed25519", "pub": recoveryTestBase64(hostKey)]]], harness: h)
        let restoredStore = RecoveryMemoryCheckpoint()
        let restoredKeys = RecoveryMemoryKeys()
        let restoredIdentity = AtemE2EIdentity(storage: TestAtemStorage(), crypto: TestAtemCryptography())
        var replacementApprovals = 0
        func replacement() throws -> AstationRecoveryCoordinator {
            try AstationRecoveryCoordinator(accountID: "account-a", managerID: "replacement-a", identity: restoredIdentity,
                relayURL: "https://configured.example", store: restoredStore, transport: h.relay, dataKeys: restoredKeys,
                allowNewDataKey: { false }, confirmOwner: { _ in XCTFail("no new genesis or backup needed"); return false },
                confirmReplacement: { _ in replacementApprovals += 1; return true }, saveKit: { _ in XCTFail("retain the imported kit"); return false })
        }
        var coordinator: AstationRecoveryCoordinator? = try replacement()
        let waiting = try await coordinator!.restoreAccount(kit: kit)
        XCTAssertTrue(waiting.contains("reach one"))
        XCTAssertEqual(restoredKeys.installs, 0)
        XCTAssertEqual(replacementApprovals, 0)
        await h.relay.setHostOnline(true)
        let status = try await coordinator!.restoreAccount(kit: kit)
        XCTAssertTrue(status.contains("Recovery requested"))
        XCTAssertEqual(restoredKeys.keys, h.keys.keys)
        XCTAssertTrue(try restoredIdentity.recoveryIsSaved())
        XCTAssertEqual(replacementApprovals, 1)
        do {
            _ = try await coordinator!.pairingKeys(nonce: Data(repeating: 9, count: 32))
            XCTFail("a pending replacement cannot pair")
        } catch { XCTAssertEqual(error as? RemoteRecoveryError, .enrollmentPending) }
        coordinator = nil
        coordinator = try replacement()
        _ = try await coordinator!.restoreAccount(kit: kit)
        XCTAssertEqual(replacementApprovals, 1)
        let storedLog = await h.relay.log
        let log = try XCTUnwrap(storedLog)
        let recovery = try XCTUnwrap(log.entries().last)
        let target = try XCTUnwrap(signedObjectInfo(json: recovery).entryHash)
        try await append(["action": "recovery_approve", "target": target], harness: h)
        let keys = try await coordinator!.pairingKeys(nonce: Data(repeating: 9, count: 32))
        XCTAssertEqual(keys.genesisHash, kit.genesisHash)
        let reexported = try await coordinator!.exportedKit()
        XCTAssertEqual(reexported, kit)
        XCTAssertEqual(replacementApprovals, 1)
        let published = await h.relay.appends
        XCTAssertEqual(try published.filter {
            let object = try JSONSerialization.jsonObject(with: Data($0.entryJson.utf8)) as? [String: Any]
            return (object?["body"] as? [String: Any])?["action"] as? String == "recovery_add"
        }.count, 1)
    }

    func testSetupPublishesGenesisAndBackupBeforeInstallingK() async throws {
        let h = RecoveryCoordinatorHarness()
        let kit = try await h.coordinator().setup()
        XCTAssertEqual(kit.accountID, "account-a")
        XCTAssertEqual(h.ownerRequests.map(\.purpose), [.genesis, .keyBackup])
        XCTAssertEqual(h.savedKits, [kit.text()])
        XCTAssertEqual(h.keys.installs, 1)
        let storedLog = await h.relay.log
        let log = try XCTUnwrap(storedLog)
        XCTAssertEqual(log.kBackup()?.kids, [RecoveryMemoryKeys.generated.kid])
        XCTAssertEqual(log.head().seq, 2)
        XCTAssertEqual(kit.genesisHash, log.genesisHash())
    }

    func testFreshManagerCanReachFirstVerificationBeforeAnEncryptionStateExists() async throws {
        let h = RecoveryCoordinatorHarness()
        h.allowNewDataKey = false
        let kit = try await h.coordinator().exportedKit()
        let coordinator = try h.coordinator()
        let nonce = Data(repeating: 9, count: 32)
        let keys = try await coordinator.pairingKeys(nonce: nonce)
        XCTAssertEqual(keys.genesisHash, kit.genesisHash)
        XCTAssertEqual(h.ownerRequests.map(\.purpose), [.genesis])
        XCTAssertEqual(h.savedKits, [kit.text()])
        XCTAssertTrue(h.keys.keys.isEmpty)
        do {
            _ = try await coordinator.setup()
            XCTFail("An operation requiring a backup must still refuse")
        } catch AtemIdentityError.invalidState {}

        // Keys lost after a backup committed: the Kit opens it again, and nothing new is made or signed.
        h.allowNewDataKey = true
        _ = try await coordinator.setup()
        let committed = h.keys.keys
        h.keys.keys = []
        h.allowNewDataKey = false
        let asked = h.ownerRequests.count
        _ = try await h.coordinator().pairingKeys(nonce: nonce)
        XCTAssertEqual(h.keys.keys, committed)
        XCTAssertEqual(h.ownerRequests.count, asked)
    }

    func testLostGenesisReplyRestartsWithTheExactSignedEntryAndNoSecondGenesisConfirmation() async throws {
        let h = RecoveryCoordinatorHarness()
        await h.relay.dropNextAppendReply()
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator()
        do { _ = try await coordinator!.setup(); XCTFail("lost reply must be reported") } catch {}
        XCTAssertTrue(h.savedKits.isEmpty)
        XCTAssertTrue(h.keys.keys.isEmpty)
        coordinator = nil
        coordinator = try h.coordinator()
        _ = try await coordinator!.setup()
        let requests = await h.relay.appends
        XCTAssertEqual(requests[0], requests[1])
        XCTAssertEqual(h.ownerRequests.filter { $0.purpose == .genesis }.count, 1)
        XCTAssertEqual(h.keys.installs, 1)
    }

    func testLostBackupUploadReplyRestartsWithoutResealingOrSigningASibling() async throws {
        let h = RecoveryCoordinatorHarness()
        await h.relay.dropNextUploadReply()
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator()
        do { _ = try await coordinator!.setup(); XCTFail("lost reply must be reported") } catch {}
        XCTAssertEqual(h.keys.installs, 0)
        coordinator = nil
        coordinator = try h.coordinator()
        _ = try await coordinator!.setup()
        let uploads = await h.relay.uploads
        XCTAssertEqual(uploads.count, 2)
        XCTAssertEqual(uploads[0], uploads[1])
        XCTAssertEqual(h.ownerRequests.filter { $0.purpose == .keyBackup }.count, 1)
        XCTAssertEqual(h.keys.installs, 1)
    }

    func testKeychainInstallFailureAfterBackupCommitResumesWithoutAnotherSignatureOrUpload() async throws {
        let h = RecoveryCoordinatorHarness()
        h.keys.failNextInstall = true
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator()
        do { _ = try await coordinator!.setup(); XCTFail("Keychain failure must be reported") }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .storageUncertain) }
        XCTAssertTrue(h.keys.keys.isEmpty)
        let committedValue = await h.relay.log
        let committed = try XCTUnwrap(committedValue)
        XCTAssertEqual(committed.head().seq, 2)
        let requests = h.ownerRequests
        let uploads = await h.relay.uploads
        coordinator = nil
        coordinator = try h.coordinator()
        let kit = try await coordinator!.setup()
        XCTAssertEqual(kit.genesisHash, committed.genesisHash())
        XCTAssertEqual(h.ownerRequests, requests)
        let retriedUploads = await h.relay.uploads
        XCTAssertEqual(retriedUploads, uploads)
        XCTAssertEqual(h.keys.keys.map(\.kid), committed.kBackup()?.kids)
        XCTAssertEqual(h.keys.installs, 1)
    }

    func testUncertainCheckpointAfterKeyInstallHaltsThenRestartsIdempotently() async throws {
        let h = RecoveryCoordinatorHarness()
        h.keys.didInstall = { h.store.failAfterWrite = true }
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator()
        do { _ = try await coordinator!.setup(); XCTFail("the final checkpoint reply was lost") }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .storageUncertain) }
        let installed = h.keys.keys
        XCTAssertEqual(installed.count, 1)
        let appends = await h.relay.appends
        let uploads = await h.relay.uploads
        do { _ = try await coordinator!.setup(); XCTFail("uncertain storage must halt this instance") }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .storageUncertain) }
        h.keys.didInstall = nil
        coordinator = nil
        coordinator = try h.coordinator()
        _ = try await coordinator!.setup()
        XCTAssertEqual(h.keys.keys, installed)
        XCTAssertEqual(h.keys.installs, 1)
        let finalAppends = await h.relay.appends
        let finalUploads = await h.relay.uploads
        XCTAssertEqual(finalAppends, appends)
        XCTAssertEqual(finalUploads, uploads)
        XCTAssertEqual(h.ownerRequests.map(\.purpose), [.genesis, .keyBackup])
    }

    func testRotationWithLostCommitReplyKeepsOldKeyUntilRestartConfirmsTheExactBackup() async throws {
        let h = RecoveryCoordinatorHarness()
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator()
        let kit = try await coordinator!.setup()
        let old = h.keys.keys
        let next = AccountDataKey(kid: "89abcdef", key: Data(repeating: 0x72, count: 32))
        await h.relay.dropNextAppendReply()
        do { try await coordinator!.installBackedUpKey(next); XCTFail("the commit reply was lost") } catch {}
        XCTAssertEqual(h.keys.keys, old)
        let committedValue = await h.relay.log
        let committed = try XCTUnwrap(committedValue)
        let committedHead = committed.head()
        let envelope = try await h.relay.backup(log: committed)
        XCTAssertEqual(try kit.openBackup(envelope), ([next] + old).map { AccountKey(kid: $0.kid, k: $0.key) })
        coordinator = nil
        coordinator = try h.coordinator()
        try await coordinator!.installBackedUpKey(next)
        XCTAssertEqual(h.keys.keys, [next] + old)
        let finalLogValue = await h.relay.log
        let finalLog = try XCTUnwrap(finalLogValue)
        XCTAssertEqual(finalLog.head(), committedHead)
        XCTAssertEqual(h.ownerRequests.map(\.purpose), [.genesis, .keyBackup, .keyBackup])
        let uploads = await h.relay.uploads
        XCTAssertTrue(uploads.dropFirst().allSatisfy { $0 == envelope })
    }

    func testConcurrentSetupWhileOwnerDialogIsOpenIsBusyAndCreatesOnlyOneRoot() async throws {
        let h = RecoveryCoordinatorHarness()
        let entered = expectation(description: "owner confirmation is open")
        var release: CheckedContinuation<Bool, Never>?
        h.ownerConfirmation = { request in
            if request.purpose == .genesis {
                return await withCheckedContinuation { release = $0; entered.fulfill() }
            }
            return true
        }
        let coordinator = try h.coordinator()
        let first = Task { try await coordinator.setup() }
        await fulfillment(of: [entered], timeout: 5)
        do { _ = try await coordinator.exportedKit(); XCTFail("overlapping operations must be refused") }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .busy) }
        let beforeApproval = await h.relay.appends
        XCTAssertTrue(beforeApproval.isEmpty)
        release?.resume(returning: true)
        let kit = try await first.value
        let reexported = try await coordinator.exportedKit()
        XCTAssertEqual(kit, reexported)
        XCTAssertEqual(h.ownerRequests.map(\.purpose), [.genesis, .keyBackup])
    }

    func testMembershipCASRaceRequiresConfirmationOfTheNewExactBackupBody() async throws {
        let h = RecoveryCoordinatorHarness()
        let coordinator = try h.coordinator()
        let kit = try await coordinator.setup()
        let old = h.keys.keys
        let manager = try await addSecondManager(harness: h)
        var raced = false
        h.ownerConfirmation = { [self] request in
            if request.purpose == .keyBackup, !raced {
                raced = true
                let hostKey = await h.relay.hostPublicKey()
                try await append(["action": "add_host", "host": ["host_id": "host-a", "host_trust_gen": 3,
                    "host_key": ["alg": "ed25519", "pub": recoveryTestBase64(hostKey)]]], harness: h,
                    signer: "manager-b", identity: manager)
            }
            XCTAssertEqual(h.keys.keys, old)
            return true
        }
        defer { h.ownerConfirmation = nil }
        let next = AccountDataKey(kid: "89abcdef", key: Data(repeating: 0x72, count: 32))
        try await coordinator.installBackedUpKey(next)
        let backups = Array(h.ownerRequests.filter { $0.purpose == .keyBackup }.dropFirst())
        XCTAssertEqual(backups.count, 2)
        XCTAssertNotEqual(backups.first?.bodyJson, backups.last?.bodyJson)
        let logValue = await h.relay.log
        let log = try XCTUnwrap(logValue)
        XCTAssertNotNil(log.host(hostId: "host-a"))
        XCTAssertEqual(log.head().seq, 5)
        let envelope = try await h.relay.backup(log: log)
        XCTAssertEqual(try kit.openBackup(envelope).map(\.kid), h.keys.keys.map(\.kid))
        XCTAssertEqual(h.keys.keys, [next] + old)
        XCTAssertEqual(h.keys.installs, 2)
    }

    func testManagerRemovalDuringOwnerConfirmationCannotCommitBackupOrInstallKey() async throws {
        let h = RecoveryCoordinatorHarness()
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator()
        _ = try await coordinator!.setup()
        let old = h.keys.keys
        let manager = try await addSecondManager(harness: h)
        h.ownerConfirmation = { [self] request in
            if request.purpose == .keyBackup {
                try await append(["action": "remove", "device_id": "manager-a"], harness: h,
                    signer: "manager-b", identity: manager)
            }
            return true
        }
        defer { h.ownerConfirmation = nil }
        let next = AccountDataKey(kid: "89abcdef", key: Data(repeating: 0x72, count: 32))
        do { try await coordinator!.installBackedUpKey(next); XCTFail("a removed manager cannot commit") } catch {}
        XCTAssertEqual(h.keys.keys, old)
        let logValue = await h.relay.log
        let log = try XCTUnwrap(logValue)
        XCTAssertEqual(log.kBackup()?.kids, old.map(\.kid))
        coordinator = nil
        coordinator = try h.coordinator()
        do { _ = try await coordinator!.setup(); XCTFail("restart must retain the removal") }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .requiresReview) }
        XCTAssertEqual(h.keys.installs, 1)
        XCTAssertEqual(h.ownerRequests.map(\.purpose), [.genesis, .keyBackup, .keyBackup])
    }

    func testRestoreWithLostEnrollmentReplyResumesWithoutASecondConsentOrReplacementEntry() async throws {
        let h = RecoveryCoordinatorHarness()
        let kit = try await h.coordinator().setup()
        let hostKey = await h.relay.hostPublicKey()
        try await append(["action": "add_host", "host": ["host_id": "host-a", "host_trust_gen": 3,
            "host_key": ["alg": "ed25519", "pub": recoveryTestBase64(hostKey)]]], harness: h)
        await h.relay.setHostOnline(true)
        let store = RecoveryMemoryCheckpoint()
        let keys = RecoveryMemoryKeys()
        let identity = AtemE2EIdentity(storage: TestAtemStorage(), crypto: TestAtemCryptography())
        var approvals = 0
        func replacement() throws -> AstationRecoveryCoordinator {
            try AstationRecoveryCoordinator(accountID: "account-a", managerID: "replacement-a", identity: identity,
                relayURL: "https://configured.example", store: store, transport: h.relay, dataKeys: keys,
                allowNewDataKey: { false }, confirmOwner: { _ in XCTFail("retain the original genesis"); return false },
                confirmReplacement: { _ in approvals += 1; return true }, saveKit: { _ in false })
        }
        await h.relay.dropNextAppendReply()
        var coordinator: AstationRecoveryCoordinator? = try replacement()
        do { _ = try await coordinator!.restoreAccount(kit: kit); XCTFail("the enrollment reply was lost") } catch {}
        XCTAssertEqual(keys.keys, h.keys.keys)
        XCTAssertEqual(approvals, 1)
        let committedValue = await h.relay.log
        let head = try XCTUnwrap(committedValue).head()
        coordinator = nil
        coordinator = try replacement()
        _ = try await coordinator!.restoreAccount(kit: kit)
        XCTAssertEqual(approvals, 1)
        let resumedValue = await h.relay.log
        XCTAssertEqual(try XCTUnwrap(resumedValue).head(), head)
        let requests = await h.relay.appends
        let recovery = try requests.filter {
            let object = try JSONSerialization.jsonObject(with: Data($0.entryJson.utf8)) as? [String: Any]
            return (object?["body"] as? [String: Any])?["action"] as? String == "recovery_add"
        }
        XCTAssertFalse(recovery.isEmpty)
        XCTAssertTrue(recovery.allSatisfy { $0 == recovery.first })
        do { _ = try await coordinator!.pairingKeys(nonce: Data(repeating: 9, count: 32)); XCTFail("still pending") }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .enrollmentPending) }
    }

    func testOwnerOrKitSaveCancellationRetainsThePreparedOperationAndNeverInstallsKeys() async throws {
        for denyOwner in [false, true] {
            let h = RecoveryCoordinatorHarness()
            h.approve = !denyOwner; h.save = denyOwner
            let coordinator = try h.coordinator()
            do { _ = try await coordinator.setup(); XCTFail("cancellation must be reported") } catch {}
            XCTAssertNotNil(h.store.bytes)
            XCTAssertEqual(h.keys.installs, 0)
            if denyOwner { let requests = await h.relay.appends; XCTAssertTrue(requests.isEmpty) }
        }
    }

    func testDelegatedControlsStayOffByDefaultBeforeAnySignatureOrDelivery() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator(), transport = ServiceApprovalPortal()
        let record = try await revokedService(coordinator, transport: transport)
        let before = h.ownerRequests.count
        XCTAssertFalse(coordinator.delegatedControlsAvailable)
        do {
            _ = try await coordinator.prepareServiceControl(record, portal: portal(transport), interruptOnly: false,
                interruptRunning: false, current: { true })
            XCTFail("production gate was bypassed")
        } catch { XCTAssertTrue(error is AstationDelegatedControlError) }
        let controls = await h.relay.controls()
        XCTAssertTrue(controls.isEmpty)
        XCTAssertEqual(h.ownerRequests.count, before)
    }

    private func recoveryCopySource(_ h: RecoveryCoordinatorHarness, authority: RecoveryCopyAuthority,
        checkpointStore: AstationRecoveryCheckpointStorage? = nil) async throws
        -> (AstationRecoveryCoordinator, RemoteControlRecoveryContext, String) {
        let coordinator = try h.coordinator(checkpointStore: checkpointStore,
            authorizeDelegatedControl: { _ in }, controlRecoveryAuthority: authority)
        let portalTransport = ServiceApprovalPortal()
        let record = try await activeService(coordinator, transport: portalTransport)
        let client = try portal(portalTransport)
        let review = try await coordinator.prepareServiceControl(record, portal: client, interruptOnly: false,
            interruptRunning: true, current: { true })
        let result = try await coordinator.commitServiceControl(review, portal: client, current: { true })
        let retainedLog = await h.relay.log
        let log = try XCTUnwrap(retainedLog)
        let context = try RemoteControlRecoveryContext(accountID: log.accountId(), genesisHash: log.genesisHash(),
            stationOrigin: "https://configured.example", generation: 2, planID: UUID().uuidString.lowercased(),
            sourceHash: String(repeating: "a", count: 64), evidenceHash: String(repeating: "b", count: 64),
            candidateFeedID: UUID().uuidString.lowercased(), membershipHead: log.head())
        authority.context = context; authority.original = result.recordJSON
        return (coordinator, context, review.recordID)
    }

    func testNativeSignerReportRequiresConsentAndRecoversExactReceiptAfterRestart() async throws {
        let h = RecoveryCoordinatorHarness()
        let (_, context, _) = try await recoveryCopySource(h, authority: RecoveryCopyAuthority())
        let savedLog = await h.relay.log
        let log = try XCTUnwrap(savedLog)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecoveryReportHTTPStub.self]
        let http = try RemoteRecoveryHTTP(relayURL: context.stationOrigin, configuration: config, accessToken: { "native-test" })
        let rosterOwner = try h.coordinator(confirmProcessRoster: { true })
        XCTAssertEqual(try rosterOwner.localSignerReportSlot(context), "astation-macos")
        let review = try await rosterOwner.prepareProcessReview(member: "manager-a", current: { true })
        try await rosterOwner.acceptProcessReview(review, lines: ["offline AQEBAQEBAQEBAQEBAQEBAQ",
            "truck " + verifierReportProcess()], current: { true })
        XCTAssertEqual(try rosterOwner.localSignerReportSlot(context), "truck")
        let wall = AstationRecoveryCoordinator.clock().wallMs
        let challenge = try signerReportChallenge(signer: "member:manager-a", slot: "truck", origin: context.stationOrigin,
            connection: 1, issuedAt: wall, expiresAt: wall + 30_000, recovery: context.signerReportRecovery)
        var deliveries: [Data] = []
        RecoveryReportHTTPStub.lock.withLock {
            RecoveryReportHTTPStub.response = { request, data in
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer native-test")
                switch request.url?.lastPathComponent {
                case "entries":
                    return try JSONSerialization.data(withJSONObject: ["head": ["seq": log.head().seq, "hash": log.head().hash] as [String: Any],
                        "entries": [], "more": false] as [String: Any])
                case "signer-challenges":
                    let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                    XCTAssertEqual(fields["slot"] as? String, "truck")
                    return Data(challenge.utf8)
                case "signer-reports":
                    deliveries.append(data)
                    let input = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                    func json(_ value: Any) throws -> String {
                        String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
                    }
                    let records = try XCTUnwrap(input["records"] as? [Any]).map(json)
                    let checked = try verifySignerReport(log: log, reportJson: json(XCTUnwrap(input["report"])),
                        expectedChallengeJson: challenge, exportedRecordsJson: records,
                        exportedProcesses: XCTUnwrap(input["processes"] as? [String]), nowMs: wall)
                    XCTAssertTrue(checked.atHead)
                    XCTAssertEqual(checked.slot, "truck")
                    XCTAssertEqual(checked.process, verifierReportProcess())
                    XCTAssertEqual(checked.journal.records, 1)
                    if deliveries.count == 1 { throw URLError(.networkConnectionLost) }
                    let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                    return try JSONSerialization.data(withJSONObject: ["plan_id": context.planID,
                        "retained_only": true, "submission_hash": deliveries.count == 2 ? "wrong" : hash] as [String: Any])
                default: XCTFail("unexpected Station path"); throw URLError(.badURL)
                }
            }
        }
        defer { RecoveryReportHTTPStub.lock.withLock { RecoveryReportHTTPStub.response = nil } }
        let coordinator = try h.coordinator(transport: http, authorizeDelegatedControl: { _ in })
        let preview = try coordinator.localControlAuthorInventory(stationOrigin: context.stationOrigin, current: { true })
        weak var openJournal: RemoteControlSigningJournal?
        h.protectedJournal = { log, id in
            XCTAssertNil(openJournal, "A second operation must be able to acquire the key lock")
            let journal = try RemoteControlSigningJournal(log: log, memberID: id,
                read: { h.authorBytes[id] }, persist: { h.authorBytes[id] = $0 })
            openJournal = journal
            return journal
        }
        h.ownerConfirmation = { _ in
            XCTAssertNil(openJournal, "Only the durable hold should survive while waiting for the owner")
            return h.approve
        }
        defer { h.protectedJournal = nil; h.ownerConfirmation = nil }
        let prompts = h.ownerRequests.count
        do { try await coordinator.submitSignerReport(context, slot: "astation-macos", preview: preview, current: { true }); XCTFail() }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .requiresReview) }
        XCTAssertEqual(h.ownerRequests.count, prompts)
        XCTAssertNoThrow(try coordinator.requireServiceStopChange(origin: context.stationOrigin))
        h.approve = false
        do { try await coordinator.submitSignerReport(context, slot: "truck", preview: preview, current: { true }); XCTFail() }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .confirmationRequired) }
        XCTAssertEqual(h.ownerRequests.last?.purpose, .signerReport)
        XCTAssertThrowsError(try coordinator.requireServiceStopChange(origin: context.stationOrigin)) {
            XCTAssertTrue($0 is RemoteControlRecoveryHold)
        }
        XCTAssertTrue(deliveries.isEmpty)
        h.approve = true
        do { try await coordinator.submitSignerReport(context, slot: "truck", preview: preview, current: { true }); XCTFail() }
        catch { XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost) }
        let count = h.ownerRequests.count
        let reopened = try h.coordinator(transport: http)
        do { _ = try await reopened.retrySignerReport(context, current: { true }); XCTFail() }
        catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .invalidResponse) }
        let ok = try await reopened.retrySignerReport(context, current: { true })
        XCTAssertTrue(ok)
        XCTAssertEqual(deliveries.count, 3)
        XCTAssertEqual(Set(deliveries).count, 1)
        XCTAssertEqual(h.ownerRequests.count, count)
        XCTAssertThrowsError(try reopened.requireServiceStopChange(origin: context.stationOrigin))
    }

    private func preparedRecoverySource(_ h: RecoveryCoordinatorHarness) async throws
        -> (AstationRecoveryCoordinator, RemoteControlRecoveryPreparation) {
        let coordinator = try h.coordinator()
        _ = try await coordinator.setup()
        let retained = await h.relay.log
        let log = try XCTUnwrap(retained)
        let context = try RemoteControlRecoveryContext(accountID: log.accountId(), genesisHash: log.genesisHash(),
            stationOrigin: "https://configured.example", generation: 2, planID: UUID().uuidString.lowercased(),
            sourceHash: String(repeating: "a", count: 64), evidenceHash: String(repeating: "b", count: 64),
            candidateFeedID: UUID().uuidString.lowercased(), membershipHead: log.head())
        let preparation = RemoteControlRecoveryPreparation(context: context, reconstructionHash: String(repeating: "c", count: 64))
        await h.relay.setRecoveryReview(preparation)
        return (coordinator, preparation)
    }

    func testStationOriginalFromFormerManagerCanBePreparedOnAnotherMacOnlyAtReviewedCut() async throws {
        let h = RecoveryCoordinatorHarness(), authority = RecoveryCopyAuthority()
        let coordinator = try h.coordinator(authorizeDelegatedControl: { _ in }, controlRecoveryAuthority: authority)
        let records = try await stopsByRemovedManager(coordinator, harness: h)
        let original = try XCTUnwrap(records.first)
        let log = try await coordinator.hostSenderMembership()
        let context = try RemoteControlRecoveryContext(accountID: log.accountId(), genesisHash: log.genesisHash(),
            stationOrigin: "https://configured.example", generation: 1, planID: UUID().uuidString.lowercased(),
            sourceHash: String(repeating: "a", count: 64), evidenceHash: String(repeating: "b", count: 64),
            candidateFeedID: UUID().uuidString.lowercased(), membershipHead: log.head())
        let review = RemoteControlRecoveryPreparation(context: context, reconstructionHash: String(repeating: "c", count: 64))
        await h.relay.setRecoveryReview(review)
        await h.relay.setRecoveryOriginals(records)
        XCTAssertTrue(try coordinator.localControlRecoveryOriginals(stationOrigin: context.stationOrigin, current: { true }).isEmpty)
        let candidates = try await coordinator.loadStationRecoveryOriginals(for: review, current: { true })
        let candidate = try XCTUnwrap(candidates.first)
        XCTAssertEqual(candidate.body.signer, "member:manager-b")
        authority.original = original
        authority.context = context
        await h.relay.setRecoveryReview(.init(context: context, reconstructionHash: String(repeating: "d", count: 64)))
        do {
            _ = try await coordinator.prepareControlRecoveryCopy(recordID: candidate.body.recordId,
                context: context, stationOriginal: candidate, current: { true })
            XCTFail("accepted an original from a superseded review")
        } catch { XCTAssertEqual(error as? RemoteRecoveryError, .requiresReview) }
        XCTAssertEqual(authority.reservations, 0)
        await h.relay.setRecoveryReview(review)
        let prompts = h.ownerRequests.count
        let draft = try await coordinator.prepareControlRecoveryCopy(recordID: candidate.body.recordId,
            context: context, stationOriginal: candidate, current: { true })
        XCTAssertEqual(draft.originalRecordJSON, original)
        XCTAssertEqual(draft.body.signer, "member:manager-a")
        XCTAssertEqual(draft.body.revokeSeq, candidate.body.revokeSeq)
        XCTAssertEqual(h.ownerRequests.count, prompts)
        let exported = try await coordinator.signControlRecoveryCopy(draft, current: { true })
        XCTAssertTrue(exported.contains(draft.body.recordId))
        XCTAssertEqual(h.ownerRequests.count, prompts + 1)
        let wrong = original.replacingOccurrences(of: candidate.body.recordId, with: UUID().uuidString.lowercased())
        await h.relay.setRecoveryOriginals([original, wrong])
        do {
            _ = try await coordinator.loadStationRecoveryOriginals(for: review, current: { true })
            XCTFail("a forged original must invalidate the entire response")
        } catch {}
    }

    func testPreparedRecoveryAcquisitionNeverInstallsAuthorityOrChangesProtectedState() async throws {
        let h = RecoveryCoordinatorHarness(), (coordinator, preparation) = try await preparedRecoverySource(h)
        let writes = h.store.writes, checkpoint = h.store.bytes, prompts = h.ownerRequests.count
        let value = try await coordinator.loadControlRecoveryPreparation(stationOrigin: preparation.context.stationOrigin, current: { true })
        XCTAssertEqual(value, preparation)
        XCTAssertFalse(coordinator.controlRecoveryAvailable)
        XCTAssertFalse(coordinator.delegatedControlsAvailable)
        XCTAssertEqual(h.store.writes, writes)
        XCTAssertEqual(h.store.bytes, checkpoint)
        XCTAssertEqual(h.ownerRequests.count, prompts)
        let copies = try coordinator.localControlRecoveryReviews(current: { true })
        XCTAssertTrue(copies.isEmpty)
    }

    func testPreparedRecoveryAcquisitionRefusesDelayedAccountAndProtectedCheckpointChanges() async throws {
        for changeProtectedState in [false, true] {
            let h = RecoveryCoordinatorHarness(), (coordinator, preparation) = try await preparedRecoverySource(h)
            let checkpoint = h.store.bytes, writes = h.store.writes
            var current = true
            await h.relay.holdNextRecoveryReview()
            let load = Task { try await coordinator.loadControlRecoveryPreparation(stationOrigin: preparation.context.stationOrigin, current: { current }) }
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !(await h.relay.recoveryReviewIsWaiting()), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            let waiting = await h.relay.recoveryReviewIsWaiting()
            XCTAssertTrue(waiting)
            if changeProtectedState { h.store.readFailure = true } else { current = false }
            await h.relay.releaseRecoveryReview()
            do { _ = try await load.value; XCTFail("a retired review was accepted") } catch {}
            XCTAssertEqual(h.store.bytes, checkpoint)
            XCTAssertEqual(h.store.writes, writes)
            XCTAssertFalse(coordinator.controlRecoveryAvailable)
        }
    }

    func testPreparedRecoveryWindowLoadsExactPlanWithSigningDisabled() async throws {
        _ = NSApplication.shared
        let h = RecoveryCoordinatorHarness(), (coordinator, preparation) = try await preparedRecoverySource(h)
        let prompts = h.ownerRequests.count, writes = h.store.writes
        let controller = ControlRecoveryWindowController(stationOrigin: preparation.context.stationOrigin, loadAccess: {
            .init(coordinator: coordinator, current: { true }, canSign: { true })
        })
        showRecovery(controller)
        defer { controller.close() }
        let load = try recoveryButton("Load Station Review", window: controller.window)
        try clickRecovery(load)
        try await waitForRecoveryUI { load.isEnabled }
        XCTAssertFalse(try recoveryButton("Confirm Copy...", window: controller.window).isEnabled)
        func containsPlan(_ view: NSView) -> Bool {
            if let text = view as? NSTextView, text.string.contains(preparation.context.planID) { return true }
            return view.subviews.contains(where: containsPlan)
        }
        XCTAssertTrue(try XCTUnwrap(controller.window?.contentView).subviews.contains(where: containsPlan))
        XCTAssertEqual(h.store.writes, writes)
        XCTAssertEqual(h.ownerRequests.count, prompts)
        XCTAssertFalse(coordinator.controlRecoveryAvailable)
    }

    func testPreparedRecoveryWindowDiscardsAReplyAfterClosing() async throws {
        _ = NSApplication.shared
        let h = RecoveryCoordinatorHarness(), (coordinator, preparation) = try await preparedRecoverySource(h)
        let writes = h.store.writes
        let controller = ControlRecoveryWindowController(stationOrigin: preparation.context.stationOrigin, loadAccess: {
            .init(coordinator: coordinator, current: { true }, canSign: { true })
        })
        await h.relay.holdNextRecoveryReview()
        showRecovery(controller)
        try clickRecovery(try recoveryButton("Load Station Review", window: controller.window))
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await h.relay.recoveryReviewIsWaiting()), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let refresh = try recoveryButton("Refresh", window: controller.window)
        controller.close()
        await h.relay.releaseRecoveryReview()
        try await waitForRecoveryUI { refresh.isEnabled }
        XCTAssertFalse(try recoveryButton("Confirm Copy...", window: controller.window).isEnabled)
        XCTAssertEqual(h.store.writes, writes)
    }

    func testRealProtectedRecoveryCopySurvivesStoreAndEnclaveIdentityReload() async throws {
        // Authority/owner answers are synthetic; storage and P-256 signing use the real protected implementations.
        let optional = ProcessInfo.processInfo.environment["ASTATION_REQUIRE_KEYCHAIN_TESTS"] != "1"
        guard SecureEnclave.isAvailable else {
            if optional { throw XCTSkip("Secure Enclave unavailable") }
            throw AtemIdentityError.secureEnclaveUnavailable
        }
        let name = "atem-recovery-copy-test-" + UUID().uuidString
        let identityStorage = AtemIdentityKeychainStorage(astationId: name)
        var queries: [[String: Any]] = [
            [kSecClass as String: kSecClassGenericPassword,
             kSecAttrService as String: "build.agora.astation.atem-e2e-v1", kSecAttrAccount as String: name,
             kSecUseDataProtectionKeychain as String: true],
            [kSecClass as String: kSecClassGenericPassword,
             kSecAttrService as String: "build.agora.astation.recovery-v2", kSecAttrAccount as String: "account:" + name,
             kSecUseDataProtectionKeychain as String: true]
        ]
        defer {
            for query in queries {
                let status = SecItemDelete(query as CFDictionary)
                if !optional {
                    XCTAssertTrue(status == errSecSuccess || status == errSecItemNotFound,
                        "Required protected test cleanup failed: \(status)")
                }
            }
        }
        let h = RecoveryCoordinatorHarness(), authority = RecoveryCopyAuthority()
        var journalScope: String?
        h.protectedJournal = { log, member in
            let journal = try RemoteControlSigningJournal(log: log, memberID: member)
            if journalScope == nil {
                journalScope = journal.storageScope
                queries.append([kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: "build.agora.astation.recovery-v2",
                    kSecAttrAccount as String: "control-author:" + journal.storageScope,
                    kSecUseDataProtectionKeychain as String: true])
            }
            XCTAssertEqual(journal.storageScope, journalScope)
            XCTAssertThrowsError(try RemoteControlSigningJournal(log: log, memberID: member)) { error in
                guard case RemoteRecoveryStoreError.locked = error else { return XCTFail("Expected key lock, got " + String(describing: error)) }
            }
            return journal
        }
        h.identity = AtemE2EIdentity(storage: identityStorage)
        var store: RemoteRecoveryStore?
        var coordinator: AstationRecoveryCoordinator?
        let context: RemoteControlRecoveryContext, original: String
        do {
            store = try RemoteRecoveryStore(accountID: name)
            (coordinator, context, original) = try await recoveryCopySource(h, authority: authority, checkpointStore: store)
        } catch {
            let status: OSStatus?
            switch error {
            case AtemIdentityError.keychain(let code), RemoteRecoveryStoreError.keychain(let code): status = code
            default:
                let ns = error as NSError
                status = ns.domain == NSOSStatusErrorDomain ? OSStatus(ns.code) : nil
            }
            if optional, let status, [errSecMissingEntitlement, errSecInteractionNotAllowed].contains(status) {
                throw XCTSkip("Provisioned signing and an unlocked Mac are required")
            }
            throw error
        }
        let review = try await coordinator!.prepareControlRecoveryCopy(recordID: original, context: context, current: { true })
        let prompts = h.ownerRequests.count
        let exported = try await coordinator!.signControlRecoveryCopy(review, current: { true })
        XCTAssertEqual(h.ownerRequests.count, prompts + 1)
        XCTAssertEqual(authority.reservations, 1)
        let data = try XCTUnwrap(store?.read())
        let fields = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertEqual(fields["version"] as? Int, 6)
        XCTAssertFalse(try XCTUnwrap(fields["controlRecoveryPublications"] as? [String: Data]).isEmpty)
        let retainedLog = await h.relay.log
        let log = try XCTUnwrap(retainedLog)
        XCTAssertEqual(log.member(deviceId: "manager-a")?.authKey.alg, .p256)

        coordinator = nil
        store = nil
        h.identity = AtemE2EIdentity(storage: identityStorage)
        store = try RemoteRecoveryStore(accountID: name)
        XCTAssertEqual(try store?.read(), data, "A newly opened protected store must retain the complete signed checkpoint")
        coordinator = try h.coordinator(checkpointStore: store)
        let local = try coordinator!.localControlAuthorInventory(stationOrigin: context.stationOrigin, current: { true })
        XCTAssertEqual(local.signedRecords.count, 2)
        XCTAssertTrue(local.unsignedDraftBodies.isEmpty)
        XCTAssertTrue(local.missingSignatureBodies.isEmpty)
        XCTAssertFalse(coordinator!.controlRecoveryAvailable)
        XCTAssertEqual(try coordinator!.exportControlRecoveryCopies(context: context,
            recordIDs: [review.body.recordId], current: { true }), exported)
        coordinator = nil
        coordinator = try h.coordinator(checkpointStore: store,
            authorizeDelegatedControl: { _ in }, controlRecoveryAuthority: authority)
        let retried = try await coordinator!.signControlRecoveryCopy(review, current: { true })
        XCTAssertEqual(retried, exported)
        XCTAssertEqual(h.ownerRequests.count, prompts + 1, "Reloading saved signatures must not confirm or sign again")
        XCTAssertEqual(authority.reservations, 1)

        let outboxes = try XCTUnwrap(fields["controlPublications"] as? [String: Data]).map { origin, bytes in
            try RemoteControlPublication(checkpoint: bytes, accountID: context.accountID, genesisHash: context.genesisHash,
                stationOrigin: origin, persist: { _ in XCTFail("collecting a report cannot change a stop") })
        }
        let copies = try XCTUnwrap(fields["controlRecoveryPublications"] as? [String: Data]).map { origin, bytes in
            try RemoteControlRecoveryPublication(checkpoint: bytes, accountID: context.accountID, genesisHash: context.genesisHash,
                stationOrigin: origin, persist: { _ in XCTFail("collecting a report cannot change a copy") })
        }
        let challenge = try signerReportChallenge(signer: "member:manager-a", slot: "astation-macos",
            origin: context.stationOrigin, connection: 1, issuedAt: 100, expiresAt: 30_100,
            recovery: context.signerReportRecovery)
        do {
            let journal = try RemoteControlSigningJournal(log: log, memberID: "manager-a")
            let request = try journal.holdForReport(context: context, challengeJSON: challenge, log: log,
                slot: "astation-macos", nowMs: 100, outboxes: outboxes, recoveryCopies: copies)
            XCTAssertEqual(request.purpose, .signerReport)
        }
        // Reopen both protected stores. A saved signature can still be delivered.
        coordinator = nil
        store = nil
        store = try RemoteRecoveryStore(accountID: name)
        coordinator = try h.coordinator(checkpointStore: store,
            authorizeDelegatedControl: { _ in }, controlRecoveryAuthority: authority)
        XCTAssertThrowsError(try coordinator!.requireControlChange(review.request)) {
            XCTAssertEqual(($0 as? RemoteControlRecoveryHold)?.context, context)
        }
        let retained = try await coordinator!.signControlRecoveryCopy(review, current: { true })
        XCTAssertEqual(retained, exported)
        XCTAssertEqual(h.ownerRequests.count, prompts + 1)
    }

    func testLocalAuthorInventoryReadsAllRetainedOriginsOfflineWithoutChangingIntent() async throws {
        let h = RecoveryCoordinatorHarness(), authority = RecoveryCopyAuthority()
        let (coordinator, context, original) = try await recoveryCopySource(h, authority: authority)
        let draft = try await coordinator.prepareControlRecoveryCopy(recordID: original, context: context, current: { true })
        let other = "https://another.example"
        let offline = try h.coordinator(relayURL: other)
        let saved = h.store.bytes, author = h.authorBytes, prompts = h.ownerRequests.count
        XCTAssertFalse(offline.controlRecoveryAvailable)
        let view = try offline.localControlAuthorInventory(stationOrigin: context.stationOrigin, current: { true })
        XCTAssertEqual(view.signedRecords, [try XCTUnwrap(authority.original)])
        XCTAssertEqual(view.unsignedDraftBodies, [try XCTUnwrap(draft.request.bodyJson)])
        XCTAssertTrue(view.missingSignatureBodies.isEmpty)
        let unrelated = try offline.localControlAuthorInventory(stationOrigin: other, current: { true })
        XCTAssertTrue(unrelated.signedRecords.isEmpty)
        XCTAssertTrue(unrelated.unsignedDraftBodies.isEmpty)
        XCTAssertEqual(h.store.bytes, saved)
        XCTAssertEqual(h.authorBytes, author)
        XCTAssertEqual(h.ownerRequests.count, prompts)

        var root = try checkpoint(h.store)
        var outboxes = try XCTUnwrap(root["controlPublications"] as? [String: Data])
        outboxes[other] = Data([0xff])
        root["controlPublications"] = outboxes
        h.store.bytes = try PropertyListSerialization.data(fromPropertyList: root, format: .binary, options: 0)
        let damaged = try h.coordinator()
        XCTAssertThrowsError(try damaged.localControlAuthorInventory(stationOrigin: context.stationOrigin, current: { true }),
            "An unreadable origin may contain an originless host interrupt")
        XCTAssertThrowsError(try offline.localControlAuthorInventory(stationOrigin: context.stationOrigin, current: { true }),
            "An older coordinator cannot return cached evidence after a protected checkpoint changes")
    }

    func testMissingOrReplacedAuthorJournalBlocksRecoveryCopyWithNoKeyUse() async throws {
        let h = RecoveryCoordinatorHarness(), authority = RecoveryCopyAuthority()
        let (coordinator, context, original) = try await recoveryCopySource(h, authority: authority)
        let review = try await coordinator.prepareControlRecoveryCopy(recordID: original, context: context, current: { true })
        let retained = try XCTUnwrap(h.authorBytes["manager-a"])
        let signs = h.identityCryptography.signingCalls
        let log = await h.relay.log
        h.authorBytes.removeAll()
        for missing in [true, false] {
            if !missing {
                let replacement = try RemoteControlSigningJournal(log: XCTUnwrap(log), memberID: "manager-a",
                    read: { h.authorBytes["manager-a"] }, persist: { h.authorBytes["manager-a"] = $0 })
                try replacement.establish()
            }
            let reopened = try h.coordinator(authorizeDelegatedControl: { _ in }, controlRecoveryAuthority: authority)
            do {
                _ = try await reopened.signControlRecoveryCopy(review, current: { true })
                XCTFail("A fresh journal must not replace an established signing history")
            } catch { XCTAssertEqual(error as? RemoteRecoveryError, .storageUncertain) }
            XCTAssertEqual(h.identityCryptography.signingCalls, signs)
        }
        h.authorBytes["manager-a"] = retained
        let reopened = try h.coordinator(authorizeDelegatedControl: { _ in }, controlRecoveryAuthority: authority)
        _ = try await reopened.signControlRecoveryCopy(review, current: { true })
        XCTAssertEqual(h.identityCryptography.signingCalls, signs + 1)
    }

    func testRecoveryCopiesUseProtectedCheckpointAndOwnerConfirmationWithoutOrdinaryDelivery() async throws {
        let h = RecoveryCoordinatorHarness(), authority = RecoveryCopyAuthority()
        var (coordinator, context, original) = try await recoveryCopySource(h, authority: authority)
        let beforeExport = try coordinator.exportControlRecoveryEvidence(current: { true })
        let beforeControls = await h.relay.controls(), prompts = h.ownerRequests.count
        let review = try await coordinator.prepareControlRecoveryCopy(recordID: original, context: context, current: { true })
        XCTAssertEqual(authority.reservations, 1)
        XCTAssertEqual(h.ownerRequests.count, prompts, "preparing a draft is not owner confirmation")
        let copy = try await coordinator.signControlRecoveryCopy(review, current: { true })
        let savedCheckpoint = try XCTUnwrap(h.store.bytes)
        var savedFields = try XCTUnwrap(PropertyListSerialization.propertyList(from: savedCheckpoint, format: nil) as? [String: Any])
        XCTAssertEqual(savedFields["version"] as? Int, 6)
        savedFields["version"] = 3
        h.store.bytes = try PropertyListSerialization.data(fromPropertyList: savedFields, format: .binary, options: 0)
        XCTAssertThrowsError(try h.coordinator(), "a downgraded checkpoint must not hide retained recovery clocks")
        h.store.bytes = savedCheckpoint
        XCTAssertEqual(h.ownerRequests.count, prompts + 1)
        XCTAssertEqual(h.ownerRequests.last, review.request)
        XCTAssertEqual(try coordinator.exportControlRecoveryEvidence(current: { true }), beforeExport)
        let afterControls = await h.relay.controls()
        XCTAssertEqual(afterControls, beforeControls, "recovery signatures never enter the ordinary feed")
        coordinator = try h.coordinator(authorizeDelegatedControl: { _ in }, controlRecoveryAuthority: authority)
        let retried = try await coordinator.signControlRecoveryCopy(review, current: { true })
        XCTAssertEqual(retried, copy)
        XCTAssertEqual(h.ownerRequests.count, prompts + 1)
        XCTAssertEqual(authority.reservations, 1)
        let offline = try h.coordinator()
        XCTAssertFalse(offline.controlRecoveryAvailable)
        XCTAssertEqual(try offline.exportControlRecoveryCopies(context: context,
            recordIDs: [review.body.recordId], current: { true }), copy)
        XCTAssertEqual(try offline.exportControlRecoveryEvidence(current: { true }), beforeExport)
    }

    private func signedRecoverySource(_ h: RecoveryCoordinatorHarness) async throws -> (AstationRecoveryCoordinator, RemoteControlRecoveryReview) {
        let authority = RecoveryCopyAuthority()
        let (coordinator, context, original) = try await recoveryCopySource(h, authority: authority)
        let draft = try await coordinator.prepareControlRecoveryCopy(recordID: original, context: context, current: { true })
        _ = try await coordinator.signControlRecoveryCopy(draft, current: { true })
        let signed = try XCTUnwrap(coordinator.localControlRecoveryReviews(current: { true }).first)
        await h.relay.setRecoveryReview(RemoteControlRecoveryPreparation(context: context, reconstructionHash: String(repeating: "c", count: 64)))
        return (try h.coordinator(), signed)
    }

    func testRecoveryCopyRetentionRetriesExactSignatureAfterLostReplyAndRestartWithoutNewAuthority() async throws {
        let h = RecoveryCoordinatorHarness()
        var (coordinator, signed) = try await signedRecoverySource(h)
        let checkpoint = h.store.bytes, writes = h.store.writes, prompts = h.ownerRequests.count
        let controls = await h.relay.controls()
        XCTAssertFalse(coordinator.controlRecoveryAvailable)
        await h.relay.loseNextRecoveryCopyReply()
        do { _ = try await coordinator.retainControlRecoveryCopy(signed, current: { true }); XCTFail() } catch {}
        XCTAssertEqual(h.store.writes, writes)
        coordinator = try h.coordinator()
        let reloadedWrites = h.store.writes
        let receipt = try await coordinator.retainControlRecoveryCopy(signed, current: { true })
        XCTAssertEqual(receipt.recordIDs, [signed.body.recordId])
        let copies = await h.relay.sentRecoveryCopies()
        XCTAssertEqual(copies.count, 2)
        XCTAssertEqual(copies[0], copies[1])
        XCTAssertEqual(h.store.bytes, checkpoint)
        XCTAssertEqual(h.store.writes, reloadedWrites)
        XCTAssertEqual(h.ownerRequests.count, prompts)
        let after = await h.relay.controls()
        XCTAssertEqual(after, controls)
    }

    func testRecoveryCopyRetentionRejectsChangedContextOrProtectedStoreBeforeSending() async throws {
        for missingStore in [false, true] {
            let h = RecoveryCoordinatorHarness(), (coordinator, signed) = try await signedRecoverySource(h)
            let writes = h.store.writes
            var current = true
            await h.relay.holdNextRecoveryReview()
            let operation = Task { try await coordinator.retainControlRecoveryCopy(signed, current: { current }) }
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !(await h.relay.recoveryReviewIsWaiting()), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            let waiting = await h.relay.recoveryReviewIsWaiting()
            XCTAssertTrue(waiting)
            if missingStore { h.store.bytes = nil } else { current = false }
            await h.relay.releaseRecoveryReview()
            do { _ = try await operation.value; XCTFail() } catch {}
            let copies = await h.relay.sentRecoveryCopies()
            XCTAssertTrue(copies.isEmpty)
            XCTAssertEqual(h.store.writes, writes)
            if missingStore { XCTAssertNil(h.store.bytes) }
        }
    }

    func testRecoveryCopyRetentionDiscardsALateReceiptAndKeepsTheProtectedSignature() async throws {
        let h = RecoveryCoordinatorHarness(), (coordinator, signed) = try await signedRecoverySource(h)
        let checkpoint = h.store.bytes, writes = h.store.writes
        var current = true
        await h.relay.holdNextRecoveryCopy()
        let operation = Task { try await coordinator.retainControlRecoveryCopy(signed, current: { current }) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await h.relay.recoveryCopyIsWaiting()), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let waiting = await h.relay.recoveryCopyIsWaiting()
        XCTAssertTrue(waiting)
        current = false
        await h.relay.releaseRecoveryCopy()
        do { _ = try await operation.value; XCTFail() } catch {}
        XCTAssertEqual(h.store.bytes, checkpoint)
        XCTAssertEqual(h.store.writes, writes)
        XCTAssertEqual(try coordinator.localControlRecoveryReviews(current: { true }), [signed])
    }

    func testRecoveryCopyWindowSendsSavedSignatureWithSigningDisabled() async throws {
        _ = NSApplication.shared
        let h = RecoveryCoordinatorHarness(), (coordinator, signed) = try await signedRecoverySource(h)
        let prompts = h.ownerRequests.count
        let controller = ControlRecoveryWindowController(stationOrigin: signed.context.stationOrigin, loadAccess: {
            .init(coordinator: coordinator, current: { true }, canSign: { true })
        })
        showRecovery(controller); defer { controller.close() }
        XCTAssertFalse(try recoveryButton("Confirm Copy...", window: controller.window).isEnabled)
        let send = try recoveryButton("Send to Station", window: controller.window)
        XCTAssertTrue(send.isEnabled)
        try clickRecovery(send)
        try await waitForRecoveryUI { send.isEnabled }
        let copies = await h.relay.sentRecoveryCopies()
        XCTAssertEqual(copies.count, 1)
        XCTAssertEqual(h.ownerRequests.count, prompts)
        XCTAssertFalse(coordinator.controlRecoveryAvailable)
    }

    func testRecoveryCopyDefaultGateDenialAndChangedAccountPreventSigning() async throws {
        let h = RecoveryCoordinatorHarness(), authority = RecoveryCopyAuthority()
        let (coordinator, context, original) = try await recoveryCopySource(h, authority: authority)
        let production = try h.coordinator(authorizeDelegatedControl: { _ in })
        XCTAssertFalse(production.controlRecoveryAvailable)
        let prompts = h.ownerRequests.count
        do { _ = try await production.prepareControlRecoveryCopy(recordID: original, context: context, current: { true }); XCTFail() }
        catch { XCTAssertTrue(error is AstationDelegatedControlError) }
        XCTAssertEqual(authority.reservations, 0)
        let review = try await coordinator.prepareControlRecoveryCopy(recordID: original, context: context, current: { true })
        h.approve = false
        do { _ = try await coordinator.signControlRecoveryCopy(review, current: { true }); XCTFail() }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .confirmationRequired) }
        h.approve = true
        do { _ = try await coordinator.signControlRecoveryCopy(review, current: { false }); XCTFail() }
        catch {}
        XCTAssertEqual(h.ownerRequests.count, prompts + 1)
        XCTAssertThrowsError(try coordinator.exportControlRecoveryCopies(context: context,
            recordIDs: [review.body.recordId], current: { true }))
    }

    func testRecoveryCopyChecksAuthorityAgainAfterOwnerConfirmation() async throws {
        let h = RecoveryCoordinatorHarness(), authority = RecoveryCopyAuthority()
        let (coordinator, context, original) = try await recoveryCopySource(h, authority: authority)
        let review = try await coordinator.prepareControlRecoveryCopy(recordID: original, context: context, current: { true })
        h.ownerConfirmation = { _ in authority.complete = false; return true }
        do { _ = try await coordinator.signControlRecoveryCopy(review, current: { true }); XCTFail() }
        catch {}
        XCTAssertThrowsError(try coordinator.exportControlRecoveryCopies(context: context,
            recordIDs: [review.body.recordId], current: { true }))
        authority.complete = true
        h.ownerConfirmation = nil
        let copy = try await coordinator.signControlRecoveryCopy(review, current: { true })
        let resumed = try h.coordinator()
        h.store.bytes = nil
        XCTAssertThrowsError(try resumed.exportControlRecoveryCopies(context: context, recordIDs: [review.body.recordId], current: { true }))
        XCTAssertFalse(copy.isEmpty)
    }

    func testRecoveryCopyReservationReplyCannotCrossMembershipChange() async throws {
        let h = RecoveryCoordinatorHarness(), authority = RecoveryCopyAuthority()
        let (coordinator, context, original) = try await recoveryCopySource(h, authority: authority)
        authority.afterReserve = {
            try await self.append(["action": "set_roles", "device_id": "manager-a", "roles": ["control", "manage", "view"]], harness: h)
        }
        let prompts = h.ownerRequests.count
        do { _ = try await coordinator.prepareControlRecoveryCopy(recordID: original, context: context, current: { true }); XCTFail() }
        catch {}
        XCTAssertEqual(h.ownerRequests.count, prompts)
        let state = try XCTUnwrap(PropertyListSerialization.propertyList(from: XCTUnwrap(h.store.bytes), format: nil) as? [String: Any])
        XCTAssertNil(state["controlRecoveryPublications"])
    }

    func testServiceRemovalNeverLowersRecoveryCheckpointVersion() async throws {
        let h = RecoveryCoordinatorHarness(), transport = ServiceApprovalPortal()
        let initial = try h.coordinator()
        let record = try await revokedService(initial, transport: transport)
        var saved = try XCTUnwrap(PropertyListSerialization.propertyList(from: XCTUnwrap(h.store.bytes), format: nil) as? [String: Any])
        saved["version"] = 4
        h.store.bytes = try PropertyListSerialization.data(fromPropertyList: saved, format: .binary, options: 0)
        let coordinator = try h.coordinator()
        try await coordinator.removeRevokedService(record, ownerAccount: "ab01234567890123456789012345",
            portal: portal(transport), current: { true })
        saved = try XCTUnwrap(PropertyListSerialization.propertyList(from: XCTUnwrap(h.store.bytes), format: nil) as? [String: Any])
        XCTAssertEqual(saved["version"] as? Int, 4)
        let log = try await coordinator.serviceMembership()
        XCTAssertEqual(log.member(deviceId: "service-test")?.status, .removed)
    }

    func testRecoveryCopyUnknownOriginExportsNeverConsumeRetainedJournalCapacity() async throws {
        let h = RecoveryCoordinatorHarness(), authority = RecoveryCopyAuthority()
        let (coordinator, context, original) = try await recoveryCopySource(h, authority: authority)
        let checkpoint = h.store.bytes, writes = h.store.writes, prompts = h.ownerRequests.count
        for index in 0..<80 {
            let unknown = try RemoteControlRecoveryContext(accountID: context.accountID, genesisHash: context.genesisHash,
                stationOrigin: "https://unknown-\(index).example", generation: context.generation,
                planID: context.planID, sourceHash: context.sourceHash, evidenceHash: context.evidenceHash,
                candidateFeedID: context.candidateFeedID, membershipHead: context.membershipHead)
            XCTAssertThrowsError(try coordinator.exportControlRecoveryCopies(context: unknown,
                recordIDs: [original], current: { true }))
            XCTAssertTrue(try coordinator.localControlRecoveryReviews(stationOrigin: unknown.stationOrigin,
                current: { true }).isEmpty)
        }
        XCTAssertEqual(h.store.bytes, checkpoint)
        XCTAssertEqual(h.store.writes, writes)
        XCTAssertEqual(h.ownerRequests.count, prompts)
        XCTAssertEqual(authority.reservations, 0)
        let review = try await coordinator.prepareControlRecoveryCopy(recordID: original, context: context, current: { true })
        let copy = try await coordinator.signControlRecoveryCopy(review, current: { true })
        XCTAssertEqual(try coordinator.exportControlRecoveryCopies(context: context,
            recordIDs: [review.body.recordId], current: { true }), copy)
        let elsewhere = try h.coordinator(relayURL: "https://other-selected.example")
        XCTAssertEqual(try elsewhere.exportControlRecoveryCopies(context: context,
            recordIDs: [review.body.recordId], current: { true }), copy,
            "retained evidence does not require selecting or contacting its original Station")
    }

    func testLegacyCheckpointWithoutRecoveryJournalNeverEstablishesSigningAuthority() async throws {
        let h = RecoveryCoordinatorHarness(), authority = RecoveryCopyAuthority()
        let (coordinator, context, original) = try await recoveryCopySource(h, authority: authority)
        _ = try await coordinator.prepareControlRecoveryCopy(recordID: original, context: context, current: { true })
        var checkpoint = try XCTUnwrap(PropertyListSerialization.propertyList(from: XCTUnwrap(h.store.bytes), format: nil) as? [String: Any])
        checkpoint["version"] = 3
        checkpoint.removeValue(forKey: "controlRecoveryPublications")
        checkpoint.removeValue(forKey: "controlJournalIDs")
        h.store.bytes = try PropertyListSerialization.data(fromPropertyList: checkpoint, format: .binary, options: 0)
        let legacy = try h.coordinator(authorizeDelegatedControl: { _ in })
        let prompts = h.ownerRequests.count, reservations = authority.reservations
        XCTAssertFalse(legacy.controlRecoveryAvailable)
        do {
            _ = try await legacy.prepareControlRecoveryCopy(recordID: original, context: context, current: { true })
            XCTFail("a legacy/empty journal is not complete signing-clock evidence")
        } catch { XCTAssertTrue(error is AstationDelegatedControlError) }
        XCTAssertEqual(h.ownerRequests.count, prompts)
        XCTAssertEqual(authority.reservations, reservations)
    }

    private func recoveryButton(_ title: String, window: NSWindow?) throws -> NSButton {
        func search(_ view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.title == title { return button }
            return view.subviews.compactMap(search).first
        }
        return try XCTUnwrap(window?.contentView.flatMap(search))
    }

    private func waitForRecoveryUI(_ predicate: () -> Bool) async throws {
        let clock = ContinuousClock(), deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !predicate(), clock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(predicate(), "recovery UI operation did not complete")
    }

    private func clickRecovery(_ button: NSButton) throws {
        XCTAssertTrue(button.isEnabled)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(button.action), to: button.target, from: button))
    }

    private func showRecovery(_ controller: ControlRecoveryWindowController) {
        // Headless AppKit animations can occupy all interactive worker threads.
        controller.window?.animationBehavior = .none
        controller.showWindow(nil)
    }

    func testRecoveryWindowPreparesFirstCopyThenConfirmsSeparatelyWithoutChangingOriginalDelivery() async throws {
        _ = NSApplication.shared
        let h = RecoveryCoordinatorHarness(), authority = RecoveryCopyAuthority()
        let (coordinator, context, original) = try await recoveryCopySource(h, authority: authority)
        await h.relay.setRecoveryReview(.init(context: context, reconstructionHash: String(repeating: "c", count: 64)))
        let prompts = h.ownerRequests.count, beforeControls = await h.relay.controls()
        var shown: [RemoteControlRecoveryReview] = []
        let controller = ControlRecoveryWindowController(stationOrigin: context.stationOrigin, loadAccess: {
            .init(coordinator: coordinator, current: { true }, canSign: { true })
        }, confirm: { shown.append($0); return true })
        showRecovery(controller)
        defer { controller.close() }
        let prepare = try recoveryButton("Prepare Copy...", window: controller.window)
        XCTAssertFalse(prepare.isEnabled, "a Station plan must be loaded first")
        let load = try recoveryButton("Load Station Review", window: controller.window)
        try clickRecovery(load)
        try await waitForRecoveryUI { prepare.isEnabled }
        try clickRecovery(prepare)
        let sign = try recoveryButton("Confirm Copy...", window: controller.window)
        try await waitForRecoveryUI { sign.isEnabled }
        let draft = try XCTUnwrap(coordinator.localControlRecoveryReviews(current: { true }).first)
        XCTAssertEqual(draft.originalRecordID, original)
        XCTAssertEqual(draft.context, context)
        XCTAssertFalse(draft.signed)
        XCTAssertEqual(authority.reservations, 1)
        XCTAssertEqual(h.ownerRequests.count, prompts, "preparation cannot confirm or sign")
        XCTAssertFalse(try recoveryButton("Save Signed Copy...", window: controller.window).isEnabled)
        try clickRecovery(prepare)
        try await waitForRecoveryUI { prepare.isEnabled }
        XCTAssertEqual(try coordinator.localControlRecoveryReviews(current: { true }), [draft])
        XCTAssertEqual(authority.reservations, 1, "exact preparation retry retains its reservation and draft")
        try clickRecovery(sign)
        try await waitForRecoveryUI { (try? self.recoveryButton("Save Signed Copy...", window: controller.window).isEnabled) == true }
        XCTAssertEqual(shown, [draft])
        XCTAssertEqual(h.ownerRequests.count, prompts + 1)
        let controls = await h.relay.controls()
        XCTAssertEqual(controls, beforeControls)
        XCTAssertEqual(try coordinator.localControlRecoveryOriginals(stationOrigin: context.stationOrigin,
            current: { true }).map { $0.body.recordId }, [original])
    }

    func testRecoveryWindowCannotPrepareWithReadOnlyMetadataAndNoAuthority() async throws {
        _ = NSApplication.shared
        let h = RecoveryCoordinatorHarness(), authority = RecoveryCopyAuthority()
        let (_, context, original) = try await recoveryCopySource(h, authority: authority)
        await h.relay.setRecoveryReview(.init(context: context, reconstructionHash: String(repeating: "c", count: 64)))
        let coordinator = try h.coordinator(), prompts = h.ownerRequests.count, checkpoint = h.store.bytes
        let controller = ControlRecoveryWindowController(stationOrigin: context.stationOrigin, loadAccess: {
            .init(coordinator: coordinator, current: { true }, canSign: { true })
        })
        showRecovery(controller)
        defer { controller.close() }
        XCTAssertEqual(try coordinator.localControlRecoveryOriginals(stationOrigin: context.stationOrigin,
            current: { true }).map { $0.body.recordId }, [original])
        let load = try recoveryButton("Load Station Review", window: controller.window)
        try clickRecovery(load)
        try await waitForRecoveryUI { load.isEnabled }
        let prepare = try recoveryButton("Prepare Copy...", window: controller.window)
        XCTAssertFalse(prepare.isEnabled)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(prepare.action), to: prepare.target, from: prepare))
        XCTAssertEqual(h.store.bytes, checkpoint)
        XCTAssertEqual(h.ownerRequests.count, prompts)
        XCTAssertEqual(authority.reservations, 0)
        XCTAssertTrue(try coordinator.localControlRecoveryReviews(current: { true }).isEmpty)
    }

    func testRecoveryWindowRetiresPreparationAfterClosingOrAccountChangeDuringReservation() async throws {
        _ = NSApplication.shared
        for closeWindow in [false, true] {
            let h = RecoveryCoordinatorHarness(), authority = RecoveryCopyAuthority()
            let (coordinator, context, _) = try await recoveryCopySource(h, authority: authority)
            await h.relay.setRecoveryReview(.init(context: context, reconstructionHash: String(repeating: "c", count: 64)))
            let prompts = h.ownerRequests.count
            var live = true, answer: CheckedContinuation<Void, Never>?
            authority.afterReserve = { await withCheckedContinuation { answer = $0 } }
            let controller = ControlRecoveryWindowController(stationOrigin: context.stationOrigin, loadAccess: {
                .init(coordinator: coordinator, current: { live }, canSign: { true })
            })
            showRecovery(controller)
            defer { controller.close() }
            try clickRecovery(recoveryButton("Load Station Review", window: controller.window))
            let prepare = try recoveryButton("Prepare Copy...", window: controller.window)
            try await waitForRecoveryUI { prepare.isEnabled }
            try clickRecovery(prepare)
            try await waitForRecoveryUI { answer != nil }
            if closeWindow { controller.close() }
            else {
                live = false
                NotificationCenter.default.post(name: .accountLoginChanged, object: nil)
            }
            answer?.resume()
            try await waitForRecoveryUI { (try? self.recoveryButton("Refresh", window: controller.window).isEnabled) == true }
            XCTAssertEqual(authority.reservations, 1, "the spent reservation must not create a draft in retired context")
            XCTAssertTrue(try coordinator.localControlRecoveryReviews(current: { true }).isEmpty)
            XCTAssertEqual(h.ownerRequests.count, prompts)
            XCTAssertFalse(try recoveryButton("Confirm Copy...", window: controller.window).isEnabled)
        }
    }

    func testRecoveryPreparationRechecksProtectedStoreBeforeReservationAndDraftPersistence() async throws {
        for beforeReservation in [false, true] {
            let h = RecoveryCoordinatorHarness(), authority = RecoveryCopyAuthority()
            let (coordinator, context, original) = try await recoveryCopySource(h, authority: authority)
            let prompts = h.ownerRequests.count, checkpoint = h.store.bytes
            if beforeReservation { h.store.bytes = nil }
            else { authority.afterReserve = { h.store.bytes = nil } }
            do {
                _ = try await coordinator.prepareControlRecoveryCopy(recordID: original, context: context, current: { true })
                XCTFail("an unreadable protected journal must not prepare a recovery copy")
            } catch {}
            XCTAssertNil(h.store.bytes, "network membership refresh must not recreate the lost protected journal")
            h.store.bytes = checkpoint
            XCTAssertEqual(authority.reservations, beforeReservation ? 0 : 1)
            XCTAssertEqual(h.ownerRequests.count, prompts)
            let restarted = try h.coordinator()
            XCTAssertTrue(try restarted.localControlRecoveryReviews(current: { true }).isEmpty)
            XCTAssertEqual(try restarted.localControlRecoveryOriginals(stationOrigin: context.stationOrigin,
                current: { true }).map { $0.body.recordId }, [original])
        }
    }

    func testRecoveryConfirmationNeverRecreatesAProtectedDraftLostBeforeOrDuringOwnerPrompt() async throws {
        for beforeConfirmation in [false, true] {
            let h = RecoveryCoordinatorHarness(), authority = RecoveryCopyAuthority()
            let (coordinator, context, original) = try await recoveryCopySource(h, authority: authority)
            let draft = try await coordinator.prepareControlRecoveryCopy(recordID: original, context: context, current: { true })
            let checkpoint = h.store.bytes, prompts = h.ownerRequests.count, signingCalls = h.identityCryptography.signingCalls
            if beforeConfirmation { h.store.bytes = nil }
            else { h.ownerConfirmation = { _ in h.store.bytes = nil; return true } }
            do {
                _ = try await coordinator.signControlRecoveryCopy(draft, current: { true })
                XCTFail("a lost durable draft must never be signed from memory")
            } catch {}
            XCTAssertEqual(h.ownerRequests.count, prompts + (beforeConfirmation ? 0 : 1))
            XCTAssertEqual(h.identityCryptography.signingCalls, signingCalls)
            XCTAssertNil(h.store.bytes, "membership refresh must not overwrite the missing checkpoint")
            h.store.bytes = checkpoint
            let restarted = try h.coordinator()
            XCTAssertFalse(try XCTUnwrap(restarted.localControlRecoveryReviews(current: { true }).first).signed)
        }
    }

    func testRecoveryPreparationAndConfirmationNeverOverwriteCheckpointLostDuringMembershipFetch() async throws {
        for signing in [false, true] {
            let h = RecoveryCoordinatorHarness(), authority = RecoveryCopyAuthority()
            let (coordinator, context, original) = try await recoveryCopySource(h, authority: authority)
            let draft = signing ? try await coordinator.prepareControlRecoveryCopy(recordID: original,
                context: context, current: { true }) : nil
            let checkpoint = h.store.bytes, prompts = h.ownerRequests.count, signingCalls = h.identityCryptography.signingCalls
            let reservations = authority.reservations
            await h.relay.whenEntriesReply { await MainActor.run { h.store.bytes = nil } }
            do {
                if let draft { _ = try await coordinator.signControlRecoveryCopy(draft, current: { true }) }
                else { _ = try await coordinator.prepareControlRecoveryCopy(recordID: original, context: context, current: { true }) }
                XCTFail("a network response must never recreate the lost protected journal")
            } catch {}
            XCTAssertNil(h.store.bytes)
            XCTAssertEqual(h.ownerRequests.count, prompts)
            XCTAssertEqual(h.identityCryptography.signingCalls, signingCalls)
            XCTAssertEqual(authority.reservations, reservations)
            h.store.bytes = checkpoint
            let restarted = try h.coordinator()
            XCTAssertTrue(try restarted.localControlRecoveryReviews(current: { true }).allSatisfy { !$0.signed })
        }
    }

    func testRecoveryWindowRetainsOfflineCopyExportWhenMembershipIsFrozen() async throws {
        _ = NSApplication.shared
        let h = RecoveryCoordinatorHarness(), authority = RecoveryCopyAuthority()
        let (coordinator, context, original) = try await recoveryCopySource(h, authority: authority)
        let draft = try await coordinator.prepareControlRecoveryCopy(recordID: original, context: context, current: { true })
        _ = try await coordinator.signControlRecoveryCopy(draft, current: { true })
        let expected = try coordinator.exportControlRecoveryCopies(context: context,
            recordIDs: [draft.body.recordId], current: { true })
        let storedChain = await h.relay.log
        let chain = try XCTUnwrap(storedChain)
        let genesis = try MembershipLog.verify(accountId: "account-a", genesisHash: context.genesisHash,
            entries: [XCTUnwrap(chain.entries().first)], now: AstationRecoveryCoordinator.clock())
        let body = try genesis.draftEntry(signer: "manager-a", signedAt: AstationRecoveryCoordinator.clock().wallMs,
            actionJson: recoveryTestJSON(["action": "add_host", "host": ["host_id": "fork-host", "host_trust_gen": 1,
                "host_key": ["alg": "ed25519", "pub": recoveryTestBase64(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)]]]))
        let provider = AstationMembershipKeyProvider(identity: h.identity, keyID: "manager-a", publicKey: try h.identity.remotePublicKeys().signing)
        let request = try RemoteConfirmedSigner.membershipRequest(bodyJSON: body, keyID: "manager-a")
        let entry = try recoveryTestJSON(["body": JSONSerialization.jsonObject(with: Data(body.utf8)),
            "sig": recoveryTestBase64(provider.sign(request: request))])
        await h.relay.injectNextEntries([entry])
        do { _ = try await coordinator.exportedKit(); XCTFail("a conflicting chain must freeze membership") } catch {}
        XCTAssertThrowsError(try coordinator.localControlRecoveryOriginals(stationOrigin: context.stationOrigin, current: { true }))
        let panel = RecoveryCopySavePanel(), destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        panel.destination = destination
        defer { try? FileManager.default.removeItem(at: destination) }
        let controller = ControlRecoveryWindowController(stationOrigin: context.stationOrigin, loadAccess: {
            .init(coordinator: coordinator, current: { true }, canSign: { false })
        }, makeSavePanel: { panel })
        showRecovery(controller)
        defer { controller.close() }
        try clickRecovery(recoveryButton("Save Signed Copy...", window: controller.window))
        try XCTUnwrap(panel.reply)(.OK)
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), expected)
        XCTAssertFalse(try recoveryButton("Prepare Copy...", window: controller.window).isEnabled)
    }

    func testRecoveryCopyWindowConfirmsExactDraftAndExportsOfflineWithoutResigning() async throws {
        _ = NSApplication.shared
        let h = RecoveryCoordinatorHarness(), authority = RecoveryCopyAuthority()
        let (coordinator, context, original) = try await recoveryCopySource(h, authority: authority)
        let review = try await coordinator.prepareControlRecoveryCopy(recordID: original, context: context, current: { true })
        let prompts = h.ownerRequests.count, beforeControls = await h.relay.controls()
        var shown: [RemoteControlRecoveryReview] = []
        let controller = ControlRecoveryWindowController(stationOrigin: context.stationOrigin, loadAccess: {
            .init(coordinator: coordinator, current: { true }, canSign: { true })
        }, confirm: { shown.append($0); return true })
        showRecovery(controller)
        defer { controller.close() }
        let sign = try recoveryButton("Confirm Copy...", window: controller.window)
        XCTAssertFalse(try recoveryButton("Save Signed Copy...", window: controller.window).isEnabled)
        try clickRecovery(sign)
        try await waitForRecoveryUI { (try? self.recoveryButton("Save Signed Copy...", window: controller.window).isEnabled) == true }
        XCTAssertEqual(shown, [review])
        XCTAssertEqual(h.ownerRequests.count, prompts + 1)
        XCTAssertEqual(h.ownerRequests.last, review.request)
        XCTAssertFalse(sign.isEnabled)
        let afterControls = await h.relay.controls()
        XCTAssertEqual(afterControls, beforeControls)
        let expected = try coordinator.exportControlRecoveryCopies(context: context,
            recordIDs: [review.body.recordId], current: { true })
        let offline = try h.coordinator(), panel = RecoveryCopySavePanel()
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        panel.destination = destination
        defer { try? FileManager.default.removeItem(at: destination) }
        let saved = ControlRecoveryWindowController(stationOrigin: context.stationOrigin, loadAccess: {
            .init(coordinator: offline, current: { true }, canSign: { false })
        }, makeSavePanel: { panel })
        showRecovery(saved)
        defer { saved.close() }
        XCTAssertFalse(try recoveryButton("Confirm Copy...", window: saved.window).isEnabled)
        try clickRecovery(recoveryButton("Save Signed Copy...", window: saved.window))
        try XCTUnwrap(panel.reply)(.OK)
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), expected)
        let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(h.ownerRequests.count, prompts + 1, "offline export never prompts or signs")
        XCTAssertEqual(authority.reservations, 1)
    }

    func testRecoveryCopyWindowCancelsReviewOnAccountChangeBeforeOwnerPrompt() async throws {
        _ = NSApplication.shared
        let h = RecoveryCoordinatorHarness(), authority = RecoveryCopyAuthority()
        let (coordinator, context, original) = try await recoveryCopySource(h, authority: authority)
        _ = try await coordinator.prepareControlRecoveryCopy(recordID: original, context: context, current: { true })
        let prompts = h.ownerRequests.count
        var live = true
        let entered = expectation(description: "recovery review shown")
        var answer: CheckedContinuation<Bool, Never>?
        let controller = ControlRecoveryWindowController(stationOrigin: context.stationOrigin, loadAccess: {
            .init(coordinator: coordinator, current: { live }, canSign: { true })
        }, confirm: { _ in
            await withCheckedContinuation { answer = $0; entered.fulfill() }
        })
        showRecovery(controller)
        defer { controller.close() }
        try clickRecovery(recoveryButton("Confirm Copy...", window: controller.window))
        await fulfillment(of: [entered], timeout: 5)
        live = false
        NotificationCenter.default.post(name: .accountLoginChanged, object: nil)
        answer?.resume(returning: true)
        try await waitForRecoveryUI { (try? self.recoveryButton("Refresh", window: controller.window).isEnabled) == true }
        XCTAssertEqual(h.ownerRequests.count, prompts)
        XCTAssertFalse(try recoveryButton("Save Signed Copy...", window: controller.window).isEnabled)
        XCTAssertFalse(try XCTUnwrap(coordinator.localControlRecoveryReviews(current: { true }).first).signed)
    }

    func testRecoveryCopyWindowDefaultGateAndRejectedReviewNeverPrompt() async throws {
        _ = NSApplication.shared
        let h = RecoveryCoordinatorHarness(), authority = RecoveryCopyAuthority()
        let (coordinator, context, original) = try await recoveryCopySource(h, authority: authority)
        _ = try await coordinator.prepareControlRecoveryCopy(recordID: original, context: context, current: { true })
        let prompts = h.ownerRequests.count, offline = try h.coordinator()
        let disabled = ControlRecoveryWindowController(stationOrigin: context.stationOrigin, loadAccess: {
            .init(coordinator: offline, current: { true }, canSign: { true })
        })
        showRecovery(disabled)
        defer { disabled.close() }
        XCTAssertFalse(try recoveryButton("Confirm Copy...", window: disabled.window).isEnabled)
        var reviews = 0
        let denied = ControlRecoveryWindowController(stationOrigin: context.stationOrigin, loadAccess: {
            .init(coordinator: coordinator, current: { true }, canSign: { true })
        }, confirm: { _ in reviews += 1; return false })
        showRecovery(denied)
        defer { denied.close() }
        let sign = try recoveryButton("Confirm Copy...", window: denied.window)
        try clickRecovery(sign)
        try await waitForRecoveryUI { reviews == 1 && sign.isEnabled }
        XCTAssertEqual(h.ownerRequests.count, prompts)
        XCTAssertFalse(try recoveryButton("Save Signed Copy...", window: denied.window).isEnabled)
    }

    func testRecoveryCopyWindowClosesSavePanelAndIgnoresLateReply() async throws {
        _ = NSApplication.shared
        let h = RecoveryCoordinatorHarness(), authority = RecoveryCopyAuthority()
        let (coordinator, context, original) = try await recoveryCopySource(h, authority: authority)
        let review = try await coordinator.prepareControlRecoveryCopy(recordID: original, context: context, current: { true })
        _ = try await coordinator.signControlRecoveryCopy(review, current: { true })
        let panel = RecoveryCopySavePanel(), destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        panel.destination = destination
        defer { try? FileManager.default.removeItem(at: destination) }
        let controller = ControlRecoveryWindowController(stationOrigin: context.stationOrigin, loadAccess: {
            .init(coordinator: coordinator, current: { true }, canSign: { false })
        }, makeSavePanel: { panel })
        showRecovery(controller)
        try clickRecovery(recoveryButton("Save Signed Copy...", window: controller.window))
        let reply = try XCTUnwrap(panel.reply)
        controller.close()
        XCTAssertEqual(panel.cancellations, 1)
        reply(.OK)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testRecoveryCopyWindowDismissesRealReviewSheetWhenClosed() async throws {
        _ = NSApplication.shared
        let h = RecoveryCoordinatorHarness(), authority = RecoveryCopyAuthority()
        let (coordinator, context, original) = try await recoveryCopySource(h, authority: authority)
        _ = try await coordinator.prepareControlRecoveryCopy(recordID: original, context: context, current: { true })
        let prompts = h.ownerRequests.count
        let controller = ControlRecoveryWindowController(stationOrigin: context.stationOrigin, loadAccess: {
            .init(coordinator: coordinator, current: { true }, canSign: { true })
        })
        showRecovery(controller)
        defer { controller.close() }
        try clickRecovery(recoveryButton("Confirm Copy...", window: controller.window))
        try await waitForRecoveryUI { controller.window?.attachedSheet != nil }
        let sheet = try XCTUnwrap(controller.window?.attachedSheet)
        controller.close()
        try await waitForRecoveryUI { !sheet.isVisible }
        showRecovery(controller)
        try await waitForRecoveryUI { (try? self.recoveryButton("Refresh", window: controller.window).isEnabled) == true }
        try clickRecovery(recoveryButton("Refresh", window: controller.window))
        XCTAssertEqual(h.ownerRequests.count, prompts)
        XCTAssertFalse(try XCTUnwrap(coordinator.localControlRecoveryReviews(current: { true }).first).signed)
    }

    func testRecoveryCopyWindowRechecksDurableCheckpointBeforeSaving() async throws {
        _ = NSApplication.shared
        let h = RecoveryCoordinatorHarness(), authority = RecoveryCopyAuthority()
        let (coordinator, context, original) = try await recoveryCopySource(h, authority: authority)
        let review = try await coordinator.prepareControlRecoveryCopy(recordID: original, context: context, current: { true })
        _ = try await coordinator.signControlRecoveryCopy(review, current: { true })
        let panel = RecoveryCopySavePanel(), destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        panel.destination = destination
        defer { try? FileManager.default.removeItem(at: destination) }
        let controller = ControlRecoveryWindowController(stationOrigin: context.stationOrigin, loadAccess: {
            .init(coordinator: coordinator, current: { true }, canSign: { false })
        }, makeSavePanel: { panel })
        showRecovery(controller)
        defer { controller.close() }
        try clickRecovery(recoveryButton("Save Signed Copy...", window: controller.window))
        h.store.bytes = nil
        try XCTUnwrap(panel.reply)(.OK)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertThrowsError(try coordinator.localControlRecoveryReviews(current: { true }))
    }

    func testNativeStopAndPortalMirrorRetryTheirExactSavedIntentAfterBothRepliesAreLost() async throws {
        let h = RecoveryCoordinatorHarness(), transport = ServiceApprovalPortal()
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator(authorizeDelegatedControl: { _ in })
        let record = try await activeService(coordinator!, transport: transport)
        let client = try portal(transport)
        let review = try await coordinator!.prepareServiceControl(record, portal: client, interruptOnly: false,
            interruptRunning: true, current: { true })
        let confirmations = h.ownerRequests.count
        await h.relay.dropControlReply()
        await transport.dropNextReply()
        let pending = try await coordinator!.commitServiceControl(review, portal: client, current: { true })
        XCTAssertFalse(pending.stationStored)
        XCTAssertFalse(pending.portalMirrored)
        XCTAssertEqual(h.ownerRequests.count, confirmations + 1)
        XCTAssertEqual(h.ownerRequests.last, review.request)
        XCTAssertEqual(review.request.purpose, .controlRecord)
        let initial = await h.relay.controls()
        XCTAssertEqual(initial.count, 1)
        let body = try parseControlRecord(recordJson: XCTUnwrap(initial.first))
        XCTAssertEqual(body.recordId, review.recordID)
        XCTAssertEqual(body.interruptRunning, true)
        let ordinary = AstationMembershipKeyProvider(identity: h.identity, keyID: "manager-a",
            publicKey: try h.identity.remotePublicKeys().signing)
        XCTAssertThrowsError(try ordinary.sign(request: review.request), "ordinary account signing must not bypass the delegated gate")
        coordinator = nil
        let resumed = try h.coordinator(authorizeDelegatedControl: { _ in })
        let results = try await resumed.retryPendingControls(portal: client, current: { true })
        XCTAssertEqual(results.count, 1)
        let result = try XCTUnwrap(results.first)
        XCTAssertTrue(result.stationStored)
        XCTAssertTrue(result.portalMirrored)
        XCTAssertEqual(result.recordJSON, initial.first)
        XCTAssertEqual(h.ownerRequests.count, confirmations + 1, "a retry never asks the key to sign again")
        let final = await h.relay.controls()
        XCTAssertEqual(final, initial, "no new record or changed signature is emitted")
        let remaining = try await resumed.retryPendingControls(portal: client, current: { true })
        XCTAssertTrue(remaining.isEmpty)
        XCTAssertTrue(IntegrationApprovalViewController.controlStatus(result).contains("Host application is not confirmed"))
    }

    func testNativeStopDenialAndAnAccountChangeSendNothing() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator(authorizeDelegatedControl: { _ in }), transport = ServiceApprovalPortal()
        let record = try await revokedService(coordinator, transport: transport)
        let client = try portal(transport)
        let review = try await coordinator.prepareServiceControl(record, portal: client, interruptOnly: false,
            interruptRunning: false, current: { true })
        h.approve = false
        do { _ = try await coordinator.commitServiceControl(review, portal: client, current: { true }); XCTFail("denial ignored") }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .confirmationRequired) }
        h.approve = true
        do { _ = try await coordinator.commitServiceControl(review, portal: client, current: { false }); XCTFail("account change ignored") }
        catch {}
        try coordinator.cancelUnsignedControl(review)
        let controls = await h.relay.controls()
        XCTAssertTrue(controls.isEmpty)
    }

    func testLaterNativeInterruptHasItsOwnConfirmationAndNeverRepeatsPortalRevocation() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator(authorizeDelegatedControl: { _ in }), transport = ServiceApprovalPortal()
        let record = try await revokedService(coordinator, transport: transport)
        let client = try portal(transport)
        let review = try await coordinator.prepareServiceControl(record, portal: client, interruptOnly: true,
            interruptRunning: false, current: { true })
        let posts = await transport.count()
        let confirmations = h.ownerRequests.count
        let result = try await coordinator.commitServiceControl(review, portal: client, current: { true })
        XCTAssertTrue(result.stationStored)
        XCTAssertNil(result.portalMirror)
        XCTAssertEqual(h.ownerRequests.count, confirmations + 1)
        let finalPosts = await transport.count()
        XCTAssertEqual(finalPosts, posts)
        let body = try parseControlRecord(recordJson: result.recordJSON)
        XCTAssertEqual(body.action, "interrupt_running")
        XCTAssertNil(body.interruptRunning)
    }

    func testSavedControlsResumeInTheAccountCoordinatorWithoutAnIntegrationWindow() async throws {
        let h = RecoveryCoordinatorHarness(), transport = ServiceApprovalPortal()
        var first: AstationRecoveryCoordinator? = try h.coordinator(authorizeDelegatedControl: { _ in })
        let record = try await revokedService(first!, transport: transport)
        let client = try portal(transport)
        let review = try await first!.prepareServiceControl(record, portal: client, interruptOnly: false,
            interruptRunning: false, current: { true })
        await h.relay.dropControlReply()
        let pending = try await first!.commitServiceControl(review, portal: client, current: { true })
        XCTAssertFalse(pending.stationStored)
        XCTAssertTrue(pending.portalMirrored)
        first = nil
        let resumed = try h.coordinator(authorizeDelegatedControl: { _ in })
        let finished = expectation(description: "account background delivery")
        resumed.onControlDelivery = { delivery in
            XCTAssertEqual(delivery.recordID, review.recordID)
            XCTAssertTrue(delivery.stationStored)
            XCTAssertTrue(delivery.portalMirrored)
            finished.fulfill()
        }
        resumed.resumeControlDelivery(portal: client, current: { true })
        await fulfillment(of: [finished], timeout: 2)
    }

    func testRecoveryEvidenceExportsRetainedOriginWithoutNetworkGateOrOwnerPrompt() async throws {
        let h = RecoveryCoordinatorHarness(), transport = ServiceApprovalPortal()
        var first: AstationRecoveryCoordinator? = try h.coordinator(authorizeDelegatedControl: { _ in })
        let record = try await activeService(first!, transport: transport), client = try portal(transport)
        let review = try await first!.prepareServiceControl(record, portal: client, interruptOnly: false,
            interruptRunning: true, current: { true })
        await h.relay.dropControlReply(disableEntries: true)
        let pending = try await first!.commitServiceControl(review, portal: client, current: { true })
        first = nil
        let selected = RecoveryMemoryRelay(stationOrigin: "https://new.example")
        let resumed = try h.coordinator(relayURL: "https://new.example", transport: selected)
        XCTAssertFalse(resumed.delegatedControlsAvailable)
        let confirmations = h.ownerRequests.count, before = h.store.bytes, writes = h.store.writes
        let exported = try resumed.exportControlRecoveryEvidence(stationOrigin: pending.stationOrigin, current: { true })
        let value = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(exported.utf8)) as? [String: Any])
        XCTAssertEqual(value["station_origin"] as? String, pending.stationOrigin)
        XCTAssertTrue(exported.contains(pending.recordJSON))
        XCTAssertEqual((value["records"] as? [Any])?.count, 1)
        XCTAssertEqual(h.ownerRequests.count, confirmations)
        XCTAssertEqual(h.store.bytes, before)
        XCTAssertEqual(h.store.writes, writes)
        let newRecords = await selected.controls()
        XCTAssertTrue(newRecords.isEmpty)
        XCTAssertThrowsError(try resumed.exportControlRecoveryEvidence(stationOrigin: pending.stationOrigin, current: { false }))
        h.store.readFailure = true
        XCTAssertThrowsError(try resumed.exportControlRecoveryEvidence(stationOrigin: pending.stationOrigin, current: { true }))
        h.store.readFailure = false
        XCTAssertEqual(try resumed.exportControlRecoveryEvidence(stationOrigin: pending.stationOrigin, current: { true }), exported)
        var changed = try XCTUnwrap(PropertyListSerialization.propertyList(from: XCTUnwrap(h.store.bytes), format: nil) as? [String: Any])
        changed["managerID"] = "other-manager"
        h.store.bytes = try PropertyListSerialization.data(fromPropertyList: changed, format: .binary, options: 0)
        XCTAssertThrowsError(try resumed.exportControlRecoveryEvidence(stationOrigin: pending.stationOrigin, current: { true }))
        h.store.bytes = before
        XCTAssertThrowsError(try resumed.exportControlRecoveryEvidence(stationOrigin: pending.stationOrigin, current: { true }),
            "A detected external change fences the instance even if its older bytes return")
        XCTAssertEqual(h.ownerRequests.count, confirmations)
        XCTAssertEqual(h.store.writes, writes)
    }

    func testSavedServiceStopRetriesItsOriginalStationAfterSelectionAndProcessChange() async throws {
        let h = RecoveryCoordinatorHarness(), transport = ServiceApprovalPortal()
        var first: AstationRecoveryCoordinator? = try h.coordinator(authorizeDelegatedControl: { _ in })
        let record = try await activeService(first!, transport: transport), client = try portal(transport)
        let review = try await first!.prepareServiceControl(record, portal: client, interruptOnly: false,
            interruptRunning: true, current: { true })
        await h.relay.dropControlReply()
        let pending = try await first!.commitServiceControl(review, portal: client, current: { true })
        XCTAssertFalse(pending.stationStored)
        let confirmations = h.ownerRequests.count, selected = RecoveryMemoryRelay(stationOrigin: "https://new.example")
        first = nil
        var requested: [String] = []
        let resumed = try h.coordinator(relayURL: "https://new.example", transport: selected,
            authorizeDelegatedControl: { _ in }, retainedControlTransport: { origin in
                requested.append(origin)
                XCTAssertEqual(origin, pending.stationOrigin)
                return h.relay
            })
        let delivered = expectation(description: "retained Station delivery after changing selection")
        resumed.onControlDelivery = { result in
            XCTAssertEqual(result.stationOrigin, pending.stationOrigin)
            XCTAssertEqual(result.recordJSON, pending.recordJSON)
            XCTAssertTrue(result.stationStored)
            XCTAssertTrue(result.portalMirrored)
            delivered.fulfill()
        }
        resumed.resumeControlDelivery(portal: client, current: { true })
        await fulfillment(of: [delivered], timeout: 5)
        XCTAssertFalse(requested.isEmpty)
        XCTAssertEqual(h.ownerRequests.count, confirmations)
        let oldRecords = await h.relay.controls(), newRecords = await selected.controls()
        XCTAssertEqual(oldRecords, [pending.recordJSON], "a lost receipt retries identical bytes")
        XCTAssertTrue(newRecords.isEmpty, "selection never redirects a service-bound stop")
        XCTAssertTrue(try resumed.localControlActivity().isEmpty)
        XCTAssertTrue(try XCTUnwrap(resumed.localControlActivity(stationOrigin: pending.stationOrigin).first).stationStored)
    }

    func testRetainedStopStillMirrorsPortalWhenItsStationIsOffline() async throws {
        let h = RecoveryCoordinatorHarness(), transport = ServiceApprovalPortal()
        let first = try h.coordinator(authorizeDelegatedControl: { _ in })
        let record = try await activeService(first, transport: transport), client = try portal(transport)
        let review = try await first.prepareServiceControl(record, portal: client, interruptOnly: false,
            interruptRunning: true, current: { true })
        await h.relay.dropControlReply(disableEntries: true)
        await transport.dropNextReply()
        let pending = try await first.commitServiceControl(review, portal: client, current: { true })
        XCTAssertFalse(pending.stationStored)
        XCTAssertFalse(pending.portalMirrored)
        let confirmations = h.ownerRequests.count
        let resumed = try h.coordinator(relayURL: "https://new.example",
            transport: RecoveryMemoryRelay(stationOrigin: "https://new.example"),
            authorizeDelegatedControl: { _ in }, retainedControlTransport: { _ in h.relay })
        let results = try await resumed.retryPendingControls(portal: client,
            stationOrigin: pending.stationOrigin, current: { true })
        let result = try XCTUnwrap(results.first)
        XCTAssertFalse(result.stationStored)
        XCTAssertTrue(result.portalMirrored)
        XCTAssertEqual(result.recordJSON, pending.recordJSON)
        XCTAssertEqual(h.ownerRequests.count, confirmations)
    }

    func testRetainedStopRejectsMislabeledAndUnreviewedDestinations() async throws {
        let h = RecoveryCoordinatorHarness(), transport = ServiceApprovalPortal()
        let first = try h.coordinator(authorizeDelegatedControl: { _ in })
        _ = try await revokedSender(first, harness: h)
        let review = try await first.prepareHostInterrupt(hostID: "host-a", current: { true })
        await h.relay.dropControlReply()
        let pending = try await first.commitHostInterrupt(review, current: { true })
        let wrong = RecoveryMemoryRelay(stationOrigin: "https://wrong.example")
        var requested: [String] = []
        let resumed = try h.coordinator(relayURL: "https://new.example",
            transport: RecoveryMemoryRelay(stationOrigin: "https://new.example"),
            authorizeDelegatedControl: { _ in }, retainedControlTransport: { origin in requested.append(origin); return wrong })
        let client = try portal(transport)
        do {
            _ = try await resumed.retryPendingControls(portal: client, stationOrigin: "https://unreviewed.example", current: { true })
            XCTFail("unknown journals cannot trigger authorization or delivery")
        } catch { XCTAssertEqual(error as? RemoteChannelError, .staleLink) }
        XCTAssertTrue(requested.isEmpty)
        let results = try await resumed.retryPendingControls(portal: client,
            stationOrigin: pending.stationOrigin, current: { true })
        let result = try XCTUnwrap(results.first)
        XCTAssertFalse(result.stationStored)
        XCTAssertEqual(requested, [pending.stationOrigin])
        let wrongRecords = await wrong.controls()
        XCTAssertTrue(wrongRecords.isEmpty)
    }

    func testRetainedStopCannotPublishAfterItsAccountContextChangesDuringRefresh() async throws {
        @MainActor final class Context { var current = true }
        let context = Context(), h = RecoveryCoordinatorHarness(), transport = ServiceApprovalPortal()
        let first = try h.coordinator(authorizeDelegatedControl: { _ in })
        _ = try await revokedSender(first, harness: h)
        let review = try await first.prepareHostInterrupt(hostID: "host-a", current: { true })
        await h.relay.dropControlReply()
        let pending = try await first.commitHostInterrupt(review, current: { true })
        let attempts = await h.relay.controlCallCount()
        let resumed = try h.coordinator(relayURL: "https://new.example",
            transport: RecoveryMemoryRelay(stationOrigin: "https://new.example"),
            authorizeDelegatedControl: { _ in }, retainedControlTransport: { _ in h.relay })
        await h.relay.whenEntriesReply { await MainActor.run { context.current = false } }
        do {
            _ = try await resumed.retryPendingControls(portal: portal(transport), stationOrigin: pending.stationOrigin,
                current: { context.current })
            XCTFail("retired account sent a saved stop")
        } catch { XCTAssertEqual(error as? RemoteChannelError, .staleLink) }
        let after = await h.relay.controlCallCount()
        XCTAssertEqual(after, attempts)
        XCTAssertFalse(try XCTUnwrap(resumed.localControlActivity(stationOrigin: pending.stationOrigin).first).stationStored)
    }

    func testRetainedStopBackgroundRetryRotatesPastAnOfflineJournal() async throws {
        let h = RecoveryCoordinatorHarness(), transport = ServiceApprovalPortal()
        let first = try h.coordinator(authorizeDelegatedControl: { _ in })
        _ = try await revokedSender(first, harness: h)
        let oldReview = try await first.prepareHostInterrupt(hostID: "host-a", current: { true })
        await h.relay.dropControlReply()
        let oldPending = try await first.commitHostInterrupt(oldReview, current: { true })
        let secondOrigin = "https://second.example", second = RecoveryMemoryRelay(stationOrigin: "https://second.example")
        await second.replaceLog(try await first.hostSenderMembership())
        let secondCoordinator = try h.coordinator(relayURL: secondOrigin, transport: second, authorizeDelegatedControl: { _ in })
        let secondReview = try await secondCoordinator.prepareHostInterrupt(hostID: "host-a", current: { true })
        await second.dropControlReply()
        let secondPending = try await secondCoordinator.commitHostInterrupt(secondReview, current: { true })
        await h.relay.setEntriesUnavailable(true)
        let confirmations = h.ownerRequests.count
        let resumed = try h.coordinator(relayURL: "https://new.example",
            transport: RecoveryMemoryRelay(stationOrigin: "https://new.example"),
            authorizeDelegatedControl: { _ in }, retainedControlTransport: { origin in
                if origin == oldPending.stationOrigin { return h.relay }
                XCTAssertEqual(origin, secondOrigin)
                return second
            })
        let failed = expectation(description: "offline saved journal stays pending")
        let delivered = expectation(description: "another saved journal can complete")
        resumed.onControlDelivery = { result in
            if result.recordID == oldPending.recordID {
                XCTAssertFalse(result.stationStored); failed.fulfill()
            } else {
                XCTAssertEqual(result.recordJSON, secondPending.recordJSON)
                XCTAssertTrue(result.stationStored); delivered.fulfill()
            }
        }
        let client = try portal(transport)
        resumed.resumeControlDelivery(portal: client, current: { true })
        await fulfillment(of: [failed], timeout: 5)
        resumed.resumeControlDelivery(portal: client, current: { true })
        await fulfillment(of: [delivered], timeout: 5)
        XCTAssertEqual(h.ownerRequests.count, confirmations)
        let records = await second.controls()
        XCTAssertEqual(records, [secondPending.recordJSON])
    }

    func testSavedStopBatchesRotatePastEightUnavailableRecords() async throws {
        let h = RecoveryCoordinatorHarness(), transport = ServiceApprovalPortal()
        var first: AstationRecoveryCoordinator? = try h.coordinator(authorizeDelegatedControl: { _ in })
        let record = try await activeService(first!, transport: transport), client = try portal(transport)
        var pending: [RemoteControlDelivery] = []
        for _ in 0..<9 {
            let review = try await first!.prepareServiceControl(record, portal: client, interruptOnly: false,
                interruptRunning: false, current: { true })
            await h.relay.dropControlReply()
            pending.append(try await first!.commitServiceControl(review, portal: client, current: { true }))
        }
        XCTAssertTrue(pending.allSatisfy { !$0.stationStored })
        let confirmations = h.ownerRequests.count
        first = nil
        let resumed = try h.coordinator(authorizeDelegatedControl: { _ in })
        await h.relay.setEntriesUnavailable(true)
        let unavailable = try await resumed.retryPendingControls(portal: client, current: { true })
        XCTAssertEqual(unavailable.map(\.recordID), Array(pending.prefix(8)).map(\.recordID))
        XCTAssertTrue(unavailable.allSatisfy { !$0.stationStored })
        await h.relay.setEntriesUnavailable(false)
        let retried = try await resumed.retryPendingControls(portal: client, current: { true })
        XCTAssertEqual(retried.count, 8)
        XCTAssertEqual(retried.first?.recordID, pending.last?.recordID,
            "the ninth stop must get its turn even when the first eight remain pending")
        XCTAssertTrue(retried.allSatisfy(\.stationStored))
        let remaining = try await resumed.retryPendingControls(portal: client, current: { true })
        XCTAssertEqual(remaining.map(\.recordID), [pending[7].recordID])
        XCTAssertTrue(remaining.allSatisfy(\.stationStored))
        XCTAssertEqual(h.ownerRequests.count, confirmations)
        let stored = await h.relay.controls()
        XCTAssertEqual(stored, pending.map(\.recordJSON), "retries never change or duplicate the original signatures")
    }

    func testRetainedHostStopRetriesOnlyItsPreviouslyReviewedFanout() async throws {
        let h = RecoveryCoordinatorHarness(), origin = "https://second.example"
        let second = RecoveryMemoryRelay(stationOrigin: origin), transport = ServiceApprovalPortal()
        let first = try h.coordinator(authorizeDelegatedControl: { _ in }, additionalControlStations: { _ in [origin: second] })
        _ = try await revokedSender(first, harness: h)
        await second.replaceLog(try await first.hostSenderMembership())
        let review = try await first.prepareHostInterrupt(hostID: "host-a", current: { true })
        await second.dropControlReply()
        let pending = try await first.commitHostInterrupt(review, current: { true })
        XCTAssertTrue(pending.stationStored)
        XCTAssertFalse(pending.allStationsStored)
        let primaryCalls = await h.relay.controlCallCount(), confirmations = h.ownerRequests.count
        let selected = RecoveryMemoryRelay(stationOrigin: "https://new.example")
        var requested: [String] = []
        let resumed = try h.coordinator(relayURL: "https://new.example", transport: selected,
            authorizeDelegatedControl: { _ in }, retainedControlTransport: { requestedOrigin in
                requested.append(requestedOrigin)
                XCTAssertEqual(requestedOrigin, origin)
                return second
            })
        let results = try await resumed.retryPendingControls(portal: portal(transport),
            stationOrigin: pending.stationOrigin, current: { true })
        let delivered = try XCTUnwrap(results.first)
        XCTAssertTrue(delivered.allStationsStored)
        XCTAssertEqual(delivered.recordJSON, pending.recordJSON)
        XCTAssertFalse(requested.isEmpty)
        XCTAssertEqual(h.ownerRequests.count, confirmations)
        let after = await h.relay.controlCallCount(), selectedRecords = await selected.controls(), records = await second.controls()
        XCTAssertEqual(after, primaryCalls, "a settled destination must not be republished")
        XCTAssertTrue(selectedRecords.isEmpty, "selection is not a reviewed delivery destination")
        XCTAssertEqual(records, [pending.recordJSON])
    }

    func testRetainedStopRechecksTheOldStationsManagerAuthorityBeforePublishing() async throws {
        let h = RecoveryCoordinatorHarness(), transport = ServiceApprovalPortal()
        let first = try h.coordinator(authorizeDelegatedControl: { _ in })
        _ = try await revokedSender(first, harness: h)
        let other = try await addSecondManager(harness: h)
        let review = try await first.prepareHostInterrupt(hostID: "host-a", current: { true })
        await h.relay.dropControlReply()
        let pending = try await first.commitHostInterrupt(review, current: { true })
        let attempts = await h.relay.controlCallCount(), confirmations = h.ownerRequests.count
        try await append(["action": "set_roles", "device_id": "manager-a", "roles": ["control", "view"]],
            harness: h, signer: "manager-b", identity: other)
        let resumed = try h.coordinator(relayURL: "https://new.example",
            transport: RecoveryMemoryRelay(stationOrigin: "https://new.example"),
            authorizeDelegatedControl: { _ in }, retainedControlTransport: { _ in h.relay })
        let results = try await resumed.retryPendingControls(portal: portal(transport),
            stationOrigin: pending.stationOrigin, current: { true })
        XCTAssertFalse(try XCTUnwrap(results.first).stationStored)
        let after = await h.relay.controlCallCount()
        XCTAssertEqual(after, attempts, "a retained signature cannot bypass a later manager removal")
        XCTAssertEqual(h.ownerRequests.count, confirmations, "delivery never asks for another signature")
        let activity = try XCTUnwrap(resumed.localControlActivity(stationOrigin: pending.stationOrigin).first)
        XCTAssertTrue(activity.managerReviewRequired)
    }

    func testNativeInterruptingRevokeKeepsItsMirrorPendingIfANonInterruptingRevokeWonFirst() async throws {
        let h = RecoveryCoordinatorHarness(), transport = ServiceApprovalPortal()
        let coordinator = try h.coordinator(authorizeDelegatedControl: { _ in })
        let record = try await activeService(coordinator, transport: transport)
        let client = try portal(transport)
        let review = try await coordinator.prepareServiceControl(record, portal: client, interruptOnly: false,
            interruptRunning: true, current: { true })
        await transport.revoke()
        await transport.keepEarlierInterruptChoice()
        let result = try await coordinator.commitServiceControl(review, portal: client, current: { true })
        XCTAssertTrue(result.stationStored)
        XCTAssertFalse(result.portalMirrored, "an earlier Portal false must not confirm the native true choice")
        XCTAssertEqual(result.portalMirror?.interruptRunning, true)
        let signed = try parseControlRecord(recordJson: result.recordJSON)
        XCTAssertEqual(signed.interruptRunning, true)
    }

    func testNativeInterruptingMirrorConvergesWithAnEarlierNoninterruptingPortalRevoke() async throws {
        let h = RecoveryCoordinatorHarness(), transport = ServiceApprovalPortal()
        let coordinator = try h.coordinator(authorizeDelegatedControl: { _ in })
        let record = try await activeService(coordinator, transport: transport)
        let client = try portal(transport)
        let review = try await coordinator.prepareServiceControl(record, portal: client, interruptOnly: false,
            interruptRunning: true, current: { true })
        await transport.revoke()
        let result = try await coordinator.commitServiceControl(review, portal: client, current: { true })
        XCTAssertTrue(result.stationStored)
        XCTAssertTrue(result.portalMirrored)
        XCTAssertTrue(result.portalSettled)
        XCTAssertNil(result.portalRefusal)
    }

    func testFinalPortalConflictsSettleAcrossRestartWhileStationDeliveryStillRetries() async throws {
        for reason: RemoteControlPortalRefusal in [.tooLate, .stationRemoved] {
            let h = RecoveryCoordinatorHarness(), transport = ServiceApprovalPortal()
            var coordinator: AstationRecoveryCoordinator? = try h.coordinator(authorizeDelegatedControl: { _ in })
            let record = try await activeService(coordinator!, transport: transport)
            let client = try portal(transport)
            let review = try await coordinator!.prepareServiceControl(record, portal: client, interruptOnly: false,
                interruptRunning: true, current: { true })
            let approvals = h.ownerRequests.count
            await transport.revoke()
            await transport.refuseRevoke(reason.rawValue)
            await h.relay.dropControlReply()
            let result = try await coordinator!.commitServiceControl(review, portal: client, current: { true })
            XCTAssertFalse(result.stationStored)
            XCTAssertFalse(result.portalMirrored)
            XCTAssertTrue(result.portalSettled)
            XCTAssertEqual(result.portalRefusal, reason)
            let posts = await transport.count()
            let status = IntegrationApprovalViewController.controlStatus(result)
            XCTAssertTrue(status.contains("mirror settled"))
            XCTAssertTrue(status.contains(reason == .tooLate ? "window has ended" : "Station was removed"))
            XCTAssertTrue(status.contains("Host application is not confirmed"))
            XCTAssertFalse(status.contains("revocation is confirmed"))
            coordinator = nil
            let resumed = try h.coordinator(authorizeDelegatedControl: { _ in })
            let retries = try await resumed.retryPendingControls(portal: client, current: { true })
            let retry = try XCTUnwrap(retries.first)
            XCTAssertTrue(retry.stationStored)
            XCTAssertTrue(retry.portalSettled)
            XCTAssertFalse(retry.portalMirrored)
            XCTAssertEqual(retry.portalRefusal, reason)
            XCTAssertEqual(retry.recordJSON, result.recordJSON)
            let after = await transport.count()
            XCTAssertEqual(after, posts, "a final mirror is never resent after restart")
            XCTAssertEqual(h.ownerRequests.count, approvals + 1, "same signed stop, no repeated owner approval")
            let controls = await h.relay.controls()
            XCTAssertEqual(controls, [result.recordJSON])
            let remaining = try await resumed.retryPendingControls(portal: client, current: { true })
            XCTAssertTrue(remaining.isEmpty)
        }
    }

    func testUnrecognizedOrUnauthenticatedPortalConflictsRemainPending() async throws {
        for (code, status) in [("invalid_state", 409), ("too_late", 401), ("station_removed", 503)] {
            let h = RecoveryCoordinatorHarness(), transport = ServiceApprovalPortal()
            let coordinator = try h.coordinator(authorizeDelegatedControl: { _ in })
            let record = try await activeService(coordinator, transport: transport)
            let client = try portal(transport)
            let review = try await coordinator.prepareServiceControl(record, portal: client, interruptOnly: false,
                interruptRunning: true, current: { true })
            await transport.refuseRevoke(code, status: status)
            let result = try await coordinator.commitServiceControl(review, portal: client, current: { true })
            XCTAssertTrue(result.stationStored)
            XCTAssertFalse(result.portalSettled)
            XCTAssertNil(result.portalRefusal)
            let posts = await transport.count()
            _ = try await coordinator.retryPendingControls(portal: client, current: { true })
            let after = await transport.count()
            XCTAssertEqual(after, posts + 1)
        }
    }

    func testDelayedFinalRefusalCannotSettleAfterTheNativeContextChanges() async throws {
        @MainActor final class Context { var current = true }
        let context = Context(), h = RecoveryCoordinatorHarness(), transport = ServiceApprovalPortal()
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator(authorizeDelegatedControl: { _ in })
        let record = try await activeService(coordinator!, transport: transport)
        let client = try portal(transport)
        let review = try await coordinator!.prepareServiceControl(record, portal: client, interruptOnly: false,
            interruptRunning: true, current: { true })
        await transport.refuseRevoke("too_late")
        await transport.whenRevokeReplies { await MainActor.run { context.current = false } }
        do {
            _ = try await coordinator!.commitServiceControl(review, portal: client, current: { context.current })
            XCTFail("retired response settled")
        } catch { XCTAssertEqual(error as? RemoteChannelError, .staleLink) }
        let posts = await transport.count()
        let approvals = h.ownerRequests.count
        coordinator = nil
        await transport.whenRevokeReplies {}
        let resumed = try h.coordinator(authorizeDelegatedControl: { _ in })
        let retries = try await resumed.retryPendingControls(portal: client, current: { true })
        let result = try XCTUnwrap(retries.first)
        XCTAssertTrue(result.stationStored)
        XCTAssertEqual(result.portalRefusal, .tooLate)
        let after = await transport.count()
        XCTAssertEqual(after, posts + 1, "the retired reply left its mirror pending")
        XCTAssertEqual(h.ownerRequests.count, approvals)
    }

    func testUncertainCheckpointHaltsTheInstanceBeforeAnyNetworkEffect() async throws {
        let h = RecoveryCoordinatorHarness()
        h.store.failAfterWrite = true
        let coordinator = try h.coordinator()
        for _ in 0..<2 {
            do { _ = try await coordinator.setup(); XCTFail("uncertain storage must halt") } catch {}
        }
        let requests = await h.relay.appends
        XCTAssertTrue(requests.isEmpty)
        XCTAssertTrue(h.ownerRequests.isEmpty)
        XCTAssertEqual(h.keys.installs, 0)
    }
}

extension AstationRecoveryCoordinatorTests {
    private func senderHost(_ coordinator: AstationRecoveryCoordinator, harness h: RecoveryCoordinatorHarness) async throws {
        _ = try await coordinator.setup()
        try await append(["action": "add_host", "host": ["host_id": "host-a", "host_trust_gen": 1,
            "host_key": ["alg": "ed25519", "pub": recoveryTestBase64(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)]]], harness: h)
    }

    func testHostSenderListBindingIsAskedOnlyOfAStationOfferingHostMessaging() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
        try await senderHost(coordinator, harness: h)
        await h.relay.setListBinding(.neverBound)
        _ = try await coordinator.hostSenderMembership(checkMessagingStation: true)
        let withoutMessaging = await coordinator.stationListBinding()
        XCTAssertNil(withoutMessaging)
        let unasked = await h.relay.bindingReads
        XCTAssertEqual(unasked, [])
        await h.relay.setMessagingEnrollment(true)
        let log = try await coordinator.hostSenderMembership(checkMessagingStation: true)
        let neverBound = await coordinator.stationListBinding()
        XCTAssertEqual(neverBound, .neverBound)
        let asked = await h.relay.bindingReads
        XCTAssertEqual(asked, [log.genesisHash()])
        await h.relay.setListBinding(nil)
        let failed = await coordinator.stationListBinding()
        XCTAssertNil(failed, "A failed read says nothing")
        for (account, expected) in [("account-a", RemoteStationListBinding?.some(.bound(version: 2))), ("other-account", nil)] {
            let test = try h.coordinator(enrollmentTestStation: coordinator.relayURL, hostSenderTestAccount: account)
            await h.relay.setMessagingEnrollment(false)
            await h.relay.setListBinding(.bound(version: 2))
            _ = try await test.hostSenderMembership(checkMessagingStation: true)
            let binding = await test.stationListBinding()
            XCTAssertEqual(binding, expected, "The test hook asks only for its own account at its Station")
        }
    }

    func testHostSenderControlsCannotSignThroughTheOrdinaryProductionProvider() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
        try await senderHost(coordinator, harness: h)
        let before = h.ownerRequests.count
        XCTAssertFalse(coordinator.hostSenderControlsAvailable)
        do {
            _ = try await coordinator.prepareHostSender(hostID: "host-a", operation: .revoke(interruptRunning: false), current: { true })
            XCTFail("Production must wait for live verifier inventory and joint checks")
        } catch { XCTAssertTrue(error is AstationDelegatedControlError) }
        let relayLog = await h.relay.log
        let log = try XCTUnwrap(relayLog)
        let review = try RemoteHostSenderReview(stationOrigin: coordinator.relayURL, log: log, managerID: "manager-a",
            hostID: "host-a", operation: .revoke(interruptRunning: false), now: AstationRecoveryCoordinator.clock())
        let request = try review.signingRequest(managerID: "manager-a")
        let key = try h.identity.remotePublicKeys().signing
        let ordinary = AstationMembershipKeyProvider(identity: h.identity, keyID: "manager-a", publicKey: key)
        XCTAssertThrowsError(try ordinary.sign(request: request))
        XCTAssertThrowsError(try h.identity.signMembership(request, expectedPublicKey: key))
        XCTAssertEqual(h.ownerRequests.count, before)
        for (station, account) in [(coordinator.relayURL, "other-account"), ("https://other.example", coordinator.accountID)] {
            let other = try h.coordinator(enrollmentTestStation: station, hostSenderTestAccount: account)
            XCTAssertFalse(other.hostSenderControlsAvailable)
            do {
                try await other.commitHostSender(review, collect: { _, _ in
                    XCTFail("An out-of-scope review cannot collect signing evidence"); throw RemoteRecoveryError.requiresReview
                }, current: { true })
                XCTFail("Out-of-scope host sender change")
            } catch { XCTAssertEqual(error as? AstationDelegatedControlError, .notVerified) }
        }
    }

    func testNativeHostSenderRevokeAndReadmitCommitTheReviewedSharedEntries() async throws {
        let h = RecoveryCoordinatorHarness()
        var checks = 0
        let coordinator = try h.coordinator(authorizeDelegatedControl: { _ in }, authorizeNewMembership: { _, _ in checks += 1 })
        try await senderHost(coordinator, harness: h)
        let confirmations = h.ownerRequests.count
        let revoke = try await coordinator.prepareHostSender(hostID: "host-a", operation: .revoke(interruptRunning: true), current: { true })
        XCTAssertEqual(checks, 1)
        XCTAssertEqual(try coordinator.pendingHostSenderReview(), revoke)
        do { _ = try await coordinator.exportedKit(); XCTFail("Another account writer must wait for this review") }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .busy) }
        try await coordinator.commitHostSender(revoke, current: { true })
        XCTAssertEqual(checks, 4, "Check before review, before and after confirmation and at the real key callback")
        XCTAssertNil(try coordinator.pendingHostSenderReview())
        let revoked = try await coordinator.hostSenderMembership()
        guard case .revoked = revoked.hostSenderState(hostId: "host-a") else { return XCTFail("revoke was not applied") }
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(revoke.bodyJSON.utf8)) as? [String: Any])
        XCTAssertEqual(body["interrupt_running"] as? Bool, true)
        XCTAssertEqual(h.ownerRequests.last, try revoke.signingRequest(managerID: "manager-a"))
        let readmit = try await coordinator.prepareHostSender(hostID: "host-a", operation: .readmit, current: { true })
        try await coordinator.commitHostSender(readmit, current: { true })
        let admitted = try await coordinator.hostSenderMembership()
        XCTAssertEqual(admitted.hostSenderState(hostId: "host-a"), .authorized(generation: admitted.head().seq))
        XCTAssertEqual(h.ownerRequests.count, confirmations + 2)
        XCTAssertTrue(h.ownerRequests.suffix(2).allSatisfy { $0.purpose == .hostSender && $0.freshConfirmation })
    }

    func testHostSenderLiveReportsBindRevokeAndReadmitToTheConfirmedConnections() async throws {
        let h = RecoveryCoordinatorHarness(), origin = "https://configured.example"
        func manager() throws -> AstationRecoveryCoordinator {
            try h.coordinator(enrollmentTestStation: origin, hostSenderTestAccount: "account-a",
                confirmVerifierRoster: { _ in true }, confirmProcessRoster: { true })
        }
        var coordinator = try manager()
        try await senderHost(coordinator, harness: h)
        XCTAssertTrue(coordinator.hostSenderControlsAvailable)
        XCTAssertFalse(coordinator.delegatedControlsAvailable)
        let mailbox = ApprovalReportMailbox(station: h.relay)
        var connection = UUID()
        let collect: AstationRecoveryCoordinator.CollectMembershipCheck = { request, log in
            XCTAssertEqual(request.purpose, .hostSender)
            return try await coordinator.hostMembershipVerifier(request: request, log: log, portal: nil, current: { true },
                channels: { _, _ in ["host-a": [connection]] }, transport: { _, _ in mailbox }, waitForReport: {})
        }
        await h.relay.setVerifierConnection(1)
        let roster = try await coordinator.prepareStationVerifierRoster(current: { true })
        try await coordinator.acceptStationVerifierRoster(roster, current: { true })
        func confirmProcesses() async throws {
            let review = try await coordinator.prepareProcessReview(member: coordinator.managerID, current: { true })
            try await coordinator.acceptProcessReview(review, lines: ["truck " + verifierReportProcess()], current: { true })
        }
        try await confirmProcesses()
        let head = try await coordinator.hostSenderMembership().head()
        let revoke = try await coordinator.prepareHostSender(hostID: "host-a", operation: .revoke(interruptRunning: false),
            expected: head, current: { true })
        let before = await h.relay.appends.count
        let approvals = h.ownerRequests.count
        do {
            try await coordinator.commitHostSender(revoke, current: { true })
            XCTFail("The enrollment scope alone cannot authorize a signature")
        } catch { XCTAssertEqual(error as? AstationDelegatedControlError, .notVerified) }
        XCTAssertEqual(h.ownerRequests.count, approvals)
        h.ownerConfirmation = { _ in connection = UUID(); return true }
        do {
            try await coordinator.commitHostSender(revoke, collect: collect, current: { true })
            XCTFail("A replaced host connection must invalidate confirmation")
        } catch { XCTAssertEqual(error as? RemoteVerifierGateError, .staleConnection) }
        let afterChange = await h.relay.appends.count
        XCTAssertEqual(afterChange, before)
        XCTAssertEqual(try coordinator.pendingHostSenderReview(), revoke)
        h.ownerConfirmation = nil
        await h.relay.dropNextAppendReply()
        do {
            try await coordinator.commitHostSender(revoke, collect: collect, current: { true })
            XCTFail("Expected the lost append response")
        } catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .unavailable) }
        let afterSignature = h.ownerRequests.count
        coordinator = try manager()
        try await coordinator.commitHostSender(revoke, collect: { _, _ in
            XCTFail("Already signed"); throw RemoteRecoveryError.requiresReview
        }, reviewChange: { XCTFail("Already confirmed"); return false }, current: { true })
        XCTAssertEqual(h.ownerRequests.count, afterSignature)
        let committed = await h.relay.appends.count
        XCTAssertEqual(committed, before + 1)
        let revoked = try await coordinator.hostSenderMembership()
        XCTAssertEqual(revoked.hostSenderState(hostId: "host-a"), .revoked(seq: revoked.head().seq))
        try await confirmProcesses()
        let readmit = try await coordinator.prepareHostSender(hostID: "host-a", operation: .readmit,
            expected: revoked.head(), current: { true })
        let beforeReadmit = h.ownerRequests.count
        do {
            try await coordinator.commitHostSender(readmit, collect: collect, reviewChange: { false }, current: { true })
            XCTFail("Dismissing review must leave readmission pending")
        } catch { XCTAssertEqual(error as? RemoteRecoveryError, .confirmationRequired) }
        XCTAssertEqual(h.ownerRequests.count, beforeReadmit)
        try await coordinator.commitHostSender(readmit, collect: collect, current: { true })
        let admitted = try await coordinator.hostSenderMembership()
        XCTAssertEqual(admitted.hostSenderState(hostId: "host-a"), .authorized(generation: admitted.head().seq))
        XCTAssertEqual(h.ownerRequests.last, try readmit.signingRequest(managerID: coordinator.managerID))
    }

    func testNativeHostSenderLostReplyReconcilesAfterRestartWithoutSigningOrAppendingAgain() async throws {
        let h = RecoveryCoordinatorHarness()
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator(authorizeDelegatedControl: { _ in }, authorizeNewMembership: { _, _ in })
        try await senderHost(coordinator!, harness: h)
        let review = try await coordinator!.prepareHostSender(hostID: "host-a", operation: .revoke(interruptRunning: true), current: { true })
        await h.relay.dropNextAppendReply()
        do { try await coordinator!.commitHostSender(review, current: { true }); XCTFail("lost reply") }
        catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .unavailable) }
        XCTAssertThrowsError(try coordinator!.cancelUnsignedHostSender(review), "A signed entry cannot be discarded")
        let confirmations = h.ownerRequests.count
        let appends = await h.relay.appends.count
        coordinator = nil
        let resumed = try h.coordinator(authorizeDelegatedControl: { _ in }, authorizeNewMembership: { _, _ in XCTFail("Already signed") })
        XCTAssertEqual(try resumed.pendingHostSenderReview(), review)
        try await resumed.commitHostSender(review, current: { true })
        XCTAssertNil(try resumed.pendingHostSenderReview())
        XCTAssertEqual(h.ownerRequests.count, confirmations)
        let after = await h.relay.appends.count
        XCTAssertEqual(after, appends)
    }

    func testNativeHostSenderWriteThatCommitsThenThrowsResumesTheExactSignature() async throws {
        let h = RecoveryCoordinatorHarness()
        var checks = 0
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator(authorizeDelegatedControl: { _ in }, authorizeNewMembership: { _, _ in
            checks += 1
            if checks == 4 { h.store.failAfterWrite = true }
        })
        try await senderHost(coordinator!, harness: h)
        let review = try await coordinator!.prepareHostSender(hostID: "host-a", operation: .revoke(interruptRunning: false), current: { true })
        let count = await h.relay.appends.count
        do { try await coordinator!.commitHostSender(review, current: { true }); XCTFail("uncertain commit") }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .storageUncertain) }
        XCTAssertThrowsError(try coordinator!.pendingHostSenderReview())
        let beforeRestart = await h.relay.appends.count
        XCTAssertEqual(beforeRestart, count, "Never send after uncertain protected persistence")
        let confirmations = h.ownerRequests.count
        coordinator = nil
        let resumed = try h.coordinator(authorizeDelegatedControl: { _ in }, authorizeNewMembership: { _, _ in XCTFail("Saved signature must be reused") })
        try await resumed.commitHostSender(review, current: { true })
        XCTAssertEqual(h.ownerRequests.count, confirmations)
        let after = await h.relay.appends
        XCTAssertEqual(after.count, count + 1)
        XCTAssertEqual(try signedObjectInfo(json: XCTUnwrap(after.last).entryJson).bodyJcs, review.bodyJSON)
    }

    func testNativeHostSenderVerifierDisconnectDuringOwnerConfirmationPreventsSignature() async throws {
        let h = RecoveryCoordinatorHarness()
        var online = true
        let coordinator = try h.coordinator(authorizeDelegatedControl: { _ in }, authorizeNewMembership: { _, _ in
            guard online else { throw RemoteVerifierGateError.unconfirmedVerifiers }
        })
        try await senderHost(coordinator, harness: h)
        let review = try await coordinator.prepareHostSender(hostID: "host-a", operation: .revoke(interruptRunning: false), current: { true })
        let appends = await h.relay.appends.count
        h.ownerConfirmation = { _ in online = false; return true }
        do { try await coordinator.commitHostSender(review, current: { true }); XCTFail("Offline strict verifier") }
        catch { XCTAssertEqual(error as? RemoteVerifierGateError, .unconfirmedVerifiers) }
        let after = await h.relay.appends.count
        XCTAssertEqual(after, appends)
        XCTAssertEqual(try coordinator.pendingHostSenderReview(), review)
        try coordinator.cancelUnsignedHostSender(review)
        XCTAssertNil(try coordinator.pendingHostSenderReview())
    }

    func testNativeHostSenderDemotionDuringConfirmationNeverSignsOrReusesTheReview() async throws {
        let h = RecoveryCoordinatorHarness()
        let coordinator = try h.coordinator(authorizeDelegatedControl: { _ in }, authorizeNewMembership: { _, _ in })
        try await senderHost(coordinator, harness: h)
        let manager = try await addSecondManager(harness: h)
        let review = try await coordinator.prepareHostSender(hostID: "host-a", operation: .revoke(interruptRunning: false), current: { true })
        h.ownerConfirmation = { _ in
            try await self.append(["action": "set_roles", "device_id": "manager-a", "roles": ["view"]],
                harness: h, signer: "manager-b", identity: manager)
            return true
        }
        do { try await coordinator.commitHostSender(review, current: { true }); XCTFail("Demoted manager") }
        catch { }
        let relayLog = await h.relay.log
        let log = try XCTUnwrap(relayLog)
        XCTAssertNotEqual(log.hostSenderState(hostId: "host-a"), .revoked(seq: log.head().seq))
        XCTAssertFalse(log.entries().contains { (try? signedObjectInfo(json: $0).bodyJcs) == review.bodyJSON })
        try coordinator.cancelUnsignedHostSender(review)
    }

    func testNativeHostSenderConcurrentNoninterruptingRevokeCannotSatisfyAnInterruptingIntent() async throws {
        for interrupt in [false, true] {
            let h = RecoveryCoordinatorHarness()
            let coordinator = try h.coordinator(authorizeDelegatedControl: { _ in }, authorizeNewMembership: { _, _ in })
            try await senderHost(coordinator, harness: h)
            let manager = try await addSecondManager(harness: h)
            let review = try await coordinator.prepareHostSender(hostID: "host-a", operation: .revoke(interruptRunning: interrupt), current: { true })
            let action = try JSONSerialization.jsonObject(with: Data(hostSenderRevokeAction(hostId: "host-a", interruptRunning: false,
                signedAt: AstationRecoveryCoordinator.clock().wallMs).utf8)) as! [String: Any]
            try await append(action, harness: h, signer: "manager-b", identity: manager, authorizeNewMembership: { _ in })
            let confirmations = h.ownerRequests.count
            do {
                try await coordinator.commitHostSender(review, current: { true })
                XCTAssertFalse(interrupt, "Do not silently downgrade interrupt_running")
            } catch { XCTAssertTrue(interrupt); XCTAssertEqual(error as? RemoteRecoveryError, .requiresReview) }
            XCTAssertNil(try coordinator.pendingHostSenderReview())
            XCTAssertEqual(h.ownerRequests.count, confirmations)
            XCTAssertEqual((try checkpoint(h.store)["supersededHostSenderPublications"] as? [Data])?.count, 1)
        }
    }

    func testNativeHostSenderRowsKeepRevokedRemovedHostsAndReadmitExplainsNewWorkOnly() async throws {
        let h = RecoveryCoordinatorHarness()
        let coordinator = try h.coordinator(authorizeDelegatedControl: { _ in }, authorizeNewMembership: { _, _ in })
        try await senderHost(coordinator, harness: h)
        let revoke = try await coordinator.prepareHostSender(hostID: "host-a", operation: .revoke(interruptRunning: false), current: { true })
        XCTAssertTrue(HostSenderAccessWindowController.explanation(revoke).contains("not interrupted"))
        try await coordinator.commitHostSender(revoke, current: { true })
        try await append(["action": "remove_host", "host_id": "host-a"], harness: h)
        let log = try await coordinator.hostSenderMembership()
        XCTAssertEqual(try HostSenderAccessWindowController.senderRows(log: log), [
            HostSenderAccessWindowController.Row(hostID: "host-a", projects: [], hasMessagingKey: false, hasMessagingPeer: false, revoked: true, removed: true,
                latestRevokeSeq: try AstationRecoveryCoordinator.latestHostSenderRevocation(log: log, hostID: "host-a"))])
        let readmit = try await coordinator.prepareHostSender(hostID: "host-a", operation: .readmit, current: { true })
        let notice = HostSenderAccessWindowController.explanation(readmit)
        XCTAssertTrue(notice.contains("Only newly sent work"))
        XCTAssertTrue(notice.contains("Cancelled tasks do not return"))
        try coordinator.cancelUnsignedHostSender(readmit)
    }

    func testNativeHostSenderCASRaceRetainsTheLosingSignatureAndDoesNotReSign() async throws {
        for interrupt in [false, true] {
            let h = RecoveryCoordinatorHarness()
            let coordinator = try h.coordinator(authorizeDelegatedControl: { _ in }, authorizeNewMembership: { _, _ in })
            try await senderHost(coordinator, harness: h)
            let other = try await addSecondManager(harness: h)
            let stored = await h.relay.log
            let rival = try XCTUnwrap(stored).snapshot()
            let publisher = RemoteMembershipPublication(log: rival, persist: { _ in })
            _ = try publisher.prepare(actionJSON: hostSenderRevokeAction(hostId: "host-a", interruptRunning: false,
                signedAt: AstationRecoveryCoordinator.clock().wallMs), signer: "manager-b", signedAt: AstationRecoveryCoordinator.clock().wallMs)
            let rivalKeys = AstationMembershipKeyProvider(identity: other, keyID: "manager-b",
                publicKey: try other.remotePublicKeys().signing, authorizeNewMembership: { _ in })
            let entry = try publisher.sign(provider: rivalKeys, keyID: "manager-b")
            _ = try rival.extend(entries: [entry.entryJson], now: AstationRecoveryCoordinator.clock())
            let review = try await coordinator.prepareHostSender(hostID: "host-a", operation: .revoke(interruptRunning: interrupt), current: { true })
            await h.relay.replaceAtNextAppend(rival)
            let confirmations = h.ownerRequests.count
            do {
                try await coordinator.commitHostSender(review, current: { true })
                XCTAssertFalse(interrupt, "Conflicting revoke lost interruption intent")
            } catch {
                XCTAssertTrue(interrupt, "An equivalent concurrent revoke is already done")
                XCTAssertEqual(error as? RemoteRecoveryError, .requiresReview)
            }
            XCTAssertEqual(h.ownerRequests.count, confirmations + 1)
            XCTAssertNil(try coordinator.pendingHostSenderReview())
            let evidence = try XCTUnwrap((try checkpoint(h.store)["supersededHostSenderPublications"] as? [Data])?.first)
            // The actual signed publication is retained, not just the unsigned review.
            let archived = try PropertyListSerialization.propertyList(from: evidence, format: nil) as? [String: Any]
            XCTAssertNotNil(archived?["prepared"] as? String)
            let appends = await h.relay.appends
            XCTAssertEqual(try signedObjectInfo(json: XCTUnwrap(appends.last).entryJson).bodyJcs, review.bodyJSON)
            let final = try await coordinator.hostSenderMembership()
            XCTAssertEqual(final.head(), rival.head())
        }
    }
}

extension AstationRecoveryCoordinatorTests {
    private func revokedSender(_ coordinator: AstationRecoveryCoordinator, harness h: RecoveryCoordinatorHarness) async throws -> UInt64 {
        try await senderHost(coordinator, harness: h)
        let action = try JSONSerialization.jsonObject(with: Data(hostSenderRevokeAction(hostId: "host-a", interruptRunning: false,
            signedAt: AstationRecoveryCoordinator.clock().wallMs).utf8)) as! [String: Any]
        try await append(action, harness: h, authorizeNewMembership: { _ in })
        return try await coordinator.hostSenderMembership().head().seq
    }

    func testHostInterruptRequiresActivationAndAnEarlierRevoke() async throws {
        let h = RecoveryCoordinatorHarness(), off = try h.coordinator()
        try await senderHost(off, harness: h)
        let confirmations = h.ownerRequests.count
        do { _ = try await off.prepareHostInterrupt(hostID: "host-a", current: { true }); XCTFail("default gate bypassed") }
        catch { XCTAssertTrue(error is AstationDelegatedControlError) }
        let on = try h.coordinator(authorizeDelegatedControl: { _ in })
        do { _ = try await on.prepareHostInterrupt(hostID: "host-a", current: { true }); XCTFail("no earlier revoke") }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .requiresReview) }
        XCTAssertEqual(h.ownerRequests.count, confirmations)
        XCTAssertTrue(try on.pendingHostInterrupts().isEmpty)
        let records = await h.relay.controls()
        XCTAssertTrue(records.isEmpty)
    }

    private func stopsByRemovedManager(_ coordinator: AstationRecoveryCoordinator,
        harness h: RecoveryCoordinatorHarness, count: Int = 1) async throws -> [String] {
        _ = try await revokedSender(coordinator, harness: h)
        let other = try await addSecondManager(harness: h)
        let value = await h.relay.log
        let log = try XCTUnwrap(value)
        let provider = AstationMembershipKeyProvider(identity: other, keyID: "manager-b",
            publicKey: try other.remotePublicKeys().signing, controlRecordsAllowed: true)
        let seq = try XCTUnwrap(AstationRecoveryCoordinator.latestHostSenderRevocation(log: log, hostID: "host-a"))
        var records: [String] = []
        for offset in 0..<count {
            let body = ControlRecordBody(accountId: log.accountId(), genesisHash: log.genesisHash(), origin: nil,
                feedId: nil, principal: "host:host-a", principalKey: nil, signer: "member:manager-b",
                action: "interrupt_running", interruptRunning: nil, revokeSeq: seq,
                recordId: UUID().uuidString.lowercased(), issuedAt: AstationRecoveryCoordinator.clock().wallMs + UInt64(offset),
                integrationId: nil, by: "owner")
            let record = try buildControlRecord(provider: provider, keyId: "manager-b", body: body)
            _ = try await h.relay.publishControl(log: log, recordJSON: record)
            records.append(record)
        }
        try await append(["action": "set_roles", "device_id": "manager-b", "roles": ["control", "view"]], harness: h)
        return records
    }

    func testBackgroundControlDiscoveryRunsWithoutAWindowAndNeverSigns() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator(authorizeDelegatedControl: { _ in })
        let records = try await stopsByRemovedManager(coordinator, harness: h)
        let confirmations = h.ownerRequests.count
        let deliveries = await h.relay.controlCallCount()
        let found = expectation(description: "background review discovered")
        coordinator.resumeControlActivity(generation: UUID(), current: { true }) { _, log, activity in
            XCTAssertEqual(log.accountId(), coordinator.accountID)
            XCTAssertEqual(activity.map { $0.body.recordId }, records.compactMap { try? parseControlRecord(recordJson: $0).recordId })
            XCTAssertEqual(activity.filter(\.requiresManagerReview).count, 1)
            found.fulfill()
        }
        await fulfillment(of: [found], timeout: 5)
        coordinator.stopControlActivity()
        XCTAssertEqual(h.ownerRequests.count, confirmations)
        let attempts = await h.relay.controlCallCount()
        XCTAssertEqual(attempts, deliveries)
    }

    func testBackgroundControlDiscoveryContinuesPagesAndDeduplicatesAfterRestart() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator(authorizeDelegatedControl: { _ in })
        _ = try await stopsByRemovedManager(coordinator, harness: h, count: 65)
        let first = expectation(description: "first bounded page"), second = expectation(description: "second bounded page")
        var scans = 0
        coordinator.resumeControlActivity(generation: UUID(), current: { true }) { _, _, activity in
            scans += 1
            if scans == 1 { XCTAssertEqual(activity.count, 64); first.fulfill() }
            else { XCTAssertEqual(activity.count, 65); second.fulfill() }
        }
        await fulfillment(of: [first], timeout: 5)
        coordinator.refreshControlActivityInBackground()
        await fulfillment(of: [second], timeout: 5)
        coordinator.stopControlActivity()
        let reads = await h.relay.syncReads
        XCTAssertEqual(reads, [0, 64])
        let resumed = try h.coordinator(authorizeDelegatedControl: { _ in })
        let restarted = expectation(description: "restart retains all imported records")
        resumed.resumeControlActivity(generation: UUID(), current: { true }) { _, _, activity in
            XCTAssertEqual(activity.count, 65)
            XCTAssertEqual(Set(activity.map { $0.body.recordId }).count, 65)
            restarted.fulfill()
        }
        await fulfillment(of: [restarted], timeout: 5)
        resumed.stopControlActivity()
    }

    func testBackgroundControlDiscoveryDiscardsRetiredAccountReplies() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator(authorizeDelegatedControl: { _ in })
        _ = try await stopsByRemovedManager(coordinator, harness: h)
        await h.relay.holdNextControlSync()
        let unexpected = expectation(description: "retired account must not notify")
        unexpected.isInverted = true
        var current = true
        coordinator.resumeControlActivity(generation: UUID(), current: { current }) { _, _, _ in unexpected.fulfill() }
        for _ in 0..<1_000 {
            if await h.relay.controlSyncWaiter != nil { break }
            await Task.yield()
        }
        let waiting = await h.relay.controlSyncWaiter != nil
        XCTAssertTrue(waiting)
        current = false
        coordinator.stopControlActivity()
        await h.relay.releaseControlSync()
        await fulfillment(of: [unexpected], timeout: 0.1)
        XCTAssertTrue(try coordinator.localControlActivity().isEmpty)
    }

    func testBackgroundControlDiscoveryCannotBypassTheDefaultActivationGate() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator()
        _ = try await coordinator.setup()
        let unexpected = expectation(description: "default gate must not notify")
        unexpected.isInverted = true
        coordinator.resumeControlActivity(generation: UUID(), current: { true }) { _, _, _ in unexpected.fulfill() }
        coordinator.refreshControlActivityInBackground()
        await fulfillment(of: [unexpected], timeout: 0.1)
        let reads = await h.relay.syncReads
        XCTAssertTrue(reads.isEmpty)
        coordinator.stopControlActivity()
    }

    func testBackgroundControlDiscoveryRetiresThePriorRegistrationBeforeStartingItsReplacement() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator(authorizeDelegatedControl: { _ in })
        _ = try await stopsByRemovedManager(coordinator, harness: h)
        await h.relay.holdNextControlSync()
        let old = expectation(description: "previous registration must not notify")
        old.isInverted = true
        let new = expectation(description: "replacement registration catches up")
        coordinator.resumeControlActivity(generation: UUID(), current: { true }) { _, _, _ in old.fulfill() }
        for _ in 0..<1_000 {
            if await h.relay.controlSyncWaiter != nil { break }
            await Task.yield()
        }
        let waiting = await h.relay.controlSyncWaiter != nil
        XCTAssertTrue(waiting)
        coordinator.resumeControlActivity(generation: UUID(), current: { true }) { _, _, activity in
            XCTAssertEqual(activity.filter(\.requiresManagerReview).count, 1)
            new.fulfill()
        }
        await h.relay.releaseControlSync()
        await fulfillment(of: [old], timeout: 0.1)
        XCTAssertTrue(try coordinator.localControlActivity().isEmpty)
        coordinator.refreshControlActivityInBackground()
        await fulfillment(of: [new], timeout: 5)
        coordinator.stopControlActivity()
    }

    func testBackgroundControlDiscoveryDoesNotPublishAnEmptyScanOnFailureAndRetries() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator(authorizeDelegatedControl: { _ in })
        _ = try await stopsByRemovedManager(coordinator, harness: h)
        await h.relay.corruptControlSync()
        var repaired = false
        let failed = expectation(description: "invalid source is not an empty resolved scan")
        failed.isInverted = true
        let recovered = expectation(description: "later bounded retry recovers")
        coordinator.resumeControlActivity(generation: UUID(), current: { true }) { _, _, activity in
            if !repaired { failed.fulfill() }
            else { XCTAssertEqual(activity.filter(\.requiresManagerReview).count, 1); recovered.fulfill() }
        }
        await fulfillment(of: [failed], timeout: 0.1)
        XCTAssertTrue(try coordinator.localControlActivity().isEmpty)
        repaired = true
        await h.relay.corruptControlSync(false)
        coordinator.refreshControlActivityInBackground()
        await fulfillment(of: [recovered], timeout: 5)
        coordinator.stopControlActivity()
        let reads = await h.relay.syncReads
        XCTAssertEqual(reads, [0, 0])
    }

    func testControlDiscoveryKeepsOtherStationEvidenceSeparateAndRetainsItAfterRestart() async throws {
        let h = RecoveryCoordinatorHarness(), origin = "https://second.example"
        let second = RecoveryMemoryRelay(stationOrigin: origin)
        let coordinator = try h.coordinator(authorizeDelegatedControl: { _ in }, additionalControlStations: { _ in [origin: second] })
        let records = try await stopsByRemovedManager(coordinator, harness: h)
        let sharedLog = await h.relay.log
        await second.replaceLog(try XCTUnwrap(sharedLog))
        await second.replaceControlRecords(records)
        let confirmations = h.ownerRequests.count
        _ = try await coordinator.discoverControlActivity(previous: nil, stationOrigin: origin, current: { true })
        let activity = try await coordinator.refreshControlActivity(stationOrigin: origin, current: { true })
        XCTAssertEqual(activity.filter(\.requiresManagerReview).count, 1)
        XCTAssertTrue(try coordinator.localControlActivity().isEmpty)
        XCTAssertEqual(try coordinator.localControlActivity(stationOrigin: origin).map(\.body.recordId), activity.map(\.body.recordId))
        let restarted = try h.coordinator(authorizeDelegatedControl: { _ in })
        XCTAssertTrue(try restarted.localControlActivity().isEmpty)
        XCTAssertEqual(try restarted.localControlActivity(stationOrigin: origin).map(\.body.recordId), activity.map(\.body.recordId),
            "losing a directory source cannot erase a retained Station's evidence")
        XCTAssertEqual(h.ownerRequests.count, confirmations)
        let attempts = await second.controlCallCount()
        XCTAssertEqual(attempts, 0, "discovery must not publish or sign")
    }

    func testBackgroundControlDiscoveryRotatesPastAnUnavailablePrimary() async throws {
        let h = RecoveryCoordinatorHarness(), origin = "https://second.example"
        let second = RecoveryMemoryRelay(stationOrigin: origin)
        let coordinator = try h.coordinator(authorizeDelegatedControl: { _ in }, additionalControlStations: { _ in [origin: second] })
        let records = try await stopsByRemovedManager(coordinator, harness: h)
        let sharedLog = await h.relay.log
        await second.replaceLog(try XCTUnwrap(sharedLog))
        await second.replaceControlRecords(records)
        await h.relay.setEntriesUnavailable(true)
        let failed = expectation(description: "primary outage produces no resolved notice")
        failed.isInverted = true
        let found = expectation(description: "secondary remains observable")
        var secondaryTick = false
        coordinator.resumeControlActivity(generation: UUID(), current: { true }) { source, _, activity in
            if !secondaryTick { failed.fulfill(); return }
            XCTAssertEqual(source, origin)
            XCTAssertEqual(activity.filter(\.requiresManagerReview).count, 1)
            found.fulfill()
        }
        await fulfillment(of: [failed], timeout: 0.1)
        secondaryTick = true
        coordinator.refreshControlActivityInBackground()
        await fulfillment(of: [found], timeout: 5)
        coordinator.stopControlActivity()
        XCTAssertTrue(try coordinator.localControlActivity().isEmpty)
        XCTAssertEqual(try coordinator.localControlActivity(stationOrigin: origin).count, 1)
    }

    func testBackgroundControlDiscoveryMaintainsIndependentBoundedPagesForEveryOrigin() async throws {
        let h = RecoveryCoordinatorHarness(), origin = "https://second.example"
        let second = RecoveryMemoryRelay(stationOrigin: origin)
        let coordinator = try h.coordinator(authorizeDelegatedControl: { _ in }, additionalControlStations: { _ in [origin: second] })
        let records = try await stopsByRemovedManager(coordinator, harness: h, count: 65)
        let sharedLog = await h.relay.log
        await second.replaceLog(try XCTUnwrap(sharedLog))
        await second.replaceControlRecords(records)
        let pages = (0..<4).map { expectation(description: "rotating page \($0)") }
        var scans = 0
        coordinator.resumeControlActivity(generation: UUID(), current: { true }) { source, _, activity in
            guard scans < pages.count else { XCTFail("unbounded scan"); return }
            XCTAssertEqual(source, scans.isMultiple(of: 2) ? coordinator.relayURL : origin)
            XCTAssertEqual(activity.count, scans < 2 ? 64 : 65)
            pages[scans].fulfill(); scans += 1
        }
        for index in pages.indices {
            await fulfillment(of: [pages[index]], timeout: 5)
            if index < pages.count - 1 { coordinator.refreshControlActivityInBackground() }
        }
        coordinator.stopControlActivity()
        let firstReads = await h.relay.syncReads, secondReads = await second.syncReads
        XCTAssertEqual(firstReads, [0, 64])
        XCTAssertEqual(secondReads, [0, 64])
    }

    func testControlDiscoveryRetiresADestinationRemovedDuringItsFeedRead() async throws {
        let h = RecoveryCoordinatorHarness(), origin = "https://second.example"
        let second = RecoveryMemoryRelay(stationOrigin: origin)
        var destinations: [String: RemoteControlStationTransport] = [origin: second]
        let coordinator = try h.coordinator(authorizeDelegatedControl: { _ in }, additionalControlStations: { _ in destinations })
        let records = try await stopsByRemovedManager(coordinator, harness: h)
        let sharedLog = await h.relay.log
        await second.replaceLog(try XCTUnwrap(sharedLog))
        await second.replaceControlRecords(records)
        await second.holdNextControlSync()
        let scan = Task { try await coordinator.discoverControlActivity(previous: nil, stationOrigin: origin, current: { true }) }
        for _ in 0..<1_000 {
            if await second.controlSyncWaiter != nil { break }
            await Task.yield()
        }
        let waiting = await second.controlSyncWaiter != nil
        XCTAssertTrue(waiting)
        destinations = [:]
        await second.releaseControlSync()
        do { _ = try await scan.value; XCTFail("removed source must not import a delayed page") }
        catch { XCTAssertEqual(error as? RemoteChannelError, .staleLink) }
        XCTAssertTrue(try coordinator.localControlActivity(stationOrigin: origin).isEmpty)
        destinations = [origin: second]
        _ = try await coordinator.discoverControlActivity(previous: nil, stationOrigin: origin, current: { true })
        XCTAssertEqual(try coordinator.localControlActivity(stationOrigin: origin).count, 1)
        destinations = [:]
        do { _ = try await coordinator.refreshControlActivity(stationOrigin: origin, current: { true }); XCTFail("absent source") }
        catch { XCTAssertEqual(error as? RemoteChannelError, .staleLink) }
        XCTAssertEqual(try coordinator.localControlActivity(stationOrigin: origin).count, 1)
    }

    func testControlDiscoveryRejectsAMislabeledDestinationBeforeReadingIt() async throws {
        let h = RecoveryCoordinatorHarness(), origin = "https://second.example", wrong = RecoveryMemoryRelay()
        let coordinator = try h.coordinator(authorizeDelegatedControl: { _ in }, additionalControlStations: { _ in [origin: wrong] })
        _ = try await stopsByRemovedManager(coordinator, harness: h)
        do { _ = try await coordinator.discoverControlActivity(previous: nil, stationOrigin: origin, current: { true }); XCTFail("misdirected token source") }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .requiresReview) }
        let reads = await wrong.syncReads
        XCTAssertTrue(reads.isEmpty)
        XCTAssertTrue(try coordinator.localControlActivity(stationOrigin: origin).isEmpty)
    }

    func testControlDiscoveryCannotReuseAnotherOriginsCursorEvenWithTheSameFeedID() async throws {
        let h = RecoveryCoordinatorHarness(), origin = "https://second.example"
        let feed = await h.relay.controlFeedID
        let second = RecoveryMemoryRelay(stationOrigin: origin, controlFeedID: feed)
        let coordinator = try h.coordinator(authorizeDelegatedControl: { _ in }, additionalControlStations: { _ in [origin: second] })
        let records = try await stopsByRemovedManager(coordinator, harness: h, count: 65)
        let sharedLog = await h.relay.log
        await second.replaceLog(try XCTUnwrap(sharedLog))
        await second.replaceControlRecords([records[0]])
        let first = try await coordinator.discoverControlActivity(previous: nil, current: { true })
        XCTAssertTrue(first.more)
        XCTAssertEqual(first.after, 64)
        _ = try await coordinator.discoverControlActivity(previous: first, stationOrigin: origin, current: { true })
        let reads = await second.syncReads
        XCTAssertEqual(reads, [0])
        XCTAssertEqual(try coordinator.localControlActivity(stationOrigin: origin).count, 1)
    }

    func testControlStatusRetiresARemovedDestinationWithoutClearingItsJournal() async throws {
        let h = RecoveryCoordinatorHarness(), origin = "https://second.example"
        let second = RecoveryMemoryRelay(stationOrigin: origin)
        var destinations: [String: RemoteControlStationTransport] = [origin: second]
        let coordinator = try h.coordinator(authorizeDelegatedControl: { _ in }, additionalControlStations: { _ in destinations })
        let records = try await stopsByRemovedManager(coordinator, harness: h)
        let sharedLog = await h.relay.log
        await second.replaceLog(try XCTUnwrap(sharedLog))
        await second.replaceControlRecords(records)
        _ = try await coordinator.discoverControlActivity(previous: nil, stationOrigin: origin, current: { true })
        await second.holdNextControlStatus()
        let scan = Task { try await coordinator.refreshControlActivity(stationOrigin: origin, current: { true }) }
        for _ in 0..<1_000 {
            if await second.controlStatusWaiter != nil { break }
            await Task.yield()
        }
        let waiting = await second.controlStatusWaiter != nil
        XCTAssertTrue(waiting)
        destinations = [:]
        await second.releaseControlStatus()
        do { _ = try await scan.value; XCTFail("removed source must not resolve an alert") }
        catch { XCTAssertEqual(error as? RemoteChannelError, .staleLink) }
        let activity = try coordinator.localControlActivity(stationOrigin: origin)
        XCTAssertEqual(activity.filter(\.requiresManagerReview).count, 1)
        XCTAssertNil(activity.first?.application)
    }

    func testBackgroundDiscoveryUsesProtectedRetainedOriginsWithoutACompleteDirectoryOrPrimaryAccess() async throws {
        let h = RecoveryCoordinatorHarness(), origin = "https://second.example"
        let second = RecoveryMemoryRelay(stationOrigin: origin)
        let first = try h.coordinator(authorizeDelegatedControl: { _ in }, additionalControlStations: { _ in [origin: second] })
        let records = try await stopsByRemovedManager(first, harness: h)
        let sharedLog = await h.relay.log
        await second.replaceLog(try XCTUnwrap(sharedLog))
        await second.replaceControlRecords(records)
        _ = try await first.discoverControlActivity(previous: nil, stationOrigin: origin, current: { true })
        first.stopControlActivity()
        await h.relay.setEntriesUnavailable(true)
        var requests: [String] = []
        let resumed = try h.coordinator(authorizeDelegatedControl: { _ in }, retainedControlTransport: { requested in
            requests.append(requested)
            XCTAssertEqual(requested, origin)
            return second
        })
        // An arbitrary URL cannot cause token acquisition or a network request.
        do {
            _ = try await resumed.discoverControlActivity(previous: nil, stationOrigin: "https://unreviewed.example", current: { true })
            XCTFail("unretained destination")
        } catch { XCTAssertEqual(error as? RemoteChannelError, .staleLink) }
        XCTAssertTrue(requests.isEmpty)
        let unavailable = expectation(description: "unavailable primary produces no notice")
        unavailable.isInverted = true
        let found = expectation(description: "retained secondary is polled after restart")
        var secondaryTick = false
        resumed.resumeControlActivity(generation: UUID(), current: { true }) { source, _, activity in
            guard secondaryTick else { unavailable.fulfill(); return }
            XCTAssertEqual(source, origin)
            XCTAssertEqual(activity.filter(\.requiresManagerReview).count, 1)
            found.fulfill()
        }
        await fulfillment(of: [unavailable], timeout: 0.1)
        secondaryTick = true
        resumed.refreshControlActivityInBackground()
        await fulfillment(of: [found], timeout: 5)
        resumed.stopControlActivity()
        XCTAssertFalse(requests.isEmpty)
        XCTAssertEqual(try resumed.localControlActivity(stationOrigin: origin).count, 1)
    }

    func testFreshManagerReviewDiscoversAnotherManagersStopAndRetriesExactCopyAfterRestart() async throws {
        let h = RecoveryCoordinatorHarness()
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator(authorizeDelegatedControl: { _ in })
        let originals = try await stopsByRemovedManager(coordinator!, harness: h)
        let original = try XCTUnwrap(originals.first)
        let body = try parseControlRecord(recordJson: original)
        let confirmations = h.ownerRequests.count
        let page = try await coordinator!.discoverControlActivity(previous: nil, current: { true })
        XCTAssertFalse(page.more)
        XCTAssertEqual(page.after, 1)
        let alert = try XCTUnwrap(coordinator!.localControlActivity().first)
        XCTAssertEqual(alert.body, body)
        XCTAssertTrue(alert.managerReviewRequired)
        let review = try await coordinator!.prepareControlResign(recordID: body.recordId, current: { true })
        XCTAssertEqual(h.ownerRequests.count, confirmations)
        XCTAssertEqual(review.body.signer, "member:manager-a")
        XCTAssertEqual(review.body.revokeSeq, body.revokeSeq)
        XCTAssertNotEqual(review.body.recordId, body.recordId)
        XCTAssertTrue(ControlActivityWindowController.explanation(review, station: coordinator!.relayURL).contains(body.recordId))
        h.approve = false
        do { _ = try await coordinator!.commitControlResign(review, current: { true }); XCTFail("owner denial ignored") }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .confirmationRequired) }
        h.approve = true
        await h.relay.dropControlReply()
        let pending = try await coordinator!.commitControlResign(review, current: { true })
        XCTAssertFalse(pending.stationStored)
        XCTAssertNil(pending.portalMirror)
        XCTAssertEqual(h.ownerRequests.count, confirmations + 2)
        XCTAssertEqual(h.ownerRequests.last, review.request)
        let sent = await h.relay.controls()
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent.first, original)
        XCTAssertEqual(sent.last, pending.recordJSON)
        coordinator = nil
        let resumed = try h.coordinator(authorizeDelegatedControl: { _ in })
        let saved = try await resumed.prepareControlResign(recordID: body.recordId, current: { true })
        XCTAssertEqual(saved.body, review.body)
        XCTAssertEqual(saved.request, review.request)
        XCTAssertTrue(saved.signed)
        h.approve = false
        let delivered = try await resumed.commitControlResign(saved, current: { true })
        XCTAssertTrue(delivered.stationStored)
        XCTAssertEqual(delivered.recordJSON, pending.recordJSON)
        XCTAssertEqual(h.ownerRequests.count, confirmations + 2, "delivery retry cannot reuse or request an approval")
        let pendingActivity = try await resumed.refreshControlActivity(current: { true })
        XCTAssertEqual(RemoteControlReminders.reviewIDs(pendingActivity), [body.recordId])
        await h.relay.setControlApplication(.effectsReported)
        let appliedActivity = try await resumed.refreshControlActivity(current: { true })
        XCTAssertTrue(RemoteControlReminders.reviewIDs(appliedActivity).isEmpty)
        XCTAssertEqual(h.ownerRequests.count, confirmations + 2)
        let final = await h.relay.controls()
        XCTAssertEqual(final, sent)
    }

    func testFreshManagerReviewRejectsRetiredContextChangedHeadAndDefaultOffGateBeforeConfirmation() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator(authorizeDelegatedControl: { _ in })
        let records = try await stopsByRemovedManager(coordinator, harness: h)
        let id = try parseControlRecord(recordJson: XCTUnwrap(records.first)).recordId
        _ = try await coordinator.discoverControlActivity(previous: nil, current: { true })
        let review = try await coordinator.prepareControlResign(recordID: id, current: { true })
        let confirmations = h.ownerRequests.count
        do { _ = try await coordinator.commitControlResign(review, current: { false }); XCTFail("retired account used") } catch {}
        try await append(["action": "set_roles", "device_id": "manager-b", "roles": ["view"]], harness: h)
        do { _ = try await coordinator.commitControlResign(review, current: { true }); XCTFail("membership movement ignored") }
        catch { XCTAssertEqual(error as? RemoteControlPublicationError, .requiresReview) }
        XCTAssertEqual(h.ownerRequests.count, confirmations, "reject a changed review before asking the owner")
        try coordinator.cancelUnsignedControlResign(recordID: id)
        XCTAssertNil(try coordinator.localControlActivity().first?.replacementRecordID)
        let disabled = try h.coordinator()
        for action in [0, 1] {
            do {
                if action == 0 { _ = try await disabled.discoverControlActivity(previous: nil, current: { true }) }
                else { _ = try await disabled.prepareControlResign(recordID: id, current: { true }) }
                XCTFail("activation gate bypassed")
            } catch { XCTAssertTrue(error is AstationDelegatedControlError) }
        }
        let sent = await h.relay.controls()
        XCTAssertEqual(sent, records)
    }

    func testControlDiscoveryUses64RecordPagesAndRestartsAfterMembershipMovement() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator(authorizeDelegatedControl: { _ in })
        _ = try await stopsByRemovedManager(coordinator, harness: h, count: 65)
        let confirmations = h.ownerRequests.count
        let first = try await coordinator.discoverControlActivity(previous: nil, current: { true })
        XCTAssertEqual(first.after, 64)
        XCTAssertTrue(first.more)
        XCTAssertEqual(try coordinator.localControlActivity().count, 64)
        let last = try await coordinator.discoverControlActivity(previous: first, current: { true })
        XCTAssertEqual(last.after, 65)
        XCTAssertFalse(last.more)
        XCTAssertEqual(try coordinator.localControlActivity().count, 65)
        let reads = await h.relay.syncReads
        XCTAssertEqual(reads, [0, 64])
        try await append(["action": "set_roles", "device_id": "manager-b", "roles": ["view"]], harness: h)
        let restarted = try await coordinator.discoverControlActivity(previous: first, current: { true })
        XCTAssertEqual(restarted.after, 64)
        let restartedReads = await h.relay.syncReads
        XCTAssertEqual(restartedReads, [0, 64, 0])
        XCTAssertEqual(try coordinator.localControlActivity().count, 65)
        XCTAssertEqual(h.ownerRequests.count, confirmations, "discovery never asks for a signature")
    }

    func testControlDiscoveryRejectsUncorrelatedAndRetiredRepliesBeforeImportingEvidence() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator(authorizeDelegatedControl: { _ in })
        _ = try await stopsByRemovedManager(coordinator, harness: h)
        let confirmations = h.ownerRequests.count
        await h.relay.holdNextControlSync()
        var current = true
        let delayed = Task { try await coordinator.discoverControlActivity(previous: nil, current: { current }) }
        for _ in 0..<100 {
            if await h.relay.controlSyncWaiter != nil { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let waiting = await h.relay.controlSyncWaiter != nil
        XCTAssertTrue(waiting)
        current = false
        await h.relay.releaseControlSync()
        do { _ = try await delayed.value; XCTFail("retired feed response accepted") } catch {}
        XCTAssertTrue(try coordinator.localControlActivity().isEmpty)
        await h.relay.corruptControlSync()
        do { _ = try await coordinator.discoverControlActivity(previous: nil, current: { true }); XCTFail("uncorrelated reply accepted") }
        catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .invalidResponse) }
        XCTAssertTrue(try coordinator.localControlActivity().isEmpty)
        XCTAssertEqual(h.ownerRequests.count, confirmations)
    }

    func testControlDiscoverySkipsForgedStopsWithoutLosingTheNextValidRecord() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator(authorizeDelegatedControl: { _ in })
        let records = try await stopsByRemovedManager(coordinator, harness: h)
        var forged = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(XCTUnwrap(records.first).utf8)) as? [String: Any])
        forged["sig"] = recoveryTestBase64(Data(repeating: 0, count: 64))
        let invalid = try recoveryTestJSON(forged)
        await h.relay.replaceControlRecords([invalid] + records)
        let confirmations = h.ownerRequests.count
        let page = try await coordinator.discoverControlActivity(previous: nil, current: { true })
        XCTAssertEqual(page.after, 2)
        XCTAssertFalse(page.more)
        let rows = try coordinator.localControlActivity()
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.body.recordId, try parseControlRecord(recordJson: XCTUnwrap(records.first)).recordId)
        XCTAssertTrue(rows.first?.managerReviewRequired == true)
        XCTAssertEqual(h.ownerRequests.count, confirmations)
    }

    func testControlDiscoveryRejectsMembershipMovementDuringAFeedRead() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator(authorizeDelegatedControl: { _ in })
        _ = try await stopsByRemovedManager(coordinator, harness: h)
        await h.relay.holdNextControlSync()
        let delayed = Task { try await coordinator.discoverControlActivity(previous: nil, current: { true }) }
        for _ in 0..<100 {
            if await h.relay.controlSyncWaiter != nil { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let waiting = await h.relay.controlSyncWaiter != nil
        XCTAssertTrue(waiting)
        try await append(["action": "set_roles", "device_id": "manager-b", "roles": ["view"]], harness: h)
        await h.relay.releaseControlSync()
        do { _ = try await delayed.value; XCTFail("changed device list accepted") }
        catch { XCTAssertEqual(error as? RemoteChannelError, .staleLink) }
        XCTAssertTrue(try coordinator.localControlActivity().isEmpty)
    }

    func testControlActivityShowsStoredHostStopAndRejectsARetiredStatusReply() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator(authorizeDelegatedControl: { _ in })
        _ = try await revokedSender(coordinator, harness: h)
        let review = try await coordinator.prepareHostInterrupt(hostID: "host-a", current: { true })
        _ = try await coordinator.commitHostInterrupt(review, current: { true })
        let confirmations = h.ownerRequests.count
        let rows = try await coordinator.refreshControlActivity(current: { true })
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.body.recordId, review.recordID)
        XCTAssertEqual(rows.first?.application, .awaitingApplication)
        XCTAssertTrue(ControlActivityWindowController.description(rows[0]).contains(review.recordID))
        XCTAssertEqual(h.ownerRequests.count, confirmations, "read-only status must never request a signature")
        await h.relay.holdNextControlStatus()
        var current = true
        let delayed = Task { try await coordinator.refreshControlActivity(current: { current }) }
        for _ in 0..<100 {
            if await h.relay.controlStatusWaiter != nil { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let waiting = await h.relay.controlStatusWaiter != nil
        XCTAssertTrue(waiting)
        current = false
        await h.relay.releaseControlStatus()
        do { _ = try await delayed.value; XCTFail("retired context accepted a Station status") }
        catch { XCTAssertEqual(error as? RemoteChannelError, .staleLink) }
        XCTAssertNil(try coordinator.localControlActivity().first?.application)
        XCTAssertEqual(h.ownerRequests.count, confirmations)
    }

    func testControlActivityChecksOnlySignedDestinationsAndRetiresDelayedPeerReports() async throws {
        let h = RecoveryCoordinatorHarness(), origin = "https://second.example", unrelated = "https://other.example"
        let second = RecoveryMemoryRelay(stationOrigin: origin), other = RecoveryMemoryRelay(stationOrigin: unrelated)
        var destinations: [String: RemoteControlStationTransport] = [origin: second]
        let coordinator = try h.coordinator(authorizeDelegatedControl: { _ in }, additionalControlStations: { _ in destinations })
        _ = try await revokedSender(coordinator, harness: h)
        await second.replaceLog(try await coordinator.hostSenderMembership())
        let review = try await coordinator.prepareHostInterrupt(hostID: "host-a", current: { true })
        _ = try await coordinator.commitHostInterrupt(review, current: { true })
        let confirmations = h.ownerRequests.count
        destinations[unrelated] = other
        await h.relay.setControlApplication(.effectsReported)
        for state: RemoteControlApplicationState? in [.awaitingApplication, .unknown, nil, .effectsReported] {
            await second.setControlApplication(state)
            let rows = try await coordinator.refreshControlActivity(current: { true })
            let row = try XCTUnwrap(rows.first)
            XCTAssertEqual(row.additionalApplications[origin], state)
            XCTAssertEqual(row.allHostsApplied, state == .effectsReported)
        }
        await second.holdNextControlStatus()
        let delayed = Task { try await coordinator.refreshControlActivity(current: { true }) }
        for _ in 0..<100 {
            if await second.controlStatusWaiter != nil { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let waiting = await second.controlStatusWaiter != nil
        XCTAssertTrue(waiting)
        destinations.removeValue(forKey: origin)
        await second.releaseControlStatus()
        let retired = try await delayed.value
        XCTAssertEqual(retired.first?.allHostsApplied, false)
        XCTAssertEqual(retired.first?.additionalApplications, [:])
        let peerReads = await second.statusReads, unrelatedReads = await other.statusReads
        XCTAssertEqual(peerReads, Array(repeating: [review.recordID], count: 5))
        XCTAssertTrue(unrelatedReads.isEmpty)
        XCTAssertEqual(h.ownerRequests.count, confirmations)
    }

    func testControlActivityBatchesSavedRecordsAndStillRequiresTheActivationGate() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator(authorizeDelegatedControl: { _ in })
        _ = try await revokedSender(coordinator, harness: h)
        for _ in 0..<65 {
            let review = try await coordinator.prepareHostInterrupt(hostID: "host-a", current: { true })
            _ = try await coordinator.commitHostInterrupt(review, current: { true })
        }
        let confirmations = h.ownerRequests.count
        let rows = try await coordinator.refreshControlActivity(current: { true })
        let reads = await h.relay.statusReads
        XCTAssertEqual(reads.map(\.count), [64, 1])
        XCTAssertEqual(rows.count, 65)
        XCTAssertEqual(Set(reads.flatMap { $0 }), Set(rows.map { $0.body.recordId }))
        XCTAssertEqual(h.ownerRequests.count, confirmations)
        let disabled = try h.coordinator()
        _ = try await disabled.hostSenderMembership()
        XCTAssertEqual(try disabled.localControlActivity().count, 65)
        do { _ = try await disabled.refreshControlActivity(current: { true }); XCTFail("queried through a disabled gate") }
        catch { XCTAssertTrue(error is AstationDelegatedControlError) }
    }

    func testControlActivityDiscardsReportsWhenMembershipChangesDuringTheRead() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator(authorizeDelegatedControl: { _ in })
        _ = try await revokedSender(coordinator, harness: h)
        let review = try await coordinator.prepareHostInterrupt(hostID: "host-a", current: { true })
        _ = try await coordinator.commitHostInterrupt(review, current: { true })
        await h.relay.holdNextControlStatus()
        let delayed = Task { try await coordinator.refreshControlActivity(current: { true }) }
        for _ in 0..<100 {
            if await h.relay.controlStatusWaiter != nil { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let waiting = await h.relay.controlStatusWaiter != nil
        XCTAssertTrue(waiting)
        _ = try await addSecondManager(harness: h)
        await h.relay.releaseControlStatus()
        do { _ = try await delayed.value; XCTFail("accepted status across a membership change") }
        catch { XCTAssertEqual(error as? RemoteChannelError, .staleLink) }
        XCTAssertNil(try coordinator.localControlActivity().first?.application)
    }

    func testHostInterruptBindsHistoricalRevokeAfterReadmitAndHostRemoval() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator(authorizeDelegatedControl: { _ in })
        let seq = try await revokedSender(coordinator, harness: h)
        let readmit = try JSONSerialization.jsonObject(with: Data(hostSenderReadmitAction(hostId: "host-a",
            signedAt: AstationRecoveryCoordinator.clock().wallMs).utf8)) as! [String: Any]
        try await append(readmit, harness: h, authorizeNewMembership: { _ in })
        try await append(["action": "remove_host", "host_id": "host-a"], harness: h)
        let review = try await coordinator.prepareHostInterrupt(hostID: "host-a", current: { true })
        XCTAssertEqual(review.body.revokeSeq, seq)
        XCTAssertEqual(review.body.principal, "host:host-a")
        XCTAssertNil(review.body.origin); XCTAssertNil(review.body.feedId); XCTAssertNil(review.body.principalKey)
        XCTAssertNil(review.body.interruptRunning); XCTAssertNil(review.body.integrationId)
        XCTAssertEqual(review.request.purpose, .controlRecord)
        XCTAssertTrue(review.request.freshConfirmation)
        XCTAssertTrue(HostSenderAccessWindowController.interruptExplanation(review).contains("before revoke #\(seq)"))
        XCTAssertTrue(HostSenderAccessWindowController.interruptExplanation(review).contains("other Stations"))
        let confirmations = h.ownerRequests.count
        let delivery = try await coordinator.commitHostInterrupt(review, current: { true })
        XCTAssertEqual(h.ownerRequests.count, confirmations + 1)
        XCTAssertEqual(h.ownerRequests.last, review.request)
        XCTAssertTrue(delivery.stationStored)
        XCTAssertNil(delivery.portalMirror)
        XCTAssertEqual(try parseControlRecord(recordJson: delivery.recordJSON), review.body)
        XCTAssertTrue(try coordinator.pendingHostInterrupts().isEmpty)
    }

    func testDurableHostStopIsAvailableForNativeCarriageAfterStationStorageAndRestart() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator(authorizeDelegatedControl: { _ in })
        _ = try await revokedSender(coordinator, harness: h)
        var committed: [[String]] = []
        coordinator.onControlCommit = {
            do {
                let log = try coordinator.channelMembership(hostID: "host-a")
                committed.append(try coordinator.signedHostControls(for: log))
            } catch { XCTFail("Commit callback must run after the account operation: \(error)") }
        }
        defer { coordinator.onControlCommit = nil }
        let review = try await coordinator.prepareHostInterrupt(hostID: "host-a", current: { true })
        let delivery = try await coordinator.commitHostInterrupt(review, current: { true })
        XCTAssertTrue(delivery.stationStored)
        XCTAssertEqual(committed.last, [delivery.recordJSON])
        let log = try coordinator.channelMembership(hostID: "host-a")
        XCTAssertEqual(try coordinator.signedHostControls(for: log), [delivery.recordJSON])
        let restored = try h.coordinator(authorizeDelegatedControl: { _ in })
        XCTAssertEqual(try restored.signedHostControls(for: log), [delivery.recordJSON])
        let disabled = try h.coordinator()
        XCTAssertEqual(try disabled.signedHostControls(for: log), [])
        _ = try await addSecondManager(harness: h)
        _ = try await restored.hostSenderMembership()
        XCTAssertThrowsError(try restored.signedHostControls(for: log), "An old channel head cannot reuse the source")
    }

    func testNativeControlSourceRetainsButDoesNotCarryARemovedManagersSignature() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator(authorizeDelegatedControl: { _ in })
        _ = try await revokedSender(coordinator, harness: h)
        let manager = try await addSecondManager(harness: h)
        let review = try await coordinator.prepareHostInterrupt(hostID: "host-a", current: { true })
        let delivery = try await coordinator.commitHostInterrupt(review, current: { true })
        try await append(["action": "set_roles", "device_id": "manager-a", "roles": ["control", "view"]],
            harness: h, signer: "manager-b", identity: manager)
        let currentLog = await h.relay.log
        let head = try XCTUnwrap(currentLog).head()
        try await coordinator.refreshChannelMembership(hostID: "host-a", requiredHead: head)
        let log = try coordinator.channelMembership(hostID: "host-a")
        XCTAssertEqual(try coordinator.signedHostControls(for: log), [])
        let activity = try XCTUnwrap(coordinator.localControlActivity().first { $0.body.recordId == delivery.recordID })
        XCTAssertTrue(activity.managerReviewRequired)
        XCTAssertTrue(activity.signed)
    }

    func testHostFanoutLostReplyRetriesOnlyPendingStationWithOneOwnerConfirmation() async throws {
        let h = RecoveryCoordinatorHarness(), second = RecoveryMemoryRelay(stationOrigin: "https://second.example"), origin = "https://second.example"
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator(authorizeDelegatedControl: { _ in },
            additionalControlStations: { _ in [origin: second] })
        _ = try await revokedSender(coordinator!, harness: h)
        await second.replaceLog(try await coordinator!.hostSenderMembership())
        let review = try await coordinator!.prepareHostInterrupt(hostID: "host-a", current: { true })
        XCTAssertEqual(review.additionalStationOrigins, [origin])
        XCTAssertTrue(HostSenderAccessWindowController.interruptExplanation(review).contains(origin))
        let confirmations = h.ownerRequests.count
        await second.dropControlReply()
        let partial = try await coordinator!.commitHostInterrupt(review, current: { true })
        XCTAssertTrue(partial.stationStored)
        XCTAssertEqual(partial.additionalStations, [origin: false])
        XCTAssertFalse(partial.allStationsStored)
        XCTAssertEqual(try coordinator!.pendingHostInterrupts(), [review])
        XCTAssertTrue(ControlActivityWindowController.description(try XCTUnwrap(coordinator!.localControlActivity().first)).contains(origin + ": Delivery pending"))
        coordinator = nil
        coordinator = try h.coordinator(authorizeDelegatedControl: { _ in }, additionalControlStations: { _ in [origin: second] })
        XCTAssertEqual(try coordinator!.pendingHostInterrupts(), [review])
        let delivered = try await coordinator!.commitHostInterrupt(review, current: { true })
        XCTAssertTrue(delivered.allStationsStored)
        XCTAssertEqual(delivered.recordJSON, partial.recordJSON)
        XCTAssertEqual(h.ownerRequests.count, confirmations + 1)
        XCTAssertTrue(try coordinator!.pendingHostInterrupts().isEmpty)
        let firstRecords = await h.relay.controls(), secondRecords = await second.controls()
        XCTAssertEqual(firstRecords, [partial.recordJSON])
        XCTAssertEqual(secondRecords, firstRecords, "a lost reply must not append another record")
        let firstCalls = await h.relay.controlCallCount(), secondCalls = await second.controlCallCount()
        XCTAssertEqual(firstCalls, 1, "a receipt at the primary must prevent another HTTP publication")
        XCTAssertEqual(secondCalls, 2, "only the missing receipt is retried")
    }

    func testPortalDirectoryInterruptRequiresASelectionAndRetainsOnlySignedDestinations() async throws {
        struct Directory: AccountOIDCHTTP {
            let data: Data
            func send(_ request: URLRequest) async throws -> (Data, Int) {
                XCTAssertEqual(request.url?.absoluteString, "https://portal.example/api/v1/stations?limit=100")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-only-token")
                return (data, 200)
            }
        }
        let h = RecoveryCoordinatorHarness(), origin = "https://second.example", other = "https://third.example"
        let second = RecoveryMemoryRelay(stationOrigin: origin)
        var requests: [String] = []
        func restart() throws -> AstationRecoveryCoordinator {
            try h.coordinator(authorizeDelegatedControl: { _ in }, retainedControlTransport: { requested in
                requests.append(requested)
                guard requested == origin else { throw RemoteChannelError.staleLink }
                return second
            })
        }
        func directory(_ rows: [(String, Bool)], stale: Bool = false, complete: Bool = true) throws -> PortalIntegrationHTTP {
            let date = "2026-11-21T14:30:12.044Z"
            let stations: [[String: Any]] = rows.enumerated().map { index, row in
                ["id": "station-\(index)", "origin": row.0, "name": NSNull(), "builtIn": false, "access": "members",
                 "role": "owner", "status": row.1 ? "active" : "removed", "removedAt": row.1 ? NSNull() as Any : date,
                 "membership": NSNull(), "membershipEndedAt": NSNull(), "integrationsEnabled": row.1, "createdAt": date]
            }
            return try portal(Directory(data: JSONSerialization.data(withJSONObject:
                ["stations": stations, "nextCursor": NSNull(), "stale": stale, "complete": complete])))
        }

        var coordinator = try restart()
        _ = try await revokedSender(coordinator, harness: h)
        await second.replaceLog(try await coordinator.hostSenderMembership())
        let fresh = try directory([(origin, true), (other, true), ("https://removed.example", false)])
        do {
            _ = try await coordinator.prepareHostInterrupt(hostID: "host-a", directory: fresh.stationDirectory,
                chooseStations: { _ in ["https://removed.example"] }, current: { true })
            XCTFail("an unavailable destination was accepted")
        } catch { XCTAssertEqual(error as? RemoteRecoveryError, .requiresReview) }
        var current = true
        do {
            _ = try await coordinator.prepareHostInterrupt(hostID: "host-a", directory: {
                let snapshot = try await fresh.stationDirectory()
                current = false
                return snapshot
            }, chooseStations: { _ in XCTFail("account changed during discovery"); return [] }, current: { current })
            XCTFail("stale account prepared a review")
        } catch { XCTAssertEqual(error as? RemoteChannelError, .staleLink) }
        XCTAssertTrue(try coordinator.pendingHostInterrupts().isEmpty)
        let review = try await coordinator.prepareHostInterrupt(hostID: "host-a", directory: fresh.stationDirectory,
            chooseStations: { choice in
                XCTAssertTrue(choice.directoryComplete)
                XCTAssertEqual(choice.candidates, [origin, other])
                XCTAssertTrue(choice.previous.isEmpty)
                XCTAssertEqual(choice.unavailable, ["https://removed.example"])
                return [origin]
            }, current: { true })
        func uncheckedOrigins(_ manager: AstationRecoveryCoordinator) async throws -> [String] {
            let result = try await manager.checkMemberProcesses(current: { true }, transport: { _, _ in
                XCTFail("requested a bearer before server review")
                throw AccountLoginError.changed
            }, progress: { _, _, _ in })
            XCTAssertTrue(result.stations.allSatisfy { $0.serverCount == nil })
            XCTAssertNil(result.hostCount)
            return result.stations.map(\.origin)
        }
        let draftOrigins = try await uncheckedOrigins(coordinator)
        XCTAssertEqual(draftOrigins, [coordinator.relayURL])
        XCTAssertTrue(requests.isEmpty, "discovery and draft preparation must never contact the listed Stations")
        XCTAssertEqual(review.additionalStationOrigins, [origin])
        do {
            _ = try await coordinator.discoverControlActivity(previous: nil, stationOrigin: origin, current: { true })
            XCTFail("an unsigned draft enrolled a Station in background monitoring")
        } catch RemoteChannelError.staleLink {}
        XCTAssertTrue(requests.isEmpty)
        await second.dropControlReply()
        let first = try await coordinator.commitHostInterrupt(review, current: { true })
        XCTAssertEqual(first.additionalStations, [origin: false])
        let confirmations = h.ownerRequests.count
        coordinator = try restart()
        let pending = try XCTUnwrap(coordinator.pendingHostInterrupts().first)
        let signedOrigins = try await uncheckedOrigins(coordinator)
        XCTAssertEqual(signedOrigins, [coordinator.relayURL, origin].sorted())
        let approval = try await service(coordinator, operations: ["launch", "view"])
        let check = coordinator.serviceAdditionalStationVerifier(for: approval, current: { true }) { _, _ in
            XCTFail("queried a Station before its replica roster was reviewed")
            return second
        }
        do {
            _ = try await check(try await coordinator.serviceMembership())
            XCTFail("service enrollment omitted the signed destination")
        } catch RemoteVerifierGateError.invalidRoster {}
        do {
            _ = try await coordinator.discoverControlActivity(previous: nil, stationOrigin: other, current: { true })
            XCTFail("a directory-only Station was contacted")
        } catch RemoteChannelError.staleLink {}
        let primaryScan = expectation(description: "selected Station checked first")
        let peerScan = expectation(description: "signed destination checked on its own turn")
        coordinator.resumeControlActivity(generation: UUID(), current: { true }) { source, _, _ in
            switch source {
            case coordinator.relayURL: primaryScan.fulfill()
            case origin: peerScan.fulfill()
            default: XCTFail("unexpected monitoring origin")
            }
        }
        await fulfillment(of: [primaryScan], timeout: 5)
        coordinator.refreshControlActivityInBackground()
        await fulfillment(of: [peerScan], timeout: 5)
        coordinator.stopControlActivity()
        let retry = try await coordinator.commitHostInterrupt(pending, current: { true })
        XCTAssertEqual(retry.recordJSON, first.recordJSON)
        XCTAssertEqual(retry.additionalStations, [origin: true])
        XCTAssertEqual(Set(requests), [origin])
        XCTAssertEqual(h.ownerRequests.count, confirmations)

        let omitted = try directory([])
        let removed = try directory([(origin, false)])
        let stale = try directory([(other, true)], stale: true, complete: false)
        let incomplete = try directory([(other, true)], complete: false)
        let outages: [(() async throws -> PortalStationDirectorySnapshot, Bool)] = [
            (omitted.stationDirectory, true), (removed.stationDirectory, true), (stale.stationDirectory, false),
            (incomplete.stationDirectory, false), ({ throw AccountLoginError.unavailable }, false)]
        for (read, complete) in outages {
            let next = try await coordinator.prepareHostInterrupt(hostID: "host-a", directory: read,
                chooseStations: { choice in
                    XCTAssertEqual(choice.directoryComplete, complete)
                    XCTAssertEqual(choice.candidates, [origin])
                    XCTAssertEqual(choice.previous, [origin])
                    return []
                }, current: { true })
            XCTAssertTrue(next.additionalStationOrigins.isEmpty)
            try coordinator.cancelUnsignedHostInterrupt(next)
        }
    }

    func testHostFanoutRejectsAMislabeledTransportBeforeConfirmation() async throws {
        let h = RecoveryCoordinatorHarness(), wrongStation = RecoveryMemoryRelay()
        let coordinator = try h.coordinator(authorizeDelegatedControl: { _ in },
            additionalControlStations: { _ in ["https://second.example": wrongStation] })
        _ = try await revokedSender(coordinator, harness: h)
        let confirmations = h.ownerRequests.count
        do { _ = try await coordinator.prepareHostInterrupt(hostID: "host-a", current: { true }); XCTFail("misdirected transport") }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .requiresReview) }
        XCTAssertTrue(try coordinator.pendingHostInterrupts().isEmpty)
        XCTAssertEqual(h.ownerRequests.count, confirmations)
    }

    func testHostFanoutPrimaryOutageDoesNotPreventAnotherStationStoringTheStop() async throws {
        let h = RecoveryCoordinatorHarness(), second = RecoveryMemoryRelay(stationOrigin: "https://second.example"), origin = "https://second.example"
        let coordinator = try h.coordinator(authorizeDelegatedControl: { _ in }, additionalControlStations: { _ in [origin: second] })
        _ = try await revokedSender(coordinator, harness: h)
        await second.replaceLog(try await coordinator.hostSenderMembership())
        let review = try await coordinator.prepareHostInterrupt(hostID: "host-a", current: { true })
        // Signing refreshes authority, then the primary goes away on the first publish.
        await h.relay.dropControlReply(disableEntries: true)
        var result = try await coordinator.commitHostInterrupt(review, current: { true })
        XCTAssertFalse(result.stationStored)
        XCTAssertEqual(result.additionalStations, [origin: true])
        result = try await coordinator.commitHostInterrupt(review, current: { true })
        XCTAssertFalse(result.allStationsStored)
        XCTAssertEqual(result.additionalStations, [origin: true])
        await h.relay.setEntriesUnavailable(false)
        result = try await coordinator.commitHostInterrupt(review, current: { true })
        XCTAssertTrue(result.allStationsStored)
    }

    func testHostFanoutMissingRosterRetainsTargetsAndCannotRedirectASavedReview() async throws {
        let h = RecoveryCoordinatorHarness(), second = RecoveryMemoryRelay(stationOrigin: "https://second.example")
        let third = RecoveryMemoryRelay(stationOrigin: "https://unreviewed.example")
        let origin = "https://second.example", other = "https://unreviewed.example"
        var targets: [String: RemoteControlStationTransport] = [origin: second]
        let coordinator = try h.coordinator(authorizeDelegatedControl: { _ in }, additionalControlStations: { _ in targets })
        _ = try await revokedSender(coordinator, harness: h)
        await second.replaceLog(try await coordinator.hostSenderMembership())
        let review = try await coordinator.prepareHostInterrupt(hostID: "host-a", current: { true })
        var altered = review
        altered.additionalStationOrigins = [other]
        let confirmations = h.ownerRequests.count
        do { _ = try await coordinator.commitHostInterrupt(altered, current: { true }); XCTFail("changed review") }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .requiresReview) }
        XCTAssertEqual(h.ownerRequests.count, confirmations)
        targets = [other: third]
        let partial = try await coordinator.commitHostInterrupt(review, current: { true })
        XCTAssertTrue(partial.stationStored)
        XCTAssertEqual(partial.additionalStations, [origin: false], "an absent target remains pending")
        let unreviewedRecords = await third.controls()
        XCTAssertTrue(unreviewedRecords.isEmpty)
        targets = [origin: second]
        let delivered = try await coordinator.commitHostInterrupt(review, current: { true })
        XCTAssertTrue(delivered.allStationsStored)
        XCTAssertEqual(h.ownerRequests.count, confirmations + 1)
    }

    func testHostFanoutRechecksManagerAuthorityAtEachStation() async throws {
        let h = RecoveryCoordinatorHarness(), second = RecoveryMemoryRelay(stationOrigin: "https://second.example"), origin = "https://second.example"
        let coordinator = try h.coordinator(authorizeDelegatedControl: { _ in }, additionalControlStations: { _ in [origin: second] })
        _ = try await revokedSender(coordinator, harness: h)
        let log = try await coordinator.hostSenderMembership()
        let other = try await addSecondManager(harness: h)
        let currentLog = await h.relay.log
        let fresh = try XCTUnwrap(currentLog)
        await second.replaceLog(fresh)
        let review = try await coordinator.prepareHostInterrupt(hostID: "host-a", current: { true })
        // The secondary has a newer, valid demotion; a stale primary cannot authorize delivery there.
        let demoted = fresh.snapshot()
        let draft = try demoted.draftEntry(signer: "manager-b", signedAt: AstationRecoveryCoordinator.clock().wallMs,
            actionJson: "{\"action\":\"set_roles\",\"device_id\":\"manager-a\",\"roles\":[\"control\",\"view\"]}")
        let provider = AstationMembershipKeyProvider(identity: other, keyID: "manager-b", publicKey: try other.remotePublicKeys().signing)
        let request = try RemoteConfirmedSigner.membershipRequest(bodyJSON: draft, keyID: "manager-b")
        let entry = String(decoding: try JSONSerialization.data(withJSONObject: [
            "body": JSONSerialization.jsonObject(with: Data(draft.utf8)),
            "sig": recoveryTestBase64(provider.sign(request: request))]), as: UTF8.self)
        _ = try demoted.extend(entries: [entry], now: AstationRecoveryCoordinator.clock())
        await second.replaceLog(demoted)
        let result = try await coordinator.commitHostInterrupt(review, current: { true })
        XCTAssertTrue(result.stationStored)
        XCTAssertEqual(result.additionalStations, [origin: false])
        let records = await second.controls()
        XCTAssertTrue(records.isEmpty)
        XCTAssertGreaterThan(demoted.head().seq, log.head().seq)
    }

    func testHostInterruptUnsignedReviewAndLostReceiptRecoverAcrossRestart() async throws {
        let h = RecoveryCoordinatorHarness()
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator(authorizeDelegatedControl: { _ in })
        _ = try await revokedSender(coordinator!, harness: h)
        let review = try await coordinator!.prepareHostInterrupt(hostID: "host-a", current: { true })
        let confirmations = h.ownerRequests.count
        coordinator = nil
        coordinator = try h.coordinator(authorizeDelegatedControl: { _ in })
        XCTAssertEqual(try coordinator!.pendingHostInterrupts(), [review])
        await h.relay.dropControlReply()
        let pending = try await coordinator!.commitHostInterrupt(review, current: { true })
        XCTAssertFalse(pending.stationStored)
        XCTAssertThrowsError(try coordinator!.cancelUnsignedHostInterrupt(review))
        coordinator = nil
        coordinator = try h.coordinator(authorizeDelegatedControl: { _ in })
        XCTAssertEqual(try coordinator!.pendingHostInterrupts(), [review])
        let result = try await coordinator!.commitHostInterrupt(review, current: { true })
        XCTAssertTrue(result.stationStored)
        XCTAssertEqual(result.recordJSON, pending.recordJSON)
        XCTAssertEqual(h.ownerRequests.count, confirmations + 1)
        let records = await h.relay.controls()
        XCTAssertEqual(records, [pending.recordJSON])
    }

    func testHostInterruptBackgroundRetryNeedsNoPortalRevokeOrAnotherConfirmation() async throws {
        let h = RecoveryCoordinatorHarness(), portalTransport = ServiceApprovalPortal()
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator(authorizeDelegatedControl: { _ in })
        _ = try await revokedSender(coordinator!, harness: h)
        let review = try await coordinator!.prepareHostInterrupt(hostID: "host-a", current: { true })
        await h.relay.dropControlReply()
        let pending = try await coordinator!.commitHostInterrupt(review, current: { true })
        XCTAssertFalse(pending.stationStored)
        let confirmations = h.ownerRequests.count
        coordinator = nil
        let resumed = try h.coordinator(authorizeDelegatedControl: { _ in })
        let delivered = expectation(description: "host interruption background retry")
        resumed.onControlDelivery = { result in
            XCTAssertEqual(result.recordJSON, pending.recordJSON)
            XCTAssertTrue(result.stationStored)
            XCTAssertNil(result.portalMirror)
            delivered.fulfill()
        }
        resumed.resumeControlDelivery(portal: try portal(portalTransport), current: { true })
        await fulfillment(of: [delivered], timeout: 2)
        XCTAssertEqual(h.ownerRequests.count, confirmations)
        let posts = await portalTransport.count()
        XCTAssertEqual(posts, 0)
    }

    func testHostInterruptDenialStaleContextAndChangedReviewNeverSend() async throws {
        let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator(authorizeDelegatedControl: { _ in })
        _ = try await revokedSender(coordinator, harness: h)
        let review = try await coordinator.prepareHostInterrupt(hostID: "host-a", current: { true })
        h.approve = false
        do { _ = try await coordinator.commitHostInterrupt(review, current: { true }); XCTFail("denied") }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .confirmationRequired) }
        h.approve = true
        do { _ = try await coordinator.commitHostInterrupt(review, current: { false }); XCTFail("stale account") } catch {}
        var body = review.body; body.principal = "host:another-host"
        let changed = AstationRecoveryCoordinator.HostInterruptReview(stationOrigin: review.stationOrigin, body: body, request: review.request)
        let confirmations = h.ownerRequests.count
        do { _ = try await coordinator.commitHostInterrupt(changed, current: { true }); XCTFail("changed display") }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .requiresReview) }
        XCTAssertEqual(h.ownerRequests.count, confirmations)
        let records = await h.relay.controls()
        XCTAssertTrue(records.isEmpty)
        try coordinator.cancelUnsignedHostInterrupt(review)
        XCTAssertTrue(try coordinator.pendingHostInterrupts().isEmpty)
    }

    func testHostInterruptAuthorityLossDuringConfirmationAndChangedHeadNeedFreshReview() async throws {
        for demote in [false, true] {
            let h = RecoveryCoordinatorHarness(), coordinator = try h.coordinator(authorizeDelegatedControl: { _ in })
            _ = try await revokedSender(coordinator, harness: h)
            let manager = try await addSecondManager(harness: h)
            let review = try await coordinator.prepareHostInterrupt(hostID: "host-a", current: { true })
            h.ownerConfirmation = { _ in
                try await self.append(demote
                    ? ["action": "set_roles", "device_id": "manager-a", "roles": ["control", "view"]]
                    : ["action": "remove_host", "host_id": "host-a"], harness: h, signer: "manager-b", identity: manager)
                return true
            }
            do { _ = try await coordinator.commitHostInterrupt(review, current: { true }); XCTFail("changed membership") } catch {}
            let records = await h.relay.controls()
            XCTAssertTrue(records.isEmpty)
            XCTAssertEqual(try coordinator.pendingHostInterrupts(), [review])
            try coordinator.cancelUnsignedHostInterrupt(review)
        }
    }

    func testHostInterruptUncertainSignatureWriteResumesWithoutAnotherConfirmation() async throws {
        let h = RecoveryCoordinatorHarness()
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator(authorizeDelegatedControl: { _ in })
        _ = try await revokedSender(coordinator!, harness: h)
        let review = try await coordinator!.prepareHostInterrupt(hostID: "host-a", current: { true })
        let carriageLog = try coordinator!.channelMembership(hostID: "host-a")
        h.store.failOnControlSignature = true
        let confirmations = h.ownerRequests.count
        do { _ = try await coordinator!.commitHostInterrupt(review, current: { true }); XCTFail("uncertain write") }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .storageUncertain) }
        XCTAssertThrowsError(try coordinator!.signedHostControls(for: carriageLog), "An uncertain signature must not escape over a native channel")
        let records = await h.relay.controls()
        XCTAssertTrue(records.isEmpty)
        coordinator = nil
        h.ownerConfirmation = nil
        coordinator = try h.coordinator(authorizeDelegatedControl: { _ in })
        let result = try await coordinator!.commitHostInterrupt(review, current: { true })
        XCTAssertTrue(result.stationStored)
        XCTAssertEqual(h.ownerRequests.count, confirmations + 1)
    }
}

/// Station's log, manager-request and manager-handoff routes for one account, over HTTP.
private final class ManagerPromotionHTTPStub: URLProtocol {
    final class Station: @unchecked Sendable {
        let lock = NSLock()
        private let log: MembershipLog
        private var requests: [String: (request: String, decision: String?)] = [:]
        private var offers: [String: (offer: String, decision: String?)] = [:]
        /// Answers offer reads and answers with this error code, as Station does once an offer closes.
        var closeOffers: (status: Int, code: String)?
        var loseOfferPutReply = false
        private var handoffs: [String: Data] = [:]
        private var backups: [String: Data] = [:]
        private var reports: [(path: String, body: Data)] = []
        private(set) var appends = 0
        var loseAppendReplies = 0
        /// Commits the next decision, then loses its reply and the read-back after it.
        private var loseDecision = false
        private var failRecordRead = false

        init(log: MembershipLog) { self.log = log }
        func snapshot() throws -> MembershipLog { try lock.withLock { try log.snapshot() } }
        func handoff(_ target: String) -> Data? { lock.withLock { handoffs[target] } }
        func appendCount() -> Int { lock.withLock { appends } }
        func loseNextAppendReply() { lock.withLock { loseAppendReplies = 1 } }
        func loseNextDecisionAndReadBack() { lock.withLock { loseDecision = true } }
        func add(request id: String, json: String) { lock.withLock { requests[id] = (json, nil) } }
        /// The offers this Mac made, as signed.
        func offerJSON() -> [String] { lock.withLock { offers.values.map(\.offer) } }
        /// Records `json` as the offer's answer unless one already won.
        func answer(offer id: String, json: String) { lock.withLock { if offers[id]?.decision == nil { offers[id]?.decision = json } } }
        func close(_ status: Int, _ code: String) { lock.withLock { closeOffers = (status, code) } }
        /// Presence and seen bodies, by the path's last component.
        func reports(_ last: String) -> [Data] { lock.withLock { reports.filter { $0.path == last }.map(\.body) } }
        private var holdEntries: DispatchSemaphore?
        private var heldEntries = 0
        func heldEntryReads() -> Int { lock.withLock { heldEntries } }
        /// Answers the next list read at once but holds the reply until the returned release runs, like a slow link.
        func holdNextEntriesRead() -> @Sendable () -> Void {
            let gate = DispatchSemaphore(value: 0)
            lock.withLock { holdEntries = gate }
            return { gate.signal() }
        }
        func hold(_ request: URLRequest) -> DispatchSemaphore? {
            lock.withLock {
                guard let gate = holdEntries, request.httpMethod ?? "GET" == "GET",
                      request.url?.pathComponents.last == "entries" else { return nil }
                holdEntries = nil
                heldEntries += 1
                return gate
            }
        }

        private func page(after: UInt64) throws -> Data {
            let entries = try log.entriesAfter(seq: after).map { try JSONSerialization.jsonObject(with: Data($0.utf8)) }
            return try JSONSerialization.data(withJSONObject: ["head": ["seq": log.head().seq, "hash": log.head().hash] as [String: Any],
                "entries": entries, "more": false] as [String: Any])
        }
        private func notFound(_ code: String) throws -> (Int, Data) {
            (404, try JSONSerialization.data(withJSONObject: ["error": ["code": code]]))
        }
        private func record(_ id: String) -> Data? {
            requests[id].map { Data("{\"request\":\($0.request),\"decision\":\($0.decision ?? "null")}".utf8) }
        }

        func respond(_ request: URLRequest, body: Data) throws -> (Int, Data) {
            try lock.withLock {
                let url = try XCTUnwrap(request.url), parts = url.pathComponents, method = request.httpMethod ?? "GET"
                guard parts.count >= 7, parts[1...5] == ["api", "remote", "v1", "logs", log.genesisHash()] else {
                    XCTFail("unexpected Station path \(url.path)"); throw URLError(.badURL)
                }
                switch (parts[6], parts.count, method) {
                case ("entries", 7, "GET"):
                    let after = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                        .first { $0.name == "after" }?.value.flatMap(UInt64.init) ?? 0
                    return (200, try page(after: after))
                case ("entries", 7, "POST"):
                    let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                    let expected = try XCTUnwrap(fields["expected"] as? [String: Any])
                    guard expected["hash"] as? String == log.head().hash else {
                        return (409, try page(after: try XCTUnwrap(expected["seq"] as? UInt64)))
                    }
                    let entry = try XCTUnwrap(fields["entry"])
                    let result = try log.extend(entries: [String(decoding: JSONSerialization.data(withJSONObject: entry), as: UTF8.self)],
                        now: AstationRecoveryCoordinator.clock())
                    XCTAssertNil(result.stop)
                    appends += 1
                    if loseAppendReplies > 0 { loseAppendReplies -= 1; throw URLError(.networkConnectionLost) }
                    return (200, try JSONSerialization.data(withJSONObject: ["entry": entry]))
                case ("manager-requests", 7, "GET"):
                    let now = AstationRecoveryCoordinator.clock().wallMs
                    return (200, try JSONSerialization.data(withJSONObject: ["now": now, "requests": requests.keys.sorted().map {
                        ["id": $0, "notify": ["desktop": now, "mobile": now + 60_000]] as [String: Any]
                    }, "recently_expired": false] as [String: Any]))
                case ("manager-requests", 8, "GET"):
                    if failRecordRead { failRecordRead = false; throw URLError(.networkConnectionLost) }
                    guard let row = record(parts[7]) else { return try notFound("manager_request_not_found") }
                    return (200, row)
                case ("manager-requests", 8, "POST"):
                    guard requests[parts[7]] != nil else { return try notFound("manager_request_not_found") }
                    if requests[parts[7]]?.decision == nil { requests[parts[7]]?.decision = String(decoding: body, as: UTF8.self) }
                    if loseDecision { loseDecision = false; failRecordRead = true; throw URLError(.networkConnectionLost) }
                    return (200, try XCTUnwrap(record(parts[7])))
                case ("manager-offers", 8, _):
                    let id = parts[7]
                    if let closed = closeOffers {
                        return (closed.status, try JSONSerialization.data(withJSONObject: ["error": ["code": closed.code]]))
                    }
                    let row = { (stored: (offer: String, decision: String?)) in
                        Data("{\"offer\":\(stored.offer),\"decision\":\(stored.decision ?? "null")}".utf8)
                    }
                    switch method {
                    case "PUT":
                        let text = String(decoding: body, as: UTF8.self)
                        if offers[id] == nil { offers[id] = (text, nil) }
                        if loseOfferPutReply { loseOfferPutReply = false; throw URLError(.networkConnectionLost) }
                        return (200, row(try XCTUnwrap(offers[id])))
                    case "GET":
                        guard let stored = offers[id] else { return try notFound("manager_offer_not_found") }
                        return (200, row(stored))
                    default:
                        guard let stored = offers[id] else { return try notFound("manager_offer_not_found") }
                        let text = String(decoding: body, as: UTF8.self)
                        if let winner = stored.decision, try canonicalJson(json: winner) != canonicalJson(json: text) {
                            return (409, try JSONSerialization.data(withJSONObject: ["error": ["code": "manager_offer_changed"]]))
                        }
                        if stored.decision == nil { offers[id]?.decision = text }
                        return (200, row(try XCTUnwrap(offers[id])))
                    }
                case ("manager-presence", 7, "POST"):
                    reports.append(("manager-presence", body))
                    return (200, try JSONSerialization.data(withJSONObject: ["until": AstationRecoveryCoordinator.clock().wallMs + 30_000]))
                case ("manager-requests", 9, "POST") where parts[8] == "seen":
                    guard requests[parts[7]] != nil else { return try notFound("manager_request_not_found") }
                    reports.append(("seen", body))
                    return (200, try JSONSerialization.data(withJSONObject: ["seen": AstationRecoveryCoordinator.clock().wallMs]))
                case ("manager-handoffs", 8, "PUT"):
                    handoffs[parts[7]] = body
                    return (200, body)
                case ("backups", 8, "PUT"):
                    backups[parts[7]] = body
                    return (200, Data("{}".utf8))
                case ("backups", 8, "GET"):
                    guard let stored = backups[parts[7]] else { return try notFound("backup_not_found") }
                    return (200, stored)
                case ("manager-handoffs", 8, "GET"):
                    guard let stored = handoffs[parts[7]] else { return try notFound("manager_handoff_not_found") }
                    return (200, stored)
                default:
                    XCTFail("unexpected Station call \(method) \(url.path)"); throw URLError(.badURL)
                }
            }
        }
    }

    static let lock = NSLock()
    static var station: Station?
    static func install(_ value: Station?) { lock.withLock { station = value } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            var bytes = request.httpBody ?? Data()
            if bytes.isEmpty, let stream = request.httpBodyStream {
                stream.open(); defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 4096)
                while true {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    guard count >= 0 else { throw URLError(.cannotDecodeContentData) }
                    if count == 0 { break }
                    bytes.append(contentsOf: buffer.prefix(count))
                }
            }
            let station = try XCTUnwrap(Self.lock.withLock { Self.station })
            let answer = Result { try station.respond(request, body: bytes) }
            if let gate = station.hold(request) {
                DispatchQueue.global().async { gate.wait(); self.deliver(answer) }
            } else { deliver(answer) }
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }

    private func deliver(_ answer: Result<(Int, Data), Error>) {
        do {
            let (status, reply) = try answer.get()
            let http = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: reply)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }

    override func stopLoading() {}
}

extension AstationRecoveryCoordinatorTests {
    private struct PromotionPhone {
        let id: String
        let key: P256.Signing.PrivateKey
        let encryption: Curve25519.KeyAgreement.PrivateKey
        var identity: RemoteDevicePublicIdentity {
            RemoteDevicePublicIdentity(deviceID: id, authKey: PublicKeyData(alg: .p256, raw: key.publicKey.x963Representation),
                encryptionKey: PublicKeyData(alg: .x25519, raw: encryption.publicKey.rawRepresentation))
        }
    }

    /// An account set up on the memory relay with one enrolled `control, view` phone, then served over HTTP.
    private func promotionStation(_ h: RecoveryCoordinatorHarness) async throws -> (ManagerPromotionHTTPStub.Station, PromotionPhone) {
        let setup = try h.coordinator()
        _ = try await setup.setup()
        let invitation = try await setup.startDeviceEnrollment(issuer: "https://auth.dev.agora.build", owner: "login-owner",
            roles: ["control", "view"], current: { true })
        let key = P256.Signing.PrivateKey(), encryption = Curve25519.KeyAgreement.PrivateKey()
        let request = try deviceRequest(invitation, key: key, encryption: encryption)
        let phone = PromotionPhone(id: request.deviceID, key: key, encryption: encryption)
        _ = try await h.relay.submitEnrollment(request, invitation: invitation, now: AstationRecoveryCoordinator.clock().wallMs)
        _ = try await setup.readDeviceEnrollment(issuer: invitation.issuer, owner: invitation.owner, current: { true })
        let review = try await setup.prepareDeviceEnrollment(issuer: invitation.issuer, owner: invitation.owner,
            request: request, current: { true })
        try await setup.approveDeviceEnrollment(review, issuer: invitation.issuer, owner: invitation.owner, current: { true })
        let stored = await h.relay.log
        let station = ManagerPromotionHTTPStub.Station(log: try XCTUnwrap(stored).snapshot())
        ManagerPromotionHTTPStub.install(station)
        return (station, phone)
    }

    private func promotionHTTP() throws -> RemoteRecoveryHTTP {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ManagerPromotionHTTPStub.self]
        return try RemoteRecoveryHTTP(relayURL: "https://configured.example", configuration: config, accessToken: { "manager-test" })
    }

    /// The phone's signed request with a commitment to `code` for the Mac manager.
    private func managerRequest(_ station: ManagerPromotionHTTPStub.Station, phone: PromotionPhone, code: String,
        head: String? = nil) throws -> String {
        let log = try station.snapshot(), origin = "https://configured.example"
        let id = RemoteEnrollmentCoding.text(RemoteEnrollmentCoding.random())
        let peer = try XCTUnwrap(log.member(deviceId: "manager-a")?.encKey?.raw)
        let shared = try phone.encryption.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: peer)).withUnsafeBytes { Data($0) }
        let opening = try RemoteManagerAccessRequest.opening(code: code, id: id, station: origin, log: log, target: phone.id,
            manager: "manager-a", sharedSecret: shared)
        let now = AstationRecoveryCoordinator.clock().wallMs
        let body = RemoteManagerAccessRequest.Body(station: origin, account: log.accountId(), genesis: log.genesisHash(),
            head: head ?? log.head().hash, id: id, target: phone.id, name: "Test phone", created: now, expires: now + 300_000,
            commitments: ["manager-a": RemoteManagerAccessRequest.commitment(opening)])
        let input = try RemoteManagerAccessRequest.input(RemoteManagerAccessRequest.requestLabel, body)
        let sig = try RemoteP256Signature.normalize(phone.key.signature(for: input).rawRepresentation)
        station.add(request: id, json: try RemoteEnrollmentCoding.json(RemoteManagerAccessRequest.Envelope(body: body,
            sig: RemoteEnrollmentCoding.text(sig))))
        return id
    }

    private struct FixedHanding: RemoteCustodyHanding {
        let bridging: RemoteCustodyBridging
        func bridges(to receiver: String, log: MembershipLog) throws -> RemoteCustodyBridging { bridging }
    }

    /// A custody vector's object (native-remote's custody-v1.json) as a bridge: a host's copy of an honest shape.
    private func custodyBridge(_ name: String) throws -> RemoteCustodyBridge {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("native-remote/Tests/AstationRemoteTests/Fixtures/custody-v1.json")
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let row = try XCTUnwrap((root["objects"] as? [[String: Any]])?.first { $0["name"] as? String == name })
        let object = try JSONSerialization.data(withJSONObject: try XCTUnwrap(row["object"]), options: [.withoutEscapingSlashes])
        return RemoteCustodyBridge(custody: String(decoding: object, as: UTF8.self), storageKey: Data(repeating: 0xb1, count: 32))
    }

    private func review(_ coordinator: AstationRecoveryCoordinator, id: String) async throws -> RemoteManagerAccessReview {
        let inbox = try await coordinator.managerAccessInbox(current: { true })
        return try XCTUnwrap(inbox.requests.first { $0.id == id })
    }

    func testApprovedManagerRequestPublishesManageAndASealedHandoffAfterOneConfirmation() async throws {
        let h = RecoveryCoordinatorHarness()
        let (station, phone) = try await promotionStation(h)
        defer { ManagerPromotionHTTPStub.install(nil) }
        let coordinator = try h.coordinator(transport: promotionHTTP())
        let id = try managerRequest(station, phone: phone, code: "012345")
        let request = try await review(coordinator, id: id)
        let prompts = h.ownerRequests.count
        var confirmations = 0
        let result = try await coordinator.decideManagerAccess(request, code: "012345", current: { true }) { confirmations += 1 }
        XCTAssertEqual(result, .approved)
        // The window's one prompt covers both the decision and the role entry.
        XCTAssertEqual(confirmations, 1)
        XCTAssertEqual(h.ownerRequests.count, prompts)
        XCTAssertNil(coordinator.pendingManagerPromotion)
        let log = try station.snapshot()
        XCTAssertEqual(log.member(deviceId: phone.id)?.roles, ["control", "manage", "view"])
        XCTAssertEqual(station.appendCount(), 1)

        let handoff = try RemoteManagerHandoff(json: String(decoding: XCTUnwrap(station.handoff(phone.id)), as: UTF8.self))
        XCTAssertEqual(handoff.signer, "manager-a")
        let authority = try handoff.open(log: log, identity: phone.identity) { enc, ciphertext, info, aad in
            var recipient = try HPKE.Recipient(privateKey: phone.encryption, ciphersuite: .Curve25519_SHA256_ChachaPoly,
                info: info, encapsulatedKey: enc)
            return try recipient.open(ciphertext, authenticating: aad)
        }
        let held = try h.keys.recoveryKeys(dataAccount: "account-a")
        XCTAssertFalse(held.isEmpty)
        XCTAssertEqual(authority.keys.map(\.kid), held.map(\.kid))
        XCTAssertEqual(log.kBackup()?.kids, held.map(\.kid))
        // Holding every key of the newest k_backup is all a promoted manager needs.
        XCTAssertEqual(authority.readiness(in: log, identity: phone.identity), .ready(keys: held.map { AccountKey(kid: $0.kid, k: $0.key) }))
        XCTAssertThrowsError(try handoff.open(log: log, identity: phone.identity) { enc, ciphertext, info, aad in
            var other = try HPKE.Recipient(privateKey: Curve25519.KeyAgreement.PrivateKey(),
                ciphersuite: .Curve25519_SHA256_ChachaPoly, info: info, encapsulatedKey: enc)
            return try other.open(ciphertext, authenticating: aad)
        })

        // The handoff carries no account state (K rotation v2's states are at the Station): the same head reseals nothing.
        let first = station.handoff(phone.id)
        try await coordinator.refreshManagerHandoffs(current: { true })
        XCTAssertEqual(station.handoff(phone.id), first)
        XCTAssertEqual(station.appendCount(), 1)

        // A rotated key reseals. While this Mac's key store is locked the reseal waits; a later refresh sends it.
        let next = rotationKey(0x31)
        h.keys.nextGenerated = [next]
        let rotated = try await coordinator.rotateKey(on: [], manual: true)
        XCTAssertEqual(rotated, next.kid)
        coordinator.custodyHandover = { _, _ in throw RemoteCustodianError.keyStoreUnavailable }
        do {
            try await coordinator.refreshManagerHandoffs(current: { true })
            XCTFail("the bridge wasn't read")
        } catch { XCTAssertEqual(error as? RemoteCustodianError, .keyStoreUnavailable) }
        XCTAssertEqual(station.handoff(phone.id), first)
        coordinator.custodyHandover = { _, _ in nil }
        try await coordinator.refreshManagerHandoffs(current: { true })
        let resealed = try RemoteManagerHandoff(json: String(decoding: XCTUnwrap(station.handoff(phone.id)), as: UTF8.self))
        let rotatedLog = try station.snapshot()
        let opened = try resealed.open(log: rotatedLog, identity: phone.identity) { enc, ciphertext, info, aad in
            var recipient = try HPKE.Recipient(privateKey: phone.encryption, ciphersuite: .Curve25519_SHA256_ChachaPoly,
                info: info, encapsulatedKey: enc)
            return try recipient.open(ciphertext, authenticating: aad)
        }
        XCTAssertEqual(opened.keys.map(\.kid), [next.kid] + held.map(\.kid))
        XCTAssertEqual(rotatedLog.kBackup()?.kids, [next.kid] + held.map(\.kid))
    }

    /// A handoff that left custody copies out is read again at each refresh and resealed once more copies read;
    /// one that carried everything isn't read again at the same head.
    func testAHandoffThatLeftCustodyCopiesOutIsTriedAgain() async throws {
        let h = RecoveryCoordinatorHarness()
        let (station, phone) = try await promotionStation(h)
        defer { ManagerPromotionHTTPStub.install(nil) }
        let coordinator = try h.coordinator(transport: promotionHTTP())
        let hostA = try custodyBridge("e1-dev-mac"), hostB = try custodyBridge("hostb-e1-dev-mac")
        var handing = FixedHanding(bridging: .init(bridges: [hostA], leftOut: [.init(host: "host-b", code: "list_behind")]))
        var reads = 0

        // A locked key store fails the promotion's handoff; the role is published and the promotion resumes.
        coordinator.custodyHandover = { _, _ in throw RemoteCustodianError.keyStoreUnavailable }
        let request = try await review(coordinator, id: try managerRequest(station, phone: phone, code: "012345"))
        do {
            _ = try await coordinator.decideManagerAccess(request, code: "012345", current: { true }) {}
            XCTFail("the handoff waits for the key store")
        } catch { XCTAssertEqual(error as? RemoteCustodianError, .keyStoreUnavailable) }
        XCTAssertEqual(coordinator.pendingManagerPromotion, phone.id)
        XCTAssertNil(station.handoff(phone.id))
        coordinator.custodyHandover = { _, _ in reads += 1; return handing }
        let resumed = try await coordinator.resumeManagerPromotion(current: { true })
        XCTAssertEqual(resumed, phone.id)
        XCTAssertEqual(reads, 1)
        let log = try station.snapshot()
        func carried() throws -> [RemoteCustodyBridge] {
            let handoff = try RemoteManagerHandoff(json: String(decoding: XCTUnwrap(station.handoff(phone.id)), as: UTF8.self))
            return try handoff.open(log: log, identity: phone.identity) { enc, ciphertext, info, aad in
                var recipient = try HPKE.Recipient(privateKey: phone.encryption, ciphersuite: .Curve25519_SHA256_ChachaPoly,
                    info: info, encapsulatedKey: enc)
                return try recipient.open(ciphertext, authenticating: aad)
            }.custody
        }
        XCTAssertEqual(try carried(), [hostA])
        let first = station.handoff(phone.id)

        // host-b's copy is left out again: read again, nothing new to seal.
        try await coordinator.refreshManagerHandoffs(current: { true })
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(station.handoff(phone.id), first)

        // It reads now: resealed with both, and complete.
        handing = FixedHanding(bridging: .init(bridges: [hostA, hostB], leftOut: []))
        try await coordinator.refreshManagerHandoffs(current: { true })
        XCTAssertEqual(reads, 3)
        XCTAssertEqual(try carried(), [hostA, hostB])
        let second = station.handoff(phone.id)
        try await coordinator.refreshManagerHandoffs(current: { true })
        XCTAssertEqual(reads, 3, "a complete handoff isn't read again at the same head")
        XCTAssertEqual(station.handoff(phone.id), second)
    }

    /// An unlock's list refresh waits while a handoff reads custody copies, rather than being refused as busy.
    func testAnUnlocksListRefreshWaitsForAHandoffsCustodyReads() async throws {
        let h = RecoveryCoordinatorHarness()
        let (station, phone) = try await promotionStation(h)
        defer { ManagerPromotionHTTPStub.install(nil) }
        let coordinator = try h.coordinator(transport: promotionHTTP())
        // A copy left out makes the next refresh read custody again.
        coordinator.custodyHandover = { _, _ in FixedHanding(bridging: .init(bridges: [], leftOut: [.init(host: "host-b", code: "list_behind")])) }
        let request = try await review(coordinator, id: try managerRequest(station, phone: phone, code: "012345"))
        _ = try await coordinator.decideManagerAccess(request, code: "012345", current: { true }) {}
        var reading = false, released = false
        coordinator.custodyHandover = { _, _ in
            reading = true
            while !released { try await Task.sleep(nanoseconds: 2_000_000) }
            return nil
        }
        let handoffs = Task { try await coordinator.refreshManagerHandoffs(current: { true }) }
        for _ in 0..<500 where !reading { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertTrue(reading)
        var refreshed = false
        let list = Task { () -> MembershipLog in
            defer { refreshed = true }
            return try await coordinator.refreshCustodyMembership()
        }
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertFalse(refreshed, "it waits for the handoff")
        released = true
        try await handoffs.value
        let refreshedLog = try await list.value
        XCTAssertEqual(refreshedLog.head(), try station.snapshot().head())
    }

    /// A phone promoted to manager by this Mac, and the approval's handoff the Station holds for it.
    private func promotedPhone(_ h: RecoveryCoordinatorHarness) async throws
        -> (station: ManagerPromotionHTTPStub.Station, phone: PromotionPhone, handoff: Data) {
        let (station, phone) = try await promotionStation(h)
        let coordinator = try h.coordinator(transport: promotionHTTP())
        let request = try await review(coordinator, id: try managerRequest(station, phone: phone, code: "012345"))
        _ = try await coordinator.decideManagerAccess(request, code: "012345", current: { true }) {}
        return (station, phone, try XCTUnwrap(station.handoff(phone.id)))
    }

    /// The watcher's key round, with no window open: each other manager gets the keys once per list head and again
    /// after the head changes, with no list read and no owner prompt. Custody is read quietly, once per head.
    func testTheKeyRoundHandsTheKeysOncePerListHead() async throws {
        let h = RecoveryCoordinatorHarness()
        defer { ManagerPromotionHTTPStub.install(nil) }
        let (station, phone, promoted) = try await promotedPhone(h)

        // A relaunch remembers nothing: the first round sends, later ones at the same head don't.
        let coordinator = try h.coordinator(transport: promotionHTTP())
        var quiet: [Bool] = []
        coordinator.custodyHandover = { _, flag in quiet.append(flag); return nil }
        let release = station.holdNextEntriesRead()
        defer { release() }
        let prompts = h.ownerRequests.count, interactive = h.identityCryptography.signingCalls
        try await coordinator.sendManagerKeys(current: { true })
        let first = try XCTUnwrap(station.handoff(phone.id))
        XCTAssertNotEqual(first, promoted)
        let log = try station.snapshot()
        func keys(_ handoff: Data, in log: MembershipLog) throws -> [String] {
            try RemoteManagerHandoff(json: String(decoding: handoff, as: UTF8.self)).open(log: log, identity: phone.identity) {
                enc, ciphertext, info, aad in
                var recipient = try HPKE.Recipient(privateKey: phone.encryption, ciphersuite: .Curve25519_SHA256_ChachaPoly,
                    info: info, encapsulatedKey: enc)
                return try recipient.open(ciphertext, authenticating: aad)
            }.keys.map(\.kid)
        }
        XCTAssertEqual(try keys(first, in: log), try XCTUnwrap(log.kBackup()).kids)
        try await coordinator.sendManagerKeys(current: { true })
        try await coordinator.sendManagerKeys(current: { true })
        XCTAssertEqual(station.handoff(phone.id), first)
        XCTAssertEqual(quiet, [true], "a handoff without this Mac's copies isn't read again by the round")
        XCTAssertEqual(station.heldEntryReads(), 0, "the round reads no list")
        XCTAssertEqual(h.ownerRequests.count, prompts)
        XCTAssertEqual(h.identityCryptography.signingCalls, interactive + 1, "one handoff signature")
        release()

        // The manager window still reads it again, and alerts as before.
        try await coordinator.refreshManagerHandoffs(current: { true })
        XCTAssertEqual(quiet, [true, false])

        // A new head, here a rotated key: the next round sends again.
        let next = rotationKey(0x31)
        h.keys.nextGenerated = [next]
        _ = try await coordinator.rotateKey(on: [], manual: true)
        let rotated = try station.snapshot()
        try await coordinator.sendManagerKeys(current: { true })
        let second = try XCTUnwrap(station.handoff(phone.id))
        XCTAssertNotEqual(second, first)
        XCTAssertEqual(try keys(second, in: rotated).first, next.kid)
        XCTAssertEqual(quiet, [true, false, true])
        try await coordinator.sendManagerKeys(current: { true })
        XCTAssertEqual(station.handoff(phone.id), second)
    }

    /// The key round never takes the list: an operation the owner starts while it reads custody copies runs at once,
    /// and the round seals nothing while one runs or a list change waits to be signed or answered.
    func testTheKeyRoundNeverHoldsUpTheOwnerAndSkipsWhileAListChangeWaits() async throws {
        let h = RecoveryCoordinatorHarness()
        defer { ManagerPromotionHTTPStub.install(nil) }
        let (station, phone, promoted) = try await promotedPhone(h)
        let coordinator = try h.coordinator(transport: promotionHTTP())
        var reading = false, released = false
        coordinator.custodyHandover = { _, _ in
            reading = true
            while !released { try await Task.sleep(nanoseconds: 2_000_000) }
            return nil
        }
        let round = Task { try await coordinator.sendManagerKeys(current: { true }) }
        for _ in 0..<500 where !reading { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertTrue(reading)
        _ = try await coordinator.credentialLog()

        // A removal waiting for the owner's confirmation when the round comes back: nothing is sealed.
        var confirming = false, answered = false
        let removal = Task {
            try await coordinator.removeTrustedDevice(phone.id, current: { true }) {
                confirming = true
                while !answered { try await Task.sleep(nanoseconds: 2_000_000) }
                throw RemoteRecoveryError.confirmationRequired
            }
        }
        for _ in 0..<500 where !confirming { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertTrue(confirming)
        released = true
        try await round.value
        try await coordinator.sendManagerKeys(current: { true })
        XCTAssertEqual(station.handoff(phone.id), promoted)

        // Cancelled: the next round sends.
        answered = true
        do { try await removal.value; XCTFail("not confirmed") }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .confirmationRequired) }
        try await coordinator.sendManagerKeys(current: { true })
        let sent = try XCTUnwrap(station.handoff(phone.id))
        XCTAssertNotEqual(sent, promoted)

        // A signed removal whose answer was lost stays saved across a relaunch, and the round waits for it.
        station.loseNextAppendReply()
        do { try await coordinator.removeTrustedDevice(phone.id, current: { true }) {}; XCTFail("reply lost") } catch {}
        XCTAssertEqual(try coordinator.pendingDeviceRemoval(), phone.id)
        let relaunched = try h.coordinator(transport: promotionHTTP())
        relaunched.custodyHandover = { _, _ in XCTFail("nothing is read while a change waits"); return nil }
        try await relaunched.sendManagerKeys(current: { true })
        XCTAssertEqual(station.handoff(phone.id), sent)
    }

    /// A handoff replaces the one the Station holds, so a Mac that lacks a key the newest `k_backup` lists sends none,
    /// from the key round or the manager window.
    func testAMacMissingAListedKeySendsNoHandoff() async throws {
        let h = RecoveryCoordinatorHarness()
        defer { ManagerPromotionHTTPStub.install(nil) }
        let (station, phone, promoted) = try await promotedPhone(h)
        let coordinator = try h.coordinator(transport: promotionHTTP())
        coordinator.custodyHandover = { _, _ in XCTFail("nothing is read for a handoff that isn't sent"); return nil }
        let held = h.keys.keys
        h.keys.keys = []
        do { try await coordinator.sendManagerKeys(current: { true }); XCTFail("a key is missing") }
        catch { XCTAssertEqual(error as? AstationKeyRotationError, .keysMissing) }
        do { try await coordinator.refreshManagerHandoffs(current: { true }); XCTFail("a key is missing") }
        catch { XCTAssertEqual(error as? AstationKeyRotationError, .keysMissing) }
        XCTAssertEqual(station.handoff(phone.id), promoted)

        h.keys.keys = held
        coordinator.custodyHandover = nil
        try await coordinator.sendManagerKeys(current: { true })
        XCTAssertNotEqual(station.handoff(phone.id), promoted)
    }

    /// Only a Mac that manages the list, with another manager on it, has anything to send.
    func testTheKeyRoundSendsNothingWhenThisMacManagesAloneOrNotAtAll() async throws {
        for change in endsThisMacsManagement {
            let h = RecoveryCoordinatorHarness()
            defer { ManagerPromotionHTTPStub.install(nil) }
            _ = try await h.coordinator().setup()
            /// The relay's list committed on this Mac, then served over HTTP to a relaunched coordinator.
            func relaunched(sends: Bool) async throws -> ManagerPromotionHTTPStub.Station {
                let latest = try await h.coordinator().refreshCustodyMembership()
                let station = ManagerPromotionHTTPStub.Station(log: latest)
                ManagerPromotionHTTPStub.install(station)
                let coordinator = try h.coordinator(transport: promotionHTTP())
                coordinator.custodyHandover = { _, _ in XCTAssertTrue(sends, "\(change)"); return nil }
                try await coordinator.sendManagerKeys(current: { true })
                return station
            }
            let alone = try await relaunched(sends: false)
            XCTAssertNil(alone.handoff("manager-b"))
            let other = try await addSecondManager(harness: h)
            let both = try await relaunched(sends: true)
            XCTAssertNotNil(both.handoff("manager-b"))
            try await append(change, harness: h, signer: "manager-b", identity: other)
            let ended = try await relaunched(sends: false)
            XCTAssertNil(ended.handoff("manager-b"), "\(change)")
        }
    }

    /// A credential key set as a custodian exports it: an index key and a key for each of `scopes`.
    private func credentialKeys(_ scopes: [CredScope]) -> RemoteCredentialKeySet {
        func key(_ byte: UInt8) -> RemoteCredentialKey {
            RemoteCredentialKey(kid: String(repeating: String(format: "%02x", byte), count: 4), key: Data(repeating: byte, count: 32))
        }
        return RemoteCredentialKeySet(index: key(0xc0),
            scopes: scopes.enumerated().map { RemoteCredentialScopeRecord($1, key: key(0xc1 + UInt8($0))) }, usedKids: [])
    }

    /// The credential keys in the handoff the Station holds for the phone, as the phone opens it.
    private func handedCredentials(_ station: ManagerPromotionHTTPStub.Station, to phone: PromotionPhone) throws -> RemoteCredentialKeySet? {
        let handoff = try RemoteManagerHandoff(json: String(decoding: XCTUnwrap(station.handoff(phone.id)), as: UTF8.self))
        return try handoff.open(log: station.snapshot(), identity: phone.identity) { enc, ciphertext, info, aad in
            var recipient = try HPKE.Recipient(privateKey: phone.encryption, ciphersuite: .Curve25519_SHA256_ChachaPoly,
                info: info, encapsulatedKey: enc)
            return try recipient.open(ciphertext, authenticating: aad)
        }.credentials
    }

    /// Every manager holds the credential keys: this Mac's set travels in each handoff it seals, and a handoff is
    /// sealed again when the set changes and not otherwise.
    func testAHandoffCarriesThisMacsCredentialKeysAndIsSealedAgainOnlyWhenTheyChange() async throws {
        let h = RecoveryCoordinatorHarness()
        let (station, phone) = try await promotionStation(h)
        defer { ManagerPromotionHTTPStub.install(nil) }
        let coordinator = try h.coordinator(transport: promotionHTTP())
        var held = credentialKeys([.global])
        var reads = 0
        coordinator.credentialKeys = { _ in reads += 1; return held }

        // The approval's handoff brings the new manager the keys.
        let request = try await review(coordinator, id: try managerRequest(station, phone: phone, code: "012345"))
        _ = try await coordinator.decideManagerAccess(request, code: "012345", current: { true }) {}
        XCTAssertEqual(try handedCredentials(station, to: phone), held)
        XCTAssertEqual(reads, 1)
        let first = station.handoff(phone.id)

        // Nothing changed: the key round and the manager window read and seal nothing.
        try await coordinator.sendManagerKeys(current: { true })
        try await coordinator.refreshManagerHandoffs(current: { true })
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(station.handoff(phone.id), first)

        // A reported change that left the set as it was sent: read again, once, and not sealed again.
        coordinator.credentialKeysChanged()
        try await coordinator.sendManagerKeys(current: { true })
        try await coordinator.sendManagerKeys(current: { true })
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(station.handoff(phone.id), first)

        // A new scope's key: the next round hands the set on, once.
        held = credentialKeys([.global, .host("host-a")])
        coordinator.credentialKeysChanged()
        try await coordinator.sendManagerKeys(current: { true })
        try await coordinator.sendManagerKeys(current: { true })
        XCTAssertEqual(reads, 3)
        XCTAssertEqual(try handedCredentials(station, to: phone), held)
        let second = station.handoff(phone.id)
        XCTAssertNotEqual(second, first)

        // A change while a round reads the set isn't lost: the round after it reads again and hands the newer set.
        let newer = credentialKeys([.global, .host("host-a"), .repo("github.com/agora-build/astation")])
        coordinator.credentialKeysChanged()
        coordinator.credentialKeys = { [unowned coordinator] _ in
            reads += 1
            let read = held
            if reads == 4 {
                held = newer
                coordinator.credentialKeysChanged()
            }
            return read
        }
        try await coordinator.sendManagerKeys(current: { true })
        XCTAssertEqual(station.handoff(phone.id), second, "the set it read was already sent")
        try await coordinator.sendManagerKeys(current: { true })
        XCTAssertEqual(reads, 5)
        XCTAssertEqual(try handedCredentials(station, to: phone), newer)

        // The manager window hands a changed set on too.
        held = credentialKeys([.global])
        coordinator.credentialKeysChanged()
        try await coordinator.refreshManagerHandoffs(current: { true })
        XCTAssertEqual(reads, 6)
        XCTAssertEqual(try handedCredentials(station, to: phone), held)
        XCTAssertEqual(station.appendCount(), 1, "only the promotion changed the list")
    }

    /// This Mac keeps no handoff: when its credential custodian asks, it reads the one the Station holds for it, and
    /// takes its credential keys only once the handoff verified against this Mac's list and opened with its key.
    func testThisMacTakesTheCredentialKeysOfAVerifiedHandoffSealedToIt() async throws {
        let h = RecoveryCoordinatorHarness()
        defer { ManagerPromotionHTTPStub.install(nil) }
        let (station, phone, _) = try await promotedPhone(h)
        let coordinator = try h.coordinator(transport: promotionHTTP())
        let http = try promotionHTTP()
        var log = try await coordinator.credentialLog()
        let prompts = h.ownerRequests.count, interactive = h.identityCryptography.signingCalls
        var handed = try await coordinator.handedCredentialKeys(in: log)
        XCTAssertEqual(handed, [], "the Station holds no handoff for this Mac")

        /// The phone's handoff to this Mac, stored at the Station.
        func seal(_ credentials: RemoteCredentialKeySet?) async throws -> RemoteManagerHandoff {
            let handoff = try RemoteManagerHandoff.seal(log: log, signer: phone.id, target: "manager-a", keys: [], custody: [],
                credentials: credentials) { try RemoteP256Signature.normalize(phone.key.signature(for: $0).rawRepresentation) }
            try await http.publishManagerHandoff(handoff, log: log)
            return handoff
        }
        let set = credentialKeys([.global, .host("host-a")])
        let sealed = try await seal(set)
        XCTAssertNotNil(station.handoff("manager-a"))
        handed = try await coordinator.handedCredentialKeys(in: log)
        XCTAssertEqual(handed, [set])
        XCTAssertEqual(h.ownerRequests.count, prompts)
        XCTAssertEqual(h.identityCryptography.signingCalls, interactive)

        // A manager that holds no credential keys hands none.
        _ = try await seal(nil)
        handed = try await coordinator.handedCredentialKeys(in: log)
        XCTAssertEqual(handed, [])

        // A signature that isn't over this handoff: nothing of it is used.
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(sealed.json().utf8)) as? [String: Any])
        fields["sig"] = RemoteEnrollmentCoding.text(
            try RemoteP256Signature.normalize(phone.key.signature(for: Data("another".utf8)).rawRepresentation))
        let forged = try RemoteManagerHandoff(json: String(decoding: JSONSerialization.data(withJSONObject: fields), as: UTF8.self))
        try await http.publishManagerHandoff(forged, log: log)
        handed = try await coordinator.handedCredentialKeys(in: log)
        XCTAssertEqual(handed, [])

        // The phone stops managing: what it sealed no longer verifies against this Mac's list.
        try await http.publishManagerHandoff(sealed, log: log)
        handed = try await coordinator.handedCredentialKeys(in: log)
        XCTAssertEqual(handed, [set])
        try await coordinator.removeTrustedDevice(phone.id, current: { true }) {}
        log = try await coordinator.credentialLog()
        XCTAssertEqual(log.member(deviceId: phone.id)?.status, .removed)
        handed = try await coordinator.handedCredentialKeys(in: log)
        XCTAssertEqual(handed, [])
    }

    /// Presence, the inbox round and seen are routine: no owner prompt and no interactive signature, signed by this
    /// Mac's manager key. The routine signer refuses a decision and anything else, and signs only for a manager.
    /// An approval whose reply and read-back were both lost has won without its role. Denying can't call it a new
    /// manager; approving again adds the role before the window says so.
    func testAnApprovalThatWonWithoutItsRoleIsFinishedBeforeItIsReported() async throws {
        let h = RecoveryCoordinatorHarness()
        let (station, phone) = try await promotionStation(h)
        defer { ManagerPromotionHTTPStub.install(nil) }
        let coordinator = try h.coordinator(transport: promotionHTTP())
        let id = try managerRequest(station, phone: phone, code: "012345")
        let request = try await review(coordinator, id: id)
        station.loseNextDecisionAndReadBack()
        do {
            _ = try await coordinator.decideManagerAccess(request, code: "012345", current: { true }) {}
            XCTFail("a lost reply and read-back must not report a result")
        } catch {}
        XCTAssertNil(coordinator.pendingManagerPromotion)
        XCTAssertEqual(try station.snapshot().member(deviceId: phone.id)?.roles, ["control", "view"])

        do {
            _ = try await coordinator.decideManagerAccess(request, code: nil, current: { true }) {
                XCTFail("the approval already won, so there is nothing to deny")
            }
            XCTFail("a denial must not report the unfinished approval as a manager")
        } catch {
            XCTAssertEqual(error as? RemoteManagerReviewError, .alreadyApproved(name: "Test phone"))
        }
        XCTAssertEqual(station.appendCount(), 0)

        let prompts = h.ownerRequests.count
        let result = try await coordinator.decideManagerAccess(request, code: "012345", current: { true }) {
            XCTFail("the approval is already signed; only the role entry needs the owner")
        }
        XCTAssertEqual(result, .approved)
        XCTAssertEqual(h.ownerRequests.count, prompts + 1, "the role entry asks the owner again")
        XCTAssertEqual(try station.snapshot().member(deviceId: phone.id)?.roles, ["control", "manage", "view"])
        XCTAssertEqual(station.appendCount(), 1)
        XCTAssertNotNil(station.handoff(phone.id))
        XCTAssertNil(coordinator.pendingManagerPromotion)
    }

    func testManagerRequestReportsAreRoutineAndTheirSignerCannotSignADecision() async throws {
        let h = RecoveryCoordinatorHarness()
        let (station, phone) = try await promotionStation(h)
        defer { ManagerPromotionHTTPStub.install(nil) }
        let coordinator = try h.coordinator(transport: promotionHTTP())
        let id = try managerRequest(station, phone: phone, code: "012345")
        let prompts = h.ownerRequests.count, interactive = h.identityCryptography.signingCalls

        let reported = try await coordinator.reportManagerPresence(active: true, current: { true })
        XCTAssertTrue(reported)
        let poll = try await coordinator.managerRequestPoll(current: { true })
        let asking = ManagerRequestNotice(id: id, name: "Test phone", device: phone.id)
        XCTAssertEqual(poll, .inbox(due: [asking], listed: [id], open: [asking]))
        let request = try await review(coordinator, id: id)
        try await coordinator.reportManagerSeen(request, current: { true })
        XCTAssertEqual(h.ownerRequests.count, prompts)
        XCTAssertEqual(h.identityCryptography.signingCalls, interactive)
        XCTAssertEqual(h.identityCryptography.noninteractiveSigningCalls, 2)

        let log = try station.snapshot()
        let key = try XCTUnwrap(log.member(deviceId: "manager-a")?.authKey)
        let presence = try JSONDecoder().decode(RemoteManagerReport.Signed<RemoteManagerReport.Presence>.self,
            from: XCTUnwrap(station.reports("manager-presence").first))
        XCTAssertEqual(presence.body.device, "manager-a")
        XCTAssertTrue(presence.body.active)
        XCTAssertEqual(presence.body.station, "https://configured.example")
        XCTAssertEqual(presence.body.genesis, log.genesisHash())
        try RemoteManagerAccessRequest.verify(key: key, sig: presence.sig,
            input: RemoteManagerAccessRequest.input(RemoteManagerReport.presenceLabel, presence.body))
        let seen = try JSONDecoder().decode(RemoteManagerReport.Signed<RemoteManagerReport.Seen>.self,
            from: XCTUnwrap(station.reports("seen").first))
        XCTAssertEqual(seen.body.request, try request.envelope.digest)
        XCTAssertEqual(seen.body.device, "manager-a")
        try RemoteManagerAccessRequest.verify(key: key, sig: seen.sig,
            input: RemoteManagerAccessRequest.input(RemoteManagerReport.seenLabel, seen.body))

        let decision = try request.prepare(code: "012345", log: log, now: AstationRecoveryCoordinator.clock().wallMs) { peer in
            try h.identity.managerRequestOpeningSecret(peer: peer, managerID: "manager-a", log: log)
        }
        XCTAssertThrowsError(try h.identity.signManagerReport(decision.signingInput, log: log, managerID: "manager-a"))
        XCTAssertThrowsError(try h.identity.signManagerReport(Data("astation-manager-presence-v1".utf8), log: log,
            managerID: "manager-a"))
        let phoneReport = try RemoteManagerAccessRequest.input(RemoteManagerReport.presenceLabel,
            RemoteManagerReport.presence(station: "https://configured.example", log: log, device: phone.id,
                at: AstationRecoveryCoordinator.clock().wallMs, active: true))
        XCTAssertThrowsError(try h.identity.signManagerReport(phoneReport, log: log, managerID: phone.id))
        XCTAssertEqual(h.identityCryptography.signingCalls, interactive)
        XCTAssertEqual(h.identityCryptography.noninteractiveSigningCalls, 2)

        // A locked key store is a failure to retry, not a demotion that would close the notices.
        h.identityStorage.failRead = true
        do {
            _ = try await coordinator.managerRequestPoll(current: { true })
            XCTFail("the identity is unreadable")
        } catch {
            guard case .keychain(errSecInteractionNotAllowed) = error as? AtemIdentityError else { return XCTFail("\(error)") }
        }
    }

    /// A round never waits on or interrupts the reviewer: at the current list it needs no `busy`, and one that
    /// must read a newer list skips while the reviewer holds it.
    func testManagerRequestPollSkipsQuietlyWhileTheReviewerHoldsTheList() async throws {
        let h = RecoveryCoordinatorHarness()
        let (station, phone) = try await promotionStation(h)
        defer { ManagerPromotionHTTPStub.install(nil) }
        let coordinator = try h.coordinator(transport: promotionHTTP())
        let id = try managerRequest(station, phone: phone, code: "012345")
        let request = try await review(coordinator, id: id)
        var confirming = false, released = false
        let decision = Task {
            try await coordinator.decideManagerAccess(request, code: nil, current: { true }) {
                confirming = true
                while !released { try await Task.sleep(nanoseconds: 2_000_000) }
            }
        }
        for _ in 0..<500 where !confirming { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertTrue(confirming)
        let current = try await coordinator.managerRequestPoll(current: { true })
        let asking = ManagerRequestNotice(id: id, name: "Test phone", device: phone.id)
        XCTAssertEqual(current, .inbox(due: [asking], listed: [id], open: [asking]))
        let presence = try await coordinator.reportManagerPresence(active: true, current: { true })
        XCTAssertTrue(presence)

        _ = try managerRequest(station, phone: phone, code: "654321", head: String(repeating: "0", count: 64))
        let skipped = try await coordinator.managerRequestPoll(current: { true })
        XCTAssertEqual(skipped, .busy)
        released = true
        let answer = try await decision.value
        XCTAssertEqual(answer, .denied)

        // Free now: the round reads the list once and lets it go, and the request still doesn't match it.
        do {
            _ = try await coordinator.managerRequestPoll(current: { true })
            XCTFail("a request at another head never verifies")
        } catch { XCTAssertEqual(error as? RemoteRecoveryError, .requiresReview) }
        _ = try await coordinator.credentialLog()
    }

    /// The watcher's list read is optional work: an operation the owner starts while it is outstanding runs at once,
    /// never waiting for it or failing as busy, and the read's older list never replaces the one the operation
    /// committed.
    func testTheOwnersOperationsNeverWaitForTheWatchersListRead() async throws {
        let h = RecoveryCoordinatorHarness()
        let (station, phone) = try await promotionStation(h)
        defer { ManagerPromotionHTTPStub.install(nil) }
        let coordinator = try h.coordinator(transport: promotionHTTP())
        let id = try managerRequest(station, phone: phone, code: "012345")
        let request = try await review(coordinator, id: id)
        // A request at a head this Mac hasn't read makes the round read the list.
        _ = try managerRequest(station, phone: phone, code: "654321", head: String(repeating: "0", count: 64))
        let release = station.holdNextEntriesRead()
        defer { release() }
        var polled = false
        let poll = Task {
            defer { polled = true }
            return try await coordinator.managerRequestPoll(current: { true })
        }
        for _ in 0..<500 where station.heldEntryReads() == 0 { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertEqual(station.heldEntryReads(), 1)

        let started = ContinuousClock.now
        let answer = try await coordinator.decideManagerAccess(request, code: "012345", current: { true }) {}
        XCTAssertEqual(answer, .approved)
        _ = try await coordinator.credentialLog()
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))
        XCTAssertFalse(polled, "the list read is still outstanding")
        let promoted = try XCTUnwrap(checkpoint(h.store)["entries"] as? [String])
        XCTAssertEqual(try station.snapshot().member(deviceId: phone.id)?.roles, ["control", "manage", "view"])

        release()
        do {
            _ = try await poll.value
            XCTFail("a request at another head never verifies")
        } catch { XCTAssertEqual(error as? RemoteRecoveryError, .requiresReview) }
        XCTAssertEqual(try XCTUnwrap(checkpoint(h.store)["entries"] as? [String]), promoted,
            "the read answered before the role entry and isn't committed over it")
        _ = try await coordinator.credentialLog()
    }

    func testDeniedRequestPublishesNothingAndALostRoleReplyResumesWithoutAnotherPrompt() async throws {
        let h = RecoveryCoordinatorHarness()
        let (station, phone) = try await promotionStation(h)
        defer { ManagerPromotionHTTPStub.install(nil) }
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator(transport: promotionHTTP())
        let denied = try managerRequest(station, phone: phone, code: "111111")
        let deniedReview = try await review(coordinator!, id: denied)
        let answer = try await coordinator!.decideManagerAccess(deniedReview, code: nil, current: { true }) {}
        XCTAssertEqual(answer, .denied)
        XCTAssertNil(coordinator!.pendingManagerPromotion)
        XCTAssertEqual(station.appendCount(), 0)
        XCTAssertNil(station.handoff(phone.id))

        let id = try managerRequest(station, phone: phone, code: "222222")
        let request = try await review(coordinator!, id: id)
        station.loseNextAppendReply()
        do {
            _ = try await coordinator!.decideManagerAccess(request, code: "222222", current: { true }) {}
            XCTFail("Lost role reply")
        } catch {}
        XCTAssertEqual(coordinator!.pendingManagerPromotion, phone.id)
        XCTAssertNil(station.handoff(phone.id))

        coordinator = nil
        coordinator = try h.coordinator(transport: promotionHTTP())
        XCTAssertEqual(coordinator!.pendingManagerPromotion, phone.id)
        let prompts = h.ownerRequests.count
        let resumed = try await coordinator!.resumeManagerPromotion(current: { true })
        XCTAssertEqual(resumed, phone.id)
        XCTAssertEqual(h.ownerRequests.count, prompts)
        XCTAssertEqual(station.appendCount(), 1)
        XCTAssertNotNil(station.handoff(phone.id))
        XCTAssertNil(coordinator!.pendingManagerPromotion)
        let log = try station.snapshot()
        XCTAssertEqual(log.member(deviceId: phone.id)?.roles, ["control", "manage", "view"])
        let resumedAgain = try await coordinator!.resumeManagerPromotion(current: { true })
        XCTAssertNil(resumedAgain)
    }
}

extension AstationRecoveryCoordinatorTests {
    /// The offer this Mac stored at the stub Station.
    private func storedOffer(_ station: ManagerPromotionHTTPStub.Station) throws -> RemoteManagerOffer {
        let rows = station.offerJSON()
        XCTAssertEqual(rows.count, 1)
        return try RemoteEnrollmentCoding.parse(RemoteManagerOffer.self, XCTUnwrap(rows.first))
    }

    /// The offered phone's own signed answer.
    private func phoneAnswer(_ offer: RemoteManagerOffer, phone: PromotionPhone, accept: Bool) throws -> String {
        let body = try offer.answer(accept ? .accepted : .declined)
        let sig = try RemoteP256Signature.normalize(phone.key.signature(for: RemoteManagerOffer.decisionInput(body)).rawRepresentation)
        return try RemoteEnrollmentCoding.json(RemoteManagerOffer.Decision(body: body, sig: RemoteEnrollmentCoding.text(sig)))
    }

    func testAManagerOfferPublishesTheRoleOnlyAfterTheDeviceAcceptsUnderOneConfirmation() async throws {
        let h = RecoveryCoordinatorHarness()
        let (station, phone) = try await promotionStation(h)
        defer { ManagerPromotionHTTPStub.install(nil) }
        let coordinator = try h.coordinator(transport: promotionHTTP())
        let candidates = try await coordinator.managerOfferCandidates(current: { true })
        XCTAssertEqual(candidates, [phone.id])
        let prompts = h.ownerRequests.count
        var confirmations = 0
        let status = try await coordinator.offerManagerAccess(to: phone.id, name: "Truck", current: { true }) { confirmations += 1 }
        guard case .waiting(let target, let expires) = status else { return XCTFail("\(status)") }
        XCTAssertEqual(target, phone.id)
        let offer = try storedOffer(station)
        XCTAssertEqual(offer.expires, expires)
        XCTAssertEqual(offer.body.name, "Truck")
        XCTAssertEqual(offer.body.head, try station.snapshot().head().hash)
        XCTAssertNoThrow(try offer.verify(station: "https://configured.example", log: station.snapshot(),
            now: AstationRecoveryCoordinator.clock().wallMs))
        // The role is signed but stays on this Mac until the device accepts.
        XCTAssertEqual(station.appendCount(), 0)
        XCTAssertEqual(coordinator.pendingManagerPromotion, phone.id)
        guard case .waiting = try await coordinator.managerOfferStatus(current: { true }) else { return XCTFail("still open") }
        XCTAssertEqual(station.appendCount(), 0)
        // Another change to the list waits while the signed role is held.
        do { try await coordinator.removeTrustedDevice(phone.id, current: { true }) {}; XCTFail("busy") }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .busy) }

        station.answer(offer: offer.id, json: try phoneAnswer(offer, phone: phone, accept: true))
        let result1 = try await coordinator.managerOfferStatus(current: { true })
        XCTAssertEqual(result1, .added(phone.id))
        XCTAssertEqual(confirmations, 1)
        XCTAssertEqual(h.ownerRequests.count, prompts, "the offer's confirmation also signed the role")
        XCTAssertNil(coordinator.pendingManagerPromotion)
        let log = try station.snapshot()
        XCTAssertEqual(log.member(deviceId: phone.id)?.roles, ["control", "manage", "view"])
        XCTAssertEqual(station.appendCount(), 1)
        let handoff = try RemoteManagerHandoff(json: String(decoding: XCTUnwrap(station.handoff(phone.id)), as: UTF8.self))
        XCTAssertEqual(handoff.signer, "manager-a")
        let result2 = try await coordinator.managerOfferStatus(current: { true })
        XCTAssertEqual(result2, ManagerOfferStatus.none)
        let result3 = try await coordinator.managerOfferCandidates(current: { true })
        XCTAssertEqual(result3, [])
    }

    func testADeclinedWithdrawnExpiredOrChangedOfferNeverPublishesTheRole() async throws {
        let h = RecoveryCoordinatorHarness()
        let (station, phone) = try await promotionStation(h)
        defer { ManagerPromotionHTTPStub.install(nil) }
        let coordinator = try h.coordinator(transport: promotionHTTP())
        func offer() async throws -> RemoteManagerOffer {
            _ = try await coordinator.offerManagerAccess(to: phone.id, name: "Truck", current: { true }) {}
            return try XCTUnwrap(station.offerJSON().compactMap { try? RemoteEnrollmentCoding.parse(RemoteManagerOffer.self, $0) }
                .max { $0.body.created < $1.body.created })
        }

        let declined = try await offer()
        station.answer(offer: declined.id, json: try phoneAnswer(declined, phone: phone, accept: false))
        let result4 = try await coordinator.managerOfferStatus(current: { true })
        XCTAssertEqual(result4, .declined(phone.id))
        XCTAssertNil(coordinator.pendingManagerPromotion)

        let withdrawn = try await offer()
        let result5 = try await coordinator.withdrawManagerOffer(current: { true })
        XCTAssertEqual(result5, .withdrawn(phone.id))
        XCTAssertNil(coordinator.pendingManagerPromotion)
        // The device's acceptance arrives too late: the withdrawal won.
        station.answer(offer: withdrawn.id, json: try phoneAnswer(withdrawn, phone: phone, accept: true))
        let result6 = try await coordinator.managerOfferStatus(current: { true })
        XCTAssertEqual(result6, ManagerOfferStatus.none)

        _ = try await offer()
        station.close(410, "manager_offer_expired")
        let result7 = try await coordinator.managerOfferStatus(current: { true })
        XCTAssertEqual(result7, .expired(phone.id))
        XCTAssertNil(coordinator.pendingManagerPromotion)

        station.closeOffers = nil
        _ = try await offer()
        station.close(409, "manager_offer_changed")
        let result8 = try await coordinator.managerOfferStatus(current: { true })
        XCTAssertEqual(result8, .changed(phone.id))
        XCTAssertNil(coordinator.pendingManagerPromotion)
        XCTAssertEqual(station.appendCount(), 0)
        XCTAssertEqual(try station.snapshot().member(deviceId: phone.id)?.roles, ["control", "view"])
    }

    func testAWithdrawalThatLosesToAnAcceptanceFinishesThePromotion() async throws {
        let h = RecoveryCoordinatorHarness()
        let (station, phone) = try await promotionStation(h)
        defer { ManagerPromotionHTTPStub.install(nil) }
        let coordinator = try h.coordinator(transport: promotionHTTP())
        _ = try await coordinator.offerManagerAccess(to: phone.id, name: "Truck", current: { true }) {}
        let offer = try storedOffer(station)
        station.answer(offer: offer.id, json: try phoneAnswer(offer, phone: phone, accept: true))
        let result9 = try await coordinator.withdrawManagerOffer(current: { true })
        XCTAssertEqual(result9, .added(phone.id))
        XCTAssertEqual(try station.snapshot().member(deviceId: phone.id)?.roles, ["control", "manage", "view"])
    }

    /// A lost PUT is found again, and a lost append reply after a restart sends nothing new and asks nothing again.
    func testLostOfferAndAppendRepliesAreReconciledAfterARestartWithoutAnotherPrompt() async throws {
        let h = RecoveryCoordinatorHarness()
        let (station, phone) = try await promotionStation(h)
        defer { ManagerPromotionHTTPStub.install(nil) }
        var coordinator: AstationRecoveryCoordinator? = try h.coordinator(transport: promotionHTTP())
        let prompts = h.ownerRequests.count
        station.loseOfferPutReply = true
        do {
            _ = try await coordinator!.offerManagerAccess(to: phone.id, name: "Truck", current: { true }) {}
            XCTFail("the reply was lost")
        } catch {}
        XCTAssertEqual(coordinator!.pendingManagerPromotion, phone.id)
        guard case .waiting = try await coordinator!.managerOfferStatus(current: { true }) else { return XCTFail("found again") }
        let offer = try storedOffer(station)
        station.answer(offer: offer.id, json: try phoneAnswer(offer, phone: phone, accept: true))
        station.loseNextAppendReply()
        do { _ = try await coordinator!.managerOfferStatus(current: { true }); XCTFail("the append reply was lost") }
        catch {}
        coordinator = nil
        coordinator = try h.coordinator(transport: promotionHTTP())
        XCTAssertEqual(coordinator!.pendingManagerPromotion, phone.id)
        // Review Manager Requests finishes it too.
        let result10 = try await coordinator!.resumeManagerPromotion(current: { true })
        XCTAssertEqual(result10, phone.id)
        XCTAssertNil(coordinator!.pendingManagerPromotion)
        XCTAssertEqual(station.appendCount(), 1)
        XCTAssertEqual(h.ownerRequests.count, prompts)
        XCTAssertNotNil(station.handoff(phone.id))
    }

    /// Before the device accepts, reopening Review Manager Requests only reads the offer.
    func testReviewManagerRequestsNeverPublishesAnUnansweredOffer() async throws {
        let h = RecoveryCoordinatorHarness()
        let (station, phone) = try await promotionStation(h)
        defer { ManagerPromotionHTTPStub.install(nil) }
        let coordinator = try h.coordinator(transport: promotionHTTP())
        _ = try await coordinator.offerManagerAccess(to: phone.id, name: "Truck", current: { true }) {}
        let result11 = try await coordinator.resumeManagerPromotion(current: { true })
        XCTAssertEqual(result11, phone.id)
        XCTAssertEqual(coordinator.pendingManagerPromotion, phone.id)
        XCTAssertEqual(station.appendCount(), 0)
        // A device answer forged with another key is refused, and nothing is published.
        let offer = try storedOffer(station)
        let stranger = PromotionPhone(id: phone.id, key: P256.Signing.PrivateKey(), encryption: phone.encryption)
        station.answer(offer: offer.id, json: try phoneAnswer(offer, phone: stranger, accept: true))
        do { _ = try await coordinator.managerOfferStatus(current: { true }); XCTFail("forged") }
        catch { XCTAssertEqual(error as? RemoteDeviceEnrollmentError, .invalidProof) }
        XCTAssertEqual(station.appendCount(), 0)
    }
}
