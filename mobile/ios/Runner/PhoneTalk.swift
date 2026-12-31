import AgoraRtcKit
import AstationRemote
import AVFoundation
import Combine
import Flutter

/// The real-time discussion of one agent's chat. Flutter hears of it on a channel of its own: words come often.
@MainActor
final class PhoneTalk: NSObject, FlutterStreamHandler, RemoteTalkChats {
  /// A chat it is or was about. `target` is Flutter's name for it.
  struct Chat {
    let target: [String: Any]
    let chat: RemoteTalkChat
    let canvas: RemoteTalkCanvas
    var key: String { PhoneTalk.key(target) }
  }

  private var talk: RemoteTalk?
  /// Flutter's name for it.
  private var id = 0
  /// The chat it is about, and all it was about.
  private var current: Chat?
  private var chats: [Chat] = []
  /// The agents Flutter could open.
  private var agents: [(other: RemoteTalkOther, target: [String: Any])] = []
  private var opens = 0
  private var watch: AnyCancellable?
  private var update: Task<Void, Never>?
  private var sink: FlutterEventSink?
  var isRunning: Bool { talk?.isOver == false }
  /// It is over, whatever ended it.
  var ended: () -> Void = {}
  /// Flutter opens an agent's chat, has read it and answers its names. Nil: the owner hasn't allowed it yet.
  var opensChat: (_ target: [String: Any], _ allowed: Bool) async throws -> [String: String]? = { _, _ in nil }
  var makesChat: (_ target: [String: Any], _ about: [String: String]) throws -> Chat = { _, _ in throw AgentTalkChat.Refused() }

  func start(_ id: Int, about chat: Chat, agents: [[String: Any]], voice: RemoteTalkVoice, link: RemoteTalkLink, language: String) {
    end()
    (self.id, current, chats) = (id, chat, [chat])
    tellAgents(agents)
    let talk = RemoteTalk(chat: chat.chat, canvas: chat.canvas, chats: self, voice: voice, link: link)
    self.talk = talk
    watch = talk.objectWillChange.sink { [weak self] in self?.show() }
    talk.start(language: language)
  }

  func end(_ why: String = "") {
    guard let talk, !talk.isOver else { return }
    talk.end(why)
    // Flutter hears of the end before a next start.
    showNow()
  }

  /// It goes on when the app is left, but iOS lets no app begin to listen from behind another one.
  func appLeft() { if talk?.state == .starting { end(RemoteTalk.problem("")) } }

  /// Something of the chat has changed.
  func refresh() { talk?.refresh() }
  func setMuted(_ muted: Bool) { talk?.setMuted(muted) }
  func edit(_ text: String?) { talk?.edit(text) }
  func sendCard() { talk?.sendCard() }
  func dropCard() { talk?.dropCard() }
  func usesCanvas() { talk?.usesCanvas() }
  func leaveOutCanvas() { talk?.leaveOutCanvas() }
  func allowChat(_ allowed: Bool) { talk?.allowChat(allowed) }
  /// Flutter's list of `user` and `voice`.
  func remember(_ rounds: [[String: String]]) {
    talk?.remember(rounds.map { .init(user: $0["user"] ?? "", voice: $0["voice"] ?? "") })
  }
  func switchTo(_ target: [String: Any]) {
    if let agent = agents.first(where: { $0.other.id == Self.key(target) }) { talk?.go(to: agent.other) }
  }

  /// Whether it is or was about this chat.
  func discusses(_ target: [String: Any]) -> Bool { isRunning && chats.contains { $0.key == Self.key(target) } }

  /// Whether the chat it is about now is on this host.
  func isAbout(host: String) -> Bool { isRunning && current?.target["host"] as? String == host }

  /// Flutter's list of `target`, `chat` and `about`.
  func tellAgents(_ rows: [[String: Any]]) {
    agents = rows.compactMap { row in
      guard let target = row["target"] as? [String: Any], let chat = row["chat"] as? String, let about = row["about"] as? String else { return nil }
      return (RemoteTalkOther(id: Self.key(target), chat: chat, about: about), target)
    }
  }

  var others: [RemoteTalkOther] { agents.map(\.other).filter { $0.id != current?.key } }

  func open(_ other: RemoteTalkOther, allowed: Bool) async throws -> (chat: RemoteTalkChat, canvas: RemoteTalkCanvas?)? {
    opens += 1
    let open = opens
    let failure = PhoneAgentRequestError.refused("\(other.chat) couldn’t be opened. Try again.")
    guard let target = agents.first(where: { $0.other.id == other.id })?.target else { throw failure }
    guard let about = try await opensChat(target, allowed) else { return nil }
    guard let chat = chats.first(where: { $0.key == other.id }) ?? (try? makesChat(target, about)) else { throw failure }
    // Another switch may have come after this one.
    if open == opens, isRunning {
      if !chats.contains(where: { $0.key == chat.key }) { chats.append(chat) }
      current = chat
    }
    return (chat.chat, chat.canvas)
  }

  nonisolated private static func key(_ target: [String: Any]) -> String {
    ["host", "session", "processGeneration"].map { target[$0] as? String ?? "" }.joined(separator: "/")
  }

  private func show() {
    guard update == nil else { return }
    update = Task { [weak self] in
      do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
      self?.showNow()
    }
  }

  private func showNow() {
    update?.cancel()
    update = nil
    guard let talk else { return }
    sink?(talk.presentation.merging(["id": id, "target": current?.target ?? [:]]) { $1 })
    if talk.isOver {
      (self.talk, watch) = (nil, nil)
      ended()
    }
  }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    sink = events
    showNow()
    return nil
  }
  func onCancel(withArguments arguments: Any?) -> FlutterError? { sink = nil; return nil }
}

