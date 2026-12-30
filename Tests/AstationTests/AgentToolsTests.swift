import AppKit
import AstationRemote
import AtemClient
import SwiftUI
import XCTest
@testable import Menubar

/// A SwiftUI view in an invisible window, read and pressed through its accessibility elements.
@MainActor
final class HostedPage {
    private let window: NSWindow
    private static let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")

    init(_ view: some View, width: CGFloat = 612, height: CGFloat = 1200) {
        _ = NSApplication.shared
        // Only then a view tells what it shows.
        NSApp.accessibilitySetValue(true, forAttribute: Self.enhanced)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = NSHostingView(rootView: view)
        window.orderBack(nil)
    }

    func close() {
        window.close()
        NSApp.accessibilitySetValue(false, forAttribute: Self.enhanced)
    }

    func wait(_ done: () -> Bool) async {
        let end = Date().addingTimeInterval(5)
        while !done(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    /// SwiftUI's elements have the methods without the protocol.
    private static func ask(_ object: NSObject, _ name: String) -> Any? {
        let selector = NSSelectorFromString(name)
        return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
    }

    private var elements: [NSObject] {
        func read(_ object: NSObject) -> [NSObject] {
            [object] + (Self.ask(object, "accessibilityChildren") as? [NSObject] ?? []).flatMap(read)
        }
        return window.contentView.map(read) ?? []
    }

    private static func words(_ element: NSObject) -> [String] {
        ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"].compactMap { ask(element, $0) as? String }
    }

    var texts: [String] { elements.flatMap(Self.words) }

    private func element(_ role: String, _ name: String) -> NSObject? {
        elements.first { Self.ask($0, "accessibilityRole") as? String == role && Self.words($0).contains(name) }
    }

    /// A checkbox by the name of its row.
    private func box(_ name: String) -> NSObject? { element("AXCheckBox", name) }

    func isTicked(_ name: String) -> Bool? { box(name).flatMap { (Self.ask($0, "accessibilityValue") as? NSNumber)?.boolValue } }

    func tick(_ name: String) throws { try press(box(name), name) }
    func press(_ name: String) throws { try press(element("AXButton", name), name) }

    private func press(_ element: NSObject?, _ name: String) throws {
        _ = try XCTUnwrap(element, name).perform(NSSelectorFromString("accessibilityPerformPress"))
    }
}

/// A save that waits until the test lets it go on.
@MainActor
final class HeldSave {
    private var waiting: CheckedContinuation<Void, Never>?
    var isWaiting: Bool { waiting != nil }

    func hold() async { await withCheckedContinuation { waiting = $0 } }

    func release() {
        waiting?.resume()
        waiting = nil
    }
}

@MainActor
final class AgentToolsTests: XCTestCase {
    private let truck = GroupHost(id: "Truck-1a2b", name: "Truck", label: "Truck (Truck-1a2b)", pairing: "Paired on Truck", status: .connected, hasKey: true)
    private let genie = GroupHost(id: "Genie-3c4d", name: "Genie", label: "Genie (Genie-3c4d)", pairing: "Paired on Truck", status: .available, hasKey: true)
    private let linux = GroupHost(id: "Linux-5e6f", name: "Build Linux", label: "Build Linux (Linux-5e6f)", pairing: "Paired on Truck",
        status: .disconnected, hasKey: true)
    private let own = RemoteAgentTool(id: "my-0123456789ab", kind: .tool, places: [RemoteConnectionPlace(.global)], name: "GitHub command line",
        command: "gh", text: "For issues, use gh.")

    /// Every built-in entry as Atem has it.
    private var builtIn: [RemoteAgentTool] {
        credToolsBuiltIn().map {
            RemoteAgentTool(id: $0.id, kind: $0.kind == .rule ? .rule : .tool, builtIn: true, on: $0.on, places: [RemoteConnectionPlace(.global)],
                name: $0.name, command: $0.command, text: $0.text)
        }
    }

    private func entry(_ id: String) throws -> RemoteAgentTool { try XCTUnwrap(builtIn.first { $0.id == id }) }

    // MARK: - Words

    func testEveryOneThatComesWithAtemHasItsDescription() throws {
        for entry in builtIn {
            let what = AgentToolsPage.what(entry)
            XCTAssertFalse(what.isEmpty, entry.id)
            XCTAssertNotEqual(what, entry.text, "\(entry.id): its own words are for agents")
        }
        XCTAssertEqual(AgentToolsPage.command(try entry("files")), "atem serv files")
        XCTAssertEqual(AgentToolsPage.command(try entry("dialf")), "dialf")
        XCTAssertNil(AgentToolsPage.command(try entry("review")), "a rule has none")
        XCTAssertEqual(AgentToolsPage.what(own), "For issues, use gh.", "an own one shows its text")
        XCTAssertEqual(AgentToolsPage.command(own), "gh")
        XCTAssertNil(try entry("memory").text, "Atem writes it for each agent")
        XCTAssertEqual(AgentToolsPage.original(try entry("dialf")), try entry("dialf").text)
        XCTAssertNil(AgentToolsPage.original(own))
    }

    func testTheLineAboutHostsSaysOnlyWhatTheyReport() throws {
        let dialf = try entry("dialf")
        func line(_ entry: RemoteAgentTool, _ hosts: [GroupHost], _ reports: [String: HostTools], version: UInt64 = 4) -> String? {
            AgentToolsPage.hostLine(entry, version: version, hosts: hosts, reports: reports)
        }
        func report(_ version: UInt64 = 4, _ missing: [String] = []) -> HostTools { HostTools(version: version, missing: missing) }

        XCTAssertEqual(line(dialf, [truck, genie], ["Truck-1a2b": report(), "Genie-3c4d": report()]), "On all your hosts.")
        XCTAssertEqual(line(dialf, [truck, genie], ["Truck-1a2b": report(), "Genie-3c4d": report(4, ["dialf"])]),
            "On Truck. Genie doesn’t have it, so agents there aren’t told.")
        XCTAssertEqual(line(dialf, [truck, genie, linux], ["Truck-1a2b": report(), "Genie-3c4d": report(4, ["dialf"]), "Linux-5e6f": report(4, ["dialf"])]),
            "On Truck. Genie and Build Linux don’t have it, so agents there aren’t told.")
        XCTAssertEqual(line(dialf, [truck, genie], ["Truck-1a2b": report(4, ["dialf"]), "Genie-3c4d": report(4, ["dialf"])]), "On none of your hosts yet.")
        XCTAssertEqual(line(dialf, [truck, genie, linux], ["Truck-1a2b": report()]), "On Truck.", "nothing about a host that doesn’t say")
        XCTAssertEqual(line(dialf, [truck, genie], ["Truck-1a2b": report(4, ["dialf"])]), "Truck doesn’t have it, so agents there aren’t told.")
        XCTAssertNil(line(dialf, [truck, genie], [:]))
        XCTAssertNil(line(dialf, [], [:]))

        // Right after adding one, the hosts have an older list, which says nothing of it.
        XCTAssertEqual(line(own, [truck, genie], ["Truck-1a2b": report(3), "Genie-3c4d": report(3)]), "Atem is looking for it on your hosts.")
        XCTAssertEqual(line(own, [truck, genie], ["Truck-1a2b": report(4), "Genie-3c4d": report(3)]), "On Truck.")
        XCTAssertEqual(line(own, [truck, genie], ["Truck-1a2b": report(4), "Genie-3c4d": report(5)]), "On all your hosts.")
        XCTAssertEqual(line(dialf, [truck], ["Truck-1a2b": report(3)]), "On all your hosts.", "every host knows the built-in ones")

        XCTAssertEqual(line(try entry("files"), [truck, genie], [:]), "On all your hosts.", "Atem itself has it")
        XCTAssertNil(line(try entry("review"), [truck, genie], [:]), "a rule is no program")
    }

    func testItsSheetSaysWhoReadsTheWords() throws {
        XCTAssertEqual(AgentToolsPage.told(try entry("review"), hosts: nil), "Every agent reads this at its start.")
        XCTAssertEqual(AgentToolsPage.told(try entry("dialf"), hosts: "On Truck."), "On Truck. This is what Atem tells an agent when it starts.")
        XCTAssertEqual(AgentToolsPage.told(own, hosts: nil), "This is what Atem tells an agent when it starts.")
    }

    func testARefusalIsSaidInPlainWordsBesideItsField() {
        func said(_ code: CredToolsCode, _ kind: RemoteAgentTool.Kind? = .tool) -> AgentToolsPage.Refusal {
            AgentToolsPage.refusal(RemoteToolsRefusal(code: code, kind: kind, index: 0))
        }
        XCTAssertEqual(said(.name), .init(field: .name, text: MacDeviceName.refusal))
        XCTAssertEqual(said(.command), .init(field: .command, text: "Only the program’s name, without a path or arguments."))
        XCTAssertEqual(said(.text), .init(field: .text, text: "Up to 300 characters."))
        XCTAssertEqual(said(.text, .rule), .init(field: .text, text: "Up to 1,000 characters."))
        XCTAssertEqual(said(.total, nil),
            .init(text: "The texts of all that is ticked are too long together. Shorten one, or untick one."))
        XCTAssertEqual(said(.count), .init(text: "There can be 32 tools and 32 rules."))
        XCTAssertEqual(said(.scopes), .init(text: "Tick 64 places at most, or tick Every host."))
    }

    func testASheetStaysOpenAndSaysWhyItCantBeSaved() async throws {
        var asked: [RemoteAgentTool] = []
        let new = RemoteAgentTool(kind: .tool, places: [RemoteConnectionPlace(.global)], name: "GitHub", command: "/usr/bin/gh", text: "Use gh.")
        let sheet = HostedPage(AgentToolSheet(entry: new) { entry in
            asked.append(entry)
            return AgentToolsPage.refusal(RemoteToolsRefusal(code: .command, kind: .tool, index: 4))
        }, width: 460, height: 500)
        defer { sheet.close() }
        await sheet.wait { sheet.texts.contains("Save with Touch ID") }
        XCTAssertTrue(sheet.texts.contains("Add Tool"))
        try sheet.press("Save with Touch ID")
        let why = "Only the program’s name, without a path or arguments."
        await sheet.wait { sheet.texts.contains(why) }
        XCTAssertTrue(sheet.texts.contains(why))
        XCTAssertEqual(asked, [new])
    }

    func testChangedWordsCanBePutBack() async throws {
        var asked: [RemoteAgentTool] = []
        var changed = try entry("dialf")
        (changed.text, changed.textChanged) = ("Use dialf for the phone.", true)
        let sheet = HostedPage(AgentToolSheet(entry: changed) { asked.append($0); return nil }, width: 460, height: 500)
        defer { sheet.close() }
        await sheet.wait { sheet.texts.contains("Use Original Words") }
        try sheet.press("Use Original Words")
        await sheet.wait { !sheet.texts.contains("Use Original Words") }
        try sheet.press("Save with Touch ID")
        await sheet.wait { !asked.isEmpty }
        XCTAssertEqual(asked.map(\.text), [try entry("dialf").text])

        let memory = HostedPage(AgentToolSheet(entry: try entry("memory")) { _ in nil }, width: 460, height: 500)
        defer { memory.close() }
        await memory.wait { memory.texts.contains("Done") }
        XCTAssertTrue(memory.texts.contains(AgentToolsPage.memory))
        XCTAssertFalse(memory.texts.contains("Save with Touch ID"), "it can’t be changed")
    }

    // MARK: - The page

    /// The list behind the page, with what it was asked to save.
    private final class Saved {
        var tools: RemoteAgentTools
        var saves: [[RemoteAgentTool]] = []
        var failure: Error?
        var held: HeldSave?
        /// What another device saved meanwhile.
        var elsewhere: RemoteAgentTools?

        init(_ tools: RemoteAgentTools) { self.tools = tools }

        @MainActor var store: AgentToolsStore {
            AgentToolsStore(read: { self.tools }, save: { entries, revision in
                self.saves.append(entries)
                await self.held?.hold()
                if let other = self.elsewhere {
                    self.tools = other
                    throw StaleRevision()
                }
                XCTAssertEqual(revision, self.tools.revision)
                if let failure = self.failure { throw failure }
                self.tools = RemoteAgentTools(revision: "\(self.saves.count + 1)", version: UInt64(self.saves.count + 1), entries: entries)
            })
        }
    }

    private func page(_ saved: Saved) async -> HostedPage {
        let page = HostedPage(AgentToolsView(groups: [], hosts: [truck], reports: [:], store: saved.store))
        await page.wait { page.texts.contains("Agent Tools") && (page.isTicked("Phone control") != nil || saved.tools.needsUpdate) }
        return page
    }

    func testATickIsSavedAtOnceWithTheWholeList() async throws {
        let saved = Saved(RemoteAgentTools(revision: "1", version: 1, entries: builtIn + [own])), page = await page(saved)
        defer { page.close() }
        for name in builtIn.map(\.name) + ["GitHub command line"] { XCTAssertNotNil(page.isTicked(name), name) }
        XCTAssertEqual(page.isTicked("Phone control"), false)

        try page.tick("Phone control")
        await page.wait { saved.tools.revision == "2" && page.isTicked("Phone control") == true }
        XCTAssertEqual(saved.saves.count, 1)
        XCTAssertEqual(page.isTicked("Phone control"), true)
        var next = builtIn + [own]
        next[try XCTUnwrap(next.firstIndex { $0.id == "dialf" })].on = true
        XCTAssertEqual(saved.tools.entries, next, "nothing else changed")

        // The next one is based on what the first left.
        try page.tick("GitHub command line")
        await page.wait { saved.tools.revision == "3" && page.isTicked("GitHub command line") == false }
        XCTAssertEqual(saved.tools.entries.last?.on, false)
        XCTAssertEqual(page.isTicked("Phone control"), true)
    }

    func testATickShowsAtOnceAndGoesBackWhenItCantBeSaved() async throws {
        let saved = Saved(RemoteAgentTools(revision: "1", version: 1, entries: builtIn)), page = await page(saved), held = HeldSave()
        defer { page.close() }
        saved.held = held
        for error in [CancellationError(), RemoteToolsRefusal(code: .total, kind: nil, index: nil)] as [Error] {
            saved.failure = error
            try page.tick("Phone control")
            await page.wait { held.isWaiting && page.isTicked("Phone control") == true }
            XCTAssertEqual(page.isTicked("Phone control"), true, "while it is saved")
            XCTAssertEqual(saved.saves.last?.first { $0.id == "dialf" }?.on, true)
            held.release()
            await page.wait { page.isTicked("Phone control") == false }
            XCTAssertEqual(page.isTicked("Phone control"), false, "\(error)")
        }
        XCTAssertEqual(saved.saves.count, 2)
    }

    func testAListThatChangedElsewhereIsReadAgain() async throws {
        let saved = Saved(RemoteAgentTools(revision: "1", version: 1, entries: builtIn)), page = await page(saved)
        defer { page.close() }
        XCTAssertNil(page.isTicked("GitHub command line"))
        saved.elsewhere = RemoteAgentTools(revision: "7", version: 7, entries: builtIn + [own])
        try page.tick("Phone control")
        await page.wait { page.isTicked("GitHub command line") != nil }
        XCTAssertEqual(page.isTicked("GitHub command line"), true, "what the other device added shows")
        XCTAssertEqual(page.isTicked("Phone control"), false, "and the tick wasn’t saved")
    }

    func testAListThatANewerAstationSavedIsNeitherShownNorChanged() async {
        let page = await page(Saved(RemoteAgentTools(revision: "4", version: 4, needsUpdate: true, entries: [])))
        defer { page.close() }
        await page.wait { page.texts.contains("Update Astation to see and change these.") }
        XCTAssertTrue(page.texts.contains("Update Astation to see and change these."))
        XCTAssertFalse(page.texts.contains("Add Tool…"))
        XCTAssertFalse(page.texts.contains("Add Rule…"))
    }
}
