import XCTest
@testable import Menubar

final class TextStepsTests: XCTestCase {
    func testTheOwnWordsStayWithTheLatestFive() {
        var steps = TextSteps(own: "own")
        for number in 1...7 { steps.keep("\(number)") }
        XCTAssertEqual(steps.all, ["own", "3", "4", "5", "6", "7"])
        var text = "7"
        for expected in ["6", "5", "4", "3", "own"] { text = steps.back(from: text); XCTAssertEqual(text, expected) }
        XCTAssertFalse(steps.canGoBack(from: text)); XCTAssertTrue(steps.canGoForward(from: text))
    }

    func testWhatOneChangedByHandIsAStepToo() {
        var steps = TextSteps(own: "own")
        XCTAssertFalse(steps.canGoBack(from: "own"))
        steps.keep("polished")
        XCTAssertTrue(steps.canGoBack(from: "polished, changed")); XCTAssertFalse(steps.canGoForward(from: "polished, changed"))
        XCTAssertEqual(steps.back(from: "polished, changed"), "polished")
        XCTAssertEqual(steps.forward(from: "polished"), "polished, changed")
        XCTAssertEqual(steps.back(from: "polished, changed"), "polished")
        steps.keep("polished"); steps.keep("translated")
        XCTAssertEqual(steps.all, ["own", "polished", "translated"], "A new text takes the place of what one went back from")
    }

    func testTheSystemsOwnUndoLeadsToTheTextBeforeOrAfter() {
        var steps = TextSteps(own: "own")
        steps.keep("polished")
        XCTAssertFalse(steps.canGoBack(from: "own")); XCTAssertTrue(steps.canGoForward(from: "own"))
        XCTAssertEqual(steps.forward(from: "own"), "polished")
        steps.keep("translated")
        XCTAssertFalse(steps.canGoBack(from: "own"), "Two undos in a row")
        XCTAssertEqual(steps.forward(from: "own"), "polished"); XCTAssertEqual(steps.all.count, 3)
    }

    func testTheLanguagesAreThePhones() throws {
        let phones = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../mobile/lib/src/rewrite.dart"), encoding: .utf8)
        for language in TranslationLanguage.allCases {
            XCTAssertTrue(phones.contains("'\(language.rawValue)': '\(language.name)'"), language.rawValue)
        }
    }
}
