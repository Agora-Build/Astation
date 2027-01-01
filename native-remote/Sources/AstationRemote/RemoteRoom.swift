import Foundation

/// A voice that can also go into a room with other people.
@MainActor public protocol RemoteRoomVoice: RemoteTalkVoice {
    /// Somebody came into the channel, or left it.
    var passed: (UInt32, Bool) -> Void { get set }
    /// Of the others, those who speak now.
    var spoke: (Set<UInt32>) -> Void { get set }
    /// This person speaks, or not any more.
    var ownSpoke: (Bool) -> Void { get set }
    /// Leaves the channel it is in for the room's. The microphone stays as muted as it is.
    func move(to place: RemoteTalkReply.Started, hearing uids: Set<UInt32>)
    /// Only these, never everybody who is in the channel.
    func hear(_ uids: Set<UInt32>)
    func renew(_ token: String)
}

/// Where the canvas of a session is: a channel of Agora's Signaling, and this device's login there.
public struct RemoteRoomLive: Equatable, Sendable {
    public let appID: String
    public let uid: UInt32
    public let channel: String
    /// The messages are encrypted with it.
    public let key: String
    public var token: String
    /// The owner's device that keeps the canvas. Nil while none is in.
    public var keeper: UInt32?
    /// Everybody else is a guest.
    public var owners: Set<UInt32>

    public init(appID: String, uid: UInt32, channel: String, key: String, token: String, keeper: UInt32?, owners: Set<UInt32>) {
        (self.appID, self.uid, self.channel, self.key, self.token, self.keeper, self.owners) = (appID, uid, channel, key, token, keeper, owners)
    }
}

/// A room at the Portal, for a device in it: who is there, the link, and whom the one voice AI hears. What must happen
/// again and again hangs on `tick`.
@MainActor
final class RemoteRoom {
    typealias Person = RemoteRoomHTTP.Entry.Person
    enum Event: Equatable {
        case joined([String]), left([String])
        /// In the room's channel from now on, or in its next one. Turns are counted anew there.
        case moved
        /// The voice AI came into the channel, and counts its turns anew.
        case voiceCame
        /// The owner's voice AI hears somebody else, or is changing to them.
        case hears
        /// The owner's answer to this guest.
        case notNow
        case over(RemoteRoomError)
        case trouble(String)
        /// Others are there than before, or want something else.
        case people
        /// Everybody has the canvas from now on, or nobody else any more, or `live` is a new one.
        case canvas
    }

    static let beatEvery: TimeInterval = 20, beatAgain: TimeInterval = 5
    /// After that long without a beat the Portal has given this device up.
    static let lease: TimeInterval = 60
    /// New tokens are there this long before the old ones end.
    static let tokensEnd: TimeInterval = 180
    static let endAgain: [Duration?] = [.seconds(1), .seconds(3), nil]
    /// This long before the end, the answer with the new one was lost.
    static let tokenLost: TimeInterval = 120

    var heard: (Event) -> Void = { _ in }
    private(set) var entry: RemoteRoomHTTP.Entry? {
        didSet {
            guard let me = entry?.me, me.token != nil, let ends = me.expiresAt else { return }
            let asks = Date(timeIntervalSince1970: Double(ends) / 1000 - Self.tokenLost)
            // For a token that has just come it can't be that late: this device's clock is wrong.
            renewAt = asks > now() ? asks : nil
        }
    }
    private var renewAt: Date?
    /// Nil while nobody new can join. The Portal can't give the same one again.
    private(set) var link: String?
    /// The app's voice is in the room.
    private(set) var isIn = false
    /// While everybody draws on the canvas.
    private(set) var live: RemoteRoomLive?
    /// The owner wants the canvas for themselves, whatever the Portal still says.
    private var isAlone = false
    /// The Portal doesn't know that yet.
    private var nextAlone: Date?

    private var portal: RemoteRoomHTTP
    private let voice: RemoteRoomVoice
    /// Tells the Station whom the voice AI hears.
    private let tell: (RemoteTalkRequest.Room) -> Void
    private let now: () -> Date
    private var id: String?
    private var isOver = false, isEnded = false
    private var last: Task<Void, Never>?
    private var nextBeat = Date.distantPast, lastBeat = Date.distantPast
    private var isBeating = false

