@testable import AstationRemote
import SwiftUI
import XCTest
@testable import Menubar

@MainActor
final class TaskBoxTests: XCTestCase {
    @MainActor
    private final class Host {
        var isOn = true
        var checked: [String] = [], given: [String] = [], kept: [String] = []
        var every: Int?
        var found: Result<RemoteTaskCheck, Error> = .success(.init(.pass))
        var refusal: Error?
        let checking = HeldSave(), sending = HeldSave()
        var holdsCheck = false, holdsTask = false
    }

    private let asks = RemoteTaskCheck(.result, question: "A report, or a fix?", texts: ["Report it.", "Fix it."])

    private func make(limit: Duration = .seconds(10)) -> (TaskBox, Host) {
        let host = Host()
        let box = TaskBox(isOn: { host.isOn }, check: {
            host.checked.append($0)
            host.every = $1
            if host.holdsCheck { await host.checking.hold() }
            return try host.found.get()
        }, give: {
            if host.holdsTask { await host.sending.hold() }
            if let refusal = host.refusal { throw refusal }
            host.given.append("\($0) \($1)")
        }, changed: { host.kept.append($0) }, limit: limit)
        box.open("truck/one")
        return (box, host)
    }

    private func wait(_ done: () -> Bool) async {
        let end = Date().addingTimeInterval(5)
        while !done(), Date() < end { try? await Task.sleep(for: .milliseconds(5)) }
    }

    func testAClearTaskGoesAfterTheCheck() async {
        let (box, host) = make()
        box.text = "Tidy up"
        host.holdsCheck = true
        let sending = Task { await box.send() }
        await wait { host.checking.isWaiting }
        XCTAssertEqual(box.step, .checking)
        XCTAssertFalse(box.canSend)
        XCTAssertEqual([host.given, [box.text]], [[], ["Tidy up"]], "the text stays until it is sent")
        host.checking.release()
        await sending.value
        XCTAssertEqual([host.checked, host.given], [["Tidy up"], ["Tidy up 1"]])
        XCTAssertEqual([box.text, host.kept.last], ["", ""])
        XCTAssertEqual([box.failure, box.note], [nil, nil])
        XCTAssertEqual(box.step, .writing)

        box.text = " \n"
        await box.send()
        XCTAssertEqual(host.checked.count, 1)
    }

    func testAnUnclearOneWaitsForTheOwner() async {
        let (box, host) = make()
        host.found = .success(asks)
        box.text = "Look into it"
        await box.send()
        XCTAssertEqual(box.found, asks)
        XCTAssertEqual([box.text, String(host.given.count)], ["Look into it", "0"])

        box.edit()
        XCTAssertNil(box.found)
        XCTAssertEqual(box.focus, 1, "the field takes the keyboard")
        await box.send()
        XCTAssertEqual(box.found, asks)
        box.text += " now"
        XCTAssertNil(box.found, "it asked about another text")

        await box.send()
        await box.send(anyway: true)
        XCTAssertNil(box.found)
        XCTAssertEqual(host.given, ["Look into it now 1"])
        XCTAssertEqual(host.checked.count, 3)
        XCTAssertNil(box.note, "it was checked")
    }

    func testItsOwnTextIsNotCheckedAgain() async {
        let (box, host) = make()
        host.found = .success(asks)
        box.text = "Look into it"
        await box.send()
        box.use("Fix it.")
        XCTAssertNil(box.found)
        XCTAssertEqual([box.text, String(box.focus), String(host.given.count)], ["Fix it.", "1", "0"])
        await box.send()
        XCTAssertEqual([host.checked, host.given], [["Look into it"], ["Fix it. 1"]])

        box.use("Fix it.")
        box.text += " All of it."
        await box.send()
        XCTAssertEqual(host.checked, ["Look into it", "Fix it. All of it."], "changed, it is the owner's")
    }

