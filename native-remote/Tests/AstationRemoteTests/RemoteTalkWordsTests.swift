import Foundation
import XCTest
@testable import AstationRemote

final class RemoteTalkWordsTests: XCTestCase {
    func testAMessageInOnePart() {
        var words = RemoteTalkWords()
        XCTAssertEqual(words.add(said("user", 1, "哪")[0]), .words(.user, turn: 1, "哪"))
        XCTAssertEqual(words.add(said("assistant", 1, "Two tests fail.")[0]), .words(.voice, turn: 1, "Two tests fail."))
    }

    func testPartsOutOfOrder() {
        var words = RemoteTalkWords()
        let parts = said("assistant", 2, "屏幕旋转测试主要检查应用在设备从纵向切换到横向时", parts: 4)
        XCTAssertNil(words.add(parts[2]))
        XCTAssertNil(words.add(parts[0]))
        // The same part again doesn't make it whole.
        XCTAssertNil(words.add(parts[0]))
        XCTAssertNil(words.add(parts[3]))
        XCTAssertEqual(words.add(parts[1]), .words(.voice, turn: 2, "屏幕旋转测试主要检查应用在设备从纵向切换到横向时"))
    }

    func testAMissingPartLosesOnlyItsOwnMessage() {
        var words = RemoteTalkWords()
        let broken = said("user", 1, "The first words, never whole", parts: 3)
        XCTAssertNil(words.add(broken[0]))
        XCTAssertNil(words.add(broken[1]))
        XCTAssertEqual(words.add(said("user", 1, "The first words, whole now")[0]), .words(.user, turn: 1, "The first words, whole now"))
        // Nor do such messages pile up: by the time its last part comes, it is gone.
        for turn in 2...9 { XCTAssertNil(words.add(said("user", turn, "Another broken one", parts: 2)[0])) }
        XCTAssertNil(words.add(broken[2]))
    }

    func testTwoTurnsAtOnce() {
        var words = RemoteTalkWords()
        let first = said("user", 1, "Is it tested?", parts: 2), second = said("user", 2, "And on the phones?", parts: 2)
        XCTAssertNil(words.add(first[0]))
        XCTAssertNil(words.add(second[0]))
        XCTAssertEqual(words.add(second[1]), .words(.user, turn: 2, "And on the phones?"))
        XCTAssertEqual(words.add(first[1]), .words(.user, turn: 1, "Is it tested?"))
    }

    func testAnEarlierTextThatComesLateDoesNotReplaceTheNewer() {
        var words = RemoteTalkWords()
        XCTAssertEqual(words.add(said("user", 3, "那个，让 Claude 先", at: 200)[0]), .words(.user, turn: 3, "那个，让 Claude 先"))
        XCTAssertNil(words.add(said("user", 3, "那个", at: 100)[0]))
        XCTAssertEqual(words.add(said("user", 3, "那个。让 Claude 先 transcribe 一下", at: 300)[0]), .words(.user, turn: 3, "那个。让 Claude 先 transcribe 一下"))
        XCTAssertEqual(words.add(said("assistant", 3, "好的，", at: 100)[0]), .words(.voice, turn: 3, "好的，"))
    }

    func testWhetherTheVoiceSpeaks() {
        var words = RemoteTalkWords()
        XCTAssertEqual(words.add(chunks(["object": "message.state", "state": "speaking", "turn_id": 1])[0]), .speaking(true))
        XCTAssertEqual(words.add(chunks(["object": "message.state", "state": "silent", "turn_id": 1])[0]), .speaking(false))
    }

    func testWhatIsLeftOut() {
        var words = RemoteTalkWords()
        XCTAssertNil(words.add(said("user", 1, " ")[0]))
        XCTAssertNil(words.add(said("user", 1, "[Claude answered] yes, send it")[0]), "the app's own news isn't the user's words")
        XCTAssertNil(words.add(chunks(["object": "message.metrics", "latency_ms": 12])[0]))
        for broken in ["", "a|1|1", "a|0|1|e30=", "a|2|1|e30=", "a|1|???|e30=", "a|1|999999|e30=", "a|1|1|no base64", "a|1|1|e30="] {
            XCTAssertNil(words.add(Data(broken.utf8)), broken)
        }
        XCTAssertNil(words.add(Data([0xff, 0xfe, 0x7c])))
    }
}

/// A message as Agora sends it.
func said(_ who: String, _ turn: Int, _ text: String, at time: Int = 0, parts: Int = 1) -> [Data] {
    chunks(["object": "\(who).transcription", "turn_id": turn, "text": text, "send_ts": time, "final": false], parts: parts)
}

func chunks(_ message: [String: Any], parts: Int = 1) -> [Data] {
    let text = try! JSONSerialization.data(withJSONObject: message).base64EncodedString()
    let id = UUID().uuidString.prefix(8), size = (text.count + parts - 1) / parts
    return (0..<parts).map { part in Data("\(id)|\(part + 1)|\(parts)|\(text.dropFirst(part * size).prefix(size))".utf8) }
}
