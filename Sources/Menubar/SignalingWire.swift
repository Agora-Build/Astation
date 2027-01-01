import AgoraRtmKit
import AstationRemote
import CryptoKit
import Foundation

/// What carries the messages of a session's canvas to everybody in it. One may come late, twice or not at all.
protocol CanvasWire: AnyObject {
    /// A message, and whose uid sent it.
    var heard: (UInt32, Data) -> Void { get set }
    /// It is in, or in again. What was sent meanwhile is missing.
    var isIn: () -> Void { get set }
    /// A message didn't go out.
    var failed: () -> Void { get set }
    /// Agora doesn't let it in, which isn't the network's fault. It tries again by itself, and says so when it is in.
    var refused: (Bool) -> Void { get set }
    func join(_ place: RemoteRoomLive)
    func renew(_ token: String)
    func send(_ message: Data)
    /// What was sent before still goes out.
    func leave()
}

/// The canvas's messages over Agora's Signaling. Everything of it happens on the main thread.
final class SignalingWire: NSObject, CanvasWire, AgoraRtmClientDelegate {
    var heard: (UInt32, Data) -> Void = { _, _ in }
    var isIn: () -> Void = {}
    var failed: () -> Void = {}
    var refused: (Bool) -> Void = { _ in }

    /// So long until it tries again.
    private static let again: TimeInterval = 5
    private var place: RemoteRoomLive?
    private var kit: AgoraRtmClientKit?
    private var wasAway = false

    func join(_ place: RemoteRoomLive) {
        close()
        self.place = place
        let config = AgoraRtmClientConfig(appId: place.appID, userId: String(place.uid)), log = AgoraRtmLogConfig()
        config.callbackQueue = .main
        // Else the SDK writes a file about each channel.
        log.level = .none
        config.logConfig = log
        kit = try? AgoraRtmClientKit(config, delegate: self)
        guard let kit else { return tryAgain() }
        kit.login(place.token) { [weak self] _, error in
            if let self, kit === self.kit { refused(error.map { Self.isRefusal($0.errorCode) } ?? false) }
            self?.after(kit, error) { self?.subscribe() }
        }
    }

    /// Both are what Agora says for a project without Signaling.
    static func isRefusal(_ code: AgoraRtmErrorCode) -> Bool { code == .loginNotAuthorized || code == .loginRejected }

    /// As the Portal's page encrypts, instead of Signaling's own way.
    static func seal(_ message: Data, with key: String, nonce: AES.GCM.Nonce = .init()) -> String? {
        Data(base64Encoded: key).flatMap { try? AES.GCM.seal(message, using: SymmetricKey(data: $0), nonce: nonce).combined }.map { mark + $0.base64EncodedString() }
    }

    static func open(_ text: String, with key: String) -> Data? {
        guard text.hasPrefix(mark), let sealed = Data(base64Encoded: String(text.dropFirst(mark.count))), let key = Data(base64Encoded: key) else { return nil }
        return try? AES.GCM.open(.init(combined: sealed), using: SymmetricKey(data: key))
    }

    private static let mark = "e1."

    private func subscribe() {
        guard let kit, let place else { return }
        let option = AgoraRtmSubscribeOptions()
        option.features = .message
        kit.subscribe(channelName: place.channel, option: option) { [weak self] _, error in self?.after(kit, error) { self?.isIn() } }
    }

    /// Goes on, or begins anew when it was refused.
    private func after(_ kit: AgoraRtmClientKit, _ error: AgoraRtmErrorInfo?, _ next: () -> Void) {
        guard kit === self.kit else { return }
        if error == nil { next() } else { tryAgain() }
    }

    private func tryAgain() {
        let kit = kit
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.again) { [weak self] in
            guard let self, let place, kit === self.kit else { return }
            join(place)
        }
    }

    func renew(_ token: String) {
        place?.token = token
        kit?.renewToken(token, completion: nil)
    }

    func send(_ message: Data) {
        guard let kit, let place, let sealed = Self.seal(message, with: place.key) else { return }
        kit.publish(channelName: place.channel, message: sealed, option: nil) { [weak self] _, error in
            if error != nil, kit === self?.kit { self?.failed() }
        }
    }

    func leave() {
        let last = kit
        (kit, place) = (nil, nil)
        // What was sent just now needs a moment.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { last.map(Self.end) }
    }

    private func close() {
        kit.map(Self.end)
        (kit, wasAway) = (nil, false)
    }

    private static func end(_ kit: AgoraRtmClientKit) { kit.logout { _, _ in _ = kit.destroy() } }

    func rtmKit(_ kit: AgoraRtmClientKit, didReceiveMessageEvent event: AgoraRtmMessageEvent) {
        guard kit === self.kit, let place, event.channelName == place.channel, let uid = UInt32(event.publisher),
              let message = event.message.stringData.flatMap({ Self.open($0, with: place.key) }) else { return }
        heard(uid, message)
    }

    func rtmKit(_ kit: AgoraRtmClientKit, didReceiveLinkStateEvent event: AgoraRtmLinkStateEvent) {
        guard kit === self.kit, let place else { return }
        switch event.currentState {
        case .disconnected, .suspended: wasAway = true
        // It doesn't come back by itself, for one with a token that has ended.
        case .failed: tryAgain()
        case .connected where wasAway:
            wasAway = false
            if event.unrestoredChannels.contains(place.channel) { subscribe() } else { isIn() }
        default: break
        }
    }
}
