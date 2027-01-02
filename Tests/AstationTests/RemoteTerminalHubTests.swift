import CryptoKit
import AppKit
import enum AtemClient.AtemError
import class AtemClient.MembershipLog
import AstationRemote
import XCTest
@testable import Menubar

final class TerminalHubSocket: IdentityRelaySocket, @unchecked Sendable {
    var sent: [[String: Any]] = []
    var closeCode = URLSessionWebSocketTask.CloseCode.invalid
    var closeReason: Data?
    var cancelCount = 0
    private var receiver: ((Result<URLSessionWebSocketTask.Message, Error>) -> Void)?
    func resume() {}
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        self.closeCode = closeCode
        closeReason = reason
        cancelCount += 1
    }
    func send(_ message: URLSessionWebSocketTask.Message, completionHandler: @escaping @Sendable (Error?) -> Void) {
        if case .string(let text) = message,
           let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] { sent.append(object) }
        completionHandler(nil)
    }
    func receive(completionHandler: @escaping @Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void) { receiver = completionHandler }
    func emit(_ object: [String: Any]) throws {
        let text = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        let callback = receiver
        receiver = nil
        callback?(.success(.string(text)))
    }
    func fail() {
        let callback = receiver
        receiver = nil
        callback?(.failure(NSError(domain: NSPOSIXErrorDomain, code: 54)))
    }
}

@MainActor
final class TerminalHubSockets {
    var identity: [TerminalHubSocket] = []
    let pairing = TerminalHubSocket()
    var current: TerminalHubSocket { identity.last ?? pairing }
    func makeIdentity() -> TerminalHubSocket {
        let socket = TerminalHubSocket()
        identity.append(socket)
        return socket
    }
}

@MainActor
final class TerminalHubFixture {
    let sockets = TerminalHubSockets()
    var socket: TerminalHubSocket { sockets.current }
    let workspaceNotifications = NotificationCenter()
    let screenNotifications = NotificationCenter()
    let directory: URL
    let defaults: UserDefaults
    let suite = "Astation.terminal-hub.\(UUID().uuidString)"
    let hub: AstationHubManager
    let identity: AtemE2EIdentity
    let identityStorage = TestAtemStorage()
    let deviceSigning = Curve25519.Signing.PrivateKey()
    let unlockSigning = Curve25519.Signing.PrivateKey()
    var session: SessionInfo
    private(set) var deviceId = "selected-host"
    var generation = UUID().uuidString
    var clientId: String { "relay-" + deviceId }
    var terminalFrames: [[String: Any]] {
        socket.sent.filter { ($0["payload"] as? [String: Any])?["type"] as? String == "terminal" }
    }
    var challenges: [String] {
        socket.sent.compactMap { object in
            guard let payload = object["payload"] as? [String: Any],
                  let data = payload["data"] as? [String: Any], data["status"] as? String == "auth_required"
            else { return nil }
            return (data["data"] as? [String: String])?["challenge"]
        }
    }

