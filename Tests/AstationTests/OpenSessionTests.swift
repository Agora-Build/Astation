import AstationRemote
import SwiftUI
import XCTest
@testable import Menubar

/// A session with no Portal, no microphone, no engine and no Signaling.
@MainActor
final class MadeUpSession {
    final class Voice: RemoteSessionVoice, SessionPictures {
        var received: (UInt32, Data) -> Void = { _, _ in }, failed: (String) -> Void = { _ in }
        var passed: (UInt32, Bool) -> Void = { _, _ in }, joined: () -> Void = {}
        var spoke: (Set<UInt32>) -> Void = { _ in }, ownSpoke: (Bool) -> Void = { _ in }, showed: (UInt32, Bool) -> Void = { _, _ in }
        var lostMicrophone: ((String) -> Void)?
        var hearsVoiceAI = true
        let own: CALayer = CALayer(), theirs = NSView()
        private(set) var did: [String] = []

        func join(_ started: RemoteTalkReply.Started) { XCTFail("a session has no talk of the Station's") }
        func move(to place: RemoteTalkReply.Started, hearing uids: Set<UInt32>) { did.append("move to \(place.channel) as \(place.uid)") }
        func hear(_ uids: Set<UInt32>) {}
        func watch(_ uids: Set<UInt32>) {}
        func renew(_ token: String) {}
        func setMuted(_ muted: Bool) { did.append(muted ? "mute" : "unmute") }
        func leave() { did.append("leave") }
        func share(_ place: TalkScreen.Place, stopped: @escaping () -> Void) async throws { did.append("share \(place)") }
        func stopSharing() { did.append("share nothing") }
        func picture(of uid: UInt32) -> NSView? { theirs }
    }

    /// The Portal with one room at most.
    final class Portal: AccountOIDCHTTP, @unchecked Sendable {
        struct Person { let uid: Int, name: String, isOwner: Bool }
        private let lock = NSLock()
        private var room: (id: String, voiceAI: Bool, canvas: Bool, people: [Person], keeper: Int?)?
        private var made = 0, epoch = 1, calls: [String] = [], refusal: (Int, String)?
        /// This device's uid.
        private var me = 1201
        private var hasAccount = false
        /// Whom the voice AI hears, and who asked for it.
        private var heard: Int?, asking: Set<Int> = []
        func hear(_ uid: Int?) { lock.withLock { heard = uid; if let uid { asking.remove(uid) } } }
        func ask(_ uid: Int, _ asks: Bool) { lock.withLock { if asks { asking.insert(uid) } else { stop(uid) } } }
        private func stop(_ uid: Int) { asking.remove(uid); if heard == uid { heard = nil } }
        /// A request came with the account, though not as its owner.
        var showedAccount: Bool { lock.withLock { hasAccount } }
        func draw(together: Bool) { lock.withLock { room?.canvas = together } }

        var asked: [String] { lock.withLock { calls } }
        var isOpen: Bool { lock.withLock { room != nil } }
        func refuse(_ status: Int, _ body: String) { lock.withLock { refusal = (status, body) } }
        func allow() { lock.withLock { refusal = nil } }
        func come(_ uid: Int, _ name: String, isOwner: Bool = false) { lock.withLock { room?.people.append(.init(uid: uid, name: name, isOwner: isOwner)) } }
        func go(_ uid: Int) { lock.withLock { room?.people.removeAll { $0.uid == uid } } }
        func keep(_ uid: Int?) { lock.withLock { room?.keeper = uid } }
        /// One that another device of the user's has open.
        func open(voiceAI: Bool = false, _ people: [Person], keeper: Int?, as me: Int) {
            lock.withLock { (room, self.me, heard, asking) = (("d0", voiceAI, true, people, keeper), me, voiceAI ? people.first?.uid : nil, []) }
        }

