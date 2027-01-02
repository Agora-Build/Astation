import AgoraRtcKit
import AgoraRtmKit
import AtemClient
import Flutter
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import AstationRemote
@testable import Runner

private let genie = RemoteWorkHost(account: "account", device: "genie", trust: 3)

/// A connection that never gets further than being there.
@MainActor
private func workspace(_ sender: ChatFileSender = ChatFileSender(),
  openLink: @escaping PhoneAgentWorkspace.OpenLink = { _, _, _ in throw CocoaError(.featureUnsupported) }) -> PhoneAgentWorkspace {
  PhoneAgentWorkspace(owner: "runner-tests", host: genie, deviceID: "phone", tasks: RemoteAgentTasks(host: genie), schedules: PhoneSchedules(),
    files: sender, commands: AtemSessionCommands { _, _ in throw CancellationError() }, membership: { throw CocoaError(.featureUnsupported) }, openJournal: { _, _ in throw CocoaError(.featureUnsupported) },
    openLaunchStore: { throw CocoaError(.featureUnsupported) }, openLink: openLink,
    current: { true }, changed: {})
}

/// A connected host with the open chat of a ready Codex.
@MainActor
private final class Codex {
  let target = AtemSessionTarget(account_id: "account", atem_device_id: "genie", host_trust_gen: 1, session_id: "ses-aaaaaaaaaaaa",
    process_gen: "22222222-2222-4222-8222-222222222222")
  let sender = ChatFileSender()
  private(set) var client: AtemSessionClient!
  private(set) var chats: [AgentChatWire] = []
  private(set) var prompts: [AtemSessionMessage] = []
  var gets: [AtemSessionMessage] = []
  private let context = AtemSessionContext(route: RemoteTerminalConnection(clientId: "genie", connectionId: "one"), account: "account",
    device: "genie", pairingSession: "pairing")
  private var chat = ""
  private var sequence = 0

  init() throws {
    client = AtemSessionClient(context: { [context] in context }, send: { [unowned self] message, _ in
      if message.op == "submit" { prompts.append(message) }
      if message.op == "file_get" { gets.append(message) }
      return true
    }, files: sender, sendChat: { [unowned self] message, _ in chats.append(message); return true }, openChannel: { _ in })
    client.start()
    var welcome = AtemSessionMessage(op: "welcome")
    (welcome.revision, welcome.features, welcome.client_kind, welcome.permissions) = (9, AtemSessionWire.features.sorted(), "native", ["view", "control"])
    (welcome.account_id, welcome.atem_device_id, welcome.host_trust_gen) = ("account", "genie", 1)
    welcome.runtime_gen = "11111111-1111-4111-8111-111111111111"
    welcome.controller_session = "44444444-4444-4444-8444-444444444444"
    welcome.attachment_gen = "33333333-3333-4333-8333-333333333333"
    (welcome.authorization_ms_left, welcome.server_time) = (60_000, 1_760_500_000_000)
    client.channelWelcomed(welcome, from: context.route)
    var list = AtemSessionMessage(op: "sessions")
    (list.runtime_gen, list.runtime_epoch, list.seq) = (welcome.runtime_gen, 1, 1)
    list.sessions = [try JSONDecoder().decode(AtemSessionDescriptor.self, from: JSONSerialization.data(withJSONObject: [
      "session_id": target.session_id, "process_gen": target.process_gen, "provider": "codex", "cwd_label": "Astation", "state": "running",
      "activity": "ready", "activity_since": 1, "controller": NSNull(), "capabilities": ["terminal-v1", "chat-v1"], "created_at": 1] as [String: Any]))]
    client.receive(list, from: context.route)
    _ = client.readChat(target)
    chat = try XCTUnwrap(chats.last { $0.op == "open" }?.conversationId)
    try event("opened", ["status": ["state": "ready", "since": 1_760_500_000_000]])
  }

  func event(_ op: String, _ fields: [String: Any]) throws {
    let data: [String: Any] = ["v": 1, "op": op, "conversationId": chat, "agentId": target.session_id, "generation": target.process_gen, "sequence": sequence]
    sequence += 1
    client.receiveChat(try JSONDecoder().decode(AgentChatWire.self, from: JSONSerialization.data(withJSONObject: data.merging(fields) { $1 })),
      from: context.route)
  }

  func receive(_ message: AtemSessionMessage) { client.receive(message, from: context.route) }

  /// What Flutter shows of the messages on their way.
  func rows() throws -> [[String: Any]] { client.sending(sender.messages, in: target, try XCTUnwrap(client.chatSnapshot(target))) }
}

@MainActor
private final class IdleLink: PhoneAgentLink {
  private(set) var ended = false
  func perform(_ operation: RemoteAgentOperation) throws -> String { throw RemoteChannelError.notReady }
  func disconnect() { ended = true }
  func commandsOnRequest() throws -> any CommandRequestProtocol { throw RemoteChannelError.notReady }
  func commandRunRequest(session: String, text: String) throws -> any CommandRequestProtocol { throw RemoteChannelError.notReady }
  func chatCommandRequest(session: String, text: String) throws -> any CommandRequestProtocol { throw RemoteChannelError.notReady }
}

/// A host takes one new channel a second, and the account's devices often open theirs together.
@MainActor
final class BusyHostTests: XCTestCase {
  private var tries: [(quietly: Bool, link: IdleLink, observe: (RemoteAgentChannel.Event) -> Void)] = []
  private let busy = AtemError.Channel(code: "busy", detail: "the peer said busy (advisory)")
  private let pause = RemoteHostBusy.pause

  override func setUp() async throws { RemoteHostBusy.pause = { 0 } }
  override func tearDown() async throws { RemoteHostBusy.pause = pause }

  private func opening() -> PhoneAgentWorkspace {
    workspace(openLink: { [unowned self] quietly, _, observe in
      let link = IdleLink()
      tries.append((quietly, link, observe))
      return link
    })
  }

  private func settle(until done: () -> Bool = { false }) async throws {
    for _ in 0..<20 where !done() { try await Task.sleep(for: .milliseconds(10)) }
  }

  func testAPhoneTriesABusyHostAgainFiveTimesInAllAndAsksOnce() async throws {
    let opening = opening()
    opening.connect()
    for count in 1...RemoteHostBusy.limit {
      try await settle { tries.count == count }
      XCTAssertEqual(tries.map(\.quietly), [false] + Array(repeating: true, count: count - 1))
      XCTAssertTrue(opening.connecting && !opening.failed)
      tries[count - 1].observe(.closed(busy))
      XCTAssertTrue(tries[count - 1].link.ended)
    }
    XCTAssertTrue(opening.failed && !opening.connecting)
    try await settle()
    XCTAssertEqual(tries.count, RemoteHostBusy.limit)
  }

  func testAClosedPhoneConnectionAndAnotherRefusalArentTriedAgain() async throws {
    RemoteHostBusy.pause = { 0.05 }
    let left = opening()
    left.connect()
    try await settle { tries.count == 1 }
    tries[0].observe(.closed(busy))
    left.close()
    try await settle()
    XCTAssertEqual(tries.count, 1)

    let refused = opening()
    refused.connect()
    try await settle { tries.count == 2 }
    tries[1].observe(.closed(AtemError.Channel(code: "stale_target", detail: "")))
    XCTAssertTrue(refused.failed)
    try await settle()
    XCTAssertEqual(tries.count, 2)
  }
}

/// What Flutter asks of a host's schedules, with the values as its channel brings them.
@MainActor
final class PhoneSchedulesTests: XCTestCase {
  private let session = ScheduleSession(sessionId: "ses-aaaaaaaaaaaa", processGen: "c26b7a8f-9e0d-4c1b-9a2f-4e3d2c1b0a9f")
  private let id = "9f3e4d5c-6b7a-4f8e-ad9c-1b0a9f8e7d6c"
  private let phone = PhoneSchedules()
  private var sent: [RemoteAgentOperation] = []
  private lazy var items = RemoteHostItems(host: genie) { [unowned self] operation in
    sent.append(operation)
    return Self.request(sent.count)
  }

  private static func request(_ n: Int) -> String { String(format: "00000000-0000-4000-8000-%012d", n) }

  private func schedule(_ id: String, _ fields: [String: Any] = [:]) -> [String: Any] {
    ["schedule_id": id, "rev": 1, "sender": "member:phone", "agent": ["provider": "claude", "cwd_label": "Vox",
      "session": ["session_id": session.sessionId, "process_gen": session.processGen]], "text": "Run the tests.",
     "every_ms": 14_400_000, "length_ms": 2_592_000_000, "run_ms": 3_600_000, "starts_at": 1_793_264_400_000, "ends_at": 1_795_856_400_000,
     "state": "active", "asks_renewal": false, "may_renew": false, "next_at": 1_793_278_800_000, "done": 0, "failed": 0, "missed": 0,
     "failures": 0].merging(fields) { $1 }
  }

  /// Asks as Flutter does. The host answers with `result`, or refuses.
  private func ask(_ method: String, _ args: [String: Any], result: (RemoteAgentOperation) -> [String: Any]?, refusal: String = "") async throws -> [String: Any] {
    let codec = FlutterStandardMessageCodec.sharedInstance(), before = sent.count
    let given = try XCTUnwrap(codec.decode(codec.encode(args)) as? [String: Any])
    let answer = Task { try await phone.answer(method, given, over: items) { target in
      XCTAssertEqual(target["session"] as? String, session.sessionId)
      return session
    } }
    while sent.count == before { await Task.yield() }
    if let result = result(try XCTUnwrap(sent.last)) {
      let data: [String: Any] = ["v": 1, "op": "host_work_result", "id": "33333333-3333-4333-8333-333333333333", "re": Self.request(sent.count),
        "host": ["account_id": "account", "atem_device_id": "genie", "host_trust_gen": 3] as [String: Any], "channel_id": "channel",
        "attachment_gen": "44444444-4444-4444-8444-444444444444", "result": result]
      let json = try JSONSerialization.data(withJSONObject: ["type": "session", "data": data])
      XCTAssertTrue(items.receive(.family(family: "session", op: "host_work_result", json: String(decoding: json, as: UTF8.self))))
    } else {
      items.receive(.error(code: refusal, re: Self.request(sent.count), detail: nil, json: "{}"))
    }
    return try await answer.value
  }

