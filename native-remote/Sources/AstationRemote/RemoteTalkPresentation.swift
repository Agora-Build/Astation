import Foundation

extension RemoteTalk {
    /// What the phones' panel shows of it, as `talk-state.json` in the tests has it. Android sends the same.
    public var presentation: [String: Any] {
        var row: [String: Any] = ["agent": agent, "firstAgent": firstAgent, "state": "on", "activity": "\(activity)", "muted": isMuted, "entries": entries.map(\.presentation)]
        if state == .starting { row["state"] = "starting" }
        if case .over(let why) = state { (row["state"], row["why"]) = ("over", why) }
        row["people"] = guests.map { ["id": Int($0.id), "name": $0.name] }
        row["inRoom"] = isInRoom
        row["hears"] = hears.map { Int($0) }
        if isChanging { row["changing"] = true }
        switch voiceAI {
        case .here: row["voiceAI"] = "here"
        case .coming: row["voiceAI"] = "coming"
        case .gone(let why): (row["voiceAI"], row["voiceAIWhy"]) = ("gone", why)
        }
        switch sharing {
        case .alone(let why): row["canvas"] = why.map { ["state": "alone", "why": $0] }
        case .starting: row["canvas"] = ["state": "starting"]
        case .together(let place): row["canvas"] = ["state": "together", "place": place.presentation]
        }
        row["startedAt"] = startedAt.map(Self.milliseconds)
        row["knownUpTo"] = knownUpTo.map(Self.milliseconds)
        if !remembered.isEmpty { row["remembers"] = remembered.count }
        return row
    }

    static func milliseconds(_ date: Date) -> Int { Int((date.timeIntervalSince1970 * 1000).rounded()) }
}

extension RemoteRoomLive {
    var presentation: [String: Any] {
        var row: [String: Any] = ["appId": appID, "uid": Int(uid), "channel": channel, "key": key, "token": token, "owners": owners.sorted().map { Int($0) }]
        row["keeper"] = keeper.map { Int($0) }
        return row
    }
}

private extension RemoteTalk.Entry {
    var presentation: [String: Any] {
        switch item {
        case .user(let text): return ["id": id, "kind": "user", "text": text]
        case .guest(let name, let text): return ["id": id, "kind": "guest", "name": name, "text": text]
        case .voice(let text): return ["id": id, "kind": "voice", "text": text]
        case .asked(let text): return ["id": id, "kind": "asked", "text": text]
        case .news(let text): return ["id": id, "kind": "news", "text": text]
        case .trouble(let text): return ["id": id, "kind": "trouble", "text": text]
        case .drawing(let drawing):
            return ["id": id, "kind": "drawing", "state": drawing.isDone ? "done" : "drawing", "drawn": drawing.drawn, "leftOut": drawing.leftOut]
        case .allow(let chat): return ["id": id, "kind": "allow", "chat": chat]
        case .wish(let guest): return ["id": id, "kind": "wish", "person": Int(guest.id), "name": guest.name]
        case .switched(let chat, let agent, let upTo):
            var row: [String: Any] = ["id": id, "kind": "switched", "chat": chat, "agent": agent]
            row["knownUpTo"] = upTo.map(RemoteTalk.milliseconds)
            return row
        case .invite(let link):
            var row: [String: Any] = ["id": id, "kind": "invite"]
            row["link"] = link
            return row
        case .card(let card):
            var row: [String: Any] = ["id": id, "kind": "card", "text": card.text, "state": "\(card.state)"]
            if card.hasCanvas { row["canvas"] = true }
            row["agent"] = card.agent
            row["note"] = card.note
            if case .failed(let problem) = card.state { (row["state"], row["problem"]) = ("failed", problem) }
            if card.state == .open { row["problem"] = RemoteTalk.problem(with: card.text) }
            return row
        }
    }
}
