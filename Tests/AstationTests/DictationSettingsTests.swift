import XCTest
@testable import Menubar

final class DictationSettingsTests: XCTestCase {
    func testMissingSettingsTypeIntoTheActiveBoxAndNothingElse() throws {
        XCTAssertEqual(try JSONDecoder().decode(DictationSettings.self, from: Data("{}".utf8)), DictationSettings())
        let settings = try JSONDecoder().decode(DictationSettings.self, from: Data(#"{"typeInActiveTextField":false}"#.utf8))
        XCTAssertFalse(settings.typeInActiveTextField); XCTAssertFalse(settings.saveToFiles); XCTAssertTrue(settings.reviewFirst)
    }
    func testFileOutputPersistsIndependently() throws {
        var settings = DictationSettings(); settings.typeInActiveTextField = false; settings.reviewFirst = false
        settings.saveToFiles = true; settings.folderPath = "/tmp/dictation-test-folder"
        XCTAssertEqual(try JSONDecoder().decode(DictationSettings.self, from: JSONEncoder().encode(settings)), settings)
        XCTAssertEqual(settings.outputSummary, "Files + Floating captions")
    }

    func testOutputSummaryIncludesAllEnabledOutputsAndAlwaysCaptions() {
        var settings = DictationSettings()
        XCTAssertEqual(settings.outputSummary, "Active text field + Floating captions")
        settings.typeInActiveTextField = false
        XCTAssertEqual(settings.outputSummary, "Floating captions")
    }
}