    init(verified: Bool = true,
         prepareR9Channel: (@MainActor (AtemSessionContext) throws -> (MembershipLog, AstationChannelSigner))? = nil,
         stationRouteCodec: RemoteStationRoute.Codec? = nil,
         loadStationRouteAnchor: @escaping @MainActor (String) throws -> RemoteStationRoute.Anchor? = { _ in nil },
         stationConnector: StationHostChannels.Connector? = nil) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let sessions = SessionStore(storageURL: directory.appendingPathComponent("sessions.json"))
        session = sessions.create(hostname: "Host", atemId: deviceId)
        let key = RelayIdentityKey(softwareKey: P256.Signing.PrivateKey())
        let manager = RelayIdentityKeyManager(loadKey: { _ in key }, perform: { $0() }, deliver: { $0() }, schedule: { _, _ in })
        let sockets = self.sockets
        identity = AtemE2EIdentity(storage: identityStorage, crypto: TestAtemCryptography(), remembers: 0)
        if verified { try Self.verify(deviceId, identity, signing: deviceSigning, unlock: unlockSigning) }
        let journal = AtemSessionJournal()
        hub = AstationHubManager(skipProjectLoad: true, deviceSessionStore: sessions,
            relayIdentityKeyManager: manager, relayIdentityRepairDefaults: defaults,
            atemE2EIdentity: identity, sessionJournal: journal, makeIdentityRelayTask: { _ in sockets.makeIdentity() },
            makePairingRelayTask: { _ in sockets.pairing }, workspaceNotifications: workspaceNotifications,
            screenNotifications: screenNotifications, prepareR9Channel: prepareR9Channel, stationRouteCodec: stationRouteCodec, loadStationRouteAnchor: loadStationRouteAnchor,
            stationConnector: stationConnector)
    }

    private static func verify(_ deviceId: String, _ identity: AtemE2EIdentity, signing: Curve25519.Signing.PrivateKey,
                               unlock: Curve25519.Signing.PrivateKey) throws {
        let keys = try identity.verificationKeys(nonce: Data(repeating: 1, count: 32))
        try identity.markRecoverySaved(signingPublicKey: keys.signPub)
        _ = try identity.completeVerification(account: AstationIdentity.shared.id, deviceId: deviceId,
            reveal: AtemVerifyReveal(devicePub: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation,
                deviceSignPub: signing.publicKey.rawRepresentation,
                unlockAuthPub: unlock.publicKey.rawRepresentation,
                nonce: Data(repeating: 2, count: 32)),
            transcript: Data(repeating: 3, count: 32), expectedSigningKey: keys.signPub, keys: nil)
    }

    /// Later calls act as another paired host on the same relay socket.
    func selectHost(_ id: String, verified: Bool = true) throws {
        deviceId = id
        generation = UUID().uuidString
        session = hub.deviceSessionStore.create(hostname: "Host", atemId: id)
        if verified { try Self.verify(id, identity, signing: deviceSigning, unlock: unlockSigning) }
    }

    func drain() async {
        for _ in 0..<4 { await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } } }
    }

    func start() async throws {
        hub.startIdentityRelay()
        try socket.emit(["type": "relayAuthResult", "status": "verified"])
        await drain()
    }

    func authenticate() async throws {
        try emit(.statusUpdate(status: "hello", data: ["hostname": "Host"]))
        await drain()
        try await prove(challenge: XCTUnwrap(challenges.last))
    }

    func prove(challenge: String) async throws {
        let proof = DeviceAuthentication.proof(token: session.token, challenge: challenge,
            astationId: AstationIdentity.shared.id, atemId: deviceId, sessionId: session.id)
        try emit(.statusUpdate(status: "auth", data: ["atem_id": deviceId, "session_id": session.id, "proof": proof]))
        await drain()
    }

    func emit(_ message: AstationMessage) throws {
        try socket.emit(["atem_id": deviceId, "connection_id": generation,
            "payload": JSONSerialization.jsonObject(with: JSONEncoder().encode(message))])
    }

    var sessionFrames: [[String: Any]] {
        socket.sent.compactMap { $0["payload"] as? [String: Any] }.filter { $0["type"] as? String == "session" }
    }



    func revokeVerification() throws {
        try identity.revokeDevice(account: AstationIdentity.shared.id, deviceId: deviceId)
    }

    deinit {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }
}

@MainActor
final class RemoteTerminalHubTests: XCTestCase {
    /// Offers once. A failed write leaves it uncertain, as the control reminders are.
    private final class Reminders {
        private var offered: Bool
        private(set) var uncertain = false
        private let persist: () throws -> Void

        init(offered: Bool, persist: @escaping () throws -> Void) { (self.offered, self.persist) = (offered, persist) }

        func offer() throws -> Bool {
            guard !offered else { return false }
            do { try persist() } catch { uncertain = true; throw error }
            offered = true
            return true
        }
    }

    func testReminderReloadAfterAnUncertainWriteUsesTheDurableOffer() throws {
        for committedBeforeError in [false, true] {
            var cache = ReminderCache<Reminders>()
            var saved = false, locked = false, failWrite = true, opens = 0
            weak var previous: Reminders?
            func poll() throws -> Bool {
                let book = try cache.book(for: "account", isUncertain: { $0.uncertain }) {
                    XCTAssertNil(previous, "The previous book must release the store before it is reopened.")
                    opens += 1
                    if locked { throw RemoteRecoveryStoreError.locked }
                    return Reminders(offered: saved) {
                        if !failWrite || committedBeforeError { saved = true }
                        if failWrite { throw RemoteRecoveryStoreError.changed }
                    }
                }
                previous = book
                return try book.offer()
            }

            XCTAssertThrowsError(try poll())
            locked = true
            XCTAssertThrowsError(try poll())
            locked = false
            failWrite = false
            XCTAssertEqual(try poll(), !committedBeforeError)
            XCTAssertFalse(try poll())
            XCTAssertEqual(opens, 3)
        }
    }

