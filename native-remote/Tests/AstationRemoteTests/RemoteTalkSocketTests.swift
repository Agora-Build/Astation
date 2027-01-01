import Foundation
import Network
import XCTest
@testable import AstationRemote

/// The Station's side of discussions, on loopback. It answers each message with what `answer` says.
private final class TalkStation: @unchecked Sendable {
    enum Reply { case text(String), hangUp }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "talk-station")
    private let lock = NSLock()
    private var said: [[String: Any]] = []
    private var lines: [NWConnection] = []
    private let asked: Tokens
    var answer: ([String: Any]) -> [Reply] = { _ in [] }
    /// Doesn't answer pings.
    var isDead = false

    private final class Tokens: @unchecked Sendable { var all: [String] = [] }

    init() throws {
        let asked = Tokens(), lock = lock, queue = queue
        self.asked = asked
        let parameters = NWParameters.tcp, options = NWProtocolWebSocket.Options()
        options.autoReplyPing = false
        options.setClientRequestHandler(queue) { _, headers in
            lock.withLock { asked.all.append(headers.first { $0.name == "Authorization" }?.value ?? "") }
            return .init(status: .accept, subprotocol: nil)
        }
        parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async -> UInt16 {
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            lock.withLock { self.lines.append(connection) }
            connection.start(queue: queue)
            receive(on: connection)
        }
        return await withCheckedContinuation { continuation in
            listener.stateUpdateHandler = { [listener] state in
                guard case .ready = state else { return }
                listener.stateUpdateHandler = nil
                continuation.resume(returning: listener.port!.rawValue)
            }
            listener.start(queue: queue)
        }
    }

    func stop() { listener.cancel(); hangUp() }
    func hangUp() { lock.withLock { lines }.forEach { $0.cancel() } }
    var messages: [[String: Any]] { lock.withLock { said } }
    var ops: [String] { messages.map { $0["op"] as? String ?? "" } }
    var tokens: [String] { lock.withLock { asked.all } }

    func send(_ text: String) { if let line = lock.withLock({ lines.last }) { send(text, on: line) } }

    private func receive(on connection: NWConnection) {
        connection.receiveMessage { [weak self] data, context, _, error in
            guard let self, error == nil, let data else { return }
            let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            if metadata?.opcode == .ping {
                if !isDead {
                    let context = NWConnection.ContentContext(identifier: "pong", metadata: [NWProtocolWebSocket.Metadata(opcode: .pong)])
                    connection.send(content: data, contentContext: context, completion: .idempotent)
                }
            } else if let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                lock.withLock { self.said.append(message) }
                for reply in answer(message) {
                    switch reply {
                    case .text(let text): send(text, on: connection)
                    case .hangUp:
                        let context = NWConnection.ContentContext(identifier: "close", metadata: [NWProtocolWebSocket.Metadata(opcode: .close)])
                        return connection.send(content: nil, contentContext: context, completion: .contentProcessed { _ in connection.cancel() })
                    }
                }
            }
            receive(on: connection)
        }
    }

    private func send(_ text: String, on connection: NWConnection) {
        let context = NWConnection.ContentContext(identifier: "frame", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
        connection.send(content: Data(text.utf8), contentContext: context, completion: .idempotent)
    }
}

private let startedReply = #"{"op":"started","talk":"talk-1","app_id":"app","channel":"talk-1","uid":1,"token":"007x","agent_uid":2,"minutes":30}"#

@MainActor
final class RemoteTalkSocketTests: XCTestCase {
    private var station: TalkStation!
    private var socket: RemoteTalkSocket!
    private var heard: [RemoteTalkReply] = []

    override func tearDown() async throws {
        socket?.stop()
        station?.stop()
    }

