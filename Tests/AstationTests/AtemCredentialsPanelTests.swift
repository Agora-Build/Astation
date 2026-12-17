import AppKit
import AstationRemote
import XCTest
@testable import Menubar

@MainActor
private final class FakeCredentialBackend: AtemCredentialBackend {
    var stationName = "station.example"
    var result: Result<RemoteCredentialOverview, Error>
    var applied: [(change: RemoteCredentialChange, takeover: Bool)] = []
    var applyError: Error?
    var values: [String: String] = [:]
    var reads = 0
    var grants = 0

    init(_ result: Result<RemoteCredentialOverview, Error>) { self.result = result }

    func overview() async throws -> RemoteCredentialOverview { try result.get() }
    func apply(_ change: RemoteCredentialChange, takeover: Bool) async throws {
        if let applyError { throw applyError }
        applied.append((change, takeover))
    }
    func grantAccess() async throws -> Int { grants += 1; return 2 }
    func value(scope: RemoteCredentialScope, name: String) async throws -> String {
        reads += 1
        guard let value = values[name] else { throw RemoteCredentialError.notFound }
        return value
    }
    func defaultHosts(for scope: RemoteCredentialScope, among hosts: [String]) -> [String] {
        scope == .global ? hosts : hosts.filter { $0 == "dev-2" }
    }
}

private final class LegacyStorage: LocalCredentialStorage {
    var data: Data?
    func read() throws -> Data? { data }
    func write(_ data: Data, creating: Bool) throws { self.data = data }
}

@MainActor
final class AtemCredentialsPanelTests: XCTestCase {
    private let global = String(repeating: "aa", count: 32), project = String(repeating: "bb", count: 32)
    private var windows: [NSWindow] = []

    override func tearDown() {
        windows.forEach { $0.close() }
        windows = []
        super.tearDown()
    }

    private func overview(_ status: RemoteCredentialOverview.Status = .ready, globalNames: [String] = ["ANTHROPIC_API_KEY"],
        granted: Bool = true) -> RemoteCredentialOverview {
        let fetch = RemoteCredentialOverview.LastFetch(host: "dev-1", version: 2, at: Date(timeIntervalSince1970: 1_800_000_000))
        let scopes = status == .ready ? [
            RemoteCredentialOverview.Scope(scope: .global, label: "Global", scopeHmac: global, kid: "11111111",
                credentials: globalNames.map { .init(name: $0, version: 2, nameHmac: String(repeating: "cc", count: 32), lastFetch: fetch) },
                hosts: ["dev-1"]),
            RemoteCredentialOverview.Scope(scope: .project("github.com/org/repo"), label: "github.com/Org/Repo", scopeHmac: project,
                kid: "22222222", credentials: [.init(name: "GITHUB_TOKEN", version: 1, nameHmac: String(repeating: "dd", count: 32),
                    lastFetch: nil)], hosts: ["dev-1", "dev-2"]),
        ] : []
        let hosts = [
            RemoteCredentialOverview.Host(id: "dev-1", state: .bound(devicePub: Data(repeating: 1, count: 32)), indexGranted: granted,
                grantedScopes: granted ? [global, project] : []),
            RemoteCredentialOverview.Host(id: "dev-2", state: .bound(devicePub: Data(repeating: 2, count: 32)), indexGranted: false,
                grantedScopes: []),
            RemoteCredentialOverview.Host(id: "dev-3", state: .missing, indexGranted: false, grantedScopes: []),
        ]
        return RemoteCredentialOverview(status: status, directoryCounter: 4, scopes: scopes, hosts: hosts, fetchLogUnavailable: false)
    }

