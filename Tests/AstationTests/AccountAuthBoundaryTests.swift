@testable import AstationRemote
import Foundation
import XCTest
@testable import Menubar

final class AccountAuthBoundaryTests: XCTestCase {
    func testRestartCannotReadEitherStagedCredentialUntilBothAreCommitted() throws {
        final class Bytes: AccountDataStorage, @unchecked Sendable {
            private var data: Data?
            func read() -> Data? { data }
            func write(_ data: Data?) { self.data = data }
        }
        let portalBytes = Bytes(), stationBytes = Bytes(), marker = Bytes()
        func open(_ bytes: Bytes) -> AccountKeychainStorage {
            AccountKeychainStorage(bytes: bytes, markerStorage: { _ in marker })
        }
        let settings = try AccountServiceSettings(portalURL: "https://portal.example", issuer: "https://auth.example",
                                                  clientID: "astation", resource: "https://portal.example")
        func session(_ config: AccountOIDCConfiguration, _ token: String) -> AccountLoginSession {
            AccountLoginSession(configuration: config, subject: "test-owner", accessToken: token + "-access",
                                refreshToken: token + "-refresh", expiresAt: Date().addingTimeInterval(600), authenticatedAt: nil)
        }
        let portal = try session(settings.oidcConfiguration, "portal")
        let station = try session(AccountOIDCConfiguration(issuer: settings.issuer, clientID: settings.clientID,
                                                           resource: "https://station.example:8443", requiredScope: "astation.remote"), "station")
        let grants = try AccountSignInGrants(portal: portal, station: station)
        let approval = AccountGrantCommit(grants)
        try open(portalBytes).commit(AccountGrantCommit(grants)) // An earlier approval for these origins.
        try open(stationBytes).stage(AccountSessionRecord(session: station), for: approval)
        XCTAssertNil(try open(stationBytes).read())
        try open(portalBytes).stage(AccountSessionRecord(session: portal), for: approval)
        XCTAssertNil(try open(portalBytes).read())
        XCTAssertNil(try open(stationBytes).read())
        try open(portalBytes).commit(approval)
        XCTAssertEqual(try open(portalBytes).read()?.session, portal.removingAccessToken())
        XCTAssertEqual(try open(stationBytes).read()?.session, station.removingAccessToken())
    }

    func testOutcomeResolutionOptInMatchesTheActiveDevStationAndExactHost() {
        let dev = AccountServerEnvironment.development.stationURL
        let prod = AccountServerEnvironment.production.stationURL
        func permits(_ selected: String, _ configured: String, _ host: String, _ optIn: String?) -> Bool {
            AccountServerEnvironment.permitsOutcomeTest(station: selected, configuredStation: configured,
                                                        host: host, testHost: optIn)
        }
        #if DEBUG
        XCTAssertTrue(permits(dev, dev, "host-a", "host-a"))
        #else
        XCTAssertFalse(permits(dev, dev, "host-a", "host-a"))
        #endif
        XCTAssertFalse(permits(dev, dev, "host-a", nil))
        XCTAssertFalse(permits(dev, dev, "host-b", "host-a"))
        XCTAssertFalse(permits(dev, dev, "", ""))
        XCTAssertFalse(permits(prod, prod, "host-a", "host-a"))
        XCTAssertFalse(permits(dev, prod, "host-a", "host-a"))
        XCTAssertFalse(permits(prod, dev, "host-a", "host-a"))
    }

