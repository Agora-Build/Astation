import XCTest
@testable import Menubar

final class AgentChatWireTests: XCTestCase {
    func testPublishedChatEventsRoundTripThroughTheInnerCodec() throws {
        struct Fixture: Decodable { let events: [AgentChatWire] }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "agent-chat-v1", withExtension: "json", subdirectory: "Fixtures"))
        let data = try Data(contentsOf: url)
        let fixture = try JSONDecoder().decode(Fixture.self, from: data)
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let expected = try XCTUnwrap(raw["events"] as? NSArray)
        XCTAssertFalse(fixture.events.isEmpty)
        let encoded = try JSONEncoder().encode(fixture.events)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: encoded) as? NSArray, expected)
    }

    func testChatEnvelopesAndURLCapabilitiesAreRedactedFromLogs() throws {
        for text in [
            #"{"type":"agentChat","data":{"op":"message","text":"private reply"}}"#,
            #"{"atem_id":"peer","payload":{"type":"browserChat","data":{"body":"private reply","mac":"signature"}}}"#,
            #"{"type":"agentChat","data":{"text":"private reply""#
        ] {
            XCTAssertFalse(NetworkDebugLogger.sanitizedPayload(text).contains("private reply"))
        }
        let url = URL(string: "https://station.agora.build/agent/#station=id&key=private-key")!
        XCTAssertFalse(NetworkDebugLogger.sanitizeURL(url).contains("private-key"))
        XCTAssertFalse(NetworkDebugLogger.sanitizedPayload(url.absoluteString).contains("private-key"))
        XCTAssertTrue(AstationMessage.agentChat(AgentChatWire(op: "open", conversationId: "c", agentId: "a")).isPrivateAgentTraffic)
    }
}