    /// The owner's voice AI is in the room. A guest's app never says so.
    private(set) var isHere = false
    /// Whom it shall hear.
    private(set) var hears: UInt32 = 0
    /// Whom it hears, as the Station says.
    private var listensTo: UInt32?
    /// Whom the Portal named last.
    private var named: UInt32?
    /// What the Station knows, and until when the voice AI's token is good.
    private var told: (room: RemoteTalkRequest.Room, until: Date)?
    /// The Station hasn't answered that yet.
    private var isWaiting = false
    private var nextVoice = Date.distantPast
    private var isNaming = false, wasRefused = false
    private var answer: CheckedContinuation<Void, Error>?
    /// Those whom "Not Now" is on its way to.
    private var refusing: Set<UInt32> = []
    /// Whose words the voice AI writes down: the person it heard as it came. A late one is still theirs.
    private(set) var wordsOf: Person?
    /// It came since the last beat, and the Portal may know better.
    private var isNew = false

    init(portal: RemoteRoomHTTP, voice: RemoteRoomVoice, now: @escaping () -> Date, tell: @escaping (RemoteTalkRequest.Room) -> Void) {
        (self.portal, self.voice, self.now, self.tell) = (portal, voice, now, tell)
    }

    var me: Person? { entry.flatMap { entry in entry.people.first { $0.uid == entry.me.uid } } }
    var guests: [Person] { entry?.people.filter { $0.role == .guest } ?? [] }
    func isVoice(_ uid: UInt32) -> Bool { uid == entry?.voice }
    private func person(_ uid: UInt32?) -> Person? { entry?.people.first { $0.uid == uid } }

    // MARK: In and out

    /// Makes the room and takes the voice AI and the app's voice there. When something fails, there is no room.
    func open() async throws {
        do {
            try await make(voiceAI: true)
            let room = try await voiceComes()
            try still()
            // The voice AI goes first, and what is said meanwhile is still heard in the old channel.
            try await withCheckedThrowingContinuation { answer = $0; tell(room) }
            try still()
            begin()
        } catch {
            (entry, link, isHere) = (nil, nil, false)
            await end()
            throw error
        }
    }

    /// A new one. The app's voice goes there with `begin`.
    func make(voiceAI: Bool) async throws {
        let made = try await portal.create(voiceAI: voiceAI)
        id = made.id
        try still()
        try await enter(made.id)
        link = made.link
    }

    /// One that is there already.
    func enter(_ id: String) async throws {
        self.id = id
        entry = try await portal.enter(id)
        (lastBeat, nextBeat) = (now(), now() + Self.beatEvery)
        try still()
    }

    /// Somebody else's, as a guest.
    func join(_ token: String, name: String) async throws {
        let (portal, entry) = try await portal.join(token, name: name)
        (self.portal, id, self.entry) = (portal, entry.id, entry)
        (lastBeat, nextBeat) = (now(), now() + Self.beatEvery)
        try still()
    }

    func begin() {
        isIn = true
        move()
        follow(entry?.live)
        voice.passed = { [weak self] in self?.passed($0, $1) }
    }

    private func still() throws { if isOver { throw CancellationError() } }

    /// For everybody.
    func end() async {
        isOver = true
        answered(CancellationError())
        // It may still be in the making, which ends it then.
        guard let id, !isEnded else { return }
        isEnded = true
        // Until the Portal knows, the others go on.
        for pause in Self.endAgain {
            do { return try await portal.end(id) } catch { if let pause { try? await Task.sleep(for: pause) } }
        }
    }

    /// Without this device the others go on.
    func leave() async {
        (isOver, isEnded) = (true, true)
        if let entry { try? await portal.leave(entry.id, lease: entry.lease) }
    }

    private func move() {
        guard let entry, let token = entry.me.token else { return }
        voice.move(to: .init(talk: "", appID: entry.appId, channel: entry.channel, uid: entry.me.uid, token: token), hearing: others)
        wordsOf = person(entry.hears)
        heard(.moved)
    }

