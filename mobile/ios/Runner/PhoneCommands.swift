import AstationRemote
import AtemClient
import Combine
import Flutter

/// Every host's switch and the CMD tab on the screen. Flutter hears of them on a channel of its own: output comes often.
@MainActor
final class PhoneCommands: NSObject, FlutterStreamHandler {
  /// As the pages call them.
  struct Names: Equatable { var host = "", session = "" }

  private struct Shown {
    let host: String, session: String, name: String
    /// Flutter's number for the text it typed last.
    var typed = 0
    /// How much of each run's output Flutter has.
    var outputs: [String: UInt64] = [:]
  }

  private var hosts: [String: (commands: AtemSessionCommands, watch: AnyCancellable)] = [:]
  private var shown: Shown?
  private var names = Names()
  /// What came of the last question that a chat asked. Without `why`, unless it was sent, the owner said no.
  private var answer: (id: String, sent: Bool, why: String?)?
  private var update: Task<Void, Never>?
  /// `update` comes soon, not with the next second.
  private var isSoon = false
  private var sink: FlutterEventSink?
  private let sign: (SignRequest, AtemSessionCommands.Question, Names) async throws -> Data

  /// `sign` asks the owner afresh each time, and throws `CancellationError` when the answer is no.
  init(sign: @escaping (SignRequest, AtemSessionCommands.Question, Names) async throws -> Data) { self.sign = sign }

  /// A host's commands, kept over its connections.
  func host(_ id: String) -> AtemSessionCommands {
    if let known = hosts[id] { return known.commands }
    let commands = AtemSessionCommands { [weak self] request, asked in
      guard let self else { throw CancellationError() }
      return try await sign(request, asked, names)
    }
    hosts[id] = (commands, commands.objectWillChange.sink { [weak self] in self?.showSoon() })
    return commands
  }

  /// The tab is on the screen, until it is hidden.
  func show(_ host: String, _ session: String, name: String) {
    if let shown { hide(shown.host, shown.session) }
    shown = Shown(host: host, session: session, name: name)
    self.host(host).show(session)
    showNow()
  }

  func hide(_ host: String, _ session: String) {
    guard let shown, shown.host == host, shown.session == session else { return }
    self.shown = nil
    self.host(host).hide(session)
    showSoon()
  }

  func type(_ host: String, _ session: String, _ text: String, number: Int) {
    if shown?.host == host, shown?.session == session { shown?.typed = number }
    self.host(host).type(text, session)
  }

  /// Without a session: whether to turn commands on. Flutter has the question before this returns.
  func ask(_ host: String, _ session: String?) {
    if let session { self.host(host).askToRun(session) } else { self.host(host).askToTurnOn() }
    showNow()
  }

  /// Whether to run a chat's `!` command. Why it can't go, or nil: then Flutter has the question before this returns.
  /// `again`: the message that is tried once more.
  func askInChat(_ text: String, hasFiles: Bool, in chat: AtemSessionCommands.Chat, again: String?) -> String? {
    let commands = host(chat.target.atem_device_id)
    guard commands.question == nil else { return AtemSessionCommands.reason("", nil) }
    var refused: String?
    answer = nil
    commands.askInChat(text, hasFiles: hasFiles, in: chat, again: again) { [weak self] outcome in
      if case .refused(let why) = outcome { refused = why }
      self?.answer?.sent = outcome == .sent
      self?.answer?.why = refused
    }
    answer = commands.question.map { ($0.id.uuidString, false, nil) }
    showNow()
    return refused
  }

  func confirm(_ host: String, question: String, names: Names) async {
    guard let asked = self.host(host).question, asked.id.uuidString == question else { return }
    self.names = names
    await self.host(host).confirm(asked)
  }

  func run(_ host: String, _ session: String, _ id: String) -> AtemSessionCommands.Run? {
    self.host(host).page(session).runs.first { $0.id == id }
  }

  /// The account is signed out, or another one is signed in.
  func forget() {
    (shown, answer) = (nil, nil)
    let gone = hosts.values
    hosts = [:]
    for host in gone { host.commands.forget() }
    showNow()
  }

  private func showSoon() {
    guard !isSoon else { return }
    isSoon = true
    show(after: .milliseconds(50))
  }

  private func show(after time: Duration) {
    update?.cancel()
    update = Task { [weak self] in
      do { try await Task.sleep(for: time) } catch { return }
      self?.showNow()
    }
  }

  private func showNow() {
    update?.cancel()
    (update, isSoon) = (nil, false)
    guard let sink else { return }
    sink(presentation())
    // Its time counts on.
    if let shown, host(shown.host).page(shown.session).isRunning { show(after: .seconds(1)) }
  }

  private func presentation() -> [String: Any] {
    var event: [String: Any] = ["hosts": hosts.mapValues { host in
      let host = host.commands
      return Self.known(["on": host.on, "ready": host.isReady, "manages": host.manages, "changing": host.isChanging, "note": host.switchNote])
    }]
    for (id, host) in hosts {
      guard let asked = host.commands.question else { continue }
      event["question"] = Self.known(["host": id, "id": asked.id.uuidString, "text": asked.run?.text,
        "length": asked.run == nil ? nil : asked.length, "confirming": host.commands.isConfirming])
    }
    if let answer { event["answer"] = Self.known(["id": answer.id, "sent": answer.sent, "why": answer.why]) }
    if let shown {
      let host = host(shown.host), page = host.page(shown.session)
      event["page"] = Self.known(["host": shown.host, "session": shown.session, "draft": page.draft, "typed": shown.typed,
        "sending": page.sent != nil, "canRun": host.canRun(shown.session), "hint": host.hint(shown.session, host: shown.name),
        "runs": page.runs.map(row)])
    }
    return event
  }

  private func row(_ run: AtemSessionCommands.Run) -> [String: Any] {
    var row: [String: Any] = ["id": run.id, "device": run.info.deviceId, "text": run.info.text,
      "state": run.state(at: ProcessInfo.processInfo.systemUptime), "running": run.isRunning, "failed": run.isFailed,
      "stopping": run.isStopping, "read": run.isRead]
    // A long output goes over only when there is more of it.
    let output = run.output
    if output.next != shown?.outputs[run.id] ?? 0 {
      shown?.outputs[run.id] = output.next
      row["output"] = Self.known(["head": output.head, "gap": output.gap, "tail": output.tail])
    }
    return row
  }

  private static func known(_ values: [String: Any?]) -> [String: Any] { values.compactMapValues { $0 } }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    sink = events
    shown?.outputs = [:]
    showNow()
    return nil
  }
  func onCancel(withArguments arguments: Any?) -> FlutterError? { sink = nil; return nil }
}
