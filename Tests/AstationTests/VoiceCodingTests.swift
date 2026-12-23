import XCTest
@testable import Menubar
import Foundation

/// Wire format of the retired voiceRequest/voiceResponse messages, which the hub still decodes to refuse.
final class VoiceCodingTests: XCTestCase {

    // MARK: - AstationMessage voiceRequest encode/decode

    func testVoiceRequestEncode() throws {
        let msg = AstationMessage.voiceRequest(
            sessionId: "sess-abc",
            accumulatedText: "fix the login bug",
            relayUrl: "https://relay.example.com"
        )

        let data = try JSONEncoder().encode(msg)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]

        XCTAssertEqual(json?["type"] as? String, "voiceRequest")

        let dataObj = json?["data"] as? [String: Any]
        XCTAssertEqual(dataObj?["session_id"] as? String, "sess-abc")
        XCTAssertEqual(dataObj?["accumulated_text"] as? String, "fix the login bug")
        XCTAssertEqual(dataObj?["relay_url"] as? String, "https://relay.example.com")
    }

    func testVoiceRequestRoundtrip() throws {
        let original = AstationMessage.voiceRequest(
            sessionId: "sess-123",
            accumulatedText: "create a function",
            relayUrl: "https://relay.test/api"
        )

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(AstationMessage.self, from: data)

        if case .voiceRequest(let sessionId, let text, let url) = decoded {
            XCTAssertEqual(sessionId, "sess-123")
            XCTAssertEqual(text, "create a function")
            XCTAssertEqual(url, "https://relay.test/api")
        } else {
            XCTFail("Expected voiceRequest, got \(decoded)")
        }
    }

    func testVoiceRequestDecodeFromRustFormat() throws {
        // Verify the JSON format matches what Atem's Rust serde produces
        let json = """
        {"type":"voiceRequest","data":{"session_id":"s1","accumulated_text":"hello world","relay_url":"https://r.test"}}
        """
        let data = json.data(using: .utf8)!
        let msg = try JSONDecoder().decode(AstationMessage.self, from: data)

        if case .voiceRequest(let sessionId, let text, let url) = msg {
            XCTAssertEqual(sessionId, "s1")
            XCTAssertEqual(text, "hello world")
            XCTAssertEqual(url, "https://r.test")
        } else {
            XCTFail("Expected voiceRequest")
        }
    }

    func testVoiceRequestEmptyText() throws {
        let msg = AstationMessage.voiceRequest(
            sessionId: "sess-empty",
            accumulatedText: "",
            relayUrl: "https://relay.test"
        )

        let data = try JSONEncoder().encode(msg)
        let decoded = try JSONDecoder().decode(AstationMessage.self, from: data)

        if case .voiceRequest(_, let text, _) = decoded {
            XCTAssertEqual(text, "")
        } else {
            XCTFail("Expected voiceRequest")
        }
    }

    // MARK: - AstationMessage voiceResponse encode/decode

    func testVoiceResponseEncode() throws {
        let msg = AstationMessage.voiceResponse(
            sessionId: "sess-abc",
            success: true,
            message: "Response delivered to relay"
        )

        let data = try JSONEncoder().encode(msg)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]

        XCTAssertEqual(json?["type"] as? String, "voiceResponse")

        let dataObj = json?["data"] as? [String: Any]
        XCTAssertEqual(dataObj?["session_id"] as? String, "sess-abc")
        XCTAssertEqual(dataObj?["success"] as? Bool, true)
        XCTAssertEqual(dataObj?["message"] as? String, "Response delivered to relay")
    }

    func testVoiceResponseRoundtrip() throws {
        let original = AstationMessage.voiceResponse(
            sessionId: "sess-456",
            success: false,
            message: "Claude timeout"
        )

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(AstationMessage.self, from: data)

        if case .voiceResponse(let sessionId, let success, let message) = decoded {
            XCTAssertEqual(sessionId, "sess-456")
            XCTAssertFalse(success)
            XCTAssertEqual(message, "Claude timeout")
        } else {
            XCTFail("Expected voiceResponse, got \(decoded)")
        }
    }

    func testVoiceResponseDecodeFromRustFormat() throws {
        let json = """
        {"type":"voiceResponse","data":{"session_id":"s1","success":true,"message":"ok"}}
        """
        let data = json.data(using: .utf8)!
        let msg = try JSONDecoder().decode(AstationMessage.self, from: data)

        if case .voiceResponse(let sessionId, let success, let message) = msg {
            XCTAssertEqual(sessionId, "s1")
            XCTAssertTrue(success)
            XCTAssertEqual(message, "ok")
        } else {
            XCTFail("Expected voiceResponse")
        }
    }

    // MARK: - Wire format cross-platform compatibility

    func testVoiceRequestWireFormatSnakeCaseKeys() throws {
        let msg = AstationMessage.voiceRequest(
            sessionId: "test",
            accumulatedText: "hello",
            relayUrl: "https://relay.test"
        )

        let data = try JSONEncoder().encode(msg)
        let jsonString = String(data: data, encoding: .utf8)!

        // Verify snake_case keys (must match Rust serde)
        XCTAssertTrue(jsonString.contains("\"session_id\""))
        XCTAssertTrue(jsonString.contains("\"accumulated_text\""))
        XCTAssertTrue(jsonString.contains("\"relay_url\""))

        // Must NOT contain camelCase variants
        XCTAssertFalse(jsonString.contains("\"sessionId\""))
        XCTAssertFalse(jsonString.contains("\"accumulatedText\""))
        XCTAssertFalse(jsonString.contains("\"relayUrl\""))
    }

    func testVoiceResponseWireFormatSnakeCaseKeys() throws {
        let msg = AstationMessage.voiceResponse(
            sessionId: "test",
            success: true,
            message: "ok"
        )

        let data = try JSONEncoder().encode(msg)
        let jsonString = String(data: data, encoding: .utf8)!

        XCTAssertTrue(jsonString.contains("\"session_id\""))
        XCTAssertFalse(jsonString.contains("\"sessionId\""))
    }
}