    private func panel(_ backend: FakeCredentialBackend, legacy: LocalCredentialStore? = nil, authenticate: Bool = true,
        clipboard: CredentialClipboard? = nil,
        confirm: @escaping (NSAlert, @escaping (NSApplication.ModalResponse) -> Void) -> Void = { _, _ in }) async -> CredentialsViewController {
        let controller = CredentialsViewController(backend: { backend }, legacyStore: { legacy },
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
        XCTAssertTrue(shown.contains { $0.contains("encrypted on station.example") && $0.contains("dev-1 (Global, github.com/Org/Repo)") })
        XCTAssertTrue(shown.contains("Host access: Global"))
        XCTAssertTrue(shown.contains("Granted"))
        XCTAssertTrue(shown.contains("Not granted"))
        XCTAssertTrue(shown.contains { $0.hasPrefix("Needs verification: run `atem pair verify`") })
        XCTAssertFalse(shown.contains { $0.contains("not available in this version") })
        XCTAssertTrue(try button(controller, "Grant Missing").isEnabled)
        XCTAssertFalse(try button(controller, "Save Access").isEnabled)
        XCTAssertTrue(try button(controller, "Move to Station…").superview?.isHidden == true)

        table.selectRowIndexes([1], byExtendingSelection: false)
        XCTAssertTrue(texts(controller).contains("Host access: github.com/Org/Repo"))
        XCTAssertTrue(texts(controller).contains("Not yet granted"), "dev-2 is ticked for the project but holds no grant")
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

    func testAddSealsForTheDefaultHostsAndClosesTheEditor() async throws {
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
        guard case .put(let scope, let label, let name, let value, let hosts)? = backend.applied.first?.change else {
            return XCTFail("\(backend.applied)")
        }
        XCTAssertEqual(scope, .project("github.com/other/new"))
        XCTAssertEqual(label, "github.com/Other/New")
        XCTAssertEqual(name, "NPM_TOKEN")
        XCTAssertEqual(value, "synthetic-npm")
        XCTAssertEqual(hosts, ["dev-2"])
        XCTAssertEqual(backend.applied.first?.takeover, false)

        // A refusal keeps the editor open with the reason.
        backend.applyError = RemoteCredentialError.cancelled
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

    func testTakeoverIsConfirmedBeforeAnythingIsSigned() async throws {
        for accept in [false, true] {
            let backend = FakeCredentialBackend(.success(overview(.takeoverRequired(signer: "mgr-old"))))
            var alerts: [NSAlert] = []
            let controller = await panel(backend) { alert, reply in alerts.append(alert); reply(accept ? .alertFirstButtonReturn : .alertSecondButtonReturn) }
            XCTAssertTrue(texts(controller).contains { $0.contains("takes over with new keys") })
            try button(controller, "Add Credential").performClick(nil)
            let form = try XCTUnwrap(controller.editor)
            form.nameField.stringValue = "TOKEN"
            form.input.value = "v"
            form.saveButton.performClick(nil)
            await settle(controller)
            XCTAssertEqual(alerts.first?.informativeText.contains("mgr-old"), true)
            XCTAssertEqual(backend.applied.map(\.takeover), accept ? [true] : [])
            controller.cancelPending()
        }
    }

    func testUntickingAHostSavesAccessAsARotation() async throws {
        let backend = FakeCredentialBackend(.success(overview()))
        let controller = await panel(backend)
        try table(controller).selectRowIndexes([1], byExtendingSelection: false)
        try button(controller, "dev-2").performClick(nil)
        XCTAssertTrue(try button(controller, "Save Access").isEnabled)
        try button(controller, "Save Access").performClick(nil)
        await settle(controller)
        guard case .setHosts(let scope, let hosts)? = backend.applied.first?.change else { return XCTFail("\(backend.applied)") }
        XCTAssertEqual(scope, .project("github.com/org/repo"))
        XCTAssertEqual(hosts, ["dev-1"])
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

    func testDeletingAScopesLastCredentialRemovesTheScope() async throws {
        let backend = FakeCredentialBackend(.success(overview(globalNames: ["A_KEY", "B_KEY"])))
        var alerts: [NSAlert] = []
        let controller = await panel(backend) { alert, reply in alerts.append(alert); reply(.alertFirstButtonReturn) }
        let table = try table(controller)
        table.selectRowIndexes([0], byExtendingSelection: false)
        try button(controller, "Delete").performClick(nil)
        await settle(controller)
        table.selectRowIndexes([2], byExtendingSelection: false)
        try button(controller, "Delete").performClick(nil)
        await settle(controller)
        XCTAssertTrue(alerts.last?.informativeText.contains("last credential") == true)
        guard backend.applied.count == 2, case .delete(.global, "A_KEY") = backend.applied[0].change,
              case .removeScope(.project("github.com/org/repo")) = backend.applied[1].change else {
            return XCTFail("\(backend.applied)")
        }
    }

    func testLocalOnlyCredentialsMoveInOneApprovedWriteThenLeaveThisMac() async throws {
        for fails in [true, false] {
            let storage = LegacyStorage(), legacy = LocalCredentialStore(account: "test", storage: storage)
            try legacy.save(name: "EXAMPLE_KEY", project: nil, value: "synthetic-one", expectedRevision: nil)
            try legacy.save(name: "my key", project: "git@github.com:Org/Repo.git", value: "synthetic-two",
                expectedRevision: legacy.snapshot().revision)
            try legacy.save(name: "!!!", project: nil, value: "synthetic-three", expectedRevision: legacy.snapshot().revision)
            let backend = FakeCredentialBackend(.success(overview()))
            if fails { backend.applyError = RemoteCredentialError.cancelled }
            var alerts: [NSAlert] = []
            let controller = await panel(backend, legacy: legacy) { alert, reply in alerts.append(alert); reply(.alertFirstButtonReturn) }
            let move = try button(controller, "Move to Station…")
            XCTAssertFalse(move.superview?.isHidden ?? true)
            XCTAssertTrue(texts(controller).contains { $0.hasPrefix("3 credential(s) are saved only on this Mac") })
            move.performClick(nil)
            await settle(controller)
            let text = try XCTUnwrap(alerts.first?.informativeText)
            XCTAssertTrue(text.contains("my_key (github.com/Org/Repo), renamed from “my key”"), text)
            XCTAssertTrue(text.contains("“!!!” stays on this Mac"), text)
            XCTAssertFalse(text.contains("synthetic"))
            let left = try legacy.snapshot().entries.map(\.name).sorted()
            if fails {
                XCTAssertEqual(left, ["!!!", "EXAMPLE_KEY", "my key"])
                continue
            }
            XCTAssertEqual(left, ["!!!"])
            guard case .batch(let puts)? = backend.applied.first?.change, puts.count == 2,
                  case .put(.project("github.com/org/repo"), "github.com/Org/Repo", "my_key", "synthetic-two", let projectHosts) = puts[0],
                  case .put(.global, nil, "EXAMPLE_KEY", "synthetic-one", let globalHosts) = puts[1] else {
                return XCTFail("\(backend.applied)")
            }
            XCTAssertEqual(globalHosts, ["dev-1"], "an existing scope keeps its hosts")
            XCTAssertEqual(projectHosts, ["dev-1", "dev-2"])
        }
    }

    func testMovableNamesFollowAtemsNameRule() {
        XCTAssertEqual(CredentialsViewController.movableName("OPENAI_API_KEY"), "OPENAI_API_KEY")
        XCTAssertEqual(CredentialsViewController.movableName("my key"), "my_key")
        XCTAssertEqual(CredentialsViewController.movableName("-lead"), "lead")
        XCTAssertEqual(CredentialsViewController.movableName("clé"), "cl_")
        XCTAssertEqual(CredentialsViewController.movableName(String(repeating: "a", count: 80))?.count, 64)
        XCTAssertNil(CredentialsViewController.movableName("!!!"))
    }
}
