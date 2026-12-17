import Foundation
import XCTest
@testable import AstationRemote

final class RemoteCredentialHTTPTests: XCTestCase {
    private let genesis = String(repeating: "ab", count: 32)
    private let scope = String(repeating: "cd", count: 32)
    private let nameHmac = String(repeating: "ef", count: 32)
    private let statement = Data("statement".utf8).base64EncodedString()
    private let signature = Data(repeating: 7, count: 64).base64EncodedString()

    private func transport(handler: @escaping RecoveryHTTPStub.Handler) throws -> (RemoteCredentialHTTP, String) {
        let host = "cred-" + UUID().uuidString.lowercased() + ".example"
        RecoveryHTTPStub.install(host: host, handler: handler)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecoveryHTTPStub.self]
        return (try RemoteCredentialHTTP(relayURL: "wss://" + host + "/ws", configuration: config,
            accessToken: { "test-account-token" }), host)
    }

    private func json(_ object: Any) -> Data { try! JSONSerialization.data(withJSONObject: object) }

    func testStateReadsTheManagerRouteWithTheAccountToken() async throws {
        let (http, host) = try transport { [genesis, statement, signature, scope] request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.path, "/api/remote/v1/logs/\(genesis)/cred")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-account-token")
            let signed = ["statement": statement, "signature": signature]
            return (200, try JSONSerialization.data(withJSONObject: ["v": 1, "directory": signed, "manifests": [scope: signed]]))
        }
        defer { RecoveryHTTPStub.remove(host: host) }
        let state = try await http.state(genesis: genesis)
        XCTAssertEqual(state.directory?.statement, Data("statement".utf8))
        XCTAssertEqual(Set(state.manifests.keys), [scope])
    }

    func testStrictParsingRefusesWhatTheStationNeverSends() async throws {
        let signed: [String: Any] = ["statement": statement, "signature": signature]
        let bad: [[String: Any]] = [
            ["v": 1, "directory": NSNull(), "manifests": [:], "extra": 1],
            ["v": 2, "directory": NSNull(), "manifests": [:]],
            ["v": 1, "directory": ["statement": statement, "signature": Data(repeating: 7, count: 63).base64EncodedString()], "manifests": [:]],
            ["v": 1, "directory": ["statement": "c3RhdGVtZW50", "signature": signature, "x": 1], "manifests": [:]],
            ["v": 1, "directory": ["statement": "c3RhdGVtZW50\n", "signature": signature], "manifests": [:]],
            ["v": 1, "directory": NSNull(), "manifests": ["NOT-HEX": signed]],
        ]
        for body in bad {
            let (http, host) = try transport { _ in (200, try JSONSerialization.data(withJSONObject: body)) }
            defer { RecoveryHTTPStub.remove(host: host) }
            do {
                _ = try await http.state(genesis: genesis)
                XCTFail("accepted \(body)")
            } catch RemoteCredentialStationError.invalidResponse {}
        }
    }

    func testRowsAskForValuesAndRefuseNamesNotAskedFor() async throws {
        let (http, host) = try transport { [scope, nameHmac, statement, signature] request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertTrue(request.url!.path.hasSuffix("/cred/read"))
            let body = try RemoteRecoveryHTTPTests.requestBody(request)
            XCTAssertEqual(body["form"] as? String, "values")
            XCTAssertEqual(body["scope"] as? String, scope)
            XCTAssertEqual(body["names"] as? [String], [nameHmac])
            let row: [String: Any] = ["row": ["statement": statement, "signature": signature], "value": "c1.v", "name": "c1.n"]
            return (200, try JSONSerialization.data(withJSONObject: ["v": 1, "rows": [nameHmac: row, String(repeating: "00", count: 32): row]]))
        }
        defer { RecoveryHTTPStub.remove(host: host) }
        do {
            _ = try await http.rows(genesis: genesis, scope: scope, names: [nameHmac])
            XCTFail("accepted a row not asked for")
        } catch RemoteCredentialStationError.invalidResponse {}
        do {
            _ = try await http.rows(genesis: genesis, scope: scope, names: Array(repeating: nameHmac, count: 2))
            XCTFail("asked twice")
        } catch RemoteChannelError.invalidInput {}
    }

    func testStatusesMapToWhatTheCustodianActsOn() async throws {
        let cases: [(Int, RemoteCredentialStationError)] = [
            (401, .unauthorized), (404, .notFound), (409, .conflict("the directory moved on")), (413, .tooLarge),
            (422, .rejected("directory: bad signature")), (429, .rateLimited), (503, .unavailable), (400, .refused(400, "invalid")),
        ]
        for (status, expected) in cases {
            let detail: String
            switch expected {
            case .conflict(let text), .rejected(let text), .refused(_, let text): detail = text
            default: detail = "x"
            }
            let (http, host) = try transport { [json] request in
                XCTAssertEqual(request.url?.path.hasSuffix("/cred/commit"), true)
                return (status, json(["error": "e", "detail": detail + "\u{202e}\u{7}"]))
            }
            defer { RecoveryHTTPStub.remove(host: host) }
            do {
                _ = try await http.commit(genesis: genesis, body: Data("{}".utf8))
                XCTFail("\(status) succeeded")
            } catch let error as RemoteCredentialStationError {
                XCTAssertEqual(error, expected)
            }
        }
    }

    func testOnlyHTTPSOrLoopbackStationsAndNoCredentialsInTheURL() throws {
        for url in ["http://station.example", "https://user:pass@station.example", "ftp://station.example"] {
            XCTAssertThrowsError(try RemoteCredentialHTTP(relayURL: url, accessToken: { "t" }), url)
        }
        for url in ["https://station.example", "wss://station.example/ws", "http://127.0.0.1:8080", "ws://localhost:3000"] {
            XCTAssertNoThrow(try RemoteCredentialHTTP(relayURL: url, accessToken: { "t" }), url)
        }
    }

    func testFetchLogAndDevicesParseTheirEntries() async throws {
        let (http, host) = try transport { [scope, nameHmac, statement, signature] request in
            if request.url!.path.hasSuffix("/cred/fetches") {
                XCTAssertEqual(request.url?.query, "after=4")
                return (200, try JSONSerialization.data(withJSONObject: ["v": 1, "next": 9, "fetches": [
                    ["seq": 9, "device_id": "dev-1", "scope": scope, "name": nameHmac, "version": 3, "first_at": 10, "last_at": 20, "count": 2],
                ]]))
            }
            let key = Data(repeating: 1, count: 32).base64EncodedString()
            return (200, try JSONSerialization.data(withJSONObject: ["v": 1, "devices": ["dev-1": [
                "host_trust_gen": 2, "certificate": ["statement": statement, "signature": signature],
                "host_channel_pub": key, "nonce_a": key, "nonce_s": key, "uploaded_at": 5,
            ]]]))
        }
        defer { RecoveryHTTPStub.remove(host: host) }
        let page = try await http.fetches(genesis: genesis, after: 4)
        XCTAssertEqual(page.next, 9)
        XCTAssertEqual(page.entries.first?.deviceID, "dev-1")
        XCTAssertEqual(page.entries.first?.count, 2)
        let devices = try await http.devices(genesis: genesis)
        XCTAssertEqual(devices["dev-1"]?.hostTrustGen, 2)
    }
}