    /// Everybody else's voice, and the voice AI's.
    private var others: Set<UInt32> { Set((entry?.people.map(\.uid) ?? []) + [entry?.voice].compactMap(\.self)).subtracting([entry?.me.uid ?? 0]) }

    /// The Portal knows who that is, that they have left, or whom the voice AI hears now.
    private func passed(_ uid: UInt32, _ came: Bool) {
        nextBeat = .distantPast
        guard came, isVoice(uid) else { return }
        (wordsOf, isNew) = (person(entry?.hears), true)
        heard(.voiceCame)
    }

    // MARK: Once a second

    func tick() {
        guard isIn, !isOver else { return }
        if !isBeating, now() >= nextBeat { beat() }
        if let nextAlone, now() >= nextAlone { sayAlone() }
        nameVoice()
    }

    /// Somebody's question for the voice AI waits for an answer, or may come.
    private var isWatching: Bool { me?.asks == true || me?.role == .owner && entry?.voiceAI != false && !guests.isEmpty }

    private func beat() {
        let isFirst = isNew
        (isBeating, isNew, nextBeat) = (true, false, now() + Self.beatEvery)
        Task {
            do {
                follow(try await inTurn { [self] in
                    guard let entry else { throw CancellationError() }
                    return try await portal.beat(entry.id, lease: entry.lease, epoch: entry.epoch, renew: missesLive || renewAt.map { $0 <= now() } ?? false)
                })
                lastBeat = now()
                if isFirst { wordsOf = person(entry?.hears) }
                beatSoon(if: isWatching)
            } catch {
                failed(error)
                if now().timeIntervalSince(lastBeat) >= Self.lease { failed(RemoteRoomError.over("lost")) }
                isNew = isNew || isFirst
                beatSoon()
            }
            isBeating = false
            nameVoice()
        }
    }

    private func beatSoon(if needed: Bool = true) { if needed { nextBeat = min(nextBeat, now() + Self.beatAgain) } }

    private func follow(_ new: RemoteRoomHTTP.Entry) {
        guard let old = entry, !isOver else { return }
        // Its new token comes with it, else the next beat asks again.
        if new.epoch != old.epoch, new.me.token == nil { return }
        let before = guests, heardBefore = others
        entry = new
        if new.epoch != old.epoch {
            nextVoice = .distantPast
            move()
        } else {
            if let token = new.me.token { voice.renew(token) }
            if others != heardBefore { voice.hear(others) }
        }
        follow(new.live)
        returnToOwner()
        let asked = old.people.first { $0.uid == new.me.uid }?.asks == true
        if asked, me?.asks != true, let hears = new.hears, hears != new.me.uid { heard(.notNow) }
        // Turned off on another device.
        if new.linkOn == false { link = nil }
        if new.people != old.people || new.hears != old.hears || new.linkOn != old.linkOn { heard(.people) }
        let joined = guests.filter { guest in !before.contains { $0.uid == guest.uid } }
        let left = before.filter { guest in !guests.contains { $0.uid == guest.uid } }
        if !left.isEmpty { heard(.left(left.map(\.name))) }
        if !joined.isEmpty { heard(.joined(joined.map(\.name))) }
    }

    /// Everybody draws, and this device's login is on its way or was lost.
    private var missesLive: Bool { !isAlone && entry?.canvas == true && live == nil }

    private func follow(_ new: RemoteRoomHTTP.Entry.Live?) {
        let old = live
        if isAlone || entry?.canvas != true { live = nil } else if let new, let entry {
            if let token = new.token ?? (live?.channel == new.channel ? live?.token : nil) {
                live = .init(appID: entry.appId, uid: entry.me.uid, channel: new.channel, key: new.key, token: token, keeper: new.keeper,
                    owners: Set(entry.people.filter { $0.role == .owner }.map(\.uid)))
            }
        }
        // The Portal gives a token as soon as it can.
        beatSoon(if: missesLive)
        if live != old { heard(.canvas) }
    }

    private func failed(_ error: Error) {
        guard !isOver, let error = error as? RemoteRoomError, case .over = error else { return }
        heard(.over(error))
    }

