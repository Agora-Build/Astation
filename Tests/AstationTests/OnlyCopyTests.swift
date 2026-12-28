import XCTest
@testable import Menubar

final class OnlyCopyTests: XCTestCase {
    func testASecondCopyIsRefused() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AstationOnlyCopy-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        XCTAssertTrue(AstationApp.isOnlyCopy(in: directory))
        XCTAssertFalse(AstationApp.isOnlyCopy(in: directory))
    }
}
