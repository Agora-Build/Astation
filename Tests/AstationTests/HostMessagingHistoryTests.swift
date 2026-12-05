import AtemClient
import XCTest
@testable import Menubar

final class HostMessagingHistoryTests: XCTestCase {
    @MainActor
    func testStatusRequiresAReplyToTheCurrentReviewOnThisAttachment() {
        let query = HostMessagingStatusQuery()
        let first = UUID()
        query.check(review: first, send: { "first" }, timedOut: {})
        query.check(review: first, send: { XCTFail("Repeated renders must share the query"); return "duplicate" }, timedOut: {})
        XCTAssertEqual(query.phase, .waiting("first"))
        query.check(review: UUID(), send: { "second" }, timedOut: {})
        XCTAssertFalse(query.finish(id: "first", state: "enabled"))
        let date = Date(timeIntervalSince1970: 1)
        XCTAssertTrue(query.finish(id: "second", state: "disabled", at: date))
        XCTAssertEqual(query.phase, .received(.init(state: .disabled, observedAt: date)))
        XCTAssertFalse(query.finish(id: "second", state: "enabled"))
        query.check(review: UUID(), send: { "third" }, timedOut: {})
        XCTAssertTrue(query.finish(id: "third", state: "unrecognized"))
        XCTAssertEqual(query.phase, .failed)
        query.check(review: UUID(), send: { "fourth" }, timedOut: {})
        query.reset()
        XCTAssertFalse(query.finish(id: "fourth", state: "enabled"))
        XCTAssertEqual(query.phase, .idle)
    }

    @MainActor
    func testTimeoutRejectsLateResultsAndARefreshCanReadTheHostAgain() async {
        let query = HostMessagingStatusQuery(timeout: .zero)
        let expired = expectation(description: "status query timed out")
        query.check(review: UUID(), send: { "lost" }, timedOut: { expired.fulfill() })
        await fulfillment(of: [expired], timeout: 2)
        XCTAssertEqual(query.phase, .failed)
        XCTAssertFalse(query.finish(id: "lost", state: "enabled"))
        for state in [HostMessagingObservation.State.paused, .enabled] {
            query.check(review: UUID(), send: { state.rawValue }, timedOut: { XCTFail("Already received") })
            let date = Date()
            XCTAssertTrue(query.finish(id: state.rawValue, state: state.rawValue, at: date))
            XCTAssertEqual(query.phase, .received(.init(state: state, observedAt: date)))
        }
    }

    @MainActor
    func testOfflineStatusSurvivesRestartAndHasNoSessionAction() throws {
        let suite = "AstationTests.HostMessagingHistory." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let scope = scope()
        let history = HostMessagingHistory(defaults: defaults)
        XCTAssertNil(history.last(in: scope))
        let observed = HostMessagingObservation(state: .paused, observedAt: Date(timeIntervalSince1970: 1000))
        history.record(observed, in: scope)
        history.record(.init(state: .enabled, observedAt: Date(timeIntervalSince1970: 900)), in: scope)
        let reopened = HostMessagingHistory(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let saved = try XCTUnwrap(reopened.last(in: scope))
        XCTAssertEqual(saved, observed)
        let support = HostSenderAccessWindowController.SessionSupport.lastObserved(saved)
        XCTAssertTrue(support.message.contains("Last checked"))
        XCTAssertTrue(support.message.contains("Paused"))
        XCTAssertNil(support.actionTitle)
    }

    func testOnlyTheSameAccountStationListAndHostIdentityCanReadAnObservation() throws {
        let suite = "AstationTests.HostMessagingHistory." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let history = HostMessagingHistory(defaults: defaults)
        let value = HostMessagingObservation(state: .disabled, observedAt: Date())
        history.record(value, in: scope())
        XCTAssertEqual(history.last(in: scope()), value)
        for changed in [scope(station: "other"), scope(issuer: "other"), scope(account: "other"), scope(genesis: "other"),
                        scope(host: "other"), scope(trust: 2), scope(key: 2)] {
            XCTAssertNil(history.last(in: changed))
        }
    }

    private func scope(station: String = "station", issuer: String = "issuer", account: String = "account",
                       genesis: String = "list", host: String = "truck", trust: UInt64 = 1,
                       key: UInt8 = 1) -> HostMessagingHistory.Scope {
        HostMessagingHistory.Scope(station: station, issuer: issuer, account: account, genesis: genesis,
            host: HostInfo(hostId: host, hostTrustGen: trust, hostKey: PublicKeyData(alg: .p256, raw: Data([key]))))
    }
}