    // MARK: Whom the voice AI hears

    /// This device first, as the owner, and the guests.
    private var people: [RemoteTalkRequest.Room.Person] {
        ([me].compactMap(\.self) + guests).map { .init(uid: $0.uid, name: $0.name, owner: $0.uid == entry?.me.uid) }
    }

    /// The Station hasn't said yet that it hears this person.
    var isChanging: Bool { isHere && listensTo != hears }

    /// Guests who want it to hear them.
    var wishes: [Person] { isHere ? guests.filter { $0.asks == true && $0.uid != hears && !refusing.contains($0.uid) } : [] }

    /// It begins with the owner, also when it comes back.
    func voiceComes() async throws -> RemoteTalkRequest.Room {
        guard let me else { throw CancellationError() }
        (hears, listensTo) = (me.uid, nil)
        let first = try await name(me.uid)
        (told, isHere, isWaiting) = (first, true, true)
        return first.room
    }

    func voiceLeft() {
        guard isHere, let id, let me else { return }
        (isHere, hears, listensTo, named, told) = (false, me.uid, nil, nil, nil)
        entry?.hears = nil
        heard(.hears)
        Task { try? await asking { [portal] in _ = try await portal.voice(id, hears: nil) } }
    }

    /// Nil is the owner.
    func letHear(_ guest: UInt32?) {
        guard let uid = guest ?? me?.uid, uid != hears else { return }
        (hears, nextVoice) = (uid, .distantPast)
        heard(.hears)
        nameVoice()
    }

    /// They are done, have left or were taken out.
    private func returnToOwner() {
        guard isHere, let entry else { return }
        let isDone = entry.hears == nil && named == hears
        if isDone { (named, told) = (nil, nil) }
        guard isDone || person(hears) == nil else { return }
        (hears, nextVoice) = (entry.me.uid, .distantPast)
        heard(.hears)
    }

    /// The Portal first, then the Station. Other people or names alone are only for the Station.
    private func nameVoice() {
        // A beat may bring another channel, and with it another token.
        guard isHere, isIn, !isOver, !isBeating, !isNaming, let entry else { return }
        if let told, told.room.channel == entry.channel, told.room.hears == hears, entry.hears == hears, told.until > now() + Self.tokensEnd {
            guard told.room.people != people else { return }
            return say((.init(appID: told.room.appID, channel: told.room.channel, voice: told.room.voice, hears: hears, people: people), told.until))
        }
        guard now() >= nextVoice else { return }
        (isNaming, nextVoice) = (true, now() + Self.beatAgain)
        let uid = hears
        Task {
            do {
                let new = try await name(uid)
                // Nobody has chosen somebody else meanwhile.
                if isHere, !isOver, uid == hears { say(new) }
            } catch {
                failed(error)
                if error as? RemoteRoomError == .refused("not_there"), uid == hears { nextBeat = .distantPast; letHear(nil) }
            }
            isNaming = false
            nameVoice()
        }
    }

    private func say(_ new: (room: RemoteTalkRequest.Room, until: Date)) {
        (told, isWaiting) = (new, true)
        tell(new.room)
    }

    private func name(_ uid: UInt32) async throws -> (room: RemoteTalkRequest.Room, until: Date) {
        let new = try await inTurn { [self] in
            guard let id, let entry else { throw CancellationError() }
            let new = try await portal.voice(id, hears: uid)
            // A new channel, of which the next beat tells.
            if new.epoch != entry.epoch { nextBeat = .distantPast; throw RemoteRoomError.unavailable }
            named = uid
            self.entry?.hears = uid
            self.entry?.set(uid, asks: false)
            return new
        }
        guard let token = new.voice.token, let ends = new.voice.expiresAt else { throw RemoteRoomError.invalidResponse }
        return (.init(appID: new.appId, channel: new.channel, voice: .init(uid: new.voice.uid, token: token), hears: uid, people: people),
            Date(timeIntervalSince1970: Double(ends) / 1000))
    }

