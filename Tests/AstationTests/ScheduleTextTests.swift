import AtemClient
import XCTest
@testable import AstationRemote
@testable import Menubar

/// A schedule's words, numbers and times, and the ones chosen in its form.
@MainActor
final class ScheduleTextTests: XCTestCase {
    private let hour = ScheduleText.hour, day = ScheduleText.day
    /// January 7, 2027, 12:00.
    private let text = ScheduleText(now: at(7, 12), calendar: ScheduleHost.calendar)

    private nonisolated static func at(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        ScheduleText.date(UInt64(ScheduleHost.ms(2027, 1, day, hour, minute)))
    }

    private func info(_ fields: [String: Any] = [:]) -> ScheduleInfo { ScheduleHost.info(ScheduleHost.made(1), fields) }

    /// A time has a narrow space before AM and PM.
    private func plain(_ words: String?) -> String? { words?.replacingOccurrences(of: "\u{202F}", with: " ") }

    func testIntervalsAndLengthsHaveTheirNames() {
        XCTAssertEqual([1, 4, 24, 36, 48, 168, 336, 720].map { ScheduleText.interval($0 * hour) },
            ["Every hour", "Every 4 hours", "Every day", "Every 36 hours", "Every 2 days", "Every week", "Every 2 weeks", "Every 30 days"])
        XCTAssertEqual([hour, 24 * hour, 30 * day, 60_000, 5_400_000].map(ScheduleText.span), ["1 hour", "1 day", "30 days", "1 minute", "90 minutes"])
        XCTAssertEqual(ScheduleText.repeats(info()), "Every 4 hours, 1 hour each")
        XCTAssertEqual(ScheduleText.renew(info()), "Renew for 30 days")
        XCTAssertEqual([1, 2].map(ScheduleText.waitForAgents), ["1 schedule waits for its agent", "2 schedules wait for their agents"])
    }

    func testTheDayCountsFromTheStart() {
        func day(_ date: Date, _ fields: [String: Any] = [:]) -> String { ScheduleText(now: date, calendar: ScheduleHost.calendar).day(of: info(fields)) }
        XCTAssertEqual(day(Self.at(1, 9)), "Day 1 of 30")
        XCTAssertEqual(day(Self.at(2, 8, 59)), "Day 1 of 30")
        XCTAssertEqual(day(Self.at(7, 12)), "Day 7 of 30")
        XCTAssertEqual(day(Self.at(31, 9)), "Day 30 of 30")
        XCTAssertEqual(day(Self.at(31, 9), ["ends_at": ScheduleHost.ms(2027, 3, 2, 9)]), "Day 31 of 60", "renewed")
    }

