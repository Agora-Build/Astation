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
    let directory: URL
    let defaults: UserDefaults
    let suite = "Astation.terminal-hub.\(UUID().uuidString)"
    let hub: AstationHubManager
    let identity: AtemE2EIdentity
    let identityStorage = TestAtemStorage()
    let deviceSigning = Curve25519.Signing.PrivateKey()
    let unlockSigning = Curve25519.Signing.PrivateKey()
    var session: SessionInfo
    let deviceId = "selected-host"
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

    init(verified: Bool = true, relayOnly: Bool? = nil,
         prepareR9Channel: (@MainActor (AtemSessionContext) throws -> (MembershipLog, AstationChannelSigner))? = nil,
         stationRouteCodec: RemoteStationRoute.Codec? = nil,
         loadStationRouteAnchor: @escaping @MainActor (String) throws -> RemoteStationRoute.Anchor? = { _ in nil }) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let sessions = SessionStore(storageURL: directory.appendingPathComponent("sessions.json"))
        session = sessions.create(hostname: "Host", atemId: deviceId)
        let key = RelayIdentityKey(softwareKey: P256.Signing.PrivateKey())
        let manager = RelayIdentityKeyManager(loadKey: { _ in key }, perform: { $0() }, deliver: { $0() }, schedule: { _, _ in })
        let sockets = self.sockets
        identity = AtemE2EIdentity(storage: identityStorage, crypto: TestAtemCryptography())
        if verified {
            let keys = try identity.verificationKeys(nonce: Data(repeating: 1, count: 32))
            try identity.markRecoverySaved(signingPublicKey: keys.signPub)
            _ = try identity.completeVerification(account: AstationIdentity.shared.id, deviceId: deviceId,
                reveal: AtemVerifyReveal(devicePub: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation,
                    deviceSignPub: deviceSigning.publicKey.rawRepresentation,
                    unlockAuthPub: unlockSigning.publicKey.rawRepresentation,
                    nonce: Data(repeating: 2, count: 32)),
                transcript: Data(repeating: 3, count: 32), expectedSigningKey: keys.signPub, key: nil)
        }
        let journal = AtemSessionJournal()
        if let relayOnly {
            let issuer = try AccountServiceSettings.load().issuer
            let station = StationRelayURL.normalizedBase(SettingsWindowController.currentAstationRelayUrl)
            let policy = AtemTransportPolicyRecord(account: AstationIdentity.shared.id,
                issuer: issuer, station: station, relayOnly: relayOnly, hosts: [deviceId])
            try journal.update { $0.transportPolicies = [policy] }
        }
        hub = AstationHubManager(skipProjectLoad: true, deviceSessionStore: sessions,
            sessionStore: SsoSessionStore(storageURL: directory.appendingPathComponent("sso.enc")),
            relayIdentityKeyManager: manager, relayIdentityRepairDefaults: defaults,
            atemE2EIdentity: identity, sessionJournal: journal, makeIdentityRelayTask: { _ in sockets.makeIdentity() },
            makePairingRelayTask: { _ in sockets.pairing }, workspaceNotifications: workspaceNotifications,
            prepareR9Channel: prepareR9Channel, stationRouteCodec: stationRouteCodec, loadStationRouteAnchor: loadStationRouteAnchor)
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
        let account = AstationIdentity.shared.id
        let keys = try identity.verificationKeys(nonce: Data(repeating: 4, count: 32))
        let sealed = try AtemE2ECrypto.sealKey(Data(repeating: 5, count: 32), to: keys.encPub,
            info: AtemStatements.storageKeyInfo(account: account, deviceId: deviceId, kid: "01020304"))
        let rotate = try AtemStatements.storageRotate(account: account, deviceId: deviceId, oldKid: "", newKid: "01020304",
            sealedHash: AtemE2ECrypto.sealedKeyDigest(sealed))
        _ = try identity.rotateStorageKey(AtemStorageRotateWire(
            rotate: AtemSignedWire(statement: rotate, signature: try deviceSigning.signature(for: rotate)),
            encappedKey: sealed.encapsulatedKey, ciphertext: sealed.ciphertext), account: account, deviceId: deviceId)
        let request = try AtemStatements.unlockRequest(account: account, deviceId: deviceId, bootId: "test-boot", ticket: "",
            ephemeralPublicKey: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation,
            nonce: Data(repeating: 6, count: 32), time: UInt64(Date().timeIntervalSince1970), storageKid: "01020304")
        let authorization = try identity.prepareUnlock(AtemUnlockRequestWire(request: request,
            signature: try unlockSigning.signature(for: request)), account: account, deviceId: deviceId, now: Date())
        try identity.revokeDevice(authorization)
    }

    deinit {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }
}

