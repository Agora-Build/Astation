import AstationRemote
import Foundation

/// A real-time discussion's voice on this Mac. The app has one RTC engine at a time, so the voice channel's makes room
/// for it and is set up again afterwards.
@MainActor
final class TalkVoice: RemoteTalkVoice {
    var received: (Data) -> Void = { _ in }
    var failed: (String) -> Void = { _ in }

    private let channel: RTCManager
    private let make: () -> RTCManager
    private var own: RTCManager?
    private var before: (appID: String, geoFence: RTCGeoFence)?

    init(channel: RTCManager, make: @escaping () -> RTCManager = { RTCManager() }) { (self.channel, self.make) = (channel, make) }

    /// Why a discussion can't have the engine now.
    static func refusal(_ channel: RTCManager) -> String? {
        channel.isInChannel || channel.isScreenSharing || channel.isScreenShareStarting ? "Leave the voice channel first." : nil
    }

    func join(_ started: RemoteTalkReply.Started) {
        guard own == nil else { return }
        before = channel.appId.map { ($0, channel.geoFence) }
        channel.shutDown()
        channel.willInitialize = { [weak self] in
            self?.before = nil
            self?.failed("You joined a voice channel, so the discussion ended.")
        }
        let own = make()
        self.own = own
        own.microphoneDeviceUID = channel.microphoneDeviceUID
        own.onStreamMessage = { [weak self] _, data in self?.received(data) }
        own.onError = { [weak self, weak own] code, _ in
            // The microphone's errors have no code of Agora's.
            if code == -1 { self?.failed("Astation can’t use the microphone. Check it in System Settings > Privacy & Security > Microphone.") }
            else if own?.isInChannel == false { self?.failed(RemoteTalk.problem("agora_refused")) }
        }
        do {
            try own.initialize(appId: started.appID, aiVoice: true)
            own.joinChannel(token: started.token, channel: started.channel, uid: started.uid)
        } catch {
            failed(RemoteTalk.problem("agora_refused"))
        }
    }

    func setMuted(_ muted: Bool) { own?.muteMic(muted) }

    func leave() {
        guard let own else { return }
        self.own = nil
        channel.willInitialize = nil
        own.microphonePublisher.stop()
        own.leaveChannel()
        own.shutDown()
        if let before { try? channel.initialize(appId: before.appID, geoFence: before.geoFence) }
    }
}
