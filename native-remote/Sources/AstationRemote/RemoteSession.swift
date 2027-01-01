import Combine
import Foundation

/// A voice that also shows the screen that somebody shares.
@MainActor public protocol RemoteSessionVoice: RemoteRoomVoice {
    /// This person's screen can be seen, or not any more.
    var showed: (UInt32, Bool) -> Void { get set }
    /// The microphone can't go on, and why. It is muted from now on. Without this, the voice has failed.
    var lostMicrophone: ((String) -> Void)? { get set }
    /// Set before it goes in: one can be tuned for an AI's voice.
    var hearsVoiceAI: Bool { get set }
    /// Screens only from these.
    func watch(_ uids: Set<UInt32>)
}

/// A session with other people: voices, a screen and a canvas. It is the user's own without an agent, or somebody
/// else's, who may have a voice AI in it.
@MainActor
public final class RemoteSession: ObservableObject {
    public enum State: Equatable { case starting, on, over(String) }
    public enum Door: Equatable, Sendable {
        case new
        /// The account's open one.
        case open(id: String)
        /// Somebody else's, with the secret part of its link.
        case link(String, name: String)

        /// The secret part of a link, of Astation's own address for it, or that part alone.
        public static func token(in text: String) -> String? {
            let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let token = text.range(of: "/stoa/j/").map { text[$0.upperBound...].prefix { !"/?#".contains($0) } } ?? text[...]
            let isOne = (8...200).contains(token.count) && token.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) || "-_".contains($0) }
            return isOne ? String(token) : nil
        }
    }

    public struct Person: Identifiable, Equatable, Sendable {
        public let id: UInt32
        public let name: String
        public let isOwner: Bool
        /// Of a guest, for a colour of their own: no two who are there have the same.
        public let place: Int
    }

    /// What was said, as the voice AI wrote it down.
    public struct Words: Identifiable, Equatable, Sendable {
        public enum By: Equatable, Sendable { case me, person(String), voiceAI }
        public let id: Int
        public let by: By
        public let text: String
    }

    @Published public private(set) var state = State.starting
    /// Everybody but this device.
    @Published public private(set) var others: [Person] = []
    /// Their uids, and this device's.
    @Published public private(set) var speaking: Set<UInt32> = []
    @Published public private(set) var isMuted = false
    /// Nil while nobody new can join, or while nobody asked for one here.
    @Published public private(set) var link: String?
    /// Where the canvas is.
    @Published public private(set) var live: RemoteRoomLive?
    /// Whose screen can be seen.
    @Published public private(set) var screen: UInt32?
    /// The newest ones, when there is a voice AI.
    @Published public private(set) var words: [Words] = []
    /// The voice AI speaks.
    @Published public private(set) var hearsAnswer = false
    /// Whom the voice AI hears. Nil while it isn't there.
    @Published public private(set) var hears: UInt32?
    /// This guest asked that it hears them, and the owner hasn't answered.
    @Published public private(set) var asks = false
    /// "Not now", until they ask again or it hears somebody else.
    @Published public private(set) var wasRefused = false
    /// What went wrong last, while it goes on.
    @Published public private(set) var trouble: String?
    /// This device's uid.
    public private(set) var me: UInt32 = 0
    public private(set) var id = ""
    /// The one it belongs to, also while none of their devices is in. Nil for themselves.
    public private(set) var owner: String?
    /// Only this device is out: the others may go on.
    public private(set) var isLost = false
    /// It is somebody else's.
    public private(set) var isGuest = false
    public private(set) var hasVoiceAI = false
    /// This device's own, as a guest.
    public var place: Int? { places[me] }

    private let room: RemoteRoom, voice: RemoteSessionVoice
    /// Made here.
    private var isNew = false
    private var starting: Task<Void, Never>?, ending: Task<Void, Never>?, clock: Task<Void, Never>?
    private var places: [UInt32: Int] = [:]
    private struct Turn: Hashable { let speaker: RemoteTalkWords.Speaker, id: Int }
    private var reading = RemoteTalkWords(), turns: [Turn: Int] = [:], next = 0
    /// The question is on its way to the Portal.
    private var asking: Bool?
    static let mostWords = 300

    public init(portal: RemoteRoomHTTP, voice: RemoteSessionVoice, now: @escaping () -> Date = Date.init) {
        self.voice = voice
        room = RemoteRoom(portal: portal, voice: voice, now: now) { _ in }
        room.heard = { [weak self] in self?.heard($0) }
    }

    public var isOver: Bool { if case .over = state { true } else { false } }

    // MARK: In and out

    public func start(_ door: Door, muted: Bool = false) {
        guard starting == nil else { return }
        switch door {
        case .new: isNew = true
        case .open: break
        case .link: isGuest = true
        }
        if muted {
            isMuted = true
            voice.setMuted(true)
        }
        voice.received = { [weak self] in self?.received($0, $1) }
        voice.failed = { [weak self] in self?.stop($0) }
        voice.lostMicrophone = { [weak self] in self?.lostMicrophone($0) }
        voice.spoke = { [weak self] in self?.spoke($0) }
        voice.ownSpoke = { [weak self] in self?.ownSpoke($0) }
        voice.showed = { [weak self] uid, isOn in
            if isOn { self?.screen = uid } else if self?.screen == uid { self?.screen = nil }
        }
        starting = Task {
            do {
                switch door {
                case .new: try await room.make(voiceAI: false)
                case .open(let id): try await room.enter(id)
                case .link(let token, let name): try await room.join(token, name: name)
                }
                go()
            } catch {
                await giveUp()
                if !isOver { state = .over(RemoteRoomError.inSession(error)) }
            }
        }
    }

    private func go() {
        guard let entry = room.entry else { return }
        (id, me, link, hasVoiceAI) = (entry.id, entry.me.uid, room.link, entry.voiceAI != false)
        voice.hearsVoiceAI = hasVoiceAI
        take(entry)
        state = .on
        clock = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                self?.tick()
            }
        }
        look()
        // It may fail at once, which ends this and the clock.
        room.begin()
    }

    func tick() { if state == .on { room.tick() } }

    /// For everybody, or for a guest alone. `why` is for an end the user didn't ask for.
    public func end(_ why: String = "") {
        guard !isOver else { return }
        let isMine = state == .on && !isGuest
        close(why)
        ending = Task { if isMine { await room.end() } else { await giveUp() } }
    }

    /// Only this device. The others go on.
    public func leave(_ why: String = "") {
        guard state == .on else { return end(why) }
        close(why)
        ending = Task { await room.leave() }
    }

    /// Before it was in. One that was there already goes on.
    private func giveUp() async { if isNew { await room.end() } else { await room.leave() } }

    private func close(_ why: String) {
        (state, speaking, hearsAnswer, hears, asks, wasRefused) = (.over(why), [], false, nil, false, false)
        (live, screen, trouble) = (nil, nil, nil)
        clock?.cancel()
        voice.leave()
    }

    /// Nobody chose to end it. With another device of the user's in it, it goes on there.
    public func stop(_ why: String = "") { if others.contains(where: \.isOwner) { leave(why) } else { end(why) } }

    /// Stops it, and waits until the Portal knows.
    public func finish() async {
        stop()
        await starting?.value
        await ending?.value
    }

    private func heard(_ event: RemoteRoom.Event) {
        guard !isOver else { return }
        switch event {
        case .over(let why):
            isLost = why == .over("lost")
            close(RemoteRoomError.inSession(why))
        case .people, .canvas: look()
        case .moved: (speaking, hearsAnswer, screen, reading, turns) = ([], false, nil, RemoteTalkWords(), [:])
        case .voiceCame: (reading, turns) = (RemoteTalkWords(), [:])
        case .notNow: wasRefused = true
        case .joined, .left, .hears, .trouble: break
        }
    }

    private func look() {
        if let entry = room.entry { take(entry) }
        let there = (room.entry?.people ?? []).filter { $0.uid != me }.map { Person(id: $0.uid, name: $0.name, isOwner: $0.role == .owner, place: places[$0.uid] ?? 0) }
        if there != others {
            others = there
            speaking.formIntersection(there.map(\.id) + [me])
            if let screen, !there.contains(where: { $0.id == screen }) { self.screen = nil }
        }
        if isGuest, let name = there.first(where: \.isOwner)?.name { owner = name }
        if room.link != link { link = room.link }
        if room.entry?.hears != hears { (hears, wasRefused) = (room.entry?.hears, false) }
        let isAsking = asking ?? (room.me?.asks == true)
        if isAsking != asks { asks = isAsking }
        voice.watch(Set(there.filter(\.isOwner).map(\.id)))
        if room.live != live { live = room.live }
    }

    /// Guests keep their places while they are there, and a new one gets the first that is free.
    private func take(_ entry: RemoteRoomHTTP.Entry) {
        let guests = entry.people.filter { $0.role == .guest }.map(\.uid)
        places = places.filter { guests.contains($0.key) }
        for uid in guests where places[uid] == nil { places[uid] = (0...guests.count).first { !places.values.contains($0) } }
    }

    // MARK: The written words

    /// Only from the voice AI. Anybody could send something.
    private func received(_ uid: UInt32, _ data: Data) {
        guard state == .on, room.isVoice(uid), case .words(let speaker, let id, let text)? = reading.add(data) else { return }
        let turn = Turn(speaker: speaker, id: id), by: Words.By
        if speaker == .voice { by = .voiceAI } else if let person = room.wordsOf { by = person.uid == me ? .me : .person(person.name) } else { return }
        if let old = turns[turn], let index = words.lastIndex(where: { $0.id == old }) { return words[index] = Words(id: old, by: by, text: text) }
        next += 1
        turns[turn] = next
        words = words.suffix(Self.mostWords - 1) + [Words(id: next, by: by, text: text)]
    }

    // MARK: Voices

    public func setMuted(_ muted: Bool) {
        guard state == .on else { return }
        (isMuted, trouble) = (muted, nil)
        voice.setMuted(muted)
        if muted { ownSpoke(false) }
    }

    private func lostMicrophone(_ why: String) {
        guard state == .on else { return }
        (isMuted, trouble) = (true, why)
        ownSpoke(false)
    }

    private func spoke(_ uids: Set<UInt32>) {
        let now = uids.intersection(others.map(\.id)).union(speaking.intersection([me]))
        if now != speaking { speaking = now }
        let answers = uids.contains(where: room.isVoice)
        if answers != hearsAnswer { hearsAnswer = answers }
    }

    private func ownSpoke(_ isSpeaking: Bool) {
        if isSpeaking, state == .on, !isMuted { speaking.insert(me) } else if speaking.contains(me) { speaking.remove(me) }
    }

    // MARK: A guest's hand

    /// To be heard by the voice AI, which the owner decides. False takes that back, also once it hears them.
    public func ask(_ asks: Bool) {
        guard state == .on, isGuest, hasVoiceAI else { return }
        (asking, wasRefused) = (asks, false)
        look()
        change { [self] room in
            defer { asking = nil }
            try await room.ask(me, asks)
        }
    }

    // MARK: The owner's hand

    /// "Add people": the link. One that was made elsewhere can't be shown, so that makes a new one.
    public func addPeople() { if link == nil { change { try await $0.makeLink() } } }
    public func turnLinkOff() { change { try await $0.turnLinkOff() } }

    /// The link that is there now is another one, too.
    public func takeOut(_ person: Person) {
        change { room in if let there = room.guests.first(where: { $0.uid == person.id }) { try await room.takeOut(there) } }
    }

    private func change(_ change: @escaping (RemoteRoom) async throws -> Void) {
        guard state == .on else { return }
        trouble = nil
        Task {
            do { try await change(room) } catch { if !isOver { trouble = RemoteRoomError.inSession(error) } }
            if !isOver { look() }
        }
    }
}
