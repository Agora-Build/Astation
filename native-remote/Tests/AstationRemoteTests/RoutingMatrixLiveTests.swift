import AtemClient
import CryptoKit
import Foundation
import XCTest
@testable import AstationRemote

/// Astation #64's actual-runtime routing matrix: the native phone code, with software keys, as the
/// sole manager and the independent controller of a disposable actual Atem host, on the isolated
/// two-replica Station of scripts/routing-matrix. Skipped unless RM_ROOT names that run's directory.
/// Each step restores the phone from RM_ROOT/phone, so scripts/routing-matrix/run.py runs them in order.
@MainActor
final class RoutingMatrixLiveTests: XCTestCase {
    private var rig: MatrixRig!

    override func setUp() async throws {
        guard let root = ProcessInfo.processInfo.environment["RM_ROOT"] else {
            throw XCTSkip("Run through scripts/routing-matrix/run.py (isolated Station and disposable Atem host)")
        }
        rig = try await MatrixRig(root: URL(fileURLWithPath: root))
    }

    /// The phone becomes the account's first manager and pairs the actual host by its code.
    func testStep1PairHost() async throws {
        let phone = try rig.phone()
        if try phone.setupState() != .enrolled {
            let kit = try await phone.prepareHomeManager(name: "Routing matrix phone", current: { true }) { _ in true }
            try rig.phone().confirmHomeKitSaved(RemoteRecoveryKit(text: kit.text()))
            rig.log("first manager: account \(kit.accountID) genesis \(kit.genesisHash)")
        }
        let manager = try rig.phone()
        XCTAssertTrue(try manager.canPairHost())
        for stale in ["host/pair-code", "host/host-safety-code", "host/phone-safety-code"] {
            try? FileManager.default.removeItem(at: rig.root.appendingPathComponent(stale))
        }
        let pairProcess = try rig.spawn(["host.py", "pair"])
        let code = try await rig.waitForFile("host/pair-code", seconds: 60)
        var state = NativePairingState.idle
        let box = PairingBox()
        box.pairing = try manager.beginHostPairing(code: code, label: "Routing matrix phone", current: { true },
            observe: { [rig] next in state = next; rig?.log("pairing state \(next)") },
            review: { [rig] request in
                rig?.log("pairing request from host \(request.host) name \(request.name)")
                Task { @MainActor in
                    do { try await box.pairing?.allow(request) } catch { rig?.log("allow failed: \(error)") }
                }
            },
            compare: { [rig] safety in
                guard let rig else { return }
                rig.log("manager safety code \(safety.code) for host \(safety.host)")
                try? rig.write("host/phone-safety-code", safety.code)
                box.pairing?.confirm(safety, authenticate: { true })
            })
        try await rig.wait("pairing verified", seconds: 240) {
            if case .failed(let reason) = state { XCTFail("pairing failed: \(reason)"); return true }
            return state == .verified
        }
        XCTAssertEqual(state, .verified)
        try await rig.waitForExit(pairProcess, seconds: 120, expect: 0)
        box.pairing?.cancel()
        let log = try await manager.refreshCustodyMembership(current: { true })
        let hosts = try manager.savedHosts()
        rig.log("paired hosts \(hosts.map { "\($0.atem_device_id) gen \($0.host_trust_gen)" }) head seq \(log.head().seq)")
        XCTAssertEqual(hosts.count, 1)
        try rig.write("phone/host", hosts[0].atem_device_id)
    }

