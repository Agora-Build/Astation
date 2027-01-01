import AstationRemote
import Flutter

/// Takes the messages of a shared canvas to Agora's Signaling and back. Flutter has the canvas.
@MainActor
final class PhoneCanvasLine {
  private let flutter: FlutterMethodChannel
  private let makeWire: () -> CanvasWire
  private var wire: CanvasWire?
  /// Flutter's number for it. What an old one still hears is for nobody.
  private var id = 0

  init(_ messenger: FlutterBinaryMessenger, wire: @escaping () -> CanvasWire = SignalingWire.init) {
    (flutter, makeWire) = (FlutterMethodChannel(name: "build.agora.astation/canvas.v1", binaryMessenger: messenger), wire)
    flutter.setMethodCallHandler { [weak self] call, reply in
      let args = call.arguments as? [String: Any] ?? [:]
      if call.method == "join" { self?.join(args) } else if args["id"] as? Int == self?.id { self?.handle(call.method, args) }
      reply(nil)
    }
  }

  private func join(_ args: [String: Any]) {
    guard let id = args["id"] as? Int, let place = RemoteRoomLive(args) else { return }
    if id != self.id {
      wire?.leave()
      (self.id, wire) = (id, makeWire())
      wire?.heard = { [weak self] in self?.tell(id, "heard", ["uid": Int($0), "message": FlutterStandardTypedData(bytes: $1)]) }
      wire?.isIn = { [weak self] in self?.tell(id, "isIn") }
      wire?.failed = { [weak self] in self?.tell(id, "failed") }
      wire?.refused = { [weak self] in self?.tell(id, "refused", ["refused": $0]) }
    }
    wire?.join(place)
  }

  private func handle(_ method: String, _ args: [String: Any]) {
    switch method {
    case "renew": (args["token"] as? String).map { wire?.renew($0) }
    case "send": (args["message"] as? FlutterStandardTypedData).map { wire?.send($0.data) }
    case "leave":
      wire?.leave()
      wire = nil
    default: break
    }
  }

  private func tell(_ id: Int, _ what: String, _ more: [String: Any] = [:]) {
    flutter.invokeMethod(what, arguments: more.merging(["id": id]) { $1 })
  }
}

extension RemoteRoomLive {
  /// As Flutter has it, for a login.
  init?(_ fields: [String: Any]) {
    guard let app = fields["appId"] as? String, let uid = (fields["uid"] as? Int).flatMap(UInt32.init(exactly:)),
          let channel = fields["channel"] as? String, let key = fields["key"] as? String, let token = fields["token"] as? String else { return nil }
    self.init(appID: app, uid: uid, channel: channel, key: key, token: token, keeper: nil, owners: [])
  }
}