    func testAPausedTaskIsToldOnceAndItsBannerGoesOnceDecided() throws {
        _ = NSApplication.shared
        let suite = "paused-tasks-\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let notifications = ApprovalNotifications(defaults: defaults, platform: nil, register: { _ in }, unregister: { _ in }, open: { _ in })
        func task(_ id: String, n: UInt64 = 4, schedule: String? = nil) -> ActivityEntry {
            ActivityEntry(seq: 1, id: id, kind: .task, from: "host:truck", host: "genie", status: .paused, n: n, createdAt: Date(timeIntervalSince1970: 1),
                schedule: schedule)
        }
        func update(_ tasks: [ActivityEntry]) { notifications.pausedTasksChanged(tasks) { $0 } }
        let first = task("t1"), second = task("t2")
        update([task("t0", schedule: "s1")])
        XCTAssertNil(NSApplication.shared.windows.first { $0.identifier?.rawValue == "pausedTaskBanner" && $0.isVisible }, "a schedule's run has its own")
        update([first, second])
        let panel = try XCTUnwrap(NSApplication.shared.windows.first { $0.identifier?.rawValue == "pausedTaskBanner" && $0.isVisible })
        defer { panel.orderOut(nil) }
        update([first])
        XCTAssertTrue(panel.isVisible, "it shows the first, which still waits")
        update([])
        XCTAssertFalse(panel.isVisible)
        update([first, second])
        XCTAssertFalse(panel.isVisible, "told already")
        update([task("t1", n: 6)])
        XCTAssertTrue(panel.isVisible, "paused again after it went on")
        NotificationCenter.default.post(name: .accountLoginChanged, object: nil)
        XCTAssertFalse(panel.isVisible)

        notifications.setInAppEnabled(false)
        update([task("t3")])
        XCTAssertFalse(panel.isVisible, "in-app alerts are off")
    }

    func testASignInThatEndedStaysOnScreenUntilTheOwnerActs() throws {
        _ = NSApplication.shared
        let suite = "sign-in-\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let notifications = ApprovalNotifications(defaults: defaults, platform: nil, register: { _ in }, unregister: { _ in }, open: { _ in })
        var shown: [NSWindow] { NSApplication.shared.windows.filter { $0.identifier?.rawValue == "signInBanner" && $0.isVisible } }
        notifications.signInEnded(false)
        XCTAssertTrue(shown.isEmpty)
        notifications.signInEnded(true)
        XCTAssertEqual(shown.count, 1)
        XCTAssertEqual(shown.first?.frame.width, 368)
        NotificationCenter.default.post(name: .accountLoginChanged, object: nil)
        XCTAssertEqual(shown.count, 1, "the account's other alerts go")
        notifications.signInEnded(false)
        XCTAssertTrue(shown.isEmpty, "signed in again")

        notifications.signInEnded(true)
        notifications.setInAppEnabled(false)
        XCTAssertTrue(shown.isEmpty)
        notifications.signInEnded(true)
        XCTAssertTrue(shown.isEmpty, "in-app alerts are off")
    }

    func testTheSignInAlertsButtons() async throws {
        var presses: [String] = []
        let page = HostedPage(SignInBannerView(signIn: { presses.append("sign in") }, dismiss: { presses.append("close") }), width: 368, height: 160)
        defer { page.close() }
        await page.wait { page.texts.contains("Sign In") }
        XCTAssertTrue(page.texts.contains("Sign in to see your hosts and agents. Until then they can’t ask you for anything on this Mac."))
        try page.press("Sign In")
        XCTAssertEqual(presses, ["sign in"])
    }

