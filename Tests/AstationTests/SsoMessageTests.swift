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
