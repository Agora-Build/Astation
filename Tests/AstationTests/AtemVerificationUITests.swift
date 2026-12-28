import AppKit
import AtemClient
import LocalAuthentication
import XCTest
@testable import Menubar

final class AtemVerificationUITests: XCTestCase {
    private final class SavePanel: NSSavePanel {
        var destination: URL?
        var presentations = 0
        var presentedFor: NSWindow?
        var reply: ((NSApplication.ModalResponse) -> Void)?
        override var url: URL? { destination }

        override func beginSheetModal(for window: NSWindow,
                                      completionHandler handler: @escaping (NSApplication.ModalResponse) -> Void) {
            presentations += 1
            presentedFor = window
            reply = handler
        }

        override func cancel(_ sender: Any?) { reply?(.cancel) }
    }

    private final class AuthenticationContext: LAContext, @unchecked Sendable {
        var available = true
        var preflightPolicies: [LAPolicy] = []
        var policies: [LAPolicy] = []
        var reasons: [String] = []
        var replies: [@Sendable (Bool, Error?) -> Void] = []
        var invalidations = 0

        override func canEvaluatePolicy(_ policy: LAPolicy, error: NSErrorPointer) -> Bool {
            preflightPolicies.append(policy)
            return available
        }

        override func evaluatePolicy(_ policy: LAPolicy, localizedReason: String,
                                     reply: @escaping @Sendable (Bool, Error?) -> Void) {
            policies.append(policy)
            reasons.append(localizedReason)
            replies.append(reply)
        }

        override func invalidate() { invalidations += 1 }
    }

    private var verificationRequest: AtemVerificationApproval {
        AtemVerificationApproval(deviceName: "Test Device", safetyCode: "ABCD-EFGH-IJKL")
    }