    func testUnsupportedHostIsHiddenWithoutLosingItsPairingOrFallingBack() async throws {
        let f = try TerminalHubFixture()
        try await f.start(); try await f.authenticate()
        let client = try XCTUnwrap(f.hub.sessionClient(for: f.clientId))
        client.channelFailed("Upgrade Atem", kind: .unsupported)
        XCTAssertTrue(client.unsupportedVersion)
        XCTAssertTrue(f.hub.supportedAtemClients.isEmpty)
        XCTAssertNil(f.hub.routeToFocusedAtem())
        XCTAssertEqual(f.hub.connectedClients.count, 1)
        XCTAssertTrue(f.sessionFrames.isEmpty)
    }

    func testSignedOutPairingNeverCreatesAnOnlineAtem() async throws {
        let f = try TerminalHubFixture()
        f.hub.connectToRelay(code: "ABCD-2345")
        await f.drain()
        XCTAssertTrue(f.hub.connectedClients.isEmpty)
        XCTAssertTrue(f.hub.agentsByClientId.isEmpty)
        XCTAssertTrue(f.hub.sessionStatusByClientId.isEmpty)
        XCTAssertEqual(f.hub.pairingState, .failed("Sign in to Agora.Build before pairing Atem."))
        XCTAssertTrue(f.socket.sent.isEmpty)
        XCTAssertTrue(f.sessionFrames.isEmpty)
        f.socket.fail()
        await f.drain()
        XCTAssertTrue(f.hub.connectedClients.isEmpty)
    }

    func testVerificationCannotFallBackWhenR9MembershipIsUnavailable() async throws {
        let f = try TerminalHubFixture()
        try await f.start(); try await f.authenticate()
        let route = AtemVerificationRoute(clientId: f.clientId, connectionId: f.generation,
            deviceId: f.deviceId, deviceName: "Host")
        f.hub.remoteVerificationDidComplete(on: route)
        await f.drain()
        XCTAssertTrue(f.sessionFrames.isEmpty)
        XCTAssertEqual(f.hub.sessionStatusByClientId[f.clientId]?.phase, .failed)
        XCTAssertTrue(f.hub.sessionStatusByClientId[f.clientId]?.message.contains("r9") == true)
        XCTAssertEqual(f.socket.cancelCount, 0)
    }

    func testVerificationCompletionCannotRetryAStaleOrRevokedLink() async throws {
        let f = try TerminalHubFixture()
        try await f.start(); try await f.authenticate()
        var refusal = AtemSessionMessage(op: "error"); refusal.code = "unauthorized"
        try f.emit(.session(refusal)); await f.drain()
        for route in [
            AtemVerificationRoute(clientId: f.clientId, connectionId: "stale", deviceId: f.deviceId, deviceName: "Host"),
            AtemVerificationRoute(clientId: f.clientId, connectionId: f.generation, deviceId: "other", deviceName: "Host")
        ] { f.hub.remoteVerificationDidComplete(on: route) }
        XCTAssertTrue(f.sessionFrames.isEmpty)
        try f.revokeVerification()
        f.hub.remoteVerificationDidComplete(on: AtemVerificationRoute(clientId: f.clientId, connectionId: f.generation,
            deviceId: f.deviceId, deviceName: "Host"))
        XCTAssertTrue(f.sessionFrames.isEmpty)
        XCTAssertEqual(f.socket.cancelCount, 0)
    }

    func testPlaintextWelcomeAndRefusalNeverOpenAChannelOrReconnectTheSocket() async throws {
        let f = try TerminalHubFixture()
        try await f.start(); try await f.authenticate()
        let client = try XCTUnwrap(f.hub.sessionClient(for: f.clientId))
        var refusal = AtemSessionMessage(op: "error"); refusal.code = "unauthorized"
        try f.emit(.session(refusal))
        await f.drain()
        XCTAssertNil(client.welcome)
        XCTAssertFalse(client.hasRegistrySnapshot)
        XCTAssertEqual(f.socket.cancelCount, 0)
        XCTAssertTrue(f.sessionFrames.isEmpty)
    }

