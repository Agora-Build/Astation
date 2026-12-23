import AtemClient
import Foundation
import XCTest
@testable import AstationRemote

/// The Station's account states of K rotation v2 (Station PR #395, docs/remote-api.md "Account states").
final class RemoteKeyStationTests: XCTestCase {
    private let host = "key-states.station.invalid"
    private let genesis = String(repeating: "ab", count: 32)

    private func station(_ handler: @escaping RecoveryHTTPStub.Handler) throws -> RemoteCustodyHTTP {
        RecoveryHTTPStub.install(host: host, handler: handler)
        addTeardownBlock { [host] in RecoveryHTTPStub.remove(host: host) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecoveryHTTPStub.self]
        return try RemoteCustodyHTTP(relayURL: "https://\(host)", configuration: config, accessToken: { "synthetic-test-token" })
    }

    private static func wire(_ state: KeySignedState) -> [String: String] {
        ["statement": state.statement.base64EncodedString(), "signature": state.signature.base64EncodedString()]
    }

    private static func json(_ object: Any) throws -> Data { try JSONSerialization.data(withJSONObject: object) }

    private static func body(_ request: URLRequest) -> Data {
        guard let stream = request.httpBodyStream else { return request.httpBody ?? Data() }
        var data = Data()
        stream.open(); defer { stream.close() }
        var buffer = [UInt8](repeating: 0, count: 1024)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }

    private static func error(_ code: String) -> Data { Data(#"{"error":{"code":"\#(code)","obsolete_fields":3}}"#.utf8) }

    func testStoringSendsTheCoresWireAndReadsTheKeptPairBack() async throws {
        let v = try KeyVectors()
        let enabling = try v.state("S4"), on = try v.state("S5")
        var requests: [URLRequest] = []
        var bodies: [Data] = []
        let kept = try station { request in
            requests.append(request)
            bodies.append(Self.body(request))
            return (200, try Self.json(["enabling": Self.wire(enabling), "on": Self.wire(on)]))
        }
        let outcome = try await kept.storeKeyState(on, genesis: genesis, signer: "dev-mac")
        XCTAssertEqual(outcome, .stored)
        XCTAssertEqual(requests.first?.httpMethod, "PUT")
        XCTAssertEqual(requests.first?.url?.path, "/api/remote/v1/logs/\(genesis)/account-states/dev-mac")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(bodies.first)) as? [String: String])
        XCTAssertEqual(body, Self.wire(on), "exactly statement and signature, padded standard base64")

        let states = try await kept.keyStates(genesis: genesis, signer: "dev-laptop")
        XCTAssertEqual(states, [enabling, on])
        XCTAssertEqual(requests.last?.httpMethod, "GET")
        XCTAssertEqual(requests.last?.url?.path, "/api/remote/v1/logs/\(genesis)/account-states/dev-laptop")
    }

    func testOnlyTheOwnersChoiceAsksTheStationToLeaveFieldsBehind() async throws {
        let on = try KeyVectors().state("S5")
        var urls: [URL] = []
        let kept = try station { request in
            urls.append(try XCTUnwrap(request.url))
            return (200, try Self.json(["on": Self.wire(on)]))
        }
        _ = try await kept.storeKeyState(on, genesis: genesis, signer: "dev-mac")
        _ = try await kept.storeKeyState(on, genesis: genesis, signer: "dev-mac", leaveObsolete: true)
        XCTAssertEqual(urls.map(\.query), [nil, "leave_obsolete=true"])
        XCTAssertEqual(Set(urls.map(\.path)), ["/api/remote/v1/logs/\(genesis)/account-states/dev-mac"])
    }

    func testRefusalsMapToWhatTheMacDoesNext() async throws {
        let v = try KeyVectors()
        let on = try v.state("S5")
        for (status, code, expected) in [
            (409, "account_state_superseded", RemoteKeyStateStore.superseded),
            (409, "migration_incomplete", .notYet("migration_incomplete")),
            (409, "migration_not_started", .notYet("migration_not_started")),
            (409, "account_state_changed", .listChanged),
        ] {
            let refusing = try station { _ in (status, Self.error(code)) }
            let outcome = try await refusing.storeKeyState(on, genesis: genesis, signer: "dev-mac")
            XCTAssertEqual(outcome, expected, code)
        }
        for (status, code) in [(400, "invalid_account_state"), (413, "account_state_too_large"), (409, "unexpected")] {
            let refusing = try station { _ in (status, Self.error(code)) }
            do {
                _ = try await refusing.storeKeyState(on, genesis: genesis, signer: "dev-mac")
                XCTFail(code)
            } catch { XCTAssertEqual(error as? RemoteCustodyStationError, .refused(status, code)) }
        }
        let none = try station { _ in (404, Self.error("account_state_not_found")) }
        let empty = try await none.keyStates(genesis: genesis, signer: "dev-mac")
        XCTAssertEqual(empty, [])
    }

    func testAnAnswerThatIsntTheKeptPairIsRefused() async throws {
        let v = try KeyVectors()
        let enabling = try v.state("S4"), on = try v.state("S5")
        var unpadded = Self.wire(on)
        unpadded["signature"] = on.signature.base64EncodedString().replacingOccurrences(of: "=", with: "")
        let stateOnly = Self.wire(on).mapValues { $0 as Any }
        for answer in [
            try Self.json(["enabling": Self.wire(enabling)]),
            try Self.json(["on": Self.wire(enabling)]),
            try Self.json(["on": unpadded]),
            try Self.json(stateOnly),
            try Self.json(["on": Self.wire(on), "off": Self.wire(on)]),
            Data("{}".utf8),
        ] {
            let odd = try station { _ in (200, answer) }
            do {
                _ = try await odd.storeKeyState(on, genesis: genesis, signer: "dev-mac")
                XCTFail(String(decoding: answer, as: UTF8.self))
            } catch { XCTAssertEqual(error as? RemoteCustodyStationError, .invalidResponse) }
        }
    }
}
