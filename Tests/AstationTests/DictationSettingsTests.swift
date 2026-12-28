import XCTest
@testable import Menubar

final class DictationSettingsTests: XCTestCase {
    func testOutputCombinationsRoundTripIndependently() throws {
        for typing in [false, true] {
            for atem in [false, true] {
                var settings = DictationSettings()
                settings.typeInActiveTextField = typing; settings.sendToAtem = atem
                let data = try JSONEncoder().encode(settings)
                XCTAssertEqual(try JSONDecoder().decode(DictationSettings.self, from: data), settings)
                let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                XCTAssertEqual(object["typeInActiveTextField"] as? Bool, typing)
                XCTAssertEqual(object["sendToAtem"] as? Bool, atem)
            }
        }
    }

    func testMissingSettingsUseActiveTextDefaultWithoutEnablingAtem() throws {
        XCTAssertEqual(try JSONDecoder().decode(DictationSettings.self, from: Data("{}".utf8)), DictationSettings())
        let settings = try JSONDecoder().decode(DictationSettings.self, from: Data(#"{"typeInActiveTextField":false}"#.utf8))
        XCTAssertFalse(settings.typeInActiveTextField); XCTAssertFalse(settings.sendToAtem)
        XCTAssertFalse(settings.saveToFiles)
    }
    func testFileOutputPersistsIndependently() throws {
        var settings = DictationSettings(); settings.typeInActiveTextField = false; settings.sendToAtem = false
        settings.saveToFiles = true; settings.folderPath = "/tmp/dictation-test-folder"
        XCTAssertEqual(try JSONDecoder().decode(DictationSettings.self, from: JSONEncoder().encode(settings)), settings)
        XCTAssertEqual(settings.outputSummary, "Files + Floating captions")
    }

    func testOutputSummaryIncludesAllEnabledOutputsAndAlwaysCaptions() {
        var settings = DictationSettings()
        XCTAssertEqual(settings.outputSummary, "Active text field + Floating captions")
        settings.sendToAtem = true
        XCTAssertEqual(settings.outputSummary, "Active text field + Active Atem + Floating captions")
        settings.typeInActiveTextField = false
        XCTAssertEqual(settings.outputSummary, "Active Atem + Floating captions")
        settings.sendToAtem = false
        XCTAssertEqual(settings.outputSummary, "Floating captions")
    }
}
