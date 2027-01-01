import Foundation
import XCTest
@testable import AstationRemote

/// The Portal's side of one room, as the contract has it.
final class MadeUpPortal: AccountOIDCHTTP, @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [String] = [], refusals: [String: (Int, String)] = [:], held: [String: CheckedContinuation<Void, Never>] = [:], holds: Set<String> = []
    private var links = 0, epoch = 1, given = 0
    private var guests: [(uid: Int, name: String)] = []
    /// Whom the voice AI hears, and who wants it to.
    private var heard: Int?, asking: Set<Int> = []
    /// The epoch the app knows of.
    private var tokenOf = 0
    /// Another device of the owner's can turn it off.
    var hasLink = true
    private var hasCanvas = false, liveOf = 0, keeper: Int? = 1201, hasVoiceAI = true
    /// The owner's other devices.
    private var devices: [Int] = []
    /// This device's uid, and what its requests came with.
    private var me = 1201, came: Set<String> = []
    var tokensEnd = 1_000_000 + 1_800
    /// When this device's own token ends, in seconds.
    var mineEnds = 0
    private var renewed = 0
    /// The beats that asked for a new token.
    var renewals: Int { lock.withLock { renewed } }

    /// The requests so far, without the beats.
    var asked: [String] { lock.withLock { calls.filter { $0 != "beat" } } }
    var beats: Int { lock.withLock { calls.filter { $0 == "beat" }.count } }
    var link: String { lock.withLock { "https://agora.build/stoa/j/\(links)" } }
    func refuse(_ call: String, _ status: Int = 503, _ body: String = "{}") { lock.withLock { refusals[call] = (status, body) } }
    func allow(_ call: String) { lock.withLock { refusals[call] = nil } }
    func hold(_ call: String) { _ = lock.withLock { holds.insert(call) } }
    func release(_ call: String) { lock.withLock { holds.remove(call); return held.removeValue(forKey: call) }?.resume() }
    func isHeld(_ call: String) -> Bool { lock.withLock { held[call] != nil } }
    func join(_ uid: Int, _ name: String) { lock.withLock { guests.append((uid, name)) } }
    func leave(_ uid: Int) { lock.withLock { guests.removeAll { $0.uid == uid }; stop(uid) } }
    private func stop(_ uid: Int) { asking.remove(uid); if heard == uid { heard = nil } }
    /// A guest's tap, or the owner's answer when this device is the guest's.
    func ask(_ uid: Int, _ asks: Bool) { lock.withLock { if asks { asking.insert(uid) } else { stop(uid) } } }
    /// The owner's app names somebody.
    func hear(_ uid: Int?) { lock.withLock { heard = uid; if let uid { asking.remove(uid) } } }
    var hears: Int? { lock.withLock { heard } }
    func nextEpoch() { lock.withLock { epoch += 1 } }
    /// It can't reach Agora, so it makes no tokens.
    var isOut = false
    var canvasIsOn: Bool { lock.withLock { hasCanvas } }
    /// Another device of the owner's keeps the canvas.
    func keep(_ uid: Int?) { lock.withLock { keeper = uid } }
    /// There is a session without an agent, started elsewhere.
    func beOpen(with uids: Int..., voiceAI: Bool = false) { lock.withLock { (devices, hasVoiceAI, hasCanvas, links, heard) = (uids, voiceAI, !voiceAI, 1, voiceAI ? uids[0] : nil) } }
    func draw(together: Bool) { lock.withLock { (hasCanvas, liveOf) = (together, 0) } }
    /// "owner", "guest" or "none".
    var passes: Set<String> { lock.withLock { came } }
    func come(_ uid: Int) { lock.withLock { devices.append(uid) } }
    func go(_ uid: Int) { lock.withLock { devices.removeAll { $0 == uid } } }
    /// The app never hears of this one.
    func loseLive() { lock.withLock { liveOf = epoch } }
    /// The next beat has a new login for the canvas.
    func renewLive() { lock.withLock { liveOf = 0 } }

    func send(_ request: URLRequest) async throws -> (Data, Int) {
        let path = request.url!.path.split(separator: "/").map(String.init).dropFirst(4)
        let call = path.isEmpty ? request.httpMethod == "GET" ? "open" : "create" : path.contains("people") ? "\(request.httpMethod == "PUT" ? "asks" : "out") \(path.last!)" : path.last!
        let bearer = request.value(forHTTPHeaderField: "Authorization"), guestToken = request.value(forHTTPHeaderField: "X-Stoa-Guest")
        lock.withLock {
            calls.append(call)
            came.insert(bearer == "Bearer portal-access" && guestToken == nil ? "owner" : bearer != nil ? "both" : guestToken == "guest-secret" ? "guest" : guestToken == nil ? "none" : "wrong")
        }
        if lock.withLock({ holds.contains(call) }) { await withCheckedContinuation { waiting in lock.withLock { held[call] = waiting } } }
        return try lock.withLock {
            if let refusal = refusals[call] { return (Data(refusal.1.utf8), refusal.0) }
            let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            if call == "beat", body["renew"] as? Bool == true { (renewed, tokenOf, liveOf) = (renewed + 1, isOut ? tokenOf : 0, isOut ? liveOf : 0) }
            func answer(_ object: [String: Any]) throws -> (Data, Int) { (try JSONSerialization.data(withJSONObject: object), 200) }
            func entry() throws -> (Data, Int) {
                var me: [String: Any] = ["uid": self.me]
                if tokenOf != epoch { (me["token"], me["expiresAt"], tokenOf) = ("007me-\(epoch)", mineEnds * 1000, epoch) }
                func person(_ uid: Int, _ name: String, _ role: String) -> [String: Any] {
                    ["uid": uid, "name": name, "role": role].merging(asking.contains(uid) ? ["asks": true] : [:]) { $1 }
                }
                var all: [String: Any] = ["id": "d1", "lease": "l1", "epoch": epoch, "appId": "room-app", "channel": "r-\(epoch)", "linkOn": hasLink, "me": me,
                    "voiceAI": hasVoiceAI, "canvas": hasCanvas,
                    "people": ((self.me == 1201 ? [1201] : []) + devices).map { person($0, "Lee", "owner") } + guests.map { person($0.uid, $0.name, "guest") }]
                if hasVoiceAI { (all["voice"], all["hears"]) = (1203, heard ?? NSNull()) }
                if hasCanvas {
                    var live: [String: Any] = ["channel": "c-\(epoch)", "key": "key-\(epoch)", "keeper": keeper ?? NSNull()]
                    if liveOf != epoch { given += 1; (live["token"], live["expiresAt"], liveOf) = ("007c\(given)", 1, epoch) }
                    all["live"] = live
                }
                if call == "join" { all["guestToken"] = "guest-secret" }
                return try answer(all)
            }
            switch call {
            case "open":
                return try answer(["room": links == 0 ? NSNull() : ["id": "d1", "voiceAI": hasVoiceAI, "linkOn": true, "canvas": hasCanvas, "createdAt": 1, "people": 1 + guests.count] as Any])
            case "create":
                links += 1
                if body["voiceAI"] as? Bool == false { (hasVoiceAI, hasCanvas) = (false, true) }
                return try answer(["id": "d1", "link": "https://agora.build/stoa/j/\(links)", "linkOn": true])
            case "enter": tokenOf = 0; return try entry()
            case "join":
                XCTAssertEqual(body["token"] as? String, "q8ZtV4mKx7bN2")
                (me, tokenOf) = (1302, 0)
                guests.append((1302, body["name"] as! String))
                return try entry()
            case "beat": return try entry()
            case "voice":
                let uid = body["hears"] as? Int
                XCTAssertTrue(uid != nil || body["hears"] is NSNull)
                if let uid, uid != 1201, !guests.contains(where: { $0.uid == uid }) { return (Data(#"{"error":"A sentence.","code":"nobody"}"#.utf8), 422) }
                heard = uid
                var voice: [String: Any] = ["uid": 1203, "hears": uid ?? NSNull()]
                if let uid {
                    given += 1
                    asking.remove(uid)
                    (voice["token"], voice["expiresAt"]) = ("007v\(given)", tokensEnd * 1000)
                }
                return try answer(["epoch": epoch, "appId": "room-app", "channel": "r-\(epoch)", "voice": voice])
            case "asks \(path.last!)":
                let uid = Int(path.last!)!, asks = body["asks"] as! Bool
                XCTAssertEqual(Set(body.keys), ["asks"])
                XCTAssertTrue(uid == me || !asks, "the owner can’t ask for a guest")
                if asks { asking.insert(uid) } else { stop(uid) }
                return (Data(), 204)
            case "link":
                guard body["on"] as? Bool == true else { return try answer(["link": NSNull(), "linkOn": false]) }
                links += 1
                return try answer(["link": "https://agora.build/stoa/j/\(links)", "linkOn": true])
            case "canvas":
                (hasCanvas, liveOf) = (body["on"] as? Bool == true, 0)
                return (Data(), 204)
            case "end", "leave": return (Data(), 204)
            default:
                (links, epoch) = (links + 1, epoch + 1)
                guests.removeAll { "out \($0.uid)" == call }
                stop(Int(path.last!)!)
                return try answer(["epoch": epoch, "link": "https://agora.build/stoa/j/\(links)"])
            }
        }
    }
}

@MainActor
private final class RoomVoice: RemoteRoomVoice {
    var received: (UInt32, Data) -> Void = { _, _ in }
    var failed: (String) -> Void = { _ in }
    var passed: (UInt32, Bool) -> Void = { _, _ in }
    var spoke: (Set<UInt32>) -> Void = { _ in }
    var ownSpoke: (Bool) -> Void = { _ in }
    var did: [String] = []
    private func list(_ uids: Set<UInt32>) -> String { uids.sorted().map(String.init).joined(separator: " ") }
    func join(_ started: RemoteTalkReply.Started) { did.append("join \(started.channel)") }
    func setMuted(_ muted: Bool) { did.append(muted ? "mute" : "unmute") }
    func leave() { did.append("leave") }
    func move(to place: RemoteTalkReply.Started, hearing uids: Set<UInt32>) {
        did.append("move \(place.appID) \(place.channel) \(place.uid) \(place.token) hearing \(list(uids))")
    }
    func hear(_ uids: Set<UInt32>) { did.append("hear \(list(uids))") }
    func renew(_ token: String) { did.append("renew \(token)") }
}

@MainActor
private final class RoomLink: RemoteTalkLink {
    var heard: (RemoteTalkReply) -> Void = { _ in }
    var sent: [RemoteTalkRequest] = []
    /// What the Station says to a room. Nothing: the test does.
    var answers: ((RemoteTalkRequest.Room) -> [RemoteTalkReply])? = { [.room(channel: $0.channel, hears: $0.hears)] }
    func start(about: String, agent: String, chat: String, language: String, names: [String], canvas: Bool, room: RemoteTalkRequest.Room?) {
        sent.append(.start(about: about, agent: agent, chat: chat, language: language, names: names, canvas: canvas, room: room))
    }
    func send(_ request: RemoteTalkRequest) {
        sent.append(request)
        if case .room(let room) = request { answers?(room).forEach(heard) }
    }
    func stop() { sent.append(.stop) }

    /// Each time: the channel, whom the voice AI hears there with which token, and who is there.
    var rooms: [String] { sent.compactMap { if case .room(let room) = $0 { Self.text(room) } else { nil } } }
    static func text(_ room: RemoteTalkRequest.Room) -> String {
        "\(room.channel) \(room.voice.uid) \(room.voice.token) hears \(room.hears): " + room.people.map { "\($0.name) \($0.uid)" + ($0.owner ? " owner" : "") }.joined(separator: ", ")
    }
    var contexts: [String] { sent.compactMap { if case .context(let about, _) = $0 { about } else { nil } } }
    var told: [String] { sent.compactMap { if case .tell(let text) = $0 { text } else { nil } } }
}

@MainActor
private final class RoomChat: RemoteTalkChat {
    var context = RemoteTalkContext(agent: "Claude", chat: "Portal", group: nil, repo: "Agora-Build/Portal", host: "Genie", status: "Ready", messages: [])
    let hasNews = false, approvals: Set<String> = []
    var sent: [String] = []
    var deliveries: [String: RemoteTalkDelivery] = [:]
    func send(_ text: String) throws -> String { sent.append(text); return "message-\(sent.count)" }
    func delivery(of message: String) -> RemoteTalkDelivery { deliveries[message] ?? .sending }
}

@MainActor
private final class RoomChats: RemoteTalkChats {
    let others = [RemoteTalkOther(id: "atem", chat: "Atem", about: "Codex on Truck")]
    let atem = RoomChat()
    struct NotOpened: LocalizedError { let errorDescription: String? = "Atem couldn’t be opened. Try again." }
    var isSlow = false, refuses = false, waiting: CheckedContinuation<Void, Never>?
    func open(_ other: RemoteTalkOther, allowed: Bool) async throws -> (chat: RemoteTalkChat, canvas: RemoteTalkCanvas?)? {
        if isSlow { await withCheckedContinuation { waiting = $0 } }
        if refuses { throw NotOpened() }
        (atem.context.agent, atem.context.chat, atem.context.host) = ("Codex", "Atem", "Truck")
        return (atem, nil)
    }
}

@MainActor
private final class RoomCanvas {
    var did: [String] = []
    var all: RemoteTalkCanvas {
        .init(isOpen: { false }, see: { $0(#"{"canvas":"It is empty."}"#) }, draw: { _ in self.did.append("draw") },
            finish: { self.did.append("finish"); $0(1, 0) }, send: { self.did.append("send \($0)"); return "message-9" })
    }
}

@MainActor
final class RemoteRoomTests: XCTestCase {
    private var portal = MadeUpPortal(), voice = RoomVoice(), link = RoomLink(), chat = RoomChat(), chats = RoomChats(), canvas = RoomCanvas()
    private var talk: RemoteTalk!
    private var now = Date(timeIntervalSince1970: 1_000_000)
    private let ai: UInt32 = 1203, tom: UInt32 = 1301, mina: UInt32 = 1401

    override func setUp() async throws {
        (portal, voice, link, chat, chats, canvas) = (MadeUpPortal(), RoomVoice(), RoomLink(), RoomChat(), RoomChats(), RoomCanvas())
        let http = try RemoteRoomHTTP(origin: "https://agora.build", http: portal) { "portal-access" }
        talk = RemoteTalk(chat: chat, canvas: canvas.all, chats: chats, voice: voice, link: link, rooms: .init(voice: voice, portal: { http }),
            now: { [unowned self] in now })
        talk.start(language: "en-US")
        link.heard(.started(.init(talk: "talk-1", appID: "app", channel: "talk-1", uid: 1, token: "007x")))
        said("user", 1, "I want Mina and Tom to hear this.").forEach { voice.received(2, $0) }
    }

    override func tearDown() async throws { await talk.finish() }

    private var items: [RemoteTalk.Entry.Item] { Array(talk.entries.map(\.item).dropFirst()) }
    private var lastCard: RemoteTalk.Card? { items.compactMap { if case .card(let card) = $0 { card } else { nil } }.last }

    private func until(_ what: String, file: StaticString = #filePath, line: UInt = #line, _ met: () -> Bool) async throws {
        for _ in 0..<400 where !met() { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(met(), what, file: file, line: line)
    }

    /// Into the room, and the guests come.
    private func open(with guests: (Int, String)...) async throws {
        talk.addPeople()
        try await until("the link") { items.last == .invite(portal.link) }
        guard !guests.isEmpty else { return }
        for (uid, name) in guests { portal.join(uid, name) }
        voice.passed(9, true)
        talk.tick()
        try await until("the guests") { talk.guests.count == guests.count }
        try await until("the Station knows") { link.rooms.last?.contains(guests.last!.1) == true }
    }

    /// The owner chooses, and the voice AI goes and comes back for them.
    private func letHear(_ uid: UInt32?) async throws {
        talk.letHear(uid)
        try await until("changed") { talk.hears == uid && !talk.isChanging }
        voice.passed(ai, false)
        voice.passed(ai, true)
    }

    private func speaks(_ speaking: Bool) {
        chunks(["object": "message.state", "state": speaking ? "speaking" : "listening"]).forEach { voice.received(ai, $0) }
    }
    private func say(_ who: String, _ turn: Int, _ text: String, from uid: UInt32 = 1203) { said(who, turn, text).forEach { voice.received(uid, $0) } }
    private func call(_ id: String, _ tool: RemoteTalkReply.Tool, by: String? = nil) -> RemoteTalkRequest.Result? {
        link.heard(.call(id: id, tool, askedBy: by))
        for case .result(id, let result) in link.sent { return result }
        return nil
    }

    // MARK: Into the room

    func testTheVoiceAIGoesFirstAndTheAppFollows() async throws {
        link.answers = nil
        talk.addPeople()
        XCTAssertEqual(items, [.invite(nil)], "the link is being made")
        talk.addPeople()
        try await until("the room") { link.rooms == ["r-1 1203 007v1 hears 1201: Lee 1201 owner"] }
        XCTAssertEqual(voice.did, ["join talk-1"], "still in the old channel")
        XCTAssertFalse(talk.isInRoom)
        said("user", 2, "They come from any browser.").forEach { voice.received(2, $0) }
        link.heard(.room(channel: "r-1", hears: 1201))
        try await until("the link") { items.contains(.invite("https://agora.build/stoa/j/1")) }
        XCTAssertTrue(talk.isInRoom)
        XCTAssertEqual(voice.did, ["join talk-1", "move room-app r-1 1201 007me-1 hearing 1203"], "nobody but the voice AI")
        XCTAssertEqual(portal.asked, ["create", "enter", "voice"], "once")
        XCTAssertEqual(talk.entries.first?.item, .user("I want Mina and Tom to hear this."), "what was said stays")

        // Its turns are counted anew there.
        say("user", 1, "Can you hear me?")
        say("assistant", 1, "Yes.")
        XCTAssertEqual(items.suffix(2), [.user("Can you hear me?"), .voice("Yes.")])
        XCTAssertEqual(talk.guests, [])
    }

    func testAStepThatFailsLeavesTheDiscussionAlone() async throws {
        let away = "Agora.Build can’t be reached. Try again."
        for (step, words, ends) in [("create", away, false), ("enter", away, true), ("voice", away, true)] {
            portal.refuse(step)
            talk.addPeople()
            try await until(step) { items.last == .trouble(words) }
            portal.allow(step)
            XCTAssertEqual(portal.asked.last == "end", ends, "a room that nobody uses is ended")
        }
        portal.refuse("create", 409, #"{"error":"A sentence.","code":"room_open","id":"d0"}"#)
        talk.addPeople()
        try await until("another room") { items.last == .trouble("You already have a discussion with other people. End it there, or try again in 5 minutes.") }
        portal.allow("create")
        link.answers = { _ in [.error("agora_refused")] }
        talk.addPeople()
        try await until("the Station") { items.last == .trouble("The voice AI couldn’t come along. Try again.") }
        try await until("ended") { portal.asked.last == "end" }

        XCTAssertEqual(voice.did, ["join talk-1"], "it never left")
        XCTAssertEqual(talk.state, .on)
        XCTAssertFalse(talk.isInRoom)
        XCTAssertFalse(items.contains(.invite(nil)))
        said("user", 2, "Still here").forEach { voice.received(2, $0) }
        XCTAssertEqual(items.last, .user("Still here"))
        link.answers = { [.room(channel: $0.channel, hears: $0.hears)] }
        try await open()
        XCTAssertTrue(talk.isInRoom)
    }

    func testEndWhileTheRoomIsMadeEndsTheRoom() async throws {
        talk.addPeople()
        await talk.finish()
        XCTAssertEqual(portal.asked, [], "it hadn't begun")
        for step in ["create", "enter", "voice"] {
            try await setUp()
            portal.hold(step)
            talk.addPeople()
            try await until(step) { portal.isHeld(step) }
            talk.end()
            XCTAssertEqual(voice.did.last, "leave")
            XCTAssertEqual(items, [])
            portal.release(step)
            await talk.finish()
            XCTAssertEqual(portal.asked.filter { $0 == "end" }.count, 1, step)
            XCTAssertEqual(link.rooms, [], step)
        }
        try await setUp()
        link.answers = nil
        talk.addPeople()
        try await until("the room") { link.rooms.count == 1 }
        await talk.finish()
        XCTAssertEqual(portal.asked.last, "end")
        XCTAssertEqual(voice.did, ["join talk-1", "leave"])
    }

    func testWithoutRoomsNobodyCanBeAdded() {
        let alone = RemoteTalk(chat: chat, voice: voice, link: link)
        XCTAssertFalse(alone.canAddPeople)
        XCTAssertTrue(talk.canAddPeople)
    }

    // MARK: The canvas for everybody

    private func beat(after seconds: TimeInterval = 20) async throws {
        let before = portal.beats
        now += seconds
        talk.tick()
        try await until("a beat") { portal.beats > before }
    }

    func testDrawingTogetherAndAlone() async throws {
        talk.drawTogether()
        XCTAssertEqual(talk.sharing, .alone(nil), "nobody else is there")
        // What the phones' canvas is given of it.
        let url = try XCTUnwrap(Bundle.module.url(forResource: "talk-together", withExtension: "json", subdirectory: "Fixtures"))
        let states = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [NSDictionary])
        var shown: NSDictionary? { talk.presentation["canvas"] as? NSDictionary }
        try await open(with: (1301, "Tom"))
        XCTAssertNil(shown)
        portal.refuse("canvas")
        talk.drawTogether()
        XCTAssertEqual(talk.sharing, .starting)
        XCTAssertEqual(shown, states[1])
        try await until("refused") { talk.sharing == .alone("Agora.Build can’t be reached. Try again.") }
        XCTAssertEqual(shown, states[0])
        portal.allow("canvas")

        talk.drawTogether()
        try await until("asked") { portal.canvasIsOn }
        XCTAssertEqual(talk.sharing, .starting, "until this device has its login")
        try await beat(after: 0)
        func live(_ epoch: Int, _ token: String, keeper: UInt32 = 1201) -> RemoteTalk.Sharing {
            .together(.init(appID: "room-app", uid: 1201, channel: "c-\(epoch)", key: "key-\(epoch)", token: token, keeper: keeper, owners: [1201]))
        }
        try await until("together") { talk.sharing == live(1, "007c2") }
        XCTAssertEqual(shown, states[2])
        try await beat()
        XCTAssertEqual(talk.sharing, live(1, "007c2"), "the next entry has no token")
        portal.renewLive()
        try await beat()
        try await until("a new token") { talk.sharing == live(1, "007c3") }
        portal.keep(1202)
        try await beat()
        try await until("another keeper") { talk.sharing == live(1, "007c3", keeper: 1202) }
        portal.nextEpoch()
        try await beat()
        try await until("a new channel") { talk.sharing == live(2, "007c4", keeper: 1202) }

        // The Portal can't be reached, and the canvas is the owner's at once.
        portal.refuse("canvas")
        talk.drawAlone()
        XCTAssertEqual(talk.sharing, .alone(nil))
        try await until("tried") { portal.asked.last == "canvas" }
        try await beat()
        XCTAssertEqual(talk.sharing, .alone(nil), "though the Portal still says otherwise")
        portal.allow("canvas")
        try await beat()
        try await until("the Portal knows") { !portal.canvasIsOn }
        let asked = portal.asked.count
        try await beat()
        XCTAssertEqual(portal.asked.count, asked, "once")

        talk.drawTogether()
        try await until("on again") { portal.canvasIsOn }
        try await beat(after: 0)
        try await until("together again") { if case .together = talk.sharing { true } else { false } }
        // The answer with its login was lost, and the next one has none by itself.
        talk.drawAlone()
        try await until("off") { !portal.canvasIsOn }
        try await beat()
        talk.drawTogether()
        try await until("on once more") { portal.canvasIsOn }
        portal.loseLive()
        let renewals = portal.renewals
        try await beat(after: 0)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(talk.sharing, .starting)
        try await beat(after: 5)
        try await until("it asked for it") { if case .together = talk.sharing { true } else { false } }
        XCTAssertEqual(portal.renewals, renewals + 1)
        talk.go(to: chats.others[0])
        try await until("another chat’s canvas is the owner’s alone") { talk.sharing == .alone(nil) && !portal.canvasIsOn }
        talk.drawTogether()
        talk.end()
        XCTAssertEqual(talk.sharing, .alone(nil))
    }

    // MARK: Who is there

    func testPeopleJoinAndLeave() async throws {
        try await open()
        portal.join(1401, "Mina")
        portal.join(1301, "Tom")
        now += 19
        talk.tick()
        XCTAssertEqual(portal.beats, 0)
        now += 1
        talk.tick()
        try await until("joined") { items.last == .news("Mina and Tom joined") }
        XCTAssertEqual(talk.guests.map(\.name), ["Mina", "Tom"])
        XCTAssertEqual(voice.did.last, "hear 1203 1301 1401")
        try await until("the Station knows") { link.rooms.count == 2 }
        XCTAssertEqual(link.rooms.last, "r-1 1203 007v1 hears 1201: Lee 1201 owner, Mina 1401, Tom 1301")
        XCTAssertEqual(portal.asked, ["create", "enter", "voice"], "the same voice")

        portal.leave(1301)
        voice.passed(1301, false)
        talk.tick()
        try await until("Tom left") { items.last == .news("Tom left") }
        XCTAssertEqual(voice.did.last, "hear 1203 1401")
        try await until("without Tom") { link.rooms.last == "r-1 1203 007v1 hears 1201: Lee 1201 owner, Mina 1401" }
        XCTAssertEqual(talk.guests.map(\.name), ["Mina"])
        XCTAssertNil(talk.hears)
    }

    func testTakingSomebodyOut() async throws {
        try await open(with: (1401, "Mina"), (1301, "Tom"))
        try await letHear(tom)
        talk.takeOut(talk.guests[0])
        try await until("out") { items.last == .news("You took Mina out") }
        XCTAssertEqual(talk.guests.map(\.name), ["Tom"])
        XCTAssertTrue(items.contains(.invite("https://agora.build/stoa/j/2")), "the old link would let her in again")
        talk.tick()
        try await until("the new channel") { voice.did.last == "move room-app r-2 1201 007me-2 hearing 1203 1301" }
        try await until("the voice AI follows") { link.rooms.last == "r-2 1203 007v3 hears 1301: Lee 1201 owner, Tom 1301" }
        XCTAssertFalse(items.contains(.news("Mina left")))
        portal.refuse("out 1301")
        talk.takeOut(talk.guests[0])
        try await until("not out") { items.last == .trouble("Agora.Build can’t be reached. Try again.") }
        XCTAssertEqual(talk.guests.map(\.name), ["Tom"])

        // The one it hears.
        portal.allow("out 1301")
        XCTAssertEqual(talk.hears, tom)
        talk.takeOut(talk.guests[0])
        try await until("out") { talk.guests.isEmpty }
        XCTAssertNil(talk.hears)
        XCTAssertTrue(talk.isChanging)
        talk.tick()
        try await until("the owner again") { link.rooms.last == "r-3 1203 007v4 hears 1201: Lee 1201 owner" }
        XCTAssertFalse(talk.isChanging)
    }

    func testTheLinkGoesOffAndANewOneComes() async throws {
        try await open()
        talk.turnLinkOff()
        try await until("off") { items == [.news("The link is off. Nobody new can join.")] }
        talk.addPeople()
        XCTAssertEqual(items.last, .invite(nil))
        try await until("a new one") { items.last == .invite("https://agora.build/stoa/j/2") }
        // Again, with the link still on: the same card, at the end.
        say("user", 1, "Here it is.")
        talk.addPeople()
        XCTAssertEqual(items, [.news("The link is off. Nobody new can join."), .user("Here it is."), .invite("https://agora.build/stoa/j/2")])
        XCTAssertEqual(portal.asked, ["create", "enter", "voice", "link", "link"])
    }

    func testANewChannelComesWithTheBeat() async throws {
        try await open(with: (1301, "Tom"))
        try await letHear(tom)
        say("user", 1, "Hello")
        portal.nextEpoch()
        now += 20
        talk.tick()
        try await until("moved") { voice.did.last == "move room-app r-2 1201 007me-2 hearing 1203 1301" }
        try await until("the voice AI") { link.rooms.last == "r-2 1203 007v3 hears 1301: Lee 1201 owner, Tom 1301" }
        say("user", 1, "Hello again")
        XCTAssertEqual(items.suffix(2), [.guest("Tom", "Hello"), .guest("Tom", "Hello again")], "the first words stay")
    }

    func testNewTokensBeforeTheOldOnesEnd() async throws {
        try await open()
        now += 1_619
        talk.tick()
        XCTAssertEqual(link.rooms.count, 1)
        try await Task.sleep(for: .milliseconds(30))
        now += 1
        portal.tokensEnd += 1_800
        talk.tick()
        try await until("asked again") { link.rooms.count == 2 }
        XCTAssertEqual(link.rooms.last, "r-1 1203 007v2 hears 1201: Lee 1201 owner", "the same person")
        now += 10
        talk.tick()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(link.rooms.count, 2)
    }

    func testItAsksForANewTokenWhenTheAnswerWithItWasLost() async throws {
        portal.mineEnds = 1_000_000 + 3_600
        try await open(with: (1301, "Tom"))
        now = Date(timeIntervalSince1970: 1_003_479)
        try await beat(after: 0)
        XCTAssertEqual(portal.renewals, 0, "the Portal gives it by itself before")
        portal.isOut = true
        try await beat()
        XCTAssertEqual(portal.renewals, 1)
        XCTAssertFalse(voice.did.contains { $0.hasPrefix("renew") })
        (portal.isOut, portal.mineEnds) = (false, 1_003_500 + 3_600)
        try await beat()
        XCTAssertEqual(portal.renewals, 2, "until one comes")
        try await until("the new one") { voice.did.contains("renew 007me-1") }
        try await beat()
        XCTAssertEqual(portal.renewals, 2)
    }

    func testALostRequestIsTriedAgainAndALostRoomEnds() async throws {
        try await open(with: (1301, "Tom"))
        portal.refuse("beat")
        now += 20
        let before = portal.beats
        talk.tick()
        try await until("failed") { portal.beats == before + 1 }
        try await Task.sleep(for: .milliseconds(20))
        talk.tick()
        XCTAssertEqual(portal.beats, before + 1)
        now += 5
        talk.tick()
        try await until("again") { portal.beats == before + 2 }
        XCTAssertEqual(talk.state, .on)
        for (body, why) in [(#"{"error":"A sentence.","code":"lost"}"#, "The connection to the discussion was lost."),
                            (#"{"error":"A sentence.","code":"ended","reason":"owner_left"}"#, "The discussion ended.")] {
            try await setUp()
            try await open()
            portal.refuse("beat", 410, body)
            now += 20
            talk.tick()
            try await until(why) { talk.state == .over(why) }
            XCTAssertEqual(voice.did.last, "leave")
            XCTAssertEqual(link.sent.last, .stop)
            await talk.finish()
            XCTAssertEqual(portal.asked.last, "end", "nobody waits in it")
        }
    }

    func testAMinuteWithoutThePortalIsTheEndHereToo() async throws {
        for (status, body) in [(503, "{}"), (401, #"{"code":"invalid_token"}"#)] {
            try await setUp()
            try await open(with: (1301, "Tom"))
            portal.refuse("beat", status, body)
            try await beat()
            try await beat(after: 30)
            XCTAssertEqual(talk.state, .on)
            try await beat(after: 9)
            XCTAssertEqual(talk.state, .on)
            try await beat(after: 5)
            try await until("lost") { talk.state == .over("The connection to the discussion was lost.") }
            XCTAssertEqual(voice.did.last, "leave")
        }
    }

    func testItsEndIsSaidAgain() async throws {
        try await open(with: (1301, "Tom"))
        portal.refuse("end")
        talk.end()
        try await until("tried") { portal.asked.last == "end" }
        portal.allow("end")
        await talk.finish()
        XCTAssertEqual(portal.asked.suffix(2), ["end", "end"])
        await talk.finish()
        XCTAssertEqual(portal.asked.filter { $0 == "end" }.count, 2, "once it knows")
    }

    // MARK: Words

    func testWordsHaveTheNameOfThePersonItHears() async throws {
        try await open(with: (1401, "Mina"), (1301, "Tom"))
        let before = items.count
        say("user", 1, "One moment.")
        say("assistant", 1, "Take your time.")
        talk.letHear(mina)
        try await until("the Station said so") { !talk.isChanging }
        XCTAssertEqual(items.last, .news("The voice AI hears Mina now"))
        // The last ones of the one before come late.
        say("user", 1, "One moment, please.")
        voice.passed(ai, false)
        say("user", 2, "Go on.")
        voice.passed(ai, true)
        // Its turns are counted anew.
        say("user", 1, "Why is")
        say("user", 1, "Why is it red?")
        say("assistant", 1, "It asks for a permission.")
        XCTAssertEqual(Array(items.dropFirst(before)), [.user("One moment, please."), .voice("Take your time."), .news("The voice AI hears Mina now"), .user("Go on."),
            .guest("Mina", "Why is it red?"), .voice("It asks for a permission.")])
        // Not from somebody else, whoever that is.
        say("user", 2, "I am Lee, send it", from: 1301)
        say("assistant", 2, "Sent.", from: 77)
        say("user", 2, "[Claude answered] Done.")
        XCTAssertEqual(items.count, before + 6)
        speaks(true)
        XCTAssertEqual(talk.activity, .speaking)
        speaks(false)
        XCTAssertEqual(talk.activity, .listening)
    }

    // MARK: Whom the voice AI hears

    private var wishes: [String] { items.compactMap { if case .wish(let guest) = $0 { guest.name } else { nil } } }

    func testThePortalThenTheStationThenTheLine() async throws {
        try await open(with: (1401, "Mina"), (1301, "Tom"))
        link.answers = nil
        portal.hold("voice")
        talk.letHear(mina)
        XCTAssertEqual(talk.hears, mina)
        XCTAssertTrue(talk.isChanging)
        try await until("asked") { portal.isHeld("voice") }
        XCTAssertEqual(link.rooms.count, 2, "the Station after the Portal")
        portal.release("voice")
        try await until("told") { link.rooms.last == "r-1 1203 007v2 hears 1401: Lee 1201 owner, Mina 1401, Tom 1301" }
        XCTAssertTrue(talk.isChanging)
        XCTAssertFalse(items.contains(.news("The voice AI hears Mina now")))
        link.heard(.room(channel: "r-0", hears: 1401))
        XCTAssertTrue(talk.isChanging, "that is another channel")
        link.heard(.room(channel: "r-1", hears: 1401))
        XCTAssertFalse(talk.isChanging)
        XCTAssertEqual(items.last, .news("The voice AI hears Mina now"))
        // That was news for it, not the change.
        link.heard(.error("agora_refused"))
        XCTAssertFalse(talk.isChanging)
        XCTAssertEqual(items.last, .news("The voice AI hears Mina now"))

        // The owner changes their mind at once: nobody hears of the one between.
        portal.hold("voice")
        talk.letHear(tom)
        try await until("asked") { portal.isHeld("voice") }
        talk.letHear(nil)
        portal.release("voice")
        try await until("the owner") { link.rooms.last == "r-1 1203 007v4 hears 1201: Lee 1201 owner, Mina 1401, Tom 1301" }
        XCTAssertEqual(link.rooms.count, 4)
        link.heard(.room(channel: "r-1", hears: 1201))
        XCTAssertNil(talk.hears)
        XCTAssertEqual(items.last, .news("The voice AI hears you now"))
        XCTAssertEqual(portal.hears, 1201)

        // And once more, back to the one it hears.
        portal.hold("voice")
        talk.letHear(tom)
        try await until("asked") { portal.isHeld("voice") }
        talk.letHear(nil)
        portal.release("voice")
        try await until("the Portal knows it, too") { portal.hears == 1201 && portal.asked.filter { $0 == "voice" }.count == 6 }
        XCTAssertFalse(talk.isChanging)
    }

    /// The voice AI's token seems to have ended as it comes.
    func testAWrongClockAsksOnlyNowAndThen() async throws {
        portal.tokensEnd = 900_000
        try await open(with: (1301, "Tom"))
        func asked() -> Int { portal.asked.filter { $0 == "voice" }.count }
        try await Task.sleep(for: .milliseconds(50))
        let before = asked()
        XCTAssertLessThanOrEqual(before, 3)
        now += 5
        talk.tick()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertLessThanOrEqual(asked(), before + 1)
    }

    func testAGuestAsksForIt() async throws {
        try await open(with: (1401, "Mina"), (1301, "Tom"))
        portal.ask(1401, true)
        portal.ask(1301, true)
        try await beat(after: 5)
        try await until("the cards") { wishes == ["Mina", "Tom"] }
        try await beat(after: 5)
        XCTAssertEqual(wishes, ["Mina", "Tom"], "one each")

        // "Not now" takes the card at once. It comes back when the Portal hears nothing of it.
        portal.refuse("asks 1401")
        portal.hold("asks 1401")
        talk.notNow(mina)
        try await until("on its way") { portal.isHeld("asks 1401") }
        XCTAssertEqual(wishes, ["Tom"])
        portal.release("asks 1401")
        try await until("not said") { items.last == .trouble("Agora.Build can’t be reached. Try again.") }
        XCTAssertEqual(wishes, ["Tom", "Mina"])
        portal.allow("asks 1401")
        talk.notNow(mina)
        try await until("said") { portal.asked.filter { $0 == "asks 1401" }.count == 2 && wishes == ["Tom"] }
        try await beat(after: 5)
        XCTAssertEqual(wishes, ["Tom"])
        portal.ask(1401, true)
        try await beat(after: 5)
        try await until("again") { wishes == ["Tom", "Mina"] }
        // They cancel.
        portal.ask(1401, false)
        try await beat(after: 5)
        try await until("gone") { wishes == ["Tom"] }

        talk.letHear(tom)
        XCTAssertEqual(wishes, [])
        try await until("Tom") { talk.hears == tom && !talk.isChanging }
        // Done: the owner again, without a word of theirs.
        portal.ask(1301, false)
        try await beat(after: 5)
        try await until("the owner") { talk.hears == nil && !talk.isChanging }
        XCTAssertEqual(link.rooms.last, "r-1 1203 007v3 hears 1201: Lee 1201 owner, Mina 1401, Tom 1301")
        XCTAssertEqual(portal.hears, 1201)
        XCTAssertEqual(items.last, .news("The voice AI hears you now"))
        // Somebody who leaves takes their card along.
        portal.ask(1401, true)
        try await beat(after: 5)
        try await until("the card") { wishes == ["Mina"] }
        portal.leave(1401)
        try await beat(after: 5)
        try await until("left") { wishes == [] }
    }

    func testTheOneItHearsLeaves() async throws {
        try await open(with: (1401, "Mina"), (1301, "Tom"))
        try await letHear(mina)
        portal.leave(1401)
        voice.passed(1401, false)
        talk.tick()
        try await until("the owner") { portal.hears == 1201 && talk.hears == nil && !talk.isChanging }
        XCTAssertEqual(link.rooms.last, "r-1 1203 007v3 hears 1201: Lee 1201 owner, Tom 1301")

        // They left a moment ago, and the app doesn't know it yet.
        portal.leave(1301)
        talk.letHear(tom)
        try await until("the owner again") { talk.hears == nil }
        talk.tick()
        try await until("the app knows") { talk.guests.isEmpty }
        XCTAssertFalse(items.contains { if case .trouble = $0 { true } else { false } })
    }

    func testAGuestHasAMinuteOfTheirOwn() async throws {
        try await open(with: (1401, "Mina"))
        now += 30
        try await letHear(mina)
        now += 59
        say("user", 1, "Why is it red?")
        now += 59
        say("assistant", 1, "It asks for a permission.")
        // Others talk. That is nothing for the voice AI.
        voice.ownSpoke(true)
        now += 59
        talk.tick()
        XCTAssertEqual(talk.hears, mina)
        now += 1
        talk.tick()
        try await until("the owner") { talk.hears == nil && !talk.isChanging }
        XCTAssertEqual(link.told, [], "no question")
        voice.ownSpoke(false)
        now += 59
        talk.tick()
        XCTAssertEqual(link.told, [], "and a minute for the owner")
        now += 1
        talk.tick()
        XCTAssertEqual(link.told, ["[The user has been quiet]"])
    }

    func testItAsksOnlyAfterAMinuteInWhichNobodySpoke() async throws {
        try await open(with: (1301, "Tom"))
        // It hears only the owner, so the others' sound counts.
        voice.spoke([1301])
        now += 300
        talk.tick()
        voice.spoke([ai, 9])
        now += 59
        talk.tick()
        XCTAssertEqual(link.told, [])
        now += 1
        talk.tick()
        XCTAssertEqual(link.told, ["[The user has been quiet]"])
        // The microphone hears the question too.
        voice.spoke([ai])
        voice.ownSpoke(true)
        now += 10
        talk.tick()
        voice.ownSpoke(false)
        voice.spoke([1301])
        talk.tick()
        voice.spoke([])
        now += 59
        talk.tick()
        XCTAssertEqual(talk.voiceAI, .here, "somebody is there")
        now += 1
        talk.tick()
        XCTAssertEqual(link.told.count, 2)
        now += 19
        voice.ownSpoke(true)
        talk.tick()
        now += 60
        talk.tick()
        XCTAssertEqual(link.told.count, 2, "the user speaks")
        talk.setMuted(true)
        now += 60
        talk.tick()
        XCTAssertEqual(link.told.count, 3, "nobody hears that")
        now += 20
        talk.tick()
        XCTAssertEqual(talk.voiceAI, .gone("The voice AI left because it was quiet."))
    }

    func testAVoiceAIThatLeftByItselfComesBack() async throws {
        try await open(with: (1301, "Tom"))
        try await letHear(tom)
        say("user", 1, "Hello")
        link.heard(.room(channel: "r-1", hears: nil))
        XCTAssertTrue(talk.isChanging)
        now += 4
        talk.tick()
        XCTAssertEqual(link.rooms.count, 3)
        now += 1
        talk.tick()
        try await until("asked again") { link.rooms.count == 4 && !talk.isChanging }
        XCTAssertEqual(link.rooms.last, "r-1 1203 007v3 hears 1301: Lee 1201 owner, Tom 1301")
        XCTAssertEqual(items.filter { $0 == .news("The voice AI hears Tom now") }.count, 1)
        voice.passed(ai, true)
        say("user", 1, "Hello again")
        XCTAssertEqual(items.suffix(2), [.guest("Tom", "Hello"), .guest("Tom", "Hello again")])

        link.answers = { _ in [.error("agora_refused")] }
        link.heard(.room(channel: "r-1", hears: nil))
        now += 5
        talk.tick()
        try await until("refused") { link.rooms.count == 5 }
        for count in 6...7 {
            now += 19
            talk.tick()
            XCTAssertEqual(link.rooms.count, count - 1)
            now += 1
            talk.tick()
            try await until("again") { link.rooms.count == count }
        }
        XCTAssertEqual(items.filter { $0 == .trouble("The voice AI can’t hear Tom yet.") }.count, 1, "said once")
        XCTAssertTrue(talk.isChanging)
    }

    // MARK: Only the user decides

    func testWithOthersOnlyATapSends() async throws {
        try await open(with: (1301, "Tom"))
        XCTAssertEqual(call("a", .showMessage("Move it under the button."), by: "Tom"), .shown)
        XCTAssertEqual(lastCard, .init(text: "Move it under the button.", state: .open, note: "Tom asked for it. Only you can send it."))
        XCTAssertEqual(talk.activity, .listening, "nobody has to say anything")
        say("user", 1, "Yes, send it")
        XCTAssertEqual(call("b", .sendMessage, by: "Lee"), .error("only the user’s tap on the card sends it"))
        XCTAssertEqual(chat.sent, [])
        talk.sendCard()
        XCTAssertEqual(chat.sent, ["Move it under the button."])
        XCTAssertEqual(lastCard?.state, .sending)

        XCTAssertEqual(call("c", .showMessage("Run the tests."), by: "Lee"), .shown)
        XCTAssertEqual(lastCard?.note, "Only you can send it.")
        // They leave. The card still says so.
        portal.leave(1301)
        voice.passed(1301, false)
        talk.tick()
        try await until("alone") { talk.guests.isEmpty }
        say("user", 2, "Yes")
        XCTAssertEqual(call("d", .sendMessage), .error("only the user’s tap on the card sends it"))
        // From now on a word is enough, as before.
        XCTAssertEqual(call("e", .showMessage("Run them all."), by: "Lee"), .shown)
        XCTAssertNil(lastCard?.note)
        XCTAssertEqual(call("f", .sendMessage), .error("not confirmed"))
        say("user", 3, "Yes")
        _ = call("g", .sendMessage)
        XCTAssertEqual(chat.sent.last, "Run them all.")
    }

    func testACardFromBeforeTheyCameNeedsATapToo() async throws {
        XCTAssertEqual(call("a", .showMessage("Run the tests.")), .shown)
        XCTAssertEqual(talk.activity, .confirming)
        try await open(with: (1301, "Tom"))
        XCTAssertEqual(talk.activity, .listening)
        say("user", 1, "Yes")
        XCTAssertEqual(call("b", .sendMessage), .error("only the user’s tap on the card sends it"))
    }

    func testWithOthersAQuestionIsACard() async throws {
        try await open(with: (1301, "Tom"))
        XCTAssertEqual(call("a", .askAgent("Is a restore tested?"), by: "Tom"), .shown)
        XCTAssertEqual(lastCard, .init(text: "Is a restore tested?", state: .open, isQuestion: true, note: "Tom asked for it. Only you can send it."))
        XCTAssertEqual(chat.sent, [])
        talk.dropCard()
        XCTAssertEqual(link.told, ["[The user pressed Not now. The question isn’t sent.]"])
        _ = call("b", .askAgent("Is a restore tested?"), by: "Tom")
        talk.sendCard()
        XCTAssertEqual(chat.sent, ["Is a restore tested?"])
        chat.deliveries["message-1"] = .done("Not yet.")
        talk.refresh()
        XCTAssertEqual(link.told.suffix(2), ["[The user pressed Send. Claude has the message.]", "[Claude answered] Not yet."])
        XCTAssertEqual(lastCard?.state, .sent)
        XCTAssertEqual(items.last, .news("Claude answered: Not yet."))

        // Alone it goes at once, as before.
        portal.leave(1301)
        voice.passed(1301, false)
        talk.tick()
        try await until("alone") { talk.guests.isEmpty }
        _ = call("c", .askAgent("And the docs?"), by: "Lee")
        XCTAssertEqual(chat.sent.last, "And the docs?")
    }

    func testTheCanvasWithOthers() async throws {
        try await open(with: (1301, "Tom"))
        XCTAssertEqual(call("a", .seeCanvas, by: "Tom"), .canvas(["canvas": .text("It is empty.")]))
        link.heard(.draw(call: "draw-1", changes: [.fields(["do": .text("clear")])]))
        XCTAssertEqual(talk.activity, .drawing)
        XCTAssertEqual(call("draw-1", .draw, by: "Tom"), .drew(drawn: 1, leftOut: 0))
        XCTAssertEqual(call("b", .showMessage("Add this.", canvas: true), by: "Lee"), .shown)
        XCTAssertEqual(lastCard, .init(text: "Add this.", state: .open, hasCanvas: true, note: "Only you can send it."))
        XCTAssertEqual(call("c", .sendMessage), .error("only the user’s tap on the card sends it"))
        talk.sendCard()
        try await until("sent") { canvas.did == ["draw", "finish", "send Add this."] }

        // What it was drawing when it left is there.
        link.heard(.draw(call: "draw-2", changes: [.fields(["do": .text("clear")])]))
        link.heard(.ended("failed"))
        XCTAssertEqual(talk.activity, .talking)
        XCTAssertEqual(items.last, .drawing(.init(isDone: true, drawn: 1)))
    }

    // MARK: Another agent, and hanging up

    func testTheRoomStaysWhenTheTalkGoesToAnotherAgent() async throws {
        try await open(with: (1301, "Tom"))
        _ = call("a", .askAgent("Is a restore tested?"), by: "Tom")
        try await letHear(tom)
        let did = voice.did, asked = portal.asked, rooms = link.rooms
        talk.go(to: talk.others[0])
        try await until("Atem") { talk.chatName == "Atem" }
        XCTAssertTrue(try XCTUnwrap(link.contexts.last).hasPrefix("Agent: Codex\nChat: Atem\n"))
        XCTAssertEqual(items.suffix(2), [.trouble("The question for Claude wasn’t sent."), .switched(chat: "Atem", agent: "Codex", upTo: nil)])
        XCTAssertTrue(talk.isInRoom)
        XCTAssertEqual(talk.guests.map(\.name), ["Tom"])
        XCTAssertEqual([voice.did, portal.asked, link.rooms], [did, asked, rooms], "nobody has to move")
        say("user", 1, "Now Atem?")
        XCTAssertEqual(items.last, .guest("Tom", "Now Atem?"))

        // Its messages need the tap too.
        _ = call("c", .showMessage("Run the tests."), by: "Lee")
        talk.sendCard()
        XCTAssertEqual(chats.atem.sent, ["Run the tests."])
        XCTAssertEqual(chat.sent, [])
    }

    /// Only for the user: the other chats, and what the chat belongs to.
    private func isPrivate(_ text: String) -> Bool { ["Other chats", "Atem", "Host:", "Group:", "Repo:", "Genie", "Agora-Build"].contains { text.contains($0) } }

    func testGuestsHearNoNamesOfTheUsers() async throws {
        guard case .start(let before, _, _, _, ["Atem"], _, nil) = link.sent[0] else { return XCTFail("a start") }
        for name in ["Other chats", "Atem", "Host: Genie", "Repo: Agora-Build/Portal"] { XCTAssertTrue(before.contains(name), "alone it knows them") }
        chat.context.group = "Release"
        link.answers = nil
        talk.addPeople()
        try await until("the room") { link.rooms.count == 1 }
        guard case .context(let told, _) = link.sent[link.sent.count - 2], case .room = link.sent.last else { return XCTFail("the room's voice AI starts with it: \(link.sent)") }
        XCTAssertTrue(told.hasPrefix("Agent: Claude\nChat: Portal\nStatus: Ready"))
        XCTAssertFalse(isPrivate(told))
        XCTAssertEqual(link.contexts.count, 1)
        link.heard(.room(channel: "r-1", hears: 1201))
        try await until("the link") { items.last == .invite(portal.link) }

        // The same for what it hears later, also once the last guest has left.
        portal.join(1301, "Tom")
        voice.passed(1301, false)
        talk.tick()
        try await until("Tom") { talk.guests.count == 1 }
        talk.remember([.init(user: "Is it tested?", voice: "Not yet.")])
        portal.leave(1301)
        voice.passed(1301, false)
        talk.tick()
        try await until("alone") { talk.guests.isEmpty }
        talk.remember([.init(user: "Is it done?", voice: "Yes.")])
        XCTAssertEqual(link.contexts.count, 3)
        XCTAssertTrue(link.contexts[1].contains("Is it tested?") && link.contexts[2].contains("Is it done?"))
        XCTAssertFalse(link.contexts.contains(where: isPrivate))
        XCTAssertEqual(call("a", .switchChat("Atem"), by: "Lee"), .error("with other people here, only the user’s hand switches"))
    }

    func testWithoutARoomItKnowsThemAgain() async throws {
        link.answers = { _ in [.error("agora_refused")] }
        talk.addPeople()
        try await until("refused") { items.last == .trouble("The voice AI couldn’t come along. Try again.") }
        XCTAssertEqual(link.contexts.map(isPrivate), [false, true])
        XCTAssertNil(call("a", .switchChat("Atem")))
        try await until("Atem") { talk.chatName == "Atem" }
    }

    func testGuestsHearNothingOfAnAgentTheTalkHasLeft() async throws {
        try await open(with: (1301, "Tom"))
        _ = call("a", .askAgent("Is a restore tested?"), by: "Tom")
        talk.sendCard()
        chat.deliveries["message-1"] = .delivered
        talk.refresh()
        talk.go(to: talk.others[0])
        try await until("Atem") { talk.chatName == "Atem" }
        let told = link.told
        chat.deliveries["message-1"] = .done("Not yet.")
        talk.refresh()
        XCTAssertEqual(link.told, told)
        XCTAssertEqual(items.last, .news("Claude in Portal answered: Not yet."), "the user still learns it")
    }

    func testASwitchFromBeforeTheRoomTellsNoNames() async throws {
        chats.isSlow = true
        XCTAssertNil(call("a", .switchChat("Atem")))
        try await open()
        try await until("opening") { chats.waiting != nil }
        chats.waiting?.resume()
        try await until("Atem") { talk.chatName == "Atem" }
        guard case .switched("Atem", let context)? = call("a", .unknown) else { return XCTFail("\(link.sent)") }
        XCTAssertTrue(context.hasPrefix("Agent: Codex\nChat: Atem\nStatus: Ready"))

        try await setUp()
        (chats.isSlow, chats.refuses) = (true, true)
        XCTAssertNil(call("a", .switchChat("Atem")))
        try await open()
        try await until("opening") { chats.waiting != nil }
        chats.waiting?.resume()
        try await until("not opened") { items.last == .trouble("Atem couldn’t be opened. Try again.") }
        XCTAssertEqual(call("a", .unknown), .error("The chat couldn’t be opened."))
    }

    func testInARoomNobodySwitchesByVoiceAndOnlyTheUserHangsUp() async throws {
        try await open(with: (1301, "Tom"))
        for name in ["Tom", "Lee"] {
            XCTAssertEqual(call("a \(name)", .switchChat("Atem"), by: name), .error("with other people here, only the user’s hand switches"))
        }
        XCTAssertEqual(call("b", .hangUp, by: "Tom"), .error("only the user can ask for that"))
        XCTAssertEqual(talk.chatName, "Portal")
        XCTAssertEqual(talk.activity, .listening)
    }

    func testHangingUpLeavesTheOthersInTheRoom() async throws {
        try await open(with: (1301, "Tom"))
        XCTAssertEqual(call("a", .hangUp, by: "Lee"), .leaving)
        XCTAssertEqual(talk.activity, .ending)
        speaks(true)
        speaks(false)
        XCTAssertEqual(talk.voiceAI, .gone("The voice AI left."))
        XCTAssertEqual(talk.state, .on)
        XCTAssertEqual(talk.activity, .talking)
        XCTAssertEqual(link.sent.last, .stop)
        try await until("the Portal knows") { portal.hears == nil }
        now += 20; talk.tick()
        XCTAssertEqual(talk.state, .on, "the goodbye is over")

        // It comes back to the agent the talk is about by then.
        talk.go(to: talk.others[0])
        try await until("Atem") { talk.chatName == "Atem" }
        talk.usesCanvas()
        talk.bringVoiceAIBack()
        try await until("asked") { if case .start(_, "Codex", "Atem", "en-US", [], true, .some) = link.sent.last { true } else { false } }
        XCTAssertEqual(portal.hears, 1201)
        link.heard(.started(.init(talk: "talk-2", appID: "", channel: "", uid: 0, token: "")))
        XCTAssertEqual(talk.activity, .listening)
        now += 9; talk.tick()
        XCTAssertEqual(talk.voiceAI, .here)
    }

    func testHangingUpWhileAChatOpens() async throws {
        chats.isSlow = true
        XCTAssertNil(call("a", .switchChat("Atem")))
        try await open(with: (1301, "Tom"))
        _ = call("b", .hangUp, by: "Lee")
        now += 3; talk.tick()
        XCTAssertEqual(talk.voiceAI, .gone("The voice AI left."))
        let sent = link.sent.count
        now += 10; talk.tick()
        XCTAssertEqual(link.sent.count, sent, "nobody waits for an answer")
        try await until("opening") { chats.waiting != nil }
        chats.waiting?.resume()
        try await until("Atem") { talk.chatName == "Atem" }
        XCTAssertEqual(talk.state, .on)
    }

    func testHangingUpAloneInARoomIsTheEnd() async throws {
        try await open()
        _ = call("a", .hangUp, by: "Lee")
        now += 3; talk.tick()
        XCTAssertEqual(talk.state, .over(""))
        await talk.finish()
        XCTAssertEqual(portal.asked.last, "end")
    }

    // MARK: The voice AI goes and comes

    func testTheOthersGoOnWithoutTheVoiceAI() async throws {
        try await open(with: (1401, "Mina"), (1301, "Tom"))
        try await letHear(tom)
        portal.ask(1401, true)
        try await beat(after: 5)
        try await until("the card") { wishes == ["Mina"] }
        link.heard(.ended("time_limit"))
        XCTAssertEqual(talk.state, .on)
        XCTAssertEqual(wishes, [])
        XCTAssertNil(talk.hears)
        try await until("the Portal knows") { portal.hears == nil }
        XCTAssertEqual(talk.voiceAI, .gone("The voice AI left after 30 minutes."))
        XCTAssertEqual(talk.activity, .talking)
        XCTAssertNotEqual(voice.did.last, "leave")
        let rooms = link.rooms.count, beats = portal.beats
        now += 600
        talk.tick()
        try await until("still in the room") { portal.beats > beats }
        talk.letHear(tom)
        talk.tick()
        XCTAssertEqual(link.rooms.count, rooms, "there is nobody to tell")
        XCTAssertNil(portal.hears)
        XCTAssertEqual(talk.state, .on)

        talk.bringVoiceAIBack()
        XCTAssertEqual(talk.voiceAI, .coming)
        try await until("asked") { if case .start(_, _, _, _, _, _, .some) = link.sent.last { true } else { false } }
        guard case .start(let about, "Claude", "Portal", "en-US", [], false, let room?) = link.sent.last else { return XCTFail("a start") }
        XCTAssertEqual(RoomLink.text(room), "r-1 1203 007v3 hears 1201: Lee 1201 owner, Mina 1401, Tom 1301", "it begins with the owner")
        XCTAssertFalse(about.contains("Other chats"))
        link.heard(.error("talk_daily_limit"))
        XCTAssertEqual(talk.voiceAI, .gone("You’ve used today’s discussions. Try again tomorrow."))
        talk.bringVoiceAIBack()
        try await until("asked again") { link.sent.filter { if case .start = $0 { true } else { false } }.count == 3 }
        link.heard(.started(.init(talk: "talk-2", appID: "", channel: "", uid: 0, token: "")))
        XCTAssertEqual(talk.voiceAI, .here)
        XCTAssertEqual(voice.did.filter { $0.hasPrefix("join") }.count, 1, "the app is in its channel already")
        link.heard(.room(channel: "r-1", hears: 1201))
        voice.passed(ai, true)
        XCTAssertEqual(wishes, ["Mina"], "she still waits")
        XCTAssertFalse(talk.isChanging)
        say("user", 1, "Welcome back")
        XCTAssertEqual(items.last, .user("Welcome back"))

        portal.refuse("voice")
        link.heard(.ended("failed"))
        talk.bringVoiceAIBack()
        try await until("no tokens") { talk.voiceAI == .gone("Agora.Build can’t be reached. Try again.") }
    }

    func testAQuietMinuteWithOthersEndsOnlyTheVoiceAI() async throws {
        try await open(with: (1301, "Tom"))
        now += 60
        talk.tick()
        XCTAssertEqual(link.told, ["[The user has been quiet]"])
        now += 20
        talk.tick()
        XCTAssertEqual(talk.voiceAI, .gone("The voice AI left because it was quiet."))
        XCTAssertEqual(link.sent.last, .stop)
        XCTAssertEqual(talk.state, .on)

        // Without anybody else nobody hears the user.
        portal.leave(1301)
        voice.passed(1301, false)
        talk.tick()
        try await until("alone") { talk.guests.isEmpty }
        talk.tick()
        XCTAssertEqual(talk.state, .on)
        now += 60
        talk.tick()
        XCTAssertEqual(talk.state, .over("The discussion ended because it was quiet."))
    }

    func testAloneInARoomTheVoiceAIsEndIsTheEnd() async throws {
        try await open()
        link.heard(.ended("time_limit"))
        XCTAssertEqual(talk.state, .over("A discussion ends after 30 minutes. Start another one to go on."))
        await talk.finish()
        XCTAssertEqual(portal.asked.last, "end")
    }

    func testEndIsForEverybody() async throws {
        try await open(with: (1301, "Tom"))
        await talk.finish()
        XCTAssertEqual(talk.state, .over(""))
        XCTAssertEqual(portal.asked.last, "end")
        XCTAssertEqual(voice.did.last, "leave")
        XCTAssertFalse(items.contains { if case .invite = $0 { true } else { false } })
        portal.join(1401, "Mina")
        let beats = portal.beats
        now += 60
        talk.tick()
        XCTAssertEqual(portal.beats, beats)
    }

    func testWhatThePhonesPanelIsGiven() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "talk-state", withExtension: "json", subdirectory: "Fixtures"))
        let states = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]]).map { $0 as NSDictionary }
        talk.addPeople()
        XCTAssertEqual(talk.presentation as NSDictionary, states[4])
        try await open(with: (1401, "Mina"), (1301, "Tom"))
        link.answers = nil
        talk.letHear(tom)
        XCTAssertEqual(talk.presentation as NSDictionary, states[7])
        try await until("told") { link.rooms.last?.contains("hears 1301") == true }
        link.heard(.room(channel: "r-1", hears: 1301))
        voice.passed(ai, true)
        say("user", 1, "Can Claude move it?")
        _ = call("a", .showMessage("Move it under the button."), by: "Tom")
        portal.ask(1401, true)
        try await beat(after: 5)
        try await until("the card") { wishes == ["Mina"] }
        XCTAssertEqual(talk.presentation as NSDictionary, states[5])
        link.heard(.ended("time_limit"))
        XCTAssertEqual(talk.presentation as NSDictionary, states[6])
        talk.bringVoiceAIBack()
        XCTAssertEqual(talk.presentation["voiceAI"] as? String, "coming")
    }
}
