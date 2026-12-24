import AppKit
import AstationRemote
import AtemClient
import XCTest
@testable import Menubar

@MainActor
private final class FakeCredentialBackend: AtemCredentialBackend {
    var stationName = "station.example"
    var result: Result<RemoteCredentialOverview, Error>
    var saved: [(scope: CredScope, name: String, value: String)] = []
    var deleted: [(scope: CredScope, name: String)] = []
    var writeError: Error?
    var values: [String: String] = [:]
    var reads = 0
    var grants = 0

    init(_ result: Result<RemoteCredentialOverview, Error>) { self.result = result }

    func overview() async throws -> RemoteCredentialOverview { try result.get() }
    func save(scope: CredScope, name: String, value: String) async throws {
        if let writeError { throw writeError }
        saved.append((scope, name, value))
    }
    func delete(scope: CredScope, name: String) async throws {
        if let writeError { throw writeError }
        deleted.append((scope, name))
    }
    func grantAccess() async throws -> Int { grants += 1; return 2 }
    func value(scope: CredScope, name: String) async throws -> String {
        reads += 1
        guard let value = values[name] else { throw RemoteCredentialError.notFound }
        return value
    }
}

@MainActor
final class AtemCredentialsPanelTests: XCTestCase {
    private let global = String(repeating: "aa", count: 32), repo = String(repeating: "bb", count: 32)
    private let host = String(repeating: "ee", count: 32)
    private var windows: [NSWindow] = []

    override func tearDown() {
        windows.forEach { $0.close() }
        windows = []
        super.tearDown()
    }

    private func overview(_ status: RemoteCredentialOverview.Status = .ready, globalNames: [String] = ["ANTHROPIC_API_KEY"],
        granted: Bool = true) -> RemoteCredentialOverview {
        let fetch = RemoteCredentialOverview.LastFetch(host: "dev-1", version: 2, at: Date(timeIntervalSince1970: 1_800_000_000))
        // A connection's row and a host's scope aren't this panel's to list.
        let scopes = status == .ready ? [
            RemoteCredentialOverview.Scope(scope: .global, scopeHmac: global, kid: "11111111",
                rows: globalNames.map { .init(reference: $0, version: 2, nameHmac: String(repeating: "cc", count: 32), lastFetch: fetch) }
                    + [.init(reference: "OpenRouter:work", version: 1, nameHmac: String(repeating: "c0", count: 32), lastFetch: nil)]),
            RemoteCredentialOverview.Scope(scope: .host("dev-1"), scopeHmac: host, kid: "33333333",
                rows: [.init(reference: "DEPLOY_TOKEN", version: 1, nameHmac: String(repeating: "c1", count: 32), lastFetch: nil)]),
            RemoteCredentialOverview.Scope(scope: .repo("github.com/org/repo"), scopeHmac: repo, kid: "22222222",
                rows: [.init(reference: "GITHUB_TOKEN", version: 1, nameHmac: String(repeating: "dd", count: 32), lastFetch: nil)]),
        ] : []
        // The device list gives dev-1 both scopes, and dev-2 and dev-3 Global only.
        let hosts = [
            RemoteCredentialOverview.Host(id: "dev-1", state: .bound(devicePub: Data(repeating: 1, count: 32)), indexGranted: granted,
                grantedScopes: granted ? [global, repo] : [], calledFor: [global, repo]),
            RemoteCredentialOverview.Host(id: "dev-2", state: .bound(devicePub: Data(repeating: 2, count: 32)), indexGranted: false,
                grantedScopes: [], calledFor: [global]),
            RemoteCredentialOverview.Host(id: "dev-3", state: .missing, indexGranted: false, grantedScopes: [], calledFor: [global]),
        ]
        return RemoteCredentialOverview(status: status, directoryCounter: 4, names: CredNamesList(entries: [], defaults: []),
            scopes: scopes, hosts: hosts, fetchLogUnavailable: false)
    }

