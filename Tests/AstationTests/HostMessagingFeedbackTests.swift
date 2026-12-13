import XCTest
import AstationRemote
@testable import Menubar

@MainActor
final class HostMessagingFeedbackTests: XCTestCase {
    func testAHostWithoutASessionNamesEachHostAndHowToClearIt() throws {
        let alert = try XCTUnwrap(HostSenderAccessWindowController.blockedChangeAlert(
            RemoteVerifierGateError.unconfirmedHosts(["Genie-old-1", "Volumetric-2"])))
        XCTAssertEqual(alert.title, "Waiting for Atem hosts")
        XCTAssertTrue(alert.text.contains("• Genie-old-1\n• Volumetric-2"))
        XCTAssertTrue(alert.text.contains("Remove host"))
    }

    func testOtherVerifierRefusalsKeepTheirReason() throws {
        for error in [RemoteVerifierGateError.unconfirmedVerifiers, .invalidRoster, .expiredEnrolledService("svc-1")] {
            let alert = try XCTUnwrap(HostSenderAccessWindowController.blockedChangeAlert(error))
            XCTAssertEqual(alert.text, error.localizedDescription)
        }
    }

    func testCancellationsAndStaleStateGetNoAlert() {
        XCTAssertNil(HostSenderAccessWindowController.blockedChangeAlert(RemoteVerifierGateError.staleMembership))
        XCTAssertNil(HostSenderAccessWindowController.blockedChangeAlert(RemoteVerifierGateError.staleConnection))
        XCTAssertNil(HostSenderAccessWindowController.blockedChangeAlert(CancellationError()))
    }

    func testDisabledMessagingButtonsSayWhy() {
        typealias C = HostSenderAccessWindowController
        XCTAssertEqual(C.messagingHints(hasKey: false, hostReady: false, peerReady: false).enroll,
                       "Connect this host with an Atem that supports host messaging first.")
        XCTAssertNil(C.messagingHints(hasKey: false, hostReady: true, peerReady: false).enroll)
        XCTAssertEqual(C.messagingHints(hasKey: false, hostReady: true, peerReady: true).project,
                       "Confirm this host's messaging key first.")
        XCTAssertEqual(C.messagingHints(hasKey: true, hostReady: true, peerReady: false).project,
                       "Confirm a messaging key on a second connected host first.")
        XCTAssertNil(C.messagingHints(hasKey: true, hostReady: true, peerReady: true).project)
    }
}
