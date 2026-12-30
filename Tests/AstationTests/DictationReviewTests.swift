import AppKit
import AstationRemote
import Carbon.HIToolbox
import XCTest
@testable import Menubar

private final class ReviewTarget: DictationTextTarget {
    var inserted: [String] = []
    func insert(_ text: String) { inserted.append(text) }
}

private actor SlowPolish {
    private(set) var asked: [String] = []
    private var waiting: [CheckedContinuation<String, Error>] = []
    func polish(_ text: String) async throws -> String {
        asked.append(text)
        return try await withCheckedThrowingContinuation { waiting.append($0) }
    }
    func finish(_ result: Result<String, Error>) { waiting.removeFirst().resume(with: result) }
}

@MainActor
final class DictationReviewTests: XCTestCase {
    private var field: ReviewTarget? = ReviewTarget()
    private let model = SlowPolish()
    private let translator = SlowPolish()
    private var translations: [RemoteAIAsk] = []
    private var menu: NSMenu?
    private var dictation: VoiceDictationManager!
    private var review: DictationReviewController!

    override func setUp() async throws {
        _ = NSApplication.shared
        let suite = "astation-review-test-\(UUID())", storage = UserDefaults(suiteName: suite)!
        addTeardownBlock { storage.removePersistentDomain(forName: suite) }
        let captions = AudioTranscriptionManager(recorder: AudioRecordingManager(defaults: storage), defaults: storage)
        dictation = VoiceDictationManager(transcription: captions, showStatus: { _ in }, defaults: storage,
            polish: { [model] text, _ in try await model.polish(text) },
            captureTextTarget: { [unowned self] in if let field { return field }; throw DictationTextBox.none })
        choose { $0.provider = .localServer }
        review = DictationReviewController(dictation: dictation, shortcut: { "⌃V" }, showWindow: false, defaults: storage, askAI: { [unowned self] in
            translations.append($0)
            return try await translator.polish($0.message)
        })
        review.popUp = { [unowned self] menu, _ in self.menu = menu }
    }
    private func choose(_ change: (inout DictationSettings) -> Void) {
        var settings = dictation.settings; change(&settings); dictation.updateSettings(settings)
    }
    private func say(_ text: String, raw: String? = nil, problem: String? = nil) {
        dictation.review?(DictationWords(text: text, raw: raw ?? text, problem: problem))
    }
    private func press(_ selector: Selector) { _ = review.textView(review.textView, doCommandBy: selector) }
    private func settle() async throws { try await Task.sleep(nanoseconds: 250_000_000) }
    private func until(_ done: () async -> Bool) async throws {
        for _ in 0..<200 { if await done() { return }; try await Task.sleep(nanoseconds: 10_000_000) }
        XCTFail("Didn't settle")
    }

