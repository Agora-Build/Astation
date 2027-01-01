import AppKit
@testable import AstationRemote
import CryptoKit
import XCTest
@testable import Menubar

private final class StationTestSession: AccountSessionStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var record: AccountSessionRecord?
    var refuseGrant = false
    init(configuration: AccountOIDCConfiguration, token: String, subject: String = "test-owner") {
        record = AccountSessionRecord(session: AccountLoginSession(configuration: configuration,
            subject: subject, accessToken: token, refreshToken: token + "-refresh",
            expiresAt: Date().addingTimeInterval(600), authenticatedAt: nil))
    }
    func read() throws -> AccountSessionRecord? { lock.withLock { record } }
    func write(_ value: AccountSessionRecord?) throws {
        try lock.withLock {
            if refuseGrant, value?.station != nil { throw AccountLoginError.storage }
            record = value
        }
    }
}

private final class StationTestCache: AccountDataStorage {
    var data: Data?
    func read() throws -> Data? { data }
    func write(_ value: Data?) throws { data = value }
}

private struct StationTestHTTP: AccountOIDCHTTP {
    var tokenStatus = 400
    // A refresh loads the signing keys before it spends the refresh token.
    static let keys: Data = {
        let raw = P256.Signing.PrivateKey().publicKey.x963Representation
        return try! JSONSerialization.data(withJSONObject: ["keys": [["kid": "test", "kty": "EC", "crv": "P-256",
            "x": AccountOIDCClient.encode(raw.subdata(in: 1..<33)), "y": AccountOIDCClient.encode(raw.subdata(in: 33..<65))]]])
    }()
    func send(_ request: URLRequest) async throws -> (Data, Int) {
        if request.url?.path == "/.well-known/openid-configuration" {
            return (Data(#"{"issuer":"https://auth.example","authorization_endpoint":"https://auth.example/authorize","token_endpoint":"https://auth.example/token","jwks_uri":"https://auth.example/jwks"}"#.utf8), 200)
        }
        if request.url?.path == "/jwks" { return (Self.keys, 200) }
        if request.url?.path == "/token" { return (Data(#"{"error":"invalid_grant"}"#.utf8), tokenStatus) }
        let body = request.url?.path == "/api/v1/connections"
            ? #"{"agora":{"ready":true,"connected":true}}"# : #"{"projects":[]}"#
        return (Data(body.utf8), 200)
    }
}

private final class StationTestSocket: IdentityRelaySocket, @unchecked Sendable {
    var sent: [String] = []
    var cancelled = false
    var closeCode = URLSessionWebSocketTask.CloseCode.invalid
    var closeReason: Data?
    var receiver: ((Result<URLSessionWebSocketTask.Message, Error>) -> Void)?
    func resume() {}
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) { cancelled = true }
    func send(_ message: URLSessionWebSocketTask.Message, completionHandler: @escaping @Sendable (Error?) -> Void) {
        if case .string(let value) = message { sent.append(value) }
        completionHandler(nil)
    }
    func receive(completionHandler: @escaping @Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void) { receiver = completionHandler }
    func emit(_ text: String) { let receive = receiver; receiver = nil; receive?(.success(.string(text))) }
    var registrations: [String] { sent.filter { $0.contains("relayRegisterAccount") } }
}

@MainActor private final class StationAccountFixture {
    let origin: String
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let suite: String
    let defaults: UserDefaults
    var sockets: [StationTestSocket] = []
    var urls: [URL] = []
    let pairingSocket = StationTestSocket()
    var pairingURLs: [URL] = []
    var hub: AstationHubManager!
    let portalStorage: StationTestSession
    let stationStorage: StationTestSession
    var modes: [AccountAuthorizationMode] = []
    var authorizeBoth: (() async throws -> AccountSignInGrants)?
    var portalSignIns = 0
    var authorizePortal: (() async throws -> AccountLoginSession)?
    var signIns = 0
    var authorize: (() async throws -> AccountLoginSession)?

    init(stationSubject: String = "test-owner", origin: String = "https://station-tests.example", tokenStatus: Int = 400,
        suite: String = "Astation.station-account.\(UUID())",
        makeStationAccountAuth: ((AccountServiceSettings, String) throws -> AstationAccountAuth)? = nil) throws {
        self.origin = origin
        self.suite = suite
        defaults = UserDefaults(suiteName: suite)!
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let settings = try AccountServiceSettings(portalURL: "https://portal.example", issuer: "https://auth.example",
            clientID: "astation", resource: "https://portal.example")
        let portalConfig = try settings.oidcConfiguration
        let stationConfig = try AccountOIDCConfiguration(issuer: settings.issuer, clientID: settings.clientID,
            resource: origin, requiredScope: "astation.remote")
        let http = StationTestHTTP(tokenStatus: tokenStatus)
        portalStorage = StationTestSession(configuration: portalConfig, token: "test-portal-token")
        stationStorage = StationTestSession(configuration: stationConfig, token: "test-station-token", subject: stationSubject)
        let portal = AstationAccountAuth(configuration: portalConfig, storage: portalStorage, http: http,
            authorize: { [weak self] _, mode in
                guard let self else { throw CancellationError() }
                self.modes.append(mode)
                self.portalSignIns += 1
                guard let authorize = self.authorizePortal else { throw AccountLoginError.cancelled }
                return try await authorize()
            }, authorizeAccount: { [weak self] client, selected, mode in
                guard let self else { throw CancellationError() }
                let requestedPortal = await client.configuration
                XCTAssertEqual(requestedPortal, portalConfig)
                XCTAssertEqual(selected, stationConfig)
                self.modes.append(mode)
                guard let authorize = self.authorizeBoth else { throw AccountLoginError.cancelled }
                return try await authorize()
            })
        let station = AstationAccountAuth(configuration: stationConfig, storage: stationStorage, http: http,
            authorize: { [weak self] _, mode in
                guard let self else { throw CancellationError() }
                self.modes.append(mode)
                self.signIns += 1
                guard let authorize = self.authorize else { throw AccountLoginError.cancelled }
                return try await authorize()
            })
        let key = RelayIdentityKey(softwareKey: P256.Signing.PrivateKey())
        let keyManager = RelayIdentityKeyManager(loadKey: { _ in key }, repairKey: { key },
            perform: { $0() }, deliver: { $0() }, schedule: { _, _ in })
        let sessions = SessionStore(storageURL: directory.appendingPathComponent("sessions"))
        _ = sessions.createTest(id: "retained-pairing", hostname: "test", lastActivity: Date())
        hub = AstationHubManager(skipProjectLoad: true, deviceSessionStore: sessions,
            relayIdentityKeyManager: keyManager, relayIdentityRepairDefaults: defaults,
            atemE2EIdentity: AtemE2EIdentity(storage: TestAtemStorage(), crypto: TestAtemCryptography()),
            earlierMessages: EarlierMessages(folder: directory.appendingPathComponent("Chats")),
            makeIdentityRelayTask: { [weak self] url in
                let socket = StationTestSocket(); self?.urls.append(url); self?.sockets.append(socket); return socket
            }, makePairingRelayTask: { [unowned self] url in
                self.pairingURLs.append(url); return self.pairingSocket
            }, portalSettings: settings, portalAuth: portal, stationAuth: station,
            makeStationAccountAuth: makeStationAccountAuth, portalAPI: PortalAPIClient(http: http),
            projectCache: PortalProjectCache(storage: StationTestCache()), accountDefaults: defaults)
        hub._testRelayUrlOverride = origin
    }

    func cleanup() { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
}

@MainActor final class StationAccountLifecycleTests: XCTestCase {
    func testPhoneSetupKeepsBrowserSignInAliveOnAppBlurAndCancelsOnClose() async throws {
        let fixture = try StationAccountFixture()
        defer { fixture.cleanup() }
        let socket = try await connected(fixture)
        socket.emit(#"{"type":"relayAck","for":"relayRegisterAccount","ok":true}"#)
        try await fixture.hub.prepareAccountSecurityAccess()
        try fixture.stationStorage.write(nil)

        let setup = DeviceEnrollmentWindowController(hub: fixture.hub)
        var browserOpened = false
        var browserCancelled = false
        fixture.authorize = {
            NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
            XCTAssertFalse(Task.isCancelled, "Opening the sign-in browser must keep its callback listener alive")
            browserOpened = true
            defer { browserCancelled = Task.isCancelled }
            try await Task.sleep(for: .seconds(10))
            throw AccountLoginError.cancelled
        }
        _ = setup.perform(NSSelectorFromString("showCode"))
        try await waitUntil { browserOpened }
        setup.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        try await waitUntil { browserCancelled }
    }

    private func waitUntil(_ predicate: () -> Bool) async throws {
        for _ in 0..<200 {
            if predicate() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for Station lifecycle event")
    }
    private func connected(_ fixture: StationAccountFixture) async throws -> StationTestSocket {
        fixture.hub.refreshProjects()
        try await waitUntil { fixture.hub.signedInAccount == "test-owner" }
        fixture.hub.startIdentityRelay()
        let socket = try XCTUnwrap(fixture.sockets.first)
        socket.emit(#"{"type":"relayAuthResult","status":"verified"}"#)
        try await waitUntil { socket.registrations.count == 1 }
        return socket
    }

    private func session(_ storage: StationTestSession, as subject: String) throws -> AccountLoginSession {
        let previous = try XCTUnwrap(storage.read()).session
        return AccountLoginSession(configuration: previous.configuration, subject: subject,
            accessToken: "new-access", refreshToken: "new-" + previous.refreshToken, expiresAt: Date().addingTimeInterval(600), authenticatedAt: nil)
    }

    func testSignInAndSwitchEachApproveBothResourcesOnce() async throws {
        let owner = "ab" + String(repeating: "2", count: 26)
        for mode in [AccountAuthorizationMode.consent, .selectAccount] {
            let fixture = try StationAccountFixture(origin: "https://station.example:8443")
            defer { fixture.cleanup() }
            _ = try await connected(fixture)
            let portal = try session(fixture.portalStorage, as: owner)
            let station = try session(fixture.stationStorage, as: owner)
            if mode == .consent { try await fixture.hub.signOutAccount() }
            fixture.authorizeBoth = { try AccountSignInGrants(portal: portal, station: station) }
            if mode == .selectAccount { try await fixture.hub.switchAccount() } else { try await fixture.hub.signInAccount() }
            XCTAssertEqual(fixture.modes, [mode])
            XCTAssertEqual(fixture.signIns + fixture.portalSignIns, 0)
            let family = try XCTUnwrap(fixture.portalStorage.read())
            XCTAssertEqual(family.session.accessToken, portal.accessToken)
            XCTAssertEqual(family.session.refreshToken, station.refreshToken)
            XCTAssertEqual(family.station, station.configuration)
            XCTAssertNil(try fixture.stationStorage.read())
            let stationView = try await fixture.hub.accountAuth.current()
            XCTAssertEqual(stationView?.session, station)
            XCTAssertEqual(fixture.hub.signedInAccount, owner)
            XCTAssertFalse(fixture.hub.needsAccountSignIn)
            XCTAssertEqual(try fixture.hub.controlPortal().configuration, portal.configuration, "integrations need no sign-in of their own")
        }
    }

    func testADiscussionEndsWithItsAccountAndTheRepoStaysAllowed() async throws {
        let fixture = try StationAccountFixture(); defer { fixture.cleanup() }
        _ = try await connected(fixture)
        let controller = AgentTerminalController(hubManager: fixture.hub), made = MadeUpTalk()
        made.put(in: controller)
        defer { controller.close() }
        let agent = try AtemAgentInfo(session: JSONDecoder().decode(AtemSessionDescriptor.self, from: JSONSerialization.data(withJSONObject: [
            "session_id": "ses-aaaaaaaaaaaa", "process_gen": "22222222-2222-4222-8222-222222222222", "provider": "claude", "cwd_label": "Portal",
            "state": "running", "activity": "ready", "activity_since": 1, "controller": NSNull(), "capabilities": ["chat-v1"], "created_at": 1] as [String: Any])))
        controller.open(clientId: "host", agent: agent)
        controller.openTalk()
        try await waitUntil { if case .ask = controller.talk.page { true } else { false } }
        controller.talk.allow()
        made.start()
        controller.talk.close()
        controller.openTalk()
        XCTAssertTrue(controller.talk.isRunning, "asked once")
        made.start()
        XCTAssertTrue(made.voice.isOn)

        try await fixture.hub.signOutAccount()
        XCTAssertFalse(made.voice.isOn)
        XCTAssertNil(controller.talk.page)
        XCTAssertTrue(TalkRepos(defaults: fixture.defaults, account: "test-owner").contains("ses-aaaaaaaaaaaa"),
                      "the chat, as its host hasn't said which repo it is")
    }

    func testSigningOutDeletesTheEarlierMessagesAndAnExpiredSignInDoesnt() async throws {
        let chat = EarlierMessages.ChatID(host: "host-a", session: "ses-aaaaaaaaaaaa"), pictures = ChatPictures.folder
        defer { ChatPictures.folder = pictures }
        for next in ["test-owner", "second-owner", nil] {
            let fixture = try StationAccountFixture(); defer { fixture.cleanup() }
            ChatPictures.folder = fixture.directory.appendingPathComponent("pictures")
            let log = fixture.directory.appendingPathComponent("a.log")
            try Data("log".utf8).write(to: log)
            let file = try ChatFileDraft(log)
            ChatPictures.keep(file)
            _ = try await connected(fixture)
            XCTAssertNotNil(ChatPictures.original(file.id), "the app only started")
            let store = fixture.hub.earlierMessages, folder = fixture.directory.appendingPathComponent("Chats")
            store.send("a", to: chat, name: "Setup")
            let controller = AgentTerminalController(hubManager: fixture.hub)
            controller.canvas.show(chat)
            controller.canvas.press(.box)
            store.finishWriting()
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 1)
            if let next {
                let grants = try AccountSignInGrants(portal: session(fixture.portalStorage, as: next), station: session(fixture.stationStorage, as: next))
                fixture.authorizeBoth = { grants }
                // What a refused refresh leaves.
                try fixture.portalStorage.write(nil)
                try await fixture.hub.signInAccount()
                XCTAssertEqual(fixture.hub.signedInAccount, next)
            } else { try await fixture.hub.signOutAccount() }
            let isSame = next == "test-owner"
            XCTAssertEqual(store.chat(chat).messages.count, isSame ? 1 : 0, next ?? "signed out")
            XCTAssertEqual(store.canvas(in: chat).things.isEmpty, !isSame, next ?? "signed out")
            XCTAssertEqual(ChatPictures.original(file.id) == nil, !isSame, next ?? "signed out")
            if !isSame { XCTAssertNil(controller.canvas.chat, "its window is closed") }
            XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.count ?? 0, isSame ? 1 : 0, next ?? "signed out")
        }
    }

    private func grants(_ fixture: StationAccountFixture, as subject: String = "test-owner") throws -> AccountSignInGrants {
        try AccountSignInGrants(portal: session(fixture.portalStorage, as: subject), station: session(fixture.stationStorage, as: subject))
    }

    func testSignedOutThisMacHasNoConnectionToItsHosts() async throws {
        let fixture = try StationAccountFixture(); defer { fixture.cleanup() }
        let socket = try await connected(fixture), grants = try grants(fixture)
        XCTAssertFalse(fixture.hub.isSignedOut)
        try await fixture.hub.signOutAccount()
        XCTAssertTrue(fixture.hub.isSignedOut)
        XCTAssertFalse(fixture.hub.signInEnded, "the owner did it")
        XCTAssertTrue(socket.cancelled)
        fixture.hub.startIdentityRelay()
        XCTAssertEqual(fixture.sockets.count, 1, "nothing opens it again")
        XCTAssertEqual(fixture.hub.deviceSessionStore.getAllActive().map(\.id), ["retained-pairing"])

        fixture.authorizeBoth = { grants }
        try await fixture.hub.signInAccount()
        XCTAssertFalse(fixture.hub.isSignedOut)
        XCTAssertEqual(fixture.sockets.count, 2)
    }

    func testASignInThatEndsByItselfClosesTheHostsAndIsToldOnce() async throws {
        let fixture = try StationAccountFixture(); defer { fixture.cleanup() }
        let socket = try await connected(fixture), grants = try grants(fixture)
        let controller = AgentTerminalController(hubManager: fixture.hub)
        controller.open(clientId: "host", agent: nil)
        XCTAssertNotNil(controller.terminalView)
        // What a refused refresh leaves. Whatever needs a token next finds out.
        try fixture.portalStorage.write(nil)
        _ = try? await fixture.hub.portalAuth?.accessToken()
        try await waitUntil { fixture.hub.isSignedOut }
        XCTAssertTrue(fixture.hub.signInEnded)
        XCTAssertTrue(socket.cancelled)
        XCTAssertNil(controller.terminalView, "its chat is closed")

        let restarted = try StationAccountFixture(suite: fixture.suite)
        try restarted.portalStorage.write(nil)
        restarted.hub.startIdentityRelay()
        restarted.hub.refreshProjects()
        try await waitUntil { restarted.hub.isSignedOut }
        XCTAssertFalse(restarted.hub.signInEnded, "told before the restart")
        XCTAssertTrue(restarted.sockets.allSatisfy(\.cancelled))

        fixture.authorizeBoth = { grants }
        try await fixture.hub.signInAccount()
        XCTAssertFalse(fixture.hub.isSignedOut || fixture.hub.signInEnded)
    }

    func testARefusedStationAloneIsNotSignedOut() async throws {
        let fixture = try StationAccountFixture(); defer { fixture.cleanup() }
        let socket = try await connected(fixture)
        try fixture.stationStorage.write(nil)
        _ = try? await fixture.hub.accountAuth.accessToken()
        try await waitUntil { fixture.hub.stationAccountSignInRequired }
        XCTAssertFalse(fixture.hub.isSignedOut)
        XCTAssertFalse(socket.cancelled)

        // The next refusal is Agora.Build's.
        try fixture.portalStorage.write(nil)
        _ = try? await fixture.hub.portalAuth?.accessToken()
        try await waitUntil { fixture.hub.isSignedOut }
        XCTAssertTrue(fixture.hub.signInEnded)
    }

    func testSettingsShowsOnlyTheCardOnTheAccountsPagesWhileSignedOut() async throws {
        let fixture = try StationAccountFixture(); defer { fixture.cleanup() }
        let socket = try await connected(fixture), grants = try grants(fixture)
        socket.emit(#"{"type":"relayAccountState","data_account":"mac","devices":[{"astation_id":"phone","label":"Wraith","data_account":"mac","registered_at":1,"last_seen_at":1,"online":true}]}"#)
        try await waitUntil { fixture.hub.relayAccountDevices.map(\.label) == ["Wraith"] }

        let settings = settings(fixture)
        let items = ["general", "connections", "integrations", "security"].map { NSTabViewItem(identifier: $0) }
        let views = items.map { _ in NSView() }
        for (item, view) in zip(items, views) { item.view = view }
        settings.coverAccountPages(items)
        XCTAssertTrue(items[0].view === views[0], "the servers need no account")
        let pages = try items.dropFirst().map { try XCTUnwrap($0.viewController as? AccountPage) }
        for (page, view) in zip(pages, views.dropFirst()) { XCTAssertEqual(page.view.subviews, [view]) }

        try await fixture.hub.signOutAccount()
        XCTAssertEqual(fixture.hub.relayAccountDevices, [])
        for (page, view) in zip(pages, views.dropFirst()) {
            XCTAssertNil(view.superview)
            XCTAssertEqual(page.view.subviews.count, 1)
        }

        fixture.authorizeBoth = { grants }
        try await fixture.hub.signInAccount()
        for (page, view) in zip(pages, views.dropFirst()) { XCTAssertEqual(page.view.subviews, [view]) }
    }

    func testTheAgentsWindowShowsOnlyTheCardWhileSignedOut() async throws {
        let fixture = try StationAccountFixture(); defer { fixture.cleanup() }
        _ = try await connected(fixture)
        var signIns = 0
        let page = HostedPage(ConnectionsView(hubManager: fixture.hub, terminal: AgentTerminalController(hubManager: fixture.hub),
            pages: CredentialPages(hub: fixture.hub), groups: fixture.hub.accountGroups, onSignIn: { signIns += 1 }), width: 800, height: 500)
        defer { page.close() }
        await page.wait { page.texts.contains("Pair Host…") }
        XCTAssertTrue(page.texts.contains("Pair Host…"))
        XCTAssertFalse(page.texts.contains(SignedOutCard.title))

        let grants = try grants(fixture)
        try await fixture.hub.signOutAccount()
        await page.wait { page.texts.contains(SignedOutCard.title) }
        XCTAssertEqual(Set(page.texts).subtracting([""]), [SignedOutCard.title, "Sign in to see your hosts and agents.", "Sign In"])
        try page.press("Sign In")
        XCTAssertEqual(signIns, 1)

        var reply: CheckedContinuation<AccountSignInGrants, Error>?
        fixture.authorizeBoth = { try await withCheckedThrowingContinuation { reply = $0 } }
        let pending = Task { try await fixture.hub.signInAccount() }
        await page.wait { page.texts.contains("Signing in…") }
        XCTAssertEqual(Set(page.texts).subtracting([""]), [SignedOutCard.title, "Finish signing in in your browser.", "Signing in…"])
        reply?.resume(returning: grants)
        try await pending.value
        await page.wait { page.texts.contains("Pair Host…") }
        XCTAssertTrue(page.texts.contains("Pair Host…"))
        XCTAssertFalse(page.texts.contains(SignedOutCard.title))
    }

    func testCancelBeforeAndAfterChoosingADifferentAccount() async throws {
        for error: Error in [AccountLoginError.cancelledAfterSwitch, AccountSwitchError.outcomeUnknown] {
            let fixture = try StationAccountFixture(); defer { fixture.cleanup() }
            _ = try await connected(fixture)
            let oldPortal = try fixture.portalStorage.read()?.session
            let oldStation = try fixture.stationStorage.read()?.session
            fixture.authorizeBoth = { throw AccountLoginError.cancelled }
            do { try await fixture.hub.switchAccount(); XCTFail("Expected chooser cancellation") }
            catch { XCTAssertEqual(error as? AccountLoginError, .cancelled) }
            XCTAssertEqual(try fixture.portalStorage.read()?.session, oldPortal)
            XCTAssertEqual(try fixture.stationStorage.read()?.session, oldStation)
            XCTAssertEqual(fixture.hub.signedInAccount, "test-owner")
            fixture.authorizeBoth = { throw error }
            do { try await fixture.hub.switchAccount(); XCTFail("Expected failed switch") } catch {}
            XCTAssertNil(try fixture.portalStorage.read())
            XCTAssertNil(try fixture.stationStorage.read())
            XCTAssertNil(fixture.hub.signedInAccount)
        }
    }

    func testSignOutOrStationChangeDuringAuthorizationFencesTheSwitch() async throws {
        for signOut in [false, true] {
            let fixture = try StationAccountFixture(); defer { fixture.cleanup() }
            _ = try await connected(fixture)
            let grants = try AccountSignInGrants(portal: session(fixture.portalStorage, as: "second-owner"),
                                                 station: session(fixture.stationStorage, as: "second-owner"))
            var reply: CheckedContinuation<AccountSignInGrants, Error>?
            fixture.authorizeBoth = { try await withCheckedThrowingContinuation { reply = $0 } }
            let pending = Task { try await fixture.hub.switchAccount() }
            try await waitUntil { reply != nil }
            if signOut { try await fixture.hub.signOutAccount() }
            else { fixture.hub._testRelayUrlOverride = "https://changed.example" }
            reply?.resume(returning: grants)
            do { try await pending.value; XCTFail("Admitted an outdated account grant") }
            catch { XCTAssertEqual(error as? AccountLoginError, .changed) }
            XCTAssertNil(try fixture.portalStorage.read())
            XCTAssertNil(try fixture.stationStorage.read())
            XCTAssertNil(fixture.hub.signedInAccount)
        }
    }

    func testPortalStorageFailureCannotPublishTheStationGrant() async throws {
        let fixture = try StationAccountFixture(); defer { fixture.cleanup() }
        let grants = try AccountSignInGrants(portal: session(fixture.portalStorage, as: "second-owner"),
                                             station: session(fixture.stationStorage, as: "second-owner"))
        fixture.authorizeBoth = { grants }
        fixture.portalStorage.refuseGrant = true
        do { try await fixture.hub.signInAccount(); XCTFail("Accepted a partial installation") }
        catch { XCTAssertEqual(error as? AccountLoginError, .storage) }
        XCTAssertNil(try fixture.stationStorage.read())
        XCTAssertNil(try fixture.portalStorage.read())
        XCTAssertNil(fixture.hub.signedInAccount)
    }

    func testStartupConfiguresStationAudienceWithoutDeveloperOverrides() throws {
        let fixture = try StationAccountFixture(); defer { fixture.cleanup() }
        let hub = AstationHubManager(skipProjectLoad: true, accountDefaults: fixture.defaults)
        XCTAssertEqual(hub.accountAuth.configuration?.resource, hub.stationRelayUrl)
        XCTAssertEqual(hub.accountAuth.configuration?.requiredScope, "astation.remote")
    }

    func testReturningToARetainedStationReusesItsRefreshOwnerWithoutSharingAudiences() async throws {
        let fixture = try StationAccountFixture(); defer { fixture.cleanup() }
        let first = fixture.hub.accountAuth
        fixture.hub._testRelayUrlOverride = "https://another-station.example"
        try fixture.hub.configureIntegrationRelayAuth()
        let second = fixture.hub.accountAuth
        XCTAssertFalse(first === second)
        XCTAssertEqual(second.configuration?.resource, "https://another-station.example")
        fixture.hub._testRelayUrlOverride = fixture.origin
        try fixture.hub.configureIntegrationRelayAuth()
        XCTAssertTrue(fixture.hub.accountAuth === first, "two refresh owners must not rotate the same saved session")
        let token = try await fixture.hub.accountAuth.accessToken(relayURL: fixture.origin)
        XCTAssertEqual(token, "test-station-token")
        do { _ = try await first.accessToken(relayURL: "https://another-station.example"); XCTFail("wrong audience") }
        catch { XCTAssertEqual(error as? AccountLoginError, .configuration) }
        XCTAssertEqual(fixture.signIns, 0)
        XCTAssertEqual(fixture.portalSignIns, 0)
    }

    func testSignOutReleasesAFullAuthorizationCacheWithoutRetainingOldSessions() async throws {
        var sessions: [StationTestSession] = []
        let fixture = try StationAccountFixture(makeStationAccountAuth: { settings, origin in
            let config = try AccountOIDCConfiguration(issuer: settings.issuer, clientID: settings.clientID,
                resource: origin, requiredScope: "astation.remote")
            let storage = StationTestSession(configuration: config, token: "test-retained-token")
            sessions.append(storage)
            return AstationAccountAuth(configuration: config, storage: storage, http: StationTestHTTP())
        })
        defer { fixture.cleanup() }
        for index in 1...63 {
            fixture.hub._testRelayUrlOverride = "https://station-\(index).example"
            try fixture.hub.configureIntegrationRelayAuth()
        }
        XCTAssertEqual(sessions.count, 63)
        fixture.hub._testRelayUrlOverride = "https://after-signout.example"
        XCTAssertThrowsError(try fixture.hub.configureIntegrationRelayAuth())
        try await fixture.hub.signOutAccount()
        XCTAssertTrue(try sessions.allSatisfy { try $0.read() == nil })
        XCTAssertNil(try fixture.stationStorage.read())
        try fixture.hub.configureIntegrationRelayAuth()
        XCTAssertEqual(fixture.hub.accountAuth.configuration?.resource, "https://after-signout.example")
        XCTAssertNil(fixture.hub.signedInAccount)
        XCTAssertEqual(fixture.signIns, 0)
        XCTAssertEqual(fixture.portalSignIns, 0)
    }

    func testAgoraBuildLoginPairsWithoutLegacySessionOrSharingAccountTokens() async throws {
        let fixture = try StationAccountFixture(); defer { fixture.hub.cancelRemotePairing(); fixture.cleanup() }
        let socket = try await connected(fixture)
        socket.emit(#"{"type":"relayAck","for":"relayRegisterAccount","ok":true}"#)
        try await fixture.hub.prepareAccountSecurityAccess()
        fixture.hub.connectToRelay(code: "ABCD-2345")
        try await waitUntil { fixture.hub.pairingState == .waitingForHost }
        XCTAssertEqual(fixture.pairingURLs.first?.host, "station-tests.example")
        fixture.pairingSocket.emit(#"{"atem_id":"device","connection_id":"11111111-2222-4333-8444-555555555555","payload":{"type":"pairing","data":{"v":1,"op":"hello","id":"aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"}}}"#)
        try await waitUntil { fixture.hub.pairingState == .waitingForVerification }
        let sent = try XCTUnwrap(fixture.pairingSocket.sent.first)
        XCTAssertEqual(fixture.pairingSocket.sent.count, 1)
        XCTAssertTrue(sent.contains("introduction"))
        XCTAssertTrue(sent.contains(AstationIdentity.shared.id))
        for forbidden in ["credentialSync", "test-portal-token", "test-station-token", "refresh_token", "access_token", "test-owner"] {
            XCTAssertFalse(sent.contains(forbidden), "Pairing leaked \(forbidden)")
        }
        XCTAssertTrue(fixture.hub.connectedClients.isEmpty)
        XCTAssertEqual(fixture.hub.deviceSessionStore.getAllActive().count, 1, "Introduction cannot enroll a host")
    }

    func testPairingWaitingForRegistrationIsCancelledOnSignOut() async throws {
        let fixture = try StationAccountFixture(); defer { fixture.cleanup() }
        let socket = try await connected(fixture)
        fixture.hub.connectToRelay(code: "ABCD-2345")
        try await waitUntil { fixture.hub.pairingState == .preparing }
        try await fixture.hub.signOutAccount()
        socket.emit(#"{"type":"relayAck","for":"relayRegisterAccount","ok":true}"#)
        try await waitUntil { !fixture.hub.pairingState.active }
        XCTAssertTrue(fixture.pairingURLs.isEmpty)
        XCTAssertTrue(fixture.pairingSocket.sent.isEmpty)
    }

    func testSecurityAccessWaitsForRegistrationAckAndUsesOnlyStationToken() async throws {
        let fixture = try StationAccountFixture(); defer { fixture.cleanup() }
        let socket = try await connected(fixture)
        var completed = false
        let access = Task { try await fixture.hub.prepareAccountSecurityAccess(); completed = true }
        await Task.yield()
        XCTAssertFalse(completed)
        XCTAssertEqual(socket.registrations.count, 1)
        XCTAssertTrue(socket.registrations[0].contains("test-station-token"))
        XCTAssertFalse(socket.registrations[0].contains("test-portal-token"))
        socket.emit(#"{"type":"relayAck","for":"relayRegisterAccount","ok":true}"#)
        try await access.value
        try await fixture.hub.prepareAccountSecurityAccess()
        XCTAssertTrue(completed)
        XCTAssertEqual(socket.registrations.count, 1)
        XCTAssertNotNil(fixture.hub.deviceSessionStore.getAllActive().first { $0.id == "retained-pairing" })
    }

    func testDefaultIntegrationConfigurationPreservesAuthorityAndLoopbackRemainsLocalOnly() async throws {
        for origin in ["https://station.agora.build", "https://station-dev.agora.build", "http://127.0.0.1:18573"] {
            let fixture = try StationAccountFixture(origin: origin); defer { fixture.cleanup() }
            let socket = try await connected(fixture)
            socket.emit(#"{"type":"relayAck","for":"relayRegisterAccount","ok":true}"#)
            try await fixture.hub.prepareAccountSecurityAccess()
            XCTAssertEqual(fixture.hub.accountAuth.configuration?.resource, origin)
            XCTAssertTrue(socket.registrations[0].contains("test-station-token"))
            let generation = fixture.hub.integrationAccountGeneration
            let sent = socket.sent
            if origin.hasPrefix("https://") {
                XCTAssertNoThrow(try fixture.hub.configureIntegrationRelayAuth())
            } else {
                XCTAssertThrowsError(try fixture.hub.configureIntegrationRelayAuth()) {
                    XCTAssertEqual($0 as? AccountLoginError, .configuration)
                }
            }
            XCTAssertEqual(fixture.hub.integrationAccountGeneration, generation)
            XCTAssertEqual(socket.sent, sent, "Configuration cannot send an enrollment or new authority")
            XCTAssertFalse(socket.cancelled)
            XCTAssertEqual(fixture.hub.deviceSessionStore.getAllActive().map(\.id), ["retained-pairing"])
        }
    }

    func testPairingDisplaysRegistrationRefusalAndCanRetryWithoutResettingPairing() async throws {
        let fixture = try StationAccountFixture(); defer { fixture.cleanup() }
        fixture.hub.refreshProjects()
        try await waitUntil { fixture.hub.signedInAccount == "test-owner" }
        fixture.hub.connectToRelay(code: "ABCD-2345")
        try await waitUntil { !fixture.sockets.isEmpty }
        let socket = try XCTUnwrap(fixture.sockets.first)
        socket.emit(#"{"type":"relayAuthResult","status":"verified"}"#)
        try await waitUntil { socket.registrations.count == 1 }
        let refusal = "This Astation has an existing account binding. An explicit verified account migration is required; its data and keys were retained."
        socket.emit(#"{"type":"relayAck","for":"relayRegisterAccount","ok":false,"message":"\#(refusal)"}"#)
        try await waitUntil {
            if case let .failed(message) = fixture.hub.pairingState { return message.contains(refusal) }
            return false
        }
        XCTAssertTrue(fixture.pairingURLs.isEmpty)
        let retry = Task { try await fixture.hub.prepareAccountSecurityAccess() }
        try await waitUntil { socket.registrations.count == 2 }
        socket.emit(#"{"type":"relayAck","for":"relayRegisterAccount","ok":true}"#)
        try await retry.value
        XCTAssertEqual(fixture.hub.deviceSessionStore.getAllActive().count, 1)
    }

    func testRelayChangeRetainsRoutingSocketButFencesItsLateRegistrationAck() async throws {
        let fixture = try StationAccountFixture(); defer { fixture.cleanup() }
        let old = try await connected(fixture)
        let access = Task { try await fixture.hub.prepareAccountSecurityAccess() }
        try await Task.sleep(nanoseconds: 30_000_000)
        fixture.hub._testRelayUrlOverride = "https://second-station.example"
        NotificationCenter.default.post(name: .serverInfoChanged, object: nil)
        XCTAssertFalse(old.cancelled, "Existing pairings retain a routing-only handoff socket")
        XCTAssertEqual(fixture.urls.last?.host, "second-station.example")
        XCTAssertEqual(fixture.hub.accountAuth.configuration?.resource, "https://second-station.example")
        old.emit(#"{"type":"relayAck","for":"relayRegisterAccount","ok":true}"#)
        do { try await access.value; XCTFail("old Station admitted a new Station operation") }
        catch { XCTAssertEqual(error as? AccountLoginError, .changed) }
        XCTAssertFalse(fixture.hub.identityRelayVerified)
        XCTAssertEqual(fixture.hub.deviceSessionStore.getAllActive().count, 1)
        XCTAssertEqual(old.registrations.count, 1, "A retired socket cannot register the new Station account")
        fixture.hub.accountSessionChanged()
        XCTAssertTrue(old.cancelled, "Account invalidation also closes routing-only sockets")
    }

    func testCancelledRegistrationWaitDoesNotResumeOnLateAck() async throws {
        let fixture = try StationAccountFixture(); defer { fixture.cleanup() }
        let socket = try await connected(fixture)
        let access = Task { try await fixture.hub.prepareAccountSecurityAccess() }
        try await Task.sleep(nanoseconds: 30_000_000)
        access.cancel()
        do { try await access.value; XCTFail("cancelled security operation completed") }
        catch { XCTAssertTrue(error is CancellationError) }
        socket.emit(#"{"type":"relayAck","for":"relayRegisterAccount","ok":true}"#)
        try await fixture.hub.prepareAccountSecurityAccess()
        XCTAssertEqual(socket.registrations.count, 1)
    }

    func testMismatchedStationOwnerCannotRegisterOrSetUpRecovery() async throws {
        let fixture = try StationAccountFixture(stationSubject: "other-owner"); defer { fixture.cleanup() }
        fixture.hub.refreshProjects()
        try await waitUntil { fixture.hub.signedInAccount == "test-owner" }
        do { try await fixture.hub.prepareAccountSecurityAccess(allowSignIn: false); XCTFail("another owner admitted account security") }
        catch { XCTAssertEqual(error as? AccountLoginError, .signInRequired) }
        XCTAssertEqual(fixture.signIns, 0)
        XCTAssertTrue(fixture.sockets.isEmpty)
    }

    func testMismatchedStationOwnerCanBeCorrectedWithoutSigningOutOfPortal() async throws {
        let fixture = try StationAccountFixture(stationSubject: "other-owner"); defer { fixture.cleanup() }
        let saved = try XCTUnwrap(fixture.stationStorage.read())
        fixture.hub.refreshProjects()
        try await waitUntil { fixture.hub.signedInAccount == "test-owner" }
        XCTAssertTrue(fixture.hub.stationAccountSignInRequired)
        fixture.authorize = {
            AccountLoginSession(configuration: saved.session.configuration, subject: "test-owner",
                accessToken: "corrected-station-token", refreshToken: "corrected-refresh", expiresAt: Date().addingTimeInterval(600), authenticatedAt: nil)
        }
        fixture.hub.startIdentityRelay()
        let socket = try XCTUnwrap(fixture.sockets.first)
        socket.emit(#"{"type":"relayAuthResult","status":"verified"}"#)
        let pending = Task { try await fixture.hub.prepareAccountSecurityAccess() }
        try await waitUntil { socket.registrations.count == 1 }
        socket.emit(#"{"type":"relayAck","for":"relayRegisterAccount","ok":true}"#)
        try await pending.value
        XCTAssertEqual(fixture.signIns, 1)
        XCTAssertEqual(fixture.portalSignIns, 0)
        XCTAssertEqual(fixture.hub.signedInAccount, "test-owner")
        XCTAssertFalse(fixture.hub.needsAccountSignIn)
        XCTAssertTrue(socket.registrations[0].contains("corrected-station-token"))
        XCTAssertFalse(socket.registrations[0].contains("test-station-token"))
        XCTAssertFalse(socket.registrations[0].contains("test-portal-token"))
    }

    func testCancelledAccessCannotProceedWithAnAlreadyRegisteredAccount() async throws {
        let fixture = try StationAccountFixture(); defer { fixture.cleanup() }
        let socket = try await connected(fixture)
        socket.emit(#"{"type":"relayAck","for":"relayRegisterAccount","ok":true}"#)
        try await fixture.hub.prepareAccountSecurityAccess()
        let access = Task { try await fixture.hub.prepareAccountSecurityAccess() }
        access.cancel()
        do { try await access.value; XCTFail("cancelled operation reused account registration") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(socket.registrations.count, 1)
    }

    func testBackgroundSecurityAccessUsesSavedAuthorizationAndNeverStartsSignIn() async throws {
        let fixture = try StationAccountFixture(); defer { fixture.cleanup() }
        let socket = try await connected(fixture)
        socket.emit(#"{"type":"relayAck","for":"relayRegisterAccount","ok":true}"#)
        try await fixture.hub.prepareAccountSecurityAccess(allowSignIn: false)
        try await fixture.hub.accountAuth.clearSession()
        do {
            try await fixture.hub.prepareAccountSecurityAccess(allowSignIn: false)
            XCTFail("Missing saved authorization requires an explicit sign-in")
        } catch { XCTAssertEqual(error as? AccountLoginError, .signInRequired) }
        XCTAssertEqual(fixture.sockets.count, 1)
        XCTAssertEqual(socket.registrations.count, 1)
    }

    func testRegistrationTimeoutReconnectsAndCannotAcceptTheOldSocketAck() async throws {
        let fixture = try StationAccountFixture(); defer { fixture.cleanup() }
        let old = try await connected(fixture)
        do { try await fixture.hub.prepareAccountSecurityAccess(registrationTimeout: 0.02); XCTFail("missing acknowledgment admitted setup") }
        catch { XCTAssertEqual(error.localizedDescription, RemoteRecoveryTransportError.registrationRequired.localizedDescription) }
        XCTAssertTrue(old.cancelled)
        let next = try XCTUnwrap(fixture.sockets.last)
        XCTAssertFalse(next === old)
        old.emit(#"{"type":"relayAck","for":"relayRegisterAccount","ok":true}"#)
        let retry = Task { try await fixture.hub.prepareAccountSecurityAccess() }
        next.emit(#"{"type":"relayAuthResult","status":"verified"}"#)
        try await waitUntil { next.registrations.count == 1 }
        next.emit(#"{"type":"relayAck","for":"relayRegisterAccount","ok":true}"#)
        try await retry.value
    }

    func testVerificationRenewsOnlyStationAuthorizationWhilePortalStaysSignedIn() async throws {
        for state in ["missing", "refresh_pending", "invalid_grant"] {
            let fixture = try StationAccountFixture(); defer { fixture.cleanup() }
            let socket = try await connected(fixture)
            socket.emit(#"{"type":"relayAck","for":"relayRegisterAccount","ok":true}"#)
            try await fixture.hub.prepareAccountSecurityAccess()
            let saved = try XCTUnwrap(fixture.stationStorage.read())
            if state == "missing" { try fixture.stationStorage.write(nil) }
            else if state == "refresh_pending" {
                try fixture.stationStorage.write(AccountSessionRecord(session: saved.session, refreshPending: true))
            } else {
                let expired = AccountLoginSession(configuration: saved.session.configuration, subject: saved.session.subject,
                    accessToken: "expired", refreshToken: saved.session.refreshToken, expiresAt: .distantPast, authenticatedAt: nil)
                try fixture.stationStorage.write(AccountSessionRecord(session: expired))
            }
            fixture.authorize = {
                XCTAssertEqual(fixture.hub.accountAuth.configuration?.resource, fixture.origin)
                XCTAssertTrue(fixture.hub.accountSignInInProgress)
                XCTAssertTrue(fixture.hub.needsAccountSignIn)
                return saved.session
            }
            try await fixture.hub.prepareVerificationAccount(account: AstationIdentity.shared.id)
            XCTAssertEqual(fixture.signIns, 1, state)
            XCTAssertEqual(fixture.hub.signedInAccount, "test-owner")
            XCTAssertFalse(fixture.hub.accountSignInRequired)
            XCTAssertFalse(fixture.hub.stationAccountSignInRequired)
            XCTAssertFalse(fixture.hub.needsAccountSignIn)
            XCTAssertFalse(fixture.hub.accountSignInInProgress)
            XCTAssertEqual(socket.registrations.count, 1)
            XCTAssertFalse(socket.registrations[0].contains("test-portal-token"))
        }
    }

    func testVerificationRecoversMissingPortalAndInterruptedStationRefreshForTheSavedOwner() async throws {
        let fixture = try StationAccountFixture(); defer { fixture.cleanup() }
        let portal = try XCTUnwrap(fixture.portalStorage.read())
        let station = try XCTUnwrap(fixture.stationStorage.read())
        try fixture.portalStorage.write(nil)
        try fixture.stationStorage.write(AccountSessionRecord(session: station.session, refreshPending: true))
        fixture.hub.refreshProjects()
        try await waitUntil { fixture.hub.projectLoadError != nil }
        XCTAssertNil(fixture.hub.signedInAccount)
        fixture.hub.startIdentityRelay()
        XCTAssertTrue(fixture.sockets.isEmpty, "signed out")
        fixture.authorizeBoth = { try AccountSignInGrants(portal: portal.session, station: station.session) }
        let generation = fixture.hub.integrationAccountGeneration
        let pending = Task { try await fixture.hub.prepareVerificationAccount(account: AstationIdentity.shared.id) }
        try await waitUntil { !fixture.sockets.isEmpty }
        let socket = try XCTUnwrap(fixture.sockets.first)
        socket.emit(#"{"type":"relayAuthResult","status":"verified"}"#)
        try await waitUntil { socket.registrations.count == 1 }
        socket.emit(#"{"type":"relayAck","for":"relayRegisterAccount","ok":true}"#)
        try await pending.value
        XCTAssertEqual(fixture.modes, [.consent])
        XCTAssertEqual(fixture.portalSignIns + fixture.signIns, 0)
        XCTAssertEqual(fixture.hub.signedInAccount, "test-owner")
        XCTAssertFalse(fixture.hub.needsAccountSignIn)
        XCTAssertEqual(fixture.hub.integrationAccountGeneration, generation)
        XCTAssertTrue(socket.registrations[0].contains("test-station-token"))
        XCTAssertFalse(socket.registrations[0].contains("test-portal-token"))
        XCTAssertEqual(fixture.hub.deviceSessionStore.getAllActive().map(\.id), ["retained-pairing"])
    }

    func testVerificationRecoversPortalRefreshFailuresWithoutSigningInToStationAgain() async throws {
        for state in ["missing", "refresh_pending", "invalid_grant"] {
            let fixture = try StationAccountFixture(); defer { fixture.cleanup() }
            let socket = try await connected(fixture)
            socket.emit(#"{"type":"relayAck","for":"relayRegisterAccount","ok":true}"#)
            let saved = try XCTUnwrap(fixture.portalStorage.read())
            if state == "missing" { try fixture.portalStorage.write(nil) }
            else if state == "refresh_pending" {
                try fixture.portalStorage.write(AccountSessionRecord(session: saved.session, refreshPending: true))
            } else {
                let expired = AccountLoginSession(configuration: saved.session.configuration, subject: saved.session.subject,
                    accessToken: "expired", refreshToken: saved.session.refreshToken, expiresAt: .distantPast, authenticatedAt: nil)
                try fixture.portalStorage.write(AccountSessionRecord(session: expired))
            }
            fixture.hub.refreshProjects()
            try await waitUntil { fixture.hub.accountSignInRequired && fixture.hub.projectLoadError != nil }
            XCTAssertTrue(socket.cancelled, state)
            fixture.authorizePortal = { saved.session }
            let pending = Task { try await fixture.hub.prepareVerificationAccount(account: AstationIdentity.shared.id) }
            try await waitUntil { fixture.sockets.count == 2 }
            let next = fixture.sockets[1]
            next.emit(#"{"type":"relayAuthResult","status":"verified"}"#)
            try await waitUntil { next.registrations.count == 1 }
            next.emit(#"{"type":"relayAck","for":"relayRegisterAccount","ok":true}"#)
            try await pending.value
            XCTAssertEqual(fixture.portalSignIns, 1, state)
            XCTAssertEqual(fixture.signIns, 0, state)
            XCTAssertFalse(fixture.hub.needsAccountSignIn || fixture.hub.isSignedOut)
            XCTAssertEqual(socket.registrations.count, 1)
        }
    }

    func testPortalRecoveryNeverOpensBrowserInBackgroundAndCancellationStopsVerification() async throws {
        let fixture = try StationAccountFixture(); defer { fixture.cleanup() }
        try fixture.portalStorage.write(nil)
        do { try await fixture.hub.prepareAccountSecurityAccess(allowSignIn: false); XCTFail("missing Portal admitted access") }
        catch { XCTAssertEqual(error as? AccountLoginError, .signInRequired) }
        XCTAssertEqual(fixture.portalSignIns, 0)
        XCTAssertEqual(fixture.signIns, 0)
        do { try await fixture.hub.prepareVerificationAccount(account: AstationIdentity.shared.id); XCTFail("cancelled Portal login admitted access") }
        catch { XCTAssertEqual(error as? AccountLoginError, .cancelled) }
        XCTAssertEqual(fixture.portalSignIns, 1)
        XCTAssertEqual(fixture.signIns, 0)
        XCTAssertTrue(fixture.sockets.allSatisfy { $0.registrations.isEmpty })
        XCTAssertTrue(fixture.hub.accountSignInRequired)
        XCTAssertFalse(fixture.hub.accountSignInInProgress)
    }

    func testPortalRecoveryCannotReplaceTheSavedStationOwner() async throws {
        let fixture = try StationAccountFixture(); defer { fixture.cleanup() }
        let saved = try XCTUnwrap(fixture.portalStorage.read())
        try fixture.portalStorage.write(nil)
        fixture.authorizePortal = {
            AccountLoginSession(configuration: saved.session.configuration, subject: "different-owner",
                accessToken: "different-token", refreshToken: "different-refresh", expiresAt: Date().addingTimeInterval(600), authenticatedAt: nil)
        }
        do { try await fixture.hub.prepareVerificationAccount(account: AstationIdentity.shared.id); XCTFail("different owner admitted verification") }
        catch { XCTAssertEqual(error as? AccountLoginError, .changed) }
        XCTAssertNil(fixture.hub.signedInAccount)
        XCTAssertNil(try fixture.portalStorage.read(), "A different browser account cannot replace the saved owner")
        XCTAssertEqual(fixture.signIns, 0)
        XCTAssertTrue(fixture.sockets.allSatisfy { $0.registrations.isEmpty })
    }

    func testPortalRecoveryServiceFailureDoesNotStartBrowserSignIn() async throws {
        let fixture = try StationAccountFixture(tokenStatus: 503); defer { fixture.cleanup() }
        let saved = try XCTUnwrap(fixture.portalStorage.read())
        let expired = AccountLoginSession(configuration: saved.session.configuration, subject: saved.session.subject,
            accessToken: "expired", refreshToken: saved.session.refreshToken, expiresAt: .distantPast, authenticatedAt: nil)
        try fixture.portalStorage.write(AccountSessionRecord(session: expired))
        do { try await fixture.hub.prepareVerificationAccount(account: AstationIdentity.shared.id); XCTFail("unavailable Portal admitted verification") }
        catch { XCTAssertEqual(error as? AccountLoginError, .unavailable) }
        XCTAssertEqual(fixture.portalSignIns, 0)
        XCTAssertEqual(fixture.signIns, 0)
        XCTAssertTrue(fixture.sockets.allSatisfy { $0.registrations.isEmpty })
    }

    func testSignOutDuringPortalRecoveryFencesLateLogin() async throws {
        let fixture = try StationAccountFixture(); defer { fixture.cleanup() }
        let saved = try XCTUnwrap(fixture.portalStorage.read())
        try fixture.portalStorage.write(nil)
        var reply: CheckedContinuation<AccountLoginSession, Error>?
        fixture.authorizePortal = { try await withCheckedThrowingContinuation { reply = $0 } }
        let pending = Task { try await fixture.hub.prepareVerificationAccount(account: AstationIdentity.shared.id) }
        try await waitUntil { reply != nil }
        try await fixture.hub.signOutAccount()
        reply?.resume(returning: saved.session)
        do { try await pending.value; XCTFail("signed-out verification resumed") }
        catch { XCTAssertEqual(error as? AccountLoginError, .changed) }
        XCTAssertNil(try fixture.portalStorage.read())
        XCTAssertNil(try fixture.stationStorage.read())
        XCTAssertNil(fixture.hub.signedInAccount)
        XCTAssertEqual(fixture.signIns, 0)
    }

    func testRelayChangeDuringPortalRecoveryCannotRegisterEitherStation() async throws {
        let fixture = try StationAccountFixture(); defer { fixture.cleanup() }
        let saved = try XCTUnwrap(fixture.portalStorage.read())
        try fixture.portalStorage.write(nil)
        var reply: CheckedContinuation<AccountLoginSession, Error>?
        fixture.authorizePortal = { try await withCheckedThrowingContinuation { reply = $0 } }
        let pending = Task { try await fixture.hub.prepareVerificationAccount(account: AstationIdentity.shared.id) }
        try await waitUntil { reply != nil }
        fixture.hub._testRelayUrlOverride = "https://second-station.example"
        NotificationCenter.default.post(name: .serverInfoChanged, object: nil)
        reply?.resume(returning: saved.session)
        do { try await pending.value; XCTFail("Portal recovery crossed Station origins") }
        catch { XCTAssertEqual(error as? AccountLoginError, .changed) }
        XCTAssertEqual(fixture.signIns, 0)
        XCTAssertNil(fixture.hub.signedInAccount)
        XCTAssertTrue(fixture.sockets.allSatisfy { $0.registrations.isEmpty })
    }

    func testVerificationCancelledSignInIsVisibleAndBackgroundWorkNeverOpensBrowser() async throws {
        let fixture = try StationAccountFixture(); defer { fixture.cleanup() }
        _ = try await connected(fixture)
        try await fixture.hub.accountAuth.clearSession()
        do { try await fixture.hub.prepareAccountSecurityAccess(allowSignIn: false); XCTFail("missing Station token admitted access") }
        catch { XCTAssertEqual(error as? AccountLoginError, .signInRequired) }
        XCTAssertEqual(fixture.signIns, 0)
        XCTAssertTrue(fixture.hub.needsAccountSignIn)
        XCTAssertFalse(fixture.hub.accountSignInRequired, "Station authorization cannot sign out the Portal")
        do { try await fixture.hub.prepareVerificationAccount(account: AstationIdentity.shared.id); XCTFail("cancelled login admitted verification") }
        catch { XCTAssertEqual(error as? AccountLoginError, .cancelled) }
        XCTAssertEqual(fixture.signIns, 1)
        XCTAssertTrue(fixture.hub.stationAccountSignInRequired)
        XCTAssertFalse(fixture.hub.accountSignInInProgress)
    }

    func testSignOutWhileVerificationReauthorizesCannotRestoreTheOldSession() async throws {
        let fixture = try StationAccountFixture(); defer { fixture.cleanup() }
        _ = try await connected(fixture)
        let saved = try XCTUnwrap(fixture.stationStorage.read())
        try await fixture.hub.accountAuth.clearSession()
        var reply: CheckedContinuation<AccountLoginSession, Error>?
        fixture.authorize = { try await withCheckedThrowingContinuation { reply = $0 } }
        let pending = Task { try await fixture.hub.prepareVerificationAccount(account: AstationIdentity.shared.id) }
        try await waitUntil { reply != nil }
        try await fixture.hub.signOutAccount()
        reply?.resume(returning: saved.session)
        do { try await pending.value; XCTFail("signed-out verification resumed") }
        catch { XCTAssertEqual(error as? AccountLoginError, .changed) }
        XCTAssertNil(try fixture.stationStorage.read())
        XCTAssertNil(fixture.hub.signedInAccount)
        XCTAssertTrue(fixture.hub.needsAccountSignIn)
    }

    func testVerificationRejectsAnotherOwnerAfterReauthorization() async throws {
        let fixture = try StationAccountFixture(); defer { fixture.cleanup() }
        let socket = try await connected(fixture)
        let saved = try XCTUnwrap(fixture.stationStorage.read())
        try await fixture.hub.accountAuth.clearSession()
        fixture.authorize = {
            AccountLoginSession(configuration: saved.session.configuration, subject: "different-owner",
                accessToken: "different-token", refreshToken: "different-refresh", expiresAt: Date().addingTimeInterval(600), authenticatedAt: nil)
        }
        do { try await fixture.hub.prepareVerificationAccount(account: AstationIdentity.shared.id); XCTFail("different owner admitted verification") }
        catch { XCTAssertEqual(error as? AccountLoginError, .changed) }
        XCTAssertEqual(socket.registrations.count, 1)
        XCTAssertTrue(fixture.hub.stationAccountSignInRequired)
        XCTAssertEqual(fixture.hub.signedInAccount, "test-owner")
    }

    func testVerificationServiceFailureDoesNotStartBrowserSignIn() async throws {
        let fixture = try StationAccountFixture(tokenStatus: 503); defer { fixture.cleanup() }
        _ = try await connected(fixture)
        let saved = try XCTUnwrap(fixture.stationStorage.read())
        let expired = AccountLoginSession(configuration: saved.session.configuration, subject: saved.session.subject,
            accessToken: "expired", refreshToken: saved.session.refreshToken, expiresAt: .distantPast, authenticatedAt: nil)
        try fixture.stationStorage.write(AccountSessionRecord(session: expired))
        do { try await fixture.hub.prepareVerificationAccount(account: AstationIdentity.shared.id); XCTFail("unavailable service admitted verification") }
        catch { XCTAssertEqual(error as? AccountLoginError, .unavailable) }
        XCTAssertEqual(fixture.signIns, 0)
        XCTAssertEqual(fixture.hub.signedInAccount, "test-owner")
        XCTAssertFalse(fixture.hub.accountSignInRequired)
    }

    func testRelayChangeWhileVerificationReauthorizesCannotRegisterTheNewStation() async throws {
        let fixture = try StationAccountFixture(); defer { fixture.cleanup() }
        let old = try await connected(fixture)
        let saved = try XCTUnwrap(fixture.stationStorage.read())
        try await fixture.hub.accountAuth.clearSession()
        var reply: CheckedContinuation<AccountLoginSession, Error>?
        fixture.authorize = { try await withCheckedThrowingContinuation { reply = $0 } }
        let pending = Task { try await fixture.hub.prepareVerificationAccount(account: AstationIdentity.shared.id) }
        try await waitUntil { reply != nil }
        fixture.hub._testRelayUrlOverride = "https://second-station.example"
        NotificationCenter.default.post(name: .serverInfoChanged, object: nil)
        reply?.resume(returning: saved.session)
        do { try await pending.value; XCTFail("verification crossed Station origins") }
        catch { XCTAssertEqual(error as? AccountLoginError, .changed) }
        XCTAssertEqual(fixture.hub.accountAuth.configuration?.resource, "https://second-station.example")
        XCTAssertEqual(old.registrations.count, 1)
        XCTAssertTrue(fixture.sockets.dropFirst().allSatisfy { $0.registrations.isEmpty })
        XCTAssertTrue(fixture.hub.stationAccountSignInRequired)
    }

    /// The name the newest registration carries.
    private func label(_ socket: StationTestSocket) -> String? {
        socket.registrations.last.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }?["label"] as? String
    }

    func testRenamingThisMacRegistersTheNewNameOnStation() async throws {
        let fixture = try StationAccountFixture(); defer { fixture.cleanup() }
        let socket = try await connected(fixture)
        socket.emit(#"{"type":"relayAck","for":"relayRegisterAccount","ok":true}"#)
        try await fixture.hub.prepareAccountSecurityAccess()
        XCTAssertTrue(fixture.hub.renameThisMac("  Truck "))
        try await waitUntil { socket.registrations.count == 2 }
        XCTAssertEqual(label(socket), "Truck")
        socket.emit(#"{"type":"relayAck","for":"relayRegisterAccount","ok":true}"#)
        try await fixture.hub.prepareAccountSecurityAccess()

        XCTAssertTrue(fixture.hub.renameThisMac("Truck"), "the same name again")
        XCTAssertFalse(fixture.hub.renameThisMac("a\tb"))
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(socket.registrations.count, 2, "nothing is sent when the name didn't change")
        XCTAssertEqual(MacDeviceName.custom(fixture.defaults), "Truck")

        XCTAssertTrue(fixture.hub.renameThisMac(""))
        try await waitUntil { socket.registrations.count == 3 }
        XCTAssertNotEqual(label(socket), "Truck", "an empty name goes back to the computer's")
    }

    private func settings(_ fixture: StationAccountFixture) -> SettingsWindowController {
        _ = NSApplication.shared
        return SettingsWindowController(hubManager: fixture.hub, hotkeyManager: HotkeyManager(defaults: fixture.defaults),
            recordingManager: AudioRecordingManager(defaults: fixture.defaults, applicationCatalog: { [] }))
    }

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

    func testAWindowOpensAtTwoThirdsOfALaptopsScreenAndNoLargerOnABigOne() {
        for screen in [NSRect(x: 0, y: 0, width: 1352, height: 848), NSRect(x: -1512, y: 98, width: 1512, height: 944),
                       NSRect(x: 0, y: 0, width: 2560, height: 1055), NSRect(x: 1512, y: 0, width: 3840, height: 2130)] {
            let frame = ScreenFit.frame(on: screen, smallestWidth: 810)
            XCTAssertEqual(frame.width, min(screen.width * 2 / 3, 1200), accuracy: 1)
            XCTAssertEqual(frame.height, min(screen.height * 3 / 4, 800), accuracy: 1)
            XCTAssertTrue(screen.contains(frame))
            XCTAssertEqual(frame.midX, screen.midX, accuracy: 1)
            XCTAssertEqual(frame.midY, screen.midY, accuracy: 1)
        }
    }

    func testAboutShowsTheBuildTimeInTheOwnersFormat() {
        let shown = AboutView.when("2026-12-28 12:00:30 UTC")
        XCTAssertTrue(shown.contains("2026") && !shown.contains("UTC"), shown)
        XCTAssertEqual(AboutView.when("yesterday"), "yesterday")
    }

    func testOnlyThisMacsRowOffersRename() throws {
        let fixture = try StationAccountFixture(); defer { fixture.cleanup() }
        let settings = settings(fixture)
        let rows = AccountDeviceRow.rows(thisMac: "mac", macName: "Truck", registered: [
            RelayAccountDevice(astationId: "mac", label: "Truck", dataAccount: "mac", registeredAt: 1, lastSeenAt: 1, online: true),
            RelayAccountDevice(astationId: "phone", label: "Wraith", dataAccount: "mac", registeredAt: 1, lastSeenAt: 1, online: true),
        ], members: [.init(id: "mac", roles: ["view", "manage"]), .init(id: "phone", roles: ["view", "control"])], lastSeen: { _ in "" })
        func menu(_ row: AccountDeviceRow) -> [String] {
            settings.deviceMenu(row).items.filter { !$0.isSeparatorItem }.map(\.title)
        }
        XCTAssertEqual(menu(rows[0]), ["Rename This Mac…"])
        XCTAssertEqual(menu(rows[1]), ["Make Manager…", "Change Access…", "Remove Device…"], "each device renames only itself")

        let views = descendants(settings.deviceRowView(rows[1]))
        XCTAssertEqual(views.compactMap { ($0 as? NSTextField)?.stringValue }, ["Wraith", "Can control agents", "Online"])
        XCTAssertEqual(views.compactMap { ($0 as? NSButton)?.accessibilityLabel() }, ["More for Wraith"])
        XCTAssertEqual(descendants(settings.deviceRowView(rows[0])).compactMap { ($0 as? NSTextField)?.stringValue },
            ["Truck", "This Mac", "Manager", "Online"])
        let waiting = AccountDeviceRow(id: "tablet", name: "iPad", thisMac: false, role: .view, online: false, presence: "Last seen 2 hours ago",
            note: "Removing this device didn't finish.", actions: [])
        XCTAssertEqual(descendants(settings.deviceRowView(waiting)).compactMap { ($0 as? NSTextField)?.stringValue },
            ["iPad", "Removing this device didn't finish.", "View only", "Last seen 2 hours ago"])
        XCTAssertTrue(descendants(settings.deviceRowView(waiting)).allSatisfy { !($0 is NSButton) }, "nothing to choose, so no menu")
    }

    func testMakingAManagerIsAskedAboutTheOneDeviceByName() throws {
        let fixture = try StationAccountFixture(); defer { fixture.cleanup() }
        _ = NSApplication.shared
        func shown(_ window: NSWindowController) throws -> [String] {
            let content = try XCTUnwrap(window.window?.contentView)
            // On macOS 15 a button can hold its title in a label of its own.
            func inButton(_ view: NSView) -> Bool { view.superview.map { $0 is NSButton || inButton($0) } ?? false }
            return descendants(content).filter { !$0.isHiddenOrHasHiddenAncestor && !inButton($0) }
                .compactMap { ($0 as? NSButton)?.title ?? ($0 as? NSTextField)?.stringValue }.filter { !$0.isEmpty }
        }
        let offer = ManagerOfferWindowController(hub: fixture.hub)
        offer.device = "tablet"
        offer.render(.none, offerable: true)
        XCTAssertEqual(try shown(offer), ["Make tablet a manager?",
            "It will be able to pair hosts, add or remove devices, change groups and unlock credentials. "
                + "You confirm here, then accept on tablet.", "Cancel", "Continue with Touch ID"])
        offer.render(.none)
        XCTAssertEqual(try shown(offer), ["Can’t make tablet a manager",
            "It’s a manager already, or it’s no longer on your device list.", "Refresh", "Close"])
        offer.render(.declined("tablet"))
        XCTAssertEqual(try shown(offer), ["Offer declined", "tablet declined the offer.", "Refresh", "Close"])

        let request = ManagerAccessWindowController(hub: fixture.hub)
        request.showReview(name: "iPad", expires: 0, choice: false)
        let review = try shown(request)
        XCTAssertEqual(review, ["Make iPad a manager?", "Enter the code shown on iPad.", "Expires in 0:00", "Deny",
            "Approve with Touch ID"], "nothing to refresh while one asks")
    }

    func testDevicesAndSecurityHasFourTabsAndShowsOneAtATime() throws {
        let fixture = try StationAccountFixture(); defer { fixture.cleanup() }
        let settings = settings(fixture)
        let page = settings.makeSecurityView()
        let views = descendants(page)
        XCTAssertTrue(views.contains { ($0 as? NSTextField)?.stringValue == "Devices and Security" })
        let tabs = try XCTUnwrap(views.compactMap { $0 as? NSSegmentedControl }.first)
        XCTAssertEqual((0..<tabs.segmentCount).map { tabs.label(forSegment: $0) }, ["Devices", "Encryption", "Recovery", "This Mac"])
        let panes = page.subviews.filter { $0 is NSScrollView }
        XCTAssertEqual(panes.count, 4)
        func titles(_ pane: NSView) -> [String] {
            descendants(pane).compactMap { $0 as? NSButton }.filter { !$0.isHidden && !$0.title.isEmpty }.map(\.title)
        }
        XCTAssertEqual(panes.map(\.isHidden), [false, true, true, true])
        XCTAssertEqual(titles(panes[0]), ["Add Phone or Tablet…"], "no Refresh, and each device's actions are in its own menu")
        XCTAssertEqual(titles(panes[1]), ["Change Key…"], "Delete Unreadable Items shows only when a key change is stuck")
        XCTAssertEqual(titles(panes[2]), ["Set Up Account Security…", "Show…", "Restore…", "Restore…"])
        XCTAssertEqual(descendants(panes[2]).compactMap { $0 as? NSButton }.dropFirst().compactMap { $0.accessibilityLabel() },
            ["Show Encryption Recovery Key", "Restore an Account", "Restore the Encryption Key"])
        XCTAssertEqual(titles(panes[3]), ["Rename…"], "a repair shows only when it is needed")
        let checks = try XCTUnwrap(descendants(panes[3]).first { ($0 as? NSTextField)?.stringValue == "Device checks" })
        XCTAssertTrue(checks.isHiddenOrHasHiddenAncestor, "off the device list there are no devices to check")
        XCTAssertEqual([SettingsWindowController.devicesReady(1, of: 1), SettingsWindowController.devicesReady(3, of: 3),
            SettingsWindowController.devicesReady(2, of: 3)], ["1 device ready", "3 devices ready", "2 of 3 devices ready"])
        // A pane that isn't the one shown is hidden itself.
        func hidden(_ view: NSView, in pane: NSView) -> Bool {
            view !== pane && (view.isHidden || view.superview.map { hidden($0, in: pane) } == true)
        }
        func states(_ pane: NSView) -> [String] {
            descendants(pane).compactMap { $0 as? NSTextField }.filter { !hidden($0, in: pane) }.map(\.stringValue)
                .filter { ["On", "Changing…", "Saved", "Verified", "Always"].contains($0) }
        }
        XCTAssertEqual(panes.map(states), [[], [], [], ["Always"]],
            "with no key, no kit and no answer from Station, nothing says it is on, saved or verified")

        tabs.selectedSegment = 2
        XCTAssertTrue(tabs.sendAction(tabs.action, to: tabs.target))
        XCTAssertEqual(panes.map(\.isHidden), [true, true, false, true])
    }

    func testADeviceAskingToBeAManagerShowsALineAtTheTopOfDevices() async throws {
        let fixture = try StationAccountFixture(); defer { fixture.cleanup() }
        let settings = settings(fixture)
        let page = settings.makeSecurityView()
        func reviews() -> [String] {
            descendants(page).compactMap { $0 as? NSButton }.filter { $0.title == "Review…" && !$0.isHiddenOrHasHiddenAncestor }
                .compactMap { $0.accessibilityLabel() }
        }
        XCTAssertEqual(reviews(), [])
        fixture.hub.managerRequests = [ManagerRequestNotice(id: "request-a", name: "Wraith", device: "phone")]
        try await waitUntil { reviews() == ["Review Wraith’s manager request"] }
        XCTAssertTrue(descendants(page).contains {
            ($0 as? NSTextField)?.stringValue == "Wraith asks to be a manager. Enter the code it shows to approve it."
        })
        fixture.hub.managerRequests = []
        try await waitUntil { reviews().isEmpty }
    }

    func testARenameWhileRegisteringSendsTheNewNameAfterTheAck() async throws {
        let fixture = try StationAccountFixture(); defer { fixture.cleanup() }
        let socket = try await connected(fixture)
        var completed = false
        let access = Task { try await fixture.hub.prepareAccountSecurityAccess(); completed = true }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertTrue(fixture.hub.renameThisMac("Truck"))
        XCTAssertEqual(socket.registrations.count, 1)
        socket.emit(#"{"type":"relayAck","for":"relayRegisterAccount","ok":true}"#)
        try await waitUntil { socket.registrations.count == 2 }
        XCTAssertEqual(label(socket), "Truck")
        XCTAssertFalse(completed, "Station still holds the earlier name")
        socket.emit(#"{"type":"relayAck","for":"relayRegisterAccount","ok":true}"#)
        try await access.value
        XCTAssertEqual(socket.registrations.count, 2)
    }

    func testSignOutFencesPendingRegistrationAndRetainsPairing() async throws {
        let fixture = try StationAccountFixture(); defer { fixture.cleanup() }
        let old = try await connected(fixture)
        let pending = Task { try await fixture.hub.prepareAccountSecurityAccess() }
        try await Task.sleep(nanoseconds: 30_000_000)
        try await fixture.hub.signOutAccount()
        XCTAssertTrue(old.cancelled)
        old.emit(#"{"type":"relayAck","for":"relayRegisterAccount","ok":true}"#)
        do { try await pending.value; XCTFail("signed-out operation completed") }
        catch { XCTAssertEqual(error as? AccountLoginError, .changed) }
        XCTAssertNil(fixture.hub.signedInAccount)
        XCTAssertEqual(fixture.hub.deviceSessionStore.getAllActive().count, 1)
    }
}
