import CryptoKit
import Foundation
import XCTest
@testable import AstationRemote

private final class AccountTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var seconds: TimeInterval = 1_800_000_000
    func now() -> Date { lock.lock(); defer { lock.unlock() }; return Date(timeIntervalSince1970: seconds) }
    func advance(_ value: TimeInterval) { lock.lock(); defer { lock.unlock() }; seconds += value }
}
private final class AccountTestStorage: AccountSessionStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var record: AccountSessionRecord?
    private var writes = 0
    var failWrite: Int?
    var failWrites: Set<Int> = []
    var refreshOnly = false
    var onWrite: (@Sendable (AccountSessionRecord?) -> Void)?
    init(_ session: AccountLoginSession) { record = AccountSessionRecord(session: session) }
    func read() throws -> AccountSessionRecord? { lock.lock(); defer { lock.unlock() }; return persisted(record) }
    func write(_ record: AccountSessionRecord?) throws {
        defer { onWrite?(record) }
        lock.lock(); defer { lock.unlock() }; writes += 1
        if writes == failWrite || failWrites.contains(writes) { throw AccountLoginError.storage }
        self.record = persisted(record)
    }
    private func persisted(_ record: AccountSessionRecord?) -> AccountSessionRecord? {
        guard refreshOnly, let record else { return record }
        return record.removingAccessToken()
    }
}
private actor AccountHTTPGate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var released = false
    func wait() async { if !released { await withCheckedContinuation { waiters.append($0) } } }
    func release() { released = true; waiters.forEach { $0.resume() }; waiters.removeAll() }
}
private actor AccountTestHTTP: AccountOIDCHTTP {
    private var responses: [String: (Data, Int)] = [:]
    private var requests: [URLRequest] = []
    private var rotations: [String: (String, Data)] = [:]
    func expectRefresh(_ token: String, resource: String, response: [String: Any]) throws {
        rotations[token] = (resource, try JSONSerialization.data(withJSONObject: response))
    }
    func forms() -> [[String: String]] {
        requests.filter { $0.url?.path == "/token" }.map(Self.form)
    }
    private static func form(_ request: URLRequest) -> [String: String] {
        let fields = URLComponents(string: "?" + String(decoding: request.httpBody ?? Data(), as: UTF8.self))?.queryItems ?? []
        return Dictionary(uniqueKeysWithValues: fields.map { ($0.name, $0.value ?? "") })
    }
    private var refusals: [String: (Data, Int)] = [:]
    func refuseOnce(_ refresh: String, code: String, status: Int) throws {
        refusals[refresh] = (try JSONSerialization.data(withJSONObject: ["error": code]), status)
    }
    var tokenGate: AccountHTTPGate?
    func set(_ path: String, _ object: [String: Any], status: Int = 200) throws {
        responses[path] = (try JSONSerialization.data(withJSONObject: object), status)
    }
    private var afterSpend: [String: (Data, Int)] = [:]
    func setAfterSpend(_ path: String, _ object: [String: Any]) throws {
        afterSpend[path] = (try JSONSerialization.data(withJSONObject: object), 200)
    }
    func blockTokens(_ gate: AccountHTTPGate) { tokenGate = gate }
    private var undeliveredSpends = 0
    private var offlineAfterSpend = false
    private var spent = false
    func failSpendsBeforeDelivery(_ count: Int) { undeliveredSpends = count }
    func goOfflineAfterSpend() { offlineAfterSpend = true }
    private var whileSpending: (@Sendable () -> Void)?
    func duringSpend(_ action: @escaping @Sendable () -> Void) { whileSpending = action }
    func sendSpending(_ request: URLRequest) async throws -> (Data, Int) {
        if undeliveredSpends > 0 { undeliveredSpends -= 1; throw AccountRequestNotSent() }
        whileSpending?()
        defer { spent = true }
        return try await send(request)
    }
    func send(_ request: URLRequest) async throws -> (Data, Int) {
        requests.append(request)
        let path = request.url!.path
        if offlineAfterSpend, spent { throw AccountLoginError.unavailable }
        if spent, let response = afterSpend[path] { return response }
        if path == "/token", let gate = tokenGate { await gate.wait() }
        if path == "/token", let token = Self.form(request)["refresh_token"], let refusal = refusals.removeValue(forKey: token) {
            return refusal
        }
        if path == "/token", let token = Self.form(request)["refresh_token"], let expected = rotations.removeValue(forKey: token) {
            guard expected.0 == Self.form(request)["resource"] else { throw AccountLoginError.rejected }
            return (expected.1, 200)
        }
        guard let response = responses[path] else { throw AccountLoginError.unavailable }
        return response
    }
    func count(_ path: String) -> Int { requests.filter { $0.url?.path == path }.count }
    func last(_ path: String) -> URLRequest? { requests.last { $0.url?.path == path } }
}
private enum AccountAPIFailure: Error, Equatable { case unauthorized, forbidden }
/// A loopback port with nothing listening, so a connection is refused before any request is sent.
private func refusedLoopbackPort() -> Int {
    let fd = socket(AF_INET, SOCK_STREAM, 0); defer { close(fd) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
        bind(fd, pointer, length) == 0 ? getsockname(fd, pointer, &length) : -1
    } }
    return Int(UInt16(bigEndian: address.sin_port))
}
private actor AccountProtectedResource {
    private let rejectedToken: String
    private let alwaysReject: Bool
    private let forbidden: Bool
    private let gate: AccountHTTPGate?
    private var calls: [String] = []
    init(rejectedToken: String, alwaysReject: Bool = false, forbidden: Bool = false, gate: AccountHTTPGate? = nil) {
        self.rejectedToken = rejectedToken; self.alwaysReject = alwaysReject; self.forbidden = forbidden; self.gate = gate
    }
    func get(_ token: String) async throws -> String {
        calls.append(token)
        if forbidden { throw AccountAPIFailure.forbidden }
        if token == rejectedToken {
            if let gate { await gate.wait() }
            throw AccountAPIFailure.unauthorized
        }
        if alwaysReject { throw AccountAPIFailure.unauthorized }
        return "authorized"
    }
    func count() -> Int { calls.count }
}
private struct AccountFixture {
    let config: AccountOIDCConfiguration
    let key = P256.Signing.PrivateKey()
    let clock = AccountTestClock()
    let http = AccountTestHTTP()
    let attempt: AccountLoginAttempt
    let client: AccountOIDCClient
    static let subject = "ab01234567890123456789012345"