    func testWithoutAnAnswerItGoesUnchecked() async {
        let didNot = "Sent without the check. The AI didn’t answer."
        for (error, note) in [
            (RemoteStationRefusal(code: "ai_unavailable") as Error, didNot), (RemoteStationRefusal(code: "ai_no_answer"), didNot),
            (RemoteRecoveryTransportError.invalidResponse, didNot), (URLError(.notConnectedToInternet), didNot),
            (RemoteStationRefusal(code: "ai_daily_limit"), "Sent without the check. Today’s checks are used up."),
            (RemoteStationRefusal(code: "ai_not_set_up"), nil)
        ] as [(Error, String?)] {
            let (box, host) = make()
            host.found = .failure(error)
            box.text = "Tidy up"
            await box.send()
            XCTAssertEqual(host.given, ["Tidy up 1"])
            XCTAssertEqual(box.note, note)
            box.text = "N"
            XCTAssertNil(box.note, "it is about the last one")
        }
        let (box, host) = make(limit: .milliseconds(30))
        host.holdsCheck = true
        box.text = "Tidy up"
        await box.send()
        XCTAssertEqual(host.given, ["Tidy up 1"])
        XCTAssertEqual(box.note, didNot)
        host.found = .success(asks)
        host.checking.release()
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertNil(box.found, "too late")
    }

    func testSwitchedOffNothingIsChecked() async {
        let (box, host) = make()
        host.isOn = false
        box.text = "Hello"
        await box.send()
        XCTAssertEqual([host.checked, host.given], [[], ["Hello 1"]])
        XCTAssertNil(box.note)
    }

    func testNothingGoesOnceTheFieldIsOutOfSight() async {
        for leave in [{ $0.leave() }, { $0.open("truck/two") }, { $0.open(nil) }] as [(TaskBox) -> Void] {
            let (box, host) = make()
            box.text = "Tidy up"
            host.holdsCheck = true
            let sending = Task { await box.send() }
            await wait { host.checking.isWaiting }
            leave(box)
            XCTAssertEqual(box.step, .writing)
            host.checking.release()
            await sending.value
            XCTAssertEqual([host.given, [box.text]], [[], ["Tidy up"]])
            XCTAssertNil(box.found)
        }
        // What the host gets already goes on.
        let (box, host) = make()
        box.text = "Tidy up"
        host.holdsTask = true
        let sending = Task { await box.send() }
        await wait { host.sending.isWaiting }
        box.leave()
        XCTAssertEqual(box.step, .sending)
        box.open("truck/two")
        box.text = "For the other one"
        host.sending.release()
        await sending.value
        XCTAssertEqual([host.given, [box.text]], [["Tidy up 1"], ["For the other one"]])
    }

    /// The page reads the saved text again. It isn't sent twice.
    func testATaskOnItsWayIsNotSentAgainAfterAnotherPage() async {
        for refusal in [nil, ActivityFailure.notSent] as [Error?] {
            let (box, host) = make()
            box.text = "Tidy up"
            (host.holdsTask, host.refusal) = (true, refusal)
            let sending = Task { await box.send() }
            await wait { host.sending.isWaiting }
            box.text = ""
            box.open("truck/two")
            XCTAssertEqual(box.step, .writing)
            box.text = ""
            box.open("truck/one")
            box.text = "Tidy up"
            XCTAssertEqual(box.step, .sending)
            XCTAssertFalse(box.canSend)
            host.sending.release()
            await sending.value
            XCTAssertEqual(box.step, .writing)
            XCTAssertEqual([box.text, box.failure], refusal == nil ? ["", nil] : ["Tidy up", refusal?.localizedDescription])
        }
    }

    func testAFailedOneStaysInTheField() async {
        let (box, host) = make()
        host.refusal = ActivityFailure.notSent
        box.text = "Tidy up"
        await box.send()
        XCTAssertEqual([box.text, box.failure], ["Tidy up", ActivityFailure.notSent.localizedDescription])
        host.refusal = nil
        await box.send()
        XCTAssertNil(box.failure)
        XCTAssertEqual(host.given, ["Tidy up 1"])
    }

