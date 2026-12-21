import XCTest
@testable import Menubar

final class StationRelayURLTests: XCTestCase {
    func testBuiltInStationNeedsNoSavedConfiguration() {
        #if DEBUG
        let expected = "https://station-dev.agora.build"
        #else
        let expected = "https://station.agora.build"
        #endif
        for saved in [nil, "", " \n"] as [String?] {
            XCTAssertEqual(StationRelayURL.selectedBase(saved: saved, environmentOverride: nil),
                expected)
        }
    }

    func testExplicitStationSelectionDoesNotFallBackToBuiltIn() {
        for origin in ["https://station.agora.build", "https://station-dev.agora.build"] {
            XCTAssertEqual(StationRelayURL.selectedBase(saved: origin, environmentOverride: nil), origin)
        }
        XCTAssertEqual(StationRelayURL.selectedBase(saved: " https://private.example/// ", environmentOverride: nil),
            "https://private.example")
        XCTAssertEqual(StationRelayURL.selectedBase(saved: "https://private.example", environmentOverride: "https://dev.example/"),
            "https://dev.example")
        XCTAssertEqual(StationRelayURL.selectedBase(saved: "https://private.example", environmentOverride: " \n"),
            "https://private.example")
        // Invalid explicit settings must fail at connection setup, not choose another server.
        XCTAssertEqual(StationRelayURL.selectedBase(saved: "invalid-private-server", environmentOverride: nil),
            "invalid-private-server")
        XCTAssertEqual(StationRelayURL.selectedBase(saved: "https://private.example", environmentOverride: "invalid-override"),
            "invalid-override")
        XCTAssertEqual(StationRelayURL.selectedBase(saved: "https://private.example", environmentOverride: "///"), "")
    }

    func testTrailingSlashesDoNotCreateDoubleSlashWebSocketPaths() throws {
        for suffix in ["", "/", "///", "/ \n"] {
            let url = try XCTUnwrap(StationRelayURL.webSocketURL(
                base: " https://station-staging.agora.build" + suffix,
                code: "astation-test"
            ))
            XCTAssertEqual(url.absoluteString, "wss://station-staging.agora.build/ws?role=astation&code=astation-test")
        }
    }

    func testLocalPortAndBasePathArePreserved() throws {
        let url = try XCTUnwrap(StationRelayURL.webSocketURL(
            base: "http://127.0.0.1:3000/relay/", code: "pair-code"
        ))
        XCTAssertEqual(url.absoluteString, "ws://127.0.0.1:3000/relay/ws?role=astation&code=pair-code")
    }

    func testPairingCodeCannotAddQueryParametersOrFragments() throws {
        let code = "pair&role=atem#fragment"
        let url = try XCTUnwrap(StationRelayURL.webSocketURL(base: "https://station.agora.build/", code: code))
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.queryItems, [
            URLQueryItem(name: "role", value: "astation"),
            URLQueryItem(name: "code", value: code)
        ])
        XCTAssertNil(components.fragment)
    }

    func testInvalidRelayOriginsAreRejected() {
        for base in ["", "   ", "/relay/", "https://", "ftp://station.agora.build/"] {
            XCTAssertNil(StationRelayURL.webSocketURL(base: base, code: "test"), base)
        }
    }

    func testHTTPRequestsAlsoNormalizeTheRelayBase() throws {
        let hub = AstationHubManager(skipProjectLoad: true)
        hub.overrideRelayUrl(" https://station-staging.agora.build/// \n")
        XCTAssertEqual(hub.stationRelayUrl, "https://station-staging.agora.build")
        let request = try XCTUnwrap(hub.makeGrantRequest(sessionId: "test-session", otp: "12345678"))
        XCTAssertEqual(request.url?.absoluteString, "https://station-staging.agora.build/api/sessions/test-session/grant")
    }

    func testChannelURLUsesTheStationOriginAndRefusesPlainRemoteWebSockets() throws {
        let genesis = String(repeating: "c", count: 64)
        let url = try XCTUnwrap(StationRelayURL.channelURL(base: "https://station.example/", genesis: genesis, host: "Genie-1"))
        XCTAssertEqual(url.absoluteString, "wss://station.example/api/remote/v1/channels?genesis=\(genesis)&host=Genie-1")
        XCTAssertEqual(StationRelayURL.channelURL(base: "http://127.0.0.1:8080", genesis: genesis, host: "h")?.scheme, "ws")
        XCTAssertNil(StationRelayURL.channelURL(base: "http://station.example", genesis: genesis, host: "h"))
        XCTAssertNil(StationRelayURL.channelURL(base: "ws://station.example", genesis: genesis, host: "h"))
        XCTAssertNil(StationRelayURL.channelURL(base: "https://station.example?x=1", genesis: genesis, host: "h"))
    }
}
