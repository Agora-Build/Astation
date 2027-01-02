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
  /// The Portal still has to hear that the last one is over.
  private var telling: Task<Void, Never>?
  private var screen: PhoneTalkScreen?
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

  func start(_ id: Int, about chat: Chat, agents: [[String: Any]], voice: RemoteTalkVoice, pictures: PhoneTalkPictures,
             link: RemoteTalkLink, rooms: RemoteTalk.Rooms? = nil, language: String) {
    end()
    (self.id, current, chats) = (id, chat, [chat])
    tellAgents(agents)
    let talk = RemoteTalk(chat: chat.chat, canvas: chat.canvas, chats: self, voice: voice, link: link, rooms: rooms)
    self.talk = talk
    watch = talk.objectWillChange.sink { [weak self] in self?.show() }
    screen = PhoneTalkScreen(pictures) { [weak self] in self?.show() }
    talk.start(language: language)
  }

  func end(_ why: String = "") {
    guard let talk, !talk.isOver else { return }
    talk.end(why)
    // Flutter hears of the end before a next start.
    showNow()
  }

  /// Before a sign-out: ends it while others can still be told.
  func finish(within limit: Duration) async {
    end()
    showNow()
    await telling?.wait(atMost: limit)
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

  func addPeople() { talk?.addPeople() }
  func takeOut(_ person: Int) { if let talk, let guest = talk.guests.first(where: { $0.id == person }) { talk.takeOut(guest) } }
  /// Nil is the owner.
  func letHear(_ person: Int?) { talk?.letHear(person.flatMap { UInt32(exactly: $0) }) }
  func notNow(_ person: Int) { if let guest = UInt32(exactly: person) { talk?.notNow(guest) } }
  func turnLinkOff() { talk?.turnLinkOff() }
  func bringVoiceAIBack() { talk?.bringVoiceAIBack() }
  func drawTogether() { talk?.drawTogether() }
  func drawAlone() { talk?.drawAlone() }
  func shareScreen() { if talk?.isInRoom == true { screen?.share() } }
  func stopScreen() { screen?.stop() }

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
    if talk.isOver { screen?.stop() }
    var shown: [String: Any] = ["id": id, "target": current?.target ?? [:], "sharing": screen?.isShared == true]
    shown["screenTrouble"] = screen?.trouble
    sink?(talk.presentation.merging(shown) { $1 })
    if talk.isOver {
      (self.talk, screen, watch) = (nil, nil, nil)
      telling = Task { await talk.finish() }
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

/// The voice of a discussion or a session on this phone: Agora's engine with the phone's own microphone. It is there only
/// meanwhile, so that voice input and Read aloud find the sound as they left it.
@MainActor
final class PhoneTalkVoice: NSObject, RemoteSessionVoice, PhoneTalkPictures, PhoneScreens {
  var received: (UInt32, Data) -> Void = { _, _ in }
  var failed: (String) -> Void = { _ in }
  var passed: (UInt32, Bool) -> Void = { _, _ in }
  var spoke: (Set<UInt32>) -> Void = { _ in }
  var ownSpoke: (Bool) -> Void = { _ in }
  var showed: (UInt32, Bool) -> Void = { _, _ in }
  /// A discussion ends without the microphone.
  var lostMicrophone: ((String) -> Void)?
  var hearsVoiceAI = true
  var began: () -> Void = {}
  var ended: () -> Void = {}
  private var engine: AgoraRtcEngineKit?
  private var options = AgoraRtcChannelMediaOptions()
  private var joined = false
  private var muted = false
  /// In a session that began muted, or lost it, the microphone isn't even asked for.
  private var deaf = false
  private var interrupted = false
  private var sharing = false
  private var isOver = false
  /// Whose screens are wanted, each with a view of its own. Nil in a discussion of the owner's, who shares the only one.
  private var screens: [UInt32: UIView]?

  func join(_ started: RemoteTalkReply.Started) {
    guard engine == nil, !isOver else { return }
    setUp()
    go(to: started, hearing: nil)
  }

  private func setUp() {
    // Voice input leaves the phone's sound running, at a rate only it needs.
    let session = AVAudioSession.sharedInstance()
    try? session.setActive(false, options: .notifyOthersOnDeactivation)
    try? session.setPreferredSampleRate(48_000)
    NotificationCenter.default.addObserver(self, selector: #selector(stopIfSilenced), name: UIApplication.didEnterBackgroundNotification, object: nil)
  }

  /// With a fresh engine: a room is on another Agora project.
  func move(to place: RemoteTalkReply.Started, hearing uids: Set<UInt32>) {
    guard !isOver else { return }
    if let engine {
      // iOS's yes was for this engine.
      lose()
      engine.leaveChannel(nil)
      AgoraRtcEngineKit.destroy()
    } else { setUp() }
    go(to: place, hearing: uids)
  }

  /// Without `uids` it hears everybody in the channel.
  private func go(to place: RemoteTalkReply.Started, hearing uids: Set<UInt32>?) {
    (joined, interrupted) = (false, false)
    let config = AgoraRtcEngineConfig(), log = AgoraLogConfig()
    options = AgoraRtcChannelMediaOptions()
    config.appId = place.appID
    config.channelProfile = .liveBroadcasting
    config.audioScenario = hearsVoiceAI ? .aiClient : .default
    config.areaCode = .global
    // Else the SDK writes a file about each channel.
    log.level = .none
    config.logConfig = log
    options.clientRoleType = .broadcaster
    options.publishMicrophoneTrack = true
    options.autoSubscribeAudio = uids == nil
    options.publishCameraTrack = false
    options.autoSubscribeVideo = false
    let engine = AgoraRtcEngineKit.sharedEngine(with: config, delegate: self)
    self.engine = engine
    engine.enableAudio()
    mute()
    if let uids {
      hear(uids)
      engine.enableAudioVolumeIndication(300, smooth: 3, reportVad: false)
    }
    if let screens {
      deaf = muted
      if deaf { engine.enableLocalAudio(false) }
      engine.enableVideo()
      see(Set(screens.keys))
    }
    // Headphones that are connected come first.
    engine.setDefaultAudioRouteToSpeakerphone(true)
    if engine.joinChannel(byToken: place.token, channelId: place.channel, uid: UInt(place.uid), mediaOptions: options) != 0 {
      failed(RemoteTalk.problem("agora_refused"))
    }
  }

  func hear(_ uids: Set<UInt32>) { engine?.setSubscribeAudioAllowlist(uids.map { NSNumber(value: $0) }) }
  func renew(_ token: String) { engine?.renewToken(token) }

  func watch(_ uids: Set<UInt32>) {
    guard uids != screens.map({ Set($0.keys) }) else { return }
    let old = screens ?? [:]
    screens = Dictionary(uniqueKeysWithValues: uids.map { ($0, old[$0] ?? UIView()) })
    see(uids)
    for uid in uids.subtracting(old.keys) { show(uid) }
  }

  private func see(_ uids: Set<UInt32>) { engine?.setSubscribeVideoAllowlist(uids.map { NSNumber(value: $0) }) }

  /// Before the picture comes, as Agora forgets the view of somebody who left.
  private func show(_ uid: UInt32) {
    guard let engine, let view = screens?[uid] else { return }
    let canvas = AgoraRtcVideoCanvas()
    (canvas.uid, canvas.view, canvas.renderMode, canvas.mirrorMode) = (UInt(uid), view, .fit, .disabled)
    engine.setupRemoteVideo(canvas)
  }

  func picture(of uid: UInt32) -> UIView? { screens?[uid] }

  func setMuted(_ muted: Bool) {
    self.muted = muted
    if !muted, deaf {
      deaf = false
      engine?.enableLocalAudio(true)
    }
    mute()
  }

  /// A channel's options say that the microphone is published, whatever Agora's mute says. So its sound goes away too.
  private func mute() {
    engine?.muteRecordingSignal(muted)
    engine?.muteLocalAudioStream(muted)
  }

  func share() throws {
    // One that iOS's question got no yes for still waits.
    stopSharing()
    guard let engine else { throw CocoaError(.featureUnsupported) }
    let parameters = AgoraScreenCaptureParameters2(), screen = UIScreen.main.nativeBounds.size
    // At most Full HD's pixels, in the screen's shape. Without the phone's sound.
    let scale = min(1, sqrt(1920 * 1080 / (screen.width * screen.height)))
    parameters.captureVideo = true
    parameters.captureAudio = false
    parameters.videoParams.dimensions = CGSize(width: (screen.width * scale / 2).rounded(.down) * 2, height: (screen.height * scale / 2).rounded(.down) * 2)
    guard engine.enableVideo() == 0, engine.startScreenCapture(parameters) == 0 else { throw CocoaError(.featureUnsupported) }
    try PhoneTalkScreen.ask()
  }

  func stopSharing() {
    sharing = false
    publishScreen(false)
    engine?.stopScreenCapture()
  }

  private func publishScreen(_ on: Bool) {
    options.publishScreenCaptureVideo = on
    engine?.updateChannel(with: options)
    mute()
  }

  /// The picture ended by itself.
  private func lose() {
    guard sharing else { return }
    stopSharing()
    ended()
  }

  fileprivate func screen(_ state: AgoraVideoLocalState) {
    switch state {
    case .capturing where !sharing:
      sharing = true
      publishScreen(true)
      began()
    case .stopped, .failed: lose()
    default: break
    }
  }

  func leave() {
    isOver = true
    guard let engine else { return }
    if sharing { stopSharing() }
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
    if state == .failed, !interrupted { loseMicrophone() }
    else if UIApplication.shared.applicationState == .background { stopIfSilenced() }
  }

  /// In front the engine listens again after a call. iOS doesn't let it from behind another app.
  @objc private func stopIfSilenced() { if interrupted { loseMicrophone() } }

  private func loseMicrophone() {
    guard let lostMicrophone else { return stop("This phone couldn’t listen, so the discussion ended.") }
    Task {
      guard let engine, !muted else { return }
      (muted, deaf, interrupted) = (true, true, false)
      mute()
      engine.enableLocalAudio(false)
      lostMicrophone("This phone couldn’t listen, so you’re muted now.")
    }
  }
}

// The SDK calls these on the main thread. One that was on its way as the engine went is of no use any more.
extension PhoneTalkVoice: AgoraRtcEngineDelegate {
  private nonisolated func heard(_ sender: AgoraRtcEngineKit, _ what: @MainActor () -> Void) {
    let sender = ObjectIdentifier(sender)
    MainActor.assumeIsolated { if engine.map(ObjectIdentifier.init) == sender { what() } }
  }

  nonisolated func rtcEngine(_ engine: AgoraRtcEngineKit, didJoinChannel channel: String, withUid uid: UInt, elapsed: Int) {
    heard(engine) { joined = true }
  }

  nonisolated func rtcEngine(_ engine: AgoraRtcEngineKit, didJoinedOfUid uid: UInt, elapsed: Int) {
    heard(engine) {
      show(UInt32(uid))
      passed(UInt32(uid), true)
    }
  }

  nonisolated func rtcEngine(_ engine: AgoraRtcEngineKit, didOfflineOfUid uid: UInt, reason: AgoraUserOfflineReason) {
    heard(engine) { passed(UInt32(uid), false) }
  }

  /// The owner's own voice comes in a call of its own, as uid 0.
  nonisolated func rtcEngine(_ engine: AgoraRtcEngineKit, reportAudioVolumeIndicationOfSpeakers speakers: [AgoraRtcAudioVolumeInfo], totalVolume: Int) {
    let loud = Set(speakers.filter { $0.volume > 30 }.map { UInt32($0.uid) }), isOwn = speakers.count == 1 && speakers[0].uid == 0
    heard(engine) { if isOwn { ownSpoke(!loud.isEmpty) } else { spoke(loud.subtracting([0])) } }
  }

  nonisolated func rtcEngine(_ engine: AgoraRtcEngineKit, remoteVideoStateChangedOfUid uid: UInt, state: AgoraVideoRemoteState,
                             reason: AgoraVideoRemoteReason, elapsed: Int) {
    if [.decoding, .stopped, .failed].contains(state) { heard(engine) { showed(UInt32(uid), state == .decoding) } }
  }

  nonisolated func rtcEngine(_ engine: AgoraRtcEngineKit, receiveStreamMessageFromUid uid: UInt, streamId: Int, data: Data) {
    heard(engine) { received(UInt32(uid), data) }
  }

  nonisolated func rtcEngine(_ engine: AgoraRtcEngineKit, didOccurError errorCode: AgoraErrorCode) {
    heard(engine) { if !joined { stop(RemoteTalk.problem("agora_refused")) } }
  }

  nonisolated func rtcEngine(_ engine: AgoraRtcEngineKit, localAudioStateChanged state: AgoraAudioLocalState, reason: AgoraAudioLocalReason) {
    heard(engine) { listening(state, reason) }
  }

  nonisolated func rtcEngine(_ engine: AgoraRtcEngineKit, localVideoStateChangedOf state: AgoraVideoLocalState,
                             reason: AgoraLocalVideoStreamReason, sourceType: AgoraVideoSourceType) {
    if sourceType == .screen { heard(engine) { screen(state) } }
  }
}

extension Task<Void, Never> {
  /// Goes on without it after that long.
  func wait(atMost limit: Duration) async {
    let (done, end) = AsyncStream<Void>.makeStream()
    Task { await value; end.finish() }
    Task { try? await Task<Never, Never>.sleep(for: limit); end.finish() }
    for await _ in done {}
  }
}