    init(issuer: String = "https://auth.example", resource: String = "https://station.example",
         requiredScope: String = "station:account", additionalScopes: [String] = [], clientID: String = "astation") throws {
        config = try AccountOIDCConfiguration(issuer: issuer, clientID: clientID, resource: resource, requiredScope: requiredScope, additionalScopes: additionalScopes)
        attempt = try AccountLoginAttempt()
        client = AccountOIDCClient(configuration: config, http: http, now: { [clock] in clock.now() })
    }
    func prepare() async throws {
        try await http.set("/.well-known/openid-configuration", ["issuer": config.issuer,
            "authorization_endpoint": config.issuer + "/authorize", "token_endpoint": config.issuer + "/token", "jwks_uri": config.issuer + "/keys"])
        try await keys(kid: "one")
        try await response()
    }
    func keys(kid: String, afterSpend: Bool = false) async throws {
        let raw = key.publicKey.x963Representation
        let set: [String: Any] = ["keys": [["kid": kid, "kty": "EC", "crv": "P-256", "alg": "ES256", "use": "sig",
            "x": AccountOIDCClient.encode(raw.subdata(in: 1..<33)), "y": AccountOIDCClient.encode(raw.subdata(in: 33..<65))]]]
        if afterSpend { try await http.setAfterSpend("/keys", set) } else { try await http.set("/keys", set) }
    }
    func jwt(_ overrides: [String: Any] = [:], id: Bool = false, header: [String: Any] = [:], signer: P256.Signing.PrivateKey? = nil) throws -> String {
        let now = Int64(clock.now().timeIntervalSince1970)
        var payload: [String: Any] = ["iss": config.issuer, "sub": Self.subject, "aud": id ? config.clientID : config.resource,
            "iat": now, "exp": now + (id ? 3600 : 900), "client_id": config.clientID, "scope": "openid " + config.apiScopes.joined(separator: " ")]
        if id { payload["nonce"] = attempt.nonce; payload["auth_time"] = now }
        if config.mobileRedirectURI != nil { payload["auth_time"] = now }
        payload.merge(overrides) { _, next in next }
        var fields: [String: Any] = ["typ": id ? "JWT" : "at+jwt", "alg": "ES256", "kid": "one"]
        fields.merge(header) { _, next in next }
        let signed = AccountOIDCClient.encode(try JSONSerialization.data(withJSONObject: fields)) + "." + AccountOIDCClient.encode(try JSONSerialization.data(withJSONObject: payload))
        return signed + "." + AccountOIDCClient.encode(try (signer ?? key).signature(for: Data(signed.utf8)).rawRepresentation)
    }
    func response(access: [String: Any] = [:], id: [String: Any] = [:], header: [String: Any] = [:], refresh: String = "refresh-one", includeID: Bool = true) async throws {
        var body: [String: Any] = ["token_type": "Bearer", "refresh_token": refresh, "access_token": try jwt(access, header: header)]
        if includeID { body["id_token"] = try jwt(id, id: true, header: header["kid"].map { ["kid": $0] } ?? [:]) }
        try await http.set("/token", body)
    }
    func exchange() async throws -> AccountLoginSession { try await client.exchange(code: "code", attempt: attempt, redirectURI: "http://127.0.0.1:49152/callback") }
    func provider(_ store: AccountTestStorage) -> AccountTokenProvider {
        AccountTokenProvider(configuration: config, client: client, storage: store, now: { [clock] in clock.now() })
    }
}

final class AccountOIDCTests: XCTestCase {
    private static let unauthorized: @Sendable (Error) -> Bool = { $0 as? AccountAPIFailure == .unauthorized }

    private let callback = "http://127.0.0.1:49152/callback"

    private func portalFixture(_ origin: String = "https://portal.example") throws -> AccountFixture {
        try AccountFixture(resource: origin, requiredScope: "agora:projects", additionalScopes: ["agora:certificates"])
    }

    private func station(_ f: AccountFixture, origin: String = "https://station.example:8443") throws -> AccountOIDCConfiguration {
        try AccountOIDCConfiguration(issuer: f.config.issuer, clientID: f.config.clientID,
                                     resource: origin, requiredScope: "astation.remote")
    }

    private func groupedResponse(_ f: AccountFixture, _ station: AccountOIDCConfiguration,
                                 portalClaims: [String: Any] = [:], stationClaims: [String: Any] = [:],
                                 stationRefresh: String = "station-refresh") async throws {
        var claims: [String: Any] = ["aud": station.resource, "scope": "astation.remote"]
        claims.merge(stationClaims) { _, new in new }
        try await f.http.set("/token", ["id_token": f.jwt(id: true), "token_type": "Bearer",
            "access_token": f.jwt(portalClaims), "refresh_token": "portal-refresh"])
        try await f.http.expectRefresh("portal-refresh", resource: station.resource,
            response: ["token_type": "Bearer", "access_token": f.jwt(claims), "refresh_token": stationRefresh])
    }

    func testOneAuthorizationNamesBothExactResourcesForSignInAndSwitch() async throws {
        for (portalOrigin, stationOrigin) in [("https://dev.agora.build", "https://station-dev.agora.build"),
                                               ("https://agora.build", "https://station.agora.build"),
                                               ("https://dev.agora.build", "https://station.example:8443")] {
            let f = try portalFixture(portalOrigin), selected = try station(f, origin: stationOrigin)
            try await f.prepare()
            for (mode, prompt) in [(AccountAuthorizationMode.selectAccount, "select_account consent"), (.consent, "consent")] {
                let url = try await f.client.authorizationURL(attempt: f.attempt, redirectURI: callback, mode: mode, station: selected)
                let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
                func values(_ key: String) -> [String] { items.filter { $0.name == key }.compactMap(\.value) }
                XCTAssertEqual(values("resource"), [portalOrigin, stationOrigin])
                XCTAssertEqual(values("scope"), ["openid profile offline_access agora:projects agora:certificates astation.remote"])
                XCTAssertEqual(values("prompt"), [prompt])
                XCTAssertEqual(values("state"), [f.attempt.state])
                XCTAssertEqual(values("nonce"), [f.attempt.nonce])
                XCTAssertEqual(values("code_challenge"), [f.attempt.challenge])
                XCTAssertEqual(values("code_challenge_method"), ["S256"])
            }
        }
    }

    func testOneCodeAndConcurrentResourceRotationsUseOneDurableRefreshFamily() async throws {
        let f = try portalFixture(), selected = try station(f)
        try await f.prepare()
        try await groupedResponse(f, selected)
        let pair = try await f.client.exchangeAccountGrants(code: "only-code", attempt: f.attempt, redirectURI: callback, station: selected)
        let initial = await f.http.forms()
        XCTAssertEqual(initial, [
            ["resource": f.config.resource, "grant_type": "authorization_code", "client_id": f.config.clientID,
             "code": "only-code", "code_verifier": f.attempt.verifier, "redirect_uri": callback],
            ["grant_type": "refresh_token", "client_id": f.config.clientID, "refresh_token": "portal-refresh", "resource": selected.resource]
        ])
        let store = AccountTestStorage(pair.portal)
        store.refreshOnly = true
        let first = f.provider(store)
        try await first.install(pair)
        XCTAssertEqual(try store.read()?.session.refreshToken, "station-refresh")
        let resumed = f.provider(store)
        let portalJWT = try f.jwt()
        let stationJWT = try f.jwt(["aud": selected.resource, "scope": "astation.remote"])
        try await f.http.expectRefresh("station-refresh", resource: f.config.resource,
            response: ["token_type": "Bearer", "access_token": portalJWT, "refresh_token": "rotation-3"])
        try await f.http.expectRefresh("rotation-3", resource: selected.resource,
            response: ["token_type": "Bearer", "access_token": stationJWT, "refresh_token": "rotation-4"])
        let gate = AccountHTTPGate()
        await f.http.blockTokens(gate)
        let portalRequest = Task { try await resumed.validToken() }
        try await waitUntil { await f.http.count("/token") == 3 }
        let stationRequest = Task { try await resumed.validToken(for: selected) }
        await gate.release()
        let portalToken = try await portalRequest.value
        let stationToken = try await stationRequest.value
        XCTAssertEqual(portalToken, portalJWT)
        XCTAssertEqual(stationToken, stationJWT)
        let cachedPortal = try await resumed.validToken(), cachedStation = try await resumed.validToken(for: selected)
        XCTAssertEqual(cachedPortal, portalJWT)
        XCTAssertEqual(cachedStation, stationJWT)
        let forms = await f.http.forms()
        XCTAssertEqual(forms.count, 4)
        XCTAssertEqual(try store.read()?.session.refreshToken, "rotation-4")
        XCTAssertEqual(try store.read()?.station, selected)
        XCTAssertEqual(try store.read()?.session.accessToken, "")
    }

