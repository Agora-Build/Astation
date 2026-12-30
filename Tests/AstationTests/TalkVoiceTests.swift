import AstationRemote
import XCTest
@testable import Menubar

/// No engine of Agora's and no microphone.
final class MadeUpRTC: RTCManager {
    private(set) var did: [String] = []
    private var app: String?
    private var fence = RTCGeoFence.noFence
    var inChannel = false
    var isBroken = false

    init(allowed: Bool = true) {
        super.init(microphonePublisher: RTCMicrophonePublisher(captureFactory: { _ in throw AudioCaptureError.message("No microphone in tests") },
            permission: { allowed }), defaults: UserDefaults(suiteName: "talk-voice-tests")!)
    }

    override var appId: String? { app }
    override var geoFence: RTCGeoFence { fence }
    override var isInChannel: Bool { inChannel }
    override func initialize(appId: String, geoFence: RTCGeoFence = .noFence, aiVoice: Bool = false) throws {
        willInitialize?()
        shutDown()
        did.append("up \(appId)" + (aiVoice ? " for an AI" : ""))
        if isBroken { throw RTCError.engineCreationFailed }
        (app, fence) = (appId, geoFence)
    }
    override func shutDown() {
        if app != nil { did.append("down") }
        (app, inChannel) = (nil, false)
    }
    override func joinChannel(token: String, channel: String, uid: UInt32, joinOptions: RTCJoinOptions) { did.append("join \(channel) \(uid) \(token)") }
    override func leaveChannel() { did.append("leave") }
    override func muteMic(_ mute: Bool) { did.append(mute ? "mute" : "unmute") }
}

@MainActor
final class TalkVoiceTests: XCTestCase {
    private let started = RemoteTalkReply.Started(talk: "talk-1", appID: "talk-app", channel: "talk-1", uid: 1, token: "007x")
    private var channel: MadeUpRTC!, own: MadeUpRTC!, voice: TalkVoice!, failures: [String] = []

    override func setUp() async throws {
        (channel, own, failures) = (MadeUpRTC(), MadeUpRTC(), [])
        voice = TalkVoice(channel: channel, make: { [unowned self] in own })
        voice.failed = { [weak self] in self?.failures.append($0) }
    }

    func testTheEngineIsGivenBackAsItWas() throws {
        try channel.initialize(appId: "channel-app", geoFence: .europe)
        voice.join(started)
        XCTAssertEqual(channel.did, ["up channel-app", "down"], "one engine at a time")
        XCTAssertEqual(own.did, ["up talk-app for an AI", "join talk-1 1 007x"])
        voice.setMuted(true)
        voice.setMuted(false)
        voice.leave()
        XCTAssertEqual(own.did.suffix(4), ["mute", "unmute", "leave", "down"])
        XCTAssertEqual(channel.did.last, "up channel-app")
        XCTAssertEqual(channel.geoFence, .europe)
        XCTAssertNil(channel.willInitialize)
        voice.leave()
        XCTAssertEqual(channel.did.count, 3, "given back once")
        XCTAssertEqual(failures, [])
    }

    func testAnEngineThatWasNeverUpStaysDown() {
        voice.join(started)
        voice.leave()
        XCTAssertEqual(channel.did, [])
    }

    func testAVoiceChannelTakesTheEngineBack() throws {
        voice.failed = { [weak self] in self?.failures.append($0); self?.voice.leave() }
        try channel.initialize(appId: "channel-app")
        voice.join(started)
        try channel.initialize(appId: "other-app")
        XCTAssertEqual(failures, ["You joined a voice channel, so the discussion ended."])
        XCTAssertEqual(own.did.suffix(2), ["leave", "down"])
        XCTAssertEqual(channel.did, ["up channel-app", "down", "up other-app"])
    }

    func testNotWhileInAVoiceChannel() {
        XCTAssertNil(TalkVoice.refusal(channel))
        channel.inChannel = true
        XCTAssertEqual(TalkVoice.refusal(channel), "Leave the voice channel first.")
    }

    func testWordsAndFailures() {
        var words: [Data] = []
        voice.received = { words.append($0) }
        voice.join(started)
        own.onStreamMessage?(2, Data("words".utf8))
        XCTAssertEqual(words, [Data("words".utf8)])
        own.inChannel = true
        own.onError?(1, "A warning of Agora's")
        XCTAssertEqual(failures, [])
        own.inChannel = false
        own.onError?(110, "Token")
        XCTAssertEqual(failures, ["Agora’s live voice didn’t start. Try again."])
    }

    func testNoMicrophone() async throws {
        own = MadeUpRTC(allowed: false)
        voice.join(started)
        own.microphonePublisher.start(deviceUID: nil)
        for _ in 0..<200 where failures.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(failures, ["Astation can’t use the microphone. Check it in System Settings > Privacy & Security > Microphone."])
    }

    func testNoEngine() {
        own.isBroken = true
        voice.join(started)
        XCTAssertEqual(failures, ["Agora’s live voice didn’t start. Try again."])
    }
}
