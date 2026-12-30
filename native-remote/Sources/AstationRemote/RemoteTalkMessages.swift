import Foundation

/// What an app says on a real-time discussion's socket, `GET /api/remote/v1/talk` in relay-server/README.md.
public enum RemoteTalkRequest: Encodable, Equatable, Sendable {
    case start(about: String, agent: String, chat: String, language: String)
    case resume(talk: String)
    case context(about: String)
    /// News for the voice AI. Words in square brackets come first.
    case tell(String)
    case result(call: String, Result)
    case stop

    /// What became of a tool call.
    public enum Result: Encodable, Equatable, Sendable {
        case shown, sent, asked
        case error(String)

        public func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: Key.self)
            switch self {
            case .shown: try values.encode(true, forKey: "shown")
            case .sent: try values.encode(true, forKey: "sent")
            case .asked: try values.encode(true, forKey: "asked")
            case .error(let reason): try values.encode(reason, forKey: "error")
            }
        }
    }

    fileprivate struct Key: CodingKey, ExpressibleByStringLiteral {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringLiteral value: String) { stringValue = value }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: Key.self)
        switch self {
        case .start(let about, let agent, let chat, let language):
            try values.encode("start", forKey: "op")
            try values.encode(about, forKey: "about")
            try values.encode(Self.name(agent), forKey: "agent")
            try values.encode(Self.name(chat), forKey: "chat")
            try values.encode(language, forKey: "language")
        case .resume(let talk):
            try values.encode("resume", forKey: "op")
            try values.encode(talk, forKey: "talk")
        case .context(let about):
            try values.encode("context", forKey: "op")
            try values.encode(about, forKey: "about")
        case .tell(let text):
            try values.encode("tell", forKey: "op")
            try values.encode(text, forKey: "text")
        case .result(let call, let result):
            try values.encode("result", forKey: "op")
            try values.encode(call, forKey: "call")
            try values.encode(result, forKey: "result")
        case .stop: try values.encode("stop", forKey: "op")
        }
    }

    /// The Station takes 100 characters, and none that control something.
    private static func name(_ name: String) -> String {
        String(String.UnicodeScalarView(name.unicodeScalars.filter { $0.properties.generalCategory != .control }.prefix(100)))
    }
}

/// What the Station says there.
public enum RemoteTalkReply: Decodable, Equatable, Sendable {
    case started(Started)
    case resumed
    case call(id: String, Tool)
    case ended(String)
    /// Before `started` nothing comes after it. Later the discussion goes on.
    case error(String)

    /// The voice's channel, and how the app joins it.
    public struct Started: Decodable, Equatable, Sendable {
        public let talk: String
        public let appID: String
        public let channel: String
        public let uid: UInt32
        public let token: String

        enum CodingKeys: String, CodingKey { case talk, channel, uid, token, appID = "app_id" }

        public init(talk: String, appID: String, channel: String, uid: UInt32, token: String) {
            (self.talk, self.appID, self.channel, self.uid, self.token) = (talk, appID, channel, uid, token)
        }
    }

    public enum Tool: Equatable, Sendable {
        case showMessage(String), sendMessage, askAgent(String)
        /// Without the words it needs, or one this app doesn't have.
        case unknown
    }

    private enum CodingKeys: String, CodingKey { case op, call, tool, arguments, reason, code }
    private struct Arguments: Decodable { let text: String?, question: String? }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        switch try values.decode(String.self, forKey: .op) {
        case "started": self = .started(try Started(from: decoder))
        case "resumed": self = .resumed
        case "call":
            let arguments = try? values.decode(Arguments.self, forKey: .arguments)
            let tool: Tool = switch try values.decode(String.self, forKey: .tool) {
            case "show_message": arguments?.text.map(Tool.showMessage) ?? .unknown
            case "send_message": .sendMessage
            case "ask_agent": arguments?.question.map(Tool.askAgent) ?? .unknown
            default: .unknown
            }
            self = .call(id: try values.decode(String.self, forKey: .call), tool)
        case "ended": self = .ended(try values.decode(String.self, forKey: .reason))
        case "error": self = .error(try values.decode(String.self, forKey: .code))
        default: throw DecodingError.dataCorruptedError(forKey: .op, in: values, debugDescription: "Unknown")
        }
    }
}