    func testEachAgentHasItsDeadline() async {
        let (box, host) = make()
        XCTAssertEqual(box.hours, 1)
        box.hours = 24
        box.open("truck/two")
        XCTAssertEqual(box.hours, 1)
        box.hours = 4
        box.open("truck/one")
        box.text = "Tidy up"
        await box.send()
        XCTAssertEqual(host.given, ["Tidy up 24"])
    }

    /// The form has the same text, and shows what comes of its own button.
    func testAScheduleGoesFromTheForm() async {
        let (box, host) = make(), once = RemoteTaskCheck(.once, question: "What should each run do?", texts: ["Look for new ones."])
        var started: [String] = []
        func start(anyway: Bool = false) async -> Bool { await box.start(every: 4, isChecked: anyway) { started.append($0) } }
        host.found = .success(once)
        box.text = "Merge the pull request"
        var isDone = await start()
        XCTAssertFalse(isDone)
        XCTAssertEqual(box.found, once)
        XCTAssertEqual([host.every, box.isInForm ? 1 : 0], [4, 1])
        box.leaveForm()
        XCTAssertNil(box.found, "the field has no part in it")
        XCTAssertEqual(box.text, "Merge the pull request")

        isDone = await start()
        box.use("Look for new ones.")
        XCTAssertEqual([box.formFocus, box.focus], [1, 0], "the form's box takes the keyboard")
        // What is meant again and again was not checked as one task.
        host.found = .success(.init(.pass))
        await box.send()
        XCTAssertEqual(host.checked.count, 3)
        XCTAssertEqual([host.every, box.isInForm ? 1 : 0], [nil, 0])

        host.found = .success(once)
        box.text = "Merge the pull request"
        isDone = await start()
        isDone = await box.sendOnce(hours: 4)
        XCTAssertTrue(isDone)
        XCTAssertEqual([host.given.last, box.text], ["Merge the pull request 4", ""])
        XCTAssertEqual(started, [])
        box.text = "Merge the pull request"
        isDone = await start(anyway: true)
        XCTAssertTrue(isDone)
        XCTAssertEqual([started, [box.text]], [["Merge the pull request"], [""]])
    }

    func testWhatTheFieldShows() async throws {
        let (box, host) = make()
        var inChat = 0
        let page = HostedPage(TaskField(box: box, agent: "Claude") { inChat += 1 }, width: 560, height: 420)
        defer { page.close() }
        await page.wait { page.texts.contains("Send") }
        XCTAssertTrue(page.texts.contains("1 h deadline"), "\(page.texts)")

        func send(_ words: String) async {
            box.text = words
            // The button is there a moment later.
            await page.wait {
                if host.checked.last == words { return true }
                try? page.press("Send")
                return false
            }
        }
        host.found = .success(asks)
        await send("Look into it")
        await page.wait { page.texts.contains("What should come back?") }
        for text in ["A report, or a fix?", "Report it.", "Fix it.", "Edit My Text", "Send Anyway"] { XCTAssertTrue(page.texts.contains(text), text) }
        XCTAssertFalse(page.texts.contains("Send in Chat"))
        try page.press("Fix it.")
        await page.wait { !page.texts.contains("What should come back?") }
        XCTAssertEqual(box.text, "Fix it.")

        host.found = .success(.init(.goal, question: "What should get better?"))
        await send("Make it better")
        await page.wait { page.texts.contains("What should be done?") }
        try page.press("Edit My Text")
        await page.wait { !page.texts.contains("What should be done?") }

        host.found = .success(.init(.chat))
        await send("Hello")
        await page.wait { page.texts.contains("Send in Chat") }
        XCTAssertTrue(page.texts.contains("Claude can answer it in the chat. A task is for work with a result."))
        try page.press("Send in Chat")
        XCTAssertEqual(inChat, 1)
        try page.press("Send Anyway")
        await page.wait { !host.given.isEmpty }
        XCTAssertEqual(host.given, ["Hello 1"])
    }
}
