import Foundation

extension RemoteSession {
    /// What the phones' page shows of it, as `session-state.json` in the tests has it. Android sends the same.
    public var presentation: [String: Any] {
        var row: [String: Any] = ["state": "on", "guest": isGuest, "voiceAI": hasVoiceAI, "muted": isMuted, "answering": hearsAnswer]
        switch state {
        case .starting: row["state"] = "starting"
        case .on: break
        case .over(let why): (row["state"], row["why"], row["lost"]) = ("over", why, isLost)
        }
        row["people"] = others.map { ["id": Int($0.id), "name": $0.name, "owner": $0.isOwner, "place": $0.place] as [String: Any] }
        row["speaking"] = speaking.sorted().map { Int($0) }
        row["hears"] = hears.map { Int($0) }
        if asks { row["asks"] = true }
        if wasRefused { row["notNow"] = true }
        row["words"] = words.map(\.presentation)
        if !id.isEmpty { (row["session"], row["me"]) = (id, Int(me)) }
        row["owner"] = owner
        row["place"] = place
        row["link"] = link
        row["screen"] = screen.map { Int($0) }
        row["trouble"] = trouble
        row["canvas"] = live?.presentation
        return row
    }
}

private extension RemoteSession.Words {
    var presentation: [String: Any] {
        var row: [String: Any] = ["id": id, "text": text]
        switch by {
        case .me: row["by"] = "me"
        case .person(let name): (row["by"], row["name"]) = ("person", name)
        case .voiceAI: row["by"] = "voiceAI"
        }
        return row
    }
}
