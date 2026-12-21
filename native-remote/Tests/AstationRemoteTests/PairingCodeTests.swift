import XCTest
@testable import AstationRemote

final class PairingCodeTests: XCTestCase {
    func testTheDashIsAddedOnceAFifthCharacterIsTyped() {
        let typed = ["v", "vx", "vxm", "vxm6", "vxm6e", "vxm6ee", "vxm6eeb", "vxm6eebc"]
        XCTAssertEqual(typed.map(PairingCode.formatted),
            ["V", "VX", "VXM", "VXM6", "VXM6-E", "VXM6-EE", "VXM6-EEB", "VXM6-EEBC"])
    }

    func testBackspacePastTheDashRemovesIt() {
        XCTAssertEqual(PairingCode.formatted("VXM6-"), "VXM6")
    }

    func testATypedOrPastedCodeKeepsOneDash() {
        for raw in ["VXM6-EEBC", " vxm6 - eebc\n", "VXM6--EEBC", "VXM-6EEBC"] {
            XCTAssertEqual(PairingCode.formatted(raw), "VXM6-EEBC", raw)
        }
    }

    func testAnEditInTheMiddleKeepsItsCaret() {
        // Backspace after the X of VXM6-EEBC, then type X again: the code and caret come back.
        XCTAssertTrue(PairingCode.formatted("VM6-EEBC", caret: 1) == ("VM6E-EBC", 1))
        XCTAssertTrue(PairingCode.formatted("VXM6E-EBC", caret: 2) == ("VXM6-EEBC", 2))
        XCTAssertTrue(PairingCode.formatted("VXM6Z-EEBC", caret: 5) == ("VXM6-ZEEBC", 6), "typed just before the dash")
    }

    func testTheCaretAtTheEndFollowsTheDash() {
        XCTAssertTrue(PairingCode.formatted("VXM6E", caret: 5) == ("VXM6-E", 6))
        XCTAssertTrue(PairingCode.formatted("VXM6-", caret: 5) == ("VXM6", 4))
        XCTAssertTrue(PairingCode.formatted("vx", caret: 10) == ("VX", 2))
        XCTAssertTrue(PairingCode.formatted("ÉVX", caret: 2) == ("VX", 1))
        XCTAssertTrue(PairingCode.formatted("vxm6eebc", caret: 0) == ("VXM6-EEBC", 0))
    }

    func testOnlyAsciiLettersAndDigitsAreKeptAndNoneAreCut() {
        XCTAssertEqual(PairingCode.formatted("VXM6EEBC9"), "VXM6-EEBC9")
        XCTAssertEqual(PairingCode.formatted("VXМ6ÉEBC"), "VX6E-BC")
        XCTAssertEqual(PairingCode.formatted("ßvxm6"), "VXM6")
        XCTAssertEqual(PairingCode.formatted(""), "")
    }
}