extension RemoteTalkCanvas {
  /// The canvas of the chat `target`, on Flutter's side. `send` is the chat's, for the IDs of the canvas's files.
  init(of target: [String: Any], in flutter: FlutterMethodChannel, send: @escaping (String, [String]) throws -> String) {
    let chat = ["target": target]
    self.init(
      // A discussion begins in the chat, where the canvas isn't open, and an open one closes before the next chat.
      isOpen: { false },
      see: { then in flutter.invokeMethod("see", arguments: chat) { then($0 as? String ?? "") } },
      draw: { flutter.invokeMethod("draw", arguments: ["target": target, "changes": $0]) },
      finish: { then in
        flutter.invokeMethod("finish", arguments: chat) {
          let counts = $0 as? [Int] ?? [0, 0]
          then(counts[0], counts[1])
        }
      },
      send: { text in
        guard let files = try await flutter.asked("files", chat) as? [String] else { throw AgentTalkChat.Refused() }
        return try send(text, files)
      })
  }
}

extension FlutterMethodChannel {
  /// Flutter's answer, or its reason.
  @MainActor func asked(_ method: String, _ arguments: [String: Any]) async throws -> Any? {
    try await withCheckedThrowingContinuation { next in
      invokeMethod(method, arguments: arguments) {
        if let refusal = $0 as? FlutterError { next.resume(throwing: refusal.message.map(PhoneAgentRequestError.refused) ?? AgentTalkChat.Refused()) }
        else { next.resume(returning: $0 is NSNull ? nil : $0) }
      }
    }
  }
}

/// A discussion's voice on this phone: Agora's engine with the phone's own microphone. It is there only meanwhile, so
/// that voice input and Read aloud find the sound as they left it.
@MainActor
final class PhoneTalkVoice: NSObject, RemoteTalkVoice {
  var received: (Data) -> Void = { _ in }
  var failed: (String) -> Void = { _ in }
  private var engine: AgoraRtcEngineKit?
  private var joined = false
  private var interrupted = false

  func join(_ started: RemoteTalkReply.Started) {
    guard engine == nil else { return }
    // Voice input leaves the phone's sound running, at a rate only it needs.
    let session = AVAudioSession.sharedInstance()
    try? session.setActive(false, options: .notifyOthersOnDeactivation)
    try? session.setPreferredSampleRate(48_000)
    let config = AgoraRtcEngineConfig(), log = AgoraLogConfig(), options = AgoraRtcChannelMediaOptions()
    config.appId = started.appID
    config.channelProfile = .liveBroadcasting
    config.audioScenario = .aiClient
    config.areaCode = .global
    // Else the SDK writes a file about each channel.
    log.level = .none
    config.logConfig = log
    options.clientRoleType = .broadcaster
    options.publishMicrophoneTrack = true
    options.autoSubscribeAudio = true
    let engine = AgoraRtcEngineKit.sharedEngine(with: config, delegate: self)
    self.engine = engine
    NotificationCenter.default.addObserver(self, selector: #selector(stopIfSilenced), name: UIApplication.didEnterBackgroundNotification, object: nil)
    engine.enableAudio()
    // Headphones that are connected come first.
    engine.setDefaultAudioRouteToSpeakerphone(true)
    if engine.joinChannel(byToken: started.token, channelId: started.channel, uid: UInt(started.uid), mediaOptions: options) != 0 {
      failed(RemoteTalk.problem("agora_refused"))
    }
  }

  func setMuted(_ muted: Bool) { engine?.muteLocalAudioStream(muted) }

  func leave() {
    guard let engine else { return }
    self.engine = nil
    engine.leaveChannel(nil)
    AgoraRtcEngineKit.destroy()
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }

  /// Not in the SDK's own call: the engine can't go away there.
  private func stop(_ why: String) {
    Task { if engine != nil { failed(why) } }
  }

  fileprivate func listening(_ state: AgoraAudioLocalState, _ reason: AgoraAudioLocalReason) {
    interrupted = state == .failed && reason == .interrupted
    if state == .failed, !interrupted { stop(Self.deaf) }
    else if UIApplication.shared.applicationState == .background { stopIfSilenced() }
  }

  /// In front the engine listens again after a call. iOS doesn't let it from behind another app.
  @objc private func stopIfSilenced() { if interrupted { stop(Self.deaf) } }

  private static let deaf = "This phone couldn’t listen, so the discussion ended."
}

// The SDK calls these on the main thread.
extension PhoneTalkVoice: AgoraRtcEngineDelegate {
  nonisolated func rtcEngine(_ engine: AgoraRtcEngineKit, didJoinChannel channel: String, withUid uid: UInt, elapsed: Int) {
    MainActor.assumeIsolated { joined = true }
  }

  nonisolated func rtcEngine(_ engine: AgoraRtcEngineKit, receiveStreamMessageFromUid uid: UInt, streamId: Int, data: Data) {
    MainActor.assumeIsolated { received(data) }
  }

  nonisolated func rtcEngine(_ engine: AgoraRtcEngineKit, didOccurError errorCode: AgoraErrorCode) {
    MainActor.assumeIsolated { if !joined { stop(RemoteTalk.problem("agora_refused")) } }
  }

  nonisolated func rtcEngine(_ engine: AgoraRtcEngineKit, localAudioStateChanged state: AgoraAudioLocalState, reason: AgoraAudioLocalReason) {
    MainActor.assumeIsolated { listening(state, reason) }
  }
}
