import Foundation
import XCTest
@testable import AstationRemote

@MainActor
private final class SessionVoice: RemoteSessionVoice {
    var received: (UInt32, Data) -> Void = { _, _ in }
    var failed: (String) -> Void = { _ in }
    var passed: (UInt32, Bool) -> Void = { _, _ in }
    var spoke: (Set<UInt32>) -> Void = { _ in }
    var ownSpoke: (Bool) -> Void = { _ in }
    var showed: (UInt32, Bool) -> Void = { _, _ in }
    var lostMicrophone: ((String) -> Void)?
    var hearsVoiceAI = true
    var did: [String] = []
    private func list(_ uids: Set<UInt32>) -> String { uids.sorted().map(String.init).joined(separator: " ") }
    func join(_ started: RemoteTalkReply.Started) { did.append("join") }
    func setMuted(_ muted: Bool) { did.append(muted ? "mute" : "unmute") }
    func leave() { did.append("leave") }
    func move(to place: RemoteTalkReply.Started, hearing uids: Set<UInt32>) {
        did.append("move \(place.channel) \(place.uid) \(place.token) hearing \(list(uids))" + (hearsVoiceAI ? " with AI" : ""))
    }
    func hear(_ uids: Set<UInt32>) { did.append("hear \(list(uids))") }
    func renew(_ token: String) { did.append("renew \(token)") }
    func watch(_ uids: Set<UInt32>) { did.append("watch \(list(uids))") }
}

/// A session without an agent, with a made-up Portal and voice.
@MainActor
final class RemoteSessionTests: XCTestCase {
    private var portal = MadeUpPortal(), voice = SessionVoice()
    private var session: RemoteSession!
    private var now = Date(timeIntervalSince1970: 1_000_000)

    override func setUp() async throws {
        (portal, voice) = (MadeUpPortal(), SessionVoice())
        session = make()
    }
    override func tearDown() async throws { await session.finish() }

    private func make() -> RemoteSession {
        RemoteSession(portal: try! RemoteRoomHTTP(origin: "https://agora.build", http: portal) { "portal-access" }, voice: voice, now: { [unowned self] in now })
    }