    func testEditedWordsGoIntoTheBoxOnReturn() async throws {
        say("open the red me file")
        XCTAssertTrue(dictation.isReviewing)
        XCTAssertEqual(review.textView.string, "open the red me file")
        XCTAssertTrue(field!.inserted.isEmpty, "Nothing is typed before Return")
        review.textView.insertText("README", replacementRange: NSRange(location: 9, length: 6))
        press(#selector(NSResponder.insertNewline(_:)))
        XCTAssertFalse(dictation.isReviewing, "The window is gone before the words are typed")
        try await settle()
        XCTAssertEqual(field!.inserted, ["open the README file"])
        XCTAssertEqual(dictation.lastDictationText, "open the README file")
        XCTAssertEqual(review.textView.string, "")
    }

    func testEscapeDropsTheWords() async throws {
        say("never mind")
        press(#selector(NSResponder.cancelOperation(_:)))
        try await settle()
        XCTAssertFalse(dictation.isReviewing); XCTAssertEqual(review.textView.string, "")
        XCTAssertTrue(field!.inserted.isEmpty)
    }

    func testMoreWordsJoinAtTheCursorAndReplaceTheSelection() {
        say("Push the branch"); say("to origin.")
        XCTAssertEqual(review.textView.string, "Push the branch to origin.")
        review.textView.setSelectedRange(NSRange(location: 9, length: 6))
        say("tag")
        XCTAssertEqual(review.textView.string, "Push the tag to origin.")
        review.cancel()
        say("你好"); say("世界")
        XCTAssertEqual(review.textView.string, "你好世界", "Chinese takes no spaces")
        review.cancel()
        say("un café"); say("au lait"); say(", merci")
        XCTAssertEqual(review.textView.string, "un café au lait, merci")
        review.textView.setSelectedRange(NSRange(location: 3, length: 0))
        say("bon")
        XCTAssertEqual(review.textView.string, "un bon café au lait, merci")
    }

    func testWordsSaidWhileOthersAreTypedWaitForThem() async throws {
        say("first")
        review.insert()
        say("second")
        XCTAssertFalse(dictation.isReviewing, "The box keeps the keyboard until the words are in")
        try await settle()
        XCTAssertEqual(field!.inserted, ["first"])
        XCTAssertTrue(dictation.isReviewing); XCTAssertEqual(review.textView.string, "second")
    }

    func testUndoDoesNotBringBackSentWords() async throws {
        say("sent already"); review.insert(); try await settle()
        say("new words")
        for _ in 0..<5 { review.textView.undoManager?.undo() }
        XCTAssertFalse(review.textView.string.contains("sent"), review.textView.string)
    }

    func testPolishCanBeTakenBack() async throws {
        say("um push it")
        review.polishKnob.performClick(nil)
        XCTAssertTrue(review.isWorking); XCTAssertFalse(review.insertButton.isEnabled); XCTAssertFalse(review.textView.isEditable)
        press(#selector(NSResponder.insertNewline(_:)))
        XCTAssertTrue(dictation.isReviewing, "Return waits for the model")
        try await until { await model.asked == ["um push it"] }
        await model.finish(.success("Push it."))
        try await until { !review.isWorking }
        XCTAssertEqual(review.textView.string, "Push it."); XCTAssertTrue(review.textView.isEditable)
        XCTAssertTrue(dictation.settings.polishing)
        review.polishKnob.performClick(nil)
        XCTAssertEqual(review.textView.string, "um push it"); XCTAssertFalse(dictation.settings.polishing)
    }

    func testWordsPolishedBeforeTheWindowOpenedCanBeTakenBackToo() {
        dictation.setPolishing(true)
        say("Push it.", raw: "um push it")
        XCTAssertEqual(review.polishKnob.state, .on)
        say("Then tag it.", raw: "then uh tag it")
        XCTAssertEqual(review.textView.string, "Push it. Then tag it.")
        review.polishKnob.performClick(nil)
        XCTAssertEqual(review.textView.string, "um push it then uh tag it")
    }

    func testWordsSaidWhilePolishingArePolishedToo() async throws {
        say("um push it")
        review.polishKnob.performClick(nil)
        try await until { await model.asked.count == 1 }
        say("and tag it")
        try await until { await model.asked == ["um push it", "um push it and tag it"] }
        await model.finish(.success("Push it.")); await model.finish(.success("Push it and tag it."))
        try await until { !review.isWorking }
        XCTAssertEqual(review.textView.string, "Push it and tag it.")
    }

    func testAFailedPolishKeepsTheWordsAndSaysWhy() async throws {
        say("um push it")
        review.polishKnob.performClick(nil)
        try await until { await !model.asked.isEmpty }
        await model.finish(.failure(DictationError.message("The model isn't running.")))
        try await until { !review.isWorking }
        XCTAssertEqual(review.textView.string, "um push it"); XCTAssertEqual(review.status.stringValue, "The model isn't running.")
        XCTAssertTrue(review.insertButton.isEnabled)
    }

    func testALateAnswerIsIgnoredOnceTheWindowIsClosed() async throws {
        say("um push it")
        review.polishKnob.performClick(nil)
        try await until { await !model.asked.isEmpty }
        review.cancel()
        say("something else")
        await model.finish(.success("Push it."))
        try await settle()
        XCTAssertEqual(review.textView.string, "something else")
    }

    func testTheWindowComesBackWhenNoBoxTakesTheWords() async throws {
        field = nil
        say("hello")
        press(#selector(NSResponder.insertNewline(_:)))
        try await settle()
        XCTAssertTrue(dictation.isReviewing); XCTAssertEqual(review.textView.string, "hello")
        XCTAssertTrue(review.status.stringValue.hasPrefix("Click in a text box"), review.status.stringValue)
        field = ReviewTarget()
        press(#selector(NSResponder.insertNewline(_:)))
        try await settle()
        XCTAssertEqual(field!.inserted, ["hello"]); XCTAssertFalse(dictation.isReviewing)
    }

    func testTheWindowGrowsWithTheWords() {
        say("short")
        let height = review.panel!.frame.height
        say(String(repeating: "a longer sentence ", count: 30))
        XCTAssertGreaterThan(review.panel!.frame.height, height + 100)
        say(String(repeating: "a longer sentence ", count: 300))
        XCTAssertLessThanOrEqual(review.panel!.frame.height, (review.panel!.screen?.visibleFrame.height ?? 800) * 0.6)
        XCTAssertGreaterThan(review.textView.frame.height, review.panel!.frame.height, "The rest scrolls")
    }

    func testCommandKeysWorkWhileAnotherAppHasTheMenuBar() throws {
        say("one two")
        func command(_ key: String, _ code: Int, shift: Bool = false) throws -> Bool {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: shift ? [.command, .shift] : .command,
                timestamp: 0, windowNumber: 0, context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: UInt16(code)))
            return review.textView.performKeyEquivalent(with: event)
        }
        XCTAssertTrue(try command("a", kVK_ANSI_A))
        XCTAssertEqual(review.textView.selectedRange(), NSRange(location: 0, length: 7))
        review.textView.insertText("three", replacementRange: review.textView.selectedRange())
        XCTAssertTrue(try command("z", kVK_ANSI_Z))
        XCTAssertNotEqual(review.textView.string, "three")
    }

    private func pick(_ language: String) throws {
        let menu = try XCTUnwrap(menu)
        menu.performActionForItem(at: menu.indexOfItem(withTitle: language))
        self.menu = nil
    }
    private func translated(_ text: String) async throws {
        try await until { await !translator.asked.isEmpty && review.isWorking }
        try await Task.sleep(nanoseconds: 20_000_000)
        await translator.finish(.success(text))
        try await until { !review.isWorking }
    }

    func testTranslateAsksForTheLanguageOnceAndRemembersIt() async throws {
        say("push the branch")
        review.translateButton.performClick(nil)
        XCTAssertFalse(review.isWorking, "The language comes first")
        XCTAssertEqual(menu?.items.first?.title, "Translate to"); XCTAssertEqual(menu?.items.count, 16)
        try pick("日本語")
        XCTAssertEqual(review.status.stringValue, "Translating..."); XCTAssertEqual(review.translateButton.title, "To 日本語")
        XCTAssertFalse(review.insertButton.isEnabled); XCTAssertFalse(review.translateButton.isEnabled); XCTAssertFalse(review.polishKnob.isEnabled)
        try await translated("ブランチをプッシュして")
        XCTAssertEqual(review.textView.string, "ブランチをプッシュして"); XCTAssertTrue(review.polishKnob.isEnabled)
        XCTAssertEqual(translations.map(\.action), [.translate]); XCTAssertEqual(translations[0].message, "push the branch")
        XCTAssertEqual(translations[0].language, "ja")

        review.cancel(); say("and tag it")
        review.translateButton.performClick(nil)
        XCTAssertNil(menu); XCTAssertTrue(review.isWorking, "Remembered")
        try await translated("タグも付けて")
        review.translateButton.onHold()
        XCTAssertEqual(menu?.item(withTitle: "日本語")?.state, .on)
        try pick("Español")
        XCTAssertEqual(review.language, .es)
        try await translated("y etiquétalo")
        XCTAssertEqual(review.textView.string, "y etiquétalo")
    }

    func testOneCanGoBackThroughPolishAndTranslateToOnesOwnWords() async throws {
        review.language = .en
        say("呃 推送分支")
        XCTAssertFalse(review.backButton.isEnabled); XCTAssertFalse(review.forwardButton.isEnabled)
        review.translateButton.performClick(nil); try await translated("Uh, push the branch")
        review.polishKnob.performClick(nil)
        try await until { await !model.asked.isEmpty }
        await model.finish(.success("Push the branch."))
        try await until { !review.isWorking }
        review.backButton.performClick(nil); XCTAssertEqual(review.textView.string, "Uh, push the branch")
        review.backButton.performClick(nil); XCTAssertEqual(review.textView.string, "呃 推送分支")
        XCTAssertFalse(review.backButton.isEnabled)
        review.forwardButton.performClick(nil); review.forwardButton.performClick(nil)
        XCTAssertEqual(review.textView.string, "Push the branch."); XCTAssertFalse(review.forwardButton.isEnabled)
        review.textView.undoManager?.undo()
        XCTAssertTrue(review.forwardButton.isEnabled || review.backButton.isEnabled, "Command-Z doesn't lose the steps")
    }

    func testWordsSaidAfterATranslationStayWhenOneGoesBack() async throws {
        review.language = .en
        say("推送分支。"); review.translateButton.performClick(nil); try await translated("Push the branch.")
        say("And tag it.")
        XCTAssertEqual(review.textView.string, "Push the branch. And tag it.")
        review.backButton.performClick(nil)
        XCTAssertEqual(review.textView.string, "推送分支。And tag it.")
    }

    func testWordsSaidIntoTheMiddleOfATranslationStayToo() async throws {
        review.language = .en
        say("推送分支。"); review.translateButton.performClick(nil); try await translated("Push the branch.")
        review.textView.setSelectedRange(NSRange(location: 4, length: 0))
        say("then merge")
        XCTAssertEqual(review.textView.string, "Push then merge the branch.")
        review.backButton.performClick(nil)
        XCTAssertEqual(review.textView.string, "推送分支。then merge")
    }

    func testATranslationThatFailsKeepsTheWords() async throws {
        review.language = .en
        say("Push it."); review.translateButton.performClick(nil)
        try await translated("Push it.")
        XCTAssertEqual(review.status.stringValue, "This is in English already."); XCTAssertFalse(review.backButton.isEnabled)
        review.translateButton.performClick(nil)
        try await until { await translator.asked.count == 2 }
        await translator.finish(.failure(URLError(.notConnectedToInternet)))
        try await until { !review.isWorking }
        XCTAssertEqual(review.textView.string, "Push it."); XCTAssertEqual(review.status.textColor, .systemOrange)
        XCTAssertFalse(review.status.stringValue.isEmpty)
    }

    func testPictures() async throws {
        guard let folder = ProcessInfo.processInfo.environment["ASTATION_REVIEW_SNAPSHOTS"] else { return }
        func save(_ name: String) throws {
            let view = try XCTUnwrap(review.panel?.contentView)
            view.layoutSubtreeIfNeeded()
            let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
            try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: folder + "/\(name).png"))
        }
        say("um can you check why the the mac build was cancelled and uh run it again")
        try save("1-words")
        review.polishKnob.performClick(nil)
        try save("2-polishing")
        try await until { await !model.asked.isEmpty }
        await model.finish(.success("Can you check why the Mac build was cancelled, and run it again?"))
        try await until { !review.isWorking }
        try save("3-polished")
        say("Tell me when it's green. " + String(repeating: "Then read the release notes and list what still has to be tried on a real phone. ", count: 4))
        try save("4-long")
        review.cancel(); review.language = .id
        say("Can you check why the Mac build was cancelled?")
        review.translateButton.performClick(nil); try save("6-translating")
        try await translated("Bisakah kamu memeriksa mengapa build Mac dibatalkan?"); try save("7-translated")
        review.cancel(); review.language = nil; field = nil
        say("Can you check why the Mac build was cancelled?")
        review.insert(); try await settle()
        try save("5-problem")
    }
}
