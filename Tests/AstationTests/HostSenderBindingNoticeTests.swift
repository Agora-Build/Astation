import AstationRemote
import XCTest
@testable import Menubar

final class HostSenderBindingNoticeTests: XCTestCase {
    private typealias Window = HostSenderAccessWindowController

    @MainActor
    func testOnlyAListServedForTheOwnersAccountOrNeedingNoBindingGoesWithoutNotice() throws {
        for quiet in [RemoteStationListBinding.bound(version: 1), .notRequired, .unknown] {
            XCTAssertNil(Window.bindingNotice(quiet), "\(quiet)")
        }
        XCTAssertNil(Window.bindingNotice(nil), "A failed read says nothing new")
        let review = "Open Settings > Account > Review Station Ownership… and choose Review Binding…"
        for unbound in [RemoteStationListBinding.neverBound, .unbound(version: 3)] {
            let notice = try XCTUnwrap(Window.bindingNotice(unbound))
            XCTAssertTrue(notice.hasPrefix("This Station won't deliver host messages until this device list is bound"))
            XCTAssertTrue(notice.hasSuffix(review))
        }
        let other = try XCTUnwrap(Window.bindingNotice(.otherAccount(version: 2)))
        XCTAssertTrue(other.contains("bound to another Agora.Build account"))
        XCTAssertFalse(other.contains("won't deliver"), "Another bound account can still be served")
        let unavailable = try XCTUnwrap(Window.bindingNotice(.unavailable))
        XCTAssertTrue(unavailable.contains("can't confirm"))
        XCTAssertTrue(unavailable.contains("Refresh"))
    }

    @MainActor
    func testTurnedOnIsFollowedByTheStationsNotice() throws {
        let row = Window.Row(hostID: "truck", projects: ["builders"], hasMessagingKey: true, hasMessagingPeer: true,
            revoked: false, removed: false, latestRevokeSeq: nil)
        let session = Window.SessionSupport.observed(.init(state: .enabled, observedAt: Date()))
        XCTAssertTrue(row.details(session: session).hasSuffix("Host messaging is turned on."))
        let notice = try XCTUnwrap(Window.bindingNotice(.neverBound))
        let lines = row.details(session: session, stationNotice: notice).components(separatedBy: "\n")
        XCTAssertEqual(Array(lines.suffix(2)), ["Host messaging is turned on.", notice])
        let removed = Window.Row(hostID: "truck", projects: [], hasMessagingKey: true, hasMessagingPeer: false,
            revoked: false, removed: true, latestRevokeSeq: nil)
        XCTAssertEqual(removed.details(session: session, stationNotice: notice), "This host was removed from the device list.")
    }
}
