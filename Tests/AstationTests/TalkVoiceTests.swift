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
    override func hearOnly(_ uids: Set<UInt32>) { did.append("hear only \(uids.sorted().map(String.init).joined(separator: " "))") }
    override func renewToken(_ token: String) { did.append("renew \(token)") }
    override func shareScreen(_ place: TalkScreen.Place, stopped: @escaping () -> Void) async throws { did.append("share \(place)") }
    override func stopScreenShare() { did.append("share nothing") }
    override func muteMic(_ mute: Bool) { did.append(mute ? "mute" : "unmute") }
    override func reportSpeaking() { did.append("who speaks") }
    override func seeOnly(_ uids: Set<UInt32>) { did.append("see only \(uids.sorted().map(String.init).joined(separator: " "))") }
    override func show(_ uid: UInt32, in view: NSView?) { did.append("show \(uid)") }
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

    func testIntoARoomAndItsNextChannel() throws {
        try channel.initialize(appId: "channel-app")
        voice.join(started)
        voice.setMuted(true)
        voice.move(to: .init(talk: "", appID: "room-app", channel: "r-1", uid: 1201, token: "007a"), hearing: [1203])
        XCTAssertEqual(own.did, ["up talk-app for an AI", "join talk-1 1 007x", "mute", "leave", "down", "up room-app for an AI", "hear only 1203", "who speaks", "join r-1 1201 007a"],
                       "before it joins it is told whom to hear")
        voice.hear([1203, 1301])
        voice.renew("007b")
        voice.move(to: .init(talk: "", appID: "room-app", channel: "r-2", uid: 1201, token: "007c"), hearing: [1203])
        XCTAssertEqual(own.did.suffix(8), ["hear only 1203 1301", "renew 007b", "leave", "down", "up room-app for an AI", "hear only 1203", "who speaks", "join r-2 1201 007c"])
        voice.leave()
        XCTAssertEqual(channel.did, ["up channel-app", "down", "up channel-app"], "given back as before")
        voice.move(to: .init(talk: "", appID: "room-app", channel: "r-3", uid: 1201, token: "007d"), hearing: [])
        XCTAssertEqual(own.did.suffix(2), ["leave", "down"], "it is over")
        XCTAssertNil(own.onScreenPicture, "a discussion shows no picture here")
        XCTAssertEqual(failures, [])
    }

    /// It has no channel of the Station's before, and shows screens.
    func testASession() throws {
        let first = RemoteTalkReply.Started(talk: "", appID: "room-app", channel: "r-1", uid: 1201, token: "007a")
        var lost: [String] = [], speaking: [Set<UInt32>] = [], own: [Bool] = [], shown: [String] = []
        voice = TalkVoice(channel: channel, name: "session", make: { [unowned self] in self.own })
        voice.failed = { [weak self] in self?.failures.append($0) }
        voice.lostMicrophone = { lost.append($0) }
        voice.spoke = { speaking.append($0) }
        voice.ownSpoke = { own.append($0) }
        voice.showed = { shown.append("\($0) \($1)") }
        voice.hearsVoiceAI = false
        voice.setMuted(true)
        voice.watch([1202])
        voice.move(to: first, hearing: [1202, 1301])
        XCTAssertEqual(self.own.did, ["mute", "up room-app", "hear only 1202 1301", "who speaks", "see only 1202", "join r-1 1201 007a"], "muted before it has a microphone")
        XCTAssertNotNil(self.own.onScreenPicture)
        self.own.onUserJoined?(1202)
        self.own.onUserJoined?(1301)
        XCTAssertEqual(self.own.did.last, "show 1202", "a guest’s picture is never shown")
        let view = try XCTUnwrap(voice.picture(of: 1202))
        XCTAssertNil(voice.picture(of: 1301))
        self.own.onUserPicture?(1202, true)
        self.own.onSpeaking?([1301])
        self.own.onOwnSpeaking?(true)
        self.own.onError?(-1, "No microphone")
        XCTAssertEqual(shown, ["1202 true"])
        XCTAssertEqual(speaking, [[1301]])
        XCTAssertEqual(own, [true])
        XCTAssertEqual(lost.count, 1)
        voice.watch([1202])
        voice.move(to: first, hearing: [])
        XCTAssertIdentical(voice.picture(of: 1202), view, "the window keeps it in the next channel")
        try channel.initialize(appId: "other-app")
        XCTAssertEqual(failures, ["You joined a voice channel, so the session ended."])
        voice.leave()
        // One that ended before it was in.
        voice = TalkVoice(channel: channel, name: "session", make: { XCTFail("no engine"); return MadeUpRTC() })
        voice.leave()
        voice.move(to: first, hearing: [])
    }

    func testWhoSpeaks() {
        var meter = SpeakingMeter()
        XCTAssertNil(meter.add([Int16](repeating: 9000, count: 14_000)))
        XCTAssertEqual(meter.add([Int16](repeating: 9000, count: 480)), true)
        XCTAssertNil(meter.add([Int16](repeating: -9000, count: 14_400)), "still")
        XCTAssertEqual(meter.add([Int16](repeating: 60, count: 14_400)), false)
        XCTAssertNil(meter.add([Int16](repeating: 0, count: 14_400)))
    }

    func testWhoPasses() {
        var passed: [String] = []
        voice.passed = { passed.append("\($0) \($1)") }
        voice.join(started)
        own.onUserJoined?(1301)
        own.onUserLeft?(1301)
        XCTAssertEqual(passed, ["1301 true", "1301 false"])
    }

    func testAPictureGoesOverTheVoicesConnection() async throws {
        var joined = 0
        voice.joined = { joined += 1 }
        try await voice.share(.window(7)) {}
        voice.stopSharing()
        XCTAssertEqual(own.did, [], "not without a discussion")
        voice.join(started)
        own.onJoinSuccess?("talk-1", 1)
        XCTAssertEqual(joined, 1)
        try await voice.share(.window(7)) {}
        voice.stopSharing()
        XCTAssertEqual(own.did.suffix(2), ["share window(7)", "share nothing"])
        XCTAssertEqual(channel.did, [], "the voice channel shares nothing")
    }

    func testNotWhileInAVoiceChannel() {
        XCTAssertNil(TalkVoice.refusal(channel))
        channel.inChannel = true
        XCTAssertEqual(TalkVoice.refusal(channel), "Leave the voice channel first.")
    }

    func testWordsAndFailures() {
        var words: [Data] = []
        voice.received = { words.append(Data("\($0) ".utf8) + $1) }
        voice.join(started)
        own.onStreamMessage?(2, Data("words".utf8))
        XCTAssertEqual(words, [Data("2 words".utf8)])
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