    func testInitialStationGrantRetriesOnlyAnUnspentTargetRefusal() async throws {
        let f = try portalFixture(), selected = try station(f)
        try await f.prepare()
        try await groupedResponse(f, selected)
        try await f.http.refuseOnce("portal-refresh", code: "invalid_target", status: 400)
        let pair = try await f.client.exchangeAccountGrants(code: "code", attempt: f.attempt, redirectURI: callback, station: selected)
        XCTAssertEqual(pair.portal.refreshToken, pair.station.refreshToken)
        let forms = await f.http.forms()
        XCTAssertEqual(forms.map { $0["grant_type"] }, ["authorization_code", "refresh_token", "refresh_token"])
        XCTAssertEqual(forms[1], forms[2])
    }

    func testInitialStationRefreshNeverReplaysAfterAnyServerError() async throws {
        let f = try portalFixture(), selected = try station(f)
        try await f.prepare()
        for code in ["temporarily_unavailable", "invalid_target"] {
            try await groupedResponse(f, selected)
            try await f.http.refuseOnce("portal-refresh", code: code, status: 503)
            let before = await f.http.count("/token")
            do {
                _ = try await f.client.exchangeAccountGrants(code: "code", attempt: f.attempt, redirectURI: callback, station: selected)
                XCTFail("Replayed a possibly spent credential")
            } catch { XCTAssertEqual(error as? AccountLoginError, .unavailable) }
            let after = await f.http.count("/token")
            XCTAssertEqual(after, before + 2)
        }
    }

    func testRemovedStationLeavesTheRefreshCredentialUsableOnlyForPortal() async throws {
        let f = try portalFixture(), selected = try station(f)
        try await f.prepare()
        try await groupedResponse(f, selected)
        let pair = try await f.client.exchangeAccountGrants(code: "code", attempt: f.attempt, redirectURI: callback, station: selected)
        let store = AccountTestStorage(pair.portal)
        store.refreshOnly = true
        try await f.provider(store).install(pair)
        let restored = f.provider(store)
        try await f.http.set("/token", ["error": "invalid_target"], status: 400)
        do { _ = try await restored.validToken(for: selected); XCTFail("Authorized a removed Station") }
        catch { XCTAssertEqual(error as? AccountLoginError, .invalidTarget) }
        let afterRefusal = try XCTUnwrap(store.read())
        XCTAssertNil(afterRefusal.station)
        XCTAssertFalse(afterRefusal.refreshPending)
        XCTAssertEqual(afterRefusal.session.refreshToken, pair.station.refreshToken)
        let token = try f.jwt()
        try await f.http.expectRefresh(pair.station.refreshToken, resource: f.config.resource,
            response: ["token_type": "Bearer", "refresh_token": "portal-next", "access_token": token])
        let portal = try await restored.validToken()
        XCTAssertEqual(portal, token)
        do { _ = try await restored.validToken(for: selected); XCTFail("Retried the removed Station") }
        catch { XCTAssertEqual(error as? AccountLoginError, .signInRequired) }
        let forms = await f.http.forms()
        XCTAssertEqual(forms.count, 4)
    }

    func testGroupedAuthorizationRejectsAliasedOrUnboundResourcesBeforeDiscovery() async throws {
        let f = try portalFixture()
        for invalid in [
            try station(f, origin: "https://PORTAL.example:443"),
            try station(f, origin: "https://station.example/path"),
            try AccountOIDCConfiguration(issuer: "https://other.example", clientID: f.config.clientID,
                                         resource: "https://station.example", requiredScope: "astation.remote"),
            try AccountOIDCConfiguration(issuer: f.config.issuer, clientID: "astation-ios",
                                         resource: "https://station.example", requiredScope: "astation.remote")
        ] {
            do {
                _ = try await f.client.authorizationURL(attempt: f.attempt, redirectURI: callback, mode: .consent, station: invalid)
                XCTFail("Accepted a mismatched resource")
            } catch { XCTAssertEqual(error as? AccountLoginError, .configuration) }
        }
        let discoveries = await f.http.count("/.well-known/openid-configuration")
        XCTAssertEqual(discoveries, 0)
    }

    func testIncompleteOrOverbroadAccountApprovalRefusesTheAttempt() async throws {
        let f = try portalFixture(), selected = try station(f)
        try await f.prepare()
        // The issuer repeats its Portal-only response for the Station refresh.
        func refused(_ expected: AccountLoginError, requests: Int = 2) async {
            let before = await f.http.count("/token")
            do {
                _ = try await f.client.exchangeAccountGrants(code: "code", attempt: f.attempt, redirectURI: callback, station: selected)
                XCTFail("Accepted invalid resource grants")
            } catch { XCTAssertEqual(error as? AccountLoginError, expected) }
            let after = await f.http.count("/token")
            XCTAssertEqual(after, before + requests)
        }
        await refused(.invalidResponse)
        for wrong: [String: Any] in [["aud": "https://station.example"], ["aud": [selected.resource, f.config.resource]],
                                     ["scope": "astation.remote agora:projects"], ["scope": "profile"],
                                     ["sub": "ab11234567890123456789012345"], ["iss": "https://other.example"], ["client_id": "another-client"]] {
            try await groupedResponse(f, selected, stationClaims: wrong)
            await refused(.rejected)
        }
        for wrong: [String: Any] in [["aud": selected.resource], ["scope": "agora:projects"],
                                     ["scope": "agora:projects agora:certificates astation.remote"]] {
            try await groupedResponse(f, selected, portalClaims: wrong)
            await refused(.rejected, requests: 1)
        }
        try await groupedResponse(f, selected, stationRefresh: "portal-refresh")
        await refused(.invalidResponse)
    }

    func testMobileRedirectsAreExactAndCannotChangeTheMacCallback() async throws {
        for (clientID, redirect) in [
            ("astation-ios", "build.agora.astation.ios:/oauth/callback"),
            ("astation-android", "build.agora.astation.android:/oauth/callback")
        ] {
            let f = try AccountFixture(requiredScope: "astation.remote", clientID: clientID)
            try await f.prepare()
            let url = try await f.client.authorizationURL(attempt: f.attempt, redirectURI: redirect)
            let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
            XCTAssertEqual(items.first { $0.name == "redirect_uri" }?.value, redirect)
            XCTAssertEqual(items.first { $0.name == "resource" }?.value, f.config.resource)
            XCTAssertEqual(items.first { $0.name == "code_challenge_method" }?.value, "S256")
            let callback = URL(string: redirect + "?code=abc&state=" + f.attempt.state)!
            XCTAssertEqual(try f.attempt.mobileCallbackCode(url: callback, configuration: f.config), "abc")
            for invalid in [redirect + "/", redirect + "?other=x", "http://127.0.0.1:1234/callback",
                            "build.agora.other:/oauth/callback", redirect.replacingOccurrences(of: ":/", with: "://")] {
                do {
                    _ = try await f.client.authorizationURL(attempt: f.attempt, redirectURI: invalid)
                    XCTFail("Invalid mobile redirect accepted: \(invalid)")
                } catch { XCTAssertEqual(error as? AccountLoginError, .configuration) }
            }
            for invalid in [redirect + "?code=abc&state=wrong", redirect + "?code=a&code=b&state=" + f.attempt.state,
                            redirect + "?code=a&state=" + f.attempt.state + "&state=" + f.attempt.state,
                            redirect + "?code=a&state=" + f.attempt.state + "#fragment",
                            redirect + "/?code=a&state=" + f.attempt.state] {
                XCTAssertThrowsError(try f.attempt.mobileCallbackCode(url: URL(string: invalid)!, configuration: f.config))
            }
            let session = try await f.client.exchange(code: "abc", attempt: f.attempt, redirectURI: redirect)
            XCTAssertEqual(session.subject, AccountFixture.subject)
        }
        let mac = try AccountFixture(); try await mac.prepare()
        do {
            _ = try await mac.client.authorizationURL(attempt: mac.attempt, redirectURI: "build.agora.astation.ios:/oauth/callback")
            XCTFail("Mac accepted a mobile callback")
        } catch { XCTAssertEqual(error as? AccountLoginError, .configuration) }
        _ = try await mac.client.authorizationURL(attempt: mac.attempt, redirectURI: "http://127.0.0.1:1234/callback")
    }

