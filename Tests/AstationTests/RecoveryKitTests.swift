import AstationRemote
import XCTest
@testable import Menubar

final class RecoveryKitTests: XCTestCase {
    private let id = "astation-46307CB4-1707-433C-855D-8B6B27279625"

    func testV2AndNewerKitsAreNeverReadAsAnOlderKit() {
        for marker in ["Astation Recovery Kit v2", "Astation Recovery Kit v3", "Recovery Secret: damaged",
            "Genesis Fingerprint: damaged", "Recovery Kit Integrity Check: damaged"] {
            let text = marker + "\nAstation ID: " + id + "\nRelay: https://station.agora.build"
            XCTAssertThrowsError(try RemoteRecoveryKit(text: text))
        }
    }

    func testAnOldFormatKitOrABareIDIsAnInvalidKit() {
        let old = "Astation recovery kit\nAstation ID: \(id)\nRelay: https://station.agora.build\nCreated: 2026-09-21"
        for text in [old, id, ""] {
            XCTAssertThrowsError(try RemoteRecoveryKit(text: text)) {
                XCTAssertEqual($0 as? RemoteRecoveryError, .invalidKit)
            }
        }
    }

    func testV2InputChecksTheReviewedIntegrityValueBeforeChoosingAnyRestoreFlow() throws {
        let text = """
        Astation Recovery Kit v2
        Account ID: acct-test-1
        Relay: https://station.agora.build
        Recovery Secret: 3nsHwXNgHbzZBT73Z5_NOmhkrwcQBTlxeRNGgqQ43MY
        Genesis Fingerprint: 93501542f5f9f4a7ce3d08f79e267d4d80df3f8e35ae852f47216e3cc559cd89
        Recovery Kit Integrity Check: ONWurrrQrwNrp7r9yGqyWQ
        """
        let kit = try RemoteRecoveryKit(text: text)
        XCTAssertEqual(kit.accountID, "acct-test-1")
        XCTAssertThrowsError(try RemoteRecoveryKit(text: text.replacingOccurrences(of: "acct-test-1", with: "acct-test-2")))
    }

    func testValidatesTheGeneratedIdForm() {
        XCTAssertTrue(RecoveryKit.isValidAstationId(id))
        XCTAssertTrue(RecoveryKit.isValidAstationId("astation-\(UUID().uuidString)"))
        XCTAssertFalse(RecoveryKit.isValidAstationId("46307CB4-1707-433C-855D-8B6B27279625"))
        XCTAssertFalse(RecoveryKit.isValidAstationId("astation-not-a-uuid"))
        XCTAssertFalse(RecoveryKit.isValidAstationId("astation-"))
        XCTAssertFalse(RecoveryKit.isValidAstationId(""))
    }

    func testSavesRecoveryKitWithOwnerOnlyPermissions() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("recovery.txt")

        try RecoveryKit.save("sensitive", to: url)

        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "sensitive")
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testRecoverySaveReplacesSymlinkWithoutWritingThroughIt() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = directory.appendingPathComponent("original.txt")
        let target = directory.appendingPathComponent("recovery.txt")
        try "original".write(to: original, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: target, withDestinationURL: original)
        try RecoveryKit.save("recovery secret", to: target)
        XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "original")
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "recovery secret")
        let attributes = try FileManager.default.attributesOfItem(atPath: target.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testFailedRecoverySaveRetainsDestinationAndCleansTemporaryFile() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("existing-directory", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        XCTAssertThrowsError(try RecoveryKit.save("secret", to: destination))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["existing-directory"])
    }

    func testDeleteAllSessionsPersistsAnEmptyStore() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("sessions.json")
        let store = SessionStore(storageURL: url)
        _ = store.create(hostname: "old-device", atemId: "old-device")

        try store.deleteAll()

        XCTAssertEqual(store.count, 0)
        let data = try Data(contentsOf: url)
        let persisted = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual(persisted?.count, 0)
    }

    func testMaskShowsTheStartAndEnd() {
        XCTAssertEqual(RecoveryKit.masked(id), "astation-4630…7279625")
        XCTAssertEqual(RecoveryKit.masked("short"), "short")
    }
}
