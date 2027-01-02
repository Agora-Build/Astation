import AtemClient
import Foundation
import XCTest
@testable import AstationRemote

final class RemoteAgentTasksTests: XCTestCase {
    private let host = RemoteWorkHost(account: "acct-test-1", device: "host-a", trust: 1)
    private var defaults: UserDefaults!
    private var suite = ""

    override func setUpWithError() throws {
        suite = "agent-tasks-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() { defaults.removePersistentDomain(forName: suite) }

    @MainActor
    private func tasks(_ host: RemoteWorkHost? = nil) -> RemoteAgentTasks {
        RemoteAgentTasks(host: host ?? self.host, defaults: defaults)
    }

    private func entry(_ id: String, seq: UInt64 = 1, kind: ItemKind = .task, from: String = "host:host-b",
                       to: ActivityTo = .host(hostId: "host-a", sessions: ["ses-1"]), status: ItemStatus = .delivered,
                       n: UInt64 = 1, created: UInt64 = 100) -> ActivityEntry {
        ActivityEntry(seq: seq, id: id, kind: kind, groupId: nil, scheduleId: nil, from: ActivityFrom(sender: from, session: nil), to: to,
            status: status, reason: nil, n: n, createdAt: created, changedAt: created)
    }

    @MainActor
    private func ids(_ tasks: RemoteAgentTasks, _ session: String = "ses-1") -> [String] {
        tasks.presentation(session: session, device: "phone-1").compactMap { $0["id"] as? String }
    }

    @MainActor
    func testAnAgentsTasksAreTheHostsEntriesForItsSessionNewestFirst() {
        let tasks = tasks()
        tasks.take(entry("older", created: 100))
        tasks.take(entry("newer", created: 200))
        tasks.take(entry("another agent's", to: .host(hostId: "host-a", sessions: ["ses-2"])))
        tasks.take(entry("another host's", to: .host(hostId: "host-b", sessions: ["ses-1"])))
        tasks.take(entry("a message", kind: .message))
        tasks.take(entry("to the people", to: .astation))
        XCTAssertEqual(ids(tasks), ["newer", "older"])
        XCTAssertEqual(ids(tasks, "ses-2"), ["another agent's"])
        XCTAssertEqual(tasks.presentation(session: "ses-1", device: "phone-1").last as NSDictionary?,
            ["id": "older", "kind": "task", "from": "host:host-b", "host": "host-a", "status": "delivered", "n": 1,
             "createdAt": 100] as NSDictionary)

        for index in 0..<40 { tasks.take(entry("many \(index)", created: UInt64(1_000 + index))) }
        XCTAssertEqual(ids(tasks).count, 32)
        XCTAssertEqual(ids(tasks).first, "many 39")
    }

    @MainActor
    func testTheNewerOfTwoStatesIsKept() throws {
        let tasks = tasks()
        func status() -> String? { tasks.presentation(session: "ses-1", device: "phone-1").first?["status"] as? String }
        tasks.take(entry("t", seq: 5, status: .working, n: 3))
        tasks.take(entry("t", seq: 6, status: .delivered, n: 2))
        XCTAssertEqual(status(), "working")
        tasks.take(ItemInfo(id: "t", kind: .task, status: .paused, reason: nil, n: 4, at: 300, content: nil))
        XCTAssertEqual(status(), "paused")
        tasks.take(entry("t", seq: 7, to: .host(hostId: "host-a", sessions: []), status: .cancelled, n: 5))
        XCTAssertEqual(status(), "cancelled", "still this agent's, though its entry names none")
        tasks.take(ItemInfo(id: "unknown", kind: .task, status: .working, reason: nil, n: 1, at: 300, content: nil))
        XCTAssertFalse(tasks.lists("unknown"), "an answer doesn't say whose task it is")
    }

    @MainActor
    func testOnlyASentTaskHasItsWordsAndTheyAreNotSaved() throws {
        let tasks = tasks()
        tasks.sent(entry("mine", seq: 0, from: "member:phone-1", status: .sent, n: 0), words: "Count the files")
        tasks.take(entry("theirs", from: "member:phone-2", created: 50))
        XCTAssertEqual(tasks.unfinished, ["mine"])
        var rows = tasks.presentation(session: "ses-1", device: "phone-1")
        XCTAssertEqual(rows.map { $0["prompt"] as? String }, ["Count the files", nil])
        XCTAssertEqual(rows.map { $0["mine"] as? Bool }, [true, nil])
        XCTAssertEqual(rows[0]["status"] as? String, "sent")

        tasks.take(entry("mine", seq: 9, from: "member:phone-1", status: .completed, n: 4))
        rows = tasks.presentation(session: "ses-1", device: "phone-1")
        XCTAssertEqual(rows[0]["status"] as? String, "completed")
        XCTAssertEqual(rows[0]["prompt"] as? String, "Count the files", "the host's entry has no text")
        XCTAssertEqual(tasks.unfinished, [])
        XCTAssertTrue(tasks.hide("mine"))
        XCTAssertFalse(String(describing: defaults.persistentDomain(forName: suite)).contains("Count"))
    }

    @MainActor
    func testADeletedTaskStaysHiddenUntilItsHostNoLongerListsIt() {
        var tasks = tasks()
        tasks.take(entry("running", status: .working))
        tasks.take(entry("completed", status: .completed))
        tasks.take(entry("cancelled", status: .cancelled))
        XCTAssertFalse(tasks.hide("running"))
        XCTAssertFalse(tasks.hide("unknown"))
        XCTAssertTrue(tasks.hide("completed"))
        XCTAssertTrue(tasks.hide("cancelled"))
        XCTAssertEqual(ids(tasks), ["running"])

        // The next run of the app.
        tasks = self.tasks()
        tasks.take(entry("completed", status: .completed))
        XCTAssertEqual(ids(tasks), [])
        XCTAssertEqual(defaults.stringArray(forKey: "mobile.hidden-tasks.acct-test-1.host-a"), ["cancelled", "completed"])
        tasks.readAll()
        XCTAssertEqual(defaults.stringArray(forKey: "mobile.hidden-tasks.acct-test-1.host-a"), ["completed"])

        let other = self.tasks(RemoteWorkHost(account: "acct-test-1", device: "host-b", trust: 1))
        other.take(entry("completed", to: .host(hostId: "host-b", sessions: ["ses-1"]), status: .completed))
        XCTAssertEqual(ids(other), ["completed"], "each host has its own")
    }
}
