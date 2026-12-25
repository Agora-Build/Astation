import Foundation
import XCTest
@testable import AstationRemote

private actor PortalAgoraTestHTTP: AccountOIDCHTTP {
    private var calls: [URLRequest] = []
    private var responses: [String: (String, Int)] = [
        "/api/v1/connections": (#"{"agora":{"ready":true,"connect":true,"connected":true,"name":"Agora Lab"}}"#, 200),
        "/api/v1/connections/agora/projects": (#"{"projects":[{"projectId":"p1","appId":"app1","name":"Voice Lab","status":"active"}]}"#, 200),
        "/api/v1/connections/agora/certificate": (#"{"projectId":"p1","appId":"app1","certificate":"test-certificate"}"#, 200)
    ]
    private var offline = false
    func goOffline() { offline = true }
    func set(_ path: String, _ body: String, _ status: Int = 200) { responses[path] = (body, status) }
    func requests() -> [URLRequest] { calls }
    func send(_ request: URLRequest) async throws -> (Data, Int) {
        calls.append(request)
        if offline { throw URLError(.notConnectedToInternet) }
        let response = responses[request.url!.path]!
        return (Data(response.0.utf8), response.1)
    }
}

final class PortalAgoraHTTPTests: XCTestCase {
    private let connections = "/api/v1/connections"
    private let projects = "/api/v1/connections/agora/projects"
    private let certificate = "/api/v1/connections/agora/certificate"

    private func portal(_ http: PortalAgoraTestHTTP) throws -> PortalAgoraHTTP {
        try PortalAgoraHTTP(origin: "https://portal.example", http: http) { "portal-access" }
    }

    private func refused(_ expected: PortalAgoraError, _ call: () async throws -> Void,
                         file: StaticString = #filePath, line: UInt = #line) async {
        do { try await call(); XCTFail("Accepted a reply that should read \(expected)", file: file, line: line) }
        catch { XCTAssertEqual(error as? PortalAgoraError, expected, file: file, line: line) }
    }

    func testTheThreeRoutesSendOnlyThePortalTokenToThePortal() async throws {
        let http = PortalAgoraTestHTTP(), api = try portal(http)
        let connection = try await api.connection()
        XCTAssertEqual(connection, PortalAgoraHTTP.Connection(ready: true, connect: true, connected: true, name: "Agora Lab", reconnect: nil))
        let listed = try await api.projects()
        XCTAssertEqual(listed, [PortalAgoraHTTP.Project(projectId: "p1", appId: "app1", name: "Voice Lab", status: "active")])
        let granted = try await api.certificate(projectId: listed[0].projectId, appId: listed[0].appId)
        XCTAssertEqual(granted, "test-certificate")
        let calls = await http.requests()
        XCTAssertEqual(calls.map { $0.url!.absoluteString }, [connections, projects, certificate].map { "https://portal.example" + $0 })
        XCTAssertTrue(calls.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer portal-access" })
        XCTAssertEqual(calls.map { $0.httpMethod }, ["GET", "GET", "POST"])
        XCTAssertNil(calls[0].httpBody); XCTAssertNil(calls[1].httpBody)
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: XCTUnwrap(calls[2].httpBody)), ["projectId": "p1"])

        await http.set(connections, #"{"agora":{"ready":true,"connect":true,"connected":false,"name":null,"reconnect":true}}"#)
        let unlinked = try await api.connection()
        XCTAssertEqual(unlinked, PortalAgoraHTTP.Connection(ready: true, connect: true, connected: false, name: nil, reconnect: true))
        for body in [#"{"projectId":"p1","appId":"app1","certificate":null}"#, #"{"projectId":"p1","appId":"app1"}"#] {
            await http.set(certificate, body)
            let none = try await api.certificate(projectId: "p1", appId: "app1")
            XCTAssertNil(none)
        }
    }

    func testACertificateForAnotherProjectOrAppIsRefused() async throws {
        let http = PortalAgoraTestHTTP(), api = try portal(http)
        for body in [#"{"projectId":"another","appId":"app1","certificate":"wrong"}"#,
                     #"{"projectId":"p1","appId":"another","certificate":"wrong"}"#,
                     #"{"projectId":"p1","certificate":"wrong"}"#, #"{"projectId":"p1","appId":"app1","certificate":7}"#] {
            await http.set(certificate, body)
            await refused(.invalidResponse) { _ = try await api.certificate(projectId: "p1", appId: "app1") }
        }
    }

    func testStatusesMapWithoutReadingARefusalAsAnAnswer() async throws {
        let http = PortalAgoraTestHTTP(), api = try portal(http)
        let cases: [(Int, String, PortalAgoraError)] = [
            (401, #"{"error":"invalid_token"}"#, .signInRequired), (401, "", .signInRequired),
            (401, #"{"reconnect":true}"#, .connectAgora), (401, #"{"reconnect":1}"#, .signInRequired),
            (401, #"{"reconnect":"true"}"#, .signInRequired), (401, #"{"reconnect":false}"#, .signInRequired),
            (403, #"{"reconnect":true}"#, .permission), (503, "{}", .unavailable), (302, "{}", .unavailable),
            (404, "{}", .unavailable),
            (201, #"{"agora":{"ready":true,"connect":true,"connected":true}}"#, .unavailable)
        ]
        for (status, body, expected) in cases {
            for path in [connections, projects, certificate] { await http.set(path, body, status) }
            await refused(expected) { _ = try await api.connection() }
            await refused(expected) { _ = try await api.projects() }
            await refused(expected) { _ = try await api.certificate(projectId: "p1", appId: "app1") }
        }
    }

    func testProjectIDsMustBeUniqueAndNotEmpty() async throws {
        let http = PortalAgoraTestHTTP(), api = try portal(http)
        func row(_ project: String, _ app: String) -> String {
            #"{"projectId":""# + project + #"","appId":""# + app + #"","name":"n","status":"active"}"#
        }
        for rows in [row("p1", "app1") + "," + row("p2", "app1"), row("p1", "app1") + "," + row("p1", "app2"),
                     row("", "app1"), row("p1", ""), #"{"projectId":"p1","appId":"app1","name":"n"}"#,
                     #"{"projectId":1,"appId":"app1","name":"n","status":"active"}"#, #""p1""#] {
            await http.set(projects, #"{"projects":["# + rows + "]}")
            await refused(.invalidResponse) { _ = try await api.projects() }
        }
        for body in [#"{"projects":{}}"#, "{}", "not json"] {
            await http.set(projects, body)
            await refused(.invalidResponse) { _ = try await api.projects() }
        }
        await http.set(projects, #"{"projects":[]}"#)
        let none = try await api.projects()
        XCTAssertEqual(none, [])
    }

    func testAConnectionWithMissingOrMistypedFieldsIsRefused() async throws {
        let http = PortalAgoraTestHTTP(), api = try portal(http)
        for body in ["{}", #"{"agora":null}"#, #"{"agora":{"ready":true,"connect":true}}"#,
                     #"{"agora":{"ready":1,"connect":true,"connected":true}}"#,
                     #"{"agora":{"ready":true,"connect":true,"connected":"yes"}}"#,
                     #"{"agora":{"ready":true,"connect":true,"connected":true,"name":7}}"#,
                     #"{"agora":{"ready":true,"connect":true,"connected":true,"reconnect":"no"}}"#] {
            await http.set(connections, body)
            await refused(.invalidResponse) { _ = try await api.connection() }
        }
    }

    func testTransportAndTokenFailuresPassThroughAndNothingIsSentWithoutAToken() async throws {
        let http = PortalAgoraTestHTTP()
        let signedOut = try PortalAgoraHTTP(origin: "https://portal.example", http: http) { throw AccountLoginError.signInRequired }
        do { _ = try await signedOut.projects(); XCTFail("Read projects without a token") }
        catch { XCTAssertEqual(error as? AccountLoginError, .signInRequired) }
        let unsent = await http.requests()
        XCTAssertTrue(unsent.isEmpty)

        await http.goOffline()
        do { _ = try await portal(http).connection(); XCTFail("Read a connection offline") }
        catch { XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet) }
    }

    func testTheOriginMustBeAnAccountServiceURL() {
        for origin in ["", "portal.example", "http://portal.example", "https://user@portal.example", "https://portal.example?next=x"] {
            XCTAssertThrowsError(try PortalAgoraHTTP(origin: origin, http: PortalAgoraTestHTTP()) { "portal-access" }) {
                XCTAssertEqual($0 as? AccountLoginError, .configuration)
            }
        }
        XCTAssertNoThrow(try PortalAgoraHTTP(origin: "http://127.0.0.1:8080", http: PortalAgoraTestHTTP()) { "portal-access" })
    }
}
