import Foundation

/// What Agora's voice sends the app over the channel's data stream: the words of both, and what the voice does. A
/// message comes in parts, `id|part|total|base64`, of JSON.
public struct RemoteTalkWords {
    public enum Speaker: Hashable, Sendable { case user, voice }
    public enum Event: Equatable, Sendable {
        /// All of a turn's words so far, in place of the ones before.
        case words(Speaker, turn: Int, String)
        case speaking(Bool)
    }

    private struct Message: Decodable {
        let object: String
        let text: String?
        let turn_id: Int?
        let state: String?
        let send_ts: Int64?
    }

    private struct Turn: Hashable { let speaker: Speaker, id: Int }

    /// A message with a lost part never gets complete, so only the newest few wait.
    private static let mostWaiting = 8
    private var waiting: [(id: String, parts: [Int: Substring])] = []
    /// When the newest words of each turn were sent.
    private var newest: [Turn: Int64] = [:]

    public init() {}

    public mutating func add(_ data: Data) -> Event? {
        guard let message = whole(data), let json = Data(base64Encoded: message),
              let said = try? JSONDecoder().decode(Message.self, from: json) else { return nil }
        let speaker: Speaker
        switch said.object {
        case "user.transcription": speaker = .user
        case "assistant.transcription": speaker = .voice
        case "message.state": return said.state.map { .speaking($0 == "speaking") }
        default: return nil
        }
        // Until something is recognised, a turn's words are empty.
        guard let id = said.turn_id, let text = said.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        // Agora takes the app's own news as something the user said. It isn't, nor is it a yes.
        if speaker == .user && text.hasPrefix("[") { return nil }
        let turn = Turn(speaker: speaker, id: id), sent = said.send_ts ?? newest[turn] ?? 0
        guard sent >= newest[turn] ?? 0 else { return nil }
        newest[turn] = sent
        return .words(speaker, turn: id, text)
    }

    /// The message this part completes.
    private mutating func whole(_ data: Data) -> String? {
        let fields = String(decoding: data, as: UTF8.self).split(separator: "|", maxSplits: 3, omittingEmptySubsequences: false)
        guard fields.count == 4, let part = Int(fields[1]), let total = Int(fields[2]), (1...256).contains(total),
              (1...total).contains(part) else { return nil }
        let id = String(fields[0])
        let index = waiting.firstIndex { $0.id == id } ?? {
            if waiting.count == Self.mostWaiting { waiting.removeFirst() }
            waiting.append((id, [:]))
            return waiting.count - 1
        }()
        waiting[index].parts[part] = fields[3]
        guard waiting[index].parts.count == total else { return nil }
        let parts = waiting.remove(at: index).parts
        return (1...total).compactMap { parts[$0] }.joined()
    }
}