    func testWhatACardSaysInEachState() {
        func card(_ fields: [String: Any], _ text: ScheduleText? = nil) -> [String?] {
            let text = text ?? self.text, schedule = info(fields)
            return [text.pill(schedule), plain(text.when(schedule)), plain(text.line(schedule))]
        }
        let none = NSNull()
        XCTAssertEqual(card([:]), ["Every 4 hours", "Next at 1:00 PM. Day 7 of 30", nil])
        XCTAssertEqual(card(["last": ScheduleHost.run()]), ["Every 4 hours", "Next at 1:00 PM. Day 7 of 30", "9:03 AM: All 412 tests passed."])
        XCTAssertEqual(card(["next_at": ScheduleHost.ms(2027, 1, 8, 13), "last": ScheduleHost.run(1, ["answer": "\n Two failed.\nThe rest passed."])]),
            ["Every 4 hours", "Next Jan 8, 1:00 PM. Day 7 of 30", "9:03 AM:  Two failed."])
        XCTAssertEqual(card(["last": ScheduleHost.run(1, ["status": "paused", "reason": "failed", "answer": none])]).last, "9:03 AM: Paused · failed")
        XCTAssertEqual(card([:], ScheduleText(now: ScheduleText.date(UInt64(ScheduleHost.ms(2026, 12, 30, 9))), calendar: ScheduleHost.calendar)),
            ["Every 4 hours", "Starts Jan 1, 9:00 AM", nil])
        for (reason, words) in [("no agent running", "Waits: no agent is running."), ("agent not ready", "Waits: the agent isn’t ready."),
            ("agent working", "Waits: the agent is working."), ("host not ready", "Waits: the host isn’t ready.")] {
            XCTAssertEqual(card(["waits": ["due_at": ScheduleHost.ms(2027, 1, 7, 9), "reason": reason] as [String: Any]]), ["Every 4 hours", "Waits. Day 7 of 30", words])
        }
        XCTAssertEqual(card(["state": "paused", "reason": "by owner", "next_at": none]), ["Paused", "Ends Jan 31", nil])
        XCTAssertEqual(card(["state": "paused", "reason": "sender removed", "next_at": none]), ["Paused", "Ends Jan 31", ScheduleText.orphaned])
        let asks = ["asks_renewal": true, "done": 156, "failed": 2, "missed": 4] as [String: Any]
        for (day, pill) in [(28, "Ends in 3 days"), (30, "Ends tomorrow"), (31, "Ends today")] {
            XCTAssertEqual(card(asks, ScheduleText(now: Self.at(day, 8), calendar: ScheduleHost.calendar)),
                [pill, "Jan 31, 9:00 AM", "162 runs so far: 156 done, 2 failed, 4 missed."])
        }
        XCTAssertEqual(info(asks.merging(["state": "paused", "reason": "by owner", "next_at": none]) { _, new in new }).stage, .asks, "asking wins")
        XCTAssertEqual(card(["state": "ended", "ended": ScheduleHost.ended, "next_at": none]), ["Ended", "Jan 20, 9:00 AM", nil])
    }

    func testWhatItsPageSays() {
        func rows(_ fields: [String: Any]) -> [String] { text.rows(info(fields), device: { "<\($0)>" }).map { "\($0.name): \(plain($0.value)!)" } }
        XCTAssertEqual(rows(["last_missed": ["due_at": ScheduleHost.ms(2027, 1, 7, 5), "reason": "no agent running"] as [String: Any]]), ["Next run: Today, 1:00 PM",
            "Repeats: Every 4 hours, 1 hour each", "Ends: Jan 31, 9:00 AM", "So far: 34 done, 1 failed, 2 missed",
            "Last missed: Today, 5:00 AM. No agent was running"])
        XCTAssertEqual(rows(["state": "paused", "reason": "by owner", "next_at": NSNull()]).first, "Next run: None while paused")
        XCTAssertEqual(rows(["waits": ["due_at": ScheduleHost.ms(2027, 1, 7, 9), "reason": "agent working"] as [String: Any]]).first, "Next run: The agent is working")
        func ended(_ by: String) -> [String] {
            rows(["state": "ended", "ended": ["at": ScheduleHost.ms(2027, 1, 6, 17), "by": by] as [String: Any], "next_at": NSNull()])
        }
        XCTAssertEqual(ended("time").prefix(2), ["Repeats: Every 4 hours, 1 hour each", "Ended: Jan 6, 5:00 PM"])
        XCTAssertEqual(ended("member:dev-phone")[1], "Ended: Jan 6, 5:00 PM, on <dev-phone>")
        XCTAssertEqual(ScheduleText.place(info(), host: "Genie"), "Claude in Vox on Genie")
    }

