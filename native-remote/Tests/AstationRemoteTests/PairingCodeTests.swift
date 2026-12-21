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

    func testOnlyAsciiLettersAndDigitsAreKeptAndNoneAreCut() {
        XCTAssertEqual(PairingCode.formatted("VXM6EEBC9"), "VXM6-EEBC9")
        XCTAssertEqual(PairingCode.formatted("VXМ6ÉEBC"), "VX6E-BC")
        XCTAssertEqual(PairingCode.formatted("ßvxm6"), "VXM6")
        XCTAssertEqual(PairingCode.formatted(""), "")
    }
}