  func testFlutterMakesReadsAndDecidesOnASchedule() async throws {
    let target: [String: Any] = ["session": session.sessionId, "processGeneration": session.processGen]
    let made = try await ask("saveSchedule", ["target": target, "text": "Run the tests.", "run": 3_600_000,
      "timing": ["every": 14_400_000, "length": 2_592_000_000, "firstAt": nil] as [String: Any?]]) { operation in
      guard case .schedulePut(let id, _, 0, "Run the tests.", 3_600_000, let timing, self.session) = operation else { return nil }
      XCTAssertEqual(timing, ScheduleTiming(everyMs: 14_400_000, lengthMs: 2_592_000_000, firstAt: nil))
      return ["kind": "schedule", "schedule": self.schedule(id)]
    }
    let id = try XCTUnwrap(made["id"] as? String)
    XCTAssertEqual(phone.rows.map { $0["id"] as? String }, [id])

    let run: [String: Any] = ["task_id": "7d1c2b3a-4f5e-4d6c-8b7a-9f8e7d6c5b4a", "due_at": 1_793_264_400_000, "status": "working", "at": 1_793_264_500_000]
    let read = try await ask("schedule", ["id": id]) { operation in
      XCTAssertEqual(operation, .scheduleGet(id: id))
      return ["kind": "schedule", "schedule": self.schedule(id, ["last": run]), "text": "Run the tests.", "runs": [run]]
    }
    XCTAssertEqual(read["text"] as? String, "Run the tests.")
    XCTAssertEqual((read["runs"] as? [[String: Any]])?.map { $0["status"] as? String }, ["working"])
    XCTAssertEqual((read["schedule"] as? [String: Any])?["id"] as? String, id)
    XCTAssertTrue(phone.works(in: session.sessionId))
    XCTAssertFalse(phone.works(in: "ses-bbbbbbbbbbbb"))
    // As the channel takes it: a value it doesn't know would end the app there.
    XCTAssertNotNil(FlutterStandardMessageCodec.sharedInstance().encode(read))

    _ = try await ask("saveSchedule", ["id": id, "rev": 1, "text": "New words", "run": 3_600_000]) { operation in
      guard case .schedulePut(id, _, 1, "New words", 3_600_000, nil, nil) = operation else { return nil }
      return ["kind": "schedule", "schedule": self.schedule(id, ["rev": 2, "text": "New words"])]
    }
    _ = try await ask("actOnSchedule", ["id": id, "rev": 2, "act": "let_end"]) { operation in
      guard case .scheduleAct(id, _, 2, .letEnd) = operation else { return nil }
      return ["kind": "schedule", "schedule": self.schedule(id, ["rev": 3, "text": "New words"])]
    }
    XCTAssertEqual(phone.rows.map { $0["rev"] as? UInt64 }, [3])
  }

  func testOnlyAScheduleTheHostDoesntKnowGoes() async throws {
    phone.take(try scheduleRead(scheduleJson: String(decoding: JSONSerialization.data(withJSONObject: schedule(id)), as: UTF8.self)))
    for (code, left) in [("stale_target", 1), ("forbidden", 0)] {
      do {
        _ = try await ask("actOnSchedule", ["id": id, "rev": 1, "act": "pause"], result: { _ in nil }, refusal: code)
        XCTFail("refused")
      } catch { XCTAssertEqual(error as? RemoteHostReadError, .refused(code)) }
      XCTAssertEqual(phone.rows.count, left)
    }
  }

  func testAnUnreadableRequestSendsNothing() async {
    for (method, args) in [("actOnSchedule", ["id": id, "rev": 1, "act": "stop"]), ("saveSchedule", ["text": "Run", "run": 1]),
      ("saveSchedule", ["id": id, "text": "Run", "run": 1])] as [(String, [String: Any])] {
      do {
        _ = try await phone.answer(method, args, over: items) { _ in session }
        XCTFail("sent")
      } catch { XCTAssertEqual(error as? RemoteHostReadError, .unavailable) }
    }
    XCTAssertEqual(sent, [])
  }
}

#if targetEnvironment(simulator) // It makes a device identity in the Keychain, for an account that isn't real.
@MainActor
final class RunnerTests: XCTestCase {
  private final class Messenger: NSObject, FlutterBinaryMessenger {
    private var handlers: [String: FlutterBinaryMessageHandler] = [:]
    func send(onChannel channel: String, message: Data?) { send(onChannel: channel, message: message, binaryReply: nil) }
    /// What Flutter is asked, of which session, and what it answers.
    private(set) var asked: [String] = []
    var answers: [String: Any] = [:]
    func send(onChannel channel: String, message: Data?, binaryReply callback: FlutterBinaryReply?) {
      let codec = FlutterStandardMethodCodec.sharedInstance()
      guard let message, let call = codec.decodeMethodCall(message) as FlutterMethodCall? else { return }
      let arguments = call.arguments as? [String: Any], session = (arguments?["target"] as? [String: Any])?["session"] as? String
      asked.append([call.method, session, arguments?["changes"] as? String].compactMap(\.self).joined(separator: " "))
      let answer = answers[call.method]
      callback?((answer as? FlutterError).map(codec.encodeErrorEnvelope) ?? codec.encodeSuccessEnvelope(answer))
    }
    func setMessageHandlerOnChannel(_ channel: String,
      binaryMessageHandler handler: FlutterBinaryMessageHandler?) -> FlutterBinaryMessengerConnection {
      handlers[channel] = handler
      return 0
    }
    func cleanUpConnection(_ connection: FlutterBinaryMessengerConnection) {}

    /// What Flutter gets: a value or a `FlutterError`. It asks on the main thread, as in the app.
    @MainActor
    func call(_ method: String, _ arguments: [String: Any] = [:]) async -> Any? {
      let codec = FlutterStandardMethodCodec.sharedInstance()
      let call = codec.encode(FlutterMethodCall(methodName: method, arguments: arguments))
      return await withCheckedContinuation { answer in
        handlers["build.agora.astation/mobile.v1"]?(call) { answer.resume(returning: $0.flatMap { codec.decodeEnvelope($0) }) }
      }
    }
  }

  private final class Voice: RemoteSessionVoice, PhoneTalkPictures, PhoneScreens {
    var received: (UInt32, Data) -> Void = { _, _ in }
    var failed: (String) -> Void = { _ in }
    var passed: (UInt32, Bool) -> Void = { _, _ in }
    var spoke: (Set<UInt32>) -> Void = { _ in }
    var ownSpoke: (Bool) -> Void = { _ in }
    var showed: (UInt32, Bool) -> Void = { _, _ in }
    var lostMicrophone: ((String) -> Void)?
    var hearsVoiceAI = true
    private(set) var muted = false
    let screen = UIView()
    func watch(_ uids: Set<UInt32>) {}
    func picture(of uid: UInt32) -> UIView? { uid == 1201 ? screen : nil }
    var began: () -> Void = {}
    var ended: () -> Void = {}
    var refusal: Error?
    private(set) var pictures: [String] = []
    private(set) var left = false
    func move(to place: RemoteTalkReply.Started, hearing uids: Set<UInt32>) {}
    func hear(_ uids: Set<UInt32>) {}
    func renew(_ token: String) {}
    func join(_ started: RemoteTalkReply.Started) {}
    func setMuted(_ muted: Bool) { self.muted = muted }
    func leave() { left = true }
    func share() throws {
      pictures.append("ask")
      if let refusal { throw refusal }
    }
    func stopSharing() { pictures.append("stop") }
  }

  private final class Line: RemoteTalkLink {
    var heard: (RemoteTalkReply) -> Void = { _ in }
    private(set) var stopped = false
    func start(about: String, agent: String, chat: String, language: String, names: [String], canvas: Bool, room: RemoteTalkRequest.Room?) {}
    private(set) var said: [RemoteTalkRequest] = []
    func send(_ request: RemoteTalkRequest) {
      said.append(request)
      if case .room(let room) = request { heard(.room(channel: room.channel, hears: room.hears)) }
    }
    func stop() { stopped = true }
  }