    private func panel(_ backend: FakeCredentialBackend, authenticate: Bool = true,
        clipboard: CredentialClipboard? = nil,
        confirm: @escaping (NSAlert, @escaping (NSApplication.ModalResponse) -> Void) -> Void = { _, _ in }) async -> CredentialsViewController {
        let controller = CredentialsViewController(backend: { backend },
            authenticate: { _, reply in reply(authenticate); return {} },
            clipboard: clipboard ?? CredentialClipboard(pasteboard: NSPasteboard(name: .init("astation-test-\(UUID())"))),
            presentConfirmation: { alert, _, reply in confirm(alert, reply) })
        let window = NSWindow(contentViewController: controller)
        windows.append(window)
        await settle(controller)
        return controller
    }

    private func settle(_ controller: CredentialsViewController) async {
        for _ in 0..<8 {
            guard let task = controller.activity else { return }
            await task.value
            if controller.activity == task { return }
        }
    }

    private func views(_ controller: CredentialsViewController) -> [NSView] {
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap { descendants($0) } }
        return descendants(controller.view)
    }

    private func button(_ controller: CredentialsViewController, _ title: String) throws -> NSButton {
        try XCTUnwrap(views(controller).compactMap { $0 as? NSButton }.first { $0.title == title }, title)
    }

    private func texts(_ controller: CredentialsViewController) -> [String] {
        views(controller).compactMap { ($0 as? NSTextField)?.stringValue }
    }

    private func table(_ controller: CredentialsViewController) throws -> NSTableView {
        try XCTUnwrap(views(controller).compactMap { $0 as? NSTableView }.first)
    }

    func testOneListOfStationCredentialsWithWhereTheyLiveHostStatesAndLastFetch() async throws {
        let backend = FakeCredentialBackend(.success(overview()))
        let controller = await panel(backend)
        let table = try table(controller)
        XCTAssertEqual(controller.numberOfRows(in: table), 2)
        let fetched = controller.tableView(table, viewFor: table.tableColumns[3], row: 0) as? NSTextField
        XCTAssertTrue(fetched?.stringValue.hasPrefix("dev-1, ") == true)
        XCTAssertEqual((controller.tableView(table, viewFor: table.tableColumns[3], row: 1) as? NSTextField)?.stringValue, "Not fetched yet")
        let shown = texts(controller)
        XCTAssertTrue(shown.contains { $0.contains("encrypted on station.example") && $0.contains("dev-1 (Global, github.com/org/repo)") })
        XCTAssertFalse(shown.contains("OpenRouter:work"))
        XCTAssertFalse(shown.contains("DEPLOY_TOKEN"))
        XCTAssertTrue(shown.contains("Host access: Global"))
        XCTAssertTrue(shown.contains("Granted"))
        XCTAssertTrue(shown.contains("Not yet granted"), "dev-2 holds Global by the device list, and no grant yet")
        XCTAssertFalse(shown.contains("Not granted"))
        XCTAssertTrue(shown.contains { $0.hasPrefix("Needs verification: run `atem pair verify`") })
        XCTAssertFalse(shown.contains { $0.contains("not available in this version") })
        XCTAssertTrue(try button(controller, "Grant Missing").isEnabled)
        // Who holds a scope follows the device list: nothing to tick.
        XCTAssertTrue(views(controller).compactMap { $0 as? NSButton }.allSatisfy { $0.title != "Save Access" && $0.title != "dev-2" })

        table.selectRowIndexes([1], byExtendingSelection: false)
        XCTAssertTrue(texts(controller).contains("Host access: github.com/org/repo"))
        XCTAssertTrue(texts(controller).contains("Not granted"), "no live project gives dev-2 the repo")
        try button(controller, "Grant Missing").performClick(nil)
        await settle(controller)
        XCTAssertEqual(backend.grants, 1)
    }

    func testEachMissingStepSaysWhyAndBlocksWrites() async throws {
        for error in [AtemCredentialServiceError.signedOut, .notManager, .noDeviceList] {
            let controller = await panel(FakeCredentialBackend(.failure(error)))
            XCTAssertTrue(texts(controller).contains(error.localizedDescription))
            XCTAssertFalse(try button(controller, "Add Credential").isEnabled)
        }
        let ungranted = await panel(FakeCredentialBackend(.success(overview(granted: false))))
        XCTAssertTrue(texts(ungranted).contains { $0.contains("No hosts granted yet") })
        let empty = await panel(FakeCredentialBackend(.success(overview(.empty))))
        XCTAssertTrue(texts(empty).contains { $0.contains("Values will live end-to-end encrypted on station.example") })
        XCTAssertTrue(try button(empty, "Add Credential").isEnabled)
    }

    func testAddSavesInTheReposScopeAndClosesTheEditor() async throws {
        let backend = FakeCredentialBackend(.success(overview()))
        let controller = await panel(backend)
        try button(controller, "Add Credential").performClick(nil)
        let form = try XCTUnwrap(controller.editor)
        form.nameField.stringValue = "NPM_TOKEN"
        form.projectButton.state = .on
        form.projectField.stringValue = "git@github.com:Other/New.git"
        form.input.value = "synthetic-npm"
        form.saveButton.performClick(nil)
        await settle(controller)
        XCTAssertNil(controller.editor)
        XCTAssertEqual(backend.saved.count, 1)
        XCTAssertEqual(backend.saved.first?.scope, .repo("github.com/other/new"))
        XCTAssertEqual(backend.saved.first?.name, "NPM_TOKEN")
        XCTAssertEqual(backend.saved.first?.value, "synthetic-npm")

        // A refusal keeps the editor open with the reason.
        backend.writeError = RemoteCredentialError.cancelled
        try button(controller, "Add Credential").performClick(nil)
        let again = try XCTUnwrap(controller.editor)
        again.nameField.stringValue = "OTHER"
        again.input.value = "v"
        again.saveButton.performClick(nil)
        await settle(controller)
        XCTAssertTrue(controller.editor === again)
        XCTAssertEqual(again.status.stringValue, RemoteCredentialError.cancelled.localizedDescription)
        controller.cancelPending()
    }

    func testAnotherManagersCredentialsAreNotWrittenFromHere() async throws {
        let backend = FakeCredentialBackend(.success(overview(.takeoverRequired(signer: "mgr-old"))))
        let controller = await panel(backend)
        XCTAssertTrue(texts(controller).contains { $0.contains("this Mac doesn't hold their keys") })
        XCTAssertFalse(try button(controller, "Add Credential").isEnabled)
        XCTAssertFalse(try button(controller, "Grant Missing").isEnabled)
    }

    func testCopyAuthenticatesThenOpensTheValueFromTheStation() async throws {
        for approved in [false, true] {
            let backend = FakeCredentialBackend(.success(overview()))
            backend.values["ANTHROPIC_API_KEY"] = "synthetic-anthropic"
            let pasteboard = NSPasteboard(name: .init("astation-test-\(UUID())"))
            let controller = await panel(backend, authenticate: approved, clipboard: CredentialClipboard(pasteboard: pasteboard))
            try table(controller).selectRowIndexes([0], byExtendingSelection: false)
            try button(controller, "Copy Value").performClick(nil)
            await settle(controller)
            XCTAssertEqual(backend.reads, approved ? 1 : 0)
            XCTAssertEqual(pasteboard.string(forType: .string), approved ? "synthetic-anthropic" : nil)
            XCTAssertFalse(texts(controller).contains("synthetic-anthropic"))
            pasteboard.releaseGlobally()
        }
    }

    func testDeleteNamesTheCredentialAndSaysWhenItIsTheReposLast() async throws {
        let backend = FakeCredentialBackend(.success(overview(globalNames: ["A_KEY", "B_KEY"])))
        var alerts: [NSAlert] = []
        let controller = await panel(backend) { alert, reply in alerts.append(alert); reply(.alertFirstButtonReturn) }
        let table = try table(controller)
        table.selectRowIndexes([0], byExtendingSelection: false)
        try button(controller, "Delete").performClick(nil)
        await settle(controller)
        XCTAssertFalse(alerts.last?.informativeText.contains("last credential") == true)
        table.selectRowIndexes([2], byExtendingSelection: false)
        try button(controller, "Delete").performClick(nil)
        await settle(controller)
        XCTAssertTrue(alerts.last?.informativeText.contains("last credential") == true)
        XCTAssertEqual(backend.deleted.map(\.scope), [.global, .repo("github.com/org/repo")])
        XCTAssertEqual(backend.deleted.map(\.name), ["A_KEY", "GITHUB_TOKEN"])
    }
}