        func send(_ request: URLRequest) async throws -> (Data, Int) {
            try lock.withLock {
                let path = request.url!.path.replacingOccurrences(of: "/api/v1/stoa/discussions", with: ""), call = "\(request.httpMethod!) \(path)"
                calls.append(call)
                let isGuest = path == "/join" || request.value(forHTTPHeaderField: "X-Stoa-Guest") == "guest-secret"
                if isGuest, request.value(forHTTPHeaderField: "Authorization") != nil { hasAccount = true }
                if let refusal { return (Data(refusal.1.utf8), refusal.0) }
                func answer(_ fields: [String: Any]) throws -> (Data, Int) { (try JSONSerialization.data(withJSONObject: fields), 200) }
                switch (request.httpMethod, path.split(separator: "/").last) {
                case ("GET", _):
                    return try answer(["room": room.map { ["id": $0.id, "voiceAI": $0.voiceAI, "linkOn": true, "canvas": $0.canvas, "createdAt": 1, "people": $0.people.count] as [String: Any] } ?? NSNull()])
                case ("POST", nil):
                    made += 1
                    let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
                    XCTAssertEqual(Array(body.keys), ["voiceAI"])
                    (room, me) = (("d\(made)", body["voiceAI"] as! Bool, true, [], nil), 1201)
                    return try answer(["id": "d\(made)", "link": "https://agora.build/stoa/j/q8ZtV4mKx7bN2", "linkOn": true])
                case ("PUT", "link"):
                    let isOn = (try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any])["on"] as! Bool
                    return try answer(["link": isOn ? "https://agora.build/stoa/j/new" : NSNull(), "linkOn": isOn])
                case (_, "end"): room = nil; return try answer([:])
                case (_, "leave"): room?.people.removeAll { $0.uid == me }; return try answer([:])
                case (_, "enter"):
                    if room?.people.contains(where: { $0.uid == me }) == false { room?.people.append(.init(uid: me, name: "Lee", isOwner: true)) }
                    if room?.keeper == nil { room?.keeper = me }
                case (_, "join"):
                    let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
                    me = 1302
                    room?.people.append(.init(uid: me, name: body["name"] as! String, isOwner: false))
                case ("PUT", let uid?) where path.contains("/people/"):
                    let asks = (try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any])["asks"] as! Bool
                    if asks { asking.insert(Int(uid)!) } else { stop(Int(uid)!) }
                    return (Data(), 204)
                case ("DELETE", let uid?): room?.people.removeAll { String($0.uid) == uid }; return try answer(["link": "https://agora.build/stoa/j/new", "linkOn": true])
                default: break
                }
                guard let room else { return (Data(#"{"error":"over","code":"ended"}"#.utf8), 410) }
                return try answer(["guestToken": "guest-secret", "id": room.id, "lease": "l1", "epoch": epoch, "appId": "room-app", "channel": "r-1", "linkOn": true, "voiceAI": room.voiceAI, "me": ["uid": me, "token": "007m"],
                    "voice": room.voiceAI ? 1203 : NSNull(), "hears": heard ?? NSNull(),
                    "people": room.people.map { ["uid": $0.uid, "name": $0.name, "role": $0.isOwner ? "owner" : "guest", "asks": asking.contains($0.uid)] as [String: Any] },
                    "canvas": room.canvas, "live": room.canvas ? ["channel": "c-1", "key": "key", "token": "007c", "keeper": room.keeper ?? NSNull()] as [String: Any] : NSNull()])
            }
        }
    }

    let portal = Portal(), signaling = MadeUpSignaling(), store = EarlierMessages()
    private(set) var voices: [Voice] = []
    var refusal: String?, windows: [TalkScreen.Window] = []
    var voice: Voice { voices.last! }
    private let suite = "open-session-\(UUID())"
    private(set) lazy var defaults = UserDefaults(suiteName: suite)!

    init() { store.use(account: "owner") }
    deinit { UserDefaults.standard.removePersistentDomain(forName: suite) }

    func open() -> OpenSession {
        OpenSession(.init(refusal: { self.refusal }, portal: { try RemoteRoomHTTP(origin: "https://agora.build", http: self.portal) { "portal-access" } },
            guestPortal: { try RemoteRoomHTTP(guestAt: "https://agora.build", http: self.portal) },
            voice: {
                self.voices.append(Voice())
                return self.voice
            }, wire: { self.signaling.wire() }, store: store,
            mac: .init(isAllowed: { true }, windows: { self.windows }, isOpen: { id in self.windows.contains { $0.id == id } }), defaults: defaults))
    }
}

@MainActor
final class OpenSessionTests: XCTestCase {
    private var made: MadeUpSession!, open: OpenSession!, shown: [Bool] = [], questions: [OpenSession.Question] = [], answer = OpenSession.Answer.end
    private var net: MadeUpSignaling { made.signaling }

