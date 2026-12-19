import CryptoKit
import Foundation
import Security
import XCTest
@testable import Menubar

private final class RecoverySocket: IdentityRelaySocket, @unchecked Sendable {
    typealias Message = URLSessionWebSocketTask.Message
    typealias CloseCode = URLSessionWebSocketTask.CloseCode
    var sent: [String] = []
    var wasCancelled = false
    var closeCode: CloseCode = .invalid
    var closeReason: Data?
    private var receiver: ((Result<Message, Error>) -> Void)?

    func resume() {}
    func cancel(with closeCode: CloseCode, reason: Data?) { wasCancelled = true }
    func send(_ message: Message, completionHandler: @escaping @Sendable (Error?) -> Void) {
        if case .string(let text) = message { sent.append(text) }
        completionHandler(nil)
    }
    func receive(completionHandler: @escaping @Sendable (Result<Message, Error>) -> Void) {
        receiver = completionHandler
    }
    func emit(_ text: String) {
        let callback = receiver
        receiver = nil
        callback?(.success(.string(text)))
    }
}

private final class UnsavableRecoveryDefaults: UserDefaults {
    override func synchronize() -> Bool { false }
}

@MainActor
private final class RecoveryFixture {
    let directory: URL
    let defaults: UserDefaults
    let suite: String
    let key = RelayIdentityKey(softwareKey: P256.Signing.PrivateKey())
    var hub: AstationHubManager!
    var sockets: [RecoverySocket] = []
    var loadFailure: RelayIdentityKeyError?
    var repairFailure: RelayIdentityKeyError?
    var reads: [Bool] = []
    var repairs = 0
    var recordWasSavedBeforeRepair = false
    let screen = NotificationCenter()
    /// The device list's genesis as the hub reads it: none by default, and throws while it can't be read.
    var listGenesis: () throws -> String? = { nil }

    init(pending: Bool = false, loadFailure: RelayIdentityKeyError? = nil, unsavable: Bool = false,
         deferKeyLoad: Bool = false) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("relay-recovery-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        suite = "Astation.relay-recovery-test.\(UUID().uuidString)"
        defaults = try XCTUnwrap(unsavable ? UnsavableRecoveryDefaults(suiteName: suite) : UserDefaults(suiteName: suite))
        self.loadFailure = loadFailure
        if pending {
            let record = RelayIdentityKeyRepairRecord(astationId: AstationIdentity.shared.id,
                relayURL: SettingsWindowController.currentAstationRelayUrl)
            XCTAssertTrue(record.save(to: defaults))
        }
        let keyManager = RelayIdentityKeyManager(loadKey: { [weak self] interactive in
            guard let self else { throw RelayIdentityKeyError.repairNotNeeded }
            self.reads.append(interactive)
            if let failure = self.loadFailure { throw failure }
            return self.key
        }, repairKey: { [weak self] in
            guard let self else { throw RelayIdentityKeyError.repairNotNeeded }
            self.repairs += 1
            self.recordWasSavedBeforeRepair = self.defaults.dictionary(forKey: RelayIdentityKeyRepairRecord.defaultsKey) != nil
            if let failure = self.repairFailure { throw failure }
            return self.key
        }, perform: {
            if deferKeyLoad { DispatchQueue.main.async(execute: $0) }
            else { $0() }
        }, deliver: { $0() }, schedule: { _, _ in })
        let sessions = SessionStore(storageURL: directory.appendingPathComponent("sessions.json"))
        _ = sessions.createTest(id: "existing-pairing", hostname: "test", lastActivity: Date())
        hub = AstationHubManager(skipProjectLoad: true, deviceSessionStore: sessions,
            sessionStore: SsoSessionStore(storageURL: directory.appendingPathComponent("sso.enc")),
            relayIdentityKeyManager: keyManager, relayIdentityRepairDefaults: defaults,
            makeIdentityRelayTask: { [weak self] _ in
                let socket = RecoverySocket()
                self?.sockets.append(socket)
                return socket
            }, screenNotifications: screen,
            readRelaySessionGenesis: { [weak self] in try self?.listGenesis() ?? nil })
    }

    deinit {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }
}