    func testSleepWakeClosesTransportAndNeverRestoresAPlaintextSession() async throws {
        let f = try TerminalHubFixture()
        try await f.start(); try await f.authenticate()
        let oldContext = try XCTUnwrap(f.hub.sessionContext(for: f.clientId))
        let oldSocket = f.socket
        f.workspaceNotifications.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertNil(f.hub.sessionContext(for: f.clientId))
        XCTAssertEqual(oldSocket.cancelCount, 1)
        f.hub.startIdentityRelay()
        XCTAssertEqual(f.sockets.identity.count, 1)
        f.workspaceNotifications.post(name: NSWorkspace.didWakeNotification, object: nil)
        f.workspaceNotifications.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertEqual(f.sockets.identity.count, 2)
        try oldSocket.emit(["type": "relayAuthResult", "status": "verified"])
        await f.drain()
        XCTAssertNil(f.hub.sessionContext(for: f.clientId))
        try await f.start(); try await f.authenticate()
        let current = try XCTUnwrap(f.hub.sessionContext(for: f.clientId))
        XCTAssertEqual(oldContext.route, current.route)
        XCTAssertNotEqual(oldContext.transportGeneration, current.transportGeneration)
        XCTAssertTrue(f.sessionFrames.isEmpty)
        XCTAssertNil(f.hub.sessionClient(for: f.clientId)?.welcome)
    }

    func testForgedChannelOnUnknownRouteCannotReachTerminalOrChat() async throws {
        let f = try TerminalHubFixture()
        try await f.start(); try await f.authenticate()
        var delivered = 0
        f.hub.terminalMessageHandler = { _, _ in delivered += 1 }
        try f.socket.emit(["atem_id": f.deviceId, "connection_id": f.generation,
            "payload": ["type":"channel", "event":"frame", "channel":"unknown", "frame":["ch":"atem-ch1", "op":"record", "ct":"forged"]]])
        await f.drain()
        XCTAssertEqual(delivered, 0)
        XCTAssertNil(f.hub.sessionClient(for: f.clientId)?.welcome)
        XCTAssertTrue(f.sessionFrames.isEmpty)
    }

    func testPairingWithOnlineHostNeverCreatesPairingRoomRowOrAnotherHello() async throws {
        let f = try TerminalHubFixture()
        try await f.start(); try await f.authenticate()
        _ = try XCTUnwrap(f.hub.sessionClient(for: f.clientId))
        let before = f.sessionFrames.count
        f.hub.connectToRelay(code: "ABCD-2345"); await f.drain()
        XCTAssertEqual(f.hub.connectedClients.map(\.id), [f.clientId])
        XCTAssertEqual(f.sessionFrames.count, before)
        XCTAssertNil(f.hub.sessionStatusByClientId["relay-ABCD-2345"])
        f.sockets.pairing.fail(); await f.drain()
        XCTAssertEqual(f.hub.connectedClients.map(\.id), [f.clientId])
        XCTAssertEqual(f.sessionFrames.count, before)
    }

    func testRetryAfterARefusalAuthenticatesOnAFreshRelaySocket() async throws {
        let f = try TerminalHubFixture()
        try await f.start(); try await f.authenticate()
        let old = f.socket
        let client = try XCTUnwrap(f.hub.sessionClient(for: f.clientId))
        var refusal = AtemSessionMessage(op: "error"); refusal.code = "unauthorized"
        client.receive(refusal, from: try XCTUnwrap(f.hub.sessionContext(for: f.clientId)).route)
        client.refresh(); await f.drain()
        XCTAssertEqual(old.cancelCount, 1)
        XCTAssertEqual(f.sockets.identity.count, 2)
        XCTAssertNil(f.hub.sessionContext(for: f.clientId))
    }

    func testDelayedSessionMessagesRecheckPairingAndVerificationBeforeDispatch() async throws {
        for revokeIdentity in [false, true] {
            let f = try TerminalHubFixture()
            try await f.start(); try await f.authenticate()
            var delivered = 0
            f.hub.sessionMessageHandler = { _, _ in delivered += 1 }
            _ = f.hub.handleMessage(.session(AtemSessionMessage(op: "list")), from: f.clientId, relayConnectionId: f.generation)
            if revokeIdentity { try f.revokeVerification() }
            else { f.hub.deviceSessionStore.delete(sessionId: f.session.id) }
            await f.drain()
            XCTAssertEqual(delivered, 0)
        }
    }