    private func phoneFixture() throws -> AccountFixture {
        let f = try AccountFixture(resource: "https://portal.example", requiredScope: "integrations:read",
            additionalScopes: ["integrations:approve", "agora:projects", "agora:certificates"], clientID: "astation-ios")
        XCTAssertEqual(f.config, try .phonePortal(issuer: f.config.issuer, clientID: f.config.clientID, resource: f.config.resource))
        return f
    }

    private func phoneProvider(_ f: AccountFixture, _ station: AccountOIDCConfiguration, _ store: AccountTestStorage) throws -> AccountTokenProvider {
        try AccountTokenProvider(phonePortal: f.config, station: station, client: f.client, storage: store,
                                 now: { [clock = f.clock] in clock.now() })
    }

    func testPhonePortalGrantAsksForIntegrationsAndAgoraTogetherWithTheStation() async throws {
        let f = try phoneFixture(), selected = try station(f), redirect = try XCTUnwrap(f.config.mobileRedirectURI)
        try await f.prepare()
        let url = try await f.client.authorizationURL(attempt: f.attempt, redirectURI: redirect, mode: .consent, station: selected)
        let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(items.filter { $0.name == "resource" }.map(\.value), [f.config.resource, selected.resource])
        XCTAssertEqual(items.filter { $0.name == "scope" }.map(\.value),
            ["openid profile offline_access integrations:read integrations:approve agora:projects agora:certificates astation.remote"])

        try await groupedResponse(f, selected)
        let pair = try await f.client.exchangeAccountGrants(code: "code", attempt: f.attempt, redirectURI: redirect, station: selected)
        let store = AccountTestStorage(pair.portal), provider = try phoneProvider(f, selected, store)
        try await provider.install(pair)
        let grant = try await provider.current(for: f.config)
        XCTAssertEqual(grant?.station, selected)
        let portalToken = try await provider.validToken(for: f.config), stationToken = try await provider.validToken(for: selected)
        XCTAssertEqual(portalToken, pair.portal.accessToken)
        XCTAssertEqual(stationToken, pair.station.accessToken)

        // Part of the permissions is not the grant: the sign-in is refused, not saved with less.
        for scope in ["integrations:read integrations:approve", "agora:projects agora:certificates",
                      "integrations:read integrations:approve agora:projects agora:certificates astation.remote"] {
            try await groupedResponse(f, selected, portalClaims: ["scope": scope])
            do {
                _ = try await f.client.exchangeAccountGrants(code: "code", attempt: f.attempt, redirectURI: redirect, station: selected)
                XCTFail("Accepted a Portal token for \(scope)")
            } catch { XCTAssertEqual(error as? AccountLoginError, .rejected) }
        }
    }

    func testPhoneSignInSavedWithTheOldPortalGrantKeepsTheStationAndAsksForThePortalAgain() async throws {
        let f = try phoneFixture(), selected = try station(f)
        try await f.prepare()
        let old = try AccountOIDCConfiguration(issuer: f.config.issuer, clientID: f.config.clientID, resource: f.config.resource,
                                               requiredScope: "integrations:read", additionalScopes: ["integrations:approve"])
        let authenticated = Int64(f.clock.now().timeIntervalSince1970) - 300
        let saved = AccountLoginSession(configuration: old, subject: AccountFixture.subject, accessToken: "",
            refreshToken: "old-refresh", expiresAt: .distantPast, authenticatedAt: authenticated)
        let store = AccountTestStorage(saved)
        try store.write(AccountSessionRecord(session: saved, station: selected))
        let provider = try phoneProvider(f, selected, store)

        let portal = try await provider.current(for: f.config)
        XCTAssertNil(portal)
        do { _ = try await provider.validToken(for: f.config); XCTFail("Used the old Portal grant") }
        catch { XCTAssertEqual(error as? AccountLoginError, .signInRequired) }
        let kept = try await provider.current(for: selected)
        XCTAssertEqual(kept?.session.subject, AccountFixture.subject)
        XCTAssertEqual(kept?.session.authenticatedAt, authenticated)

        let stationJWT = try f.jwt(["aud": selected.resource, "scope": "astation.remote", "auth_time": authenticated])
        try await f.http.expectRefresh("old-refresh", resource: selected.resource,
            response: ["token_type": "Bearer", "access_token": stationJWT, "refresh_token": "station-refresh"])
        let token = try await provider.validToken(for: selected)
        XCTAssertEqual(token, stationJWT)
        let forms = await f.http.forms()
        XCTAssertEqual(forms.map { $0["resource"] }, [selected.resource])
        let after = try XCTUnwrap(store.read())
        XCTAssertEqual(after.session.configuration, selected)
        XCTAssertEqual(after.session.refreshToken, "station-refresh")
        XCTAssertNil(after.station)
        XCTAssertFalse(after.refreshPending)

        // Left without its Station, the old grant is no sign-in, and a new one can be saved over it.
        let leftover = AccountTestStorage(saved), signedOut = try phoneProvider(f, selected, leftover)
        let nothing = try await signedOut.current()
        XCTAssertNil(nothing)
        try await groupedResponse(f, selected)
        let pair = try await f.client.exchangeAccountGrants(code: "code", attempt: f.attempt,
            redirectURI: try XCTUnwrap(f.config.mobileRedirectURI), station: selected)
        try await signedOut.install(pair)
        XCTAssertEqual(try leftover.read()?.session.configuration, f.config)
    }

    func testMobileRenewalRotatesOnceAndPreservesAuthenticationTime() async throws {
        let f = try AccountFixture(requiredScope: "astation.remote", clientID: "astation-ios")
        try await f.prepare()
        let authenticated = Int64(f.clock.now().timeIntervalSince1970)
        try await f.response(access: ["auth_time": authenticated])
        let old = try await f.client.exchange(code: "abc", attempt: f.attempt, redirectURI: f.config.mobileRedirectURI!)
        let store = AccountTestStorage(old), provider = f.provider(store)
        try await f.response(access: ["auth_time": authenticated], refresh: "refresh-two", includeID: false)
        _ = try await provider.renewToken()
        let current = try await provider.current()
        XCTAssertEqual(current?.session.refreshToken, "refresh-two")
        XCTAssertEqual(current?.session.authenticatedAt, authenticated)
        try await f.response(access: ["auth_time": authenticated + 1], refresh: "refresh-three", includeID: false)
        do { _ = try await provider.renewToken(); XCTFail("Refresh moved auth_time") }
        catch { XCTAssertEqual(error as? AccountLoginError, .rejected) }
        XCTAssertTrue(try XCTUnwrap(store.read()).refreshPending)
    }