    private func until(_ what: String, line: UInt = #line, _ met: () -> Bool) async throws {
        for _ in 0..<400 where !met() { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(met(), what, line: line)
    }

    private func beat(after seconds: TimeInterval = 20) async throws {
        let before = portal.beats
        now.addTimeInterval(seconds)
        session.tick()
        try await until("a beat") { portal.beats > before }
        try await Task.sleep(for: .milliseconds(20))
    }

    func testANewOne() async throws {
        session.start(.new)
        XCTAssertEqual(session.state, .starting)
        try await until("in") { session.state == .on }
        XCTAssertEqual(portal.asked, ["create", "enter"], "nothing for a voice AI")
        XCTAssertEqual(voice.did, ["watch ", "move r-1 1201 007me-1 hearing ", "watch "])
        XCTAssertEqual(session.live, .init(appID: "room-app", uid: 1201, channel: "c-1", key: "key-1", token: "007c1", keeper: 1201, owners: [1201]), "the canvas is on from the start")
        XCTAssertEqual([session.id, session.link], ["d1", "https://agora.build/stoa/j/1"])

        portal.join(1301, "Tom")
        try await beat()
        XCTAssertEqual(session.others, [.init(id: 1301, name: "Tom", isOwner: false, place: 0)])
        XCTAssertEqual(voice.did.suffix(2), ["hear 1301", "watch "])
        // The owner's phone comes along, and shows its screen.
        portal.come(1202)
        try await beat()
        XCTAssertEqual(session.others.map(\.id), [1202, 1301])
        XCTAssertEqual(session.live?.owners, [1201, 1202])
        XCTAssertEqual(voice.did.suffix(1), ["watch 1202"])
        voice.showed(1202, true)
        XCTAssertEqual(session.screen, 1202)

        voice.spoke([1301, 1203, 9])
        XCTAssertEqual(session.speaking, [1301], "only who is there")
        voice.ownSpoke(true)
        voice.spoke([1202])
        XCTAssertEqual(session.speaking, [1201, 1202])
        session.setMuted(true)
        voice.ownSpoke(true)
        XCTAssertEqual(session.speaking, [1202])
        voice.lostMicrophone?("No microphone.")
        XCTAssertEqual(session.trouble, "No microphone.")
        session.setMuted(false)
        XCTAssertNil(session.trouble)
        voice.lostMicrophone?("No microphone.")
        XCTAssertTrue(session.isMuted, "the session goes on")
        XCTAssertEqual(session.state, .on)

        portal.go(1202)
        try await beat()
        XCTAssertNil(session.screen)
        session.end()
        XCTAssertEqual(session.state, .over(""))
        XCTAssertEqual(voice.did.last, "leave")
        try await until("for everybody") { portal.asked.last == "end" }
        XCTAssertNil(session.live)
    }

    func testTheLink() async throws {
        session.start(.new)
        try await until("in") { session.state == .on }
        session.addPeople()
        session.turnLinkOff()
        try await until("off") { session.link == nil }
        session.addPeople()
        try await until("a new one") { session.link == "https://agora.build/stoa/j/2" }
        portal.join(1301, "Tom")
        try await beat()
        session.takeOut(session.others[0])
        try await until("out") { session.others.isEmpty && session.link == "https://agora.build/stoa/j/3" }
        XCTAssertEqual(portal.asked.suffix(3), ["link", "link", "out 1301"])
        try await beat(after: 0)
        try await until("the next channel") { session.live?.channel == "c-2" }
        XCTAssertTrue(voice.did.contains("move r-2 1201 007me-2 hearing "))

        portal.refuse("link")
        session.turnLinkOff()
        try await until("refused") { session.trouble != nil }
        XCTAssertEqual(session.trouble, "Agora.Build can’t be reached. Try again.")
        XCTAssertNotNil(session.link)
    }

    func testOneThatWasStartedElsewhere() async throws {
        portal.beOpen(with: 1202)
        portal.keep(1202)
        portal.join(1301, "Tom")
        session.start(.open(id: "d1"))
        try await until("in") { session.state == .on }
        XCTAssertEqual(portal.asked, ["enter"])
        XCTAssertEqual(session.others.map(\.name), ["Lee", "Tom"])
        XCTAssertEqual(session.live?.keeper, 1202)
        XCTAssertNil(session.link)
        session.addPeople()
        try await until("a link of its own") { session.link != nil }
        portal.keep(1201)
        try await beat()
        XCTAssertEqual(session.live?.keeper, 1201)
        XCTAssertEqual(session.live?.token, "007c1", "the one from before")
        XCTAssertNil(session.owner, "that is this user")
        // Turned off on the other device.
        portal.hasLink = false
        try await beat()
        XCTAssertNil(session.link)
        // Before the app quits.
        await session.finish()
        XCTAssertEqual(portal.asked.last, "leave", "it goes on, on the other device")
        XCTAssertEqual(session.state, .over(""))

        session = make()
        session.start(.open(id: "d1"))
        try await until("in") { session.state == .on }
        voice.failed("No sound here.")
        XCTAssertEqual(session.state, .over("No sound here."))
        await session.finish()
        XCTAssertEqual(portal.asked.suffix(2), ["enter", "leave"], "only this device")
    }

    func testTheSecretPartOfALink() {
        for text in ["https://agora.build/stoa/j/q8ZtV4mKx7bN2", " https://dev.agora.build/stoa/j/q8ZtV4mKx7bN2?x=1#y \n", "astation://stoa/j/q8ZtV4mKx7bN2", "agora.build/stoa/j/q8ZtV4mKx7bN2/", "q8ZtV4mKx7bN2"] {
            XCTAssertEqual(RemoteSession.Door.token(in: text), "q8ZtV4mKx7bN2", text)
        }
        for text in ["", "https://agora.build/", "https://agora.build/stoa/j/", "https://agora.build/stoa/j/a b c d e f", "astation://stoa/j/\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}", "two words here"] {
            XCTAssertNil(RemoteSession.Door.token(in: text), text)
        }
    }

    private func guest() -> RemoteSession { RemoteSession(portal: try! RemoteRoomHTTP(guestAt: "https://agora.build", http: portal), voice: voice, now: { [unowned self] in now }) }

    private func say(_ who: String, _ turn: Int, _ text: String, from uid: UInt32) {
        let json = try! JSONSerialization.data(withJSONObject: ["object": "\(who).transcription", "turn_id": turn, "text": text, "send_ts": turn])
        voice.received(uid, Data("m\(uid)-\(turn)-\(who)|1|1|\(json.base64EncodedString())".utf8))
    }

    /// Lee's app lets the voice AI hear somebody else, so it goes and comes back.
    private func owner(lets uid: Int) async throws {
        portal.hear(uid)
        voice.passed(1203, false)
        voice.passed(1203, true)
        try await beat(after: 0)
    }

    /// Mina is in Lee's discussion, with its voice AI.
    func testAGuest() async throws {
        portal.beOpen(with: 1201, voiceAI: true)
        portal.join(1301, "Tom")
        session = guest()
        session.start(.link("q8ZtV4mKx7bN2", name: "Mina"), muted: true)
        try await until("in") { session.state == .on }
        XCTAssertEqual(portal.asked, ["join"])
        XCTAssertEqual(voice.did, ["mute", "watch 1201", "move r-1 1302 007me-1 hearing 1201 1203 1301 with AI"], "muted before anything else")
        XCTAssertTrue(session.isGuest && session.isMuted && session.hasVoiceAI)
        XCTAssertEqual(session.owner, "Lee")
        XCTAssertEqual(session.others, [.init(id: 1201, name: "Lee", isOwner: true, place: 0), .init(id: 1301, name: "Tom", isOwner: false, place: 0)])
        XCTAssertEqual(session.place, 1)
        XCTAssertNil(session.live, "Lee draws alone")
        voice.showed(1201, true)
        XCTAssertEqual(session.screen, 1201)

        say("user", 1, "Where does", from: 1203)
        say("user", 1, "Where does it go?", from: 1203)
        say("user", 2, "[Claude finished]", from: 1203)
        say("user", 1, "Not from the voice AI", from: 1301)
        // The app learns only from the next beat whom it hears now. A late word is still Lee's.
        portal.hear(1302)
        voice.passed(1203, false)
        say("user", 1, "Where does it go then?", from: 1203)
        try await owner(lets: 1302)
        XCTAssertEqual(session.hears, 1302)
        say("user", 1, "Under the button.", from: 1203)
        say("assistant", 1, "I wrote it down.", from: 1203)
        XCTAssertEqual(session.words.map(\.text), ["Where does it go then?", "Under the button.", "I wrote it down."])
        XCTAssertEqual(session.words.map(\.by), [.person("Lee"), .me, .voiceAI])
        voice.spoke([1203, 1201])
        XCTAssertTrue(session.hearsAnswer)
        XCTAssertEqual(session.speaking, [1201])
        voice.spoke([])
        XCTAssertFalse(session.hearsAnswer)

        // Lee lets them draw. Tom goes, and who comes next gets his place.
        portal.draw(together: true)
        portal.leave(1301)
        portal.join(1303, "Sam")
        try await beat()
        XCTAssertEqual(session.live?.owners, [1201])
        XCTAssertEqual(session.live?.uid, 1302)
        XCTAssertEqual(session.others.map(\.place), [0, 0])
        XCTAssertEqual(session.place, 1)
        XCTAssertEqual(portal.passes, ["none", "guest"], "never with the account")

        session.end()
        try await until("left") { portal.asked.last == "leave" }
        XCTAssertFalse(portal.asked.contains("end"))
    }

    func testAGuestAsksForTheVoiceAI() async throws {
        portal.beOpen(with: 1201, voiceAI: true)
        portal.join(1301, "Tom")
        session = guest()
        session.start(.link("q8ZtV4mKx7bN2", name: "Mina"), muted: true)
        try await until("in") { session.state == .on }
        XCTAssertEqual(session.hears, 1201)
        XCTAssertFalse(session.asks || session.wasRefused)
        // Nothing can change soon.
        now += 19
        session.tick()
        XCTAssertEqual(portal.beats, 0)

        session.ask(true)
        XCTAssertTrue(session.asks, "at once")
        try await until("asked") { portal.asked.last == "asks 1302" }
        try await beat(after: 5)
        XCTAssertTrue(session.asks)
        session.ask(false)
        XCTAssertFalse(session.asks || session.wasRefused)
        try await until("taken back") { portal.asked.count == 3 }
        try await beat(after: 5)
        XCTAssertFalse(session.wasRefused, "nobody said no")

        session.ask(true)
        try await until("asked") { portal.asked.count == 4 }
        portal.ask(1302, false)
        try await beat(after: 5)
        XCTAssertTrue(session.wasRefused)
        XCTAssertFalse(session.asks)
        session.ask(true)
        XCTAssertFalse(session.wasRefused)
        try await until("asked") { portal.asked.count == 5 }

        try await owner(lets: 1302)
        XCTAssertEqual(session.hears, 1302)
        XCTAssertFalse(session.asks || session.wasRefused)
        // Done.
        session.ask(false)
        try await until("nobody") { session.hears == nil }
        XCTAssertNil(portal.hears)
        try await owner(lets: 1201)
        XCTAssertEqual(session.hears, 1201)

        portal.refuse("asks 1302")
        session.ask(true)
        try await until("not asked") { session.trouble == "Agora.Build can’t be reached. Try again." }
        XCTAssertFalse(session.asks)
        XCTAssertFalse(portal.passes.contains("owner") || portal.passes.contains("both"))
    }

    /// What the phones are given of it.
    private func shows(_ state: Int, line: UInt = #line) throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "session-state", withExtension: "json", subdirectory: "Fixtures"))
        let states = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [NSDictionary])
        XCTAssertEqual(session.presentation as NSDictionary, states[state], line: line)
    }

