import AppKit
import AstationRemote
import XCTest
@testable import Menubar

@MainActor
final class MacDeviceNameTests: XCTestCase {
    private let suite = "Astation.mac-device-name.\(UUID())"
    private lazy var defaults = UserDefaults(suiteName: suite)!

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    func testTheOwnersNameComesBeforeTheComputers() {
        XCTAssertEqual(MacDeviceName.current(defaults, system: "Brents-Working-Truck"), "Brents-Working-Truck")
        XCTAssertTrue(MacDeviceName.rename("  Truck \n", defaults: defaults, system: "Brents-Working-Truck"))
        XCTAssertEqual(MacDeviceName.custom(defaults), "Truck")
        XCTAssertEqual(MacDeviceName.current(defaults, system: "Brents-Working-Truck"), "Truck")
        XCTAssertEqual(defaults.string(forKey: RemotePhoneName.defaultsKey), "Truck", "kept where the phones keep theirs")
    }

    func testAnEmptyNameOrTheComputersOwnFollowsTheComputerAgain() {
        for input in ["", "   ", "Brents-Working-Truck", " Brents-Working-Truck "] {
            XCTAssertTrue(MacDeviceName.rename("Truck", defaults: defaults, system: "Brents-Working-Truck"))
            XCTAssertTrue(MacDeviceName.rename(input, defaults: defaults, system: "Brents-Working-Truck"), input)
            XCTAssertNil(MacDeviceName.custom(defaults), input)
            XCTAssertEqual(MacDeviceName.current(defaults, system: "Renamed-Later"), "Renamed-Later", input)
        }
    }

    func testARefusedNameChangesNothing() {
        XCTAssertTrue(MacDeviceName.rename("Truck", defaults: defaults, system: nil))
        for input in ["a\tb", "line\nbreak", String(repeating: "a", count: 65), String(repeating: "卡", count: 27)] {
            XCTAssertFalse(MacDeviceName.rename(input, defaults: defaults, system: nil), input)
            XCTAssertEqual(MacDeviceName.custom(defaults), "Truck", input)
        }
        XCTAssertTrue(MacDeviceName.rename(String(repeating: "a", count: 64), defaults: defaults, system: nil))
        defaults.set("a\tb", forKey: RemotePhoneName.defaultsKey)
        XCTAssertEqual(MacDeviceName.current(defaults, system: "Mac mini"), "Mac mini", "a stored name the rule refuses isn't used")
    }

    func testAManagerOfferCarriesTheSameName() {
        XCTAssertEqual(ManagerOfferWindowController.offerName("Truck"), "Truck")
        XCTAssertEqual(ManagerOfferWindowController.offerName(" Brents-Working-Truck "), "Brents-Working-Truck")
        XCTAssertEqual(ManagerOfferWindowController.offerName(nil), "Mac")
        XCTAssertEqual(ManagerOfferWindowController.offerName(String(repeating: "a", count: 81)), "Mac")
    }

    func testTheRenameSheetShowsTheNameAndTheComputersAsItsPlaceholder() throws {
        let alert = SettingsWindowController.renameAlert(name: "Truck", computerName: "Brents-Working-Truck", refused: false)
        let field = try XCTUnwrap(alert.accessoryView as? NSTextField)
        XCTAssertEqual(alert.messageText, "Rename This Mac")
        XCTAssertEqual(field.stringValue, "Truck")
        XCTAssertEqual(field.placeholderString, "Brents-Working-Truck")
        XCTAssertEqual(alert.buttons.map(\.title), ["Save", "Cancel"])
        XCTAssertFalse(alert.informativeText.contains(MacDeviceName.refusal))
        XCTAssertTrue(alert.informativeText.contains("Leave it empty to use the computer’s own name."))
        let again = SettingsWindowController.renameAlert(name: "a\tb", computerName: nil, refused: true)
        XCTAssertTrue(again.informativeText.hasPrefix(MacDeviceName.refusal))
        XCTAssertEqual((again.accessoryView as? NSTextField)?.stringValue, "a\tb", "the refused text stays to be corrected")
    }
}