  /// A room with Mina in it.
  private final class Portal: AccountOIDCHTTP, @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [String] = []
    var asked: [String] { lock.withLock { calls } }
    private var ended = false
    /// It has answered, and not only been asked.
    var hasEnded: Bool { lock.withLock { ended } }
    func send(_ request: URLRequest) async throws -> (Data, Int) {
      let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
      let hears = body["hears"] as? Int ?? 0
      var call = request.url!.path.replacingOccurrences(of: "/api/v1/stoa/discussions", with: "")
      if call == "/d1/voice" { call += " \(hears)" }
      if let asks = body["asks"] as? Bool { call += " \(asks)" }
      lock.withLock { calls.append(call) }
      if call.hasSuffix("/end") {
        try await Task.sleep(for: .milliseconds(200))
        lock.withLock { ended = true }
      }
      let person: (Int, String, String) -> [String: Any] = { ["uid": $0, "name": $1, "role": $2] }
      var answer: [String: Any] = switch call {
      case "": ["id": "d1", "link": "https://agora.build/stoa/j/1", "linkOn": true]
      case "/d1/voice \(hears)": ["epoch": 1, "appId": "room", "channel": "r-1",
        "voice": ["uid": 1203, "hears": hears, "token": "t", "expiresAt": 9_000_000_000_000]]
      case "/d1/people/1301": ["link": "https://agora.build/stoa/j/2"]
      default: ["id": "d1", "lease": "l1", "epoch": 1, "appId": "room", "channel": "r-1", "linkOn": true, "guestToken": "g",
        "me": ["uid": 1201, "token": "t", "expiresAt": 1], "people": [person(1201, "Lee", "owner"), person(1301, "Mina", "guest")]]
      }
      if call == "/d1/link" { answer = ["linkOn": false] }
      return (try JSONSerialization.data(withJSONObject: answer), 200)
    }
  }

  private final class Chat: RemoteTalkChat {
    var context = RemoteTalkContext(agent: "Claude", chat: "Portal", group: nil, repo: nil, host: "Genie", status: "", messages: [])
    var hasNews = false
    var approvals: Set<String> = []
    func send(_ text: String) throws -> String { "" }
    func delivery(of message: String) -> RemoteTalkDelivery { .sending }
  }

  private func target(_ session: String) -> [String: Any] {
    ["account": "runner-tests", "host": genie.atem_device_id, "trustGeneration": 3, "session": session, "processGeneration": "process-" + session]
  }

  private func canvas(_ messenger: Messenger) -> RemoteTalkCanvas {
    RemoteTalkCanvas(of: target("Portal"), in: FlutterMethodChannel(name: "canvas", binaryMessenger: messenger)) { text, files in
      ([text] + files).joined(separator: ", ")
    }
  }

  private func chat(_ messenger: Messenger, _ session: String = "Portal") -> PhoneTalk.Chat {
    let chat = Chat()
    chat.context.chat = session
    return .init(target: target(session), chat: chat, canvas: canvas(messenger))
  }

  func testFlutterHasTheCanvasOfADiscussion() async throws {
    let messenger = Messenger()
    messenger.answers = ["see": #"{"things":[]}"#, "finish": [6, 1], "files": ["picture", "list"]]
    let canvas = canvas(messenger)
    var seen = "", counts = (0, 0)
    canvas.see { seen = $0 }
    canvas.draw("[]")
    canvas.finish { counts = ($0, $1) }
    XCTAssertEqual(seen, #"{"things":[]}"#)
    XCTAssertTrue(counts == (6, 1))
    let sent = try await canvas.send("Add this drawing.")
    XCTAssertEqual(sent, "Add this drawing., picture, list")
    XCTAssertEqual(messenger.asked, ["see Portal", "draw Portal []", "finish Portal", "files Portal"])

    messenger.answers["files"] = FlutterError(code: "files", message: "Open Astation to send the canvas.", details: nil)
    do { _ = try await canvas.send("Again"); XCTFail("it went") } catch {
      XCTAssertEqual(error.localizedDescription, "Open Astation to send the canvas.")
    }
  }

  func testADiscussionGoesFromChatToChat() async throws {
    let messenger = Messenger(), talk = PhoneTalk(), line = Line()
    var shown: [[String: Any]] = [], made: [String] = []
    _ = talk.onListen(withArguments: nil) { if let row = $0 as? [String: Any] { shown.append(row) } }
    let flutter = FlutterMethodChannel(name: "asks", binaryMessenger: messenger)
    talk.opensChat = { try await flutter.asked("open", ["target": $0, "allowed": $1]) as? [String: String] }
    talk.makesChat = { [self] target, _ in
      let session = target["session"] as? String ?? ""
      made.append(session)
      return chat(messenger, session)
    }
    talk.start(1, about: chat(messenger), agents: ["Portal", "Atem", "Vox"].map { ["target": target($0), "chat": $0, "about": "Claude on Genie"] },
      voice: Voice(), pictures: Voice(), link: line, language: "en")
    line.heard(.started(.init(talk: "talk", appID: "app", channel: "talk", uid: 1, token: "token")))
    XCTAssertEqual(talk.others.map(\.chat), ["Atem", "Vox"])
    XCTAssertFalse(talk.discusses(target("Atem")))
    func until(_ met: () -> Bool) async throws { for _ in 0..<100 where !met() { try await Task.sleep(for: .milliseconds(10)) } }
    talk.remember([["user": "Tested?", "voice": "Not yet."]])
    try await until { shown.last?["remembers"] != nil }
    XCTAssertEqual(shown.last?["remembers"] as? Int, 1)

    // Flutter says that the owner hasn't allowed it.
    talk.switchTo(target("Atem"))
    try await until { (shown.last?["entries"] as? [Any])?.isEmpty == false }
    XCTAssertEqual(((shown.last?["entries"] as? [[String: Any]])?.first)?["kind"] as? String, "allow")
    XCTAssertEqual(made, [])
    messenger.answers["open"] = ["chat": "Atem"]
    talk.allowChat(true)
    try await until { talk.discusses(self.target("Atem")) }
    XCTAssertEqual(talk.others.map(\.chat), ["Portal", "Vox"])
    XCTAssertTrue(talk.discusses(target("Portal")), "its answers are waited for")

    // Back to the first one, which is the same object again.
    talk.switchTo(target("Portal"))
    try await until { talk.others.map(\.chat) == ["Atem", "Vox"] }
    XCTAssertEqual(made, ["Atem"])
    messenger.answers["open"] = FlutterError(code: "talk", message: "Vox couldn’t be opened. Try again.", details: nil)
    line.heard(.call(id: "call-1", .switchChat("Vox")))
    try await until { line.said.contains(.result(call: "call-1", .error("Vox couldn’t be opened. Try again."))) }
    XCTAssertEqual(messenger.asked, ["open Atem", "open Atem", "open Portal", "open Vox"])
    XCTAssertTrue(line.said.contains(.result(call: "call-1", .error("Vox couldn’t be opened. Try again."))))

    talk.end()
    XCTAssertEqual((shown.last?["target"] as? [String: Any])?["session"] as? String, "Portal")
    XCTAssertFalse(talk.discusses(target("Portal")))
  }

  /// A host's connection follows the open chat, and those a discussion has left.
  func testADiscussionsEarlierChatsAreFollowedUntilItsEnd() throws {
    var chats: [String] = []
    let route = RemoteTerminalConnection(clientId: "channel", connectionId: "attachment")
    let context = AtemSessionContext(route: route, account: genie.account_id, device: genie.atem_device_id, pairingSession: "phone")
    let client = AtemSessionClient(context: { context }, send: { _, _ in true }, observeAllChats: false, sendChat: { wire, _ in
      chats.append("\(wire.op) \(wire.agentId)")
      return true
    }, openChannel: { _ in })
    client.start()
    var welcome = AtemSessionMessage(op: "welcome")
    welcome.revision = AtemSessionWire.revision
    welcome.features = AtemSessionWire.features.sorted()
    (welcome.account_id, welcome.atem_device_id, welcome.host_trust_gen) = (genie.account_id, genie.atem_device_id, 3)
    welcome.runtime_gen = UUID().uuidString.lowercased()
    welcome.controller_session = UUID().uuidString.lowercased()
    welcome.attachment_gen = UUID().uuidString.lowercased()
    welcome.client_kind = "native"
    welcome.permissions = ["view", "control"]
    welcome.authorization_ms_left = 60_000
    welcome.server_time = 1_760_500_000_000
    client.channelWelcomed(welcome, from: route)

    let ids = ["ses-aaaaaaaaaaaa", "ses-bbbbbbbbbbbb", "ses-cccccccccccc"], process = "22222222-2222-4222-8222-222222222222"
    var list = AtemSessionMessage(op: "sessions")
    (list.runtime_gen, list.runtime_epoch, list.seq) = (welcome.runtime_gen, 7, 1)
    list.sessions = try ids.map {
      let row: [String: Any] = ["session_id": $0, "process_gen": process, "provider": "claude", "cwd_label": "Atem", "state": "running",
        "activity": "ready", "activity_since": 1_760_500_000_000, "controller": NSNull(), "capabilities": ["terminal-v1", "chat-v1"],
        "created_at": 1_760_490_000_000]
      return try JSONDecoder().decode(AtemSessionDescriptor.self, from: JSONSerialization.data(withJSONObject: row))
    }
    client.receive(list, from: route)
    let targets = try ids.map { try XCTUnwrap(client.target(sessionId: $0, process: process)) }
    let (a, b, c) = (targets[0], targets[1], targets[2])
    var discussed: Set<AtemSessionTarget> = []
    client.isDiscussed = { discussed.contains($0) }
    func news() -> [String] { defer { chats = [] }; return chats }

    XCTAssertNotNil(client.readChat(a))
    client.leaveChat(a)
    XCTAssertNotNil(client.readChat(b))
    XCTAssertEqual(news(), ["open \(ids[0])", "close \(ids[0])", "open \(ids[1])"], "one at a time")

    discussed = [b]
    client.leaveChat(b)
    XCTAssertNotNil(client.readChat(c))
    XCTAssertEqual(news(), ["open \(ids[2])"])
    XCTAssertNotNil(client.activitySnapshot(b), "its answers are waited for")
    // Back to it, and to one that nobody discusses.
    discussed = [b, c]
    client.leaveChat(c)
    XCTAssertNotNil(client.readChat(b))
    client.leaveChat(b)
    XCTAssertNotNil(client.readChat(a))
    XCTAssertEqual(news(), ["open \(ids[0])"])

    discussed = []
    client.syncChats()
    XCTAssertEqual(Set(news()), ["close \(ids[1])", "close \(ids[2])"])
    XCTAssertNotNil(client.activitySnapshot(a))
    XCTAssertNil(client.activitySnapshot(b))
  }

  /// Signed in, with a host and a discussion that began.
  private func talking(_ messenger: Messenger = Messenger(), rooms: Portal? = nil) async throws
    -> (bridge: MobileWorkspaceBridge, line: Line, voice: Voice) {
    let bridge = MobileWorkspaceBridge(messenger: messenger)
    // Reading the saved sign-in would end a discussion.
    _ = await messenger.call("readState")
    let login = try MobileAccountLogin(development: true)
    login.subject = "runner-tests"
    bridge.accountLogin = login
    bridge.agents = [workspace()]
    let line = Line(), voice = Voice()
    bridge.discussion.start(1, about: chat(messenger), agents: [], voice: voice, pictures: voice, link: line, rooms: try rooms.map { portal in
      let http = try RemoteRoomHTTP(origin: "https://agora.build", http: portal) { "access" }
      return .init(voice: voice, portal: { http })
    }, language: "en")
    line.heard(.started(.init(talk: "talk", appID: "app", channel: "talk", uid: 1, token: "token")))
    return (bridge, line, voice)
  }

  private func post(_ name: Notification.Name) { NotificationCenter.default.post(name: name, object: nil) }

  override func tearDown() async throws {
    await MainActor.run { PhoneLock.isLocked = { !UIApplication.shared.isProtectedDataAvailable } }
  }

  func testADiscussionKeepsTheHostsConnectedWhileAstationIsAway() async throws {
    let (bridge, line, voice) = try await talking()
    post(UIApplication.didEnterBackgroundNotification)
    XCTAssertTrue(bridge.discussion.isRunning)
    XCTAssertEqual(bridge.lingering, .invalid, "the 30 seconds haven't begun")
    // The phone locks.
    PhoneLock.isLocked = { true }
    post(UIApplication.protectedDataWillBecomeUnavailableNotification)
    XCTAssertEqual(bridge.agents.count, 1)
    XCTAssertTrue(bridge.agents[0].connecting)

    PhoneLock.isLocked = { false }
    post(UIApplication.didBecomeActiveNotification)
    XCTAssertTrue(bridge.discussion.isRunning)
    XCTAssertEqual(bridge.agents.count, 1)
    XCTAssertFalse(line.stopped || voice.left)

    // Quiet, in the background.
    post(UIApplication.didEnterBackgroundNotification)
    bridge.discussion.end("The discussion ended because it was quiet.")
    XCTAssertTrue(line.stopped && voice.left)
    XCTAssertNotEqual(bridge.lingering, .invalid, "they begin now")
    XCTAssertEqual(bridge.agents.count, 1)
    post(UIApplication.didBecomeActiveNotification)
    XCTAssertEqual(bridge.lingering, .invalid)
    XCTAssertEqual(bridge.agents.count, 1)
  }

  func testAChatsCommandNeedsItsHost() async throws {
    let messenger = Messenger()
    let (bridge, _, _) = try await talking(messenger)
    // It is still connecting.
    XCTAssertFalse(bridge.agents[0].online)
    for host in ["genie", "studio"] {
      let why = await messenger.call("askInChat", ["host": host, "target": ["session": "ses-1", "processGeneration": "process"], "text": "!ls",
        "name": "Genie", "agent": "Codex", "files": false])
      XCTAssertEqual(why as? String, "Not connected to Genie.")
    }
  }

  /// A sixth host closes another one.
  func testTheDiscussionsHostStaysUntilItsEnd() async throws {
    let (bridge, _, _) = try await talking()
    XCTAssertFalse(bridge.agents[0].hasOpenChat, "another chat was opened, or none is")
    XCTAssertTrue(bridge.discussion.isAbout(host: genie.atem_device_id))
    XCTAssertFalse(bridge.discussion.isAbout(host: "studio"))
    bridge.discussion.end()
    XCTAssertFalse(bridge.discussion.isAbout(host: genie.atem_device_id))
  }

  func testWithoutADiscussionTheHostsGoAsBefore() async throws {
    let (bridge, _, _) = try await talking()
    bridge.discussion.end()
    XCTAssertEqual(bridge.lingering, .invalid, "Astation is in front")
    post(UIApplication.didEnterBackgroundNotification)
    XCTAssertNotEqual(bridge.lingering, .invalid)
    XCTAssertEqual(bridge.agents.count, 1)
    post(UIApplication.protectedDataWillBecomeUnavailableNotification)
    XCTAssertTrue(bridge.agents.isEmpty)
    XCTAssertEqual(bridge.lingering, .invalid)
  }

  func testSigningOutEndsADiscussionInTheBackground() async throws {
    let messenger = Messenger()
    let (bridge, line, voice) = try await talking(messenger)
    post(UIApplication.didEnterBackgroundNotification)
    _ = await messenger.call("signOut")
    XCTAssertFalse(bridge.discussion.isRunning)
    XCTAssertTrue(line.stopped && voice.left)
    XCTAssertTrue(bridge.agents.isEmpty)
    XCTAssertEqual(bridge.lingering, .invalid)
  }

  func testTheOthersAreToldBeforeASignOut() async throws {
    let messenger = Messenger(), portal = Portal()
    let (bridge, line, voice) = try await talking(messenger, rooms: portal)
    func until(_ asked: String) async throws {
      for _ in 0..<400 where portal.asked.last != asked { try await Task.sleep(for: .milliseconds(5)) }
      XCTAssertEqual(portal.asked.last, asked)
    }
    _ = await messenger.call("addTalkPeople")
    try await until("/d1/voice 1201")
    XCTAssertEqual(portal.asked, ["", "/d1/enter", "/d1/voice 1201"])
    try await Task.sleep(for: .milliseconds(50))
    _ = await messenger.call("hearInTalk", ["person": 1301])
    try await until("/d1/voice 1301")
    _ = await messenger.call("hearInTalk", ["person": NSNull()])
    try await until("/d1/voice 1201")
    _ = await messenger.call("refuseTalkWish", ["person": 1301])
    try await until("/d1/people/1301 false")
    _ = await messenger.call("takeOutOfTalk", ["person": 1301])
    try await until("/d1/people/1301")
    _ = await messenger.call("turnTalkLinkOff")
    try await until("/d1/link")
    _ = await messenger.call("bringVoiceAIBack")
    XCTAssertFalse(line.stopped || voice.left)

    // Flutter ends it first.
    _ = await messenger.call("endTalk")
    XCTAssertFalse(portal.hasEnded)
    _ = await messenger.call("signOut")
    XCTAssertTrue(portal.hasEnded, "the sign-out waits for it")
    XCTAssertFalse(bridge.discussion.isRunning)
    XCTAssertTrue(line.stopped && voice.left)
  }

  func testTheScreenIsSharedInARoomUntilStop() async throws {
    let messenger = Messenger(), portal = Portal()
    let (bridge, _, voice) = try await talking(messenger, rooms: portal)
    var said: [String: Any] = [:]
    _ = bridge.discussion.onListen(withArguments: nil) { said = $0 as? [String: Any] ?? [:] }
    func expect(_ sharing: Bool, _ trouble: String? = nil, line: UInt = #line) async throws {
      try await Task.sleep(for: .milliseconds(120))
      XCTAssertEqual(said["sharing"] as? Bool, sharing, line: line)
      XCTAssertEqual(said["screenTrouble"] as? String, trouble, line: line)
    }
    _ = await messenger.call("shareTalkScreen")
    XCTAssertEqual(voice.pictures, [], "nobody could see it")
    _ = await messenger.call("addTalkPeople")
    for _ in 0..<400 where said["inRoom"] as? Bool != true { try await Task.sleep(for: .milliseconds(5)) }

    _ = await messenger.call("shareTalkScreen")
    try await expect(false)
    XCTAssertEqual(voice.pictures, ["ask"], "iOS asks first")
    voice.began()
    try await expect(true)
    _ = await messenger.call("shareTalkScreen")
    XCTAssertEqual(voice.pictures, ["ask"])
    _ = await messenger.call("stopTalkScreen")
    try await expect(false)
    XCTAssertEqual(voice.pictures, ["ask", "stop"])

    voice.refusal = CocoaError(.featureUnsupported)
    _ = await messenger.call("shareTalkScreen")
    try await expect(false, "Astation couldn’t share your screen. Try again.")
    voice.refusal = nil
    _ = await messenger.call("shareTalkScreen")
    voice.began()
    try await expect(true)
    voice.ended()
    try await expect(false, "The others don’t see your screen any more.")
    XCTAssertEqual(voice.pictures, ["ask", "stop", "ask", "ask"], "iOS stopped it")

    _ = await messenger.call("shareTalkScreen")
    voice.began()
    bridge.discussion.end()
    XCTAssertEqual(voice.pictures.last, "stop")
    XCTAssertEqual(said["state"] as? String, "over")
    XCTAssertEqual(said["sharing"] as? Bool, false)
  }

  func testASessionOfTheUsersOwnAndOneOfSomebodyElse() async throws {
    let messenger = Messenger(), bridge = MobileWorkspaceBridge(messenger: messenger), portal = Portal()
    var said: [String: Any] = [:], voice = Voice()
    _ = bridge.meeting.onListen(withArguments: nil) { said = $0 as? [String: Any] ?? [:] }
    func until(_ what: String, line: UInt = #line, _ met: () -> Bool) async throws {
      for _ in 0..<400 where !met() { try await Task.sleep(for: .milliseconds(5)) }
      XCTAssertTrue(met(), "\(what): \(said) \(portal.asked)", line: line)
    }
    let refusal = await messenger.call("findSession") as? FlutterError
    XCTAssertEqual([refusal?.code, refusal?.message], ["session_refused", "Sign in to Agora.Build again."])

    bridge.meeting.start(1, .new, muted: true, portal: try RemoteRoomHTTP(origin: "https://agora.build", http: portal) { "t" }, voice: voice)
    try await until("in") { said["state"] as? String == "on" }
    XCTAssertEqual(portal.asked, ["", "/d1/enter"])
    XCTAssertEqual((said["people"] as? [[String: Any]])?.map { $0["name"] as? String }, ["Mina"])
    XCTAssertTrue(voice.muted && said["id"] as? Int == 1)
    _ = await messenger.call("muteSession", ["id": 1, "muted": false])
    XCTAssertFalse(voice.muted)
    _ = await messenger.call("endSession", ["id": 2])
    _ = await messenger.call("shareSessionScreen", ["id": 1])
    XCTAssertEqual(voice.pictures, ["ask"])
    voice.began()
    try await until("shared") { said["sharing"] as? Bool == true }
    _ = await messenger.call("takeOutOfSession", ["id": 1, "person": 1301])
    try await until("taken out") { portal.asked.contains("/d1/people/1301") }
    XCTAssertEqual(PhoneScreenViews(bridge.meeting.picture).create(withFrame: .zero, viewIdentifier: 1, arguments: 1201).view().subviews, [voice.screen])
    _ = await messenger.call("signOut")
    XCTAssertEqual(portal.asked.last, "/d1/end")
    XCTAssertEqual([said["state"], said["why"]] as? [String], ["over", ""])
    XCTAssertEqual(voice.pictures.last, "stop")
    XCTAssertNil(bridge.meeting.picture(of: 1201))

    voice = Voice()
    bridge.meeting.start(2, .link("q8ZtV4mKx7bN2", name: "Lee"), muted: false, portal: try RemoteRoomHTTP(guestAt: "https://agora.build", http: portal), voice: voice)
    try await until("in") { said["guest"] as? Bool == true && said["state"] as? String == "on" }
    _ = await messenger.call("askInSession", ["id": 2, "asks": true])
    try await until("asked") { portal.asked.last == "/d1/people/1201 true" }
    _ = await messenger.call("shareSessionScreen", ["id": 2])
    XCTAssertEqual(voice.pictures, [], "only who started it")
    _ = await messenger.call("signOut")
    XCTAssertFalse(voice.left, "it has nothing to do with the account")
    _ = await messenger.call("endSession", ["id": 2])
    try await until("left") { portal.asked.last == "/d1/leave" }
    XCTAssertTrue(voice.left)
  }

  func testADiscussionStartsOnlyInFront() async throws {
    let messenger = Messenger()
    let (bridge, line, _) = try await talking(messenger)
    bridge.discussion.end()
    // One that hasn't begun yet can't listen from behind another app.
    bridge.discussion.start(2, about: chat(messenger), agents: [], voice: Voice(), pictures: Voice(), link: line, language: "en")
    XCTAssertTrue(bridge.discussion.isRunning)
    post(UIApplication.didEnterBackgroundNotification)
    XCTAssertFalse(bridge.discussion.isRunning)

    bridge.agents = []
    let context = (await messenger.call("readState") as? [String: Any])?["context"] as? String
    bridge.agents = [workspace()]
    let start: [String: Any] = ["context": context ?? "", "id": 3, "target": ["host": genie.atem_device_id], "about": [String: String]()]
    var refused = await messenger.call("startTalk", start) as? FlutterError
    XCTAssertEqual(refused?.message, "The discussion couldn’t start. Try again.")
    post(UIApplication.didBecomeActiveNotification)
    refused = await messenger.call("startTalk", start) as? FlutterError
    XCTAssertEqual(refused?.message, "This chat can’t be sent to right now.", "it got as far as the chat")
  }

  func testWhatALockedPhoneCantSaveIsSavedLater() throws {
    let account = "runner-tests-" + UUID().uuidString
    let fence = { AtemSessionHostFence(account: "account", device: $0, trust: 3) }
    var store: RemoteRecoveryStore? = try RemoteRecoveryStore(accountID: account, operation: "phone-chat-receipts")
    var journal: AtemSessionJournal? = PhoneAgentWorkspace.journal(in: store!)
    PhoneLock.isLocked = { true }
    try journal?.update { $0.hosts.append(fence("genie")) }
    XCTAssertEqual(journal?.loadFailed, false)
    XCTAssertNil(try store?.read())
    PhoneLock.isLocked = { false }
    try journal?.update { $0.hosts.append(fence("truck")) }
    (journal, store) = (nil, nil)
    let again = PhoneAgentWorkspace.journal(in: try RemoteRecoveryStore(accountID: account, operation: "phone-chat-receipts"))
    XCTAssertEqual(again.snapshot.hosts.map(\.device), ["genie", "truck"])
  }

  /// A running check, or the setup screen as it closes, holds the protected store's lock.
  func testThePhonesStateReadsWhileSomethingUsesItsEnrollment() throws {
    let bridge = MobileWorkspaceBridge(messenger: Messenger())
    let login = try MobileAccountLogin(development: true)
    login.subject = "runner-tests"
    bridge.accountLogin = login
    func state() -> (access: String?, notice: String?) {
      var state: [String: Any]?
      _ = bridge.onListen(withArguments: nil) { state = $0 as? [String: Any] }
      return (state?["access"] as? String, state?["notice"] as? String)
    }
    let before = state()
    XCTAssertEqual(before.access, "notEnrolled")

    var used: RemotePhoneEnrollment? = try login.phoneEnrollment()
    NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    let during = state()
    XCTAssertEqual(during.access, "notEnrolled")
    XCTAssertEqual(during.notice, before.notice)
    XCTAssertTrue(login.openEnrollment === used)

    used = nil
    XCTAssertNil(login.openEnrollment, "nothing keeps it once its use ends")
    XCTAssertNoThrow(try login.phoneEnrollment())
  }

  func testFlutterIsToldWhyAFileIsNotHere() async throws {
    let messenger = Messenger(), bridge = MobileWorkspaceBridge(messenger: messenger)
    // The bridge's start forgets the agents and the files on their way.
    _ = await messenger.call("readState")
    let login = try MobileAccountLogin(development: true)
    login.subject = "runner-tests"
    bridge.accountLogin = login
    bridge.agents = [workspace()]
    let file = AgentChatFile(file_id: UUID().uuidString.lowercased(), name: "notes.txt", size: 10, media_type: "text/plain",
      digest: String(repeating: "0", count: 64))
    func get(_ row: [String: Any], _ target: [String: Any]) async -> String? {
      await messenger.call("getFile", ["file": row, "target": target]) as? String
    }
    var answer = await get(file.presentation, target("Portal"))
    XCTAssertEqual(answer, "away")
    var bare = file
    bare.digest = nil
    answer = await get(bare.presentation, target("Portal"))
    XCTAssertEqual(answer, "notFound")
    answer = await get([:], [:])
    XCTAssertEqual(answer, "notFound")
    // Not among the app's copies, which the bridge's start removes meanwhile.
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try Data("text".utf8).write(to: url)
    let here = try PhoneChatFileCopies.draft(url, name: "notes.txt")
    ChatPictures.keep(here)
    defer { here.removeCopy(); ChatPictures.remove(here.id) }
    answer = await get(here.presentation, target("Portal"))
    XCTAssertEqual(answer, "here")
    _ = await messenger.call("stopFile")
  }

  /// A font that isn't found falls back to the system's without a word.
  func testThePagesUseTheAppsFonts() {
    XCTAssertEqual(PhonePageStyle.font(.sans, 15).fontName, "IBMPlexSans-Regular")
    XCTAssertEqual(PhonePageStyle.font(.serif, 27).fontName, "IBMPlexSerif-Regular")
    XCTAssertEqual(PhonePageStyle.font(.mono, 15).fontName, "IBMPlexMono-Regular")
  }
}

@MainActor
final class PhoneChatFilesTests: XCTestCase {
  private typealias Copies = PhoneChatFileCopies
  private var kept: (URL, URL)!
  private var folder: URL!

  override func setUpWithError() throws {
    folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    kept = (Copies.folder, ChatPictures.folder)
    (Copies.folder, ChatPictures.folder) = (folder.appendingPathComponent("copies"), folder.appendingPathComponent("pictures"))
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  }
  override func tearDownWithError() throws {
    (Copies.folder, ChatPictures.folder) = kept
    try FileManager.default.removeItem(at: folder)
  }

  private var copies: Int { (try? FileManager.default.contentsOfDirectory(atPath: Copies.folder.path).count) ?? 0 }

  private func file(_ name: String, _ size: UInt64 = 10) throws -> URL {
    let url = folder.appendingPathComponent(name)
    XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: nil))
    try FileHandle(forWritingTo: url).truncate(atOffset: size)
    return url
  }

  private func picture(_ name: String, _ type: UTType) throws -> URL {
    let url = folder.appendingPathComponent(name)
    let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 20)).image { $0.fill(CGRect(x: 0, y: 0, width: 40, height: 20)) }
    let target = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(target, try XCTUnwrap(image.cgImage), nil)
    XCTAssertTrue(CGImageDestinationFinalize(target))
    return url
  }

  @MainActor func testEveryChatOfAConnectedHostIsThereAtTheNextLaunch() {
    func chat(_ host: String, _ session: String, _ since: UInt64 = 1, name: String? = nil) -> PhoneRecentChat {
      PhoneRecentChat(target: AtemSessionTarget(account_id: "account", atem_device_id: host, host_trust_gen: 1, session_id: session,
        process_gen: "p"), name: name ?? session, provider: "claude", activitySince: since)
    }
    let saved = [chat("truck", "opened"), chat("truck", "ended"), chat("genie", "away")]
    let now = PhoneRecentChats.current(saved, online: ["truck": [chat("truck", "older", 5), chat("truck", "opened", 7, name: "renamed"),
      chat("truck", "newer", 9)]])
    XCTAssertEqual(now.map(\.name), ["renamed", "away", "newer", "older"])
    XCTAssertEqual(now.first?.activitySince, 7)
    XCTAssertEqual(PhoneRecentChats.current(now, online: [:]), now, "the hosts are away again")
    XCTAssertEqual(PhoneRecentChats.current(saved, online: ["truck": []]).map(\.name), ["away"])

    let full = (0..<30).map { chat("genie", "g\($0)") }
    XCTAssertEqual(PhoneRecentChats.current(full, online: ["truck": (0..<4).map { chat("truck", "t\($0)", $0) }]).map(\.name),
      full.map(\.name) + ["t3", "t2"])
  }

  func testAPickedFileIsCopiedOrMoved() throws {
    let photo = try file("a.bin")
    _ = try Copies.take(photo, name: "a.bin", moving: false)
    XCTAssertTrue(FileManager.default.fileExists(atPath: photo.path))
    let copy = try Copies.take(photo, name: "a.bin", moving: true)
    XCTAssertFalse(FileManager.default.fileExists(atPath: photo.path))
    let draft = try Copies.draft(copy, name: "a.unknownkind")
    XCTAssertEqual([draft.name, draft.mediaType], ["a.unknownkind", "application/octet-stream"])
    XCTAssertTrue(draft.isCopy)

    let big = try file("big.mov", 52_428_801)
    XCTAssertThrowsError(try Copies.take(big, name: "big.mov", moving: true)) {
      XCTAssertEqual($0.localizedDescription, "big.mov is too big. A file can have up to 50 MB.")
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: big.path), "the system's copy of it goes too")
    XCTAssertThrowsError(try Copies.take(folder, name: "Notes", moving: false)) {
      XCTAssertEqual($0 as? ChatFileDraft.Refusal, .folder("Notes"))
    }
    XCTAssertEqual(copies, 2)
    Copies.removeLeftovers()
    XCTAssertEqual(copies, 0)
  }

  func testAnApplePictureGoesAsAJPEG() throws {
    for (name, shown) in [("IMG_1.HEIC", "IMG_1.jpg"), ("wrong.jpg", "wrong.jpg")] {
      let draft = try Copies.draft(Copies.take(try picture(name, .heic), name: name, moving: true), name: name)
      XCTAssertEqual([draft.name, draft.mediaType], [shown, "image/jpeg"])
      let source = try XCTUnwrap(CGImageSourceCreateWithURL(draft.url as CFURL, nil))
      XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.jpeg.identifier)
    }
    let screenshot = try Copies.draft(Copies.take(try picture("shot.png", .png), name: "shot.png", moving: true), name: "shot.png")
    XCTAssertEqual([screenshot.name, screenshot.mediaType], ["shot.png", "image/png"])
    XCTAssertEqual(copies, 3, "the originals are gone")
  }

  func testWhatIsTakenOfAPhotoAndOfSomethingCopied() {
    XCTAssertEqual(Copies.photo(["public.heic", "public.jpeg"]), .jpeg)
    XCTAssertEqual(Copies.photo(["public.heic"]), .heic)
    XCTAssertEqual(Copies.photo(["com.apple.quicktime-movie"]), .quickTimeMovie)
    XCTAssertEqual(Copies.pasted(["public.png", "public.url"]), .png)
    XCTAssertEqual(Copies.pasted(["com.adobe.pdf"]), .pdf)
    for words in [["public.utf8-plain-text"], ["public.png", "public.html"], ["public.url"], []] { XCTAssertNil(Copies.pasted(words)) }
    XCTAssertEqual(Copies.name("IMG_1", type: .jpeg, file: URL(fileURLWithPath: "/tmp/IMG_1.jpeg")), "IMG_1.jpeg")
    XCTAssertEqual(Copies.name("a.pdf", type: .pdf, file: nil), "a.pdf")
    XCTAssertEqual(Copies.name("Picture", type: .png, file: nil), "Picture.png")
  }

  /// Stands in for the screen and the owner.
  private final class Presenter: UIViewController {
    var picks: ((UIViewController) -> Void)?
    override func present(_ screen: UIViewController, animated: Bool, completion: (() -> Void)? = nil) { picks?(screen) }
  }

  func testPickedFilesAreReadInOrder() async throws {
    let picker = PhoneChatFilePicker(), presenter = Presenter()
    var urls = [try file("a.log"), folder.appendingPathComponent("gone.log")]
    for index in 2...10 { urls.append(try file("n\(index).log")) }
    presenter.picks = { screen in
      let screen = screen as! UIDocumentPickerViewController
      XCTAssertTrue(picker.picking)
      screen.delegate?.documentPicker?(screen, didPickDocumentsAt: urls)
    }
    let picked = try await picker.pick("files", from: presenter)
    XCTAssertEqual(picked.map { one -> String in
      switch one { case .success(let file): return file.name; case .failure(let error): return error.localizedDescription }
    }, ["a.log", "gone.log can’t be read."] + (2...9).map { "n\($0).log" } + ["A message can have up to 10 files."])
    XCTAssertFalse(urls.contains { FileManager.default.fileExists(atPath: $0.path) }, "the system's copies are gone")

    presenter.picks = { $0.presentationController?.delegate?.presentationControllerDidDismiss?($0.presentationController!) }
    for source in ["files", "photos"] {
      let none = try await picker.pick(source, from: presenter)
      XCTAssertTrue(none.isEmpty, "swiped away")
    }
    XCTAssertFalse(picker.picking)
  }

  func testACopiedPictureIsPastedAsAFile() async throws {
    let board = UIPasteboard.general, picker = PhoneChatFilePicker()
    defer { board.items = [] }
    board.string = "words"
    XCTAssertFalse(picker.canPaste)
    board.setData(try Data(contentsOf: picture("shot.png", .png)), forPasteboardType: UTType.png.identifier)
    XCTAssertTrue(picker.canPaste)
    // iOS needs a moment when one copy follows another at once.
    try await Task.sleep(for: .milliseconds(300))
    let picked = try await picker.pick("paste", from: UIViewController())
    let file = try XCTUnwrap(picked.first).get()
    XCTAssertEqual(file.mediaType, "image/png")
    XCTAssertTrue(file.name.hasPrefix("Picture ") && file.name.hasSuffix(".png"), file.name)
    XCTAssertNotNil(ChatPictures.url(file.id))
  }

  func testSomethingMadeInTheAppIsAFileToo() async throws {
    let picker = PhoneChatFilePicker(), drawn = try Data(contentsOf: picture("drawn.png", .png))
    let file = try await picker.add(drawn, name: "Canvas.png").get()
    XCTAssertEqual([file.name, file.mediaType], ["Canvas.png", "image/png"])
    XCTAssertTrue(file.isCopy)
    XCTAssertEqual(try Data(contentsOf: file.url), drawn)
    XCTAssertNotNil(ChatPictures.url(file.id), "the chat shows it")

    let text = try await picker.add(Data("$ ls".utf8), name: "Output.txt").get()
    XCTAssertEqual([text.name, text.mediaType], ["Output.txt", "text/plain"])
    XCTAssertNil(ChatPictures.url(text.id))

    let big = await picker.add(Data(count: 52_428_801), name: "big.txt")
    XCTAssertThrowsError(try big.get()) {
      XCTAssertEqual($0.localizedDescription, "big.txt is too big. A file can have up to 50 MB.")
    }
    XCTAssertEqual(copies, 2)
  }

  func testAFileOpensInQuickLookBeforeAndAfterItIsSent() async throws {
    let picker = PhoneChatFilePicker(), presenter = Presenter()
    var shown: [UIViewController] = []
    presenter.picks = { shown.append($0) }
    let shot = try await picker.add(Data(contentsOf: picture("shot.png", .png)), name: "shot.png").get()
    let notes = try await picker.add(Data("notes".utf8), name: "../notes.txt").get()
    for file in [shot, notes] { XCTAssertTrue(PhoneFilePreview.open(file.id, from: presenter)) }
    // The host has the message.
    let sent = try Data(contentsOf: shot.url)
    shot.removeCopy()
    XCTAssertTrue(PhoneFilePreview.open(shot.id, from: presenter))
    let files = try shown.map { screen in
      let preview = try XCTUnwrap((screen as? UINavigationController)?.viewControllers.first as? PhoneFilePreview)
      XCTAssertNotNil(preview.navigationItem.leftBarButtonItem, "the way back")
      XCTAssertEqual(preview.dataSource?.numberOfPreviewItems(in: preview), 1)
      return try XCTUnwrap(preview.dataSource?.previewController(preview, previewItemAt: 0).previewItemURL)
    }
    XCTAssertEqual(files.map(\.lastPathComponent), ["shot.png", ".._notes.txt", "shot.png"], "a name is never a path")
    XCTAssertEqual(try Data(contentsOf: files[2]), sent, "the whole one")

    XCTAssertTrue(PhoneFilePreview.open(shot.id, from: shown[0]), "tapped twice, it opens once")
    // Another message has the same picture.
    let again = try await picker.add(sent, name: "again.png").get()
    let kept = try [shot, again].map { try XCTUnwrap(ChatPictures.original($0.id)) }
    XCTAssertEqual(kept.map(\.lastPathComponent), ["shot.png", "again.png"])
    XCTAssertEqual(Set(kept.map { $0.deletingLastPathComponent().lastPathComponent }), [shot.digest], "it is here once")
    again.discard()
    XCTAssertTrue(PhoneFilePreview.open(shot.id, from: presenter))

    notes.discard()
    for id in [notes.id, UUID().uuidString.lowercased()] { XCTAssertFalse(PhoneFilePreview.open(id, from: presenter)) }
    ChatPictures.removeOld(now: Date().addingTimeInterval(8 * 86_400))
    XCTAssertFalse(PhoneFilePreview.open(shot.id, from: presenter))
    XCTAssertEqual(shown.count, 4)
  }

  func testFlutterGetsTheMessagesAndTheirFiles() throws {
    let shot = try Copies.draft(Copies.take(try picture("shot.png", .png), name: "shot.png", moving: true), name: "shot.png")
    ChatPictures.keep(shot)
    let target = AtemSessionTarget(account_id: "account", atem_device_id: "genie", host_trust_gen: 3, session_id: "ses-aaaaaaaaaaaa",
      process_gen: "11111111-1111-4111-8111-111111111111")
    let sender = ChatFileSender()
    let id = sender.send("text", files: [shot], to: target, through: nil)
    let chat = try XCTUnwrap(sender.messages.waitingChats(owner: "owner") { _ in false }.first)
    XCTAssertEqual((chat["target"] as? [String: Any])?["account"] as? String, "owner")
    let row = try XCTUnwrap((chat["sending"] as? [[String: Any]])?.first)
    XCTAssertEqual(Set(row.keys), ["requestId", "text", "files", "sent", "total", "state", "canCancel", "discussed"])
    XCTAssertEqual([row["requestId"], row["text"], row["state"]] as? [String], [id, "text", "waiting"])
    XCTAssertEqual(sender.messages[0].presentation(reached: true)["state"] as? String, "sending")
    let shown = try XCTUnwrap((row["files"] as? [[String: Any]])?.first)
    XCTAssertEqual(shown["picture"] as? String, ChatPictures.url(shot.id)?.path)
    XCTAssertNotNil(shown["picture"] as? String)
    let other = AgentChatFile(file_id: "other", name: "other.png", size: 1, media_type: "image/png", removed: true).presentation
    XCTAssertNil(other["picture"], "from another device")
    XCTAssertEqual(other["removed"] as? Bool, true)
    let here = AgentChatFile(file_id: shot.id, name: "shot.png", size: 1, media_type: "image/png", removed: true).presentation
    XCTAssertEqual(here["removed"] as? Bool, false, "this phone still has it")
  }

  func testAFileOfAnotherDeviceComesFromItsHost() throws {
    let codex = try Codex(), bytes = Data(count: 150_000)
    let sent = try Copies.draft(Copies.write(bytes, name: "notes.txt"), name: "notes.txt")
    let row = AgentChatFile(file_id: UUID().uuidString.lowercased(), name: "notes.txt", size: sent.size, media_type: "text/plain",
      digest: sent.digest).presentation
    let file = try XCTUnwrap(AgentChatFile(row)), flutter = PhoneAgentWorkspace.presentationTarget(codex.target, owner: "owner")
    XCTAssertEqual(file.presentation as NSDictionary, row as NSDictionary)
    XCTAssertEqual(AtemSessionTarget(flutter, account: "account"), codex.target)
    XCTAssertEqual(AtemSessionTarget(flutter, account: nil)?.account_id, "owner")
    for (key, wrong) in [("digest", "../up"), ("id", "up"), ("size", -1)] as [(String, Any)] {
      XCTAssertNil(AgentChatFile(row.merging([key: wrong]) { $1 }), key)
    }

    let progress = PhoneFileProgress(), fetcher = codex.sender.fetcher
    var told: [[String: Any]] = [], outcomes: [ChatFileFetcher.Outcome] = []
    _ = progress.onListen(withArguments: nil) { if let row = $0 as? [String: Any] { told.append(row) } }
    let watching = fetcher.$shown.sink { progress.show($0) }
    fetcher.get(file, from: codex.target, through: codex.client) { outcomes.append($0) }
    while let asked = codex.gets.first {
      codex.gets.removeFirst()
      var piece = AtemSessionMessage(op: "file_data")
      (piece.re, piece.file_id, piece.offset) = (asked.id, asked.file_id, asked.offset)
      piece.data = bytes.dropFirst(Int(asked.offset!)).prefix(98_304).base64EncodedString()
      codex.receive(piece)
    }
    XCTAssertEqual(outcomes, [.here])
    XCTAssertEqual(told.map { $0["percent"] as? Int }, [0, 65])
    XCTAssertEqual(Set(told.compactMap { $0["fileId"] as? String }), [file.file_id])
    var shown: [UIViewController] = []
    let presenter = Presenter()
    presenter.picks = { shown.append($0) }
    XCTAssertTrue(PhoneFilePreview.open(file.file_id, from: presenter))
    XCTAssertEqual(shown.count, 1)
    watching.cancel()
  }

  func testFlutterGetsWhatWaitsOnTheHost() throws {
    let codex = try Codex(), (target, sender, client) = (codex.target, codex.sender, codex.client!)
    let event = codex.event, rows = codex.rows
    let id = sender.send("Go on", files: [], to: target, through: client)
    XCTAssertEqual(codex.prompts.map(\.deliver), ["queue"])
    let request = try XCTUnwrap(codex.prompts.first?.request_id), another = "99999999-9999-4999-8999-999999999999"
    try event("waiting", ["requestId": request, "text": "Go on", "at": 1])
    try event("waiting", ["requestId": another, "text": "And this", "files": [["file_id": another, "name": "a.txt", "size": 10, "media_type": "text/plain"]],
      "at": 1])
    try event("status", ["state": "ready", "since": 1_760_500_000_000, "waiting": ["n": 2, "reason": "typing", "anyway": true] as [String: Any]])
    var shown = try rows()
    XCTAssertEqual(shown.map { $0["requestId"] as? String }, [id, another])
    XCTAssertEqual(shown.map { $0["text"] as? String }, ["Go on", "And this"])
    XCTAssertEqual(shown.map { $0["state"] as? String }, ["kept", "kept"])
    XCTAssertEqual(shown.map { $0["reason"] as? String }, ["typing", "typing"])
    XCTAssertEqual(shown.map { $0["canCancel"] as? Bool }, [true, true])
    XCTAssertEqual(shown.map { $0["anyway"] as? Bool }, [false, true])
    XCTAssertEqual(((shown[1]["files"] as? [[String: Any]])?.first)?["name"] as? String, "a.txt")

    var outcome: AtemSessionClient.Anyway?
    client.sendAnyway(target) { outcome = $0 }
    XCTAssertEqual(try rows().map { $0["anyway"] as? Bool }, [false, false], "asked once")
    try event("send_anyway_result", ["outcome": "done", "draft": "set_aside"])
    XCTAssertEqual(outcome, .setAside)

    sender.askBack(another, through: client)
    XCTAssertEqual(codex.chats.last?.requestId, another)
    shown = try rows()
    XCTAssertEqual(shown.map { $0["canCancel"] as? Bool }, [true, false])
    try event("waiting_gone", ["requestId": another, "outcome": "cancelled"])
    try event("cancel_result", ["requestId": another, "outcome": "cancelled"])
    // What the owner takes back comes as a row of its own, and Flutter collects it.
    let back = try XCTUnwrap(rows().last)
    XCTAssertEqual([back["requestId"], back["state"], back["detail"]] as? [String], [another, "back", "This message had files. Add them again."])
  }

  func testFlutterGetsWhatClaudeAsks() throws {
    let merge = AtemQuestion(header: "Pull requests", question: "Merge both?", multi_select: false,
      options: [.init(label: "Yes", description: "Squash-merge."), .init(label: "Not yet", description: "")])
    let card = AtemApprovalRequest(approval_id: "a", session_id: "s", process_gen: "p", tool: "AskUserQuestion", summary: "Merge both?",
      created_at: 1, always_rules: [], questions: [merge])
    let ask = try XCTUnwrap(card.ask)
    let question = try XCTUnwrap((ask["questions"] as? [[String: Any]])?.first)
    XCTAssertNil(ask["plan"])
    XCTAssertEqual([question["header"], question["text"]] as? [String], ["Pull requests", "Merge both?"])
    XCTAssertEqual(question["several"] as? Bool, false)
    XCTAssertEqual(question["options"] as? [[String: String]],
      [["label": "Yes", "description": "Squash-merge."], ["label": "Not yet", "description": ""]])
    var plan = card
    (plan.questions, plan.plan) = (nil, "## Move it")
    XCTAssertEqual(plan.ask as? [String: String], ["plan": "## Move it"])
    plan.plan = nil
    XCTAssertNil(plan.ask, "an ordinary approval")

    let part = AgentChatPart(id: "p", kind: "approval", approval_id: "a", state: "answered", questions: [merge],
      answers: [AtemAnswer(options: [], text: "Only one")])
    let answered = try XCTUnwrap(part.ask)
    XCTAssertEqual([answered["id"], answered["state"]] as? [String], ["a", "answered"])
    let answer = try XCTUnwrap((answered["answers"] as? [[String: Any]])?.first)
    XCTAssertEqual(answer["options"] as? [Int], [])
    XCTAssertEqual(answer["text"] as? String, "Only one")
    // As the channel takes it: a value it doesn't know would end the app there.
    XCTAssertNotNil(FlutterStandardMessageCodec.sharedInstance().encode(answered))
    XCTAssertNil(AgentChatPart(id: "p", kind: "approval", approval_id: "a", state: "allowed").ask)

    let codec = FlutterStandardMessageCodec.sharedInstance()
    let sent = try XCTUnwrap(codec.decode(codec.encode([["options": [0, 2], "text": "And this"], ["options": [1]]])) as? [[String: Any]])
    XCTAssertEqual(try sent.map(AtemAnswer.init(chosen:)), [AtemAnswer(options: [0, 2], text: "And this"), AtemAnswer(options: [1])])
    XCTAssertThrowsError(try AtemAnswer(chosen: ["text": "And this"]))
  }

  func testFlutterGetsWhatTheCheckOfATaskFound() throws {
    let found = try JSONDecoder().decode(RemoteTaskCheck.self,
      from: Data(#"{"verdict":"result","question":"A report, or a fix?","texts":["Tell me why."]}"#.utf8))
    let codec = FlutterStandardMessageCodec.sharedInstance()
    XCTAssertEqual(codec.decode(codec.encode(found.row)) as? NSDictionary,
      ["verdict": "result", "question": "A report, or a fix?", "texts": ["Tell me why."]])
    XCTAssertEqual(RemoteTaskCheck(.pass).row as NSDictionary, ["verdict": "pass", "question": "", "texts": [String]()])
    XCTAssertEqual(RemoteTaskCheck(.once).row["verdict"] as? String, "once")
  }

  func testFlutterGetsWhatACommandPrinted() {
    XCTAssertEqual(AgentChatPart(id: "output", kind: "output", text: "ok\n", exit_code: 1).output as? NSDictionary, ["text": "ok\n", "exitCode": 1])
    XCTAssertEqual(AgentChatPart(id: "output", kind: "output", text: "").output as? NSDictionary, ["text": ""])
    XCTAssertNil(AgentChatPart(id: "p", kind: "text", markdown: "!ls").output)
  }

  func testAMessageThatIsTooLongIsNotTaken() {
    let sender = ChatFileSender()
    let connection = workspace(sender)
    // Two bytes for each letter.
    XCTAssertThrowsError(try connection.send([:], text: String(repeating: "é", count: 16_385), files: [])) {
      XCTAssertEqual($0.localizedDescription, "This message is too long.")
    }
    XCTAssertThrowsError(try connection.send([:], text: String(repeating: "é", count: 16_384), files: [])) {
      XCTAssertNotEqual($0.localizedDescription, "This message is too long.")
    }
    XCTAssertTrue(sender.messages.isEmpty)
  }
}

/// What Flutter hears of the CMD tabs. The same as Android's `MobileCommandsTest`.
@MainActor
final class PhoneCommandsTests: XCTestCase {
  private final class Request: CommandRequestProtocol {
    let run: CommandRunStatement?
    let id: String
    init(_ run: CommandRunStatement?, id: String = "run-1") { (self.run, self.id) = (run, id) }
    func statement() -> CommandStatement {
      CommandStatement(account: "account", signer: "phone", hostId: "genie", channelId: "channel", ageMs: 1, runId: id, run: run)
    }
    func statementBytes() -> Data { Data((run?.text ?? "on").utf8) }
    func signRequest() -> SignRequest {
      SignRequest(keyId: "phone", purpose: .command, freshConfirmation: true, label: "atem-command-v1", input: statementBytes(), bodyJson: nil)
    }
    func finish(signature: Data) throws -> CredSigned { CredSigned(statement: statementBytes(), signature: signature) }
  }

  private final class Link: AtemSessionCommandLink {
    private(set) var sent = 0
    var last: String { "\(sent)" }
    func commandsOnRequest() throws -> any CommandRequestProtocol { Request(nil) }
    func commandRunRequest(session: String, text: String) throws -> any CommandRequestProtocol {
      Request(CommandRunStatement(sessionId: session, processGen: "process", text: text, inChat: false))
    }
    func chatCommandRequest(session: String, text: String) throws -> any CommandRequestProtocol {
      Request(CommandRunStatement(sessionId: session, processGen: "process", text: text, inChat: true), id: UUID().uuidString.lowercased())
    }
    func perform(_ operation: RemoteAgentOperation) throws -> String { sent += 1; return last }
  }

  private var events: [[String: Any]] = []
  private var asked: [(String?, PhoneCommands.Names)] = []
  private let link = Link()
  private let s = "ses-1"

  private var page: [String: Any] { events.last?["page"] as? [String: Any] ?? [:] }
  private var run: [String: Any] { (page["runs"] as? [[String: Any]])?.last ?? [:] }
  private var question: [String: Any]? { events.last?["question"] as? [String: Any] }
  private func host(_ id: String) -> [String: Any] { (events.last?["hosts"] as? [String: [String: Any]])?[id] ?? [:] }

  private func commands(on: Bool) -> PhoneCommands {
    let commands = PhoneCommands { [unowned self] _, question, names in
      asked.append((question.run?.text, names))
      return Data("signature".utf8)
    }
    _ = commands.onListen(withArguments: nil) { [unowned self] in
      // As the channel takes it: a value it doesn't know would end the app there.
      XCTAssertNotNil(FlutterStandardMessageCodec.sharedInstance().encode($0))
      events.append($0 as? [String: Any] ?? [:])
    }
    commands.host("genie").connected(link, runtime: "runtime-1", offered: true, manages: true)
    commands.host("genie").receive(.commands(re: nil, on: on))
    return commands
  }

  private func settle() async throws { try await Task.sleep(for: .milliseconds(120)) }

  func testTheSwitchAndItsQuestion() async throws {
    let commands = commands(on: false)
    XCTAssertEqual(events.count, 1, "changes come together, a moment later")
    try await settle()
    XCTAssertEqual(events.count, 2)
    XCTAssertEqual(["on", "ready", "manages", "changing"].map { host("genie")[$0] as? Bool }, [false, true, true, false])
    XCTAssertNil(host("genie")["note"])

    commands.ask("genie", nil)
    let question = try XCTUnwrap(question)
    XCTAssertEqual(question["host"] as? String, "genie")
    XCTAssertNil(question["text"])
    await commands.confirm("genie", question: "another", names: .init(host: "Genie"))
    XCTAssertTrue(asked.isEmpty)
    await commands.confirm("genie", question: question["id"] as? String ?? "", names: .init(host: "Genie"))
    try await settle()
    XCTAssertEqual(asked.map(\.1), [.init(host: "Genie")])
    XCTAssertNil(self.question)
    XCTAssertEqual(host("genie")["changing"] as? Bool, true)
  }

  func testACommandFromTheBoxToItsOutput() async throws {
    let commands = commands(on: true)
    commands.show("genie", s, name: "Genie")
    commands.host("genie").receive(.commandRuns(re: link.last, sessionId: s, runs: []))
    commands.type("genie", s, "make", number: 3)
    try await settle()
    XCTAssertEqual(page["draft"] as? String, "make")
    XCTAssertEqual(page["typed"] as? Int, 3)
    XCTAssertEqual(page["canRun"] as? Bool, true)
    XCTAssertNil(page["hint"])
    commands.ask("genie", s)
    XCTAssertEqual(question?["text"] as? String, "make")
    XCTAssertEqual(question?["length"] as? String, "1 line. Scroll to read all of it.")
    await commands.confirm("genie", question: question?["id"] as? String ?? "", names: .init(host: "Genie", session: "Portal"))
    try await settle()
    XCTAssertEqual(asked.map(\.0), ["make"])
    XCTAssertEqual(asked.map(\.1), [.init(host: "Genie", session: "Portal")])
    XCTAssertEqual(page["sending"] as? Bool, true)
    XCTAssertEqual(page["draft"] as? String, "make")

    let run = CommandRun(runId: "run-1", deviceId: "phone", text: "make", startedAt: 1, endedAt: nil, elapsedMs: 0, state: .running, exitCode: nil, size: 4)
    commands.host("genie").receive(.command(re: link.last, sessionId: s, run: run))
    try await settle()
    XCTAssertEqual(page["sending"] as? Bool, false)
    XCTAssertEqual(page["draft"] as? String, "")
    XCTAssertEqual(page["hint"] as? String, "One command runs at a time.")
    XCTAssertEqual(self.run["state"] as? String, "Running · 0:00")
    XCTAssertNil(self.run["output"])
    commands.host("genie").appeared("run-1", s)
    commands.host("genie").receive(.commandText(re: link.last, runId: "run-1", from: 0, text: "all\n", next: 4))
    try await settle()
    XCTAssertEqual(self.run["output"] as? [String: String], ["head": "all\n", "tail": ""])
    XCTAssertEqual(self.run["read"] as? Bool, true)
    let count = events.count
    try await Task.sleep(for: .milliseconds(1100))
    XCTAssertGreaterThan(events.count, count, "its time counts on")
    XCTAssertNil(self.run["output"], "the output only when there is more")
    commands.show("genie", s, name: "Genie")
    try await settle()
    XCTAssertNotNil(self.run["output"], "and for a page that opens again")
  }

  private var answer: [String: Any]? { events.last?["answer"] as? [String: Any] }

  func testAChatsCommandGoesAfterAYes() async throws {
    let codex = try Codex(), commands = commands(on: true)
    let chat = AtemSessionCommands.Chat(target: codex.target, client: codex.client, sender: codex.sender, host: "Genie")
    XCTAssertEqual(commands.askInChat("!ls", hasFiles: true, in: chat, again: nil), "A ! command can’t have files.")
    XCTAssertTrue(question == nil && answer == nil)

    XCTAssertNil(commands.askInChat("!ls", hasFiles: false, in: chat, again: nil))
    XCTAssertEqual(question?["text"] as? String, "!ls")
    let id = try XCTUnwrap(question?["id"] as? String)
    XCTAssertEqual(answer as? NSDictionary, ["id": id, "sent": false])
    commands.host("genie").cancelQuestion()
    try await settle()
    XCTAssertNil(question)
    XCTAssertEqual(answer as? NSDictionary, ["id": id, "sent": false])
    XCTAssertTrue(asked.isEmpty && codex.prompts.isEmpty)

    XCTAssertNil(commands.askInChat("!ls", hasFiles: false, in: chat, again: nil))
    let second = try XCTUnwrap(question?["id"] as? String)
    await commands.confirm("genie", question: second, names: .init(host: "Genie", session: "Portal"))
    try await settle()
    XCTAssertEqual(asked.map(\.0), ["!ls"])
    XCTAssertNil(question)
    XCTAssertEqual(answer as? NSDictionary, ["id": second, "sent": true])
    XCTAssertEqual(codex.prompts.count, 1)
    let row = try XCTUnwrap(codex.rows().first)
    XCTAssertEqual([row["text"], row["state"]] as? [String], ["!ls", "sending"])
    XCTAssertEqual(codex.sender.messages[0].presentation(reached: false)["state"] as? String, "sending", "it doesn't wait for its host")

    // Tried again, the message itself says why it can't go.
    codex.sender.forgotten(codex.target)
    let message = codex.sender.messages[0].id
    commands.host("genie").receive(.commands(re: nil, on: false))
    let why = "Commands are off on Genie. Switch them on, on the host’s page."
    XCTAssertEqual(commands.askInChat("!ls", hasFiles: false, in: chat, again: message), why)
    XCTAssertEqual(try codex.rows().map { $0["detail"] as? String }, [why])
    XCTAssertEqual(codex.prompts.count, 1)
  }

  func testAQuestionThatGoesAwaySaysWhy() async throws {
    let codex = try Codex(), commands = commands(on: true)
    let chat = AtemSessionCommands.Chat(target: codex.target, client: codex.client, sender: codex.sender, host: "Genie")
    XCTAssertNil(commands.askInChat("!ls", hasFiles: false, in: chat, again: nil))
    commands.host("genie").receive(.commands(re: nil, on: false))
    try await settle()
    XCTAssertNil(question)
    XCTAssertEqual(answer?["why"] as? String, "Commands are off on this host.")
    commands.forget()
    XCTAssertNil(answer)
  }

  func testAfterSigningOutNothingIsLeft() async throws {
    let commands = commands(on: true)
    commands.show("genie", s, name: "Genie")
    commands.type("genie", s, "secret", number: 1)
    let old = commands.host("genie")
    commands.forget()
    XCTAssertTrue(events.last?["page"] == nil && (events.last?["hosts"] as? [String: Any])?.isEmpty == true)
    old.receive(.commands(re: nil, on: true))
    try await settle()
    XCTAssertEqual((events.last?["hosts"] as? [String: Any])?.isEmpty, true)
    XCTAssertEqual(commands.host("genie").page(s).draft, "")
  }
}
#endif

/// Voice and Signaling share Agora's aosl. Neither logs in or joins here.
@MainActor
final class SignalingLibraryTests: XCTestCase {
  private final class Voice: NSObject, AgoraRtcEngineDelegate {}
  private final class Line: NSObject, AgoraRtmClientDelegate {}

  func testBothLibrariesAreUpAtOnceAndGoInEitherOrder() throws {
    let app = "f1e2d3c4b5a698701122334455667788", delegate = Voice(), listener = Line()
    for voiceFirst in [true, false] {
      let voice = AgoraRtcEngineConfig()
      voice.appId = app
      XCTAssertEqual(AgoraRtcEngineKit.sharedEngine(with: voice, delegate: delegate).enableLocalAudio(false), 0)
      let config = AgoraRtmClientConfig(appId: app, userId: "1201")
      config.useStringUserId = false
      let encryption = AgoraRtmEncryptionConfig()
      (encryption.encryptionMode, encryption.encryptionKey, encryption.encryptionSalt) = (.AES256GCM, "a key", Data(repeating: 7, count: 32))
      config.encryptionConfig = encryption
      let line = try AgoraRtmClientKit(config, delegate: listener)
      if voiceFirst { AgoraRtcEngineKit.destroy() }
      // It answers "already released" the first time too.
      _ = line.destroy()
      if !voiceFirst { AgoraRtcEngineKit.destroy() }
    }
  }
}

/// The line of a shared canvas, without Agora.
@MainActor
final class PhoneCanvasLineTests: XCTestCase {
  private final class Wire: CanvasWire {
    var heard: (UInt32, Data) -> Void = { _, _ in }, isIn: () -> Void = {}, failed: () -> Void = {}, refused: (Bool) -> Void = { _ in }
    private(set) var place: RemoteRoomLive?
    private(set) var did: [String] = []
    func join(_ place: RemoteRoomLive) { self.place = place; did.append("join") }
    func renew(_ token: String) { did.append("renew \(token)") }
    func send(_ message: Data) { did.append("send \(String(decoding: message, as: UTF8.self))") }
    func leave() { did.append("leave") }
  }
  private final class Flutter: NSObject, FlutterBinaryMessenger {
    private(set) var told: [FlutterMethodCall] = []
    private var handler: FlutterBinaryMessageHandler?
    func send(onChannel channel: String, message: Data?) { send(onChannel: channel, message: message, binaryReply: nil) }
    func send(onChannel channel: String, message: Data?, binaryReply callback: FlutterBinaryReply? = nil) {
      told.append(FlutterStandardMethodCodec.sharedInstance().decodeMethodCall(message!))
    }
    func setMessageHandlerOnChannel(_ channel: String, binaryMessageHandler handler: FlutterBinaryMessageHandler? = nil) -> FlutterBinaryMessengerConnection {
      self.handler = handler
      return 0
    }
    func cleanUpConnection(_ connection: FlutterBinaryMessengerConnection) {}
    func call(_ method: String, _ arguments: [String: Any]) {
      handler?(FlutterStandardMethodCodec.sharedInstance().encode(FlutterMethodCall(methodName: method, arguments: arguments))) { _ in }
    }
  }

  func testItCarriesWhatFlutterSaysAndBack() throws {
    let flutter = Flutter()
    var wires: [Wire] = []
    let line = PhoneCanvasLine(flutter) { wires.append(Wire()); return wires.last! }
    let place: [String: Any] = ["appId": "app", "uid": 1301, "channel": "c1", "key": "k", "token": "t"]
    flutter.call("join", place.merging(["id": 4]) { $1 })
    XCTAssertEqual(wires[0].place, .init(appID: "app", uid: 1301, channel: "c1", key: "k", token: "t", keeper: nil, owners: []))
    flutter.call("renew", ["id": 4, "token": "t2"])
    flutter.call("send", ["id": 4, "message": FlutterStandardTypedData(bytes: Data("hi".utf8))])
    flutter.call("send", ["id": 3, "message": FlutterStandardTypedData(bytes: Data("old".utf8))])
    // In another channel it stays the same line.
    flutter.call("join", place.merging(["id": 4, "channel": "c2"]) { $1 })
    XCTAssertEqual(wires.count, 1)
    XCTAssertEqual(wires[0].did, ["join", "renew t2", "send hi", "join"])
    wires[0].isIn()
    wires[0].heard(1201, Data("yes".utf8))
    wires[0].failed()
    wires[0].refused(true)
    XCTAssertEqual(flutter.told.map(\.method), ["isIn", "heard", "failed", "refused"])
    let told = flutter.told.compactMap { $0.arguments as? [String: Any] }
    XCTAssertEqual(told.map { $0["id"] as? Int }, [4, 4, 4, 4])
    XCTAssertEqual(told[1]["uid"] as? Int, 1201)
    XCTAssertEqual((told[1]["message"] as? FlutterStandardTypedData)?.data, Data("yes".utf8))
    XCTAssertEqual(told[3]["refused"] as? Bool, true)
    // A new one takes the place of one that wasn't left.
    flutter.call("join", place.merging(["id": 5]) { $1 })
    XCTAssertEqual(wires[0].did.last, "leave")
    flutter.call("leave", ["id": 5])
    XCTAssertEqual(wires[1].did, ["join", "leave"])
    withExtendedLifetime(line) {}
  }

  func testTheContractsEncryption() throws {
    let key = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=", sealed = "e1.AQIDBAUGBwgJCgsMfsg1pc6u0vU1zABlbWrpXtLhWs6Gi9/nvI0exbE="
    let sync = Data(#"{"op":"sync"}"#.utf8)
    XCTAssertEqual(SignalingWire.seal(sync, with: key, nonce: try .init(data: Data(1...12))), sealed)
    XCTAssertEqual(SignalingWire.open(sealed, with: key), sync)
    XCTAssertEqual(SignalingWire.seal(sync, with: key).flatMap { SignalingWire.open($0, with: key) }, sync)
    XCTAssertNil(SignalingWire.open(sealed.replacingOccurrences(of: "fsg1", with: "fsg2"), with: key))
  }
}
