import AstationRemote
import Combine
import Flutter

/// The session this phone is in: the user's own without an agent, or somebody else's. Flutter hears of it on a channel
/// of its own.
@MainActor
final class PhoneSession: NSObject, FlutterStreamHandler {
  private(set) var session: RemoteSession?
  /// The Portal still has to hear that the last one is over.
  private var telling: Task<Void, Never>?
  private var screen: PhoneTalkScreen?
  private var pictures: PhoneScreens?
  /// Flutter's name for it.
  private var id = 0
  private var watch: AnyCancellable?
  private var update: Task<Void, Never>?
  private var sink: FlutterEventSink?

  func start(_ id: Int, _ door: RemoteSession.Door, muted: Bool, portal: RemoteRoomHTTP, voice: RemoteSessionVoice & PhoneTalkPictures & PhoneScreens) {
    session?.stop()
    let session = RemoteSession(portal: portal, voice: voice)
    (self.id, self.session, pictures) = (id, session, voice)
    watch = session.objectWillChange.sink { [weak self] in self?.show() }
    screen = PhoneTalkScreen(voice) { [weak self] in self?.show() }
    session.start(door, muted: muted)
  }

  /// Stops it while others can still be told.
  func finish(within limit: Duration) async {
    session?.stop()
    showNow()
    await telling?.wait(atMost: limit)
  }

  /// Before the account goes. A guest's has nothing to do with it.
  func accountLeaves() async { if session?.isGuest != true { await finish(within: .seconds(3)) } }
  /// It is another one already.
  func accountLeft() { if let session, !session.isGuest { session.stop() } }

  /// What Flutter asks of the one that runs.
  func handle(_ method: String, _ args: [String: Any]) {
    guard let session, args["id"] as? Int == id else { return }
    let person = (args["person"] as? Int).flatMap { id in session.others.first { $0.id == id } }
    switch method {
    case "endSession": session.end()
    case "leaveSession": session.leave()
    case "muteSession": session.setMuted(args["muted"] as? Bool == true)
    case "addSessionPeople": session.addPeople()
    case "turnSessionLinkOff": session.turnLinkOff()
    case "takeOutOfSession": if let person { session.takeOut(person) }
    case "askInSession": session.ask(args["asks"] as? Bool == true)
    case "shareSessionScreen": if session.state == .on, !session.isGuest { screen?.share() }
    case "stopSessionScreen": screen?.stop()
    default: break
    }
  }

  /// Where somebody's screen is shown.
  func picture(of uid: UInt32) -> UIView? { pictures?.picture(of: uid) }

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
    guard let session else { return }
    if session.isOver { screen?.stop() }
    var shown: [String: Any] = ["id": id, "sharing": screen?.isShared == true]
    shown["screenTrouble"] = screen?.trouble
    sink?(session.presentation.merging(shown) { $1 })
    if session.isOver {
      (self.session, screen, pictures, watch) = (nil, nil, nil, nil)
      telling = Task { await session.finish() }
    }
  }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    sink = events
    showNow()
    return nil
  }
  func onCancel(withArguments arguments: Any?) -> FlutterError? { sink = nil; return nil }
}

extension RemoteSession.Door {
  /// As Flutter has it.
  init?(_ fields: [String: Any]) {
    if fields["new"] != nil { self = .new }
    else if let id = fields["open"] as? String { self = .open(id: id) }
    else if let token = fields["link"] as? String, let name = fields["name"] as? String { self = .link(token, name: name) }
    else { return nil }
  }
}

/// The screens of the others, each in a view that Agora draws in.
@MainActor protocol PhoneScreens: AnyObject {
  func picture(of uid: UInt32) -> UIView?
}

/// Puts such a view into Flutter's page.
@MainActor
final class PhoneScreenViews: NSObject, FlutterPlatformViewFactory {
  private final class Screen: NSObject, FlutterPlatformView {
    private let frame = UIView()
    init(_ picture: UIView?) {
      super.init()
      guard let picture else { return }
      picture.frame = frame.bounds
      picture.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      frame.addSubview(picture)
    }
    func view() -> UIView { frame }
  }

  private let picture: (UInt32) -> UIView?
  init(_ picture: @escaping (UInt32) -> UIView?) { self.picture = picture }

  nonisolated func create(withFrame frame: CGRect, viewIdentifier id: Int64, arguments args: Any?) -> FlutterPlatformView {
    let uid = (args as? Int).flatMap(UInt32.init(exactly:))
    return MainActor.assumeIsolated { Screen(uid.flatMap(picture)) }
  }
  nonisolated func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol { FlutterStandardMessageCodec.sharedInstance() }
}
