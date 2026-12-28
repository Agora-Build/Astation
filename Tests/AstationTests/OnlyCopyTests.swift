import XCTest
@testable import Menubar

final class OnlyCopyTests: XCTestCase {
    func testASecondCopyIsRefused() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AstationOnlyCopy-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        XCTAssertTrue(AstationApp.isOnlyCopy(in: directory))
        XCTAssertFalse(AstationApp.isOnlyCopy(in: directory))
    }

    func testAReadOnlyLockFileStillRefusesASecondCopy() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AstationOnlyCopy-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        XCTAssertTrue(FileManager.default.createFile(atPath: directory.appendingPathComponent("running.lock").path,
            contents: nil, attributes: [.posixPermissions: 0o400]))
        XCTAssertTrue(AstationApp.isOnlyCopy(in: directory))
        XCTAssertFalse(AstationApp.isOnlyCopy(in: directory))
    }
}
