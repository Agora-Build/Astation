import XCTest
@testable import Menubar

/// `credentialSync` is retired on both sides (Atem #234). A host runs its own `atem login`.
final class CredentialSyncMessageTests: XCTestCase {
    func testRetiredCredentialSyncIsNotADecodableMessage() {
        let json = Data("""
        {"type":"credentialSync","timestamp":"2026-05-13T00:00:00Z","data":{
          "access_token":"AT","refresh_token":"RT","expires_at":1700000000,
          "astation_id":"ast-1","save_credentials":true
        }}
        """.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(AstationMessage.self, from: json))
    }
}

/// A host signs its tokens with its own Agora connection, so the Mac no longer answers these.
final class RetiredAgoraMessageTests: XCTestCase {
    func testTokenAndProjectRequestsAreNotDecodableMessages() {
        for json in [#"{"type":"projectListRequest"}"#,
            #"{"type":"tokenRequest","data":{"channel":"demo","uid":"1"}}"#,
            #"{"type":"projectListResponse","timestamp":0,"data":{"projects":[]}}"#,
            #"{"type":"tokenResponse","timestamp":0,"data":{"token":"test","channel":"demo","uid":"1","expiresIn":"60"}}"#] {
            XCTAssertThrowsError(try AstationMessage.decodePacket(Data(json.utf8)), json)
        }
        XCTAssertNoThrow(try AstationMessage.decodePacket(Data(#"{"type":"systemStatusRequest"}"#.utf8)))
    }
}