@MainActor
final class RelayIdentityRecoveryLifecycleTests: XCTestCase {
    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }

    func testPushRegistrationWaitsForRelayKeyProofAndRotationSendsTheNewAddress() async throws {
        let fixture = try RecoveryFixture()
        let first = try XCTUnwrap(ApprovalPushRegistration(deviceToken: Data(repeating: 1, count: 32), platform: .apnsSandbox))
        fixture.hub.setApprovalPushRegistration(first)
        fixture.hub.startIdentityRelay()
        let socket = try XCTUnwrap(fixture.sockets.first)
        XCTAssertFalse(socket.sent.contains { $0.contains("relayPushRegister") })
        socket.emit("{\"type\":\"relayAuthResult\",\"status\":\"verified\"}")
        await drainMainQueue()
        XCTAssertEqual(socket.sent.filter { $0.contains("relayPushRegister") }.count, 1)
        let rotated = try XCTUnwrap(ApprovalPushRegistration(deviceToken: Data(repeating: 2, count: 32), platform: .apnsSandbox))
        fixture.hub.setApprovalPushRegistration(rotated)
        let registrations = socket.sent.filter { $0.contains("relayPushRegister") }
        XCTAssertEqual(registrations.count, 2)
        let last = try XCTUnwrap(registrations.last?.data(using: .utf8))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: last) as? [String: Any])
        XCTAssertEqual((object["registration"] as? [String: Any])?["token"] as? String, rotated.token)
        XCTAssertNil(object["device_id"])
        XCTAssertNil(object["account_id"])
    }

    func testOptOutWhileOfflineCannotRegisterThePreviouslyQueuedToken() async throws {
        let fixture = try RecoveryFixture()
        let registration = try XCTUnwrap(ApprovalPushRegistration(deviceToken: Data(repeating: 1, count: 32), platform: .apnsSandbox))
        fixture.hub.setApprovalPushRegistration(registration)
        fixture.hub.unregisterApprovalPush(platform: .apnsSandbox)
        fixture.hub.startIdentityRelay()
        let socket = try XCTUnwrap(fixture.sockets.first)
        socket.emit("{\"type\":\"relayAuthResult\",\"status\":\"verified\"}")
        await drainMainQueue()
        XCTAssertFalse(socket.sent.contains { $0.contains("relayPushRegister") })
        XCTAssertEqual(socket.sent.filter { $0.contains("relayPushUnregister") }.count, 1)
    }

    func testARecoveredAppStaysPausedUntilTheUserRequestsReconnect() throws {
        let fixture = try RecoveryFixture(pending: true)
        fixture.hub.startIdentityRelay()
        for _ in 0..<10 { fixture.hub.startIdentityRelay() }
        XCTAssertTrue(fixture.hub.relayIdentityKeyRepairPending)
        XCTAssertTrue(fixture.hub.relayIdentityKeyCanReconnectAfterRepair)
        XCTAssertTrue(fixture.sockets.isEmpty)
        XCTAssertEqual(fixture.reads, [false])
    }

    func testAnAsynchronousKeyLoadFinishesBeforeTheRelaySocketOpens() async throws {
        let fixture = try RecoveryFixture(deferKeyLoad: true)
        fixture.hub.startIdentityRelay()
        for _ in 0..<10 { fixture.hub.startIdentityRelay() }
        XCTAssertTrue(fixture.hub.relayIdentityKeyIsBusy)
        XCTAssertTrue(fixture.sockets.isEmpty)
        await drainMainQueue()
        XCTAssertFalse(fixture.hub.relayIdentityKeyIsBusy)
        XCTAssertEqual(fixture.reads, [false])
        XCTAssertEqual(fixture.sockets.count, 1)
    }

    func testVerificationCannotCompleteANewerPersistedRecoveryOperation() async throws {
        for status in [RelayIdentityProtocol.statusRegistered, RelayIdentityProtocol.statusVerified] {
            let fixture = try RecoveryFixture(pending: true)
            fixture.hub.startIdentityRelay()
            fixture.hub.reconnectAfterRelayIdentityKeyRepair()
            let socket = try XCTUnwrap(fixture.sockets.first)
            let newer = RelayIdentityKeyRepairRecord(astationId: AstationIdentity.shared.id,
                relayURL: fixture.hub.stationRelayUrl)
            XCTAssertTrue(newer.save(to: fixture.defaults))
            socket.emit("{\"type\":\"relayAuthResult\",\"status\":\"\(status)\"}")
            await drainMainQueue()
            XCTAssertTrue(socket.wasCancelled)
            XCTAssertFalse(fixture.hub.identityRelayVerified)
            XCTAssertTrue(fixture.hub.relayIdentityKeyRepairPending)
            XCTAssertTrue(socket.sent.isEmpty)
            XCTAssertEqual(RelayIdentityKeyRepairRecord.load(astationId: newer.astationId,
                relayURL: newer.relayURL, defaults: fixture.defaults), newer)
            fixture.hub.startIdentityRelay()
            fixture.hub.reconnectAfterRelayIdentityKeyRepair()
            XCTAssertEqual(fixture.sockets.count, 1)
        }
    }

    func testVerificationClearsTheRecoveryPauseAndKeepsExistingPairings() async throws {
        let fixture = try RecoveryFixture(pending: true)
        fixture.hub.startIdentityRelay()
        fixture.hub.reconnectAfterRelayIdentityKeyRepair()
        let socket = try XCTUnwrap(fixture.sockets.first)
        XCTAssertTrue(fixture.hub.relayIdentityKeyRepairPending)
        XCTAssertFalse(fixture.hub.identityRelayVerified)
        socket.emit("{\"type\":\"relayAuthResult\",\"status\":\"registered\"}")
        await drainMainQueue()
        XCTAssertTrue(fixture.hub.identityRelayVerified)
        XCTAssertFalse(fixture.hub.relayIdentityKeyRepairPending)
        XCTAssertNil(fixture.defaults.dictionary(forKey: RelayIdentityKeyRepairRecord.defaultsKey))
        let frames = try socket.sent.map { text in
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        }
        // Without a device list the Station requires hosts that cannot be named, so no resync is sent.
        XCTAssertNil(frames.first { $0["type"] as? String == "relaySessions" })
        XCTAssertEqual(fixture.hub.deviceSessionStore.getAllActive().map(\.id), ["existing-pairing"])
    }

    /// Verified while the screen is locked, the device list can't be read and `relaySessions` waits. The next unlock
    /// or list load that can read it sends it once.
    func testASessionsResyncSkippedWhileTheListIsUnreadableGoesOnceItCanBeRead() async throws {
        struct Locked: Error {}
        let fixture = try RecoveryFixture()
        fixture.listGenesis = { throw Locked() }
        fixture.hub.startIdentityRelay()
        let socket = try XCTUnwrap(fixture.sockets.first)
        socket.emit("{\"type\":\"relayAuthResult\",\"status\":\"verified\"}")
        await drainMainQueue()
        XCTAssertTrue(fixture.hub.identityRelayVerified)
        let resyncs = {
            try socket.sent.compactMap { text -> [String: Any]? in
                let frame = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
                return frame["type"] as? String == "relaySessions" ? frame : nil
            }
        }
        XCTAssertTrue(try resyncs().isEmpty)

        let unlocked = Notification.Name("com.apple.screenIsUnlocked")
        fixture.screen.post(name: unlocked, object: nil)
        await drainMainQueue()
        XCTAssertTrue(try resyncs().isEmpty, "still unreadable")

        let genesis = String(repeating: "ab", count: 32)
        fixture.listGenesis = { genesis }
        fixture.screen.post(name: unlocked, object: nil)
        await drainMainQueue()
        let frames = try resyncs()
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames.first?["sessions"] as? [String], ["existing-pairing"])
        XCTAssertEqual((frames.first?["hosts"] as? [String: [String: String]])?["existing-pairing"],
            ["host": "test-atem", "genesis": genesis])

        fixture.screen.post(name: unlocked, object: nil)
        await drainMainQueue()
        XCTAssertEqual(try resyncs().count, 1, "once per skip")
    }

    /// With no device list there is nothing to resync, before or after an unlock.
    func testWithoutADeviceListAnUnlockSendsNoSessionsResync() async throws {
        let fixture = try RecoveryFixture()
        fixture.hub.startIdentityRelay()
        let socket = try XCTUnwrap(fixture.sockets.first)
        socket.emit("{\"type\":\"relayAuthResult\",\"status\":\"verified\"}")
        await drainMainQueue()
        fixture.screen.post(name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
        await drainMainQueue()
        XCTAssertTrue(fixture.hub.identityRelayVerified)
        XCTAssertFalse(socket.sent.contains { $0.contains("relaySessions") })
    }

    func testRejectionKeepsRecoveryPausedWithoutReconnectionLoops() async throws {
        let fixture = try RecoveryFixture(pending: true)
        fixture.hub.startIdentityRelay()
        fixture.hub.reconnectAfterRelayIdentityKeyRepair()
        let socket = try XCTUnwrap(fixture.sockets.first)
        socket.emit("{\"type\":\"relayAuthResult\",\"status\":\"rejected\"}")
        await drainMainQueue()
        fixture.hub.startIdentityRelay()
        XCTAssertTrue(socket.wasCancelled)
        XCTAssertTrue(fixture.hub.relayIdentityKeyRepairPending)
        XCTAssertFalse(fixture.hub.identityRelayVerified)
        XCTAssertEqual(fixture.sockets.count, 1)
        XCTAssertNotNil(fixture.defaults.dictionary(forKey: RelayIdentityKeyRepairRecord.defaultsKey))
    }

    func testOldSocketCallbacksCannotVerifyAReplacementConnection() async throws {
        let fixture = try RecoveryFixture()
        fixture.hub.startIdentityRelay()
        let oldSocket = try XCTUnwrap(fixture.sockets.first)
        fixture.hub.retryRelayIdentityKey()
        XCTAssertEqual(fixture.sockets.count, 2)
        XCTAssertTrue(oldSocket.wasCancelled)
        oldSocket.emit("{\"type\":\"relayAuthResult\",\"status\":\"verified\"}")
        await drainMainQueue()
        XCTAssertFalse(fixture.hub.identityRelayVerified)
        XCTAssertTrue(fixture.sockets[1].sent.isEmpty)
    }

    func testPermanentFailureNeverOpensSocketsOrRetriesOnNetworkEvents() throws {
        let fixture = try RecoveryFixture(loadFailure: .undecodableStoredKey)
        fixture.hub.startIdentityRelay()
        for _ in 0..<10 { fixture.hub.startIdentityRelay() }
        XCTAssertTrue(fixture.sockets.isEmpty)
        XCTAssertEqual(fixture.reads, [false])
        XCTAssertTrue(fixture.hub.relayIdentityKeyCanRepair)
        fixture.loadFailure = nil
        fixture.hub.retryRelayIdentityKey()
        XCTAssertEqual(fixture.reads, [false, true])
        XCTAssertEqual(fixture.sockets.count, 1)
    }

    func testRejectedReadableKeyCanRecoverRelayTrustWithoutReplacingTheKey() async throws {
        let fixture = try RecoveryFixture()
        fixture.hub.startIdentityRelay()
        let socket = try XCTUnwrap(fixture.sockets.first)
        socket.emit("{\"type\":\"relayAuthResult\",\"status\":\"rejected\"}")
        await drainMainQueue()
        XCTAssertFalse(fixture.hub.relayIdentityKeyCanRepair)
        XCTAssertTrue(fixture.hub.relayIdentityKeyCanResetRelayTrust)
        XCTAssertNil(fixture.hub.prepareRelayIdentityTrustReset())
        XCTAssertEqual(fixture.repairs, 0)
        XCTAssertTrue(socket.wasCancelled)
        XCTAssertTrue(fixture.hub.relayIdentityKeyRepairPending)
        fixture.hub.startIdentityRelay()
        XCTAssertEqual(fixture.sockets.count, 1)
        fixture.hub.reconnectAfterRelayIdentityKeyRepair()
        XCTAssertEqual(fixture.sockets.count, 2)
    }

    func testHealthyKeyCannotStartARepairOrRelayTrustReset() throws {
        let fixture = try RecoveryFixture()
        fixture.hub.startIdentityRelay()
        XCTAssertFalse(fixture.hub.relayIdentityKeyCanResetRelayTrust)
        XCTAssertEqual(fixture.hub.prepareRelayIdentityTrustReset(), .repairNotNeeded)
        fixture.hub.repairRelayIdentityKey { XCTAssertEqual($0, .repairNotNeeded) }
        XCTAssertEqual(fixture.repairs, 0)
        XCTAssertNil(fixture.defaults.dictionary(forKey: RelayIdentityKeyRepairRecord.defaultsKey))
    }

    func testRepairSavesItsPauseBeforeKeyMutationAndRetainsPairings() throws {
        let fixture = try RecoveryFixture(loadFailure: .undecodableStoredKey)
        fixture.hub.startIdentityRelay()
        var completed = false
        fixture.hub.repairRelayIdentityKey { failure in XCTAssertNil(failure); completed = true }
        XCTAssertTrue(completed)
        XCTAssertEqual(fixture.repairs, 1)
        XCTAssertTrue(fixture.recordWasSavedBeforeRepair)
        XCTAssertTrue(fixture.hub.relayIdentityKeyRepairPending)
        XCTAssertTrue(fixture.sockets.isEmpty)
        XCTAssertEqual(fixture.hub.deviceSessionStore.getAllActive().map(\.id), ["existing-pairing"])
    }

    func testFailureToPersistThePausePreventsKeyMutation() throws {
        let fixture = try RecoveryFixture(loadFailure: .undecodableStoredKey, unsavable: true)
        fixture.hub.startIdentityRelay()
        var completed = false
        fixture.hub.repairRelayIdentityKey { failure in XCTAssertEqual(failure, .repairStateUnavailable); completed = true }
        XCTAssertTrue(completed)
        XCTAssertEqual(fixture.repairs, 0)
        XCTAssertTrue(fixture.sockets.isEmpty)
    }

    func testFailedAtomicRepairClearsOnlyItsPauseAndLeavesConnectionsStopped() throws {
        let fixture = try RecoveryFixture(loadFailure: .undecodableStoredKey)
        fixture.repairFailure = .keychain(errSecAuthFailed)
        fixture.hub.startIdentityRelay()
        fixture.hub.repairRelayIdentityKey { XCTAssertEqual($0, .keychain(errSecAuthFailed)) }
        XCTAssertFalse(fixture.hub.relayIdentityKeyRepairPending)
        XCTAssertNil(fixture.defaults.dictionary(forKey: RelayIdentityKeyRepairRecord.defaultsKey))
        XCTAssertTrue(fixture.sockets.isEmpty)
        XCTAssertEqual(fixture.hub.deviceSessionStore.getAllActive().map(\.id), ["existing-pairing"])
    }

    func testFailedSecondRepairPreservesAnExistingRecoveryPause() throws {
        let fixture = try RecoveryFixture(pending: true, loadFailure: .undecodableStoredKey)
        fixture.repairFailure = .keychain(errSecAuthFailed)
        fixture.hub.startIdentityRelay()
        fixture.hub.repairRelayIdentityKey { XCTAssertEqual($0, .keychain(errSecAuthFailed)) }
        XCTAssertTrue(fixture.hub.relayIdentityKeyRepairPending)
        XCTAssertNotNil(fixture.defaults.dictionary(forKey: RelayIdentityKeyRepairRecord.defaultsKey))
        fixture.loadFailure = nil
        fixture.hub.retryRelayIdentityKey()
        fixture.hub.startIdentityRelay()
        XCTAssertTrue(fixture.sockets.isEmpty)
        XCTAssertTrue(fixture.hub.relayIdentityKeyCanReconnectAfterRepair)
    }

    func testAnUnlockPushForAnotherAccountOrThatDoesntVerifyStartsNothing() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("native-remote/Tests/AstationRemoteTests/Fixtures/custody-v1.json")
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var object = try XCTUnwrap((root["unlock_hints"] as? [[String: Any]])?.first?["object"] as? [String: Any])
        let foreign = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        var body = try XCTUnwrap(object["body"] as? [String: Any])
        body["account_id"] = AstationIdentity.shared.id
        object["body"] = body
        let unverified = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)

        let fixture = try RecoveryFixture()
        XCTAssertTrue(fixture.hub.handleUnlockPush(["r9_hint": foreign]), "an unlock hint, for another account")
        XCTAssertTrue(fixture.hub.handleUnlockPush(["r9_hint": unverified]), "this account's, but no custodian accepts it")
        XCTAssertFalse(fixture.hub.handleUnlockPush(["r9_hint": "{}"]))
        XCTAssertTrue(fixture.sockets.isEmpty, "the relay starts only for an accepted hint")
    }
}
