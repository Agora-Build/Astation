import XCTest
@testable import Menubar

final class AgoraProjectCodableTests: XCTestCase {
    func testAgoraProjectEncodeDecode() throws {
        let project = AgoraProject(
            id: "app123",
            name: "Round Trip",
            vendorKey: "app123",
            signKey: "cert789",
            status: "active",
            created: 1637153755
        )

        let data = try JSONEncoder().encode(project)
        let decoded = try JSONDecoder().decode(AgoraProject.self, from: data)

        XCTAssertEqual(decoded.id, "app123")
        XCTAssertEqual(decoded.name, "Round Trip")
        XCTAssertEqual(decoded.vendorKey, "app123")
        XCTAssertEqual(decoded.signKey, "cert789")
        XCTAssertEqual(decoded.status, "active")
        XCTAssertEqual(decoded.created, 1637153755)
    }
}
