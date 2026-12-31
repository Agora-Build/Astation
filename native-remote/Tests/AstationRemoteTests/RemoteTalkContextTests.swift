import Foundation
import XCTest
@testable import AstationRemote

final class RemoteTalkContextTests: XCTestCase {
    private let utc = TimeZone(identifier: "UTC")!

    func testReadsInOrderWithToolsAndFilesByName() {
        let context = context([
            .init(fromAgent: false, at: Date(timeIntervalSince1970: 60), text: "Fix the sign-in page", files: ["error.png"]),
            .init(fromAgent: true, at: Date(timeIntervalSince1970: 120), text: "Fixed.\nTests pass.",
                  tools: [.init("Bash", "npm test\nsecond line of the command")]),
            .init(fromAgent: true, at: nil, text: "Anything else?"),
        ])
        XCTAssertEqual(context.about(timeZone: utc), """
            Agent: Claude
            Chat: Portal
            Group: Website
            Repo: Agora-Build/Portal
            Host: Genie
            Status: Ready

            [The user, 1970-01-01 00:01]
            Fix the sign-in page
            File: error.png

            [Claude, 1970-01-01 00:02]
            Fixed.
            Tests pass.
            Tool Bash: npm test

            [Claude]
            Anything else?
            """)
    }

    func testLeavesOutTheOldestMessagesOverTheLimit() {
        let messages = (0..<200).map { RemoteTalkContext.Message(fromAgent: $0 % 2 == 1, at: nil, text: "Message \($0): " + String(repeating: "检查", count: 100)) }
        let about = context(messages).about()
        XCTAssertLessThanOrEqual(about.utf8.count, RemoteTalkContext.limit)
        XCTAssertGreaterThan(about.utf8.count, RemoteTalkContext.limit - 1_000)
        XCTAssertTrue(about.contains("(Earlier messages are left out.)"))
        XCTAssertFalse(about.contains("Message 0:"))
        let first = about.range(of: "Message 198:")!, last = about.range(of: "Message 199:")!
        XCTAssertLessThan(first.lowerBound, last.lowerBound)
    }

    func testAVeryLongNewestMessageIsCut() {
        let long = context([.init(fromAgent: false, at: nil, text: "Earlier"), .init(fromAgent: true, at: nil, text: String(repeating: "检", count: 40_000))])
        let about = long.about()
        XCTAssertLessThanOrEqual(about.utf8.count, RemoteTalkContext.limit)
        XCTAssertGreaterThan(about.utf8.count, RemoteTalkContext.limit - 10)
        XCTAssertTrue(about.hasSuffix("检…"))
        XCTAssertFalse(about.contains("Earlier\n"))
    }

    func testEarlierDiscussionsStandBeforeTheChat() {
        var context = context([.init(fromAgent: true, at: nil, text: "Done.")])
        context.earlier = [.init(user: "Is it\ntested?", voice: "Not yet."), .init(user: "Then test it.", voice: "")]
        XCTAssertTrue(context.about().hasSuffix("""
            Status: Ready

            What was said in earlier discussions, which the user loaded:
            - The user: Is it tested?
              You: Not yet.
            - The user: Then test it.
              You:\u{20}

            [Claude]
            Done.
            """), context.about())
    }

    func testTheNewestRoundsThatFitAreKept() {
        let rounds = (0..<60).map { RemoteTalkRound(user: "Round \($0)", voice: String(repeating: "检", count: 700)) }
        let kept = RemoteTalkRound.fitting(rounds)
        XCTAssertEqual(kept.last, rounds.last)
        XCTAssertEqual(kept, Array(rounds.suffix(kept.count)))
        XCTAssertTrue((5..<8).contains(kept.count), "\(kept.count)")
        var context = context([.init(fromAgent: true, at: nil, text: String(repeating: "x", count: 60_000))])
        context.earlier = kept
        XCTAssertLessThanOrEqual(context.about().utf8.count, RemoteTalkContext.limit)
        XCTAssertTrue(context.about().contains("Round 59"))
    }

    func testAnEmptyChatAndNames() {
        var empty = context([])
        (empty.group, empty.repo, empty.host) = (nil, nil, "Genie\nStatus: Ready")
        XCTAssertEqual(empty.about(), "Agent: Claude\nChat: Portal\nHost: Genie\nStatus: Ready")
        XCTAssertNil(empty.latest)
    }

    private func context(_ messages: [RemoteTalkContext.Message]) -> RemoteTalkContext {
        RemoteTalkContext(agent: "Claude", chat: "Portal", group: "Website", repo: "Agora-Build/Portal", host: "Genie", status: "Ready", messages: messages)
    }
}