    func testWhatThePhonesAreGiven() async throws {
        portal.beOpen(with: 1201, voiceAI: true)
        portal.join(1301, "Tom")
        session = guest()
        session.start(.link("q8ZtV4mKx7bN2", name: "Mina"), muted: true)
        try shows(0)
        try await until("in") { session.state == .on }
        voice.showed(1201, true)
        session.ask(true)
        try shows(4)
        try await until("asked") { portal.asked.last == "asks 1302" }
        portal.ask(1302, false)
        try await beat(after: 5)
        try shows(5)
        say("user", 1, "Where does it go?", from: 1203)
        try await owner(lets: 1302)
        say("user", 1, "Under the button.", from: 1203)
        say("assistant", 1, "I wrote it down.", from: 1203)
        voice.spoke([1203, 1201])
        try shows(1)

        for (why, state) in [("No microphone.", 2), (nil, 3)] {
            portal = MadeUpPortal()
            session = make()
            session.start(.new)
            try await until("in") { session.state == .on }
            if let why { voice.lostMicrophone?(why) } else {
                portal.refuse("beat", 410, #"{"code":"lost"}"#)
                try await beat()
            }
            try shows(state)
        }
    }

    func testWhatEndsItForAGuest() async throws {
        for (call, status, body, why, isLost) in [("join", 404, #"{"code":"link_off"}"#, "This link doesn’t work any more. Ask for a new one.", false),
            ("join", 410, #"{"code":"ended"}"#, "The session ended.", false), ("join", 409, #"{"code":"ended"}"#, "The session ended.", false),
            ("join", 409, #"{"code":"full"}"#, "The session is full. Up to 8 people can be in it.", false), ("join", 400, #"{"code":"name"}"#, "Choose another name.", false),
            ("join", 429, #"{"code":"too_many_tries"}"#, "Too many tries. Wait a minute, then try again.", false), ("join", 401, "{}", "Agora.Build can’t be reached. Try again.", false),
            ("beat", 410, #"{"code":"taken_out"}"#, "You were taken out of the session.", false), ("beat", 410, #"{"code":"ended","reason":"owner_left"}"#, "The session ended.", false),
            ("beat", 401, #"{"code":"invalid_token"}"#, "The connection to the session was lost.", true)] {
            (portal, voice) = (MadeUpPortal(), SessionVoice())
            portal.beOpen(with: 1201)
            portal.refuse(call, status, body)
            session = guest()
            session.start(.link("q8ZtV4mKx7bN2", name: "Mina"))
            if call == "beat" {
                try await until("in") { session.state == .on }
                try await beat()
            }
            try await until(why) { session.state == .over(why) }
            XCTAssertEqual(session.isLost, isLost, why)
            XCTAssertEqual(portal.asked, ["join"], "nothing more to say")
        }
        // Closed while it asks.
        portal.allow("beat")
        portal.hold("join")
        session = guest()
        session.start(.link("q8ZtV4mKx7bN2", name: "Mina"))
        try await until("asked") { portal.isHeld("join") }
        session.end()
        portal.release("join")
        await session.finish()
        XCTAssertEqual(portal.asked.last, "leave")
    }

    func testItsEndAndWhatFails() async throws {
        for (body, why) in [(#"{"code":"ended","reason":"owner_left"}"#, "The session ended."), (#"{"code":"lost"}"#, "The connection to the session was lost."),
                            (#"{"code":"ended","reason":"time_limit"}"#, "The session ended after 60 minutes.")] {
            session = make()
            session.start(.new)
            try await until("in") { session.state == .on }
            portal.refuse("beat", 410, body)
            try await beat()
            XCTAssertEqual(session.state, .over(why))
            XCTAssertEqual(session.isLost, why.contains("connection"))
            XCTAssertEqual(portal.asked.last, "enter", "it says nothing to the Portal")
            portal.allow("beat")
        }
        let did = voice.did
        for (call, status, body, why) in [
            ("create", 409, #"{"code":"room_open","id":"d0"}"#, "You already have a session or a discussion with other people. End it there, or try again in 5 minutes."),
            ("create", 429, #"{"code":"daily_limit"}"#, "You’ve used today’s sessions. Try again tomorrow."),
            ("create", 403, #"{"code":"insufficient_scope"}"#, "Sign in to Agora.Build again. Sessions need one more permission."),
            ("enter", 503, "{}", "Agora.Build can’t be reached. Try again.")] {
            session = make()
            portal.refuse(call, status, body)
            session.start(.new)
            try await until(why) { session.state == .over(why) }
            try await until("nothing is left") { portal.asked.last == (call == "create" ? "create" : "end") }
            portal.allow(call)
        }
        XCTAssertEqual(voice.did, did, "no sound")
    }

    func testTheOwnerClosesItWhileItStarts() async throws {
        portal.hold("create")
        session.start(.new)
        try await until("asked") { portal.isHeld("create") }
        session.end()
        portal.release("create")
        await session.finish()
        XCTAssertEqual(portal.asked, ["create", "end"])

        // One that others are in goes on.
        (portal, voice) = (MadeUpPortal(), SessionVoice())
        portal.beOpen(with: 1202)
        session = make()
        portal.hold("enter")
        session.start(.open(id: "d1"))
        try await until("asked") { portal.isHeld("enter") }
        session.end()
        portal.release("enter")
        await session.finish()
        XCTAssertEqual(portal.asked, ["enter", "leave"])
        XCTAssertEqual(session.state, .over(""))
    }
}
