import AtemClient
import Foundation
import XCTest
@testable import AstationRemote

private final class LoopbackNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

/// Opt-in integration against the actual local issuer, relay verifier and Postgres.
/// Synthetic identities never enter the user's Keychain, pairing or recovery state.
final class AccountOIDCLoopbackTests: XCTestCase {
    @MainActor
    func testPKCELoginAndRefreshAuthorizeRealSignedRecoveryStorage() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let issuer = environment["R9_TEST_ISSUER"], let resource = environment["R9_TEST_RESOURCE"] else {
            throw XCTSkip("Run the isolated OIDC/relay stack described in docs/r9-local-validation.md")
        }
        guard URL(string: issuer)?.host == "127.0.0.1", URL(string: resource)?.host == "127.0.0.1" else {
            return XCTFail("This integration fixture requires loopback services")
        }
        let configuration = try AccountOIDCConfiguration(issuer: issuer, clientID: "astation-local-r9",
            resource: resource, requiredScope: "astation.remote")
        let client = AccountOIDCClient(configuration: configuration)
        let attempt = try AccountLoginAttempt()
        let callback = "http://127.0.0.1:58432/callback"
        let url = try await client.authorizationURL(attempt: attempt, redirectURI: callback)
        let session = URLSession(configuration: .ephemeral, delegate: LoopbackNoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (html, page) = try await session.data(from: url)
        XCTAssertEqual((page as? HTTPURLResponse)?.statusCode, 200)
        let text = String(decoding: html, as: UTF8.self)
        let expression = try NSRegularExpression(pattern: #"name="request" value="([A-Za-z0-9_-]+)""#)
        let match = try XCTUnwrap(expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)))
        let id = (text as NSString).substring(with: match.range(at: 1))
        var consent = URLRequest(url: URL(string: issuer + "/authorize")!)
        consent.httpMethod = "POST"; consent.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        consent.httpBody = Data("request=\(id)".utf8)
        let (_, answer) = try await session.data(for: consent)
        let location = try XCTUnwrap((answer as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location"))
        let redirect = try XCTUnwrap(URLComponents(string: location))
        let code = try attempt.callbackCode(method: "GET", uri: "/callback?" + XCTUnwrap(redirect.percentEncodedQuery))
        let login = try await client.exchange(code: code, attempt: attempt, redirectURI: callback)
        let renewed = try await client.refresh(login)
        XCTAssertEqual(renewed.subject, login.subject)
        XCTAssertTrue(renewed.refreshToken != login.refreshToken)

        let transport = try RemoteRecoveryHTTP(relayURL: resource, accessToken: { renewed.accessToken })
        let deviceStore = DeviceIdentityFixture()
        defer { withExtendedLifetime(deviceStore) {} }
        // The software identity store uses an HTTPS namespace. All network traffic goes to the loopback services.
        let identityIssuer = "https://issuer.example.test"
        let identity = try deviceStore.load(issuer: identityIssuer, account: renewed.subject)
        var checkpoint: Data?
        func phone() -> RemotePhoneEnrollment {
            RemotePhoneEnrollment(issuer: identityIssuer, owner: renewed.subject, station: resource, transport: transport,
                identity: identity, read: { checkpoint }, write: { checkpoint = $0 }, now: RemoteSystemClock.now)
        }

        let manager = phone()
        var approvals: [RemotePhoneEnrollment.HomeApproval] = []
        let kit = try await manager.prepareHomeManager(name: "Local phone manager", current: { true }) {
            approvals.append($0)
            return true
        }
        XCTAssertEqual(approvals, [.setup, .backup])
        XCTAssertEqual(try phone().setupState(), .pending)
        let savedKit = try RemoteRecoveryKit(text: kit.text())
        try phone().confirmHomeKitSaved(savedKit)
        let reopened = phone()
        XCTAssertEqual(try reopened.setupState(), .enrolled)
        XCTAssertTrue(try reopened.canPairHost())

        let genesis = savedKit.genesisHash
        let membership = try await transport.entries(genesisHash: genesis, after: 0)
        let verified = try MembershipLog.verify(accountId: savedKit.accountID, genesisHash: genesis,
            entries: membership.entries, now: RemoteSystemClock.now())
        XCTAssertEqual(membership.head.seq, 2)
        XCTAssertEqual(verified.head(), try reopened.localMembership().head())
        XCTAssertEqual(verified.members().map(\.deviceId), [identity.publicIdentity.deviceID])
        XCTAssertEqual(verified.member(deviceId: identity.publicIdentity.deviceID)?.roles.sorted(), ["control", "manage", "view"])
        let envelope = try await transport.backup(log: verified)
        XCTAssertEqual(try savedKit.openBackup(envelope).count, 1)
        let denied = try RemoteRecoveryHTTP(relayURL: resource, accessToken: { "invalid-local-fixture-token" })
        do { _ = try await denied.entries(genesisHash: genesis, after: 0); XCTFail("invalid login authorized storage") }
        catch RemoteRecoveryTransportError.authenticationRequired { }
    }
}
