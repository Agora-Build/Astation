import AtemClient
import Foundation
import XCTest
@testable import AstationRemote

/// The `astation_message` hints of r9-vectors-push-hint.json through the reader, with the vectors' device keys and
/// the custody vectors' list of the same account: dev-phone holds `manage` at head 7 and not at head 8.
@MainActor
final class RemoteAstationMessagesTests: XCTestCase {
    private var vectors: CustodyVectors!
    private var texts: [String] = []
    private var details: [[String: Any]] = []
    private var now: UInt64 = 0

    override func setUp() async throws {
        vectors = try CustodyVectors()
        let push = try KeyVectors.load("r9-vectors-push-hint")
        texts = try XCTUnwrap(push["astation_message"] as? [Any]).map { try CustodyVectors.json($0) }
        details = try XCTUnwrap(push["astation_message_details"] as? [[String: Any]])
        now = try XCTUnwrap(push["verifier_now"] as? UInt64)
    }

    private func reader(_ device: String) throws -> RemoteAstationMessages {
        RemoteAstationMessages(device: device, encKeyID: "enc", provider: try vectors.provider(device))
    }

    private func object(_ index: Int) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(texts[index].utf8)) as? [String: Any])
    }

    private func expected(_ index: Int) throws -> RemoteAstationMessage {
        let facts = try XCTUnwrap(details[index]["facts"] as? [String: String])
        let body = try XCTUnwrap(object(index)["body"] as? [String: Any])
        return RemoteAstationMessage(host: RemoteWorkHost(account: vectors.account, device: "host-a", trust: 1),
            messageID: try XCTUnwrap(facts["message_id"]), fromSession: facts["from_session"],
            text: try XCTUnwrap(facts["text"]), createdAt: try XCTUnwrap(body["created_at"] as? UInt64))
    }

    func testAMessageHintOpensForEachManagerOnce() throws {
        let log = try vectors.log(head: 7, now: now)
        let mac = try reader("dev-mac"), phone = try reader("dev-phone")
        let first = try XCTUnwrap(mac.receive(texts[0], log: log, now: now))
        XCTAssertEqual(first, try expected(0))
        XCTAssertEqual(first.fromSession, "ses-aaaaaaaaaaaa")
        XCTAssertNil(try mac.receive(texts[0], log: log, now: now), "a repeat")
        XCTAssertEqual(try phone.receive(texts[1], log: log, now: now), try expected(1), "the same message, to the other manager")
        let terminal = try XCTUnwrap(phone.receive(texts[2], log: log, now: now))
        XCTAssertEqual(terminal, try expected(2))
        XCTAssertNil(terminal.fromSession, "sent from the owner's terminal")
        XCTAssertNil(try phone.receive(texts[2], log: log, now: now), "a repeat")
    }

    func testOnlyAManagersOwnUnchangedHintIsTaken() throws {
        let log = try vectors.log(head: 7, now: now)
        let mac = try reader("dev-mac")
        XCTAssertThrowsError(try mac.receive(texts[1], log: log, now: now), "dev-phone's") {
            XCTAssertEqual($0 as? RemoteChannelError, .invalidInput)
        }
        XCTAssertThrowsError(try reader("dev-phone").receive(texts[1], log: vectors.log(head: 8, now: now), now: now),
            "dev-phone without manage") { XCTAssertEqual($0 as? RemoteChannelError, .notReady) }

        var sealed = try object(0)
        sealed["ct"] = try object(3)["ct"]
        XCTAssertThrowsError(try mac.receive(CustodyVectors.json(sealed), log: log, now: now), "another sealed part") {
            XCTAssertEqual(atemCode($0), "open_failed")
        }
        var signed = try object(0)
        var body = try XCTUnwrap(signed["body"] as? [String: Any])
        body["hint_id"] = try XCTUnwrap((object(2)["body"] as? [String: Any])?["hint_id"])
        signed["body"] = body
        XCTAssertThrowsError(try mac.receive(CustodyVectors.json(signed), log: log, now: now), "a changed body") {
            XCTAssertEqual(atemCode($0), "bad_signature")
        }
        XCTAssertThrowsError(try mac.receive("{}", log: log, now: now))
        XCTAssertEqual(try mac.receive(texts[0], log: log, now: now), try expected(0), "nothing refused took its place")
    }
}