    override func setUp() async throws {
        made = MadeUpSession()
        (open, shown, questions, answer) = (made.open(), [], [], .end)
        open.showWindow = { [unowned self] in shown.append($0) }
        open.ask = { [unowned self] question, then in questions.append(question); then(answer) }
    }

    private func until(_ what: String, _ isSo: () -> Bool) async throws {
        for _ in 0..<500 where !isSo() { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(isSo(), what)
    }

    private var session: RemoteSession { if case .session(let session)? = open.page { session } else { fatalError("no session") } }
    private var isOn: Bool { if case .session(let session)? = open.page { session.state == .on && session.live != nil } else { false } }
    private var refused: String? { if case .refused(let why)? = open.page { why } else { nil } }

    /// Beats, as if everybody's coming and going were heard at once.
    private func look() async throws {
        let before = made.portal.asked.count
        made.voice.passed(1, true)
        try await until("a beat") { self.made.portal.asked.count > before }
        try await Task.sleep(for: .milliseconds(20))
    }

    private func start() async throws {
        open.new()
        try await until("in") { self.isOn }
        net.run(1)
    }

    private func follower(_ uid: UInt32, owners: Set<UInt32> = [1201]) -> CanvasFollower {
        let one = CanvasFollower(.init(appID: "room-app", uid: uid, channel: "c-1", key: "key", token: "t", keeper: 1201, owners: owners), line: net.wire(), now: { [net] in net.now })
        net.run(1)
        return one
    }

    func testANewOne() async throws {
        try await start()
        XCTAssertEqual(made.portal.asked, ["GET ", "POST ", "POST /d1/enter"])
        XCTAssertEqual(shown, [true])
        XCTAssertEqual(made.voice.did.first, "move to r-1 as 1201")
        XCTAssertFalse(made.voice.hearsVoiceAI)
        XCTAssertEqual(open.stage, .faces)
        XCTAssertTrue(open.isRunning)

        open.invite()
        XCTAssertTrue(open.isInviting)
        XCTAssertEqual(session.link, "https://agora.build/stoa/j/q8ZtV4mKx7bN2")
        open.turnLinkOff()
        XCTAssertFalse(open.isInviting)
        try await until("off") { self.session.link == nil }

        // The menu again only shows it.
        open.new()
        XCTAssertEqual(shown, [true, true])
        XCTAssertEqual(made.portal.asked.filter { $0 == "GET " }.count, 1)

        // Nobody is in it and nothing is drawn, so there is nothing to ask.
        open.end()
        XCTAssertEqual(questions.count, 0)
        XCTAssertNil(open.page)
        XCTAssertEqual(shown, [true, true, false])
        XCTAssertEqual(made.voice.did.last, "leave")
        try await until("ended") { !self.made.portal.isOpen }
    }

    func testTheCanvasIsEverybodysFromTheStart() async throws {
        try await start()
        XCTAssertTrue(net.sent.contains { if case .canvas(_, 1, 1, .some) = $0 { true } else { false } })
        made.portal.come(1301, "Mina")
        try await look()
        let mina = follower(1301)
        XCTAssertEqual(mina.sheet?.things.count, 0)
        XCTAssertFalse(open.canvas.isWaiting)

        open.canvas.press(.box)
        net.run(1)
        let own = try XCTUnwrap(mina.sheet?.things.first)
        XCTAssertTrue(own.id.hasPrefix("o1201-"), own.id)
        XCTAssertEqual(own.by, .owner)
        var sheet = mina.sheet!
        _ = sheet.draw([["do": "add", "id": "1301-a", "kind": "circle", "x": 40, "y": 40, "w": 80, "h": 60]], by: .guest(1301), at: 5)
        mina.change(to: sheet)
        net.run(1)
        XCTAssertEqual(open.canvas.canvas.things.map(\.by), [.owner, .guest(1301)])
        XCTAssertEqual(open.shared.newest, [.guest(1301): "1301-a"])
        XCTAssertEqual(made.store.canvas(in: .init(host: "session", session: "d1")).things.count, 2, "for a restart")

        // It says what goes away.
        answer = .stay
        open.end()
        XCTAssertEqual(questions.map(\.title), ["End the session for everybody?"])
        XCTAssertEqual(questions[0].text, "The canvas goes away with it. You can save it as a picture first.")
        XCTAssertFalse(questions[0].canLeave)
        XCTAssertTrue(open.isRunning)
        answer = .end
        open.end()
        net.run(1)
        XCTAssertNil(mina.sheet)
        XCTAssertEqual(made.store.canvas(in: .init(host: "session", session: "d1")), ChatCanvas())
        try await until("ended") { !self.made.portal.isOpen }
        // The next one starts empty.
        try await start()
        XCTAssertEqual(session.id, "d2")
        XCTAssertEqual(open.canvas.canvas.things, [])
    }

    func testOneThatIsOpenAlready() async throws {
        made.portal.open([.init(uid: 1202, name: "Lee", isOwner: true), .init(uid: 1301, name: "Mina", isOwner: false)], keeper: 1202, as: 1201)
        open.new()
        try await until("there") { if case .there = self.open.page { true } else { false } }
        guard case .there(let there) = open.page else { return }
        XCTAssertEqual(there.people, 2)
        open.goIn(there)
        try await until("in") { self.isOn }
        XCTAssertEqual(session.others.map(\.name), ["Lee", "Mina"])
        XCTAssertNil(session.link, "one that was made elsewhere can’t be shown")
        XCTAssertTrue(open.canvas.isWaiting, "it isn’t here yet")

        // The other device keeps the canvas, with the larger text of a phone.
        var sheet = CanvasSheet(things: [], height: 1400, text: 40)
        let place = RemoteRoomLive(appID: "room-app", uid: 1202, channel: "c-1", key: "key", token: "t", keeper: 1202, owners: [1201, 1202])
        let phone = CanvasKeeper(place, line: net.wire(), sheet: { sheet }, draw: { sheet.draw($0, by: $1, at: nil) }, now: { [net] in net.now })
        _ = sheet.draw([["do": "add", "id": "1", "kind": "words", "x": 40, "y": 40, "words": "Hi"]], by: .owner, at: nil)
        phone.changed(by: .owner)
        net.run(2)
        XCTAssertFalse(open.canvas.isWaiting)
        XCTAssertEqual(open.canvas.sheet.height, 1400)
        XCTAssertEqual(open.canvas.sheet.text, 40)

        // As the owner, with IDs of its own. Its own steps go back.
        open.canvas.press(.box)
        net.run(1)
        XCTAssertEqual(sheet.things.count, 2)
        XCTAssertTrue(sheet.things[1].id.hasPrefix("o1201-"))
        XCTAssertEqual(sheet.things[1].w, CanvasSheet.tenth(180 * 40 / 22))
        XCTAssertNotNil(open.canvas.canvas.things[1].at, "when it was drawn stays known here")
        open.canvas.stepBack()
        net.run(1)
        XCTAssertEqual(sheet.things.map(\.id), ["1"])
        open.canvas.stepForward()
        open.canvas.remove(["1"])
        net.run(1)
        XCTAssertEqual(sheet.things.count, 1)

        // Nobody keeps it for a moment.
        made.portal.go(1202)
        made.portal.keep(nil)
        try await look()
        XCTAssertTrue(open.canvas.isWaiting)
        XCTAssertEqual(open.canvas.canvas.things.count, 1, "what is there stays in sight")

        // Then this Mac does.
        made.portal.keep(1201)
        try await look()
        net.run(1)
        XCTAssertFalse(open.canvas.isWaiting)
        XCTAssertEqual(open.canvas.sheet.text, 40)
        let mina = CanvasFollower(.init(appID: "room-app", uid: 1301, channel: "c-1", key: "key", token: "t", keeper: 1201, owners: [1201]), line: net.wire(), now: { [net] in net.now })
        try await until("the keeper answers once a second") { self.net.run(1); return mina.sheet != nil }
        XCTAssertEqual(mina.sheet?.things.map(\.kind), [.box])
        XCTAssertEqual(mina.sheet?.height, 1400)
        XCTAssertGreaterThan(try XCTUnwrap(mina.last), try XCTUnwrap(net.sent.compactMap { if case .drawn(let v, _, _, _) = $0 { v } else { nil } }.max()))
        withExtendedLifetime(phone) {}
    }

    func testTheOtherDeviceGoesOn() async throws {
        made.portal.open([.init(uid: 1202, name: "Lee", isOwner: true)], keeper: 1202, as: 1201)
        open.new()
        try await until("there") { if case .there = self.open.page { true } else { false } }
        guard case .there(let there) = open.page else { return }
        open.goIn(there)
        try await until("in") { self.isOn }
        answer = .leave
        open.end()
        XCTAssertTrue(questions[0].canLeave)
        XCTAssertNil(open.page)
        try await until("left") { self.made.portal.asked.last == "POST /d0/leave" }
        XCTAssertTrue(made.portal.isOpen)

        // Or it ends there, and a new one starts here.
        open.endAndMakeNew(there)
        try await until("in") { self.isOn }
        XCTAssertEqual(session.id, "d1")
        await open.finish(within: .seconds(2))
        XCTAssertFalse(made.portal.isOpen)
        XCTAssertNil(open.page)
    }

    func testWhyThereIsNone() async throws {
        made.refusal = "Leave the voice channel first."
        open.new()
        XCTAssertEqual(refused, "Leave the voice channel first.")
        made.refusal = nil
        made.portal.open(voiceAI: true, [], keeper: nil, as: 1201)
        open.new()
        try await until("refused") { self.refused != nil }
        XCTAssertEqual(refused, "You already have a session or a discussion with other people. End it there, or try again in 5 minutes.")
        made.portal.refuse(403, #"{"error":"no","code":"insufficient_scope"}"#)
        open.new()
        try await until("refused") { self.refused != nil }
        XCTAssertEqual(refused, "Sign in to Agora.Build again. Sessions need one more permission.")
        XCTAssertEqual(made.voices.count, 0)
        // Closed while it asks, nothing comes of it.
        made.portal.allow()
        open.new()
        open.end()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(open.page)
    }

    func testAScreenComesIntoSight() async throws {
        open.wholeScreen = { .display(1, bar: 8) }
        try await start()
        made.windows = [.init(id: 7, title: "Notes", app: "Notes", isOwn: false, layer: 0, size: CGSize(width: 500, height: 400)),
            .init(id: 8, title: "Session", app: "Astation", isOwn: true, layer: 0, size: CGSize(width: 845, height: 730))]
        open.chooseScreen()
        let screen = try XCTUnwrap(open.screen)
        try await until("the list") { screen.list != nil }
        XCTAssertEqual(screen.list?.map(\.title), ["Notes", "Whole screen"], "not the session’s own window")
        screen.share(screen.list![0])
        XCTAssertEqual(open.stage, .screen)
        try await until("shared") { self.made.voice.did.last == "share window(7)" }
        open.toggle(.canvas)
        XCTAssertEqual(open.stage, .canvas)
        open.toggle(.screen)
        screen.stop()
        XCTAssertEqual(open.stage, .faces)
        open.toggle(.canvas)
        made.voice.showed(1202, true)
        XCTAssertEqual(open.stage, .screen)
        made.voice.showed(1202, false)
        XCTAssertEqual(open.stage, .faces)
        open.toggle(.canvas)
        open.toggle(.canvas)
        XCTAssertEqual(open.stage, .faces)
        XCTAssertEqual(made.voice.did.filter { $0.hasPrefix("share") }, ["share window(7)", "share nothing"])
    }

    private var isJoining: Bool { if case .join? = open.page { true } else { false } }

    private func say(_ who: String, _ turn: Int, _ text: String, from uid: UInt32) {
        let json = try! JSONSerialization.data(withJSONObject: ["object": "\(who).transcription", "turn_id": turn, "text": text, "send_ts": turn])
        made.voice.received(uid, Data("m\(uid)-\(turn)-\(who)|1|1|\(json.base64EncodedString())".utf8))
    }

    /// Mina joins Lee's discussion, where Tom is already.
    private func join(voiceAI: Bool = true) async throws {
        made.portal.open(voiceAI: voiceAI, [.init(uid: 1201, name: "Lee", isOwner: true), .init(uid: 1301, name: "Tom", isOwner: false)], keeper: 1201, as: 1302)
        open.join("astation://stoa/j/q8ZtV4mKx7bN2")
        open.form.name = " Mina "
        open.goIn()
        try await until("in") { self.session.state == .on }
    }

    /// Lee's device.
    private final class Lee {
        var sheet = CanvasSheet(things: [], height: 640)
        private(set) var keeper: CanvasKeeper!
        init(_ net: MadeUpSignaling) {
            _ = sheet.draw([["do": "add", "id": "1", "kind": "box", "x": 100, "y": 100, "w": 200, "h": 200]], by: .owner, at: nil)
            _ = sheet.draw([["do": "add", "id": "1301-a", "kind": "circle", "x": 500, "y": 100, "w": 100, "h": 100]], by: .guest(1301), at: 5)
            keeper = CanvasKeeper(.init(appID: "room-app", uid: 1201, channel: "c-1", key: "key", token: "t", keeper: 1201, owners: [1201]), line: net.wire(),
                sheet: { [unowned self] in sheet }, draw: { [unowned self] in sheet.draw($0, by: $1, at: nil) }, now: { net.now })
        }
    }

    func testAGuest() async throws {
        made.portal.draw(together: false)
        try await join()
        XCTAssertEqual(shown, [true])
        XCTAssertEqual(made.defaults.string(forKey: "AstationSessionName"), "Mina", "for the next time")
        XCTAssertTrue(made.voice.hearsVoiceAI)
        XCTAssertEqual(session.others.map(\.name), ["Lee", "Tom"])
        say("user", 1, "Can it be wider?", from: 1203)
        say("assistant", 1, "Yes. Lee decides.", from: 1203)
        XCTAssertEqual(session.words.map(\.by), [.person("Lee"), .voiceAI])

        // It follows Lee's canvas, with a pen of its own.
        try await until("the login") { self.session.live != nil }
        XCTAssertEqual(open.canvas.shownInk, .orange, "Tom has the first colour")
        XCTAssertEqual(open.canvas.pens, [.orange, .black, .red, .blue, .green])
        let lee = Lee(net)
        net.run(2)
        XCTAssertEqual(open.canvas.canvas.things.map(\.id), ["1", "1301-a"])
        open.toggle(.canvas)
        open.canvas.press(.box)
        net.run(1)
        let own = try XCTUnwrap(lee.sheet.things.last)
        XCTAssertTrue(own.id.hasPrefix("1302-"), own.id)
        XCTAssertEqual(own.by, .guest(1302))
        XCTAssertEqual(own.ink, .orange)
        XCTAssertEqual(made.store.canvas(in: .init(host: "session", session: "d0")), ChatCanvas(), "nothing of it is kept on this Mac")

        // Only their own things.
        XCTAssertEqual(open.canvas.canvas.things.filter(open.canvas.mayChange).map(\.id), [own.id])
        open.canvas.remove(["1", own.id])
        net.run(1)
        XCTAssertEqual(lee.sheet.things.map(\.id), ["1", "1301-a"])
        XCTAssertEqual(open.canvas.canvas.things.map(\.id), ["1", "1301-a"], "what isn’t allowed comes back")
        open.canvas.stepBack()
        net.run(1)
        XCTAssertEqual(lee.sheet.things.count, 3)

        // Lee draws alone again, and takes everything along.
        lee.keeper.end()
        net.run(1)
        XCTAssertEqual(open.canvas.canvas.things, [])
        XCTAssertTrue(open.canvas.isWaiting)
        made.portal.draw(together: false)
        try await look()
        try await until("no canvas") { self.session.live == nil }
        XCTAssertEqual(open.stage, .faces)

        // Lee's device is away.
        made.portal.draw(together: true)
        made.portal.keep(nil)
        made.portal.go(1201)
        try await look()
        try await until("the login") { self.session.live != nil }
        XCTAssertEqual(session.owner, "Lee")
        XCTAssertTrue(open.canvas.isWaiting)

        open.end()
        XCTAssertEqual(questions.count, 0, "the others go on")
        XCTAssertNil(open.page)
        try await until("left") { self.made.portal.asked.last == "POST /d0/leave" }
        XCTAssertTrue(made.portal.isOpen)
        XCTAssertFalse(made.portal.showedAccount)
    }

    func testGettingIn() async throws {
        XCTAssertEqual(open.form.name, NSFullUserName())
        open.join()
        XCTAssertTrue(isJoining)
        open.goIn()
        XCTAssertTrue(isJoining, "without a link there is nothing to ask")
        open.join("https://agora.build/stoa/j/q8ZtV4mKx7bN2")
        XCTAssertEqual(open.form.token, "q8ZtV4mKx7bN2")
        open.form.name = "  "
        open.goIn()
        XCTAssertEqual(made.portal.asked, [], "nor without a name")
        open.form.name = String(repeating: "é", count: 50)
        XCTAssertEqual(open.form.shortName.unicodeScalars.count, 40)
        open.form.name = "Mina"
        made.refusal = "Leave the voice channel first."
        open.goIn()
        XCTAssertEqual(open.form.problem, "Leave the voice channel first.")
        made.refusal = nil
        open.form.hasMicrophone = false
        for (status, body, why) in [(404, #"{"code":"link_off"}"#, "This link doesn’t work any more. Ask for a new one."), (409, #"{"code":"full"}"#, "The session is full. Up to 8 people can be in it."),
                                    (400, #"{"code":"name"}"#, "Choose another name."), (410, #"{"code":"ended"}"#, "The session ended.")] {
            made.portal.refuse(status, body)
            open.goIn()
            try await until(why) { self.isJoining && self.open.form.problem == why }
            XCTAssertEqual(open.form.link, "https://agora.build/stoa/j/q8ZtV4mKx7bN2", "to try again")
            XCTAssertFalse(made.voice.did.contains { $0.hasPrefix("move") })
        }
        made.portal.allow()
        try await join(voiceAI: false)
        XCTAssertTrue(session.isMuted)
        XCTAssertEqual(made.voice.did.first, "mute", "the microphone was never on")
        XCTAssertNil(open.form.problem)

        // Another link while this one runs.
        open.join("https://agora.build/stoa/j/another-one")
        XCTAssertEqual(open.notice, "You’re in a session already. Leave it first, then open the link again.")
        XCTAssertTrue(open.isRunning)
        open.join()

        // The canvas of a session without an agent goes with it, and can be saved then.
        let lee = Lee(net)
        net.run(2)
        lee.keeper.end()
        net.run(1)
        XCTAssertEqual(open.canvas.canvas.things.count, 2)
        made.portal.refuse(410, #"{"code":"taken_out"}"#)
        made.voice.passed(1, true)
        try await until("out") { self.session.isOver }
        XCTAssertEqual(session.state, .over("You were taken out of the session."))
        XCTAssertEqual(open.canvas.canvas.things.count, 2)
        XCTAssertEqual(shown.last, true, "it stays with its reason")
    }

    func testItsEndSaysWhy() async throws {
        try await start()
        open.canvas.press(.circle)
        made.portal.refuse(410, #"{"error":"over","code":"lost"}"#)
        made.voice.passed(1, true)
        try await until("over") { self.session.isOver }
        XCTAssertEqual(session.state, .over("The connection to the session was lost."))
        XCTAssertFalse(open.isRunning)
        XCTAssertEqual(shown, [true], "it stays with its reason")
        XCTAssertEqual(open.canvas.canvas.things.count, 1, "to save as a picture")
        XCTAssertEqual(made.store.canvas(in: .init(host: "session", session: "d1")).things.count, 1, "this Mac may come back")

        // The session itself still runs.
        made.portal.allow()
        open.new()
        try await until("there") { if case .there = self.open.page { true } else { false } }
        guard case .there(let there) = open.page else { return }
        open.goIn(there)
        try await until("in") { self.isOn }
        XCTAssertEqual(open.canvas.canvas.things.map(\.kind), [.circle])
        made.portal.refuse(410, #"{"error":"over","code":"ended","reason":"owner_left"}"#)
        made.voice.passed(1, true)
        try await until("over") { self.session.isOver }
        XCTAssertEqual(session.state, .over("The session ended."))
        XCTAssertEqual(made.store.canvas(in: .init(host: "session", session: "d1")), ChatCanvas())
        open.end()
        XCTAssertEqual(shown.last, false)
    }
}