    func testSignInKeepsTheVerifiedNameAndPictureThroughRenewal() async throws {
        let f = try AccountFixture(requiredScope: "astation.remote", clientID: "astation-ios")
        try await f.prepare()
        let authenticated = Int64(f.clock.now().timeIntervalSince1970)
        try await f.response(access: ["auth_time": authenticated],
                             id: ["name": "  Ada Lovelace ", "picture": "https://images.example/ada.png"])
        let old = try await f.client.exchange(code: "abc", attempt: f.attempt, redirectURI: f.config.mobileRedirectURI!)
        XCTAssertEqual(old.profile?.name, "Ada Lovelace")
        XCTAssertEqual(old.profile?.picture, "https://images.example/ada.png")
        let store = AccountTestStorage(old), provider = f.provider(store)
        // A renewal without an ID token keeps the profile, in memory and in storage.
        try await f.response(access: ["auth_time": authenticated], refresh: "refresh-two", includeID: false)
        _ = try await provider.renewToken()
        let kept = try await provider.current()?.session.profile
        XCTAssertEqual(kept, old.profile)
        XCTAssertEqual(try XCTUnwrap(store.read()).session.profile, old.profile)
        // A renewed ID token replaces it, and only an https picture is kept.
        try await f.response(access: ["auth_time": authenticated],
                             id: ["name": "Ada", "picture": "http://images.example/ada.png"], refresh: "refresh-three")
        _ = try await provider.renewToken()
        let renewed = try await provider.current()?.session.profile
        XCTAssertEqual(renewed?.name, "Ada")
        XCTAssertNil(renewed?.picture)
        // Sessions saved before profiles existed still load.
        let legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as! [String: Any]
        let loaded = try JSONDecoder().decode(AccountLoginSession.self,
            from: JSONSerialization.data(withJSONObject: legacy.filter { $0.key != "profile" }))
        XCTAssertEqual(loaded.subject, old.subject)
        XCTAssertNil(loaded.profile)
    }

    func testGroupedSignInGivesPortalAndStationTheProfile() async throws {
        let f = try portalFixture(), selected = try station(f)
        try await f.prepare()
        try await f.http.set("/token", ["id_token": f.jwt(["name": "Ada"], id: true), "token_type": "Bearer",
            "access_token": f.jwt(), "refresh_token": "portal-refresh"])
        try await f.http.expectRefresh("portal-refresh", resource: selected.resource,
            response: ["token_type": "Bearer", "access_token": f.jwt(["aud": selected.resource, "scope": "astation.remote"]),
                       "refresh_token": "station-refresh"])
        let pair = try await f.client.exchangeAccountGrants(code: "code", attempt: f.attempt, redirectURI: callback, station: selected)
        XCTAssertEqual(pair.portal.profile?.name, "Ada")
        XCTAssertEqual(pair.station.profile?.name, "Ada")
    }

    func testProfileClaimsAreBoundedAndOptional() {
        XCTAssertNil(AccountProfile(claims: [:]))
        XCTAssertNil(AccountProfile(claims: ["name": "   ", "picture": "javascript:alert(1)"]))
        XCTAssertNil(AccountProfile(claims: ["name": String(repeating: "a", count: 201)]))
        XCTAssertNil(AccountProfile(claims: ["picture": "https://" + String(repeating: "a", count: 2048)]))
        XCTAssertEqual(AccountProfile(claims: ["picture": "https://images.example/p.png"])?.picture, "https://images.example/p.png")
        XCTAssertNil(AccountProfile(claims: ["name": 42, "picture": "https:///p.png"]))
    }

    private func waitUntil(_ predicate: () async -> Bool) async throws {
        for _ in 0..<500 {
            if await predicate() { return }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTFail("Timed out waiting for authorized operation")
        throw AccountLoginError.unavailable
    }

    func testConcurrentAPIRejectionsRotateOnceBeforeExpiry() async throws {
        let f = try AccountFixture(); try await f.prepare(); let old = try await f.exchange()
        let store = AccountTestStorage(old), provider = f.provider(store)
        try await f.response(access: ["jti":"replacement"], refresh: "refresh-two", includeID: false)
        let rejectedGate = AccountHTTPGate(), tokenGate = AccountHTTPGate()
        await f.http.blockTokens(tokenGate)
        let api = AccountProtectedResource(rejectedToken: old.accessToken, gate: rejectedGate)
        let task = Task { try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<12 {
                group.addTask { try await provider.performAuthorized({ try await api.get($0) }, unauthorized: Self.unauthorized) }
            }
            var values: [String] = []; for try await value in group { values.append(value) }; return values
        } }
        try await waitUntil { await api.count() == 12 }
        await rejectedGate.release()
        try await waitUntil { await f.http.count("/token") == 2 }
        await tokenGate.release()
        let values = try await task.value
        XCTAssertEqual(values, Array(repeating: "authorized", count: 12))
        let requests = await f.http.count("/token"), apiCalls = await api.count()
        XCTAssertEqual(requests, 2); XCTAssertEqual(apiCalls, 24)
        XCTAssertEqual(try store.read()?.session.refreshToken, "refresh-two")
        XCTAssertFalse(try XCTUnwrap(store.read()).refreshPending)
    }

    func testLateAPIRejectionReusesTheAlreadyRotatedToken() async throws {
        let f = try AccountFixture(); try await f.prepare(); let old = try await f.exchange()
        let store = AccountTestStorage(old), provider = f.provider(store), gate = AccountHTTPGate()
        let delayed = AccountProtectedResource(rejectedToken: old.accessToken, gate: gate)
        let late = Task { try await provider.performAuthorized({ try await delayed.get($0) }, unauthorized: Self.unauthorized) }
        try await waitUntil { await delayed.count() == 1 }
        try await f.response(access: ["jti":"replacement"], refresh: "refresh-two", includeID: false)
        let api = AccountProtectedResource(rejectedToken: old.accessToken)
        _ = try await provider.performAuthorized({ try await api.get($0) }, unauthorized: Self.unauthorized)
        await gate.release()
        let result = try await late.value
        XCTAssertEqual(result, "authorized")
        let requests = await f.http.count("/token"); XCTAssertEqual(requests, 2)
    }

    func testPersistentUnauthorizedRetriesOnceAndForbiddenNeverRefreshes() async throws {
        for forbidden in [false, true] {
            let f = try AccountFixture(); try await f.prepare(); let old = try await f.exchange()
            let provider = f.provider(AccountTestStorage(old))
            try await f.response(access: ["jti":"replacement"], refresh: "refresh-two", includeID: false)
            let api = AccountProtectedResource(rejectedToken: old.accessToken, alwaysReject: true, forbidden: forbidden)
            do {
                _ = try await provider.performAuthorized({ try await api.get($0) }, unauthorized: Self.unauthorized)
                XCTFail("Rejected API response accepted")
            } catch { XCTAssertEqual(error as? AccountAPIFailure, forbidden ? .forbidden : .unauthorized) }
            let requests = await f.http.count("/token"), apiCalls = await api.count()
            XCTAssertEqual(requests, forbidden ? 1 : 2); XCTAssertEqual(apiCalls, forbidden ? 1 : 2)
        }
    }

    func testSignOutAndNewLoginFenceRejectedOperationsBeforeRetry() async throws {
        for relogin in [false, true] {
            let f = try AccountFixture(); try await f.prepare(); let old = try await f.exchange()
            let store = AccountTestStorage(old), provider = f.provider(store), gate = AccountHTTPGate()
            let api = AccountProtectedResource(rejectedToken: old.accessToken, gate: gate)
            let task = Task { try await provider.performAuthorized({ try await api.get($0) }, unauthorized: Self.unauthorized) }
            try await waitUntil { await api.count() == 1 }
            try await provider.signOut()
            if relogin {
                let attempt = try await provider.beginLogin()
                try await provider.finishLogin(old, attempt: attempt)
            }
            await gate.release()
            do { _ = try await task.value; XCTFail("Old operation crossed a sign-in boundary") }
            catch { XCTAssertEqual(error as? AccountLoginError, .changed) }
            let requests = await f.http.count("/token"), apiCalls = await api.count()
            XCTAssertEqual(requests, 1); XCTAssertEqual(apiCalls, 1)
            XCTAssertEqual(try store.read() != nil, relogin)
        }
    }

