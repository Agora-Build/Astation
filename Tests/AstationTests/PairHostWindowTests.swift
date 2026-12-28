import AppKit
import LocalAuthentication
import XCTest
@testable import Menubar

@MainActor
final class PairHostWindowTests: XCTestCase {
    private func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }

    func testTheSafetyCodeTakesThePairingWindowsPlaceAndGivesItBack() throws {
        _ = NSApplication.shared
        let pairing = PairRemoteAtemWindowController(hub: AstationHubManager(skipProjectLoad: true))
        pairing.showWindow()
        let first = try XCTUnwrap(pairing.step).window
        defer { first.close() }
        XCTAssertTrue(first.isVisible)
        first.setFrameTopLeftPoint(NSPoint(x: 200, y: 700))
        let top = NSPoint(x: first.frame.minX, y: first.frame.maxY)

        var answers: [Bool] = []
        let prompt = AtemSafetyCodePrompt(request: .init(deviceName: "Studio", safetyCode: "ABCD-EFGH-IJKL"), context: LAContext()) {
            answers.append($0)
        }
        prompt.show()
        XCTAssertFalse(first.isVisible, "one window at a time")
        XCTAssertEqual(prompt.step.window.frame.minX, top.x, accuracy: 0.5)
        XCTAssertEqual(prompt.step.window.frame.maxY, top.y, accuracy: 0.5)
        XCTAssertEqual(prompt.step.window.frame.width, first.frame.width, accuracy: 0.5)

        prompt.finish(false)
        XCTAssertEqual(answers, [false])
        XCTAssertFalse(prompt.step.window.isVisible)
        XCTAssertTrue(first.isVisible, "the pairing goes on, or says why it stopped")
        XCTAssertEqual(first.frame.maxY, top.y, accuracy: 0.5)
    }

    func testAWrongCodeIsSaidBesideTheButtonsAndGoneWhenTheWindowOpensAgain() throws {
        _ = NSApplication.shared
        let pairing = PairRemoteAtemWindowController(hub: AstationHubManager(skipProjectLoad: true))
        pairing.showWindow()
        let step = try XCTUnwrap(pairing.step)
        defer { step.window.close() }
        settle()
        XCTAssertEqual(pairing.status.stringValue, "")
        let height = step.window.frame.height

        pairing.code.stringValue = "ABCD"
        step.buttons[0].performClick(nil)
        settle()
        XCTAssertTrue(pairing.status.stringValue.hasPrefix("Enter the eight-character pairing code"))
        let content = try XCTUnwrap(step.window.contentView)
        XCTAssertTrue(content.bounds.contains(content.convert(pairing.status.bounds, from: pairing.status)))
        XCTAssertGreaterThanOrEqual(step.window.frame.height, height)

        step.buttons[1].performClick(nil)
        XCTAssertFalse(step.window.isVisible, "Cancel closes the window")
        pairing.showWindow()
        XCTAssertEqual(pairing.status.stringValue, "")
        XCTAssertEqual(pairing.code.stringValue, "")
    }
}