    func testProvisionedProjectCacheIsDeviceLocalAndClearsOnlyItsOwnItem() throws {
        let storage = AccountKeychainDataStorage(service: "build.agora.astation.test-projects-\(UUID())", account: "linked-projects")
        let cache = PortalProjectCache(storage: storage)
        defer { try? cache.clear() }
        let subject = "ab01234567890123456789012345"
        let metadata = PortalAPIClient.Project(projectId: "p1", appId: "app1", name: "Voice Lab", status: "active")
        let project = AgoraProject(id: "app1", name: "Voice Lab", vendorKey: "app1", signKey: "test-certificate", status: "active", created: 0)
        do { try cache.save(subject: subject, metadata: [metadata], projects: [project], updatedAt: Date()) }
        catch {
            if ProcessInfo.processInfo.environment["ASTATION_REQUIRE_KEYCHAIN_TESTS"] != "1" {
                throw XCTSkip("Requires a provisioned XCTest host for Data Protection Keychain")
            }
            throw error
        }
        XCTAssertEqual(try cache.load(subject: subject)?.projects.first?.signKey, "test-certificate")
        XCTAssertNil(try cache.load(subject: "ab99999999999999999999999999"))
        try cache.clear(); XCTAssertNil(try cache.load(subject: subject))
    }
    func testProvisionedAccountKeychainPreservesRotatingRefreshIntentAndClearsOnlyItsOwnItem() throws {
        let service = "build.agora.astation.test-account-\(UUID())"
        let store = AccountKeychainStorage(service: service)
        defer { try? store.write(nil) }
        let config = try AccountOIDCConfiguration(issuer:"https://auth.example",clientID:"test",resource:"https://station.example",requiredScope:"station:account")
        let session = AccountLoginSession(configuration:config,subject:"ab01234567890123456789012345",
            accessToken:"test-access",refreshToken:"test-refresh",expiresAt:Date().addingTimeInterval(900),authenticatedAt:nil)
        do { try store.write(AccountSessionRecord(session:session)) }
        catch {
            if ProcessInfo.processInfo.environment["ASTATION_REQUIRE_KEYCHAIN_TESTS"] != "1" {
                throw XCTSkip("Requires a provisioned XCTest host for Data Protection Keychain")
            }
            throw error
        }
        let stored = try XCTUnwrap(store.read()).session
        XCTAssertEqual(stored.configuration, session.configuration)
        XCTAssertEqual(stored.subject, session.subject)
        XCTAssertEqual(stored.refreshToken, session.refreshToken)
        XCTAssertEqual(stored.accessToken, "")
        XCTAssertLessThan(stored.expiresAt, Date())
        let raw = AccountKeychainDataStorage(service: service, account: "account-session")
        let data = try XCTUnwrap(raw.read())
        XCTAssertNil(data.range(of: Data(session.accessToken.utf8)))
        try raw.write(PropertyListEncoder().encode(AccountSessionRecord(session: session)))
        XCTAssertEqual(try store.read()?.session.accessToken, "")
        XCTAssertNil(try XCTUnwrap(raw.read()).range(of: Data(session.accessToken.utf8)))
        try store.write(AccountSessionRecord(session:session,refreshPending:true))
        XCTAssertEqual(try store.read()?.refreshPending,true)
        try store.write(nil); XCTAssertNil(try store.read())
    }
    func testAccountConfigurationNeverReusesAgoraServiceConfiguration() {
        let suite = "Astation.account-boundary.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let serviceOnly = AstationAccountAuth(environment: ["ASTATION_SSO_URL": "https://sso2.agora.io"], info: [:], defaults: defaults)
        XCTAssertNil(serviceOnly.configuration)
        let auth = AstationAccountAuth(environment: ["ASTATION_ACCOUNT_CLIENT_ID":"astation-test",
            "ASTATION_ACCOUNT_RESOURCE":"https://station.example", "ASTATION_ACCOUNT_SCOPE":"station:account"], info: [:], defaults: defaults)
        XCTAssertEqual(auth.configuration?.issuer,AccountServiceSettings.defaultIssuer)
        XCTAssertEqual(auth.configuration?.clientID,"astation-test")
        XCTAssertFalse(auth.configuration!.permitsRelay("https://sso2.agora.io"))
        defaults.set("https://old-auth.example", forKey: AccountServiceSettings.issuerKey)
        let derived = AstationAccountAuth(environment: ["ASTATION_PORTAL_URL": "https://agora.build",
            "ASTATION_ACCOUNT_RESOURCE": "https://station.example", "ASTATION_ACCOUNT_SCOPE": "station:account"],
            info: [:], defaults: defaults)
        XCTAssertEqual(derived.configuration?.issuer, "https://auth.agora.build")
        XCTAssertEqual(derived.configuration?.clientID, "astation")
    }

    func testLoopbackIgnoresUnsolicitedRequestsAndCompletesOnlyOnce() async throws {
        let attempt = try AccountLoginAttempt()
        let listener = try await AccountLoopbackListener.bind(attempt: attempt,deadline:.seconds(5))
        do {
            let base = "http://127.0.0.1:\(listener.port)"
            for path in ["/favicon.ico", "/other?state=\(attempt.state)&code=no", "/callback?state=wrong&code=no",
                         "/callback?state=\(attempt.state)&state=\(attempt.state)&code=no"] {
                let (_, response) = try await URLSession.shared.data(from: URL(string: base + path)!)
                XCTAssertEqual((response as? HTTPURLResponse)?.statusCode,400)
            }
            let url = URL(string: base + "/callback?state=\(attempt.state)&code=accepted")!
            let (data, response) = try await URLSession.shared.data(from:url)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode,200)
            XCTAssertFalse(String(decoding:data,as:UTF8.self).contains(attempt.state))
            let code = try await listener.code(); XCTAssertEqual(code,"accepted")
            let (_, replay) = try await URLSession.shared.data(from:url)
            XCTAssertEqual((replay as? HTTPURLResponse)?.statusCode,400)
        } catch { await listener.close(); throw error }
        await listener.close()
    }

    func testBrowserCancellationWithMatchingStateFinishesWithoutWaitingForTimeout() async throws {
        let attempt = try AccountLoginAttempt()
        let listener = try await AccountLoopbackListener.bind(attempt:attempt,deadline:.seconds(5))
        do {
            let url = URL(string:"http://127.0.0.1:\(listener.port)/callback?state=\(attempt.state)&error=access_denied")!
            let (_,response) = try await URLSession.shared.data(from:url)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode,200)
            do { _ = try await listener.code(); XCTFail("cancelled login completed") }
            catch { XCTAssertEqual(error as? AccountLoginError,.cancelled) }
        } catch { await listener.close(); throw error }
        await listener.close()
    }
    func testPostSwitchCancellationSurvivesLoopbackAndRequiresMatchingState() async throws {
        let attempt = try AccountLoginAttempt()
        let listener = try await AccountLoopbackListener.bind(attempt: attempt, deadline: .seconds(5))
        do {
            var callback = URLComponents(string: "http://127.0.0.1:\(listener.port)/callback")!
            func url(state: String) -> URL {
                callback.queryItems = [URLQueryItem(name: "state", value: state),
                    URLQueryItem(name: "error", value: "access_denied"),
                    URLQueryItem(name: "error_description", value: "The account was switched, then this sign-in was cancelled.")]
                return callback.url!
            }
            let (_, wrong) = try await URLSession.shared.data(from: url(state: "other"))
            XCTAssertEqual((wrong as? HTTPURLResponse)?.statusCode, 400)
            let (_, valid) = try await URLSession.shared.data(from: url(state: attempt.state))
            XCTAssertEqual((valid as? HTTPURLResponse)?.statusCode, 200)
            do { _ = try await listener.code(); XCTFail("Accepted cancelled authorization") }
            catch { XCTAssertEqual(error as? AccountLoginError, .cancelledAfterSwitch) }
        } catch { await listener.close(); throw error }
        await listener.close()
    }

}