    func testSessionDispatchPinsAuthenticatedGenerationAndRejectsReconnectRace() async throws {
        let f = try TerminalHubFixture()
        try await f.start(); try await f.authenticate()
        var routes: [RemoteTerminalConnection] = []
        f.hub.sessionMessageHandler = { _, route in routes.append(route) }
        let old = try XCTUnwrap(f.hub.sessionContext(for: f.clientId))
        _ = f.hub.handleMessage(.session(AtemSessionMessage(op: "list")), from: f.clientId, relayConnectionId: "spoofed")
        await f.drain()
        XCTAssertTrue(routes.isEmpty)
        _ = f.hub.handleMessage(.session(AtemSessionMessage(op: "list")), from: f.clientId, relayConnectionId: f.generation)
        f.socket.fail()
        await f.drain()
        // A message delivered before disconnect is harmless; no later work can
        // inherit the replacement connection's identity or authorization.
        XCTAssertTrue(routes.allSatisfy { $0 == old.route })
        f.generation = UUID().uuidString
        try await f.start(); try await f.authenticate()
        let current = try XCTUnwrap(f.hub.sessionContext(for: f.clientId))
        XCTAssertNotEqual(old.route, current.route)
        XCTAssertFalse(f.hub.sendSessionMessage(AtemSessionMessage(op: "hello"), to: old.route))
        _ = f.hub.handleMessage(.session(AtemSessionMessage(op: "list")), from: f.clientId, relayConnectionId: old.route.connectionId)
        await f.drain()
        XCTAssertFalse(routes.contains(current.route))
    }

