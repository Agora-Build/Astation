import AppKit
import AstationRemote
import AVFoundation

/// Of a session: the screens of the others, and what they see of this Mac.
@MainActor protocol SessionPictures: TalkPictures {
    var own: CALayer { get }
    func picture(of uid: UInt32) -> NSView?
}

/// The voice of a real-time discussion or a session on this Mac. The app has one RTC engine at a time, so the voice
/// channel's makes room for it and is set up again afterwards.
@MainActor
final class TalkVoice: RemoteSessionVoice, SessionPictures {
    var received: (UInt32, Data) -> Void = { _, _ in }
    var failed: (String) -> Void = { _ in }
    var passed: (UInt32, Bool) -> Void = { _, _ in }
    var joined: () -> Void = {}
    var spoke: (Set<UInt32>) -> Void = { _ in }
    var ownSpoke: (Bool) -> Void = { _ in }
    var showed: (UInt32, Bool) -> Void = { _, _ in }
    /// A discussion ends without the microphone.
    var lostMicrophone: ((String) -> Void)?
    var hearsVoiceAI = true
    var own: CALayer { mirror }

    private let mirror = AVSampleBufferDisplayLayer()
    private let channel: RTCManager
    private let make: () -> RTCManager
    /// "The discussion ended."
    private let name: String
    private var engine: RTCManager?
    private var before: (appID: String, geoFence: RTCGeoFence)?
    private var isMuted = false, isOver = false
    /// Whose screens are wanted, each with a view of its own. Nil in a discussion of the owner's, who shares the only one.
    private var screens: [UInt32: NSView]?

    init(channel: RTCManager, name: String = "discussion", make: @escaping () -> RTCManager = { RTCManager() }) {
        (self.channel, self.name, self.make) = (channel, name, make)
    }

    /// Why a discussion can't have the engine now.
    static func refusal(_ channel: RTCManager) -> String? {
        channel.isInChannel || channel.isScreenSharing || channel.isScreenShareStarting ? "Leave the voice channel first." : nil
    }

    func join(_ started: RemoteTalkReply.Started) {
        guard engine == nil, !isOver else { return }
        setUp()
        go(to: started, hearing: nil)
    }

    private func setUp() {
        before = channel.appId.map { ($0, channel.geoFence) }
        channel.shutDown()
        channel.willInitialize = { [weak self] in
            self?.before = nil
            if let self { failed("You joined a voice channel, so the \(name) ended.") }
        }
        let own = make()
        engine = own
        if isMuted { own.muteMic(true) }
        own.microphoneDeviceUID = channel.microphoneDeviceUID
        own.onStreamMessage = { [weak self] in self?.received($0, $1) }
        own.onJoinSuccess = { [weak self] _, _ in self?.joined() }
        own.onUserJoined = { [weak self] in
            self?.show($0)
            self?.passed($0, true)
        }
        own.onUserLeft = { [weak self] in self?.passed($0, false) }
        own.onError = { [weak self, weak own] code, _ in
            // The microphone's errors have no code of Agora's.
            if code == -1 {
                let why = "Astation can’t use the microphone. Check it in System Settings > Privacy & Security > Microphone."
                if let lost = self?.lostMicrophone { lost(why) } else { self?.failed(why) }
            } else if own?.isInChannel == false { self?.failed(RemoteTalk.problem("agora_refused")) }
        }
        own.onSpeaking = { [weak self] in self?.spoke($0) }
        own.onOwnSpeaking = { [weak self] in self?.ownSpoke($0) }
        own.onUserPicture = { [weak self] in self?.showed($0, $1) }
    }

    /// With a fresh engine: a room is on another Agora project, and an engine that still leaves a channel joins no other.
    func move(to place: RemoteTalkReply.Started, hearing uids: Set<UInt32>) {
        guard !isOver else { return }
        if let engine { engine.leaveChannel() } else { setUp() }
        go(to: place, hearing: uids)
    }

    private func go(to place: RemoteTalkReply.Started, hearing uids: Set<UInt32>?) {
        guard let engine else { return }
        do {
            try engine.initialize(appId: place.appID, aiVoice: hearsVoiceAI)
            if let uids {
                engine.hearOnly(uids)
                engine.reportSpeaking()
            }
            if let screens {
                engine.onScreenPicture = { [mirror] in mirror.show($0) }
                engine.seeOnly(Set(screens.keys))
            }
            engine.joinChannel(token: place.token, channel: place.channel, uid: place.uid)
        } catch {
            failed(RemoteTalk.problem("agora_refused"))
        }
    }

    func hear(_ uids: Set<UInt32>) { engine?.hearOnly(uids) }
    func renew(_ token: String) { engine?.renewToken(token) }

    func watch(_ uids: Set<UInt32>) {
        guard uids != screens.map({ Set($0.keys) }) else { return }
        let old = screens ?? [:]
        screens = Dictionary(uniqueKeysWithValues: uids.map { ($0, old[$0] ?? NSView()) })
        engine?.seeOnly(uids)
        for uid in uids.subtracting(old.keys) { show(uid) }
    }

    /// Before the picture comes, as Agora forgets the view of somebody who left.
    private func show(_ uid: UInt32) { if let view = screens?[uid] { engine?.show(uid, in: view) } }
    func picture(of uid: UInt32) -> NSView? { screens?[uid] }

    func setMuted(_ muted: Bool) {
        isMuted = muted
        engine?.muteMic(muted)
    }

    func share(_ place: TalkScreen.Place, stopped: @escaping () -> Void) async throws { try await engine?.shareScreen(place, stopped: stopped) }
    func stopSharing() {
        engine?.stopScreenShare()
        mirror.sampleBufferRenderer.flush(removingDisplayedImage: true)
    }

    func leave() {
        isOver = true
        guard let engine else { return }
        self.engine = nil
        channel.willInitialize = nil
        engine.microphonePublisher.stop()
        engine.leaveChannel()
        engine.shutDown()
        if let before { try? channel.initialize(appId: before.appID, geoFence: before.geoFence) }
    }
}

extension AVSampleBufferDisplayLayer {
    /// At once, whatever time it is from.
    func show(_ picture: CMSampleBuffer) {
        var copy: CMSampleBuffer?
        guard CMSampleBufferCreateCopy(allocator: nil, sampleBuffer: picture, sampleBufferOut: &copy) == noErr, let copy,
              let marks = CMSampleBufferGetSampleAttachmentsArray(copy, createIfNecessary: true), CFArrayGetCount(marks) > 0 else { return }
        let mark = unsafeBitCast(CFArrayGetValueAtIndex(marks, 0), to: CFMutableDictionary.self)
        CFDictionarySetValue(mark, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(), Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        sampleBufferRenderer.enqueue(copy)
    }
}
