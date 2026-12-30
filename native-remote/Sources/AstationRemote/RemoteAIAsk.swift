/// What an app asks the Station's AI: `POST /api/remote/v1/message-ai`, described in relay-server/README.md.
public struct RemoteAIAsk: Codable, Equatable, Sendable {
    public enum Action: String, Codable, Sendable { case reply, explain, polish, translate }

    public struct Said: Codable, Equatable, Sendable {
        public enum From: String, Codable, Sendable { case person, agent }
        public var from: From
        public var text: String

        public init(_ from: From, _ text: String) {
            self.from = from
            self.text = text
        }
    }

    public struct Asked: Codable, Equatable, Sendable {
        public var question: String
        public var answer: String

        public init(question: String, answer: String) {
            self.question = question
            self.answer = answer
        }
    }

    public static let mostBefore = 5

    public var action: Action
    /// The agent's message, or the words to polish or translate.
    public var message: String
    /// To answer in, or to translate into.
    public var language: String
    /// The messages just before it, oldest first.
    public var before: [Said]?
    /// The part of the message to explain.
    public var words: String?
    public var asked: [Asked]?
    public var question: String?

    public init(_ action: Action, _ message: String, language: String, before: [Said]? = nil, words: String? = nil,
        asked: [Asked]? = nil, question: String? = nil) {
        self.action = action
        self.message = message
        self.language = language
        self.before = before
        self.words = words
        self.asked = asked
        self.question = question
    }
}