    func testRetiredBrowserFramesAreOutsideTheNativeProtocol() {
        let frame = Data(#"{"type":"browserChat","data":{"sessionId":"sample","nonce":"sample","sequence":1,"body":"sample","mac":"sample"}}"#.utf8)
        XCTAssertThrowsError(try AstationMessage.decodePacket(frame))
    }

    func testVerificationRevocationFencesDelayedFramesAndReconnectedSessionTokens() async throws {
        let f = try TerminalHubFixture()
        try await f.start()
        try await f.authenticate()
        let route = try XCTUnwrap(f.hub.terminalConnection(for: f.clientId))
        var delivered = false
        f.hub.terminalMessageHandler = { _, _ in delivered = true }
        try f.emit(.terminal(.sessions([])))
        try f.revokeVerification()
        await f.drain()
        XCTAssertFalse(delivered)
        XCTAssertFalse(f.hub.sendTerminalMessage(.list, to: route))
        XCTAssertEqual(f.hub.remoteAccessBlockReason(for: f.clientId), .verificationRequired)
        f.generation = UUID().uuidString
        try await f.authenticate()
        XCTAssertNil(f.hub.terminalConnection(for: f.clientId), "a valid session token does not restore revoked safety-code verification")
    }

    func testAuthenticatedButUnverifiedHostCannotReadOrControlRemotely() async throws {
        let f = try TerminalHubFixture(verified: false)
        try await f.start()
        try await f.authenticate()
        XCTAssertNil(f.hub.terminalConnection(for: f.clientId))
        XCTAssertEqual(f.hub.remoteAccessBlockReason(for: f.clientId), .verificationRequired)
        var delivered = false
        f.hub.terminalMessageHandler = { _, _ in delivered = true }
        try f.emit(.terminal(.sessions([])))
        let before = f.socket.sent.count
        f.hub.requestAgentList(from: f.clientId)
        await f.drain()
        XCTAssertFalse(delivered)
        XCTAssertEqual(f.socket.sent.count, before)
    }

    func testUnreadableVerifiedIdentityImmediatelyBlocksExistingRemoteRoute() async throws {
        let f = try TerminalHubFixture()
        try await f.start()
        try await f.authenticate()
        let route = try XCTUnwrap(f.hub.terminalConnection(for: f.clientId))
        var delivered = false
        f.hub.terminalMessageHandler = { _, _ in delivered = true }
        try f.emit(.terminal(.sessions([])))
        f.identityStorage.failRead = true
        await f.drain()
        XCTAssertFalse(delivered)
        XCTAssertEqual(f.hub.remoteAccessBlockReason(for: f.clientId), .identityUnavailable)
        XCTAssertFalse(f.hub.sendTerminalMessage(.list, to: route))
    }

    func testAHostThatConnectedWhileLockedGetsItsSessionAtUnlock() async throws {
        let f = try TerminalHubFixture()
        try await f.start()
        f.identityStorage.failRead = true
        try await f.authenticate()
        XCTAssertNil(f.hub.sessionStatusByClientId[f.clientId], "verification is unreadable while locked")
        f.identityStorage.failRead = false
        f.screenNotifications.post(name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
        await f.drain()
        XCTAssertNotNil(f.hub.sessionStatusByClientId[f.clientId], "the session starts as it would have at connect")
        let client = try XCTUnwrap(f.hub.sessionClient(for: f.clientId))
        f.screenNotifications.post(name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
        await f.drain()
        XCTAssertTrue(f.hub.sessionClient(for: f.clientId) === client, "a later unlock keeps the session it has")
    }

    func testAnIdentityStillUnreadableAtUnlockStartsTheSessionOnARetry() async throws {
        let f = try TerminalHubFixture()
        try await f.start()
        f.identityStorage.failRead = true
        try await f.authenticate()
        f.screenNotifications.post(name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
        await f.drain()
        XCTAssertNil(f.hub.sessionStatusByClientId[f.clientId], "the identity is still unreadable")
        f.identityStorage.failRead = false
        for _ in 0..<30 where f.hub.sessionStatusByClientId[f.clientId] == nil {
            try await Task.sleep(nanoseconds: 100_000_000)
            await f.drain()
        }
        XCTAssertNotNil(f.hub.sessionStatusByClientId[f.clientId], "a retry starts the session once the identity reads")
    }

    func testConnectionsAndTerminalShareOneR9ClientAndNeverSendPlaintextHello() async throws {
        let f = try TerminalHubFixture()
        try await f.start()
        try await f.authenticate()
        let client = try XCTUnwrap(f.hub.sessionClient(for: f.clientId))
        for _ in 0..<3 {
            XCTAssertTrue(f.hub.sessionClient(for: f.clientId) === client)
            client.start()
        }
        await f.drain()
        XCTAssertTrue(f.sessionFrames.isEmpty)
        XCTAssertTrue(f.terminalFrames.isEmpty)
        XCTAssertNil(client.welcome)
    }

    func testNoAgentTrafficIsSentOnTheRelayOutsideAChannel() async throws {
        let f = try TerminalHubFixture()
        try await f.start(); try await f.authenticate()
        let before = f.socket.sent.count
        f.hub.sendToRelayClient(.session(AtemSessionMessage(op: "error")), clientId: f.clientId)
        f.hub.sendToRelayClient(.agentChat(AgentChatWire(op: "open", conversationId: "conversation", agentId: "agent")),
            clientId: f.clientId)
        f.hub.sendToRelayClient(.terminal(.list), clientId: f.clientId)
        XCTAssertEqual(f.socket.sent.count, before)
    }

    func testStaleTargetExplainsHowToPinALegacyHost() {
        let error = AtemError.Channel(code: "stale_target", detail: "stale_target")
        let message = AstationR9Connection.connectionFailureMessage(error)
        XCTAssertTrue(message.contains("atem status"))
        XCTAssertTrue(message.contains("atem pair verify"))
    }

    func testMembershipRefreshCapturesAccountStateBeforeReturningToTheCaller() async throws {
        let f = try TerminalHubFixture()
        try await f.start(); try await f.authenticate()
        let client = try XCTUnwrap(f.hub.sessionClient(for: f.clientId))
        let context = try XCTUnwrap(client.context)
        f.hub.refreshNativeSessionMembership(context)
        // This fixture has no account membership. Its read must finish inline,
        // rather than racing the next account operation in a deferred Task.
        XCTAssertEqual(client.phase, .failed)
        XCTAssertTrue(client.status.contains("account membership is unavailable"))
        XCTAssertTrue(f.sessionFrames.isEmpty)
        XCTAssertEqual(f.sockets.identity.count, 1, "Membership refresh must not replace the relay socket")
    }

    func testConsoleNeverSends() async throws {
        let f = try TerminalHubFixture()
        try await f.start(); try await f.authenticate()
        let before = f.socket.sent.count
        XCTAssertFalse(f.hub.sendCommandToClient("private command", action: "shell", clientId: f.clientId))
        XCTAssertEqual(f.socket.sent.count, before)
    }

    func testRestoredRelayConnectionRequestsProofWithoutHelloAndRacingHelloKeepsProofValid() async throws {
        let f = try TerminalHubFixture()
        try await f.start()
        try f.socket.emit(["atem_id": f.deviceId, "connection_id": f.generation, "relay_event": "connected"])
        await f.drain()
        let challenge = try XCTUnwrap(f.challenges.last)
        XCTAssertTrue(f.hub.connectedClients.isEmpty)
        XCTAssertNil(f.hub.terminalConnection(for: f.clientId))
        try f.emit(.statusUpdate(status: "hello", data: ["hostname": "Host"]))
        await f.drain()
        XCTAssertEqual(f.challenges, [challenge, challenge])
        try await f.prove(challenge: challenge)
        XCTAssertNotNil(f.hub.terminalConnection(for: f.clientId))
        try f.socket.emit(["atem_id": f.deviceId, "connection_id": f.generation, "relay_event": "connected"])
        await f.drain()
        XCTAssertEqual(f.challenges.count, 2)
        XCTAssertNotNil(f.hub.terminalConnection(for: f.clientId))
    }

    func testAstationOnlyReconnectRequiresFreshProofForUnchangedAtemSocket() async throws {
        let f = try TerminalHubFixture()
        try await f.start()
        try await f.authenticate()
        let oldRoute = try XCTUnwrap(f.hub.terminalConnection(for: f.clientId))
        let oldChallenge = try XCTUnwrap(f.challenges.last)
        f.socket.fail()
        await f.drain()
        XCTAssertNil(f.hub.terminalConnection(for: f.clientId))
        try await f.start()
        try f.socket.emit(["atem_id": f.deviceId, "connection_id": f.generation, "relay_event": "connected"])
        await f.drain()
        let newChallenge = try XCTUnwrap(f.challenges.last)
        XCTAssertNotEqual(newChallenge, oldChallenge)
        XCTAssertFalse(f.hub.sendTerminalMessage(.list, to: oldRoute))
        try await f.prove(challenge: oldChallenge)
        XCTAssertNil(f.hub.terminalConnection(for: f.clientId))
        try await f.prove(challenge: newChallenge)
        XCTAssertNotNil(f.hub.terminalConnection(for: f.clientId))
    }

    func testVerifiedTransportStillRejectsPlaintextTerminalAndChatTraffic() async throws {
        let f = try TerminalHubFixture()
        var received = 0
        f.hub.terminalMessageHandler = { _, _ in received += 1 }
        try await f.start(); try await f.authenticate()
        let route = try XCTUnwrap(f.hub.terminalConnection(for: f.clientId))
        try f.emit(.terminal(.sessions([])))
        await f.drain()
        XCTAssertEqual(received, 0)
        XCTAssertFalse(f.hub.sendTerminalMessage(.list, to: route))
        XCTAssertTrue(f.terminalFrames.isEmpty)
    }

    func testDisconnectAndReplacementNeverRestoreAnUnencryptedTerminalRoute() async throws {
        let f = try TerminalHubFixture()
        try await f.start(); try await f.authenticate()
        let old = try XCTUnwrap(f.hub.terminalConnection(for: f.clientId))
        try f.socket.emit(["atem_id": f.deviceId, "connection_id": f.generation, "relay_event": "disconnected"])
        await f.drain()
        XCTAssertFalse(f.hub.sendTerminalMessage(.list, to: old))
        f.generation = UUID().uuidString
        try await f.authenticate()
        let current = try XCTUnwrap(f.hub.terminalConnection(for: f.clientId))
        XCTAssertNotEqual(current, old)
        XCTAssertFalse(f.hub.sendTerminalMessage(.list, to: old))
        XCTAssertFalse(f.hub.sendTerminalMessage(.list, to: current))
        XCTAssertTrue(f.terminalFrames.isEmpty)
    }

    func testRevokedPairingCannotKeepSendingOrReceivingThroughLiveRelay() async throws {
        let f = try TerminalHubFixture()
        try await f.start()
        try await f.authenticate()
        let route = try XCTUnwrap(f.hub.terminalConnection(for: f.clientId))
        var delivered = 0
        f.hub.terminalMessageHandler = { _, _ in delivered += 1 }
        try f.emit(.terminal(.sessions([])))
        f.hub.deviceSessionStore.delete(sessionId: f.session.id)
        await f.drain()
        XCTAssertEqual(delivered, 0)
        XCTAssertNil(f.hub.terminalConnection(for: f.clientId))
        XCTAssertFalse(f.hub.sendTerminalMessage(.list, to: route))
        XCTAssertTrue(f.terminalFrames.isEmpty)
    }
}