    func testANewPlanStartsAsDrawn() throws {
        XCTAssertEqual(SchedulePlan.intervals.map(ScheduleText.span), ["1 hour", "4 hours", "12 hours", "1 day", "7 days"])
        XCTAssertEqual(SchedulePlan.lengths.map(ScheduleText.span), ["7 days", "30 days", "90 days"])
        var plan = SchedulePlan(hours: 4, now: Self.at(7, 12), calendar: ScheduleHost.calendar)
        XCTAssertEqual([plan.every, plan.lasts, plan.run], [4 * hour, 30 * day, 4 * hour])
        XCTAssertEqual(plan.summary, "180 runs over 30 days. You’re asked about renewing 3 days before the end.")
        XCTAssertEqual(plan.timing(of: nil), ScheduleTiming(everyMs: 4 * hour, lengthMs: 30 * day, firstAt: nil))
        XCTAssertEqual(plan.picked, Self.at(8, 9), "tomorrow morning")

        (plan.interval, plan.otherInterval, plan.otherUnit, plan.length, plan.otherLength) = (nil, "5", hour, nil, "1")
        XCTAssertEqual(plan.summary, "5 runs over 1 day. You’re asked about renewing at the last run.")
        plan.otherLength = "13"
        XCTAssertEqual(plan.summary, "63 runs over 13 days. You’re asked about renewing 1 day before the end.")
        XCTAssertNil(plan.problem(now: Self.at(7, 12)))
        for (interval, unit, length, problem) in [("", hour, "7", "It can run every 1 hour to 30 days."), ("31", day, "90", "It can run every 1 hour to 30 days."),
            ("1.5", hour, "7", "It can run every 1 hour to 30 days."), ("2", day, "0", "It can last 1 day to 90 days."),
            ("2", day, "91", "It can last 1 day to 90 days."), ("7", day, "7", "It has to run at least twice."),
            ("99999999999999999", day, "7", "It can run every 1 hour to 30 days.")] {
            (plan.otherInterval, plan.otherUnit, plan.otherLength) = (interval, unit, length)
            XCTAssertEqual(plan.problem(now: Self.at(7, 12)), problem, "\(interval) \(length)")
        }

        (plan.interval, plan.length, plan.first, plan.picked) = (day, 30 * day, .picked, Self.at(9, 9))
        XCTAssertNil(plan.problem(now: Self.at(7, 12)))
        XCTAssertEqual(plan.timing(of: nil, now: Self.at(7, 12))?.firstAt, UInt64(ScheduleHost.ms(2027, 1, 9, 9)))
        XCTAssertNil(try XCTUnwrap(plan.timing(of: nil, now: Self.at(9, 9, 1))).firstAt, "its time came meanwhile")
        for late in [Self.at(9, 9, 2), Self.at(1, 1).addingTimeInterval(-26 * 86_400)] {
            XCTAssertEqual(plan.problem(now: late), "The first run can be up to 30 days from now.")
        }
    }

    func testAChangeKeepsTheTimesUnlessTheyChange() {
        let schedule = info(["every_ms": 36 * hour, "length_ms": 45 * day, "run_ms": 2 * hour, "next_at": ScheduleHost.ms(2027, 1, 8, 9)])
        var plan = SchedulePlan(schedule, isChange: true, now: Self.at(7, 12), calendar: ScheduleHost.calendar)
        XCTAssertEqual([plan.every, plan.lasts, plan.run], [36 * hour, 45 * day, 2 * hour])
        XCTAssertEqual([plan.otherInterval, plan.otherLength], ["36", "45"])
        XCTAssertEqual(plan.first, .asPlanned)
        XCTAssertNil(plan.timing(of: schedule), "the times stay")
        plan.interval = 12 * hour
        XCTAssertEqual(plan.timing(of: schedule, now: Self.at(7, 12)), ScheduleTiming(everyMs: 12 * hour, lengthMs: 45 * day, firstAt: UInt64(ScheduleHost.ms(2027, 1, 8, 9))))
        XCTAssertEqual(plan.timing(of: info(["state": "paused", "reason": "by owner", "next_at": NSNull()])),
            ScheduleTiming(everyMs: 12 * hour, lengthMs: 45 * day, firstAt: nil), "without a next run it starts now")
        plan = SchedulePlan(schedule, isChange: true)
        plan.first = .now
        XCTAssertEqual(plan.timing(of: schedule), ScheduleTiming(everyMs: 36 * hour, lengthMs: 45 * day, firstAt: nil), "anew, with the same times")
        XCTAssertEqual(SchedulePlan(schedule, isChange: false).first, .now, "started again")
    }

    func testALongTextIsCutAndNamed() {
        XCTAssertEqual(ScheduleText.shown("Run the tests."), "Run the tests.")
        XCTAssertEqual(ScheduleText.shown(String(repeating: "é", count: 128)).last, "…")
        XCTAssertEqual(ScheduleText.quote("Run the tests."), "“Run the tests.”")
        XCTAssertEqual(ScheduleText.quote("Look at the open pull requests of this repository and say which of them can be merged"),
            "“Look at the open pull requests of this repository and say…”")
    }
}
