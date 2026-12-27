@testable import AstationRemote
import Foundation
import Security
import XCTest
@testable import Menubar

final class AccountAuthBoundaryTests: XCTestCase {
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
        let reopened = AccountKeychainStorage(service: service)
        let pending = try XCTUnwrap(reopened.read())
        XCTAssertThrowsError(try store.replace(AccountSessionRecord(session: session), with: nil))
        XCTAssertEqual(try reopened.read()?.refreshPending, true)
        try reopened.replace(pending, with: nil)
        try store.write(nil); XCTAssertNil(try store.read())
    }
    /// A sign-in an older Astation kept for an unlocked screen only becomes readable with it locked at the next write.
    func testProvisionedSignInMovesToItsNewProtectionWhenItIsWrittenAgain() throws {
        let service = "build.agora.astation.test-account-\(UUID())"
        let before = AccountKeychainDataStorage(service: service, account: "account-session")
        let after = AccountKeychainDataStorage(service: service, account: "account-session", whileLocked: true)
        defer { try? before.write(nil) }
        func protection() -> String? {
            var item: CFTypeRef?
            SecItemCopyMatching([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                kSecAttrAccount as String: "account-session", kSecUseDataProtectionKeychain as String: true,
                kSecReturnAttributes as String: true] as CFDictionary, &item)
            return (item as? [String: Any])?[kSecAttrAccessible as String] as? String
        }
        do { try before.write(Data([1])) }
        catch {
            if ProcessInfo.processInfo.environment["ASTATION_REQUIRE_KEYCHAIN_TESTS"] != "1" {
                throw XCTSkip("Requires a provisioned XCTest host for Data Protection Keychain")
            }
            throw error
        }
        XCTAssertEqual(protection(), kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
        try after.write(Data([2]))
        XCTAssertEqual(protection(), kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        XCTAssertEqual(try before.read(), Data([2]))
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
