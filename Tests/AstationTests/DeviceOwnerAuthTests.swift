import LocalAuthentication
import XCTest
@testable import Menubar

final class DeviceOwnerAuthTests: XCTestCase {
    func testFailureNamesTheCancelSource() {
        XCTAssertEqual(DeviceOwnerAuth.failure(LAError(.userCancel)), "cancelled by the user")
        XCTAssertEqual(DeviceOwnerAuth.failure(LAError(.systemCancel)), "cancelled by the system (another app came to the front)")
        XCTAssertEqual(DeviceOwnerAuth.failure(LAError(.authenticationFailed)), "authentication failed")
        XCTAssertEqual(DeviceOwnerAuth.failure(nil), "unknown")
    }
}