    /// An independent controller (the phone's own Station socket, no manager room) saves a request id,
    /// submits one prompt and waits until the host accepts it. RM_TAG names the saved request.
    func testStep2SubmitPrompt() async throws {
        let tag = rig.tag
        let controller = try await MatrixController.open(rig, "submit \(tag)")
        defer { controller.close() }
        let session = try await controller.session()
        let request = UUID().uuidString.lowercased()
        try rig.write("phone/request-\(tag)", "\(session.sessionId) \(request)")
        rig.log("saved request \(tag) \(request) for session \(session.sessionId) before its single submission")
        try controller.perform(.prompt(session: session.sessionId, request: request,
            text: "Routing matrix \(tag): answer with one line."))
        let receipt = try await controller.waitJSON("accepted receipt \(tag)", seconds: 60) {
            $0.contains(request) && ($0.contains(#""accepted""#) || $0.contains(#""executing""#))
        }
        rig.log("host accepted \(tag): \(receipt)")
    }

    /// A fresh controller recovers the saved request's receipt without submitting it again.
    func testStep3RecoverReceipt() async throws {
        let tag = rig.tag
        let saved = try XCTUnwrap(rig.read("phone/request-\(tag)")).split(separator: " ").map(String.init)
        let (session, request) = (saved[0], saved[1])
        let expected = ProcessInfo.processInfo.environment["RM_EXPECT"] ?? "completed"
        let controller = try await MatrixController.open(rig, "recover \(tag)")
        defer { controller.close() }
        let listed = try await controller.session()
        XCTAssertEqual(listed.sessionId, session, "the same agent session")
        try controller.perform(.receipts(session: session, requests: [request]))
        let receipt = try await controller.waitJSON("\(expected) receipt \(tag)", seconds: 60) {
            $0.contains(request) && $0.contains(#""state":"\#(expected)""#)
        }
        rig.log("recovered \(tag) receipt: \(receipt)")
        try rig.write("phone/recovered-\(tag)", receipt)
    }

    /// Opens a turn with one prompt, then the scripted agent asks for a tool permission: the host opens an
    /// approval and signs a sealed push hint to each control member (here the phone) for the Station's ingress.
    func testStepOpenApproval() async throws {
        let tag = rig.tag
        let controller = try await MatrixController.open(rig, "approval \(tag)")
        defer { controller.close() }
        let session = try await controller.session()
        let request = UUID().uuidString.lowercased()
        try rig.write("phone/request-\(tag)", "\(session.sessionId) \(request)")
        try controller.perform(.prompt(session: session.sessionId, request: request,
            text: "Routing matrix \(tag): run one harmless command."))
        try await controller.waitJSON("accepted receipt \(tag)", seconds: 60) {
            $0.contains(request) && ($0.contains(#""accepted""#) || $0.contains(#""executing""#))
        }
        let ask = ProcessInfo.processInfo.environment["RM_ASK"] ?? "1"
        try await rig.run(["host.py", "fake", "ask", ask, "Bash"])
        let approval = try await controller.waitJSON("approval \(tag)", seconds: 60) {
            $0.contains("approval_id") && $0.contains(session.sessionId) && !$0.contains("resolved")
        }
        let id = try XCTUnwrap(approval.range(of: #""approval_id":"([0-9a-f-]{36})""#, options: .regularExpression)
            .map { String(approval[$0].dropFirst(15).dropLast(1)) })
        try rig.write("phone/approval-\(tag)", "\(session.sessionId) \(id)")
        rig.log("approval \(tag) open: \(id)")
    }

    /// A fresh controller answers the saved approval once (allow once): the host resolves it and signs the
    /// resolved hint for the Station's ingress.
    func testStepAnswerApproval() async throws {
        let tag = rig.tag
        let saved = try XCTUnwrap(rig.read("phone/approval-\(tag)")).split(separator: " ").map(String.init)
        let (session, approval) = (saved[0], saved[1])
        let controller = try await MatrixController.open(rig, "answer \(tag)")
        defer { controller.close() }
        _ = try await controller.session()
        let request = UUID().uuidString.lowercased()
        try controller.perform(.approval(session: session, request: request, approval: approval, decision: .allowOnce,
            rule: nil, message: nil))
        let receipt = try await controller.waitJSON("approval receipt \(tag)", seconds: 60) {
            $0.contains(request) && ($0.contains(#""completed""#) || $0.contains(#""rejected""#))
        }
        rig.log("approval \(tag) answered: \(receipt)")
    }

    /// The phone, as manager, removes the host's membership (signed `remove_host`, committed at the Station).
    func testStepRemoveHost() async throws {
        let phone = try rig.phone()
        let log = try await phone.refreshCustodyMembership(current: { true })
        let host = try XCTUnwrap(phone.savedHosts().first)
        rig.log("removing host \(host.atem_device_id) gen \(host.host_trust_gen) at head \(log.head().seq)")
        try await phone.removeHost(genesis: log.genesisHash(), head: log.head().hash, host: host.atem_device_id,
            generation: host.host_trust_gen, current: { true }, credentials: RemotePhoneCredentialFollow(current: { true }),
            confirm: { true })
        let after = try await phone.refreshCustodyMembership(current: { true })
        rig.log("host removed: head \(after.head().seq); hosts now \(try RemotePhoneEnrollment.hosts(in: after).map(\.atem_device_id))")
    }

    /// Scenario 3, admission: the host's reconnect is in flight with its route proof held by the front
    /// (sent, not yet admitted) while the manager removes the host. Released, that old-generation proof
    /// must be refused and no binding may return.
    func testStepRemoveWhileProofPending() async throws {
        let front = rig.root.appendingPathComponent("logs/front.log")
        let start = (try? Data(contentsOf: front).count) ?? 0
        func lines() -> [String] {
            guard let data = try? Data(contentsOf: front), data.count > start else { return [] }
            return String(decoding: data[start...], as: UTF8.self).split(separator: "\n").map(String.init)
        }
        try await rig.run(["station.py", "hold-proof", "on"])
        defer { Task { @MainActor [rig] in try? await rig?.run(["station.py", "hold-proof", "off"]) } }
        try await rig.run(["station.py", "kick-host"])
        try await rig.wait("held proof", seconds: 40) { lines().contains { $0.hasSuffix("HOLD proof") } }
        rig.log("host route proof held in transit: \(lines().filter { $0.contains("relay host_route") || $0.contains("HOLD") })")
        try await testStepRemoveHost()
        try await rig.run(["station.py", "hold-proof", "off"])
        try await rig.wait("verdict on the held proof", seconds: 20) {
            lines().contains { $0.contains("host_route_refused") || $0.contains("host_route_ok") }
        }
        let verdicts = lines().filter { $0.contains("host_route_refused") || $0.contains("host_route_ok") }
        rig.log("verdicts after release: \(verdicts)")
        XCTAssertTrue(verdicts.first?.contains("host_route_refused") == true, "\(verdicts)")
    }

    /// Scenario 3, queued frames and replies: a controller channel stays open (on the other replica) while
    /// the manager removes the host. Reads keep going out every 100 ms; after the removal commits no reply
    /// may come back through the old generation's binding.
    func testStepRemovalFencesOpenChannel() async throws {
        let controller = try await MatrixController.open(rig, "fence")
        defer { controller.close() }
        let session = try await controller.session()
        controller.quiet = true
        var sent: [(Date, String)] = []
        var stop = false
        let pump = Task { @MainActor in
            while !stop {
                if !controller.closed, let request = try? controller.relay?.perform(.receipts(session: session.sessionId,
                    requests: [UUID().uuidString.lowercased()])) { sent.append((Date(), request)) }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        try await Task.sleep(for: .seconds(2))
        let before = controller.messages.count
        try await testStepRemoveHost()
        let committed = Date()
        try await Task.sleep(for: .seconds(5))
        stop = true
        _ = await pump.value
        let replies = controller.replyTimes.filter { $0.0 > committed }
        rig.log("fence: \(sent.count) reads sent (\(sent.filter { $0.0 > committed }.count) after the commit); " +
            "\(controller.replyTimes.filter { $0.0 <= committed }.count) replies before, \(replies.count) after " +
            "(latest \(replies.map { Int($0.0.timeIntervalSince(committed) * 1000) }.max() ?? -1) ms after); " +
            "messages since removal began: \(controller.messages.count - before); channel closed \(controller.closed)")
        XCTAssertTrue(replies.allSatisfy { $0.0.timeIntervalSince(committed) < 0.25 }, "replies kept arriving after removal")
    }

    /// A fresh controller reaches the host and lists its session (the route is usable).
    func testStepReachable() async throws {
        let controller = try await MatrixController.open(rig, "reachability \(rig.tag)")
        defer { controller.close() }
        let session = try await controller.session()
        rig.log("reachable: session \(session.sessionId) state \(session.state) activity \(session.activity)")
    }
}

private final class PairingBox { var pairing: RemotePhonePairing? }

/// One independent controller attachment: `RemotePhoneEnrollment.connect` over /api/remote/v1/channels.
@MainActor
final class MatrixController {
    private let rig: MatrixRig
    private let label: String
    var quiet = false
    private(set) var relay: RemoteRelayClient?
    private(set) var welcome: WelcomeInfo?
    private(set) var closed = false
    private(set) var messages: [String] = []
    /// When each reply (a session message with `re`) arrived.
    private(set) var replyTimes: [(Date, String)] = []

    private init(rig: MatrixRig, label: String) {
        self.rig = rig
        self.label = label
    }

    static func open(_ rig: MatrixRig, _ label: String, seconds: Double = 60) async throws -> MatrixController {
        let controller = MatrixController(rig: rig, label: label)
        let phone = try rig.phone()
        let host = try XCTUnwrap(phone.savedHosts().first)
        let started = Date()
        controller.relay = try await phone.connect(to: host, current: { true }, confirm: { true }) { [weak controller] event in
            controller?.observe(event)
        }
        try await rig.wait("\(label) welcome", seconds: seconds) {
            if controller.closed { throw MatrixError.closed(label) }
            return controller.welcome != nil
        }
        let welcome = controller.welcome!
        rig.log("\(label): channel ready in \(Int(Date().timeIntervalSince(started) * 1000)) ms; host \(welcome.atemDeviceId) " +
            "gen \(welcome.hostTrustGen) head \(welcome.head.seq) attachment \(welcome.attachmentGen) runtime \(welcome.runtimeGen) " +
            "features \(welcome.features.sorted())")
        return controller
    }

    private func observe(_ event: RemoteAgentChannel.Event) {
        switch event {
        case .ready(let info): welcome = info
        case .phase: break
        case .closed(let error):
            closed = true
            rig.log("\(label): channel closed \(error.map { "\($0)" } ?? "")")
        case .update(let update):
            let text: String
            switch update {
            case let .session(op, _, re, json):
                text = "session \(op) \(json)"
                if let re { replyTimes.append((Date(), re)) }
            case let .family(family, op, json): text = "\(family) \(op ?? "-") \(json)"
            case let .error(code, re, detail, _): text = "error \(code) re \(re ?? "-") \(detail ?? "")"
            case let .fenced(code, detail, _): text = "fenced \(code) \(detail ?? "")"
            case let .registry(outcome): text = "registry \(outcome)"
            case let .lease(session, outcome): text = "lease \(session) \(outcome)"
            default: text = "\(update)"
            }
            messages.append(text)
            if !quiet { rig.log("\(label): \(text.count > 700 ? String(text.prefix(700)) + "…" : text)") }
        }
    }

    func perform(_ operation: RemoteAgentOperation) throws {
        guard let relay else { throw MatrixError.closed(label) }
        try relay.perform(operation)
    }

    func session() async throws -> SessionInfo {
        try perform(.list)
        try await rig.wait("\(label) sessions", seconds: 30) {
            if closed { throw MatrixError.closed(label) }
            return relay?.sessions.isEmpty == false
        }
        return relay!.sessions[0]
    }

    @discardableResult
    func waitJSON(_ what: String, seconds: Double, _ match: (String) -> Bool) async throws -> String {
        var found: String?
        try await rig.wait("\(label) \(what)", seconds: seconds) {
            found = messages.last(where: match)
            if found == nil, closed { throw MatrixError.closed(label) }
            return found != nil
        }
        return found!
    }

    func close() {
        relay?.disconnect()
        relay = nil
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

/// Phone storage that unsigned tests can keep: checkpoint stores as files under RM_ROOT/phone.
private struct FileCheckpointBackend: RecoveryCheckpointBackend {
    let path: URL
    func read() throws -> Data? { try? Data(contentsOf: path) }
    func write(_ data: Data, creating: Bool) throws {
        if creating, FileManager.default.fileExists(atPath: path.path) { throw RemoteRecoveryStoreError.changed }
        try data.write(to: path, options: .atomic)
    }
}

@MainActor
final class MatrixRig {
    let root: URL
    let repo: URL
    let origin: String
    let issuer: String
    let subject: String
    let transport: RemoteRecoveryHTTP
    private let identityIssuer = "https://issuer.example.test"
    private let tokens: TokenSource
    private var identity: RemoteAppleDeviceIdentity?
    var tag: String { ProcessInfo.processInfo.environment["RM_TAG"] ?? "s1" }

    init(root: URL) async throws {
        self.root = root
        repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let environment = ProcessInfo.processInfo.environment
        origin = environment["RM_ORIGIN"] ?? "http://127.0.0.1:58461"
        issuer = environment["RM_ISSUER"] ?? "http://127.0.0.1:58460"
        guard URL(string: origin)?.host == "127.0.0.1", URL(string: issuer)?.host == "127.0.0.1" else {
            throw XCTSkip("The routing matrix uses loopback services only")
        }
        for directory in ["phone", "phone/stores", "logs"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(directory), withIntermediateDirectories: true)
        }
        let stores = root.appendingPathComponent("phone/stores")
        RemoteRecoveryStore.testStorage = (stores, { name in
            let file = SHA256.hash(data: Data(name.utf8)).map { String(format: "%02x", $0) }.joined()
            return FileCheckpointBackend(path: stores.appendingPathComponent(file + ".bin"))
        })
        tokens = try await TokenSource.login(issuer: issuer, resource: origin)
        subject = await tokens.subject
        let source = tokens
        transport = try RemoteRecoveryHTTP(relayURL: origin, accessToken: { try await source.token() })
        let saved = root.appendingPathComponent("phone/subject")
        if let previous = try? String(contentsOf: saved), previous != subject {
            throw XCTSkip("The issuer restarted with a new account; start a new run directory")
        }
        try subject.write(to: saved, atomically: true, encoding: .utf8)
        log("signed in to \(issuer) as \(subject); Station \(origin)")
    }

    func log(_ message: String) {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let line = "\(formatter.string(from: Date())) phone: \(message)"
        print(line)
        let path = root.appendingPathComponent("logs/phone.log")
        if let handle = try? FileHandle(forWritingTo: path) {
            handle.seekToEndOfFile(); handle.write(Data((line + "\n").utf8)); try? handle.close()
        } else { try? Data((line + "\n").utf8).write(to: path) }
    }

    func phone() throws -> RemotePhoneEnrollment {
        let checkpoint = root.appendingPathComponent("phone/checkpoint.bin")
        if identity == nil {
            let file = root.appendingPathComponent("phone/identity.bin")
            identity = try RemoteAppleDeviceIdentity(issuer: identityIssuer, accountID: subject, crypto: SoftwareDeviceCryptography(),
                read: { try? Data(contentsOf: file) }, write: { try $0.write(to: file, options: .atomic) })
        }
        return RemotePhoneEnrollment(issuer: identityIssuer, owner: subject, station: origin, transport: transport,
            identity: identity!, read: { try? Data(contentsOf: checkpoint) },
            write: { try $0.write(to: checkpoint, options: .atomic) }, now: RemoteSystemClock.now)
    }

    func write(_ relative: String, _ text: String) throws {
        try text.write(to: root.appendingPathComponent(relative), atomically: true, encoding: .utf8)
    }

    func read(_ relative: String) -> String? {
        (try? String(contentsOf: root.appendingPathComponent(relative)))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func waitForFile(_ relative: String, seconds: Double) async throws -> String {
        var value: String?
        try await wait(relative, seconds: seconds) {
            value = read(relative)
            return value?.isEmpty == false
        }
        return value!
    }

    func wait(_ what: String, seconds: Double, _ condition: () throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while try !condition() {
            guard Date() < deadline else { throw MatrixError.timeout(what) }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// One of scripts/routing-matrix's commands, with this run's RM_ROOT.
    func spawn(_ arguments: [String]) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [repo.appendingPathComponent("scripts/routing-matrix/" + arguments[0]).path] + arguments.dropFirst()
        var environment = ProcessInfo.processInfo.environment
        environment["RM_ROOT"] = root.path
        process.environment = environment
        try process.run()
        return process
    }

    @discardableResult
    func run(_ arguments: [String]) async throws -> Int32 {
        let process = try spawn(arguments)
        try await waitForExit(process, seconds: 300, expect: nil)
        return process.terminationStatus
    }

    func waitForExit(_ process: Process, seconds: Double, expect: Int32?) async throws {
        try await wait("exit of \(process.arguments ?? [])", seconds: seconds) { !process.isRunning }
        if let expect { XCTAssertEqual(process.terminationStatus, expect, "\(process.arguments ?? [])") }
    }
}

enum MatrixError: Error { case timeout(String), closed(String) }

/// The loopback issuer's PKCE login with its consent click; access tokens last 300 s, so refresh early.
actor TokenSource {
    private let client: AccountOIDCClient
    private var login: AccountLoginSession
    private var obtained = Date()
    var subject: String { login.subject }

    private init(client: AccountOIDCClient, login: AccountLoginSession) {
        self.client = client
        self.login = login
    }

    static func login(issuer: String, resource: String) async throws -> TokenSource {
        let configuration = try AccountOIDCConfiguration(issuer: issuer, clientID: "astation-local-r9",
            resource: resource, requiredScope: "astation.remote")
        let client = AccountOIDCClient(configuration: configuration)
        let attempt = try AccountLoginAttempt()
        let callback = "http://127.0.0.1:58432/callback"
        let url = try await client.authorizationURL(attempt: attempt, redirectURI: callback)
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (html, _) = try await session.data(from: url)
        let text = String(decoding: html, as: UTF8.self)
        let expression = try NSRegularExpression(pattern: #"name="request" value="([A-Za-z0-9_-]+)""#)
        guard let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else {
            throw MatrixError.timeout("issuer consent page")
        }
        let id = (text as NSString).substring(with: match.range(at: 1))
        var consent = URLRequest(url: URL(string: issuer + "/authorize")!)
        consent.httpMethod = "POST"
        consent.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        consent.httpBody = Data("request=\(id)".utf8)
        let (_, answer) = try await session.data(for: consent)
        guard let location = (answer as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location"),
              let redirect = URLComponents(string: location), let query = redirect.percentEncodedQuery else {
            throw MatrixError.timeout("issuer redirect")
        }
        let code = try attempt.callbackCode(method: "GET", uri: "/callback?" + query)
        return TokenSource(client: client, login: try await client.exchange(code: code, attempt: attempt, redirectURI: callback))
    }

    func token() async throws -> String {
        if Date().timeIntervalSince(obtained) > 200 {
            login = try await client.refresh(login)
            obtained = Date()
        }
        return login.accessToken
    }
}
