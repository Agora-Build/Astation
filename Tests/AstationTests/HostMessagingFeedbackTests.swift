import XCTest
import AtemClient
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

    func testMissingProcessReviewsNameEachDeviceAndTheRevision() throws {
        let required = AstationRecoveryCoordinator.ProcessReviewsRequired(revision: 44, members: ["astation-mac", "astation-phone"])
        let alert = try XCTUnwrap(HostSenderAccessWindowController.blockedChangeAlert(required))
        XCTAssertEqual(alert.title, "Review member processes first")
        XCTAssertTrue(alert.text.contains("revision 44"))
        XCTAssertTrue(alert.text.contains("• astation-mac\n• astation-phone"))
        XCTAssertEqual(required.localizedDescription,
            "Review the processes of astation-mac, astation-phone for device list revision 44 before signing this change.")
        XCTAssertTrue(alert.text.contains("Review Member Processes"))
        XCTAssertTrue(alert.text.contains("A review stays valid across later device-list changes that leave that device's entry unchanged."))
        XCTAssertFalse(alert.text.contains("Every device-list change"))
        XCTAssertNil(alert.integration)
    }

    func testAnExpiredServiceNamesItsIntegrationAndSkipsARevokeAlreadyDone() throws {
        typealias C = HostSenderAccessWindowController
        let error = RemoteVerifierGateError.expiredEnrolledService("svc-a")
        let revoked = try XCTUnwrap(C.blockedChangeAlert(error, expired: [.init(id: "svc-a", name: "Pause test", revoked: true, integrationID: "a")]))
        XCTAssertTrue(revoked.text.hasPrefix("“Pause test” (svc-a) has expired"))
        XCTAssertTrue(revoked.text.contains("already revoked in Agora.Build, so open Integrations, select “Pause test” and choose Remove Revoked Access."))
        XCTAssertFalse(revoked.text.contains("Revoke it"))
        XCTAssertTrue(revoked.text.hasSuffix(" Removing an expired service doesn't reset the process reviews of other devices."))
        XCTAssertEqual(revoked.integration, "a", "the alert can open Integrations with this service selected")

        let live = try XCTUnwrap(C.blockedChangeAlert(error, expired: [.init(id: "svc-a", name: "Pause test", revoked: false)]))
        XCTAssertTrue(live.text.contains("Revoke it in Agora.Build, then open Integrations"))

        for unknown in [[], [C.ExpiredService(id: "svc-a", name: nil, revoked: false)], [.init(id: "svc-b", name: "Other", revoked: true)]] {
            XCTAssertEqual(try XCTUnwrap(C.blockedChangeAlert(error, expired: unknown)).text, error.localizedDescription)
        }
    }

    func testExpiredServicesAreListedForRemovalNotReview() throws {
        typealias C = HostSenderAccessWindowController
        let expired = [C.ExpiredService(id: "svc-a", name: "Pause test", revoked: true, integrationID: "a"),
                       .init(id: "svc-b", name: nil, revoked: false)]
        let mixed = try XCTUnwrap(C.blockedChangeAlert(
            AstationRecoveryCoordinator.ProcessReviewsRequired(revision: 46, members: ["astation-mac", "svc-a"]), expired: expired))
        XCTAssertEqual(mixed.title, "Review member processes first")
        XCTAssertTrue(mixed.text.contains("These need a current review:\n\n• astation-mac\n\n"))
        XCTAssertTrue(mixed.text.contains("Remove them instead of reviewing them:\n\n• “Pause test” (svc-a): It's already revoked"))
        XCTAssertFalse(mixed.text.contains("svc-b"), "only services the refusal names")
        XCTAssertEqual(mixed.integration, "a")
        XCTAssertNil(try XCTUnwrap(C.blockedChangeAlert(AstationRecoveryCoordinator.ProcessReviewsRequired(revision: 46,
            members: ["astation-mac", "svc-a"]), expired: [.init(id: "svc-a", name: nil, revoked: false)])).integration,
            "a service with no matching integration has nothing to select")

        let onlyExpired = try XCTUnwrap(C.blockedChangeAlert(
            AstationRecoveryCoordinator.ProcessReviewsRequired(revision: 46, members: ["svc-a", "svc-b"]), expired: expired))
        XCTAssertEqual(onlyExpired.title, "Remove expired services first")
        XCTAssertTrue(onlyExpired.text.contains("(revision 46)"))
        XCTAssertTrue(onlyExpired.text.contains("• svc-b: Revoke its integration in Agora.Build if it isn't revoked yet"))
        XCTAssertFalse(onlyExpired.text.contains("Review Member Processes…"))
        XCTAssertTrue(onlyExpired.text.hasSuffix("\n\nRemoving an expired service doesn't reset the process reviews of other devices."))
        let unmatchedFirst = try XCTUnwrap(C.blockedChangeAlert(
            AstationRecoveryCoordinator.ProcessReviewsRequired(revision: 46, members: ["svc-a", "svc-b"]), expired: expired.reversed()))
        XCTAssertEqual(unmatchedFirst.integration, "a", "the first listed service Integrations can select")

        XCTAssertTrue(C.mentionsServices(AstationRecoveryCoordinator.ProcessReviewsRequired(revision: 1, members: ["m"])))
        XCTAssertTrue(C.mentionsServices(RemoteVerifierGateError.expiredEnrolledService("svc-a")))
        XCTAssertFalse(C.mentionsServices(RemoteVerifierGateError.unconfirmedVerifiers))
    }

    func testMacWithoutManagerRoleShowsTheLineAManagerReviews() {
        let text = HostSenderAccessWindowController.platformReviewText(member: "astation-release",
            line: "mac AQEBAQEBAQEBAQEBAQEBAQ")
        XCTAssertTrue(text.contains("select astation-release"))
        XCTAssertTrue(text.contains("\n\nmac AQEBAQEBAQEBAQEBAQEBAQ\n\n"))
        XCTAssertTrue(text.contains("changes whenever Astation restarts"))
    }

    func testOtherVerifierRefusalsKeepTheirReason() throws {
        let errors: [RemoteVerifierGateError] = [.unconfirmedVerifiers, .invalidRoster, .expiredEnrolledService("svc-1"),
            .processConflict(member: "m", slot: "s"), .processMismatch(member: "m", slot: "s")]
        for error in errors {
            let alert = try XCTUnwrap(HostSenderAccessWindowController.blockedChangeAlert(error))
            XCTAssertEqual(alert.text, error.localizedDescription)
        }
    }

    func testCancellationsAndStaleStateGetNoAlert() {
        for error in [RemoteVerifierGateError.staleMembership, .staleConnection, .expiredProposedService, .unsupportedEntry] {
            XCTAssertNil(HostSenderAccessWindowController.blockedChangeAlert(error))
        }
        XCTAssertNil(HostSenderAccessWindowController.blockedChangeAlert(CancellationError()))
    }

    /// Mirrors render(): once the window can review, these inputs decide each button, and a
    /// disabled one always says why.
    func testAHintShowsExactlyWhenAButtonIsDisabled() {
        for hasKey in [false, true] { for hostReady in [false, true] { for peerReady in [false, true] { for revoked in [false, true] {
            let hints = HostSenderAccessWindowController.messagingHints(hasKey: hasKey, hostReady: hostReady, peerReady: peerReady, revoked: revoked)
            let enrollEnabled = !hasKey && hostReady
            let projectEnabled = hostReady && !revoked && hasKey && peerReady
            XCTAssertEqual(hints.enroll == nil, enrollEnabled, "\(hasKey) \(hostReady) \(peerReady) \(revoked)")
            XCTAssertEqual(hints.project == nil, projectEnabled, "\(hasKey) \(hostReady) \(peerReady) \(revoked)")
        }}}}
    }

    /// The owner's case: the window showed seq 50 after another window committed seq 51.
    func testAChangeFromAnEarlierDeviceListIsRefusedAndSaysWhy() {
        typealias R = HostSenderAccessWindowController.Refusal
        let shown = LogHead(seq: 50, hash: String(repeating: "a", count: 64))
        let committed = LogHead(seq: 51, hash: String(repeating: "b", count: 64))
        XCTAssertNil(R.change(busy: false, reviewed: shown, committed: shown, savedChange: false))
        XCTAssertEqual(R.change(busy: false, reviewed: shown, committed: committed, savedChange: false), .listChanged)
        XCTAssertEqual(R.change(busy: false, reviewed: shown, committed: nil, savedChange: false), .listChanged)
        XCTAssertEqual(R.change(busy: false, reviewed: shown, committed: committed, savedChange: true), .listChanged,
                       "Following the list comes before the saved change")
        XCTAssertEqual(R.change(busy: false, reviewed: shown, committed: shown, savedChange: true), .savedChange)
        XCTAssertEqual(R.change(busy: false, reviewed: nil, committed: committed, savedChange: false), .notLoaded)
        XCTAssertEqual(R.change(busy: true, reviewed: shown, committed: committed, savedChange: true), .busy)
        XCTAssertEqual(R.listChanged.message,
                       "The device list changed. Choose Refresh, then try again. Review member processes only if Astation asks.")
    }

    func testEveryRefusalSaysWhatToDo() {
        typealias R = HostSenderAccessWindowController.Refusal
        XCTAssertEqual(R.waiting(["Brents-Stati-491a943f"]).message,
            "Waiting for Brents-Stati-491a943f to connect at the current device list. Keep it online and choose Refresh.")
        XCTAssertEqual(R.waiting(["truck", "genie"]).message,
            "Waiting for truck and genie to connect at the current device list. Keep them online and choose Refresh.")
        XCTAssertTrue(R.busy.message.contains("still running"))
        for refusal in [R.busy, .notLoaded, .inactive, .savedChange, .listChanged] {
            XCTAssertTrue(refusal.message.hasSuffix("."), "\(refusal)")
        }
        XCTAssertEqual(HostSenderAccessWindowController.listChangedNotice,
                       "The device list changed. Only devices or integrations it added or changed need a new process review.")
    }

    func testDisabledMessagingButtonsSayWhy() {
        typealias C = HostSenderAccessWindowController
        XCTAssertEqual(C.messagingHints(hasKey: false, hostReady: false, peerReady: false, revoked: false).enroll,
                       "Connect this host with an Atem that supports host messaging first.")
        XCTAssertEqual(C.messagingHints(hasKey: false, hostReady: true, peerReady: true, revoked: false).project,
                       "Confirm this host's messaging key first.")
        XCTAssertEqual(C.messagingHints(hasKey: true, hostReady: true, peerReady: false, revoked: false).project,
                       "Confirm a messaging key on a second connected host first.")
        XCTAssertEqual(C.messagingHints(hasKey: true, hostReady: true, peerReady: true, revoked: true).project,
                       "This host is revoked as a sender.")
    }
}