    private func drainMainQueue() {
        let drained = expectation(description: "main queue callbacks delivered")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 2)
    }

    private func sendAction(_ button: NSButton) {
        guard button.isEnabled else { return }
        // performClick animates and can pump the run loop before returning.
        // Race tests need the action to finish before queued work is delivered.
        XCTAssertTrue(NSApp.sendAction(button.action!, to: button.target, from: button))
    }

    private func textFields(in view: NSView) -> [NSTextField] {
        (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap { textFields(in: $0) }
    }

    private func button(_ title: String, in view: NSView) -> NSButton? {
        if let button = view as? NSButton, button.title == title { return button }
        return view.subviews.compactMap { button(title, in: $0) }.first
    }

    private func dialog(completion: @escaping (Bool) -> Void) -> AtemVerificationDialog {
        _ = NSApplication.shared
        let alert = NSAlert()
        alert.messageText = "Verification UI Test"
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Cancel")
        return AtemVerificationDialog(alert: alert, completion: completion)
    }

    func testAlertButtonsCompleteWithoutBlockingTheMainQueue() {
        for accepted in [true, false] {
            var results: [Bool] = []
            let prompt = dialog { results.append($0) }
            prompt.show()
            XCTAssertTrue(prompt.alert.window.isVisible)
            prompt.alert.buttons[accepted ? 0 : 1].performClick(nil)
            XCTAssertEqual(results, [accepted])
            XCTAssertFalse(prompt.alert.window.isVisible)
        }
    }

    func testPeerCancellationDismissesAlertAndIgnoresLateCompletion() {
        var results: [Bool] = []
        let prompt = dialog { results.append($0) }
        prompt.show()
        XCTAssertTrue(prompt.isActive)
        prompt.finish(false)
        prompt.finish(true)
        XCTAssertEqual(results, [false])
        XCTAssertFalse(prompt.alert.window.isVisible)
    }

    func testClosingWindowCancelsOnce() {
        var results: [Bool] = []
        let prompt = dialog { results.append($0) }
        prompt.show()
        prompt.alert.window.close()
        prompt.finish(true)
        XCTAssertEqual(results, [false])
    }

    func testRecoveryKitAndSaveControlsAreVisibleBeforeConfirming() throws {
        _ = NSApplication.shared
        let kit = """
        Astation Recovery Kit v2
        Account ID: acct-test-1
        Relay: https://station.agora.build
        Recovery Secret: 3nsHwXNgHbzZBT73Z5_NOmhkrwcQBTlxeRNGgqQ43MY
        Genesis Fingerprint: 93501542f5f9f4a7ce3d08f79e267d4d80df3f8e35ae852f47216e3cc559cd89
        Recovery Kit Integrity Check: ONWurrrQrwNrp7r9yGqyWQ
        """
        var results: [Bool] = []
        let prompt = AtemRecoveryKitPrompt(text: kit) { results.append($0) }
        prompt.show()
        defer { prompt.cancel() }
        let stack = try XCTUnwrap(prompt.alert.accessoryView as? NSStackView)
        XCTAssertGreaterThanOrEqual(stack.frame.width, 450)
        XCTAssertGreaterThan(stack.frame.height, 150)
        let content = try XCTUnwrap(stack.arrangedSubviews.first as? NSTextField)
        XCTAssertEqual(content.stringValue, kit)
        XCTAssertTrue(content.isSelectable)
        let textSize = try XCTUnwrap(content.cell).cellSize(forBounds: content.bounds)
        XCTAssertLessThanOrEqual(textSize.height, content.bounds.height)
        let windowContent = try XCTUnwrap(prompt.alert.window.contentView)
        for view in stack.arrangedSubviews {
            let frame = windowContent.convert(view.bounds, from: view)
            XCTAssertGreaterThan(frame.height, 0)
            XCTAssertTrue(windowContent.bounds.contains(frame), "Recovery control is clipped: \(type(of: view))")
        }
        let actions = try XCTUnwrap(stack.arrangedSubviews[1] as? NSStackView)
        XCTAssertEqual(actions.arrangedSubviews.compactMap { ($0 as? NSButton)?.title }, ["Copy", "Save to File..."])
        let checkbox = try XCTUnwrap(stack.arrangedSubviews[2] as? NSButton)
        XCTAssertFalse(prompt.alert.buttons[0].isEnabled)
        checkbox.performClick(nil)
        XCTAssertTrue(prompt.alert.buttons[0].isEnabled)
        prompt.alert.buttons[0].performClick(nil)
        XCTAssertEqual(results, [true])
    }

    func testRecoveryPromptStaysInteractiveWhenCallerDiscardsCancellationHandle() throws {
        _ = NSApplication.shared
        var results: [Bool] = []
        _ = AtemVerificationUI.saveRecovery("synthetic recovery kit") { results.append($0) }
        let window = try XCTUnwrap(NSApp.windows.first { window in
            window.isVisible && window.contentView.map {
                textFields(in: $0).contains { $0.stringValue == "synthetic recovery kit" }
            } == true
        })
        defer { window.close() }
        let content = try XCTUnwrap(window.contentView)
        let checkbox = try XCTUnwrap(button("I've saved this recovery kit somewhere safe", in: content))
        let next = try XCTUnwrap(button("Continue Verification", in: content))
        checkbox.performClick(nil)
        XCTAssertTrue(next.isEnabled)
        next.performClick(nil)
        XCTAssertEqual(results, [true])
        XCTAssertFalse(window.isVisible)
        var nextResults: [Bool] = []
        let cancelNext = AtemVerificationUI.saveRecovery("next synthetic kit") { nextResults.append($0) }
        XCTAssertTrue(nextResults.isEmpty)
        cancelNext()
        XCTAssertEqual(nextResults, [false])
    }

    func testRecoverySaveSheetWritesPrivateFileAndStillRequiresUserConfirmation() throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let panel = SavePanel()
        let destination = directory.appendingPathComponent("synthetic-kit.txt")
        panel.destination = destination
        var results: [Bool] = []
        let prompt = AtemRecoveryKitPrompt(text: "synthetic kit", makeSavePanel: { panel }) { results.append($0) }
        prompt.show()
        defer { prompt.cancel() }
        let content = try XCTUnwrap(prompt.alert.accessoryView)
        let save = try XCTUnwrap(button("Save to File...", in: content))
        save.performClick(nil)
        save.performClick(nil)
        XCTAssertEqual(panel.presentations, 1)
        XCTAssertTrue(panel.presentedFor === prompt.alert.window)
        XCTAssertEqual(panel.nameFieldStringValue, "Astation Recovery Kit.txt")
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        panel.reply?(.OK)
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "synthetic kit")
        let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertTrue(textFields(in: content).contains { $0.stringValue == "Recovery kit saved. Keep an off-Mac copy." })
        XCTAssertTrue(results.isEmpty)
        XCTAssertFalse(prompt.alert.buttons[0].isEnabled)
        let checkbox = try XCTUnwrap(button("I've saved this recovery kit somewhere safe", in: content))
        checkbox.performClick(nil)
        XCTAssertTrue(prompt.alert.buttons[0].isEnabled)
        prompt.alert.buttons[0].performClick(nil)
        XCTAssertEqual(results, [true])
    }

    func testCancelledOrFailedSaveDoesNotConfirmRecoveryAndCanRetry() throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let panel = SavePanel()
        panel.destination = directory.appendingPathComponent("missing/synthetic-kit.txt")
        var results: [Bool] = []
        let prompt = AtemRecoveryKitPrompt(text: "synthetic kit", makeSavePanel: { panel }) { results.append($0) }
        prompt.show()
        defer { prompt.cancel() }
        let content = try XCTUnwrap(prompt.alert.accessoryView)
        let save = try XCTUnwrap(button("Save to File...", in: content))
        save.performClick(nil)
        panel.reply?(.cancel)
        XCTAssertFalse(prompt.alert.buttons[0].isEnabled)
        XCTAssertTrue(results.isEmpty)
        save.performClick(nil)
        XCTAssertEqual(panel.presentations, 2)
        panel.reply?(.OK)
        XCTAssertTrue(textFields(in: content).contains { $0.stringValue.hasPrefix("Couldn't save the recovery kit:") })
        XCTAssertFalse(prompt.alert.buttons[0].isEnabled)
        XCTAssertTrue(results.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        save.performClick(nil)
        XCTAssertEqual(panel.presentations, 3)
    }

    func testRealRecoverySavePanelOpensAsSheetAndCanBeCancelled() throws {
        _ = NSApplication.shared
        let panel = NSSavePanel()
        var results: [Bool] = []
        let prompt = AtemRecoveryKitPrompt(text: "synthetic kit", makeSavePanel: { panel }) { results.append($0) }
        prompt.show()
        defer { prompt.cancel() }
        let save = try XCTUnwrap(button("Save to File...", in: XCTUnwrap(prompt.alert.accessoryView)))
        save.performClick(nil)
        XCTAssertTrue(prompt.alert.window.attachedSheet === panel)
        XCTAssertTrue(panel.sheetParent === prompt.alert.window)
        panel.cancel(nil)
        XCTAssertTrue(results.isEmpty)
        XCTAssertTrue(prompt.alert.window.isVisible)
        XCTAssertFalse(prompt.alert.buttons[0].isEnabled)
    }

    func testRecoveryDismissalCancelsSaveSheetAndIgnoresLateSaveReply() throws {
        _ = NSApplication.shared
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let panel = SavePanel()
        panel.destination = destination
        var results: [Bool] = []
        let prompt = AtemRecoveryKitPrompt(text: "synthetic kit", makeSavePanel: { panel }) { results.append($0) }
        prompt.show()
        let save = try XCTUnwrap(button("Save to File...", in: XCTUnwrap(prompt.alert.accessoryView)))
        save.performClick(nil)
        prompt.cancel()
        panel.reply?(.OK)
        XCTAssertEqual(results, [false])
        XCTAssertFalse(prompt.alert.window.isVisible)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        prompt.cancel()
        XCTAssertEqual(results, [false])
    }

    func testSafetyCodeAndTouchIDStayInOneWindowAndWaitForCodeConfirmation() throws {
        _ = NSApplication.shared
        let context = AuthenticationContext()
        context.localizedFallbackTitle = "Use Password"
        context.touchIDAuthenticationAllowableReuseDuration = 60
        let request = AtemVerificationApproval(deviceName: "Mac\nForged\u{202e}\u{200b}", safetyCode: verificationRequest.safetyCode)
        var results: [Bool] = []
        let prompt = AtemSafetyCodePrompt(request: request, context: context) { results.append($0) }
        defer { prompt.finish(false) }
        prompt.show()
        prompt.show()
        drainMainQueue()
        XCTAssertTrue(context.preflightPolicies.isEmpty)
        XCTAssertTrue(context.policies.isEmpty)
        XCTAssertTrue(results.isEmpty)
        XCTAssertEqual(prompt.step.content.arrangedSubviews.filter { !$0.isHidden }.map { textFields(in: $0).map(\.stringValue) },
            [["Do these codes match?"], ["Compare this with the safety code shown by atem pair on the host."], [request.safetyCode], ["MacForged"],
             ["Any of your Astation devices can start agents on a paired host."]],
            "the code first, then the host, and nothing of what is signed")
        XCTAssertTrue(prompt.touchID.isHidden, "Touch ID waits for the comparison")
        XCTAssertEqual(prompt.step.buttons.map(\.title), ["Pair with Touch ID", "They Don’t Match"])
        XCTAssertEqual(prompt.safetyCode.stringValue, request.safetyCode)
        XCTAssertTrue(prompt.safetyCode.isSelectable)
        XCTAssertEqual(prompt.safetyCode.font?.pointSize, 22)
        XCTAssertTrue(prompt.authenticationView.context === context)
        XCTAssertTrue(prompt.authenticationView.window === prompt.step.window)
        XCTAssertEqual(context.localizedFallbackTitle, "")
        XCTAssertEqual(context.touchIDAuthenticationAllowableReuseDuration, 0)
        let content = try XCTUnwrap(prompt.step.window.contentView)
        func showsWhole(_ views: [NSView]) {
            content.window?.layoutIfNeeded()
            for view in views {
                let frame = content.convert(view.bounds, from: view)
                XCTAssertGreaterThan(frame.height, 0)
                XCTAssertGreaterThan(frame.width, 0)
                XCTAssertTrue(content.bounds.contains(frame), "Verification control is clipped: \(type(of: view))")
            }
        }
        showsWhole([prompt.safetyCode] + prompt.step.buttons)
        let top = prompt.step.window.frame.maxY
        prompt.step.buttons[0].performClick(nil)
        XCTAssertFalse(prompt.step.buttons[0].isEnabled)
        XCTAssertFalse(prompt.touchID.isHidden)
        showsWhole([prompt.safetyCode, prompt.authenticationView, prompt.status, prompt.passwordButton] + prompt.step.buttons)
        XCTAssertEqual(prompt.step.window.frame.maxY, top, accuracy: 0.5, "the window grows downwards")
        drainMainQueue()
        prompt.step.buttons[0].performClick(nil)
        drainMainQueue()
        XCTAssertEqual(context.preflightPolicies, [.deviceOwnerAuthenticationWithBiometrics])
        XCTAssertEqual(context.policies, [.deviceOwnerAuthenticationWithBiometrics])
        XCTAssertEqual(context.reasons, ["verify this Atem's safety code"])
        XCTAssertTrue(prompt.step.window.isVisible)
        XCTAssertEqual(prompt.safetyCode.stringValue, request.safetyCode)
        XCTAssertTrue(prompt.step.buttons[1].isEnabled)
        XCTAssertTrue(results.isEmpty)
        context.replies[0](true, nil)
        drainMainQueue()
        XCTAssertEqual(results, [true])
        XCTAssertEqual(context.invalidations, 1)
        XCTAssertFalse(prompt.step.window.isVisible)
        context.replies[0](true, nil)
        drainMainQueue()
        XCTAssertEqual(results, [true])
    }

    func testTheSafetyCodeSheetOffersTheAccountsProjects() throws {
        _ = NSApplication.shared
        func project(_ id: String, _ name: String) -> ProjectInfo {
            ProjectInfo(id: id, name: name, address: name, hosts: [], messaging: false, reposHash: nil)
        }
        func sheet(_ projects: [ProjectInfo]) -> (AtemSafetyCodePrompt, AuthenticationContext, chosen: () -> [String]) {
            let context = AuthenticationContext()
            var request = verificationRequest, chosen: [String] = []
            request.projects = projects
            request.chose = { chosen.append($0.id) }
            return (AtemSafetyCodePrompt(request: request, context: context) { _ in }, context, { chosen })
        }
        let hint = "Any of your Astation devices can start agents on a paired host."
        // Two projects may have one name.
        let projects = [project("a", "Android"), project("b", "Web"), project("c", "Web")]
        for (item, id) in [(nil, nil), (0, nil), (3, "c")] as [(Int?, String?)] {
            let (prompt, context, chosen) = sheet(projects)
            defer { prompt.finish(false) }
            prompt.show()
            let content = prompt.step.content
            XCTAssertTrue(prompt.projectPicker.isDescendant(of: content))
            XCTAssertEqual(prompt.projectPicker.accessibilityLabel(), "Add to a project")
            XCTAssertEqual(prompt.projectPicker.itemTitles, ["Not now", "Android", "Web", "Web"])
            XCTAssertEqual(prompt.projectPicker.titleOfSelectedItem, "Not now")
            XCTAssertEqual(textFields(in: content).filter { $0.stringValue == hint }.count, 1)
            let window = try XCTUnwrap(prompt.step.window.contentView)
            XCTAssertTrue(window.bounds.contains(window.convert(prompt.projectPicker.bounds, from: prompt.projectPicker)))
            if let item { prompt.projectPicker.selectItem(at: item) }
            sendAction(prompt.step.buttons[0])
            XCTAssertFalse(prompt.projectPicker.isEnabled, "the answer is for what the sheet shows")
            drainMainQueue()
            XCTAssertEqual(context.reasons, ["verify this Atem's safety code"])
            XCTAssertEqual(chosen(), [])
            context.replies[0](true, nil)
            drainMainQueue()
            XCTAssertEqual(chosen(), [id].compactMap { $0 })
        }

        let (denied, _, chosen) = sheet(projects)
        denied.show()
        denied.projectPicker.selectItem(at: 1)
        sendAction(denied.step.buttons[1])
        XCTAssertEqual(chosen(), [])

        let (none, _, _) = sheet([])
        defer { none.finish(false) }
        let content = none.step.content
        XCTAssertFalse(none.projectPicker.isDescendant(of: content))
        XCTAssertFalse(textFields(in: content).contains { $0.stringValue == "Add to a project" })
        XCTAssertEqual(textFields(in: content).filter { $0.stringValue == hint }.count, 1)
    }

    func testSafetyCodeDenialBeforeConfirmationNeverStartsBiometrics() {
        _ = NSApplication.shared
        let context = AuthenticationContext()
        var results: [Bool] = []
        let prompt = AtemSafetyCodePrompt(request: verificationRequest, context: context) { results.append($0) }
        prompt.show()
        prompt.step.buttons[1].performClick(nil)
        drainMainQueue()
        XCTAssertEqual(results, [false])
        XCTAssertTrue(context.preflightPolicies.isEmpty)
        XCTAssertTrue(context.policies.isEmpty)
        XCTAssertEqual(context.invalidations, 1)
    }

    func testSafetyCodeApprovalCannotSkipCodeComparison() {
        _ = NSApplication.shared
        let context = AuthenticationContext()
        var results: [Bool] = []
        let prompt = AtemSafetyCodePrompt(request: verificationRequest, context: context) { results.append($0) }
        prompt.show()
        prompt.finish(true)
        XCTAssertEqual(results, [false])
        XCTAssertTrue(context.policies.isEmpty)
    }

    func testSafetyCodeCancellationAfterConfirmationPreventsQueuedBiometrics() {
        _ = NSApplication.shared
        let context = AuthenticationContext()
        var results: [Bool] = []
        let prompt = AtemSafetyCodePrompt(request: verificationRequest, context: context) { results.append($0) }
        prompt.show()
        sendAction(prompt.step.buttons[0])
        prompt.finish(false)
        drainMainQueue()
        XCTAssertEqual(results, [false])
        XCTAssertTrue(context.preflightPolicies.isEmpty)
        XCTAssertTrue(context.policies.isEmpty)
        XCTAssertEqual(context.invalidations, 1)
    }

    func testSafetyCodeDenialCloseAndCancellationIgnoreBiometricSuccess() {
        _ = NSApplication.shared
        for action in 0..<3 {
            let context = AuthenticationContext()
            var results: [Bool] = []
            let prompt = AtemSafetyCodePrompt(request: verificationRequest, context: context) { results.append($0) }
            prompt.show()
            prompt.step.buttons[0].performClick(nil)
            drainMainQueue()
            if action == 0 { prompt.step.buttons[1].performClick(nil) }
            if action == 1 { prompt.step.window.close() }
            if action == 2 {
                context.replies[0](true, nil)
                prompt.finish(false)
            }
            context.replies[0](true, nil)
            drainMainQueue()
            XCTAssertEqual(results, [false])
            XCTAssertEqual(context.invalidations, 1)
            XCTAssertFalse(prompt.step.window.isVisible)
        }
    }

    func testSafetyCodeUnavailableTouchIDKeepsTheCodeVisibleAndCannotApprove() throws {
        _ = NSApplication.shared
        let context = AuthenticationContext()
        context.available = false
        var results: [Bool] = []
        let prompt = AtemSafetyCodePrompt(request: verificationRequest, context: context) { results.append($0) }
        defer { prompt.finish(false) }
        prompt.show()
        drainMainQueue()
        XCTAssertTrue(context.preflightPolicies.isEmpty)
        prompt.step.buttons[0].performClick(nil)
        drainMainQueue()
        XCTAssertEqual(context.preflightPolicies, [.deviceOwnerAuthenticationWithBiometrics])
        XCTAssertTrue(context.policies.isEmpty)
        XCTAssertTrue(prompt.step.window.isVisible)
        XCTAssertEqual(prompt.safetyCode.stringValue, verificationRequest.safetyCode)
        XCTAssertTrue(prompt.status.stringValue.contains("Touch ID is unavailable"))
        XCTAssertFalse(prompt.step.buttons[0].isEnabled)
        XCTAssertTrue(results.isEmpty)
        let textSize = try XCTUnwrap(prompt.status.cell).cellSize(forBounds: prompt.status.bounds)
        XCTAssertLessThanOrEqual(textSize.height, prompt.status.bounds.height)
        prompt.step.buttons[1].performClick(nil)
        XCTAssertEqual(results, [false])
    }

    func testFailedSafetyCodeBiometricsNeverApprove() {
        _ = NSApplication.shared
        for code in [LAError.Code.authenticationFailed, .userCancel, .systemCancel, .userFallback, .biometryLockout] {
            let context = AuthenticationContext()
            var results: [Bool] = []
            let prompt = AtemSafetyCodePrompt(request: verificationRequest, context: context) { results.append($0) }
            prompt.show()
            prompt.step.buttons[0].performClick(nil)
            drainMainQueue()
            context.replies[0](false, NSError(domain: LAError.errorDomain, code: code.rawValue))
            drainMainQueue()
            XCTAssertTrue(results.isEmpty)
            XCTAssertTrue(prompt.isActive)
            XCTAssertTrue(prompt.passwordButton.isEnabled)
            XCTAssertTrue(prompt.status.stringValue.contains("Use Mac Password"))
            prompt.step.buttons[1].performClick(nil)
            XCTAssertEqual(results, [false])
            XCTAssertEqual(context.invalidations, 1)
            XCTAssertFalse(prompt.step.window.isVisible)
        }
    }

    func testSafetyCodeBackgroundBiometricsCompleteOnMain() {
        _ = NSApplication.shared
        let context = AuthenticationContext()
        let completed = expectation(description: "verification approval delivered on main")
        let prompt = AtemSafetyCodePrompt(request: verificationRequest, context: context) { accepted in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertTrue(accepted)
            completed.fulfill()
        }
        prompt.show()
        prompt.step.buttons[0].performClick(nil)
        drainMainQueue()
        let reply = context.replies[0]
        DispatchQueue.global().async { reply(true, nil) }
        wait(for: [completed], timeout: 2)
        XCTAssertEqual(context.invalidations, 1)
    }

    @MainActor
    func testSafetyCodePromptGateSurvivesCancellationAndLatePreviousApproval() throws {
        _ = NSApplication.shared
        let context = AuthenticationContext()
        var results: [Bool] = []
        let cancel = AtemVerificationUI.approve(verificationRequest, context: context) { results.append($0) }
        defer { cancel() }
        func matchButton(in view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.title == "Pair with Touch ID" { return button }
            return view.subviews.compactMap { matchButton(in: $0) }.first
        }
        let button = try XCTUnwrap(NSApp.windows.filter(\.isVisible).compactMap { window in
            window.contentView.flatMap { matchButton(in: $0) }
        }.first)
        button.performClick(nil)
        drainMainQueue()
        var recovery: [Bool] = []
        let cancelRecovery = AtemVerificationUI.saveRecovery("synthetic") { recovery.append($0) }
        cancelRecovery()
        XCTAssertEqual(recovery, [false])
        cancel()
        let nextContext = AuthenticationContext()
        var nextResults: [Bool] = []
        let cancelNext = AtemVerificationUI.approve(verificationRequest, context: nextContext) { nextResults.append($0) }
        defer { cancelNext() }
        context.replies[0](true, nil)
        drainMainQueue()
        XCTAssertEqual(results, [false])
        XCTAssertTrue(nextResults.isEmpty)
        XCTAssertTrue(nextContext.policies.isEmpty)
        cancelNext()
        XCTAssertEqual(nextResults, [false])
    }

    func testCustodyChoiceAnswersOnceShowsOnceAndTreatsClosingAsItsLastButton() throws {
        _ = NSApplication.shared
        var picks: [Int] = []
        let alert = try XCTUnwrap(AtemVerificationUI.custodyChoice(title: "Removing Host\u{202e} Didn't Finish",
            text: "Retry it.\n" + String(repeating: "x", count: 2000), buttons: ["Retry", "Cancel Removal", "Later"]) { picks.append($0) })
        XCTAssertEqual(alert.messageText, "Removing Host Didn't Finish")
        XCTAssertEqual(alert.informativeText.count, 1000)
        XCTAssertNil(AtemVerificationUI.custodyChoice(title: "Removing Host Didn't Finish", text: "", buttons: ["OK"]) { _ in },
            "one alert per title")
        alert.buttons[1].performClick(nil)
        XCTAssertEqual(picks, [1])
        XCTAssertFalse(alert.window.isVisible)

        let closed = try XCTUnwrap(AtemVerificationUI.custodyChoice(title: "Removing Host Didn't Finish", text: "",
            buttons: ["Retry", "Later"]) { picks.append($0) })
        closed.window.close()
        closed.window.close()
        XCTAssertEqual(picks, [1, 1], "closing is Later, once")
    }

    func testARemovalAlertActsOnlyInItsOwnScopeAndOnTheDraftItShowed() {
        let epoch = UUID(), station = "https://station.example"
        var pending: (hostID: String, generation: UInt64)? = ("host-a", 1)
        var reads = 0
        let readPending = { () -> (hostID: String, generation: UInt64)? in reads += 1; return pending }
        let saved = AstationHubManager.HostRemovalOffer(account: "account-a", station: station, epoch: epoch,
            host: "host-a", generation: 1, pending: pending)
        let unsaved = AstationHubManager.HostRemovalOffer(account: "account-a", station: station, epoch: epoch,
            host: "host-b", generation: 3, pending: pending)
        XCTAssertTrue(saved.saved)
        XCTAssertFalse(unsaved.saved, "another host's draft was pending when it showed")

        XCTAssertTrue(saved.allows(account: "account-a", station: station, epoch: epoch, pending: readPending))
        XCTAssertEqual(reads, 1)
        XCTAssertFalse(saved.allows(account: "account-b", station: station, epoch: epoch, pending: readPending))
        XCTAssertFalse(saved.allows(account: "account-a", station: "https://other.example", epoch: epoch, pending: readPending))
        XCTAssertFalse(saved.allows(account: "account-a", station: station, epoch: UUID(), pending: readPending),
            "signed out and in again")
        XCTAssertEqual(reads, 1, "another scope's draft isn't even read")

        for changed in [("host-b", UInt64(3)), ("host-a", UInt64(2))] {
            pending = changed
            XCTAssertFalse(saved.allows(account: "account-a", station: station, epoch: epoch, pending: readPending),
                "another removal is saved now")
        }
        pending = nil
        XCTAssertFalse(saved.allows(account: "account-a", station: station, epoch: epoch, pending: readPending),
            "retried or cancelled from another alert")
        XCTAssertTrue(unsaved.allows(account: "account-a", station: station, epoch: epoch, pending: readPending),
            "an unsaved removal starts over")
        XCTAssertFalse(unsaved.allows(account: "account-b", station: station, epoch: epoch, pending: readPending))
    }

    func testPasswordVerificationRequiresCodesMatchAndSkipsQueuedBiometrics() throws {
        _ = NSApplication.shared
        let biometric = AuthenticationContext(), password = AuthenticationContext()
        var results: [Bool] = []
        let prompt = AtemSafetyCodePrompt(request: verificationRequest, context: biometric,
            makePasswordContext: { password }) { results.append($0) }
        prompt.show()
        XCTAssertFalse(prompt.passwordButton.isEnabled)
        prompt.passwordButton.performClick(nil)
        XCTAssertTrue(password.policies.isEmpty)
        sendAction(prompt.step.buttons[0])
        sendAction(prompt.passwordButton)
        sendAction(prompt.passwordButton)
        drainMainQueue()
        XCTAssertTrue(biometric.policies.isEmpty)
        XCTAssertEqual(biometric.invalidations, 1)
        XCTAssertEqual(password.policies, [.deviceOwnerAuthentication])
        XCTAssertEqual(password.localizedFallbackTitle, "Use Password...")
        XCTAssertEqual(password.touchIDAuthenticationAllowableReuseDuration, 0)
        XCTAssertFalse(prompt.authenticationView.context === password)
        XCTAssertTrue(prompt.step.window.isVisible)
        XCTAssertEqual(prompt.safetyCode.stringValue, verificationRequest.safetyCode)
        let content = try XCTUnwrap(prompt.step.window.contentView)
        XCTAssertTrue(content.bounds.contains(content.convert(prompt.passwordButton.bounds, from: prompt.passwordButton)))
        password.replies[0](true, nil)
        drainMainQueue()
        XCTAssertEqual(results, [true])
        XCTAssertEqual(password.invalidations, 1)
    }

    func testSwitchToPasswordIgnoresAlreadyQueuedBiometricSuccess() {
        _ = NSApplication.shared
        let biometric = AuthenticationContext(), password = AuthenticationContext()
        var results: [Bool] = []
        let prompt = AtemSafetyCodePrompt(request: verificationRequest, context: biometric,
            makePasswordContext: { password }) { results.append($0) }
        prompt.show()
        prompt.step.buttons[0].performClick(nil)
        drainMainQueue()
        biometric.replies[0](true, nil)
        prompt.passwordButton.performClick(nil)
        drainMainQueue()
        XCTAssertTrue(results.isEmpty)
        XCTAssertTrue(prompt.isActive)
        XCTAssertEqual(biometric.invalidations, 1)
        password.replies[0](true, nil)
        drainMainQueue()
        XCTAssertEqual(results, [true])
    }

    func testPasswordVerificationRetryIgnoresPreviousAttemptReplies() {
        _ = NSApplication.shared
        let biometric = AuthenticationContext(), first = AuthenticationContext(), second = AuthenticationContext()
        biometric.available = false
        var contexts = [first, second]
        var results: [Bool] = []
        let prompt = AtemSafetyCodePrompt(request: verificationRequest, context: biometric,
            makePasswordContext: { contexts.removeFirst() }) { results.append($0) }
        prompt.show()
        prompt.step.buttons[0].performClick(nil)
        drainMainQueue()
        prompt.passwordButton.performClick(nil)
        first.replies[0](false, NSError(domain: LAError.errorDomain, code: LAError.userCancel.rawValue))
        drainMainQueue()
        XCTAssertTrue(results.isEmpty)
        XCTAssertTrue(prompt.passwordButton.isEnabled)
        prompt.passwordButton.performClick(nil)
        first.replies[0](true, nil)
        drainMainQueue()
        XCTAssertTrue(results.isEmpty)
        XCTAssertEqual(first.invalidations, 1)
        second.replies[0](true, nil)
        drainMainQueue()
        XCTAssertEqual(results, [true])
        XCTAssertEqual(second.invalidations, 1)
    }

    func testPasswordVerificationCancellationCannotApprove() {
        _ = NSApplication.shared
        for closeWindow in [false, true] {
            let biometric = AuthenticationContext(), password = AuthenticationContext()
            var results: [Bool] = []
            let prompt = AtemSafetyCodePrompt(request: verificationRequest, context: biometric,
                makePasswordContext: { password }) { results.append($0) }
            prompt.show()
            sendAction(prompt.step.buttons[0])
            sendAction(prompt.passwordButton)
            password.replies[0](true, nil)
            if closeWindow { prompt.step.window.close() }
            else { prompt.finish(false) }
            drainMainQueue()
            XCTAssertEqual(results, [false])
            XCTAssertEqual(password.invalidations, 1)
            XCTAssertTrue(biometric.policies.isEmpty)
        }
    }

    func testLocalCredentialAuthenticationOffersSystemPassword() {
        let context = AuthenticationContext()
        var results: [Bool] = []
        let cancel = LocalCredentialActions.deviceOwner(context: context, reason: "save a credential") { results.append($0) }
        XCTAssertEqual(context.preflightPolicies, [.deviceOwnerAuthentication])
        XCTAssertEqual(context.policies, [.deviceOwnerAuthentication])
        XCTAssertEqual(context.localizedFallbackTitle, "Use Password...")
        XCTAssertEqual(context.touchIDAuthenticationAllowableReuseDuration, 0)
        context.replies[0](false, nil)
        drainMainQueue()
        XCTAssertEqual(results, [false])
        cancel()
        XCTAssertEqual(context.invalidations, 1)
    }
}
