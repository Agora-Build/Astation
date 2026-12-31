import AgoraRtcKit
import AstationRemote
import AVFoundation
import Combine
import Flutter

/// The real-time discussion of the open chat. Flutter hears of it on a channel of its own: words come often.
@MainActor
final class PhoneTalk: NSObject, FlutterStreamHandler {
  private var talk: RemoteTalk?
  /// Flutter's name for it, and its chat.
  private var id = 0
  private var target: [String: Any] = [:]
  private var watch: AnyCancellable?
  private var update: Task<Void, Never>?
  private var sink: FlutterEventSink?
  var isRunning: Bool { talk?.isOver == false }
  /// It is over, whatever ended it.
  var ended: () -> Void = {}

  func start(_ id: Int, about target: [String: Any], chat: RemoteTalkChat, canvas: RemoteTalkCanvas, voice: RemoteTalkVoice, link: RemoteTalkLink,
    language: String) {
    end()
    let talk = RemoteTalk(chat: chat, canvas: canvas, voice: voice, link: link)
    (self.talk, self.id, self.target) = (talk, id, target)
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
    sink?(talk.presentation.merging(["id": id, "target": target]) { $1 })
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
  /// The canvas of the discussion's chat, on Flutter's side. `send` is the chat's, for the IDs of the canvas's files.
  init(in flutter: FlutterMethodChannel, send: @escaping (String, [String]) throws -> String) {
    self.init(
      // A discussion begins in the chat, where the canvas isn't open.
      isOpen: { false },
      see: { then in flutter.invokeMethod("see", arguments: nil) { then($0 as? String ?? "") } },
      draw: { flutter.invokeMethod("draw", arguments: $0) },
      finish: { then in
        flutter.invokeMethod("finish", arguments: nil) {
          let counts = $0 as? [Int] ?? [0, 0]
          then(counts[0], counts[1])
        }
      },
      send: { text in
        let files: [String] = try await withCheckedThrowingContinuation { next in
          flutter.invokeMethod("files", arguments: nil) {
            if let files = $0 as? [String] { next.resume(returning: files) }
            else if let why = ($0 as? FlutterError)?.message { next.resume(throwing: PhoneAgentRequestError.refused(why)) }
            else { next.resume(throwing: AgentTalkChat.Refused()) }
          }
        }
        return try send(text, files)
      })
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