    private func connect(ping: Duration = .seconds(10), lost: Duration = .seconds(30), longestRequest: TimeInterval = 30,
        token: @escaping @Sendable () async throws -> String = { "account-token" }) async throws {
        station = try TalkStation()
        station.answer = { $0["op"] as? String == "start" ? [.text(startedReply)] : $0["op"] as? String == "resume" ? [.text(#"{"op":"resumed"}"#)] : [] }
        let http = try RemoteRecoveryHTTP(relayURL: "http://127.0.0.1:\(await station.start())", configuration: .ephemeral,
            longestRequest: longestRequest, accessToken: token)
        socket = RemoteTalkSocket(connect: { try await http.talkSocket() }, timing: .init(ping: ping, lost: lost, retry: .milliseconds(50)))
        socket.heard = { [weak self] in self?.heard.append($0) }
    }

    private func start() { socket.start(about: "Agent: Claude", agent: "Claude\n" + String(repeating: "x", count: 200), chat: "Portal", language: "zh-Hans-CN", names: ["Atem\n"], canvas: true, room: nil) }

    private func until(_ what: String, _ met: () -> Bool) async throws {
        for _ in 0..<400 where !met() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(met(), what)
    }

    func testALineOfALockedPhoneComesBackWithTheTokenItHad() async throws {
        let phone = Phone(), token = RemoteTalkToken { try phone.read() }
        try await connect { try await token.current() }
        start()
        try await until("started") { heard.count == 1 }
        phone.saved = .failure(AccountLoginError.storage)
        station.hangUp()
        try await until("resumed") { station.ops == ["start", "resume"] }
        phone.saved = .success("newer-token")
        station.hangUp()
        try await until("resumed again") { station.ops == ["start", "resume", "resume"] }
        XCTAssertEqual(station.tokens, ["Bearer account-token", "Bearer account-token", "Bearer newer-token"])

        // Signed out isn't locked, and a line that never was there has none.
        phone.saved = .failure(AccountLoginError.changed)
        await XCTAssertThrowsAsync(try await token.current())
        phone.saved = .failure(AccountLoginError.storage)
        await XCTAssertThrowsAsync(try await RemoteTalkToken { try phone.read() }.current())
    }

    @MainActor private final class Phone {
        var saved: Result<String, Error> = .success("account-token")
        func read() throws -> String { try saved.get() }
    }

    private func XCTAssertThrowsAsync(_ read: @autoclosure () async throws -> String) async {
        do { XCTFail(try await read()) } catch {}
    }

    func testStartsWithTheAccountsTokenAndCarriesBothWays() async throws {
        try await connect()
        start()
        try await until("started") { heard.count == 1 }
        XCTAssertEqual(heard, [.started(.init(talk: "talk-1", appID: "app", channel: "talk-1", uid: 1, token: "007x"))])
        XCTAssertEqual(station.tokens, ["Bearer account-token"])
        let first = station.messages[0]
        XCTAssertEqual(first["about"] as? String, "Agent: Claude")
        XCTAssertEqual(first["agent"] as? String, "Claude" + String(repeating: "x", count: 94), "the Station takes 100 plain characters")
        XCTAssertEqual(first["language"] as? String, "zh-Hans-CN")
        XCTAssertEqual(first["canvas"] as? Bool, true)

        station.send(#"{"op":"call","call":"r1_a","tool":"show_message","arguments":{"text":"Run the tests"}}"#)
        station.send(#"{"op":"call","call":"r1_b","tool":"send_message","arguments":{}}"#)
        station.send(#"{"op":"call","call":"r1_c","tool":"ask_agent","arguments":{"question":"Is it tested?"}}"#)
        station.send(#"{"op":"call","call":"r1_d","tool":"approve","arguments":{}}"#)
        station.send(#"{"op":"call","call":"r1_e","tool":"see_canvas","arguments":{}}"#)
        station.send(#"{"op":"draw","call":"r1_f","changes":[{"do":"add","id":"v1","x":10.5},null]}"#)
        station.send(#"{"op":"call","call":"r1_f","tool":"draw","arguments":{}}"#)
        station.send(#"{"op":"call","call":"r1_g","tool":"show_message","arguments":{"text":"Add this","canvas":true}}"#)
        station.send(#"{"op":"something new"}"#)
        station.send(#"{"op":"error","code":"ai_unavailable"}"#)
        // An error after `started` isn't the end.
        try await until("calls") { heard.count == 10 }
        XCTAssertEqual(Array(heard.dropFirst()), [.call(id: "r1_a", .showMessage("Run the tests")), .call(id: "r1_b", .sendMessage),
            .call(id: "r1_c", .askAgent("Is it tested?")), .call(id: "r1_d", .unknown), .call(id: "r1_e", .seeCanvas),
            .draw(call: "r1_f", changes: [.fields(["do": .text("add"), "id": .text("v1"), "x": .number(10.5)]), .nothing]), .call(id: "r1_f", .draw),
            .call(id: "r1_g", .showMessage("Add this", canvas: true)), .error("ai_unavailable")])

        socket.send(.result(call: "r1_a", .shown))
        socket.send(.result(call: "r1_b", .error("not confirmed")))
        socket.send(.tell("[Claude finished] Done."))
        socket.send(.context(about: "Agent: Claude\nNew"))
        socket.send(.context(about: "Agent: Claude\nNew", canvas: true))
        socket.send(.result(call: "r1_e", .canvas(["canvas": .text("Wide"), "things": .list([.fields(["x": .number(10)])])])))
        socket.send(.result(call: "r1_f", .drew(drawn: 6, leftOut: 1)))
        socket.send(.result(call: "r1_f", .drew(drawn: 6, leftOut: 0)))
        try await until("said") { station.messages.count == 9 }
        XCTAssertEqual(station.ops, ["start", "result", "result", "tell", "context", "context", "result", "result", "result"])
        XCTAssertEqual(station.messages[4...5].map { $0["canvas"] as? Bool }, [nil, true])
        XCTAssertEqual(station.messages[6...8].map { $0["result"] as? NSDictionary }, [["canvas": "Wide", "things": [["x": 10]]], ["drawn": 6, "left_out": 1], ["drawn": 6]])
        XCTAssertEqual(station.messages[1]["result"] as? [String: Bool], ["shown": true])
        XCTAssertEqual(station.messages[2]["result"] as? [String: String], ["error": "not confirmed"])

        socket.stop()
        try await until("stop") { station.ops.last == "stop" }
        XCTAssertEqual(heard.count, 10)
    }

    func testResumesAfterADropAndSaysThenWhatWaited() async throws {
        try await connect()
        start()
        try await until("started") { heard.count == 1 }
        station.hangUp()
        try await until("resume") { station.ops.contains("resume") }
        XCTAssertEqual(station.messages[1]["talk"] as? String, "talk-1")
        socket.send(.tell("[Claude finished] Done."))
        try await until("told") { station.ops == ["start", "resume", "tell"] }
        XCTAssertEqual(station.tokens.count, 2)
        XCTAssertEqual(heard.count, 1, "nobody needs to know")
    }

    func testWhatIsSaidWhileTheLineIsGoneWaits() async throws {
        try await connect()
        nonisolated(unsafe) var refused = 0
        station.answer = { message in
            guard message["op"] as? String == "resume" else { return message["op"] as? String == "start" ? [.text(startedReply)] : [] }
            refused += 1
            // The Station's store is away: it says so and hangs up, and the app tries again.
            if refused < 3 { return [.text(#"{"op":"error","code":"ai_unavailable"}"#), .hangUp] }
            return [.text(#"{"op":"resumed"}"#)]
        }
        start()
        try await until("started") { heard.count == 1 }
        station.hangUp()
        try await until("a refused resume") { refused > 0 }
        socket.send(.tell("[Claude answered] Not yet."))
        try await until("told") { station.ops.last == "tell" }
        XCTAssertEqual(station.ops, ["start", "resume", "resume", "resume", "tell"])
        XCTAssertEqual(heard.count, 1)
    }

    func testARoomIsSaidAgainAfterADropUntilItIsAnswered() async throws {
        try await connect()
        let room = RemoteTalkRequest.Room(appID: "room-app", channel: "r-1", voice: .init(uid: 1203, token: "007v"), hears: 1201, people: [.init(uid: 1201, name: "Lee", owner: true)])
        start()
        try await until("started") { heard.count == 1 }
        socket.send(.room(room))
        try await until("said") { station.ops == ["start", "room"] }
        let said = station.messages[1]
        XCTAssertEqual(Set(said.keys), ["op", "app_id", "channel", "voice", "hears", "people"])
        XCTAssertEqual([said["app_id"], said["channel"]] as? [String], ["room-app", "r-1"])
        XCTAssertEqual((said["people"] as? [[String: Any]])?.first as NSDictionary?, ["uid": 1201, "name": "Lee", "owner": true])
        XCTAssertEqual(said["voice"] as? NSDictionary, ["uid": 1203, "token": "007v"])
        XCTAssertEqual(said["hears"] as? Int, 1201)
        station.hangUp()
        try await until("again") { station.ops == ["start", "room", "resume", "room"] }
        station.send(#"{"op":"room","channel":"r-1","hears":1201}"#)
        station.send(#"{"op":"call","call":"r1_a","tool":"show_message","arguments":{"text":"Run the tests"},"asked_by":"Tom"}"#)
        try await until("answered") { heard.count == 3 }
        XCTAssertEqual(Array(heard.dropFirst()), [.room(channel: "r-1", hears: 1201), .call(id: "r1_a", .showMessage("Run the tests"), askedBy: "Tom")])
        station.hangUp()
        try await until("resumed") { station.ops.count == 5 }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(station.ops, ["start", "room", "resume", "room", "resume"])

        // Of two in a row, the newer one counts.
        socket.send(.room(room))
        let mina = RemoteTalkRequest.Room(appID: "room-app", channel: "r-1", voice: room.voice, hears: 1401, people: room.people)
        socket.send(.room(mina))
        try await until("said") { station.ops.count == 7 }
        station.send(#"{"op":"room","channel":"r-1","hears":1201}"#)
        try await until("the older one's answer") { heard.count == 4 }
        station.hangUp()
        try await until("the newer one again") { station.ops.count == 9 }
        XCTAssertEqual(station.messages.last?["hears"] as? Int, 1401)
        station.send(#"{"op":"room","channel":"r-1","hears":null}"#)
        try await until("it left by itself") { heard.last == .room(channel: "r-1", hears: nil) }
    }

    func testARoomComesAfterTheContextThatWaitedWithIt() async throws {
        try await connect()
        start()
        socket.send(.context(about: "Agent: Claude"))
        socket.send(.room(.init(appID: "room-app", channel: "r-1", voice: .init(uid: 1203, token: "007v"), hears: 1201, people: [])))
        try await until("said") { station.ops == ["start", "context", "room"] }
    }

    func testItStartsAgainIntoARoom() async throws {
        try await connect()
        start()
        try await until("started") { heard.count == 1 }
        station.send(#"{"op":"ended","reason":"time_limit"}"#)
        try await until("ended") { heard.count == 2 }
        // The app has its own channel, uid and token from the Portal.
        station.answer = { $0["op"] as? String == "start" ? [.text(#"{"op":"started","talk":"talk-2","minutes":30}"#), .text(#"{"op":"room","channel":"r-1","hears":1201}"#)] : [] }
        socket.start(about: "Agent: Claude", agent: "Claude", chat: "Portal", language: "en", names: [], canvas: false, room: .init(appID: "room-app", channel: "r-1", voice: .init(uid: 1203, token: "007v"), hears: 1201, people: []))
        try await until("back") { heard.count == 4 }
        XCTAssertEqual(Array(heard.dropFirst(2)), [.started(.init(talk: "talk-2", appID: "", channel: "", uid: 0, token: "")), .room(channel: "r-1", hears: 1201)])
        let first = try XCTUnwrap(station.messages.last), room = try XCTUnwrap(first["room"] as? [String: Any])
        XCTAssertEqual(first["op"] as? String, "start")
        XCTAssertEqual(Set(room.keys), ["app_id", "channel", "voice", "hears", "people"])
    }

    func testADeadLineIsNoticed() async throws {
        try await connect(ping: .milliseconds(80))
        start()
        try await until("started") { heard.count == 1 }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(station.ops, ["start"], "answered pings keep the line")
        station.isDead = true
        try await until("resume") { station.ops.contains("resume") }
        station.isDead = false
    }

    func testAnOldDeadLineIsNoticedToo() async throws {
        try await connect(ping: .milliseconds(80), longestRequest: 1)
        start()
        try await until("started") { heard.count == 1 }
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(station.ops, ["start"], "it is the same line")
        station.isDead = true
        try await until("resume") { station.ops.contains("resume") }
    }

    func testNothingToResumeEndsIt() async throws {
        try await connect()
        station.answer = { $0["op"] as? String == "start" ? [.text(startedReply)] : [.text(#"{"op":"ended","reason":"lost"}"#), .hangUp] }
        start()
        try await until("started") { heard.count == 1 }
        station.hangUp()
        try await until("ended") { heard.count == 2 }
        XCTAssertEqual(heard.last, .ended("lost"))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(station.ops, ["start", "resume"])
    }

    func testALineThatStaysAwayEndsIt() async throws {
        try await connect(lost: .milliseconds(300))
        start()
        try await until("started") { heard.count == 1 }
        station.stop()
        try await until("ended") { heard.count == 2 }
        XCTAssertEqual(heard.last, .ended("lost"))
    }

    func testTheStationsEndIsTheLastWord() async throws {
        try await connect()
        start()
        try await until("started") { heard.count == 1 }
        station.send(#"{"op":"ended","reason":"time_limit"}"#)
        try await until("ended") { heard.count == 2 }
        XCTAssertEqual(heard.last, .ended("time_limit"))
        station.hangUp()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(station.ops, ["start"])
    }

    func testARefusedStart() async throws {
        try await connect()
        station.answer = { _ in [.text(#"{"op":"error","code":"talk_not_set_up"}"#), .hangUp] }
        start()
        try await until("refused") { heard.count == 1 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(heard, [.error("talk_not_set_up")])
        XCTAssertEqual(station.ops, ["start"], "not tried again")
    }

    func testNoStationAndNoSignIn() async throws {
        try await connect()
        station.stop()
        start()
        try await until("unreachable") { heard.count == 1 }
        XCTAssertEqual(heard, [.error("unreachable")])

        heard = []
        try await connect(token: { throw AccountLoginError.signInRequired })
        start()
        try await until("signed out") { heard.count == 1 }
        XCTAssertEqual(heard, [.error("sign_in_required")])
        XCTAssertEqual(station.tokens, [])
    }

    func testAStationThatNeverAnswersIsGivenUp() async throws {
        try await connect(lost: .milliseconds(200))
        station.answer = { _ in [] }
        start()
        try await until("given up") { heard.count == 1 }
        XCTAssertEqual(heard, [.error("unreachable")])
    }

    func testWhetherTheStationHasIt() async throws {
        // Its capabilities, over HTTP.
        for (body, expected) in [(#"{"api":"atem-remote","talk":true}"#, true), (#"{"api":"atem-remote","talk":false}"#, false),
                                 (#"{"api":"atem-remote"}"#, false), (#"{"api":"atem-remote","talk":1}"#, false)] {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [Capabilities.self]
            Capabilities.body = body
            let http = try RemoteRecoveryHTTP(relayURL: "http://127.0.0.1:1", configuration: configuration, accessToken: { "account-token" })
            let offered = try await http.offersTalk()
            XCTAssertEqual(offered, expected, body)
        }
    }
}

private final class Capabilities: URLProtocol {
    nonisolated(unsafe) static var body = ""
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        XCTAssertEqual(request.url?.path, "/api/remote/v1/capabilities")
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(Self.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