    func testCancellationDoesNotRefreshARejectedOperation() async throws {
        let f = try AccountFixture(); try await f.prepare(); let old = try await f.exchange()
        let provider = f.provider(AccountTestStorage(old)), gate = AccountHTTPGate()
        let api = AccountProtectedResource(rejectedToken: old.accessToken, gate: gate)
        let task = Task { try await provider.performAuthorized({ try await api.get($0) }, unauthorized: Self.unauthorized) }
        try await waitUntil { await api.count() == 1 }
        task.cancel(); await gate.release()
        do { _ = try await task.value; XCTFail("Cancelled operation retried") }
        catch { XCTAssertTrue(error is CancellationError) }
        let requests = await f.http.count("/token"), apiCalls = await api.count()
        XCTAssertEqual(requests, 1); XCTAssertEqual(apiCalls, 1)
    }

    func testInvalidGrantClearsTheConsumedCredential() async throws {
        let f = try AccountFixture(); try await f.prepare(); let old = try await f.exchange()
        let store = AccountTestStorage(old), provider = f.provider(store)
        f.clock.advance(850)
        try await f.http.set("/token", ["error":"invalid_grant"], status: 400)
        do { _ = try await provider.validToken(); XCTFail("Invalid grant accepted") }
        catch { XCTAssertEqual(error as? AccountLoginError, .signInRequired) }
        XCTAssertNil(try store.read())
        do { _ = try await provider.validToken(); XCTFail("Revoked grant retried") }
        catch { XCTAssertEqual(error as? AccountLoginError, .signInRequired) }
        let requests = await f.http.count("/token"); XCTAssertEqual(requests, 2)
    }

    func testRefreshOnlyStorageGetsAnAccessTokenOnLaunchAndKeepsItOnlyInMemory() async throws {
        let f = try AccountFixture(); try await f.prepare(); let old = try await f.exchange()
        let store = AccountTestStorage(old); store.refreshOnly = true
        let provider = f.provider(store)
        try await f.response(access: ["jti":"replacement"], refresh: "refresh-two", includeID: false)
        XCTAssertEqual(try store.read()?.session.accessToken, "")
        let token = try await provider.validToken()
        XCTAssertFalse(token.isEmpty)
        XCTAssertEqual(try store.read()?.session.accessToken, "")
        XCTAssertEqual(try store.read()?.session.refreshToken, "refresh-two")
        for _ in 0..<3 {
            let current = try await provider.validToken(); XCTAssertEqual(current, token)
        }
        let live = try await provider.current(); XCTAssertEqual(live?.session.accessToken, token)
        let requests = await f.http.count("/token"); XCTAssertEqual(requests, 2)
        try await provider.signOut()
        XCTAssertNil(try store.read())
        let signedOut = try await provider.current(); XCTAssertNil(signedOut)
    }

