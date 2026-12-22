import Foundation
import XCTest
@testable import AstationRemote

@MainActor
final class RemoteHostPresenceTests: XCTestCase {
    func testStatusFollowsTheSessionThenPresence() {
        typealias Case = (open: Bool, opening: Bool, failed: Bool, present: Bool?, status: RemoteHostStatus?)
        let cases: [Case] = [
            (true, false, false, false, .connected),
            (true, true, true, false, .connected),
            (false, true, true, false, .connecting),
            (false, true, false, true, .connecting),
            (false, false, true, true, .disconnected),
            (false, false, false, true, .available),
            (false, false, true, false, .offline),
            (false, false, false, false, .offline),
            (true, false, false, nil, .connected),
            (false, true, false, nil, .connecting),
            (false, false, true, nil, nil),
            (false, false, false, nil, nil)
        ]
        for row in cases {
            XCTAssertEqual(RemoteHostStatus(open: row.open, opening: row.opening, failed: row.failed, present: row.present),
                row.status, "\(row)")
        }
        XCTAssertEqual(RemoteHostStatus.allCases.map(\.rawValue), ["connected", "connecting", "disconnected", "available", "offline"])
    }

    func testAnAnswerLastsSixtySecondsFromItsAskThroughFailedPolls() async {
        var time: UInt64 = 1_000_000
        var replies: [Set<String>] = [["genie"]]
        var reads = 0
        var changes = 0
        let presence = RemoteHostPresence(read: {
            reads += 1
            time += 400
            guard !replies.isEmpty else { throw RemoteRecoveryTransportError.unavailable }
            return replies.removeFirst()
        }, changed: { changes += 1 }, now: { time })

        XCTAssertNil(presence.present("genie"), "no answer yet: unknown, not absent")
        var delay = await presence.poll()
        XCTAssertEqual(presence.present("genie"), true)
        XCTAssertEqual(presence.present("truck"), false)
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(delay, 14_600)

        time += 5_000
        delay = await presence.poll()
        XCTAssertEqual(reads, 1, "a poll under 15 s after the last ask doesn't ask")
        XCTAssertEqual(delay, 9_600)

        for (at, wait) in [(1_020_000, 14_600), (1_050_000, 9_600)] as [(UInt64, UInt64)] {
            time = at
            delay = await presence.poll()
            XCTAssertEqual(presence.present("genie"), true, "a failed poll keeps the answer")
            XCTAssertEqual(delay, wait, "the poller wakes when the answer asked at 1_000_000 lapses")
        }
        XCTAssertEqual(reads, 3)
        XCTAssertEqual(changes, 1)
        time += delay
        XCTAssertEqual(time, 1_060_000)
        XCTAssertEqual(presence.present("genie"), false, "after failed asks, a lapsed answer leaves no host present")
        delay = await presence.poll()
        XCTAssertEqual(reads, 3, "waking for the lapse doesn't ask early")
        XCTAssertEqual(changes, 2, "the lapse is announced")
        XCTAssertEqual(delay, 5_000)
    }

    func testOnlyAChangeInTheHostsPresentIsAnnounced() async {
        var time: UInt64 = 0
        var replies: [Set<String>] = [["a", "b"], ["b", "a"], ["b"], [], []]
        var changes = 0
        let presence = RemoteHostPresence(read: { replies.removeFirst() }, changed: { changes += 1 }, now: { time })
        var counts: [Int] = []
        for _ in 0..<5 {
            await presence.poll()
            counts.append(changes)
            time += RemoteHostPresence.pollInterval
        }
        XCTAssertEqual(counts, [1, 1, 2, 3, 3])
        XCTAssertEqual(presence.present("b"), false)
    }

    func testAFailedFirstAskIsAnnouncedAsNoHostPresent() async {
        var changes = 0
        let presence = RemoteHostPresence(read: { throw RemoteRecoveryTransportError.unavailable },
            changed: { changes += 1 }, now: { 0 })
        XCTAssertNil(presence.present("genie"))
        await presence.poll()
        XCTAssertEqual(presence.present("genie"), false)
        XCTAssertEqual(changes, 1, "unknown to absent is a change, though no host was present either way")
    }

    func testALapsedAnswerAfterASuccessfulAskIsUnknownUntilTheNextAnswer() async {
        var time: UInt64 = 0
        var replies: [Set<String>] = [["genie"], ["genie"]]
        var changes = 0
        let presence = RemoteHostPresence(read: { replies.removeFirst() }, changed: { changes += 1 }, now: { time })
        await presence.poll()
        XCTAssertEqual(presence.present("genie"), true)
        // The list closed and polling stopped; it reopens after the answer lapsed.
        time += RemoteHostPresence.answerLifetime
        XCTAssertNil(presence.present("genie"), "a list reopened later shows no status, not Offline")
        XCTAssertNil(presence.present("truck"))
        await presence.poll()
        XCTAssertEqual(presence.present("genie"), true)
        XCTAssertEqual(presence.present("truck"), false)
        XCTAssertEqual(changes, 3, "known, unknown at the lapse, known again")
    }

    func testAnEmptyAnswerNeverWakesTheLoopEarly() async {
        var time: UInt64 = 0
        let presence = RemoteHostPresence(read: { [] }, changed: {}, now: { time })
        let delay = await presence.poll()
        XCTAssertEqual(delay, RemoteHostPresence.pollInterval)
        time += 59_900
        let late = await presence.poll()
        XCTAssertEqual(late, RemoteHostPresence.pollInterval)
    }

    func testStoppingKeepsAnAnswerAlreadyOnItsWay() async {
        var release: CheckedContinuation<Void, Never>?
        var changes = 0
        let presence = RemoteHostPresence(read: {
            await withCheckedContinuation { release = $0 }
            return ["genie"]
        }, changed: { changes += 1 }, now: { 0 })
        presence.start()
        XCTAssertTrue(presence.isPolling)
        while release == nil { await Task.yield() }
        presence.stop()
        XCTAssertFalse(presence.isPolling)
        release?.resume()
        while changes == 0 { await Task.yield() }
        XCTAssertEqual(presence.present("genie"), true)
    }

    func testPollingRunsUntilStopped() async throws {
        var time: UInt64 = 0
        var reads = 0
        var pauses: [UInt64] = []
        let presence = RemoteHostPresence(read: { reads += 1; return [] }, changed: {}, now: { time }, pause: { delay in
            pauses.append(delay)
            time += delay
            await Task.yield()
        })
        presence.start()
        presence.start()
        while reads < 3 { await Task.yield() }
        presence.stop()
        let stopped = reads
        for _ in 0..<20 { await Task.yield() }
        XCTAssertLessThanOrEqual(reads, stopped + 1)
        XCTAssertEqual(Set(pauses.prefix(2)), [RemoteHostPresence.pollInterval], "one loop, one ask per 15 s")
    }
}