@MainActor
final class RemoteTerminalHubTests: XCTestCase {
    func testReminderReloadAfterAnUncertainWriteUsesTheDurableOffer() throws {
        let host = RemoteWorkHost(account: "account", device: "host", trust: 1)
        let row: [String: Any] = ["alert_id": UUID().uuidString, "seq": 1, "kind": "outcome_unknown",
            "host_id": host.atem_device_id, "session_id": "session", "task_id": UUID().uuidString,
            "sender": "member:owner", "reason": "Worker exited", "created_at": 1000]
        let alert = try JSONDecoder().decode(RemoteOutcomeAlert.self, from: JSONSerialization.data(withJSONObject: row))
        let genesis = String(repeating: "a", count: 64)
        for committedBeforeError in [false, true] {
            var cache = ReminderCache<RemoteOutcomeReminders>()
            var checkpoint: Data?
            var locked = false
            var failWrite = true
            var opens = 0
            weak var previous: RemoteOutcomeReminders?
            func poll() throws -> Bool {
                let book = try cache.book(for: genesis, isUncertain: { $0.storageUncertain }) {
                    XCTAssertNil(previous, "The previous book must release the store before it is reopened.")
                    opens += 1
                    if locked { throw RemoteRecoveryStoreError.locked }
                    return try RemoteOutcomeReminders(accountID: host.account_id, genesisHash: genesis, deviceID: "owner",
                        checkpoint: checkpoint, persist: { data in
                            if !failWrite || committedBeforeError { checkpoint = data }
                            if failWrite { throw RemoteRecoveryStoreError.changed }
                        })
                }
                previous = book
                return try book.offer(host: host, alerts: [alert], now: 1000)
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

    func testOutcomeBannerDismissesResolvedTaskWhenSiblingRemains() throws {
        _ = NSApplication.shared
        let notifications = ApprovalNotifications(platform: nil, register: { _ in }, unregister: { _ in }, open: { _ in })
        func alert(_ seq: Int) throws -> RemoteOutcomeAlert {
            let row: [String: Any] = ["alert_id": UUID().uuidString, "seq": seq, "kind": "outcome_unknown",
                "host_id": "host", "session_id": "session-\(seq)", "task_id": UUID().uuidString,
                "sender": "member:owner", "reason": "Worker exited", "created_at": 1000]
            return try JSONDecoder().decode(RemoteOutcomeAlert.self, from: JSONSerialization.data(withJSONObject: row))
        }
        let first = try alert(1), second = try alert(2)
        func update(_ source: String, _ alerts: [RemoteOutcomeAlert], notify: Bool = false) {
            notifications.updateOutcomeBanner(sourceID: source, alerts: alerts, notify: notify) {
                XCTFail("Updating the banner must not open a review")
            }
        }
        update("genie", [first, second], notify: true)
        let panel = try XCTUnwrap(NSApplication.shared.windows.first { $0.identifier?.rawValue == "hostOutcomeBanner" && $0.isVisible })
        defer { panel.orderOut(nil) }
        update("other-host", [])
        update("genie", [first, second])
        XCTAssertTrue(panel.isVisible)
        update("genie", [second])
        XCTAssertFalse(panel.isVisible)

        update("genie", [second], notify: true)
        XCTAssertTrue(panel.isVisible)
        NotificationCenter.default.post(name: .accountLoginChanged, object: nil)
        XCTAssertFalse(panel.isVisible)
    }

    func testForegroundRefreshesOutcomesOnlyOnCurrentControlSessions() async throws {
        let f = try TerminalHubFixture()
        try await f.start()
        try await f.authenticate()
        let session = try XCTUnwrap(f.hub.sessionClient(for: f.clientId))
        let context = try XCTUnwrap(session.context)
        let app = AstationApp()
        app.hubManager = f.hub
        let activation = Notification(name: NSApplication.didBecomeActiveNotification)

        for permissions in [["view", "control"], ["view"]] {
            session.channelMembershipRefreshed(context: context, reopenChannel: { _ in })
            var welcome = AtemSessionMessage(op: "welcome")
            welcome.revision = 9
            welcome.account_id = context.account
            welcome.atem_device_id = context.device
            welcome.host_trust_gen = 1
            welcome.client_kind = "native"
            welcome.runtime_gen = f.generation.lowercased()
            welcome.controller_session = UUID().uuidString.lowercased()
            welcome.attachment_gen = UUID().uuidString.lowercased()
            welcome.authorization_ms_left = 60_000
            welcome.server_time = 1_760_500_000_000
            welcome.features = ["host.alerts", "host.delegated"]
            welcome.permissions = permissions
            session.channelWelcomed(welcome, from: context.route)
            var registry = AtemSessionMessage(op: "sessions")
            registry.runtime_epoch = 1
            registry.runtime_gen = welcome.runtime_gen
            registry.seq = 1
            registry.sessions = []
            session.receive(registry, from: context.route)
            XCTAssertTrue(session.hasRegistrySnapshot)
            let canReview = permissions.contains("control")
            XCTAssertEqual(f.hub.canReviewHostOutcomes(for: f.clientId), canReview)

            var refreshed: [String] = []
            f.hub.hostOutcomesDidChange = { id, _ in refreshed.append(id) }
            app.applicationDidBecomeActive(activation)
            XCTAssertEqual(refreshed, canReview ? [f.clientId] : [])
            XCTAssertTrue(session.hasRegistrySnapshot)
            f.hub.hostOutcomesDidChange = nil
        }
    }

    func testOutcomeLookupFollowsTheReconnectedHostWithoutCreatingAClient() async throws {
        let f = try TerminalHubFixture()
        func current() -> RemoteHostWork? {
            f.hub.outcomeReviewClient(for: f.clientId)
        }
        XCTAssertNil(current())
        try await f.start()
        try await f.authenticate()
        _ = try XCTUnwrap(f.hub.sessionClient(for: f.clientId))
        XCTAssertNil(current())
        let first = try XCTUnwrap(f.hub.hostWorkClient(for: f.clientId))
        XCTAssertTrue(current() === first)

        try f.socket.emit(["atem_id": f.deviceId, "connection_id": f.generation, "relay_event": "disconnected"])
        await f.drain()
        XCTAssertNil(current())

        f.generation = UUID().uuidString
        try await f.authenticate()
        _ = try XCTUnwrap(f.hub.sessionClient(for: f.clientId))
        XCTAssertNil(current())
        let replacement = try XCTUnwrap(f.hub.hostWorkClient(for: f.clientId))
        XCTAssertFalse(first === replacement)
        XCTAssertTrue(current() === replacement)
    }

    func testRelayOnlyRequiresEncryptedPolicyConfirmationAndNeverSendsPlaintext() async throws {
        let f = try TerminalHubFixture(relayOnly: true)
        try await f.start()
        try await f.authenticate()
        XCTAssertFalse(f.hub.relayOnlyPolicyReady)
        XCTAssertFalse(f.socket.sent.contains { frame in
            let type = (frame["payload"] as? [String: Any])?["type"] as? String
            return type == "transportPolicy" || type == "transportPolicyAck"
        })
        try f.socket.emit(["atem_id": f.deviceId, "connection_id": f.generation,
            "payload": ["type": "transportPolicyAck", "data": ["relay_only": true, "stored": true]]])
        await f.drain()
        XCTAssertFalse(f.hub.relayOnlyPolicyReady)
        XCTAssertFalse(f.hub.relayOnlyPolicyStatus.contains("reported relay-only"))
        f.socket.fail(); await f.drain()
        XCTAssertFalse(f.hub.relayOnlyPolicyReady)
    }

    func testRelayOnlyMissingMembershipKeepsDirectPresenceStableAndAgentAccessBlocked() async throws {
        let f = try TerminalHubFixture(relayOnly: true)
        var sent: [AstationMessage] = [], closed: [String] = []
        f.hub.sendHandler = { message, _ in sent.append(message) }
        f.hub.disconnectDirectClient = { closed.append($0) }
        let id = UUID().uuidString
        f.hub.addClient(ConnectedClient(id: id, clientType: "Atem", connectedAt: Date(), hostname: "LAN",
            atemId: f.deviceId, authenticationSessionId: f.session.id))
        await f.drain()
        XCTAssertNil(f.hub.terminalConnection(for: id))
        XCTAssertNil(f.hub.sessionClient(for: id))
        XCTAssertEqual(f.hub.remoteAccessBlockReason(for: id), .selectedRelayRequired)
        let types = try sent.map { try JSONSerialization.jsonObject(with: JSONEncoder().encode($0)) as? [String: Any] }
        XCTAssertFalse(types.contains { ["transportPolicy", "transportPolicyAck"].contains($0?["type"] as? String ?? "") })
        XCTAssertNotNil(f.hub.deviceSessionStore.get(sessionId: f.session.id))
        await f.drain()
        XCTAssertTrue(closed.isEmpty, "Missing membership must not trigger a direct reconnect loop")
        XCTAssertEqual(f.hub.connectedClients.map(\.id), [id])
        XCTAssertTrue(f.hub.supportedAtemClients.isEmpty, "A blocked direct socket is not an available agent route")
        XCTAssertNil(f.hub.routeToFocusedAtem())
        XCTAssertEqual(AtemClientListModel.offlineSessions(
            activeSessions: f.hub.deviceSessionStore.getAllActive(),
            connectedClients: f.hub.supportedAtemClients
        ).map(\.atemId), [f.deviceId], "A local socket cannot make a host online on the selected relay")
        XCTAssertTrue(f.hub.sessionStatusByClientId.isEmpty)
        XCTAssertFalse(f.hub.relayOnlyPolicyReady, "A direct link is never selected-relay readiness")
        XCTAssertNotNil(f.hub.deviceSessionStore.get(sessionId: f.session.id))
    }

    func testRelayOnlyRoutesToTheRelayWhenTheSameHostAlsoHasADirectConnection() async throws {
        let f = try TerminalHubFixture(relayOnly: true)
        try await f.start()
        try await f.authenticate()
        var closed: [String] = []
        f.hub.disconnectDirectClient = { closed.append($0) }
        let directID = UUID().uuidString
        f.hub.addClient(ConnectedClient(id: directID, clientType: "Atem", connectedAt: Date(),
            hostname: "Host", atemId: f.deviceId, authenticationSessionId: f.session.id,
            isFocused: true))
        await f.drain()
        f.hub.pinClient(id: directID)
        await f.drain()

        XCTAssertTrue(closed.isEmpty)
        XCTAssertEqual(f.hub.supportedAtemClients.map(\.id), [f.clientId])
        XCTAssertEqual(f.hub.messagingSessionContext(for: f.deviceId, account: AstationIdentity.shared.id)?.route.clientId, f.clientId)
        XCTAssertEqual(f.hub.routeToFocusedAtem(), f.clientId, "A pinned direct socket cannot override relay-only")
        XCTAssertNil(f.hub.terminalConnection(for: directID))
        XCTAssertNotNil(f.hub.terminalConnection(for: f.clientId))
    }

    func testUnsupportedHostIsHiddenWithoutLosingItsPairingOrFallingBack() async throws {
        let f = try TerminalHubFixture()
        try await f.start(); try await f.authenticate()
        let client = try XCTUnwrap(f.hub.sessionClient(for: f.clientId))
        client.channelFailed("Upgrade Atem", unsupported: true)
        XCTAssertTrue(client.unsupportedVersion)
        XCTAssertTrue(f.hub.supportedAtemClients.isEmpty)
        XCTAssertNil(f.hub.routeToFocusedAtem())
        XCTAssertEqual(f.hub.connectedClients.count, 1)
        XCTAssertTrue(f.sessionFrames.isEmpty)
    }

    func testSignedOutPairingCannotReplaceAgentTransportOrCreateAnOnlineAtem() async throws {
        let f = try TerminalHubFixture()
        var forwarded: [String] = []
        f.hub.sendHandler = { _, id in forwarded.append(id) }
        f.hub.connectToRelay(code: "ABCD-2345")
        await f.drain()
        XCTAssertTrue(f.hub.connectedClients.isEmpty)
        XCTAssertTrue(f.hub.agentsByClientId.isEmpty)
        XCTAssertTrue(f.hub.sessionStatusByClientId.isEmpty)
        XCTAssertEqual(f.hub.pairingState, .failed("Sign in to Agora.Build before pairing Atem."))
        XCTAssertTrue(f.socket.sent.isEmpty)
        f.hub.sendHandler?(.statusUpdate(status: "test", data: [:]), "actual-host")
        XCTAssertEqual(forwarded, ["actual-host"])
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

    func testDirectRetryClosesOnlySelectedSocketAndDiscardsAttachment() async throws {
        let f = try TerminalHubFixture()
        f.hub.connectedClients = ["direct-one", "direct-two"].map {
            ConnectedClient(id: $0, clientType: "Atem", connectedAt: Date(), hostname: "Host",
                atemId: f.deviceId, authenticationSessionId: f.session.id)
        }
        var sent: [AtemSessionMessage] = []
        var closed: [String] = []
        f.hub.sendHandler = { message, _ in if case .session(let frame) = message { sent.append(frame) } }
        f.hub.disconnectDirectClient = { closed.append($0) }
        let client = try XCTUnwrap(f.hub.sessionClient(for: "direct-one"))
        var refusal = AtemSessionMessage(op: "error"); refusal.code = "unauthorized"
        client.receive(refusal, from: try XCTUnwrap(f.hub.sessionContext(for: "direct-one")).route)
        client.refresh(); await f.drain()
        XCTAssertEqual(closed, ["direct-one"])
        XCTAssertTrue(sent.isEmpty)
        XCTAssertNil(f.hub.sessionContext(for: "direct-one"))
        XCTAssertNotNil(f.hub.sessionContext(for: "direct-two"))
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
        f.hub.sendAgentText("private prompt", clientId: f.clientId)
        f.hub.sendAgentKey("ctrl-c", clientId: f.clientId)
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

    func testDelayedAgentListCannotRestoreCapabilitiesAfterPairingRevocation() async throws {
        let f = try TerminalHubFixture()
        try await f.start()
        try await f.authenticate()
        let agent = try JSONDecoder().decode(AtemAgentInfo.self, from: Data(
            #"{"id":"agent","name":"Claude","kind":"ClaudeCode","status":"Unknown","capabilities":["chat-v1"]}"#.utf8))
        _ = f.hub.handleMessage(.agentListResponse(agents: [agent]), from: f.clientId, relayConnectionId: f.generation)
        f.hub.deviceSessionStore.delete(sessionId: f.session.id)
        await f.drain()
        XCTAssertTrue(f.hub.agentsByClientId[f.clientId]?.isEmpty != false)
    }

    func testConnectionsAndTerminalShareOneR9ClientAndNeverSendPlaintextHello() async throws {
        let f = try TerminalHubFixture()
        let account = AstationIdentity.shared.id
        try await f.start()
        XCTAssertNil(f.hub.messagingSessionContext(for: f.deviceId, account: account))
        try await f.authenticate()
        let checked = try XCTUnwrap(f.hub.messagingSessionContext(for: f.deviceId, account: account))
        XCTAssertEqual(checked.route.clientId, f.clientId)
        XCTAssertEqual(checked.account, account)
        XCTAssertNil(f.hub.messagingSessionContext(for: "another-host", account: account))
        XCTAssertNil(f.hub.messagingSessionContext(for: f.deviceId, account: "another-account"))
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

    func testAuthenticatedRelayUnicastSendsOnlyTheFixedVersionRefusalOutsideR9() async throws {
        let f = try TerminalHubFixture()
        try await f.start(); try await f.authenticate()
        let before = f.socket.sent.count
        let send = try XCTUnwrap(f.hub.sendHandler)
        send(.session(AtemSessionMessage(op: "hello")), f.clientId)
        send(.agentChat(AgentChatWire(op: "open", conversationId: "conversation", agentId: "agent")), f.clientId)
        send(.markTaskAssignment(taskId: "old-mark", receivedAtMs: 1), f.clientId)
        XCTAssertEqual(f.socket.sent.count, before)

        var failure = AtemSessionMessage(op: "error")
        failure.code = "unsupported_version"
        failure.detail = "private session detail"
        send(.session(failure), f.clientId)
        let payload = try XCTUnwrap(f.sessionFrames.last?["data"] as? [String: Any])
        XCTAssertEqual(payload["code"] as? String, "unsupported_version")
        XCTAssertNil(payload["detail"])
        XCTAssertNil(payload["re"])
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

    func testRemovedCommandsReturnUnsupportedVersionAndConsoleNeverSends() async throws {
        let f = try TerminalHubFixture()
        try await f.start(); try await f.authenticate()
        let before = f.socket.sent.count
        XCTAssertFalse(f.hub.sendCommandToClient("private command", action: "shell", clientId: f.clientId))
        XCTAssertEqual(f.socket.sent.count, before)
        for removed in [AstationMessage.agentListRequest, .voiceCommand(text: "never dispatch", isFinal: true),
                        .markTaskNotify(taskId: "old", status: "pending", description: "retired mark"),
                        .userCommand(command: "never execute", context: ["action": "shell"])] {
            guard case .session(let response) = f.hub.handleMessage(removed, from: f.clientId, relayConnectionId: f.generation) else {
                return XCTFail("Removed op needs unsupported_version")
            }
            XCTAssertEqual(response.code, "unsupported_version")
            XCTAssertNil(response.re)
        }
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
        f.hub.broadcastToAuthenticatedIdentityRelayClients(.terminal(.list))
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

    func testLANReconnectStaysBoundToSameDeviceAndTransport() throws {
        let f = try TerminalHubFixture()
        f.hub.connectedClients = [ConnectedClient(id: "direct-old", clientType: "Atem", connectedAt: Date(),
            hostname: "Host", atemId: f.deviceId, authenticationSessionId: f.session.id)]
        let old = try XCTUnwrap(f.hub.terminalConnection(for: "direct-old", atemId: f.deviceId))
        f.hub.connectedClients = [ConnectedClient(id: "direct-new", clientType: "Atem", connectedAt: Date(),
            hostname: "Host", atemId: f.deviceId, authenticationSessionId: f.session.id)]
        let new = try XCTUnwrap(f.hub.terminalConnection(for: "direct-old", atemId: f.deviceId))
        XCTAssertNotEqual(old, new)
        XCTAssertEqual(new.clientId, "direct-new")
        XCTAssertNil(f.hub.terminalConnection(for: "direct-old", atemId: "different-device"))
        XCTAssertNil(f.hub.terminalConnection(for: "relay-old", atemId: f.deviceId))
    }
}