    func testAdditionalAPIScopesAreRequestedAndMustAllBeGranted() async throws {
        let f = try AccountFixture(); try await f.prepare()
        let config = try AccountOIDCConfiguration(issuer: f.config.issuer, clientID: f.config.clientID,
            resource: f.config.resource, requiredScope: f.config.requiredScope, additionalScopes: ["agora:certificates"])
        let client = AccountOIDCClient(configuration: config, http: f.http, now: { f.clock.now() })
        let url = try await client.authorizationURL(attempt: f.attempt, redirectURI: "http://127.0.0.1:51091/callback")
        XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "scope" }?.value,
            "openid profile offline_access station:account agora:certificates")
        do { _ = try await client.exchange(code: "code", attempt: f.attempt, redirectURI: "http://127.0.0.1:51091/callback"); XCTFail("Missing certificate scope accepted") }
        catch { XCTAssertEqual(error as? AccountLoginError, .rejected) }
        try await f.response(access: ["scope":"openid station:account agora:certificates"])
        let session = try await client.exchange(code: "code", attempt: f.attempt, redirectURI: "http://127.0.0.1:51091/callback")
        XCTAssertEqual(session.subject, AccountFixture.subject)
        XCTAssertThrowsError(try AccountOIDCConfiguration(issuer: f.config.issuer, clientID: f.config.clientID,
            resource: f.config.resource, requiredScope: "agora:projects", additionalScopes: ["openid"]))
    }

    func testCurrentAccountIDFormatRejectsLegacyAndMalformedSubjectsEvenWhenBothTokensAgree() async throws {
        let f = try AccountFixture(); try await f.prepare()
        for subject in ["acct_01234567890123456789012345", "ab0123456789012345678901234I", "ab0123456789012345678901234a", "ab0123456789012345678901234"] {
            try await f.response(access: ["sub":subject], id: ["sub":subject])
            do { _ = try await f.exchange(); XCTFail("Accepted \(subject)") }
            catch { XCTAssertEqual(error as? AccountLoginError, .rejected) }
        }
    }

    func testAuthorizationUsesDiscoveryPKCEResourceAndConsent() async throws {
        let f = try AccountFixture(); try await f.prepare()
        let url = try await f.client.authorizationURL(attempt: f.attempt, redirectURI: "http://127.0.0.1:49152/callback", fresh: true)
        let fields = Dictionary(uniqueKeysWithValues: URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!.map { ($0.name, $0.value!) })
        XCTAssertEqual(url.host, "auth.example"); XCTAssertEqual(url.path, "/authorize")
        XCTAssertEqual(fields["code_challenge_method"], "S256"); XCTAssertEqual(fields["code_challenge"], f.attempt.challenge)
        XCTAssertEqual(fields["state"], f.attempt.state); XCTAssertEqual(fields["nonce"], f.attempt.nonce)
        XCTAssertEqual(fields["resource"], f.config.resource); XCTAssertEqual(fields["prompt"], "consent"); XCTAssertEqual(fields["max_age"], "0")
        XCTAssertTrue(f.config.permitsRelay("wss://station.example/ws"))
        XCTAssertFalse(f.config.permitsRelay("https://other.example")); XCTAssertFalse(f.config.permitsRelay("https://station.example:444"))
        XCTAssertFalse(f.config.permitsRelay("https://user@station.example"))
    }

    func testCallbackRejectsWrongPathMethodStateDuplicatesAndError() throws {
        let attempt = try AccountLoginAttempt()
        let good = "/callback?state=\(attempt.state)&code=one"
        XCTAssertEqual(try attempt.callbackCode(method: "GET", uri: good), "one")
        for uri in ["/other?state=\(attempt.state)&code=one", good + "&state=\(attempt.state)", good + "&code=two",
                    "/callback?state=wrong&code=one", good + "&error=denied", good + "#fragment"] {
            XCTAssertThrowsError(try attempt.callbackCode(method: "GET", uri: uri))
        }
        XCTAssertThrowsError(try attempt.callbackCode(method: "POST", uri: good))
    }

    func testRealSignedAccessAndIDTokensAndTokenExchangeForm() async throws {
        let f = try AccountFixture(); try await f.prepare()
        let session = try await f.exchange()
        XCTAssertEqual(session.subject, AccountFixture.subject); XCTAssertEqual(session.configuration, f.config)
        XCTAssertNil(session.authenticatedAt) // The ID token's auth_time is not an API freshness proof.
        let request = await f.http.last("/token")!
        let form = String(decoding: request.httpBody!, as: UTF8.self)
        XCTAssertTrue(form.contains("code_verifier=" + f.attempt.verifier)); XCTAssertTrue(form.contains("resource="))
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        for (field, value) in [("iss", "https://evil.example"), ("aud", "another-api"), ("scope", "station:account-extra"),
                               ("client_id", "another-client"), ("sub", "ab98765432109876543210987654")] {
            try await f.response(access: [field: value])
            do { _ = try await f.exchange(); XCTFail("accepted \(field)") } catch {}
        }
        for overrides: [String: Any] in [["exp": 1_800_000_000], ["iat": 1_800_000_060], ["iat": true], ["nbf": 1_800_000_100], ["exp": 1_800_003_600]] {
            try await f.response(access: overrides)
            do { _ = try await f.exchange(); XCTFail("accepted invalid lifetime") } catch {}
        }
        try await f.response(id: ["nonce": "wrong"])
        do { _ = try await f.exchange(); XCTFail("accepted wrong nonce") } catch {}
        for header in [["typ": "JWT"], ["alg": "none"], ["crit": [String]()]] as [[String: Any]] {
            try await f.response(header: header)
            do { _ = try await f.exchange(); XCTFail("accepted invalid token header") } catch {}
        }
        try await f.http.set("/token", ["token_type":"Bearer", "refresh_token":"test", "id_token":f.jwt(id:true),
            "access_token":f.jwt(signer:P256.Signing.PrivateKey())])
        do { _ = try await f.exchange(); XCTFail("accepted invalid signature") } catch {}
    }

    func testDevStationIssuanceAndRefreshKeepTheExactAudience() async throws {
        let origin = "https://station-dev.agora.build"
        let f = try AccountFixture(issuer: "https://auth.dev.agora.build", resource: origin, requiredScope: "astation.remote")
        try await f.prepare()
        let session = try await f.exchange()
        let store = AccountTestStorage(session), provider = f.provider(store)
        func resource(_ request: URLRequest) -> String? {
            var components = URLComponents()
            components.percentEncodedQuery = String(decoding: request.httpBody!, as: UTF8.self)
            return components.queryItems?.first { $0.name == "resource" }?.value
        }
        let exchange = await f.http.last("/token")!
        XCTAssertEqual(resource(exchange), origin)
        f.clock.advance(850)
        try await f.response(refresh: "dev-refresh-two", includeID: false)
        _ = try await provider.validToken()
        let refresh = await f.http.last("/token")!
        XCTAssertEqual(resource(refresh), origin)
        XCTAssertTrue(String(decoding: refresh.httpBody!, as: UTF8.self).contains("grant_type=refresh_token"))
        XCTAssertEqual(try store.read()?.session.configuration.resource, origin)
        XCTAssertEqual(try store.read()?.session.refreshToken, "dev-refresh-two")
        for other in ["https://station.agora.build", "https://station.dev.agora.build", origin + "/", origin + ":8443"] {
            try await f.response(access: ["aud": other])
            do { _ = try await f.exchange(); XCTFail("Accepted another Station audience: \(other)") } catch {}
        }
        f.clock.advance(850)
        try await f.response(access: ["aud": "https://station.agora.build"], includeID: false)
        do { _ = try await provider.validToken(); XCTFail("Refreshed into the production audience") } catch {}
    }

    func testDiscoveryIssuerAndEndpointSubstitutionAreRejectedBeforeTokenRequest() async throws {
        for metadata in [["issuer":"https://evil.example", "authorization_endpoint":"https://auth.example/authorize", "token_endpoint":"https://auth.example/token", "jwks_uri":"https://auth.example/keys"],
            ["issuer":"https://auth.example", "authorization_endpoint":"https://auth.example/authorize", "token_endpoint":"https://evil.example/token", "jwks_uri":"https://auth.example/keys"]] {
            let f = try AccountFixture(); try await f.prepare(); try await f.http.set("/.well-known/openid-configuration", metadata)
            do { _ = try await f.exchange(); XCTFail("accepted substituted metadata") } catch {}
            let count = await f.http.count("/token"); XCTAssertEqual(count, 0)
        }
    }

    func testKeyRotationCooldownAndExpiredCacheFailClosed() async throws {
        let f = try AccountFixture(); try await f.prepare(); _ = try await f.exchange()
        try await f.keys(kid: "two"); try await f.response(header: ["kid":"two"])
        do { _ = try await f.exchange(); XCTFail("unknown key bypassed cooldown") } catch {}
        var count = await f.http.count("/keys"); XCTAssertEqual(count, 1)
        f.clock.advance(6)
        _ = try await f.exchange()
        count = await f.http.count("/keys"); XCTAssertEqual(count, 2)
        try await f.http.set("/keys", [:], status:503)
        _ = try await f.exchange()
        f.clock.advance(61)
        do { _ = try await f.exchange(); XCTFail("expired key cache survived outage") } catch {}
    }

    func testConcurrentRefreshIsSingleUseAndSavedBeforeDelivery() async throws {
        let f = try AccountFixture(); try await f.prepare(); let old = try await f.exchange()
        let store = AccountTestStorage(old), provider = f.provider(store)
        f.clock.advance(850); try await f.response(refresh: "refresh-two", includeID:false)
        let gate = AccountHTTPGate(); await f.http.blockTokens(gate)
        let task = Task { try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<12 { group.addTask { try await provider.validToken() } }
            var values: [String] = []; for try await value in group { values.append(value) }; return values
        } }
        while await f.http.count("/token") < 2 { await Task.yield() }
        await gate.release()
        let tokens = try await task.value
        XCTAssertEqual(tokens.count,12); XCTAssertEqual(Set(tokens).count,1)
        XCTAssertEqual(try store.read()?.session.refreshToken,"refresh-two"); XCTAssertEqual(try store.read()?.refreshPending,false)
        let count = await f.http.count("/token"); XCTAssertEqual(count,2) // One exchange and one refresh.
    }

    func testLostRefreshAndPersistenceFailureNeverReplayOldTokenAfterRestart() async throws {
        for failSave in [false,true] {
            let f = try AccountFixture(); try await f.prepare(); let old = try await f.exchange()
            let store = AccountTestStorage(old); if failSave { store.failWrite = 2 }
            let provider = f.provider(store); f.clock.advance(850)
            try await f.response(refresh:"refresh-two",includeID:false)
            if !failSave { try await f.http.set("/token",[:],status:503) }
            do { _ = try await provider.validToken(); XCTFail("uncertain refresh accepted") } catch {}
            XCTAssertEqual(try store.read()?.refreshPending, failSave ? nil : true)
            do { _ = try await provider.validToken(); XCTFail("old refresh retried") } catch {}
            let restarted = f.provider(store)
            do { _ = try await restarted.validToken(); XCTFail("old refresh retried after restart") } catch {}
            let count = await f.http.count("/token"); XCTAssertEqual(count,2)
        }
    }

    func testSignOutFencesLateRefreshAndLoginCompletion() async throws {
        let f = try AccountFixture(); try await f.prepare(); let old = try await f.exchange()
        let store = AccountTestStorage(old), provider = f.provider(store)
        f.clock.advance(850); try await f.response(refresh:"refresh-two",includeID:false)
        let gate = AccountHTTPGate(); await f.http.blockTokens(gate)
        let task = Task { try await provider.validToken() }
        while await f.http.count("/token") < 2 { await Task.yield() }
        try await provider.signOut(); await gate.release()
        do { _ = try await task.value; XCTFail("late refresh resurrected session") } catch {}
        XCTAssertNil(try store.read())
        let attempt = try await provider.beginLogin(); try await provider.signOut()
        do { try await provider.finishLogin(old,attempt:attempt); XCTFail("late login resurrected session") } catch {}
        XCTAssertNil(try store.read())
    }

    func testRefreshThatNeverReachedAuthLeavesTheCredentialUsable() async throws {
        for failure in ["discovery", "keys", "token request"] {
            let f = try AccountFixture(); try await f.prepare(); let old = try await f.exchange()
            let store = AccountTestStorage(old), provider = f.provider(store)
            f.clock.advance(850); try await f.response(refresh: "refresh-two", includeID: false)
            switch failure {
            case "discovery": try await f.http.set("/.well-known/openid-configuration", [:], status: 503)
            case "keys": try await f.http.set("/keys", [:], status: 503)
            default: await f.http.failSpendsBeforeDelivery(1)
            }
            do { _ = try await provider.validToken(); XCTFail("\(failure): refreshed while offline") }
            catch { XCTAssertEqual(error as? AccountLoginError, .unavailable, failure) }
            XCTAssertEqual(try store.read()?.refreshPending, false, failure)
            XCTAssertEqual(try store.read()?.session.refreshToken, "refresh-one", failure)
            var tokens = await f.http.count("/token"); XCTAssertEqual(tokens, 1, failure)

            if failure != "token request" { try await f.prepare(); try await f.response(refresh: "refresh-two", includeID: false) }
            let token = try await provider.validToken()
            XCTAssertFalse(token.isEmpty, failure)
            XCTAssertEqual(try store.read()?.session.refreshToken, "refresh-two", failure)
            XCTAssertEqual(try store.read()?.refreshPending, false, failure)
            tokens = await f.http.count("/token"); XCTAssertEqual(tokens, 2, failure)
        }
    }

    func testRefreshLoadsKeysBeforeSpendingSoTheReplyNeedsNoFurtherRequest() async throws {
        // A slow request or a suspended app can outlast the key cache before the reply is checked.
        for inFlight: TimeInterval in [0, 61] {
            let f = try AccountFixture(); try await f.prepare(); let old = try await f.exchange()
            let store = AccountTestStorage(old), provider = f.provider(store)
            f.clock.advance(850); try await f.response(refresh: "refresh-two")
            await f.http.goOfflineAfterSpend()
            await f.http.duringSpend { [clock = f.clock] in clock.advance(inFlight) }
            let token = try await provider.validToken()
            XCTAssertFalse(token.isEmpty, "\(inFlight)")
            XCTAssertEqual(try store.read()?.session.refreshToken, "refresh-two", "\(inFlight)")
            XCTAssertEqual(try store.read()?.refreshPending, false, "\(inFlight)")
        }
    }

    func testNothingIsFetchedWhileTheTokenIsMarkedPending() async throws {
        let f = try AccountFixture(); try await f.prepare(); let old = try await f.exchange()
        let store = AccountTestStorage(old), provider = f.provider(store)
        f.clock.advance(850); try await f.response(refresh: "refresh-two")
        // A pause after the mark outlasts the preparation's caches.
        store.onWrite = { [clock = f.clock] record in if record?.refreshPending == true { clock.advance(31) } }
        let discovery = await f.http.count("/.well-known/openid-configuration"), keys = await f.http.count("/keys")
        let token = try await provider.validToken()
        XCTAssertFalse(token.isEmpty)
        XCTAssertEqual(try store.read()?.session.refreshToken, "refresh-two")
        let discoveryAfter = await f.http.count("/.well-known/openid-configuration"), keysAfter = await f.http.count("/keys")
        XCTAssertEqual(discoveryAfter - discovery, 1, "discovery is loaded once, before the mark")
        XCTAssertEqual(keysAfter - keys, 1, "keys are loaded once, before the mark")
    }

    func testAKeyRotatedDuringARefreshIsFetchedRightAway() async throws {
        let f = try AccountFixture(); try await f.prepare(); let old = try await f.exchange()
        let store = AccountTestStorage(old), provider = f.provider(store)
        f.clock.advance(850)
        try await f.response(header: ["kid": "two"], refresh: "refresh-two")
        try await f.keys(kid: "two", afterSpend: true)
        let before = await f.http.count("/keys")
        let token = try await provider.validToken()
        XCTAssertFalse(token.isEmpty)
        XCTAssertEqual(try store.read()?.session.refreshToken, "refresh-two")
        XCTAssertEqual(try store.read()?.refreshPending, false)
        let fetched = await f.http.count("/keys")
        XCTAssertEqual(fetched - before, 2, "one fetch before the spend, one for the rotated key")
    }

    func testOnlyARequestURLSessionNeverStartedSendingIsUnsent() {
        let sent = Date()
        XCTAssertTrue(AccountURLSessionHTTP.neverSent(.cannotConnectToHost, requestStarts: [nil]))
        XCTAssertTrue(AccountURLSessionHTTP.neverSent(.notConnectedToInternet, requestStarts: []))
        // A lost network path also fails a request already written.
        XCTAssertFalse(AccountURLSessionHTTP.neverSent(.notConnectedToInternet, requestStarts: [sent]))
        XCTAssertFalse(AccountURLSessionHTTP.neverSent(.cannotConnectToHost, requestStarts: [sent, nil]))
        XCTAssertFalse(AccountURLSessionHTTP.neverSent(.notConnectedToInternet, requestStarts: nil))
        for code: URLError.Code in [.timedOut, .networkConnectionLost, .secureConnectionFailed, .cancelled, .badServerResponse] {
            XCTAssertFalse(AccountURLSessionHTTP.neverSent(code, requestStarts: [nil]), "\(code)")
        }
    }

    func testURLSessionBoundsUnknownLengthBodiesWhileStreaming() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RecoveryHTTPStub.self]
        for (limit, http) in [(65_536, AccountURLSessionHTTP(configuration: configuration)),
                              (262_144, AccountURLSessionHTTP(configuration: configuration, maximumResponseBytes: 262_144))] {
            for size in [limit, limit + 1] {
                let host = "bounds-" + UUID().uuidString.lowercased() + ".example"
                RecoveryHTTPStub.install(host: host) { _ in (200, Data(repeating: 32, count: size)) }
                defer { RecoveryHTTPStub.remove(host: host) }
                do {
                    let (data, status) = try await http.send(URLRequest(url: URL(string: "https://" + host)!))
                    XCTAssertEqual(size, limit, "oversized chunked body accepted")
                    XCTAssertEqual(data.count, size)
                    XCTAssertEqual(status, 200)
                } catch {
                    XCTAssertEqual(size, limit + 1)
                    XCTAssertEqual(error as? AccountLoginError, .invalidResponse)
                }
            }
        }
    }

    func testARefusedConnectionReportsAnUnsentSpend() async throws {
        let http = AccountURLSessionHTTP()
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(refusedLoopbackPort())/token")!)
        request.httpMethod = "POST"; request.httpBody = Data("refresh_token=one-use".utf8)
        do { _ = try await http.sendSpending(request); XCTFail("refused connection succeeded") }
        catch { XCTAssertEqual(error as? AccountRequestNotSent, AccountRequestNotSent()) }
        do { _ = try await http.send(request); XCTFail("refused connection succeeded") }
        catch { XCTAssertEqual(error as? AccountLoginError, .unavailable) }
    }

    func testFailedRefreshSaveAndDeletionRetainTheNoReplayMarkerAfterRestart() async throws {
        let f = try AccountFixture(); try await f.prepare(); let old = try await f.exchange()
        let store = AccountTestStorage(old); store.failWrites = [2, 3]
        let provider = f.provider(store); f.clock.advance(850)
        try await f.response(refresh: "refresh-two", includeID: false)
        do { _ = try await provider.validToken(); XCTFail("Unsaved rotated credential accepted") }
        catch { XCTAssertEqual(error as? AccountLoginError, .storage) }
        XCTAssertEqual(try store.read()?.refreshPending, true)
        let restarted = f.provider(store)
        do { _ = try await restarted.validToken(); XCTFail("Consumed refresh credential replayed") }
        catch { XCTAssertEqual(error as? AccountLoginError, .signInRequired) }
        let requests = await f.http.count("/token"); XCTAssertEqual(requests, 2)
    }
}
