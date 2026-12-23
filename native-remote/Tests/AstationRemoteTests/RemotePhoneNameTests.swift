import XCTest
@testable import AstationRemote

final class RemotePhoneNameTests: XCTestCase {
    func testTheOwnersNameWinsThenTheRealNameThenTheModel() {
        XCTAssertEqual(RemotePhoneName.resolve(custom: "Work phone", system: "Hai’s Wraith", generic: "iPhone", machine: "iPhone17,1"),
                       "Work phone")
        XCTAssertEqual(RemotePhoneName.resolve(custom: nil, system: "Hai’s Wraith", generic: "iPhone", machine: "iPhone17,1"),
                       "Hai’s Wraith")
        // Without Apple's entitlement iOS answers the generic model for the name.
        XCTAssertEqual(RemotePhoneName.resolve(custom: nil, system: "iPhone", generic: "iPhone", machine: "iPhone17,1"),
                       "iPhone 16 Pro")
        XCTAssertEqual(RemotePhoneName.resolve(custom: nil, system: "iPhone", generic: "iPhone", machine: "iPhone99,1"), "iPhone")
        XCTAssertEqual(RemotePhoneName.resolve(custom: nil, system: "iPhone", generic: "iPhone", machine: "arm64"), "iPhone")
    }

    func testAnUnusableSavedNameFallsBack() {
        XCTAssertEqual(RemotePhoneName.resolve(custom: "bad\u{0007}name", system: "iPhone", generic: "iPhone", machine: "iPhone16,1"),
                       "iPhone 15 Pro")
        XCTAssertEqual(RemotePhoneName.resolve(custom: "   ", system: "iPhone", generic: "iPhone", machine: "iPhone16,1"),
                       "iPhone 15 Pro")
    }

    func testANameIsTrimmedAndRefusedWhenTooLongOrNotPlainText() {
        XCTAssertEqual(RemotePhoneName.checked("  Hai’s Wraith \n"), "Hai’s Wraith")
        XCTAssertEqual(RemotePhoneName.checked(String(repeating: "a", count: 64)), String(repeating: "a", count: 64))
        XCTAssertNil(RemotePhoneName.checked(String(repeating: "a", count: 65)))
        // 26 CJK characters are 78 bytes; 27 are 81, over a manager request's limit though the core allows 64.
        XCTAssertEqual(RemotePhoneName.checked(String(repeating: "中", count: 26)), String(repeating: "中", count: 26))
        XCTAssertNil(RemotePhoneName.checked(String(repeating: "中", count: 27)))
        XCTAssertNil(RemotePhoneName.checked("tab\there"))
        XCTAssertNil(RemotePhoneName.checked("bidi\u{202E}name"))
        XCTAssertNil(RemotePhoneName.checked(""))
    }
}