    /// The Station's answer, and later when the voice AI has left by itself.
    func listens(in channel: String, to uid: UInt32?) {
        guard channel == entry?.channel else { return }
        listensTo = uid
        if uid == nil || uid == told?.room.hears { isWaiting = false }
        // The same room again brings it back.
        if uid == nil { (told, nextVoice) = (nil, now() + Self.beatAgain) } else { wasRefused = false }
        answered(nil)
        heard(.hears)
    }

    func refused(_ code: String) {
        if answer != nil { return answered(RemoteRoomError.refused("agora_refused")) }
        // Else it was only news that didn't reach the voice AI.
        guard code == "agora_refused", isHere, isWaiting else { return }
        (told, listensTo, isWaiting, nextVoice) = (nil, nil, false, now() + Self.beatEvery)
        if !wasRefused { heard(.trouble("The voice AI can’t hear \(hears == entry?.me.uid ? "you" : person(hears)?.name ?? "them") yet.")) }
        wasRefused = true
        heard(.hears)
    }

    /// A guest's own question, which is also "Done" once it hears them.
    func ask(_ uid: UInt32, _ asks: Bool) async throws {
        guard let id else { return }
        try await asking { [self] in
            try await portal.setAsks(id, uid: uid, asks)
            entry?.set(uid, asks: asks)
            if !asks, entry?.hears == uid { entry?.hears = nil }
        }
        beatSoon(if: isWatching)
    }

    /// The owner's "Not Now".
    func refuse(_ uid: UInt32) async throws {
        refusing.insert(uid)
        heard(.people)
        defer {
            refusing.remove(uid)
            heard(.people)
        }
        try await ask(uid, false)
    }

    private func answered(_ error: Error?) {
        guard let answer else { return }
        self.answer = nil
        if let error { answer.resume(throwing: error) } else { answer.resume() }
    }

    // MARK: The owner's hand

    func turnLinkOff() async throws {
        guard let id else { return }
        _ = try await asking { [portal] in try await portal.setLink(id, on: false) }
        link = nil
    }

    /// The old one, if there is one, stops working.
    func makeLink() async throws {
        guard let id else { return }
        guard let new = try await asking({ [portal] in try await portal.setLink(id, on: true) }) else { throw RemoteRoomError.invalidResponse }
        link = new
    }

    /// Everybody else gets a new channel, and the link is a new one.
    func takeOut(_ person: Person) async throws {
        guard let id else { return }
        let new = try await asking { [portal] in try await portal.takeOut(id, uid: person.uid) }
        if link != nil { link = new }
        // The owner's hand, not somebody who left.
        entry?.people.removeAll { $0.uid == person.uid }
        if entry?.hears == person.uid { entry?.hears = nil }
        returnToOwner()
        voice.hear(others)
        nextBeat = .distantPast
    }

    /// Everybody draws on the canvas, as soon as the Portal has given this device its login.
    func drawTogether() async throws {
        guard let id else { return }
        (isAlone, nextAlone) = (false, nil)
        try await asking { [portal] in try await portal.setCanvas(id, on: true) }
        nextBeat = .distantPast
    }

    /// Takes effect at once here, and at the Portal as soon as it can be reached.
    func drawAlone() {
        (isAlone, live) = (true, nil)
        heard(.canvas)
        sayAlone()
    }

    private func sayAlone() {
        guard let id, !isOver else { return }
        nextAlone = nil
        Task {
            do { try await asking { [self] in if isAlone { try await portal.setCanvas(id, on: false) } } }
            catch { if isAlone { nextAlone = now() + Self.beatAgain } }
        }
    }

    private func asking<T: Sendable>(_ request: @escaping () async throws -> T) async throws -> T {
        do { return try await inTurn(request) } catch { failed(error); throw error }
    }

    /// One request at a time, so that no late answer undoes what a newer one said.
    private func inTurn<T: Sendable>(_ request: @escaping () async throws -> T) async throws -> T {
        let before = last
        let task = Task { await before?.value; return try await request() }
        last = Task { _ = try? await task.value }
        return try await task.value
    }
}

private extension RemoteRoomHTTP.Entry {
    mutating func set(_ uid: UInt32, asks: Bool) {
        if let index = people.firstIndex(where: { $0.uid == uid }) { people[index].asks = asks }
    }
}
