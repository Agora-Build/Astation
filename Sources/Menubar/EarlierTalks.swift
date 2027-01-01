import AstationRemote
import Foundation

/// A real-time discussion as this Mac keeps it.
struct EarlierTalk: Codable, Equatable {
    enum Line: Codable, Equatable {
        case user(String), voice(String), guest(String, String)
        /// What the agent got, and whether with the canvas.
        case sent(String, to: String, canvas: Bool)
        case asked(String), news(String), drew, switched(String)
    }
    /// What the user or a guest said, and everything until one of them spoke again after an answer.
    struct Round: Identifiable {
        let id: String
        let talk: EarlierTalk
        var said: RemoteTalkRound
        var lines: [Line]
    }

    /// When it started. There is one at a time, so this also tells them apart.
    let at: Date
    var length: TimeInterval
    var lines: [Line]

    /// "Today, 8:52 AM · 4 min"
    var title: String { "\(ChatRecall.when(at)) · \(max(1, Int((length / 60).rounded()))) min" }

    var rounds: [Round] {
        var rounds: [Round] = [], before: [Line] = []
        for line in lines {
            let asked: String? = switch line {
            case .user(let words): words
            case .guest(let name, let words): "\(name): \(words)"
            default: nil
            }
            if let asked, rounds.last?.said.voice != "" {
                rounds.append(Round(id: "\(at.timeIntervalSince1970) \(rounds.count)", talk: self, said: .init(user: asked, voice: ""), lines: before + [line]))
                before = []
            } else if var last = rounds.popLast() {
                if let asked { last.said.user += " " + asked }
                if case .voice(let words) = line { last.said.voice += (last.said.voice.isEmpty ? "" : " ") + words }
                last.lines.append(line)
                rounds.append(last)
            } else { before.append(line) }
        }
        return rounds
    }
}

extension EarlierTalk {
    /// Nil while nobody has said anything. What went wrong isn't kept, nor what the owner didn't send.
    @MainActor init?(_ talk: RemoteTalk, _ entries: [RemoteTalk.Entry]) {
        let lines = entries.compactMap { entry -> Line? in
            switch entry.item {
            case .user(let words): .user(words)
            case .voice(let words): .voice(words)
            case .guest(let name, let words): .guest(name, words)
            case .card(let card): card.state == .sent ? .sent(card.text, to: card.agent ?? talk.agent, canvas: card.hasCanvas) : nil
            case .asked(let text): .asked(text)
            case .news(let text): .news(text)
            case .drawing(let drawing): drawing.drawn > 0 ? .drew : nil
            case .switched(let chat, _, _): .switched(chat)
            case .trouble, .allow, .wish, .invite: nil
            }
        }
        guard let at = talk.startedAt, lines.contains(where: {
            switch $0 {
            case .user, .guest: true
            default: false
            }
        }) else { return nil }
        self.init(at: at, length: Date().timeIntervalSince(at), lines: lines)
    }
}

/// The rounds of a chat's earlier discussions in a panel, oldest first: the latest, and more when the owner scrolls up.
@MainActor
final class EarlierRounds: ObservableObject {
    private static let step = 10

    @Published private(set) var shown: [EarlierTalk.Round] = []
    private var rest: [EarlierTalk.Round]
    /// Gets all that are shown, each time there are more.
    private let loaded: ([RemoteTalkRound]) -> Void

    init(_ talks: [EarlierTalk], loaded: @escaping ([RemoteTalkRound]) -> Void = { _ in }) { (rest, self.loaded) = (talks.flatMap(\.rounds), loaded) }

    var hasMore: Bool { !rest.isEmpty }

    func more() {
        guard hasMore else { return }
        let more = rest.suffix(Self.step)
        rest.removeLast(more.count)
        shown = more + shown
        loaded(shown.map(\.said))
    }
}
