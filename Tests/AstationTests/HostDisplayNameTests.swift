import XCTest
@testable import Menubar

final class HostDisplayNameTests: XCTestCase {
    private func welcome(displayName: String?) -> AtemSessionMessage {
        var welcome = AtemSessionMessage(op: "welcome")
        welcome.revision = 9
        welcome.account_id = "account-a"; welcome.atem_device_id = "host-a"
        welcome.host_trust_gen = 1
        welcome.runtime_gen = UUID().uuidString.lowercased()
        welcome.controller_session = UUID().uuidString.lowercased()
        welcome.attachment_gen = UUID().uuidString.lowercased()
        welcome.client_kind = "native"; welcome.permissions = ["view"]
        welcome.authorization_ms_left = 60_000; welcome.server_time = 1_760_500_000_000
        welcome.display_name = displayName
        return welcome
    }

    func testHostIDsAreTheCoresAsciiRule() {
        XCTAssertTrue(AtemSessionWire.validHostID("MacBook-Prol-550e8400"))
        for bad in ["团队-mac", "a_b", "a.b", "a:b", "a b", "", String(repeating: "a", count: 129)] {
            XCTAssertFalse(AtemSessionWire.validHostID(bad), bad)
            XCTAssertFalse(DeviceAuthentication.isValidAtemId(bad), bad)
        }
    }

    func testWelcomeNamesFollowTheCoreRule() throws {
        try welcome(displayName: nil).validate()
        try welcome(displayName: "私のパソコン 🚀").validate()
        for bad in ["", "  padded ", "a\u{202E}b", "zero\u{200B}width", String(repeating: "x", count: 65), "e\u{0301}"] {
            XCTAssertThrowsError(try welcome(displayName: bad).validate(), bad)
        }
    }

    func testRowsShowTheNameInAnIsolateBesideTheIDAndNeverMergeByName() {
        let first = AtemClientListModel.displayName(hostname: "mac", displayName: "Genie", atemId: "a-11111111", fallbackId: "c1")
        let second = AtemClientListModel.displayName(hostname: "mac", displayName: "Genie", atemId: "b-22222222", fallbackId: "c2")
        XCTAssertEqual(first, "\u{2068}Genie\u{2069} (a-11111111)")
        XCTAssertNotEqual(first, second)
        let rtl = AtemClientListModel.displayName(hostname: "mac", displayName: "اللابتوب", atemId: "a-1", fallbackId: "c")
        XCTAssertEqual(rtl, "\u{2068}اللابتوب\u{2069} (a-1)")
        let invalid = AtemClientListModel.displayName(hostname: "mac", displayName: "a\u{202E}b", atemId: "a-1", fallbackId: "c")
        XCTAssertFalse(invalid.contains("\u{202E}"))
    }

    func testPairingPromptNamesTheHostByNameAndID() {
        XCTAssertEqual(DeviceAuthentication.deviceTitle(hostname: "mbp", displayName: "Genie", atemId: "a-1"),
            "\u{2068}Genie\u{2069} (a-1)")
        XCTAssertEqual(DeviceAuthentication.deviceTitle(hostname: "mbp", displayName: nil, atemId: "a-1"), "mbp (a-1)")
    }

    func testSessionsKeepAndUpdateTheWelcomedName() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("HostNames-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("sessions.json")
        let store = SessionStore(storageURL: url)
        let session = store.create(hostname: "office", atemId: "atem-office", displayName: "Office")
        XCTAssertEqual(session.displayName, "Office")
        store.setDisplayName("Office Mac", atemId: "atem-office")
        XCTAssertEqual(store.get(sessionId: session.id)?.displayName, "Office Mac")
        let reopened = SessionStore(storageURL: url)
        XCTAssertEqual(reopened.get(sessionId: session.id)?.displayName, "Office Mac")
    }
}
